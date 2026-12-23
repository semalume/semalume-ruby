# frozen_string_literal: true

require "json"

module Semalume
  class EngineError < StandardError
    attr_reader :code, :details, :payload

    def initialize(message = nil, code: nil, details: nil, payload: nil)
      super(message)
      @code = code
      @details = details
      @payload = payload
    end
  end

  class SchemaError < EngineError; end
  class ChecksumError < EngineError; end
  class CompatibilityError < EngineError; end
  class GrammarError < EngineError; end
  class InputError < EngineError; end
  class NotFoundError < EngineError; end
  class MissingArtifactError < EngineError; end
  class InvalidArtifactError < EngineError; end
  class IoError < EngineError; end

  class EngineError
    CLASS_BY_CODE = {
      "io" => IoError,
      "json" => SchemaError,
      "artifact_kind" => SchemaError,
      "unsupported_schema" => SchemaError,
      "missing_field" => SchemaError,
      "invalid_manifest" => SchemaError,
      "unsupported_manifest_schema" => SchemaError,
      "invalid_canonical" => SchemaError,
      "checksum_mismatch" => ChecksumError,
      "blob_checksum_mismatch" => ChecksumError,
      "artifact_checksum_mismatch" => ChecksumError,
      "runtime_incompatible" => CompatibilityError,
      "vocabulary_version_mismatch" => CompatibilityError,
      "grammar_pairing" => GrammarError,
      "artifact_not_installed" => MissingArtifactError,
      "unknown_entry" => NotFoundError,
      "unknown_language" => NotFoundError,
      "unknown_document" => NotFoundError,
      "invalid_theme" => InvalidArtifactError,
      "invalid_lint" => InvalidArtifactError,
      "parse_failed" => InputError,
      "invalid_delegate" => InputError,
      "invalid_edit" => InputError,
      "unsupported_encoding" => InputError,
      "version_constraint" => InputError,
      "lock_mismatch" => InputError
    }.freeze
  end

  module EngineErrors
    module_function

    def translate(error)
      payload = JSON.parse(error.message)
      return nil unless payload.is_a?(Hash) && payload["schema_version"] && payload["code"]

      klass = EngineError::CLASS_BY_CODE.fetch(payload["code"], EngineError)
      klass.new(payload["message"], code: payload["code"], details: payload["details"], payload: payload)
    rescue JSON::ParserError
      nil
    end
  end
end
