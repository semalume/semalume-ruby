# frozen_string_literal: true

# Ractor safety spec for the semalume_native extension.
# Runs with `ruby -Ilib spec/semalume_ractor_spec.rb` after building the
# native extension (e.g. `bundle exec rake compile`).
#
# Builds a self-contained grammar/classification/theme fixture so the spec
# does not depend on a compiled data directory.

require "json"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

FAILURES = []

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(4).join("\n")
  FAILURES << name
end

def check(condition, message)
  raise message unless condition
end

module SemalumeRactorSpec
  module_function

  def build_fixture
    vocabulary_path = File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__)
    raise "vocabulary not found: #{vocabulary_path}" unless File.file?(vocabulary_path)

    Dir.mktmpdir do |dir|
      grammar_path = File.join(dir, "demo.parg")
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
      grammar = Semalume::PargSource.compile(grammar_path)
      grammar_json = Semalume::CanonicalJSON.pretty(grammar.envelope)

      semantics_path = File.join(dir, "demo.smls")
      File.write(semantics_path, <<~SEMALUME)
        semalume_semantics "1.0" language demo {
          grammar "demo.parg" entry "main"
          rule ident -> scope entity.name.variable
          rule number -> scope number.integer
          rule eq -> scope operator
        }
      SEMALUME
      result = Semalume::Compiler.compile(semantics_path, vocabulary_path: vocabulary_path)
      raise "classification compile failed: #{result.diagnostics.map(&:to_s)}" unless result.ok

      classification_json = Semalume::CanonicalJSON.pretty(result.artifact)

      theme_path = File.join(dir, "ractor.slt")
      File.write(theme_path, <<~SMLT)
        semalume_theme "ractor" {
          name "ractor"
          version "1.0.0"
          vocabulary_version "1.0.0"
          palette {
            entry "fg" "#ffffff"
            entry "bg" "#000000"
          }
          base {
            foreground "#ffffff"
            background "#000000"
          }
          selector "entity.name.variable" {
            foreground "#ff0000"
          }
          media {
            html {
              class_prefix "sl-"
            }
            print {
              inherit "html"
            }
            ansi {
              default_mode "truecolor"
              modes "16" "256" "truecolor"
            }
          }
          provenance {
            attribution "ractor spec fixture"
            extracted_at "2026-12-21"
            extraction "spec/semalume_ractor_spec.rb"
            license "MIT"
            pygments_notice false
            upstream "spec"
            upstream_version "1.0.0"
          }
        }
      SMLT
      theme = Semalume::ModelDSL.compile_theme(
        File.read(theme_path),
        vocabulary: Semalume::Vocabulary.load(vocabulary_path),
        source_path: theme_path
      )
      theme_json = Semalume::CanonicalJSON.pretty(theme)
      vocabulary_json = File.read(vocabulary_path)

      [grammar_json, classification_json, theme_json, vocabulary_json].map do |text|
        Ractor.make_shareable(text.dup)
      end
    end
  end

  def run(grammar_json, classification_json, theme_json, vocabulary_json)
    runtime = Semalume::Runtime.new(grammar_json: grammar_json,
                                    classification_json: classification_json)
    input = "abc=123"
    format = runtime.format(input)
    {
      roles: runtime.tokenize(input).tokens.map(&:role),
      present: runtime.present_json(input, theme_json: theme_json,
                                    vocabulary_json: vocabulary_json),
      semantic: runtime.semantic_stream_json(input),
      semantic_tokens: runtime.semantic_tokens(input).data.length,
      html: runtime.render_html(input, theme_json: theme_json),
      css: Semalume::Runtime.render_css(theme_json: theme_json,
                                        vocabulary_json: vocabulary_json),
      cst_complete: runtime.cst(input).complete?,
      format_kind: format.kind,
      format_formatted: format.formatted
    }
  end

  def guarded_run(*args)
    run(*args)
  rescue Exception => error
    { error: "#{error.class}: #{error.message}",
      backtrace: Array(error.backtrace).first(5) }
  end

  def evaluate_in_ractors(args, count)
    if defined?(Ractor::Port)
      ports = Array.new(count) { Ractor::Port.new }
      workers = ports.map do |port|
        Ractor.new(*args, port) { |g, c, t, v, output| output.send(SemalumeRactorSpec.guarded_run(g, c, t, v)) }
      end
      ports.map(&:receive)
    else
      workers = Array.new(count) do
        Ractor.new(*args) { |g, c, t, v| SemalumeRactorSpec.guarded_run(g, c, t, v) }
      end
      workers.map(&:take)
    end
  end
end

fixture_args = SemalumeRactorSpec.build_fixture

spec("runs the native runtime inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_in_ractors(fixture_args, 1).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result[:roles].include?("entity.name.variable"), "token roles inside Ractor")
  check(result[:roles].include?("operator"), "operator role inside Ractor")
  check(JSON.parse(result[:present])["kind"] == "semalume.presentation",
        "present_json kind inside Ractor")
  check(JSON.parse(result[:semantic])["kind"] == "semalume.semantic-stream",
        "semantic_stream_json inside Ractor")
  check(result[:semantic_tokens].positive?, "semantic_tokens inside Ractor")
  check(result[:html].include?("<span"), "render_html inside Ractor")
  check(result[:css].include?(".sl-"), "render_css inside Ractor")
  check(result[:cst_complete] == true, "cst inside Ractor")
  check(result[:format_kind] == "semalume.format-edits", "format inside Ractor")
  check(result[:format_formatted].is_a?(String), "format result inside Ractor")
end

spec("runs native runtimes concurrently in multiple Ractors") do
  results = SemalumeRactorSpec.evaluate_in_ractors(fixture_args, 2)
  check(results.length == 2, "two Ractor results")
  results.each { |result| check(!result[:error], "Ractor error: #{result[:error]}") }
  check(results[0] == results[1], "Ractor results are deterministic")
end

puts "ractor specs: #{FAILURES.empty? ? 'all passed' : "#{FAILURES.length} failed"}"
exit(FAILURES.empty? ? 0 : 1)
