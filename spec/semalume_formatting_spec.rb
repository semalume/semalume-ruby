# frozen_string_literal: true

# Formatting model DSL specs: SML4 formatting sources compile through
# ModelDSL into canonical `semalume.formatting` artifacts, including the
# block-document constructs (headings, fences, lists, tables, callouts),
# and emit back to equivalent DSL source.

require "json"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

failures = 0
count = 0

spec = lambda do |name, &block|
  block.call
  count += 1
  puts "ok - #{name}"
rescue StandardError => e
  failures += 1
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(5).join("\n")
end

grammars = File.expand_path("../../grammars", __dir__)
formatting_dir = File.join(grammars, "formatting")

spec.call("compiles the json formatting model without block constructs") do
  artifact = Semalume::ModelDSL.compile_formatting(File.read(File.join(formatting_dir, "json.smlf")))
  raise "wrong kind" unless artifact["kind"] == "semalume.formatting"
  raise "wrong language" unless artifact["language"] == "json"
  raise "missing pairs" unless artifact["constructs"]["pairs"].is_a?(Array) && artifact["constructs"]["pairs"].length == 2
  raise "unexpected blocks key" if artifact["constructs"].key?("blocks")
end

spec.call("compiles the markdown block formatting model") do
  artifact = Semalume::ModelDSL.compile_formatting(File.read(File.join(formatting_dir, "markdown.smlf")))
  blocks = artifact["constructs"]["blocks"] or raise "missing blocks"
  raise "heading spec" unless blocks["headings"] == [
    { "marker" => "#", "max_level" => 6, "space_after" => true, "trim_indent" => true },
  ]
  raise "fence specs" unless blocks["fences"].map { |f| f["marker"] } == ["```", "~~~"]
  raise "fence info" unless blocks["fences"].all? { |f| f["allow_info"] == true && f["min_length"] == 3 }
  raise "list spec" unless blocks["lists"] == [
    { "bullets" => ["-", "*", "+"], "ordered" => [".", ")"], "repeat" => false, "indent" => "content" },
  ]
  raise "table spec" unless blocks["tables"] == [{ "delimiter" => "|", "align_columns" => true }]
  raise "on type trigger" unless artifact["constructs"]["on_type_triggers"] == ["\n"]
end

spec.call("compiles the adoc block formatting model") do
  artifact = Semalume::ModelDSL.compile_formatting(File.read(File.join(formatting_dir, "adoc.smlf")))
  blocks = artifact["constructs"]["blocks"] or raise "missing blocks"
  raise "heading spec" unless blocks["headings"] == [
    { "marker" => "=", "max_level" => 5, "space_after" => true, "trim_indent" => true },
  ]
  raise "fence specs" unless blocks["fences"].map { |f| f["marker"] } == ["----", "...."]
  raise "list spec" unless blocks["lists"] == [
    { "bullets" => ["*"], "ordered" => ["."], "repeat" => true, "indent" => "content" },
  ]
  raise "callout spec" unless blocks["callouts"] == [
    { "open" => "<", "close" => ">", "align_columns" => true },
  ]
end

spec.call("block formatting models round-trip through formatting_to_dsl") do
  %w[json markdown adoc].each do |language|
    source = File.read(File.join(formatting_dir, "#{language}.smlf"))
    artifact = Semalume::ModelDSL.compile_formatting(source)
    emitted = Semalume::ModelDSL.formatting_to_dsl(artifact)
    recompiled = Semalume::ModelDSL.compile_formatting(emitted)
    raise "#{language} round-trip mismatch\n#{emitted}" unless artifact == recompiled
  end
end

spec.call("rejects unknown formatting block kinds and fields") do
  unknown_kind = <<~SMLF
    semalume_formatting "demo" {
      block widget {
        marker "!"
      }
    }
  SMLF
  begin
    Semalume::ModelDSL.compile_formatting(unknown_kind)
    raise "expected unknown block kind error"
  rescue Semalume::ModelDSL::Error => e
    raise "wrong message: #{e.message}" unless e.message.include?("unknown formatting block")
  end

  unknown_field = <<~SMLF
    semalume_formatting "demo" {
      block heading {
        marker "#"
        garbled true
      }
    }
  SMLF
  begin
    Semalume::ModelDSL.compile_formatting(unknown_field)
    raise "expected unknown field error"
  rescue Semalume::ModelDSL::Error => e
    raise "wrong message: #{e.message}" unless e.message.include?("unknown field")
  end

  missing_marker = <<~SMLF
    semalume_formatting "demo" {
      block heading {
        max_level 4
      }
    }
  SMLF
  begin
    Semalume::ModelDSL.compile_formatting(missing_marker)
    raise "expected marker error"
  rescue Semalume::ModelDSL::Error => e
    raise "wrong message: #{e.message}" unless e.message.include?("marker")
  end
end

puts "#{count} formatting model specs passed"
exit(failures.zero? ? 0 : 1)
