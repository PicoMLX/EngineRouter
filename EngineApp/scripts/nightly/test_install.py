"""Local regression tests for the scheduled builder. No real launchd calls."""

import fcntl
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import install
import nightly


class InstallerTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.root = self.home / ".codex/worktrees/source/EngineRouter"
        self.state = self.home / "Persistent State"
        self.previous = self.root / ".build/Nightly"
        self.previous.mkdir(mode=0o700, parents=True)
        self.state.mkdir(mode=0o700)
        (self.state / "tools").mkdir()
        self.addCleanup(os.chdir, Path.cwd())
        self.addCleanup(os.umask, os.umask(0o077))
        os.chdir(self.root)
        root = patch.object(install, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)

    def test_standalone_store_survives_source_removal(self):
        def git(*args):
            return subprocess.check_output(["git", *args], text=True).strip()

        # Only synthetic files and local objects in this temporary repository.
        git("init", "--quiet", "--template=")
        (self.root / ".gitignore").write_text(".build/\n")
        wrapper = self.root / "EngineApp/scripts/nightly/build-engine"
        wrapper.parent.mkdir(parents=True)
        wrapper.write_text("first")
        wrapper.chmod(0o700)
        for version in ("first", "second"):
            wrapper.write_text(version)
            git("add", ".")
            git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                "-c", "commit.gpgsign=false", "commit", "-qm", version)
        current = git("rev-parse", "HEAD")
        previous = git("rev-parse", "HEAD^")
        self.accept(self.state, previous)

        wrapper.write_text("local")
        with self.assertRaises(SystemExit):
            install.prepare(self.state)
        wrapper.write_text("second")
        self.assertEqual(install.prepare(self.state), current)
        self.assertEqual(install.prepare(self.state), current)
        self.assertEqual((self.state / "tools/build-engine").read_text(), "second")
        runtime = self.state / "runtime" / current
        (runtime / ".gitignore").write_text("tampered")
        with self.assertRaisesRegex(ValueError, "Cached runtime"):
            install.prepare(self.state)

        os.chdir(self.state / "source.git")
        self.root.rename(self.home / "retired-source")
        self.assertFalse((Path.cwd() / "objects/info/alternates").exists())
        self.assertFalse(git("remote"))
        self.assertEqual(git("diff", "--name-only", previous, current, "--", "."),
                         "EngineApp/scripts/nightly/build-engine")
        nightly.snapshot(current, self.home / "snapshot")
        self.assertEqual((self.home / "snapshot/EngineApp/scripts/nightly/build-engine").read_text(), "second")

    def accept(self, state, commit):
        run = state / "runs/7"
        (run / "inputs").mkdir(parents=True)
        (run / "out").mkdir()
        nightly.write(run / "out/verified.json", {"build": 7, "commit": commit})
        (state / "good").symlink_to("runs/7/inputs")

    def test_migration_retains_ledger_and_verified_input(self):
        for name in ("counter.json", "published.json"):
            nightly.write(self.previous / name, 7)
            with self.assertRaisesRegex(ValueError, name):
                install.check_migration(self.previous, self.state)
            nightly.write(self.state / name, 7)
        self.accept(self.previous, "a" * 40)
        with self.assertRaisesRegex(ValueError, "last verified"):
            install.check_migration(self.previous, self.state)
        self.accept(self.state, "a" * 40)
        install.check_migration(self.previous, self.state)
        (self.state / "good").unlink()
        (self.state / "good").symlink_to(self.previous / "runs/7/inputs")
        with self.assertRaisesRegex(ValueError, "relative good"):
            install.check_migration(self.previous, self.state)

    def test_wrong_state_cannot_replace_agent(self):
        old = install.agent(self.root, self.previous, "a" * 40)
        path = self.home / "agent.plist"
        path.write_bytes(plistlib.dumps(old))
        with patch.object(subprocess, "run") as launch:
            launch.return_value.returncode = 0
            with self.assertRaisesRegex(ValueError, "different LaunchAgent"):
                install.install(self.state, "b" * 40, path, "gui/99")
            launch.assert_not_called()
            install.install(self.state, "b" * 40, path, "gui/99", self.previous)
        spec = plistlib.loads(path.read_bytes())
        self.assertNotIn(str(self.root), str(spec))
        self.assertEqual(spec["WorkingDirectory"], str(self.state / "source.git"))
        install.check_agent(spec, self.state)
        spec["ProgramArguments"][2] = "/other/program"
        with self.assertRaisesRegex(ValueError, "different LaunchAgent"):
            install.check_agent(spec, self.state)

    def test_migration_locks_old_job_and_requires_private_state(self):
        with patch.object(Path, "home", return_value=self.home), patch("sys.argv", [
                "install.py", "--state", str(self.state), "--previous-state", str(self.previous)]):
            with (self.previous / "lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                with self.assertRaises(BlockingIOError):
                    install.main()
        self.state.chmod(0o755)
        with self.assertRaisesRegex(ValueError, "0700"):
            install.private_state(self.state)
        with self.assertRaisesRegex(ValueError, "absolute"):
            install.private_state(Path("relative"))


if __name__ == "__main__":
    unittest.main()
