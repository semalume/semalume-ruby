# frozen_string_literal: true

require "digest"
require "json"

module Semalume
  # Compiles a PARG grammar DSL source (.parg) in-process via Parsanol and
  # exposes the same query surface as GrammarArtifact for the semantics
  # compiler. Compiled PARG envelopes are build outputs, never authored.
  class PargSource
    class Error < StandardError; end

    # Compile-time-only envelope members split into the metadata sidecar
    # (parsanol-ruby#640/#657, parsanol-rs#1009): never read while parsing.
    # `lint` is already omitted by compiling with lint: :omit.
    METADATA_FIELDS = %w[source docs tests].freeze

    attr_reader :path, :envelope

    @cache = {}

    class << self
      def compile(path)
        expanded = File.expand_path(path)
        raise Error, "grammar source not found: #{expanded}" unless File.file?(expanded)

        stamp = [File.mtime(expanded), File.size(expanded)]
        cached = @cache[expanded]
        return cached[1] if cached && cached[0] == stamp

        compiled = new(expanded)
        @cache[expanded] = [stamp, compiled]
        compiled
      end
    end

    def initialize(path)
      @path = path
      require "parsanol"
      source = File.read(path, encoding: "UTF-8")
      begin
        document = Parsanol::PARG::Parser.new(source).parse
        Parsanol::PARG::Imports.merge!(document, [File.dirname(path)])
        tables_dir = default_tables_dir(path)
        result = Parsanol::PARG::Compiler.compile(document, tables_dir: tables_dir, lint: :omit)
        @envelope = result.envelope
        @lint_meta = result.lint_meta
        # Compile-time-only metadata (source/docs/tests) moves to the
        # sidecar; the runtime envelope keeps only parse members.
        @metadata = {}
        METADATA_FIELDS.each do |field|
          @metadata[field] = @envelope.delete(field) if @envelope.key?(field)
        end
        # Environment-dependent producer metadata ("onigmo (Ruby x.y.z)",
        # compiler version) must not affect the sealed checksum: drop it
        # before the checksum is recomputed so artifacts are reproducible
        # across Ruby patch versions.
        %w[unicode_tables compiler_version].each { |key| @envelope.delete(key) }
        @envelope.delete("byte_checksum")
        @envelope["checksum"] = Parsanol::PARG::Compiler.checksum(@envelope)
      rescue StandardError => e
        raise Error, "cannot compile grammar source #{File.basename(path)}: #{e.message}"
      end
    end

    def checksum
      envelope["checksum"]
    end

    # Compile-time lint metadata kept out of the runtime envelope
    # (semalume/grammars#35); sealed into <id>.parg.meta.json.
    def lint_meta
      @lint_meta
    end

    def lint_meta_json
      require "parsanol"
      Parsanol::PARG::Compiler.lint_meta_json(envelope, @lint_meta)
    end

    # Compile-time metadata moved out of the runtime envelope (source, docs,
    # tests, lint): hashes of the original authoring material.
    attr_reader :metadata

    def metadata?
      !@metadata.nil? && (!@metadata.empty? || !@lint_meta.nil?)
    end

    # The full compile-time metadata sidecar (<id>.parg.meta.json): the
    # parsanol-ruby#657 contract — sorted-key JSON with kind
    # "parg.lint-meta", schema_version, artifact_checksum (the stripped
    # runtime envelope's canonical checksum), and the optional lint, source,
    # docs, tests members. Byte-compatible with the Rust
    # strip_metadata_with_lint_sidecar when only lint is present.
    def metadata_json
      require "parsanol"
      payload = {
        "kind" => "parg.lint-meta",
        "schema_version" => "1.0.0",
        "artifact_checksum" => envelope["checksum"],
      }
      payload["lint"] = @lint_meta unless @lint_meta.nil?
      METADATA_FIELDS.each do |field|
        payload[field] = @metadata[field] if @metadata.key?(field)
      end
      "#{JSON.generate(Parsanol::PARG::Compiler.canonicalize(payload))}\n"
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
      raise Error, "grammar source #{File.basename(path)} has no entry #{name.inspect}"
    end

    def capture_names(entry_name)
      atoms = entry(entry_name).fetch("grammar").fetch("atoms")
      names = []
      collect_named(atoms, names)
      names.uniq.sort
    end

    def verify_source!
      source = @metadata["source"]
      declared = envelope["source_hash"]
      return true if source.nil? || declared.nil?

      computed = Digest::SHA256.hexdigest(source)
      return true if computed == declared

      raise Error, "compiled grammar source_hash does not match its embedded source"
    end

    private

    def default_tables_dir(file)
      dir = File.dirname(file)
      candidate = File.join(dir, "tables")
      candidate = File.join(File.dirname(dir), "tables") unless File.directory?(candidate)
      File.directory?(candidate) ? candidate : dir
    end

    def collect_named(node, out)
      case node
      when Hash
        if node.key?("Named") && node["Named"].is_a?(Hash) && node["Named"]["name"]
          out << node["Named"]["name"].to_s
        end
        node.each_value { |value| collect_named(value, out) }
      when Array
        node.each { |value| collect_named(value, out) }
      end
    end
  end
end
