# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "openssl"
require "uri"

module Semalume
  # The explicit Semalume data manager: the only component allowed to touch
  # the network. Downloads registry artifacts and local bundles into the
  # shared cache, resolves collections/lockfiles, and reports deterministic
  # results.
  class DataManager
    DEFAULT_REGISTRY_URL = "https://www.semalume.org/data/index.json"

    Report = Struct.new(:kind, :id, :version, :checksum, :status, keyword_init: true) do
      def to_s
        "#{status.to_s.tr("_", " ")} #{kind} #{id} #{version} (#{checksum})"
      end
    end

    attr_reader :cache, :registry_url, :offline

    def self.default_registry_url(env = ENV)
      value = env["SEMALUME_REGISTRY"]
      value && !value.strip.empty? ? value : DEFAULT_REGISTRY_URL
    end

    def initialize(cache: nil, cache_root: nil, registry_url: nil, offline: false)
      @cache = cache.is_a?(Cache) ? cache : Cache.new(cache_root || cache || nil)
      @registry_url = if registry_url && !registry_url.to_s.strip.empty?
                        registry_url.to_s
                      else
                        self.class.default_registry_url
                      end
      @offline = offline
    end

    # --- install ------------------------------------------------------------

    def install(spec, version: nil, bundle: nil, registry_url: nil, offline: @offline)
      kind, id = DataSupport.parse_artifact_spec(spec)
      raise DataError, "missing artifact id" if id.nil? || id.strip.empty?

      if bundle && !bundle.to_s.strip.empty?
        install_from_bundle(kind, id, version: version, bundle_path: bundle)
      else
        install_from_registry(kind, id, version: version, registry_url: registry_url, offline: offline)
      end
    end

    def install_from_bundle(kind, id, version: nil, bundle_path:)
      bundle = Bundle.load(bundle_path)
      vocabulary = bundle.vocabulary_info
      cache.install_vocabulary(version: vocabulary["version"], sha256: vocabulary["sha256"],
                               bytes: vocabulary["bytes"], origin: bundle.origin)
      payload = bundle.resolve_payload(kind, id, version: version)
      reports = install_bundle_payload(bundle, payload, visited: {})
      reports
    end

    def install_from_registry(kind, id, version: nil, registry_url: nil, offline: @offline)
      if offline
        report = offline_installed_artifact(kind, id, version)
        return [report]
      end

      registry = load_registry(registry_url || @registry_url)
      ensure_registry_vocabulary(registry)
      ref = registry.select_artifact(kind, id, version: version)
      install_registry_artifact(registry, ref, visited: {})
    end

    # --- collection fetch ---------------------------------------------------

    def fetch_collection(collection: nil, lockfile: nil, registry_url: nil, offline: @offline)
      collection = load_collection(collection)
      lock = load_lockfile(lockfile)
      if offline
        fetch_collection_offline(collection, lock)
      else
        fetch_collection_online(collection, lock, registry_url || @registry_url)
      end
    end

    # Resolves a collection against a bundle, the registry, or (offline) the
    # cache and returns a pinned Lockfile without installing anything.
    def lock_collection(collection:, bundle: nil, registry_url: nil, offline: @offline)
      collection_object = load_collection(collection)
      if bundle && !bundle.to_s.strip.empty?
        bundle_object = Bundle.load(bundle)
        resolution = collection_object.resolve(bundle_object.candidates, context: collection_object.path)
        return collection_object.to_lock(resolution,
                                         bundle_version: bundle_object.bundle_version,
                                         vocabulary_version: bundle_object.vocabulary_version)
      end
      if offline
        resolution = collection_object.resolve(cache.candidates, context: collection_object.path)
        return collection_object.to_lock(resolution, vocabulary_version: cache.vocabulary_version)
      end

      registry = load_registry(registry_url || @registry_url)
      resolution = collection_object.resolve(registry.candidates, context: collection_object.path)
      collection_object.to_lock(resolution, vocabulary_version: registry.vocabulary_version)
    end

    # --- update -------------------------------------------------------------

    def update(registry_url: nil, offline: @offline)
      if offline
        raise DataOfflineError,
              "offline mode: `semalume data update` needs network access to refresh from the registry; " \
              "run it without --offline"
      end

      registry = load_registry(registry_url || @registry_url)
      ensure_registry_vocabulary(registry)
      reports = []
      cache.entries.sort_by(&:sort_key).each do |entry|
        ref = registry.select_artifact(entry.kind, entry.id)
        if ref.version == entry.version && ref.checksum == entry.checksum
          begin
            cache.resolve(entry.kind, entry.id, version: entry.version)
            reports << Report.new(kind: entry.kind, id: entry.id, version: entry.version,
                                  checksum: entry.checksum, status: :up_to_date)
            next
          rescue DataError
            # fall through and reinstall the same pin
          end
        end
        reports.concat(install_registry_artifact(registry, ref, visited: {}))
      end
      reports
    end

    # --- url helpers (public for tests/tools) -------------------------------

    def registry_base(url)
      text = url.to_s
      if text.end_with?("/index.json")
        text[0...-"/index.json".length]
      elsif text.match?(/\A(?:https?|file):\/\//i)
        text.sub(%r{/[^/]*\z}, "")
      elsif text.end_with?(".json")
        File.dirname(File.expand_path(text))
      else
        File.expand_path(text).sub(%r{/\z}, "")
      end
    end

    def resolve_url(base, url)
      text = url.to_s
      return text if text.match?(/\A[a-z][a-z0-9+.-]*:/i)
      return File.expand_path(text) if text.start_with?("/")

      if base.to_s.match?(/\A[a-z][a-z0-9+.-]*:/i)
        "#{base.to_s.sub(%r{/\z}, "")}/#{text.sub(%r{\A/}, "")}"
      else
        File.expand_path(text, base.to_s)
      end
    end

    def fetch_bytes(url, offline: @offline, base: nil)
      resolved = base ? resolve_url(base, url) : url.to_s
      case resolved
      when %r{\Afile://}i
        path = file_url_to_path(resolved)
        unless File.file?(path)
          raise DataMissingError, "cannot read #{resolved}: file not found"
        end
        File.binread(path)
      when %r{\Ahttps?://}i
        if offline
          raise DataOfflineError,
                "offline mode: network access is disabled (needed #{resolved}); run without --offline"
        end
        http_get(resolved)
      when %r{\A[a-z][a-z0-9+.-]*://}i
        raise DataError, "unsupported URL scheme: #{resolved}"
      else
        path = resolved
        unless File.file?(path)
          raise DataMissingError, "cannot read #{resolved}: file not found"
        end
        File.binread(path)
      end
    end

    private

    def file_url_to_path(url)
      uri = URI.parse(url)
      path = URI::DEFAULT_PARSER.unescape(uri.path)
      path = "/#{path}" unless path.start_with?("/")
      path
    end

    def http_get(url, redirects = 5)
      uri = URI.parse(url)
      unless %w[http https].include?(uri.scheme)
        raise DataError, "unsupported URL scheme for #{url}: #{uri.scheme.inspect}"
      end
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 15
      http.read_timeout = 30
      response = http.get(uri.request_uri)
      case response
      when Net::HTTPSuccess
        body = response.body.to_s
        raise DataError, "download too large (#{body.bytesize} bytes): #{url}" if body.bytesize > 64 * 1024 * 1024

        body
      when Net::HTTPRedirection
        raise DataError, "too many redirects downloading #{url}" if redirects <= 0

        location = response["location"]
        target = URI.join(url, location)
        if uri.scheme == "https" && target.scheme != "https"
          raise DataError, "refusing HTTPS downgrade redirect: #{url} -> #{target}"
        end
        http_get(target.to_s, redirects - 1)
      else
        raise DataError, "cannot download #{url}: HTTP #{response.code} #{response.message}"
      end
    rescue URI::InvalidURIError, SocketError, SystemCallError, Timeout::Error, IOError, OpenSSL::SSL::SSLError => e
      raise DataError, "cannot download #{url}: #{e.class}: #{e.message}"
    end

    def load_registry(url)
      base = registry_base(url)
      text = fetch_bytes(url, offline: false, base: nil)
      registry = Registry.from_json(text, base_url: base, source: url)
      registry.check_runtime_compat!(runtime_version: Semalume::VERSION)
      registry
    end

    def load_collection(collection)
      return collection if collection.is_a?(Collection)
      raise DataError, "collection path is required (--collection FILE)" if collection.nil? || collection.to_s.strip.empty?

      Collection.load(collection)
    end

    def load_lockfile(lockfile)
      return nil if lockfile.nil? || lockfile.to_s.strip.empty?
      return lockfile if lockfile.is_a?(Lockfile)

      Lockfile.load(lockfile)
    end

    def ensure_registry_vocabulary(registry)
      vocab = registry.vocabulary
      version = registry.vocabulary_version
      expected_sha = vocab["sha256"]
      if cache.vocabulary_version == version &&
         cache.vocabulary.is_a?(Hash) && cache.vocabulary["sha256"] == expected_sha
        begin
          cache.vocabulary_path(verify: true)
          return :unchanged
        rescue DataError
          # fall through to reinstall the vocabulary
        end
      end

      url = resolve_url(registry.base_url, vocab["url"])
      bytes = fetch_bytes_with_mirrors(registry, url, expected_sha: expected_sha)
      cache.install_vocabulary(version: version, sha256: expected_sha, bytes: bytes,
                               origin: registry.origin)
    end

    def fetch_bytes_with_mirrors(registry, primary_url, expected_sha: nil)
      attempts = [primary_url]
      registry.mirrors.each do |mirror|
        base = registry.base_url
        if primary_url.start_with?(base)
          attempts << "#{mirror.sub(%r{/\z}, "")}#{primary_url[base.length..]}"
        elsif expected_sha && primary_url.include?("/objects/sha256/")
          suffix = primary_url.split("/objects/sha256/", 2).last
          attempts << "#{mirror.sub(%r{/\z}, "")}/objects/sha256/#{suffix}"
        end
      end
      attempts.uniq!
      last_error = nil
      attempts.each do |url|
        begin
          bytes = fetch_bytes(url, offline: false)
          if expected_sha
            actual = ArtifactVerify.sha256_bytes(bytes)
            unless actual == expected_sha
              raise DataChecksumError,
                    "#{url}: checksum mismatch: expected #{expected_sha}, actual #{actual}"
            end
          end
          return bytes
        rescue DataError => e
          last_error = e
        end
      end
      raise last_error || DataError.new("cannot download #{primary_url}")
    end

    def registry_payload(registry, ref)
      roles = declared_roles(ref)
      files = {}
      roles.each do |role|
        basename = canonical_basename(ref.kind, ref.id, role)
        url = registry_role_url(registry, ref, role, basename)
        expected_sha = ref.file_sha256[role]
        if role == "compiled" && !expected_sha
          raise DataError,
                "registry artifact #{ref.kind} `#{ref.id}` #{ref.version} compiled plan is missing `file_sha256.compiled`"
        end
        bytes = fetch_bytes_with_mirrors(registry, url, expected_sha: expected_sha)
        files[role] = { "name" => basename, "bytes" => bytes }
      end

      payload = {
        "kind" => ref.kind,
        "id" => ref.id,
        "version" => ref.version,
        "schema_version" => ref.schema_version || Cache::SCHEMA_VERSION,
        "checksum" => ref.checksum,
        "files" => files,
        "origin" => registry.origin,
      }
      payload["grammar_checksum"] = ref.grammar_checksum if ref.grammar_checksum
      payload["source_hash"] = ref.source_hash if ref.source_hash
      payload["embedded"] = ref.embedded.sort.uniq unless ref.kind != "language"
      payload
    end

    def registry_role_url(registry, ref, role, basename)
      declared = ref.urls[role]
      url = if declared && !declared.to_s.empty?
              resolve_url(registry.base_url, declared)
            else
              sha = ref.file_sha256[role]
              unless sha && sha.to_s.match?(/\Asha256:[0-9a-f]{64}\z/)
                raise DataError,
                      "registry artifact #{ref.kind} `#{ref.id}` #{ref.version} has neither " \
                      "`urls.#{role}` nor `file_sha256.#{role}`"
              end
              hex = sha.sub(/\Asha256:/, "")
              "#{registry.base_url.to_s.sub(%r{/\z}, "")}/objects/sha256/#{hex}/#{basename}"
            end
      url
    end

    def canonical_roles(kind)
      case kind
      when "language" then %w[package grammar semantics]
      when "theme" then %w[theme]
      when "formatting" then %w[formatting]
      else raise DataError, "unsupported artifact kind #{kind.inspect}"
      end
    end

    def optional_roles(kind)
      case kind
      when "language" then %w[compiled]
      else []
      end
    end

    def role_declared?(ref, role)
      ref.files.key?(role) || ref.file_sha256.key?(role) || ref.urls.key?(role)
    end

    def declared_roles(ref)
      required = canonical_roles(ref.kind)
      optional = optional_roles(ref.kind).select { |role| role_declared?(ref, role) }
      required + optional
    end

    def canonical_basename(kind, id, role)
      case kind
      when "language"
        {
          "package" => "#{id}.package.json",
          "grammar" => "#{id}.parg.json",
          "semantics" => "#{id}.smls.json",
          "compiled" => "#{id}.compiled.json",
        }.fetch(role)
      when "theme" then "#{id}.smlt.json"
      when "formatting" then "#{id}.smlf.json"
      end
    end

    def existing_valid_artifact(ref)
      entry = cache.entries.find do |candidate|
        candidate.kind == ref.kind && candidate.id == ref.id &&
          candidate.version == ref.version && candidate.checksum == ref.checksum
      end
      return nil unless entry

      artifact = cache.resolve(ref.kind, ref.id, version: ref.version)
      if ref.kind == "language"
        wants_compiled = role_declared?(ref, "compiled")
        return nil if artifact.compiled_path.nil? == wants_compiled
      end
      artifact
    rescue DataError
      nil
    end

    def install_registry_artifact(registry, ref, visited:)
      key = [ref.kind, ref.id]
      return [] if visited[key]

      visited[key] = true
      artifact = existing_valid_artifact(ref)
      if artifact
        reports = [Report.new(kind: ref.kind, id: ref.id, version: ref.version,
                              checksum: ref.checksum, status: :already_installed)]
        embedded = artifact.embedded
      else
        payload = registry_payload(registry, ref)
        cache.install_payload(payload)
        artifact = cache.resolve(ref.kind, ref.id, version: ref.version)
        reports = [Report.new(kind: ref.kind, id: ref.id, version: ref.version,
                              checksum: ref.checksum, status: :installed)]
        embedded = payload["embedded"].to_a.empty? ? artifact.embedded : payload["embedded"]
      end

      if ref.kind == "language"
        embedded.sort.uniq.each do |embedded_id|
          next if visited[["language", embedded_id]]

          dep_ref = registry.select_artifact("language", embedded_id)
          reports.concat(install_registry_artifact(registry, dep_ref, visited: visited))
        end
      end
      reports
    end

    def install_bundle_payload(bundle, payload, visited:)
      key = [payload["kind"], payload["id"]]
      return [] if visited[key]

      visited[key] = true
      existing = cache.entries.find do |entry|
        entry.kind == payload["kind"] && entry.id == payload["id"] &&
          entry.version == payload["version"] && entry.checksum == payload["checksum"]
      end
      if existing
        wants_compiled = payload["kind"] == "language" && payload.fetch("files", {}).key?("compiled")
        role_matches = payload["kind"] != "language" || existing.files.key?("compiled") == wants_compiled
        begin
          if role_matches
            cache.resolve(existing.kind, existing.id, version: existing.version)
            reports = [Report.new(kind: payload["kind"], id: payload["id"], version: payload["version"],
                                  checksum: payload["checksum"], status: :already_installed)]
            embedded = payload["embedded"]
            reports.concat(install_bundle_embedded(bundle, embedded, visited)) if payload["kind"] == "language"
            return reports
          end
        rescue DataError
          # reinstall below
        end
      end

      cache.install_payload(payload)
      reports = [Report.new(kind: payload["kind"], id: payload["id"], version: payload["version"],
                            checksum: payload["checksum"], status: :installed)]
      if payload["kind"] == "language"
        reports.concat(install_bundle_embedded(bundle, payload["embedded"], visited))
      end
      reports
    end

    def install_bundle_embedded(bundle, embedded_ids, visited)
      reports = []
      Array(embedded_ids).sort.uniq.each do |embedded_id|
        next if visited[["language", embedded_id]]

        dep = bundle.resolve_payload("language", embedded_id)
        reports.concat(install_bundle_payload(bundle, dep, visited: visited))
      end
      reports
    end

    def offline_installed_artifact(kind, id, version)
      begin
        artifact = cache.resolve(kind, id, version: version)
      rescue DataMissingError => e
        raise DataOfflineError, "offline mode: #{e.message}"
      end
      Report.new(kind: artifact.kind, id: artifact.id, version: artifact.version,
                 checksum: artifact.checksum, status: :already_installed)
    end

    def fetch_collection_offline(collection, lock)
      resolved = begin
        cache.resolve_collection(collection, lockfile: lock, context: collection.path)
      rescue DataMissingError => e
        raise DataOfflineError, "offline mode: #{e.message}"
      end
      resolved.resolution.entries.map do |ref|
        artifact = resolved.artifacts[[ref.kind, ref.id]]
        Report.new(kind: ref.kind, id: ref.id, version: ref.version,
                   checksum: ref.checksum, status: :verified)
        Report.new(kind: artifact.kind, id: artifact.id, version: artifact.version,
                   checksum: artifact.checksum, status: :verified)
      end
    end

    def fetch_collection_online(collection, lock, registry_url)
      registry = load_registry(registry_url)
      ensure_registry_vocabulary(registry)
      resolution = collection.resolve(registry.candidates, context: collection.path)
      collection.verify_lock(lock, resolution) if lock

      reports = []
      resolution.entries.each do |ref|
        registry_ref = registry.select_artifact(ref.kind, ref.id, version: ref.version)
        if registry_ref.checksum != ref.checksum
          raise DataChecksumError,
                "#{ref.kind} `#{ref.id}` #{ref.version} registry checksum #{registry_ref.checksum} " \
                "differs from resolved pin #{ref.checksum}"
        end
        artifact = existing_valid_artifact(registry_ref)
        if artifact
          reports << Report.new(kind: ref.kind, id: ref.id, version: ref.version,
                                checksum: ref.checksum, status: :verified)
        else
          payload = registry_payload(registry, registry_ref)
          cache.install_payload(payload)
          cache.resolve(ref.kind, ref.id, version: ref.version)
          reports << Report.new(kind: ref.kind, id: ref.id, version: ref.version,
                                checksum: ref.checksum, status: :installed)
        end
      end
      reports
    end
  end
end
