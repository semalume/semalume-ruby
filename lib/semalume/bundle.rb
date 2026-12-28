# frozen_string_literal: true

require "json"

module Semalume
  # A local `semalume.bundle` directory (contract §3): a self-contained set of
  # artifact refs, files, and vocabulary. Loading validates the manifest
  # checksum, schema majors, runtime compatibility, vocabulary checksum and
  # version, and the embedded-language self-containment rule.
  class Bundle
    attr_reader :root, :manifest_path, :manifest, :entries, :bundle_version,
                :vocabulary_version, :vocabulary_path, :runtime_compat

    def self.load(path)
      path = File.expand_path(path)
      if File.directory?(path)
        new(root: path, manifest_path: File.join(path, "semalume.bundle.json"))
      else
        new(root: File.dirname(path), manifest_path: path)
      end
    end

    def initialize(root:, manifest_path:)
      @root = root
      @manifest_path = manifest_path
      raw_text = begin
        File.read(manifest_path)
      rescue Errno::ENOENT, Errno::EACCES => e
        raise DataMissingError, "cannot read bundle manifest #{manifest_path}: #{e.message}"
      end
      value = DataSupport.parse_json_object!(raw_text, manifest_path)
      validate_manifest!(value)
      @manifest = value
      @entries = Array(value["entries"]).each_with_index.map do |entry, index|
        ref = DataRef.from_hash(entry, context: "bundle entry #{index}")
        ArtifactVerify.check_optional_schema!("bundle #{ref.kind} entry `#{ref.id}`", entry)
        ref
      end
      @bundle_version = value["bundle_version"]
      @vocabulary_version = value["vocabulary_version"]
      @runtime_compat = value["runtime_compat"]
      @vocabulary_path, @vocabulary_sha256, @vocabulary_bytes, @vocabulary_parsed = load_vocabulary!(value)
      @embedded_map = nil
    end

    def origin
      "bundle:#{root}"
    end

    def candidates
      direct = embedded_map
      entries.map do |entry|
        embedded = entry.language? ? ArtifactVerify.embedded_closure(entry.id, direct) : []
        embedded = entry.embedded.sort.uniq if embedded.empty?
        DataRef.new(entry.to_h.merge("embedded" => embedded))
      end
    end

    def select(kind, id, version: nil)
      matching = entries.select { |entry| entry.kind == kind && entry.id == id }
      if matching.empty?
        raise missing_error(kind, id, version)
      end

      if version
        found = matching.find { |entry| entry.version == version.to_s }
        raise missing_error(kind, id, version) unless found

        return found
      end

      matching.max_by { |entry| Semver::Version.parse(entry.version) }
    rescue DataError => e
      raise e if e.is_a?(DataMissingError)

      raise DataError, "bundle: #{kind} `#{id}` has invalid version: #{e.message}"
    end

    # Returns the verified payload for an entry: metadata plus exact file bytes
    # keyed by role.
    def resolve_payload(kind, id, version: nil)
      entry = select(kind, id, version: version)
      files = entry_file_paths(entry)
      payload_files = {}
      files.each do |role, path|
        unless File.file?(path)
          raise DataMissingError,
                "bundle file `#{role}` for #{kind} `#{entry.id}` is missing: #{path}"
        end

        bytes = File.binread(path)
        if (expected = entry.file_sha256[role])
          actual = ArtifactVerify.sha256_bytes(bytes)
          if actual != expected
            raise DataChecksumError,
                  "#{path}: blob checksum mismatch: expected #{expected}, actual #{actual}"
          end
        end
        payload_files[role] = { "name" => File.basename(path), "bytes" => bytes }
      end

      verify_payload!(entry, payload_files, files)
      embedded = compute_embedded(entry, payload_files)
      payload = {
        "kind" => entry.kind,
        "id" => entry.id,
        "version" => entry.version,
        "schema_version" => entry.schema_version || default_schema_version(entry.kind),
        "checksum" => entry.checksum,
        "files" => payload_files,
        "embedded" => embedded,
        "origin" => origin,
      }
      payload["grammar_checksum"] = entry.grammar_checksum if entry.grammar_checksum
      payload["source_hash"] = entry.source_hash if entry.source_hash
      payload["provenance"] = entry.provenance unless entry.provenance.nil?
      payload["license"] = entry.license unless entry.license.nil?
      payload
    end

    def vocabulary_info
      {
        "version" => @vocabulary_version,
        "sha256" => ArtifactVerify.sha256_bytes(@vocabulary_bytes),
        "bytes" => @vocabulary_bytes,
        "path" => @vocabulary_path,
        "origin" => origin,
      }
    end

    private

    def validate_manifest!(value)
      kind = value["kind"]
      unless kind == "semalume.bundle"
        raise DataError, "bundle manifest: expected kind \"semalume.bundle\", got #{kind.inspect}"
      end
      schema = value["schema_version"]
      raise DataError, "bundle manifest: missing required field `schema_version`" if schema.nil? || schema.to_s.empty?

      ArtifactVerify.check_schema_major!("semalume.bundle", schema)
      %w[bundle_version vocabulary_version].each do |field|
        got = value[field]
        if got.nil? || got.to_s.empty?
          raise DataError, "bundle manifest: missing required field `#{field}`"
        end

        Semver::Version.parse(got)
      end
      stored = value["checksum"]
      if stored.nil? || stored.to_s.empty?
        raise DataError, "bundle manifest: missing required field `checksum`"
      end
      computed = CanonicalJSON.checksum(value, excluded: ["checksum"])
      if stored != computed
        raise DataChecksumError,
              "bundle manifest checksum mismatch: stored #{stored}, computed #{computed}"
      end
      unless value["entries"].is_a?(Array)
        raise DataError, "bundle manifest: `entries` must be an array"
      end

      ArtifactVerify.check_runtime_compat!(value["runtime_compat"],
                                           runtime_version: Semalume::VERSION,
                                           kind: "semalume.bundle")
      validate_embedded_closure!(value["entries"])
    rescue DataCompatibilityError, DataChecksumError, DataMissingError
      raise
    rescue DataError => e
      raise e if e.message.include?("bundle manifest")
      raise DataError, "bundle manifest: #{e.message}"
    end

    def validate_embedded_closure!(raw_entries)
      languages = {}
      raw_entries.each do |entry|
        next unless entry.is_a?(Hash) && entry["kind"] == "language"

        languages[entry["id"].to_s] = entry
      end
      raw_entries.each do |entry|
        next unless entry.is_a?(Hash) && entry["kind"] == "language"

        Array(entry["embedded"]).each do |embedded|
          next if languages.key?(embedded.to_s)

          raise DataError,
                "bundle manifest: language `#{entry["id"]}` embeds `#{embedded}`, which is not present " \
                "in the bundle (a bundle must be self-contained)"
        end
      end
    end

    def load_vocabulary!(value)
      reference = value["vocabulary"]
      path_relative = reference.is_a?(Hash) ? reference["path"] : nil
      expected_sha = reference.is_a?(Hash) ? reference["sha256"] : nil
      if path_relative.nil? || path_relative.to_s.empty?
        raise DataError, "bundle manifest: missing `vocabulary.path`"
      end

      path = File.expand_path(path_relative, root)
      unless File.file?(path)
        raise DataMissingError, "bundle vocabulary is missing: #{path}"
      end

      bytes = File.binread(path)
      if expected_sha && !expected_sha.to_s.empty?
        actual = ArtifactVerify.sha256_bytes(bytes)
        if actual != expected_sha
          raise DataChecksumError,
                "#{path}: bundle vocabulary checksum mismatch: expected #{expected_sha}, actual #{actual}"
        end
      end

      parsed = DataSupport.parse_json_object!(bytes.dup.force_encoding(Encoding::UTF_8), path)
      version = parsed["version"]
      if version != value["vocabulary_version"]
        raise DataCompatibilityError,
              "bundle vocabulary_version mismatch: manifest declares #{value["vocabulary_version"]}, " \
              "vocabulary file declares #{version.inspect}"
      end
      [path, expected_sha, bytes, parsed]
    end

    def entry_file_paths(entry)
      declared = entry.files
      defaults = case entry.kind
                 when "language"
                   {
                     "package" => "languages/#{entry.id}/#{entry.id}.package.json",
                     "grammar" => "languages/#{entry.id}/#{entry.id}.parg.json",
                     "semantics" => "languages/#{entry.id}/#{entry.id}.smls.json",
                   }
                 when "theme"
                   { "theme" => "themes/#{entry.id}.smlt.json" }
                 when "formatting"
                   { "formatting" => "formatting/#{entry.id}.smlf.json" }
                 else
                   {}
                 end
      defaults.merge(declared).transform_values { |relative| File.expand_path(relative.to_s, root) }
    end

    def verify_payload!(entry, payload_files, files)
      case entry.kind
      when "language"
        verify_language_payload!(entry, payload_files)
      when "theme"
        text = payload_text(payload_files, "theme", files)
        theme = DataSupport.parse_json_object!(text, files["theme"])
        ArtifactVerify.verify_theme!(theme, expected_id: entry.id, expected_checksum: entry.checksum,
                                     expected_vocabulary_version: @vocabulary_version,
                                     source: files["theme"])
      when "formatting"
        text = payload_text(payload_files, "formatting", files)
        value = DataSupport.parse_json_object!(text, files["formatting"])
        ArtifactVerify.verify_formatting!(value, expected_id: entry.id, expected_checksum: entry.checksum,
                                          source: files["formatting"])
      else
        raise DataError, "bundle entry `#{entry.id}` has unsupported kind #{entry.kind.inspect}"
      end
    end

    def verify_language_payload!(entry, payload_files)
      package_text = payload_text(payload_files, "package", nil)
      semantics_text = payload_text(payload_files, "semantics", nil)
      grammar_text = payload_text(payload_files, "grammar", nil)
      package = DataSupport.parse_json_object!(package_text, "#{entry.id} package")
      semantics = DataSupport.parse_json_object!(semantics_text, "#{entry.id} semantics")
      grammar = DataSupport.parse_json_object!(grammar_text, "#{entry.id} grammar")

      ArtifactVerify.verify_semantics!(semantics, expected_id: entry.id, expected_checksum: entry.checksum,
                                       expected_vocabulary_version: @vocabulary_version,
                                       source: "#{entry.id} semantics")
      ArtifactVerify.verify_grammar!(grammar, expected_checksum: entry.grammar_checksum,
                                     expected_source_hash: entry.source_hash,
                                     source: "#{entry.id} grammar")
      ArtifactVerify.verify_pairing!(semantics, grammar, source: entry.id)
      verify_package!(entry, package)
      verify_compiled_plan!(entry, payload_files)
    end

    def verify_compiled_plan!(entry, payload_files)
      return unless payload_files["compiled"]

      unless entry.file_sha256["compiled"]
        raise DataError,
              "bundle language `#{entry.id}` compiled plan is missing `file_sha256.compiled`"
      end

      text = payload_text(payload_files, "compiled", nil)
      plan = DataSupport.parse_json_object!(text, "#{entry.id} compiled plan")
      CompiledPlan.validate(
        plan, language_id: entry.id,
        grammar_checksum: entry.grammar_checksum,
        semantics_checksum: entry.checksum,
        source_hash: entry.source_hash
      )
    end

    def verify_package!(entry, package)
      if package["id"] && package["id"] != entry.id
        raise DataError, "language `#{entry.id}` package declares id #{package["id"].inspect}"
      end
      if package["version"] && package["version"] != entry.version
        raise DataError,
              "language `#{entry.id}` package declares version #{package["version"]}, bundle has #{entry.version}"
      end
      artifacts = package["artifacts"] || {}
      grammar_checksum = artifacts.dig("grammar", "checksum")
      if entry.grammar_checksum && grammar_checksum && grammar_checksum != entry.grammar_checksum
        raise DataChecksumError,
              "language `#{entry.id}` package grammar checksum #{grammar_checksum} != bundle #{entry.grammar_checksum}"
      end
      semantics_checksum = artifacts.dig("semantics", "checksum")
      if entry.checksum && semantics_checksum && semantics_checksum != entry.checksum
        raise DataChecksumError,
              "language `#{entry.id}` package semantics checksum #{semantics_checksum} != bundle #{entry.checksum}"
      end
    end

    def payload_text(payload_files, role, path)
      file = payload_files[role]
      unless file
        raise DataError, "bundle entry is missing the `#{role}` file"
      end

      text = file["bytes"].dup.force_encoding(Encoding::UTF_8)
      raise DataError, "bundle file `#{role}` #{path} is not valid UTF-8" unless text.valid_encoding?

      text
    end

    def compute_embedded(entry, payload_files = nil)
      direct = embedded_map
      closure = ArtifactVerify.embedded_closure(entry.id, direct)
      return closure unless closure.empty?

      if payload_files && entry.kind == "language"
        semantics = DataSupport.parse_json_object!(
          payload_text(payload_files, "semantics", nil), "#{entry.id} semantics"
        )
        direct = direct.merge(entry.id => ArtifactVerify.direct_embedded_languages(semantics))
        closure = ArtifactVerify.embedded_closure(entry.id, direct)
        return closure unless closure.empty?
      end
      entry.embedded.sort.uniq
    end

    def embedded_map
      @embedded_map ||= begin
        map = {}
        entries.each do |entry|
          next unless entry.language?

          path = File.expand_path(
            entry.files["semantics"] || "languages/#{entry.id}/#{entry.id}.smls.json", root
          )
          next unless File.file?(path)

          begin
            semantics = JSON.parse(File.read(path))
            map[entry.id] = ArtifactVerify.direct_embedded_languages(semantics)
          rescue JSON::ParserError
            map[entry.id] = []
          end
        end
        map
      end
    end

    def default_schema_version(kind)
      case kind
      when "language" then "1.0.0"
      when "theme" then "1.0.0"
      when "formatting" then "1.0.0"
      end
    end

    def missing_error(kind, id, version)
      version_text = version ? " (version #{version})" : ""
      DataMissingError.new(
        "#{kind} `#{id}`#{version_text} is not present in bundle #{manifest_path}; " \
        "run `#{DataSupport.install_command(kind, id)}`"
      )
    end
  end
end
