# Magnitude worker for EngineRouter

This binary runs in the **separate EngineRouter app**. It uses the
[0.3.30 Magnitude source](https://github.com/magnitudedev/magnitude/tree/6b15ae63a1920891f444a830a8880ad31d86edf1/inference/engine)
and speaks EngineRouterRemote's v1 protocol on standard input and output.
The app's agent starts it on demand. It does not require a Magnitude
daemon, an HTTP endpoint, or network access at runtime. Keep the binary
and its license out of Pico Server and PicoCore.

## Build and verify

On an Apple silicon Mac with Xcode and Rust 1.91.1, run from the
EngineRouter checkout. Use a dedicated output directory. The first build
downloads and verifies the source archive, then Cargo builds the pinned
dependency graph and native kernels. Allow several GB for build products.

```sh
out="$(mktemp -d /private/tmp/pico-magnitude.XXXXXX)"
Helpers/Magnitude/build.sh "$out"
python3 Helpers/Magnitude/test_worker.py "$out/enginerouter-magnitude"
```

Set `MAGNITUDE_WORKER` to the resulting executable's absolute path when
building the companion. Keep `Magnitude-LICENSE.txt` beside that file.
The build embeds and signs the worker, copies the license and asks the
worker for its descriptor. The worker takes its release version from
`packages/launcher/package.json` in the verified archive. Update the
revision and archive hash together, then rerun the worker checks and
live engine tests.

The build applies `stop-tokens.patch` only to the private source copy and
marks its descriptor as modified. Magnitude normally requires exactly the
GGUF stop set and strips a terminating ID before the host sees it. The
patch allows an empty native stop set for unconstrained requests. The
worker can then enforce Pico's exact stop set, suppress the matching token
and return its ID in the completion. Grammar-bound requests retain the
upstream check.

## Prepare a local model

PicoCore needs Hugging Face metadata and a chat template from the **same
checkpoint** to format prompts. Magnitude reads the weights and tokenizer
from one complete GGUF. Place all these files together in a fresh folder,
without symlinks, additional quants, shards, projectors or MLX weights.
PicoCore compares token IDs with the worker before generating.

For example, the following downloads about 230 MB from LiquidAI's public
[LFM2-350M GGUF](https://huggingface.co/LiquidAI/LFM2-350M-GGUF/tree/8fdc9d526b7ed346b19257551b05816c7912ecc2)
and [matching tokenizer](https://huggingface.co/LiquidAI/LFM2-350M/tree/f37d3f5c8c5484bc01dad379a595cf4c68c4e70e).
Use the model under its own license.

```sh
set -eu
model="$(mktemp -d /private/tmp/LFM2-350M.XXXXXX)"
base=https://huggingface.co/LiquidAI/LFM2-350M/resolve/f37d3f5c8c5484bc01dad379a595cf4c68c4e70e
for file in config.json generation_config.json tokenizer.json tokenizer_config.json special_tokens_map.json chat_template.jinja; do
    curl -fsSL "$base/$file" -o "$model/$file"
done
curl -fsSL https://huggingface.co/LiquidAI/LFM2-350M-GGUF/resolve/8fdc9d526b7ed346b19257551b05816c7912ecc2/LFM2-350M-Q4_K_M.gguf -o "$model/model.gguf"
echo "a4d000c7064bd3b2e42c6845836286a899a4e79cf1791da1a6797b58d575957d  $model/model.gguf" | shasum -a 256 --check
echo "$model"
```

To check sampling with the staged model, run the following from the same
shell as the build.

```sh
python3 Helpers/Magnitude/test_worker.py "$out/enginerouter-magnitude" "$model"
```

With the companion enabled, choose **Magnitude** in Pico Server’s
**Settings → Engines** and import this folder with **Add Model from Disk**
in **Settings → Models**. Use Pico’s shared app-group library so the
sandboxed worker can read the copied files. A standalone GGUF lacks the
files Pico uses for chat and tool formatting.

## Runtime limits

* Text tokens only. The registered architectures are candidates. Magnitude's
  own metadata parser decides whether a given GGUF is supported. For
  example, Llama requires an untied output head and unscaled RoPE. The
  Nemotron-H loader expects the GGUF architecture `nemotron_h_moe`.
* The engine is exclusive. Its load preview estimates the startup charge,
  and its live allocation census reports active memory. Its runtime manages
  memory growth, so the worker does not accept a fixed memory cap or promise
  explicit cache trimming. The companion retires the worker after model
  close and waits for its exit before returning the model's reservation.
  A later open starts a fresh worker.
* Temperature, top-p, top-k, min-p, seed and per-request stop IDs are
  supported. As in Pico’s MLX path, zero disables top-p or top-k, and
  top-k at or above the vocabulary size keeps every token. Magnitude's
  fixed history window differs from Pico's penalty settings, so the
  worker omits those capabilities.
* The worker uses the runtime's default kernels and transient prompts.
  It maintains no persistent tuning or cross-request prefix cache. The
  entire checkpoint must fit in memory. Streaming experts from disk
  requires machine measurements that this worker does not collect.
