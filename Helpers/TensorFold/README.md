# TensorFold for the EngineRouter app

Use macOS 26 or later on Apple silicon with Xcode’s Metal compiler, [Zig 0.17.0](https://ziglang.org/download/) and the GitHub CLI. From the EngineRouter root, choose a fresh build directory.

```sh
bash Helpers/TensorFold/build.sh /tmp/pico-tensorfold
```

The dylib targets macOS 26 and Metal 4.0 because the embedded Nemotron kernels use Metal tensor operations. The script verifies both source archives by SHA-256. It builds [TensorFold v1.4.2](https://github.com/ashhart/TensorFold/tree/4781e2836f6fe6b01ac423480585fc4cad151317) with just the C bridge and its Zig build target from the [PicoMLX fork](https://github.com/PicoMLX/TensorFold/tree/8aef29b16b5f63054142d0e5ec322d61eb722f4b). It builds inside the output directory and stages `libPicoTensorFold.dylib` and `TensorFold-Licenses/` together. Pass the absolute dylib path as `TENSORFOLD_LIBRARY` when building the [companion](../../EngineApp/README.md). Keep these files out of the App Store product.

The fork's ABI 3 callbacks report which token stopped a reply, but the unmodified library always chooses its own stop tokens. The patch adds two optional exports without changing any existing signatures.

- `pico_tf_submit_with_stops_v1` copies each request's stop IDs. A count of -1 uses checkpoint defaults, zero disables stops and a positive count replaces the defaults. The copy stays alive through the final callback.
- `pico_tf_model_support_v1` reports Metal families with MLX affine formats. TensorFold checks the packing on disk before admission. Individual checkpoint geometries can still fail at open. Other formats stay out of the catalog because the report pairs every family with every listed format.

The build reports the upstream tag and revision and marks the source as modified because of the bridge and patch. The engine remains exclusive and has no per-model memory cap. It supports temperature and top-p. PicoCore rejects unsupported sampling settings and incompatible tokenizers.

To exercise the engine contract and custom stop behavior with a supported checkpoint, such as `mlx-community/MiMo-V2.6-Distill-Qwen-9B-OptiQ-4bit`, run the following from the package root.

```sh
ENGINEROUTER_TENSORFOLD_LIBRARY=/tmp/pico-tensorfold/libPicoTensorFold.dylib \
ENGINEROUTER_TENSORFOLD_MODEL_DIR=/path/to/model \
swift test --filter TensorFoldLiveTests
```
