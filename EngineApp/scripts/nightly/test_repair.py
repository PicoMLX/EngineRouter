"""Offline tests for scoped repairs. Never call Codex, GitHub or a real compiler."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

import repair
import releases


class RepairTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Use one snapshot for both sides of every test, including uncommitted
        # changes to the checker or helper pin layout.
        root = Path(__file__).resolve().parents[3]
        cls.commit = "c" * 40
        cls.archive = subprocess.check_output([
            "tar", "-cf", "-", "-C", str(root), repair.CHECKER,
            *[f"Helpers/{helper}/build.sh" for helper in repair.HELPERS.values()],
            *repair.ADAPTERS["vmlx"],
        ])

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = Path(tmp.name).resolve()
        self.log = self.state / "failure.log"
        self.log.write_text("failure\nerror: unexpected function signature\n")

    def test_usage_limit_is_distinct_from_rejected_proposals(self):
        def limited(args, **kwargs):
            kwargs["stdout"].write(b"ERROR: You have hit your usage limit. Try again later.")
            raise subprocess.CalledProcessError(1, args)

        with mock.patch.object(subprocess, "run", side_effect=limited), self.assertRaises(repair.UsageLimit):
            repair.propose("magnitude", "a"*40, {"x": "Y"}, [], self.state)

    def test_diagnostics_filter_and_tool_isolation(self):
        self.log.write_text(f"error: {Path.home()}/build\nerror: bearer SECRET\n"
                            "error: https://user@host/repo\nraw model response\n")
        failures = repair.diagnostics(self.log)
        self.assertEqual(failures, ["error: ~/build"])

        def fake_codex(args, **kwargs):
            self.assertEqual(args[:2], ["codex", "exec"])
            self.assertEqual(args[args.index("--sandbox") + 1], "read-only")
            self.assertIn("--ignore-user-config", args)
            self.assertIn("--ignore-rules", args)
            self.assertIn('approval_policy="never"', args)
            self.assertIn('web_search="disabled"', args)
            for tool in ("shell_tool", "unified_exec", "browser_use", "apps", "hooks", "plugins"):
                self.assertEqual(args[args.index(tool) - 1], "--disable")
            self.assertEqual(set(kwargs["env"]), {"HOME", "PATH", "LANG"})
            self.assertNotIn(b"SECRET", kwargs["input"])
            output = Path(args[args.index("--output-last-message") + 1])
            output.write_text(json.dumps({"edits": []}))

        with mock.patch.dict(os.environ, {"GH_TOKEN": "SECRET"}), \
                mock.patch.object(subprocess, "run", side_effect=fake_codex):
            self.assertEqual(repair.propose("magnitude", "a"*40, {"x": "Y"}, failures, self.state), [])

    def test_reject_unscoped_edits_and_retargeted_bridge_patch(self):
        name = "Helpers/TensorFold/router.patch"
        files = {name: "--- a/source\n+++ b/source\n@@ -1 +1 @@\n-old\n+new\n"}
        for edits in ([], [{"path": "../build.sh", "before": "new", "after": "different"}],
                      [{"path": name, "before": "source", "after": "not-unique"}],
                      [{"path": name, "before": "b/source", "after": "b/unsafe"}],
                      [{"path": name, "before": "new", "after": "N\x00UL"}],
                      [{"path": name, "before": "+new", "after": "+fixed"},
                       {"path": name, "before": "new", "after": "overlap"}]):
            with self.subTest(edits=edits), self.assertRaises(ValueError):
                repair.replacements(files, edits)
        fixed = repair.replacements(files, [{"path": name, "before": "new", "after": "fixed"}])
        self.assertIn("+fixed", fixed[name])

    def candidate(self, engine):
        self.source = self.state / engine
        self.script = f"Helpers/{repair.HELPERS[engine]}/build.sh"
        self.source.mkdir()
        subprocess.run(["tar", "-xf", "-", "-C", str(self.source)], input=self.archive, check=True)
        pins = releases.baseline(self.source)
        pins[engine].update(revision="a"*40, version="99.12.31",
                            tag=releases.ENGINES[engine][2] + "99.12.31")
        if "sha256" in pins[engine]:
            pins[engine]["sha256"] = "b"*64
        releases.materialize(self.source, pins)

    def test_accept_only_candidate_pin_lines(self):
        clean = self.state / "clean"
        clean.mkdir()
        subprocess.run(["tar", "-xf", "-", "-C", str(clean)], input=self.archive, check=True)
        for engine in repair.HELPERS:
            with self.subTest(engine=engine):
                self.candidate(engine)
                self.assertEqual(repair.pins(engine, clean, self.source)[0], "a"*40)
                for path in (self.script, repair.CHECKER):
                    target = self.source / path
                    original = target.read_text()
                    target.write_text(original + "\n# unexpected script change\n")
                    with self.assertRaises(ValueError):
                        repair.pins(engine, clean, self.source)
                    target.write_text(original)

    def test_only_vmlx_can_advance_the_numeric_osaurus_pin(self):
        clean = self.state / "clean"
        clean.mkdir()
        subprocess.run(["tar", "-xf", "-", "-C", str(clean)], input=self.archive, check=True)
        self.candidate("vmlx")
        checker = self.source / repair.CHECKER
        approved = checker.read_text()
        for value in ("0.0.1", "99.12.31-rc", '99.12.31" + "x'):
            checker.write_text(approved.replace('OSAURUS_VERSION = "99.12.31"', f'OSAURUS_VERSION = "{value}"'))
            with self.subTest(value=value), self.assertRaises(ValueError):
                repair.pins("vmlx", clean, self.source)
        self.candidate("magnitude")
        checker = self.source / repair.CHECKER
        version = releases.baseline(clean)["vmlx"]["version"]
        checker.write_text(checker.read_text().replace(f'OSAURUS_VERSION = "{version}"',
                                                       'OSAURUS_VERSION = "99.12.31"'))
        with self.assertRaises(ValueError):
            repair.pins("magnitude", clean, self.source)

    def test_proposal_only_by_default(self):
        self.attempt(execute=False)
        job, = (self.state / "repairs").iterdir()
        self.assertTrue((job / "proposal.patch").exists())
        self.assertFalse((job / "validated.patch").exists())

    def attempt(self, fail=False, execute=True):
        if execute:
            (self.state / "repair-validation.enabled").touch()
        self.candidate("vmlx")
        for other in repair.HELPERS:
            if other != "vmlx":
                (self.state / "baseline" / other).mkdir(parents=True)

        def validate(clean, engine, state, inputs, out, build, version, log):
            self.assertEqual(engine, "vmlx")
            self.assertNotEqual(clean, self.source)
            self.assertIn("a"*40, (clean / self.script).read_text())
            self.assertEqual({file.name for file in inputs.iterdir()}, set(repair.HELPERS) - {engine})
            if fail:
                raise subprocess.CalledProcessError(1, "validate")

        def proposal(engine, revision, files, failures, job):
            name = repair.ADAPTERS["vmlx"][1]
            before = files[name][:100]
            return [{"path": name, "before": before, "after": "// mock adapter fix\n" + before}]

        with mock.patch.dict(sys.modules, {"nightly": SimpleNamespace(validate=validate)}), \
                mock.patch.object(subprocess, "check_output", return_value=self.archive) as archive, \
                mock.patch.object(repair, "propose", side_effect=proposal), \
                mock.patch.object(repair, "open_pr") as publish:
            try:
                repair.repair(self.state, self.source, "vmlx", self.log, self.commit)
            finally:
                archive.assert_called_once_with(["git", "archive", "--format=tar", self.commit])
                publish.assert_not_called()

    def test_validated_patch_contains_pin_and_adapter(self):
        self.attempt()
        job, = (self.state / "repairs").iterdir()
        diff = (job / "validated.patch").read_text()
        for text in (self.script, repair.CHECKER, 'OSAURUS_VERSION = "99.12.31"', "mock adapter fix"):
            self.assertIn(text, diff)
        self.assertFalse((job / "pr.txt").exists())

    def test_failed_validation_never_opens_pr(self):
        marker = self.state / "repair-pr.enabled"
        marker.write_text(repair.REPOSITORY)
        marker.chmod(0o644)
        with self.assertRaises(ValueError):
            repair.pr_enabled(self.state)
        marker.chmod(0o600)
        self.assertTrue(repair.pr_enabled(self.state))
        with self.assertRaises(subprocess.CalledProcessError):
            self.attempt(fail=True)
        job, = (self.state / "repairs").iterdir()
        self.assertTrue((job / "proposal.patch").is_file())
        self.assertFalse((job / "validated.patch").exists())

    @mock.patch.object(repair, "github")
    def test_pr_branch_only_on_matching_base(self, github):
        github.return_value = {"sha": "f"*40}
        with self.assertRaises(ValueError):
            repair.open_pr("tensorfold", "a"*40, "b"*40, {})
        github.assert_called_once_with("commits/main")
        github.reset_mock()
        github.side_effect = [{"sha": "b"*40, "commit": {"tree": {"sha": "base"}}},
                              {"sha": "tree"}, {"sha": "head"}, {}, {"html_url": "mock"}]
        self.assertEqual(repair.open_pr("tensorfold", "a"*40, "b"*40, {"x": "y"}), "mock")
        self.assertEqual([call.args[0] for call in github.call_args_list],
                         ["commits/main", "git/trees", "git/commits", "git/refs", "pulls"])
        ref = github.call_args_list[3].args[1]["ref"]
        self.assertTrue(ref.startswith("refs/heads/codex/repair-tensorfold-"))
        body = github.call_args_list[-1].args[1]
        self.assertFalse(body["draft"])
        self.assertEqual(body["base"], "main")
        self.assertEqual("refs/heads/" + body["head"], ref)


if __name__ == "__main__":
    unittest.main()
