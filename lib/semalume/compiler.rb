# frozen_string_literal: true

require "digest"
require "json"

module Semalume
  class Compiler
    Result = Struct.new(:artifact, :diagnostics, :ok, keyword_init: true) do
      def errors
        diagnostics.select(&:error?)
      end

      def warnings
        diagnostics.select(&:warning?)
      end
    end

    DEFAULTS = {
      "role" => "text",
      "whitespace_role" => "whitespace",
      "unparsed_role" => "unparsed",
      "invalid_role" => "invalid",
      "modifiers" => [].freeze,
    }.freeze

    attr_reader :source_path, :vocabulary

    def self.compile(source_path, vocabulary_path:, output_path: nil)
      compiler = new(source_path, vocabulary_path: vocabulary_path)
      result = compiler.compile
      compiler.write(result, output_path) if result.ok && output_path
      result
    end

    def initialize(source_path, vocabulary_path:)
      @source_path = File.expand_path(source_path)
      @vocabulary_path = vocabulary_path
    end

    def vocabulary
      @vocabulary ||= Vocabulary.load(@vocabulary_path)
    end

    def compile
      raise "source not found: #{source_path}" unless File.file?(source_path)

      source_text = File.read(source_path)
      document = Parser.new(source_text, file: source_path).parse
      diagnostics = document.diagnostics.dup
      base_dir = File.dirname(source_path)
      validate_duplicates(document, diagnostics)

      if diagnostics.none?(&:error?)
        if File.basename(source_path) != "#{document.language}.smls"
          diagnostics << Diagnostic.new(
            severity: :warning, code: "source-name-mismatch",
            message: "source file name should be #{document.language}.smls",
            file: source_path, line: 1, column: 1
          )
        end
        validate_document(document, base_dir, diagnostics)
      end

      ok = diagnostics.none?(&:error?)
      artifact = ok ? build_artifact(document, source_text, diagnostics) : nil
      Result.new(artifact: artifact, diagnostics: diagnostics, ok: ok)
    end

    def write(result, output_path = nil)
      path = output_path || default_output_path
      File.write(path, CanonicalJSON.pretty(result.artifact))
      path
    end

    def default_output_path
      source_path.sub(/\.smls\z/, ".smls.json")
    end

    private

    def validate_document(document, base_dir, diagnostics)
      validate_grammar(document, base_dir, diagnostics)
      validate_delegate(document, base_dir, diagnostics)
    end

    def validate_grammar(document, base_dir, diagnostics)
      return unless document.grammar_file

      grammar_path = File.expand_path(document.grammar_file, base_dir)
      if grammar_path.end_with?(".json")
        diagnostics << Diagnostic.new(
          severity: :error, code: "grammar-source-json",
          message: "grammar reference #{document.grammar_file.inspect} must name the .parg DSL source, not a compiled JSON package",
          file: source_path, line: document.grammar_line, column: 1
        )
        return
      end
      artifact = load_grammar(grammar_path, document, diagnostics)
      return unless artifact && artifact.entry?(document.grammar_entry)

      captures = artifact.capture_names(document.grammar_entry)
      validate_bindings(document, captures, diagnostics)
      validate_embeds(document, captures, base_dir, diagnostics)
    end

    def validate_delegate(document, base_dir, diagnostics)
      if document.delegate
        validate_delegate_grammar(document.delegate.root_grammar_file, document.delegate.root_entry,
                                  document.delegate.line, base_dir, diagnostics)
        validate_delegate_grammar(document.delegate.language_grammar_file, document.delegate.language_entry,
                                  document.delegate.line, base_dir, diagnostics)
        needle = document.delegate.needle
        if needle.nil? || needle.empty?
          diagnostics << Diagnostic.new(
            severity: :error, code: "invalid-delegate-needle",
            message: "delegate needle must be a non-empty role name",
            file: source_path, line: document.delegate.line, column: 1
          )
        end
      elsif document.literate
        validate_delegate_grammar(document.literate.base_grammar_file, document.literate.base_entry,
                                  document.literate.line, base_dir, diagnostics)
        validate_delegate_grammar(document.literate.tex_grammar_file, document.literate.tex_entry,
                                  document.literate.line, base_dir, diagnostics)
      end
    end

    def validate_delegate_grammar(grammar_file, entry, line, base_dir, diagnostics)
      nested_path = File.expand_path(grammar_file, base_dir)
      if nested_path.end_with?(".json")
        diagnostics << Diagnostic.new(
          severity: :error, code: "grammar-source-json",
          message: "delegate grammar reference #{grammar_file.inspect} must name the .parg DSL source, not a compiled JSON package",
          file: source_path, line: line, column: 1
        )
      else
        begin
          nested = PargSource.compile(nested_path)
          nested.verify_source!
          unless nested.entry?(entry)
            diagnostics << Diagnostic.new(
              severity: :error, code: "unknown-delegate-entry",
              message: "delegate grammar #{File.basename(nested_path)} has no entry #{entry.inspect}",
              file: source_path, line: line, column: 1
            )
          end
        rescue PargSource::Error => e
          diagnostics << Diagnostic.new(
            severity: :error, code: "delegate-grammar", message: e.message,
            file: source_path, line: line, column: 1
          )
        end
      end
      language = embedded_language_name(grammar_file)
      return if language.match?(/\A[a-z][a-z0-9_]*\z/)

      diagnostics << Diagnostic.new(
        severity: :error, code: "invalid-delegate-language",
        message: "cannot derive a valid language identifier from #{grammar_file.inspect}",
        file: source_path, line: line, column: 1
      )
    end

    def load_grammar(path, document, diagnostics)
      artifact = PargSource.compile(path)
      artifact.verify_source!
      unless artifact.entry?(document.grammar_entry)
        diagnostics << Diagnostic.new(
          severity: :error, code: "unknown-entry",
          message: "grammar source #{File.basename(path)} has no entry #{document.grammar_entry.inspect}",
          file: source_path, line: document.grammar_line, column: 1
        )
        return nil
      end
      artifact
    rescue PargSource::Error => e
      diagnostics << Diagnostic.new(
        severity: :error, code: "grammar-source", message: e.message,
        file: source_path, line: document.grammar_line, column: 1
      )
      nil
    end

    def validate_bindings(document, captures, diagnostics)
      document.bindings.each do |binding|
        validate_role(binding.role, binding.line, diagnostics)
        binding.modifiers.each { |modifier| validate_modifier(modifier, binding.line, diagnostics) }
        validate_selector(binding.kind, binding.selector, binding.line, captures, diagnostics)
      end
    end

    def validate_role(role, line, diagnostics)
      return if vocabulary.role?(role)

      diagnostics << Diagnostic.new(
        severity: :error, code: "unknown-role",
        message: "unknown role #{role.inspect} (not in vocabulary #{vocabulary.version})",
        file: source_path, line: line, column: 1
      )
    end

    def validate_modifier(modifier, line, diagnostics)
      return if vocabulary.modifier?(modifier)

      diagnostics << Diagnostic.new(
        severity: :error, code: "unknown-modifier",
        message: "unknown modifier #{modifier.inspect} (not in vocabulary #{vocabulary.version})",
        file: source_path, line: line, column: 1
      )
    end

    def validate_selector(kind, selector, line, captures, diagnostics)
      if kind == "rule"
        return if captures.include?(selector)

        diagnostics << Diagnostic.new(
          severity: :error, code: "unknown-rule",
          message: "rule binding #{selector.inspect} does not name a capture in the paired grammar",
          file: source_path, line: line, column: 1
        )
      else
        segments = selector.split(".")
        if segments.length < 2
          diagnostics << Diagnostic.new(
            severity: :error, code: "invalid-path",
            message: "path binding #{selector.inspect} needs at least two segments",
            file: source_path, line: line, column: 1
          )
          return
        end
        missing = segments.find { |segment| !captures.include?(segment) }
        return if missing.nil?

        diagnostics << Diagnostic.new(
          severity: :error, code: "unknown-path",
          message: "path #{selector.inspect} cannot resolve: segment #{missing.inspect} is not produced by the paired grammar",
          file: source_path, line: line, column: 1
        )
      end
    end

    def validate_embeds(document, captures, base_dir, diagnostics)
      document.embeds.each do |embed|
        validate_selector(embed.selector_kind, embed.selector, embed.line, captures, diagnostics)
        nested_path = File.expand_path(embed.grammar_file, base_dir)
        if nested_path.end_with?(".json")
          diagnostics << Diagnostic.new(
            severity: :error, code: "grammar-source-json",
            message: "embedded grammar reference #{embed.grammar_file.inspect} must name the .parg DSL source, not a compiled JSON package",
            file: source_path, line: embed.line, column: 1
          )
        else
          begin
            nested = PargSource.compile(nested_path)
            nested.verify_source!
            unless nested.entry?(embed.entry)
              diagnostics << Diagnostic.new(
                severity: :error, code: "unknown-embedded-entry",
                message: "embedded grammar #{File.basename(nested_path)} has no entry #{embed.entry.inspect}",
                file: source_path, line: embed.line, column: 1
              )
            end
          rescue PargSource::Error => e
            diagnostics << Diagnostic.new(
              severity: :error, code: "embedded-grammar", message: e.message,
              file: source_path, line: embed.line, column: 1
            )
          end
        end
        language = embedded_language_name(embed.grammar_file)
        unless language.match?(/\A[a-z][a-z0-9_]*\z/)
          diagnostics << Diagnostic.new(
            severity: :error, code: "invalid-embedded-language",
            message: "cannot derive a valid language identifier from #{embed.grammar_file.inspect}",
            file: source_path, line: embed.line, column: 1
          )
        end
      end
    end

    def embedded_language_name(file)
      base = File.basename(file)
      case base
      when /\.parg\.json\z/ then base.sub(/\.parg\.json\z/, "")
      when /\.parg\z/ then base.sub(/\.parg\z/, "")
      else File.basename(base, File.extname(base))
      end
    end

    def validate_duplicates(document, diagnostics)
      seen = {}
      document.bindings.each do |binding|
        key = [binding.kind, binding.selector]
        if seen.key?(key)
          diagnostics << Diagnostic.new(
            severity: :error, code: "duplicate-binding",
            message: "duplicate binding for #{binding.kind} #{binding.selector.inspect} (first declared on line #{seen[key]})",
            file: source_path, line: binding.line, column: 1
          )
        else
          seen[key] = binding.line
        end
      end
    end

    def build_artifact(document, source_text, _diagnostics)
      base_dir = File.dirname(source_path)
      grammar_path = File.expand_path(document.grammar_file, base_dir)
      grammar = PargSource.compile(grammar_path)

      envelope = {
        "kind" => "semalume.semantics",
        "schema_version" => "1.0.0",
        "language" => document.language,
        "vocabulary_version" => vocabulary.version,
        "compiler" => { "name" => "semalume-ruby", "version" => Semalume::VERSION },
        "grammar" => {
          "file" => File.basename(grammar_path),
          "entry" => document.grammar_entry,
          "checked_entries" => [document.grammar_entry],
          "checksum" => grammar.checksum,
          "source_hash" => grammar.source_hash,
        },
        "source" => {
          "file" => File.basename(source_path),
          "hash" => "sha256:#{Digest::SHA256.hexdigest(source_text)}",
        },
        "defaults" => DEFAULTS,
        "bindings" => document.bindings.map { |binding|
          {
            "kind" => binding.kind,
            "selector" => binding.selector,
            "role" => binding.role,
            "modifiers" => binding.modifiers.uniq.sort,
          }
        }.sort_by { |entry| [entry["kind"], entry["selector"]] },
        "embedded" => document.embeds.map { |embed|
          {
            "selector" => embed.selector,
            "selector_kind" => embed.selector_kind,
            "language" => embedded_language_name(embed.grammar_file),
            "entry" => embed.entry,
            "max_depth" => embed.max_depth,
          }
        }.sort_by { |entry| entry["selector"] },
        "diagnostics" => [],
      }
      if document.delegate
        envelope["delegate"] = {
          "kind" => "delegating",
          "root" => {
            "language" => embedded_language_name(document.delegate.root_grammar_file),
            "entry" => document.delegate.root_entry,
          },
          "language" => {
            "language" => embedded_language_name(document.delegate.language_grammar_file),
            "entry" => document.delegate.language_entry,
          },
          "needle" => document.delegate.needle,
        }
      elsif document.literate
        envelope["delegate"] = {
          "kind" => "literate",
          "base" => {
            "language" => embedded_language_name(document.literate.base_grammar_file),
            "entry" => document.literate.base_entry,
          },
          "tex" => {
            "language" => embedded_language_name(document.literate.tex_grammar_file),
            "entry" => document.literate.tex_entry,
          },
          "style" => document.literate.style,
        }
      end
      CanonicalJSON.with_checksum(envelope)
    end
  end
end
