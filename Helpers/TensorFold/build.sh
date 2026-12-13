#!/bin/bash
# Build a companion-only TensorFold dylib from the PicoMLX fork, without changing a checkout.
set -euo pipefail
[[ $# == 1 && ! -e "$1" ]] || { echo "Usage: $0 <new output directory>" >&2; exit 1; }
[[ $(zig version) == 0.17.0 ]] || { echo "TensorFold requires Zig 0.17.0." >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
revision=8aef29b16b5f63054142d0e5ec322d61eb722f4b
archive_sha256=a691e0290faa33695fcb5673c4c1146300bd9ebad30cb0f855d8f248012066b7
mkdir -p "$1"
cd "$1"
output=$PWD
gh api "repos/PicoMLX/TensorFold/tarball/$revision" > fork.tar.gz
printf '%s  fork.tar.gz\n' "$archive_sha256" | shasum -a 256 -c -
mkdir source tmp
tar -xf fork.tar.gz -C source --strip-components=1
cd source
patch -p1 -F 0 < "$here/router.patch"
# Only the archive and our local patch went into this build.
printf '{"revision":"%s","dirty":true}\n' "$revision" > zig/src/capi/pico-origin.json
export ZIG_GLOBAL_CACHE_DIR="$output/cache" TMPDIR="$output/tmp"
# Pin both targets so newer builders don't require their own macOS to load the library.
export MACOSX_DEPLOYMENT_TARGET=26.0
zig build pico-lib -Dpico-macos-sdk="$(xcrun --sdk macosx --show-sdk-path)" \
    -Dtarget=aarch64-macos.26.0.0 -Dcpu=apple_m1 -Dmetal-std=metal4.0 -j8
mkdir "$output/TensorFold-Licenses"
cp -R LICENSE NOTICE THIRD_PARTY_NOTICES.md LICENSES "$output/TensorFold-Licenses/"
cp zig-out/native/lib/libPicoTensorFold.dylib "$output/"
printf 'TENSORFOLD_LIBRARY=%s/libPicoTensorFold.dylib\n' "$output"
