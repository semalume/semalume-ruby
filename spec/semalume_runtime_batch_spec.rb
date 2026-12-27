# frozen_string_literal: true

require "json"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

ROOT = File.expand_path("../..", __dir__)
LANGUAGE = "json"
BASE = File.join(ROOT, "build", "artifacts", "languages", LANGUAGE, LANGUAGE)

runtime = Semalume::Runtime.new(
  grammar_json: File.read("#{BASE}.parg.json"),
  classification_json: File.read("#{BASE}.smls.json"),
  language: LANGUAGE
)

prepared = runtime.precompile
raise "precompile prepared no plans" unless prepared.positive?
raise "precompile is not idempotent" unless runtime.precompile == prepared

inputs = [
  "{\"a\": [1, true, null], \"b\": \"x\\n\"}",
  "{\"nested\": {\"a\": [{\"b\": 1}, {\"c\": 2}]}}",
  "{\"unicode\": \"é😀\", \"empty\": []}",
  "{\"a\": 1} garbage",
  "{\"unterminated\": [1, 2,"
]

batch = runtime.tokenize_batch(inputs)
raise "batch length mismatch" unless batch.length == inputs.length

inputs.each_with_index do |input, index|
  expected = runtime.tokenize(input)
  actual = batch[index]
  raise "batch parity failed at #{index}" unless actual.canonical_json == expected.canonical_json
  raise "batch reconstruct failed at #{index}" unless actual.reconstructs?(input)
end

puts "runtime precompile/batch: #{prepared} prepared plans, #{batch.length} batch streams"
