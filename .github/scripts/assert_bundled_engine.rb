# frozen_string_literal: true

# Guard for the cross-gem train: every platform gem must carry the native
# extension for each Ruby the platform builds and the compiled data bundle
# that Catalog resolves at runtime. The source gem compiles the extension on
# install, and the x64-mingw32 stub is lib-only by design.

require "rubygems/package"

RUBY_VERSIONS = %w[3.3 3.4 4.0 4.1].freeze
ENGINELESS = %w[ruby x64-mingw32].freeze
# Windows ARM64 has no Ruby 3.3 build in the cross-gem image: rake-compiler
# builds the extension for 3.4 and 4.0 alone. x64-mingw-ucrt has no Ruby 4.1
# build: Ruby 4.1 makes rb_len_t 64-bit on 64-bit Windows (NEWS Feature
# #22400), the dock builds its mingw cross rubies with SIZEOF_RB_LEN_T=8,
# and magnus (0.9.x) passes c_long (32-bit there) for every length argument —
# the Windows platform gems keep the 3.3-4.0 binaries and Ruby 4.1 on
# Windows runs the pure-Ruby engine.
EXTENSION_VERSIONS = {
  "x64-mingw-ucrt" => %w[3.3 3.4 4.0],
  "aarch64-mingw-ucrt" => %w[3.4 4.0],
  "arm64-mingw-ucrt" => %w[3.4 4.0]
}.freeze
EXTENSION = {
  "linux" => "so",
  "darwin" => "bundle",
  "mingw" => "so"
}.freeze

gems = ARGV.flat_map do |pattern|
  File.directory?(pattern) ? Dir.glob(File.join(pattern, "*.gem")) : Dir.glob(pattern)
end
abort "guard: no gem matches #{ARGV.join(" ")}" if gems.empty?

failures = gems.flat_map do |gem|
  spec = Gem::Package.new(gem).spec
  platform = spec.platform.to_s
  next [] if ENGINELESS.include?(platform)

  extension = EXTENSION.find { |name, _| platform.include?(name) }
  abort "guard: #{File.basename(gem)} has an unknown platform #{platform}" unless extension

  versions = EXTENSION_VERSIONS.fetch(platform, RUBY_VERSIONS)
  expected = versions.map do |version|
    "lib/semalume/#{version}/semalume_native.#{extension[1]}"
  end
  expected << "data/index.json"
  expected << "data/vocabulary.json"
  missing = expected.reject { |path| spec.files.include?(path) }
  languages = spec.files.grep(%r{\Adata/languages/[^/]+/[^/]+\.package\.json\z})
  missing << "data/languages/*/*.package.json" if languages.empty?

  if missing.empty?
    puts "guard: #{File.basename(gem)} carries semalume_native.#{extension[1]} " \
         "for Ruby #{versions.join(', ')} and #{languages.size} language packages"
    next []
  end

  carried = spec.files.grep(/semalume_native|data\//).first(10).join(" ")
  carried = "no native/data files" if carried.empty?
  missing.map do |path|
    "::error file=#{gem}::#{File.basename(gem)} lacks #{path}; carried: #{carried}"
  end
end

puts failures
exit(failures.empty? ? 0 : 1)
