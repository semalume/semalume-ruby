# frozen_string_literal: true

require "fileutils"
require "json"

module Semalume
  # Shared artifact reference (contract §2) used by bundle, registry,
  # lockfile, and cache index entries.
  class DataRef
    LOCK_FIELDS = %w[kind id version schema_version checksum grammar_checksum
                     source_hash embedded].freeze
    FIELD_KEYS = %w[kind id version schema_version checksum grammar_checksum
                    source_hash embedded files file_sha256 urls provenance license].freeze

    attr_reader :kind, :id, :version, :schema_version, :checksum, :grammar_checksum,
                :source_hash, :embedded, :files, :file_sha256, :urls, :provenance, :license

    def self.from_hash(hash, context: "artifact ref", require_checksum: true)
      raise DataError, "#{context}: expected an object" unless hash.is_a?(Hash)

      %w[kind id version].each do |field|
        value = hash[field]
        raise DataError, "#{context}: missing required field `#{field}`" if value.nil? || value.to_s.empty?
      end
      if require_checksum && (hash["checksum"].nil? || hash["checksum"].to_s.empty?)
        raise DataError, "#{context}: missing required field `checksum`"
      end
      unless hash["embedded"].nil? || hash["embedded"].is_a?(Array)
        raise DataError, "#{context}: `embedded` must be an array"
      end
      %w[files file_sha256 urls].each do |field|
        unless hash[field].nil? || hash[field].is_a?(Hash)
          raise DataError, "#{context}: `#{field}` must be an object"
        end
      end

      new(hash)
    end

    def initialize(hash)
      @raw = hash
      @kind = hash["kind"].to_s
      @id = hash["id"].to_s
      @version = hash["version"].to_s
      @schema_version = hash["schema_version"]
      @checksum = hash["checksum"].to_s
      @grammar_checksum = hash["grammar_checksum"]
      @source_hash = hash["source_hash"]
      @embedded = Array(hash["embedded"]).map(&:to_s)
      @files = hash["files"].is_a?(Hash) ? hash["files"] : {}
      @file_sha256 = hash["file_sha256"].is_a?(Hash) ? hash["file_sha256"] : {}
      @urls = hash["urls"].is_a?(Hash) ? hash["urls"] : {}
      @provenance = hash["provenance"]
      @license = hash["license"]
    end

    def key
      [kind, id]
    end

    def sort_key
      [kind, id, version]
    end

    def language?
      kind == "language"
    end

    def to_h
      out = {}
      FIELD_KEYS.each do |field|
        value = public_send(field.to_sym)
        next if value.nil?

        if %w[files file_sha256 urls].include?(field)
          out[field] = value unless value.empty?
        elsif field == "embedded"
          out[field] = value.sort.uniq unless value.empty?
        else
          out[field] = value
        end
      end
      out
    end

    # Pinned lockfile entry shape (contract §5): omits files/urls/
    # file_sha256/provenance/license.
    def to_lock_h
      out = {
        "kind" => kind,
        "id" => id,
        "version" => version,
        "checksum" => checksum,
      }
      out["schema_version"] = schema_version if schema_version && !schema_version.to_s.empty?
      if language?
        out["grammar_checksum"] = grammar_checksum if grammar_checksum
        out["source_hash"] = source_hash if source_hash
        out["embedded"] = embedded.sort.uniq
      end
      out
    end

    def with_fields(overrides)
      merged = @raw.merge(overrides)
      self.class.new(merged)
    end
  end

  # Result of resolving a collection against an available candidate set.
  class CollectionResolution
    attr_reader :entries

    def initialize(entries)
      @entries = entries.sort_by(&:key)
    end

    def entry(kind, id)
      @entries.find { |entry| entry.kind == kind && entry.id == id }
    end

    def entries_hash
      @entries.to_h { |entry| [entry.key, entry] }
    end

    def language_ids
      @entries.select(&:language?).map(&:id)
    end
  end

  # `semalume.collection` manifest (contract §4).
  class Collection
    Requirement = Struct.new(:id, :version, :constraint, keyword_init: true)

    attr_reader :id, :version, :title, :description, :languages, :themes,
                :formatting, :aliases, :include_embedded, :path

    def self.load(path)
      path = File.expand_path(path)
      value = DataSupport.read_json_object!(path)
      collection = from_hash(value)
      collection.instance_variable_set(:@path, path)
      collection
    end

    def self.from_json(text, source: "collection")
      from_hash(DataSupport.parse_json_object!(text, source))
    end

    def self.from_hash(value)
      raise DataError, "collection: expected a JSON object" unless value.is_a?(Hash)

      kind = value["kind"]
      unless kind == "semalume.collection"
        raise DataError, "expected kind \"semalume.collection\", got #{kind.inspect}"
      end
      schema = value["schema_version"]
      raise DataError, "collection: missing required field `schema_version`" if schema.nil? || schema.to_s.empty?

      ArtifactVerify.check_schema_major!("semalume.collection", schema)
      id = value["id"]
      version = value["version"]
      raise DataError, "collection: missing required field `id`" if id.nil? || id.to_s.empty?
      raise DataError, "collection: missing required field `version`" if version.nil? || version.to_s.empty?

      Semver::Version.parse(version) # validate 3-part version

      languages = parse_requirements(value["languages"], "language")
      themes = parse_requirements(value["themes"], "theme")
      formatting = parse_requirements(value["formatting"], "formatting")
      if [languages, themes, formatting].all?(&:empty?)
        raise DataError,
              "collection `#{id}`: must require at least one of languages, themes, or formatting"
      end

      aliases = value["aliases"].is_a?(Hash) ? value["aliases"].transform_values(&:to_s) : {}
      include_embedded = value.key?("include_embedded") ? value["include_embedded"] == true : true

      new(id: id.to_s, version: version.to_s, title: value["title"],
          description: value["description"], languages: languages, themes: themes,
          formatting: formatting, aliases: aliases, include_embedded: include_embedded)
    end

    def self.parse_requirements(list, kind)
      Array(list).map do |item|
        unless item.is_a?(Hash) && item["id"] && item["version"]
          raise DataError, "#{kind} requirement: expected {id, version}"
        end

        raw = item["version"].to_s.strip
        constraint = begin
          Semver::Constraint.parse(raw)
        rescue DataError => e
          raise DataError, "invalid version constraint for #{kind} `#{item["id"]}`: #{e.message}"
        end
        Requirement.new(id: item["id"].to_s, version: raw, constraint: constraint)
      end
    end
    private_class_method :parse_requirements

    def initialize(id:, version:, languages:, themes:, formatting:, aliases: {},
                   include_embedded: true, title: nil, description: nil, path: nil)
      @id = id
      @version = version
      @title = title
      @description = description
      @languages = languages
      @themes = themes
      @formatting = formatting
      @aliases = aliases
      @include_embedded = include_embedded
      @path = path
    end

    def include_embedded?
      @include_embedded
    end

    def resolve(available, context: nil)
      required = Hash.new { |hash, key| hash[key] = [] }
      groups = [["language", languages], ["theme", themes], ["formatting", formatting]]
      groups.each do |kind, requirements|
        requirements.each do |requirement|
          resolved_id = aliases.fetch(requirement.id, requirement.id)
          required[[kind, resolved_id]] << requirement.constraint
        end
      end

      selected = {}
      required.keys.sort.each do |key|
        kind, id = key
        selected[key] = select_candidate(kind, id, required[key], available,
                                         report_constraint: true, context: context)
      end

      if include_embedded?
        queue = selected.values.select(&:language?).map(&:key)
        visited = {}
        until queue.empty?
          key = queue.shift
          next if visited[key]

          visited[key] = true
          entry = selected[key]
          next unless entry && entry.language?

          entry.embedded.uniq.sort.each do |embedded_id|
            embed_key = ["language", embedded_id]
            unless selected.key?(embed_key)
              selected[embed_key] = select_candidate(
                "language", embedded_id, [Semver::Constraint.parse("*")], available,
                report_constraint: false, context: context
              )
            end
            queue << embed_key
          end
        end
      end

      CollectionResolution.new(selected.values)
    end

    # Verifies a lockfile against a resolution. Raises a deterministic
    # DataLockError listing every mismatch (sorted by kind, id).
    def verify_lock(lock, resolution)
      errors = []
      if lock.collection_id != id || lock.collection_version != version
        errors << "lockfile is for collection `#{lock.collection_id}` version " \
                  "#{lock.collection_version}, but collection is `#{id}` version #{version}"
      end

      locked = {}
      lock.entries.sort_by(&:key).each do |entry|
        if locked.key?(entry.key)
          errors << "duplicate lockfile entry #{entry.kind} `#{entry.id}`"
        else
          locked[entry.key] = entry
        end
      end
      resolved = resolution.entries_hash

      resolved.keys.sort.each do |key|
        kind, id = key
        entry = resolved[key]
        pin = locked[key]
        unless pin
          errors << "lockfile is missing #{kind} `#{id}` (resolved version #{entry.version}); refresh the lockfile"
          next
        end
        if pin.version != entry.version
          errors << "#{kind} `#{id}` version mismatch: lockfile pins #{pin.version}, resolved #{entry.version}"
        end
        if pin.checksum != entry.checksum
          errors << "#{kind} `#{id}` checksum mismatch: lockfile pins #{pin.checksum}, resolved #{entry.checksum}"
        end
        next unless kind == "language"

        if pin.grammar_checksum != entry.grammar_checksum
          errors << "#{kind} `#{id}` grammar_checksum mismatch: lockfile pins " \
                    "#{DataSupport.format_option(pin.grammar_checksum)}, resolved " \
                    "#{DataSupport.format_option(entry.grammar_checksum)}"
        end
        if pin.source_hash != entry.source_hash
          errors << "#{kind} `#{id}` source_hash mismatch: lockfile pins " \
                    "#{DataSupport.format_option(pin.source_hash)}, resolved " \
                    "#{DataSupport.format_option(entry.source_hash)}"
        end
        pin_embedded = pin.embedded.sort
        entry_embedded = entry.embedded.sort
        if pin_embedded != entry_embedded
          errors << "#{kind} `#{id}` embedded mismatch: lockfile pins [#{pin_embedded.join(", ")}], " \
                    "resolved [#{entry_embedded.join(", ")}]"
        end
      end

      locked.keys.sort.each do |key|
        next if resolved.key?(key)

        kind, id = key
        errors << "lockfile contains #{kind} `#{id}`, which the collection does not require"
      end

      errors.sort!
      raise DataLockError, "lockfile mismatch:\n  #{errors.join("\n  ")}" unless errors.empty?

      true
    end

    # Builds a pinned lockfile from a resolution.
    def to_lock(resolution, bundle_version: nil, vocabulary_version: nil)
      entries = resolution.entries.map(&:to_lock_h).sort_by { |entry| [entry["kind"], entry["id"]] }
      Lockfile.new(
        collection_id: id,
        collection_version: version,
        bundle_version: bundle_version,
        vocabulary_version: vocabulary_version,
        entries: entries.map { |entry| DataRef.new(entry) }
      )
    end

    private

    def select_candidate(kind, id, constraints, available, report_constraint:, context:)
      best = nil
      best_version = nil
      available.each do |candidate|
        next unless candidate.kind == kind && candidate.id == id

        version = begin
          Semver::Version.parse(candidate.version)
        rescue DataError => e
          raise DataError, "#{kind} `#{id}`: invalid version #{candidate.version.inspect}: #{e.message}"
        end
        next unless constraints.all? { |constraint| constraint.matches?(version) }

        if best_version.nil? || version > best_version
          best = candidate
          best_version = version
        end
      end
      return best if best

      constraint_text = if report_constraint
                          constraints.map(&:to_s)
                                     .reject { |text| text.empty? || text == "*" }
                                     .join(", ")
                        else
                          ""
                        end
      version_text = constraint_text.empty? ? "" : " (version #{constraint_text})"
      hint = "run `#{DataSupport.install_command(kind, id)}`"
      if context && !context.to_s.empty?
        hint += " or `#{DataSupport.fetch_command(context)}`"
      end
      raise DataMissingError,
            "#{kind} `#{id}`#{version_text} is not available; #{hint}"
    end
  end

  # `semalume.lock` manifest (contract §5).
  class Lockfile
    attr_reader :collection_id, :collection_version, :bundle_version,
                :vocabulary_version, :entries

    def self.load(path)
      path = File.expand_path(path)
      value = DataSupport.read_json_object!(path)
      lock = from_hash(value)
      lock.instance_variable_set(:@path, path)
      lock
    end

    def self.from_json(text, source: "lockfile")
      from_hash(DataSupport.parse_json_object!(text, source))
    end

    def self.from_hash(value)
      raise DataError, "lockfile: expected a JSON object" unless value.is_a?(Hash)

      kind = value["kind"]
      unless kind == "semalume.lock"
        raise DataError, "expected kind \"semalume.lock\", got #{kind.inspect}"
      end
      schema = value["schema_version"]
      raise DataError, "lockfile: missing required field `schema_version`" if schema.nil? || schema.to_s.empty?

      ArtifactVerify.check_schema_major!("semalume.lock", schema)
      collection = value["collection"]
      unless collection.is_a?(Hash) && collection["id"] && collection["version"]
        raise DataError, "lockfile: `collection` must have `id` and `version`"
      end
      raise DataError, "lockfile: missing required field `entries`" unless value["entries"].is_a?(Array)

      entries = value["entries"].each_with_index.map do |entry, index|
        ref = DataRef.from_hash(entry, context: "lockfile entry #{index}")
        ArtifactVerify.check_optional_schema!("#{ref.kind} entry `#{ref.id}`", entry)
        ref
      end

      new(collection_id: collection["id"].to_s,
          collection_version: collection["version"].to_s,
          bundle_version: value["bundle_version"],
          vocabulary_version: value["vocabulary_version"],
          entries: entries)
    end

    def initialize(collection_id:, collection_version:, entries:, bundle_version: nil,
                   vocabulary_version: nil, path: nil)
      @collection_id = collection_id
      @collection_version = collection_version
      @bundle_version = bundle_version
      @vocabulary_version = vocabulary_version
      @entries = entries
      @path = path
    end

    attr_reader :path

    def to_h
      out = {
        "kind" => "semalume.lock",
        "schema_version" => "1.0.0",
        "collection" => { "id" => collection_id, "version" => collection_version },
      }
      out["bundle_version"] = bundle_version if bundle_version
      out["vocabulary_version"] = vocabulary_version if vocabulary_version
      out["entries"] = entries.map(&:to_lock_h).sort_by { |entry| [entry["kind"], entry["id"]] }
      out
    end

    def to_json(*_args)
      CanonicalJSON.pretty(to_h)
    end

    def write(path)
      FileUtils.mkdir_p(File.dirname(File.expand_path(path)))
      File.write(path, to_json)
      path
    end
  end
end
