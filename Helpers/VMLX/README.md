# VMLX companion helper

The Osaurus engine uses its own MLX build. Keep it in a separate process with its own Metal library. Run this from the EngineRouter root on an Apple silicon Mac with Xcode and its Metal toolchain.

```sh
bash Helpers/VMLX/build.sh /tmp/pico-vmlx
```

Set `VMLX_HELPER=/tmp/pico-vmlx/enginerouter-vmlx-helper` when building the [companion app](../../EngineApp/README.md). Keep `mlx-swift_Cmlx.bundle`, `mlx-swift_VMLXHub.bundle`, `libswiftCompatibilitySpan.dylib` and `VMLX-Licenses/` next to the helper for packaging. The helper targets macOS 15. It looks for the Swift compatibility runtime in the system first and then beside the executable in `Contents/Helpers/`. Xcode can remove this runtime from `Frameworks/` because its Swift scanner skips helper executables. Use a fresh output directory for each release.

The companion uses [vmlx-swift at a996ba91](https://github.com/osaurus-ai/vmlx-swift/tree/a996ba914e961ba552843905776cf118cfffbe6f), the revision [Osaurus 1.0.22 ships](https://github.com/osaurus-ai/osaurus/blob/1.0.22/osaurus.xcworkspace/xcshareddata/swiftpm/Package.resolved). The Osaurus release number belongs to the host app. The helper reports the vMLX source revision and marks the build as modified.

The build script changes only the vmlx-swift pin in a private copy of the helper lockfile. It verifies the checkout and applies `pico-bridge.patch`, which carries forward the [Pico adapter changes](https://github.com/PicoMLX/vmlx-swift/compare/1b294dab...50a270ec) and exposes the batch engine’s fixed stop set. When updating the pin in `build.sh`, check the first token, compiled decode and pending-output paths for stop ID reporting, and verify tokenizer shim cleanup. Run the live tests below with a ChatML model.

The companion reports its model registry in the greeting and each model’s actual stop set when it opens. PicoCore checks that the set and tokenizer match its own before generating. A difference rejects the model. The helper cannot honor a custom stop set.

Standalone Xcode builds and the XPC service keep the [PicoMLX fork](https://github.com/PicoMLX/vmlx-swift/tree/50a270ecd93b3f0e7985076f0636f78e02549ba6) in `Package.resolved`. They omit the companion’s optional protocol 1 fields.

The companion executable closes its models on normal EOF. If the parent process dies, the helper exits immediately, including during a blocked load. Test both paths without a checkpoint or GPU.

```sh
python3 Helpers/VMLX/test_lifecycle.py /tmp/pico-vmlx/enginerouter-vmlx-helper
```

To run the adapter tests with the companion helper and a local ChatML model, use the following from the EngineRouter root.

```sh
ENGINEROUTER_VMLX_HELPER=/tmp/pico-vmlx/enginerouter-vmlx-helper \
ENGINEROUTER_VMLX_MODEL_DIR=/path/to/model \
swift test --filter VMLXLiveTests
```
