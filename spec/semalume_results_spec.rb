# frozen_string_literal: true

# Test suite for the typed runtime result objects (no native extension needed).
# Runs with `ruby -Ilib -Ispec spec/semalume_results_spec.rb`.

require "json"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

failures = 0

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  failures += 1
end

spec("SemanticStream exposes typed source, provenance, tokens and diagnostics") do
  payload = {
    "kind" => "semalume.semantic-stream",
    "schema_version" => "1.0.0",
    "language" => "json",
    "entry" => "main",
    "source" => { "encoding" => "utf-8", "byte_length" => 5, "sha256" => "sha256:abc" },
    "provenance" => {
      "grammar_checksum" => "sha256:g", "grammar_source_hash" => "sha256:gs",
      "semantics_checksum" => "sha256:s", "semantics_source_hash" => "sha256:ss",
      "vocabulary_version" => "1.0.0", "engine_name" => "semalume-rs", "engine_version" => "0.1.14",
    },
    "tokens" => [{ "offset" => 0, "length" => 5, "line" => 1, "column" => 1,
                   "role" => "text", "modifiers" => [] }],
    "diagnostics" => [{ "code" => "recovery", "severity" => "warning", "message" => "x",
                        "offset" => 1, "endOffset" => 2, "line" => 1, "column" => 2 }],
    "id" => "sha256:id",
  }
  stream = Semalume::SemanticStream.new(payload)
  raise "kind" unless stream.kind == "semalume.semantic-stream"
  raise "source" unless stream.source.byte_length == 5 && stream.source.sha256 == "sha256:abc"
  raise "provenance" unless stream.provenance.engine_name == "semalume-rs"
  raise "tokens" unless stream.tokens.length == 1 && stream.tokens.first.role == "text"
  raise "reconstruct" unless stream.reconstructs?("12345")
  diagnostic = stream.diagnostics.first
  raise "diagnostic" unless diagnostic.warning? && diagnostic.end_offset == 2 && diagnostic.column == 2
end

spec("TokenStream exposes typed tokens and StreamDiagnostic diagnostics") do
  payload = {
    "language" => "json",
    "entry" => "main",
    "tokens" => [{ "offset" => 0, "length" => 3, "line" => 1, "column" => 1,
                   "role" => "text", "modifiers" => [] }],
    "diagnostics" => [
      { "code" => "recovery", "severity" => "error", "message" => "bad",
        "offset" => 1, "endOffset" => 2, "line" => 1, "column" => 2 },
    ],
  }
  stream = Semalume::TokenStream.new(payload)
  raise "tokens" unless stream.tokens.first.role == "text"
  diagnostic = stream.diagnostics.first
  raise "typed diagnostic" unless diagnostic.is_a?(Semalume::StreamDiagnostic)
  raise "diagnostic" unless diagnostic.error? && diagnostic.code == "recovery" && diagnostic.end_offset == 2
  raise "errors" unless stream.errors.map(&:code) == ["recovery"]
  raise "reconstructs" unless stream.reconstructs?("abc")
end

spec("Encoded token results expose legend, encoding, result id and data") do
  payload = {
    "kind" => "semalume.semantic-tokens",
    "encoding" => "utf-16",
    "resultId" => "rid",
    "legend" => { "tokenTypes" => %w[text keyword], "tokenModifiers" => %w[bold] },
    "data" => [0, 1, 1, 0],
  }
  tokens = Semalume::SemanticTokens.new(payload)
  raise "kind" unless tokens.kind == "semalume.semantic-tokens"
  raise "encoding" unless tokens.encoding == "utf-16" && tokens.result_id == "rid"
  raise "legend type" unless tokens.legend.type_name(1) == "keyword"
  raise "legend modifiers" unless tokens.legend.modifier_names(1) == ["bold"]
  raise "data" unless tokens.data == [0, 1, 1, 0]
end

spec("FormatResult exposes edits and formatted output") do
  payload = {
    "kind" => "semalume.format-edits",
    "language" => "json",
    "mode" => "full",
    "edits" => [{ "start" => 1, "end" => 2, "newText" => " " }],
    "formatted" => "{ }",
  }
  result = Semalume::FormatResult.new(payload)
  raise "changed" unless result.changed?
  edit = result.edits.first
  raise "edit" unless edit.start == 1 && edit.end_offset == 2 && edit.new_text == " "
  raise "range" unless edit.range == (1...2)
  raise "formatted" unless result.formatted == "{ }"
end

spec("Cst exposes nodes, root, children and text slices") do
  payload = {
    "kind" => "semalume.cst",
    "schema_version" => "1.0.0",
    "text_hash" => "sha256:hash",
    "complete" => true,
    "root" => 0,
    "nodes" => [
      { "id" => 101, "kind" => "document", "start" => 0, "end" => 5, "children" => [1, 2],
        "recovery" => false, "trivia" => false },
      { "id" => 102, "kind" => "token", "start" => 0, "end" => 3, "role" => "text",
        "children" => [], "recovery" => false, "trivia" => false },
      { "id" => 103, "kind" => "trivia", "start" => 3, "end" => 5, "children" => [],
        "recovery" => false, "trivia" => true },
    ],
  }
  tree = Semalume::Cst.new(payload)
  raise "complete" unless tree.complete? && tree.root_node.kind == "document"
  raise "root index" unless tree.root_node.id == 101
  raise "node_by_id" unless tree.node_by_id(102).kind == "token"
  raise "children" unless tree.children_of(tree.root).map(&:id) == [102, 103]
  leaf = tree.node(1)
  raise "leaf" unless leaf.leaf? && !leaf.recovery? && leaf.range == (0...3)
  raise "trivia" unless tree.node(2).trivia?
  raise "text" unless tree.text("abc  ", leaf) == "abc"
end

spec("Presentation exposes theme, spans and resolved style") do
  payload = {
    "kind" => "semalume.presentation",
    "schema_version" => "1.0.0",
    "medium" => "neutral",
    "vocabulary_version" => "1.0.0",
    "theme" => { "id" => "github", "version" => "1.0.0", "checksum" => "sha256:t" },
    "profile" => nil,
    "media" => %w[html css ansi],
    "spans" => [
      { "offset" => 0, "length" => 3, "text" => "abc", "role" => "text", "modifiers" => [],
        "language" => nil,
        "style" => { "foreground" => "#111111", "background" => "#ffffff", "bold" => true,
                     "italic" => false, "underline" => false, "overline" => false,
                     "strikethrough" => false, "superscript" => false, "subscript" => false,
                     "highlight" => nil, "font_family" => nil, "font_style" => nil,
                     "font_weight" => nil, "font_width" => nil } },
    ],
  }
  presentation = Semalume::Presentation.new(payload)
  raise "theme" unless presentation.theme.id == "github"
  raise "profile" unless presentation.profile.nil?
  span = presentation.spans.first
  raise "span" unless span.range == (0...3) && span.style.foreground == "#111111"
  raise "bold" unless span.style.bold && !span.style.italic
end

puts "specs: #{failures.zero? ? "all passed" : "#{failures} failed"}"
exit(failures.zero? ? 0 : 1)
