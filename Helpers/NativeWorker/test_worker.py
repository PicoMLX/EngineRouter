"""Exercise the worker protocol with metadata only. Never open a model."""
import json
import struct
import subprocess
import sys
import tempfile
from pathlib import Path


def check(binary, config, draft):
    description = json.loads(subprocess.check_output([binary, "--describe-engine"], timeout=15))
    name = description["name"]
    assert name in {"layr", "splash"} and binary.name == f"enginerouter-{name}"
    assert description["isExclusive"] and not description["acceptsMemoryLimit"]
    assert "qwen4_moe" in description["modelSupport"]["architectures"]
    assert {"seed", "topK", "minP"} <= set(description["samplingSettings"])
    with tempfile.TemporaryDirectory(prefix="Qwen é ") as directory, subprocess.Popen(
        [binary, "--serve-engine"], stdin=subprocess.PIPE, stdout=subprocess.PIPE
    ) as process:
        request_id = 0

        def call(method, **args):
            nonlocal request_id
            request_id += 1
            data = json.dumps({"id": request_id, "call": {method: args}}).encode()
            process.stdin.write(struct.pack(">I", len(data)) + data)
            process.stdin.flush()
            length, = struct.unpack(">I", process.stdout.read(4))
            reply = json.loads(process.stdout.read(length))
            assert reply["id"] == request_id
            return reply["result"]

        root = Path(directory)
        model = {"engine": name, "model": {"id": "test", "directory": root.as_uri()}}
        greeting = call("hello", contractVersion=1, app="tests")["hello"]
        assert greeting["engines"][0]["name"] == name
        assert greeting["version"] == description["buildInfo"]["revision"]
        assert not call("canServe", **model)["bool"]["_0"]
        assert "failure" in call("loadBytes", **model)
        for file in ("model.safetensors", "tokenizer_config.json", "tokenizer.json"):
            (root / file).write_bytes(b"{}")
        (root / "config.json").write_bytes(config.read_bytes())
        assert call("canServe", **model)["bool"]["_0"] == (name == "layr")
        (root / "draft").mkdir()
        (root / "draft" / "model.safetensors").write_bytes(b"{}")
        (root / "draft" / "config.json").write_bytes(draft.read_bytes())
        assert call("canServe", **model)["bool"]["_0"], name
        size = call("loadBytes", **model)["number"]["_0"]
        assert size == (4 if name == "splash" else (2 << 30) + 2)
        if name == "layr":
            for field in ("vocab_size", "quantization"):
                invalid = json.loads(config.read_bytes())
                if field == "vocab_size":
                    invalid.get("text_config", invalid).pop(field)
                else:
                    invalid["quantization_config"] = invalid.pop(field)
                (root / "config.json").write_text(json.dumps(invalid))
                assert "failure" in call("loadBytes", **model), field
        (root / "config.json").write_text('{"model_type":"unsupported"}')
        assert not call("canServe", **model)["bool"]["_0"]
        if name == "splash":
            (root / "config.json").write_bytes(config.read_bytes())
            (root / "target").mkdir()
            (root / "model.safetensors").rename(root / "target" / "model.safetensors")
            (root / "model.json").write_text(json.dumps(dict(
                version=1, model="test", target_format="mlx-affine", vision_format="none")))
            assert call("canServe", **model)["bool"]["_0"]
            (root / "draft" / "config.json").write_text("{}")
            assert not call("canServe", **model)["bool"]["_0"]
        process.stdin.close()
        assert process.wait(timeout=10) == 0
    print(name, "metadata and worker checks passed")


if __name__ == "__main__":
    for worker in sys.argv[3:]:
        check(Path(worker), Path(sys.argv[1]), Path(sys.argv[2]))
