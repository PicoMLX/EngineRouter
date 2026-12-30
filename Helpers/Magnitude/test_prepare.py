"""Check the pinned native startup protocol without opening a checkpoint."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

probe, worker = sys.argv[1:]
with tempfile.TemporaryDirectory(prefix="Magnitude é ") as tmp:
    folders = [Path(tmp, name) for name in ("library", "cache")]
    for folder in folders:
        folder.mkdir()
    # Same implicit bookmarks and big-endian lengths as WorkerAccess.write.
    grants = subprocess.check_output(["xcrun", "swift", "-e", """
        import Foundation
        for path in CommandLine.arguments.dropFirst() {
            let data = try URL(fileURLWithPath: path).bookmarkData(options: [])
            var length = UInt32(data.count).bigEndian
            withUnsafeBytes(of: &length) { FileHandle.standardOutput.write(Data($0)) }
            FileHandle.standardOutput.write(data)
        }
    """, *folders], timeout=60)
    first = 4 + int.from_bytes(grants[:4], "big")
    assert 4 < first < len(grants)
    for count, prefix in enumerate((b"", grants[:first], grants)):
        env = os.environ.copy()
        env.pop("ENGINE_ROUTER_FOLDER_COUNT", None)
        if count:
            env["ENGINE_ROUTER_FOLDER_COUNT"] = str(count)
        subprocess.run([probe, str(count), worker], input=prefix, env=env, timeout=30, check=True)
        hello = b'{"id":1,"call":{"hello":{"contractVersion":1}}}'
        response = subprocess.check_output(
            [worker, "--serve-engine"], input=prefix + len(hello).to_bytes(4, "big") + hello,
            env=env, timeout=30)
        assert b'"hello"' in response
print("Magnitude folder and preparation handshakes passed")
