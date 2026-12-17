# frozen_string_literal: true

require "json"

module Semalume
  class Vocabulary
    attr_reader :version, :roles, :modifiers, :path

    def self.load(path)
      new(JSON.parse(File.read(path)), path: path)
    end

    def initialize(data, path: nil)
      @path = path
      @version = data.fetch("version")
      @roles = data.fetch("roles").each_with_object({}) do |role, out|
        out[role.fetch("name")] = role
      end
      @modifiers = data.fetch("modifiers").map { |modifier| modifier.fetch("name") }
    end

    def role?(name)
      roles.key?(name)
    end

    def modifier?(name)
      modifiers.include?(name)
    end

    def parent_of(role)
      roles.fetch(role)["parent"]
    end

    def role_names
      roles.keys.sort
    end

    def role_chain(role)
      chain = []
      current = role
      guard = 0
      loop do
        chain << current
        parent = roles.dig(current, "parent")
        break if parent.nil? || parent.empty? || guard >= 64

        current = parent
        guard += 1
      end
      chain.reverse
    end

    def lsp_type(role)
      roles.fetch(role)["lsp_type"]
    end
  end
end
