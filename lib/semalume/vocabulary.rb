# frozen_string_literal: true

require "json"

module Semalume
  class Vocabulary
    attr_reader :version, :roles, :modifiers, :path

    # Publishes the vocabulary as global read-only content: deeply frozen and
    # Ractor-shareable, so one load can be shared with every worker Ractor.
    # `load` stays the per-Ractor (context) path with its local mtime cache.
    def self.publish(path)
      expanded = File.expand_path(path)
      vocabulary = new(JSON.parse(File.read(expanded)), path: path)
      Ractor.make_shareable(vocabulary) if defined?(Ractor)
      vocabulary
    end

    def self.load(path)
      expanded = File.expand_path(path)
      stat = File.stat(expanded)
      stamp = [stat.mtime, stat.size]
      cache = Thread.current[:semalume_vocabulary_cache] ||= {}
      cached = cache[expanded]
      return cached[1] if cached && cached[0] == stamp

      vocabulary = new(JSON.parse(File.read(expanded)), path: path)
      cache[expanded] = [stamp, vocabulary]
      vocabulary
    end

    def initialize(data, path: nil)
      @path = path
      @version = data.fetch("version")
      @roles = data.fetch("roles").each_with_object({}) do |role, out|
        out[role.fetch("name")] = role
      end
      @modifiers = data.fetch("modifiers").map { |modifier| modifier.fetch("name") }
    end

    def shareable?
      !defined?(Ractor) || Ractor.shareable?(self)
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
