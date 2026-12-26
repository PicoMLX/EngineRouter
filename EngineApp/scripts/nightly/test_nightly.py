"""Deterministic offline checks. Never launch Xcode, a publisher or a repair."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import install
import nightly as job
import releases as r


COMMIT = "9" * 40


class Nightlies(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.state = Path(work.name).resolve()
        self.root = self.state / "runtime" / COMMIT
        self.root.mkdir(parents=True)
        self.original = r.baseline(install.ROOT)
        for f in [r.CHECKER, job.PROJECT, *[f"Helpers/{entry[0]}/build.sh" for entry in r.ENGINES.values()]]:
            (self.root / f).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(install.ROOT / f, self.root / f)
        for engine in r.ENGINES:
            directory = self.state / "baseline" / engine
            directory.mkdir(parents=True)
            (directory / "id").write_text(engine)
        self.offers = self.original.copy()
        self.calls = []
        self.status = {"observed": {}, "held": [], "errors": [], "result": "unchanged"}

    def test_schedule(self):
        spec = install.agent(self.root, self.state, COMMIT)
        self.assertEqual(spec["StartCalendarInterval"], {"Hour": 2, "Minute": 0})
        self.assertEqual(spec["ProgramArguments"][-1], COMMIT)
        self.assertNotIn("RunAtLoad", spec)

    def test_filter_historic_and_unrelated_releases(self):
        for name, expected, older in [
            ("mlx-serve", "v26.12.4", "v2026.4.11"),
            ("tensorfold", "v1.4.3", "app-v2.0.0"),
            ("magnitude", "@magnitudedev/cli@0.3.31", "@magnitudedev/core@1.0.0"),
            ("vmlx", "1.0.22", "nightly"),
        ]:
            entries = [dict(draft=False, prerelease=False, tag_name=x)
                       for x in (older, expected + "-rc.1", expected)]
            newer = r.ENGINES[name][2] + "29.1.1"
            entries += [dict(draft=True, prerelease=False, tag_name=newer),
                        dict(draft=False, prerelease=True, tag_name=newer)]
            self.assertEqual(r.latest(name, entries), expected)

    def test_moved_tag_and_vmlx_reuse(self):
        old = self.original["vmlx"]
        with self.assertRaises(ValueError):
            job.changed(old, dict(old, revision="a" * 40))
        self.assertFalse(job.changed(old, dict(old, tag="1.0.23", version="1.0.23")))

    def test_vmlx_baseline_retains_osaurus_version_and_rejects_older_release(self):
        self.candidate("vmlx")
        r.materialize(self.root, self.offers)
        pin = r.baseline(self.root)["vmlx"]
        self.assertEqual(pin, self.offers["vmlx"])
        self.assertFalse(job.changed(pin, dict(self.original["vmlx"], tag="26.12.8", version="26.12.8")))

    def test_refuse_wrong_vmlx_repo(self):
        with patch.object(r, "get", side_effect=[
            [{"tag_name": "1.0.23", "draft": False, "prerelease": False}],
            {"pins": [{"identity": "vmlx-swift", "location": "https://example.com/fork"}]},
        ]), patch.object(subprocess, "check_output", return_value=COMMIT):
            with self.assertRaisesRegex(ValueError, "Unexpected vMLX"):
                r.discover("vmlx")

    def test_attention_survives_silent_notifications_and_clears_after_recovery(self):
        status = dict(self.status, started="first", finished="end", result="failed",
                      attemptedBuild=21, errors=["Home path found in /Users/private/path",
                                                 "Codex usage limit reached"])
        with patch.object(job, "notify", side_effect=subprocess.TimeoutExpired("osascript", 15)):
            job.record_status(self.state, status)
        path = self.state / "attention.json"
        first = job.read(path)
        self.assertEqual(first["notificationError"], "TimeoutExpired")
        self.assertIn("Build 21 failed privacy validation", first["message"])
        self.assertIn("Repair quota exhausted", first["message"])
        self.assertNotIn("/Users/", first["message"])
        self.assertEqual(job.read(self.state / "status.json")["errors"], status["errors"])
        with patch.object(job, "notify") as notify:
            job.record_status(self.state, dict(self.status, started="next", finished="end", held=["mlx-serve"]))
            self.assertTrue(notify.call_args.args[1])
            self.assertEqual(job.read(path)["since"], "first")
            self.assertEqual(job.read(path)["consecutiveRuns"], 2)
            job.record_status(self.state, self.status)
            self.assertFalse(path.exists())
            notify.assert_called_once()

    def test_diagnostics(self):
        log = self.state / "log"
        for reason in ["network unavailable", "curl: (22) The requested URL returned error: 500",
                       "No space left on device", "code signing failed", "connection reset"]:
            log.write_text(f"Running native\nerror: {reason}")
            self.assertIsNone(job.fingerprint(log))
        for count in ("1 out of 2 hunks", "1 out of 1 hunk"):
            log.write_text(f"Running native\n{count} failed--saving rejects to 'metal_targets.zig.rej'")
            self.assertTrue(job.fingerprint(log))
        for stage, message in [
            ("native", "Applied patch to 'src/host/engines/served.zig' with conflicts."),
            ("privacy", "ValueError: Home path found in helper"),
        ]:
            log.write_text(f"Running {stage}\n{message}")
            self.assertEqual(job.fingerprint(log), f"{stage}:{message}")
        log.write_text("Running adapter\nSegmentation fault")
        self.assertTrue(job.fingerprint(log))
        log.write_text("Running native\nerror: abc")
        signature = job.fingerprint(log)
        log.write_text("Running native\nerror: def")
        self.assertNotEqual(signature, job.fingerprint(log))

    def test_version_only_advances_after_acceptance(self):
        p = self.root / job.PROJECT
        self.assertEqual(job.allocate(self.state, p, None), (6, "0.1.0"))
        record = {"build": 8, "version": "0.1.9"}
        self.assertEqual(job.allocate(self.state, p, record), (9, "0.1.10"))
        self.assertEqual(job.allocate(self.state, p, record), (10, "0.1.10"))

    def candidate(self, name):
        self.offers[name] = dict(self.original[name], version="26.12.9", revision="a" * 40,
                                 tag=r.ENGINES[name][2] + "26.12.9")

    def pipeline(self, fail=None, retry=False, fail_bundle=False):
        def snapshot(commit, source, pins):
            shutil.copytree(self.root, source)
            r.materialize(source, pins)

        def run(source, engine, state, inputs, out, build, version, log):
            self.calls.append(engine)
            if fail_bundle and engine == "bundle":
                raise subprocess.CalledProcessError(1, ["bundle"])
            if engine == fail and (not retry or self.calls.count(engine) == 1):
                log.write_text("Running native\nerror: patch failed")
                raise subprocess.CalledProcessError(1, ["fake"])
            if engine != "bundle":
                (inputs / engine).mkdir()
                (inputs / engine / "id").write_text("candidate")
            else:
                self.assertEqual({p.name for p in inputs.iterdir()}, set(r.ENGINES))
                out.mkdir()

        with patch.object(r, "discover", side_effect=self.offers.__getitem__), \
                patch.object(r, "checksum"), patch.object(job, "snapshot", side_effect=snapshot), \
                patch.object(job, "validate", side_effect=run), patch.object(job.time, "sleep"), \
                patch.object(job.publish, "validate_app"), patch.object(job.publish, "app_hash", return_value="x"), \
                patch.object(job, "repair") as repairs:
            self.repairs = repairs
            job.pipeline(self.state, COMMIT, self.status)
            return repairs.call_count

    def test_publish_pending_retries_without_rebuilding_or_allocating(self):
        self.candidate("tensorfold")
        self.pipeline()
        self.calls.clear()
        (self.state / "publication.json").write_text("{}")
        with patch.object(subprocess, "run", side_effect=subprocess.CalledProcessError(1, ["publish"])):
            with self.assertRaises(subprocess.CalledProcessError):
                self.pipeline()
        self.assertFalse((self.state / "published.json").exists())
        with patch.object(subprocess, "run") as run:
            self.pipeline()
            self.pipeline()
        self.assertEqual(run.call_count, 1)
        self.assertIn("--out", run.call_args.args[0])
        self.assertEqual(job.read(self.state / "published.json"), 6)
        self.assertEqual(job.read(self.state / "counter.json"), 6)
        self.assertFalse(self.calls)

    def test_builder_only_queues_with_isolation_enabled(self):
        self.candidate("tensorfold")
        job.write(self.state / "signing-inbox.json", {"path": str(self.state / "inbox")})
        with patch("handoff.enqueue") as enqueue:
            self.pipeline()
            self.assertEqual(self.status["publication"], "queued")
            enqueue.assert_called_once()
            self.assertFalse((self.state / "published.json").exists())
            (self.state / "publication.json").touch()
            with self.assertRaisesRegex(ValueError, "either"):
                self.pipeline()

    def test_current_no_build(self):
        self.assertEqual(self.pipeline(), 0)
        self.assertFalse(self.calls)
        self.assertFalse((self.state / "counter.json").exists())

    def test_quarantine_fallback_and_no_duplicate_runs(self):
        self.candidate("mlx-serve")
        self.candidate("tensorfold")
        self.assertEqual(self.pipeline("mlx-serve"), 1)
        self.assertEqual(self.calls, ["mlx-serve", "mlx-serve", "tensorfold", "bundle"])
        self.assertEqual((self.state / "good/mlx-serve/id").read_text(), "mlx-serve")
        self.assertEqual((self.state / "good/tensorfold/id").read_text(), "candidate")
        self.assertEqual(self.status["pins"]["mlx-serve"], self.original["mlx-serve"])
        self.calls.clear()
        self.assertEqual(self.pipeline(), 0)
        self.assertFalse(self.calls)

    def test_bundle_failure_does_not_strand_quarantined_engine(self):
        self.candidate("mlx-serve")
        self.candidate("tensorfold")
        with self.assertRaises(subprocess.CalledProcessError):
            self.pipeline("mlx-serve", fail_bundle=True)
        self.repairs.assert_called_once()
        self.assertEqual(self.repairs.call_args.args[2], "mlx-serve")
        self.assertFalse((self.state / "good").exists())
        self.calls.clear()
        self.assertEqual(self.pipeline(), 0)
        self.assertEqual(self.calls, ["tensorfold", "bundle"])

    def test_scheduler_update_does_not_reissue_the_same_release(self):
        self.candidate("tensorfold")
        self.pipeline()
        self.calls.clear()
        updated = "1" * 40
        shutil.copytree(self.root, self.state / "runtime" / updated)
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0)), \
                patch.object(r, "discover", side_effect=self.offers.__getitem__):
            job.pipeline(self.state, updated, self.status)
        self.assertEqual(job.read(self.state / "counter.json"), 6)

    def test_retry_success_and_failed_final_bundle_preserve_old(self):
        self.candidate("tensorfold")
        self.assertEqual(self.pipeline("tensorfold", retry=True), 0)
        self.assertEqual(self.calls, ["tensorfold", "tensorfold", "bundle"])
        good = self.state / "good"
        previous = good.resolve()
        self.candidate("magnitude")
        with self.assertRaises(subprocess.CalledProcessError):
            self.pipeline("bundle")
        self.assertEqual(good.resolve(), previous)
        self.assertEqual((good / "magnitude/id").read_text(), "magnitude")


if __name__ == "__main__":
    unittest.main()
