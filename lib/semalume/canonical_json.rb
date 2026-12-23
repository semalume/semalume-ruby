# frozen_string_literal: true

# Canonical JSON + checksum helper shared by Semalume tooling.
# Matches the Parsanol artifact convention and the shared conformance fixture
# (grammars/conformance/canonical-json.json): recursively key-sorted objects by
# Unicode code point, no insignificant whitespace, UTF-8 strings, integers
# only within the IEEE-754 safe range (+/- (2**53 - 1)).

require "digest"
require "json"

module Semalume
  module CanonicalJSON
    MAX_SAFE_INTEGER = (2**53) - 1

    module_function

    def canonicalize(object)
      case object
      when Hash
        object.keys.map(&:to_s).sort.each_with_object({}) do |key, out|
          value = object.key?(key) ? object[key] : object[key.to_sym]
          out[key] = canonicalize(value)
        end
      when Array
        object.map { |value| canonicalize(value) }
      else
        object
      end
    end

    # Streams the canonical JSON directly into a buffer instead of building a
    # deep canonicalized copy of the object first.
    def generate(object)
      out = +""
      write_value(object, out)
      out
    end

    def write_value(object, out)
      case object
      when Hash
        keys = object.keys.map(&:to_s).uniq.sort
        out << "{"
        keys.each_with_index do |key, index|
          out << "," if index.positive?
          out << JSON.generate(key)
          out << ":"
          value = object.key?(key) ? object[key] : object[key.to_sym]
          write_value(value, out)
        end
        out << "}"
      when Array
        out << "["
        object.each_with_index do |value, index|
          out << "," if index.positive?
          write_value(value, out)
        end
        out << "]"
      when Integer
        if object.abs > MAX_SAFE_INTEGER
          raise ArgumentError,
                "canonical JSON integers must be within the safe range (+/-#{MAX_SAFE_INTEGER}), got #{object}"
        end
        out << object.to_s
      when Float
        raise ArgumentError, "canonical JSON forbids floating-point numbers, got #{object}"
      else
        out << JSON.generate(object)
      end
      out
    end

    def checksum(envelope, excluded: ["checksum"])
      out = +""
      if envelope.is_a?(Hash)
        keys = envelope.keys.map(&:to_s).uniq.reject { |key| excluded.include?(key) }.sort
        out << "{"
        keys.each_with_index do |key, index|
          out << "," if index.positive?
          out << JSON.generate(key)
          out << ":"
          value = envelope.key?(key) ? envelope[key] : envelope[key.to_sym]
          write_value(value, out)
        end
        out << "}"
      else
        write_value(envelope, out)
      end
      "sha256:#{Digest::SHA256.hexdigest(out)}"
    end

    def with_checksum(envelope, excluded: ["checksum"])
      value = envelope.merge("checksum" => checksum(envelope, excluded: excluded))
      canonicalize(value)
    end

    def pretty(object)
      JSON.pretty_generate(canonicalize(object)) + "\n"
    end
  end
end
