#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"
require "open3"
require "optparse"
require "rubygems/package"

module VerifyRelease
  EXPECTED_PLATFORMS = %w[
    ruby
    x86_64-linux-gnu
    x86_64-linux-musl
    x86_64-darwin
    x64-mingw32
    x64-mingw-ucrt
    arm64-darwin
    arm-linux-gnu
    arm-linux-musl
    aarch64-mingw-ucrt
    aarch64-linux-gnu
    aarch64-linux-musl
  ].freeze
  WINDOWS_PLATFORMS = %w[x64-mingw32 x64-mingw-ucrt aarch64-mingw-ucrt].freeze
  NATIVE_EXEMPT_PLATFORMS = (%w[ruby] + WINDOWS_PLATFORMS).freeze

  module_function

  def gem_name(version, platform)
    platform == "ruby" ? "semalume-#{version}.gem" : "semalume-#{version}-#{platform}.gem"
  end

  def verify_local(dir, version)
    failures = []
    EXPECTED_PLATFORMS.each do |platform|
      name = gem_name(version, platform)
      path = File.join(dir, name)
      unless File.file?(path)
        failures << "missing gem #{name}"
        next
      end
      package = Gem::Package.new(path)
      spec = package.spec
      failures << "#{name}: version #{spec.version} != #{version}" unless spec.version.to_s == version
      actual_platform = spec.platform.to_s
      failures << "#{name}: platform #{actual_platform} != #{platform}" unless actual_platform == platform
      next if NATIVE_EXEMPT_PLATFORMS.include?(platform)

      files = spec.files
      next if files.any? { |file| file.match?(%r{\Alib/semalume/4\.1/semalume_native\.(so|bundle)\z}) }

      failures << "#{name}: missing lib/semalume/4.1 native library"
    end

    checksum_path = File.join(dir, "SHA256SUMS")
    if File.file?(checksum_path)
      File.readlines(checksum_path, chomp: true).each do |line|
        digest, name = line.split(/\s+/, 2)
        next if name.nil? || name.empty?

        path = File.join(dir, name)
        unless File.file?(path)
          failures << "SHA256SUMS references missing file #{name}"
          next
        end
        actual = Digest::SHA256.file(path).hexdigest
        failures << "SHA256SUMS mismatch for #{name}" unless actual == digest
      end
      listed = File.readlines(checksum_path, chomp: true).map { |line| line.split(/\s+/, 2).last }.compact
      EXPECTED_PLATFORMS.each do |platform|
        name = gem_name(version, platform)
        failures << "SHA256SUMS missing #{name}" unless listed.include?(name)
      end
    else
      failures << "missing SHA256SUMS"
    end
    failures
  end

  def verify_published(version)
    failures = []
    stdout, stderr, status = Open3.capture3("curl", "-fsSL", "https://rubygems.org/api/v1/versions/semalume.json")
    unless status.success?
      return ["rubygems query failed: #{stderr.strip}"]
    end
    versions = JSON.parse(stdout)
    published = versions.select { |entry| entry["number"] == version }.map { |entry| entry["platform"] }.sort
    missing = EXPECTED_PLATFORMS.reject { |platform| published.include?(platform) }
    failures << "rubygems missing platforms: #{missing.join(', ')}" unless missing.empty?

    assets, gh_stderr, gh_status = Open3.capture3("gh", "release", "view", "v#{version}", "--repo",
                                                  "semalume/semalume-ruby", "--json", "assets", "--jq", ".assets[].name")
    failures << "github release query failed: #{gh_stderr.strip}" unless gh_status.success?
    names = assets.lines.map(&:strip)
    EXPECTED_PLATFORMS.each do |platform|
      name = gem_name(version, platform)
      failures << "release missing asset #{name}" unless names.include?(name)
    end
    failures << "release missing SHA256SUMS" unless names.include?("SHA256SUMS")
    failures
  end

  def main(argv)
    options = { local: nil, published: false, version: nil }
    OptionParser.new do |parser|
      parser.on("--local DIR") { |value| options[:local] = value }
      parser.on("--published") { options[:published] = true }
      parser.on("--version VERSION") { |value| options[:version] = value }
    end.parse!(argv)
    abort "version is required" unless options[:version]
    failures = []
    failures.concat(verify_local(options[:local], options[:version])) if options[:local]
    failures.concat(verify_published(options[:version])) if options[:published]
    if failures.empty?
      puts "release verification passed for #{options[:version]}"
      0
    else
      warn "release verification failed:"
      failures.each { |failure| warn "  - #{failure}" }
      1
    end
  end
end

exit(VerifyRelease.main(ARGV)) if $PROGRAM_NAME == __FILE__
