# frozen_string_literal: true

# Test suite for the shared Semalume data cache, `semalume data` CLI, and
# collection/lockfile resolution (#15, #16).
# Runs with `ruby -Ilib spec/semalume_data_spec.rb`.

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

$spec_failures = 0

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(6).join("\n")
  $spec_failures += 1
end

def check(condition, message)
  raise message unless condition
end

def expect_error(klass, *fragments)
  yield
  raise "expected #{klass} to be raised"
rescue StandardError => e
  raise "expected #{klass}, got #{e.class}: #{e.message}" unless e.is_a?(klass)

  fragments.each do |fragment|
    unless e.message.include?(fragment)
      raise "expected #{fragment.inspect} in error message #{e.message.inspect}"
    end
  end
  e
end

def run_cli(*args)
  out = StringIO.new
  err = StringIO.new
  status = Semalume::CLI.run(args, stdout: out, stderr: err)
  [status, out.string, err.string]
end

def sha256_bytes(bytes)
  "sha256:#{Digest::SHA256.hexdigest(bytes)}"
end

def sha256_file(path)
  sha256_bytes(File.binread(path))
end

ARTIFACTS = File.expand_path("../../build/artifacts", __dir__)
FIXTURE_LANGUAGES = %w[css html javascript json].freeze

def artifact_bytes(relative)
  File.binread(File.join(ARTIFACTS, relative))
end

def artifact_json(relative)
  JSON.parse(artifact_bytes(relative))
end

def fixture_direct_embedded_map
  @fixture_direct_embedded_map ||= FIXTURE_LANGUAGES.to_h do |id|
    semantics = artifact_json("languages/#{id}/#{id}.smls.json")
    [id, Semalume::ArtifactVerify.direct_embedded_languages(semantics)]
  end
end

def fixture_embedded_closure(id)
  Semalume::ArtifactVerify.embedded_closure(id, fixture_direct_embedded_map)
end

def language_provenance(id, version)
  grammar_value = JSON.parse(language_file_bytes(id, "grammar", version))
  semantics_value = JSON.parse(language_file_bytes(id, "semantics", version))
  grammar_checksum = Semalume::CanonicalJSON.checksum(grammar_value, excluded: %w[checksum byte_checksum])
  source_hash = grammar_value["source_hash"].to_s
  source_hash = "sha256:#{source_hash}" unless source_hash.start_with?("sha256:")
  [grammar_checksum, semantics_value["checksum"], source_hash]
end

def compiled_plan_bytes(id, version: "1.0.0")
  grammar_checksum, semantics_checksum, source_hash = language_provenance(id, version)
  plan = {
    "kind" => "semalume.compiled-plan",
    "schema_version" => "1.0.0",
    "plan_format_version" => 1,
    "codegen_version" => "0.1.0",
    "main_language" => id,
    "main_entry" => "root",
    "sources" => [{
      "language" => id,
      "grammar_checksum" => grammar_checksum,
      "semantics_checksum" => semantics_checksum,
      "source_hash" => source_hash,
    }],
    "char_classes" => [],
    "languages" => [{
      "id" => id,
      "entries" => [{
        "name" => "root",
        "root" => 0,
        "atoms" => [{ "Str" => "x" }],
        "memo_modes" => [],
      }],
      "default_entry" => "root",
      "defaults" => {
        "role" => "text",
        "whitespace_role" => "whitespace",
        "unparsed_role" => "unparsed",
        "invalid_role" => "invalid",
        "modifiers" => [],
      },
      "bindings" => [],
      "embeds" => [],
    }],
  }
  plan["checksum"] = Semalume::CanonicalJSON.checksum(plan)
  Semalume::CanonicalJSON.generate(plan) + "\n"
end

def language_file_bytes(id, role, version)
  case role
  when "compiled"
    return compiled_plan_bytes(id, version: version)
  when "package", "grammar", "semantics"
  else
    raise "unknown language role #{role.inspect}"
  end
  bytes = artifact_bytes(
    {
      "package" => "languages/#{id}/#{id}.package.json",
      "grammar" => "languages/#{id}/#{id}.parg.json",
      "semantics" => "languages/#{id}/#{id}.smls.json",
    }.fetch(role)
  )
  return bytes unless role == "package"

  value = JSON.parse(bytes)
  return bytes if value["version"].nil? || value["version"] == version

  JSON.pretty_generate(value.merge("version" => version)) + "\n"
end

def language_ref(id, version: "1.0.0", compiled: false)
  package = language_file_bytes(id, "package", version)
  grammar = language_file_bytes(id, "grammar", version)
  semantics = language_file_bytes(id, "semantics", version)
  grammar_checksum, semantics_checksum, source_hash = language_provenance(id, version)
  ref = {
    "kind" => "language",
    "id" => id,
    "version" => version,
    "schema_version" => "1.0.0",
    "checksum" => semantics_checksum,
    "grammar_checksum" => grammar_checksum,
    "source_hash" => source_hash,
    "embedded" => fixture_embedded_closure(id),
    "files" => {
      "package" => "languages/#{id}/#{id}.package.json",
      "grammar" => "languages/#{id}/#{id}.parg.json",
      "semantics" => "languages/#{id}/#{id}.smls.json",
    },
    "file_sha256" => {
      "package" => sha256_bytes(package),
      "grammar" => sha256_bytes(grammar),
      "semantics" => sha256_bytes(semantics),
    },
  }
  if compiled
    compiled_bytes = language_file_bytes(id, "compiled", version)
    ref["files"]["compiled"] = "languages/#{id}/#{id}.compiled.json"
    ref["file_sha256"]["compiled"] = sha256_bytes(compiled_bytes)
  end
  ref
end

def theme_ref(id, version: "1.0.0")
  bytes = artifact_bytes("themes/#{id}.smlt.json")
  value = JSON.parse(bytes)
  {
    "kind" => "theme",
    "id" => id,
    "version" => version,
    "schema_version" => "1.0.0",
    "checksum" => value["checksum"],
    "files" => { "theme" => "themes/#{id}.smlt.json" },
    "file_sha256" => { "theme" => sha256_bytes(bytes) },
  }
end

def formatting_ref(id, version: "1.0.0")
  bytes = artifact_bytes("formatting/#{id}.smlf.json")
  value = JSON.parse(bytes)
  checksum = Semalume::CanonicalJSON.checksum(value)
  {
    "kind" => "formatting",
    "id" => id,
    "version" => version,
    "schema_version" => "1.0.0",
    "checksum" => checksum,
    "files" => { "formatting" => "formatting/#{id}.smlf.json" },
    "file_sha256" => { "formatting" => sha256_bytes(bytes) },
  }
end

def build_bundle(dir, languages: FIXTURE_LANGUAGES, themes: ["github"], formatting: ["json"], compiled: [])
  FileUtils.mkdir_p(dir)
  entries = []
  languages.each do |id|
    %w[package parg smls].each do |extension|
      rel = extension == "package" ? "languages/#{id}/#{id}.package.json" :
            extension == "parg" ? "languages/#{id}/#{id}.parg.json" :
            "languages/#{id}/#{id}.smls.json"
      dest = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(dest))
      File.binwrite(dest, artifact_bytes(rel))
    end
    compiled_role = compiled.include?(id)
    if compiled_role
      rel = "languages/#{id}/#{id}.compiled.json"
      dest = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(dest))
      File.binwrite(dest, language_file_bytes(id, "compiled", "1.0.0"))
    end
    entries << language_ref(id, compiled: compiled_role)
  end
  themes.each do |id|
    rel = "themes/#{id}.smlt.json"
    dest = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(dest))
    File.binwrite(dest, artifact_bytes(rel))
    entries << theme_ref(id)
  end
  formatting.each do |id|
    rel = "formatting/#{id}.smlf.json"
    dest = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(dest))
    File.binwrite(dest, artifact_bytes(rel))
    entries << formatting_ref(id)
  end
  vocab_bytes = artifact_bytes("vocabulary.json")
  File.binwrite(File.join(dir, "vocabulary.json"), vocab_bytes)

  manifest = {
    "kind" => "semalume.bundle",
    "schema_version" => "1.0.0",
    "bundle_version" => "1.0.0",
    "vocabulary_version" => "1.0.0",
    "runtime_compat" => { "min" => "0.1.0", "max" => "1.0.0" },
    "vocabulary" => { "path" => "vocabulary.json", "sha256" => sha256_bytes(vocab_bytes) },
    "entries" => entries.sort_by { |entry| [entry["kind"], entry["id"]] },
  }
  yield manifest if block_given?
  manifest["checksum"] = Semalume::CanonicalJSON.checksum(manifest, excluded: ["checksum"])
  File.write(File.join(dir, "semalume.bundle.json"), Semalume::CanonicalJSON.pretty(manifest))
  manifest
end

def registry_ref(dir, kind, id, version: "1.0.0", compiled: false)
  ref = case kind
        when "language" then language_ref(id, version: version, compiled: compiled)
        when "theme" then theme_ref(id, version: version)
        when "formatting" then formatting_ref(id, version: version)
        end
  ref["files"].each do |role, relative|
    bytes = kind == "language" ? language_file_bytes(id, role, version) : artifact_bytes(relative)
    hex = Digest::SHA256.hexdigest(bytes)
    basename = File.basename(relative)
    blob_rel = "objects/sha256/#{hex}/#{basename}"
    blob_path = File.join(dir, blob_rel)
    FileUtils.mkdir_p(File.dirname(blob_path))
    File.binwrite(blob_path, bytes)
    ref["urls"] ||= {}
    ref["urls"][role] = blob_rel
  end
  ref
end

def build_registry(dir, extra: [], languages: FIXTURE_LANGUAGES, themes: ["github"], formatting: ["json"], compiled: [])
  FileUtils.mkdir_p(dir)
  specs = []
  languages.each { |id| specs << ["language", id, "1.0.0", compiled.include?(id)] }
  themes.each { |id| specs << ["theme", id, "1.0.0", false] }
  formatting.each { |id| specs << ["formatting", id, "1.0.0", false] }
  extra.each { |kind, id, version| specs << [kind, id, version, false] }
  artifacts = specs.map { |kind, id, version, has_compiled| registry_ref(dir, kind, id, version: version, compiled: has_compiled) }
  artifacts.sort_by! { |entry| [entry["kind"], entry["id"], entry["version"]] }
  vocab_bytes = artifact_bytes("vocabulary.json")
  File.binwrite(File.join(dir, "vocabulary.json"), vocab_bytes)
  index = {
    "kind" => "semalume.registry",
    "schema_version" => "1.0.0",
    "registry_version" => "1.0.0",
    "vocabulary_version" => "1.0.0",
    "bundles" => [],
    "artifacts" => artifacts,
    "vocabulary" => { "version" => "1.0.0", "url" => "vocabulary.json", "sha256" => sha256_bytes(vocab_bytes) },
    "licenses" => {},
    "provenance" => [],
  }
  File.write(File.join(dir, "index.json"), Semalume::CanonicalJSON.pretty(index))
  "file://#{File.join(dir, "index.json")}"
end

def collection_hash(overrides = {})
  {
    "kind" => "semalume.collection",
    "schema_version" => "1.0.0",
    "id" => "test-collection",
    "version" => "1.0.0",
    "title" => "Test collection",
    "languages" => [
      { "id" => "html", "version" => ">=1.0.0" },
      { "id" => "jsn", "version" => ">=1.0.0, <2.0.0" },
    ],
    "themes" => [{ "id" => "github", "version" => "^1.0.0" }],
    "formatting" => [{ "id" => "json", "version" => ">=1.0.0" }],
    "aliases" => { "jsn" => "json" },
    "include_embedded" => true,
  }.merge(overrides)
end

def write_collection(path, overrides = {})
  File.write(path, Semalume::CanonicalJSON.pretty(collection_hash(overrides)))
  path
end

def install_bundle_fixture(cache_dir, bundle_dir, specs = %w[json html theme:github formatting:json])
  manager = Semalume::DataManager.new(cache_root: cache_dir, offline: true)
  reports = specs.flat_map { |spec| manager.install(spec, bundle: bundle_dir) }
  reports
end

# ---------------------------------------------------------------------------

spec("cache root resolution follows SEMALUME_CACHE, XDG_CACHE_HOME, HOME") do
  check(Semalume::Cache.default_root({ "SEMALUME_CACHE" => "/tmp/semalume-custom" }) == "/tmp/semalume-custom",
        "SEMALUME_CACHE wins")
  check(Semalume::Cache.default_root({ "SEMALUME_CACHE" => "", "XDG_CACHE_HOME" => "/tmp/xdg" }) == "/tmp/xdg/semalume",
        "XDG_CACHE_HOME fallback")
  check(Semalume::Cache.default_root({ "HOME" => "/tmp/home" }) == "/tmp/home/.cache/semalume",
        "HOME fallback")
end

spec("installs a language, theme, and formatting package from a local bundle") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir)
    cache_dir = File.join(tmp, "cache")
    reports = install_bundle_fixture(cache_dir, bundle_dir)
    check(reports.any? { |report| report.id == "json" && report.status == :installed }, "json installed")

    cache = Semalume::Cache.new(cache_dir)
    check(cache.index_path == File.join(cache_dir, "index.json"), "index path")
    index = JSON.parse(File.read(cache.index_path))
    check(index["kind"] == "semalume.cache-index", "cache index kind")
    check(index["schema_version"] == "1.0.0", "cache index schema")
    check(index["vocabulary"]["version"] == "1.0.0", "vocabulary version recorded")
    check(index["vocabulary"]["sha256"] == sha256_file(File.join(cache_dir, "vocabulary.json")),
          "vocabulary sha recorded")

    ids = index["artifacts"].map { |entry| [entry["kind"], entry["id"]] }
    check(ids == ids.sort, "cache index artifacts sorted by (kind, id)")
    json_entry = index["artifacts"].find { |entry| entry["kind"] == "language" && entry["id"] == "json" }
    check(json_entry, "json index entry present")
    check(json_entry["path"] == "languages/json", "language entry path")
    check(json_entry["origin"].start_with?("bundle:"), "bundle origin recorded")
    check(json_entry["grammar_checksum"].start_with?("sha256:"), "grammar checksum recorded")
    check(json_entry["source_hash"].start_with?("sha256:"), "source hash recorded")

    %w[package grammar semantics].each do |role|
      file_ref = json_entry["files"][role]
      check(file_ref, "files role #{role} present")
      check(file_ref["path"].start_with?("objects/sha256/"), "blob path is content-addressed")
      hex = file_ref["path"].split("/")[2]
      blob_path = File.join(cache_dir, file_ref["path"])
      check(sha256_file(blob_path) == "sha256:#{hex}", "object dir hex matches sha256 of exact bytes")
      check(file_ref["sha256"] == "sha256:#{hex}", "files sha matches blob")
      materialized = File.join(cache_dir, "languages/json/json.#{role == "package" ? "package" : role}.json")
      materialized = File.join(cache_dir, "languages/json/json.parg.json") if role == "grammar"
      materialized = File.join(cache_dir, "languages/json/json.smls.json") if role == "semantics"
      check(File.binread(materialized) == File.binread(blob_path), "materialized #{role} equals blob")
    end

    check(File.file?(File.join(cache_dir, "themes/github.smlt.json")), "theme materialized")
    check(File.file?(File.join(cache_dir, "formatting/json.smlf.json")), "formatting materialized")

    resolved = cache.resolve_language("json")
    check(resolved.grammar_path == File.join(cache_dir, "languages/json/json.parg.json"),
          "resolved grammar path is materialized view")
    check(resolved.semantics_path == File.join(cache_dir, "languages/json/json.smls.json"),
          "resolved semantics path is materialized view")
  end
end

spec("cache lookup honors SEMALUME_CACHE for the CLI") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir)
    cache_dir = File.join(tmp, "env-cache")
    old = ENV["SEMALUME_CACHE"]
    begin
      ENV["SEMALUME_CACHE"] = cache_dir
      status, out, err = run_cli("data", "install", "json", "--bundle", bundle_dir)
      check(status == 0, "install exit 0, err=#{err}")
      check(out.include?("json"), "install output names json")
      status, out, = run_cli("data", "list")
      check(status == 0, "list exit 0")
      check(out.include?("language json 1.0.0"), "list uses SEMALUME_CACHE: #{out}")
      check(Semalume::Cache.default_root(ENV) == cache_dir, "default root uses env")
    ensure
      ENV["SEMALUME_CACHE"] = old
    end
  end
end

spec("installs from a local registry (file:// URLs) with vocabulary") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    registry_dir = File.join(tmp, "registry")
    url = build_registry(registry_dir, extra: [["language", "json", "2.0.0"]])
    cache_dir = File.join(tmp, "cache")
    status, out, err = run_cli("data", "install", "json", "--registry", url, "--cache", cache_dir)
    check(status == 0, "install from registry exit 0, err=#{err}")
    check(out.include?("installed language json"), "install output: #{out}")

    cache = Semalume::Cache.new(cache_dir)
    entry = cache.entries.find { |item| item.kind == "language" && item.id == "json" }
    check(entry.version == "2.0.0", "registry install picks highest version by default")
    check(entry.origin.start_with?("registry:") && entry.origin.include?(registry_dir), "registry origin recorded: #{entry.origin}")

    # Explicit --version pins an older available version.
    status, = run_cli("data", "install", "json", "--registry", url, "--version", "1.0.0", "--cache", cache_dir)
    check(status == 0, "install pinned version exit 0")
    entry = Semalume::Cache.new(cache_dir).entries.find { |item| item.kind == "language" && item.id == "json" }
    check(entry.version == "1.0.0", "pinned version installed")

    # Default version missing -> actionable error.
    status, _out, err = run_cli("data", "install", "json", "--registry", url, "--version", "9.9.9", "--cache", cache_dir)
    check(status == 1, "missing registry version exit 1")
    check(err.include?("json") && err.include?("9.9.9") && err.include?("semalume data install"),
          "missing version diagnostic: #{err}")
  end
end

spec("tampered cache artifacts fail verification and are never used") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir)
    cache_dir = File.join(tmp, "cache")
    install_bundle_fixture(cache_dir, bundle_dir, %w[json])
    cache = Semalume::Cache.new(cache_dir)
    check(cache.verify.ok?, "cache valid before tamper")

    # Tamper the materialized semantics file (content change, checksum unchanged).
    semantics_path = File.join(cache_dir, "languages/json/json.smls.json")
    original = File.binread(semantics_path)
    tampered = original.sub("json", "jsom")
    check(tampered != original, "test tamper changed bytes")
    File.binwrite(semantics_path, tampered)

    expect_error(Semalume::DataChecksumError, "checksum mismatch") do
      Semalume::Cache.new(cache_dir).resolve_language("json")
    end
    result = Semalume::Cache.new(cache_dir).verify
    check(!result.ok?, "verify reports tampered artifact")
    check(result.errors.any? { |message| message.include?("checksum") }, "verify errors mention checksum")
    status, _out, err = run_cli("data", "verify", "--cache", cache_dir)
    check(status == 1, "CLI verify exit 1")
    check(err.downcase.include?("checksum"), "CLI verify stderr mentions checksum: #{err}")

    File.binwrite(semantics_path, original)
    check(Semalume::Cache.new(cache_dir).verify.ok?, "cache valid after restoring")

    # Tamper the content-addressed object blob instead.
    index = JSON.parse(File.read(File.join(cache_dir, "index.json")))
    entry = index["artifacts"].find { |item| item["id"] == "json" }
    blob_path = File.join(cache_dir, entry["files"]["semantics"]["path"])
    blob_original = File.binread(blob_path)
    File.binwrite(blob_path, blob_original.sub("json", "jsom"))
    expect_error(Semalume::DataChecksumError, "checksum mismatch") do
      Semalume::Cache.new(cache_dir).resolve_language("json")
    end
    check(!Semalume::Cache.new(cache_dir).verify.ok?, "verify detects tampered blob")
    File.binwrite(blob_path, blob_original)
  end
end

spec("list, remove, gc, and verify housekeeping") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir)
    cache_dir = File.join(tmp, "cache")
    install_bundle_fixture(cache_dir, bundle_dir, %w[json theme:github])

    status, out, = run_cli("data", "list", "--cache", cache_dir)
    check(status == 0, "list exit 0")
    check(out.include?("language json 1.0.0"), "list shows language: #{out}")
    check(out.include?("theme github 1.0.0"), "list shows theme: #{out}")

    # An unreferenced object is removed by gc while referenced blobs stay.
    stray_dir = File.join(cache_dir, "objects/sha256", "0" * 64)
    FileUtils.mkdir_p(stray_dir)
    stray = File.join(stray_dir, "stray.bin")
    File.binwrite(stray, "orphan")
    status, out, = run_cli("data", "gc", "--cache", cache_dir)
    check(status == 0, "gc exit 0")
    check(out.include?("removed 1"), "gc reports one removed object: #{out}")
    check(!File.exist?(stray), "stray object removed")
    check(Semalume::Cache.new(cache_dir).verify.ok?, "cache valid after gc")

    status, out, = run_cli("data", "remove", "theme:github", "--cache", cache_dir)
    check(status == 0, "remove exit 0")
    check(out.include?("removed theme github"), "remove output: #{out}")
    check(!File.exist?(File.join(cache_dir, "themes/github.smlt.json")), "theme materialized file removed")
    listing = Semalume::Cache.new(cache_dir)
    check(listing.entries.none? { |entry| entry.kind == "theme" }, "theme entry removed from index")
    check(listing.entries.any? { |entry| entry.id == "json" }, "language entry stays")
    check(listing.verify.ok?, "cache still valid after remove")

    status, _out, err = run_cli("data", "remove", "ghost", "--cache", cache_dir)
    check(status == 1, "remove missing exit 1")
    check(err.include?("ghost") && err.include?("not installed"), "remove missing diagnostic: #{err}")

    # gc removes the unreferenced blobs of the removed theme.
    status, out, = run_cli("data", "gc", "--cache", cache_dir)
    check(status == 0, "gc after remove exit 0")
    check(out.include?("removed 1"), "gc removed the theme blob: #{out}")
    check(Semalume::Cache.new(cache_dir).verify.ok?, "cache valid after second gc")
  end
end

spec("offline preload from a lockfile succeeds; missing artifacts are actionable") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir)
    collection_path = write_collection(File.join(tmp, "test.collection.json"))
    collection = Semalume::Collection.load(collection_path)
    bundle = Semalume::Bundle.load(bundle_dir)
    resolution = collection.resolve(bundle.candidates)
    lock = collection.to_lock(resolution, bundle_version: bundle.bundle_version,
                              vocabulary_version: bundle.vocabulary_version)
    lock_path = File.join(tmp, "semalume.lock.json")
    lock.write(lock_path)

    cache_dir = File.join(tmp, "cache")
    install_bundle_fixture(cache_dir, bundle_dir,
                           %w[json html theme:github formatting:json])

    status, out, err = run_cli("data", "fetch", "--collection", collection_path,
                               "--lockfile", lock_path, "--offline", "--cache", cache_dir)
    check(status == 0, "offline fetch from lockfile exit 0, err=#{err}")
    check(out.include?("verified language json"), "offline fetch output: #{out}")
    check(out.include?("verified theme github"), "offline fetch names theme: #{out}")
    check(!err.include?("error"), "no errors: #{err}")

    # Empty cache + offline -> actionable error naming id/version and command.
    empty_cache = File.join(tmp, "empty-cache")
    status, _out, err = run_cli("data", "fetch", "--collection", collection_path,
                                "--lockfile", lock_path, "--offline", "--cache", empty_cache)
    check(status == 1, "offline fetch with missing artifacts exit 1")
    check(err.include?("offline"), "offline error mentions offline: #{err}")
    check(err.include?("semalume data install") || err.include?("semalume data fetch"),
          "offline error suggests a data command: #{err}")
    check(err.match?(/html|css|javascript|json/), "offline error names an artifact id: #{err}")

    status, _out, err = run_cli("data", "install", "json", "--offline", "--cache", empty_cache)
    check(status == 1, "offline install missing exit 1")
    check(err.include?("offline") && err.include?("json") && err.include?("semalume data install json"),
          "offline install diagnostic: #{err}")

    status, _out, err = run_cli("data", "install", "json", "--version", "1.2.3", "--offline",
                                "--cache", empty_cache)
    check(status == 1, "offline install missing pinned exit 1")
    check(err.include?("1.2.3") && err.include?("semalume data install json"),
          "offline install pinned diagnostic: #{err}")

    # Already installed artifact in offline mode succeeds.
    status, out, err = run_cli("data", "install", "json", "--offline", "--cache", cache_dir)
    check(status == 0, "offline install already-present exit 0, err=#{err}")
    check(out.include?("already installed language json"), "offline install output: #{out}")
  end
end

spec("collection resolution pins exact artifacts in semalume.lock") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir)
    collection_path = write_collection(File.join(tmp, "test.collection.json"))
    collection = Semalume::Collection.load(collection_path)
    bundle = Semalume::Bundle.load(bundle_dir)
    resolution = collection.resolve(bundle.candidates)

    keys = resolution.entries.map(&:key)
    check(keys == [["formatting", "json"], ["language", "css"], ["language", "html"],
                   ["language", "javascript"], ["language", "json"], ["theme", "github"]],
          "resolution includes embedded closure and alias, sorted by (kind,id): #{keys.inspect}")
    html = resolution.entry("language", "html")
    check(html.embedded.sort == %w[css javascript], "html embedded closure")
    json_entry = resolution.entry("language", "json")
    check(json_entry.version == "1.0.0", "json pinned version")
    check(json_entry.checksum.start_with?("sha256:"), "json pinned checksum")
    check(json_entry.grammar_checksum.start_with?("sha256:"), "json grammar checksum pinned")

    lock = collection.to_lock(resolution, bundle_version: bundle.bundle_version,
                              vocabulary_version: bundle.vocabulary_version)
    lock_path = File.join(tmp, "semalume.lock.json")
    lock.write(lock_path)
    raw = JSON.parse(File.read(lock_path))
    check(raw["kind"] == "semalume.lock", "lock kind")
    check(raw["schema_version"] == "1.0.0", "lock schema")
    check(raw["collection"] == { "id" => "test-collection", "version" => "1.0.0" }, "lock collection")
    check(raw["bundle_version"] == "1.0.0", "lock bundle_version")
    check(raw["vocabulary_version"] == "1.0.0", "lock vocabulary_version")
    lock_keys = raw["entries"].map { |entry| [entry["kind"], entry["id"]] }
    check(lock_keys == lock_keys.sort, "lock entries sorted by (kind,id)")
    check(lock_keys == keys, "lock entries match resolution")
    raw["entries"].each do |entry|
      check(%w[kind id version checksum].all? { |field| entry.key?(field) }, "locked ref required fields")
      check(entry.keys.none? { |field| %w[files urls file_sha256 provenance license].include?(field) },
            "lock entries omit files/urls/provenance: #{entry.keys.inspect}")
      next unless entry["kind"] == "language"

      check(entry["grammar_checksum"].start_with?("sha256:"), "language lock pins grammar_checksum")
      check(entry["source_hash"].start_with?("sha256:"), "language lock pins source_hash")
      check(entry["embedded"].is_a?(Array), "language lock pins embedded")
    end

    # Reloading the written lockfile verifies cleanly.
    reloaded = Semalume::Lockfile.load(lock_path)
    check(collection.verify_lock(reloaded, resolution) == true, "written lockfile verifies")

    # Version constraint evaluation.
    constraint = Semalume::Semver::Constraint
    check(constraint.parse("*").matches?("9.9.9"), "* matches any")
    check(constraint.parse(">=1.0.0, <2.0.0").matches?("1.5.0"), "conjunction matches")
    check(!constraint.parse(">=1.0.0, <2.0.0").matches?("2.0.0"), "conjunction upper bound")
    check(constraint.parse("^1.2.3").matches?("1.9.9"), "caret upper minor")
    check(!constraint.parse("^1.2.3").matches?("2.0.0"), "caret rejects next major")
    check(!constraint.parse("^1.2.3").matches?("1.2.2"), "caret lower bound")
    check(constraint.parse("~1.2.3").matches?("1.2.9"), "tilde same minor")
    check(!constraint.parse("~1.2.3").matches?("1.3.0"), "tilde rejects next minor")
    check(constraint.parse("!=1.0.0").matches?("1.0.1"), "not equal")
    check(!constraint.parse("!=1.0.0").matches?("1.0.0"), "not equal rejects")
    check(constraint.parse("=1.0.0").matches?("1.0.0"), "explicit equality")
    check(constraint.parse("1.0.0").matches?("1.0.0"), "bare version is exact")
  end
end

spec("lockfile mismatch reports deterministically") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir)
    collection = Semalume::Collection.load(write_collection(File.join(tmp, "coll.json")))
    bundle = Semalume::Bundle.load(bundle_dir)
    resolution = collection.resolve(bundle.candidates)
    lock = collection.to_lock(resolution)

    hash = lock.to_h
    json_entry = hash["entries"].find { |entry| entry["kind"] == "language" && entry["id"] == "json" }
    json_entry["checksum"] = "sha256:" + "0" * 64
    hash["entries"].reject! { |entry| entry["kind"] == "theme" && entry["id"] == "github" }
    hash["entries"] << { "kind" => "language", "id" => "extra", "version" => "1.0.0", "checksum" => "sha256:" + "1" * 64 }
    broken = Semalume::Lockfile.from_hash(hash)

    first = expect_error(Semalume::DataLockError, "lockfile mismatch", "checksum mismatch",
                         "missing theme `github`", "contains language `extra`") do
      collection.verify_lock(broken, resolution)
    end
    second = expect_error(Semalume::DataLockError) { collection.verify_lock(broken, resolution) }
    check(first.message == second.message, "mismatch message is deterministic")
    lines = first.message.lines.drop(1)
    check(lines == lines.sort, "mismatch lines sorted deterministically")

    version_broken_hash = lock.to_h
    version_broken_hash["entries"].find { |entry| entry["kind"] == "language" && entry["id"] == "json" }["version"] = "9.9.9"
    version_broken = Semalume::Lockfile.from_hash(version_broken_hash)
    expect_error(Semalume::DataLockError, "language `json` version mismatch", "9.9.9") do
      collection.verify_lock(version_broken, resolution)
    end

    identity_hash = lock.to_h.merge("collection" => { "id" => "other", "version" => "1.0.0" })
    expect_error(Semalume::DataLockError, "lockfile is for collection `other`") do
      collection.verify_lock(Semalume::Lockfile.from_hash(identity_hash), resolution)
    end
  end
end

spec("Catalog.new(collection:, lockfile:) tokenizes from the cache and honors lookup order") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir)
    collection_path = write_collection(File.join(tmp, "test.collection.json"))
    collection = Semalume::Collection.load(collection_path)
    bundle = Semalume::Bundle.load(bundle_dir)
    resolution = collection.resolve(bundle.candidates)
    lock_path = File.join(tmp, "semalume.lock.json")
    collection.to_lock(resolution).write(lock_path)

    cache_dir = File.join(tmp, "cache")
    install_bundle_fixture(cache_dir, bundle_dir,
                           %w[json html theme:github formatting:json])

    catalog = Semalume::Catalog.new(collection: collection_path, lockfile: lock_path,
                                    cache_root: cache_dir)
    check(catalog.language_ids.include?("json"), "collection catalog includes json")
    check(catalog.language_ids.include?("html"), "collection catalog includes html")
    stream = catalog.tokenize("json", '{"a": [1, true]}')
    check(stream.reconstructs?('{"a": [1, true]}'), "tokenizes json from cache")
    check(stream.tokens.any? { |token| token.role == "entity.name.label" }, "semantic roles present")
    embedded = catalog.tokenize("html", "<script>var x = 1;</script>\n")
    check(embedded.tokens.any? { |token| token.language == "javascript" }, "embedded closure from cache")

    # Theme + vocabulary resolved from the cache layer.
    check(catalog.theme_json("github").include?("semalume.theme"), "theme loaded from cache")
    css = catalog.css(theme: "github", scope: "sourcecode")
    check(css.include?("sourcecode .sl-keyword{"), "css uses cache vocabulary")

    # Same catalog via from_collection convenience.
    via_helper = Semalume::Catalog.from_collection(collection_path, lockfile: lock_path,
                                                   cache: cache_dir)
    check(via_helper.tokenize("json", "1").reconstructs?("1"), "from_collection works")
    keyword_helper = Semalume::Catalog.from_collection(collection: collection_path, lockfile: lock_path, cache_root: cache_dir)
    check(keyword_helper.tokenize("json", "1").reconstructs?("1"), "from_collection keyword form works")

    # Explicit data_dir takes precedence over the collection cache layer.
    explicit_dir = File.join(tmp, "explicit-data")
    FileUtils.mkdir_p(File.join(explicit_dir, "languages"))
    FileUtils.cp_r(File.join(ARTIFACTS, "languages/json"), File.join(explicit_dir, "languages/json"))
    package_path = File.join(explicit_dir, "languages/json/json.package.json")
    package = JSON.parse(File.read(package_path))
    package["title"] = "Explicit JSON"
    package["aliases"] = ["xjsn"]
    File.write(package_path, JSON.pretty_generate(package))
    override = Semalume::Catalog.new(collection: collection_path, lockfile: lock_path,
                                     cache_root: cache_dir, data_dir: explicit_dir)
    check(override.language_info("json").title == "Explicit JSON", "explicit data_dir wins over cache")
    check(override.resolve_language("xjsn") == "json", "explicit data_dir alias resolves")
    check(override.tokenize("json", '{"a": 1}').reconstructs?('{"a": 1}'), "explicit runtime works")

    # Missing collection artifact -> actionable error.
    empty_cache = File.join(tmp, "empty-cache")
    error = expect_error(Semalume::DataMissingError, "semalume data install") do
      Semalume::Catalog.new(collection: collection_path, lockfile: lock_path,
                            cache_root: empty_cache)
    end
    check(error.message.include?("semalume data fetch") || error.message.include?("semalume data install"),
          "missing collection artifact error is actionable: #{error.message}")
  end
end

spec("online collection fetch resolves against the registry and verifies the lockfile") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    registry_dir = File.join(tmp, "registry")
    url = build_registry(registry_dir)
    collection_path = write_collection(File.join(tmp, "test.collection.json"))
    collection = Semalume::Collection.load(collection_path)
    registry = Semalume::Registry.from_json(File.read(File.join(registry_dir, "index.json")),
                                            base_url: "file://#{registry_dir}")
    resolution = collection.resolve(registry.candidates)
    lock_path = File.join(tmp, "semalume.lock.json")
    collection.to_lock(resolution).write(lock_path)

    cache_dir = File.join(tmp, "cache")
    status, out, err = run_cli("data", "fetch", "--collection", collection_path,
                               "--lockfile", lock_path, "--registry", url, "--cache", cache_dir)
    check(status == 0, "online fetch exit 0, err=#{err}")
    check(out.include?("installed language json"), "fetch installed json: #{out}")

    cache = Semalume::Cache.new(cache_dir)
    check(cache.verify.ok?, "cache valid after fetch")
    ids = cache.entries.map { |entry| [entry.kind, entry.id] }
    %w[css html javascript json].each do |id|
      check(ids.include?(["language", id]), "fetch installed language #{id}")
    end
    check(ids.include?(["theme", "github"]), "fetch installed theme github")
    check(ids.include?(["formatting", "json"]), "fetch installed formatting json")

    # Afterwards offline fetch verifies from the cache alone.
    status, out, err = run_cli("data", "fetch", "--collection", collection_path,
                               "--lockfile", lock_path, "--offline", "--cache", cache_dir)
    check(status == 0, "offline verification after online fetch exit 0, err=#{err}")
    check(out.include?("verified language json"), "offline verify output: #{out}")

    # A lock mismatch against the registry is deterministic and exits 1.
    hash = Semalume::Lockfile.load(lock_path).to_h
    hash["entries"].find { |entry| entry["kind"] == "theme" }["checksum"] = "sha256:" + "f" * 64
    bad_lock_path = File.join(tmp, "bad.lock.json")
    Semalume::Lockfile.from_hash(hash).write(bad_lock_path)
    cache2 = File.join(tmp, "cache2")
    status1, _out1, err1 = run_cli("data", "fetch", "--collection", collection_path,
                                   "--lockfile", bad_lock_path, "--registry", url, "--cache", cache2)
    status2, _out2, err2 = run_cli("data", "fetch", "--collection", collection_path,
                                   "--lockfile", bad_lock_path, "--registry", url, "--cache", cache2)
    check(status1 == 1 && status2 == 1, "bad lock fetch exits 1")
    check(err1 == err2, "lock mismatch messages deterministic")
    check(err1.include?("lockfile mismatch") && err1.include?("theme `github` checksum mismatch"),
          "bad lock diagnostic: #{err1}")
  end
end

spec("data update refreshes installed artifacts to the latest registry version") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    registry_dir = File.join(tmp, "registry")
    url = build_registry(registry_dir, extra: [["language", "json", "2.0.0"]])
    cache_dir = File.join(tmp, "cache")
    status, _out, err = run_cli("data", "install", "json", "--version", "1.0.0",
                                "--registry", url, "--cache", cache_dir)
    check(status == 0, "install v1 exit 0, err=#{err}")
    check(Semalume::Cache.new(cache_dir).entries.find { |entry| entry.id == "json" }.version == "1.0.0",
          "v1 installed")

    status, out, err = run_cli("data", "update", "--registry", url, "--cache", cache_dir)
    check(status == 0, "update exit 0, err=#{err}")
    check(out.include?("json 2.0.0"), "update output: #{out}")
    check(Semalume::Cache.new(cache_dir).entries.find { |entry| entry.id == "json" }.version == "2.0.0",
          "update installed v2")
    check(Semalume::Cache.new(cache_dir).verify.ok?, "cache valid after update")

    status, _out, err = run_cli("data", "update", "--offline", "--cache", cache_dir)
    check(status == 1, "offline update exit 1")
    check(err.include?("offline"), "offline update diagnostic: #{err}")
  end
end

spec("manifest compatibility diagnostics name both versions") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    # runtime_compat mismatch
    bundle_dir = File.join(tmp, "bundle-runtime")
    build_bundle(bundle_dir) do |manifest|
      manifest["runtime_compat"] = { "min" => "9.0.0", "max" => "10.0.0" }
    end
    expect_error(Semalume::DataCompatibilityError, Semalume::VERSION, "9.0.0") do
      Semalume::Bundle.load(bundle_dir)
    end

    # vocabulary_version mismatch between manifest and vocabulary file
    vocab_bundle = File.join(tmp, "bundle-vocab")
    build_bundle(vocab_bundle) { |manifest| manifest["vocabulary_version"] = "2.0.0" }
    expect_error(Semalume::DataCompatibilityError, "2.0.0", "1.0.0") do
      Semalume::Bundle.load(vocab_bundle)
    end

    # schema major mismatch in a registry index
    registry_dir = File.join(tmp, "registry-schema")
    build_registry(registry_dir)
    index_path = File.join(registry_dir, "index.json")
    index = JSON.parse(File.read(index_path))
    index["schema_version"] = "2.0.0"
    File.write(index_path, JSON.pretty_generate(index))
    expect_error(Semalume::DataCompatibilityError, "2.0.0", "1.x") do
      Semalume::Registry.from_json(File.read(index_path), base_url: "file://#{registry_dir}")
    end

    # Bundle manifest checksum tampering is detected
    tampered_bundle = File.join(tmp, "bundle-tampered")
    build_bundle(tampered_bundle)
    manifest_path = File.join(tampered_bundle, "semalume.bundle.json")
    manifest = JSON.parse(File.read(manifest_path))
    manifest["bundle_version"] = "9.9.9"
    File.write(manifest_path, JSON.pretty_generate(manifest))
    expect_error(Semalume::DataChecksumError, "checksum mismatch") do
      Semalume::Bundle.load(tampered_bundle)
    end

    # Tampered artifact bytes referenced by a bundle fail hash verification.
    file_bundle = File.join(tmp, "bundle-file-tamper")
    build_bundle(file_bundle)
    target = File.join(file_bundle, "languages/json/json.smls.json")
    File.binwrite(target, File.binread(target).sub("json", "jsom"))
    cache_dir = File.join(tmp, "cache-file-tamper")
    status, _out, err = run_cli("data", "install", "json", "--bundle", file_bundle, "--cache", cache_dir)
    check(status == 1, "tampered bundle file install fails")
    check(err.include?("checksum mismatch") || err.include?("bad"), "tampered bundle diagnostic: #{err}")

    # Vocabulary version mismatch against an existing cache vocabulary.
    cache_dir = File.join(tmp, "cache-vocab")
    cache = Semalume::Cache.new(cache_dir)
    vocab_bytes = artifact_bytes("vocabulary.json")
    cache.install_vocabulary(version: "1.0.0", sha256: sha256_bytes(vocab_bytes), bytes: vocab_bytes)
    expect_error(Semalume::DataCompatibilityError, "1.0.0", "2.0.0") do
      cache.install_vocabulary(version: "2.0.0", sha256: sha256_bytes(vocab_bytes), bytes: vocab_bytes)
    end
    cache2 = Semalume::Cache.new(File.join(tmp, "cache-vocab2"))
    altered = JSON.parse(vocab_bytes)
    altered["version"] = "2.0.0"
    expect_error(Semalume::DataCompatibilityError, "1.0.0", "2.0.0") do
      cache2.install_vocabulary(version: "1.0.0", sha256: sha256_bytes(JSON.generate(altered)),
                                bytes: JSON.generate(altered))
    end
  end
end

spec("data lock command, include_embedded false, and SEMALUME_REGISTRY override") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir)
    collection_path = write_collection(
      File.join(tmp, "html-only.collection.json"),
      "languages" => [{ "id" => "html", "version" => ">=1.0.0" }],
      "themes" => [], "formatting" => [], "aliases" => {}, "include_embedded" => false
    )
    status, out, err = run_cli("data", "lock", "--collection", collection_path, "--bundle", bundle_dir)
    check(status == 0, "data lock exit 0, err=#{err}")
    lock = JSON.parse(out)
    check(lock["kind"] == "semalume.lock", "lock output kind")
    check(lock["entries"].map { |entry| entry["id"] } == ["html"], "include_embedded false pins only html")

    lock_path = File.join(tmp, "semalume.lock.json")
    status, out, = run_cli("data", "lock", "--collection", collection_path, "--bundle", bundle_dir,
                           "--out", lock_path)
    check(status == 0, "data lock --out exit 0")
    check(File.file?(lock_path), "lock file written")
    check(out.include?("wrote"), "lock write message: #{out}")

    # Default collection (include_embedded true) includes the closure.
    full_collection = write_collection(File.join(tmp, "full.collection.json"))
    status, out, = run_cli("data", "lock", "--collection", full_collection, "--bundle", bundle_dir)
    check(status == 0, "full lock exit 0")
    ids = JSON.parse(out)["entries"].map { |entry| [entry["kind"], entry["id"]] }
    check(ids.include?(["language", "css"]) && ids.include?(["language", "javascript"]),
          "include_embedded default pulls transitive closure")

    # SEMALUME_REGISTRY overrides the default registry URL.
    registry_dir = File.join(tmp, "registry")
    url = build_registry(registry_dir)
    cache_dir = File.join(tmp, "cache-env-registry")
    old = ENV["SEMALUME_REGISTRY"]
    begin
      ENV["SEMALUME_REGISTRY"] = url
      status, _out, err = run_cli("data", "install", "json", "--cache", cache_dir)
      check(status == 0, "SEMALUME_REGISTRY install exit 0, err=#{err}")
      check(Semalume::Cache.new(cache_dir).entries.any? { |entry| entry.id == "json" },
            "artifact installed from env registry")
    ensure
      ENV["SEMALUME_REGISTRY"] = old
    end

    # gc on an untouched cache does not create an invalid index.
    fresh = File.join(tmp, "fresh-cache")
    status, out, = run_cli("data", "gc", "--cache", fresh)
    check(status == 0, "gc fresh cache exit 0: #{out}")
    check(!File.exist?(File.join(fresh, "index.json")), "fresh gc leaves no index")

    # Registry with an incompatible bundle runtime_compat is rejected naming both.
    compat_dir = File.join(tmp, "registry-compat")
    build_registry(compat_dir)
    index_path = File.join(compat_dir, "index.json")
    index = JSON.parse(File.read(index_path))
    index["bundles"] = [{
      "bundle_version" => "1.0.0", "vocabulary_version" => "1.0.0",
      "runtime_compat" => { "min" => "9.0.0", "max" => "10.0.0" },
      "checksum" => "sha256:" + "0" * 64,
      "manifest_url" => "semalume.bundle.json",
      "tarball_url" => "bundle.tar.gz",
      "tarball_sha256" => "sha256:" + "0" * 64,
    }]
    File.write(index_path, Semalume::CanonicalJSON.pretty(index))
    status, _out, err = run_cli("data", "install", "json", "--registry", "file://#{index_path}",
                                "--cache", File.join(tmp, "cache-compat"))
    check(status == 1, "incompatible registry bundle rejected")
    check(err.include?(Semalume::VERSION) && err.include?("9.0.0"), "compat diagnostic names versions: #{err}")
  end
end

spec("installs and verifies optional compiled plan role from bundle and registry") do
  Dir.mktmpdir("semalume-data-spec") do |tmp|
    bundle_dir = File.join(tmp, "bundle")
    build_bundle(bundle_dir, languages: %w[json], compiled: %w[json])
    cache_dir = File.join(tmp, "cache-bundle")
    reports = install_bundle_fixture(cache_dir, bundle_dir, %w[json])
    check(reports.any? { |report| report.id == "json" && report.status == :installed }, "json installed")

    entry = JSON.parse(File.read(File.join(cache_dir, "index.json")))["artifacts"]
                    .find { |item| item["kind"] == "language" && item["id"] == "json" }
    compiled_ref = entry["files"]["compiled"]
    check(compiled_ref, "compiled role recorded in cache index")
    expected_bytes = language_file_bytes("json", "compiled", "1.0.0")
    check(compiled_ref["sha256"] == sha256_bytes(expected_bytes), "compiled digest matches plan bytes")
    check(compiled_ref["path"].start_with?("objects/sha256/"), "compiled blob is content-addressed")
    blob_path = File.join(cache_dir, compiled_ref["path"])
    check(File.binread(blob_path) == expected_bytes, "compiled blob bytes preserved")
    compiled_path = File.join(cache_dir, "languages/json/json.compiled.json")
    check(File.binread(compiled_path) == expected_bytes, "compiled materialized file present")

    cache = Semalume::Cache.new(cache_dir)
    resolved = cache.resolve_language("json")
    check(resolved.compiled_path == compiled_path, "resolved compiled path")
    legacy_bundle_dir = File.join(tmp, "bundle-legacy")
    build_bundle(legacy_bundle_dir, languages: %w[json], themes: [], formatting: [])
    legacy_cache_dir = File.join(tmp, "cache-legacy")
    install_bundle_fixture(legacy_cache_dir, legacy_bundle_dir, %w[json])
    legacy_cache = Semalume::Cache.new(legacy_cache_dir)
    check(legacy_cache.resolve_language("json").compiled_path.nil?, "legacy language has no compiled path")
    check(legacy_cache.verify.ok?, "legacy cache verify passes without compiled role")
    check(cache.verify.ok?, "cache verify passes with compiled plan: #{cache.verify.errors.inspect}")

    original = File.binread(compiled_path)
    File.binwrite(compiled_path, Semalume::CanonicalJSON.generate(JSON.parse(original).merge("codegen_version" => "tampered")) + "\n")
    expect_error(Semalume::DataChecksumError, "cached file checksum mismatch") { cache.resolve_language("json") }
    check(!Semalume::Cache.new(cache_dir).verify.ok?, "verify detects tampered compiled plan")
    File.binwrite(compiled_path, original)
    check(Semalume::Cache.new(cache_dir).verify.ok?, "cache valid after restoring compiled plan")

    registry_dir = File.join(tmp, "registry")
    registry_url = build_registry(registry_dir, languages: %w[json], compiled: %w[json])
    registry_cache = File.join(tmp, "cache-registry")
    manager = Semalume::DataManager.new(cache_root: registry_cache, registry_url: registry_url)
    registry_reports = manager.install("json")
    check(registry_reports.any? { |report| report.id == "json" && report.status == :installed }, "json installed from registry")
    registry_cache_obj = Semalume::Cache.new(registry_cache)
    registry_resolved = registry_cache_obj.resolve_language("json")
    check(registry_resolved.compiled_path == File.join(registry_cache, "languages/json/json.compiled.json"),
          "registry install resolves compiled path")
    check(File.binread(registry_resolved.compiled_path) == expected_bytes, "registry install preserves compiled bytes")
    check(registry_cache_obj.verify.ok?, "registry cache verify passes")

    malformed_dir = File.join(tmp, "bundle-bad-plan")
    build_bundle(malformed_dir, languages: %w[json], themes: [], formatting: [], compiled: %w[json])
    plan_path = File.join(malformed_dir, "languages/json/json.compiled.json")
    plan = JSON.parse(File.read(plan_path))
    plan["checksum"] = "sha256:#{'0' * 64}"
    tampered_plan = Semalume::CanonicalJSON.generate(plan) + "\n"
    File.write(plan_path, tampered_plan)
    manifest_path = File.join(malformed_dir, "semalume.bundle.json")
    manifest = JSON.parse(File.read(manifest_path))
    compiled_entry = manifest["entries"].find { |item| item["kind"] == "language" && item["id"] == "json" }
    compiled_entry["file_sha256"]["compiled"] = sha256_bytes(tampered_plan)
    manifest["checksum"] = Semalume::CanonicalJSON.checksum(manifest, excluded: ["checksum"])
    File.write(manifest_path, Semalume::CanonicalJSON.pretty(manifest))
    bad_manager = Semalume::DataManager.new(cache_root: File.join(tmp, "cache-bad"), offline: true)
    expect_error(Semalume::DataChecksumError, "compiled plan checksum mismatch") do
      bad_manager.install("json", bundle: malformed_dir)
    end
  end
end

spec("runtime accepts verified compiled plan JSON and rejects invalid plans") do
  grammar_json = artifact_bytes("languages/json/json.parg.json").force_encoding(Encoding::UTF_8)
  semantics_json = artifact_bytes("languages/json/json.smls.json").force_encoding(Encoding::UTF_8)
  plan_json = compiled_plan_bytes("json")
  runtime = Semalume::Runtime.new(
    grammar_json: grammar_json,
    classification_json: semantics_json,
    language: "json",
    compiled_plan_json: plan_json
  )
  stream = runtime.tokenize("x")
  check(stream.tokens.length == 1, "compiled plan tokenizes its grammar")
  bad_plan = JSON.parse(plan_json)
  bad_plan["main_language"] = "other"
  expect_error(StandardError) do
    Semalume::Runtime.new(
      grammar_json: grammar_json,
      classification_json: semantics_json,
      language: "json",
      compiled_plan_json: Semalume::CanonicalJSON.generate(bad_plan)
    )
  end
end

spec("semalume data CLI keeps existing commands intact") do
  status, out, = run_cli("version")
  check(status == 0, "version exit 0")
  check(out.strip == Semalume::VERSION, "version output")
  status, out, = run_cli("--help")
  check(status == 0, "help exit 0")
  check(out.include?("data <command>"), "usage mentions data command")
  status, out, = run_cli("data", "--help")
  check(status == 0, "data help exit 0")
  check(out.include?("install <id>") && out.include?("fetch --collection"), "data usage lists commands")
  status, _out, err = run_cli("nope")
  check(status == 64, "unknown top-level command exit 64")
  check(err.include?("unknown command"), "unknown command message")
end

puts "data/resolver specs: #{$spec_failures.zero? ? "all passed" : "#{$spec_failures} failed"}"
exit($spec_failures.zero? ? 0 : 1)
