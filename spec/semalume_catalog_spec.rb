# frozen_string_literal: true

# Test suite for the Semalume::Catalog highlighter facade.
# Runs with `ruby -Ilib spec/semalume_catalog_spec.rb`.

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

failures = 0
assertions = 0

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

data_dir = File.expand_path("../../build/artifacts", __dir__)
catalog = Semalume::Catalog.new(data_dir: data_dir)

spec("resolves languages by id, alias, filename glob, and case") do
  check(catalog.resolve_language("json") == "json", "exact id")
  check(catalog.resolve_language("JSON") == "json", "case-insensitive id")
  check(catalog.resolve_language("rb") == "ruby", "alias rb")
  check(catalog.resolve_language("*.rb") == "ruby", "filename glob")
  check(catalog.resolve_language("rb") == "ruby", "filename extension")
  check(catalog.resolve_language("no-such-language").nil?, "unknown language is nil")
  check(catalog.language_ids.include?("ruby"), "language index includes ruby")
  check(catalog.language_info("rb").default_entry == "main", "default entry")
end

spec("tokenizes through a cached runtime") do
  stream = catalog.tokenize("json", '{"a": [1, true]}')
  check(stream.reconstructs?('{"a": [1, true]}'), "token stream reconstructs input")
  check(stream.tokens.any? { |t| t.role == "entity.name.label" }, "semantic roles present")
  check(catalog.runtime("json").equal?(catalog.runtime("json")), "runtime cached")
  check(catalog.runtime("rb").equal?(catalog.runtime("ruby")), "runtime cached by alias")
end

spec("resolves embedded-language closures") do
  stream = catalog.tokenize("html", "<script>var x = 1;</script>\n")
  check(stream.tokens.any? { |t| t.language == "javascript" }, "embedded javascript tokens")
end

spec("renders scoped theme CSS") do
  css = catalog.css(theme: "github", scope: "sourcecode")
  check(css.include?("sourcecode .sl-keyword{"), "scoped role selector")
  check(css.start_with?("sourcecode{color:"), "scoped root selector")
  unscoped = catalog.css(theme: "github")
  check(unscoped.start_with?(".sl-root"), "unscoped selector")
  check(catalog.theme_json("github").include?("semalume.theme"), "theme package loaded")
  check(catalog.theme_path("missing-theme").nil?, "unknown theme is nil")
end

spec("emits semantic stream with source identity and provenance") do
  payload = JSON.parse(catalog.semantic_stream_json("json", '{"a": [1, true]}'))
  check(payload["kind"] == "semalume.semantic-stream", "stream kind")
  check(payload["schema_version"] == "1.0.0", "stream schema")
  check(payload["language"] == "json", "stream language")
  check(payload["source"]["byte_length"] == 16, "stream byte length")
  check(payload["source"]["sha256"].start_with?("sha256:"), "stream source hash")
  check(payload["provenance"]["engine_name"] == "semalume-rs", "stream engine")
  check(payload["provenance"]["semantics_checksum"].start_with?("sha256:"), "stream pin")
  check(payload["id"].start_with?("sha256:"), "stream id")
  check(payload["tokens"].sum { |token| token["length"] } == 16, "stream coverage")
end

spec("matches shared conformance fixtures for format results and typed errors") do
  conformance_dir = File.expand_path("../../grammars/conformance", __dir__)
  format_fixture = JSON.parse(File.read(File.join(conformance_dir, "format-result.json")))
  model_json = File.read(File.expand_path("../../build/artifacts/formatting/json.smlf.json", __dir__))
  runtime = catalog.runtime("json")
  format_fixture["vectors"].each do |vector|
    result = JSON.parse(runtime.format_json(vector["input"], model_json: model_json))
    check(result["formatted"] == vector["formatted"], "format vector #{vector["name"]}")
    check(result["edits"].length == vector["edit_count"], "format edit count #{vector["name"]}")
    format_fixture["profile"]["result_fields"].each do |field|
      check(result.key?(field), "format result lacks #{field}")
    end
    result["edits"].each do |edit|
      format_fixture["profile"]["edit_fields"].each do |field|
        check(edit.key?(field), "format edit lacks #{field}")
      end
    end
  end

  error_fixture = JSON.parse(File.read(File.join(conformance_dir, "engine-errors.json")))
  vectors = error_fixture["vectors"].to_h { |vector| [vector["code"], vector] }
  unknown = begin
    runtime.tokenize_json('{"a": 1}', entry: "no_such_entry")
    nil
  rescue StandardError => e
    e
  end
  check(unknown.is_a?(Semalume::NotFoundError), "expected NotFoundError, got #{unknown.class}")
  vectors["unknown_entry"]["details"].each do |key, value|
    check(unknown.details[key] == value, "unknown-entry detail #{key}")
  end
  encoding = begin
    runtime.semantic_tokens_json('{"a": 1}', encoding: "utf-7")
    nil
  rescue StandardError => e
    e
  end
  check(encoding.is_a?(Semalume::InputError), "expected InputError, got #{encoding.class}")
  vectors["unsupported_encoding"]["details"].each do |key, value|
    check(encoding.details[key] == value, "unsupported-encoding detail #{key}")
  end
end

puts "catalog specs: #{failures.zero? ? 'all passed' : "#{failures} failed"}"
exit(failures.zero? ? 0 : 1)
