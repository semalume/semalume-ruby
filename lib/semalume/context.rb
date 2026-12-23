# frozen_string_literal: true

require "json"

module Semalume
  # Per-Ractor execution context: owns every piece of mutable operating state
  # (catalog, vocabulary cache, PARG compile cache, native runtimes) so that
  # state is enclosed in an explicit object instead of living in module or
  # class variables.
  #
  # Ractor safety follows a Context architecture:
  # - GLOBAL READ-ONLY content can be shared: frozen constants, sealed
  #   artifacts (Catalogs turned into Catalog::Shareable snapshots,
  #   ArtifactSets, published Vocabularies), declarative tables;
  # - CONTEXT information is owned by a Context and not shared unless it is
  #   explicitly useful and safe. A Context lives in one Ractor; the
  #   module-level API is a thin facade over a per-Ractor default Context
  #   (`Semalume.context`, stored per Ractor/thread). Every public operation
  #   also accepts an explicit `context:`.
  #
  # `Context.new` is complete on its own and runs inside any Ractor with no
  # setup step:
  #
  #   Ractor.new(data_dir) do |dir|
  #     Semalume::Context.new(data_dir: dir).catalog.tokenize("json", "{}")
  #   end
  #
  # A Context may also wrap shareable global content (a Catalog::Shareable
  # snapshot or an ArtifactSet) to expose the read-only services over it
  # (`tokenize`, `runtime`, `css`, `theme_json`, `vocabulary_json`,
  # `language_ids`, `resolve_language`); that content is published through
  # Semalume::Global rather than shared as a Context.
  class Context
    class << self
      # The per-Ractor default context used by the module-level facade.
      def current
        Thread.current[:semalume_context] ||= new
      end

      alias default current

      # Runs the block with `context` as the per-Ractor default;
      # `context:` arguments also work explicitly.
      def with(context)
        previous = Thread.current[:semalume_context]
        Thread.current[:semalume_context] = context
        yield context
      ensure
        Thread.current[:semalume_context] = previous
      end

      # Drops the default context so the next access builds a fresh one.
      def reset_current!
        Thread.current[:semalume_context] = nil
      end

      def for_catalog(snapshot)
        new(snapshot)
      end

      def for_language(artifact_set)
        new(artifact_set)
      end
    end

    # Read-only global content wrapped by this context (optional).
    attr_reader :global

    def initialize(global = nil, data_dir: nil, vocabulary_path: nil, collection: nil,
                   lockfile: nil, cache: nil, cache_root: nil)
      @global = global
      @catalog_options = {
        data_dir: data_dir, vocabulary_path: vocabulary_path, collection: collection,
        lockfile: lockfile, cache: cache, cache_root: cache_root
      }.compact
      @catalog = nil
      @vocabularies = {}
      @parg_sources = {}
    end

    # Context-owned Catalog (memoised when built from the default options).
    def catalog(**options)
      return @catalog if options.empty? && @catalog

      built = Catalog.new(**@catalog_options.merge(options))
      @catalog = built if options.empty?
      built
    end

    # Context-owned Vocabulary cache keyed by path with an mtime stamp.
    def vocabulary(path)
      expanded = File.expand_path(path)
      stat = File.stat(expanded)
      stamp = [stat.mtime, stat.size]
      cached = @vocabularies[expanded]
      return cached[1] if cached && cached[0] == stamp

      vocabulary = Vocabulary.new(JSON.parse(File.read(expanded)), path: path)
      @vocabularies[expanded] = [stamp, vocabulary]
      vocabulary
    end

    # Context-owned PARG compile cache keyed by path with an mtime stamp.
    def compile_parg(path)
      expanded = File.expand_path(path)
      raise PargSource::Error, "grammar source not found: #{expanded}" unless File.file?(expanded)

      stamp = [File.mtime(expanded), File.size(expanded)]
      cached = @parg_sources[expanded]
      return cached[1] if cached && cached[0] == stamp

      compiled = PargSource.new(expanded)
      @parg_sources[expanded] = [stamp, compiled]
      compiled
    end

    # ---- Read-only global content services ---------------------------------

    def language_ids
      case @global
      when ArtifactSet then [@global.language]
      when Catalog::Shareable then @global.language_ids
      else
        raise ArgumentError, "no global content in this context " \
                             "(use catalog.language_ids or wrap a Catalog::Shareable/ArtifactSet)"
      end
    end

    def resolve_language(name)
      case @global
      when ArtifactSet
        @global.language if name.to_s == @global.language
      when Catalog::Shareable then @global.resolve_language(name)
      else
        raise ArgumentError, "no global content in this context"
      end
    end

    alias find_language resolve_language

    # Runtimes are context: built and memoised in the current Ractor only.
    def runtime(name_or_id = nil)
      case @global
      when ArtifactSet
        unless name_or_id.nil? || resolve_language(name_or_id)
          raise ArgumentError, "this context carries only the #{@global.language} language"
        end

        @global.runtime
      when Catalog::Shareable
        raise ArgumentError, "a language id is required for a catalog context" if name_or_id.nil?

        @global.runtime(name_or_id)
      else
        raise ArgumentError, "no global content in this context"
      end
    end

    def tokenize(input, language: nil, entry: nil)
      runtime(language).tokenize(input, entry: entry)
    end

    def theme_json(theme = nil)
      case @global
      when ArtifactSet
        raise ArgumentError, "this context carries a fixed theme package" if theme

        @global.theme_json or raise ArgumentError, "no theme package in this context"
      when Catalog::Shareable
        @global.theme_json(theme)
      else
        raise ArgumentError, "no global content in this context"
      end
    end

    def vocabulary_json
      @global&.vocabulary_json or raise ArgumentError, "no vocabulary package in this context"
    end

    def css(theme: nil, scope: nil)
      case @global
      when ArtifactSet then @global.css(theme: theme, scope: scope)
      when Catalog::Shareable then @global.css(theme: theme, scope: scope)
      else
        raise ArgumentError, "no global content in this context"
      end
    end
  end
end
