# frozen_string_literal: true

require "json"

module Semalume
  # Resolves languages and themes from a compiled Semalume data directory
  # (`build/artifacts` layout), a collection resolved against the shared data
  # cache, or the bundled gem data, and caches runtimes for document renderers.
  #
  # Lookup order when a collection is given:
  #   explicit data_dir/path > collection + lockfile (shared cache) > bundled gem data
  # Compiled packages are build outputs; sources are the model DSLs.
  class Catalog
    Language = Struct.new(:id, :title, :aliases, :filenames, :mimetypes, :entries,
                          :default_entry, :directory, keyword_init: true)

    # Immutable, Ractor-shareable snapshot of a Catalog's resolved data.
    #
    # Ractor safety follows a Context architecture: GLOBAL READ-ONLY content
    # can be shared, CONTEXT information is not shared unless that is
    # explicitly useful and safe. `Catalog#shareable` builds this snapshot in
    # the main Ractor: language entries, theme/formatting paths and the
    # vocabulary are global read-only content, materialised eagerly and
    # deep-frozen, so worker Ractors can receive the snapshot and resolve
    # themes, vocabulary and languages without touching lazy instance
    # variables. Native runtimes are context — they hold parser state and
    # cannot be shared — so each Ractor builds and caches its own runtime
    # from the snapshot's language data.
    #
    # When a single mutable catalog must serve many workers instead, run that
    # catalog in the main Ractor as a service and dispatch tokenize/format
    # requests through a Ractor queue, rather than sharing the object.
    class Shareable
      attr_reader :data_dir, :vocabulary_json

      def initialize(data_dir:, languages:, theme_paths:, formatting_paths:,
                     vocabulary_json:)
        @data_dir = data_dir
        @languages = languages
        @theme_paths = theme_paths
        @formatting_paths = formatting_paths
        @vocabulary_json = vocabulary_json
        Ractor.make_shareable(self) if defined?(Ractor)
      end

      def shareable?
        !defined?(Ractor) || Ractor.shareable?(self)
      end

      def language_ids
        @languages.keys.sort
      end

      def resolve_language(name)
        key = name.to_s.strip
        return nil if key.empty?
        return key if @languages.key?(key)

        lower = key.downcase
        entry = @languages.values.find { |language| language.id.downcase == lower }
        return entry.id if entry

        entry = @languages.values.find do |language|
          language.aliases.any? { |item| item.downcase == lower }
        end
        return entry.id if entry

        filename = filename_key(key)
        entry = @languages.values.find do |language|
          language.filenames.any? do |item|
            candidate = item.downcase
            candidate == filename || candidate == lower
          end
        end
        return entry.id if entry

        entry = @languages.values.find do |language|
          language.mimetypes.any? { |item| item.downcase == lower }
        end
        entry&.id
      end

      alias find_language resolve_language

      def language_info(name_or_id)
        id = resolve_language(name_or_id) || name_or_id.to_s
        @languages[id]
      end

      def theme_path(name_or_path)
        key = name_or_path.to_s
        return key if File.file?(key)

        path = @theme_paths[key]
        return path if path
        return @theme_paths[key.delete_suffix(".smlt.json")] if key.end_with?(".smlt.json")

        nil
      end

      def theme_json(name_or_path)
        path = theme_path(name_or_path)
        raise ArgumentError, "unknown Semalume theme: #{name_or_path.inspect}" unless path

        File.read(path)
      end

      def formatting_path(name_or_path)
        key = name_or_path.to_s
        return key if File.file?(key)

        path = @formatting_paths[key]
        return path if path
        return @formatting_paths[key.delete_suffix(".smlf.json")] if key.end_with?(".smlf.json")

        nil
      end

      def formatting_json(name_or_path)
        path = formatting_path(name_or_path)
        raise ArgumentError, "unknown Semalume formatting package: #{name_or_path.inspect}" unless path

        File.read(path)
      end

      # CSS for a compiled theme package, optionally scoped (e.g. "sourcecode").
      def css(theme:, scope: nil)
        un_scope = Semalume::Runtime.render_css(theme_json: theme_json(theme),
                                                vocabulary_json: vocabulary_json)
        scope ? Catalog.scope_css(un_scope, scope) : un_scope
      end

      # Runtimes are per-Ractor: native parser state cannot be shared.
      def runtime(name_or_id)
        id = resolve_language(name_or_id)
        raise ArgumentError, "unknown Semalume language: #{name_or_id.inspect}" unless id

        runtimes = Thread.current[:semalume_shareable_catalog_runtimes] ||= {}
        runtimes[[object_id, id]] ||= build_runtime(id)
      end

      def tokenize(name_or_id, input, entry: nil)
        runtime(name_or_id).tokenize(input, entry: entry)
      end

      # Publishes one language as a Ractor-shareable ArtifactSet: the compiled
      # packages are global read-only content, the set's runtimes stay
      # Ractor-local context (see Semalume::ArtifactSet).
      def artifact_set(name_or_id, theme: nil)
        id = resolve_language(name_or_id)
        raise ArgumentError, "unknown Semalume language: #{name_or_id.inspect}" unless id

        info = @languages.fetch(id)
        embedded = embedded_closure(id).map do |nested_id|
          nested = @languages[nested_id]
          next unless nested

          entry = {
            "language" => nested_id,
            "grammar_json" => File.read(File.join(nested.directory, "#{nested_id}.parg.json")),
            "classification_json" => File.read(File.join(nested.directory, "#{nested_id}.smls.json"))
          }
          compiled = Catalog.compiled_plan_json(nested.directory, nested_id)
          entry["compiled_plan_json"] = compiled if compiled
          entry
        end.compact
        ArtifactSet.publish(
          language: id,
          grammar_json: File.read(File.join(info.directory, "#{id}.parg.json")),
          classification_json: File.read(File.join(info.directory, "#{id}.smls.json")),
          compiled_plan_json: Catalog.compiled_plan_json(info.directory, id),
          entry: info.default_entry,
          embedded: embedded,
          theme_json: theme && theme_json(theme),
          vocabulary_json: vocabulary_json
        )
      end

      private

      def build_runtime(id)
        info = @languages.fetch(id)
        embedded = embedded_closure(id).map do |nested_id|
          nested = @languages[nested_id]
          next unless nested

          entry = {
            "language" => nested_id,
            "grammar_json" => File.read(File.join(nested.directory, "#{nested_id}.parg.json")),
            "classification_json" => File.read(File.join(nested.directory, "#{nested_id}.smls.json"))
          }
          compiled = Catalog.compiled_plan_json(nested.directory, nested_id)
          entry["compiled_plan_json"] = compiled if compiled
          entry
        end.compact
        Semalume::Runtime.new(
          grammar_json: File.read(File.join(info.directory, "#{id}.parg.json")),
          classification_json: File.read(File.join(info.directory, "#{id}.smls.json")),
          compiled_plan_json: Catalog.compiled_plan_json(info.directory, id),
          language: id,
          entry: info.default_entry,
          embedded: embedded
        )
      end

      def embedded_closure(id, seen = {})
        return [] if seen[id]

        seen[id] = true
        info = @languages[id]
        return [] unless info

        semantics_path = File.join(info.directory, "#{id}.smls.json")
        return [] unless File.file?(semantics_path)

        artifact = JSON.parse(File.read(semantics_path))
        out = []
        ArtifactVerify.direct_embedded_languages(artifact).each do |nested|
          next if seen[nested]

          out << nested
          out.concat(embedded_closure(nested, seen))
        end
        out
      end

      def filename_key(key)
        lower = key.downcase
        return lower if lower.start_with?("*.", ".") || lower.include?("*")

        "*.#{lower}"
      end

    end

    # A data-directory view of the compiled artifact layout.
    class DataDirLayer
      attr_reader :root

      def initialize(root)
        @root = File.expand_path(root)
        @languages = nil
      end

      def languages
        @languages ||= Catalog.scan_data_dir(@root)
      end

      def theme_paths
        Catalog.layer_paths(File.join(@root, "themes"), ".smlt.json")
      end

      def formatting_paths
        Catalog.layer_paths(File.join(@root, "formatting"), ".smlf.json")
      end

      def theme_path(key)
        candidate = File.join(@root, "themes", "#{key}.smlt.json")
        return candidate if File.file?(candidate)

        alternate = File.join(@root, "themes", key)
        File.file?(alternate) ? alternate : nil
      end

      def formatting_path(key)
        candidate = File.join(@root, "formatting", "#{key}.smlf.json")
        return candidate if File.file?(candidate)

        alternate = File.join(@root, "formatting", key)
        File.file?(alternate) ? alternate : nil
      end

      def vocabulary_path
        path = File.join(@root, "vocabulary.json")
        File.file?(path) ? path : nil
      end
    end

    # A collection + lockfile resolved against the shared cache (verified
    # before the layer is constructed).
    class CollectionLayer
      attr_reader :languages, :root

      def initialize(resolved, cache)
        @cache = cache
        @root = cache.root
        @languages = {}
        @themes = {}
        @formatting = {}
        resolved.artifacts.each do |(kind, id), artifact|
          case kind
          when "language"
            entry = Catalog.language_entry_from_directory(artifact.path, id)
            @languages[entry.id] = entry
          when "theme"
            @themes[id] = artifact.theme_path
          when "formatting"
            @formatting[id] = artifact.formatting_path
          end
        end
      end

      def theme_path(key)
        return @themes[key] if @themes.key?(key)
        if key.end_with?(".smlt.json")
          return @themes[key.delete_suffix(".smlt.json")]
        end

        nil
      end

      def theme_paths
        @themes
      end

      def formatting_path(key)
        return @formatting[key] if @formatting.key?(key)
        if key.end_with?(".smlf.json")
          return @formatting[key.delete_suffix(".smlf.json")]
        end

        nil
      end

      def formatting_paths
        @formatting
      end

      def vocabulary_path
        vocab_file = File.join(@root, "vocabulary.json")
        return nil unless File.file?(vocab_file)

        @cache.vocabulary_path(verify: true)
      end
    end

    attr_reader :data_dir, :vocabulary_path

    def self.from_collection(path = nil, collection: nil, lockfile: nil, cache: nil,
                             cache_root: nil, data_dir: nil, vocabulary_path: nil)
      selected = collection || path
      raise ArgumentError, "collection is required" if selected.nil?

      new(collection: selected, lockfile: lockfile, cache: cache, cache_root: cache_root,
          data_dir: data_dir, vocabulary_path: vocabulary_path)
    end

    # Prefixes every class selector in compiled theme CSS with `scope`
    # (e.g. "sourcecode"), so the same theme can be scoped per document.
    def self.scope_css(css, scope)
      prefix = scope.to_s.strip
      return css if prefix.empty?

      css.lines.map do |line|
        brace = line.index("{")
        next line unless brace && line.start_with?(".")

        selectors = line[0...brace].split(",").map do |selector|
          item = selector.strip
          if item.match?(/\A\.[A-Za-z0-9_-]*root\z/)
            prefix
          else
            "#{prefix} #{item}"
          end
        end.join(", ")
        "#{selectors}#{line[brace..]}"
      end.join
    end
    def self.scan_data_dir(root)
      result = {}
      Dir.glob(File.join(root, "languages", "*")).sort.each do |directory|
        next unless File.directory?(directory)

        id = File.basename(directory)
        entry = language_entry_from_directory(directory, id)
        result[entry.id] = entry
      end
      result
    end

    # Keys every compiled artifact under `dir` by language/theme/formatting
    # id, so a shareable snapshot can resolve names without touching layers.
    def self.layer_paths(dir, suffix)
      result = {}
      return result unless File.directory?(dir)

      Dir.glob(File.join(dir, "*")).sort.each do |path|
        next unless File.file?(path)

        key = File.basename(path).delete_suffix(suffix)
        result[key] = path
      end
      result
    end

    def self.language_entry_from_directory(directory, id = File.basename(directory))
      package_path = File.join(directory, "#{id}.package.json")
      package = File.file?(package_path) ? JSON.parse(File.read(package_path)) : {}
      language_id = package["id"] || id
      Language.new(
        id: language_id,
        title: package["title"] || language_id,
        aliases: Array(package["aliases"]),
        filenames: Array(package["filenames"]),
        mimetypes: Array(package["mimetypes"]),
        entries: Array(package["entries"]),
        default_entry: package["default_entry"],
        directory: directory
      )
    end

    def self.compiled_plan_json(directory, id)
      path = File.join(directory, "#{id}.compiled.json")
      File.file?(path) ? File.read(path) : nil
    end

    def initialize(data_dir: nil, vocabulary_path: nil, collection: nil, lockfile: nil,
                   cache: nil, cache_root: nil)
      @layers = []
      if collection
        explicit_root = explicit_data_dir(data_dir)
        @layers << DataDirLayer.new(explicit_root) if explicit_root
        cache_object = resolve_cache(cache, cache_root)
        collection_object = collection.is_a?(Collection) ? collection : Collection.load(collection)
        lock_object = resolve_lockfile(lockfile)
        resolved = cache_object.resolve_collection(
          collection_object, lockfile: lock_object, context: collection_object.path
        )
        @layers << CollectionLayer.new(resolved, cache_object)
        bundled = bundled_data_dir
        @layers << DataDirLayer.new(bundled) if bundled
        @data_dir = File.expand_path(explicit_root || cache_object.root)
        @vocabulary_path = vocabulary_path || env_vocabulary_path
      else
        @data_dir = File.expand_path(data_dir || default_data_dir)
        @layers << DataDirLayer.new(@data_dir)
        @vocabulary_path = vocabulary_path || default_vocabulary_path
      end
      @languages = nil
      @runtimes = {}
      @vocabulary_json = nil
    end

    def languages
      @languages ||= begin
        result = {}
        @layers.each do |layer|
          layer.languages.each do |id, entry|
            result[id] ||= entry
          end
        end
        result
      end
    end

    def language_ids
      languages.keys.sort
    end

    # Resolves a language supplied by a document (`lang` attribute, filename,
    # alias, or MIME type) to a Semalume language id, or nil when unknown.
    def resolve_language(name)
      key = name.to_s.strip
      return nil if key.empty?
      return key if languages.key?(key)

      lower = key.downcase
      entry = languages.values.find { |language| language.id.downcase == lower }
      return entry.id if entry

      entry = languages.values.find do |language|
        language.aliases.any? { |item| item.downcase == lower }
      end
      return entry.id if entry

      filename = filename_key(key)
      entry = languages.values.find do |language|
        language.filenames.any? do |item|
          candidate = item.downcase
          candidate == filename || candidate == lower
        end
      end
      return entry.id if entry

      entry = languages.values.find do |language|
        language.mimetypes.any? { |item| item.downcase == lower }
      end
      entry&.id
    end

    alias find_language resolve_language

    def language_info(name_or_id)
      id = resolve_language(name_or_id) || name_or_id.to_s
      languages[id]
    end

    def runtime(name_or_id)
      id = resolve_language(name_or_id)
      raise ArgumentError, "unknown Semalume language: #{name_or_id.inspect}" unless id

      @runtimes[id] ||= build_runtime(id)
    end

    def tokenize(name_or_id, input, entry: nil)
      runtime(name_or_id).tokenize(input, entry: entry)
    end

    def semantic_stream_json(name_or_id, input, entry: nil)
      runtime(name_or_id).semantic_stream_json(input, entry: entry)
    end

    def semantic_stream(name_or_id, input, entry: nil)
      runtime(name_or_id).semantic_stream(input, entry: entry)
    end

    def semantic_tokens(name_or_id, input, encoding: "utf-16", entry: nil)
      runtime(name_or_id).semantic_tokens(input, encoding: encoding, entry: entry)
    end

    def editor_tokens(name_or_id, input, encoding: "utf-16", entry: nil)
      runtime(name_or_id).editor_tokens(input, encoding: encoding, entry: entry)
    end

    def cst(name_or_id, input, entry: nil)
      runtime(name_or_id).cst(input, entry: entry)
    end

    def format(name_or_id, input, model: nil, **options)
      model_json = if model.nil?
                     nil
                   elsif model.is_a?(String) && File.file?(model)
                     File.read(model)
                   else
                     formatting_json(model)
                   end
      runtime(name_or_id).format(input, model_json: model_json, **options)
    end

    def theme_path(name_or_path)
      key = name_or_path.to_s
      return key if File.file?(key)

      @layers.each do |layer|
        found = layer.theme_path(key)
        return found if found
      end
      nil
    end

    def theme_json(name_or_path)
      path = theme_path(name_or_path)
      raise ArgumentError, "unknown Semalume theme: #{name_or_path.inspect}" unless path

      File.read(path)
    end

    def formatting_path(name_or_path)
      key = name_or_path.to_s
      return key if File.file?(key)

      @layers.each do |layer|
        found = layer.formatting_path(key)
        return found if found
      end
      nil
    end

    def formatting_json(name_or_path)
      path = formatting_path(name_or_path)
      raise ArgumentError, "unknown Semalume formatting package: #{name_or_path.inspect}" unless path

      File.read(path)
    end

    def vocabulary_json
      @vocabulary_json ||= begin
        path = resolved_vocabulary_path
        raise ArgumentError, "Semalume vocabulary not found: #{@data_dir}/vocabulary.json" unless path && File.file?(path)

        File.read(path)
      end
    end

    # Publishes the resolved catalog as an immutable, Ractor-shareable
    # snapshot (see Catalog::Shareable). Data is materialised eagerly in the
    # current Ractor; worker Ractors receive the snapshot itself.
    def shareable
      @shareable ||= Shareable.new(
        data_dir: @data_dir,
        languages: languages,
        theme_paths: merged_paths(&:theme_paths),
        formatting_paths: merged_paths(&:formatting_paths),
        vocabulary_json: vocabulary_json
      )
    end

    # CSS for a compiled theme package. When `scope` is given (e.g.
    # "sourcecode") every class selector is prefixed with it.
    def css(theme:, scope: nil)
      un_scope = Semalume::Runtime.render_css(theme_json: theme_json(theme),
                                              vocabulary_json: vocabulary_json)
      scope ? Catalog.scope_css(un_scope, scope) : un_scope
    end

    private

    def merged_paths
      result = {}
      @layers.each do |layer|
        yield(layer).each { |key, path| result[key] ||= path }
      end
      result
    end

    def explicit_data_dir(data_dir)
      return File.expand_path(data_dir) unless data_dir.nil? || data_dir.to_s.empty?

      env = ENV["SEMALUME_DATA"]
      return File.expand_path(env) if env && !env.empty?

      nil
    end

    def env_vocabulary_path
      env = ENV["SEMALUME_VOCABULARY"]
      env && !env.empty? ? env : nil
    end

    def resolve_cache(cache, cache_root)
      return cache if cache.is_a?(Cache)
      if cache.is_a?(String) && !cache.empty?
        return Cache.new(cache)
      end

      Cache.new(cache_root || cache || nil)
    end

    def resolve_lockfile(lockfile)
      return nil if lockfile.nil? || (lockfile.is_a?(String) && lockfile.strip.empty?)
      return lockfile if lockfile.is_a?(Lockfile)

      Lockfile.load(lockfile)
    end

    def bundled_data_dir
      bundled = File.expand_path("../../data", __dir__)
      File.directory?(bundled) ? bundled : nil
    end

    def resolved_vocabulary_path
      return @vocabulary_path if @vocabulary_path && !@vocabulary_path.empty?

      @layers.each do |layer|
        path = layer.vocabulary_path
        return path if path
      end
      nil
    end

    def default_data_dir
      env = ENV["SEMALUME_DATA"]
      return env if env && !env.empty?

      bundled = File.expand_path("../../data", __dir__)
      return bundled if File.directory?(bundled)

      File.expand_path("../../../build/artifacts", __dir__)
    end

    def default_vocabulary_path
      env = ENV["SEMALUME_VOCABULARY"]
      return env if env && !env.empty?

      bundled = File.join(@data_dir, "vocabulary.json")
      return bundled if File.file?(bundled)

      sibling = File.expand_path("../../../grammars/vocabulary/semalume-vocabulary.json", __dir__)
      File.file?(sibling) ? sibling : nil
    end

    def filename_key(key)
      lower = key.downcase
      return lower if lower.start_with?("*.", ".") || lower.include?("*")

      "*.#{lower}"
    end

    def build_runtime(id)
      info = languages.fetch(id)
      embedded = embedded_closure(id).map do |nested_id|
        nested = languages[nested_id]
        next unless nested

        entry = {
          "language" => nested_id,
          "grammar_json" => File.read(File.join(nested.directory, "#{nested_id}.parg.json")),
          "classification_json" => File.read(File.join(nested.directory, "#{nested_id}.smls.json")),
        }
        compiled = Catalog.compiled_plan_json(nested.directory, nested_id)
        entry["compiled_plan_json"] = compiled if compiled
        entry
      end.compact
      Semalume::Runtime.new(
        grammar_json: File.read(File.join(info.directory, "#{id}.parg.json")),
        classification_json: File.read(File.join(info.directory, "#{id}.smls.json")),
        compiled_plan_json: Catalog.compiled_plan_json(info.directory, id),
        language: id,
        entry: info.default_entry,
        embedded: embedded
      )
    end

    def embedded_closure(id, seen = {})
      return [] if seen[id]

      seen[id] = true
      info = languages[id]
      return [] unless info

      semantics_path = File.join(info.directory, "#{id}.smls.json")
      return [] unless File.file?(semantics_path)

      artifact = JSON.parse(File.read(semantics_path))
      out = []
      ArtifactVerify.direct_embedded_languages(artifact).each do |nested|
        next if seen[nested]

        out << nested
        out.concat(embedded_closure(nested, seen))
      end
      out
    end

  end
end
