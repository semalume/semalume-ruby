# frozen_string_literal: true

# Test suite for the Semalume language directory validator and the CLI
# validate modes (language directory, artifact pair, semantic-lint package).
# Runs with `ruby -Ilib -Ispec spec/semalume_language_validator_spec.rb`.

require "digest"
require "json"
require "stringio"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

module LanguageSpecSupport
  module_function

  def vocabulary_path(dir)
    source = File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__)
    raise "vocabulary not found: #{source}" unless File.file?(source)

    path = File.join(dir, "vocabulary.json")
    File.write(path, File.read(source))
    path
  end

  def sha256_file(path)
    "sha256:#{Digest::SHA256.hexdigest(File.binread(path))}"
  end

  def build_language(root, vocabulary_path)
    lang_dir = File.join(root, "languages", "demo")
    FileUtils.mkdir_p(File.join(lang_dir, "corpus"))
    parg_path = File.join(lang_dir, "demo.parg")
    File.write(parg_path, <<~PARG)
      grammar SpecDemo version "1.0.0" edition 2 {
        ident = ( 1*( %x61-7A ) ) as ident
        number = ( 1*( %x30-39 ) ) as number
        eq = ( "=" ) as eq
        stmt = ident eq number
        entry main: stmt
        test main { accept "abc=123" }
      }
    PARG
    smls_path = File.join(lang_dir, "demo.smls")
    File.write(smls_path, <<~SEMALUME)
      semalume_semantics "1.0" language demo {
        grammar "demo.parg" entry "main"
        rule ident -> scope entity.name.variable
        rule number -> scope number.integer
      }
    SEMALUME
    manifest = {
      "kind" => "semalume.language",
      "schema_version" => "1.0.0",
      "id" => "demo",
      "title" => "Demo",
      "version" => "1.0.0",
      "entries" => [{ "name" => "main", "grammar_entry" => "main" }],
      "artifacts" => {
        "grammar" => { "path" => "demo.parg", "source_hash" => sha256_file(parg_path) },
        "semantics" => { "path" => "demo.smls", "source_hash" => sha256_file(smls_path) },
      },
      "service_model" => { "capabilities" => { "highlighting" => { "status" => "available" } } },
      "provenance" => {
        "upstream" => "rouge",
        "upstream_version" => "5.1.0",
        "upstream_class" => "Rouge::Lexers::Demo",
        "license" => ["MIT"],
        "pygments_notice" => true,
      },
      "license" => ["MIT"],
      "corpus" => "corpus/corpus.json",
      "grammar_source" => {
        "repository" => "parsanol/grammars",
        "branch" => "main",
        "commit" => "0d1836b85e1cd1b1dc79cc8b9daad61ffc832c08",
        "path" => "lite/grammars/demo.parg",
        "sha256" => sha256_file(parg_path),
      },
    }
    File.write(File.join(lang_dir, "manifest.json"), JSON.pretty_generate(manifest) + "\n")

    build_dir = File.join(root, "build", "artifacts", "languages")
    results = Semalume::Builder.build_languages(
      languages_dir: File.join(root, "languages"),
      out_dir: build_dir,
      vocabulary_path: vocabulary_path
    )
    checksums = results.fetch("demo")
    corpus = {
      "kind" => "semalume.corpus",
      "schema_version" => "1.0.0",
      "language" => "demo",
      "artifacts" => {
        "grammar_checksum" => checksums["grammar_checksum"],
        "semantics_checksum" => checksums["semantics_checksum"],
      },
      "cases" => [
        {
          "name" => "stmt",
          "input" => "abc=123",
          "tokens" => [
            { "offset" => 0, "length" => 3, "role" => "entity.name.variable", "modifiers" => [] },
            { "offset" => 3, "length" => 1, "role" => "punctuation", "modifiers" => [] },
            { "offset" => 4, "length" => 3, "role" => "number.integer", "modifiers" => [] },
          ],
        },
      ],
    }
    File.write(File.join(lang_dir, "corpus", "corpus.json"), JSON.pretty_generate(corpus) + "\n")
    [lang_dir, build_dir]
  end
end

failures = 0

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  failures += 1
end

Dir.mktmpdir do |dir|
  vocabulary = LanguageSpecSupport.vocabulary_path(dir)
  lang_dir, build_dir = LanguageSpecSupport.build_language(dir, vocabulary)

  spec("validates a complete language directory") do
    result = Semalume::LanguageValidator.new(lang_dir, vocabulary_path: vocabulary, build_dir: build_dir).validate
    raise "unexpected diagnostics: #{result.diagnostics.map(&:to_s)}" unless result.ok

    raise "expected no warnings" unless result.warnings.empty?
  end

  spec("detects tampered grammar source hashes and grammar_source pins") do
    tampered = File.join(dir, "languages", "tampered")
    FileUtils.cp_r(lang_dir, tampered)
    File.write(File.join(tampered, "demo.parg"), File.read(File.join(tampered, "demo.parg")) + "\n")
    result = Semalume::LanguageValidator.new(tampered, vocabulary_path: vocabulary, build_dir: build_dir).validate
    codes = result.errors.map(&:code)
    raise "expected artifact-source-hash, got #{codes.inspect}" unless codes.include?("artifact-source-hash")
    raise "expected grammar-source, got #{codes.inspect}" unless codes.include?("grammar-source")
  end

  spec("detects corpus coverage errors") do
    broken = File.join(dir, "languages", "broken")
    FileUtils.cp_r(lang_dir, broken)
    corpus_path = File.join(broken, "corpus", "corpus.json")
    corpus = JSON.parse(File.read(corpus_path))
    corpus["cases"][0]["tokens"].pop
    File.write(corpus_path, JSON.pretty_generate(corpus) + "\n")
    result = Semalume::LanguageValidator.new(broken, vocabulary_path: vocabulary, build_dir: build_dir).validate
    codes = result.errors.map(&:code)
    raise "expected corpus-coverage, got #{codes.inspect}" unless codes.include?("corpus-coverage")
  end

  spec("CLI validate accepts a language directory") do
    out = StringIO.new
    err = StringIO.new
    code = Semalume::CLI.run(
      ["validate", lang_dir, "--vocabulary", vocabulary, "--build-dir", build_dir],
      stdout: out, stderr: err
    )
    raise "expected 0, got #{code}: #{err.string}" unless code.zero?
    raise "expected language valid, got #{out.string.inspect}" unless out.string.include?("language valid")
  end

  spec("CLI validate accepts --classification/--grammar artifact pair") do
    classification = File.join(build_dir, "demo", "demo.smls.json")
    grammar = File.join(build_dir, "demo", "demo.parg.json")
    out = StringIO.new
    err = StringIO.new
    code = Semalume::CLI.run(
      ["validate", "--classification", classification, "--grammar", grammar, "--vocabulary", vocabulary],
      stdout: out, stderr: err
    )
    raise "expected 0, got #{code}: #{err.string}" unless code.zero?
    raise "expected artifact valid, got #{out.string.inspect}" unless out.string.include?("artifact valid")
  end

  spec("CLI validate --languages-dir validates every language directory in one process") do
    batch_root = File.join(dir, "batch")
    FileUtils.mkdir_p(batch_root)
    _batch_dir, batch_build = LanguageSpecSupport.build_language(batch_root, vocabulary)
    out = StringIO.new
    err = StringIO.new
    code = Semalume::CLI.run(
      ["validate", "--languages-dir", File.join(batch_root, "languages"),
       "--vocabulary", vocabulary, "--build-dir", batch_build],
      stdout: out, stderr: err
    )
    raise "expected 0, got #{code}: #{err.string}" unless code.zero?
    raise "expected languages valid: 1/1, got #{out.string.inspect}" unless out.string.include?("languages valid: 1/1")
  end

  spec("SemanticLintValidator validates a compiled lint package and rejects bad rules") do
    rules = [
      {
        "code" => "demo-001",
        "severity" => "error",
        "kind" => "duplicate-declaration",
        "normalize" => "unquoted",
        "declarations" => [{ "capture" => "ident" }],
      },
    ]
    lint = {
      "kind" => "semalume.semantic-lint",
      "schema_version" => "1.0.0",
      "language" => "demo",
      "rules" => rules,
    }
    lint["checksum"] = Semalume::CanonicalJSON.checksum(lint)
    lint_path = File.join(dir, "demo.smll.json")
    File.write(lint_path, JSON.pretty_generate(lint) + "\n")
    result = Semalume::SemanticLintValidator.new(lint_path, language: "demo").validate
    raise "unexpected diagnostics: #{result.diagnostics.map(&:to_s)}" unless result.ok

    lint["rules"][0]["severity"] = "loud"
    lint["checksum"] = Semalume::CanonicalJSON.checksum(lint)
    File.write(lint_path, JSON.pretty_generate(lint) + "\n")
    result = Semalume::SemanticLintValidator.new(lint_path, language: "demo").validate
    codes = result.errors.map(&:code)
    raise "expected lint-rule-severity, got #{codes.inspect}" unless codes.include?("lint-rule-severity")

    lint["rules"][0]["severity"] = "error"
    lint["rules"][0]["normalize"] = "folded"
    lint["checksum"] = Semalume::CanonicalJSON.checksum(lint)
    File.write(lint_path, JSON.pretty_generate(lint) + "\n")
    result = Semalume::SemanticLintValidator.new(lint_path, language: "demo").validate
    codes = result.errors.map(&:code)
    raise "expected lint-rule-normalize, got #{codes.inspect}" unless codes.include?("lint-rule-normalize")
  end
end

puts "specs: #{failures.zero? ? "all passed" : "#{failures} failed"}"
exit(failures.zero? ? 0 : 1)
