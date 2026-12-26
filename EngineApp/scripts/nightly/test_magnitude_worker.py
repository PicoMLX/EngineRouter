"""Exercise the live watchdog with local protocol stubs and no model."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

source = Path(__file__).resolve().parents[3] / "Helpers/Magnitude/test_worker.py"
spec = importlib.util.spec_from_file_location("magnitude_test_worker", source)
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


class MagnitudeWatchdogTests(unittest.TestCase):
    def run_stub(self, program, timeout=5):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "worker"
            binary.write_text("#!/bin/bash\nread -r -n 1\n" + program + "\n")
            binary.chmod(0o700)
            worker.check_sampling(str(binary), tmp, timeout=timeout)

    def test_watchdog_reports_operation(self):
        with self.assertRaisesRegex(TimeoutError, "timed out .* during hello"):
            self.run_stub("exec /bin/sleep 10", timeout=0.3)

    def test_partial_reply_is_not_a_timeout(self):
        for program in [r"printf '\000\000'", r"printf '\000\000\000\010abc'"]:
            with self.subTest(program=program), self.assertRaisesRegex(EOFError, "during hello"):
                self.run_stub(program)
