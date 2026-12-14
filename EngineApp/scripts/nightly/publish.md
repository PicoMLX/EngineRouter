# Publishing an EngineRouter nightly

The normal Xcode target reads the stable appcast. Only the nightly archive
points at the [nightly feed](https://github.com/PicoMLX/EngineRouter/releases/download/nightly-feed/appcast.xml).
Installing a nightly from GitHub opts that installation into future nightlies.
Reinstall a stable build to switch back. No stable feed changes, Git pushes or
stable releases are made by the publisher.

## Configure the release Mac

Leave publication disabled while evaluating the pipeline. Enable it on a
trusted, dedicated signing account with reviewed release scripts. Keep
Developer ID credentials and publishing access away from upstream builds,
untrusted checkouts and automated repairs. Separate processes under one macOS
user do not provide credential isolation. For an isolated signing account,
transfer the verified archive and receipt to that account and run the
publisher there. Confirm the receipt against the trusted validation output.

1. Install the team's **Developer ID Application** identity and matching
   Developer ID provisioning profile for `com.starlingprotocol.enginerouter`
   and `group.com.starlingprotocol.pico`. Find the certificate SHA-1 with
   `security find-identity -v -p codesigning`.
2. Store a notary profile in that user's Keychain with
   `xcrun notarytool store-credentials EngineRouterNightly`. Install the
   existing Sparkle signing key under `com.starlingprotocol.enginerouter` and
   an independently verified copy of the pinned Sparkle tools. Confirm
   noninteractive access for the signing user. Do not export keys into JSON.
3. Configure `/opt/homebrew/bin/gh` for GitHub.com as the signing user with
   release access to PicoMLX/EngineRouter. Nightly updates require a mutable
   `nightly-feed` prerelease asset. Confirm the repository allows this. The
   tested base commit must have landed on GitHub `main`. The release tag points
   to that commit. Its `verified.json` asset records the exact engine pins
   applied on top of it, including any last-known-good fallbacks.
4. Create `publication.json` under the signing user's private state directory.
   Use mode `0600` and absolute, trusted paths. This example is disabled.

```json
{
  "enabled": false,
  "signingIdentity": "REPLACE_WITH_CERTIFICATE_SHA1",
  "provisioningProfile": "/path/to/installed/EngineRouter.provisionprofile",
  "notaryProfile": "EngineRouterNightly",
  "sparkleTools": "/path/to/trusted/Sparkle/bin"
}
```

Set `enabled` to `true` only after verifying these prerequisites. Use
`--check` to test the configuration without signing or uploading. For a
manually transferred build, set `STATE` to the signing state directory and
`OUT` to the run output containing `EngineRouter.xcarchive` and `verified.json`.
Use the exact commit, version and build from that verification receipt.

```sh
python3 -B EngineApp/scripts/nightly/publish.py --state "$STATE" --commit "$COMMIT" --check
python3 -B EngineApp/scripts/nightly/publish.py --state "$STATE" --out "$OUT" \
  --commit "$COMMIT" --version "$VERSION" --build "$BUILD"
```

The publisher verifies the model-free archive hash, app identity, embedded
versions, notices and nightly feed. It exports the tested Xcode archive using
manual Developer ID signing. It submits the ZIP to Apple, requires acceptance,
staples the ticket, verifies Gatekeeper, then builds and signs a new ZIP and
Sparkle feed. It never executes the candidate or rebuilds source code.
A successful `--check` cannot validate the actual export or Apple review.

## Recovery

- A failed notary submission blocks publication. Inspect the returned submission
  ID with `xcrun notarytool log ID --keychain-profile EngineRouterNightly`.
- Inspect any interrupted upload in GitHub Releases before retrying. A duplicate
  tag, draft or a higher released build stops the publisher. Run a single
  publisher at a time.
- The feed changes only after the public ZIP download matches the local ZIP.
  Each `nightly-<version>-<build>` prerelease also carries its signed
  `appcast.xml`. If replacing the mutable feed asset fails, verify the ZIP
  against `archiveSHA256`, verify the feed and archive with Sparkle, then
  restore the newest verified `appcast.xml` on the `nightly-feed` prerelease.
  Keep the stable appcast unchanged. Stable promotion remains a separate,
  reviewed [release procedure](../../README.md#publish-a-stable-app-update).
