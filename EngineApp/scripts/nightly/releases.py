"""Find stable releases and materialize their pins in an isolated source tree."""
import ast
import hashlib
import json
import re
import subprocess
import tempfile
from urllib.parse import quote

# The vmlx-swift project does not tag releases. Follow only the lockfile in
# a stable Osaurus release, never the tip of either repository.
ENGINES = {
    "mlx-serve": ("MLXServe", "ddalcu/mlx-serve", "v"),
    "tensorfold": ("TensorFold", "ashhart/TensorFold", "v"),
    "magnitude": ("Magnitude", "magnitudedev/magnitude", "@magnitudedev/cli@"),
    "vmlx": ("VMLX", "osaurus-ai/osaurus", ""),
}
CHECKER = "EngineApp/scripts/check_release_engines.py"
GITHUB = "https://api.github.com/repos/"
CURL = ["/usr/bin/curl", "-q", "-fsSL", "--proto", "=https", "--max-time", "120",
        "--retry", "2", "--retry-max-time", "250", "--connect-timeout", "15"]


def version(value):
    if not re.fullmatch(r"[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}", value):
        raise ValueError(f"Invalid numeric release version {value!r}")
    return tuple(map(int, value.split(".")))


def sha(value):
    if not re.fullmatch("[0-9a-f]{40}", value):
        raise ValueError("Expected a full Git commit")
    return value


def latest(name, items):
    prefix = ENGINES[name][2]
    matches = []
    for entry in items:
        if entry["draft"] is not False or entry["prerelease"] is not False:
            continue
        tag = entry["tag_name"]
        # mlx-serve switched from YYYY.M.N to YY.M.N in April 2026.
        # A naive numeric maximum silently installs the old April release.
        if name == "mlx-serve" and not re.fullmatch(r"v[0-9]{2}\.(?:[1-9]|1[0-2])\.[0-9]+", tag):
            continue
        if tag.startswith(prefix):
            try:
                matches.append((version(tag[len(prefix):]), tag))
            except ValueError:
                continue
    if not matches:
        raise ValueError(f"No eligible release of {name}")
    return max(matches)[1]


def get(url):
    return json.loads(subprocess.check_output([*CURL, url]))


def discover(name):
    _, repo, prefix = ENGINES[name]
    api = GITHUB + repo
    tag = latest(name, get(api + "/releases?per_page=100"))
    revision = sha(subprocess.check_output(
        [*CURL, "-H", "Accept: application/vnd.github.sha", api + "/commits/" + quote(tag, safe="")],
        text=True).strip())
    pin = {"tag": tag, "version": tag[len(prefix):], "revision": revision}
    if name == "vmlx":
        lock = get(f"https://raw.githubusercontent.com/{repo}/{revision}/"
                   "osaurus.xcworkspace/xcshareddata/swiftpm/Package.resolved")
        dependency, = [p for p in lock["pins"] if p["identity"] == "vmlx-swift"]
        if dependency["location"].removesuffix(".git") != "https://github.com/osaurus-ai/vmlx-swift":
            raise ValueError("Unexpected vMLX upstream")
        pin.update(osaurus=revision, revision=sha(dependency["state"]["revision"]))
    return pin


def checksum(name, pin):
    if name not in ("tensorfold", "magnitude"):
        return
    revision = sha(pin["revision"])
    url = (GITHUB + f"ashhart/TensorFold/tarball/{revision}" if name == "tensorfold" else
           f"https://codeload.github.com/magnitudedev/magnitude/tar.gz/{revision}")
    digest = hashlib.sha256()
    with tempfile.TemporaryFile() as f:
        subprocess.run([*CURL, url], stdout=f, check=True)
        f.seek(0)
        for block in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(block)
    pin["sha256"] = digest.hexdigest()


def helper(root, name):
    return root / "Helpers" / ENGINES[name][0] / "build.sh"


def baseline(root):
    body = ast.parse((root / CHECKER).read_text()).body

    def literal(key):
        node, = [n for n in body if isinstance(n, ast.Assign) and getattr(n.targets[0], "id", None) == key]
        return ast.literal_eval(node.value)

    pins = {}
    for name, (revision, tag) in literal("RELEASE_SOURCES").items():
        value = literal("OSAURUS_VERSION") if name == "vmlx" else tag.removeprefix("v")
        version(value)
        pin = {"tag": ENGINES[name][2] + value, "version": value, "revision": sha(revision)}
        script = helper(root, name).read_text()
        if name in ("tensorfold", "magnitude"):
            pin["sha256"], = re.findall(r"^(?:archive_)?sha256=([a-f0-9]{64})$", script, re.M)
        if revision not in script:
            raise ValueError(f"Inconsistent {name} revision")
        pins[name] = pin
    if pins.keys() != ENGINES.keys():
        raise ValueError("Incomplete engine baseline")
    return pins


def materialize(root, pins):
    """Only touch literal pins. Keep the checker, patches and licenses intact."""
    matrix = root / CHECKER
    original = baseline(root)
    if original.keys() != pins.keys():
        raise ValueError("Incomplete set of engine pins")
    text = matrix.read_text()
    for name, pin in pins.items():
        old = original[name]
        if pin == old:
            continue
        version(pin["version"])
        if pin["tag"] != ENGINES[name][2] + pin["version"]:
            raise ValueError("Invalid tag")
        path = helper(root, name)
        script = path.read_text()
        replacements = [(old["revision"], sha(pin["revision"]))]
        if name in ("mlx-serve", "tensorfold"):
            replacements.append((old["tag"], pin["tag"]))
        elif name == "magnitude":
            text = replace_once(text, f'"{old["revision"]}", "{old["version"]}"',
                                f'"{old["revision"]}", "{pin["version"]}"')
        elif name == "vmlx":
            text = replace_once(text, f'OSAURUS_VERSION = "{old["version"]}"',
                                f'OSAURUS_VERSION = "{pin["version"]}"')
        for before, after in replacements:
            text = replace_once(text, before, after)
            script = replace_once(script, before, after)
        if "sha256" in old:
            if not re.fullmatch("[0-9a-f]{64}", pin["sha256"]):
                raise ValueError("Missing source archive digest")
            script = replace_once(script, old["sha256"], pin["sha256"])
        path.write_text(script)
    matrix.write_text(text)


def replace_once(text, search, replacement):
    if text.count(search) != 1:
        raise ValueError(f"Expected exactly one pin for {search}")
    return text.replace(search, replacement)
