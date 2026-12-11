# The engine app

A Mac app that serves EngineRouter's engines to Pico over XPC, so that Pico
can run engines that don't ship inside it. It is sandboxed but isn't
submitted to the App Store; it is signed with Developer ID and notarized.
Pico finds it through the app group they share.

The app's name and licence are placeholders until it is public.

## How it runs

One executable plays every part (`App/main.swift`):

- **The app.** Opening it adds the launch agent with
  `SMAppService.agent(plistName:)`. macOS tells the person a background item
  was added; nothing needs their approval. They can turn it off in
  System Settings → Login Items, which the window then shows. macOS reports
  an agent that was never added as not found, so the app adds it then too.
- **The agent** (`--agent`). launchd starts it when Pico looks up its Mach
  service, `group.com.starlingprotocol.pico.engines`. It serves Pico one
  `ProcessEngine` for each engine the build carries, through
  `EngineRouterRemote`'s `EngineServer` and `EngineListener`, and it takes
  only Pico, signed by our team, or Pico's App Store build. It lists the
  engines from the record the build wrote, so listing them loads none. A
  model's engine starts in a process of its own when the model opens.
- **An engine's process** (`--engine <name>`). It loads the engine's library
  and serves that engine alone over its standard input and output, then
  exits once its input ends: when the agent lets go of it, or ends.

After a crash nothing waits for the person: `ProcessEngine` runs a request
that hadn't produced anything again on the model reopened in a new process,
reports one that had as ended only once the process has exited, and stops
opening a model after three crashes in a row. An agent that starts after
another one crashed first waits for that one's engine processes to exit
(`ProcessRecord`), since their models may still hold memory that Pico counts
as taken.

All three carry the app's signature, its sandbox and its app group, so the
engines read Pico's models in the group's container by path. The sandbox is
what lets them in: macOS keeps an app group's container from a process outside
the sandbox until the person allows it, and it can't ask them about an agent
running in the background, so it refuses. The sandbox also keeps the engines
out of models anywhere else, such as the Hugging Face cache.

## Engines

| Engine | Library | Built from |
|---|---|---|
| mlx-serve | `libPicoMlxServe.dylib` and `mlx.metallib` | the PicoMLX mlx-serve fork's `pico-lib` step |

The build embeds an engine when it has its library: set `MLX_SERVE_LIBRARY`
to the `libPicoMlxServe.dylib` to embed, with its `mlx.metallib` beside it.
Both go in `Contents/Frameworks`, signed like the app. The build then runs
each embedded engine once, in a process of its own, to write
`Contents/Resources/engines.json`, the record the agent lists engines from.

```sh
xcodebuild -project EngineApp/EngineRouter.xcodeproj -scheme EngineRouterApp \
    -allowProvisioningUpdates -onlyUsePackageVersionsFromResolvedFile MLX_SERVE_LIBRARY=/path/to/libPicoMlxServe.dylib build
```

The app builds against the package's own pins: its
`project.xcworkspace/xcshareddata/swiftpm/Package.resolved` is a copy of the
root `Package.resolved`, so copy it again whenever that one changes.

With automatic signing, Xcode registers the App ID
`com.starlingprotocol.enginerouter` with Pico's app group on our team, and
makes the profile, the first time it builds with `-allowProvisioningUpdates`.
The build's script phases run with script sandboxing off: the record step
runs the app's own executable, which loads the engines' libraries.
