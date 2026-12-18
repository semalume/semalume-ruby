# frozen_string_literal: true

require "json"

module Semalume
  # Small shared helpers for actionable data commands and reference shapes.
  module DataSupport
    module_function

    def install_arg(kind, id)
      case kind
      when "theme" then "theme:#{id}"
      when "formatting" then "formatting:#{id}"
      else id.to_s
      end
    end

    def install_command(kind, id)
      "semalume data install #{install_arg(kind, id)}"
    end

    def fetch_command(collection_path = nil, lockfile_path = nil)
      parts = ["semalume data fetch"]
      parts << "--collection #{collection_path}" if collection_path && !collection_path.to_s.empty?
      parts << "--lockfile #{lockfile_path}" if lockfile_path && !lockfile_path.to_s.empty?
      parts.join(" ")
    end

    # Parses a CLI artifact spec (`json`, `theme:github`, `formatting:json`)
    # into `[kind, id]`.
    def parse_artifact_spec(spec)
      text = spec.to_s.strip
      if (match = text.match(/\A(language|theme|formatting):(.+)\z/))
        [match[1], match[2]]
      else
        ["language", text]
      end
    end

    def format_option(value)
      value.nil? ? "<none>" : value.to_s
    end

    def parse_json_object!(text, source)
      value = JSON.parse(text)
      unless value.is_a?(Hash)
        raise DataError, "#{source}: expected a JSON object"
      end
      value
    rescue JSON::ParserError => e
      raise DataError, "#{source}: invalid JSON: #{e.message}"
    end

    def read_json_object!(path)
      unless File.file?(path)
        raise DataMissingError, "file not found: #{path}"
      end
      parse_json_object!(File.read(path), path)
    rescue Errno::EACCES, Errno::ENOENT => e
      raise DataError, "cannot read #{path}: #{e.message}"
    end
  end
end
