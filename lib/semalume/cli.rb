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
        validate <package.json> [--vocabulary PATH]       validate a compiled package
        build [--vocabulary PATH] [--roots DIR]           compile all DSL sources to build outputs
        version                                           print compiler version

      Compiled JSON packages (.smls.json .smlt.json .smlf.json) are
      build outputs, not sources. Grammar sources (.parg) are compiled by PARG.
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
    end

    private

    def options(argv)
      opts = { vocabulary: ENV["SEMALUME_VOCABULARY"], output: nil, strict: false }
      parser = OptionParser.new do |o|
        o.on("--vocabulary PATH") { |value| opts[:vocabulary] = value }
        o.on("-o PATH", "--output PATH") { |value| opts[:output] = value }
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
      return 64 unless path
      return 64 unless File.file?(path)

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
      return 64 unless path
      return 64 unless File.file?(path)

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

    def validate(argv)
      opts, path = options(argv)
      return 64 unless path
      return 64 unless File.file?(path)

      case path
      when /\.smls\.json\z/
        return 64 unless require_vocabulary(opts)

        result = ArtifactValidator.new(path, vocabulary_path: opts[:vocabulary]).validate
        report(result)
        @stdout.puts(result.ok ? "artifact valid" : "artifact invalid")
        result.ok ? 0 : 1
      when /\.(smla)\.json\z/
        @stderr.puts "error: semalume.appearance packages are retired; use a derived semalume.theme package (.smlt.json)"
        1
      when /\.(smlt|smlf)\.json\z/
        envelope = JSON.parse(File.read(path))
        expected = {
          "smlt" => "semalume.theme",
          "smlf" => "semalume.formatting",
        }[Regexp.last_match(1)]
        errors = []
        errors << "kind #{envelope["kind"].inspect} != #{expected.inspect}" unless envelope["kind"] == expected
        errors << "schema_version #{envelope["schema_version"].inspect}" unless envelope["schema_version"] == "1.0.0"
        if envelope.key?("checksum")
          computed = CanonicalJSON.checksum(envelope, excluded: %w[checksum byte_checksum])
          errors << "checksum mismatch" unless envelope["checksum"] == computed
        end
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
      }
      parser = OptionParser.new do |o|
        o.on("--vocabulary PATH") { |value| opts[:vocabulary] = value }
        o.on("--roots DIR") { |value| opts[:roots] = value }
        o.on("--only WHAT") { |value| opts[:only] = value }
      end
      parser.parse!(argv)
      roots = File.expand_path(opts[:roots])
      vocabulary_path = File.expand_path(opts[:vocabulary], roots)
      built = {}
      if opts[:only] == "all" || opts[:only] == "languages"
        built["languages"] = Builder.build_languages(
          languages_dir: File.join(roots, "grammars", "languages"),
          out_dir: File.join(roots, "build", "artifacts", "languages"),
          vocabulary_path: vocabulary_path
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
  end
end
