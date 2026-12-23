# frozen_string_literal: true

# Test suite for the Semalume::CLI command surface: version/usage handling,
# compile, lint, validate (package, artifact pair, language directory) and
# build. Data cache subcommands are covered by semalume_data_spec.rb.
# Runs with `ruby -Ilib spec/semalume_cli_spec.rb`.

require "digest"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

$cli_failures = 0

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  $cli_failures += 1
end

def check(condition, message)
  raise message unless condition
end

def run_cli(*args)
  out = StringIO.new
  err = StringIO.new
  status = Semalume::CLI.run(args, stdout: out, stderr: err)
  [status, out.string, err.string]
end

def sha256_file(path)
  "sha256:#{Digest::SHA256.hexdigest(File.binread(path))}"
end

DEMO_GRAMMAR = <<~PARG
  grammar SpecDemo version "1.0.0" {
    ident = ( 1*( %x61-7A ) ) as ident
    number = ( 1*( %x30-39 ) ) as number
    eq = ( "=" ) as eq
    stmt = ident eq number
    entry main: stmt
    test main { accept "abc=123" }
  }
PARG

DEMO_SOURCE = <<~SEMALUME
  semalume_semantics "1.0" language demo {
    grammar "demo.parg" entry "main"
    rule ident -> scope entity.name.variable
    rule number -> scope number.integer
  }
SEMALUME

INVALID_SOURCE = <<~SEMALUME
  semalume_semantics "1.0" language demo {
    grammar "demo.parg" entry "main"
    rule ident -> scope not.a.role
  }
SEMALUME

def write_demo_language(root, vocabulary_path)
  language_dir = File.join(root, "grammars", "languages", "demo")
  FileUtils.mkdir_p(File.join(language_dir, "corpus"))
  grammar_path = File.join(language_dir, "demo.parg")
  semantics_path = File.join(language_dir, "demo.smls")
  File.write(grammar_path, DEMO_GRAMMAR)
  File.write(semantics_path, DEMO_SOURCE)
  manifest = {
    "kind" => "semalume.language",
    "schema_version" => "1.0.0",
    "id" => "demo",
    "title" => "Demo",
    "version" => "1.0.0",
    "aliases" => ["demo"],
    "filenames" => [],
    "mimetypes" => [],
    "entries" => [{ "name" => "main", "grammar_entry" => "main" }],
    "default_entry" => "main",
    "artifacts" => {
      "grammar" => { "path" => "demo.parg", "source_hash" => sha256_file(grammar_path) },
      "semantics" => { "path" => "demo.smls", "source_hash" => sha256_file(semantics_path) },
    },
    "grammar_source" => {
      "repository" => "parsanol/grammars",
      "branch" => "main",
      "commit" => "0" * 40,
      "path" => "grammars/demo/demo.parg",
      "sha256" => sha256_file(grammar_path),
      "profile" => "tokenizer",
    },
    "service_model" => { "capabilities" => { "highlighting" => true } },
    "provenance" => {
      "upstream" => "test",
      "upstream_version" => "1.0.0",
      "upstream_class" => "Demo",
      "license" => "BSD-2-Clause",
      "pygments_notice" => false,
    },
    "license" => "BSD-2-Clause",
    "corpus" => "corpus/corpus.json",
  }
  File.write(File.join(language_dir, "manifest.json"), JSON.pretty_generate(manifest))
  FileUtils.mkdir_p(File.join(root, "grammars", "vocabulary"))
  FileUtils.cp(vocabulary_path, File.join(root, "grammars", "vocabulary", "semalume-vocabulary.json"))
  language_dir
end

Dir.mktmpdir do |dir|
  vocabulary_path = File.join(dir, "vocabulary.json")
  FileUtils.cp(File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__), vocabulary_path)
  grammar_path = File.join(dir, "demo.parg")
  source_path = File.join(dir, "demo.smls")
  invalid_path = File.join(dir, "invalid.smls")
  File.write(grammar_path, DEMO_GRAMMAR)
  File.write(source_path, DEMO_SOURCE)
  File.write(invalid_path, INVALID_SOURCE)

  spec("prints the version for version and --version") do
    status, out, err = run_cli("version")
    check(status.zero? && out.strip == Semalume::VERSION && err.empty?, "version output: #{out.inspect} #{err.inspect}")
    status, out, = run_cli("--version")
    check(status.zero? && out.strip == Semalume::VERSION, "--version output")
  end

  spec("prints usage with exit status 64 when no command is given and 0 for help") do
    status, out, = run_cli
    check(status == 64 && out.include?("usage: semalume <command>"), "no-args usage: #{status} #{out.inspect}")
    %w[--help -h].each do |flag|
      status, out, = run_cli(flag)
      check(status.zero? && out.include?("usage: semalume <command>"), "#{flag} usage: #{status}")
    end
  end

  spec("rejects unknown commands and malformed options with usage") do
    status, _out, err = run_cli("bogus")
    check(status == 64 && err.include?("unknown command: bogus") && err.include?("usage: semalume"),
          "unknown command: #{status} #{err.inspect}")
    status, _out, err = run_cli("compile", "--bogus-flag")
    check(status == 64 && err.include?("error:") && err.include?("usage: semalume"),
          "invalid option: #{status} #{err.inspect}")
  end

  spec("reports missing input arguments and unsupported sources") do
    status, _out, err = run_cli("compile")
    check(status == 64 && err.include?("missing source path"), "compile missing path: #{err.inspect}")
    status, _out, err = run_cli("compile", File.join(dir, "nope.smls"))
    check(status == 64 && err.include?("source not found"), "compile missing file: #{err.inspect}")
    retired = File.join(dir, "old.semalume")
    File.write(retired, DEMO_SOURCE)
    status, _out, err = run_cli("compile", retired)
    check(status == 1 && err.include?(".semalume sources are retired"), "retired source: #{status} #{err.inspect}")
    other = File.join(dir, "notes.txt")
    File.write(other, "hi")
    status, _out, err = run_cli("compile", other)
    check(status == 64 && err.include?("unsupported source type"), "unsupported source: #{status} #{err.inspect}")
  end

  spec("compiles a semantics source to a sealed artifact") do
    status, _out, err = run_cli("compile", source_path)
    check(status == 64 && err.include?("--vocabulary"), "vocabulary required: #{status} #{err.inspect}")

    output = File.join(dir, "compiled", "demo.smls.json")
    FileUtils.mkdir_p(File.dirname(output))
    status, out, err = run_cli("compile", source_path, "--vocabulary", vocabulary_path, "-o", output)
    check(status.zero? && err.empty?, "compile status: #{status} #{err.inspect}")
    check(File.file?(output), "output artifact written")
    artifact = JSON.parse(File.read(output))
    check(artifact["kind"] == "semalume.semantics" && artifact["language"] == "demo", "artifact kind/language")
    check(out.include?("compiled #{output} (#{artifact['checksum']})"), "compile message: #{out.inspect}")
    check(artifact["checksum"] == Semalume::CanonicalJSON.checksum(artifact), "artifact checksum self-consistent")
  end

  spec("reports compile diagnostics for an invalid source") do
    output = File.join(dir, "invalid.smls.json")
    status, _out, err = run_cli("compile", invalid_path, "--vocabulary", vocabulary_path, "-o", output)
    check(status == 1, "invalid compile status: #{status}")
    check(err.include?("unknown-role"), "unknown-role diagnostic: #{err.inspect}")
    check(!File.file?(output), "no artifact written for failed compile")
  end

  spec("lints clean and failing semantics sources") do
    status, out, err = run_cli("lint", source_path, "--vocabulary", vocabulary_path)
    check(status.zero? && out.include?("lint clean") && err.empty?, "clean lint: #{status} #{out.inspect} #{err.inspect}")

    status, out, err = run_cli("lint", invalid_path, "--vocabulary", vocabulary_path)
    check(status == 1 && out.include?("lint failed") && err.include?("unknown-role"),
          "failing lint: #{status} #{out.inspect} #{err.inspect}")
  end

  spec("validates compiled packages and detects tampering") do
    output = File.join(dir, "validated.smls.json")
    status, = run_cli("compile", source_path, "--vocabulary", vocabulary_path, "-o", output)
    check(status.zero?, "fixture compile")

    status, out, err = run_cli("validate", output, "--vocabulary", vocabulary_path)
    check(status.zero? && out.include?("artifact valid") && err.empty?, "valid package: #{status} #{out.inspect} #{err.inspect}")

    tampered = JSON.parse(File.read(output)).merge("language" => "other")
    tampered_path = File.join(dir, "tampered.smls.json")
    File.write(tampered_path, JSON.pretty_generate(tampered))
    status, out, err = run_cli("validate", tampered_path, "--vocabulary", vocabulary_path)
    check(status == 1 && out.include?("artifact invalid") && err.include?("checksum-mismatch"),
          "tampered package: #{status} #{out.inspect} #{err.inspect}")

    status, _out, err = run_cli("validate")
    check(status == 64 && err.include?("missing package or language path"), "validate missing path: #{err.inspect}")
    status, _out, err = run_cli("validate", File.join(dir, "nope.smls.json"))
    check(status == 64 && err.include?("path not found"), "validate missing file: #{err.inspect}")
  end

  spec("builds languages from roots and validates the language directory") do
    roots = File.join(dir, "roots")
    language_dir = write_demo_language(roots, vocabulary_path)
    roots_vocabulary = File.join(roots, "grammars", "vocabulary", "semalume-vocabulary.json")

    status, _out, err = run_cli("build", "--roots", roots, "--only", "languages", "--vocabulary", roots_vocabulary)
    check(status.zero? && err.empty?, "build status: #{status} #{err.inspect}")
    artifacts = File.join(roots, "build", "artifacts")
    check(File.file?(File.join(artifacts, "languages", "demo", "demo.package.json")), "package built")
    check(File.file?(File.join(artifacts, "languages", "demo", "demo.parg.json")), "grammar artifact built")
    check(File.file?(File.join(artifacts, "languages", "demo", "demo.smls.json")), "semantics artifact built")
    check(File.file?(File.join(artifacts, "vocabulary.json")), "vocabulary copied to artifacts")

    index = JSON.parse(File.read(File.join(artifacts, "languages", "index.json")))
    checksums = index.dig("languages", "demo")
    corpus = {
      "kind" => "semalume.corpus",
      "schema_version" => "1.0.0",
      "language" => "demo",
      "artifacts" => {
        "grammar_checksum" => checksums["grammar_checksum"],
        "semantics_checksum" => checksums["semantics_checksum"],
      },
      "cases" => [],
    }
    File.write(File.join(language_dir, "corpus", "corpus.json"), JSON.pretty_generate(corpus))

    status, out, err = run_cli(
      "validate", language_dir,
      "--vocabulary", roots_vocabulary,
      "--build-dir", File.join(artifacts, "languages")
    )
    check(status.zero? && out.include?("language valid") && err.empty?,
          "language validation: #{status} #{out.inspect} #{err.inspect}")

    status, out, err = run_cli(
      "validate", "--classification", File.join(artifacts, "languages", "demo", "demo.smls.json"),
      "--grammar", File.join(artifacts, "languages", "demo", "demo.parg.json"),
      "--vocabulary", roots_vocabulary
    )
    check(status.zero? && out.include?("artifact valid") && !err.include?("error:"),
          "artifact pair validation: #{status} #{out.inspect} #{err.inspect}")

    status, out, err = run_cli(
      "validate", "--languages-dir", File.join(roots, "grammars", "languages"),
      "--vocabulary", roots_vocabulary,
      "--build-dir", File.join(artifacts, "languages")
    )
    check(status.zero? && out.include?("languages valid: 1/1") && err.empty?,
          "languages dir validation: #{status} #{out.inspect} #{err.inspect}")

    status, _out, err = run_cli("build", "--roots", roots, "--only", "bogus")
    check(status == 64 && err.include?("--only must be one of all, languages, formatting, themes"),
          "build --only validation: #{status} #{err.inspect}")
  end
end

puts "cli specs: #{$cli_failures.zero? ? 'all passed' : "#{$cli_failures} failed"}"
exit($cli_failures.zero? ? 0 : 1)
