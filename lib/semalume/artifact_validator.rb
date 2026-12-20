# frozen_string_literal: true

require "digest"
require "json"

module Semalume
  # Validates a compiled .smls.json semantics package against the shared
  # vocabulary, its paired grammar package, and its declared source hash.
  class ArtifactValidator
    Result = Struct.new(:diagnostics, :ok, keyword_init: true) do
      def errors
        diagnostics.select(&:error?)
      end

      def warnings
        diagnostics.select(&:warning?)
      end
    end

    def initialize(artifact_path, vocabulary_path: nil, source_dir: nil, grammar_override: nil,
                   grammar_artifact: nil)
      @artifact_path = File.expand_path(artifact_path)
      @vocabulary_path = vocabulary_path && File.expand_path(vocabulary_path)
      @source_dir = source_dir && File.expand_path(source_dir)
      @grammar_override = grammar_override && File.expand_path(grammar_override)
      @grammar_artifact = grammar_artifact
    end

    def validate
      diagnostics = []
      base_dir = File.dirname(@artifact_path)
      unless File.file?(@artifact_path)
        return Result.new(diagnostics: [error("missing-artifact", "artifact not found: #{@artifact_path}")], ok: false)
      end

      begin
        envelope = JSON.parse(File.read(@artifact_path))
      rescue JSON::ParserError => e
        return Result.new(diagnostics: [error("invalid-json", "artifact is not valid JSON: #{e.message}")], ok: false)
      end

      diagnostics.concat(validate_envelope(envelope, base_dir))
      Result.new(diagnostics: diagnostics, ok: diagnostics.none?(&:error?))
    end

    private

    def validate_envelope(envelope, base_dir)
      diagnostics = []
      unless envelope["kind"] == "semalume.semantics"
        diagnostics << error("wrong-kind", %(expected kind "semalume.semantics", got #{envelope["kind"].inspect}))
      end
      diagnostics << error("unsupported-schema", "unsupported schema_version #{envelope["schema_version"].inspect}") unless envelope["schema_version"] == "1.0.0"

      recomputed = CanonicalJSON.checksum(envelope)
      if envelope["checksum"] != recomputed
        diagnostics << error("checksum-mismatch", "stored checksum #{envelope["checksum"].inspect} does not match computed #{recomputed}")
      end

      vocabulary = @vocabulary_path ? Vocabulary.load(@vocabulary_path) : nil
      if vocabulary && envelope["vocabulary_version"] != vocabulary.version
        diagnostics << error("vocabulary-version",
                             "artifact vocabulary_version #{envelope["vocabulary_version"].inspect} does not match vocabulary #{vocabulary.version}")
      end

      bindings = envelope["bindings"] || []
      if vocabulary
        bindings.each do |binding|
          unless vocabulary.role?(binding["role"])
            diagnostics << error("unknown-role", "binding #{binding["selector"].inspect} uses unknown role #{binding["role"].inspect}")
          end
          Array(binding["modifiers"]).each do |modifier|
            unless vocabulary.modifier?(modifier)
              diagnostics << error("unknown-modifier",
                                   "binding #{binding["selector"].inspect} uses unknown modifier #{modifier.inspect}")
            end
          end
        end
      end

      grammar_ref = envelope["grammar"] || {}
      begin
        grammar = @grammar_artifact || begin
          grammar_path = if @grammar_override
                           @grammar_override
                         else
                           resolve_grammar_path(grammar_ref["file"].to_s, base_dir)
                         end
          if grammar_path.end_with?(".parg")
            PargSource.compile(grammar_path)
          else
            GrammarArtifact.new(grammar_path)
          end
        end
        grammar.verify_source!
        diagnostics << error("grammar-checksum-mismatch",
                             "artifact pairs with grammar checksum #{grammar_ref["checksum"].inspect}, actual #{grammar.checksum.inspect}") unless grammar_ref["checksum"] == grammar.checksum
        diagnostics << error("grammar-source-hash-mismatch",
                             "artifact pairs with grammar source_hash #{grammar_ref["source_hash"].inspect}, actual #{grammar.source_hash.inspect}") unless grammar_ref["source_hash"] == grammar.source_hash
        entry = grammar_ref["entry"]
        unless grammar.entry?(entry)
          diagnostics << error("unknown-entry", "paired grammar has no entry #{entry.inspect}")
          return diagnostics
        end
        captures = grammar.capture_names(entry)
        bindings.each do |binding|
          validate_selector(binding["kind"], binding["selector"], captures, diagnostics)
        end
        Array(envelope["embedded"]).each do |embed|
          kind = embed["selector_kind"] || (embed["selector"].include?(".") ? "path" : "rule")
          validate_selector(kind, embed["selector"], captures, diagnostics)
        end
      rescue GrammarArtifact::Error, PargSource::Error => e
        diagnostics << error("grammar-artifact", e.message)
      end
      validate_delegate(envelope["delegate"], diagnostics) if envelope.key?("delegate") && !envelope["delegate"].nil?

      source_ref = envelope["source"] || {}
      source_path = resolve_source_path(source_ref["file"].to_s, base_dir)
      if File.file?(source_path)
        actual = "sha256:#{Digest::SHA256.hexdigest(File.read(source_path))}"
        if source_ref["hash"] != actual
          diagnostics << error("source-hash-mismatch", "source hash #{source_ref["hash"].inspect} does not match #{actual}")
        end
      else
        diagnostics << warning("source-missing", "source file #{File.basename(source_path)} not found")
      end

      diagnostics
    end

    # Prefers the source grammar next to the artifact; a build tree keeps the
    # sealed <grammar>.parg.json next to <language>.smls.json, and a separate
    # source directory (language directory) holds the DSL source.
    def resolve_grammar_path(file, base_dir)
      candidate = File.expand_path(file, base_dir)
      return candidate if File.file?(candidate)

      built = "#{candidate}.json"
      return built if File.file?(built)

      if @source_dir
        source_candidate = File.expand_path(file, @source_dir)
        return source_candidate if File.file?(source_candidate)
      end
      candidate
    end

    def resolve_source_path(file, base_dir)
      [@source_dir, base_dir].compact.each do |dir|
        candidate = File.expand_path(file, dir)
        return candidate if File.file?(candidate)
      end
      File.expand_path(file, @source_dir || base_dir)
    end

    def validate_delegate(delegate, diagnostics)
      unless delegate.is_a?(Hash)
        diagnostics << error("invalid-delegate", "delegate must be an object")
        return
      end

      case delegate["kind"]
      when "delegating"
        validate_delegate_ref(delegate["root"], "root", diagnostics)
        validate_delegate_ref(delegate["language"], "language", diagnostics)
        needle = delegate["needle"]
        unless needle.is_a?(String) && !needle.empty?
          diagnostics << error("invalid-delegate", "delegate needle must be a non-empty string")
        end
      when "literate"
        validate_delegate_ref(delegate["base"], "base", diagnostics)
        validate_delegate_ref(delegate["tex"], "tex", diagnostics)
        style = delegate["style"]
        unless %w[auto bird latex].include?(style)
          diagnostics << error("invalid-delegate",
                               "delegate style #{style.inspect} must be one of auto, bird, latex")
        end
      else
        diagnostics << error("invalid-delegate",
                             "delegate kind #{delegate["kind"].inspect} must be delegating or literate")
      end
    end

    def validate_delegate_ref(ref, name, diagnostics)
      unless ref.is_a?(Hash)
        diagnostics << error("invalid-delegate", "delegate #{name} must be an object with language and entry")
        return
      end

      language = ref["language"]
      unless language.is_a?(String) && language.match?(/\A[a-z][a-z0-9_]*\z/)
        diagnostics << error("invalid-delegate",
                             "delegate #{name} language #{language.inspect} is not a valid language id")
      end
      entry = ref["entry"]
      unless entry.is_a?(String) && !entry.empty?
        diagnostics << error("invalid-delegate", "delegate #{name} entry must be a non-empty string")
      end
    end

    def validate_selector(kind, selector, captures, diagnostics)
      if kind == "rule"
        unless captures.include?(selector)
          diagnostics << error("unknown-rule", "binding #{selector.inspect} does not name a capture in the paired grammar")
        end
      else
        segments = selector.to_s.split(".")
        if segments.length < 2
          diagnostics << error("invalid-path", "path #{selector.inspect} needs at least two segments")
          return
        end
        missing = segments.find { |segment| !captures.include?(segment) }
        if missing
          diagnostics << error("unknown-path",
                               "path #{selector.inspect} cannot resolve: segment #{missing.inspect} is not produced by the paired grammar")
        end
      end
    end

    def error(code, message)
      Diagnostic.new(severity: :error, code: code, message: message, file: @artifact_path)
    end

    def warning(code, message)
      Diagnostic.new(severity: :warning, code: code, message: message, file: @artifact_path)
    end
  end
end
