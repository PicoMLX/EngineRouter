# EngineRouter nightlies on Apple silicon

The per-user LaunchAgent checks GitHub at **02:00 local time** while the user is
logged in. Keep the Studio connected to power and the network. A sleeping Mac
can run a missed job on wake. The job has no dependency on an open ChatGPT
window. A file lock prevents overlapping builds.

| Source | Eligible release |
| --- | --- |
| ddalcu/mlx-serve | Stable `vYY.M.N` tag |
| ashhart/TensorFold | Stable `vX.Y.Z` library, excluding app releases |
| magnitudedev/magnitude | Stable `@magnitudedev/cli@X.Y.Z` |
| osaurus-ai/osaurus | The vmlx-swift revision in the stable release's SwiftPM lockfile |

The job reads public releases without credentials. It rejects a moved current
tag, ignores older releases, and does nothing when all four engine revisions
match. The Pico MLX integration, Local Code, normal checkout and installed app
stay untouched. The Mac tests each change against the other three known-good
engines, then tests the combined bundle and all four real inference paths.
A failed final validation leaves the previous bundle in place.

A changed set reserves the next local integer build number. The initial run
uses the project marketing version. Each subsequent successful build advances
the patch version unless the project already sets a higher version. Failed
attempts may leave gaps in build numbers. Use one publishing Studio. Keep
`counter.json` and the accepted manifest when migrating it. The publisher also
checks already published build numbers.

## Installation

Run from a clean, dedicated, hidden EngineRouter worktree. Keep this worktree
and its ignored `.build/Nightly` directory while the agent is installed.
Use an isolated build account with Xcode, Metal tools and Apple Development
signing for the Pico app group. The wrapper restricts Zig, Rust and worker checks. The vMLX build uses
Xcode's SwiftPM manifest sandbox with a temporary home directory. Xcode
and its tests still execute candidate code as the build user.
Keep production signing credentials on a separate account.

Set `STATE="$PWD/.build/Nightly"` and create it with mode 0700. Stage the
following verified inputs before the first run.

- `$STATE/baseline/{mlx-serve,tensorfold,magnitude,vmlx}` each contains the
  [corresponding staged files](../../README.md) for the reviewed source pins.
- Place the complete Zig distributions under `$STATE/tools/0.17.0` and
  `$STATE/tools/0.17.1`, and the Rust toolchain under `$STATE/tools/rust`
  with `bin/cargo` and `bin/rustc`. The tested Rust version is 1.91.1.
- Use local checkpoints in `$STATE/models/MiMo-V2.6-Distill-Qwen-9B-OptiQ-4bit`
  and `$STATE/models/LFM2 350M` with the latter GGUF named `model.gguf`.
  Only a temporary test copy of the signed app includes these models.

```sh
STATE="$PWD/.build/Nightly"
SCRIPTS=EngineApp/scripts/nightly
COMMIT=$(git rev-parse HEAD)
python3 -B -m unittest discover -s "$SCRIPTS"
python3 -B "$SCRIPTS/install.py" --prepare
python3 -B "$SCRIPTS/nightly.py" --state "$STATE" --commit "$COMMIT" --check
python3 -B "$SCRIPTS/nightly.py" --state "$STATE" --commit "$COMMIT" --bootstrap
python3 -B "$SCRIPTS/install.py"
```

The installer pins a local source snapshot to a specific reviewed commit.
Reinstall after adopting reviewed code changes. Refresh matching native
baseline files and bootstrap again if helper sources changed. Avoid pulling
new code into the scheduler automatically.

## Operation

```sh
SERVICE="gui/$(id -u)/com.starlingprotocol.enginerouter.nightly"
launchctl print "$SERVICE"
launchctl kickstart "$SERVICE"
cat "$STATE/status.json"
```

`status.json` shows the last check, release pins, errors, and publication
status. See `launch.log`, `error.log` and `runs/<build>/` for details. The
`good` symlink changes atomically following successful validation.
`good/../out/verified.json` records all pins and the tested app digest.
Keep sufficient space for Xcode intermediates and retained archives.

A failed engine gets one clean retry. Two matching build or runtime failures
quarantine that revision for the installed commit in `quarantine.json`. The
other engines can still advance. A newer release or reviewed fix on a new
commit gets a fresh attempt. Network and signing outages are retried on a
subsequent run. A new quarantine can trigger a [Codex repair proposal](repair.md).
[Publication](publish.md) is disabled until separately configured. The nightly
feed is opt-in. A stable release always requires deliberate promotion.

To disable the agent, use `launchctl bootout "$SERVICE"` once it is idle and
move `~/Library/LaunchAgents/com.starlingprotocol.enginerouter.nightly.plist`
out of LaunchAgents before the next login. Preserve the last passing archive,
the receipt, and the version ledger before retiring the worktree.
