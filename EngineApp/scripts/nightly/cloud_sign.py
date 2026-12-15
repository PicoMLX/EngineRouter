"""Cloud-managed Developer ID export from a tested archive, using Xcode's signed-in team."""

import datetime
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import subprocess
import tempfile
import time


APP = Path("Products/Applications/EngineRouter.app")
# 32- and 64-bit thin and universal Mach-O headers, in either byte order.
MACH_O = {bytes.fromhex(v) for v in ("feedface", "feedfacf", "cefaedfe", "cffaedfe",
                                      "cafebabe", "cafebabf", "bebafeca", "bfbafeca")}


def _environment():
    return {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(Path.home()),
            "USER": pwd.getpwuid(os.getuid()).pw_name, "LC_ALL": "en_US.UTF-8"}


def _verify_code(app):
    import publish as p

    requirement = (f'=anchor apple generic and certificate leaf[subject.OU] = "{p.TEAM}" and '
                   'certificate leaf[field.1.2.840.113635.100.6.1.13] exists')
    for path in app.rglob("*"):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as stream:
            if stream.read(4) not in MACH_O:
                continue
        p.run("codesign", "--verify", "--strict", "--all-architectures", "-R", requirement, path)
        slices = p.run("lipo", "-archs", path).decode().split()
        p.require(slices, f"Missing architectures in {path.name}")
        for arch in slices:
            details = subprocess.check_output(
                ["/usr/bin/codesign", "-dvvv", "--arch", arch, path], cwd="/",
                env=_environment(), stdin=subprocess.DEVNULL, stderr=subprocess.STDOUT)
            p.require(re.search(rb"^Timestamp=.+", details, re.M),
                      f"Missing secure timestamp on {path.name} ({arch})")
            # Hardened runtime applies to the host process. Xcode may retain
            # a Swift compatibility dylib without this executable flag.
            if not re.search(rb"^CodeDirectory .*flags=.*\bruntime\b", details, re.M):
                header = p.run("otool", "-arch", arch, "-hv", path)
                p.require(b"DYLIB" in header.split(), f"Missing hardened runtime on {path.name} ({arch})")


def verify(app: Path, record: dict) -> str:
    """Check the notarized export and, separately, the extracted release ZIP."""
    import publish as p

    p.require(app.is_dir() and not app.is_symlink(), "Expected the exported EngineRouter.app")
    minimum = p.validate_app(app, record, exported=True)
    profile = plistlib.loads(p.run("security", "cms", "-D", "-i", app / "Contents/embedded.provisionprofile"))
    ent = profile["Entitlements"]
    p.require(profile["ExpirationDate"] > datetime.datetime.utcnow()
              and profile.get("ProvisionsAllDevices") is True and not profile.get("ProvisionedDevices")
              and p.TEAM in profile["TeamIdentifier"]
              and ent.get("com.apple.application-identifier") == f"{p.TEAM}.{p.BUNDLE}"
              and "group.com.starlingprotocol.pico" in ent.get("com.apple.security.application-groups", []),
              "Expected an unexpired Developer ID distribution profile for EngineRouter and Pico")
    _verify_code(app)
    # Xcode staples the ticket as part of -exportNotarizedApp.
    p.run("xcrun", "stapler", "validate", app)
    p.run("spctl", "--assess", "--type", "execute", app)
    return minimum


def _xcode(cloud, phase, *args):
    """Only Xcode's explicit still-processing response warrants polling."""
    log = cloud / (phase + ".log")
    try:
        with log.open("xb" if phase == "submit" else "wb") as output:
            result = subprocess.run(["/usr/bin/xcodebuild", *args, "-allowProvisioningUpdates"],
                                    cwd=cloud, env=_environment(), stdin=subprocess.DEVNULL,
                                    stdout=output, stderr=subprocess.STDOUT, timeout=1200)
    except subprocess.TimeoutExpired as error:
        raise ValueError(f"Xcode {phase} timed out. Inspect {log} before retrying.") from error
    if result.returncode == 0:
        return True
    if (phase == "finish" and result.returncode == 65
            and b"is processing and not ready for distribution" in log.read_bytes()):
        return False
    raise ValueError(f"Xcode {phase} failed. Inspect {log} and the archive's Submissions directory.")


def _prepare(cloud, archive, record):
    import publish as p

    with tempfile.TemporaryDirectory(dir=cloud.parent) as directory:
        stage = Path(directory) / "cloud"
        stage.mkdir(mode=0o700)
        copy = stage / "EngineRouter.xcarchive"
        p.run("/bin/cp", "-R", archive, copy)
        # The archive comes from the build account. Never use external files
        # through an archive symlink on the signing account.
        for link in copy.rglob("*"):
            if link.is_symlink():
                p.require(not os.path.isabs(os.readlink(link)), "Absolute link in submitted archive")
                link.resolve(strict=True).relative_to(copy)
        metadata = plistlib.loads((copy / "Info.plist").read_bytes())
        p.require((copy / APP).resolve() == copy / APP
                  and metadata["ApplicationProperties"]["ApplicationPath"] == "Applications/EngineRouter.app"
                  and not metadata.get("Distributions") and not (copy / "Submissions").exists()
                  and list((copy / "Products").iterdir()) == [copy / "Products/Applications"]
                  and list((copy / "Products/Applications").iterdir()) == [copy / APP],
                  "Expected a fresh EngineRouter archive with exactly one application")
        p.validate_app(copy / APP, record)
        options = dict(teamID=p.TEAM, method="developer-id", destination="upload",
                       signingStyle="automatic", stripSwiftSymbols=False,
                       manageAppVersionAndBuildNumber=False, uploadSymbols=False)
        (stage / "NotarizeOptions.plist").write_bytes(plistlib.dumps(options))
        (stage / "verified.json").write_text(json.dumps(record, sort_keys=True))
        # Publish the reservation before starting the upload. Xcode stores
        # the submission ID and signed app inside this copy of the archive.
        stage.rename(cloud)


def export(job: Path, archive: Path, record: dict) -> tuple[Path, str]:
    """Submit at most once per job. Resume pending or interrupted exports in place."""
    import publish as p

    cloud = job.resolve() / "cloud"
    copy = cloud / "EngineRouter.xcarchive"
    p.require(not cloud.is_symlink(), "Unexpected cloud signing directory link")
    if not cloud.exists():
        _prepare(cloud, archive.resolve(strict=True), record)
        _xcode(cloud, "submit", "-exportArchive", "-archivePath", copy, "-exportPath", cloud / "Submission",
               "-exportOptionsPlist", cloud / "NotarizeOptions.plist")
    else:
        p.require(json.loads((cloud / "verified.json").read_bytes()) == record,
                  "Cloud signing job belongs to another tested archive")
        p.validate_app(copy / APP, record)

    product = cloud / "Notarized"
    p.require(not product.is_symlink(), "Unexpected notarized product link")
    deadline = time.monotonic() + 1800
    while not product.exists():
        with tempfile.TemporaryDirectory(dir=cloud) as directory:
            path = Path(directory) / "Export"
            if _xcode(cloud, "finish", "-exportNotarizedApp", "-archivePath", copy, "-exportPath", path):
                path.rename(product)
                break
        p.require(time.monotonic() < deadline, "Apple is still processing. Resume this job on the next run.")
        time.sleep(30)
    reports = list((copy / "Submissions").glob("*/notarization-log.json"))
    p.require(len(reports) == 1 and json.loads(reports[0].read_bytes()).get("status") == "Accepted",
              "Expected exactly one accepted notarization in the signed archive")
    app = product / "EngineRouter.app"
    return app, verify(app, record)
