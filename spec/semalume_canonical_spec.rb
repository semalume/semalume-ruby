# frozen_string_literal: true

# Canonical JSON conformance specs: asserts Semalume::CanonicalJSON matches the
# shared golden vectors and error vectors in
# grammars/conformance/canonical-json.json (SML 9 Clause 10 profile).
# Runs with `ruby -Ilib spec/semalume_canonical_spec.rb`.

require "json"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

$canonical_failures = 0

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(4).join("\n")
  $canonical_failures += 1
end

def check(condition, message)
  raise message unless condition
end

conformance_path = File.expand_path("../../grammars/conformance/canonical-json.json", __dir__)
raise "canonical conformance fixture not found: #{conformance_path}" unless File.file?(conformance_path)

fixture = JSON.parse(File.read(conformance_path))

spec("matches the shared canonical JSON golden vectors") do
  check(fixture["kind"] == "semalume.canonical-json-conformance", "fixture kind")
  fixture.fetch("vectors").each do |vector|
    value = JSON.parse(vector.fetch("input_json"))
    actual = Semalume::CanonicalJSON.generate(value)
    check(actual == vector.fetch("canonical"),
          "#{vector['name']}: got #{actual.inspect}, expected #{vector['canonical'].inspect}")
  end
end

spec("matches the shared checksum exclusion vectors") do
  fixture.fetch("checksum_vectors").each do |vector|
    value = JSON.parse(vector.fetch("input_json"))
    excluded = Array(vector.fetch("excluded"))
    stripped = value.reject { |key, _| excluded.include?(key) }
    check(Semalume::CanonicalJSON.generate(stripped) == vector.fetch("canonical"),
          "#{vector['name']}: stripped canonical mismatch")
    actual = Semalume::CanonicalJSON.checksum(value, excluded: excluded)
    check(actual == vector.fetch("checksum"),
          "#{vector['name']}: checksum #{actual} != #{vector['checksum']}")
  end
end

spec("rejects shared invalid canonical values") do
  fixture.fetch("error_vectors").each do |vector|
    rejected = false
    begin
      value = JSON.parse(vector.fetch("input_json"))
      Semalume::CanonicalJSON.generate(value)
    rescue JSON::ParserError, JSON::GeneratorError, ArgumentError
      rejected = true
    end
    check(rejected, "#{vector['name']} was accepted")
  end
end

puts "canonical specs: #{$canonical_failures.zero? ? 'all passed' : "#{$canonical_failures} failed"}"
exit($canonical_failures.zero? ? 0 : 1)
