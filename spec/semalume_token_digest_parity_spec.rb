# frozen_string_literal: true

require "digest"
require "json"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

ROOT = File.expand_path("../..", __dir__)
FIXTURE_PATH = File.join(ROOT, "grammars", "conformance", "token-stream-digests.json")
unless File.file?(FIXTURE_PATH)
  puts "token-stream digest parity: skipped (missing #{FIXTURE_PATH})"
  exit 0
end
FIXTURE = JSON.parse(File.read(FIXTURE_PATH))
SHARD = ENV["SEMALUME_PARITY_SHARD"]
REQUIRE_ALL = %w[1 true].include?(ENV["SEMALUME_PARITY_REQUIRE_ALL"])

failures = []
checked = 0
skipped = 0

FIXTURE.fetch("languages").each do |language|
  vectors = FIXTURE.fetch("vectors").select do |vector|
    vector["language"] == language &&
      (SHARD.nil? || vector["shard"] == SHARD.to_i)
  end
  next if vectors.empty?

  base = File.join(ROOT, "build", "artifacts", "languages", language, language)
  unless File.file?("#{base}.parg.json") && File.file?("#{base}.smls.json")
    skipped += vectors.length
    next
  end

  embedded = vectors.first.fetch("embedded", []).map do |dependency|
    dependency_base = File.join(ROOT, "build", "artifacts", "languages", dependency, dependency)
    {
      language: dependency,
      grammar_json: File.read("#{dependency_base}.parg.json"),
      classification_json: File.read("#{dependency_base}.smls.json")
    }
  end
  runtime = Semalume::Runtime.new(
    grammar_json: File.read("#{base}.parg.json"),
    classification_json: File.read("#{base}.smls.json"),
    language: language,
    embedded: embedded
  )
  vectors.each do |vector|
    stream = runtime.tokenize(vector.fetch("input"))
    actual = Digest::SHA256.hexdigest(stream.canonical_json)
    if actual != vector.fetch("stream_sha256")
      failures << "#{vector.fetch('name')}: expected #{vector['stream_sha256']}, got #{actual}"
    end
    checked += 1
  end
end

raise "digest parity skipped #{skipped} vectors" if REQUIRE_ALL && skipped.positive?
raise "digest parity checked no vectors" unless checked.positive?
raise failures.join("\n") unless failures.empty?

puts "token-stream digest parity: #{checked} checked, #{skipped} skipped"
