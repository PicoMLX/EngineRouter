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

Install from a clean, dedicated EngineRouter worktree under
`~/.codex/worktrees/`. Choose a persistent directory outside the worktree for
the scheduler state. Omitting `--state` keeps the old `.build/Nightly` location
and requires retaining that worktree.

Use an isolated build account with Xcode, Metal tools and Apple Development
signing for the Pico app group. The wrapper restricts Zig, Rust and worker checks. The vMLX build uses
Xcode's SwiftPM manifest sandbox with a temporary home directory. Xcode
and its tests still execute candidate code as the build user.
Keep production signing credentials on a separate account.

Create a private directory owned by the build user. For example, run
these commands in the reviewed worktree.

```sh
STATE="$HOME/Library/Application Support/EngineRouter/Nightly"
mkdir -p -m 700 "$STATE"
SCRIPTS="$PWD/EngineApp/scripts/nightly"
COMMIT=$(git rev-parse HEAD)
```

Stage the following verified inputs before the first run. Keep these files
in the state directory so they survive removal of the source worktree.

- `$STATE/baseline/{mlx-serve,tensorfold,magnitude,vmlx}` each contains the
  [corresponding staged files](../../README.md) for the reviewed source pins.
- Place the complete Zig distributions under `$STATE/tools/0.17.0` and
  `$STATE/tools/0.17.1`, and the Rust toolchain under `$STATE/tools/rust`
  with `bin/cargo` and `bin/rustc`. The tested Rust version is 1.91.1.
- Use local checkpoints in `$STATE/models/MiMo-V2.6-Distill-Qwen-9B-OptiQ-4bit`
  and `$STATE/models/LFM2 350M` with the latter GGUF named `model.gguf`.
  Only a temporary test copy of the signed app includes these models.

```sh
python3 -B -m unittest discover -s "$SCRIPTS"
python3 -B "$SCRIPTS/install.py" --state "$STATE" --prepare
ENTRY="$STATE/runtime/$COMMIT/EngineApp/scripts/nightly/nightly.py"
(cd "$STATE/source.git" && python3 -B "$ENTRY" --state "$STATE" --commit "$COMMIT" --check)
(cd "$STATE/source.git" && python3 -B "$ENTRY" --state "$STATE" --commit "$COMMIT" --bootstrap)
python3 -B "$SCRIPTS/install.py" --state "$STATE"
```

The installer copies reviewed Git objects into the private bare repository
`$STATE/source.git` and stages the corresponding runtime. The LaunchAgent
uses this repository as its working directory for source archives, comparisons
and repair proposals. It has no remote or dependency on the installer's
checkout. Reinstall from a clean worktree when adopting a new reviewed commit.
Refresh matching native baseline files and bootstrap again if helper sources
changed. Avoid pulling new code into the scheduler automatically.

### Migrate an existing builder

Use a fresh private destination and keep the existing installation intact until
the new one has been verified. While the old job is idle, stage the tools,
models and reviewed baseline as above. Copy the existing `counter.json`,
`published.json` and `quarantine.json` when present, the relative `good` link
and the corresponding `runs/<build>/` tree including its inputs, archive and
`out/verified.json`. Preserve the layout and symlinks. Keep release credentials
and signing configuration on the signing account. Do not copy the old
LaunchAgent or a stale runtime.

Set `OLD_STATE` to the absolute path of the old state directory. Use
`--previous-state` only for this transition. Run these commands in the new
reviewed worktree with `STATE`, `SCRIPTS` and `COMMIT` set as above. The
TensorFold and Magnitude helper changes require a fresh baseline and
`--bootstrap`. When migrating an unchanged build use `--check` instead to
preserve the current build number.

```sh
python3 -B "$SCRIPTS/install.py" --state "$STATE" --previous-state "$OLD_STATE" --prepare
ENTRY="$STATE/runtime/$COMMIT/EngineApp/scripts/nightly/nightly.py"
(cd "$STATE/source.git" && python3 -B "$ENTRY" --state "$STATE" --commit "$COMMIT" --bootstrap)
python3 -B "$SCRIPTS/install.py" --state "$STATE" --previous-state "$OLD_STATE"
```

The installer locks both locations, checks the prior agent identity and refuses
a stale build ledger. If the old job advanced, refresh the copy before retrying.
Check the installed service's working directory and a successful run before
retiring any checkout. The installer leaves the old state on disk.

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

The scheduler records the reserved number in `attemptedBuild` even when
`build` still points to the last verified release. Before running a candidate,
it checks the staged payload with the release privacy policy. The archive and
export are checked independently.

Errors or held releases leave a private `attention.json` alongside the status.
It records when the issue began and how many consecutive runs need attention.
The local notification adds a sound from the second run. A failed notification
command is recorded in both files and in `error.log`. macOS may silence a
successful command. A clean run clears the alert. A poll with `--check` leaves
it alone. A repair stopped by the Codex usage limit stays quarantined for review.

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
