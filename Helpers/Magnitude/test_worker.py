"""Check the pinned worker directly. Uses only the Python standard library."""
import json
import struct
import subprocess
import sys
import tempfile
from pathlib import Path


def frame(request_id, call, **arguments):
    payload = json.dumps({"id": request_id, "call": {call: arguments}}).encode()
    return struct.pack(">I", len(payload)) + payload


def responses(data):
    while data:
        size, = struct.unpack(">I", data[:4])
        yield json.loads(data[4:4 + size])
        data = data[4 + size:]


def check(binary):
    description = json.loads(subprocess.check_output([binary, "--describe-engine"], timeout=15))
    assert description["name"] == "magnitude"
    assert description["modelSupport"]["weightFormats"] == ["gguf"]
    assert description["isExclusive"] and not description["acceptsMemoryLimit"]
    assert set(description["samplingSettings"]) == {"topK", "minP", "seed"}

    with tempfile.TemporaryDirectory(prefix="model é ") as root:
        directory = Path(root)
        # Directory ambiguity and symlink policy must be decided before
        # invoking the runtime's GGUF reader, including for non-ASCII paths.
        broken = directory / "bad"
        broken.write_bytes(b"invalid header")
        (directory / "linked.gguf").symlink_to(broken)
        (directory / ".hidden.gguf").touch()
        directory2 = directory / "multiple"
        directory2.mkdir()
        (directory2 / "one.gguf").touch()
        (directory2 / "two.GGUF").touch()
        model = {"id": "test", "directory": directory.as_uri()}
        multiple = {"id": "test", "directory": directory2.as_uri()}
        remote = {"id": "test", "directory": "https://example.org/model"}
        requests = [
            frame(1, "canServe", engine="magnitude", model=model),
            frame(2, "hello", contractVersion=999, app="tests"),
            frame(3, "hello", contractVersion=1, app="tests"),
            frame(4, "futureMessage"),
            frame(5, "canServe", engine="magnitude", model=model),
            frame(6, "loadBytes", engine="magnitude", model=model),
            frame(7, "open", engine="magnitude", model=multiple),
            frame(8, "open", engine="magnitude", model=remote),
            frame(9, "open", engine="magnitude", model=model, memoryLimit=42),
            frame(10, "tokenize", model=1, text="closed"),
            frame(0, "cancel", request=10),
            frame(11, "waitForClosingModels"),
            struct.pack(">I", (64 << 20) + 1),
        ]
        data = subprocess.check_output([binary, "--serve-engine"], input=b"".join(requests), timeout=20)
    replies = list(responses(data))
    assert [r["id"] for r in replies] == list(range(1, 12)), replies
    result = {r["id"]: r["result"] for r in replies}
    assert "failure" in result[1]
    assert result[2] == result[4] == {"unreadable": {"contractVersion": 1}}
    assert result[3]["hello"]["engines"] == [description]
    assert result[5] == {"bool": {"_0": False}}
    for index, reason in enumerate(["one local GGUF", "multiple", "local file URL", "memory limit", "closed"], 6):
        assert reason in result[index]["failure"]["_0"]["message"]["_0"], result[index]
    assert result[11] == {"done": {}}
    print("Magnitude worker protocol checks passed")


if __name__ == "__main__":
    check(sys.argv[1])
