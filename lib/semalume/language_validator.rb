# frozen_string_literal: true

require "digest"
require "json"

module Semalume
  # Validates a Semalume language directory: manifest contract and
  # provenance, grammar_source pin, DSL source references and hashes,
  # compiled package pairing in the build tree, semantic-lint package,
  # corpus token-stream invariants, and vocabulary compliance.
  class LanguageValidator
    Result = Struct.new(:diagnostics, :ok, keyword_init: true) do
      def errors
        diagnostics.select(&:error?)
      end

      def warnings
        diagnostics.select(&:warning?)
      end
    end


    attr_reader :language_dir, :vocabulary_path, :build_dir

    def initialize(language_dir, vocabulary_path:, build_dir: nil)
      @language_dir = File.expand_path(language_dir)
      @vocabulary_path = File.expand_path(vocabulary_path)
      @build_dir = build_dir ? File.expand_path(build_dir) : default_build_dir
    end

    def validate
      diagnostics = []
      manifest_path = File.join(language_dir, "manifest.json")
      unless File.file?(manifest_path)
        return finish(diagnostics << error("missing-manifest", "missing manifest.json", file: manifest_path))
      end

      manifest = load_json(manifest_path, "manifest", diagnostics)
      return finish(diagnostics) unless manifest

      vocabulary = begin
        Vocabulary.load(vocabulary_path)
      rescue StandardError => e
        diagnostics << error("invalid-vocabulary", "cannot load vocabulary #{vocabulary_path}: #{e.message}", file: vocabulary_path)
        nil
      end
      return finish(diagnostics) unless vocabulary

      validate_manifest(manifest, manifest_path, diagnostics)
      source_hashes = validate_sources(manifest, diagnostics)
      validate_grammar_source(manifest, source_hashes, diagnostics)
      grammar_checksum, semantics_checksum = validate_build(manifest, source_hashes, diagnostics)
      validate_semantic_lint(manifest, source_hashes, diagnostics)
      validate_corpus(manifest, vocabulary, grammar_checksum, semantics_checksum, diagnostics)
      finish(diagnostics)
    end

    private

    def finish(diagnostics)
      Result.new(diagnostics: diagnostics, ok: diagnostics.none?(&:error?))
    end

    def default_build_dir
      ENV["SEMALUME_BUILD_DIR"] || File.expand_path("../../../build/artifacts/languages", language_dir)
    end

    def load_json(path, what, diagnostics)
      JSON.parse(File.read(path))
    rescue JSON::ParserError => e
      diagnostics << error("invalid-json", "#{what} is not valid JSON: #{e.message}", file: path)
      nil
    end

    def sha256_file(path)
      "sha256:#{Digest::SHA256.hexdigest(File.binread(path))}"
    end

    def validate_manifest(manifest, manifest_path, diagnostics)
      language = manifest["id"].to_s
      %w[kind schema_version id title version entries artifacts service_model provenance license].each do |field|
        diagnostics << error("manifest-field", "manifest missing #{field}", file: manifest_path) unless manifest.key?(field)
      end
      unless manifest["kind"] == "semalume.language"
        diagnostics << error("manifest-kind", "manifest kind mismatch", file: manifest_path)
      end
      unless manifest["schema_version"] == "1.0.0"
        diagnostics << error("manifest-schema", "manifest schema mismatch", file: manifest_path)
      end
      unless language.match?(/\A[a-z][a-z0-9_]*\z/)
        diagnostics << error("manifest-id", "invalid language id #{language.inspect}", file: manifest_path)
      end

      capabilities = (manifest["service_model"] || {})["capabilities"] || {}
      unless capabilities.key?("highlighting")
        diagnostics << error("manifest-capability", "service_model.capabilities.highlighting required", file: manifest_path)
      end

      provenance = manifest["provenance"] || {}
      %w[upstream upstream_version upstream_class license].each do |field|
        if provenance[field].nil? || provenance[field].to_s.empty?
          diagnostics << error("manifest-provenance", "provenance missing #{field}", file: manifest_path)
        end
      end
      if provenance["upstream"].to_s.downcase.include?("rouge") && !provenance["license"].to_s.include?("MIT")
        diagnostics << warning("manifest-license", "Rouge provenance should carry the MIT license notice", file: manifest_path)
      end
      unless provenance.key?("pygments_notice")
        diagnostics << error("manifest-provenance", "pygments_notice not recorded", file: manifest_path)
      end

      # Source trees hold DSL sources only; compiled packages live in the build tree.
      Dir.glob(File.join(language_dir, "*.{parg.json,smll.json,smlc,smlt,smla,smlf,semalume,semalume.json}")).sort.each do |stray|
        diagnostics << error("compiled-file-in-source", "retired/compiled file in source tree: #{File.basename(stray)}", file: stray)
      end

      artifacts = manifest["artifacts"] || {}
      if artifacts.key?("classification")
        diagnostics << error("retired-artifact", "manifest artifacts.classification is retired; use artifacts.semantics (.smls)", file: manifest_path)
      end
    end

    def validate_sources(manifest, diagnostics)
      manifest_path = File.join(language_dir, "manifest.json")
      artifacts = manifest["artifacts"] || {}
      source_hashes = {}
      { "grammar" => [".parg", true], "semantics" => [".smls", true], "semantic_lint" => [".smll", false] }.each do |kind, (ext, required)|
        ref = artifacts[kind]
        if ref.nil?
          if required
            diagnostics << error("artifact-source-missing", "manifest artifacts.#{kind} missing", file: manifest_path)
          end
          next
        end
        relpath = ref["path"].to_s
        unless relpath.end_with?(ext)
          diagnostics << error("artifact-source-path", "manifest artifacts.#{kind}.path must be a #{ext} DSL source", file: manifest_path)
        end
        path = File.join(language_dir, relpath)
        if File.file?(path)
          actual = sha256_file(path)
          source_hashes[kind] = actual
          if ref["source_hash"].nil?
            diagnostics << error("artifact-source-hash", "manifest artifacts.#{kind}.source_hash missing", file: manifest_path)
          elsif ref["source_hash"] != actual
            diagnostics << error("artifact-source-hash",
                                 "#{kind} source hash mismatch: manifest #{ref["source_hash"]} vs actual #{actual}", file: manifest_path)
          end
        else
          diagnostics << error("artifact-source-missing", "artifact source missing: #{ref["path"]}", file: language_dir)
        end
      end
      source_hashes
    end

    def validate_grammar_source(manifest, source_hashes, diagnostics)
      manifest_path = File.join(language_dir, "manifest.json")
      grammar_source = manifest["grammar_source"]
      return unless grammar_source

      unless grammar_source.is_a?(Hash)
        diagnostics << error("grammar-source", "grammar_source must be an object", file: manifest_path)
        return
      end
      unless grammar_source["repository"] == "parsanol/grammars"
        diagnostics << error("grammar-source", "grammar_source.repository must be parsanol/grammars", file: manifest_path)
      end
      %w[branch commit path sha256].each do |field|
        unless grammar_source[field].is_a?(String) && !grammar_source[field].empty?
          diagnostics << error("grammar-source", "grammar_source.#{field} missing", file: manifest_path)
        end
      end
      unless grammar_source["commit"].to_s.match?(/\A[0-9a-f]{40}\z/)
        diagnostics << error("grammar-source", "grammar_source.commit must be a 40-char sha", file: manifest_path)
      end
      unless grammar_source["sha256"].to_s.match?(/\Asha256:[0-9a-f]{64}\z/)
        diagnostics << error("grammar-source", "grammar_source.sha256 must be a sha256 digest", file: manifest_path)
      end
      profile = grammar_source["profile"]
      if profile && !%w[tokenizer parser].include?(profile)
        diagnostics << error("grammar-source", "grammar_source.profile must be tokenizer or parser", file: manifest_path)
      end
      if source_hashes["grammar"] && profile != "parser" && grammar_source["sha256"] != source_hashes["grammar"]
        diagnostics << error("grammar-source", "grammar_source.sha256 does not match materialized grammar source", file: manifest_path)
      end
    end

    def validate_build(manifest, source_hashes, diagnostics)
      language = manifest["id"].to_s
      pkg_dir = File.join(build_dir, language)
      parg_out = File.join(pkg_dir, "#{language}.parg.json")
      smls_out = File.join(pkg_dir, "#{language}.smls.json")
      package_out = File.join(pkg_dir, "#{language}.package.json")
      grammar_checksum = nil
      semantics_checksum = nil

      if File.file?(parg_out) && File.file?(smls_out)
        grammar_artifact = begin
          GrammarArtifact.new(parg_out)
        rescue GrammarArtifact::Error => e
          diagnostics << error("grammar-artifact", e.message, file: parg_out)
          nil
        end
        grammar_checksum = grammar_artifact&.checksum

        smls = load_json(smls_out, "compiled semantics package", diagnostics)
        if smls
          semantics_checksum = smls["checksum"]
          result = ArtifactValidator.new(smls_out, vocabulary_path: vocabulary_path, source_dir: language_dir,
                                                   grammar_artifact: grammar_artifact).validate
          diagnostics.concat(result.diagnostics)

          if smls["language"] && smls["language"] != language
            diagnostics << error("semantics-language", "compiled semantics language #{smls["language"].inspect} != #{language.inspect}", file: smls_out)
          end
          grammar_ref = smls["grammar"] || {}
          unless grammar_ref["file"] == "#{language}.parg"
            diagnostics << error("semantics-grammar-file", "compiled semantics grammar file #{grammar_ref["file"].inspect} != #{language}.parg", file: smls_out)
          end
          if source_hashes["grammar"] && grammar_ref["source_hash"] != source_hashes["grammar"]
            diagnostics << error("semantics-grammar-stale", "compiled semantics grammar source_hash is stale", file: smls_out)
          end
          source_ref = smls["source"] || {}
          unless source_ref["file"] == "#{language}.smls"
            diagnostics << error("semantics-source-file", "compiled semantics source file #{source_ref["file"].inspect} != #{language}.smls", file: smls_out)
          end
          if source_hashes["semantics"] && source_ref["hash"] != source_hashes["semantics"]
            diagnostics << error("semantics-source-stale", "compiled semantics source hash is stale", file: smls_out)
          end
          unless File.file?(package_out)
            diagnostics << error("language-package-missing", "compiled language package missing: #{File.basename(package_out)}", file: pkg_dir)
          end
        end
      else
        diagnostics << warning("language-package-missing",
                               "compiled language package missing at #{pkg_dir} (run semalume build --only languages)", file: pkg_dir)
      end

      [grammar_checksum, semantics_checksum]
    end

    def validate_semantic_lint(manifest, source_hashes, diagnostics)
      language = manifest["id"].to_s
      artifacts = manifest["artifacts"] || {}
      lint_out = File.join(build_dir, language, "#{language}.smll.json")
      if artifacts.key?("semantic_lint")
        if File.file?(lint_out)
          expected_file = source_hashes["semantic_lint"] ? File.basename(artifacts.dig("semantic_lint", "path").to_s) : nil
          result = SemanticLintValidator.new(
            lint_out,
            language: language,
            expected_source_file: expected_file,
            expected_source_hash: source_hashes["semantic_lint"]
          ).validate
          diagnostics.concat(result.diagnostics)
        else
          diagnostics << warning("lint-package-missing", "compiled semantic-lint package missing at #{lint_out}", file: lint_out)
        end
      elsif File.file?(lint_out)
        diagnostics << warning("lint-package-unlisted",
                               "compiled semantic-lint package present without manifest artifacts.semantic_lint: #{lint_out}", file: lint_out)
      end
    end

    def validate_corpus(manifest, vocabulary, grammar_checksum, semantics_checksum, diagnostics)
      language = manifest["id"].to_s
      corpus_rel = manifest["corpus"]
      return unless corpus_rel

      corpus_path = File.join(language_dir, corpus_rel.to_s)
      unless File.file?(corpus_path)
        diagnostics << error("corpus-missing", "corpus file missing: #{corpus_rel}", file: corpus_path)
        return
      end
      corpus = load_json(corpus_path, "corpus", diagnostics)
      return unless corpus

      unless corpus["language"] == language
        diagnostics << error("corpus-language", "corpus language mismatch", file: corpus_path)
      end
      unless corpus["schema_version"] == "1.0.0"
        diagnostics << error("corpus-schema", "corpus schema mismatch", file: corpus_path)
      end
      corpus_artifacts = corpus["artifacts"] || {}
      if grammar_checksum && corpus_artifacts["grammar_checksum"] != grammar_checksum
        diagnostics << error("corpus-checksum", "corpus grammar checksum stale", file: corpus_path)
      end
      if semantics_checksum && corpus_artifacts["semantics_checksum"] != semantics_checksum
        diagnostics << error("corpus-checksum", "corpus semantics checksum stale", file: corpus_path)
      end
      if corpus_artifacts.key?("classification_checksum")
        diagnostics << error("corpus-retired", "corpus artifacts.classification_checksum is retired; use semantics_checksum", file: corpus_path)
      end

      (corpus["cases"] || []).each do |test_case|
        name = test_case["name"]
        input = test_case["input"].to_s
        cursor = 0
        test_case.fetch("tokens").each do |token|
          unless token["offset"] == cursor
            diagnostics << error("corpus-token-gap", "#{name}: token gap/overlap at #{token["offset"]}", file: corpus_path)
          end
          unless token["length"].is_a?(Integer) && token["length"].positive?
            diagnostics << error("corpus-token-length", "#{name}: token length invalid", file: corpus_path)
          end
          cursor += token["length"].to_i
          unless vocabulary.role?(token["role"])
            diagnostics << error("corpus-role", "#{name}: unknown token role #{token["role"].inspect}", file: corpus_path)
          end
          Array(token["modifiers"]).each do |modifier|
            unless vocabulary.modifier?(modifier)
              diagnostics << error("corpus-modifier", "#{name}: unknown token modifier #{modifier.inspect}", file: corpus_path)
            end
          end
        end
        unless cursor == input.bytesize
          diagnostics << error("corpus-coverage", "#{name}: tokens do not cover input bytes (#{cursor} vs #{input.bytesize})", file: corpus_path)
        end
      end
    end

    def error(code, message, file: nil)
      Diagnostic.new(severity: :error, code: code, message: message, file: file || language_dir)
    end

    def warning(code, message, file: nil)
      Diagnostic.new(severity: :warning, code: code, message: message, file: file || language_dir)
    end
  end
end
