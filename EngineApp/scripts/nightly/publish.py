"""Publish an already-tested archive. Never run candidate build or test code here."""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

# Use this installation's release policy, never a script from the staging tree.
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check_release_engines as policy
import releases

REPO = "PicoMLX/EngineRouter"
BASE = f"https://github.com/{REPO}/releases/download"
FEED_TAG = "nightly-feed"
FEED_URL = f"{BASE}/{FEED_TAG}/appcast.xml"
BUNDLE = "com.starlingprotocol.enginerouter"
TEAM = "TPKP4XK352"
KEY = "hCF5IVSLRp+yqpngBxCr/U7q1Oj8vUc6+Na3B3QRBNg="
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
VERSION = r"[0-9]+(?:\.[0-9]+){0,2}"
SHA = r"[0-9a-f]{40}"
GH = "/opt/homebrew/bin/gh"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def run(*args):
    # Use trusted executables, the signing user's Keychain and gh credentials.
    # Do not inherit environment overrides from build tools.
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
           "HOME": str(Path.home()), "GH_PROMPT_DISABLED": "1"}
    return subprocess.check_output(args, cwd="/", env=env, stdin=subprocess.DEVNULL)


def api(path, *flags):
    return run(GH, "api", f"repos/{REPO}/{path}".rstrip("/"), *flags).decode().strip()


def file_hash(path):
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def app_hash(app):
    """Bind a successful test to the complete archive payload, including links."""
    root = Path(app).resolve(strict=True)
    digest = hashlib.sha256()
    for p in sorted(root.rglob("*")):
        relative = p.relative_to(root).as_posix()
        if p.is_symlink():
            p.resolve(strict=True).relative_to(root)
            target = os.readlink(p)
            require(not os.path.isabs(target), f"Absolute link in app: {relative}")
            value = "link:" + target
        elif p.is_dir():
            continue
        else:
            require(p.is_file(), f"Unexpected file in app: {relative}")
            require(p.suffix.lower() not in (".gguf", ".safetensors"), "Found a test model in app")
            value = file_hash(p)
        digest.update(f"{relative}\0{value}\0".encode())
    return digest.hexdigest()


def configuration(state):
    path = state / "publication.json"
    require(path.is_file() and not path.is_symlink(),
            f"Publication disabled. Configure {path} on the signing Mac.")
    info = path.stat()
    require(info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o600,
            "publication.json must belong to the signing user and have mode 0600")
    config = json.loads(path.read_bytes())
    require(config.get("enabled") is True, "Publication disabled in publication.json")
    identity = config["signingIdentity"].upper()
    require(re.fullmatch(r"[0-9A-F]{40}", identity), "Expected a signing certificate SHA-1")
    identities = run("security", "find-identity", "-v", "-p", "codesigning").decode()
    require(any(identity in line and "Developer ID Application:" in line and f"({TEAM})" in line
                for line in identities.splitlines()), "Missing Developer ID Application identity")
    profile = Path(config["provisioningProfile"])
    require(profile.is_absolute(), "Use an absolute path to the installed provisioning profile")
    data = plistlib.loads(run("security", "cms", "-D", "-i", profile))
    ent = data["Entitlements"]
    require(data["ExpirationDate"] > datetime.datetime.utcnow()
            and data.get("ProvisionsAllDevices") is True
            and ent.get("com.apple.application-identifier") == f"{TEAM}.{BUNDLE}"
            and "group.com.starlingprotocol.pico" in ent.get("com.apple.security.application-groups", [])
            and any(hashlib.sha1(c).hexdigest().upper() == identity for c in data["DeveloperCertificates"]),
            "Expected an unexpired Developer ID provisioning profile for EngineRouter and Pico's app group")
    tools = Path(config["sparkleTools"])
    require(tools.is_absolute(), "Use an absolute path to trusted Sparkle tools")
    require(run(tools / "generate_keys", "--account", BUNDLE, "-p").decode().strip() == KEY,
            "Sparkle Keychain signing key mismatch")
    require(os.access(tools / "sign_update", os.X_OK), "Missing Sparkle sign_update")
    run("xcrun", "notarytool", "history", "--keychain-profile", config["notaryProfile"],
        "--output-format", "json")
    return config, {"method": "developer-id", "teamID": TEAM, "signingStyle": "manual",
                    "signingCertificate": identity, "provisioningProfiles": {BUNDLE: data["UUID"]},
                    "stripSwiftSymbols": False}


def remote(commit, build):
    require(api("", "--jq", ".permissions.push") == "true", "GitHub release access unavailable")
    if commit:
        require(re.fullmatch(SHA, commit), "Expected full EngineRouter commit")
        require(api(f"compare/{commit}...main", "--jq", ".status") in ("identical", "ahead"),
                "The EngineRouter commit must already be on GitHub main")
    # Include drafts and stable app releases when enforcing monotonic build numbers.
    rows = api("releases?per_page=100", "--paginate", "--jq",
               ".[] | {tag_name, prerelease, draft, immutable} | @json")
    existing_feed = False
    for line in rows.splitlines():
        release = json.loads(line)
        name = release["tag_name"]
        if name == FEED_TAG:
            require(release["prerelease"] and not release["draft"] and not release.get("immutable"),
                    "nightly-feed must be a mutable published prerelease")
            existing_feed = True
        number = re.fullmatch(rf"(?:app|nightly)-{VERSION}-(\d+)", name)
        if build and number:
            require(build > int(number[1]), f"Build already released or superseded by {name}")
    return existing_feed


def receipt(out, commit, version, build):
    record = json.loads((out / "verified.json").read_bytes())
    require(re.fullmatch(SHA, commit) and re.fullmatch(VERSION, version) and build > 0,
            "Invalid commit, version or build")
    require((record["commit"], record["version"], record["build"]) == (commit, version, build),
            "Candidate does not match verification receipt")
    require(re.fullmatch(r"[0-9a-f]{64}", record["appHash"]), "Invalid verified app hash")
    require(set(record["pins"]) == set(policy.ENGINES), "Expected all four tested engines")
    pins = {}
    for name, pin in record["pins"].items():
        releases.version(pin["version"])
        require(re.fullmatch(SHA, pin["revision"]) and pin["tag"] == releases.ENGINES[name][2] + pin["version"],
                f"Invalid {name} pin")
        pins[name] = {k: pin[k] for k in ("revision", "version", "tag")}
        for field, pattern in (("osaurus", SHA), ("sha256", r"[0-9a-f]{64}")):
            if field in pin:
                require(re.fullmatch(pattern, pin[field]), f"Invalid {name} {field}")
                pins[name][field] = pin[field]
    # Only public build metadata may leave this Mac.
    return {"commit": commit, "version": version, "build": build, "pins": pins,
            "appHash": record["appHash"]}


def validate_app(app, record, exported=False):
    run("codesign", "--verify", "--strict", "--deep", app)
    if exported:
        # Modern SDKs may store only DER entitlements. Let Security.framework
        # evaluate these constraints instead of attempting to parse a legacy blob.
        requirement = (f'=anchor apple generic and certificate leaf[subject.OU] = "{TEAM}" and '
                       'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and '
                       'entitlement["com.apple.security.app-sandbox"] exists and '
                       'entitlement["com.apple.security.application-groups"] = "group.com.starlingprotocol.pico" '
                       'and !entitlement["com.apple.security.get-task-allow"] exists')
        run("codesign", "--verify", "-R", requirement, app)
    digest = app_hash(app)
    if not exported:
        require(record["appHash"] == digest, "Archive changed after testing")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    for key, expected in {"CFBundleIdentifier": BUNDLE, "CFBundleVersion": str(record["build"]),
                          "CFBundleShortVersionString": record["version"],
                          "SUFeedURL": FEED_URL, "SUPublicEDKey": KEY}.items():
        require(info.get(key) == expected, f"Unexpected archive {key}")
    expected = {}
    for name, pin in record["pins"].items():
        tag = {"vmlx": None, "magnitude": pin["version"]}.get(name, "v" + pin["version"])
        expected[name] = (pin["revision"], tag)
    original = policy.RELEASE_SOURCES
    try:
        policy.RELEASE_SOURCES = expected
        policy.check_bundle(app)
    finally:
        policy.RELEASE_SOURCES = original
    return info["LSMinimumSystemVersion"]


def export(stage, archive, record, options, profile):
    metadata = plistlib.loads((archive / "Info.plist").read_bytes())
    require(metadata["ApplicationProperties"]["ApplicationPath"] == "Applications/EngineRouter.app",
            "Unexpected archive application path")
    validate_app(archive / "Products/Applications/EngineRouter.app", record)
    plist = stage / "ExportOptions.plist"
    plist.write_bytes(plistlib.dumps(options))
    run("xcodebuild", "-exportArchive", "-archivePath", archive, "-exportPath", stage / "Export",
        "-exportOptionsPlist", plist)
    app = stage / "Export/EngineRouter.app"
    minimum = validate_app(app, record, exported=True)
    submission = stage / "notary.zip"
    run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, submission)
    result = json.loads(run("xcrun", "notarytool", "submit", submission, "--keychain-profile",
                            profile, "--wait", "--output-format", "json"))
    require(result["status"] == "Accepted", f"Notarization failed: {result.get('id')}")
    run("xcrun", "stapler", "staple", app)
    run("xcrun", "stapler", "validate", app)
    run("codesign", "--verify", "--deep", "--strict", app)
    run("spctl", "--assess", "--type", "execute", app)
    return app, minimum


def make_feed(tools, tag, asset, minimum, record):
    sign = (tools / "sign_update", "--account", BUNDLE)
    signature = run(*sign, "-p", asset).decode().strip()
    require(signature, "Missing Sparkle update signature")
    run(*sign, "--verify", asset, signature)
    ET.register_namespace("sparkle", SPARKLE)
    root = ET.Element("rss", version="2.0")
    channel = ET.SubElement(root, "channel")
    ET.SubElement(channel, "title").text = "EngineRouter Nightlies"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = tag
    for key, value in (("version", record["build"]), ("shortVersionString", record["version"]),
                       ("minimumSystemVersion", minimum)):
        ET.SubElement(item, f"{{{SPARKLE}}}{key}").text = str(value)
    enclosure = ET.SubElement(item, "enclosure", url=f"{BASE}/{tag}/{asset.name}",
                              length=str(asset.stat().st_size), type="application/octet-stream")
    enclosure.set(f"{{{SPARKLE}}}edSignature", signature)
    path = asset.with_name("appcast.xml")
    ET.ElementTree(root).write(path, encoding="utf-8", xml_declaration=True)
    run(*sign, path)
    run(*sign, "--verify", path)
    return path


def upload(tag, asset, feed, record, existing_feed):
    manifest = asset.with_name("verified.json")
    manifest.write_text(json.dumps({**record, "archiveSHA256": file_hash(asset)}, indent=2) + "\n")
    flags = ("--repo", REPO, "--target", record["commit"], "--prerelease", "--latest=false")
    notes = "\n".join(f"- {name} {pin['version']} ({pin['revision'][:12]})"
                      for name, pin in sorted(record["pins"].items()))
    run(GH, "release", "create", tag, asset, manifest, feed, *flags, "--title", f"EngineRouter {tag}",
        "--notes", "Opt-in nightly. vMLX versions refer to the Osaurus release.\n\n" + notes)
    # Ensure Sparkle can fetch this exact signed ZIP without GitHub credentials.
    downloaded = asset.with_name("download.zip")
    run("curl", "-q", "--proto", "=https", "-fsSL", "--retry", "3",
        "--output", downloaded, f"{BASE}/{tag}/{asset.name}")
    require(file_hash(downloaded) == file_hash(asset), "Public download failed integrity check")
    if existing_feed:
        run(GH, "release", "upload", FEED_TAG, feed, "--repo", REPO, "--clobber")
    else:
        run(GH, "release", "create", FEED_TAG, feed, *flags, "--title", "EngineRouter nightly feed",
            "--notes", "Sparkle feed for opt-in nightly builds only.")
    run("curl", "-q", "--proto", "=https", "-fsSL", "--retry", "3",
        "--output", downloaded, FEED_URL)
    require(file_hash(downloaded) == file_hash(feed), "Public nightly feed verification failed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("state", "source", "inputs", "out"):
        parser.add_argument("--" + name, type=Path, required=name == "state")
    parser.add_argument("--build", type=int)
    parser.add_argument("--version")
    parser.add_argument("--commit")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    state = args.state.resolve()
    config, options = configuration(state)
    if args.check:
        remote(args.commit, args.build)
        print("Developer ID, notary profile, Sparkle and GitHub prerequisites verified.")
        return
    if not all((args.out, args.version, args.build, args.commit)):
        parser.error("Publishing requires --out, --version, --build, --commit")
    # Deliberately do not rebuild from --source or --inputs with signing credentials.
    out = args.out.resolve()
    record = receipt(out, args.commit, args.version, args.build)
    tag = f"nightly-{args.version}-{args.build}"
    existing_feed = remote(args.commit, args.build)
    for name in ([tag] if existing_feed else [tag, FEED_TAG]):
        refs = api(f"git/matching-refs/tags/{name}", "--jq", ".[].ref").splitlines()
        require(f"refs/tags/{name}" not in refs, f"Release tag {name} already exists")
    with tempfile.TemporaryDirectory(prefix="publish-", dir=state) as directory:
        stage = Path(directory)
        app, minimum = export(stage, out / "EngineRouter.xcarchive", record, options, config["notaryProfile"])
        asset = stage / f"EngineRouter-{tag}.zip"
        run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, asset)
        feed = make_feed(Path(config["sparkleTools"]), tag, asset, minimum, record)
        upload(tag, asset, feed, record, existing_feed)
        print(f"Published {BASE}/{tag}/{asset.name}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Nightly publication unavailable. {error}")
