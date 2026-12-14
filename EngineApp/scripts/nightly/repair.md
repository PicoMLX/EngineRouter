# Nightly adapter repairs

The scheduler can request a Codex proposal when a new engine revision fails repeatedly.
It keeps the previous working engine. A proposed fix must pass the same targeted
build, live inference and packaging checks as an engine update. Even a passing
proposal stays out of the release until a maintainer reviews and merges the change
and the nightly builder adopts the reviewed commit.

## Local setup

Use a dedicated macOS build account for untrusted engine code and proposed
adapters. Keep distribution keys on a separate signing account. A read-only
Codex session limits the proposal step. Compiling and testing a proposal still
executes new code on the builder.

From the EngineRouter worktree, check the local Codex login and CLI capabilities
without submitting a prompt.

```sh
STATE="$PWD/.build/Nightly"
/usr/bin/python3 -B EngineApp/scripts/nightly/repair.py --state "$STATE" --check
```

The scheduler uses the account's Codex login. A request sends the engine name,
revision, selected adapter source files and up to 24 filtered diagnostic lines
to Codex. Filtering cannot guarantee that logs contain no sensitive text.
To disable these requests, create `$STATE/disable-repair`. Remove that marker
to resume repairs.

The model returns exact text replacements. The helper rejects edits outside
the named engine's existing adapter files and independently checks the pin
changes against a fresh archive of the trusted commit. By default, the job stops
after saving the proposed patch. On an isolated build account, create
`$STATE/repair-validation.enabled` to run the proposal. It tests the result with
the other three baseline engines in a temporary directory. Test-only build
numbers never advance the release counter.

Inspect `$STATE/repairs/<engine>-*/` for the Codex log, proposal and validation
log. Only successful validations produce `validated.patch`. Review that patch
before applying it in a task worktree based on the tested commit.

## Optional repair pull requests

Automatic PR creation defaults to off. Enable it only for a trusted installation
whose exact baseline commit is on GitHub as the tip of `main`. The builder's
`gh` login needs write access to repository contents and pull requests. Use a
dedicated account limited to `PicoMLX/EngineRouter` and protect `main` with
required review.

```sh
(umask 077 && set -C && printf '%s\n' PicoMLX/EngineRouter > "$STATE/repair-pr.enabled")
```

The authorization file must be a regular file owned by the builder with mode
`0600`. Remove it to disable PR creation. Upon successful validation the helper
creates a new `codex/repair-…` branch and a non-draft PR from the tested source
changes. It saves the URL in `pr.txt`. A stale base, existing branch or API
failure leaves the local validated patch available for review. No release
credentials are needed to create a PR.
