# frozen_string_literal: true

require "json"

module Semalume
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
      @diagnostics = Array(payload["diagnostics"]).map { |item| StreamDiagnostic.new(item) }
    end

    def reconstructs?(input)
      cursor = 0
      tokens.each do |token|
        return false unless token.offset == cursor

        cursor += token.length
      end
      cursor == input.bytesize
    end

    def errors
      diagnostics.select(&:error?)
    end
  end
end
