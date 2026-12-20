# frozen_string_literal: true

require "json"

begin
  require "semalume/#{RUBY_VERSION.split(".").take(2).join(".")}/semalume_native"
rescue LoadError
  begin
    require "semalume/semalume_native"
  rescue LoadError
    require "semalume_native"
  end
end

module Semalume
  Token = Struct.new(:offset, :length, :line, :column, :role, :modifiers, :language,
                     keyword_init: true)

  class TokenStream
    attr_reader :language, :entry, :tokens, :diagnostics, :canonical_json

    def initialize(payload, raw_canonical = nil)
      @language = payload["language"]
      @entry = payload["entry"]
      @canonical_json = raw_canonical || JSON.generate(payload)
      @tokens = Array(payload["tokens"]).map do |token|
        Token.new(offset: token["offset"], length: token["length"], line: token["line"],
                  column: token["column"], role: token["role"],
                  modifiers: Array(token["modifiers"]), language: token["language"])
      end
      @diagnostics = Array(payload["diagnostics"])
    end

    def reconstructs?(input)
      cursor = 0
      tokens.each do |token|
        return false unless token.offset == cursor

        cursor += token.length
      end
      cursor == input.bytesize
    end
  end

  # Ruby runtime over the shared Semalume engine (Magnus native extension).
  # The native Runtime caches the loaded grammar/classification artifacts so
  # repeated tokenize/render calls do not reload them.
  class Runtime
    attr_reader :language, :entry

    def initialize(grammar_json:, classification_json:, language: nil, entry: nil, embedded: [])
      @language = language || JSON.parse(classification_json)["language"]
      @entry = entry
      embedded_payload = embedded.empty? ? nil : JSON.generate(embedded)
      @native = SemalumeNative::Runtime.new(grammar_json, classification_json, @language,
                                            embedded_payload)
    end

    def tokenize(input, entry: nil)
      payload = @native.tokenize_json(input, entry || @entry)
      TokenStream.new(JSON.parse(payload), payload)
    end

    def semantic_stream_json(input, entry: nil)
      @native.semantic_stream_json(input, entry || @entry)
    end

    def semantic_stream(input, entry: nil)
      SemanticStream.new(JSON.parse(semantic_stream_json(input, entry: entry)))
    end

    def render_html(input, theme_json:, entry: nil)
      @native.render_html(input, theme_json, entry || @entry)
    end

    def render_ansi(input, theme_json:, vocabulary_json:, mode: "truecolor", entry: nil,
                    profile_json: nil)
      @native.render_ansi(input, theme_json, vocabulary_json, mode, entry || @entry, profile_json)
    end

    def present_json(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      @native.present_json(input, theme_json, vocabulary_json, profile_json, entry || @entry)
    end

    def present(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      Presentation.new(JSON.parse(present_json(input, theme_json: theme_json,
                                               vocabulary_json: vocabulary_json,
                                               profile_json: profile_json, entry: entry)))
    end

    def render_latex(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      @native.render_latex(input, theme_json, vocabulary_json, profile_json, entry || @entry)
    end

    def render_pdf(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      @native.render_pdf(input, theme_json, vocabulary_json, profile_json, entry || @entry)
    end

    def render_docx(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      @native.render_docx(input, theme_json, vocabulary_json, profile_json, entry || @entry)
    end

    def render_docx_xml(input, theme_json:, vocabulary_json:, profile_json: nil, entry: nil)
      @native.render_docx_xml(input, theme_json, vocabulary_json, profile_json, entry || @entry)
    end

    def semantic_tokens(input, encoding: "utf-16", entry: nil)
      SemanticTokens.new(JSON.parse(@native.semantic_tokens_json(input, encoding, entry || @entry)))
    end

    def editor_tokens(input, encoding: "utf-16", entry: nil)
      EditorTokens.new(JSON.parse(@native.editor_tokens_json(input, encoding, entry || @entry)))
    end

    def format(input, model_json: nil, mode: "full", start: nil, range_end: nil,
               offset: nil, typed: nil, entry: nil)
      FormatResult.new(JSON.parse(@native.format_json(input, model_json, mode, start, range_end,
                                                      offset, typed, entry || @entry)))
    end

    def cst(input, entry: nil)
      Cst.new(JSON.parse(@native.cst_json(input, entry || @entry)))
    end

    def self.render_css(theme_json:, vocabulary_json:, profile_json: nil)
      SemalumeNative.render_css(theme_json, vocabulary_json, profile_json)
    end
  end
end
