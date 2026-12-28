# frozen_string_literal: true

require "json"

module Semalume
  # Validation for optional canonical `semalume.compiled-plan` artifacts.
  module CompiledPlan
    SHA_PATTERN = /\Asha256:[0-9a-f]{64}\z/

    module_function

    def load(path)
      DataSupport.parse_json_object!(File.read(path), path)
    rescue Errno::ENOENT, Errno::EACCES => e
      raise DataError, "cannot read compiled plan #{path}: #{e.message}"
    end

    def validate(plan, language_id: nil, grammar_checksum: nil,
                 semantics_checksum: nil, source_hash: nil)
      unless plan.is_a?(Hash)
        raise DataError, "compiled plan must be a JSON object"
      end

      kind = plan["kind"]
      unless kind == "semalume.compiled-plan"
        raise DataError,
              "compiled plan: expected kind \"semalume.compiled-plan\", got #{kind.inspect}"
      end
      schema = plan["schema_version"]
      unless schema.is_a?(String) && schema.match?(/\A1\.[0-9]+\.[0-9]+\z/)
        raise DataCompatibilityError,
              "compiled plan schema_version #{schema.inspect} is not supported (supported: 1.x)"
      end
      unless plan["plan_format_version"] == 1
        raise DataCompatibilityError,
              "compiled plan plan_format_version #{plan["plan_format_version"].inspect} is not supported"
      end

      %w[codegen_version main_language main_entry].each do |field|
        value = plan[field]
        unless value.is_a?(String) && !value.empty?
          raise DataError, "compiled plan: missing required field `#{field}`"
        end
      end

      declared = plan["checksum"]
      computed = CanonicalJSON.checksum(plan)
      unless declared == computed
        raise DataChecksumError,
              "compiled plan checksum mismatch: declared #{declared.inspect}, computed #{computed}"
      end

      main_language = plan["main_language"]
      if language_id && main_language != language_id
        raise DataError,
              "compiled plan main_language #{main_language.inspect} does not match language #{language_id.inspect}"
      end

      validate_sources!(plan["sources"], language_id: language_id,
                        grammar_checksum: grammar_checksum,
                        semantics_checksum: semantics_checksum,
                        source_hash: source_hash)

      char_classes = plan["char_classes"]
      unless char_classes.is_a?(Array)
        raise DataError, "compiled plan `char_classes` must be an array"
      end

      validate_languages!(plan["languages"], main_language: main_language)
      plan
    end

    def validate_file(path, **options)
      validate(load(path), **options)
    end

    def validate_sources!(sources, language_id:, grammar_checksum:, semantics_checksum:, source_hash:)
      unless sources.is_a?(Array) && !sources.empty?
        raise DataError, "compiled plan `sources` must be a non-empty array"
      end

      sources.each_with_index do |source, index|
        unless source.is_a?(Hash)
          raise DataError, "compiled plan source #{index} must be an object"
        end

        language = source["language"]
        unless language.is_a?(String) && !language.empty?
          raise DataError, "compiled plan source #{index} is missing `language`"
        end
        %w[grammar_checksum semantics_checksum source_hash].each do |field|
          value = source[field]
          unless value.is_a?(String) && SHA_PATTERN.match?(value)
            raise DataError,
                  "compiled plan source #{language.inspect} has invalid `#{field}` #{value.inspect}"
          end
        end
      end

      return unless language_id

      source = sources.find { |entry| entry["language"] == language_id }
      if source.nil?
        raise DataError, "compiled plan sources do not include language #{language_id.inspect}"
      end

      {
        "grammar_checksum" => grammar_checksum,
        "semantics_checksum" => semantics_checksum,
        "source_hash" => source_hash
      }.each do |field, expected|
        next if expected.nil?
        next if source[field] == expected

        raise DataChecksumError,
              "compiled plan #{field} #{source[field].inspect} does not match language artifact #{expected.inspect}"
      end
    end

    def validate_languages!(languages, main_language:)
      unless languages.is_a?(Array) && !languages.empty?
        raise DataError, "compiled plan `languages` must be a non-empty array"
      end

      ids = []
      languages.each_with_index do |language, index|
        unless language.is_a?(Hash)
          raise DataError, "compiled plan language #{index} must be an object"
        end

        id = language["id"]
        unless id.is_a?(String) && !id.empty?
          raise DataError, "compiled plan language #{index} is missing `id`"
        end
        if ids.include?(id)
          raise DataError, "compiled plan languages contain duplicate id #{id.inspect}"
        end

        ids << id
        entries = language["entries"]
        unless entries.is_a?(Array) && !entries.empty?
          raise DataError, "compiled plan language #{id.inspect} `entries` must be a non-empty array"
        end
        default_entry = language["default_entry"]
        unless default_entry.is_a?(String) && !default_entry.empty?
          raise DataError, "compiled plan language #{id.inspect} is missing `default_entry`"
        end
        unless language["defaults"].is_a?(Hash)
          raise DataError, "compiled plan language #{id.inspect} `defaults` must be an object"
        end
        %w[bindings embeds].each do |field|
          value = language[field]
          unless value.nil? || value.is_a?(Array)
            raise DataError, "compiled plan language #{id.inspect} `#{field}` must be an array"
          end
        end
      end
      return if ids.include?(main_language)

      raise DataError, "compiled plan main_language #{main_language.inspect} is not listed"
    end
  end
end
