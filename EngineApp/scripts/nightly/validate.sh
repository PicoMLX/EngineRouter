#!/bin/bash
# Run from an isolated source snapshot. The caller owns the output directory
# and discards it (including temporary model copies) after consuming the result.
set -euo pipefail
umask 077

fail() { echo "Nightly validation failed. $*" >&2; exit 1; }
[[ $# == 6 ]] || fail "Usage: $0 ENGINE STATE INPUTS OUT BUILD VERSION"
engine=$1 state=$2 inputs=$3 out=$4 build=$5 version=$6
case "$engine" in mlx-serve|tensorfold|magnitude|vmlx|bundle) ;; *) fail "Unknown engine $engine" ;; esac
for path in "$state" "$inputs" "$out"; do
    [[ $path == /* && $path != / ]] || fail "Expected an absolute directory path"
done
[[ $build =~ ^[1-9][0-9]*$ && $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Invalid app version"
[[ -f EngineApp/scripts/check_release_engines.py ]] || fail "Run from the root of the isolated source"
mkdir -p "$out"
[[ ! -e "$out/EngineRouter.app" && ! -e "$out/EngineRouter.xcarchive" ]] || fail "Use a fresh output directory"
isolated=("$state/tools/build-engine" "$(pwd -P)" "$state" "$out")

# Keep diagnostics per stage. Pass failures to the scheduler for triage.
run() {
    local log="$out/$1.log"
    echo "Running $1"
    shift
    if ! "$@" >"$log" 2>&1; then
        grep -Ei 'error:|recorded an issue|failed after|fatal:|panic:' "$log" | tail -20 | cut -c1-600 >&2 || true
        tail -35 "$log" | cut -c1-600 >&2
        fail "See $log"
    fi
}
require_result() {
    if ! grep -Eq "$2" "$out/$1.log"; then
        tail -35 "$out/$1.log" >&2
        fail "$1 did not report a passing $2"
    fi
}

stage_files() {
    # Never follow a worker's link into another checkout or the user's home.
    local unexpected
    [[ -d "$native" && ! -L "$native" ]] || fail "Invalid native output directory"
    unexpected=$(find "$@" ! -type d ! -type f -print -quit)
    [[ -z "$unexpected" ]] || fail "Unexpected link or special file $unexpected"
    cp -cR "$@" "$stage/"
    # Use the installed policy, never a Python module from the candidate.
    run privacy python3 -B "$(dirname "$0")/check_staged.py" "$stage"
}

mimo=MiMo-V2.6-Distill-Qwen-9B-OptiQ-4bit
lfm='LFM2 350M'
model="$state/models/$mimo"
gguf="$state/models/$lfm"
[[ -s "$model/config.json" && -s "$gguf/model.gguf" ]] || fail "Missing inference fixtures under $state/models"
common=(-destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile
    -jobs 4 -skipMacroValidation -skipPackagePluginValidation)
package=(xcodebuild -scheme EngineRouter-Package "${common[@]}"
    -derivedDataPath "$out/Contracts" -clonedSourcePackagesDirPath "$out/PackageSources")
app=(xcodebuild -project EngineApp/EngineRouter.xcodeproj -scheme EngineRouterApp "${common[@]}"
    -derivedDataPath "$out/Derived" -clonedSourcePackagesDirPath "$out/Packages")
serve="$inputs/mlx-serve/libPicoMlxServe.dylib"
tensor="$inputs/tensorfold/libPicoTensorFold.dylib"
magnitude="$inputs/magnitude/enginerouter-magnitude"
vmlx="$inputs/vmlx/enginerouter-vmlx-helper"

# Test a proposed replacement in isolation, then in the complete app. Stage
# only companion files, never the build tree, compiler caches, or source.
if [[ "$engine" != bundle ]]; then
    [[ ! -e "$inputs/$engine" && ! -L "$inputs/$engine" ]] || fail "Expected fresh inputs for $engine"
    native="$out/native"
    stage="$out/staged"
    mkdir "$stage"
    case "$engine" in
        mlx-serve)
            PATH="$state/tools/0.17.1:$PATH" run native "${isolated[@]}" bash Helpers/MLXServe/build.sh "$native"
            stage_files "$native"/{libPicoMlxServe.dylib,mlx.metallib,MLXServe-Licenses}
            serve="$stage/libPicoMlxServe.dylib"
            run adapter env TEST_RUNNER_ENGINEROUTER_MLXSERVE_LIBRARY="$serve" \
                TEST_RUNNER_ENGINEROUTER_MLXSERVE_MODEL_DIR="$model" "${package[@]}" test \
                -only-testing:EngineRouterTests/MLXServeLiveTests -only-testing:EngineRouterTests/MLXServeLibraryLiveTests
            require_result adapter 'Suite MLXServeLibraryLiveTests passed'
            require_result adapter 'Suite MLXServeLiveTests passed'
            ;;
        tensorfold)
            PATH="$state/tools/0.17.0:$PATH" run native "${isolated[@]}" bash Helpers/TensorFold/build.sh "$native"
            stage_files "$native"/{libPicoTensorFold.dylib,TensorFold-Licenses}
            tensor="$stage/libPicoTensorFold.dylib"
            run adapter env TEST_RUNNER_ENGINEROUTER_TENSORFOLD_LIBRARY="$tensor" \
                TEST_RUNNER_ENGINEROUTER_TENSORFOLD_MODEL_DIR="$model" "${package[@]}" test \
                -only-testing:EngineRouterTests/TensorFoldLiveTests
            require_result adapter 'Suite TensorFoldLiveTests passed'
            ;;
        magnitude)
            run native "${isolated[@]}" bash Helpers/Magnitude/build.sh "$native"
            stage_files "$native"/{enginerouter-magnitude,Magnitude-LICENSE.txt}
            magnitude="$stage/enginerouter-magnitude"
            run adapter "${isolated[@]}" python3 -B Helpers/Magnitude/test_worker.py "$magnitude" "$gguf"
            require_result adapter 'Magnitude live sampling checks passed'
            ;;
        vmlx)
            run native "${isolated[@]}" bash Helpers/VMLX/build.sh "$native"
            stage_files "$native"/{enginerouter-vmlx-helper,libswiftCompatibilitySpan.dylib,VMLX-Licenses} \
                "$native"/{mlx-swift_Cmlx.bundle,mlx-swift_VMLXHub.bundle}
            vmlx="$stage/enginerouter-vmlx-helper"
            run lifecycle "${isolated[@]}" python3 -B Helpers/VMLX/test_lifecycle.py "$vmlx"
            require_result lifecycle '^OK$'
            run adapter env TEST_RUNNER_ENGINEROUTER_VMLX_HELPER="$vmlx" \
                TEST_RUNNER_ENGINEROUTER_VMLX_MODEL_DIR="$model" "${package[@]}" test \
                -only-testing:EngineRouterTests/VMLXLiveTests
            require_result adapter 'Suite VMLXLiveTests passed'
            ;;
    esac
    if grep -Eq '(Suite|Test) .* skipped' "$out/adapter.log"; then
        fail "Skipped $engine adapter tests"
    fi
    run app-tests "${app[@]}" -configuration Debug build-for-testing
    engines=("$engine")
else
    run package-tests "${package[@]}" test -only-testing:EngineRouterTests
    run app-tests "${app[@]}" -configuration Debug test
    for suite in package-tests app-tests; do
        require_result "$suite" 'Test run with [1-9][0-9]* tests .* passed'
    done
    engines=(mlx-serve tensorfold magnitude vmlx)
fi

release=("${app[@]}" -configuration Release "CURRENT_PROJECT_VERSION=$build" "MARKETING_VERSION=$version"
    "MLX_SERVE_LIBRARY=$serve" "TENSORFOLD_LIBRARY=$tensor" "MAGNITUDE_WORKER=$magnitude"
    "VMLX_HELPER=$vmlx" LOCAL_CODE_LIBRARY=
    ENGINE_ROUTER_FEED_URL=https://github.com/PicoMLX/EngineRouter/releases/download/nightly-feed/appcast.xml)
if [[ "$engine" == bundle ]]; then
    run release "${release[@]}" -archivePath "$out/EngineRouter.xcarchive" archive
    product="$out/EngineRouter.xcarchive/Products/Applications/EngineRouter.app"
else
    run release "${release[@]}" build
    product="$out/Derived/Build/Products/Release/EngineRouter.app"
fi
codesign --verify --strict --deep "$product"
python3 -B EngineApp/scripts/check_release_engines.py "$product"
plist="$product/Contents/Info.plist"
[[ $(plutil -extract CFBundleVersion raw "$plist") == "$build" ]] || fail "Incorrect build number"
[[ $(plutil -extract CFBundleShortVersionString raw "$plist") == "$version" ]] || fail "Incorrect app version"

# The sandbox can read the app's own resources. Keep its model-bearing copy
# separate from the archive used by the distribution job.
mkdir "$out/fixture"
fixture="$out/fixture/EngineRouter.app"
cp -cR "$product" "$fixture"
resources="$fixture/Contents/Resources"
cp -cR "$model" "$gguf" "$resources/"
codesign --force --preserve-metadata=entitlements,flags,runtime,identifier --timestamp=none \
    --sign 'Apple Development' "$fixture"
codesign --verify --strict --deep "$fixture"
for name in "${engines[@]}"; do
    checkpoint=$mimo
    if [[ $name == magnitude ]]; then checkpoint=$lfm; fi
    run "packaged-$name" env TEST_RUNNER_ENGINEROUTER_ENGINE_APP="$fixture" \
        TEST_RUNNER_ENGINEROUTER_ENGINE_APP_MODEL_DIR="$resources/$checkpoint" \
        TEST_RUNNER_ENGINEROUTER_ENGINE_APP_ENGINE="$name" "${app[@]}" -configuration Debug \
        test-without-building -only-testing:EngineRouterAppTests/EngineAppLiveTests
    # A missing TEST_RUNNER_ variable silently skips all opt-in tests.
    require_result "packaged-$name" 'Test "The packaged engine meets the engine contract" passed'
done

if [[ "$engine" == bundle ]]; then
    cp -cR "$product" "$out/EngineRouter.app"
else
    mv "$stage" "$inputs/$engine"
fi
echo "Validated $engine for EngineRouter $version ($build)."
