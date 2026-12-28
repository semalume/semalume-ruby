# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"

module Semalume
  # The shared content-addressed Semalume data cache (contract §7).
  #
  # Root resolution order: `$SEMALUME_CACHE` → `$XDG_CACHE_HOME/semalume` →
  # `~/.cache/semalume`. Layout:
  #
  #   <cache>/index.json
  #   <cache>/objects/sha256/<hex>/<name>
  #   <cache>/languages/<id>/<id>.{package,parg,smls}.json
  #   <cache>/themes/<id>.smlt.json
  #   <cache>/formatting/<id>.smlf.json
  #   <cache>/vocabulary.json
  class Cache
    SCHEMA_VERSION = "1.0.0"

    VocabularyRef = Struct.new(:version, :sha256, keyword_init: true)
    ResolvedArtifact = Struct.new(
      :kind, :id, :version, :schema_version, :checksum, :grammar_checksum,
      :source_hash, :embedded, :path, :package_path, :grammar_path,
      :semantics_path, :compiled_path, :theme_path, :formatting_path, :entry,
      keyword_init: true
    )
    VerifyResult = Struct.new(:ok, :errors, :artifact_count, keyword_init: true) do
      def ok?
        ok
      end
    end
    ResolvedCollection = Struct.new(:collection, :resolution, :artifacts, keyword_init: true) do
      def entry(kind, id)
        resolution.entry(kind, id)
      end

      def artifact(kind, id)
        artifacts[[kind, id]]
      end
    end

    # One entry in the cache index (`semalume.cache-index`).
    class Entry
      FIELDS = %w[kind id version schema_version checksum grammar_checksum
                  source_hash embedded path origin files].freeze

      attr_reader :kind, :id, :version, :schema_version, :checksum,
                  :grammar_checksum, :source_hash, :embedded, :path, :origin, :files

      def self.from_hash(hash)
        %w[kind id version checksum path origin].each do |field|
          value = hash[field]
          if value.nil? || value.to_s.empty?
            raise DataError, "cache index entry: missing required field `#{field}`"
          end
        end
        ArtifactVerify.check_optional_schema!("cache #{hash["kind"]} entry `#{hash["id"]}`", hash)
        new(hash)
      end

      def initialize(hash)
        @kind = hash["kind"].to_s
        @id = hash["id"].to_s
        @version = hash["version"].to_s
        @schema_version = hash["schema_version"]
        @checksum = hash["checksum"].to_s
        @grammar_checksum = hash["grammar_checksum"]
        @source_hash = hash["source_hash"]
        @embedded = Array(hash["embedded"]).map(&:to_s)
        @path = hash["path"].to_s
        @origin = hash["origin"].to_s
        @files = hash["files"].is_a?(Hash) ? hash["files"] : {}
      end

      def language?
        kind == "language"
      end

      def key
        [kind, id]
      end

      def sort_key
        [kind, id, version]
      end

      def to_h
        out = {
          "kind" => kind,
          "id" => id,
          "version" => version,
          "checksum" => checksum,
          "path" => path,
          "origin" => origin,
        }
        out["schema_version"] = schema_version if schema_version && !schema_version.to_s.empty?
        out["grammar_checksum"] = grammar_checksum if grammar_checksum
        out["source_hash"] = source_hash if source_hash
        out["embedded"] = embedded.sort.uniq if language?
        out["files"] = files unless files.empty?
        out
      end

      def candidate
        DataRef.new(to_h)
      end
    end

    attr_reader :root

    def self.default_root(env = ENV)
      custom = env["SEMALUME_CACHE"]
      return File.expand_path(custom) if custom && !custom.strip.empty?

      xdg = env["XDG_CACHE_HOME"]
      return File.expand_path(File.join(xdg, "semalume")) if xdg && !xdg.strip.empty?

      home = env["HOME"]
      home = Dir.home if (home.nil? || home.strip.empty?) && ENV.equal?(env)
      if home.nil? || home.strip.empty?
        raise DataError, "cannot determine Semalume cache root (set SEMALUME_CACHE, XDG_CACHE_HOME, or HOME)"
      end

      File.expand_path(File.join(home, ".cache", "semalume"))
    end

    def initialize(root = nil)
      @root = File.expand_path((root || self.class.default_root).to_s)
      @index = nil
    end

    def index_path
      File.join(root, "index.json")
    end

    def lock_path
      File.join(root, ".lock")
    end

    def index_exists?
      File.file?(index_path)
    end

    # Raw index hash; creates an in-memory empty index when none exists.
    def index
      @index ||= load_index_from_disk
    end

    def artifacts
      index["artifacts"].map { |hash| Entry.new(hash) }
    end

    def entries
      artifacts
    end

    def vocabulary
      index["vocabulary"]
    end

    def vocabulary_version
      vocab = index["vocabulary"]
      vocab.is_a?(Hash) ? vocab["version"] : nil
    end

    def reload_index!
      @index = load_index_from_disk
    end

    def candidates
      entries = artifacts
      direct_map = {}
      entries.each do |entry|
        next unless entry.language?

        direct_map[entry.id] = direct_embedded_from_cache(entry)
      end
      entries.map do |entry|
        embedded = entry.embedded.sort.uniq
        if entry.language?
          computed = ArtifactVerify.embedded_closure(entry.id, direct_map)
          embedded = computed unless computed.empty?
        end
        DataRef.new(entry.to_h.merge("embedded" => embedded))
      end
    end

    # --- mutation -----------------------------------------------------------

    # Runs the block under the cache lock with a freshly loaded index and
    # writes the index afterwards.
    def mutate
      FileUtils.mkdir_p(root)
      File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |lock|
        lock.flock(File::LOCK_EX)
        reload_index!
        result = yield
        write_index!
        result
      ensure
        lock.flock(File::LOCK_UN)
      end
    end

    # Installs/verifies the shared vocabulary. Raises on version or checksum
    # mismatch naming both versions.
    def install_vocabulary(version:, bytes:, sha256: nil, origin: nil)
      actual = ArtifactVerify.sha256_bytes(bytes)
      if sha256 && sha256.to_s != actual
        raise DataChecksumError,
              "vocabulary checksum mismatch: expected #{sha256}, actual #{actual}"
      end
      parsed = DataSupport.parse_json_object!(bytes.dup.force_encoding(Encoding::UTF_8),
                                              "vocabulary.json")
      declared_version = parsed["version"]
      if declared_version != version
        raise DataCompatibilityError,
              "vocabulary version mismatch: expected #{version}, vocabulary file declares #{declared_version.inspect}"
      end

      mutate do
        existing = @index["vocabulary"]
        vocab_file = File.join(root, "vocabulary.json")
        if existing.is_a?(Hash)
          existing_version = existing["version"]
          existing_sha = existing["sha256"]
          if existing_version != version
            raise DataCompatibilityError,
                  "vocabulary_version mismatch: cache has #{existing_version}, source requires #{version}"
          end
          if existing_sha && existing_sha != actual
            raise DataChecksumError,
                  "vocabulary checksum mismatch: cache has #{existing_sha}, source provides #{actual}"
          end
          current_ok = File.file?(vocab_file) && File.binread(vocab_file) == bytes
          unless current_ok
            atomic_write(vocab_file, bytes)
          end
        else
          if File.file?(vocab_file)
            existing_bytes = File.binread(vocab_file)
            existing_parsed = begin
              JSON.parse(existing_bytes)
            rescue JSON::ParserError
              nil
            end
            if existing_parsed.is_a?(Hash) && existing_parsed["version"] != version
              raise DataCompatibilityError,
                    "vocabulary_version mismatch: cache has #{existing_parsed["version"]}, source requires #{version}"
            end
            unless existing_bytes == bytes
              existing_sha = ArtifactVerify.sha256_bytes(existing_bytes)
              if existing_sha != actual
                raise DataChecksumError,
                      "vocabulary checksum mismatch: cache has #{existing_sha}, source provides #{actual}"
              end
            end
          else
            atomic_write(vocab_file, bytes)
          end
        end
        @index["vocabulary"] = { "version" => version, "sha256" => actual }
        origin
      end
    end

    # Installs a verified artifact payload:
    # { "kind", "id", "version", "schema_version", "checksum",
    #   "grammar_checksum", "source_hash", "embedded",
    #   "files" => { role => { "bytes" => ..., "name" => ... } },
    #   "origin" => ... }
    def install_payload(payload)
      kind = payload["kind"].to_s
      id = payload["id"].to_s
      version = payload["version"].to_s
      files = payload["files"] || {}
      unless %w[language theme formatting].include?(kind)
        raise DataError, "unsupported artifact kind #{kind.inspect}"
      end

      mutate do
        expected_vocab = vocabulary_version
        embedded = verify_payload!(payload, files, expected_vocab)

        stored_files = {}
        files.each do |role, file|
          next unless installable_roles(kind).include?(role)

          name = canonical_basename(kind, id, role)
          blob = store_blob(name, file["bytes"] || file[:bytes])
          stored_files[role] = blob
        end

        materialize!(kind, id, files)

        entry = build_entry(payload, embedded, stored_files)
        @index["artifacts"] = @index["artifacts"].reject do |existing|
          existing["kind"] == kind && existing["id"] == id
        end
        @index["artifacts"] << entry
        @index["artifacts"].sort_by! { |existing| [existing["kind"], existing["id"]] }
        Entry.new(entry)
      end
    end

    # --- resolution ---------------------------------------------------------

    def resolve(kind, id, version: nil)
      entry = select_entry(kind, id, version)
      verify_and_build(kind, entry)
    end

    def resolve_language(id, version: nil)
      resolve("language", id, version: version)
    end

    def resolve_theme(id, version: nil)
      resolve("theme", id, version: version)
    end

    def resolve_formatting(id, version: nil)
      resolve("formatting", id, version: version)
    end

    def resolve_collection(collection, lockfile: nil, context: nil)
      candidates = self.candidates
      resolution = collection.resolve(candidates, context: context || collection.path)
      collection.verify_lock(lockfile, resolution) if lockfile

      resolved = {}
      resolution.entries.each do |ref|
        artifact = resolve(ref.kind, ref.id, version: ref.version)
        verify_pin!(ref, artifact)
        resolved[[ref.kind, ref.id]] = artifact
      end
      ResolvedCollection.new(collection: collection, resolution: resolution, artifacts: resolved)
    end

    # --- housekeeping -------------------------------------------------------

    def verify
      errors = []
      verify_vocabulary(errors)
      entries_sorted = artifacts.sort_by(&:sort_key)
      entries_sorted.each do |entry|
        begin
          verify_and_build(entry.kind, entry)
        rescue DataError => e
          errors << "#{entry.kind} `#{entry.id}` #{entry.version}: #{e.message}"
        end
      end
      VerifyResult.new(ok: errors.empty?, errors: errors, artifact_count: entries_sorted.length)
    end

    def remove(id, kind: nil)
      mutate do
        matches = @index["artifacts"].select do |entry|
          entry["id"] == id && (kind.nil? || entry["kind"] == kind)
        end
        if matches.empty?
          spec = kind ? "#{kind}:#{id}" : id
          raise DataMissingError, "artifact `#{spec}` is not installed in cache #{root}"
        end

        matches.each { |entry| remove_materialized!(entry) }
        removed = matches.map { |entry| Entry.new(entry) }
        @index["artifacts"] = @index["artifacts"].reject do |entry|
          entry["id"] == id && (kind.nil? || entry["kind"] == kind)
        end
        removed
      end
    end

    def gc
      unless index_exists?
        return remove_unreferenced_objects({})
      end

      mutate do
        referenced = {}
        @index["artifacts"].each do |entry|
          files = entry["files"]
          next unless files.is_a?(Hash)

          files.each_value do |file|
            next unless file.is_a?(Hash) && file["path"]

            referenced[normalize_relative(file["path"])] = true
          end
        end

        remove_unreferenced_objects(referenced)
      end
    end

    def vocabulary_path(verify: true)
      path = File.join(root, "vocabulary.json")
      unless File.file?(path)
        raise DataMissingError,
              "cache vocabulary is missing: #{path}; run `semalume data fetch --collection <file>` " \
              "or `semalume data install <id>` to populate the cache"
      end
      return path unless verify

      declared = index["vocabulary"]
      bytes = File.binread(path)
      actual = ArtifactVerify.sha256_bytes(bytes)
      if declared.is_a?(Hash)
        expected = declared["sha256"]
        if expected && expected != actual
          raise DataChecksumError,
                "cache vocabulary checksum mismatch: index declares #{expected}, file is #{actual}"
        end
      end
      parsed = DataSupport.parse_json_object!(bytes.dup.force_encoding(Encoding::UTF_8), path)
      if declared.is_a?(Hash) && parsed["version"] != declared["version"]
        raise DataCompatibilityError,
              "cache vocabulary version mismatch: index declares #{declared["version"]}, " \
              "file declares #{parsed["version"].inspect}"
      end
      path
    end

    private

    def remove_unreferenced_objects(referenced)
      removed = []
      objects_root = File.join(root, "objects", "sha256")
      if File.directory?(objects_root)
        Dir.glob(File.join(objects_root, "*", "*")).sort.each do |path|
          next unless File.file?(path)

          relative = normalize_relative(path.delete_prefix("#{root}/"))
          next if referenced[relative]

          File.delete(path)
          removed << relative
        end
        Dir.glob(File.join(objects_root, "*")).sort.each do |dir|
          next unless File.directory?(dir)

          Dir.rmdir(dir) if Dir.empty?(dir)
        end
        Dir.rmdir(objects_root) if Dir.empty?(objects_root)
      end
      removed
    end

    def load_index_from_disk
      default = {
        "kind" => "semalume.cache-index",
        "schema_version" => SCHEMA_VERSION,
        "vocabulary" => nil,
        "artifacts" => [],
      }
      return default unless File.file?(index_path)

      value = DataSupport.read_json_object!(index_path)
      kind = value["kind"]
      unless kind == "semalume.cache-index"
        raise DataError, "#{index_path}: expected kind \"semalume.cache-index\", got #{kind.inspect}"
      end
      schema = value["schema_version"]
      raise DataError, "#{index_path}: missing required field `schema_version`" if schema.nil? || schema.to_s.empty?

      ArtifactVerify.check_schema_major!("semalume.cache-index", schema)
      value["artifacts"] = Array(value["artifacts"])
      value["vocabulary"] ||= nil
      value["artifacts"].each { |entry| Entry.from_hash(entry) }
      value
    end

    def write_index!
      @index["kind"] = "semalume.cache-index"
      @index["schema_version"] = SCHEMA_VERSION
      @index["artifacts"] = Array(@index["artifacts"]).sort_by { |entry| [entry["kind"].to_s, entry["id"].to_s] }
      atomic_write(index_path, CanonicalJSON.pretty(@index))
    end

    def atomic_write(path, bytes)
      dir = File.dirname(path)
      FileUtils.mkdir_p(dir)
      temp = File.join(dir, ".#{File.basename(path)}.tmp.#{Process.pid}.#{rand(1_000_000)}")
      File.open(temp, "wb") do |file|
        file.write(bytes)
        file.flush
        begin
          file.fsync
        rescue StandardError
          nil
        end
      end
      File.rename(temp, path)
      path
    rescue StandardError
      begin
        File.delete(temp) if temp && File.exist?(temp)
      rescue StandardError
        nil
      end
      raise
    end

    def store_blob(name, bytes)
      hex = Digest::SHA256.hexdigest(bytes)
      relative = "objects/sha256/#{hex}/#{name}"
      full = File.join(root, relative)
      unless File.file?(full) && File.binread(full) == bytes
        atomic_write(full, bytes)
      end
      { "path" => relative, "sha256" => "sha256:#{hex}" }
    end

    def required_roles(kind)
      case kind
      when "language" then %w[package grammar semantics]
      when "theme" then %w[theme]
      when "formatting" then %w[formatting]
      else []
      end
    end

    def optional_roles(kind)
      case kind
      when "language" then %w[compiled]
      else []
      end
    end

    def installable_roles(kind)
      required_roles(kind) + optional_roles(kind)
    end

    def canonical_basename(kind, id, role)
      case kind
      when "language"
        {
          "package" => "#{id}.package.json",
          "grammar" => "#{id}.parg.json",
          "semantics" => "#{id}.smls.json",
          "compiled" => "#{id}.compiled.json",
        }.fetch(role) { "#{id}.#{role}.json" }
      when "theme" then "#{id}.smlt.json"
      when "formatting" then "#{id}.smlf.json"
      else "#{id}.#{role}.json"
      end
    end

    def materialized_relative(kind, id, role)
      case kind
      when "language"
        {
          "package" => "languages/#{id}/#{id}.package.json",
          "grammar" => "languages/#{id}/#{id}.parg.json",
          "semantics" => "languages/#{id}/#{id}.smls.json",
          "compiled" => "languages/#{id}/#{id}.compiled.json",
        }.fetch(role) { "languages/#{id}/#{id}.#{role}.json" }
      when "theme" then "themes/#{id}.smlt.json"
      when "formatting" then "formatting/#{id}.smlf.json"
      end
    end

    def materialize!(kind, id, files)
      installable_roles(kind).each do |role|
        file = files[role]
        relative = materialized_relative(kind, id, role)
        unless file
          materialized = File.join(root, relative)
          File.delete(materialized) if File.file?(materialized)
          next
        end

        bytes = file["bytes"] || file[:bytes]
        atomic_write(File.join(root, relative), bytes)
      end
    end

    def build_entry(payload, embedded, stored_files)
      kind = payload["kind"].to_s
      id = payload["id"].to_s
      entry = {
        "kind" => kind,
        "id" => id,
        "version" => payload["version"].to_s,
        "schema_version" => (payload["schema_version"] || SCHEMA_VERSION).to_s,
        "checksum" => payload["checksum"].to_s,
        "path" => (kind == "language" ? "languages/#{id}" : materialized_relative(kind, id, kind == "theme" ? "theme" : "formatting")),
        "origin" => payload["origin"] || "local",
        "files" => stored_files,
      }
      if kind == "language"
        entry["grammar_checksum"] = payload["grammar_checksum"] if payload["grammar_checksum"]
        entry["source_hash"] = payload["source_hash"] if payload["source_hash"]
        entry["embedded"] = embedded.sort.uniq
      end
      entry
    end

    def verify_payload!(payload, files, expected_vocab)
      kind = payload["kind"].to_s
      id = payload["id"].to_s
      checksum = payload["checksum"]

      required_roles(kind).each do |role|
        file = files[role]
        raise DataError, "#{kind} `#{id}` payload is missing the `#{role}` file" unless file
      end

      case kind
      when "language"
        package = parse_payload_json(files["package"], "#{id} package")
        semantics = parse_payload_json(files["semantics"], "#{id} semantics")
        grammar = parse_payload_json(files["grammar"], "#{id} grammar")
        ArtifactVerify.verify_semantics!(
          semantics, expected_id: id, expected_checksum: checksum,
          expected_grammar_checksum: payload["grammar_checksum"],
          expected_source_hash: payload["source_hash"],
          expected_vocabulary_version: expected_vocab,
          source: "#{id} semantics"
        )
        ArtifactVerify.verify_grammar!(
          grammar, expected_checksum: payload["grammar_checksum"],
          expected_source_hash: payload["source_hash"], source: "#{id} grammar"
        )
        ArtifactVerify.verify_pairing!(semantics, grammar, source: id)
        verify_package_hash!(id, payload["version"], package, checksum, payload["grammar_checksum"])
        if files["compiled"]
          plan = parse_payload_json(files["compiled"], "#{id} compiled plan")
          CompiledPlan.validate(
            plan, language_id: id,
            grammar_checksum: payload["grammar_checksum"],
            semantics_checksum: checksum,
            source_hash: payload["source_hash"]
          )
        end
        embedded = Array(payload["embedded"]).map(&:to_s).sort.uniq
        if embedded.empty?
          direct = {}
          artifacts.each do |entry|
            next unless entry.language?

            direct[entry.id] = direct_embedded_from_cache(entry)
          end
          direct[id] = ArtifactVerify.direct_embedded_languages(semantics)
          embedded = ArtifactVerify.embedded_closure(id, direct)
        end
        embedded
      when "theme"
        theme = parse_payload_json(files["theme"], "#{id} theme")
        ArtifactVerify.verify_theme!(
          theme, expected_id: id, expected_checksum: checksum,
          expected_vocabulary_version: expected_vocab, source: "#{id} theme"
        )
        []
      when "formatting"
        formatting = parse_payload_json(files["formatting"], "#{id} formatting")
        ArtifactVerify.verify_formatting!(
          formatting, expected_id: id, expected_checksum: checksum, source: "#{id} formatting"
        )
        []
      end
    end

    def verify_package_hash!(id, version, package, checksum, grammar_checksum)
      if package["id"] && package["id"] != id
        raise DataError, "language `#{id}` package declares id #{package["id"].inspect}"
      end
      if package["version"] && version && package["version"] != version
        raise DataError,
              "language `#{id}` package declares version #{package["version"]}, expected #{version}"
      end
      artifacts = package["artifacts"] || {}
      semantics_checksum = artifacts.dig("semantics", "checksum")
      if semantics_checksum && semantics_checksum != checksum
        raise DataChecksumError,
              "language `#{id}` package semantics checksum #{semantics_checksum} != #{checksum}"
      end
      grammar_checksum_field = artifacts.dig("grammar", "checksum")
      if grammar_checksum && grammar_checksum_field && grammar_checksum_field != grammar_checksum
        raise DataChecksumError,
              "language `#{id}` package grammar checksum #{grammar_checksum_field} != #{grammar_checksum}"
      end
    end

    def parse_payload_json(file, source)
      bytes = file["bytes"] || file[:bytes]
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      raise DataError, "#{source}: not valid UTF-8" unless text.valid_encoding?

      DataSupport.parse_json_object!(text, source)
    end

    def select_entry(kind, id, version)
      matching = entries.select { |entry| entry.kind == kind && entry.id == id }
      if matching.empty?
        raise missing_error(kind, id, version)
      end

      if version
        found = matching.find { |entry| entry.version == version.to_s }
        raise missing_error(kind, id, version, matching) unless found

        return found
      end

      matching.max_by do |entry|
        begin
          Semver::Version.parse(entry.version)
        rescue DataError => e
          raise DataError, "cache index: #{kind} `#{id}` has invalid version #{entry.version.inspect}: #{e.message}"
        end
      end
    end

    def missing_error(kind, id, version, matching = [])
      version_text = version ? " (version #{version})" : ""
      available = matching.map(&:version).uniq.sort
      suffix = available.empty? ? "" : " (installed versions: #{available.join(", ")})"
      DataMissingError.new(
        "#{kind} `#{id}`#{version_text} is not installed in the Semalume cache at #{root}#{suffix}; " \
        "run `#{DataSupport.install_command(kind, id)}`"
      )
    end

    def verify_and_build(kind, entry)
      case kind
      when "language" then verify_language_entry(entry)
      when "theme" then verify_theme_entry(entry)
      when "formatting" then verify_formatting_entry(entry)
      else
        raise DataError, "cache index: unsupported artifact kind #{kind.inspect} for `#{entry.id}`"
      end
    end

    def read_materialized(entry, role)
      relative = materialized_relative(entry.kind, entry.id, role)
      full = File.join(root, relative)
      unless File.file?(full)
        raise DataMissingError,
              "#{entry.kind} `#{entry.id}` is missing cached file #{relative}; run `semalume data verify` " \
              "or `#{DataSupport.install_command(entry.kind, entry.id)}`"
      end

      bytes = File.binread(full)
      file_ref = entry.files[role]
      if file_ref.is_a?(Hash)
        expected_sha = file_ref["sha256"]
        if expected_sha
          actual = ArtifactVerify.sha256_bytes(bytes)
          if actual != expected_sha
            raise DataChecksumError,
                  "#{relative}: cached file checksum mismatch: index declares #{expected_sha}, file is #{actual}"
          end
        end
        verify_blob!(entry, role, file_ref)
      end
      [full, bytes]
    end

    def verify_blob!(entry, role, file_ref)
      relative = file_ref["path"]
      return unless relative

      full = File.join(root, relative)
      unless File.file?(full)
        raise DataMissingError,
              "#{entry.kind} `#{entry.id}` is missing object blob #{relative}; run `semalume data verify` " \
              "or `#{DataSupport.install_command(entry.kind, entry.id)}`"
      end

      actual = ArtifactVerify.sha256_bytes(File.binread(full))
      expected = file_ref["sha256"]
      if expected && actual != expected
        raise DataChecksumError,
              "#{relative}: object blob checksum mismatch: expected #{expected}, actual #{actual}"
      end
      if (match = relative.match(%r{\A(?:\./)?objects/sha256/([0-9a-f]{64})/}))
        expected_from_path = "sha256:#{match[1]}"
        if actual != expected_from_path
          raise DataChecksumError,
                "#{relative}: object blob checksum mismatch: path names #{expected_from_path}, actual #{actual}"
        end
      end
    end

    def verify_language_entry(entry)
      _package_path, package_bytes = read_materialized(entry, "package")
      grammar_path, grammar_bytes = read_materialized(entry, "grammar")
      semantics_path, semantics_bytes = read_materialized(entry, "semantics")
      package = parse_cached_json(package_bytes, "#{entry.id} package")
      semantics = parse_cached_json(semantics_bytes, "#{entry.id} semantics")
      grammar = parse_cached_json(grammar_bytes, "#{entry.id} grammar")

      ArtifactVerify.verify_semantics!(
        semantics, expected_id: entry.id, expected_checksum: entry.checksum,
        expected_grammar_checksum: entry.grammar_checksum,
        expected_source_hash: entry.source_hash,
        expected_vocabulary_version: vocabulary_version,
        source: "cache language `#{entry.id}`"
      )
      ArtifactVerify.verify_grammar!(
        grammar, expected_checksum: entry.grammar_checksum,
        expected_source_hash: entry.source_hash,
        source: "cache language `#{entry.id}` grammar"
      )
      ArtifactVerify.verify_pairing!(semantics, grammar, source: "cache language `#{entry.id}`")
      verify_package_hash!(entry.id, entry.version, package, entry.checksum, entry.grammar_checksum)

      embedded = entry.embedded.sort.uniq
      embedded = ArtifactVerify.direct_embedded_languages(semantics) if embedded.empty?
      directory = File.join(root, entry.path.empty? ? "languages/#{entry.id}" : entry.path)
      compiled_path = verify_compiled_entry(entry, semantics_checksum: entry.checksum)
      ResolvedArtifact.new(
        kind: "language", id: entry.id, version: entry.version,
        schema_version: entry.schema_version, checksum: entry.checksum,
        grammar_checksum: entry.grammar_checksum, source_hash: entry.source_hash,
        embedded: embedded, path: directory,
        package_path: File.join(directory, "#{entry.id}.package.json"),
        grammar_path: grammar_path, semantics_path: semantics_path,
        compiled_path: compiled_path,
        entry: entry
      )
    end

    def verify_compiled_entry(entry, semantics_checksum:)
      return nil unless entry.files["compiled"]

      path, bytes = read_materialized(entry, "compiled")
      plan = parse_cached_json(bytes, "cache language `#{entry.id}` compiled plan")
      CompiledPlan.validate(
        plan, language_id: entry.id,
        grammar_checksum: entry.grammar_checksum,
        semantics_checksum: semantics_checksum,
        source_hash: entry.source_hash
      )
      path
    end

    def verify_theme_entry(entry)
      path, bytes = read_materialized(entry, "theme")
      value = parse_cached_json(bytes, "cache theme `#{entry.id}`")
      ArtifactVerify.verify_theme!(
        value, expected_id: entry.id, expected_checksum: entry.checksum,
        expected_vocabulary_version: vocabulary_version,
        source: "cache theme `#{entry.id}`"
      )
      ResolvedArtifact.new(
        kind: "theme", id: entry.id, version: entry.version,
        schema_version: entry.schema_version, checksum: entry.checksum,
        embedded: [], path: path, theme_path: path, entry: entry
      )
    end

    def verify_formatting_entry(entry)
      path, bytes = read_materialized(entry, "formatting")
      value = parse_cached_json(bytes, "cache formatting `#{entry.id}`")
      ArtifactVerify.verify_formatting!(
        value, expected_id: entry.id, expected_checksum: entry.checksum,
        source: "cache formatting `#{entry.id}`"
      )
      ResolvedArtifact.new(
        kind: "formatting", id: entry.id, version: entry.version,
        schema_version: entry.schema_version, checksum: entry.checksum,
        embedded: [], path: path, formatting_path: path, entry: entry
      )
    end

    def parse_cached_json(bytes, source)
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      raise DataError, "#{source}: not valid UTF-8" unless text.valid_encoding?

      DataSupport.parse_json_object!(text, source)
    end

    def verify_pin!(ref, artifact)
      if ref.checksum != artifact.checksum
        raise DataChecksumError,
              "#{ref.kind} `#{ref.id}` checksum mismatch: resolved pin #{ref.checksum}, cache has #{artifact.checksum}"
      end
      return unless ref.kind == "language"

      if ref.grammar_checksum && artifact.grammar_checksum &&
         ref.grammar_checksum != artifact.grammar_checksum
        raise DataChecksumError,
              "#{ref.kind} `#{ref.id}` grammar_checksum mismatch: pin #{ref.grammar_checksum}, " \
              "cache has #{artifact.grammar_checksum}"
      end
      if ref.source_hash && artifact.source_hash && ref.source_hash != artifact.source_hash
        raise DataChecksumError,
              "#{ref.kind} `#{ref.id}` source_hash mismatch: pin #{ref.source_hash}, cache has #{artifact.source_hash}"
      end
    end

    def verify_vocabulary(errors)
      return unless index_exists?

      vocab = index["vocabulary"]
      if vocab.nil?
        errors << "cache index: missing `vocabulary`"
        return
      end

      path = File.join(root, "vocabulary.json")
      unless File.file?(path)
        errors << "vocabulary: missing #{path}"
        return
      end
      bytes = File.binread(path)
      actual = ArtifactVerify.sha256_bytes(bytes)
      if vocab["sha256"] && vocab["sha256"] != actual
        errors << "vocabulary: checksum mismatch: index declares #{vocab["sha256"]}, file is #{actual}"
        return
      end
      parsed = begin
        DataSupport.parse_json_object!(bytes.dup.force_encoding(Encoding::UTF_8), path)
      rescue DataError => e
        errors << "vocabulary: #{e.message}"
        return
      end
      return if parsed["version"] == vocab["version"]

      errors << "vocabulary: version mismatch: index declares #{vocab["version"]}, file declares #{parsed["version"].inspect}"
    end

    def direct_embedded_from_cache(entry)
      relative = materialized_relative("language", entry.id, "semantics")
      full = File.join(root, relative)
      return [] unless File.file?(full)

      begin
        semantics = JSON.parse(File.read(full))
        ArtifactVerify.direct_embedded_languages(semantics)
      rescue JSON::ParserError
        []
      end
    end

    def remove_materialized!(entry)
      kind = entry["kind"]
      id = entry["id"]
      case kind
      when "language"
        dir = File.join(root, entry["path"].to_s.empty? ? "languages/#{id}" : entry["path"].to_s)
        installable_roles("language").each do |role|
          file = File.join(root, materialized_relative("language", id, role))
          File.delete(file) if File.file?(file)
        end
        Dir.rmdir(dir) if File.directory?(dir) && Dir.empty?(dir)
      when "theme"
        rel = entry["path"].to_s.end_with?(".json") ? entry["path"].to_s : "themes/#{id}.smlt.json"
        file = File.join(root, rel)
        File.delete(file) if File.file?(file)
      when "formatting"
        rel = entry["path"].to_s.end_with?(".json") ? entry["path"].to_s : "formatting/#{id}.smlf.json"
        file = File.join(root, rel)
        File.delete(file) if File.file?(file)
      end
    end

    def normalize_relative(path)
      value = path.to_s.sub(%r{\A\./}, "")
      segments = value.split("/")
      if value.empty? || value.start_with?("/") || value.include?("\\") ||
         segments.any? { |segment| segment.empty? || segment == "." || segment == ".." }
        raise DataError, "invalid relative path: #{path.inspect}"
      end
      value
    end
  end
end
