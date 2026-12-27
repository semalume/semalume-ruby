# frozen_string_literal: true

require "json"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

ROOT = File.expand_path("../..", __dir__)
FIXTURE = JSON.parse(File.read(File.join(ROOT, "grammars", "conformance", "token-stream.json")))

failures = 0

FIXTURE["vectors"].each do |vector|
  language = vector.fetch("language")
  base = File.join(ROOT, "build", "artifacts", "languages", language, language)
  embedded = vector.fetch("embedded", []).map do |entry|
    embedded_base = File.join(ROOT, "build", "artifacts", "languages", entry, entry)
    {
      language: entry,
      grammar_json: File.read("#{embedded_base}.parg.json"),
      classification_json: File.read("#{embedded_base}.smls.json"),
    }
  end
  runtime = Semalume::Runtime.new(
    grammar_json: File.read("#{base}.parg.json"),
    classification_json: File.read("#{base}.smls.json"),
    language: language,
    embedded: embedded
  )
  payload = JSON.parse(runtime.tokenize_json(vector.fetch("input")))
  tokens = payload.fetch("tokens")
  diagnostics = payload.fetch("diagnostics").map do |diagnostic|
    diagnostic.slice("code", "severity", "message", "offset", "endOffset", "line", "column")
  end
  next if tokens == vector.fetch("tokens") && diagnostics == vector.fetch("diagnostics")

  failures += 1
  puts "FAIL - token-stream vector #{vector.fetch('name')}"
  puts "tokens: #{tokens.inspect}"
  puts "diagnostics: #{diagnostics.inspect}"
end

if failures.zero?
  puts "token-stream parity: all #{FIXTURE['vectors'].length} vectors passed"
else
  abort "token-stream parity failed for #{failures} vector(s)"
end
