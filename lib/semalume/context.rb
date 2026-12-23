# frozen_string_literal: true

module Semalume
  # A Ractor execution context over global read-only content.
  #
  # The context architecture in one object: `#global` is published,
  # deep-frozen, shareable content (a Catalog::Shareable snapshot or an
  # ArtifactSet); everything the context *does* — building native runtimes —
  # is Ractor-local context that is never shared. A Context itself holds only
  # the shareable global reference, so it can be passed to worker Ractors (or
  # published through Semalume::Global); each Ractor builds and memoises its
  # own runtimes through it.
  #
  #   context = Semalume::Context.new(snapshot.artifact_set("json", theme: "github"))
  #   Semalume::Global.publish("docs", context)
  #   Ractor.new { Semalume::Global.fetch("docs").tokenize('{"a": 1}') }
  #
  # When a single mutable catalog must serve many workers instead, run that
  # catalog in the main Ractor as a service and dispatch tokenize/format
  # requests through a Ractor queue; a mutable catalog is context and is
  # never shared.
  class Context
    attr_reader :global

    def self.for_catalog(snapshot)
      new(snapshot)
    end

    def self.for_language(artifact_set)
      new(artifact_set)
    end

    def initialize(global)
      @global = global
      Ractor.make_shareable(self) if defined?(Ractor)
    end

    def shareable?
      !defined?(Ractor) || Ractor.shareable?(self)
    end

    def language_ids
      case @global
      when ArtifactSet then [@global.language]
      when Catalog::Shareable then @global.language_ids
      else
        raise ArgumentError, "unsupported global content: #{@global.class} " \
                             "(expected Semalume::ArtifactSet or Semalume::Catalog::Shareable)"
      end
    end

    def resolve_language(name)
      case @global
      when ArtifactSet
        @global.language if name.to_s == @global.language
      when Catalog::Shareable then @global.resolve_language(name)
      else
        raise ArgumentError, "unsupported global content: #{@global.class}"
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
        raise ArgumentError, "unsupported global content: #{@global.class}"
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
        raise ArgumentError, "unsupported global content: #{@global.class}"
      end
    end

    def vocabulary_json
      @global.vocabulary_json or raise ArgumentError, "no vocabulary package in this context"
    end

    def css(theme: nil, scope: nil)
      case @global
      when ArtifactSet then @global.css(theme: theme, scope: scope)
      when Catalog::Shareable then @global.css(theme: theme, scope: scope)
      else
        raise ArgumentError, "unsupported global content: #{@global.class}"
      end
    end
  end
end
