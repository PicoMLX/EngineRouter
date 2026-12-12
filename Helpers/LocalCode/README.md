# Local Code for the companion

Use an Apple silicon Mac running macOS 27 or later. Local Code is GPL-3.0. Use this option only in local developer builds of the companion. See the [licence note](../../README.md#licence-note). The staging script records the licence and source revision. It does not package corresponding source.

Build the [native fork](https://github.com/PicoMLX/local-code-community/tree/4f3152c81d997762fc46e8b2362b46ecef760337) with Bazelisk and Xcode following [EngineRouter’s native build instructions](../../README.md#building-the-local-code-library). Use a clean source revision. Revision `4f3152c81d997762fc46e8b2362b46ecef760337` was tested with DeepSeek 4.1.

From the EngineRouter root, stage your own trusted build into a new directory. This loads the dylib to verify its native exports and build metadata and uses the GitHub CLI to retrieve the licence at that same revision.

```sh
bash Helpers/LocalCode/stage.sh /path/to/bazel-bin/Apps/LocalCode/PicoLocalCodeNative.dylib /tmp/pico-local-code
```

Pass `LOCAL_CODE_LIBRARY=/tmp/pico-local-code/PicoLocalCodeNative.dylib` to the [companion build](../../EngineApp/README.md). Keep `LocalCode-Licenses/` beside the dylib. Leave the build setting empty to omit Local Code.

## Local checkpoints

Use one directory per model, with all files directly inside. The companion reports the `local-code` format for these architectures.

- `deepseek_v4_1` uses one `.engram` file and a `.ckpt` with the same basename. It can also use one `*dspark*.ckpt` drafter.
- `glm_5_3_flash` uses one `glm_5.3_flash*.ckpt` and no Engram. A second GLM checkpoint containing `dflash` is an optional drafter.

All selected files must be nonempty regular files. Mixed directories, symlinks and ambiguous drafter choices are rejected. The library checks the NNC checkpoint headers and Engram size when opening. Both families use native `ChatModel` for chat templates, token counting, stopping, and tool calls. GLM offers only this chat interface. The first generation loads the weights, so free other models before running the [live tests](../../README.md#building-the-local-code-library).
