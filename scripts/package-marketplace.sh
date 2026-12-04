#!/usr/bin/env bash
# The Marketplace extracts this release asset into custom_components/apple_tv.
set -euo pipefail

binaries=${1:?Usage: package-marketplace.sh binary-directory output-directory}
destination=${2:?Output directory required}
package_root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$destination"
destination="$(cd "$destination" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
staging="$work/content"
mkdir -p "$staging/bin"
for architecture in aarch64 x86_64; do
  binary="$binaries/itsytv-engine-$architecture"
  if ! file -b "$binary" | grep -q 'statically linked'; then
    printf 'Missing statically linked engine for %s\n' "$architecture" >&2
    exit 1
  fi
  # The Marketplace caps the expanded ZIP at 100 MiB. Keep compressed
  # engine payloads inside the asset and unpack only the local architecture.
  gzip -n -9 -c "$binary" > "$staging/bin/itsytv-engine-$architecture.gz"
done
cp "$package_root"/custom_components/apple_tv/*.py "$staging/"
cp "$package_root"/custom_components/apple_tv/manifest.json "$package_root"/custom_components/apple_tv/services.yaml "$staging/"
cp -R "$package_root/custom_components/apple_tv/translations" "$staging/"
cp "$package_root/LICENSE" "$staging/"
cp -R "$package_root/LICENSES" "$staging/"
(cd "$staging" && zip -q -r "$work/apple_tv.zip" .)
unzip -tq "$work/apple_tv.zip"
mv "$work/apple_tv.zip" "$destination/apple_tv.zip"
