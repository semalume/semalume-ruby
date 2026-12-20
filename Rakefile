# frozen_string_literal: true

require "bundler/gem_tasks"
require "rubygems/package_task"

GEMSPEC = Gem::Specification.load("semalume.gemspec")

Dir.glob("rakelib/*.rake").each { |r| load r }

namespace :gem do
  desc "Build source gem (compile on install)"
  task "native:any" do
    sh "rake gem:platform:any gem"
  end

  desc "Define the gem task to build on any platform (compile on install)"
  task "platform:any" do
    spec = Gem::Specification.load("semalume.gemspec").dup
    task = Gem::PackageTask.new(spec)
    task.define
  end
end
