#!/usr/bin/env bash
# Print the content-addressed token for the rb-sys-dock native build cache.
#
# The token hashes only the inputs that determine the native build output:
# the Cargo workspace manifests and lock, the native extension sources and
# build scripts, the vendored rb-sys dock image recipe and image build action,
# the rake-compiler-dock base version, the pinned Rust toolchain, and the
# cross-ruby set. Unrelated commits (docs, workflows, Ruby code) keep the
# same token and reuse the cache; changing any native input rotates it.
# Prints 16 lowercase hex characters.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

for var in RB_SYS_DOCK_BASE RB_SYS_DOCK_RUST_TOOLCHAIN RUBY_CC_VERSION; do
  if [ -z "${!var:-}" ]; then
    echo "native-cache-key: missing required environment variable: $var" >&2
    exit 1
  fi
done

if command -v sha256sum >/dev/null 2>&1; then
  sha256_cmd=(sha256sum)
else
  sha256_cmd=(shasum -a 256)
fi

inputs=(
  Cargo.toml
  Cargo.lock
  .cargo
  ext
  .github/actions/rb-sys-dock-image
)
for path in "${inputs[@]}"; do
  if [ ! -e "$path" ]; then
    echo "native-cache-key: missing native build input: $path" >&2
    exit 1
  fi
done

{
  while IFS= read -r -d '' path; do
    printf 'file=%s\n' "$path"
    "${sha256_cmd[@]}" "$path"
  done < <(find "${inputs[@]}" -type f ! -path '*/target/*' -print0 | LC_ALL=C sort -z)
  printf 'RB_SYS_DOCK_BASE=%s\n' "$RB_SYS_DOCK_BASE"
  printf 'RB_SYS_DOCK_RUST_TOOLCHAIN=%s\n' "$RB_SYS_DOCK_RUST_TOOLCHAIN"
  printf 'RUBY_CC_VERSION=%s\n' "$RUBY_CC_VERSION"
} | "${sha256_cmd[@]}" | cut -c1-16
