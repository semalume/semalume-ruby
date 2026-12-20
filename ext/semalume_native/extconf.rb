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

# The Rust extension targets the CRuby C API through rb_sys/magnus. On
# engines that cannot build it (JRuby, TruffleRuby), or when the pure-Ruby
# compiler path is requested explicitly, emit a no-op Makefile so `semalume`
# (compiler/CLI) still installs; the runtime requires the native extension.
if ENV["SEMALUME_PURE_RUBY"] == "1" || ENV["SEMALUME_NATIVE"] == "0" ||
    RUBY_ENGINE != "ruby"
  File.write("Makefile", <<~MAKEFILE)
    all:
    install:
    clean:
  MAKEFILE
  warn "semalume: skipping the Rust extension on #{RUBY_ENGINE}"
  exit 0
end

require "mkmf"
require "rb_sys/mkmf"

create_rust_makefile("semalume_native") do |ext|
  ext.profile = ENV.fetch("RB_SYS_CARGO_PROFILE", "release").to_sym

  # Persist RubyInstaller's headers into Make's later Cargo subprocess.
  if RUBY_PLATFORM.include?("mingw") && ENV.key?("RI_DEVKIT") && ENV.key?("MSYSTEM_PREFIX")
    sysroot = ENV.fetch("RI_DEVKIT").tr("\\", "/") + ENV.fetch("MSYSTEM_PREFIX")
    ext.env["BINDGEN_EXTRA_CLANG_ARGS"] = ENV.fetch("BINDGEN_EXTRA_CLANG_ARGS") do
      "--target=x86_64-pc-windows-gnu --sysroot=#{sysroot} " \
        "-D__AVX512VLFP16INTRIN_H -D__AVX512FP16INTRIN_H"
    end
  end

  # On macOS every dylib in the build resolves ruby symbols from the host
  # process at load time, so every link must tolerate undefined symbols.
  # (extconf runs as a subprocess, so this must be baked into the Makefile.)
  if RbConfig::CONFIG["host_os"].include?("darwin")
    ext.extra_rustflags = %w[-C link-arg=-Wl,-undefined,dynamic_lookup]
  end

  # Enable stable API compiled fallback for ruby-head and older Ruby versions.
  ext.use_stable_api_compiled_fallback = true

  ext.force_install_rust_toolchain = false
end
