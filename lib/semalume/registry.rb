# frozen_string_literal: true

require "json"

module Semalume
  # `semalume.registry` index (contract §6). Parsing and selection are local;
  # downloading artifacts and the registry index itself is the data manager's
  # job.
  class Registry
    BundleInfo = Struct.new(:bundle_version, :vocabulary_version, :runtime_compat,
                            :checksum, :manifest_url, :tarball_url, :tarball_sha256,
                            keyword_init: true)

    attr_reader :registry_version, :vocabulary_version, :vocabulary, :bundles,
                :artifacts, :mirrors, :base_url, :source

    def self.from_json(text, base_url:, source: "registry")
      from_hash(DataSupport.parse_json_object!(text, source), base_url: base_url, source: source)
    end

    def self.from_hash(value, base_url:, source: "registry")
      raise DataError, "#{source}: expected a JSON object" unless value.is_a?(Hash)

      kind = value["kind"]
      unless kind == "semalume.registry"
        raise DataError, "#{source}: expected kind \"semalume.registry\", got #{kind.inspect}"
      end
      schema = value["schema_version"]
      raise DataError, "#{source}: missing required field `schema_version`" if schema.nil? || schema.to_s.empty?

      ArtifactVerify.check_schema_major!("semalume.registry", schema)
      registry_version = value["registry_version"]
      vocabulary_version = value["vocabulary_version"]
      raise DataError, "#{source}: missing required field `registry_version`" if registry_version.nil? || registry_version.to_s.empty?
      raise DataError, "#{source}: missing required field `vocabulary_version`" if vocabulary_version.nil? || vocabulary_version.to_s.empty?

      vocabulary = value["vocabulary"]
      unless vocabulary.is_a?(Hash) && vocabulary["version"] && vocabulary["url"] && vocabulary["sha256"]
        raise DataError, "#{source}: `vocabulary` must have `version`, `url`, and `sha256`"
      end
      if vocabulary["version"] != vocabulary_version
        raise DataCompatibilityError,
              "#{source}: vocabulary_version mismatch: registry declares #{vocabulary_version}, " \
              "vocabulary entry declares #{vocabulary["version"]}"
      end

      artifacts = Array(value["artifacts"]).each_with_index.map do |entry, index|
        ref = DataRef.from_hash(entry, context: "#{source} artifact #{index}")
        ArtifactVerify.check_optional_schema!("registry #{ref.kind} entry `#{ref.id}`", entry)
        ref
      end

      bundles = Array(value["bundles"]).map do |entry|
        unless entry.is_a?(Hash) && entry["bundle_version"]
          raise DataError, "#{source}: bundle entry must have `bundle_version`"
        end

        BundleInfo.new(
          bundle_version: entry["bundle_version"],
          vocabulary_version: entry["vocabulary_version"],
          runtime_compat: entry["runtime_compat"],
          checksum: entry["checksum"],
          manifest_url: entry["manifest_url"],
          tarball_url: entry["tarball_url"],
          tarball_sha256: entry["tarball_sha256"]
        )
      end

      mirrors = Array(value["mirrors"]).map(&:to_s)

      new(registry_version: registry_version, vocabulary_version: vocabulary_version,
          vocabulary: vocabulary, bundles: bundles, artifacts: artifacts,
          mirrors: mirrors, base_url: base_url, source: source)
    end

    def initialize(registry_version:, vocabulary_version:, vocabulary:, bundles:,
                   artifacts:, mirrors: [], base_url:, source: "registry")
      @registry_version = registry_version
      @vocabulary_version = vocabulary_version
      @vocabulary = vocabulary
      @bundles = bundles
      @artifacts = artifacts
      @mirrors = mirrors
      @base_url = base_url
      @source = source
    end

    def origin
      "registry:#{base_url}"
    end

    def candidates
      artifacts.map(&:to_h).map { |hash| DataRef.new(hash) }
    end

    # Requires at least one compatible bundle when the registry publishes
    # bundles; names both the runtime version and the incompatible range.
    def check_runtime_compat!(runtime_version: Semalume::VERSION)
      return true if bundles.empty?

      failures = []
      bundles.each do |bundle|
        begin
          ArtifactVerify.check_runtime_compat!(bundle.runtime_compat,
                                               runtime_version: runtime_version,
                                               kind: "semalume.bundle")
          return true
        rescue DataCompatibilityError => e
          failures << e.message
        end
      end
      raise DataCompatibilityError,
            "#{failures.first} (no published bundle in registry #{source} supports runtime #{runtime_version})"
    end

    def select_artifact(kind, id, version: nil, constraint: nil)
      matching = artifacts.select { |entry| entry.kind == kind && entry.id == id }
      if matching.empty?
        raise missing_error(kind, id, version)
      end

      if version
        found = matching.find { |entry| entry.version == version.to_s }
        raise missing_error(kind, id, version, matching) unless found

        return found
      end

      if constraint
        best = nil
        best_version = nil
        matching.each do |entry|
          parsed = Semver::Version.parse(entry.version)
          next unless constraint.matches?(parsed)

          if best_version.nil? || parsed > best_version
            best = entry
            best_version = parsed
          end
        end
        raise missing_error(kind, id, constraint.to_s, matching) unless best

        return best
      end

      matching.max_by { |entry| Semver::Version.parse(entry.version) }
    end

    private

    def missing_error(kind, id, version, matching = [])
      version_text = version ? " (version #{version})" : ""
      available = matching.map(&:version).uniq.sort
      suffix = available.empty? ? "" : " (available versions: #{available.join(", ")})"
      DataMissingError.new(
        "#{kind} `#{id}`#{version_text} is not in registry #{source}#{suffix}; " \
        "run `#{DataSupport.install_command(kind, id)}`"
      )
    end
  end
end
