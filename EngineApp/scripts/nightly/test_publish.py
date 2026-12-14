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

    @patch.object(p, "run")
    def test_only_prereleases_and_verify_before_feed_update(self, run):
        def download(*args):
            if args[0] == "curl":
                source = self.feed if args[-1] == p.FEED_URL else self.asset
                args[-2].write_bytes(source.read_bytes())

        run.side_effect = download
        p.upload(self.tag, self.asset, self.feed, self.record, False)
        self.assertEqual(run.call_count, 4)
        for call in run.call_args_list[::2]:
            self.assertIn("--prerelease", call.args)
            self.assertIn("--latest=false", call.args)
            self.assertIn(self.record["commit"], call.args)
        run.reset_mock()
        run.side_effect = lambda *args: args[-2].touch() if args[0] == "curl" else None
        (self.out / "download.zip").write_bytes(b"corrupt")
        with self.assertRaisesRegex(ValueError, "integrity"):
            p.upload(self.tag, self.asset, self.feed, self.record, True)
        self.assertEqual(run.call_count, 2)


if __name__ == "__main__":
    unittest.main()
