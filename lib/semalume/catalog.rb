# frozen_string_literal: true

require "json"

module Semalume
  # Resolves languages and themes from a compiled Semalume data directory
  # (`build/artifacts` layout) and caches runtimes for document renderers.
  # Compiled packages are build outputs; sources are the model DSLs.
  class Catalog
    Language = Struct.new(:id, :title, :aliases, :filenames, :mimetypes, :entries,
                          :default_entry, :directory, keyword_init: true)

    attr_reader :data_dir, :vocabulary_path

    def initialize(data_dir: nil, vocabulary_path: nil)
      @data_dir = File.expand_path(data_dir || default_data_dir)
      @vocabulary_path = vocabulary_path || default_vocabulary_path
      @languages = nil
      @runtimes = {}
      @vocabulary_json = nil
    end

    def languages
      @languages ||= load_languages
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

    def theme_path(name_or_path)
      key = name_or_path.to_s
      return key if File.file?(key)

      candidate = File.join(@data_dir, "themes", "#{key}.smlt.json")
      return candidate if File.file?(candidate)

      alternate = File.join(@data_dir, "themes", key)
      File.file?(alternate) ? alternate : nil
    end

    def theme_json(name_or_path)
      path = theme_path(name_or_path)
      raise ArgumentError, "unknown Semalume theme: #{name_or_path.inspect}" unless path

      File.read(path)
    end

    def vocabulary_json
      @vocabulary_json ||= begin
        path = @vocabulary_path || File.join(@data_dir, "vocabulary.json")
        raise ArgumentError, "Semalume vocabulary not found: #{path}" unless File.file?(path)

        File.read(path)
      end
    end

    # CSS for a compiled theme package. When `scope` is given (e.g.
    # "sourcecode") every class selector is prefixed with it.
    def css(theme:, scope: nil)
      un_scope = Semalume::Runtime.render_css(theme_json: theme_json(theme),
                                              vocabulary_json: vocabulary_json)
      scope ? scope_css(un_scope, scope) : un_scope
    end

    private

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

    def load_languages
      result = {}
      Dir.glob(File.join(@data_dir, "languages", "*")).sort.each do |directory|
        next unless File.directory?(directory)

        id = File.basename(directory)
        package_path = File.join(directory, "#{id}.package.json")
        package = File.file?(package_path) ? JSON.parse(File.read(package_path)) : {}
        language_id = package["id"] || id
        result[language_id] = Language.new(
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
      result
    end

    def build_runtime(id)
      info = languages.fetch(id)
      embedded = embedded_closure(id).map do |nested_id|
        nested = languages[nested_id]
        next unless nested

        {
          "language" => nested_id,
          "grammar_json" => File.read(File.join(nested.directory, "#{nested_id}.parg.json")),
          "classification_json" => File.read(File.join(nested.directory, "#{nested_id}.smls.json")),
        }
      end.compact
      Semalume::Runtime.new(
        grammar_json: File.read(File.join(info.directory, "#{id}.parg.json")),
        classification_json: File.read(File.join(info.directory, "#{id}.smls.json")),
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
      Array(artifact["embedded"]).each do |embed|
        nested = embed["language"]
        next if nested.nil? || nested.empty? || seen[nested]

        out << nested
        out.concat(embedded_closure(nested, seen))
      end
      out
    end

    def scope_css(css, scope)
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
  end
end
