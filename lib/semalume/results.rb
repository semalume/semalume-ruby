# frozen_string_literal: true

module Semalume
  # Typed value objects for the Semalume::Runtime API. The native engine
  # returns JSON payloads; the Runtime decodes them into these objects so
  # callers use accessors instead of hash keys.

  class SourceIdentity
    attr_reader :encoding, :byte_length, :sha256

    def initialize(payload)
      @encoding = payload["encoding"]
      @byte_length = payload["byte_length"]
      @sha256 = payload["sha256"]
    end
  end

  class Provenance
    attr_reader :grammar_checksum, :grammar_source_hash, :semantics_checksum,
                :semantics_source_hash, :vocabulary_version, :engine_name, :engine_version

    def initialize(payload)
      @grammar_checksum = payload["grammar_checksum"]
      @grammar_source_hash = payload["grammar_source_hash"]
      @semantics_checksum = payload["semantics_checksum"]
      @semantics_source_hash = payload["semantics_source_hash"]
      @vocabulary_version = payload["vocabulary_version"]
      @engine_name = payload["engine_name"]
      @engine_version = payload["engine_version"]
    end
  end

  class StreamDiagnostic
    attr_reader :code, :severity, :message, :rule, :offset, :end_offset,
                :line, :column, :end_line, :end_column

    def initialize(payload)
      @code = payload["code"]
      @severity = payload["severity"]
      @message = payload["message"]
      @rule = payload["rule"]
      @offset = payload["offset"]
      @end_offset = payload["endOffset"]
      @line = payload["line"]
      @column = payload["column"]
      @end_line = payload["endLine"]
      @end_column = payload["endColumn"]
    end

    def error?
      severity == "error"
    end

    def warning?
      severity == "warning"
    end

    def to_s
      location = line ? " (#{line}:#{column || 1})" : ""
      "#{severity}: [#{code}] #{message}#{location}"
    end
  end

  class SemanticStream
    attr_reader :kind, :schema_version, :language, :entry, :source, :provenance,
                :tokens, :diagnostics, :id

    def initialize(payload)
      @kind = payload["kind"]
      @schema_version = payload["schema_version"]
      @language = payload["language"]
      @entry = payload["entry"]
      @source = SourceIdentity.new(payload["source"] || {})
      @provenance = Provenance.new(payload["provenance"] || {})
      @tokens = Array(payload["tokens"]).map do |token|
        Token.new(
          offset: token["offset"],
          length: token["length"],
          line: token["line"],
          column: token["column"],
          role: token["role"],
          modifiers: Array(token["modifiers"]),
          language: token["language"]
        )
      end
      @diagnostics = Array(payload["diagnostics"]).map { |item| StreamDiagnostic.new(item) }
      @id = payload["id"]
    end

    def reconstructs?(input)
      cursor = 0
      tokens.each do |token|
        return false unless token.offset == cursor

        cursor += token.length
      end
      cursor == input.bytesize
    end

    def errors
      diagnostics.select(&:error?)
    end
  end

  class TokenLegend
    attr_reader :token_types, :token_modifiers

    def initialize(payload)
      @token_types = Array(payload["tokenTypes"])
      @token_modifiers = Array(payload["tokenModifiers"])
    end

    def type_name(index)
      token_types[index]
    end

    def modifier_names(mask)
      names = []
      bits = mask.to_i
      token_modifiers.each_with_index do |name, index|
        names << name if (bits & (1 << index)) != 0
      end
      names
    end
  end

  # Shared shape of the encoded token payloads (semantic tokens and editor
  # tokens): encoding, legend, result id and relative token data.
  class EncodedTokens
    attr_reader :kind, :encoding, :legend, :result_id, :data

    def initialize(payload)
      @kind = payload["kind"]
      @encoding = payload["encoding"]
      @legend = TokenLegend.new(payload["legend"] || {})
      @result_id = payload["resultId"]
      @data = Array(payload["data"])
    end
  end

  class SemanticTokens < EncodedTokens; end

  class EditorTokens < EncodedTokens
    attr_reader :schema_version

    def initialize(payload)
      super
      @schema_version = payload["schema_version"]
    end
  end

  class FormatEdit
    attr_reader :start, :end_offset, :new_text

    def initialize(payload)
      @start = payload["start"]
      @end_offset = payload["end"]
      @new_text = payload["newText"]
    end

    def range
      start...end_offset
    end
  end

  class FormatResult
    attr_reader :kind, :language, :mode, :edits, :formatted

    def initialize(payload)
      @kind = payload["kind"]
      @language = payload["language"]
      @mode = payload["mode"]
      @edits = Array(payload["edits"]).map { |edit| FormatEdit.new(edit) }
      @formatted = payload["formatted"]
    end

    def changed?
      !edits.empty?
    end
  end

  class CstNode
    attr_reader :id, :kind, :field, :path, :start_offset, :end_offset, :role,
                :modifiers, :language, :children

    def initialize(payload)
      @id = payload["id"]
      @kind = payload["kind"]
      @field = payload["field"]
      @path = payload["path"]
      @start_offset = payload["start"]
      @end_offset = payload["end"]
      @role = payload["role"]
      @modifiers = Array(payload["modifiers"])
      @language = payload["language"]
      @recovery = payload["recovery"] ? true : false
      @trivia = payload["trivia"] ? true : false
      @children = Array(payload["children"])
    end

    def recovery?
      @recovery
    end

    def trivia?
      @trivia
    end

    def leaf?
      children.empty?
    end

    def range
      start_offset...end_offset
    end

    def length
      end_offset - start_offset
    end
  end

  class Cst
    attr_reader :kind, :schema_version, :text_hash, :complete, :root, :nodes

    def initialize(payload)
      @kind = payload["kind"]
      @schema_version = payload["schema_version"]
      @text_hash = payload["text_hash"]
      @complete = payload["complete"] ? true : false
      @root = payload["root"]
      @nodes = Array(payload["nodes"]).map { |node| CstNode.new(node) }
      @by_id = {}
      @nodes.each { |node| @by_id[node.id] = node }
    end

    def complete?
      @complete
    end

    # The root node index (CST root/children are indices into nodes).
    def root_node
      @nodes[root]
    end

    def node(index_or_node)
      return index_or_node if index_or_node.is_a?(CstNode)

      @nodes[index_or_node]
    end

    # Looks up a node by its stable content-addressed id.
    def node_by_id(id)
      @by_id[id]
    end

    def children_of(node_or_index)
      parent = node(node_or_index)
      return [] unless parent

      parent.children.filter_map { |index| @nodes[index] }
    end

    def text(input, node_or_index)
      target = node(node_or_index)
      return "" unless target

      input.byteslice(target.start_offset, target.length).to_s
    end
  end

  class PresentationStyle
    ATTRS = %i[
      foreground background bold italic underline overline strikethrough
      superscript subscript highlight font_family font_style font_weight font_width
    ].freeze

    attr_reader(*ATTRS)

    def initialize(payload)
      @foreground = payload["foreground"]
      @background = payload["background"]
      @bold = payload["bold"] ? true : false
      @italic = payload["italic"] ? true : false
      @underline = payload["underline"] ? true : false
      @overline = payload["overline"] ? true : false
      @strikethrough = payload["strikethrough"] ? true : false
      @superscript = payload["superscript"] ? true : false
      @subscript = payload["subscript"] ? true : false
      @highlight = payload["highlight"]
      @font_family = payload["font_family"]
      @font_style = payload["font_style"]
      @font_weight = payload["font_weight"]
      @font_width = payload["font_width"]
    end
  end

  class ThemeRef
    attr_reader :id, :version, :checksum

    def initialize(payload)
      @id = payload["id"]
      @version = payload["version"]
      @checksum = payload["checksum"]
    end
  end

  class ProfileRef
    attr_reader :id, :checksum

    def initialize(payload)
      @id = payload["id"]
      @checksum = payload["checksum"]
    end
  end

  class PresentationSpan
    attr_reader :offset, :length, :text, :role, :modifiers, :language, :style

    def initialize(payload)
      @offset = payload["offset"]
      @length = payload["length"]
      @text = payload["text"]
      @role = payload["role"]
      @modifiers = Array(payload["modifiers"])
      @language = payload["language"]
      @style = PresentationStyle.new(payload["style"] || {})
    end

    def range
      offset...(offset + length)
    end
  end

  class Presentation
    attr_reader :kind, :schema_version, :medium, :vocabulary_version, :theme, :profile, :media, :spans

    def initialize(payload)
      @kind = payload["kind"]
      @schema_version = payload["schema_version"]
      @medium = payload["medium"]
      @vocabulary_version = payload["vocabulary_version"]
      @theme = ThemeRef.new(payload["theme"] || {})
      @profile = payload["profile"] ? ProfileRef.new(payload["profile"]) : nil
      @media = Array(payload["media"])
      @spans = Array(payload["spans"]).map { |span| PresentationSpan.new(span) }
    end
  end
end
