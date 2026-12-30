# frozen_string_literal: true

# Verifies the CI cache tooling for native gem builds:
# - .github/scripts/native-cache-key.sh content-addresses the rb-sys-dock
#   cache from the native build inputs (stable across unrelated commits,
#   rotates when a native input changes);
# - .github/actions/prune-caches/prune_caches.py keeps the newest generation
#   per platform and deletes superseded ones without touching unrelated
#   caches such as semalume-build-*;
# - .github/scripts/cache_report.rb reports key, hit/miss, sizes and
#   repository usage against the cache quota.

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
KEY_SCRIPT = File.join(ROOT, ".github/scripts/native-cache-key.sh")
PRUNE_SCRIPT = File.join(ROOT, ".github/actions/prune-caches/prune_caches.py")
REPORT_SCRIPT = File.join(ROOT, ".github/scripts/cache_report.rb")
PLATFORMS_FILE = File.join(ROOT, ".github/rb-sys-platforms.txt")

$cache_failures = 0

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  $cache_failures += 1
end

def check(condition, message)
  raise message unless condition
end

CACHE_ENV = {
  "RB_SYS_DOCK_BASE" => "1.13.0",
  "RB_SYS_DOCK_RUST_TOOLCHAIN" => "1.100.1",
  "RUBY_CC_VERSION" => "4.1.0:4.0.7:3.4.11:3.3.12",
}.freeze

CONTENT_OLD = "1111111111111111"
CONTENT_NEW = "2222222222222222"
LOCK_HASH = "a" * 64

def build_native_fixture(dir)
  files = {
    "Cargo.toml" => "[workspace]\nmembers = [\"ext/semalume_native\"]\n",
    "Cargo.lock" => "version = 4\n",
    ".cargo/config.toml" => "[net]\ngit-fetch-with-cli = true\n",
    "ext/semalume_native/Cargo.toml" => "[package]\nname = \"semalume_native\"\n",
    "ext/semalume_native/build.rs" => "fn main() {}\n",
    "ext/semalume_native/extconf.rb" => "require \"mkmf\"\n",
    "ext/semalume_native/src/lib.rs" => "// native source\n",
    ".github/actions/rb-sys-dock-image/action.yml" => "name: rb-sys dock image\n",
    ".github/actions/rb-sys-dock-image/recipe/REVISION" => "rev1\n",
    ".github/actions/rb-sys-dock-image/recipe/docker/Dockerfile.x86_64-linux" => "FROM base\n",
    ".github/actions/rb-sys-dock-image/recipe/docker/setup/lib.sh" => "#!/bin/sh\n",
  }
  files.each do |relative, content|
    path = File.join(dir, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end
  scripts_dir = File.join(dir, ".github/scripts")
  FileUtils.mkdir_p(scripts_dir)
  FileUtils.cp(KEY_SCRIPT, File.join(scripts_dir, "native-cache-key.sh"))
end

def run_key_script(dir, env = CACHE_ENV)
  script = File.join(dir, ".github/scripts/native-cache-key.sh")
  Open3.capture3(env, "bash", script, chdir: dir)
end

def cache_entry(id, key, bytes, created_at)
  {
    "id" => id,
    "key" => key,
    "sizeInBytes" => bytes,
    "createdAt" => created_at,
  }
end

def prune_fixture
  [
    cache_entry(1, "rb-sys-dock-rcd-1-13-0-v3-c#{CONTENT_OLD}-x86_64-linux-#{LOCK_HASH}", 600_000_000, "2026-12-29T17:00:00Z"),
    cache_entry(2, "rb-sys-dock-rcd-1-13-0-v3-c#{CONTENT_NEW}-x86_64-linux-#{LOCK_HASH}", 600_000_000, "2026-12-29T18:00:00Z"),
    cache_entry(3, "rb-sys-dock-rcd-1-13-0-v3-c#{CONTENT_OLD}-arm-linux-#{LOCK_HASH}", 500_000_000, "2026-12-29T17:00:00Z"),
    cache_entry(4, "rb-sys-dock-rcd-1-13-0-v3-c#{CONTENT_NEW}-arm-linux-#{LOCK_HASH}", 500_000_000, "2026-12-29T18:00:00Z"),
    cache_entry(5, "rb-sys-dock-rcd-1-13-0-v3-arm-linux-#{LOCK_HASH}", 500_000_000, "2026-12-28T10:00:00Z"),
    cache_entry(6, "rb-sys-dock-rcd-1-13-0-v3-c#{CONTENT_NEW}-arm-linux-musl-#{LOCK_HASH}", 400_000_000, "2026-12-29T18:10:00Z"),
    cache_entry(7, "semalume-build-abcdef0123456789", 10_000_000, "2026-12-29T18:20:00Z"),
    cache_entry(8, "other-prefix-#{LOCK_HASH}", 1_000_000, "2026-12-29T18:20:00Z"),
    cache_entry(9, "rb-sys-dock-rcd-1-13-0-v3-c#{CONTENT_NEW}-x86_64-linux", 50_000_000, "2026-12-29T18:30:00Z"),
  ]
end

spec("native cache key is stable across unrelated commits") do
  Dir.mktmpdir do |dir|
    build_native_fixture(dir)
    out1, err1, status1 = run_key_script(dir)
    check(status1.success?, "key script failed: #{err1}")
    check(out1.strip.match?(/\A[0-9a-f]{16}\z/), "unexpected hash: #{out1.inspect}")

    out2, err2, status2 = run_key_script(dir)
    check(status2.success?, "key script failed: #{err2}")
    check(out2.strip == out1.strip, "hash is not deterministic: #{out1} != #{out2}")

    File.write(File.join(dir, "README.md"), "docs change\n")
    FileUtils.mkdir_p(File.join(dir, "lib"))
    File.write(File.join(dir, "lib/demo.rb"), "# ruby change\n")
    FileUtils.mkdir_p(File.join(dir, ".github/workflows"))
    File.write(File.join(dir, ".github/workflows/ci.yml"), "name: ci\n")
    out3, err3, status3 = run_key_script(dir)
    check(status3.success?, "key script failed after unrelated change: #{err3}")
    check(out3.strip == out1.strip, "unrelated commits rotated the key: #{out1} != #{out3}")
  end
end

spec("native cache key rotates when a native build input changes") do
  mutations = {
    "Cargo.toml" => lambda do |dir|
      File.write(File.join(dir, "Cargo.toml"), "[workspace]\nmembers = [\"ext/semalume_native\"]\n# changed\n")
    end,
    "Cargo.lock" => ->(dir) { File.write(File.join(dir, "Cargo.lock"), "version = 4\n# changed\n") },
    ".cargo/config.toml" => lambda do |dir|
      File.write(File.join(dir, ".cargo/config.toml"), "[net]\ngit-fetch-with-cli = false\n")
    end,
    "ext source" => lambda do |dir|
      File.write(File.join(dir, "ext/semalume_native/src/lib.rs"), "// changed native source\n")
    end,
    "extconf" => lambda do |dir|
      File.write(File.join(dir, "ext/semalume_native/extconf.rb"), "require \"mkmf\"\n# changed\n")
    end,
    "recipe revision" => lambda do |dir|
      File.write(File.join(dir, ".github/actions/rb-sys-dock-image/recipe/REVISION"), "rev2\n")
    end,
    "recipe dockerfile" => lambda do |dir|
      File.write(File.join(dir, ".github/actions/rb-sys-dock-image/recipe/docker/Dockerfile.x86_64-linux"), "FROM base2\n")
    end,
    "image action" => lambda do |dir|
      File.write(File.join(dir, ".github/actions/rb-sys-dock-image/action.yml"), "name: rb-sys dock image\n# changed\n")
    end,
  }
  mutations.each do |label, mutate|
    Dir.mktmpdir do |dir|
      build_native_fixture(dir)
      baseline, err, status = run_key_script(dir)
      check(status.success?, "key script failed for #{label}: #{err}")
      mutate.call(dir)
      changed, err2, status2 = run_key_script(dir)
      check(status2.success?, "key script failed after #{label} change: #{err2}")
      check(changed.strip != baseline.strip, "#{label} change did not rotate the key")
    end
  end

  env_mutations = {
    "RB_SYS_DOCK_BASE" => "1.14.0",
    "RB_SYS_DOCK_RUST_TOOLCHAIN" => "1.101.0",
    "RUBY_CC_VERSION" => "4.1.0:4.0.7",
  }
  env_mutations.each do |name, value|
    Dir.mktmpdir do |dir|
      build_native_fixture(dir)
      baseline, _, status = run_key_script(dir)
      check(status.success?, "key script failed for env comparison")
      changed, err, status2 = run_key_script(dir, CACHE_ENV.merge(name => value))
      check(status2.success?, "key script failed for #{name}: #{err}")
      check(changed.strip != baseline.strip, "#{name} change did not rotate the key")
    end
  end

  Dir.mktmpdir do |dir|
    build_native_fixture(dir)
    _, err, status = run_key_script(dir, CACHE_ENV.merge("RB_SYS_DOCK_BASE" => nil))
    check(!status.success?, "missing RB_SYS_DOCK_BASE should fail")
    check(err.include?("RB_SYS_DOCK_BASE"), "stderr did not name the missing variable: #{err}")

    File.delete(File.join(dir, "Cargo.lock"))
    _, err2, status2 = run_key_script(dir)
    check(!status2.success?, "missing Cargo.lock should fail")
    check(err2.include?("Cargo.lock"), "stderr did not name the missing input: #{err2}")
  end
end

spec("native cache key works on this repository checkout") do
  out1, err1, status1 = Open3.capture3(CACHE_ENV, "bash", KEY_SCRIPT, chdir: ROOT)
  check(status1.success?, "repo key script failed: #{err1}")
  check(out1.strip.match?(/\A[0-9a-f]{16}\z/), "unexpected repo hash: #{out1.inspect}")
  out2, _, _ = Open3.capture3(CACHE_ENV, "bash", KEY_SCRIPT, chdir: ROOT)
  check(out2.strip == out1.strip, "repo hash is not stable")
end

spec("prune keeps the newest generation per platform and ignores unrelated caches") do
  Dir.mktmpdir do |dir|
    fixture = File.join(dir, "caches.json")
    File.write(fixture, JSON.generate(prune_fixture))
    out, err, status = Open3.capture3(
      "python3", PRUNE_SCRIPT,
      "--repo", "semalume/semalume-ruby",
      "--prefix", "rb-sys-dock-",
      "--platforms-file", PLATFORMS_FILE,
      "--caches-json", fixture,
      "--dry-run",
    )
    check(status.success?, "prune failed: #{err}")
    check(out.include?("would prune 3 stale cache(s)"), "unexpected prune summary:\n#{out}")
    [1, 3, 5].each do |id|
      check(out.include?("Would delete stale cache") && out.match?(/Would delete stale cache .*\(#{id},/),
            "expected stale cache #{id} to be deleted:\n#{out}")
    end
    [2, 4, 6, 7, 8, 9].each do |id|
      check(!out.match?(/Would delete stale cache .*\(#{id},/),
            "unexpected deletion of cache #{id}:\n#{out}")
    end
    check(out.include?("repository cache usage:"), "usage line missing:\n#{out}")
    check(out.include?("data-build cache (semalume-build-*): 1 entry/entries"),
          "data-build cache status missing:\n#{out}")
  end
end

spec("cache report tracks usage against quota and data-build cache presence") do
  load REPORT_SCRIPT
  report = Semalume::CacheReport
  entries = prune_fixture
  stats = report.usage(entries)
  expected = entries.sum { |entry| entry["sizeInBytes"] }
  check(stats[:total_bytes] == expected, "total bytes: #{stats[:total_bytes]} != #{expected}")
  check(stats[:percent] < 90.0, "fixture unexpectedly above warning threshold")
  check(!stats[:over_quota] && !stats[:over_warn_threshold], "fixture should be below quota")
  check(stats[:data_build_entries].size == 1, "data-build entries: #{stats[:data_build_entries].size}")
  check(stats[:data_build_bytes] == 10_000_000, "data-build bytes: #{stats[:data_build_bytes]}")

  over = report.usage([cache_entry(1, "x", report::QUOTA_BYTES + 1, "2026-12-29T00:00:00Z")])
  check(over[:over_quota] && over[:over_warn_threshold], "over-quota state not detected")
  check(report.format_bytes(report::QUOTA_BYTES) == "10.00 GiB",
        "quota formatting: #{report.format_bytes(report::QUOTA_BYTES)}")
end

spec("cache report CLI records probe outputs and post-build summary") do
  Dir.mktmpdir do |dir|
    fixture = File.join(dir, "caches.json")
    File.write(fixture, JSON.generate(prune_fixture))
    prefix = "rb-sys-dock-rcd-1-13-0-v3-c#{CONTENT_NEW}-x86_64-linux-"
    output_file = File.join(dir, "output.txt")
    summary_file = File.join(dir, "summary.md")

    env = { "GITHUB_OUTPUT" => output_file, "GITHUB_STEP_SUMMARY" => summary_file }
    out, err, status = Open3.capture3(
      env, RbConfig.ruby, REPORT_SCRIPT, "probe",
      "--repo", "semalume/semalume-ruby",
      "--prefix", prefix,
      "--label", "x86_64-linux",
      "--content-hash", CONTENT_NEW,
      "--caches-json", fixture,
    )
    check(status.success?, "probe failed: #{err}")
    outputs = File.read(output_file)
    check(outputs.include?("hit=true"), "probe output missing hit:\n#{outputs}")
    check(outputs.include?("ids=2"), "probe output missing ids:\n#{outputs}")
    check(outputs.include?("bytes=600000000"), "probe output missing bytes:\n#{outputs}")
    check(out.include?("restore=hit"), "probe stdout missing restore:\n#{out}")

    out, err, status = Open3.capture3(
      env, RbConfig.ruby, REPORT_SCRIPT, "post",
      "--repo", "semalume/semalume-ruby",
      "--prefix", prefix,
      "--label", "x86_64-linux",
      "--content-hash", CONTENT_NEW,
      "--hit", "false",
      "--before-ids", "",
      "--build-result", "success",
      "--caches-json", fixture,
    )
    check(status.success?, "post failed: #{err}")
    summary = File.read(summary_file)
    check(summary.include?("restore: miss"), "summary missing restore miss:\n#{summary}")
    check(summary.include?("save: `rb-sys-dock-rcd-1-13-0-v3-c#{CONTENT_NEW}-x86_64-linux-#{LOCK_HASH}`"),
          "summary missing saved key:\n#{summary}")
    check(summary.include?("repository cache usage:"), "summary missing usage:\n#{summary}")
    check(summary.include?("data-build cache (`semalume-build-*`): 1 entry/entries"),
          "summary missing data-build state:\n#{summary}")

    File.write(summary_file, "")
    out, err, status = Open3.capture3(
      env, RbConfig.ruby, REPORT_SCRIPT, "post",
      "--repo", "semalume/semalume-ruby",
      "--prefix", prefix,
      "--label", "x86_64-linux",
      "--content-hash", CONTENT_NEW,
      "--hit", "true",
      "--before-ids", "2",
      "--build-result", "success",
      "--caches-json", fixture,
    )
    check(status.success?, "post hit failed: #{err}")
    summary = File.read(summary_file)
    check(summary.include?("restore: hit"), "summary missing restore hit:\n#{summary}")
    check(summary.include?("save: no new cache entry"), "summary should report reuse:\n#{summary}")
    check(summary.include?("1 pre-existing entry/entries"), "summary pre-existing count:\n#{summary}")
    check(out.include?("newly-saved=0"), "post stdout missing reuse:\n#{out}")
  end
end

puts "native cache specs: #{$cache_failures.zero? ? 'all passed' : "#{$cache_failures} failed"}"
exit($cache_failures.zero? ? 0 : 1)
