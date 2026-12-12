# The engine app

A Mac app that serves EngineRouter's engines to Pico over XPC, so that Pico
can run engines that don't ship inside it. It is sandboxed but isn't
submitted to the App Store; it is signed with Developer ID and notarized.
Pico finds it through the app group they share.

The app's name and licence are placeholders until it is public.

## Unit tests

The shared `EngineRouterApp` scheme runs `EngineRouterAppTests` without
launching the app or registering its agent. It includes the package tests
in `Tests/EngineRouterTests` automatically. The two suites that import
`EngineRouterMLX` run in the `EngineRouter-Package` job on GitHub Actions
so the companion tests do not require Swift MLX or the Metal compiler.
Live engine tests require their respective model and worker inputs.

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

The Xcode project's `project.xcworkspace/xcshareddata/swiftpm/Package.resolved`
shares the root package's pins and adds Sparkle for the app. When changing a
shared pin, update both lockfiles and keep the app's Sparkle pin.

With automatic signing, Xcode registers the App ID
`com.starlingprotocol.enginerouter` with Pico's app group on our team, and
makes the profile, the first time it builds with `-allowProvisioningUpdates`.
The build's script phases run with script sandboxing off: the record step
runs the app's own executable, which loads the engines' libraries.

## App updates

While the Release app is running, Sparkle checks for updates, downloads
them automatically and installs staged updates on quit. Use **EngineRouter →
Check for Updates…** to check manually. The Updates section in the window
controls automatic checks and downloads. Debug builds, the launch agent,
workers and build tools never start the updater.

When the app bundle is replaced, the old agent stops accepting new sessions.
It exits after its clients disconnect and their models close. The next
connection starts the updated agent through launchd. A person who only runs
the background agent needs to open the app for update checks.

### Publish a stable app update

1. Increment the integer build number for each release. Archive the Release
   app with `MLX_SERVE_LIBRARY` set, export with Developer ID, notarize and
   staple the ticket. Install the first updater-enabled release manually.
2. On the release Mac, use the Sparkle tools from the project's resolved
   `SourcePackages/artifacts/sparkle/Sparkle/bin` directory. The signing key
   lives in the login Keychain under `com.starlingprotocol.enginerouter`.
   Back it up securely and restore that key on any replacement release Mac.
3. From the repository root on current `main`, run the following command
   with a fresh output directory.

   ```sh
   bash EngineApp/scripts/prepare-release.sh "/path/to/EngineRouter.app" "/path/to/Sparkle/bin" "/tmp/EngineRouter-release"
   ```

4. Publish the generated ZIP as a GitHub release asset using the printed
   `app-<version>-<build>` tag on the archived commit. Verify that the URL
   in the staged feed downloads the same ZIP without signing in.
5. Copy the staged `appcast.xml` into `EngineApp/updates/` and merge the
   reviewed feed change into `main`. The app reads the [public feed](https://raw.githubusercontent.com/PicoMLX/EngineRouter/main/EngineApp/updates/appcast.xml).
   Check for updates from a previous build and confirm the new version
   when Pico next connects to the agent.
