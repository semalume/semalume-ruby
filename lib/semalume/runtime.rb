# frozen_string_literal: true

require "json"

begin
  require "semalume/semalume_native"
rescue LoadError
  begin
    require "semalume/#{RUBY_VERSION.split(".").take(2).join(".")}/semalume_native"
  rescue LoadError
    require "semalume_native"
  end
end

module Semalume
  # Ruby runtime over the shared Semalume engine (Magnus native extension).
  # The native Runtime caches the loaded grammar/classification artifacts so
  # repeated tokenize/render calls do not reload them.
  class Runtime
    attr_reader :language, :entry

    def initialize(grammar_json:, classification_json:, language: nil, entry: nil, embedded: [],
                   compiled_plan_json: nil)
      @language = language || JSON.parse(classification_json)["language"]
      @entry = entry
      embedded_payload = embedded.empty? ? nil : JSON.generate(embedded)
      @native = native_call do
        SemalumeNative::Runtime.new(
          grammar_json, classification_json, @language, embedded_payload, compiled_plan_json
        )
      end
    end

    def tokenize_json(input, entry: nil)
      native_call { @native.tokenize_json(input, entry || @entry) }
    end

    def tokenize(input, entry: nil)
      payload = tokenize_json(input, entry: entry)
      TokenStream.new(JSON.parse(payload), payload)
    end

    def precompile
      native_call { @native.precompile }
    end

    def tokenize_batch_json(inputs, entry: nil)
      native_call { @native.tokenize_batch_json(inputs, entry || @entry) }
    end

    def tokenize_batch(inputs, entry: nil)
      tokenize_batch_json(inputs, entry: entry).map do |payload|
        TokenStream.new(JSON.parse(payload), payload)
      end
    end

    def semantic_stream_json(input, entry: nil)
      native_call { @native.semantic_stream_json(input, entry || @entry) }
    end

    def semantic_stream(input, entry: nil)
      SemanticStream.new(JSON.parse(semantic_stream_json(input, entry: entry)))
    end

    def render_html(input, theme_json:, entry: nil)
      native_call { @native.render_html(input, theme_json, entry || @entry) }
    end

    def render_ansi(input, theme_json:, vocabulary_json:, mode: "truecolor", entry: nil,
                    profile_json: nil)
      native_call do
        @native.render_ansi(input, theme_json, vocabulary_json, mode, entry || @entry, profile_json)
      end
    end

    def present_json(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      native_call do
        @native.present_json(input, theme_json, vocabulary_json, profile_json, entry || @entry)
      end
    end

    def present(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      Presentation.new(JSON.parse(present_json(input, theme_json: theme_json,
                                               vocabulary_json: vocabulary_json,
                                               profile_json: profile_json, entry: entry)))
    end

    def render_latex(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      native_call do
        @native.render_latex(input, theme_json, vocabulary_json, profile_json, entry || @entry)
      end
    end

    def render_pdf(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      native_call do
        @native.render_pdf(input, theme_json, vocabulary_json, profile_json, entry || @entry)
      end
    end

    def render_docx(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      native_call do
        @native.render_docx(input, theme_json, vocabulary_json, profile_json, entry || @entry)
      end
    end

    def render_docx_xml(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      native_call do
        @native.render_docx_xml(input, theme_json, vocabulary_json, profile_json, entry || @entry)
      end
    end

    def semantic_tokens_json(input, encoding: "utf-16", entry: nil)
      native_call { @native.semantic_tokens_json(input, encoding, entry || @entry) }
    end

    def semantic_tokens(input, encoding: "utf-16", entry: nil)
      SemanticTokens.new(JSON.parse(semantic_tokens_json(input, encoding: encoding, entry: entry)))
    end

    def editor_tokens_json(input, encoding: "utf-16", entry: nil)
      native_call { @native.editor_tokens_json(input, encoding, entry || @entry) }
    end

    def editor_tokens(input, encoding: "utf-16", entry: nil)
      EditorTokens.new(JSON.parse(editor_tokens_json(input, encoding: encoding, entry: entry)))
    end

    def format_json(input, model_json: nil, mode: "full", start: nil, range_end: nil,
                    offset: nil, typed: nil, entry: nil)
      native_call do
        @native.format_json(input, model_json, mode, start, range_end, offset, typed, entry || @entry)
      end
    end

    def format(input, model_json: nil, mode: "full", start: nil, range_end: nil,
               offset: nil, typed: nil, entry: nil)
      FormatResult.new(JSON.parse(format_json(input, model_json: model_json, mode: mode,
                                              start: start, range_end: range_end, offset: offset,
                                              typed: typed, entry: entry)))
    end

    def cst_json(input, entry: nil)
      native_call { @native.cst_json(input, entry || @entry) }
    end

    def cst(input, entry: nil)
      Cst.new(JSON.parse(cst_json(input, entry: entry)))
    end

    def self.render_css(theme_json:, vocabulary_json:, profile_json: nil)
      native_call { SemalumeNative.render_css(theme_json, vocabulary_json, profile_json) }
    end

    def self.native_call
      yield
    rescue RuntimeError => e
      translated = EngineErrors.translate(e)
      raise translated if translated

      raise
    end

    private

    def native_call(&block)
      self.class.native_call(&block)
    end
  end
end
