# frozen_string_literal: true

# Verifies the platform relabeling used before platform gems are published:
# glibc-built Linux gems become -linux-gnu so musl RubyGems/Bundler cannot
# select them through the generic linux platform.

require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require "rubygems/package"

SCRIPT = File.expand_path("../.github/scripts/relabel_platform_gem.rb", __dir__)

$platform_failures = 0

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(5).join("\n")
  $platform_failures += 1
end

def check(condition, message)
  raise message unless condition
end

def build_fixture_gem(dir, platform)
  FileUtils.mkdir_p(File.join(dir, "lib"))
  File.write(File.join(dir, "lib", "demo.rb"), "module Demo; end\n")
  spec = Gem::Specification.new do |s|
    s.name = "demo"
    s.version = "1.0.0"
    s.summary = "demo"
    s.authors = ["Semalume"]
    s.files = ["lib/demo.rb"]
    s.platform = Gem::Platform.new(platform)
    s.require_paths = ["lib"]
  end
  filename = "demo-1.0.0-#{platform}.gem"
  Dir.chdir(dir) do
    Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
      Gem::Package.build(spec, true, false, filename)
    end
  end
  filename
end

spec("relabels glibc linux gems as -linux-gnu") do
  Dir.mktmpdir do |dir|
    source = build_fixture_gem(dir, "x86_64-linux")
    out, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, source, chdir: dir)
    check(status.success?, "relabel failed: #{err}")
    check(out.strip == "demo-1.0.0-x86_64-linux-gnu.gem", "unexpected output: #{out.inspect}")
    relabeled = Gem::Package.new(File.join(dir, out.strip))
    check(relabeled.spec.platform.to_s == "x86_64-linux-gnu", "platform: #{relabeled.spec.platform}")
    check(relabeled.spec.files.include?("lib/demo.rb"), "file missing after relabel")
  end
end

spec("keeps musl and non-linux platforms unchanged") do
  %w[x86_64-linux-musl arm64-darwin].each do |platform|
    Dir.mktmpdir do |dir|
      source = build_fixture_gem(dir, platform)
      out, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, source, chdir: dir)
      check(status.success?, "relabel failed for #{platform}: #{err}")
      check(out.strip == source, "expected unchanged path: #{out.inspect}")
      check(Gem::Package.new(File.join(dir, source)).spec.platform.to_s == platform,
            "platform changed for #{platform}")
    end
  end
end

puts "gem platform specs: #{$platform_failures.zero? ? 'all passed' : "#{$platform_failures} failed"}"
exit($platform_failures.zero? ? 0 : 1)
