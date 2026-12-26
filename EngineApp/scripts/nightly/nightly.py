"""Local Mac Studio driver. Only validate on changes to upstream stable pins."""
import argparse
from datetime import datetime
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

import publish
import releases

HERE = Path(__file__).resolve().parent
ENV_PATH = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
PROJECT = "EngineApp/EngineRouter.xcodeproj/project.xcproj"
OPERATIONAL = (ValueError, OSError, KeyError, TypeError, subprocess.SubprocessError)


def write(path, data):
    temp = path.with_suffix(".new")
    temp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    os.replace(temp, path)


def read(path, default=None):
    return json.loads(path.read_bytes()) if path.exists() else default


def environment(state):
    return {"PATH": f"{state}/tools/rust/bin:{ENV_PATH}", "LC_ALL": "en_US.UTF-8",
            "HOME": str(Path.home()), "USER": Path.home().name,
            "GIT_TERMINAL_PROMPT": "0", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1", "PYTHONDONTWRITEBYTECODE": "1"}


def validate(source, engine, state, inputs, out, build, version, log):
    command = ["/bin/bash", HERE / "validate.sh", engine, state, inputs, out, str(build), version]
    with log.open("w") as output:
        with subprocess.Popen(command, cwd=source, env=environment(state), stdin=subprocess.DEVNULL,
                              stdout=output, stderr=subprocess.STDOUT, start_new_session=True) as job:
            try:
                status = job.wait(timeout=5400)
            except BaseException:
                os.killpg(job.pid, signal.SIGKILL)
                raise
            if status:
                raise subprocess.CalledProcessError(status, command)


def snapshot(commit, dest, pins=None):
    dest.mkdir()
    data = subprocess.check_output(["git", "archive", "--format=tar", releases.sha(commit)])
    subprocess.run(["tar", "-xf", "-", "-C", dest], input=data, check=True)
    if pins:
        releases.materialize(dest, pins)


def changed(old, new):
    current = releases.version(old["version"])
    offered = releases.version(new["version"])
    if current == offered and old["revision"] != new["revision"]:
        raise ValueError(f"Release tag {new['tag']} was moved. Review manually.")
    return offered > current and old["revision"] != new["revision"]


def allocate(state, project, previous):
    text = project.read_text()
    version, = re.findall(r'"MARKETING_VERSION": "([0-9.]+)"', text)
    number, = re.findall(r'"CURRENT_PROJECT_VERSION": "([0-9]+)"', text)
    if previous and releases.version(version) <= releases.version(previous["version"]):
        major, minor, patch = releases.version(previous["version"])
        version = f"{major}.{minor}.{patch + 1}"
    releases.version(version)
    build = max(int(number), (previous or {}).get("build", 0), read(state / "counter.json", 0)) + 1
    write(state / "counter.json", build)
    return build, version


def fingerprint(log):
    """Quarantine only matching build/adapter failures, never runner outages."""
    text = log.read_text(errors="replace")
    if re.search(r"timed? out|network|resolve host|connection (?:reset|refused)|HTTP [45]\d\d|"
                 r"returned error|rate limit|authorization|provisioning|signing|keychain|"
                 r"operation not permitted|permission denied|no space left|missing inference|"
                 r"could not resolve package|requires Zig|checksum|FAILED.*SHA|"
                 r"unavailable|xcrun: error|disk full|command not found", text, re.I):
        return None
    stages = re.findall(r"^Running ([\w-]+)$", text, re.M)
    if not stages or stages[-1] not in ("native", "privacy", "adapter", "lifecycle") and not stages[-1].startswith("packaged-"):
        return None
    error = re.search(r"patch failed|patch does not apply|hunk #\d+ failed|conflict in |"
                      r"applied patch to .+ with conflicts\.|ValueError: Home path found in |"
                      r"\d+ out of \d+ hunks? failed\b|"
                      r"error\[E\d+\]|error: |panic:|fatal error|segmentation fault|"
                      r"crash(?:ed)?|EXC_BAD_ACCESS|recorded an issue|assertionerror|abort trap", text, re.I)
    if not error:
        return None
    diagnostic = text[error.start():].splitlines()[0].strip()
    diagnostic = re.sub(r"test-[A-Za-z0-9_-]+|0x[0-9a-f]+", "*", diagnostic)
    return f"{stages[-1]}:{diagnostic[:320]}"


def attempt(state, run, root, name, pins, good, build, version, commit):
    """Start each retry with clean inputs. Never mutate the working set."""
    source = run / name
    snapshot(commit, source, pins)
    first = None
    for index in (1, 2):
        log = run / f"{name}-{index}.log"
        with tempfile.TemporaryDirectory(dir=run, prefix="test-") as tmp:
            work = Path(tmp)
            inputs = work / "inputs"
            inputs.mkdir()
            for other in pins:
                if other != name:
                    subprocess.run(["cp", "-cR", good / other, inputs / other], check=True)
            try:
                validate(source, name, state, inputs, work / "out", build, version, log)
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
                reason = None if isinstance(exc, subprocess.TimeoutExpired) else fingerprint(log)
                if index == 2:
                    if reason and reason == first:
                        return log
                    raise RuntimeError(f"Validation inconclusive. See {log}") from exc
                first = reason
            else:
                (inputs / name).rename(root / name)
                return None
        time.sleep(10)


def repair(state, run, name, pin, original, log, commit):
    if (state / "disable-repair").exists():
        return
    # Never feed a failed build's modified tree to the repair assistant.
    source = run / ("repair-" + name)
    snapshot(commit, source, {**original, name: pin})
    env = environment(state)
    env["PATH"] += f":{Path.home()}/.local/bin"
    subprocess.run([sys.executable, "-B", HERE / "repair.py", "--state", state,
                    "--source", source, "--engine", name, "--log", log, "--commit", commit],
                   check=True, timeout=7500, env=env)


def promote(state, run, record):
    out = run / "out"
    record["appHash"] = publish.app_hash(out / "EngineRouter.app")
    archive = out / "EngineRouter.xcarchive/Products/Applications/EngineRouter.app"
    publish.validate_app(archive, record)
    write(out / "verified.json", record)
    link = state / "good.new"
    link.unlink(missing_ok=True)
    link.symlink_to((run / "inputs").relative_to(state))
    os.replace(link, state / "good")


def publish_pending(state, good, record):
    if not record:
        return "disabled"
    local = (state / "publication.json").is_file()
    inbox = read(state / "signing-inbox.json")
    if not local and not inbox:
        return "disabled"
    if local and inbox:
        raise ValueError("Choose either a signing inbox or local publication")
    if read(state / "published.json", 0) >= record["build"]:
        return "published"
    out = good.parent / "out"
    if inbox:
        import handoff
        handoff.enqueue(Path(inbox["path"]), out, record)
        return "queued"
    subprocess.run([sys.executable, "-B", HERE / "publish.py", "--state", state, "--out", out,
                    "--version", record["version"], "--build", str(record["build"]),
                    "--commit", record["commit"]], env=environment(state), timeout=5400, check=True)
    write(state / "published.json", record["build"])
    return "published"


def poll(pins, quarantined, commit, status):
    pending = {}
    for name, old in pins.items():
        try:
            new = releases.discover(name)
            status["observed"][name] = new
            if not changed(old, new):
                continue
            if key(commit, name, new) in quarantined:
                status["held"].append(name)
                continue
            releases.checksum(name, new)
            pending[name] = new
        except OPERATIONAL as exc:
            status["errors"].append(f"{name} release check failed. {exc}")
    return pending


def key(commit, name, pin):
    return f"{commit}/{name}/{pin['revision']}"


def pipeline(state, commit, status, check=False, bootstrap=False):
    root = state / "runtime" / commit
    original = releases.baseline(root)
    good = (state / "good").resolve(strict=True) if (state / "good").is_symlink() else state / "baseline"
    last = read(good.parent / "out/verified.json")
    if good != state / "baseline" and not last:
        raise ValueError("Missing last successful verification receipt")
    # A new helper or bridge invalidates cached native outputs. The installer
    # requires the matching baseline to be staged before re-enabling polling.
    revalidate = False
    if last and last["commit"] != commit:
        # Changing the scheduler alone must not trigger an empty release.
        diff = subprocess.run(["git", "diff", "--quiet", last["commit"], commit, "--",
                               ".", ":(exclude)EngineApp/scripts/nightly"])
        if diff.returncode not in (0, 1):
            diff.check_returncode()
        revalidate = bool(diff.returncode)
        diff = subprocess.run(["git", "diff", "--quiet", last["commit"], commit, "--", "Helpers"])
        if diff.returncode:
            if not bootstrap:
                raise ValueError("Helper sources changed. Stage matching native inputs and run --bootstrap.")
            good = state / "baseline"
    pins = last["pins"].copy() if last and good != state / "baseline" else original.copy()
    status["pins"] = pins
    status["build"] = last["build"] if last else None
    quarantine_file = state / "quarantine.json"
    held = read(quarantine_file, {})
    # Finish a previous upload before a newer verified build can replace "good".
    if not check and last and last["commit"] == commit and not bootstrap:
        status["publication"] = publish_pending(state, good, last)
    pending = poll(pins, held, commit, status)
    status["pending"] = list(pending)
    if check:
        status["result"] = "checked"
        return
    if pending or bootstrap or revalidate:
        build, version = allocate(state, root / PROJECT, last)
        status["attemptedBuild"] = build
        run = state / "runs" / str(build)
        inputs = run / "inputs"
        inputs.mkdir(parents=True)
        selected = []
        failed = []
        for name, pin in pending.items():
            try:
                failure = attempt(state, run, inputs, name, {**pins, name: pin}, good,
                                  build, version, commit)
                if failure:
                    held[key(commit, name, pin)] = {"log": str(failure), "pin": pin}
                    write(quarantine_file, held)
                    status["held"].append(name)
                    status["errors"].append(f"Quarantined {name} {pin['tag']}. See {failure}")
                    failed.append((name, pin, failure))
                else:
                    selected.append(name)
            except OPERATIONAL + (RuntimeError,) as exc:
                status["errors"].append(f"{name} deferred. {exc}")

        try:
            if selected or bootstrap or revalidate:
                accepted = {**pins, **{n: pending[n] for n in selected}}
                for name in pins.keys() - set(selected):
                    subprocess.run(["cp", "-cR", good / name, inputs / name], check=True)
                source = run / "source"
                snapshot(commit, source, accepted)
                out = run / "out"
                try:
                    validate(source, "bundle", state, inputs, out, build, version, run / "bundle.log")
                    record = {"version": version, "build": build, "pins": accepted, "commit": commit}
                    promote(state, run, record)
                    good, last = inputs, record
                    status.update(pins=accepted, build=build, result="verified", upgraded=selected)
                finally:
                    # Keep receipts, archives and logs. Cloned fixtures and build
                    # intermediates can occupy tens of gigabytes per run.
                    for name in ("fixture", "Contracts", "Derived", "Packages", "PackageSources"):
                        directory = out / name
                        if directory.is_dir() and not directory.is_symlink():
                            shutil.rmtree(directory)
        finally:
            # A failed bundle must not strand a quarantine that future polls skip.
            for name, pin, log in failed:
                try:
                    repair(state, run, name, pin, original, log, commit)
                except OPERATIONAL as exc:
                    if isinstance(exc, subprocess.CalledProcessError) and exc.returncode == os.EX_TEMPFAIL:
                        status["errors"].append(f"{name} repair deferred. Codex usage limit reached.")
                    else:
                        status["errors"].append(f"{name} repair needs review. {exc}")
    if "publication" not in status or status["result"] == "verified" or bootstrap:
        status["publication"] = publish_pending(state, good, last)


def notify(message, repeated):
    program = 'on run argv\n display notification (item 1 of argv) with title "EngineRouter nightly"'
    if repeated:
        program += ' sound name "Basso"'
    subprocess.run(["/usr/bin/osascript", "-e", program + "\nend run", message], check=True, timeout=15)


def record_status(state, status):
    """Leave an actionable local record even if macOS silences notifications."""
    path = state / "attention.json"
    errors, held = status["errors"], status["held"]
    if not errors and not held:
        write(state / "status.json", status)
        path.unlink(missing_ok=True)
        return

    try:
        previous = read(path, {})
        count = previous.get("consecutiveRuns", 0) + 1
    except (ValueError, AttributeError, TypeError):
        # A damaged alert must not suppress the next status or notification.
        previous, count = {}, 1
    build = status.get("attemptedBuild")
    label = f"Build {build}" if build else "Nightly"
    # Never put raw exceptions, local paths or candidate-provided text on the lock screen.
    if status["result"] == "failed":
        reason = "failed privacy validation" if any("Home path found" in e for e in errors) else "failed"
    elif held:
        reason = "has quarantined updates"
    else:
        reason = "needs review"
    message = f"{label} {reason}."
    if held:
        message += " Held " + ", ".join(held) + "."
    if any("Codex usage limit" in e for e in errors):
        message += " Repair quota exhausted."
    if count > 1:
        message += f" {count} consecutive runs need attention."
    message += " See Nightly/status.json."
    alert = {"since": previous.get("since", status["started"]), "last": status["finished"],
             "consecutiveRuns": count, "message": message}
    status["attention"] = alert
    write(state / "status.json", status)
    write(path, alert)
    print(message, file=sys.stderr)
    try:
        notify(message, count > 1)
    except (OSError, subprocess.SubprocessError) as exc:
        alert["notificationError"] = type(exc).__name__
        print(f"Nightly notification failed ({type(exc).__name__})", file=sys.stderr)
        write(path, alert)
        write(state / "status.json", status)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", required=True, type=Path)
    parser.add_argument("--commit", required=True, type=releases.sha)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--check", action="store_true", help="Poll only, without touching the ledger")
    group.add_argument("--bootstrap", action="store_true", help="Run full validation even without updates")
    args = parser.parse_args()
    state = args.state.resolve(strict=True)
    status = {"started": datetime.now().astimezone().isoformat(), "commit": args.commit,
              "observed": {}, "held": [], "errors": [], "result": "unchanged"}
    with (state / "lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit("Another EngineRouter update is already running.")
        try:
            pipeline(state, args.commit, status, args.check, args.bootstrap)
        except Exception as exc:
            status["errors"].append(f"{type(exc).__name__} {exc}")
            status["result"] = "failed"
        status["finished"] = datetime.now().astimezone().isoformat()
        if not args.check:
            record_status(state, status)
        print(json.dumps(status, indent=2), flush=True)
        if status["errors"]:
            sys.exit(1)


if __name__ == "__main__":
    main()
