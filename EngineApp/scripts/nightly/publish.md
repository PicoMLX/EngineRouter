# Publishing EngineRouter nightlies

The nightly app checks the [signed nightly feed](https://github.com/PicoMLX/EngineRouter/releases/download/nightly-feed/appcast.xml).
Downloading a nightly opts that installation into later nightlies. Reinstall a
stable build to leave the channel. This publisher only creates prereleases.
It never updates the stable appcast or promotes a build to stable.

## Signing Mac

Use an isolated signing account with a reviewed copy of these scripts. Keep
release credentials out of the builder, upstream code, repairs and Git.
The signing account needs Xcode signed into the app's team, permission to use
its cloud-managed Developer ID Application certificate, and access to the
Pico app group. The key stays with Apple. Xcode submits to Apple's notary
service using the same account. Automatic signing needs no local certificate
export, password in a script or notarytool profile.

Install the existing EngineRouter Sparkle signing key in the signing user's
login Keychain under `com.starlingprotocol.enginerouter`. Use the `generate_keys`
and `sign_update` binaries from Sparkle 2.10.1's SwiftPM archive. The cloud
publisher checks each binary against its pinned hash before accessing Keychain.
Authorize `/opt/homebrew/bin/gh` for `PicoMLX/EngineRouter` with release access.
The `nightly-feed` prerelease must allow replacing its appcast asset.

Use a private directory owned by the signer. Keep the signed-in account
logged in for its LaunchAgent and confirm noninteractive Keychain access.
Stage only the publication scripts from a reviewed commit already on GitHub
`main`. From the review checkout, run the following as the signing user.

```sh
umask 077
STATE="$HOME/Library/Application Support/EngineRouter/Signing"
COMMIT=$(git rev-parse HEAD)
mkdir -p "$STATE/runtime/$COMMIT"
git archive "$COMMIT" EngineApp/scripts | tar -xf - -C "$STATE/runtime/$COMMIT"
SCRIPTS="$STATE/runtime/$COMMIT/EngineApp/scripts/nightly"
```

Create `$STATE/publication.json` with mode `0600` and an absolute, trusted
path. Leave it disabled until ready to test with no LaunchAgent running.

```json
{
  "enabled": false,
  "signingStyle": "automatic",
  "sparkleTools": "/absolute/path/to/Sparkle/bin"
}
```

Set `enabled` to `true` and run the checks. The probe signs and verifies a
throwaway Sparkle file. Neither check submits to Apple or writes to GitHub.
Only an actual export can verify cloud signing access and notarization.

```sh
python3 -B "$SCRIPTS/publish.py" --state "$STATE" --commit "$COMMIT" --check
python3 -B "$SCRIPTS/publish.py" --state "$STATE" --commit "$COMMIT" --probe </dev/null
```

Manual signing remains available with `"signingStyle": "manual"` (the legacy
default). Also provide `signingIdentity` (Developer ID Application certificate
SHA-1), `provisioningProfile` (absolute path for the app and group), and
`notaryProfile` (the name of a stored notarytool Keychain profile). Keep the
private key and notary credentials in Keychain.

## Unattended transfer between accounts

1. Set up a private shared inbox. The builder owns it. Give only the signer
   additional read and directory traversal access, with an inheritable ACL
   for files and subdirectories. Verify as the signer that a newly created
   receipt and nested executable are readable and the inbox is not writable.
   Keep both accounts' state directories private. The builder remains trusted
   to validate releases. The signer never executes candidate code.
2. On the builder, write `{"path":"/absolute/path/to/inbox"}` to
   `$BUILDER_STATE/signing-inbox.json`. Leave `publication.json` absent there.
   The [builder](README.md) transfers only a complete, verified archive and
   its public receipt. It reports `queued`. An unconfigured builder reports
   `disabled`. For a migration, preserve each account's last published build
   in `published.json` and transfer only subsequent builds.
3. On the signer, set `INBOX` to its absolute path. Run the following once,
   using the same reviewed commit as the builder. The signer checks every
   ten minutes and processes new complete batches in build order.

```sh
LABEL=com.starlingprotocol.enginerouter.publisher
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
mkdir -p "$HOME/Library/LaunchAgents"
python3 -B "$SCRIPTS/handoff.py" --state "$STATE" --inbox "$INBOX" \
  --commit "$COMMIT" --plist > "$PLIST"
plutil -lint "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST"
```

Monitor `publisher.log`, `publisher.err`, and `publisher-error.txt` under the
signing state. Drain pending batches before switching pinned commits. Stop
the prior signer with `launchctl bootout "gui/$(id -u)/$LABEL"` while idle,
then stage and install the new reviewed commit. A different commit or an
unreadable batch stops the queue for inspection.

For a manually transferred archive, point `OUT` at the verified directory
containing `EngineRouter.xcarchive` and `verified.json`. Confirm the verification
receipt against the trusted build logs before publishing.

```sh
python3 -B "$SCRIPTS/publish.py" --state "$STATE" --out "$OUT" \
  --commit "$COMMIT" --version "$VERSION" --build "$BUILD"
```

The original in-process launch option still works by installing
`publication.json` directly in the builder state instead of configuring an
inbox. It shares account access with build and test code. Use separate
accounts for credential isolation.

## Verification and recovery

- The publisher checks provenance, app hash, signatures, engine metadata,
  resource links, privacy and feed before signing. It requires Apple's
  acceptance, stapling and Gatekeeper validation. It extracts the ZIP and
  checks the app again before signing the ZIP and appcast with Sparkle.
- Cloud jobs persist under `publication-jobs/nightly-<version>-<build>`.
  A retry polls the existing Apple submission and reuses verified assets.
  Inspect `cloud/submit.log`, `cloud/finish.log` and the archive's
  `Submissions/*/notarization-log.json` on failure. If Apple rejected the
  app, fix and revalidate it. If an upload was interrupted, confirm it
  never reached Apple before moving the cloud folder aside to submit again.
- Every upload checks the public ZIP, manifest and signed appcast against
  local hashes before updating the feed. Retrying an interrupted upload
  requires the same commit, receipt, signatures and byte-identical public
  assets. A conflicting tag, draft, newer build or unexpected release stops
  the job. Reconcile a partial draft on GitHub before retrying.
- Keep the job directory until the public feed is verified. To repair a
  missing feed, use only the newest verified prerelease's signed appcast
  after checking its ZIP against `archiveSHA256` in `verified.json`.
  [Stable releases](../../README.md#publish-a-stable-app-update) remain separate.
