#!/usr/bin/env python3
"""Keep the newest GitHub Actions cache per generation and delete superseded ones.

A generation is identified by the cache key prefix and platform. The
rb-sys-dock cache key is

    rb-sys-dock-<cache-version>-<platform>-<lock-hash>

where <cache-version> carries a content-addressed token derived from the
native build inputs (for example ``rcd-1-13-0-v3-c<16 hex>``). Two keys for
the same platform that differ only in cache-version/content token are
successive generations of the same cache; the older ones are superseded and
deleted so the 10 GiB repository cache quota is not exhausted.

Unrelated caches (for example the small ``semalume-build-*`` data-build
cache) never match the key prefix and are never touched.
"""

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

QUOTA_BYTES = 10 * 1024**3
WARN_FRACTION = 0.9
TAIL_HASH = re.compile(r"^(?P<base>.+)-[0-9a-f]{64}$")
CONTENT_TOKEN = re.compile(r"-c[0-9a-f]{16}(?=-)")


def format_bytes(num_bytes):
    value = float(num_bytes)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if abs(value) < 1024 or unit == "TiB":
            if unit == "B":
                return f"{int(value)} B"
            return f"{value:.2f} {unit}"
        value /= 1024
    return f"{value:.2f} TiB"


def load_platforms(path):
    if not path:
        return []
    platforms_path = Path(path)
    if not platforms_path.exists():
        return []
    platforms = [
        line.strip()
        for line in platforms_path.read_text().splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    # Longest first so arm-linux-musl matches before arm-linux.
    return sorted(platforms, key=len, reverse=True)


def generation_for(key, prefix, platforms):
    """Return the generation identifier for a cache key, or None if unrelated."""
    if not key.startswith(prefix):
        return None
    match = TAIL_HASH.match(key)
    if not match:
        return None
    base = match.group("base")
    for platform in platforms:
        if base.endswith("-" + platform):
            return f"platform:{platform}"
    # Fallback when no platforms file is available: group by the key base
    # without the content-addressed token.
    return "base:" + CONTENT_TOKEN.sub("", base)


def plan_prunes(caches, prefix, platforms):
    """Return (kept, stale) cache entries grouped by generation."""
    groups = {}
    for cache in caches:
        generation = generation_for(cache.get("key", ""), prefix, platforms)
        if generation is None:
            continue
        groups.setdefault(generation, []).append(cache)
    kept = []
    stale = []
    for generation in sorted(groups):
        entries = sorted(
            groups[generation],
            key=lambda cache: (cache.get("createdAt", ""), int(cache.get("id", 0))),
            reverse=True,
        )
        kept.append(entries[0])
        stale.extend(entries[1:])
    return kept, stale


def usage_summary(caches, quota_bytes=QUOTA_BYTES):
    total = sum(int(cache.get("sizeInBytes", 0)) for cache in caches)
    percent = (total / quota_bytes * 100.0) if quota_bytes else 0.0
    data_build = [
        cache for cache in caches
        if cache.get("key", "").startswith("semalume-build-")
    ]
    return {
        "total_bytes": total,
        "quota_bytes": quota_bytes,
        "percent": percent,
        "over_quota": total > quota_bytes,
        "over_warn_threshold": total >= int(quota_bytes * WARN_FRACTION),
        "data_build_entries": data_build,
        "data_build_bytes": sum(
            int(cache.get("sizeInBytes", 0)) for cache in data_build
        ),
    }


def fetch_caches(repo, caches_json=None, limit=200):
    if caches_json:
        return json.loads(Path(caches_json).read_text())
    output = subprocess.check_output(
        [
            "gh", "cache", "list",
            "--repo", repo,
            "--limit", str(limit),
            "--json", "id,key,sizeInBytes,createdAt",
        ],
        text=True,
    )
    return json.loads(output)


def report_usage(usage, stream=sys.stdout):
    line = (
        f"repository cache usage: {format_bytes(usage['total_bytes'])} / "
        f"{format_bytes(usage['quota_bytes'])} ({usage['percent']:.1f}%)"
    )
    print(line, file=stream)
    if usage["over_quota"]:
        print(
            f"::warning::repository Actions cache usage exceeds quota "
            f"({format_bytes(usage['total_bytes'])} > {format_bytes(usage['quota_bytes'])})",
            file=stream,
        )
    elif usage["over_warn_threshold"]:
        print(
            "::warning::repository Actions cache usage is above 90% of quota",
            file=stream,
        )
    entries = usage["data_build_entries"]
    if entries:
        print(
            f"data-build cache (semalume-build-*): {len(entries)} entry/entries "
            f"({format_bytes(usage['data_build_bytes'])})",
            file=stream,
        )
    else:
        print(
            "data-build cache (semalume-build-*): missing (cold)",
            file=stream,
        )


def append_step_summary(markdown):
    path = os.environ.get("GITHUB_STEP_SUMMARY", "")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(markdown)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default="", help="GitHub repository (owner/name)")
    parser.add_argument("--prefix", required=True, help="Cache key prefix to prune")
    parser.add_argument(
        "--platforms-file",
        default="",
        help="Newline-separated platform names used to group generations",
    )
    parser.add_argument(
        "--caches-json",
        default="",
        help="Read the cache list from this JSON file instead of gh",
    )
    parser.add_argument(
        "--quota-bytes",
        type=int,
        default=QUOTA_BYTES,
        help="Repository Actions cache quota in bytes",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print deletions and usage without deleting caches",
    )
    args = parser.parse_args(argv)

    repo = args.repo
    if not repo:
        repo = os.environ.get("GITHUB_REPOSITORY", "")
    if not repo:
        parser.error("--repo or GITHUB_REPOSITORY is required")

    platforms = load_platforms(args.platforms_file)
    caches = fetch_caches(repo, args.caches_json or None)
    kept, stale = plan_prunes(caches, args.prefix, platforms)

    freed = 0
    for cache in stale:
        freed += int(cache.get("sizeInBytes", 0))
        action = "Would delete" if args.dry_run else "Deleting"
        print(
            f"{action} stale cache {cache['key']} "
            f"({cache['id']}, {format_bytes(cache.get('sizeInBytes', 0))})"
        )
        if not args.dry_run:
            subprocess.run(
                ["gh", "cache", "delete", str(cache["id"]), "--repo", repo],
                check=True,
            )

    verb = "would prune" if args.dry_run else "pruned"
    print(
        f"{verb} {len(stale)} stale cache(s) for prefix {args.prefix} "
        f"(freed {format_bytes(freed)}); kept {len(kept)} newest generation(s)"
    )

    stale_ids = {id(cache) for cache in stale}
    remaining = [cache for cache in caches if id(cache) not in stale_ids]
    usage = usage_summary(remaining, args.quota_bytes)
    report_usage(usage)

    lines = [
        "### Cache prune",
        "",
        f"- prefix: `{args.prefix}`",
        f"- deleted: {len(stale)} stale generation(s), freed {format_bytes(freed)}",
        f"- kept: {len(kept)} newest generation(s)",
        f"- repository cache usage: {format_bytes(usage['total_bytes'])} / "
        f"{format_bytes(usage['quota_bytes'])} ({usage['percent']:.1f}%)",
    ]
    if usage["data_build_entries"]:
        lines.append(
            f"- data-build cache: {len(usage['data_build_entries'])} entry/entries "
            f"({format_bytes(usage['data_build_bytes'])})"
        )
    else:
        lines.append("- data-build cache: missing (cold)")
    if stale:
        lines.append("")
        lines.append("Superseded generations:")
        for cache in stale:
            lines.append(
                f"- `{cache['key']}` ({format_bytes(cache.get('sizeInBytes', 0))})"
            )
    append_step_summary("\n".join(lines) + "\n\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
