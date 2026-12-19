# frozen_string_literal: true

module Semalume
  # Parses the Semalume semantics DSL (.smls):
  #
  #   semalume_semantics "1.0" language json {
  #     grammar "json.parg" entry "main"
  #     rule string_literal -> scope string.quoted
  #     path object.member.key -> scope entity.name.property
  #     embed string_literal with grammar "../javascript/javascript.parg" entry "main"
  #   }
  class Parser
    Binding = Struct.new(:kind, :selector, :role, :modifiers, :line, :column, keyword_init: true)
    Embed = Struct.new(:selector, :selector_kind, :grammar_file, :entry, :max_depth, :line, :column,
                       keyword_init: true)
    Delegate = Struct.new(:root_grammar_file, :root_entry, :language_grammar_file, :language_entry,
                          :needle, :line, :column, keyword_init: true)
    Literate = Struct.new(:base_grammar_file, :base_entry, :tex_grammar_file, :tex_entry, :style,
                          :line, :column, keyword_init: true)
    Document = Struct.new(:version, :language, :grammar_file, :grammar_entry, :grammar_line,
                          :bindings, :embeds, :delegate, :literate, :diagnostics, :file,
                          keyword_init: true)

    HEADER = /\Asemalume_semantics\s+"([^"]+)"\s+language\s+([a-z][a-z0-9_]*)\s*\{\s*\z/
    GRAMMAR = /\Agrammar\s+"([^"]+)"\s+entry\s+"([^"]+)"\s*\z/
    BINDING = /\A(rule|path)\s+([A-Za-z_][\w.]*)\s*->\s*scope\s+([A-Za-z_][\w.]*)(.*)\z/
    EMBED = /\Aembed\s+([A-Za-z_][\w.]*)\s+with\s+grammar\s+"([^"]+)"\s+entry\s+"([^"]+)"(?:\s+max_depth\s+(\d+))?\s*\z/
    DELEGATE = /\Adelegate\s+root\s+"([^"]+)"\s+entry\s+"([^"]+)"\s+language\s+"([^"]+)"\s+entry\s+"([^"]+)"(?:\s+needle\s+"([^"]+)")?\s*\z/
    LITERATE = /\Aliterate\s+base\s+"([^"]+)"\s+entry\s+"([^"]+)"\s+tex\s+"([^"]+)"\s+entry\s+"([^"]+)"(?:\s+style\s+"([^"]+)")?\s*\z/
    MODIFIER_TAIL = /\A(?:\s+modifier\s+[A-Za-z_][\w,]*)*\s*\z/
    LITERATE_STYLES = %w[auto bird latex].freeze

    def initialize(text, file: nil)
      @text = text
      @file = file
    end

    def parse
      diagnostics = []
      document = Document.new(version: nil, language: nil, grammar_file: nil, grammar_entry: nil,
                              grammar_line: nil, bindings: [], embeds: [], delegate: nil,
                              literate: nil, diagnostics: diagnostics, file: @file)

      lines = strip_comments(@text).each_line.to_a
      state = :header
      lines.each_with_index do |raw, index|
        line_number = index + 1
        line = raw.strip
        next if line.empty?

        case state
        when :header
          if (match = HEADER.match(line))
            document.version = match[1]
            document.language = match[2]
            state = :body
          else
            diagnostics << error("missing-header",
                                 %(expected `semalume_semantics "1.0" language <id> {`),
                                 line_number)
            return document
          end
        when :body
          if line == "}"
            state = :done
          elsif line == "{"
            diagnostics << error("unexpected-statement", "brace groups are not allowed inside the body", line_number)
          elsif (match = GRAMMAR.match(line))
            if document.grammar_file
              diagnostics << error("duplicate-grammar", "grammar declaration already given", line_number)
            else
              document.grammar_file = match[1]
              document.grammar_entry = match[2]
              document.grammar_line = line_number
            end
          elsif (match = BINDING.match(line))
            parse_binding(document, match, line_number, diagnostics)
          elsif (match = EMBED.match(line))
            parse_embed(document, match, line_number, diagnostics)
          elsif (match = DELEGATE.match(line))
            parse_delegate(document, match, line_number, diagnostics)
          elsif (match = LITERATE.match(line))
            parse_literate(document, match, line_number, diagnostics)
          else
            diagnostics << error("unexpected-statement", "unrecognized statement: #{line}", line_number)
          end
        when :done
          diagnostics << error("trailing-content", "content after the closing brace", line_number)
        end
      end

      if state == :header
        diagnostics << error("missing-header", "source is empty or lacks a header", 1)
      elsif state == :body
        diagnostics << error("unclosed-block", "missing closing brace", lines.size)
      end
      if document.grammar_file.nil? && state != :header
        diagnostics << error("missing-grammar", "a grammar declaration is required", lines.size)
      end
      if document.version && document.version != "1.0"
        diagnostics << error("unsupported-version",
                             %(unsupported semalume source version #{document.version.inspect}; expected "1.0"),
                             1)
      end

      document
    end

    private

    def parse_binding(document, match, line_number, diagnostics)
      kind = match[1]
      selector = match[2]
      role = match[3]
      tail = match[4].to_s
      unless MODIFIER_TAIL.match?(tail)
        diagnostics << error("unexpected-statement", "malformed binding modifier clause#{tail.inspect}",
                             line_number)
        return
      end

      modifiers = tail.scan(/\bmodifier\s+([A-Za-z_][\w,]*)/).flatten
                      .flat_map { |names| names.split(",") }
                      .reject(&:empty?)
      document.bindings << Binding.new(kind: kind, selector: selector, role: role, modifiers: modifiers,
                                       line: line_number, column: match.begin(0) + 1)
    end

    def parse_embed(document, match, line_number, diagnostics)
      selector = match[1]
      max_depth = match[4] ? match[4].to_i : 4
      if max_depth < 1
        diagnostics << error("invalid-depth", "max_depth must be at least 1", line_number)
      end
      document.embeds << Embed.new(selector: selector,
                                   selector_kind: selector.include?(".") ? "path" : "rule",
                                   grammar_file: match[2], entry: match[3],
                                   max_depth: max_depth, line: line_number,
                                   column: match.begin(0) + 1)
    end

    def parse_delegate(document, match, line_number, diagnostics)
      if document.delegate || document.literate
        diagnostics << error("duplicate-delegate",
                             "only one delegate/literate declaration is allowed per file", line_number)
        return
      end
      document.delegate = Delegate.new(root_grammar_file: match[1], root_entry: match[2],
                                       language_grammar_file: match[3], language_entry: match[4],
                                       needle: match[5] || "other", line: line_number,
                                       column: match.begin(0) + 1)
    end

    def parse_literate(document, match, line_number, diagnostics)
      if document.delegate || document.literate
        diagnostics << error("duplicate-delegate",
                             "only one delegate/literate declaration is allowed per file", line_number)
        return
      end
      style = match[5] || "auto"
      unless LITERATE_STYLES.include?(style)
        diagnostics << error("invalid-delegate-style",
                             "unknown literate style #{style.inspect} (expected auto, bird, or latex)",
                             line_number)
      end
      document.literate = Literate.new(base_grammar_file: match[1], base_entry: match[2],
                                       tex_grammar_file: match[3], tex_entry: match[4],
                                       style: style, line: line_number,
                                       column: match.begin(0) + 1)
    end

    def error(code, message, line)
      Diagnostic.new(severity: :error, code: code, message: message, file: @file, line: line, column: 1)
    end

    def strip_comments(text)
      text.each_line.map do |line|
        out = +""
        in_string = false
        escaped = false
        line.each_char do |character|
          if in_string
            out << character
            if escaped
              escaped = false
            elsif character == "\\"
              escaped = true
            elsif character == '"'
              in_string = false
            end
          elsif character == '"'
            in_string = true
            out << character
          elsif character == "#"
            break
          else
            out << character
          end
        end
        out.rstrip + "\n"
      end.join
    end
  end
end
