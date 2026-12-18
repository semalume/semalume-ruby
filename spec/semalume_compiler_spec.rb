# frozen_string_literal: true

# Test suite for the Semalume classification compiler/linter and validator.
# Runs with `ruby -Ilib -Ispec spec/semalume_compiler_spec.rb` or rspec.

require "json"
require "open3"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

module SpecSupport
  module_function

  def build_grammar(dir, language)
    grammar_path = File.join(dir, "#{language}.parg")
    File.write(grammar_path, <<~PARG)
      grammar SpecDemo version "1.0.0" {
        ident = ( 1*( %x61-7A ) ) as ident
        number = ( 1*( %x30-39 ) ) as number
        eq = ( "=" ) as eq
        stmt = ident eq number
        entry main: stmt
        test main { accept "abc=123" }
      }
    PARG
    grammar_path
  end

  def write_vocabulary(dir)
    vocab_path = File.join(dir, "vocabulary.json")
    source = File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__)
    raise "vocabulary not found: #{source}" unless File.file?(source)

    File.write(vocab_path, File.read(source))
    vocab_path
  end

  def compile_source(dir, language, source, vocabulary_path)
    path = File.join(dir, "#{language}.smls")
    File.write(path, source)
    compiler = Semalume::Compiler.new(path, vocabulary_path: vocabulary_path)
    [compiler, compiler.compile]
  end
end

failures = 0
assertions = 0

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  failures += 1
end

Dir.mktmpdir do |dir|
  vocabulary_path = SpecSupport.write_vocabulary(dir)
  SpecSupport.build_grammar(dir, "demo")

  valid_source = <<~SEMALUME
    semalume_semantics "1.0" language demo {
      grammar "demo.parg" entry "main"
      rule ident -> scope entity.name.variable
      rule number -> scope number.integer
    }
  SEMALUME

  spec("compiles a valid classification source into a sealed artifact") do
    compiler, result = SpecSupport.compile_source(dir, "demo", valid_source, vocabulary_path)
    raise "compile failed: #{result.diagnostics.map(&:to_s)}" unless result.ok

    artifact = result.artifact
    raise "wrong kind" unless artifact["kind"] == "semalume.semantics"
    raise "wrong language" unless artifact["language"] == "demo"
    raise "missing checksum" unless artifact["checksum"].start_with?("sha256:")
    expected = Semalume::CanonicalJSON.checksum(artifact)
    raise "checksum mismatch" unless artifact["checksum"] == expected
    raise "bindings sorted" unless artifact["bindings"].map { |entry| entry["selector"] } == %w[ident number]

    output = compiler.write(result)
    validator = Semalume::ArtifactValidator.new(output, vocabulary_path: vocabulary_path)
    validated = validator.validate
    raise "validator failed: #{validated.diagnostics.map(&:to_s)}" unless validated.ok
  end

  spec("rejects a binding to a capture the grammar never produces") do
    source = valid_source.sub("rule number -> scope number.integer", "rule mystery -> scope number.integer")
    _compiler, result = SpecSupport.compile_source(dir, "demo", source, vocabulary_path)
    raise "expected failure" if result.ok
    raise "wrong diagnostic" unless result.errors.map(&:code).include?("unknown-rule")
  end

  spec("rejects unknown roles and modifiers") do
    source = <<~SEMALUME
      semalume_semantics "1.0" language demo {
        grammar "demo.parg" entry "main"
        rule ident -> scope not.a.role
        rule number -> scope number.integer modifier notamodifier
      }
    SEMALUME
    _compiler, result = SpecSupport.compile_source(dir, "demo", source, vocabulary_path)
    codes = result.errors.map(&:code)
    raise "missing unknown-role #{codes.inspect}" unless codes.include?("unknown-role")
    raise "missing unknown-modifier #{codes.inspect}" unless codes.include?("unknown-modifier")
  end

  spec("rejects path bindings with unknown segments and unresolved grammar artifacts") do
    source = valid_source.sub("rule ident ->", "path member.ident ->")
    _compiler, result = SpecSupport.compile_source(dir, "demo", source, vocabulary_path)
    raise "missing unknown-path" unless result.errors.map(&:code).include?("unknown-path")

    bad_grammar = valid_source.sub("demo.parg", "missing.parg")
    _compiler, result = SpecSupport.compile_source(dir, "demo", bad_grammar, vocabulary_path)
    raise "missing grammar-source" unless result.errors.map(&:code).include?("grammar-source")
  end

  spec("rejects duplicate bindings and malformed statements with line numbers") do
    source = valid_source.sub(/\}\s*\z/, "rule ident -> scope entity.name.variable\nbogus statement\n}\n")
    _compiler, result = SpecSupport.compile_source(dir, "demo", source, vocabulary_path)
    codes = result.errors.map(&:code)
    raise "missing duplicate-binding" unless codes.include?("duplicate-binding")
    raise "missing unexpected-statement" unless codes.include?("unexpected-statement")
    raise "diagnostics lack line numbers" unless result.errors.all? { |entry| entry.line.is_a?(Integer) }
  end

  spec("detects artifact tampering and grammar mismatch") do
    compiler, result = SpecSupport.compile_source(dir, "demo", valid_source, vocabulary_path)
    raise "compile failed" unless result.ok

    tampered = result.artifact.merge("language" => "other")
    tampered_path = File.join(dir, "demo.smls.json")
    File.write(tampered_path, JSON.pretty_generate(tampered))
    validator = Semalume::ArtifactValidator.new(tampered_path, vocabulary_path: vocabulary_path)
    raise "tamper not detected" unless validator.validate.diagnostics.any? { |entry| entry.code == "checksum-mismatch" }

    output = compiler.write(result)
    recompiled = Semalume::ArtifactValidator.new(output, vocabulary_path: vocabulary_path).validate
    raise "clean artifact rejected: #{recompiled.diagnostics.map(&:to_s)}" unless recompiled.ok
  end

  spec("builder emits language-package version metadata") do
    languages_dir = File.join(dir, "languages")
    demo_dir = File.join(languages_dir, "demo")
    FileUtils.mkdir_p(File.join(demo_dir, "corpus"))
    File.write(File.join(demo_dir, "demo.parg"), File.read(File.join(dir, "demo.parg")))
    File.write(File.join(demo_dir, "demo.smls"), valid_source)
    manifest = {
      "kind" => "semalume.language",
      "schema_version" => "1.0.0",
      "id" => "demo",
      "title" => "Demo",
      "version" => "2.3.4",
      "aliases" => ["demo"],
      "filenames" => [],
      "mimetypes" => [],
      "entries" => [{ "name" => "main", "grammar_entry" => "main" }],
      "default_entry" => "main",
      "provenance" => {
        "upstream" => "test",
        "upstream_version" => "1.0.0",
        "upstream_class" => "Demo",
        "license" => "BSD-2-Clause",
      },
      "license" => "BSD-2-Clause",
      "corpus" => "corpus/corpus.json",
    }
    File.write(File.join(demo_dir, "manifest.json"), JSON.pretty_generate(manifest))
    out_dir = File.join(dir, "built")
    results = Semalume::Builder.build_languages(
      languages_dir: languages_dir, out_dir: out_dir, vocabulary_path: vocabulary_path
    )
    package = JSON.parse(File.read(File.join(out_dir, "demo", "demo.package.json")))
    raise "package version missing: #{package.inspect}" unless package["version"] == "2.3.4"
    index = JSON.parse(File.read(File.join(out_dir, "index.json")))
    raise "index version missing" unless index.dig("languages", "demo", "version") == "2.3.4"
    raise "builder result version missing" unless results.dig("demo", "version") == "2.3.4"
  end
end

puts "specs: #{failures.zero? ? 'all passed' : "#{failures} failed"}"
exit(failures.zero? ? 0 : 1)
