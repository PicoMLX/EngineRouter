#!/bin/bash
# Build only for the EngineRouter companion. Never a SwiftPM or Pico Server phase.
set -euo pipefail
if [[ $# != 1 || "$1" != /* || "$1" == / ]]; then
    echo "usage: $0 /absolute/path/to/dedicated-build-directory" >&2
    exit 2
fi
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$1"
out="$(cd "$1" && pwd -P)"
export MAGNITUDE_REVISION=f98450f4c057aab07078a04f0b3e90d8efe3e109
sha256=8ad91cfcfa2bf9d79b65cb06bea80532b39f509b934bc5b966f003a7a5d5f1f1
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
# Magnitude tags releases by launcher version. The Rust workspace uses 0.1.0.
MAGNITUDE_VERSION="$(plutil -extract version raw -expect string "$source_dir/packages/launcher/package.json")"
export MAGNITUDE_VERSION
cd "$source_dir/inference"
destination=engine/src/bin/enginerouter-magnitude
mkdir -p "$destination"
for file in main.rs inference.rs; do
    cmp -s "$here/$file" "$destination/$file" || cp "$here/$file" "$destination/"
done
# Keep the handshake probe out of the distributed helper.
probe=engine/src/bin/enginerouter-prepare-test
mkdir -p "$probe"
cmp -s "$here/test_prepare.rs" "$probe/main.rs" || cp "$here/test_prepare.rs" "$probe/main.rs"
export CARGO_TARGET_DIR="$out/build"
export CARGO_HOME="$out/cargo"
# Rust panic locations, generated kernels and C++ templates can embed the
# build directory. Strip the Darwin linker debug map as it also names the
# installed Rust toolchain. Preserve flags supplied by the caller.
rustflags="${RUSTFLAGS:-}"
rustflags="${CARGO_ENCODED_RUSTFLAGS-${rustflags// /$'\x1f'}}"
export CARGO_ENCODED_RUSTFLAGS="${rustflags:+$rustflags$'\x1f'}--remap-path-prefix=$out=/build"
export CARGO_PROFILE_RELEASE_STRIP=debuginfo
export CC_SHELL_ESCAPED_FLAGS=1
printf -v prefix_map '%q' "-ffile-prefix-map=$out=/build"
export CFLAGS="${CFLAGS:+$CFLAGS }$prefix_map"
export CXXFLAGS="${CXXFLAGS:+$CXXFLAGS }$prefix_map"
cargo build --locked --release -p magnitude-engine --bin enginerouter-magnitude --bin enginerouter-prepare-test
worker="$CARGO_TARGET_DIR/release/enginerouter-magnitude"
python3 -B "$here/test_prepare.py" "$CARGO_TARGET_DIR/release/enginerouter-prepare-test" "$worker"
python3 -B - "$worker" "$out" <<'PYTHON'
import mmap
import os
import sys

with open(sys.argv[1], "rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
    if data.find(b"/Users/") >= 0 or data.find(os.fsencode(sys.argv[2])) >= 0:
        sys.exit("Magnitude contains a local source path. Do not distribute this worker.")
PYTHON
install -m 755 "$worker" "$out/enginerouter-magnitude"
{
    printf 'Magnitude %s\n\n' "$MAGNITUDE_REVISION"
    cat "$source_dir/LICENSE"
    printf '\n\nNative chat template support\n\n'
    cat engine/templates/native/LICENSE.llama.cpp
} > "$out/Magnitude-LICENSE.txt"
"$out/enginerouter-magnitude" --describe-engine
echo
