# frozen_string_literal: true

# Ractor safety spec for the semalume_native extension.
# Runs with `ruby -Ilib spec/semalume_ractor_spec.rb` after building the
# native extension (e.g. `bundle exec rake compile`).

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "json"
require "semalume"

failures = 0

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(4).join("\n")
  failures += 1
end

def check(condition, message)
  raise message unless condition
end

module SemalumeRactorSpec
  module_function

  def run
    catalog = Semalume::Catalog.new
    runtime = catalog.runtime("json")
    input = '{"a": [1, true]}'
    format = runtime.format('{"a":1}')
    {
      language: catalog.resolve_language("json"),
      present: runtime.present_json(input, theme_json: catalog.theme_json("metanorma"),
                                    vocabulary_json: catalog.vocabulary_json),
      token_count: runtime.tokenize(input).tokens.length,
      semantic: runtime.semantic_stream_json(input),
      semantic_tokens: runtime.semantic_tokens(input).data.length,
      html: runtime.render_html(input, theme_json: catalog.theme_json("github")),
      css: Semalume::Runtime.render_css(theme_json: catalog.theme_json("github"),
                                        vocabulary_json: catalog.vocabulary_json),
      cst_complete: runtime.cst(input).complete?,
      format_kind: format.kind,
      format_formatted: format.formatted
    }
  end

  def guarded_run
    run
  rescue Exception => error
    { error: "#{error.class}: #{error.message}",
      backtrace: Array(error.backtrace).first(5) }
  end

  def evaluate_in_ractors(count)
    if defined?(Ractor::Port)
      ports = Array.new(count) { Ractor::Port.new }
      workers = ports.map do |port|
        Ractor.new(port) { |output| output.send(SemalumeRactorSpec.guarded_run) }
      end
      ports.map(&:receive)
    else
      workers = Array.new(count) do
        Ractor.new { SemalumeRactorSpec.guarded_run }
      end
      workers.map(&:take)
    end
  end
end

spec("runs the native runtime inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_in_ractors(1).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result[:language] == "json", "language resolution inside Ractor")
  check(JSON.parse(result[:present])["kind"] == "semalume.presentation",
        "present_json kind inside Ractor")
  check(result[:token_count].positive?, "tokenize inside Ractor")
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
  results = SemalumeRactorSpec.evaluate_in_ractors(2)
  check(results.length == 2, "two Ractor results")
  results.each { |result| check(!result[:error], "Ractor error: #{result[:error]}") }
  check(results[0] == results[1], "Ractor results are deterministic")
end

puts "ractor specs: #{failures.zero? ? 'all passed' : "#{failures} failed"}"
exit(failures.zero? ? 0 : 1)
