"""Deliver verified builds to an isolated release account without sharing credentials."""

import argparse
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

import publish as p
import releases

LABEL = "com.starlingprotocol.enginerouter.publisher"


def enqueue(inbox, out, record):
    """Builder only. Expose a complete archive and receipt together, never a live build tree."""
    p.require(inbox.is_absolute() and inbox.is_dir() and not inbox.is_symlink(), "Invalid signing inbox")
    public = p.receipt(out, record["commit"], record["version"], record["build"])
    destination = inbox / str(public["build"])
    if destination.exists():
        p.require(json.loads((destination / "verified.json").read_bytes()) == public,
                  "Different build already in signing inbox")
        return
    with tempfile.TemporaryDirectory(dir=inbox) as tmp:
        batch = Path(tmp) / "batch"
        batch.mkdir()
        archive = batch / "EngineRouter.xcarchive"
        # Copy as regular files, preserving executable bits and internal links.
        shutil.copytree(out / archive.name, archive, symlinks=True, copy_function=shutil.copy)
        p.validate_app(archive / p.ARCHIVE_APP, public)
        (batch / "verified.json").write_text(json.dumps(public))
        batch.rename(destination)


def check_accounts(state, inbox):
    p.require(state.stat().st_uid == os.getuid() and not state.stat().st_mode & 0o077,
              "Signing state must be private")
    p.require(inbox.stat().st_uid != os.getuid() and not os.access(inbox, os.W_OK),
              "Use a separate signing account with read-only access to the builder's inbox")


def consume(state, inbox, commit):
    """Signer only. Sign a private copy using the signer's pinned release policy."""
    check_accounts(state, inbox)
    marker = state / "published.json"
    with (state / "signer.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        last = json.loads(marker.read_bytes()) if marker.exists() else 0
        pending = sorted(int(f.name) for f in inbox.iterdir() if f.name.isascii() and f.name.isdecimal()
                         and int(f.name) > last)
        if not pending:
            return
        config, options = p.configuration(state)
        for build in pending:
            batch = inbox / str(build)
            receipt = batch / "verified.json"
            p.require(batch.is_dir() and not batch.is_symlink() and not receipt.is_symlink(),
                      "Invalid signing batch")
            data = json.loads(receipt.read_bytes())
            record = p.receipt(batch, commit, data["version"], build)
            with tempfile.TemporaryDirectory(dir=state) as tmp:
                out = Path(tmp)
                archive = out / "EngineRouter.xcarchive"
                source = batch / archive.name
                p.require(source.is_dir() and not source.is_symlink(), "Invalid archive directory")
                shutil.copytree(source, archive, symlinks=True, copy_function=shutil.copy)
                for link in archive.rglob("*"):
                    if link.is_symlink():
                        p.require(not os.path.isabs(os.readlink(link)), "Absolute archive link")
                        link.resolve(strict=True).relative_to(archive)
                p.publish(state, out, record, config, options)
            temp = marker.with_suffix(".new")
            temp.write_text(str(build) + "\n")
            os.replace(temp, marker)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", type=Path, required=True)
    parser.add_argument("--inbox", type=Path, required=True)
    parser.add_argument("--commit", type=releases.sha, required=True)
    parser.add_argument("--plist", action="store_true", help="Print the signing LaunchAgent plist")
    args = parser.parse_args()
    state = args.state.resolve(strict=True)
    inbox = args.inbox.resolve(strict=True)
    if args.plist:
        spec = {"Label": LABEL, "StartInterval": 600, "RunAtLoad": True, "Umask": 0o077,
                "ProgramArguments": ["/usr/bin/python3", "-B", str(Path(__file__).resolve()),
                                     "--state", str(state), "--inbox", str(inbox), "--commit", args.commit],
                "StandardOutPath": str(state / "publisher.log"), "StandardErrorPath": str(state / "publisher.err")}
        sys.stdout.buffer.write(plistlib.dumps(spec))
        return
    try:
        consume(state, inbox, args.commit)
    except Exception as exc:
        # Avoid repeated alerts every ten minutes for the same problem.
        error = state / "publisher-error.txt"
        message = str(exc)
        if not error.exists() or error.read_text() != message:
            error.write_text(message)
            subprocess.run(["/usr/bin/osascript", "-e",
                            'display notification "Check publisher-error.txt" with title "EngineRouter nightly"'],
                           timeout=15, check=False)
        raise
    (state / "publisher-error.txt").unlink(missing_ok=True)


if __name__ == "__main__":
    main()
