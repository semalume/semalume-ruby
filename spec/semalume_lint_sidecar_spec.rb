# frozen_string_literal: true

# PARG lint sidecar specs (semalume/grammars#35): compile-time lint
# metadata is excluded from the runtime envelope (lint: :omit) and sealed
# as <id>.parg.meta.json beside the grammar artifact.

require "json"
require "tmpdir"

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

Dir.mktmpdir do |dir|
  path = File.join(dir, "demo.parg")
  File.write(path, <<~PARG)
    grammar Demo version "1.0.0" {
      ident = ( 1*( %x61-7A ) ) as ident
      number = ( 1*( %x30-39 ) ) as number
      stmt = ident number
      entry main: stmt
      test main { accept "ab12" }
    }
  PARG

  spec.call("compiles with lint metadata out of the runtime envelope") do
    source = Semalume::PargSource.compile(path)
    envelope = source.envelope
    raise "envelope still carries lint" if envelope.key?("lint")
    raise "missing envelope schema_version" unless envelope["schema_version"] == "1.0.0"
    raise "missing lint_meta" unless source.lint_meta.is_a?(Hash) && source.lint_meta.key?("order_warnings")
  end

  spec.call("drops environment-dependent producer metadata from the envelope") do
    source = Semalume::PargSource.compile(path)
    envelope = source.envelope
    raise "unicode_tables leaked into envelope" if envelope.key?("unicode_tables")
    raise "compiler_version leaked into envelope" if envelope.key?("compiler_version")
    expected = Parsanol::PARG::Compiler.checksum(envelope)
    raise "checksum not recomputed" unless envelope["checksum"] == expected
  end

  spec.call("seals the lint sidecar bound to the envelope checksum") do
    source = Semalume::PargSource.compile(path)
    sidecar = JSON.parse(source.lint_meta_json)
    raise "wrong kind" unless sidecar["kind"] == "parg.lint-meta"
    raise "wrong schema version" unless sidecar["schema_version"] == "1.0.0"
    raise "checksum mismatch" unless sidecar["artifact_checksum"] == source.envelope["checksum"]
    raise "missing lint payload" unless sidecar["lint"].is_a?(Hash)
    raise "missing trailing newline" unless source.lint_meta_json.end_with?("\n")
  end
end

puts "#{count} lint sidecar specs passed"
exit(failures.zero? ? 0 : 1)
