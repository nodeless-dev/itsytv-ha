#!/usr/bin/env bash
# Build the packaged engine with the official Static Linux SDK. No Docker required.
set -euo pipefail

architecture=${1:?Usage: build-linux-engine.sh aarch64|x86_64 output-directory}
destination=${2:?Output directory required}
case "$architecture" in
  aarch64|x86_64) ;;
  *) printf 'Unsupported architecture: %s\n' "$architecture" >&2; exit 2 ;;
esac
swift_bin=${ITSYTV_SWIFT:-swift}
sdk_args=()
if [[ -n ${ITSYTV_SWIFT_SDKS:-} ]]; then
  sdk_args+=(--swift-sdks-path "$ITSYTV_SWIFT_SDKS")
fi
scratch=${ITSYTV_SWIFT_SCRATCH:-.build/static-$architecture}
package_root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$destination"
destination="$(cd "$destination" && pwd)"
cd "$package_root"

"$swift_bin" package resolve --scratch-path "$scratch"
if [[ $architecture == aarch64 ]]; then
  # BigNum 2.0.3 missed two BoringSSL names when prefixing its vendored copy.
  # The Static Linux SDK also links libcrypto. Namespace the BigNum symbols
  # in its own header, including the Linux ARM64 assembly references.
  header="$scratch/checkouts/big-num/Sources/CBigNumBoringSSL/include/CBigNumBoringSSL_boringssl_prefix_symbols.h"
  if ! grep -q '^#define OPENSSL_armcap_P ' "$header"; then
    chmod u+w "$header"
    cat >> "$header" <<'PREFIXES'

#define OPENSSL_armcap_P BORINGSSL_ADD_PREFIX(BORINGSSL_PREFIX, OPENSSL_armcap_P)
#define OPENSSL_get_armcap_pointer_for_test BORINGSSL_ADD_PREFIX(BORINGSSL_PREFIX, OPENSSL_get_armcap_pointer_for_test)
PREFIXES
  fi
fi
build_args=(--scratch-path "$scratch" "${sdk_args[@]}" --swift-sdk "$architecture-swift-linux-musl" -c release -Xlinker -s)
"$swift_bin" build "${build_args[@]}" --jobs "${ITSYTV_SWIFT_JOBS:-5}" --product itsytv-engine
product_dir=$("$swift_bin" build "${build_args[@]}" --show-bin-path)
binary="$product_dir/itsytv-engine"
if ! file -b "$binary" | grep -q 'statically linked'; then
  printf 'Expected a statically linked Linux executable\n' >&2
  exit 1
fi
install -m 755 "$binary" "$destination/itsytv-engine-$architecture"
