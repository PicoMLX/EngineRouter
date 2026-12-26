#!/bin/bash
# Build the tagged upstream release with the Pico library ABI in an isolated tree.
set -euo pipefail
[[ $# == 1 && ! -e "$1" ]] || { echo "Usage: $0 <new output directory>" >&2; exit 1; }
[[ $(zig version) == 0.17.1 ]] || { echo "mlx-serve requires Zig 0.17.1." >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
tag=v26.12.4
revision=83e69b6f65749c5e677364985e0c1334648226ad
base=c05df81c58d671a718e067b63ebba7e2d2f86f6d
bridge=1acf8961cc6f72b888aef6ab54d42e0fa2c36996

mkdir -p "$1"
cd "$1"
output=$PWD
export PATH="$here/../MetalTools:$PATH" PICO_METAL_CACHE="$output/metal-cache"
git clone --depth 1 --branch "$tag" https://github.com/ddalcu/mlx-serve.git source
cd source
[[ $(git rev-parse HEAD) == "$revision" ]] || { echo "Unexpected mlx-serve revision." >&2; exit 1; }

# Import just the fork's native bridge relative to its upstream base. Three-way
# application keeps upstream edits in shared files and fails on new conflicts.
git fetch --no-tags --depth 1 https://github.com/PicoMLX/mlx-serve.git "$base" "$bridge"
# The Sushi table entry overlaps the fork's ANE guard. Keep the release's
# dispatch and draw accounting when integrating the companion hooks.
exclusions=(':!src/engines/mlx/generate/pipeline.zig' ':!src/sdk/util/system.zig')
sampling=sampling.patch
if [[ -f src/host/engines/sushi.zig ]]; then
    exclusions+=(':!src/host/engines/served.zig')
    sampling=sampling-sushi.patch
fi
git diff --full-index --no-ext-diff "$base" "$bridge" -- \
    build.zig build/pico.zig build/pico_build_info.zig scripts/build-mlx-static.sh \
    patches/mlx-metallib-error-array-init.patch src \
    ':!src/kernels/digests.txt' ':!src/plugins' \
    "${exclusions[@]}" |
    git apply --3way --whitespace=nowarn
git apply "$here/router.patch"
git apply "$here/$sampling"
git submodule update --init --depth 1 lib/mlx-src lib/mlxc-src
export ZIG_GLOBAL_CACHE_DIR="$output/zig-cache"
cp "$here/metal-path.patch" patches/
export PICO_MLX_ROOT="$output"
./scripts/build-mlx-static.sh
zig build pico-lib -Dpico-only -Dunits=false -Doptimize=ReleaseFast

mkdir "$output/MLXServe-Licenses"
cp zig-out/lib/{LICENSE,LICENSE-APACHE-2.0,NOTICE} "$output/MLXServe-Licenses/"
# The Darwin linker records original Zig source and object file paths in
# its debug map. Preserve the exported ABI, as for TensorFold.
xcrun strip -S -o "$output/libPicoMlxServe.dylib" zig-out/lib/libPicoMlxServe.dylib
cp zig-out/lib/mlx.metallib "$output/"
printf 'MLX_SERVE_LIBRARY=%s/libPicoMlxServe.dylib\n' "$output"
