# frozen_string_literal: true

module Semalume
  # Checked-in fallback; release builds stamp this via the workflow.
  SOURCE_VERSION = "0.1.29"

  module VersionResolver
    module_function

    def resolve(base, root)
      env = ENV["SEMALUME_VERSION"].to_s
      return env unless env.empty?

      tag = git_tag(root)
      tag && newer?(tag, base) ? tag : base
    end

    def git_tag(root)
      return nil unless File.exist?(File.join(root, ".git"))

      [
        %w[describe --tags --exact-match --match v[0-9]*],
        %w[describe --tags --match v[0-9]* --abbrev=0]
      ].each do |args|
        output = IO.popen(["git", "-C", root, *args], err: File::NULL, &:read)
        next unless $?.success?

        tag = output.strip.delete_prefix("v")
        return tag if parse(tag)
      end
      nil
    rescue SystemCallError
      nil
    end

    def parse(version)
      parts = version.split(".")
      return nil unless parts.length == 3 && parts.all? { |part| part.match?(/\A\d+\z/) }

      parts.map(&:to_i)
    end

    def newer?(left, right)
      left_parts = parse(left)
      right_parts = parse(right)
      return false unless left_parts && right_parts

      (left_parts <=> right_parts) == 1
    end
  end

  VERSION = VersionResolver.resolve(SOURCE_VERSION, File.expand_path("../..", __dir__))
end
