"""Exercise Xcode's submission state without signing, accessing Keychain or uploading."""

import datetime
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import cloud_sign as cloud
import publish as p


class CloudSigningTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.job = root / "job"
        self.job.mkdir()
        self.archive = root / "EngineRouter.xcarchive"
        self.app = self.archive / cloud.APP
        self.app.mkdir(parents=True)
        info = {"ApplicationProperties": {"ApplicationPath": "Applications/EngineRouter.app"}}
        (self.archive / "Info.plist").write_bytes(plistlib.dumps(info))
        self.record = {"build": 7, "appHash": p.app_hash(self.app)}
        self.calls = []

    def xcode(self, command, **kwargs):
        self.calls.append(command[1])
        self.assertEqual(command[0], "/usr/bin/xcodebuild")
        self.assertIn("-allowProvisioningUpdates", command)
        self.assertNotIn("DEVELOPER_DIR", kwargs["env"])
        archive = command[command.index("-archivePath") + 1]
        self.assertNotEqual(archive, self.archive)
        self.assertTrue((archive / cloud.APP).is_dir())
        if command[1] == "-exportArchive":
            options = plistlib.loads(command[command.index("-exportOptionsPlist") + 1].read_bytes())
            self.assertEqual(options["teamID"], p.TEAM)
            self.assertEqual(options["method"], "developer-id")
            self.assertEqual(options["destination"], "upload")
            self.assertEqual(options["signingStyle"], "automatic")
            self.assertFalse(options["manageAppVersionAndBuildNumber"])
            self.assertFalse(options["uploadSymbols"])
        else:
            self.assertEqual(command[1], "-exportNotarizedApp")
            dest = command[command.index("-exportPath") + 1]
            if len(self.calls) == 2:
                kwargs["stdout"].write(b'Archive is processing and not ready for distribution.')
                return subprocess.CompletedProcess(command, 65)
            report = archive / "Submissions/abc/notarization-log.json"
            report.parent.mkdir(parents=True)
            report.write_text(json.dumps({"status": "Accepted"}))
            (dest / "EngineRouter.app").mkdir(parents=True)
        return subprocess.CompletedProcess(command, 0)

    @patch.object(cloud, "verify", return_value="15.0")
    @patch.object(p, "validate_app")
    @patch.object(cloud.time, "sleep")
    def test_submit_once_poll_resume_and_bind_receipt(self, sleep, validate, verify):
        with patch.object(cloud.subprocess, "run", side_effect=self.xcode), \
                patch.object(p, "run", side_effect=self.copy):
            app, minimum = cloud.export(self.job, self.archive, self.record)
            self.assertEqual(minimum, "15.0")
            self.assertTrue(app.is_dir())
            self.assertFalse((self.archive / "Submissions").exists())
            self.assertEqual(cloud.export(self.job, self.archive, self.record), (app, minimum))
            with self.assertRaisesRegex(ValueError, "another tested archive"):
                cloud.export(self.job, self.archive, {**self.record, "appHash": "b" * 64})
        self.assertEqual(self.calls, ["-exportArchive", "-exportNotarizedApp", "-exportNotarizedApp"])
        sleep.assert_called_once()
        self.assertEqual(verify.call_count, 2)
        self.assertEqual(validate.call_count, 2)
        candidate, record = validate.call_args_list[0].args
        self.assertIn(self.job, candidate.parents)
        self.assertEqual(record, self.record)
        self.assertEqual(validate.call_args.args, (self.job / "cloud/EngineRouter.xcarchive" / cloud.APP, self.record))

    def copy(self, *args):
        self.assertEqual(args[:2], ("/bin/cp", "-R"))
        shutil.copytree(args[2], args[3], symlinks=True)

    @patch.object(p, "validate_app")
    def test_no_duplicate_submission_on_uncertain_upload_or_rejection(self, _validate):
        with patch.object(p, "run", side_effect=self.copy), patch.object(cloud.subprocess, "run") as run:
            run.side_effect = subprocess.TimeoutExpired("xcodebuild", 1200)
            with self.assertRaisesRegex(ValueError, "submit timed out"):
                cloud.export(self.job, self.archive, self.record)
            run.side_effect = None
            run.return_value = subprocess.CompletedProcess([], 65)
            with self.assertRaisesRegex(ValueError, "finish failed"):
                cloud.export(self.job, self.archive, self.record)
            self.assertEqual([c.args[0][1] for c in run.call_args_list],
                             ["-exportArchive", "-exportNotarizedApp"])
            state = self.job / "cloud"
            (state / "Notarized/EngineRouter.app").mkdir(parents=True)
            report = state / "EngineRouter.xcarchive/Submissions/abc/notarization-log.json"
            report.parent.mkdir(parents=True)
            report.write_text('{"status":"Invalid"}')
            with self.assertRaisesRegex(ValueError, "accepted notarization"):
                cloud.export(self.job, self.archive, self.record)
            self.assertEqual(run.call_count, 2)

    def test_untrusted_archive_cannot_supply_another_product_or_link(self):
        with patch.object(p, "run", side_effect=self.copy), patch.object(cloud, "_xcode") as xcode:
            (self.app.parent / "Other.app").mkdir()
            with self.assertRaisesRegex(ValueError, "one application"):
                cloud.export(self.job, self.archive, self.record)
            (self.archive / "extra").symlink_to(self.job)
            with self.assertRaisesRegex(ValueError, "Absolute link"):
                cloud.export(self.job, self.archive, self.record)
            self.assertFalse((self.job / "cloud").exists())
            xcode.assert_not_called()

    @patch.object(p, "validate_app", return_value="15.0")
    @patch.object(p, "run")
    def test_verify_profile_all_slices_ticket_and_gatekeeper(self, run, _validate):
        profile = {"ExpirationDate": datetime.datetime(2099, 1, 1),
                   "TeamIdentifier": [p.TEAM], "ProvisionsAllDevices": True,
                   "Entitlements": {"com.apple.application-identifier": f"{p.TEAM}.{p.BUNDLE}",
                                    "com.apple.security.application-groups": ["group.com.starlingprotocol.pico"]}}

        def result(*args):
            if args[0] == "security":
                return plistlib.dumps(profile)
            return {"lipo": b"x86_64 arm64", "otool": b"MH_MAGIC_64 ARM64 EXECUTE"}.get(args[0], b"")

        run.side_effect = result
        (self.app / "worker").write_bytes(bytes.fromhex("cafebabe"))
        signed = b"CodeDirectory v=20500 flags=0x10000(runtime)\nTimestamp=now\n"
        with patch.object(cloud.subprocess, "check_output", return_value=signed) as display:
            self.assertEqual(cloud.verify(self.app, self.record), "15.0")
            self.assertEqual([c.args[0][-2] for c in display.call_args_list], ["x86_64", "arm64"])
            self.assertEqual(run.call_args_list[-2].args, ("xcrun", "stapler", "validate", self.app))
            self.assertEqual(run.call_args.args, ("spctl", "--assess", "--type", "execute", self.app))
            display.side_effect = [signed, b"Timestamp=now\n"]
            with self.assertRaisesRegex(ValueError, "hardened runtime.*arm64"):
                cloud.verify(self.app, self.record)
            display.side_effect = [b"Signed Time=now\n"]
            with self.assertRaisesRegex(ValueError, "timestamp.*x86_64"):
                cloud.verify(self.app, self.record)
            profile["ProvisionedDevices"] = ["test-device"]
            with self.assertRaisesRegex(ValueError, "distribution profile"):
                cloud.verify(self.app, self.record)


if __name__ == "__main__":
    unittest.main()
