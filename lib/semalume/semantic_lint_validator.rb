# frozen_string_literal: true

require "json"

module Semalume
  # Validates a compiled semantic-lint package (.smll.json): envelope kind,
  # schema, checksum, declared source hash and rule/selector/catalogue
  # invariants.
  class SemanticLintValidator
    Result = Struct.new(:diagnostics, :ok, keyword_init: true) do
      def errors
        diagnostics.select(&:error?)
      end

      def warnings
        diagnostics.select(&:warning?)
      end
    end

    LINT_KINDS = %w[
      duplicate-declaration unresolved-reference cycle label-pattern
      duplicate-label extended-type relation-reference
    ].freeze
    LINT_SEVERITIES = %w[error warning info].freeze
    SELECTOR_KEYS = %w[capture path role kind exclude_paths].freeze
    SELECTOR_COLLECTIONS = %w[declarations references nodes edges labels selectors scope].freeze

    def initialize(path, language: nil, expected_source_file: nil, expected_source_hash: nil)
      @path = File.expand_path(path)
      @language = language
      @expected_source_file = expected_source_file
      @expected_source_hash = expected_source_hash
    end

    def validate
      diagnostics = []
      return finish(diagnostics << error("lint-missing", "compiled semantic-lint package missing at #{@path}")) unless File.file?(@path)

      lint = begin
        JSON.parse(File.read(@path))
      rescue JSON::ParserError => e
        return finish(diagnostics << error("invalid-json", "compiled semantic-lint package is not valid JSON: #{e.message}"))
      end
      return finish(diagnostics << error("lint-kind", "compiled semantic-lint package must be an object")) unless lint.is_a?(Hash)

      unless lint["kind"] == "semalume.semantic-lint"
        diagnostics << error("lint-kind", "compiled semantic-lint kind #{lint["kind"].inspect} != \"semalume.semantic-lint\"")
      end
      unless lint["schema_version"] == "1.0.0"
        diagnostics << error("lint-schema", "compiled semantic-lint schema_version #{lint["schema_version"].inspect} != \"1.0.0\"")
      end
      if @language && lint["language"] != @language
        diagnostics << error("lint-language", "compiled semantic-lint language #{lint["language"].inspect} != #{@language.inspect}")
      end

      stored = lint["checksum"].to_s
      computed = CanonicalJSON.checksum(lint)
      unless stored == computed
        diagnostics << error("lint-checksum", "compiled semantic-lint checksum mismatch: #{stored} != #{computed}")
      end

      source_ref = lint["source"] || {}
      if @expected_source_file && source_ref["file"] != @expected_source_file
        diagnostics << error("lint-source-file", "compiled semantic-lint source file #{source_ref["file"].inspect} != #{@expected_source_file}")
      end
      if @expected_source_hash && source_ref["hash"] != @expected_source_hash
        diagnostics << error("lint-source-stale", "compiled semantic-lint source hash is stale")
      end

      validate_rules(lint, diagnostics)
      finish(diagnostics)
    end

    private

    def finish(diagnostics)
      Result.new(diagnostics: diagnostics, ok: diagnostics.none?(&:error?))
    end

    def validate_rules(lint, diagnostics)
      rules = lint["rules"]
      unless rules.is_a?(Array) && !rules.empty?
        diagnostics << error("lint-rules", "compiled semantic-lint has no rules")
        return
      end
      codes = {}
      rules.each do |rule|
        code = rule["code"].to_s
        diagnostics << error("lint-rule-code", "compiled semantic-lint rule missing code") if code.empty?
        diagnostics << error("lint-rule-code", "compiled semantic-lint duplicate rule code #{code.inspect}") if codes.key?(code)
        codes[code] = true
        unless LINT_SEVERITIES.include?(rule["severity"])
          diagnostics << error("lint-rule-severity", "rule #{code}: unknown severity #{rule["severity"].inspect}")
        end
        unless LINT_KINDS.include?(rule["kind"])
          diagnostics << error("lint-rule-kind", "rule #{code}: unknown kind #{rule["kind"].inspect}")
        end
        if rule["normalize"] && !%w[exact lowercase uppercase unquoted].include?(rule["normalize"])
          diagnostics << error("lint-rule-normalize", "rule #{code}: unknown normalize #{rule["normalize"].inspect}")
        end
        SELECTOR_COLLECTIONS.each do |collection|
          next unless rule.key?(collection)

          selectors = rule[collection]
          unless selectors.is_a?(Array) && !selectors.empty?
            diagnostics << error("lint-selectors", "rule #{code}: #{collection} must be a non-empty array")
            next
          end
          selectors.each_with_index do |selector, index|
            unless selector.is_a?(Hash)
              diagnostics << error("lint-selectors", "rule #{code}: #{collection}[#{index}] is not an object")
              next
            end
            unknown = selector.keys - SELECTOR_KEYS
            diagnostics << error("lint-selectors", "rule #{code}: #{collection}[#{index}] unknown keys #{unknown.join(', ')}") unless unknown.empty?
            unless %w[capture path role kind].any? { |key| selector.key?(key) }
              diagnostics << error("lint-selectors", "rule #{code}: #{collection}[#{index}] needs capture/path/role/kind")
            end
          end
        end
      end
      (lint["catalogue"] || []).each do |entry|
        unless %w[implemented planned].include?(entry["status"])
          diagnostics << error("lint-catalogue", "catalogue #{entry["code"].inspect}: unknown status #{entry["status"].inspect}")
        end
      end
    end

    def error(code, message)
      Diagnostic.new(severity: :error, code: code, message: message, file: @path)
    end
  end
end
