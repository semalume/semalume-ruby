# frozen_string_literal: true

require "fileutils"
require "optparse"
require "json"

module Semalume
  class CLI
    USAGE = <<~TEXT
      usage: semalume <command> [options]

      commands:
        compile <source> [--vocabulary PATH] [-o PATH]   compile DSL source to a JSON package
          sources: .smls (semantics) .smlt (theme) .smlf (formatting)
        lint <source> [--vocabulary PATH] [--strict]      validate a DSL source
        validate [<package.json> | <language-dir> | --language-dir DIR | --classification C --grammar G]
                 [--vocabulary PATH] [--build-dir DIR] [--theme T] [--lint L]
                 [--grammar G] [--languages-dir DIR]
                                                          validate a compiled package, artifact pair or language directory
        build [--vocabulary PATH] [--roots DIR] [--jobs N] [--cache DIR]
                                                          compile all DSL sources to build outputs
        version                                           print compiler version
        data <command> [options]                          manage the shared Semalume data cache
          install <id> [--registry URL] [--version V] [--bundle PATH] [--offline]
          fetch --collection FILE [--lockfile FILE] [--registry URL] [--offline]
          lock --collection FILE [--registry URL] [--bundle PATH] [--offline] [--out FILE]
          list | verify | update | remove <id> | gc

      Compiled JSON packages (.smls.json .smlt.json .smlf.json) are
      build outputs, not sources. Grammar sources (.parg) are compiled by PARG.

      The shared cache defaults to $SEMALUME_CACHE, then $XDG_CACHE_HOME/semalume,
      then ~/.cache/semalume. The data registry defaults to
      https://www.semalume.org/data/index.json (override SEMALUME_REGISTRY or
      --registry). Use `semalume data install theme:<id>` or
      `semalume data install formatting:<id>` for non-language artifacts.
    TEXT

    def self.run(argv, stdout: $stdout, stderr: $stderr)
      new(stdout: stdout, stderr: stderr).run(argv.dup)
    end

    def initialize(stdout: $stdout, stderr: $stderr)
      @stdout = stdout
      @stderr = stderr
    end

    def run(argv)
      command = argv.shift
      case command
      when "compile" then compile(argv)
      when "lint" then lint(argv)
      when "validate" then validate(argv)
      when "build" then build(argv)
      when "data" then data(argv)
      when "version", "--version"
        @stdout.puts Semalume::VERSION
        0
      when nil, "-h", "--help"
        @stdout.write(USAGE)
        command.nil? ? 64 : 0
      else
        @stderr.puts "unknown command: #{command}"
        @stderr.write(USAGE)
        64
      end
    rescue OptionParser::ParseError => e
      @stderr.puts "error: #{e.message}"
      @stderr.write(USAGE)
      64
    end

    private

    def options(argv)
      opts = {
        vocabulary: ENV["SEMALUME_VOCABULARY"], output: nil, strict: false, build_dir: nil,
        language_dir: nil, classification: nil, grammar: nil, theme: nil, lint: nil,
        languages_dir: nil
      }
      parser = OptionParser.new do |o|
        o.on("--vocabulary PATH") { |value| opts[:vocabulary] = value }
        o.on("-o PATH", "--output PATH") { |value| opts[:output] = value }
        o.on("--build-dir DIR") { |value| opts[:build_dir] = value }
        o.on("--language-dir DIR") { |value| opts[:language_dir] = value }
        o.on("--languages-dir DIR") { |value| opts[:languages_dir] = value }
        o.on("--classification PATH") { |value| opts[:classification] = value }
        o.on("--grammar PATH") { |value| opts[:grammar] = value }
        o.on("--theme PATH") { |value| opts[:theme] = value }
        o.on("--lint PATH") { |value| opts[:lint] = value }
        o.on("--strict") { opts[:strict] = true }
      end
      parser.parse!(argv)
      path = argv.shift
      [opts, path]
    end

    def have_vocabulary?(opts)
      !(opts[:vocabulary].nil? || opts[:vocabulary].empty?)
    end

    def require_vocabulary(opts)
      return true if have_vocabulary?(opts)

      @stderr.puts "error: --vocabulary PATH or SEMALUME_VOCABULARY is required"
      false
    end

    def report(result)
      result.diagnostics.each { |diagnostic| @stderr.puts diagnostic.to_s }
    end

    def compile_model_source(path, vocabulary)
      text = File.read(path)
      case path
      when /\.smlt\z/
        ModelDSL.compile_theme(text, vocabulary: vocabulary, source_path: path)
      when /\.smlf\z/
        ModelDSL.compile_formatting(text, vocabulary: vocabulary, source_path: path)
      else
        raise ModelDSL::Error, "unsupported model source: #{path}"
      end
    end

    def compile(argv)
      opts, path = options(argv)
      unless path
        @stderr.puts "error: missing source path"
        return 64
      end
      unless File.file?(path)
        @stderr.puts "error: source not found: #{path}"
        return 64
      end

      case path
      when /\.smls\z/
        return 64 unless require_vocabulary(opts)

        compiler = Compiler.new(path, vocabulary_path: opts[:vocabulary])
        result = compiler.compile
        report(result)
        if result.ok
          output = opts[:output] || compiler.default_output_path
          compiler.write(result, output)
          @stdout.puts "compiled #{output} (#{result.artifact["checksum"]})"
          0
        else
          1
        end
      when /\.smla\z/
        @stderr.puts "error: .smla appearance profiles are retired; author a derived theme (.smlt) with extends"
        1
      when /\.smlt\z/, /\.smlf\z/
        if path.end_with?(".smlt") && !have_vocabulary?(opts)
          return 64 unless require_vocabulary(opts)
        end
        vocabulary = have_vocabulary?(opts) ? Vocabulary.load(opts[:vocabulary]) : nil
        artifact = compile_model_source(path, vocabulary)
        output = opts[:output] || "#{path}.json"
        File.write(output, CanonicalJSON.pretty(artifact))
        checksum = artifact["checksum"] ? " (#{artifact["checksum"]})" : ""
        @stdout.puts "compiled #{output}#{checksum}"
        0
      when /\.semalume\z/
        @stderr.puts "error: .semalume sources are retired; rename to .smls and use semalume_semantics"
        1
      else
        @stderr.puts "error: unsupported source type #{path}"
        64
      end
    rescue ModelDSL::Error, PargSource::Error => e
      @stderr.puts "error: #{e.message}"
      1
    end

    def lint(argv)
      opts, path = options(argv)
      unless path
        @stderr.puts "error: missing source path"
        return 64
      end
      unless File.file?(path)
        @stderr.puts "error: source not found: #{path}"
        return 64
      end

      case path
      when /\.smls\z/
        return 64 unless require_vocabulary(opts)

        compiler = Compiler.new(path, vocabulary_path: opts[:vocabulary])
        result = compiler.compile
        report(result)
        failed = result.errors.any? || (opts[:strict] && result.warnings.any?)
        @stdout.puts(failed ? "lint failed" : "lint clean")
        failed ? 1 : 0
      when /\.smla\z/
        @stderr.puts "error: .smla appearance profiles are retired; author a derived theme (.smlt) with extends"
        1
      when /\.smlt\z/, /\.smlf\z/
        vocabulary = have_vocabulary?(opts) ? Vocabulary.load(opts[:vocabulary]) : nil
        begin
          compile_model_source(path, vocabulary)
          @stdout.puts "lint clean"
          0
        rescue ModelDSL::Error => e
          @stderr.puts "error: #{e.message}"
          @stdout.puts "lint failed"
          1
        end
      when /\.semalume\z/
        @stderr.puts "error: .semalume sources are retired; rename to .smls and use semalume_semantics"
        1
      else
        @stderr.puts "error: unsupported source type #{path}"
        64
      end
    end

    def model_artifact_errors(path, expected_kind)
      envelope = JSON.parse(File.read(path))
      errors = []
      errors << "kind #{envelope["kind"].inspect} != #{expected_kind.inspect}" unless envelope["kind"] == expected_kind
      errors << "schema_version #{envelope["schema_version"].inspect}" unless envelope["schema_version"] == "1.0.0"
      if envelope["checksum"].to_s.empty?
        errors << "missing checksum"
      else
        computed = CanonicalJSON.checksum(envelope, excluded: %w[checksum byte_checksum])
        errors << "checksum mismatch" unless envelope["checksum"] == computed
      end
      errors
    rescue JSON::ParserError, Errno::ENOENT, NoMethodError => e
      ["cannot validate #{path}: #{e.message}"]
    end

    def validate_language_dir(dir, opts)
      return 64 unless require_vocabulary(opts)
      unless Dir.exist?(dir)
        @stderr.puts "error: language directory not found: #{dir}"
        return 64
      end

      result = LanguageValidator.new(dir, vocabulary_path: opts[:vocabulary], build_dir: opts[:build_dir]).validate
      report(result)
      @stdout.puts(result.ok ? "language valid" : "language invalid")
      result.ok ? 0 : 1
    end

    def validate_languages_dir(root, opts)
      return 64 unless require_vocabulary(opts)
      unless Dir.exist?(root)
        @stderr.puts "error: languages directory not found: #{root}"
        return 64
      end

      ids = Dir.children(root).sort.select { |id| File.file?(File.join(root, id, "manifest.json")) }
      failed = 0
      ids.each do |id|
        dir = File.join(root, id)
        result = LanguageValidator.new(dir, vocabulary_path: opts[:vocabulary], build_dir: opts[:build_dir]).validate
        next if result.ok

        @stderr.puts("#{id}: language invalid")
        report(result)
        failed += 1
      end
      if failed.zero?
        @stdout.puts("languages valid: #{ids.length}/#{ids.length}")
        0
      else
        @stdout.puts("languages invalid: #{failed}/#{ids.length}")
        1
      end
    end

    def validate_artifact(opts, path = nil)
      artifact = path || opts[:classification]
      result = ArtifactValidator.new(
        artifact,
        vocabulary_path: opts[:vocabulary],
        grammar_override: path ? nil : opts[:grammar]
      ).validate
      report(result)
      ok = result.ok
      if opts[:theme]
        kind = opts[:theme].end_with?(".smlf.json") ? "semalume.formatting" : "semalume.theme"
        errors = model_artifact_errors(opts[:theme], kind)
        errors.each { |message| @stderr.puts("error: #{message}") }
        ok &&= errors.empty?
      end
      if opts[:lint]
        lint_result = SemanticLintValidator.new(opts[:lint]).validate
        report(lint_result)
        ok &&= lint_result.ok
      end
      @stdout.puts(ok ? "artifact valid" : "artifact invalid")
      ok ? 0 : 1
    end

    def validate(argv)
      opts, path = options(argv)
      return validate_languages_dir(opts[:languages_dir], opts) if opts[:languages_dir]
      return validate_language_dir(opts[:language_dir], opts) if opts[:language_dir]
      return validate_artifact(opts) if opts[:classification]
      unless path
        @stderr.puts "error: missing package or language path"
        return 64
      end
      unless File.exist?(path)
        @stderr.puts "error: path not found: #{path}"
        return 64
      end

      if File.directory?(path)
        return validate_language_dir(path, opts)
      end
      return 64 unless File.file?(path)

      case path
      when /\.smls\.json\z/
        validate_artifact(opts, path)
      when /\.(smla)\.json\z/
        @stderr.puts "error: semalume.appearance packages are retired; use a derived semalume.theme package (.smlt.json)"
        1
      when /\.(smlt|smlf)\.json\z/
        expected = {
          "smlt" => "semalume.theme",
          "smlf" => "semalume.formatting",
        }[Regexp.last_match(1)]
        errors = model_artifact_errors(path, expected)
        errors.each { |message| @stderr.puts "error: #{message}" }
        @stdout.puts(errors.empty? ? "artifact valid" : "artifact invalid")
        errors.empty? ? 0 : 1
      else
        @stderr.puts "error: unsupported package type #{path}"
        64
      end
    end

    def build(argv)
      opts = {
        vocabulary: ENV["SEMALUME_VOCABULARY"] || "grammars/vocabulary/semalume-vocabulary.json",
        roots: Dir.pwd,
        only: "all",
        jobs: nil,
        cache: nil,
      }
      parser = OptionParser.new do |o|
        o.on("--vocabulary PATH") { |value| opts[:vocabulary] = value }
        o.on("--roots DIR") { |value| opts[:roots] = value }
        o.on("--only WHAT") { |value| opts[:only] = value }
        o.on("--jobs N", Integer) { |value| opts[:jobs] = value }
        o.on("--cache DIR") { |value| opts[:cache] = value }
      end
      parser.parse!(argv)
      unless %w[all languages formatting themes].include?(opts[:only])
        @stderr.puts "error: --only must be one of all, languages, formatting, themes"
        return 64
      end
      if opts[:jobs] && opts[:jobs] < 1
        @stderr.puts "error: --jobs must be a positive integer"
        return 64
      end
      unless argv.empty?
        @stderr.puts "error: unexpected arguments: #{argv.join(" ")}"
        return 64
      end
      roots = File.expand_path(opts[:roots])
      vocabulary_path = File.expand_path(opts[:vocabulary], roots)
      built = {}
      if opts[:only] == "all" || opts[:only] == "languages"
        built["languages"] = Builder.build_languages(
          languages_dir: File.join(roots, "grammars", "languages"),
          out_dir: File.join(roots, "build", "artifacts", "languages"),
          vocabulary_path: vocabulary_path,
          jobs: opts[:jobs],
          cache_dir: opts[:cache]
        )
      end
      if opts[:only] == "all" || opts[:only] == "formatting"
        built["formatting"] = Builder.build_formatting(
          formatting_dir: File.join(roots, "grammars", "formatting"),
          out_dir: File.join(roots, "build", "artifacts", "formatting")
        )
      end
      if opts[:only] == "all" || opts[:only] == "themes"
        built["themes"] = Builder.build_themes(
          themes_dir: File.join(roots, "themes"),
          out_dir: File.join(roots, "build", "artifacts"),
          vocabulary_path: vocabulary_path
        )
      end
      artifacts = File.join(roots, "build", "artifacts")
      if File.file?(vocabulary_path)
        FileUtils.mkdir_p(artifacts)
        FileUtils.cp(vocabulary_path, File.join(artifacts, "vocabulary.json"))
      end
      @stdout.puts "built #{built.keys.join(", ")}"
      0
    end

    # --- `semalume data` ----------------------------------------------------

    DATA_USAGE = <<~TEXT
      usage: semalume data <command> [options]

      commands:
        install <id> [--registry URL] [--version V] [--bundle PATH] [--offline] [--cache DIR]
        fetch --collection FILE [--lockfile FILE] [--registry URL] [--offline] [--cache DIR]
        lock --collection FILE [--bundle PATH] [--registry URL] [--offline] [--out FILE]
        list [--cache DIR]
        verify [--cache DIR]
        update [--registry URL] [--offline] [--cache DIR]
        remove <id> [--cache DIR]
        gc [--cache DIR]
    TEXT

    def data(argv)
      subcommand = argv.shift
      case subcommand
      when "install" then data_install(argv)
      when "fetch" then data_fetch(argv)
      when "lock" then data_lock(argv)
      when "list" then data_list(argv)
      when "verify" then data_verify(argv)
      when "update" then data_update(argv)
      when "remove" then data_remove(argv)
      when "gc" then data_gc(argv)
      when nil, "-h", "--help"
        @stdout.write(DATA_USAGE)
        subcommand.nil? ? 64 : 0
      else
        @stderr.puts "unknown data command: #{subcommand}"
        @stderr.write(DATA_USAGE)
        64
      end
    rescue Semalume::DataError => e
      @stderr.puts "error: #{e.message}"
      1
    rescue OptionParser::ParseError => e
      @stderr.puts "error: #{e.message}"
      64
    end

    def data_options(argv, allow: [])
      opts = { registry: nil, version: nil, bundle: nil, offline: false,
               cache: nil, collection: nil, lockfile: nil, out: nil }
      parser = OptionParser.new do |o|
        o.on("--registry URL") { |value| opts[:registry] = value } if allow.include?(:registry)
        o.on("--version V") { |value| opts[:version] = value } if allow.include?(:version)
        o.on("--bundle PATH") { |value| opts[:bundle] = value } if allow.include?(:bundle)
        o.on("--offline") { opts[:offline] = true } if allow.include?(:offline)
        o.on("--cache DIR") { |value| opts[:cache] = value } if allow.include?(:cache)
        o.on("--collection FILE") { |value| opts[:collection] = value } if allow.include?(:collection)
        o.on("--lockfile FILE") { |value| opts[:lockfile] = value } if allow.include?(:lockfile)
        o.on("--out FILE") { |value| opts[:out] = value } if allow.include?(:out)
      end
      parser.parse!(argv)
      [opts, argv]
    end

    def data_manager(opts, offline: opts[:offline])
      Semalume::DataManager.new(cache_root: opts[:cache], registry_url: opts[:registry],
                                offline: offline)
    end

    def data_install(argv)
      opts, rest = data_options(argv, allow: %i[registry version bundle offline cache])
      spec = rest.shift
      if spec.nil? || spec.strip.empty?
        @stderr.puts "error: semalume data install <id> [--registry URL] [--version V] [--bundle PATH] [--offline]"
        return 64
      end

      manager = data_manager(opts)
      reports = manager.install(spec, version: opts[:version], bundle: opts[:bundle],
                                registry_url: opts[:registry], offline: opts[:offline])
      reports.each { |report| @stdout.puts report.to_s }
      0
    end

    def data_fetch(argv)
      opts, rest = data_options(argv, allow: %i[collection lockfile registry offline cache])
      if opts[:collection].nil? || opts[:collection].strip.empty?
        @stderr.puts "error: semalume data fetch --collection FILE [--lockfile FILE] [--registry URL] [--offline]"
        return 64
      end

      manager = data_manager(opts)
      reports = manager.fetch_collection(collection: opts[:collection], lockfile: opts[:lockfile],
                                         registry_url: opts[:registry], offline: opts[:offline])
      reports.each { |report| @stdout.puts report.to_s }
      0
    end

    def data_lock(argv)
      opts, = data_options(argv, allow: %i[collection bundle registry offline cache out])
      if opts[:collection].nil? || opts[:collection].strip.empty?
        @stderr.puts "error: semalume data lock --collection FILE [--registry URL] [--bundle PATH] [--offline] [--out FILE]"
        return 64
      end

      manager = data_manager(opts)
      lock = manager.lock_collection(collection: opts[:collection], bundle: opts[:bundle],
                                     registry_url: opts[:registry], offline: opts[:offline])
      if opts[:out]
        lock.write(opts[:out])
        @stdout.puts "wrote #{opts[:out]}"
      else
        @stdout.write(lock.to_json)
      end
      0
    end

    def data_list(argv)
      opts, = data_options(argv, allow: %i[cache])
      cache = Semalume::Cache.new(opts[:cache])
      entries = cache.entries.sort_by(&:sort_key)
      if entries.empty?
        @stdout.puts "no artifacts installed"
        return 0
      end
      entries.each do |entry|
        @stdout.puts "#{entry.kind} #{entry.id} #{entry.version} #{entry.checksum} #{entry.origin}"
      end
      0
    end

    def data_verify(argv)
      opts, = data_options(argv, allow: %i[cache])
      cache = Semalume::Cache.new(opts[:cache])
      result = cache.verify
      if result.ok?
        @stdout.puts "cache valid (#{result.artifact_count} artifacts)"
        0
      else
        result.errors.each { |message| @stderr.puts "error: #{message}" }
        @stdout.puts "cache invalid"
        1
      end
    end

    def data_update(argv)
      opts, = data_options(argv, allow: %i[registry offline cache])
      manager = data_manager(opts)
      reports = manager.update(registry_url: opts[:registry], offline: opts[:offline])
      reports.each { |report| @stdout.puts report.to_s }
      0
    end

    def data_remove(argv)
      opts, rest = data_options(argv, allow: %i[cache])
      spec = rest.shift
      if spec.nil? || spec.strip.empty?
        @stderr.puts "error: semalume data remove <id>"
        return 64
      end

      kind = nil
      id = spec
      if (match = spec.match(/\A(language|theme|formatting):(.+)\z/))
        kind = match[1]
        id = match[2]
      end
      cache = Semalume::Cache.new(opts[:cache])
      removed = cache.remove(id, kind: kind)
      removed.each do |entry|
        @stdout.puts "removed #{entry.kind} #{entry.id} #{entry.version}"
      end
      0
    end

    def data_gc(argv)
      opts, = data_options(argv, allow: %i[cache])
      cache = Semalume::Cache.new(opts[:cache])
      removed = cache.gc
      @stdout.puts "removed #{removed.length} unreferenced object#{removed.length == 1 ? "" : "s"}"
      0
    end
  end
end
