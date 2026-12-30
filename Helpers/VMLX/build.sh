#!/bin/bash
# A companion build owns its helper, SwiftPM checkouts and DerivedData.
set -euo pipefail
[[ $# == 1 && "$1" == /* && "$1" != / ]] || { echo "Usage: $0 /path/to/build-directory" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"
output=$(cd "$1" && pwd)
build=$(mktemp -d "$output/Build.XXXXXX")
revision=a996ba914e961ba552843905776cf118cfffbe6f
export PICO_VMLX_COMPANION_REVISION="$revision"
mkdir "$build/helper"
cp -R "$here/Package.swift" "$here/Package.resolved" "$here/Sources" "$build/helper/"
cp "$here/../../Sources/EngineRouterRemote/WorkerAccess.swift" "$build/helper/Sources/enginerouter-vmlx-helper/"
cd "$build/helper"
# Keep all transitive pins from the standalone helper. Only the companion
# uses the newer upstream checkout with the Pico patch applied below.
python3 - "$revision" <<'PYTHON'
import json, sys
from pathlib import Path

path = Path("Package.resolved")
lock = json.loads(path.read_text())
pin, = (p for p in lock["pins"] if p["identity"] == "vmlx-swift")
pin["location"] = "https://github.com/osaurus-ai/vmlx-swift"
pin["state"] = {"revision": sys.argv[1]}
path.write_text(json.dumps(lock, indent=2) + "\n")
PYTHON
options=(-scheme enginerouter-vmlx-helper -destination 'platform=macOS,arch=arm64'
    -clonedSourcePackagesDirPath "$build/SourcePackages" -derivedDataPath "$build/Derived"
    -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates -skipMacroValidation -skipPackagePluginValidation)
xcodebuild -resolvePackageDependencies "${options[@]}"
dependency="$build/SourcePackages/checkouts/vmlx-swift"
(
    cd "$dependency"
    [[ $(git rev-parse HEAD) == "$revision" ]] || { echo "Unexpected vmlx-swift revision." >&2; exit 1; }
    chmod u+w Libraries/MLXLMCommon/{BatchEngine/BatchEngine,Evaluate,JangLoader}.swift
    git apply "$here/pico-bridge.patch"
)
printf 'let picoVMLXRevision = "%s"\n' "$revision" > Sources/EngineRouterVMLXService/Revision.swift
# Clang embeds __FILE__ in SwiftPM C++ dependencies even in stripped builds.
# Quote the complete flag inside Xcode's list setting for Application Support.
prefix_map="\"-ffile-prefix-map=$build=/build/vmlx\""
xcodebuild build "${options[@]}" -configuration Release -jobs "${VMLX_BUILD_JOBS:-12}" \
    "OTHER_CFLAGS=\$(inherited) $prefix_map" \
    "OTHER_CPLUSPLUSFLAGS=\$(inherited) $prefix_map" \
    'OTHER_SWIFT_FLAGS=$(inherited) -DPICO_VMLX_COMPANION'
products="$build/Derived/Build/Products/Release"
cp "$products/enginerouter-vmlx-helper" "$output/"
helper="$output/enginerouter-vmlx-helper"
# Prefer the system runtime. Older macOS releases use the copy signed
# beside the helper. Xcode prunes standalone Swift runtimes from Frameworks.
xcrun install_name_tool -rpath @executable_path/../lib @executable_path "$helper"
codesign --force --sign - "$helper"
xcrun swift-stdlib-tool --copy --scan-executable "$helper" --platform macosx --destination "$output"
cp -R "$products/mlx-swift_Cmlx.bundle" "$products/mlx-swift_VMLXHub.bundle" "$output/"
mkdir -p "$output/VMLX-Licenses"
cd "$dependency"
cp LICENSE ACKNOWLEDGMENTS.md "$output/VMLX-Licenses/"
for file in Source/Cmlx/{mlx,mlx-c,fmt,json,metal-cpp}/LICENSE* Vendors/*/LICENSE* Libraries/MLXCXGrammar/xgrammar/{LICENSE,NOTICE}; do
    mkdir -p "$output/VMLX-Licenses/$(dirname "$file")"
    cp "$file" "$output/VMLX-Licenses/$file"
done
cd "$build/SourcePackages/checkouts"
for file in */LICENSE* */NOTICE* swift-nio/Sources/CNIOLLHTTP/LICENSE; do
    [[ "$file" != vmlx-swift/* ]] || continue
    mkdir -p "$output/VMLX-Licenses/SwiftPM/$(dirname "$file")"
    cp "$file" "$output/VMLX-Licenses/SwiftPM/$file"
done
printf 'VMLX_HELPER=%s/enginerouter-vmlx-helper\n' "$output"
