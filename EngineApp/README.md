# The engine app

This sandboxed Mac app serves additional engines to Pico over XPC through
their shared app group. Distribute it separately from the App Store build
of Pico Server. Public releases require Developer ID signing and notarization.

The app's name and licence are placeholders until it is public.

For the Mac Studio schedule, engine updates, live validation and opt-in distribution, see the [nightly build guide](scripts/nightly/README.md).

## Unit tests

The shared `EngineRouterApp` scheme runs `EngineRouterAppTests` without
launching the app or registering its agent. It includes the package tests
in `Tests/EngineRouterTests` automatically. The two suites that import
`EngineRouterMLX` run in the `EngineRouter-Package` job on GitHub Actions
for direct MLX coverage. Install the Metal toolchain for the companion chat adapter.
Live engine tests require their respective model and worker inputs.

## How it runs

Every role starts at `App/main.swift`.

- **The app.** Drag EngineRouter into Applications in Finder, then open it.
  If macOS runs it from App Translocation or a read-only volume, the window
  explains how to move it and skips registration and Sparkle.
  On first launch it adds the agent using `SMAppService`. It respects
  System Settings → Login Items and remembers **Remove the Agent** until
  you choose **Add the Agent**.
  The window verifies the signed agent’s build and bundle location over XPC.
  If the wrong copy answers or the enabled job fails to respond twice, the app
  unregisters it, registers the current copy and checks the result once.
  If a client holds the stale agent or an unreachable agent has live workers,
  the window waits and retries while open. A failed repair shows **Try Again**.
- **The agent** (`--agent`). launchd starts it when Pico looks up its Mach
  service, `group.com.starlingprotocol.pico.engines`. It serves Pico one
  `ProcessEngine` for each engine the build carries, through
  `EngineRouterRemote`'s `EngineServer` and `EngineListener`, and it takes
  our team's signatures and Pico's App Store and TestFlight builds. It lists the
  engines from the record the build wrote, so listing them loads none. A
  model's engine starts in a process of its own when the model opens.
- **A worker** loads a single native library or runs the Magnitude or
  vMLX executable. Each connection uses pipes. Closing the input releases
  the models and ends the worker. For vMLX the agent translates the wire
  protocol itself and supervises the helper directly, so recovery waits
  for the process holding the model. The standalone `--engine vmlx`
  command runs the same adapter for diagnostics.

After a crash nothing waits for the person: `ProcessEngine` runs a request
that hadn't produced anything again on the model reopened in a new process,
reports one that had as ended only once the process has exited, and stops
opening a model after three crashes in a row. An agent that starts after
another one crashed first waits for that one's engine processes to exit
(`ProcessRecord`), since their models may still hold memory that Pico counts
as taken.

## Model libraries

Expand each installed engine in EngineRouter and choose a checkpoint or a
parent folder. Use **Linked cache** for a second read-only folder containing
symlink targets, such as the Hugging Face cache. A library can contain nested
checkpoints, Hugging Face snapshots and Splash’s hidden `.resolved` assemblies.
The scanner checks metadata, tokenizer files and weights against the engine’s
advertised formats. The worker verifies the checkpoint on first use. Use
**Rescan Libraries** after adding files or switching a snapshot. Removing a
folder forgets the selection and leaves the files in place.

The companion keeps a read-only bookmark for each selection. Its agent gives
a worker the grants for that engine only. Rebuild all helper executables
alongside the app because their private launch protocol now includes those
grants. The sandbox still includes the app group for the Mach service.
These selections provide logical separation within the existing sandbox.

Pico receives an inventory of engine-qualified IDs and display metadata.
The ID stays stable for a given engine and resolved checkpoint path. Moving
the checkpoint gives it a new ID. A refresh drains active requests and
reconnects Pico. The agent wraps token workers in `EngineRouterChat` and
uses native chat where available. The agent reads the template and tokenizer
without loading a second set of weights. Pico retains tool authorization
and execution, conversation state and memory admission.

## Engines

Choose each engine independently with an absolute path on the **EngineRouterApp**
target. Empty settings produce an app without inference workers. Keep all the
listed companion inputs out of Pico Server.

| Engine | Build setting | Staged files |
|---|---|---|
| [mlx-serve](../README.md#building-the-mlx-serve-library) | `MLX_SERVE_LIBRARY` | `libPicoMlxServe.dylib` with `mlx.metallib` and `MLXServe-Licenses/` |
| [TensorFold](../Helpers/TensorFold/README.md) | `TENSORFOLD_LIBRARY` | `libPicoTensorFold.dylib` with `TensorFold-Licenses/` |
| [Magnitude](../Helpers/Magnitude/README.md) | `MAGNITUDE_WORKER` | `enginerouter-magnitude` with `Magnitude-LICENSE.txt` |
| [vMLX](../Helpers/VMLX/) | `VMLX_HELPER` | `enginerouter-vmlx-helper` with both SwiftPM resource bundles, `libswiftCompatibilitySpan.dylib` and `VMLX-Licenses/` |
| [Layr MLXFast](../Helpers/NativeWorker/README.md) | `LAYR_WORKER` | `enginerouter-layr`, Layr's `mlx.metallib`, three resource bundles and `Layr-Licenses/` |
| [Splash](../Helpers/NativeWorker/README.md) | `SPLASH_WORKER` | `enginerouter-splash`, both Splash Metal libraries, two resource bundles and `Splash-Licenses/` |
| [Local Code](../Helpers/LocalCode/README.md) | `LOCAL_CODE_LIBRARY` | `PicoLocalCodeNative.dylib` with `LocalCode-Licenses/` |

The standard companion builds mlx-serve 26.12.4, TensorFold 1.4.3,
Magnitude 0.3.31 and the untagged vmlx-swift revision used by Osaurus
1.0.22. The helper scripts stage the matching notices and resources.
Use Zig 0.17.1 for mlx-serve and 0.17.0 for TensorFold. Set
`ZIG_0171_BIN` and `ZIG_0170_BIN` to the respective directories containing
`zig` in the example below.

Layr and Splash are optional experimental workers. See [building the native
workers](../Helpers/NativeWorker/README.md) for model layouts and ANE behavior.
The standard release check still expects the four engines above.

Local Code is a separate opt-in build setting for development. See the
[licence note](../README.md#licence-note) before distributing a build with
the GPL-3.0 library. Leave that setting empty for the standard build below.

For example, from the EngineRouter checkout on Apple silicon, use a fresh
output directory and the toolchains in the individual build guides. The
project uses automatic signing. Add `-allowProvisioningUpdates` for initial
provisioning when needed.

```sh
out="$(mktemp -d /private/tmp/pico-engines.XXXXXX)"
PATH="$ZIG_0171_BIN:$PATH" bash Helpers/MLXServe/build.sh "$out/mlx-serve"
PATH="$ZIG_0170_BIN:$PATH" bash Helpers/TensorFold/build.sh "$out/tf"
bash Helpers/Magnitude/build.sh "$out/magnitude"
bash Helpers/VMLX/build.sh "$out/vmlx"
xcodebuild -project EngineApp/EngineRouter.xcodeproj -scheme EngineRouterApp \
    -configuration Release -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$out/Derived" -onlyUsePackageVersionsFromResolvedFile \
    MLX_SERVE_LIBRARY="$out/mlx-serve/libPicoMlxServe.dylib" \
    TENSORFOLD_LIBRARY="$out/tf/libPicoTensorFold.dylib" \
    MAGNITUDE_WORKER="$out/magnitude/enginerouter-magnitude" \
    VMLX_HELPER="$out/vmlx/enginerouter-vmlx-helper" LOCAL_CODE_LIBRARY= build
app="$out/Derived/Build/Products/Release/EngineRouter.app"
python3 EngineApp/scripts/check_release_engines.py "$app"
codesign --verify --deep --strict "$app"
plutil -p "$app/Contents/Resources/engines.json"
```

The embed phase removes omitted engines, asks each configured worker for
its descriptor, then signs the helpers with sandbox inheritance. The build
fails if it cannot generate the record. The window and the agent use the
same record, filtered for the running OS. TensorFold requires macOS 26,
mlx-serve and Layr require 26.2, Splash requires 26.4 and an M3 or newer,
and Local Code requires 27. The host targets macOS 15. Test on the target OS
and hardware before distributing a build.

To check a packaged engine without adding a login item, run from the package
root with a checkpoint the signed sandbox can read. Use `tensorfold`, `vmlx`
or `mlx-serve` with compatible MLX weights. For `magnitude`, follow the
[GGUF folder instructions](../Helpers/Magnitude/README.md#prepare-a-local-model).
For `local-code`, the packaged test opens a native checkpoint and counts
chat tokens. The PicoCore companion tests exercise full chat generation.

```sh
TEST_RUNNER_ENGINEROUTER_ENGINE_APP="$app" \
TEST_RUNNER_ENGINEROUTER_ENGINE_APP_ENGINE=tensorfold \
TEST_RUNNER_ENGINEROUTER_ENGINE_APP_MODEL_DIR="/path/to/shared/model" \
xcodebuild -scheme EngineRouter-Package -destination 'platform=macOS,arch=arm64' \
    -only-testing:EngineRouterTests/EngineAppLiveTests test
```

Open the separately installed app once to register its agent. If macOS asks,
enable it in Login Items. In Pico Server, **Settings → Engines** lists each
available engine, its model count and any missing folder access. Open an
engine’s settings from that row, choose folders in EngineRouter, then select the
default in Pico Server under **Settings → Models**. Pico’s downloads and
embeddings stay on MLX. Requests can address any available engine by model ID.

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
It asks subscribed clients to reconnect once idle and exits after its clients
disconnect and their models close. The next connection starts the updated
agent through launchd. For an older agent without this notification,
use **Settings → Engines → Reconnect** in Pico Server after replacing
the app. Older clients may need a restart. Check the connected build number.
A person who only runs the background agent needs to open the app for update
checks. Install the first updater-enabled release manually.

### Check a release candidate

Run these checks from the repository root with Python 3. The second command
also runs inside `prepare-release.sh` before signing the update archive.

```sh
python3 -B EngineApp/scripts/test_release_engines.py
python3 EngineApp/scripts/check_release_engines.py "/path/to/EngineRouter.app"
```

- The standard release carries exactly mlx-serve, TensorFold, Magnitude and
  vMLX. Each must advertise exclusive model use. The check rejects leftover
  Local Code files, stale engine revisions, incorrect version tags,
  missing worker resources and missing or empty files in
  [the notice list](scripts/release-notices.txt). Review the actual notices
  when updating dependencies and update that list and the `RELEASE_SOURCES` pins
  in [the release check](scripts/check_release_engines.py).
- Run the packaged test above for each engine with a compatible checkpoint
  on supported hardware. Confirm Pico Server lists all four on macOS 26.2
  or newer. Check a chat, cancellation, idle unload and reload for each.
  Check that an older OS lists only its supported engines. The host checks
  the architecture of each embedded binary when reading the record. The
  standard arm64 engines require a native Apple silicon process.

### Publish a stable app update

1. Increment the integer build number for each release. Archive the Release
   app with the four standard engine settings, export with Developer ID, notarize and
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
