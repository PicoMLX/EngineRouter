#!/bin/bash
# Run from the pinned upstream source directory.
set -euo pipefail
src=$(cd "$(dirname "$0")" && pwd)
make -j 6 build/engine/libsplash.a build/engine/BuildIdentity.hpp build/splash.metallib build/host-step.metallib
sed -e '/^int main(/,$d' \
    -e 's/int serveNative(int argc, char \*\*argv)/int serveNative(int argc, const char *const *argv, int input, int output)/' \
    -e 's/transport(STDIN_FILENO, STDOUT_FILENO)/transport(input, output)/' \
    -e '/engine::StopSignals signals(transport);/d' runtime/main.mm > build/EmbeddedMain.inc
xcrun -sdk macosx clang++ -std=c++20 -O3 -fobjc-arc -mmacosx-version-min=26.4 \
    -Iruntime -Ibuild -include build/engine/BuildIdentity.hpp -c "$src/Bridge.mm" -o build/Bridge.o
