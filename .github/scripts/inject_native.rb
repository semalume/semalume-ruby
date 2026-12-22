#!/usr/bin/env ruby
# frozen_string_literal: true

# Replace one file inside a prebuilt platform gem with a freshly compiled
# artifact and write the rebuilt gem to OUTPUT_DIR.
#
# Usage: inject_native.rb GEM_FILE SOURCE_FILE RELATIVE_PATH OUTPUT_DIR
#
# Used by the release workflow to swap the Ruby 4.1 native extension that
# the cross-gem image built against Ruby 4.1.0-preview1 for the one built
# natively against the Ruby 4.1 preview the gems are installed on: preview
# Rubies carry a per-preview ABI check, so a binary built against an older
# preview is rejected at load time.

require "fileutils"
require "rubygems/package"
require "tmpdir"

gem_file, source_file, relative_path, output_dir = ARGV
unless gem_file && source_file && relative_path && output_dir
  abort "usage: inject_native.rb GEM_FILE SOURCE_FILE RELATIVE_PATH OUTPUT_DIR"
end
abort "inject_native: #{source_file} does not exist" unless File.file?(source_file)

gem = Gem::Package.new(gem_file)
spec = gem.spec
output_gem = File.expand_path(File.join(output_dir, File.basename(gem_file)))

Dir.mktmpdir do |dir|
  gem.extract_files(dir)
  dest = File.join(dir, relative_path)
  FileUtils.mkdir_p(File.dirname(dest))
  FileUtils.cp(source_file, dest)
  spec.files = (spec.files + [relative_path]).uniq.sort
  FileUtils.mkdir_p(File.dirname(output_gem))
  Dir.chdir(dir) do
    Gem::Package.build(spec, true, false, output_gem)
  end
end

puts "inject_native: wrote #{output_gem} with #{relative_path}"
