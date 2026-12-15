"""Install the 02:00 local, per-user LaunchAgent from a reviewed commit."""
import argparse
from contextlib import ExitStack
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


def private_state(path):
    if not path.is_absolute() or path.is_symlink() or not path.is_dir():
        raise ValueError(f"Expected an absolute, private state directory at {path}")
    info = path.stat()
    if info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError(f"State must belong to this user with mode 0700: {path}")
    return path.resolve()


def accepted(state):
    good = state / "good"
    if not good.is_symlink():
        if good.exists():
            raise ValueError(f"Expected a relative good link in {state}")
        return None
    inputs = good.resolve(strict=True)
    if os.path.isabs(os.readlink(good)) or inputs.parent.parent != state / "runs" or inputs.name != "inputs":
        raise ValueError(f"Expected a relative good link into {state}/runs")
    record = nightly.read(inputs.parent / "out/verified.json")
    if not record or str(record["build"]) != inputs.parent.name:
        raise ValueError(f"Missing or mismatched verification receipt in {inputs.parent}")
    return record


def check_migration(previous, state):
    # Stage the copy separately. Do not replace the old agent if it advanced
    # between that copy and taking the locks on the two state directories.
    for name in ("counter.json", "published.json"):
        if nightly.read(state / name, 0) < nightly.read(previous / name, 0):
            raise ValueError(f"Copy the current {name} before migrating")
    old = accepted(previous)
    new = accepted(state)
    if old and (not new or new["build"] < old["build"] or
                (new["build"] == old["build"] and new != old)):
        raise ValueError("Missing or stale last verified build in destination state")


def check_agent(prior, state):
    # Legacy installs used the checkout as cwd. A matching label alone
    # must never authorize replacing a job from another state directory.
    roots = {str(state / "source.git")}
    if state.name == "Nightly" and state.parent.name == ".build":
        roots.add(str(state.parent.parent))
    args = prior.get("ProgramArguments", [])
    cwd = prior.get("WorkingDirectory")
    if (prior.get("Label") != LABEL or cwd not in roots or not args
            or args != agent(cwd, state, releases.sha(args[-1]))["ProgramArguments"]):
        raise ValueError("Refusing to replace a different LaunchAgent. Check --previous-state.")


def install(state, commit, path, domain, previous=None):
    plist = agent(state / "source.git", state, commit)
    if path.is_symlink():
        raise ValueError(f"Refusing to replace linked agent {path}")
    old = path.read_bytes() if path.exists() else None
    if old is not None:
        check_agent(plistlib.loads(old), previous or state)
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


def pin_store(state, commit):
    # A local fetch transfers independent objects. Do not use alternates or
    # retain a remote pointing at the checkout that supplied this release.
    store = state / "source.git"
    if not store.exists():
        store.mkdir(mode=0o700)
        subprocess.run(["git", "init", "--quiet", "--bare", "--template=", store], check=True)
    private_state(store)
    git = ["git", "-C", store]
    if ((store / "objects").is_symlink() or (store / "objects/info/alternates").exists() or
            subprocess.check_output([*git, "rev-parse", "--is-bare-repository"]).strip() != b"true"):
        raise ValueError(f"Expected a self-contained bare repository in {store}")
    commits = [commit]
    last = accepted(state)
    if last and last["commit"] != commit:
        commits.append(releases.sha(last["commit"]))
    for rev in commits:
        ref = f"refs/heads/reviewed/{rev}"
        if subprocess.run([*git, "show-ref", "--verify", "--quiet", ref]).returncode:
            subprocess.run([*git, "fetch", "--quiet", "--no-tags", "--no-recurse-submodules",
                            "--no-write-fetch-head", ROOT, f"{rev}:{ref}"], check=True)
        if subprocess.check_output([*git, "rev-parse", ref], text=True).strip() != rev:
            raise ValueError(f"Unexpected source revision for {ref}")
    return store


def prepare(state):
    commit = releases.sha(subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip())
    if subprocess.check_output(["git", "status", "--porcelain"]):
        sys.exit("Commit or isolate local edits before installing nightly automation.")
    store = pin_store(state, commit)
    dest = state / "runtime" / commit
    if dest.parent.is_symlink() or (state / "tools").is_symlink():
        raise ValueError("Runtime and tools must stay in the builder state")
    dest.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        source = Path(tmp) / "source"
        archive = subprocess.check_output(["git", "-C", store, "archive", "--format=tar", commit])
        source.mkdir()
        subprocess.run(["tar", "-xf", "-", "-C", source], input=archive, check=True)
        if dest.is_symlink() or (dest.exists() and subprocess.run(
                ["git", "diff", "--no-index", "--quiet", source, dest]).returncode):
            raise ValueError(f"Cached runtime differs from the reviewed source in {dest}")
        if not dest.exists():
            source.rename(dest)
        tool = Path(tmp) / "build-engine"
        shutil.copy2(dest / "EngineApp/scripts/nightly/build-engine", tool)
        os.replace(tool, state / "tools/build-engine")
    print(f"Prepared {commit} in {state}")
    return commit


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepare", action="store_true", help="Stage an immutable checkout only")
    parser.add_argument("--state", type=Path, default=ROOT / ".build/Nightly",
                        help="Absolute path to a private, persistent state directory")
    parser.add_argument("--previous-state", type=Path, help="Existing agent state during migration")
    args = parser.parse_args()
    ROOT.relative_to(Path.home() / ".codex/worktrees")
    os.chdir(ROOT)
    state = private_state(args.state)
    previous = private_state(args.previous_state) if args.previous_state else None
    with ExitStack() as locks:
        for directory in {state, previous or state}:
            lock = locks.enter_context((directory / "lock").open("a"))
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        verify(state)
        if previous:
            check_migration(previous, state)
        commit = prepare(state)
        if not args.prepare:
            install(state, commit, Path.home() / f"Library/LaunchAgents/{LABEL}.plist",
                    f"gui/{os.getuid()}", previous)


if __name__ == "__main__":
    main()
