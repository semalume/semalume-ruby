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

  def build_passthrough_grammar(dir, language)
    grammar_path = File.join(dir, "#{language}.parg")
    File.write(grammar_path, <<~PARG)
      grammar SpecSimple version "1.0.0" {
        body = ( *( ANY ) ) as text
        entry main: body
      }
    PARG
    grammar_path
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

    demo2_dir = File.join(languages_dir, "demo2")
    FileUtils.mkdir_p(File.join(demo2_dir, "corpus"))
    File.write(File.join(demo2_dir, "demo2.parg"), File.read(File.join(demo_dir, "demo.parg")).sub("SpecDemo", "SpecDemo2"))
    File.write(File.join(demo2_dir, "demo2.smls"), valid_source.sub("language demo", "language demo2")
                                                          .sub('"demo.parg"', '"demo2.parg"'))
    File.write(File.join(demo2_dir, "manifest.json"),
               JSON.pretty_generate(manifest.merge("id" => "demo2", "title" => "Demo2", "aliases" => ["demo2"])))
    sequential_dir = File.join(dir, "built-sequential")
    sequential_results = Semalume::Builder.build_languages(
      languages_dir: languages_dir, out_dir: sequential_dir, vocabulary_path: vocabulary_path
    )
    parallel_dir = File.join(dir, "built-parallel")
    parallel_results = Semalume::Builder.build_languages(
      languages_dir: languages_dir, out_dir: parallel_dir, vocabulary_path: vocabulary_path, jobs: 2
    )
    raise "parallel builder results differ" unless parallel_results == sequential_results
    raise "parallel builder index order differs" unless
      File.read(File.join(parallel_dir, "index.json")) == File.read(File.join(sequential_dir, "index.json"))

    %w[demo demo2].each do |id|
      %w[package.json parg.json smls.json].each do |suffix|
        sequential_bytes = File.binread(File.join(sequential_dir, id, "#{id}.#{suffix}"))
        parallel_bytes = File.binread(File.join(parallel_dir, id, "#{id}.#{suffix}"))
        raise "parallel #{id} #{suffix} differs from sequential build" unless parallel_bytes == sequential_bytes
      end
    end
    raise "invalid jobs value accepted" unless begin
      Semalume::Builder.build_languages(languages_dir: languages_dir, out_dir: out_dir,
                                        vocabulary_path: vocabulary_path, jobs: 0)
      false
    rescue ArgumentError
      true
    end

    cache_dir = File.join(dir, "build-cache")
    cached_out = File.join(dir, "built-cached")
    cached_results = Semalume::Builder.build_languages(
      languages_dir: languages_dir, out_dir: cached_out, vocabulary_path: vocabulary_path,
      cache_dir: cache_dir
    )
    raise "cached build results differ" unless cached_results == parallel_results
    cache_entries = Dir.glob(File.join(cache_dir, "*", "*")).select { |path| File.directory?(path) }
    raise "cache entries not written: #{cache_entries.inspect}" unless cache_entries.length == 2

    demo_cache = cache_entries.find { |path| path.include?("/demo/") }
    raise "demo cache entry missing" unless demo_cache
    cached_result = JSON.parse(File.read(File.join(demo_cache, "result.json")))
    cached_result["version"] = "9.9.9"
    File.write(File.join(demo_cache, "result.json"), JSON.generate(cached_result) + "\n")
    FileUtils.remove_entry(cached_out)
    hit_results = Semalume::Builder.build_languages(
      languages_dir: languages_dir, out_dir: cached_out, vocabulary_path: vocabulary_path,
      cache_dir: cache_dir
    )
    raise "cache hit not used: #{hit_results.inspect}" unless hit_results["demo"]["version"] == "9.9.9"

    demo2_smls = File.join(languages_dir, "demo2", "demo2.smls")
    File.write(demo2_smls, File.read(demo2_smls) + "\n# cache key change\n")
    invalidated = Semalume::Builder.build_languages(
      languages_dir: languages_dir, out_dir: File.join(dir, "built-invalidated"),
      vocabulary_path: vocabulary_path, cache_dir: cache_dir, jobs: 2
    )
    raise "changed source did not invalidate cache: #{invalidated.inspect}" unless
      invalidated["demo2"]["version"] == "2.3.4"
    raise "unchanged language lost cache hit" unless invalidated["demo"]["version"] == "9.9.9"
    new_cache_entries = Dir.glob(File.join(cache_dir, "*", "*")).select { |path| File.directory?(path) }
    raise "cache did not add a new content key: #{new_cache_entries.inspect}" unless new_cache_entries.length == 3
  end

  spec("compiles a delegating composition with no rule bindings") do
    compose_dir = File.join(dir, "delegate_demo")
    FileUtils.mkdir_p(compose_dir)
    SpecSupport.build_passthrough_grammar(compose_dir, "demo_wrap")
    SpecSupport.build_passthrough_grammar(compose_dir, "root_lang")
    SpecSupport.build_passthrough_grammar(compose_dir, "inner_lang")
    source = <<~SEMALUME
      semalume_semantics "1.0" language demo_wrap {
        grammar "demo_wrap.parg" entry "main"
        delegate root "root_lang.parg" entry "main" language "inner_lang.parg" entry "main"
      }
    SEMALUME
    compiler, result = SpecSupport.compile_source(compose_dir, "demo_wrap", source, vocabulary_path)
    raise "compile failed: #{result.diagnostics.map(&:to_s)}" unless result.ok

    artifact = result.artifact
    expected = {
      "kind" => "delegating",
      "root" => { "language" => "root_lang", "entry" => "main" },
      "language" => { "language" => "inner_lang", "entry" => "main" },
      "needle" => "other",
    }
    raise "delegate mismatch: #{artifact["delegate"].inspect}" unless artifact["delegate"] == expected
    raise "checksum mismatch" unless artifact["checksum"] == Semalume::CanonicalJSON.checksum(artifact)

    output = compiler.write(result)
    validated = Semalume::ArtifactValidator.new(output, vocabulary_path: vocabulary_path).validate
    raise "validator failed: #{validated.diagnostics.map(&:to_s)}" unless validated.ok

    direct = Semalume::ArtifactVerify.direct_embedded_languages(artifact)
    raise "delegate deps missing from direct closure: #{direct.inspect}" unless direct == %w[inner_lang root_lang]
    closure = Semalume::ArtifactVerify.embedded_closure(
      "demo_wrap", { "demo_wrap" => direct, "root_lang" => ["nested"], "inner_lang" => [], "nested" => [] }
    )
    raise "delegate deps missing from transitive closure: #{closure.inspect}" unless closure == %w[inner_lang nested root_lang]
  end

  spec("compiles a literate composition with explicit and default style") do
    compose_dir = File.join(dir, "literate_demo")
    FileUtils.mkdir_p(compose_dir)
    SpecSupport.build_passthrough_grammar(compose_dir, "literate_wrap")
    SpecSupport.build_passthrough_grammar(compose_dir, "base_lang")
    SpecSupport.build_passthrough_grammar(compose_dir, "tex_lang")
    source = <<~SEMALUME
      semalume_semantics "1.0" language literate_wrap {
        grammar "literate_wrap.parg" entry "main"
        literate base "base_lang.parg" entry "main" tex "tex_lang.parg" entry "main" style "bird"
      }
    SEMALUME
    compiler, result = SpecSupport.compile_source(compose_dir, "literate_wrap", source, vocabulary_path)
    raise "compile failed: #{result.diagnostics.map(&:to_s)}" unless result.ok

    artifact = result.artifact
    expected = {
      "kind" => "literate",
      "base" => { "language" => "base_lang", "entry" => "main" },
      "tex" => { "language" => "tex_lang", "entry" => "main" },
      "style" => "bird",
    }
    raise "delegate mismatch: #{artifact["delegate"].inspect}" unless artifact["delegate"] == expected
    direct = Semalume::ArtifactVerify.direct_embedded_languages(artifact)
    raise "literate deps missing: #{direct.inspect}" unless direct == %w[base_lang tex_lang]
    output = compiler.write(result)
    validated = Semalume::ArtifactValidator.new(output, vocabulary_path: vocabulary_path).validate
    raise "validator failed: #{validated.diagnostics.map(&:to_s)}" unless validated.ok

    default_source = source.sub(' style "bird"', "")
    _compiler, default_result = SpecSupport.compile_source(compose_dir, "literate_wrap", default_source, vocabulary_path)
    raise "default style compile failed: #{default_result.diagnostics.map(&:to_s)}" unless default_result.ok
    raise "default style wrong" unless default_result.artifact.dig("delegate", "style") == "auto"
  end

  spec("rejects invalid delegate and literate declarations") do
    compose_dir = File.join(dir, "delegate_errors")
    FileUtils.mkdir_p(compose_dir)
    SpecSupport.build_passthrough_grammar(compose_dir, "bad_wrap")
    SpecSupport.build_passthrough_grammar(compose_dir, "root_lang")
    SpecSupport.build_passthrough_grammar(compose_dir, "tex_lang")
    header = <<~SEMALUME
      semalume_semantics "1.0" language bad_wrap {
        grammar "bad_wrap.parg" entry "main"
    SEMALUME
    cases = {
      "duplicate-delegate" => header + <<~SEMALUME,
        delegate root "root_lang.parg" entry "main" language "root_lang.parg" entry "main"
        literate base "root_lang.parg" entry "main" tex "tex_lang.parg" entry "main"
      }
      SEMALUME
      "invalid-delegate-style" => header + <<~SEMALUME,
        literate base "root_lang.parg" entry "main" tex "tex_lang.parg" entry "main" style "fancy"
      }
      SEMALUME
      "delegate-grammar" => header + <<~SEMALUME,
        delegate root "missing.parg" entry "main" language "root_lang.parg" entry "main"
      }
      SEMALUME
      "unknown-delegate-entry" => header + <<~SEMALUME,
        delegate root "root_lang.parg" entry "nope" language "root_lang.parg" entry "main"
      }
      SEMALUME
      "grammar-source-json" => header + <<~SEMALUME,
        delegate root "root_lang.parg.json" entry "main" language "root_lang.parg" entry "main"
      }
      SEMALUME
    }
    cases.each do |code, source|
      _compiler, result = SpecSupport.compile_source(compose_dir, "bad_wrap", source, vocabulary_path)
      codes = result.errors.map(&:code)
      raise "expected #{code} for source, got #{codes.inspect}" unless codes.include?(code)
      raise "expected failure for #{code}" if result.ok
    end
  end
end

spec("highlighting-only load is isolated from Parsanol compatibility patches") do
  require "rbconfig"
  library = File.expand_path("../lib", __dir__)
  script = <<~RUBY
    $LOAD_PATH.unshift(#{library.inspect})
    require "semalume"
    highlighting_only = $LOADED_FEATURES.grep(/parsanol|parg_source/).empty?
    Semalume.context
    after_context = $LOADED_FEATURES.grep(/parsanol|parg_source/).empty?
    require "semalume/parg_source"
    compiling_loaded = $LOADED_FEATURES.grep(/parsanol/).any?
    puts [highlighting_only, after_context, compiling_loaded].inspect
  RUBY
  out, err, status = Open3.capture3(RbConfig.ruby, "-e", script)
  raise "load isolation subprocess failed: #{err}" unless status.success?
  raise "highlighting load is not isolated from Parsanol: #{out.inspect}" unless out.strip == "[true, true, true]"
end

puts "specs: #{failures.zero? ? 'all passed' : "#{failures} failed"}"
exit(failures.zero? ? 0 : 1)
