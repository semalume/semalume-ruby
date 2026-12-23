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

    class << self
      # Compatibility rubric: no load-time global monkeypatches unless Parsanol
      # exposes no explicit option/configuration for the behaviour. When a
      # patch is unavoidable it must:
      #   1. be version/constant-gated (const_defined? checks, no version
      #      arithmetic that could fire on an unknown future Parsanol),
      #   2. live in this compile-only adapter so highlighting-only load
      #      (`require "semalume"`, Runtime/Catalog) never requires Parsanol
      #      or applies any patch (see spec/semalume_compiler_spec.rb),
      #   3. cite the upstream issue that introduced the incompatible check
      #      and why existing published artifacts must keep compiling, and
      #   4. preserve byte-identical compiled artifacts.
      # All four patches below target compile-time lint/state-schema/registry
      # internals that Parsanol does not expose as options.
      #
      # parsanol-ruby#655 rejects duplicate capture names inside one sequence;
      # Semalume token grammars intentionally reuse a capture name for
      # repeated token leaves (for example the opening and closing quote of a
      # string literal), which predates that lint and works at runtime.
      # Suppress the new lint at load time so existing sources keep compiling
      # and their artifacts stay byte-identical.
      def apply_parsanol_compat!
        lints = Parsanol::PARG::Lints if Parsanol::PARG.const_defined?(:Lints)
        if lints && lints.const_defined?(:DuplicateCaptures)
          lints::DuplicateCaptures.class_eval do
            def errors(_document, _compiler)
              []
            end

            def warnings(_document, _compiler)
              []
            end
          end
        end
        if Parsanol::PARG.const_defined?(:StateSchema)
          # parsanol-ruby#661 requires state slots to be declared in the grammar
          # header and adds an explicit `expr: null` member on StateSet atoms.
          # Existing Semalume lexers predate the header requirement and their
          # published artifacts pin the pre-1.8.17.1 atom encoding.
          Parsanol::PARG::StateSchema.class_eval do
            def validate!
              true
            end
          end
        end

        # Parsanol stores compile-time registries in class/module instance
        # variables. Ractors cannot read unshareable values there, so make
        # every registry entry deeply frozen and drop the one strategy-local
        # memo table.
        if lints && lints.const_defined?(:Alternatives)
          lints::Alternatives.class_eval do
            private

            def checked(document, compiler)
              results = []
              document.rules.each do |name, node|
                next unless node.kind == :alt

                results.concat(check_alternatives(name, node, document, compiler))
              end
              results
            end
          end
        end
        if lints && lints.respond_to?(:strategies)
          strategies = lints.strategies
          strategies.each_value { |strategy| deep_freeze(strategy) }
          deep_freeze(strategies)
        end
        if Parsanol::PARG.const_defined?(:Compiler) &&
           Parsanol::PARG::Compiler.const_defined?(:BUILTIN_CLASSES)
          deep_freeze(Parsanol::PARG::Compiler::BUILTIN_CLASSES)
        end

        # The pure-Ruby VM caches compiled programs in module instance
        # variables, which non-main Ractors cannot access. Skip the VM there
        # and let atoms fall back to the interpreter (the semantics oracle).
        if Parsanol.const_defined?(:Atoms) && Parsanol.const_defined?(:VM)
          Parsanol::Atoms # load atoms before VM to avoid Parsanol's circular require
          vm = Parsanol::VM
          unless vm.singleton_class.method_defined?(:semalume_program_for_with_cache)
            vm.singleton_class.class_eval do
              alias_method :semalume_program_for_with_cache, :program_for
              def program_for(atom)
                return nil unless Ractor.current.equal?(Ractor.main)

                semalume_program_for_with_cache(atom)
              end
            end
          end
        end

        # The native envelope self-test uses process-global FFI/Rust handle
        # caches in some Parsanol builds. In worker Ractors replay the baked
        # tests through the pure-Ruby artifact lane instead; the failure list
        # is identical and Ractor-local.
        if Parsanol::PARG.const_defined?(:Compiler) &&
           Parsanol::PARG::Compiler.respond_to?(:self_test)
          compiler_singleton = Parsanol::PARG::Compiler.singleton_class
          unless compiler_singleton.method_defined?(:semalume_self_test_with_cache)
            compiler_singleton.class_eval do
              alias_method :semalume_self_test_with_cache, :self_test
              def self_test(envelope, tables_dir: nil)
                if Ractor.current.equal?(Ractor.main)
                  return semalume_self_test_with_cache(envelope, tables_dir: tables_dir)
                end

                tests = envelope["tests"].to_a
                return [] if tests.empty?

                artifact = Parsanol::PARG::Artifact.from_json(JSON.generate(envelope),
                                                              tables_dir: tables_dir)
                artifact.run_test_list(tests, mode: :ruby)
              end
            end
          end
        end

        # Resolve native availability in the loading Ractor; Parsanol records
        # it in class state that worker Ractors can then read.
        Parsanol::Native.available? if Parsanol.const_defined?(:Native)
      end

      def deep_freeze(node)
        case node
        when Hash
          node.each do |key, value|
            deep_freeze(key)
            deep_freeze(value)
          end
        when Array
          node.each { |value| deep_freeze(value) }
        end
        node.freeze
      end
      private :deep_freeze

      def strip_null_expr!(node)
        case node
        when Hash
          node.delete("expr") if node["expr"].nil? && node.key?("expr")
          node.each_value { |value| strip_null_expr!(value) }
        when Array
          node.each { |value| strip_null_expr!(value) }
        end
        node
      end

      # The module-level facade delegates to the per-Ractor default Context;
      # pass `context:` explicitly to use a specific Context.
      def compile(path, context: Semalume::Context.current)
        context.compile_parg(path)
      end
    end

    def initialize(path)
      @path = path
      source = File.read(path, encoding: "UTF-8")
      begin
        document = Parsanol::PARG::Parser.new(source).parse
        Parsanol::PARG::Imports.merge!(document, [File.dirname(path)])
        tables_dir = default_tables_dir(path)
        result = Parsanol::PARG::Compiler.compile(document, tables_dir: tables_dir,
                                                  metadata: :strip)
        @envelope = result.envelope
        @lint_meta = result.lint_meta
        # Native compile-time metadata sidecar (parsanol-ruby#640/#657):
        # the compiler strips lint/source/docs/tests out of the runtime
        # envelope and returns them alongside for the sidecar.
        @metadata = result.metadata || {}
        # Newer compilers omit a nil `bindings` member and add `expr: null` to
        # state atoms; keep the established envelope shape so published
        # artifacts stay byte-identical.
        @envelope["bindings"] = nil unless @envelope.key?("bindings")
        self.class.strip_null_expr!(@envelope["entries"])
        # Keep the established semantics_hash contract of published artifacts:
        # computed over the payload with source/docs/tests and without lint.
        legacy_hash_payload = @envelope.merge(
          "source" => @metadata["source"],
          "docs" => @metadata["docs"],
          "tests" => @metadata["tests"]
        )
        @envelope["semantics_hash"] = Parsanol::PARG::Compiler.semantics_hash(legacy_hash_payload)
        # Environment-dependent producer metadata ("onigmo (Ruby x.y.z)",
        # compiler version) must not affect the sealed checksum: drop it
        # before the checksum is recomputed so artifacts are reproducible
        # across Ruby patch versions.
        %w[unicode_tables compiler_version].each { |key| @envelope.delete(key) }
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
      metadata = @metadata || {}
      metadata = metadata.merge("lint" => @lint_meta) if !@lint_meta.nil? && !metadata.key?("lint")
      Parsanol::PARG::Compiler.metadata_sidecar_json(envelope, metadata)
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

require "parsanol"
Semalume::PargSource.apply_parsanol_compat!
