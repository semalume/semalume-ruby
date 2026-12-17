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
  check(css.start_with?("sourcecode .sl-root"), "scoped root selector")
  unscoped = catalog.css(theme: "github")
  check(unscoped.start_with?(".sl-root"), "unscoped selector")
  check(catalog.theme_json("github").include?("semalume.theme"), "theme package loaded")
  check(catalog.theme_path("missing-theme").nil?, "unknown theme is nil")
end

puts "catalog specs: #{failures.zero? ? 'all passed' : "#{failures} failed"}"
exit(failures.zero? ? 0 : 1)
