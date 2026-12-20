#!/usr/bin/env ruby
# frozen_string_literal: true

# Verifies the installed semalume platform gem works from a clean install
# (not the source checkout): native extension loads, bundled data resolves,
# and tokenization/rendering work.

require "json"
require "semalume"

def fail!(message)
  warn "FAIL: #{message}"
  exit 1
end

puts "Test 1: Loading semalume..."
require "semalume/runtime"
fail!("SemalumeNative::Runtime not defined (native extension missing)") unless defined?(SemalumeNative::Runtime)
puts "  PASS: native extension loaded"

puts "Test 2: Resolving bundled data..."
catalog = Semalume::Catalog.new
ids = catalog.language_ids
fail!("bundled data has no languages") if ids.empty?
fail!("json language missing from bundled data") unless ids.include?("json")
fail!("unknown language should resolve to nil") unless catalog.resolve_language("no-such-language").nil?
fail!("rb alias should resolve to ruby") unless catalog.resolve_language("rb") == "ruby"
puts "  PASS: #{ids.length} languages in bundled data"

puts "Test 3: Tokenizing JSON..."
input = '{"a": [1, true]}'
stream = catalog.tokenize("json", input)
fail!("token stream is empty") if stream.tokens.empty?
fail!("token stream does not reconstruct input") unless stream.reconstructs?(input)
puts "  PASS: #{stream.tokens.length} tokens"

puts "Test 4: Rendering HTML and CSS..."
html = catalog.runtime("json").render_html(input, theme_json: catalog.theme_json("github"))
fail!("render_html produced no markup") unless html.include?("<span")
css = catalog.css(theme: "github", scope: "sourcecode")
fail!("scoped CSS missing selector") unless css.include?("sourcecode .sl-keyword{")
puts "  PASS: render_html and scoped CSS"

puts "Test 5: Semantic stream..."
payload = JSON.parse(catalog.semantic_stream_json("json", input))
fail!("wrong semantic stream kind") unless payload["kind"] == "semalume.semantic-stream"
fail!("wrong semantic stream language") unless payload["language"] == "json"
semantic = catalog.semantic_stream("json", input)
fail!("typed semantic stream kind") unless semantic.kind == "semalume.semantic-stream"
fail!("typed semantic stream language") unless semantic.language == "json"
fail!("typed semantic stream provenance") unless semantic.provenance.engine_name == "semalume-rs"
fail!("typed semantic stream id") unless semantic.id.to_s.start_with?("sha256:")
fail!("typed semantic stream tokens") unless semantic.tokens.length == payload["tokens"].length && semantic.reconstructs?(input)
puts "  PASS: semantic stream"

puts "Test 6: Typed runtime result objects..."
runtime = catalog.runtime("json")
tokens = runtime.semantic_tokens(input)
fail!("semantic tokens legend") unless tokens.legend.token_types.is_a?(Array) && !tokens.data.empty?
fail!("semantic tokens encoding") unless tokens.encoding == "utf-16"
editor = runtime.editor_tokens(input)
fail!("editor tokens kind") unless editor.kind == "semalume.editor-tokens"
fail!("editor tokens data") unless !editor.data.empty?
formatted = runtime.format(input)
fail!("format result") unless formatted.kind == "semalume.format-edits" && formatted.formatted.is_a?(String)
tree = runtime.cst(input)
fail!("cst complete") unless tree.complete? && tree.root_node
fail!("cst nodes") unless tree.nodes.any?(&:leaf?)
fail!("cst text slice") unless !tree.text(input, tree.root).empty?
presentation = runtime.present(input, theme_json: catalog.theme_json("github"),
                                      vocabulary_json: catalog.vocabulary_json)
fail!("presentation kind") unless presentation.kind == "semalume.presentation"
fail!("presentation theme") unless presentation.theme.id == "github"
fail!("presentation spans") unless presentation.spans.any? && presentation.spans.first.style.foreground.is_a?(String)
puts "  PASS: typed result objects"

puts ""
puts "All tests passed!"
exit 0
