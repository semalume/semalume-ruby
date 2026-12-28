# frozen_string_literal: true

module Semalume
  # Global read-only content for one language: the compiled grammar and
  # classification packages, the embedded-language closure, and optionally the
  # theme and vocabulary packages, deep-frozen so the set itself is
  # Ractor-shareable.
  #
  # Ractor safety follows the Context architecture: global read-only content
  # (artifact packages) is shared, while context information — the native
  # runtimes built from it, which hold parser state — is not shared. Every
  # Ractor that receives an ArtifactSet builds and memoises its own runtimes
  # in a Ractor-local cache.
  #
  #   set = Semalume::ArtifactSet.publish(
  #     language: "json",
  #     grammar_json: File.read("build/artifacts/languages/json/json.parg.json"),
  #     classification_json: File.read("build/artifacts/languages/json/json.smls.json"),
  #     theme_json: File.read("build/artifacts/themes/example-flavor.smlt.json"),
  #     vocabulary_json: File.read("grammars/vocabulary/semalume-vocabulary.json")
  #   )
  #   Ractor.new(set) { |set| set.tokenize('{"a": 1}') }
  class ArtifactSet
    attr_reader :language, :entry, :grammar_json, :classification_json,
                :compiled_plan_json, :theme_json, :vocabulary_json

    # `publish` names the constructor for the main-Ractor loading path: the
    # data is materialised and frozen here, then the set is handed to workers.
    def self.publish(language:, grammar_json:, classification_json:, entry: nil,
                     embedded: [], compiled_plan_json: nil, theme_json: nil, vocabulary_json: nil)
      new(language: language, grammar_json: grammar_json,
          classification_json: classification_json, entry: entry,
          embedded: embedded, compiled_plan_json: compiled_plan_json,
          theme_json: theme_json, vocabulary_json: vocabulary_json)
    end

    def initialize(language:, grammar_json:, classification_json:, entry: nil,
                   embedded: [], compiled_plan_json: nil, theme_json: nil, vocabulary_json: nil)
      @language = language.to_s
      @grammar_json = grammar_json
      @classification_json = classification_json
      @compiled_plan_json = compiled_plan_json.nil? ? nil : compiled_plan_json
      @entry = entry.nil? ? nil : entry.to_s
      @embedded = embedded.map do |item|
        entry = {
          "language" => item.fetch("language").to_s,
          "grammar_json" => item.fetch("grammar_json"),
          "classification_json" => item.fetch("classification_json"),
        }
        if item["compiled_plan_json"]
          entry["compiled_plan_json"] = item["compiled_plan_json"]
        end
        entry
      end
      @theme_json = theme_json.nil? ? nil : theme_json
      @vocabulary_json = vocabulary_json.nil? ? nil : vocabulary_json
      Ractor.make_shareable(self) if defined?(Ractor)
    end

    def shareable?
      !defined?(Ractor) || Ractor.shareable?(self)
    end

    def embedded
      @embedded
    end

    # Runtimes are context: native parser state cannot be shared, so each
    # Ractor builds and memoises its own from the shared, frozen packages.
    def runtime
      runtimes = Thread.current[:semalume_artifact_set_runtimes] ||= {}
      runtimes[[object_id, @language, @entry]] ||= Semalume::Runtime.new(
        grammar_json: @grammar_json,
        classification_json: @classification_json,
        compiled_plan_json: @compiled_plan_json,
        language: @language,
        entry: @entry,
        embedded: @embedded.empty? ? [] : @embedded
      )
    end

    def tokenize(input, entry: nil)
      runtime.tokenize(input, entry: entry)
    end

    def css(theme: nil, scope: nil)
      theme_json = theme || @theme_json
      raise ArgumentError, "no theme package in this ArtifactSet" unless theme_json
      raise ArgumentError, "no vocabulary package in this ArtifactSet" unless @vocabulary_json

      un_scope = Semalume::Runtime.render_css(theme_json: theme_json,
                                              vocabulary_json: @vocabulary_json)
      scope ? Catalog.scope_css(un_scope, scope) : un_scope
    end
  end
end
