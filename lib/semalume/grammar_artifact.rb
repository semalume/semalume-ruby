# frozen_string_literal: true

require "digest"
require "json"

module Semalume
  # Loads and verifies a compiled PARG grammar artifact (an envelope produced
  # by `parsanol parg compile`) using only the shared JSON/checksum contract.
  class GrammarArtifact
    class Error < StandardError; end

    attr_reader :path, :envelope

    def initialize(path)
      @path = File.expand_path(path)
      raise Error, "grammar artifact not found: #{@path}" unless File.file?(@path)

      @envelope = JSON.parse(File.read(@path))
      verify_checksum!
    rescue JSON::ParserError => e
      raise Error, "grammar artifact is not valid JSON (#{@path}): #{e.message}"
    end

    def checksum
      envelope["checksum"]
    end

    def source_hash
      "sha256:#{envelope["source_hash"]}"
    end

    def entries
      envelope.fetch("entries").keys
    end

    def entry?(name)
      entries.include?(name)
    end

    def entry(name)
      envelope.fetch("entries").fetch(name)
    rescue KeyError
      raise Error, "grammar artifact #{File.basename(path)} has no entry #{name.inspect}"
    end

    def capture_names(entry_name)
      @capture_cache ||= {}
      cached = @capture_cache[entry_name]
      return cached if cached

      atoms = entry(entry_name).fetch("grammar").fetch("atoms")
      names = {}
      stack = [atoms]
      until stack.empty?
        node = stack.pop
        case node
        when Hash
          if node.key?("Named") && node["Named"].is_a?(Hash) && node["Named"]["name"]
            names[node["Named"]["name"].to_s] = true
          end
          node.each_value { |value| stack << value if value.is_a?(Hash) || value.is_a?(Array) }
        when Array
          node.each { |value| stack << value if value.is_a?(Hash) || value.is_a?(Array) }
        end
      end
      @capture_cache[entry_name] = names.keys.sort
    end

    def rule_names
      envelope.fetch("docs", {}).keys
    end

    def verify_checksum!
      stored = envelope["checksum"]
      computed = Semalume::CanonicalJSON.checksum(envelope, excluded: %w[checksum byte_checksum])
      if stored.to_s.empty?
        raise Error, "grammar artifact #{File.basename(path)} has no checksum"
      end
      return true if stored == computed

      raise Error, "grammar artifact checksum mismatch for #{File.basename(path)}: stored #{stored}, computed #{computed}"
    end

    def verify_source!
      source = envelope["source"]
      declared = envelope["source_hash"]
      return true if source.nil? || declared.nil?

      computed = Digest::SHA256.hexdigest(source)
      return true if computed == declared

      raise Error, "grammar artifact source_hash does not match its embedded source"
    end
  end
end
