# frozen_string_literal: true

module Semalume
  class Diagnostic
    SEVERITIES = %i[error warning].freeze

    attr_reader :severity, :code, :message, :file, :line, :column

    def initialize(severity:, code:, message:, file: nil, line: nil, column: nil)
      raise ArgumentError, "unknown severity #{severity}" unless SEVERITIES.include?(severity)

      @severity = severity
      @code = code.to_s
      @message = message
      @file = file
      @line = line
      @column = column
    end

    def error?
      severity == :error
    end

    def warning?
      severity == :warning
    end

    def to_s
      location = [file, line, column].compact.join(":")
      prefix = location.empty? ? "" : "#{location}: "
      "#{prefix}#{severity}: [#{code}] #{message}"
    end

    def to_h
      { "severity" => severity.to_s, "code" => code, "message" => message }
    end
  end
end
