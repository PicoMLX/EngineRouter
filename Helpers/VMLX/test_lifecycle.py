"""Integration check for a built companion helper. No checkpoint or GPU required."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import unittest


HELPER = os.getenv("ENGINEROUTER_VMLX_HELPER")
if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("Usage: test_lifecycle.py /path/to/enginerouter-vmlx-helper")
    HELPER = str(Path(sys.argv.pop(1)).resolve())
TIMEOUT = 5


def send(process, request):
    body = json.dumps(request).encode()
    process.stdin.write(len(body).to_bytes(4, "big") + body)
    process.stdin.flush()


def read(stream, count):
    result = bytearray()
    while len(result) < count:
        if not select.select([stream], [], [], TIMEOUT)[0]:
            raise TimeoutError("helper did not respond")
        data = os.read(stream.fileno(), count - len(result))
        if not data:
            raise EOFError("helper exited early")
        result.extend(data)
    return result


def greet(process):
    send(process, {"id": 1, "op": "hello"})
    size = int.from_bytes(read(process.stdout, 4), "big")
    return json.loads(read(process.stdout, size))["result"]


@unittest.skipUnless(HELPER, "requires the companion helper")
class LifecycleTests(unittest.TestCase):
    def test_eof_while_parent_alive_closes_cleanly(self):
        with subprocess.Popen([HELPER], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as helper:
            try:
                hello = greet(helper)
                self.assertEqual(hello["protocol"], 1)
                self.assertRegex(hello["buildInfo"]["revision"], r"^[a-f0-9]{40}$")
                self.assertIs(hello["buildInfo"]["dirty"], True)
                self.assertTrue(hello["modelSupport"]["architectures"])
                helper.stdin.close()
                self.assertEqual(helper.wait(timeout=TIMEOUT), 0)
            finally:
                if helper.poll() is None:
                    helper.kill()

    def test_parent_exits_at_launch(self):
        # Keep stdin open across the parent's exit. This can race process
        # source registration or even the helper's first getppid().
        launch = "import os,subprocess,sys; subprocess.Popen([sys.argv[1]]); os._exit(0)"
        with subprocess.Popen([sys.executable, "-c", launch, HELPER],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as parent:
            self.assertEqual(parent.wait(timeout=TIMEOUT), 0)
            self.assertTrue(select.select([parent.stdout], [], [], TIMEOUT)[0])
            self.assertEqual(os.read(parent.stdout.fileno(), 1), b"")

    def test_parent_death_during_blocked_load(self):
        # A supervisor launches the helper with our pipes inherited. We
        # retain the output reader so a blocked write stays blocked on death.
        supervisor = "import subprocess,sys; subprocess.run([sys.argv[1]])"
        with tempfile.TemporaryDirectory() as path, subprocess.Popen(
            [sys.executable, "-c", supervisor, HELPER], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE
        ) as parent:
            try:
                self.assertEqual(greet(parent)["protocol"], 1)
                # An unknown model type is echoed in the error. Make the
                # reply larger than a pipe, blocking the model load task in
                # FrameWriter while shutdown waits on that same task.
                directory = Path(path)
                model_type = "x" * (1024 * 1024)
                (directory / "config.json").write_text(json.dumps({"model_type": model_type}))
                for name in ["tokenizer.json", "tokenizer_config.json", "model.safetensors"]:
                    (directory / name).touch()
                send(parent, {"id": 2, "op": "open", "directory": path})
                size = int.from_bytes(read(parent.stdout, 4), "big")
                self.assertGreater(size, len(model_type))
                parent.kill()
                parent.wait(timeout=TIMEOUT)
                parent.stdin.close()
                # stderr reaches EOF only once the helper has exited too.
                self.assertTrue(select.select([parent.stderr], [], [], TIMEOUT)[0],
                                "orphan helper stayed alive with a pending load")
                self.assertEqual(os.read(parent.stderr.fileno(), 1), b"")
            finally:
                if parent.poll() is None:
                    parent.kill()


if __name__ == "__main__":
    unittest.main()
