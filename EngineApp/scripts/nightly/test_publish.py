"""Publication tests require no credentials, signing or network."""
import json
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parent))
import publish as p


class PublicationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.out = Path(temp.name)
        self.archive = self.out / "EngineRouter.xcarchive"
        self.app = self.archive / "Products/Applications/EngineRouter.app"
        contents = self.app / "Contents"
        contents.mkdir(parents=True)
        metadata = {"ApplicationProperties": {"ApplicationPath": "Applications/EngineRouter.app"}}
        (self.archive / "Info.plist").write_bytes(plistlib.dumps(metadata))
        self.info = {"CFBundleIdentifier": p.BUNDLE, "CFBundleVersion": "43",
                     "CFBundleShortVersionString": "0.2.0", "SUFeedURL": p.FEED_URL,
                     "SUPublicEDKey": p.KEY, "LSMinimumSystemVersion": "15.0"}
        self.plist = contents / "Info.plist"
        self.plist.write_bytes(plistlib.dumps(self.info))
        self.record = {"build": 43, "version": "0.2.0", "commit": "a" * 40, "appHash": p.app_hash(self.app),
                       "pins": {n: {"revision": "b" * 40, "version": "1.2.3", "tag": "v1.2.3"}
                                for n in p.policy.ENGINES}}
        self.record["pins"]["magnitude"]["tag"] = "@magnitudedev/cli@1.2.3"
        self.record["pins"]["magnitude"]["sha256"] = "7" * 64
        self.record["pins"]["vmlx"]["tag"] = "1.2.3"
        self.record["pins"]["vmlx"]["osaurus"] = "c" * 40
        self.tag = "nightly-0.2.0-43"
        self.asset = self.out / "EngineRouter-nightly-0.2.0-43.zip"
        self.asset.write_bytes(b"tested")
        self.feed = self.out / "appcast.xml"
        self.feed.write_bytes(b"<rss/>")

    @patch.object(p, "run")
    def test_publication_is_opt_in(self, run):
        path = self.out / "publication.json"
        with self.assertRaisesRegex(ValueError, "disabled"):
            p.configuration(self.out)
        path.write_text('{"enabled":false}')
        path.chmod(0o600)
        with self.assertRaisesRegex(ValueError, "disabled"):
            p.configuration(self.out)
        path.chmod(0o644)
        with self.assertRaisesRegex(ValueError, "0600"):
            p.configuration(self.out)
        run.assert_not_called()

    @patch.object(p, "run")
    def test_signing_profile_must_match_certificate_app_and_group(self, run):
        cert = b"test certificate"
        identity = p.hashlib.sha1(cert).hexdigest().upper()
        config = {"enabled": True, "signingIdentity": identity,
                  "provisioningProfile": "/profile", "sparkleTools": str(self.out),
                  "notaryProfile": "test-profile"}
        (self.out / "sign_update").touch(mode=0o700)
        path = self.out / "publication.json"
        path.write_text(json.dumps(config))
        path.chmod(0o600)
        profile = {"UUID": "profile-id", "ExpirationDate": p.datetime.datetime(2099, 1, 1),
                   "DeveloperCertificates": [cert], "ProvisionsAllDevices": True,
                   "Entitlements": {"com.apple.application-identifier": f"{p.TEAM}.{p.BUNDLE}",
                                    "com.apple.security.application-groups": ["group.com.starlingprotocol.pico"]}}
        found = f'{identity} "Developer ID Application: Test ({p.TEAM})"'.encode()
        run.side_effect = [found, plistlib.dumps(profile), p.KEY.encode(), b"{}"]
        _, options = p.configuration(self.out)
        self.assertEqual(options["method"], "developer-id")
        self.assertEqual(options["provisioningProfiles"], {p.BUNDLE: "profile-id"})
        self.assertEqual(run.call_args.args[:3], ("xcrun", "notarytool", "history"))
        profile["Entitlements"]["com.apple.security.application-groups"] = []
        run.side_effect = [found, plistlib.dumps(profile)]
        with self.assertRaisesRegex(ValueError, "profile"):
            p.configuration(self.out)

    def test_only_tested_versions_and_public_fields(self):
        path = self.out / "verified.json"
        self.record["pins"]["magnitude"]["private"] = "/Users/test"
        path.write_text(json.dumps({**self.record, "state": "/private/tmp"}))
        public = p.receipt(self.out, "a" * 40, "0.2.0", 43)
        self.assertNotIn("private", json.dumps(public))
        self.assertEqual(public["pins"]["magnitude"]["sha256"], "7" * 64)
        self.assertEqual(public["pins"]["vmlx"]["osaurus"], "c" * 40)
        with self.assertRaisesRegex(ValueError, "receipt"):
            p.receipt(self.out, "a" * 40, "0.2.0", 44)
        del self.record["pins"]["magnitude"]
        path.write_text(json.dumps(self.record))
        with self.assertRaisesRegex(ValueError, "four"):
            p.receipt(self.out, "a" * 40, "0.2.0", 43)

    @patch.object(p, "run")
    def test_modified_archive_models_or_stable_feed_rejected(self, run):
        self.plist.write_bytes(plistlib.dumps({**self.info, "SUFeedURL": "stable"}))
        with self.assertRaisesRegex(ValueError, "changed"):
            p.validate_app(self.app, self.record)
        self.record["appHash"] = p.app_hash(self.app)
        with self.assertRaisesRegex(ValueError, "SUFeedURL"):
            p.validate_app(self.app, self.record)
        (self.app / "weights.gguf").touch()
        with self.assertRaisesRegex(ValueError, "model"):
            p.app_hash(self.app)

    @patch.object(p, "api")
    def test_remote_rejects_unmerged_and_nonmonotonic_builds(self, api):
        api.side_effect = ["true", "diverged"]
        with self.assertRaisesRegex(ValueError, "GitHub main"):
            p.remote("a" * 40, 43)
        for tag in ("app-0.2.0-43", "nightly-0.2.0-44"):
            api.side_effect = ["true", "ahead", json.dumps({"tag_name": tag})]
            with self.assertRaisesRegex(ValueError, "superseded"):
                p.remote("a" * 40, 43)
        api.side_effect = ["true", "identical", '{"tag_name":"nightly-feed","prerelease":false}']
        with self.assertRaisesRegex(ValueError, "prerelease"):
            p.remote("a" * 40, 43)

    @patch.object(p, "validate_app", return_value="15.0")
    @patch.object(p, "run", return_value=b'{"status":"Invalid","id":"submission"}')
    def test_notary_rejection_stops_before_stapling(self, run, validate):
        with self.assertRaisesRegex(ValueError, "Notarization failed"):
            p.export(self.out, self.archive, self.record, {}, "profile")
        self.assertEqual(run.call_args.args[:3], ("xcrun", "notarytool", "submit"))
        self.assertEqual(validate.call_count, 2)

    @patch.object(p, "run", return_value=b"sig")
    def test_feed_has_exact_archive_and_signature(self, run):
        path = p.make_feed(self.out, self.tag, self.asset, "15.0", self.record)
        item = ET.parse(path).find("channel/item")
        self.assertEqual(item.findtext(f"{{{p.SPARKLE}}}version"), "43")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get(f"{{{p.SPARKLE}}}edSignature"), "sig")
        self.assertEqual(enclosure.get("url"), f"{p.BASE}/{self.tag}/{self.asset.name}")
        self.assertEqual(enclosure.get("length"), "6")
        self.assertEqual(run.call_args.args[-2:], ("--verify", path))

    @patch.object(p, "run", return_value=b"")
    def test_privacy_and_metadata(self, run):
        helper = self.app / "helper"
        for data in (b"/Users/example/file", b"Apple Development: Test", b"-----BEGIN PRIVATE KEY-----"):
            helper.write_bytes(data)
            with self.assertRaises(ValueError):
                p.check_privacy(self.app, True)
        helper.write_bytes(b"-----BEGIN EC PRIVATE KEY-----")
        with self.assertRaisesRegex(ValueError, "Private key"):
            p.check_privacy(self.app, False)
        helper.write_bytes(b"normal")
        run.return_value = b"helper: com.apple.cs.CodeSignature\n"
        with self.assertRaisesRegex(ValueError, "metadata"):
            p.check_privacy(self.app, False)

    @patch.object(p, "run")
    def test_cloud_configuration_checks_tools_without_manual_credentials(self, run):
        path = self.out / "publication.json"
        path.write_text(json.dumps(dict(enabled=True, signingStyle="automatic", sparkleTools=str(self.out))))
        path.chmod(0o600)
        for name in p.SPARKLE_TOOLS:
            (self.out / name).touch(mode=0o700)
        with self.assertRaisesRegex(ValueError, "Sparkle executable"):
            p.configuration(self.out)
        run.assert_not_called()
        run.return_value = p.KEY.encode()
        with patch.object(p, "file_hash", side_effect=lambda f: p.SPARKLE_TOOLS[f.name]):
            _, options = p.configuration(self.out)
        self.assertIsNone(options)
        self.assertEqual(run.call_count, 1)
        self.assertEqual(run.call_args.args[-1], "-p")

    @patch.object(p, "run", return_value=b"signature")
    def test_reuse_only_a_matching_staged_release(self, run):
        ready = self.out / "release"
        ready.mkdir()
        asset = ready / self.asset.name
        asset.write_bytes(b"staged")
        manifest = dict(**self.record, archiveSHA256=p.file_hash(asset))
        (ready / "verified.json").write_text(json.dumps(manifest))
        p.make_feed(self.out, self.tag, asset, "15.0", self.record)
        args = (self.out, self.archive, self.record, self.tag, {"sparkleTools": str(self.out)}, None)
        with patch("cloud_sign.export") as export:
            self.assertEqual(p.prepare(*args)[0], asset)
            asset.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "Staged release"):
                p.prepare(*args)
            export.assert_not_called()

    @patch.object(p, "remote", return_value=False)
    @patch.object(p, "api", return_value="a" * 40)
    @patch.object(p, "run")
    def test_only_prereleases_and_verify_before_feed_update(self, run, api, remote):
        (self.out / "verified.json").write_bytes(b"receipt")

        def download(*args):
            if args[0] == "curl":
                source = self.out / args[-1].split("/")[-1]
                args[-2].write_bytes(source.read_bytes())

        run.side_effect = download
        p.upload(self.tag, self.asset, self.feed, self.record)
        creates = [c.args for c in run.call_args_list if c.args[0] == p.GH]
        self.assertEqual([c[3] for c in creates], [self.tag, p.FEED_TAG])
        for cmd in creates:
            self.assertIn("--prerelease", cmd)
            self.assertIn("--latest=false", cmd)
            self.assertIn(self.record["commit"], cmd)
        run.reset_mock()
        remote.return_value = True
        p.upload(self.tag, self.asset, self.feed, self.record, resume=True)
        writes = [c.args for c in run.call_args_list if c.args[0] == p.GH]
        self.assertEqual(len(writes), 1)
        self.assertEqual(writes[0][2:4], ("upload", p.FEED_TAG))
        run.reset_mock()
        run.side_effect = lambda *args: args[-2].write_bytes(b"bad") if args[0] == "curl" else None
        with self.assertRaisesRegex(ValueError, "integrity"):
            p.upload(self.tag, self.asset, self.feed, self.record, resume=True)
        self.assertFalse(any(c.args[0] == p.GH for c in run.call_args_list))
        api.return_value = "f" * 40
        with self.assertRaisesRegex(ValueError, "different commit"):
            p.upload(self.tag, self.asset, self.feed, self.record, resume=True)

    def test_zip_metadata_is_inspected_before_signing(self):
        import zipfile
        with zipfile.ZipFile(self.asset, "w") as archive:
            archive.writestr("__MACOSX/EngineRouter.app/._Info.plist", b"path=/Users/example/file")
        with self.assertRaisesRegex(ValueError, "Private metadata"):
            p.check_zip(self.asset)

    def test_isolated_handoff(self):
        import handoff
        (self.out / "verified.json").write_text(json.dumps(self.record))
        inbox = self.out / "inbox"
        inbox.mkdir()
        with patch.object(p, "validate_app"):
            handoff.enqueue(inbox, self.out, self.record)
            handoff.enqueue(inbox, self.out, self.record)
        self.assertEqual(sorted(f.name for f in (inbox / "43").iterdir()),
                         ["EngineRouter.xcarchive", "verified.json"])
        state = self.out / "private"
        state.mkdir(mode=0o700)
        with self.assertRaisesRegex(ValueError, "separate signing account"):
            handoff.consume(state, inbox, self.record["commit"])
        with patch.object(handoff, "check_accounts"), patch.object(p, "configuration", return_value=({}, None)), \
                patch.object(p, "publish") as publish:
            with self.assertRaisesRegex(ValueError, "receipt"):
                handoff.consume(state, inbox, "e" * 40)
            publish.side_effect = ValueError("interrupted")
            with self.assertRaisesRegex(ValueError, "interrupted"):
                handoff.consume(state, inbox, self.record["commit"])
            self.assertFalse((state / "published.json").exists())
            publish.side_effect = None
            handoff.consume(state, inbox, self.record["commit"])
            handoff.consume(state, inbox, self.record["commit"])
            self.assertEqual(publish.call_count, 2)
            self.assertEqual(json.loads((state / "published.json").read_bytes()), 43)


if __name__ == "__main__":
    unittest.main()
