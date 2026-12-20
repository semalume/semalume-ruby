# frozen_string_literal: true

require_relative "lib/semalume/version"

Gem::Specification.new do |spec|
  spec.name          = "semalume"
  spec.version       = Semalume::VERSION
  spec.platform      = Gem::Platform::RUBY
  spec.authors       = ["Ribose Inc."]
  spec.email         = ["open.source@ribose.com"]

  spec.summary       = "Semalume classification compiler, linter, and runtime tooling."
  spec.description   = "Compiles .semalume classification sources into sealed .smlc artifacts and validates artifacts against paired PARG grammars."
  spec.homepage      = "https://github.com/semalume/semalume-ruby"
  spec.license       = "BSD-2-Clause"

  data_files = File.directory?("data") ? Dir.glob("data/**/*").select { |f| File.file?(f) } : []
  spec.files         = Dir.glob("lib/**/*.rb") + data_files + [
    "exe/semalume", "README.md",
    "Cargo.toml", "Cargo.lock", ".cargo/config.toml",
    "ext/semalume_native/Cargo.toml",
    "ext/semalume_native/build.rs", "ext/semalume_native/extconf.rb",
    "ext/semalume_native/src/lib.rs"
  ]
  spec.extensions    = ["ext/semalume_native/extconf.rb"]
  spec.bindir        = "exe"
  spec.executables   = ["semalume"]
  spec.require_paths = ["lib"]
  spec.required_ruby_version = Gem::Requirement.new(">= 3.3.0")

  # The native extension's extconf requires rb_sys/mkmf; the compiler's
  # PARG sealing path requires parsanol.
  spec.add_dependency "parsanol", "~> 1.7"
  spec.add_dependency "rb_sys", "~> 0.9.39"
end
