# frozen_string_literal: true

# RubyInstaller Rubies (mingw) need the Rust target matching the Ruby
# platform: rustup's default host toolchain on Windows is MSVC, whose
# linker cannot consume the mingw Ruby import libs (LNK1181 pthread.lib).
# Derive the target from RUBY_PLATFORM when the caller has not chosen one
# (oxidize-rb's setup-ruby-and-rust does).
if RUBY_PLATFORM.include?("mingw") &&
   ENV["CARGO_BUILD_TARGET"].to_s.empty? && ENV["RUST_TARGET"].to_s.empty?
  ENV["RUST_TARGET"] =
    if RUBY_PLATFORM.include?("arm") || RUBY_PLATFORM.include?("aarch")
      "aarch64-pc-windows-gnullvm"
    else
      "x86_64-pc-windows-gnu"
    end
end

require "mkmf"
require "rb_sys/mkmf"

create_rust_makefile("semalume_native") do |ext|
  ext.profile = ENV.fetch("RB_SYS_CARGO_PROFILE", "release").to_sym
end
