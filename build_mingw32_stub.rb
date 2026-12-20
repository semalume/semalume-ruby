# frozen_string_literal: true

require "rubygems/package"

# Builds the lib-only x64-mingw32 platform stub (legacy MinGW Rubies cannot
# satisfy the >= 3.3 floor or run the native extension). Published for a
# complete platform matrix; see parsanol-ruby's release workflow.
spec = Gem::Specification.load("semalume.gemspec")
spec.platform = Gem::Platform.new("x64-mingw32")
spec.extensions = []
spec.files = spec.files.reject { |f| f.start_with?("ext/") }
Gem::Package.build(spec)
