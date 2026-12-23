#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "usage: install-data-artifact.sh ARTIFACT_DIR TARGET_DIR" >&2
  exit 64
fi

artifact="$1"
target="$2"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

for required in SHA256SUMS manifest.json; do
  if [ ! -f "$artifact/$required" ]; then
    echo "error: $artifact is not a canonical semalume-data artifact (missing $required)" >&2
    exit 1
  fi
done
if [ ! -d "$artifact/artifacts" ]; then
  echo "error: $artifact is not a canonical semalume-data artifact (missing artifacts/)" >&2
  exit 1
fi

ruby -I"$repo_root/lib" -rsemalume/canonical_json -rjson -e '
  manifest = JSON.parse(File.read(ARGV[0]))
  abort "manifest kind mismatch: #{manifest["kind"].inspect}" unless manifest["kind"] == "semalume.data-build"
  computed = Semalume::CanonicalJSON.checksum(manifest)
  abort "manifest checksum mismatch: #{manifest["checksum"].inspect} != #{computed.inspect}" unless manifest["checksum"] == computed
' "$artifact/manifest.json"

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$artifact" && sha256sum -c --quiet SHA256SUMS)
else
  (cd "$artifact" && shasum -a 256 -c SHA256SUMS >/dev/null)
fi

mkdir -p "$target"
cp -R "$artifact/artifacts/." "$target/"
echo "installed canonical data artifact $(ruby -rjson -e 'print JSON.parse(File.read(ARGV[0]))["checksum"]' "$artifact/manifest.json") into $target"
