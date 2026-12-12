#!/bin/bash
# Build only for the EngineRouter companion. Never a SwiftPM or Pico Server phase.
set -euo pipefail
if [[ $# != 1 || "$1" != /* || "$1" == / ]]; then
    echo "usage: $0 /absolute/path/to/dedicated-build-directory" >&2
    exit 2
fi
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$1"
out="$(cd "$1" && pwd)"
export MAGNITUDE_REVISION=7b6ee6945995776aa16ea17b6eebad8363e3d0fc
sha256=7f2dc917615379ead2fa28dc4af41c3ce8d76940a5dd0cf0e402caf92f497d07
archive="$out/magnitude-$MAGNITUDE_REVISION.tar.gz"
if [[ ! -f "$archive" ]]; then
    curl -fsSL --retry 2 "https://codeload.github.com/magnitudedev/magnitude/tar.gz/$MAGNITUDE_REVISION" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
echo "$sha256  $archive" | shasum -a 256 --check

# The upstream crate fingerprints its source closure from its own workspace.
# Add a binary in this isolated copy, preserving the exact upstream Cargo.lock.
source_dir="$out/magnitude-$MAGNITUDE_REVISION"
mkdir -p "$source_dir"
# Magnitude watches entire source directories for changes. Extracting again
# on an unchanged build forces all kernel crates to be recompiled.
if ! cmp -s "$here/stop-tokens.patch" "$source_dir/.applied-patch"; then
    tar xzf "$archive" --strip-components=1 -C "$source_dir"
    (cd "$source_dir/inference" && patch -p1 -f < "$here/stop-tokens.patch")
    cp "$here/stop-tokens.patch" "$source_dir/.applied-patch"
fi
cd "$source_dir/inference"
destination=engine/src/bin/enginerouter-magnitude
mkdir -p "$destination"
for file in main.rs inference.rs; do
    cmp -s "$here/$file" "$destination/$file" || cp "$here/$file" "$destination/"
done
export CARGO_TARGET_DIR="$out/build"
export CARGO_HOME="$out/cargo"
cargo build --locked --release -p magnitude-engine --bin enginerouter-magnitude
install -m 755 "$CARGO_TARGET_DIR/release/enginerouter-magnitude" "$out/enginerouter-magnitude"
{
    printf 'Magnitude %s\n\n' "$MAGNITUDE_REVISION"
    cat "$source_dir/LICENSE"
    printf '\n\nNative chat template support\n\n'
    cat engine/templates/native/LICENSE.llama.cpp
} > "$out/Magnitude-LICENSE.txt"
"$out/enginerouter-magnitude" --describe-engine
echo
