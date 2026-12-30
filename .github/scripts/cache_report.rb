#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "open3"
require "optparse"

module Semalume
  # Reports GitHub Actions cache state for the native gem build: the
  # content-addressed key prefix, restore hit/miss, saved cache size, and
  # repository cache usage against the 10 GiB Actions cache quota.
  module CacheReport
    QUOTA_BYTES = 10 * 1024**3
    WARN_FRACTION = 0.9

    module_function

    def fetch_caches(repo:, json_file: nil, limit: 200)
      if json_file && !json_file.empty?
        return JSON.parse(File.read(json_file))
      end

      out, err, status = Open3.capture3(
        "gh", "cache", "list",
        "--repo", repo,
        "--limit", limit.to_s,
        "--json", "id,key,sizeInBytes,createdAt",
      )
      raise "gh cache list failed: #{err.strip}" unless status.success?

      JSON.parse(out)
    rescue JSON::ParserError => e
      raise "invalid cache list JSON: #{e.message}"
    end

    def matching(caches, prefix)
      caches.select { |cache| cache["key"].to_s.start_with?(prefix) }
    end

    def bytes(entries)
      entries.sum { |cache| cache["sizeInBytes"].to_i }
    end

    def newest(entries)
      entries.max_by { |cache| [cache["createdAt"].to_s, cache["id"].to_i] }
    end

    def usage(caches, quota_bytes: QUOTA_BYTES)
      total = bytes(caches)
      percent = quota_bytes.positive? ? total.to_f / quota_bytes * 100.0 : 0.0
      data_build = caches.select do |cache|
        cache["key"].to_s.start_with?("semalume-build-")
      end
      {
        total_bytes: total,
        quota_bytes: quota_bytes,
        percent: percent,
        over_quota: total > quota_bytes,
        over_warn_threshold: total >= (quota_bytes * WARN_FRACTION).to_i,
        data_build_entries: data_build,
        data_build_bytes: bytes(data_build),
      }
    end

    def format_bytes(num_bytes)
      value = num_bytes.to_f
      %w[B KiB MiB GiB TiB].each do |unit|
        if value.abs < 1024 || unit == "TiB"
          return "#{value.to_i} B" if unit == "B"

          return format("%.2f %s", value, unit)
        end
        value /= 1024.0
      end
    end

    def append_summary(markdown)
      path = ENV["GITHUB_STEP_SUMMARY"].to_s
      if path.empty?
        puts markdown
      else
        File.open(path, "a") { |file| file.write(markdown) }
      end
    end

    def set_output(name, value)
      path = ENV["GITHUB_OUTPUT"].to_s
      return if path.empty?

      File.open(path, "a") { |file| file.puts("#{name}=#{value}") }
    end

    def parse_options(argv, require_prefix:)
      options = {
        repo: ENV["GITHUB_REPOSITORY"].to_s,
        prefix: "",
        label: "native",
        content_hash: "",
        caches_json: "",
        before_ids: "",
        hit: "",
        build_result: "",
        quota_bytes: QUOTA_BYTES,
      }
      parser = OptionParser.new do |opts|
        opts.on("--repo REPO") { |value| options[:repo] = value }
        opts.on("--prefix PREFIX") { |value| options[:prefix] = value }
        opts.on("--label LABEL") { |value| options[:label] = value }
        opts.on("--content-hash HASH") { |value| options[:content_hash] = value }
        opts.on("--caches-json FILE") { |value| options[:caches_json] = value }
        opts.on("--before-ids IDS") { |value| options[:before_ids] = value }
        opts.on("--hit VALUE") { |value| options[:hit] = value }
        opts.on("--build-result VALUE") { |value| options[:build_result] = value }
        opts.on("--quota-bytes N") { |value| options[:quota_bytes] = value.to_i }
      end
      parser.parse!(argv)
      if require_prefix && options[:prefix].empty?
        warn parser.banner
        raise OptionParser::MissingArgument, "--prefix"
      end
      options
    end

    def cmd_probe(argv)
      options = parse_options(argv, require_prefix: true)
      caches = fetch_caches(repo: options[:repo], json_file: options[:caches_json])
      entries = matching(caches, options[:prefix])
      hit = !entries.empty?
      ids = entries.map { |cache| cache["id"] }.join(",")
      set_output("hit", hit)
      set_output("ids", ids)
      set_output("bytes", bytes(entries))
      puts "native-cache: platform=#{options[:label]} prefix=#{options[:prefix]} " \
           "content-hash=#{options[:content_hash]} restore=#{hit ? 'hit' : 'miss'} " \
           "entries=#{entries.size} size=#{format_bytes(bytes(entries))} " \
           "matched=#{entries.map { |cache| cache['key'] }.join(',')}"
      0
    end

    def cmd_post(argv)
      options = parse_options(argv, require_prefix: true)
      caches = fetch_caches(repo: options[:repo], json_file: options[:caches_json])
      entries = matching(caches, options[:prefix])
      before_ids = options[:before_ids].split(",").map(&:strip).reject(&:empty?)
      before_entries = entries.select { |cache| before_ids.include?(cache["id"].to_s) }
      new_entries = entries.reject { |cache| before_ids.include?(cache["id"].to_s) }
      restore = case options[:hit]
                when "true" then "hit"
                when "false" then "miss"
                else "unknown"
                end
      stats = usage(caches, quota_bytes: options[:quota_bytes])

      saved = if new_entries.empty?
                "no new cache entry"
              else
                new_entries.map do |cache|
                  "`#{cache['key']}` (#{format_bytes(cache['sizeInBytes'].to_i)})"
                end.join(", ")
              end
      data_build = if stats[:data_build_entries].empty?
                     "missing (cold)"
                   else
                     "#{stats[:data_build_entries].size} entry/entries " \
                       "(#{format_bytes(stats[:data_build_bytes])})"
                   end

      puts "native-cache: platform=#{options[:label]} prefix=#{options[:prefix]} " \
           "content-hash=#{options[:content_hash]} restore=#{restore} " \
           "before=#{before_entries.size} newly-saved=#{new_entries.size} " \
           "saved-bytes=#{bytes(new_entries)} build=#{options[:build_result]}"
      puts "repository cache usage: #{format_bytes(stats[:total_bytes])} / " \
           "#{format_bytes(stats[:quota_bytes])} (#{format('%.1f', stats[:percent])}%)"
      puts "data-build cache (semalume-build-*): #{data_build}"
      if stats[:over_quota]
        puts "::warning::repository Actions cache usage exceeds quota " \
             "(#{format_bytes(stats[:total_bytes])} > #{format_bytes(stats[:quota_bytes])})"
      elsif stats[:over_warn_threshold]
        puts "::warning::repository Actions cache usage is above 90% of quota"
      end

      usage_warning = if stats[:over_quota]
                        " (OVER QUOTA)"
                      elsif stats[:over_warn_threshold]
                        " (above 90% warning threshold)"
                      else
                        ""
                      end
      restore_detail = if before_entries.empty?
                         ""
                       else
                         " `#{newest(before_entries)['key']}`"
                       end
      markdown = +<<~MARKDOWN
        ### Native build cache (`#{options[:label]}`)

        - content hash: `#{options[:content_hash]}`
        - cache key prefix: `#{options[:prefix]}`
        - restore: #{restore}#{restore_detail} (#{before_entries.size} pre-existing entry/entries, #{format_bytes(bytes(before_entries))})
        - save: #{saved}
        - build outcome: #{options[:build_result].empty? ? 'unknown' : options[:build_result]}
        - repository cache usage: #{format_bytes(stats[:total_bytes])} / #{format_bytes(stats[:quota_bytes])} (#{format('%.1f', stats[:percent])}%)#{usage_warning}
        - data-build cache (`semalume-build-*`): #{data_build}
      MARKDOWN
      markdown << "\n"
      append_summary(markdown)
      0
    end
  end
end

if $PROGRAM_NAME == __FILE__
  command = ARGV.shift
  code = case command
         when "probe" then Semalume::CacheReport.cmd_probe(ARGV)
         when "post" then Semalume::CacheReport.cmd_post(ARGV)
         else
           warn "usage: cache_report.rb {probe|post} [options]"
           64
         end
  exit(code)
end
