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

    def build_languages(languages_dir:, out_dir:, vocabulary_path:, jobs: nil, cache_dir: nil)
      FileUtils.mkdir_p(out_dir)
      cache_root = resolve_cache_dir(cache_dir)
      ids = Dir.children(languages_dir).sort.select do |id|
        dir = File.join(languages_dir, id)
        File.file?(File.join(dir, "manifest.json")) && File.file?(File.join(dir, "#{id}.parg")) &&
          File.file?(File.join(dir, "#{id}.smls"))
      end
      worker_count = resolve_jobs(jobs)
      results =
        if worker_count > 1 && ids.length > 1
          build_languages_parallel(ids, languages_dir: languages_dir, out_dir: out_dir,
                                        vocabulary_path: vocabulary_path, jobs: worker_count,
                                        cache_dir: cache_root)
        else
          ids.to_h do |id|
            [id, build_language(languages_dir: languages_dir, out_dir: out_dir, id: id,
                                vocabulary_path: vocabulary_path, cache_dir: cache_root)]
          end
        end
      ordered = ids.each_with_object({}) { |id, out| out[id] = results.fetch(id) }
      File.write(
        File.join(out_dir, "index.json"),
        CanonicalJSON.pretty({ "kind" => "semalume.language-build-index", "schema_version" => "1.0.0", "languages" => ordered })
      )
      ordered
    end

    def resolve_cache_dir(cache_dir)
      value = cache_dir.nil? ? ENV["SEMALUME_BUILD_CACHE"] : cache_dir
      return nil if value.nil? || value.to_s.empty?

      File.expand_path(value.to_s)
    end

    def resolve_jobs(jobs)
      value = jobs.nil? ? ENV["SEMALUME_BUILD_JOBS"] : jobs
      return 1 if value.nil? || value.to_s.empty?

      count = Integer(value)
      raise ArgumentError, "jobs must be a positive integer, got #{value.inspect}" if count < 1

      count
    end

    # Worker Ractors are only used on Ruby >= 4.0 (Ractor::Port, no parallel
    # Ractor heap-use-after-free); older Rubies fall back to sequential builds.
    def build_languages_parallel(ids, languages_dir:, out_dir:, vocabulary_path:, jobs:, cache_dir: nil)
      unless defined?(Ractor::Port) && Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("4.0")
        warn "semalume: parallel language build requires Ruby >= 4.0 with Ractor::Port; building sequentially"
        return ids.to_h do |id|
          [id, build_language(languages_dir: languages_dir, out_dir: out_dir, id: id,
                              vocabulary_path: vocabulary_path, cache_dir: cache_dir)]
        end
      end

      buckets = Array.new([jobs, ids.length].min) { [] }
      ids.each_with_index { |id, index| buckets[index % buckets.length] << id }
      material = Ractor.make_shareable([languages_dir, out_dir, vocabulary_path, cache_dir])
      ports = Array.new(buckets.length) { Ractor::Port.new }
      buckets.zip(ports).each do |bucket, port|
        Ractor.new(Ractor.make_shareable(bucket), material, port) do |bucket_ids, args, output|
          dir, target, vocab, cache = args
          collected = {}
          begin
            bucket_ids.each do |id|
              collected[id] = Semalume::Builder.build_language(languages_dir: dir, out_dir: target, id: id,
                                                               vocabulary_path: vocab, cache_dir: cache)
            end
            output.send([:ok, Ractor.make_shareable(collected)])
          rescue Exception => error # rubocop:disable Lint/RescueException
            output.send([:error, "#{error.class}: #{error.message}"])
          end
        end
      end
      merged = {}
      ports.each do |port|
        status, payload = port.receive
        raise "parallel language build failed: #{payload}" if status == :error

        merged.merge!(payload)
      end
      merged
    end

    def build_language(languages_dir:, out_dir:, id:, vocabulary_path:, cache_dir: nil)
      target = File.join(out_dir, id)
      cache_key = nil
      if cache_dir
        cache_key = language_cache_key(languages_dir: languages_dir, id: id, vocabulary_path: vocabulary_path)
        cached = cached_language(cache_dir: cache_dir, id: id, key: cache_key, target: target)
        return cached if cached
      end

      dir = File.join(languages_dir, id)
      manifest_path = File.join(dir, "manifest.json")
      parg_path = File.join(dir, "#{id}.parg")
      smls_path = File.join(dir, "#{id}.smls")

      manifest = JSON.parse(File.read(manifest_path))
      parg_source = PargSource.compile(parg_path)
      parg_source.verify_source!
      target = File.join(out_dir, id)
      FileUtils.mkdir_p(target)

      parg_path_out = File.join(target, "#{id}.parg.json")
      File.write(parg_path_out, sealed_parg_json(parg_source.envelope))
      if parg_source.metadata?
        File.write(File.join(target, "#{id}.parg.meta.json"), parg_source.metadata_json)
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
      result_hash = {
        "version" => manifest["version"] || "1.0.0",
        "grammar_checksum" => parg_source.checksum,
        "semantics_checksum" => result.artifact["checksum"],
      }
      store_language_cache(cache_dir: cache_dir, id: id, key: cache_key, target: target,
                           result: result_hash) if cache_dir && cache_key
      result_hash
    end

    # Content-addressed incremental build cache: the key covers the language
    # manifest, PARG/SMLS sources, transitive embedded/delegate grammar sources
    # referenced from them, the vocabulary, and the compiler implementation.
    def language_cache_key(languages_dir:, id:, vocabulary_path:)
      digest = Digest::SHA256.new
      digest.update(compiler_fingerprint)
      digest.update("\0vocabulary\0")
      digest.update(File.file?(vocabulary_path) ? File.binread(vocabulary_path) : "missing")
      queue = [
        [File.join(languages_dir, id, "manifest.json"), "#{id}/manifest.json"],
        [File.join(languages_dir, id, "#{id}.parg"), "#{id}/#{id}.parg"],
        [File.join(languages_dir, id, "#{id}.smls"), "#{id}/#{id}.smls"],
      ]
      visited = {}
      until queue.empty?
        path, logical = queue.shift
        next if visited[logical]

        visited[logical] = true
        digest.update("\0#{logical}\0")
        unless File.file?(path)
          digest.update("missing")
          next
        end
        bytes = File.binread(path)
        digest.update(bytes)
        next unless path.end_with?(".smls", ".parg")

        text = bytes.dup.force_encoding(Encoding::UTF_8)
        next unless text.valid_encoding?

        text.scan(/"\.\.\/([A-Za-z0-9_]+)\/([^"]+?\.(?:parg|smls))"/).each do |dep_id, dep_file|
          queue << [File.join(languages_dir, dep_id, dep_file), "#{dep_id}/#{dep_file}"]
        end
      end
      digest.hexdigest
    end

    def compiler_fingerprint
      digest = Digest::SHA256.new
      %w[builder.rb compiler.rb parg_source.rb canonical_json.rb vocabulary.rb].each do |name|
        path = File.expand_path(name, __dir__)
        digest.update(name)
        digest.update(File.file?(path) ? File.binread(path) : "missing")
      end
      digest.update(Semalume::VERSION.to_s) if defined?(Semalume::VERSION)
      if defined?(Parsanol::VERSION)
        begin
          digest.update(Parsanol::VERSION.to_s)
        rescue StandardError
          digest.update("parsanol")
        end
      end
      digest.hexdigest
    end

    def cached_language(cache_dir:, id:, key:, target:)
      cached_dir = File.join(cache_dir, id, key)
      result_path = File.join(cached_dir, "result.json")
      return nil unless File.file?(result_path)

      files = Dir.children(cached_dir).select { |name| name.end_with?(".json") && name != "result.json" }
      return nil if files.empty?

      FileUtils.mkdir_p(target)
      files.each { |name| FileUtils.cp(File.join(cached_dir, name), File.join(target, name)) }
      JSON.parse(File.read(result_path))
    rescue JSON::ParserError, Errno::ENOENT
      nil
    end

    def store_language_cache(cache_dir:, id:, key:, target:, result:)
      parent = File.join(cache_dir, id)
      FileUtils.mkdir_p(parent)
      cached_dir = File.join(parent, key)
      return if File.directory?(cached_dir)

      tmp = "#{cached_dir}.tmp-#{Process.pid}-#{Thread.current.object_id}"
      begin
        FileUtils.mkdir_p(tmp)
        Dir.glob(File.join(target, "*.json")).sort.each do |path|
          FileUtils.cp(path, File.join(tmp, File.basename(path)))
        end
        File.write(File.join(tmp, "result.json"), JSON.generate(result) + "\n")
        File.rename(tmp, cached_dir)
      rescue Errno::EEXIST, Errno::ENOTEMPTY
        FileUtils.remove_entry(tmp) if File.directory?(tmp)
      rescue StandardError
        FileUtils.remove_entry(tmp) if File.directory?(tmp)
        raise
      end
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
