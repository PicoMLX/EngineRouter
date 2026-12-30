# EngineRouter

EngineRouter routes models to named on-device engines and tracks their
combined memory budget. Pico keeps its default MLX path in-process and uses
the [separate macOS companion](EngineApp/README.md) for other engines.

- An **engine** keeps its own batching, scheduling and KV cache.
- The **router** decides which engine serves a model, loads and unloads
  models, and holds one memory budget across all engines.
- The **app** above it keeps the tool loop, users and
  conversations. For Pico that app layer is
  [PicoCore](https://github.com/PicoMLX/picocore).

## Status

The Swift package includes the engine and chat interfaces, a router, Swift
adapters and the `EngineRouterRemote` transport. The companion can package
mlx-serve, TensorFold, Magnitude and vMLX independently. Experimental builds
can also include [Layr and Splash](Helpers/NativeWorker/README.md). Magnitude speaks the
token protocol directly from Rust. The companion can also stage
[Local Code](Helpers/LocalCode/README.md) for development.
See the [companion build instructions](EngineApp/README.md#engines)
for the pinned helpers, signing and live tests.

## Using it

```swift
import EngineRouter
import EngineRouterLocalCode

let router = Router(
    engines: [try LocalCodeEngine(libraryURL: libraryURL)],
    memoryBudget: 96 << 30)

let deepSeek = EngineModel(id: "deepseek-4.1-flash", directory: modelDirectory)
let model = try await router.open(deepSeek, on: "local-code")
let prompt = try await model.tokenize("<｜begin▁of▁sentence｜><｜User｜>Hello<｜Assistant｜></think>")
var reply: [Int] = []
for try await event in model.generate(EngineRequest(promptTokens: prompt, maxTokens: 256)) {
    switch event {
    case .tokens(let ids): reply += ids
    case .finished(let completion):
        print(try await model.detokenize(reply))
        print("\(completion.generatedTokenCount) tokens")
    }
}
await router.close(deepSeek.id, on: "local-code")
```

A completion whose reason is `.stop` names the token that stopped the reply in
`stopToken`, for chat formats that end a reply with different tokens for
different outcomes.

A request can name the tokens its reply stops on, `stopTokens`, so the app
that reads the reply and the engine that writes it end it on the same tokens.
The companion builds of mlx-serve, TensorFold and Magnitude accept a
per-request set. An empty set runs the reply to its token limit. With no
set the engine uses its checkpoint defaults. Engines with fixed stops can
report their IDs through `stopTokens()`. EngineRouterChat checks these for equality
before generating, as it does for the vMLX companion helper.

A character can span several tokens, and half of one decodes to nothing or to
U+FFFD, so decode tokens together, never one event at a time. To show text as
it arrives, decode the reply so far and emit what that adds to the text
already shown.

Cancelling the task that consumes a request's stream cancels the request.

### Chat-level models

An engine that already formats prompts and reads replies for its models
offers them as `ChatModel`s. The app sends the whole conversation and the
tools it offers; the engine lays them out in the model's own chat format,
splits the reply into reasoning, text and tool calls, and keeps the caches
that let a conversation's next turn skip the prompt it has already evaluated.
The app runs the tools and sends their results in the next request.

```swift
if let chat = model as? any ChatModel {
    let request = ChatRequest(
        messages: [ChatMessage(role: .user, content: "What is the weather in Paris?")],
        tools: [ChatTool(name: "get_weather", parameters: #"{"type":"object"}"#)])
    for try await event in chat.chat(request) {
        switch event {
        case .reasoning(let text), .text(let text): print(text, terminator: "")
        case .toolCall(let call): print("\n\(call.name)(\(call.arguments))")
        case .finished(let completion): print("\n\(completion.cachedPromptTokenCount) cached prompt tokens")
        }
    }
}
```

`countPromptTokens` counts a request's prompt in the same layout. Between the
adapter and its engine the request travels as an OpenAI Chat Completions body
and the reply as its streamed chunks. The companion exposes every model through chat. Local Code handles
its own chat format. The `EngineRouterChat` adapter formats prompts, checks
tokenizer and stop-token compatibility, counts prompts and parses streamed
replies for token workers. With `.required` or `.function(name)`, the adapter
checks the offered tools before rendering and buffers the turn until it has
validated every call. Missing or disallowed calls fail the turn. Automatic
selection continues to stream. See [model libraries](EngineApp/README.md#model-libraries).

`Router.open` opens the model on the engine the caller names and charges the
model's `loadBytes` against the budget. The router never picks an engine: it
doesn't ask `canServe`, and an engine that can't run the model fails with its
own error rather than the model moving on to another engine. An app can still
ask an engine's `canServe` before a person picks it. The same model can be
open on two engines at once, so a request running on one finishes there while
new ones go to the other; `close` names the engine too. `open` throws when the
model does not fit or when an exclusive engine is involved; the router never
closes a model on its own, so the caller decides what to close.

A model can also open with a `memoryLimit`. An engine that
`acceptsMemoryLimit` (so far mlx-serve) holds the model to it, weights and
requests together, and the router charges the limit instead of `loadBytes`.
A limit below the engine's `minimumMemoryLimit` for the model is refused
before anything loads: the weights and the room the engine needs to load
them, which for mlx-serve is an eighth of the weights, at most 6 GiB, and
1 GiB more. Other engines' minimum is `loadBytes`. `status()`
reports each model's limit beside its `loadBytes`. An engine that takes no
limit opens the model without one.

Every engine takes a request's `temperature` and `topP`. Its `topK`, `minP`,
repetition, presence and frequency penalties and `seed` count only on an
engine that lists them in `samplingSettings`. An engine lists a setting only
when it applies it as mlx-swift-lm does: each penalty reads its window of the
latest prompt and reply tokens (`repetitionContextSize` and the two like it,
20 unless the request says otherwise), then top-p, min-p and top-k filter the
log-probabilities before the temperature. It lists a seed only when the seed
is the request's own random state, so another request's draws don't change
the reply. A seeded reply can still change where two tokens nearly tie when
the request shares a batch, whose logits differ in their low bits. So a
caller that needs one checks `engineSamplingSettings()` before it sends the
request. So far mlx-serve lists all six. A chat request's `reasoningEffort`
is sent as `reasoning_effort`, for a model whose chat format takes it.

## Engines

| Engine | How it is sourced | Licence | State |
|---|---|---|---|
| [mlx-swift-lm](https://github.com/PicoMLX/mlx-swift-lm) | Our fork, on the same branch requirement PicoCore uses | MIT | `EngineRouterMLX`, text only, one request at a time per call; see below |
| [Layr MLXFast](https://github.com/Layr-Labs/mlxfast-qwen4-35b-a3b-engine) | [Experimental worker](Helpers/Layr/build.sh) with vendored MLX | MIT with third-party notices | Qwen4-35B-A3B, paged KV and embedded MTP when available |
| [Splash](https://github.com/incoai/splash) | [Experimental worker](Helpers/Splash/build.sh) with native Splash 1.9.3 | Apache-2.0 | DFlash2, Metal and optional ANE prefill, M3 or newer |
| [Local Code](https://github.com/drawthingsai/local-code-community) | [Our fork](https://github.com/PicoMLX/local-code-community/tree/engine-router), built locally into a dynamic library | GPL-3.0 | `EngineRouterLocalCode`, macOS only, DeepSeek 4.1 and GLM 5.3 Flash checkpoints; see the licence note |
| [mlx-serve](https://github.com/ddalcu/mlx-serve) | [26.12.4](https://github.com/ddalcu/mlx-serve/releases/tag/v26.12.4) with the [PicoMLX bridge](Helpers/MLXServe/build.sh), built with its own copy of MLX | MIT | `EngineRouterMLXServe`, macOS 26.2 or later, text only; see below |
| [Sushi](https://github.com/beamivalice/sushi) EXL3 | Through mlx-serve's vendored EXL3 module | Via mlx-serve | In the mlx-serve library, not yet run with an EXL3 model |
| [TensorFold](https://github.com/ashhart/TensorFold) | [1.4.3 with the PicoMLX bridge](Helpers/TensorFold/README.md) | Apache-2.0 | `EngineRouterTensorFold`, Metal, MLX affine checkpoints, macOS 26+ |
| [Magnitude](https://github.com/magnitudedev/magnitude) | [0.3.31 Rust worker](Helpers/Magnitude/README.md) | Apache-2.0 | Companion process, text, one GGUF and matching Hugging Face chat files |
| [Osaurus](https://github.com/osaurus-ai/osaurus)'s engine, [vmlx-swift](https://github.com/osaurus-ai/vmlx-swift) | [Companion helper](Helpers/VMLX/README.md) using the vmlx-swift revision shipped with Osaurus 1.0.22 | MIT | `EngineRouterVMLX`, macOS only, text only, out of process (helper executable or XPC service); see below |

Each adapter is its own library product. An app that depends only on
`EngineRouter` links no engine.

## Running MLX models

`EngineRouterMLX` runs a model directory in the layout `mlx-community` models
use: `config.json`, the tokenizer files and the weights as `.safetensors`
files.

```swift
import EngineRouterMLX

let router = Router(engines: [MLXEngine()], memoryBudget: 96 << 30)
```

- A model's `loadBytes` is the size of its weight files.
- Each request starts from an empty KV cache and requests are not batched
  together. PicoCore's own MLX path batches; this adapter does not yet.
- MLX keeps one buffer cache for the whole process, so every open MLX model
  reports the same `cache`, and `trim` drops all of it.
- A request that sets no `temperature` or `topP` uses the model's own
  generation settings.
- Tokens arrive one behind the model: the newest is held until the next shows
  it was not the stop token.

The package depends on the PicoMLX forks of mlx-swift and mlx-swift-lm at the
branch `pico/integration`. SwiftPM wants one branch requirement for a package
across the whole graph, so an app that also depends on those forks has to name
the same branch.

MLX needs its Metal library, which only an Xcode build produces, so the live
test runs with `xcodebuild`, not `swift test`:

```sh
TEST_RUNNER_ENGINEROUTER_MLX_MODEL_DIR=/path/to/model \
xcodebuild test -scheme EngineRouter-Package -destination 'platform=macOS' \
  -only-testing:EngineRouterTests/MLXLiveTests
```

## Building the Local Code library

`EngineRouterLocalCode` loads `PicoLocalCodeNative.dylib`, which you build
from the `engine-router` branch of the fork with Xcode and
[Bazelisk](https://github.com/bazelbuild/bazelisk) on Apple silicon:

```sh
GIT_LFS_SKIP_SMUDGE=1 git clone --branch engine-router https://github.com/PicoMLX/local-code-community.git
cd local-code-community
ln -s WORKSPACE.darwin WORKSPACE
echo 'try-import %workspace%/.bazelrc.darwin' > .bazelrc
bazelisk build -c opt //Apps/LocalCode:PicoLocalCodeNative
```

The library is `bazel-bin/Apps/LocalCode/PicoLocalCodeNative.dylib`. It
requires macOS 27.

It serves two families, each in a directory of its own:

- **DeepSeek 4.1:** the `.ckpt` checkpoint, its `.engram` file with the same
  base name, and optionally the DSpark drafter (a second `.ckpt` whose name
  contains `dspark`).
- **GLM 5.3 Flash:** the checkpoint as Local Code names it,
  `glm_5.3_flash_*.ckpt`, and optionally its DFlash2 drafter (a second one
  whose name contains `dflash`). A directory with an `.engram` file is read
  as DeepSeek 4.1.

To run the live tests against them:

```sh
ENGINEROUTER_LOCAL_CODE_LIBRARY=/path/to/PicoLocalCodeNative.dylib \
ENGINEROUTER_LOCAL_CODE_MODEL_DIR=/path/to/deepseek \
ENGINEROUTER_LOCAL_CODE_GLM_DIR=/path/to/glm \
swift test --filter "LocalCodeLiveTests|LocalCodeGLMLiveTests"
```

Its models are chat models: Local Code's own code lays out each family's
prompts, tools included, and parses its replies. Only DeepSeek 4.1 also
serves the token-level calls, which speak its tokens; a GLM model throws
`LocalCodeError.chatOnly` from them. A model keeps the KV caches
of its last four conversations, so a turn that goes on from an earlier reply
evaluates only its new tokens; `trim(toFree:)` lets those caches go. Through
the token-level interface, each request starts from an empty KV cache.
Requests run one at a time, and a `temperature` other than 0 samples with the
model's own settings.

## Building the TensorFold library

For Pico, use the [companion build script](Helpers/TensorFold/README.md).
It adds the model report and per-request stop IDs the catalog needs.
Standalone users of `EngineRouterTensorFold` can still build the original
ABI 3 library with Xcode and Zig 0.17.0 as follows.

```sh
git clone --branch engine-router https://github.com/PicoMLX/TensorFold.git
cd TensorFold
zig build pico-lib -Dcpu=apple_m1
```

The library is `zig-out/native/lib/libPicoTensorFold.dylib`. It needs no other
files at run time. Its minimum macOS version is the version of the Mac that
built it.

The fork's `AGENTS.md` comes from upstream and tells coding agents to register
on a public tracker. Nothing in this package needs that.

```swift
import EngineRouterTensorFold

let router = Router(
    engines: [try TensorFoldEngine(libraryURL: libraryURL)],
    memoryBudget: 96 << 30)
```

- TensorFold talks to Metal directly and links no MLX, so it can be loaded
  beside the MLX adapter. It budgets its memory against the whole process,
  so the engine is exclusive: the router opens its model only when nothing
  else is open.
- Requests to one model run together in the engine's lanes. A request that
  sets no `temperature`, or sets 0, picks the most likely token.
- `canServe` checks the model family and format, not every geometry, so
  `open` can still refuse a model that `canServe` accepted. TensorFold's
  Metal backend runs specific checkpoints of each family; for example it
  refuses `mlx-community/Qwen3.5-4B-bf16`.
- `memory` is the whole process's footprint, and there is nothing to `trim`.

To run the live test:

```sh
ENGINEROUTER_TENSORFOLD_LIBRARY=/path/to/libPicoTensorFold.dylib \
ENGINEROUTER_TENSORFOLD_MODEL_DIR=/path/to/model \
swift test --filter TensorFoldLiveTests
```

With the v1.3.10 library that test passes against
`mlx-community/MiMo-V2.6-Distill-Qwen-9B-OptiQ-4bit`, which continues "The
capital of France is" with " Paris. The Eiffel Tower is located". Before that
it had only run against a synthetic checkpoint with random weights.

## Building the mlx-serve library

Build the companion library on Apple silicon with Xcode, its Metal compiler,
[Zig 0.17.1](https://ziglang.org/download/) and CMake. Use a new output
directory.

```sh
bash Helpers/MLXServe/build.sh /tmp/pico-mlx-serve
```

The script verifies the [upstream tag](https://github.com/ddalcu/mlx-serve/releases/tag/v26.12.4)
and applies the native library changes from the
[PicoMLX fork](https://github.com/PicoMLX/mlx-serve/tree/1acf8961cc6f72b888aef6ab54d42e0fa2c36996).
The [adapter patch](Helpers/MLXServe/router.patch) integrates the release's
sampler and memory policy with Pico's per-request penalty windows and host
memory grant. The library reports the upstream tag and revision and marks
the source as modified.

Pass `/tmp/pico-mlx-serve/libPicoMlxServe.dylib` as `MLX_SERVE_LIBRARY`.
Keep `mlx.metallib` and `MLXServe-Licenses/` beside it. The library requires
macOS 26.2 or later.

```swift
import EngineRouterMLXServe

let router = Router(
    engines: [try MLXServeEngine(libraryURL: libraryURL)],
    memoryBudget: 96 << 30)
```

- The library carries its own copy of MLX, linked statically with every
  symbol hidden, so it runs in a process that also uses Swift MLX. Each copy
  keeps its own memory accounting.
- It opens one model per process and does its own memory admission, so the
  engine is exclusive. Without a memory limit it plans as if the Mac were its
  own: it sizes the context against the GPU's recommended working set, and
  admits each request and wires memory against the RAM free at that moment.
  Its buffer pool is capped at a sixteenth of RAM, between 2 and 8 GB.
- In a process that also runs other GPU work, Swift MLX included, open the
  model with a `memoryLimit`. The context, request admission, wired memory
  and buffer pool then stay within it. Under a limit mlx-serve keeps no
  reserve of its own for the system, as the app that grants the limit keeps
  that headroom. The limit covers the weights, the load's room for warmup
  and a first KV cache (an eighth of the weights, at most 6 GB, plus 1 GB),
  and what requests may use; mlx-serve refuses to open a model whose limit
  can't hold the first two.
- A request's `stopTokens` reach the library with it, and mlx-serve stops on
  exactly those. Its top-k, min-p, repetition, presence and frequency
  penalties with their context sizes, and its seed, reach the sampler too
  (interface version 5). The library samples Pico's requests as mlx-lm does,
  where mlx-serve's own server filters after the temperature, and so the
  engine lists every setting. The library's seed is each request's own key.
- Only the MLX engine is in the library: no llama.cpp, ds4, Neural Engine,
  images or outside plugins. The chat template is not loaded, as the app
  renders prompts.
- For bf16 weights mlx-serve decodes with 8-bit copies of the attention
  projections, so its tokens can differ from another engine's for the same
  model.
- Requests to one model run together in the engine's scheduler, and it keeps
  prompt prefixes, so a repeated prompt reports cached prompt tokens. `trim`
  drops those prefixes and its buffer pool.
- mlx-serve ends the process if its inference thread is stuck for 30 seconds
  while a model closes.

To run the live tests:

```sh
ENGINEROUTER_MLXSERVE_LIBRARY=/path/to/libPicoMlxServe.dylib \
ENGINEROUTER_MLXSERVE_MODEL_DIR=/path/to/model \
swift test --filter MLXServeLiveTests
```

`MLXCoexistenceTests` runs this engine and the Swift MLX engine on one model
at the same time. It uses Swift MLX, so it runs with `xcodebuild` and takes
`TEST_RUNNER_ENGINEROUTER_MLXSERVE_LIBRARY` and
`TEST_RUNNER_ENGINEROUTER_MLX_MODEL_DIR`.

## Running Osaurus's engine

The Osaurus app's engine is a separate library,
[vmlx-swift](https://github.com/osaurus-ai/vmlx-swift): batching across
requests, a prompt-prefix cache and its own model formats on its own fork of
MLX. It ships modules with the same names as the MLX libraries this package
links (`MLX`, `MLXLLM`, `MLXLMCommon` and others), so the two cannot be built
into one process. `EngineRouterVMLX` therefore runs it in a helper: an
executable it starts and talks to over standard input and output, or, inside
the App Store sandbox, an XPC service in the app's bundle. The messages are
the same either way.

For the companion, run `bash Helpers/VMLX/build.sh /absolute/build/directory`.
This builds the pinned helper with model support and exact stop IDs. Keep
its staged resource bundles, Swift compatibility library and licence files
together. For standalone use, the helper is its own package in
`Helpers/VMLX`. Xcode also builds MLX's Metal library.

```sh
cd Helpers/VMLX
xcodebuild build -scheme enginerouter-vmlx-helper -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode \
  -skipMacroValidation -skipPackagePluginValidation
```

The executable is `.build/xcode/Build/Products/Release/enginerouter-vmlx-helper`.
`mlx-swift_Cmlx.bundle` from the same folder has to stay beside it.

```swift
import EngineRouterVMLX

let router = Router(
    engines: [try await VMLXEngine(helperURL: helperURL)],
    memoryBudget: 96 << 30)
```

- The helper starts with the engine and exits when the engine and its models
  are released. If it dies, every request fails and the engine cannot be used
  again; nothing restarts it.
- **Starting a process is not allowed inside the App Store sandbox.** A
  sandboxed app runs the helper as an XPC service instead; see below.
- The helper runs one model at a time. Its `memory` reports process-wide
  MLX figures, and `loadBytes` is the size of the weight files. Close the
  current model before opening another.
- Requests to one model run together in vmlx-swift's batch engine. Its
  in-memory prompt-prefix cache is on, so a repeated prompt reports cached
  prompt tokens; its disk cache is off.
- A request that sets no `temperature` or `topP` uses the model's
  `generation_config.json`, or vmlx-swift's defaults when it has none.
- Only text models are served.

### As an XPC service, in the App Store sandbox

The helper package also has a library, `EngineRouterVMLXService`, for an XPC
Service target in the app's own Xcode project:

1. Add a target from Xcode's macOS XPC Service template and replace its
   sources with one `main.swift`:

   ```swift
   import EngineRouterVMLXService

   VMLXHelper.runXPCService()
   ```

2. Add `Helpers/VMLX` to the project as a local package and link
   `EngineRouterVMLXService` to the service target. It is a package of its
   own inside this repository, so it cannot be added by URL. Xcode builds
   MLX's Metal library and copies `mlx-swift_Cmlx.bundle` into the service's
   `Contents/Resources`, where MLX looks for it.
3. Keep the template's Embed XPC Services phase, which puts the service in
   the app's `Contents/XPCServices`.
4. Give the service the App Sandbox entitlement. It reads model folders
   itself, under its own sandbox: a folder the user chose in the app is not
   open to it. Keep models where both can read them, such as an app group
   container that the app and the service both name in
   `com.apple.security.application-groups`.

```swift
import EngineRouterVMLX

let engine = try await VMLXEngine(xpcServiceName: "com.example.app.vmlx-helper")
```

- `xpcServiceName` is the service's bundle identifier. A service the bundle
  does not have is a `VMLXError.launch` error.
- Each engine gets a session of its own: the app hands the service one end of
  each of two pipes, and the messages go over them as over standard input and
  output. Releasing the engine and its models ends the session, which closes
  its models. If the service dies, every request fails as when the helper
  process exits.
- Sessions share the service's process, and with it the MLX figures `memory`
  reports. Their model loads take turns, since a load changes process-wide
  MLX limits. The process stays between sessions; a model's memory goes back
  as it closes.

To run the live tests:

```sh
ENGINEROUTER_VMLX_HELPER=/path/to/enginerouter-vmlx-helper \
ENGINEROUTER_VMLX_MODEL_DIR=/path/to/model \
swift test --filter VMLXLiveTests
```

## Engines in another process

`EngineRouterRemote` (macOS) reaches engines that run in another process,
such as an engine app that ships apart from the app, or a helper it starts.
That process serves its engines with `EngineServer`. The app connects with
`RemoteEngines` and gives the router the `RemoteEngine`s it gets, as it would
any other engine. They keep EngineRouter's contract: the contract checks pass
and fail as they do in-process, and the router's errors arrive as themselves.

In the app:

```swift
import EngineRouter
import EngineRouterRemote

let remote = try await RemoteEngines.connect(
    machServiceName: "group.com.example.app.engines", app: "com.example.app",
    codeSigningRequirement: codeSigningRequirement(team: "ABCDE12345"))
let router = Router(engines: localEngines + remote.engines, memoryBudget: budget)
```

In the launch agent that serves them:

```swift
let server = EngineServer(engines: engines, version: "1.0")
let delegate = EngineListener(
    server: server,
    codeSigningRequirement: codeSigningRequirement(
        team: "ABCDE12345", appStoreIdentifiers: ["com.example.app"]))
let listener = NSXPCListener(machServiceName: "group.com.example.app.engines")
listener.delegate = delegate
listener.resume()
```

A process that its parent starts serves over its standard input and output
with `await server.serve(input: .standardInput, output: .standardOutput)`,
and the parent connects with `RemoteEngines.connect(app:toServer:fromServer:)`.

- **Versions.** The two sides exchange the version of their messages when
  they connect, and `RemoteEngines.version` is the serving app's own
  version. A side that gets a message it can't read answers with the version
  it speaks, so the app throws `RemoteEngineError.incompatible` instead of
  waiting.
- **One app at a time.** Each app keeps its own account of memory, so a
  server serves one app. Another gets `RemoteEngineError.heldByAnotherApp`
  until the first has no connection left and every model it opened, or was
  opening, has closed. An app that connects again finds the models its
  earlier connection left, still opening or closing, in `closingModels`, and
  `waitForClosingModels()` returns once they have closed.
- **Closing.** A remote model's `close()` returns once the engine has closed
  it and freed its memory, or the process has ended, whichever caller closes
  it first. Letting go of every remote engine, model and stream ends the
  connection, and the server closes that connection's models; a stream keeps
  the connection until it ends.
- **Names.** A server serves, and announces, only the first engine of a
  name.
- **An engine's process ending.** A server can serve engines that run in
  processes of their own, such as `RemoteEngine`s it reached itself. When one
  of those processes ends, the app's requests on that engine fail with
  `RemoteEngineError.engineProcessEnded`, and its models there are gone. A
  server that starts those processes should let its engine fail only once
  the process has exited, since a pipe can close while the process still
  holds memory.
  `RemoteEngineError.disconnected` means the app's own connection ended, and
  its models there are still closing.
- **A connection going down.** `RemoteEngines.isConnected` says whether the
  connection is up, and `disconnected()` returns once it isn't. An app that
  keeps a memory account holds a model's memory past a close that returned
  only because the connection was down, until `waitForClosingModels()`
  returns on its next connection. The wait for `disconnected()` holds the
  connection, so cancel it when letting the engines go.
- **Signatures.** Each side requires the other's signature.
  `codeSigningRequirement(team:appStoreIdentifiers:)` accepts the team's
  Apple Development and Developer ID certificates. For builds Apple re-signs
  through the Mac App Store or TestFlight, the server requires an allowed
  bundle identifier and the corresponding Apple signing certificate. TestFlight
  builds must also carry the expected team identifier entitlement.

### Each engine in a process of its own

A server that runs each engine in a process of its own serves a
`ProcessEngine` for each. It describes the engine from a
`RemoteEngineDescription` written beforehand, so listing the engine starts
nothing, and it starts the engine's process, with `EngineProcess.start`, when
a model on it opens:

```swift
let record = ProcessRecord(url: supportFolder.appending(path: "engine-processes.json"))
await record.waitForEarlierProcesses(grace: .seconds(30))
let engines = descriptions.map { description in
    ProcessEngine(description) {
        try EngineProcess.start(
            executable: engineExecutable, arguments: [description.name], record: record)
    }
}
let server = EngineServer(engines: engines, version: "1.0")
```

When an engine's process ends, a request that hadn't produced anything runs
again on the model reopened in a new process. One that had fails with
`engineProcessEnded`, only once the process has exited; one still running a
few seconds after its pipe ended is ended. The next request for a model the
process had open opens it in a new process, which starts only once the old
one has exited. After three crashes in a row while a model is in use, the
engine stops opening it (`RemoteEngineError.stoppedAfterCrashes`) until an
app resets the count (`RemoteEngine.resetCrashCount(of:)`) or the server
restarts. `ProcessRecord` lets a server that starts after another one
crashed wait for that one's engine processes to exit first.

The engine app in [`EngineApp/`](EngineApp/README.md) serves its engines this
way.

## Licence note

EngineRouter has no licence file yet; until one is added, all rights are
reserved.

**Local Code is licensed under GPL-3.0**, and that affects how the Local Code
adapter can be used:

- This repository contains no Local Code source and ships no Local Code
  binary. The adapter loads a dynamic library that you build yourself from the
  fork.
- The Free Software Foundation treats dynamically linking a GPL library as
  forming a combined work
  ([GPL FAQ](https://www.gnu.org/licenses/gpl-faq.html#GPLStaticVsDynamic)).
  An app distributed with the Local Code library is therefore subject to
  GPL-3.0 as a whole.
- GPL-3.0 is widely considered incompatible with the App Store's terms, for
  open-source apps as well as closed-source ones.

Until Draw Things grants different terms, treat the Local Code adapter as
**for local developer builds only**: do not ship it in a distributed app, and
do not ship it in a Mac App Store or iOS App Store build. This is a working
rule, not legal advice.

The other engines listed above are under permissive licences (MIT or
Apache-2.0). mlx-serve's distribution also bundles third-party components
with their own notices, which need a review before it ships.
