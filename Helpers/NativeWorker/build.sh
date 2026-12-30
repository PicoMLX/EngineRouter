#!/bin/bash
# Only for the experimental companion. Neither runtime enters Pico's link graph.
set -euo pipefail
[[ $# == 2 && "$2" == /* && "$2" != / ]] || { echo "Expected an absolute output directory" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd -P)
repo=$(cd "$here/../.." && pwd -P)
engine=$1
case "$engine" in
    layr)
        name=Layr
        upstream=Layr-Labs/mlxfast-qwen4-35b-a3b-engine
        revision=d81696c17187e632e53166d27ad1754145d198bb
        sha256=06383158cd95f4e5211aaefa6715c5442c3d0856d55a6bf71906f4f4af2c5c3b
        ;;
    splash)
        name=Splash
        upstream=incoai/splash
        revision=0f6074d4fb75d46f692ba410fe993916ae7b6cec
        sha256=53d349c61716664427f434563833a1edeabaa62404227c69ce4b8b8ce814ccd3
        ;;
    *) exit 2 ;;
esac
mkdir -p "$2"
out=$(cd "$2" && pwd -P)
src="$here/../$name"
archive="$out/$engine-$revision.tar.gz"
if [[ ! -f "$archive" ]]; then
    curl -fsSL --retry 2 "https://codeload.github.com/$upstream/tar.gz/$revision" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
echo "$sha256  $archive" | shasum -a 256 --check
build="$out/$engine-$revision"
if [[ ! -f "$build/.extracted" ]]; then
    mkdir -p "$build"
    tar xzf "$archive" --strip-components=1 -C "$build"
    touch "$build/.extracted"
fi
cd -P "$build"
# Refresh only our copied sources. Keep the large, isolated MLX and Metal
# builds incremental. The model installers and benchmark scripts never run.
mkdir -p Sources
for module in EngineRouter EngineRouterRemote; do
    rm -rf "Sources/$module"
    cp -Rp "$repo/Sources/$module" Sources/
done
mkdir -p Sources/Worker
cp "$here/Package.swift" .
# Keep the host's tokenizer pins without resolving the host's MLX forks.
python3 - "$repo/Package.resolved" <<'PYTHON'
import json, sys
from pathlib import Path
lock = json.loads(Path(sys.argv[1]).read_text())
lock["pins"] = [p for p in lock["pins"] if p["identity"] not in {"mlx-swift", "mlx-swift-lm", "swift-syntax"}]
Path("Package.resolved").write_text(json.dumps(lock, indent=2) + "\n")
PYTHON
cp "$here/Worker.swift" "$here/Generation.swift" "$src"/*.swift Sources/Worker/
printf 'let revision = "%s"\n' "$revision" > Sources/Worker/Revision.swift
options=(-c release --product Worker -j 6 --only-use-versions-from-resolved-file)
if [[ $engine == layr ]]; then
    # Patch the verified original even on incremental builds. The sampler's
    # internal row ID must not randomize an explicitly seeded request.
    sampler=Vendor/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/SamplerV2.swift
    tar -xOf "$archive" "${upstream#*/}-$revision/$sampler" > "$sampler.original"
    patch -s -F 0 -o "$sampler.new" "$sampler.original" < "$src/seeded-sampling.patch"
    if ! cmp -s "$sampler.new" "$sampler"; then
        mv "$sampler.new" "$sampler"
    fi
    rm -f "$sampler.original" "$sampler.new"
    mkdir -p Sources/MLXRunners
    cp Vendor/mlx-swift-lm/Libraries/MLXRunners/{Runner,RunnerDrafterSeam,RunnerLoadSummary,Qwen4Runner,Stepper}.swift Sources/MLXRunners/
    MLXFAST_MLX_METALLIB="$out/mlx.metallib" tools/build-mlx-metallib.sh
else
    bash "$src/compile.sh"
    options+=(-Xswiftc -I -Xswiftc "$src" -Xlinker "$PWD/build/Bridge.o" -Xlinker "$PWD/build/engine/libsplash.a" -Xlinker -lc++)
    for framework in Metal IOSurface IOKit AVFoundation CoreMedia CoreVideo; do
        options+=(-Xlinker -framework -Xlinker "$framework")
    done
    cp build/{splash,host-step}.metallib "$out/"
fi
swift build "${options[@]}"
products=$(swift build -c release --show-bin-path)
cp "$products/Worker" "$out/enginerouter-$engine"
cp -RX "$products"/{swift-transformers_Hub,swift-crypto_Crypto}.bundle "$out/"
if [[ $engine == layr ]]; then
    # The vendored Qwen4 header loader uses the original upstream bundle name.
    bundle="$out/mlx-swift-lm_MLXLMCommon.bundle"
    rm -rf "$bundle"
    cp -RX "$products/NativeWorker_MLXLMCommon.bundle" "$bundle"
fi
licenses="$out/$name-Licenses"
rm -rf "$licenses"
mkdir -p "$licenses"
cp LICENSE THIRD_PARTY_NOTICES* "$licenses/"
shopt -s nullglob
for file in Vendor/mlx-swift*/LICENSE* Vendor/mlx-swift/Source/Cmlx/{mlx,mlx-c,json,fmt,metal-cpp}/LICENSE* \
            .build/checkouts/*/{LICENSE,NOTICE}*; do
    path="${file#.build/checkouts/}"
    mkdir -p "$licenses/$(dirname "$path")"
    cp -R "$file" "$licenses/$path"
    chmod -R u+w "$licenses/$path"
done
printf '%s_WORKER=%s/enginerouter-%s\n' "$(echo "$engine" | tr '[:lower:]' '[:upper:]')" "$out" "$engine"
