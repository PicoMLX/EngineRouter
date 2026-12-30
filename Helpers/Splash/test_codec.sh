#!/bin/bash
set -euo pipefail
src=$(cd "$(dirname "$0")" && pwd)
cd "$1"
products=$(swift build -c release --show-bin-path)
xcrun clang++ -std=c++20 -mmacosx-version-min=26.4 -Iruntime "$src/Tests/Peer.cpp" \
    build/engine/libsplash.a -framework Foundation -framework Metal -framework IOKit \
    -framework IOSurface -framework AVFoundation -framework CoreMedia -framework CoreVideo -o build/Peer
xcrun swiftc -target arm64-apple-macosx26.4 -I "$products" "$products/EngineRouter.o" \
    "$src/../NativeWorker/Generation.swift" "$src/Protocol.swift" "$src/Tests/Codec.swift" -o build/Codec
build/Codec write | build/Peer | build/Codec read
