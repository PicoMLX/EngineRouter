#!/bin/sh
# Runs on every build, including when a build setting becomes empty. A
# previous build's optional files must never leak into the next engine record.
set -eu
contents="${TARGET_BUILD_DIR:?}/${CONTENTS_FOLDER_PATH:?}"
frameworks="$contents/Frameworks"
helpers="$contents/Helpers"
resources="$contents/Resources"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
mkdir -p "$frameworks" "$resources"

# Sign a fresh copy before replacing the destination. Never sign in place
# over an inode that a running copy of the app could have mapped.
embed_signed() {
    source_file=$1
    destination=$2
    shift 2
    staged="${TEMP_DIR:?}/$(basename "$destination")"
    cp -f "$source_file" "$staged"
    chmod u+wx "$staged"
    codesign --force --sign "$identity" "$@" "$staged"
    mv -f "$staged" "$destination"
}

# Seal non-code assets in the app's resource envelope. Standalone
# signatures on a .metallib live in xattrs and do not survive transport.
rm -f "$resources/mlx.metallib" "$frameworks/mlx.metallib"
rm -rf "$resources/MLXServe-Licenses"
if [ -n "${MLX_SERVE_LIBRARY:-}" ]; then
    embed_signed "$MLX_SERVE_LIBRARY" "$frameworks/libPicoMlxServe.dylib" --options runtime
    cat "$(dirname "$MLX_SERVE_LIBRARY")/mlx.metallib" > "$resources/mlx.metallib"
    chmod 644 "$resources/mlx.metallib"
    ln -s ../Resources/mlx.metallib "$frameworks/mlx.metallib"
    cp -R "$(dirname "$MLX_SERVE_LIBRARY")/MLXServe-Licenses" "$resources/"
else
    rm -f "$frameworks/libPicoMlxServe.dylib"
fi

rm -rf "$resources/LocalCode-Licenses"
if [ -n "${LOCAL_CODE_LIBRARY:-}" ]; then
    embed_signed "$LOCAL_CODE_LIBRARY" "$frameworks/PicoLocalCodeNative.dylib"
    cp -R "$(dirname "$LOCAL_CODE_LIBRARY")/LocalCode-Licenses" "$resources/"
else
    rm -f "$frameworks/PicoLocalCodeNative.dylib"
fi

rm -rf "$resources/TensorFold-Licenses"
if [ -n "${TENSORFOLD_LIBRARY:-}" ]; then
    embed_signed "$TENSORFOLD_LIBRARY" "$frameworks/libPicoTensorFold.dylib" --options runtime
    cp -R "$(dirname "$TENSORFOLD_LIBRARY")/TensorFold-Licenses" "$resources/"
else
    rm -f "$frameworks/libPicoTensorFold.dylib"
fi

if [ -n "${MAGNITUDE_WORKER:-}" ]; then
    mkdir -p "$helpers"
    # The build's record generator has no sandbox to inherit. Add the
    # worker's inheritance entitlements after it has described itself.
    embed_signed "$MAGNITUDE_WORKER" "$helpers/enginerouter-magnitude" --options runtime
    cp -f "$(dirname "$MAGNITUDE_WORKER")/Magnitude-LICENSE.txt" "$resources/"
else
    rm -f "$helpers/enginerouter-magnitude" "$resources/Magnitude-LICENSE.txt"
fi

# The agent and vMLX use incompatible MLX shader bundles with the same name.
rm -rf "$resources/VMLX" "$resources/mlx-swift_VMLXHub.bundle"
rm -rf "$resources/VMLX-Licenses" "$helpers/mlx-swift_Cmlx.bundle" "$helpers/mlx-swift_VMLXHub.bundle"
if [ -n "${VMLX_HELPER:-}" ]; then
    mkdir -p "$helpers"
    embed_signed "$VMLX_HELPER" "$helpers/enginerouter-vmlx-helper" --options runtime
    # Xcode prunes runtimes from Frameworks when only a helper uses them.
    embed_signed "$(dirname "$VMLX_HELPER")/libswiftCompatibilitySpan.dylib" "$helpers/libswiftCompatibilitySpan.dylib" --options runtime
    mkdir -p "$resources/VMLX"
    for bundle in mlx-swift_Cmlx.bundle mlx-swift_VMLXHub.bundle; do
        cp -RX "$(dirname "$VMLX_HELPER")/$bundle" "$resources/VMLX/"
        if [ -e "$resources/VMLX/$bundle/Contents/_CodeSignature" ]; then
            echo "Expected an unsigned Swift resource bundle: $bundle" >&2
            exit 1
        fi
        ln -s "../Resources/VMLX/$bundle" "$helpers/$bundle"
    done
    cp -R "$(dirname "$VMLX_HELPER")/VMLX-Licenses" "$resources/"
else
    rm -f "$helpers/enginerouter-vmlx-helper" "$helpers/libswiftCompatibilitySpan.dylib"
fi

# The two Swift workers use the same tokenizer pins. Layr's MLX must
# find its own shaders beside the worker, independent of MLX Serve's.
mkdir -p "$helpers"
for file in mlx.metallib splash.metallib host-step.metallib mlx-swift-lm_MLXLMCommon.bundle \
            swift-transformers_Hub.bundle swift-crypto_Crypto.bundle; do
    rm -f "$helpers/$file"
done
rm -rf "$resources/Layr" "$resources/Splash" "$resources/Tokenizers"

embed_assets() {
    base=$1
    folder=$2
    shift 2
    mkdir -p "$resources/$folder"
    for file in "$@"; do
        cp -RX "$base/$file" "$resources/$folder/"
        ln -s "../Resources/$folder/$file" "$helpers/$file"
    done
}

if [ -n "${LAYR_WORKER:-}" ]; then
    embed_signed "$LAYR_WORKER" "$helpers/enginerouter-layr" --options runtime
    embed_assets "$(dirname "$LAYR_WORKER")" Layr mlx.metallib mlx-swift-lm_MLXLMCommon.bundle
    cp -R "$(dirname "$LAYR_WORKER")/Layr-Licenses" "$resources/Layr/"
else
    rm -f "$helpers/enginerouter-layr"
fi

if [ -n "${SPLASH_WORKER:-}" ]; then
    embed_signed "$SPLASH_WORKER" "$helpers/enginerouter-splash" --options runtime
    embed_assets "$(dirname "$SPLASH_WORKER")" Splash splash.metallib host-step.metallib
    cp -R "$(dirname "$SPLASH_WORKER")/Splash-Licenses" "$resources/Splash/"
else
    rm -f "$helpers/enginerouter-splash"
fi

tokenizer_worker="${LAYR_WORKER:-${SPLASH_WORKER:-}}"
if [ -n "$tokenizer_worker" ]; then
    embed_assets "$(dirname "$tokenizer_worker")" Tokenizers swift-transformers_Hub.bundle swift-crypto_Crypto.bundle
fi
