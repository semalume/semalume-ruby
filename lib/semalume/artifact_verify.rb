# frozen_string_literal: true

require "digest"
require "json"

module Semalume
  # Checksum and schema validation helpers shared by the cache, bundle, and
  # registry code paths. All artifact integrity rules follow the shared data
  # distribution contract v1.
  module ArtifactVerify
    SUPPORTED_SCHEMA_MAJOR = 1
    SUPPORTED_SCHEMA_LABEL = "1.x"

    module_function

    def sha256_bytes(bytes)
      "sha256:#{Digest::SHA256.hexdigest(bytes)}"
    end

    def sha256_file(path)
      sha256_bytes(File.binread(path))
    end

    # Rejects a `schema_version` whose major the runtime does not know,
    # naming both the received version and the supported major.
    def check_schema_major!(kind, got)
      version = begin
        Semver::Version.parse(got)
      rescue DataError
        nil
      end
      return if version && version.major == SUPPORTED_SCHEMA_MAJOR

      raise DataCompatibilityError,
            "#{kind} schema_version #{got.to_s.inspect} is not supported (supported: #{SUPPORTED_SCHEMA_LABEL})"
    end

    def check_optional_schema!(kind, value)
      got = value["schema_version"]
      return if got.nil? || got.to_s.empty?

      check_schema_major!(kind, got)
    end

    # Validates `runtime_compat` ({min inclusive, max exclusive}) against a
    # concrete runtime version, naming both versions on mismatch.
    def check_runtime_compat!(compat, runtime_version:, kind: "semalume.bundle")
      return if compat.nil?

      runtime = begin
        Semver::Version.parse(runtime_version)
      rescue DataError => e
        raise DataCompatibilityError, "#{kind} runtime_compat: invalid runtime version #{runtime_version.inspect}: #{e.message}"
      end
      min_text = compat["min"]
      max_text = compat["max"]
      min = parse_compat_bound(kind, "min", min_text)
      max = parse_compat_bound(kind, "max", max_text)
      below_min = min && runtime < min
      above_max = max && runtime >= max
      return unless below_min || above_max

      range = []
      range << "min #{min_text}" unless min_text.nil? || min_text.to_s.empty?
      range << "max #{max_text} (exclusive)" unless max_text.nil? || max_text.to_s.empty?
      raise DataCompatibilityError,
            "runtime version #{runtime_version} is incompatible with #{kind} runtime_compat " \
            "(#{range.join(", ")}); this runtime is #{runtime_version}"
    end

    def parse_compat_bound(kind, name, text)
      return nil if text.nil? || text.to_s.empty?

      Semver::Version.parse(text)
    rescue DataError => e
      raise DataCompatibilityError, "#{kind} runtime_compat.#{name}: #{e.message}"
    end

    # Verifies a compiled semalume.semantics package and returns its
    # canonical checksum.
    def verify_semantics!(value, expected_id: nil, expected_checksum: nil,
                          expected_grammar_checksum: nil, expected_source_hash: nil,
                          expected_vocabulary_version: nil, source: nil)
      kind = value["kind"]
      unless kind == "semalume.semantics"
        raise DataError, "#{location(source)} expected kind \"semalume.semantics\", got #{kind.inspect}"
      end

      check_optional_schema!("semalume.semantics", value)
      stored = value["checksum"]
      computed = CanonicalJSON.checksum(value)
      if stored != computed
        raise DataChecksumError,
              "#{location(source)} semantics checksum mismatch: stored #{stored.inspect}, computed #{computed}"
      end
      if expected_checksum && computed != expected_checksum
        raise DataChecksumError,
              "#{location(source)} semantics checksum mismatch: expected #{expected_checksum}, computed #{computed}"
      end

      language = value["language"]
      if expected_id && language != expected_id
        raise DataError,
              "#{location(source)} semantics declare language #{language.inspect}, expected #{expected_id.inspect}"
      end

      grammar = value["grammar"] || {}
      grammar_checksum = grammar["checksum"]
      if expected_grammar_checksum && grammar_checksum != expected_grammar_checksum
        raise DataChecksumError,
              "#{location(source)} grammar checksum mismatch: expected #{expected_grammar_checksum}, " \
              "semantics declare #{grammar_checksum.inspect}"
      end

      source_hash = grammar["source_hash"]
      if expected_source_hash && normalize_hash(source_hash) != expected_source_hash
        raise DataChecksumError,
              "#{location(source)} source_hash mismatch: expected #{expected_source_hash}, " \
              "semantics declare #{source_hash.inspect}"
      end

      vocabulary_version = value["vocabulary_version"]
      if expected_vocabulary_version && !vocabulary_version.nil? &&
         vocabulary_version != expected_vocabulary_version
        raise DataCompatibilityError,
              "#{location(source)} vocabulary_version mismatch: artifact declares #{vocabulary_version}, " \
              "expected #{expected_vocabulary_version}"
      end

      computed
    end

    # Verifies a compiled semalume.theme package and returns its canonical
    # checksum.
    def verify_theme!(value, expected_id: nil, expected_checksum: nil,
                      expected_vocabulary_version: nil, source: nil)
      kind = value["kind"]
      unless kind == "semalume.theme"
        raise DataError, "#{location(source)} expected kind \"semalume.theme\", got #{kind.inspect}"
      end

      check_optional_schema!("semalume.theme", value)
      stored = value["checksum"]
      computed = CanonicalJSON.checksum(value)
      if stored != computed
        raise DataChecksumError,
              "#{location(source)} theme checksum mismatch: stored #{stored.inspect}, computed #{computed}"
      end
      if expected_checksum && computed != expected_checksum
        raise DataChecksumError,
              "#{location(source)} theme checksum mismatch: expected #{expected_checksum}, computed #{computed}"
      end

      theme_id = value["id"]
      if expected_id && theme_id != expected_id
        raise DataError,
              "#{location(source)} theme declares id #{theme_id.inspect}, expected #{expected_id.inspect}"
      end

      vocabulary_version = value["vocabulary_version"]
      if expected_vocabulary_version && !vocabulary_version.nil? &&
         vocabulary_version != expected_vocabulary_version
        raise DataCompatibilityError,
              "#{location(source)} vocabulary_version mismatch: theme declares #{vocabulary_version}, " \
              "expected #{expected_vocabulary_version}"
      end

      computed
    end

    # Verifies a compiled semalume.formatting package and returns its
    # canonical checksum.
    def verify_formatting!(value, expected_id: nil, expected_checksum: nil, source: nil)
      kind = value["kind"]
      unless kind == "semalume.formatting"
        raise DataError, "#{location(source)} expected kind \"semalume.formatting\", got #{kind.inspect}"
      end

      check_optional_schema!("semalume.formatting", value)
      computed = CanonicalJSON.checksum(value)
      stored = value["checksum"]
      if stored && stored != computed
        raise DataChecksumError,
              "#{location(source)} formatting checksum mismatch: stored #{stored.inspect}, computed #{computed}"
      end
      if expected_checksum && computed != expected_checksum
        raise DataChecksumError,
              "#{location(source)} formatting checksum mismatch: expected #{expected_checksum}, computed #{computed}"
      end

      language = value["language"]
      if expected_id && language && language != expected_id
        raise DataError,
              "#{location(source)} formatting declares language #{language.inspect}, expected #{expected_id.inspect}"
      end

      computed
    end

    # Verifies a PARG grammar envelope (canonical JSON checksum excludes
    # `checksum` and `byte_checksum`) and returns its canonical checksum.
    def verify_grammar!(value, expected_checksum: nil, expected_source_hash: nil, source: nil)
      stored = value["checksum"]
      computed = CanonicalJSON.checksum(value, excluded: %w[checksum byte_checksum])
      if stored && stored != computed
        raise DataChecksumError,
              "#{location(source)} grammar checksum mismatch: stored #{stored.inspect}, computed #{computed}"
      end
      if stored.nil? && expected_checksum
        raise DataChecksumError,
              "#{location(source)} grammar has no stored checksum; expected #{expected_checksum}"
      end
      if expected_checksum && computed != expected_checksum
        raise DataChecksumError,
              "#{location(source)} grammar checksum mismatch: expected #{expected_checksum}, computed #{computed}"
      end

      source_hash = normalize_hash(value["source_hash"])
      if expected_source_hash && source_hash != expected_source_hash
        raise DataChecksumError,
              "#{location(source)} grammar source_hash mismatch: expected #{expected_source_hash}, " \
              "grammar declares #{source_hash.inspect}"
      end

      computed
    end

    # Verifies the pairing between a semantics package and its grammar: the
    # semantics `grammar.checksum` must be the grammar envelope checksum and
    # the source hashes must agree.
    def verify_pairing!(semantics, grammar, source: nil)
      grammar_ref = semantics["grammar"] || {}
      grammar_checksum = grammar["checksum"]
      declared = grammar_ref["checksum"]
      if declared && grammar_checksum && declared != grammar_checksum
        raise DataChecksumError,
              "#{location(source)} grammar pairing mismatch: semantics declare #{declared}, " \
              "grammar checksum is #{grammar_checksum}"
      end

      declared_source = normalize_hash(grammar_ref["source_hash"])
      grammar_source = normalize_hash(grammar["source_hash"])
      if declared_source && grammar_source && declared_source != grammar_source
        raise DataChecksumError,
              "#{location(source)} source_hash mismatch: semantics declare #{declared_source}, " \
              "grammar declares #{grammar_source}"
      end
      true
    end

    def normalize_hash(value)
      return nil if value.nil? || value.to_s.empty?

      text = value.to_s
      return text if text.start_with?("sha256:")

      hex = text.sub(/\A0x/, "")
      hex.match?(/\A[0-9a-f]{64}\z/) ? "sha256:#{hex}" : text
    end

    def location(source)
      source.nil? || source.to_s.empty? ? "" : "#{source}: "
    end

    # Computes the transitive embedded-language closure for `language_id`
    # from a map of direct embedded ids (sorted ids, excluding itself).
    def embedded_closure(language_id, direct_map)
      out = []
      seen = { language_id => true }
      queue = Array(direct_map[language_id]).dup
      until queue.empty?
        current = queue.shift
        next if seen[current]

        seen[current] = true
        out << current
        queue.concat(Array(direct_map[current]))
      end
      out.sort.uniq
    end

    # Dependency language ids declared by a delegate/literate composition
    # member: root + language for delegating, base + tex for literate.
    def delegate_languages(semantics)
      delegate = semantics.is_a?(Hash) ? semantics["delegate"] : nil
      return [] unless delegate.is_a?(Hash)

      refs = case delegate["kind"]
             when "delegating" then [delegate["root"], delegate["language"]]
             when "literate" then [delegate["base"], delegate["tex"]]
             else []
             end
      refs.filter_map { |ref| ref.is_a?(Hash) ? ref["language"] : nil }
          .reject { |language| language.nil? || language.empty? }
    end

    # Direct embedded language ids declared in a compiled semantics package,
    # including delegate composition dependencies.
    def direct_embedded_languages(semantics)
      embedded = Array(semantics["embedded"]).filter_map do |embed|
        language = embed.is_a?(Hash) ? embed["language"] : nil
        next if language.nil? || language.empty?

        language
      end
      (embedded + delegate_languages(semantics)).uniq.sort
    end
  end
end
