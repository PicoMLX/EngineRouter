#!/bin/bash
# Build a companion-only TensorFold dylib from upstream with the PicoMLX C bridge.
set -euo pipefail
[[ $# == 1 && ! -e "$1" ]] || { echo "Usage: $0 <new output directory>" >&2; exit 1; }
[[ $(zig version) == 0.17.0 ]] || { echo "TensorFold requires Zig 0.17.0." >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
tag=v1.4.3
revision=d3229b7fd64c3769e53cc522c8f2124f96a31712
archive_sha256=322f2973f78ef4328af2d43de92b69762f82e49f16c872a1dd57fe8d1f99c0c8
bridge=8aef29b16b5f63054142d0e5ec322d61eb722f4b
bridge_sha256=a691e0290faa33695fcb5673c4c1146300bd9ebad30cb0f855d8f248012066b7
mkdir -p "$1"
cd "$1"
output=$PWD
export PATH="$here/../MetalTools:$PATH" PICO_METAL_CACHE="$output/metal-cache"
curl -q -fsSL --retry 2 "https://api.github.com/repos/ashhart/TensorFold/tarball/$revision" -o upstream.tar.gz
curl -q -fsSL --retry 2 "https://api.github.com/repos/PicoMLX/TensorFold/tarball/$bridge" -o fork.tar.gz
printf '%s  upstream.tar.gz\n' "$archive_sha256" | shasum -a 256 -c -
printf '%s  fork.tar.gz\n' "$bridge_sha256" | shasum -a 256 -c -
mkdir source tmp
tar -xf upstream.tar.gz -C source --strip-components=1
# Recent GitHub archives exclude zig/tests and fixtures, switching to a
# reduced build graph without the Metal companion target. Restore only
# these inputs from the identical pinned Git tree, never from a moving tag.
if [[ ! -d source/zig/tests ]]; then
    git init --quiet --bare upstream.git
    git --git-dir=upstream.git fetch --no-tags --depth 1 https://github.com/ashhart/TensorFold.git "$revision"
    [[ $(git --git-dir=upstream.git rev-parse FETCH_HEAD) == "$revision" ]] || exit 1
    git --git-dir=upstream.git --work-tree="$output/source" restore --source="$revision" --worktree -- \
        zig/tests ':(glob)zig/src/families/**/fixtures/**'
fi
# Keep all engine code from the release. Only the C entry points and build target come from PicoMLX.
prefix="PicoMLX-TensorFold-${bridge:0:7}"
tar -xf fork.tar.gz -C source --strip-components=1 \
    "$prefix/zig/src/capi/pico.zig" "$prefix/zig/build/pico_lib.zig"
cd source
grep -Fq ".version = \"${tag#v}\"," build.zig.zon || { echo "Unexpected TensorFold version." >&2; exit 1; }
patch -p1 -F 0 < "$here/router.patch"
printf '{"revision":"%s","tag":"%s","dirty":true}\n' "$revision" "$tag" > zig/src/capi/pico-origin.json
export ZIG_GLOBAL_CACHE_DIR="$output/cache" TMPDIR="$output/tmp"
# Pin both targets so newer builders don't require their own macOS to load the library.
export MACOSX_DEPLOYMENT_TARGET=26.0
zig build pico-lib -Dpico-macos-sdk="$(xcrun --sdk macosx --show-sdk-path)" \
    -Dtarget=aarch64-macos.26.0.0 -Dcpu=apple_m1 -Dmetal-std=metal4.0 -j8
mkdir "$output/TensorFold-Licenses"
cp -R LICENSE NOTICE THIRD_PARTY_NOTICES.md LICENSES "$output/TensorFold-Licenses/"
# Zig's Darwin debug map records absolute source and toolchain paths.
# Remove only debugging symbols, preserving the C bridge's exported ABI.
xcrun strip -S -o "$output/libPicoTensorFold.dylib" zig-out/native/lib/libPicoTensorFold.dylib
printf 'TENSORFOLD_LIBRARY=%s/libPicoTensorFold.dylib\n' "$output"
