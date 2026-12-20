# frozen_string_literal: true

require "rb_sys/extensiontask"

gemspec = defined?(GEMSPEC) ? GEMSPEC : Gem::Specification.load("semalume.gemspec")

RbSys::ExtensionTask.new("semalume_native", gemspec) do |ext|
  ext.lib_dir = "lib/semalume"
end
