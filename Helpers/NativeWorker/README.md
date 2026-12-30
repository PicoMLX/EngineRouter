# Experimental Layr and Splash workers

These are independent text engines for the [macOS companion](../../EngineApp/README.md).
Each serves the EngineRouter token protocol over inherited pipes. EngineRouter handles
chat formatting and parsing. Pico authorizes and runs tools. The companion closes each worker with its model.
Both workers serve one generation at a time. They report load estimates, with
no hard per-model memory limit. Neither downloads models.

## Build

Use an Apple silicon Mac with Xcode 27.3 or a compatible Swift 6.4 toolchain,
the Metal toolchain, Python 3 and CMake. Run from the repository root.
Each script downloads a pinned source archive, checks its SHA-256 and
builds into a dedicated directory. The worker processes need no Python
installation or network service. Keep each executable beside its resources.

```sh
out="$(mktemp -d /private/tmp/engine-workers.XXXXXX)"
bash Helpers/Layr/build.sh "$out/layr"
bash Helpers/Splash/build.sh "$out/splash"
xcodebuild -project EngineApp/EngineRouter.xcodeproj -scheme EngineRouterApp \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$out/Derived" \
    LAYR_WORKER="$out/layr/enginerouter-layr" \
    SPLASH_WORKER="$out/splash/enginerouter-splash" build
```

Either build setting can be left empty. The regular nightly and public
release allowlist are unchanged. The workers inherit the companion sandbox.
The private AppleNeuralEngine interface stays in the Splash worker.

## Models

**Layr** (`layr`, macOS 26.2+) uses the [MLXFast Qwen4 runner](https://github.com/Layr-Labs/mlxfast-qwen4-35b-a3b-engine/tree/d81696c17187e632e53166d27ad1754145d198bb).
Use an affine Qwen4-35B-A3B checkpoint with a vocabulary of 248,320 and a
top-level `quantization` object in `config.json`. The runner requires this
object even when `quantization_config` is present. Keep the safetensors
shards, `tokenizer.json` and `tokenizer_config.json` at the root. The
`mlx-community/Qwen4-35B-A3B-oQ4e-mtp` checkpoint may need the matching
Hugging Face files from the original model's `tokenizer-compat/`. Include the
chat template for EngineRouter. The runner detects embedded MTP weights and enables
exact verification with up to three draft tokens. Otherwise it runs serial
decode. The worker reserves 2 GiB for paged KV and caps the combined prompt
and reply at 32,768 tokens. Its MLX and Metal sources are isolated from
Pico's and MLX Serve's. A raw-ID benchmark checkpoint without tokenizer
files cannot satisfy the companion's tokenizer contract.

The worker patches the pinned Layr sampler during packaging. An explicit seed
and token position determine the random stream for both decode and MTP
verification. Unseeded requests still mix in their random request ID. Every
request keeps its own ID for scheduling and cancellation, even with equal seeds.

**Splash** (`splash`, macOS 26.4+, M3 or newer) needs a supported target and
its matching [DFlash2 draft](https://github.com/incoai/splash/blob/0f6074d4fb75d46f692ba410fe993916ae7b6cec/install/families.py).
For a standalone checkpoint, use the regular MLX folder layout above and put the draft's
`config.json` and safetensors in a child directory called `draft/`. For
Qwen4-35B-A3B the draft is `incoai/Qwen4-35B-A3B-DFlash2`. The worker
creates a temporary directory of links so the original shards stay in
place. All files must be accessible to the signed companion. EngineRouter
also accepts an installed Splash assembly with `model.json`, `config.json`,
`target/` (MLX or GGUF), `draft/` and `tokenizer/`. Choose the assembly or its parent in EngineRouter. Add a linked cache
folder for symlinks to files outside that folder.
The worker reports Splash's native stop tokens. EngineRouter checks them against
the model's chat configuration. Disk prefix caching is disabled.

Splash starts with `--ane on`. Its runtime decides whether sharing a long
prompt's feed-forward work with the Neural Engine helps a supported dense
model. It can fall back to the GPU when the private interface is unavailable
or the split does not help. Qwen4-35B-A3B is a mixture-of-experts model and
uses the GPU. Opening a real model can trigger calibration.

## Checks without loading weights

After building both workers, use the Qwen4 config shipped by Layr and the
matching DFlash2 config. The metadata check uses placeholder weight files.
The codec test exchanges synthetic frames with Splash's production C++ codec.

```sh
curl -fsSL https://huggingface.co/incoai/Qwen4-35B-A3B-DFlash2/resolve/main/config.json \
    -o "$out/draft-config.json"
python3 -B Helpers/NativeWorker/test_worker.py \
    "$out"/layr/layr-*/fixtures/qwen4_35b_a3b_config.json "$out/draft-config.json" \
    "$out/layr/enginerouter-layr" "$out/splash/enginerouter-splash"
bash Helpers/Splash/test_codec.sh "$out"/splash/splash-*/
```
