# VMLX companion helper

The Osaurus engine uses its own MLX build. Keep it in a separate process with its own Metal library. Run this from the EngineRouter root on an Apple silicon Mac with Xcode and its Metal toolchain.

```sh
bash Helpers/VMLX/build.sh /tmp/pico-vmlx
```

Set `VMLX_HELPER=/tmp/pico-vmlx/enginerouter-vmlx-helper` when building the [companion app](../../EngineApp/README.md). Keep `mlx-swift_Cmlx.bundle`, `mlx-swift_VMLXHub.bundle`, `libswiftCompatibilitySpan.dylib` and `VMLX-Licenses/` next to the helper for packaging. The helper targets macOS 15. It looks for the Swift compatibility runtime in the system first and then beside the executable in `Contents/Helpers/`. Xcode can remove this runtime from `Frameworks/` because its Swift scanner skips helper executables. Use a fresh output directory for each release.

The build script resolves this package's lockfile in a fresh directory and verifies the [vmlx-swift revision](https://github.com/PicoMLX/vmlx-swift/tree/50a270ecd93b3f0e7985076f0636f78e02549ba6). The only change to that private build copy is a read-only accessor for the batch engine's fixed stop tokens. The companion helper reports its model registry and build revision in the greeting and returns each model's actual stop set when it opens. PicoCore checks that the set and tokenizer match its own before generating. A difference rejects the model. The helper cannot honor a custom stop set.

The additional protocol 1 fields are optional. Building the regular helper directly with Xcode leaves the dependency unchanged and omits them. Existing EngineRouter clients and the XPC service can continue using that helper.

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
