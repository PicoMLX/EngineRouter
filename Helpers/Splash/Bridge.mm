// Use the production bootstrap, pressure monitor, ANE selection and shutdown
// paths. The worker owns process signals and standard I/O. compile.sh adapts
// the entry point to two private file descriptors.
#include "Bridge.h"
#include "EmbeddedMain.inc"

namespace {
auto arguments(const char *path) {
    // No disk prefix cache. Serve a single active request, as the Swift reader does.
    return std::array{
        "enginerouter-splash", "serve-native", path, "auto", "auto", "0",
        "--ane", "on", "--activations", "auto", "--weights", "auto",
        "--max-concurrent-requests", "1"
    };
}
}

bool splash_supports(const char *path) {
    @autoreleasepool {
        try {
            const auto args = arguments(path);
            // Parsing inspects the target and draft configs, without booting the engine.
            const auto parsed = splash::engine::parseNativeArguments(args.size(), args.data());
            return parsed.resources.aneFfn.enabled && parsed.resources.model.valid();
        } catch (const std::exception &) {
            return false;
        }
    }
}

int splash_serve(const char *path, int input, int output) {
    @autoreleasepool {
        try {
            const auto args = arguments(path);
            return splash::serveNative(args.size(), args.data(), input, output);
        } catch (const std::exception &error) {
            fprintf(stderr, "Splash failed: %s\n", error.what());
            return 1;
        }
    }
}
