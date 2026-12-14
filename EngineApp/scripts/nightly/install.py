"""Install the 02:00 local, per-user LaunchAgent from a reviewed commit."""
import argparse
import fcntl
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

import nightly
import releases

LABEL = "com.starlingprotocol.enginerouter.nightly"
ROOT = Path(__file__).resolve().parents[3]


def agent(root, state, commit):
    entry = state / "runtime" / commit / "EngineApp/scripts/nightly/nightly.py"
    return {
        "Label": LABEL,
        "ProgramArguments": ["/usr/bin/python3", "-B", str(entry), "--state", str(state),
                             "--commit", commit],
        "WorkingDirectory": str(root),
        "StartCalendarInterval": {"Hour": 2, "Minute": 0},
        "EnvironmentVariables": {"PATH": nightly.ENV_PATH, "LC_ALL": "en_US.UTF-8"},
        "StandardOutPath": str(state / "launch.log"),
        "StandardErrorPath": str(state / "error.log"),
        "ProcessType": "Background",
        "Umask": 0o077,
    }


def verify(state):
    for name in ("tools/0.17.0/zig", "tools/0.17.1/zig", "tools/rust/bin/cargo",
                 "models/LFM2 350M/model.gguf",
                 "models/MiMo-V2.6-Distill-Qwen-9B-OptiQ-4bit/config.json"):
        if not (state / name).is_file():
            raise ValueError(f"Missing {state / name}")
    for name in releases.ENGINES:
        if not (state / "baseline" / name).is_dir():
            raise ValueError(f"Missing baseline engine {name}")


def install(root, state, commit, path, domain):
    plist = agent(root, state, commit)
    old = path.read_bytes() if path.exists() else None
    if old:
        prior = plistlib.loads(old)
        if (prior.get("Label"), prior.get("WorkingDirectory")) != (LABEL, str(root)):
            raise ValueError(f"Refusing to replace unrelated {path}")
    service = f"{domain}/{LABEL}"
    running = subprocess.run(["launchctl", "print", service], stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL).returncode == 0
    if running and not old:
        raise ValueError(f"Another service already owns {LABEL}")
    path.parent.mkdir(exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        plistlib.dump(plist, f)
    if running:
        subprocess.run(["launchctl", "bootout", service], check=True)
    try:
        os.replace(f.name, path)
        subprocess.run(["launchctl", "bootstrap", domain, path], check=True)
    except Exception:
        if old:
            path.write_bytes(old)
            if running:
                subprocess.run(["launchctl", "bootstrap", domain, path])
        else:
            path.unlink(missing_ok=True)
        raise
    print(f"Installed {service} at 02:00 local time. Logs in {state}")


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepare", action="store_true", help="Stage an immutable checkout only")
    args = parser.parse_args()
    ROOT.relative_to(Path.home() / ".codex/worktrees")
    os.chdir(ROOT)
    state = ROOT / ".build/Nightly"
    verify(state)
    with (state / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        prepare(state, args)


def prepare(state, args):
    commit = releases.sha(subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip())
    if subprocess.check_output(["git", "status", "--porcelain"]):
        sys.exit("Commit or isolate local edits before installing nightly automation.")
    dest = state / "runtime" / commit
    if not dest.exists():
        dest.parent.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
            source = Path(tmp) / "source"
            nightly.snapshot(commit, source)
            source.rename(dest)
    tool = state / "tools/build-engine"
    shutil.copy2(dest / "EngineApp/scripts/nightly/build-engine", tool.with_suffix(".new"))
    os.replace(tool.with_suffix(".new"), tool)
    print(f"Prepared {commit} in {state}")
    if not args.prepare:
        install(ROOT, state, commit, Path.home() / f"Library/LaunchAgents/{LABEL}.plist",
                f"gui/{os.getuid()}")


if __name__ == "__main__":
    main()
