"""Check the pinned worker directly. Uses only the Python standard library."""
import json
import struct
import subprocess
import sys
import tempfile
from pathlib import Path
from threading import Timer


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
    assert {"lfm3", "deepseek_v41", "deepseek41"} <= set(description["modelSupport"]["architectures"])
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
            # A Swift Int wider than UInt32 must pass decoding before the
            # worker can check the model handle and normalize the filter.
            frame(12, "generate", model=1, request={"promptTokens": [1], "topK": 2**40, "topP": 0}),
            # Negative Swift limits are valid input, even though this
            # particular model handle is closed.
            frame(13, "generate", model=1, request={"promptTokens": [1], "maxTokens": -1}),
            struct.pack(">I", (64 << 20) + 1),
        ]
        data = subprocess.check_output([binary, "--serve-engine"], input=b"".join(requests), timeout=20)
    replies = list(responses(data))
    assert [r["id"] for r in replies] == list(range(1, 14)), replies
    result = {r["id"]: r["result"] for r in replies}
    assert "failure" in result[1]
    assert result[2] == result[4] == {"unreadable": {"contractVersion": 1}}
    assert result[3]["hello"]["engines"] == [description]
    assert result[3]["hello"]["version"] == description["buildInfo"]["tag"] != ""
    assert result[5] == {"bool": {"_0": False}}
    for index, reason in enumerate(["one local GGUF", "multiple", "local file URL", "memory limit", "closed"], 6):
        assert reason in result[index]["failure"]["_0"]["message"]["_0"], result[index]
    assert result[11] == {"done": {}}
    for index in (12, 13):
        assert "failure" in result[index], result[index]
        assert "closed" in result[index]["failure"]["_0"]["message"]["_0"]
    print("Magnitude worker protocol checks passed")


def check_packages(binary):
    """Validate local file selection before asking Magnitude to interpret any weights."""
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        model = {"id": "test", "directory": root.as_uri()}

        def failure():
            requests = frame(1, "hello", contractVersion=1) + frame(2, "loadBytes", engine="magnitude", model=model)
            data = subprocess.check_output([binary, "--serve-engine"], input=requests, timeout=15)
            return list(responses(data))[1]["result"]["failure"]["_0"]["message"]["_0"]

        # A minimal GGUF with a declared split and zero tensors.
        def key(s):
            return struct.pack("<Q", len(s)) + s.encode()

        header = struct.pack("<4sIQQ", b"GGUF", 3, 0, 2)
        header += key("split.no") + struct.pack("<IH", 2, 0)
        header += key("split.count") + struct.pack("<IH", 2, 2)
        one = root / "model-00001-of-00002.gguf"
        two = root / "model-00002-of-00002.gguf"
        one.write_bytes(header.ljust(128, bytes(1)))
        assert "incomplete" in (reason := failure()), reason
        two.symlink_to(one)
        assert "symbolic links" in failure()
        two.unlink()
        two.write_bytes(header.ljust(128, bytes(1)))
        draft = root / "DeepSeek-V4.1-Flash-1214-DSpark.gguf"
        draft.touch()
        assert "matching DeepSeek" in failure()
        draft.unlink()
        # A valid filename sequence still needs consistent split.no metadata.
        assert "shard 2" in (reason := failure()).lower(), reason
    print("Magnitude package checks passed")


def check_sampling(binary, directory, timeout=600):
    """Exercise normalization against a real model without downloading one."""
    with subprocess.Popen([binary, "--serve-engine"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as worker:
        # Cold Metal compilation can continue through close. Bound the whole
        # live check, and distinguish the watchdog from a worker crash.
        expired = False

        def expire():
            nonlocal expired
            if worker.poll() is None:
                expired = True
                worker.kill()

        timer = Timer(timeout, expire)
        timer.start()

        def read_exact(size, operation):
            data = worker.stdout.read(size)
            if len(data) != size:
                if expired:
                    raise TimeoutError(f"Magnitude live check timed out after {timeout}s during {operation}")
                raise EOFError(f"Magnitude worker closed its output during {operation} (status {worker.poll()})")
            return data

        def call(request_id, operation, **arguments):
            worker.stdin.write(frame(request_id, operation, **arguments))
            worker.stdin.flush()
            tokens = []
            while True:
                size, = struct.unpack(">I", read_exact(4, operation))
                response = json.loads(read_exact(size, operation))
                assert response["id"] == request_id, response
                result = response["result"]
                if operation != "generate":
                    return result
                assert "engineEvent" in result, result
                event = result["engineEvent"]["_0"]
                if "finished" in event:
                    return tokens, event["finished"]["_0"]
                assert event["tokens"]["_0"], event
                tokens.extend(event["tokens"]["_0"])

        try:
            assert "hello" in call(1, "hello", contractVersion=1)
            model = {"id": "test", "directory": Path(directory).resolve().as_uri()}
            opened = call(2, "open", engine="magnitude", model=model)
            assert "opened" in opened, opened
            handle = opened["opened"]["model"]
            prompt = call(3, "tokenize", model=handle, text="The capital of France is")["tokens"]["_0"]

            def generate(request_id, **sampling):
                request = dict(promptTokens=prompt, maxTokens=5, stopTokens=[], seed=2**64 - 1, **sampling)
                tokens, _ = call(request_id, "generate", model=handle, request=request)
                return tokens

            sampled = generate(4, temperature=1)
            assert len(sampled) == 5
            assert generate(5, temperature=1, topP=0, topK=2**40) == sampled
            greedy = generate(6, temperature=0, topP=0)
            assert len(greedy) == 5
            assert generate(7, temperature=1, topK=1) == greedy
            for request_id, limit in enumerate((0, -1, -(2**63)), 8):
                request = dict(promptTokens=prompt, maxTokens=limit)
                tokens, completion = call(request_id, "generate", model=handle, request=request)
                assert tokens == []
                assert completion == {
                    "reason": {"length": {}}, "stopToken": None,
                    "generatedTokenCount": 0, "promptTokenCount": 0, "cachedPromptTokenCount": 0,
                    "promptTime": 0, "generationTime": 0,
                }, completion
            # Ask for the first greedy token as a stop. The worker must
            # report its ID without publishing it to the caller.
            request = dict(promptTokens=prompt, maxTokens=5, temperature=0, stopTokens=[greedy[0]])
            tokens, completion = call(11, "generate", model=handle, request=request)
            assert tokens == [] and completion["generatedTokenCount"] == 0
            assert completion["reason"] == {"stop": {}} and completion["stopToken"] == greedy[0]
            assert call(12, "close", model=handle) == {"done": {}}
        finally:
            worker.stdin.close()
            worker.wait()
            timer.cancel()
        if expired:
            raise TimeoutError(f"Magnitude live check timed out after {timeout}s during shutdown")
        assert worker.returncode == 0
    print("Magnitude live sampling checks passed")


if __name__ == "__main__":
    check(sys.argv[1])
    check_packages(sys.argv[1])
    if len(sys.argv) > 2:
        check_sampling(sys.argv[1], sys.argv[2])
