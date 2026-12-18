# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"

module Semalume
  # Builds compiled model packages (backend JSON) from DSL sources.
  # Outputs are written only under the explicit out-dir; source trees are
  # never modified and never contain compiled JSON packages.
  module Builder
    module_function

    def sealed_parg_json(envelope)
      require "parsanol"
      Parsanol::PARG::Compiler.seal_json(envelope)
    end

    def write_package(path, artifact)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, CanonicalJSON.pretty(artifact))
      path
    end

    def build_languages(languages_dir:, out_dir:, vocabulary_path:)
      FileUtils.mkdir_p(out_dir)
      results = {}
      Dir.children(languages_dir).sort.each do |id|
        dir = File.join(languages_dir, id)
        manifest_path = File.join(dir, "manifest.json")
        parg_path = File.join(dir, "#{id}.parg")
        smls_path = File.join(dir, "#{id}.smls")
        next unless File.file?(manifest_path) && File.file?(parg_path) && File.file?(smls_path)

        manifest = JSON.parse(File.read(manifest_path))
        parg_source = PargSource.compile(parg_path)
        parg_source.verify_source!
        target = File.join(out_dir, id)
        FileUtils.mkdir_p(target)

        parg_path_out = File.join(target, "#{id}.parg.json")
        File.write(parg_path_out, sealed_parg_json(parg_source.envelope))
        if parg_source.lint_meta
          File.write(File.join(target, "#{id}.parg.meta.json"), parg_source.lint_meta_json)
        end

        compiler = Compiler.new(smls_path, vocabulary_path: vocabulary_path)
        result = compiler.compile
        unless result.ok
          errors = result.diagnostics.map(&:to_s).join("\n")
          raise "cannot compile semantics source #{smls_path}:\n#{errors}"
        end
        smls_path_out = File.join(target, "#{id}.smls.json")
        File.write(smls_path_out, CanonicalJSON.pretty(result.artifact))

        package = {
          "kind" => "semalume.language-package",
          "schema_version" => "1.0.0",
          "id" => id,
          "version" => manifest["version"] || "1.0.0",
          "title" => manifest["title"],
          "aliases" => manifest["aliases"] || [],
          "filenames" => manifest["filenames"] || [],
          "mimetypes" => manifest["mimetypes"] || [],
          "entries" => manifest["entries"] || [],
          "default_entry" => manifest["default_entry"],
          "sources" => {
            "grammar" => "#{id}.parg",
            "semantics" => "#{id}.smls",
          },
          "artifacts" => {
            "grammar" => {
              "path" => "#{id}.parg.json",
              "checksum" => parg_source.checksum,
              "source_hash" => parg_source.source_hash,
              "source_file_hash" => "sha256:#{Digest::SHA256.hexdigest(File.read(parg_path))}",
            },
            "semantics" => {
              "path" => "#{id}.smls.json",
              "checksum" => result.artifact["checksum"],
              "source_file_hash" => "sha256:#{Digest::SHA256.hexdigest(File.read(smls_path))}",
            },
          },
          "provenance" => manifest["provenance"],
          "license" => manifest["license"],
          "corpus" => manifest["corpus"],
        }
        write_package(File.join(target, "#{id}.package.json"), package)
        results[id] = {
          "version" => manifest["version"] || "1.0.0",
          "grammar_checksum" => parg_source.checksum,
          "semantics_checksum" => result.artifact["checksum"],
        }
      end
      File.write(
        File.join(out_dir, "index.json"),
        CanonicalJSON.pretty({ "kind" => "semalume.language-build-index", "schema_version" => "1.0.0", "languages" => results })
      )
      results
    end

    def build_themes(themes_dir:, out_dir:, vocabulary_path:)
      FileUtils.mkdir_p(out_dir)
      vocabulary = Vocabulary.load(vocabulary_path)
      results = {}
      cache = {}
      compile = lambda do |id|
        return cache[id] if cache[id]

        source_path = File.join(themes_dir, "themes", "#{id}.slt")
        raise "theme source not found: #{source_path}" unless File.file?(source_path)

        artifact = ModelDSL.compile_theme(
          File.read(source_path),
          vocabulary: vocabulary,
          source_path: source_path,
          resolve_base: lambda do |base_id|
            base_source = File.join(themes_dir, "themes", "#{base_id}.slt")
            raise "base theme #{base_id.inspect} not found for #{id}" unless File.file?(base_source)

            base = ModelDSL.compile_theme(
              File.read(base_source), vocabulary: vocabulary, source_path: base_source,
              resolve_base: compile
            )
            base
          end
        )
        cache[id] = artifact
        artifact
      end
      Dir.glob(File.join(themes_dir, "themes", "*.slt")).sort.each do |source_path|
        id = File.basename(source_path, ".slt")
        artifact = compile.call(id)
        output = File.join(out_dir, "themes", "#{id}.smlt.json")
        write_package(output, artifact)
        results[id] = artifact["checksum"]
      end
      File.write(
        File.join(out_dir, "index.json"),
        CanonicalJSON.pretty({ "kind" => "semalume.theme-build-index", "schema_version" => "1.0.0", "artifacts" => results })
      )
      results
    end

    def build_formatting(formatting_dir:, out_dir:)
      FileUtils.mkdir_p(out_dir)
      results = {}
      Dir.glob(File.join(formatting_dir, "*.smlf")).sort.each do |source_path|
        id = File.basename(source_path, ".smlf")
        artifact = ModelDSL.compile_formatting(File.read(source_path), source_path: source_path)
        output = File.join(out_dir, "#{id}.smlf.json")
        write_package(output, artifact)
        results[id] = CanonicalJSON.checksum(artifact, excluded: [])
      end
      results
    end
  end
end
