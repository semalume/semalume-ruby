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

  def demo_fixture
    {
      id: "demo",
      grammar_source: <<~PARG,
        grammar SpecDemo version "1.0.0" {
          ident = ( 1*( %x61-7A ) ) as ident
          number = ( 1*( %x30-39 ) ) as number
          eq = ( "=" ) as eq
          stmt = ident eq number
          entry main: stmt
          test main { accept "abc=123" }
        }
      PARG
      semantics_source: <<~SEMALUME,
        semalume_semantics "1.0" language demo {
          grammar "demo.parg" entry "main"
          rule ident -> scope entity.name.variable
          rule number -> scope number.integer
          rule eq -> scope operator
        }
      SEMALUME
      input: "abc=123"
    }
  end

  def other_fixture
    {
      id: "other",
      grammar_source: <<~PARG,
        grammar SpecOther version "1.0.0" {
          word = ( 1*( %x61-7A ) ) as word
          colon = ( ":" ) as colon
          number = ( 1*( %x30-39 ) ) as number
          stmt = word colon number
          entry main: stmt
          test main { accept "hello:42" }
        }
      PARG
      semantics_source: <<~SEMALUME,
        semalume_semantics "1.0" language other {
          grammar "other.parg" entry "main"
          rule word -> scope keyword
          rule colon -> scope punctuation
          rule number -> scope number.integer
        }
      SEMALUME
      input: "hello:42"
    }
  end

  def theme_source(name)
    <<~SMLT
      semalume_theme "#{name}" {
        name "#{name}"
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
        selector "keyword" {
          foreground "#0000ff"
        }
        selector "punctuation" {
          foreground "#00ff00"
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
  end

  def build_fixture(config)
    id = config.fetch(:id)
    vocabulary_path = File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__)
    raise "vocabulary not found: #{vocabulary_path}" unless File.file?(vocabulary_path)

    Dir.mktmpdir do |dir|
      grammar_path = File.join(dir, "#{id}.parg")
      File.write(grammar_path, config.fetch(:grammar_source))
      grammar = Semalume::PargSource.compile(grammar_path)
      grammar_json = Semalume::CanonicalJSON.pretty(grammar.envelope)

      semantics_path = File.join(dir, "#{id}.smls")
      File.write(semantics_path, config.fetch(:semantics_source))
      result = Semalume::Compiler.compile(semantics_path, vocabulary_path: vocabulary_path)
      raise "classification compile failed: #{result.diagnostics.map(&:to_s)}" unless result.ok

      classification_json = Semalume::CanonicalJSON.pretty(result.artifact)

      theme_path = File.join(dir, "#{id}.slt")
      File.write(theme_path, theme_source(id))
      theme = Semalume::ModelDSL.compile_theme(
        File.read(theme_path),
        vocabulary: Semalume::Vocabulary.load(vocabulary_path),
        source_path: theme_path
      )
      theme_json = Semalume::CanonicalJSON.pretty(theme)
      vocabulary_json = File.read(vocabulary_path)

      args = [grammar_json, classification_json, theme_json, vocabulary_json].map do |text|
        Ractor.make_shareable(text.dup)
      end
      [args, Ractor.make_shareable(config.fetch(:input).dup)]
    end
  end

  def run(grammar_json, classification_json, theme_json, vocabulary_json, input)
    runtime = Semalume::Runtime.new(grammar_json: grammar_json,
                                    classification_json: classification_json)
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

  def evaluate_in_ractors(workloads)
    if defined?(Ractor::Port)
      ports = Array.new(workloads.length) { Ractor::Port.new }
      workloads.zip(ports).each do |(args, input), port|
        Ractor.new(*args, input, port) do |g, c, t, v, source, output|
          output.send(SemalumeRactorSpec.guarded_run(g, c, t, v, source))
        end
      end
      ports.map(&:receive)
    else
      workers = workloads.map do |args, input|
        Ractor.new(*args, input) do |g, c, t, v, source|
          SemalumeRactorSpec.guarded_run(g, c, t, v, source)
        end
      end
      workers.map(&:take)
    end
  end
end

demo_args, demo_input = SemalumeRactorSpec.build_fixture(SemalumeRactorSpec.demo_fixture)
other_args, other_input = SemalumeRactorSpec.build_fixture(SemalumeRactorSpec.other_fixture)
demo_baseline = SemalumeRactorSpec.run(*demo_args, demo_input)
other_baseline = SemalumeRactorSpec.run(*other_args, other_input)

spec("runs the native runtime inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_in_ractors([[demo_args, demo_input]]).first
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
  check(result == demo_baseline, "Ractor result matches main-thread baseline")
end

spec("runs native runtimes concurrently in multiple Ractors") do
  results = SemalumeRactorSpec.evaluate_in_ractors([
    [demo_args, demo_input],
    [other_args, other_input]
  ])
  check(results.length == 2, "two Ractor results")
  results.each { |result| check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}") }
  check(results[0] == demo_baseline, "demo Ractor result matches main-thread baseline")
  check(results[1] == other_baseline, "other Ractor result matches main-thread baseline")
  check(results[0] != results[1], "different languages produce different results")
  check(results[1][:roles].include?("keyword"), "keyword role inside Ractor")
  check(results[1][:roles].include?("punctuation"), "punctuation role inside Ractor")
end

puts "ractor specs: #{FAILURES.empty? ? 'all passed' : "#{FAILURES.length} failed"}"
exit(FAILURES.empty? ? 0 : 1)
