# frozen_string_literal: true

require "json"

module Semalume
  # Model DSL: human-authored text DSLs for Semalume's model families. JSON
  # compiled packages are produced from these sources only.
  #
  #   semalume_theme "github" { ... }          -> <id>.smlt.json
  #   semalume_theme "flavor" { extends "..." } -> <flavor>.smlt.json (derived)
  #   semalume_formatting "json" { ... }       -> <id>.smlf.json
  #   semalume_semantics "1.0" language x { }  -> <id>.smls.json (Parser/Compiler)
  module ModelDSL
    class Error < StandardError
      attr_reader :line

      def initialize(message, line: nil)
        @line = line
        super(line ? "line #{line}: #{message}" : message)
      end
    end

    Node = Struct.new(:key, :args, :children, :line, keyword_init: true)

    STYLE_BOOLS = %w[bold italic underline overline strikethrough superscript subscript].freeze
    STYLE_STRINGS = %w[
      foreground background highlight font_family font_style font_weight font_width
    ].freeze
    STYLE_PROPERTIES = (STYLE_BOOLS + STYLE_STRINGS + ["named"]).freeze

    FORMATTING_OPTION_TYPES = {
      "indent_width" => Integer,
      "line_width" => Integer,
      "line_ending" => String,
      "final_newline" => [TrueClass, FalseClass].freeze,
      "max_blank_lines" => Integer,
    }.freeze
    FORMATTING_DEFAULTS = {
      "indent_width" => 2,
      "line_width" => 80,
      "line_ending" => "lf",
      "final_newline" => true,
      "max_blank_lines" => 1,
    }.freeze
    FORMATTING_CONSTRUCT_KEYS = %w[
      pairs separators space_after no_space_before no_space_after on_type_triggers
    ].freeze

    FORMATTING_BLOCK_KINDS = %w[heading fence list table callout].freeze
    FORMATTING_BLOCK_LIST_FIELDS = %w[bullets ordered].freeze

    module_function

    # ------------------------------------------------------------------
    # Shared DSL parser
    # ------------------------------------------------------------------

    def tokenize_line(line, line_no)
      tokens = []
      i = 0
      n = line.length
      while i < n
        ch = line[i]
        case ch
        when " ", "\t", "\r", "\n"
          i += 1
        when "#"
          break
        when "{", "}"
          tokens << [:brace, ch]
          i += 1
        when '"'
          i += 1
          buffer = +""
          closed = false
          while i < n
            c = line[i]
            if c == "\\"
              raise Error.new("unterminated escape", line: line_no) if i + 1 >= n

              nxt = line[i + 1]
              case nxt
              when '"' then buffer << '"'
              when "\\" then buffer << "\\"
              when "n" then buffer << "\n"
              when "t" then buffer << "\t"
              when "r" then buffer << "\r"
              when "u"
                hex = line[i + 2, 4]
                unless hex&.match?(/\A[0-9a-fA-F]{4}\z/)
                  raise Error.new("invalid unicode escape", line: line_no)
                end

                buffer << [hex.to_i(16)].pack("U")
                i += 4
              else
                raise Error.new("unknown escape \\#{nxt}", line: line_no)
              end
              i += 2
            elsif c == '"'
              i += 1
              closed = true
              break
            else
              buffer << c
              i += 1
            end
          end
          raise Error.new("unterminated string", line: line_no) unless closed

          tokens << [:string, buffer]
        else
          start = i
          while i < n && ![" ", "\t", "\r", "\n", "{", "}", "#", '"'].include?(line[i])
            i += 1
          end
          tokens << [:word, line[start...i]]
        end
      end
      tokens
    end

    def word_value(word)
      case word
      when "true" then true
      when "false" then false
      when /\A-?\d+\z/ then word.to_i
      else word
      end
    end

    def token_value(token, line_no)
      case token[0]
      when :string then token[1]
      when :word then word_value(token[1])
      else raise Error.new("unexpected token #{token[1].inspect}", line: line_no)
      end
    end

    def parse(text)
      roots = []
      stack = []
      text.each_line.with_index(1) do |raw, line_no|
        tokens = tokenize_line(raw, line_no)
        next if tokens.empty?

        if tokens.length == 1 && tokens[0] == [:brace, "}"]
          raise Error.new("unexpected '}'", line: line_no) if stack.empty?

          stack.pop
          next
        end
        if tokens.last == [:brace, "}"]
          raise Error.new("inline closing brace is not allowed; put '}' on its own line", line: line_no)
        end

        opens = tokens.last == [:brace, "{"]
        content = opens ? tokens[0..-2] : tokens
        raise Error.new("empty statement", line: line_no) if content.empty?

        key_token = content[0]
        unless key_token[0] == :word
          raise Error.new("statement must start with a keyword", line: line_no)
        end

        args = content[1..].map do |token|
          raise Error.new("unexpected brace", line: line_no) if token[0] == :brace

          token_value(token, line_no)
        end
        node = Node.new(key: key_token[1], args: args, children: [], line: line_no)
        if stack.empty?
          raise Error.new("unexpected statement outside root block", line: line_no) unless roots.empty? && opens

          roots << node
        else
          stack.last.children << node
        end
        stack.push(node) if opens
      end
      raise Error.new("unclosed block", line: text.lines.count) unless stack.empty?
      raise Error.new("empty document", line: 1) if roots.empty?

      roots.first
    end

    def expect_args(node, min, max = min)
      count = node.args.length
      return if count >= min && count <= max

      expected = min == max ? min.to_s : "#{min}..#{max}"
      raise Error.new("#{node.key}: expected #{expected} argument(s), got #{count}", line: node.line)
    end

    def expect_strings(node)
      node.args.each_with_index do |arg, index|
        unless arg.is_a?(String)
          raise Error.new("#{node.key}: argument #{index + 1} must be a quoted string", line: node.line)
        end
      end
    end

    def expect_no_children(node)
      return if node.children.empty?

      raise Error.new("#{node.key}: does not take a block", line: node.line)
    end

    def expect_block(node)
      return unless node.children.empty? && node.args.empty?

      raise Error.new("#{node.key}: expected a block", line: node.line)
    end

    # ------------------------------------------------------------------
    # Style blocks (themes, derived themes, formatting)
    # ------------------------------------------------------------------

    def build_style(children, allowed_extra: [])
      style = {}
      children.each do |node|
        key = node.key
        if key == "named"
          style["named"] = node.args.map do |arg|
            raise Error.new("named: expected string arguments", line: node.line) unless arg.is_a?(String)

            arg
          end
          style.delete("named") if style["named"].empty?
          next
        end
        unless STYLE_PROPERTIES.include?(key)
          unless allowed_extra.include?(key)
            raise Error.new("unknown style property #{key.inspect}", line: node.line)
          end

          next
        end
        expect_args(node, 1, 1)
        value = node.args[0]
        if STYLE_BOOLS.include?(key)
          unless value.is_a?(TrueClass) || value.is_a?(FalseClass)
            raise Error.new("#{key}: expected true or false", line: node.line)
          end
        else
          unless value.is_a?(String)
            raise Error.new("#{key}: expected a quoted string", line: node.line)
          end
        end
        style[key] = value
      end
      style
    end

    def extra_children(children, allowed_extra, node_key)
      children.each do |node|
        next if STYLE_PROPERTIES.include?(node.key)
        next if allowed_extra.include?(node.key)

        raise Error.new("#{node_key}: unknown statement #{node.key.inspect}", line: node.line)
      end
    end

    # ------------------------------------------------------------------
    # Theme DSL
    # ------------------------------------------------------------------

    def validate_role!(role, vocabulary, line)
      return if vocabulary.nil? || vocabulary.role?(role)

      raise Error.new("unknown role #{role.inspect} (not in vocabulary)", line: line)
    end

    def validate_modifiers!(modifiers, vocabulary, line)
      return if vocabulary.nil?

      modifiers.each do |modifier|
        next if vocabulary.modifier?(modifier)

        raise Error.new("unknown modifier #{modifier.inspect} (not in vocabulary)", line: line)
      end
    end

    def compile_theme(text, vocabulary: nil, source_path: nil, resolve_base: nil)
      compile_theme_with_stack(text, vocabulary: vocabulary, source_path: source_path,
                               resolve_base: resolve_base, stack: [])
    end

    def compile_theme_with_stack(text, vocabulary:, source_path:, resolve_base:, stack:)
      root = parse(text)
      unless root.key == "semalume_theme"
        raise Error.new("theme source must start with semalume_theme \"<id>\" {", line: root.line)
      end
      expect_args(root, 1, 1)
      expect_strings(root)
      id = root.args[0]

      name = nil
      version = nil
      vocabulary_version = nil
      variant_of = :unset
      extends_id = nil
      palette = nil
      base = nil
      selectors = []
      fallback = nil
      aliases = {}
      named_styles = {}
      media = nil
      provenance = nil

      root.children.each do |node|
        case node.key
        when "extends"
          expect_args(node, 1, 1)
          expect_no_children(node)
          expect_strings(node)
          extends_id = node.args[0]
        when "name"
          expect_args(node, 1, 1)
          expect_no_children(node)
          expect_strings(node)
          name = node.args[0]
        when "version"
          expect_args(node, 1, 1)
          expect_no_children(node)
          expect_strings(node)
          version = node.args[0]
        when "vocabulary_version"
          expect_args(node, 1, 1)
          expect_no_children(node)
          expect_strings(node)
          vocabulary_version = node.args[0]
        when "variant_of"
          expect_args(node, 1, 1)
          expect_no_children(node)
          expect_strings(node)
          variant_of = node.args[0]
        when "palette"
          expect_args(node, 0, 0)
          palette = []
          node.children.each do |entry|
            unless entry.key == "entry"
              raise Error.new("palette: expected entry statements, got #{entry.key.inspect}", line: entry.line)
            end
            expect_args(entry, 2, 2)
            expect_no_children(entry)
            expect_strings(entry)
            palette << { "name" => entry.args[0], "value" => entry.args[1] }
          end
        when "base"
          expect_args(node, 0, 0)
          base = build_style(node.children)
        when "selector"
          expect_args(node, 1, 1)
          expect_strings(node)
          role = node.args[0]
          validate_role!(role, vocabulary, node.line)
          modifiers = []
          source_token = nil
          style_children = []
          node.children.each do |child|
            case child.key
            when "modifiers"
              modifiers = child.args.map do |arg|
                raise Error.new("modifiers: expected string arguments", line: child.line) unless arg.is_a?(String)

                arg
              end
              validate_modifiers!(modifiers, vocabulary, child.line)
            when "source_token"
              expect_args(child, 1, 1)
              expect_strings(child)
              source_token = child.args[0]
            else
              style_children << child
            end
          end
          style = build_style(style_children)
          selector = {
            "role" => role,
            "modifiers" => modifiers,
            "style" => style,
          }
          selector["source_token"] = source_token if source_token
          selectors << selector
        when "fallback"
          expect_args(node, 1, 1)
          expect_strings(node)
          role = node.args[0]
          validate_role!(role, vocabulary, node.line)
          fallback = { "role" => role, "style" => build_style(node.children) }
        when "alias"
          expect_args(node, 2, 2)
          expect_no_children(node)
          expect_strings(node)
          aliases[node.args[0]] = node.args[1]
        when "named_style"
          expect_args(node, 1, 1)
          expect_strings(node)
          named_styles[node.args[0]] = build_style(node.children)
        when "media"
          expect_args(node, 0, 0)
          media = compile_media(node)
        when "provenance"
          expect_args(node, 0, 0)
          provenance = compile_provenance(node)
        else
          raise Error.new("unknown theme statement #{node.key.inspect}", line: node.line)
        end
      end

      if extends_id
        base_theme = resolve_base_theme(extends_id, source_path, vocabulary, resolve_base, stack: stack)
        derived = { "selectors" => selectors, "named_styles" => named_styles, "aliases" => aliases }
        envelope = merge_theme_extension(base_theme, id, name, version, vocabulary_version, variant_of,
                                         fallback, derived, extends_id, vocabulary)
        return CanonicalJSON.with_checksum(envelope)
      end

      raise Error.new("theme #{id.inspect}: missing palette block", line: root.line) if palette.nil?
      raise Error.new("theme #{id.inspect}: missing media block", line: root.line) if media.nil?
      raise Error.new("theme #{id.inspect}: missing provenance block", line: root.line) if provenance.nil?
      variant_of = nil if variant_of == :unset

      envelope = {
        "kind" => "semalume.theme",
        "schema_version" => "1.0.0",
        "id" => id,
        "name" => name || id,
        "version" => version || "1.0.0",
        "vocabulary_version" => vocabulary_version || "1.0.0",
        "variant_of" => variant_of,
        "palette" => palette,
        "base" => base || {},
        "selectors" => selectors,
        "fallback" => fallback || { "role" => "text", "style" => {} },
        "media" => media,
        "provenance" => provenance,
      }
      envelope["aliases"] = aliases unless aliases.empty?
      envelope["named_styles"] = named_styles unless named_styles.empty?
      CanonicalJSON.with_checksum(envelope)
    end
    private_class_method :compile_theme_with_stack

    # Resolves a derived theme's base theme (from an explicit resolver or a
    # sibling `.slt` source next to the derived theme source).
    def resolve_base_theme(base_id, source_path, vocabulary, resolve_base, stack: nil)
      if resolve_base
        base = resolve_base.call(base_id)
        raise Error.new("base theme #{base_id.inspect} not found", line: 1) if base.nil?

        return base
      end
      raise Error.new("extends #{base_id.inspect}: no source path to resolve the base theme", line: 1) if source_path.nil?

      base_path = File.join(File.dirname(File.expand_path(source_path)), "#{base_id}.slt")
      raise Error.new("extends #{base_id.inspect}: base theme source #{base_path} not found", line: 1) unless File.file?(base_path)

      stack ||= []
      if stack.include?(base_path)
        raise Error.new("theme extends cycle: #{(stack + [base_path]).join(" -> ")}", line: 1)
      end
      stack.push(base_path)
      begin
        compile_theme_with_stack(File.read(base_path), vocabulary: vocabulary, source_path: base_path,
                                 resolve_base: resolve_base, stack: stack)
      ensure
        stack.pop
      end
    end

    def merge_style(over, base)
      result = {}
      (STYLE_STRINGS + STYLE_BOOLS).each do |key|
        result[key] = over.key?(key) ? over[key] : base[key] if over.key?(key) || base.key?(key)
      end
      result
    end

    def expand_style(style, defs)
      out = {}
      Array(style["named"]).each do |name|
        definition = defs[name]
        next unless definition

        expanded = expand_style(definition, defs)
        out = merge_style(expanded, out)
      end
      inline = style.reject { |key, _| key == "named" }
      merge_style(inline, out)
    end

    def best_selector(selectors, role, modifiers)
      best = nil
      best_score = -1
      Array(selectors).each do |selector|
        next unless selector["role"] == role

        selector_modifiers = Array(selector["modifiers"])
        next unless selector_modifiers.all? { |modifier| modifiers.include?(modifier) }

        score = selector_modifiers.length
        next if score <= best_score

        best = selector["style"] || {}
        best_score = score
      end
      best
    end

    def dotted_chain(role)
      chain = []
      current = role.to_s
      loop do
        chain << current
        index = current.rindex(".")
        break unless index

        current = current[0...index]
      end
      chain.reverse
    end

    def normalize_resolved_style(style)
      result = {}
      STYLE_STRINGS.each do |key|
        result[key] = style[key] if style[key]
      end
      STYLE_BOOLS.each do |key|
        result[key] = style[key] ? true : false
      end
      result
    end

    def resolve_style_hash(base, derived, role, modifiers, vocabulary, named_defs)
      fallback = (base.dig("fallback", "style") || {})
      fallback = derived.dig("fallback", "style") || fallback if derived["fallback"]
      style = expand_style(fallback, named_defs)
      chain = if vocabulary && vocabulary.role?(role)
                vocabulary.role_chain(role)
              else
                dotted_chain(role)
              end
      chain.each do |chain_role|
        selector_style = best_selector(base["selectors"], chain_role, modifiers)
        style = merge_style(expand_style(selector_style, named_defs), style) if selector_style
      end
      chain.each do |chain_role|
        selector_style = best_selector(derived["selectors"], chain_role, modifiers)
        style = merge_style(expand_style(selector_style, named_defs), style) if selector_style
      end
      normalize_resolved_style(style)
    end

    def merge_theme_extension(base, id, name, version, vocabulary_version, variant_of, fallback,
                              derived, extends_id, vocabulary)
      named_defs = (base["named_styles"] || {}).merge(derived["named_styles"] || {})
      derived = derived.merge("fallback" => fallback) if fallback
      keys = {}
      (vocabulary ? vocabulary.role_names : []).each { |role| keys[[role, []]] = true }
      (Array(base["selectors"]) + Array(derived["selectors"])).each do |selector|
        keys[[selector["role"], Array(selector["modifiers"]).sort]] = true
      end
      base_selectors = Array(base["selectors"])
      selectors = keys.keys.sort_by { |role, modifiers| [role, modifiers] }.map do |role, modifiers|
        style = resolve_style_hash(base, derived, role, modifiers, vocabulary, named_defs)
        entry = { "role" => role, "modifiers" => modifiers, "style" => style }
        source = base_selectors.find do |selector|
          selector["role"] == role && Array(selector["modifiers"]).sort == modifiers
        end
        entry["source_token"] = source["source_token"] if source && source["source_token"]
        entry
      end
      merged_aliases = (base["aliases"] || {}).merge(derived["aliases"] || {})
      envelope = {
        "kind" => "semalume.theme",
        "schema_version" => "1.0.0",
        "id" => id,
        "name" => name || id,
        "version" => version || base["version"] || "1.0.0",
        "vocabulary_version" => vocabulary_version || base["vocabulary_version"] || "1.0.0",
        "variant_of" => variant_of == :unset ? base["variant_of"] : variant_of,
        "extends" => extends_id,
        "palette" => base["palette"] || [],
        "base" => base["base"] || {},
        "selectors" => selectors,
        "fallback" => derived.dig("fallback") || base["fallback"] || { "role" => "text", "style" => {} },
        "media" => base["media"] || {},
        "provenance" => base["provenance"] || {},
      }
      envelope["aliases"] = merged_aliases unless merged_aliases.empty?
      envelope["named_styles"] = named_defs unless named_defs.empty?
      envelope
    end

    def compile_media(node)
      media = {}
      node.children.each do |block|
        case block.key
        when "html"
          expect_args(block, 0, 0)
          html = {}
          block.children.each do |child|
            expect_args(child, 1, 1)
            expect_strings(child)
            html[child.key] = child.args[0]
          end
          media["html"] = html
        when "print"
          expect_args(block, 0, 0)
          print = {}
          block.children.each do |child|
            expect_args(child, 1, 1)
            expect_strings(child)
            print[child.key] = child.args[0]
          end
          media["print"] = print
        when "ansi"
          expect_args(block, 0, 0)
          ansi = {}
          block.children.each do |child|
            case child.key
            when "default_mode"
              expect_args(child, 1, 1)
              expect_strings(child)
              ansi["default_mode"] = child.args[0]
            when "modes"
              expect_strings(child)
              ansi["modes"] = child.args
            else
              expect_args(child, 1, 1)
              expect_strings(child)
              ansi[child.key] = child.args[0]
            end
          end
          media["ansi"] = ansi
        else
          raise Error.new("media: unknown medium #{block.key.inspect}", line: block.line)
        end
      end
      media
    end

    def compile_provenance(node)
      provenance = {}
      node.children.each do |child|
        if child.args.empty?
          raise Error.new("provenance.#{child.key}: expected a value", line: child.line)
        end
        provenance[child.key] =
          if child.args.length == 1
            child.args[0]
          else
            child.args.map { |arg| arg }
          end
      end
      provenance
    end

    # ------------------------------------------------------------------
    # Formatting DSL
    # ------------------------------------------------------------------

    def compile_formatting(text, vocabulary: nil, source_path: nil)
      root = parse(text)
      unless root.key == "semalume_formatting"
        raise Error.new("formatting source must start with semalume_formatting \"<lang>\" {", line: root.line)
      end
      expect_args(root, 1, 1)
      expect_strings(root)
      language = root.args[0]

      options = FORMATTING_DEFAULTS.dup
      constructs = {
        "pairs" => [],
        "separators" => [],
        "space_after" => [],
        "no_space_before" => [],
        "no_space_after" => [],
        "on_type_triggers" => [],
      }
      blocks = { "headings" => [], "fences" => [], "lists" => [], "tables" => [], "callouts" => [] }

      root.children.each do |node|
        case node.key
        when "option"
          expect_args(node, 2, 2)
          name = node.args[0]
          unless FORMATTING_OPTION_TYPES.key?(name)
            raise Error.new("unknown formatting option #{name.inspect}", line: node.line)
          end
          value = node.args[1]
          expected = FORMATTING_OPTION_TYPES[name]
          expected_list = expected.is_a?(Array) ? expected : [expected]
          unless expected_list.any? { |klass| value.is_a?(klass) }
            raise Error.new("option #{name}: wrong value type #{value.class}", line: node.line)
          end
          options[name] = value
        when "pair"
          expect_args(node, 2, 2)
          expect_strings(node)
          constructs["pairs"] << { "open" => node.args[0], "close" => node.args[1] }
        when "separator"
          expect_strings(node)
          constructs["separators"].concat(node.args)
        when "space_after"
          expect_strings(node)
          constructs["space_after"].concat(node.args)
        when "no_space_before"
          expect_strings(node)
          constructs["no_space_before"].concat(node.args)
        when "no_space_after"
          expect_strings(node)
          constructs["no_space_after"].concat(node.args)
        when "on_type_trigger"
          expect_strings(node)
          constructs["on_type_triggers"].concat(node.args)
        when "block"
          expect_args(node, 1, 1)
          expect_strings(node)
          compile_formatting_block(node, blocks)
        else
          raise Error.new("unknown formatting statement #{node.key.inspect}", line: node.line)
        end
      end

      constructs["blocks"] = blocks unless blocks.values.all?(&:empty?)

      envelope = {
        "kind" => "semalume.formatting",
        "schema_version" => "1.0.0",
        "language" => language,
        "options" => options,
        "constructs" => constructs,
      }
      CanonicalJSON.canonicalize(envelope)
    end

    def compile_formatting_block(node, blocks)
      kind = node.args[0]
      unless FORMATTING_BLOCK_KINDS.include?(kind)
        raise Error.new("unknown formatting block #{kind.inspect}", line: node.line)
      end
      fields = {}
      node.children.each do |child|
        if FORMATTING_BLOCK_LIST_FIELDS.include?(child.key)
          expect_strings(child)
          fields[child.key] = child.args.dup
        else
          raise Error.new("block #{kind}.#{child.key}: expected one value", line: child.line) unless child.args.length == 1

          fields[child.key] = child.args[0]
        end
      end
      case kind
      when "heading"
        require_block_fields(kind, fields, %w[marker max_level space_after trim_indent])
        require_block_marker(kind, fields, "marker", node)
        blocks["headings"] << {
          "marker" => fields["marker"],
          "max_level" => fields.fetch("max_level", 6),
          "space_after" => fields.fetch("space_after", true),
          "trim_indent" => fields.fetch("trim_indent", true),
        }
      when "fence"
        require_block_fields(kind, fields, %w[marker min_length allow_info])
        require_block_marker(kind, fields, "marker", node)
        blocks["fences"] << {
          "marker" => fields["marker"],
          "min_length" => fields.fetch("min_length", 3),
          "allow_info" => fields.fetch("allow_info", false),
        }
      when "list"
        require_block_fields(kind, fields, %w[bullets ordered repeat indent])
        blocks["lists"] << {
          "bullets" => Array(fields["bullets"]),
          "ordered" => Array(fields["ordered"]),
          "repeat" => fields.fetch("repeat", false),
          "indent" => fields.fetch("indent", "content"),
        }
      when "table"
        require_block_fields(kind, fields, %w[delimiter align_columns])
        require_block_marker(kind, fields, "delimiter", node)
        blocks["tables"] << {
          "delimiter" => fields["delimiter"],
          "align_columns" => fields.fetch("align_columns", true),
        }
      when "callout"
        require_block_fields(kind, fields, %w[open close align_columns])
        require_block_marker(kind, fields, "open", node)
        require_block_marker(kind, fields, "close", node)
        blocks["callouts"] << {
          "open" => fields["open"],
          "close" => fields["close"],
          "align_columns" => fields.fetch("align_columns", true),
        }
      end
    end

    def require_block_fields(kind, fields, allowed)
      unknown = fields.keys - allowed
      return if unknown.empty?

      raise Error.new("block #{kind}: unknown field #{unknown.first.inspect}")
    end

    def require_block_marker(kind, fields, name, _node)
      return if fields[name].is_a?(String) && !fields[name].empty?

      raise Error.new("block #{kind}: #{name} must be a non-empty string")
    end

    # ------------------------------------------------------------------
    # Emitters (JSON model hash -> DSL source text)
    # ------------------------------------------------------------------

    def quote(value)
      JSON.generate(value.to_s)
    end

    def emit_style_lines(lines, style, indent)
      pad = " " * indent
      STYLE_STRINGS.each do |key|
        next unless style.key?(key)

        lines << "#{pad}#{key} #{quote(style[key])}"
      end
      STYLE_BOOLS.each do |key|
        next unless style.key?(key)

        lines << "#{pad}#{key} #{style[key] ? "true" : "false"}"
      end
      if style.key?("named") && !Array(style["named"]).empty?
        lines << "#{pad}named #{Array(style["named"]).map { |name| quote(name) }.join(" ")}"
      end
      lines
    end

    def theme_to_dsl(theme)
      lines = []
      lines << "semalume_theme #{quote(theme["id"])} {"
      lines << "  name #{quote(theme["name"])}" if theme.key?("name")
      lines << "  version #{quote(theme["version"])}" if theme.key?("version")
      lines << "  vocabulary_version #{quote(theme["vocabulary_version"])}" if theme.key?("vocabulary_version")
      lines << "  variant_of #{quote(theme["variant_of"])}" if theme["variant_of"]
      lines << ""
      lines << "  palette {"
      Array(theme["palette"]).each do |entry|
        lines << "    entry #{quote(entry["name"])} #{quote(entry["value"])}"
      end
      lines << "  }"
      lines << ""
      lines << "  base {"
      emit_style_lines(lines, theme["base"] || {}, 4)
      lines << "  }"
      lines << ""
      Array(theme["named_styles"] && theme["named_styles"].keys.sort).each do |name|
        lines << "  named_style #{quote(name)} {"
        emit_style_lines(lines, theme["named_styles"][name], 4)
        lines << "  }"
      end
      Array(theme["selectors"]).each do |selector|
        lines << "  selector #{quote(selector["role"])} {"
        modifiers = Array(selector["modifiers"])
        unless modifiers.empty?
          lines << "    modifiers #{modifiers.map { |m| quote(m) }.join(" ")}"
        end
        lines << "    source_token #{quote(selector["source_token"])}" if selector["source_token"]
        emit_style_lines(lines, selector["style"] || {}, 4)
        lines << "  }"
      end
      if theme["aliases"].is_a?(Hash)
        theme["aliases"].keys.sort.each do |from|
          lines << "  alias #{quote(from)} #{quote(theme["aliases"][from])}"
        end
      end
      fallback = theme["fallback"] || { "role" => "text", "style" => {} }
      lines << "  fallback #{quote(fallback["role"])} {"
      emit_style_lines(lines, fallback["style"] || {}, 4)
      lines << "  }"
      lines << ""
      lines << "  media {"
      media = theme["media"] || {}
      if media["html"]
        lines << "    html {"
        media["html"].keys.sort.each do |key|
          lines << "      #{key} #{quote(media["html"][key])}"
        end
        lines << "    }"
      end
      if media["print"]
        lines << "    print {"
        media["print"].keys.sort.each do |key|
          lines << "      #{key} #{quote(media["print"][key])}"
        end
        lines << "    }"
      end
      if media["ansi"]
        lines << "    ansi {"
        media["ansi"].keys.sort.each do |key|
          value = media["ansi"][key]
          if value.is_a?(Array)
            lines << "      #{key} #{value.map { |v| quote(v) }.join(" ")}"
          else
            lines << "      #{key} #{quote(value)}"
          end
        end
        lines << "    }"
      end
      lines << "  }"
      lines << ""
      provenance = theme["provenance"] || {}
      lines << "  provenance {"
      provenance.keys.sort.each do |key|
        value = provenance[key]
        rendered =
          if value.is_a?(Array)
            value.map { |item| quote(item) }.join(" ")
          elsif value.is_a?(TrueClass) || value.is_a?(FalseClass)
            value ? "true" : "false"
          elsif value.is_a?(Integer)
            value.to_s
          else
            quote(value)
          end
        lines << "    #{key} #{rendered}"
      end
      lines << "  }"
      lines << "}"
      lines.join("\n") + "\n"
    end

    def derived_theme_to_dsl(profile)
      lines = []
      lines << "semalume_theme #{quote(profile["id"])} {"
      lines << "  extends #{quote(profile["base_theme"])}"
      Array(profile["named_styles"] && profile["named_styles"].keys.sort).each do |name|
        lines << "  named_style #{quote(name)} {"
        emit_style_lines(lines, profile["named_styles"][name], 4)
        lines << "  }"
      end
      Array(profile["overrides"]).each do |override|
        lines << "  selector #{quote(override["role"])} {"
        modifiers = Array(override["modifiers"])
        unless modifiers.empty?
          lines << "    modifiers #{modifiers.map { |m| quote(m) }.join(" ")}"
        end
        emit_style_lines(lines, override["style"] || {}, 4)
        lines << "  }"
      end
      lines << "}"
      lines.join("\n") + "\n"
    end

    def bool_literal(value)
      value ? "true" : "false"
    end

    def formatting_to_dsl(model)
      lines = []
      lines << "semalume_formatting #{quote(model["language"])} {"
      options = model["options"] || {}
      FORMATTING_DEFAULTS.keys.each do |key|
        next unless options.key?(key)

        value = options[key]
        rendered =
          if value.is_a?(TrueClass) || value.is_a?(FalseClass)
            value ? "true" : "false"
          elsif value.is_a?(Integer)
            value.to_s
          else
            quote(value)
          end
        lines << "  option #{key} #{rendered}"
      end
      constructs = model["constructs"] || {}
      lines << ""
      Array(constructs["pairs"]).each do |pair|
        lines << "  pair #{quote(pair["open"])} #{quote(pair["close"])}"
      end
      %w[separators space_after no_space_before no_space_after].each do |key|
        values = Array(constructs[key])
        next if values.empty?

        statement = {
          "separators" => "separator",
          "space_after" => "space_after",
          "no_space_before" => "no_space_before",
          "no_space_after" => "no_space_after",
        }[key]
        lines << "  #{statement} #{values.map { |v| quote(v) }.join(" ")}"
      end
      triggers = Array(constructs["on_type_triggers"])
      unless triggers.empty?
        lines << "  on_type_trigger #{triggers.map { |v| quote(v) }.join(" ")}"
      end
      blocks = constructs["blocks"] || {}
      Array(blocks["headings"]).each do |heading|
        lines << ""
        lines << "  block heading {"
        lines << "    marker #{quote(heading["marker"])}"
        lines << "    max_level #{heading["max_level"]}" if heading.key?("max_level")
        lines << "    space_after #{bool_literal(heading["space_after"])}" if heading.key?("space_after")
        lines << "    trim_indent #{bool_literal(heading["trim_indent"])}" if heading.key?("trim_indent")
        lines << "  }"
      end
      Array(blocks["fences"]).each do |fence|
        lines << ""
        lines << "  block fence {"
        lines << "    marker #{quote(fence["marker"])}"
        lines << "    min_length #{fence["min_length"]}" if fence.key?("min_length")
        lines << "    allow_info #{bool_literal(fence["allow_info"])}" if fence.key?("allow_info")
        lines << "  }"
      end
      Array(blocks["lists"]).each do |list|
        lines << ""
        lines << "  block list {"
        bullets = Array(list["bullets"])
        lines << "    bullets #{bullets.map { |v| quote(v) }.join(" ")}" unless bullets.empty?
        ordered = Array(list["ordered"])
        lines << "    ordered #{ordered.map { |v| quote(v) }.join(" ")}" unless ordered.empty?
        lines << "    repeat #{bool_literal(list["repeat"])}" if list.key?("repeat")
        lines << "    indent #{quote(list["indent"])}" if list.key?("indent")
        lines << "  }"
      end
      Array(blocks["tables"]).each do |table|
        lines << ""
        lines << "  block table {"
        lines << "    delimiter #{quote(table["delimiter"])}"
        lines << "    align_columns #{bool_literal(table["align_columns"])}" if table.key?("align_columns")
        lines << "  }"
      end
      Array(blocks["callouts"]).each do |callout|
        lines << ""
        lines << "  block callout {"
        lines << "    open #{quote(callout["open"])}"
        lines << "    close #{quote(callout["close"])}"
        lines << "    align_columns #{bool_literal(callout["align_columns"])}" if callout.key?("align_columns")
        lines << "  }"
      end
      lines << "}"
      lines.join("\n") + "\n"
    end
  end
end
