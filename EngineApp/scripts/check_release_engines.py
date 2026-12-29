"""Validate the standard EngineRouter.app payload without launching any engine."""

import argparse
import json
import mmap
import os
from pathlib import Path
import re


ENGINES = {
    "mlx-serve": "Frameworks/libPicoMlxServe.dylib",
    "tensorfold": "Frameworks/libPicoTensorFold.dylib",
    "magnitude": "Helpers/enginerouter-magnitude",
    "vmlx": "Helpers/enginerouter-vmlx-helper",
}
# Check the candidate against the approved sources as well as the embedded
# binaries. An older set of workers can have a perfectly consistent record.
RELEASE_SOURCES = {
    "mlx-serve": ("83e69b6f65749c5e677364985e0c1334648226ad", "v26.12.4"),
    "tensorfold": ("d3229b7fd64c3769e53cc522c8f2124f96a31712", "v1.4.3"),
    "magnitude": ("f98450f4c057aab07078a04f0b3e90d8efe3e109", "0.3.31"),
    "vmlx": ("a996ba914e961ba552843905776cf118cfffbe6f", None),
}
# The vMLX worker has no release tag. Its SHA comes from this Osaurus release.
OSAURUS_VERSION = "1.0.22"
# Non-code data is sealed by the app at its actual Resources path. The
# loaders require these exact relative links beside their libraries.
RESOURCE_LINKS = (
    "Frameworks/mlx.metallib",
    "Helpers/mlx-swift_Cmlx.bundle",
    "Helpers/mlx-swift_VMLXHub.bundle",
)
DEPENDENCIES = (
    "Resources/mlx.metallib",
    "Helpers/libswiftCompatibilitySpan.dylib",
    "Resources/VMLX/mlx-swift_Cmlx.bundle/Contents/Info.plist",
    "Resources/VMLX/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib",
    "Resources/VMLX/mlx-swift_VMLXHub.bundle/Contents/Info.plist",
    "Resources/VMLX/mlx-swift_VMLXHub.bundle/Contents/Resources/gpt2_tokenizer_config.json",
    "Resources/VMLX/mlx-swift_VMLXHub.bundle/Contents/Resources/t5_tokenizer_config.json",
)
NOTICES = Path(__file__).with_name("release-notices.txt")


def check_record(record):
    if not isinstance(record, list) or not all(
        isinstance(item, dict) and isinstance(item.get("name"), str) for item in record
    ):
        raise ValueError("Expected an array of named engines in engines.json")
    names = [item["name"] for item in record]
    if sorted(names) != sorted(ENGINES):
        raise ValueError(f"Expected exactly {', '.join(ENGINES)} in engines.json, found {names}")

    for item in record:
        name = item["name"]
        if item.get("isExclusive") is not True:
            raise ValueError(f"{name} must be exclusive in engines.json")
        if item.get("acceptsMemoryLimit") is not (name == "mlx-serve"):
            raise ValueError(f"Unexpected acceptsMemoryLimit for {name}")
        build = item.get("buildInfo")
        revision = build.get("revision") if isinstance(build, dict) else None
        if not isinstance(revision, str) or not re.fullmatch(r"[0-9a-f]{40}([0-9a-f]{24})?", revision):
            raise ValueError(f"Missing full source revision for {name}")
        expected_revision, tag = RELEASE_SOURCES[name]
        if revision != expected_revision:
            raise ValueError(f"Expected {name} {expected_revision} in engines.json, found {revision}")
        if build.get("tag") != tag:
            raise ValueError(f"Unexpected {name} version in engines.json, expected {tag}, found {build.get('tag')}")
        settings = item.get("samplingSettings")
        if not isinstance(settings, list) or not all(isinstance(v, str) for v in settings):
            raise ValueError(f"Missing samplingSettings for {name}")
        support = item.get("modelSupport")
        for key in ("architectures", "weightFormats"):
            values = support.get(key) if isinstance(support, dict) else None
            if not isinstance(values, list) or not values or not all(isinstance(v, str) and v for v in values):
                raise ValueError(f"Missing supported {key} for {name}")


def check_bundle(app):
    contents = app.resolve() / "Contents"

    def required(relative):
        path = contents / relative
        if not path.is_file() or not path.stat().st_size or path.resolve() != path:
            raise ValueError(f"Missing, empty or linked release file {relative}")
        return path

    record = json.loads(required("Resources/engines.json").read_bytes())
    check_record(record)
    # Stale build products must not be distributed even if omitted from the record.
    for relative in ("Frameworks/PicoLocalCodeNative.dylib", "Resources/LocalCode-Licenses"):
        if os.path.lexists(contents / relative):
            raise ValueError(f"Remove development-only {relative} and clear LOCAL_CODE_LIBRARY")

    # Every worker embeds its revision. For mlx-serve look specifically
    # for the build-info JSON returned by pico_ms_build_info_v1.
    for item in record:
        relative = ENGINES[item["name"]]
        binary = required(relative)
        if relative.startswith("Helpers/") and not os.access(binary, os.X_OK):
            raise ValueError(f"Worker is not executable {relative}")
        revision = item["buildInfo"]["revision"]
        marker = '{"revision":"' + revision + '","tag":' if item["name"] == "mlx-serve" else revision
        with binary.open("rb") as file:
            with mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as data:
                if data.find(marker.encode()) < 0:
                    raise ValueError(f"Expected {revision} in {relative}")
    for relative in RESOURCE_LINKS:
        link = contents / relative
        destination = "Resources/VMLX/" if link.suffix == ".bundle" else "Resources/"
        if not link.is_symlink() or os.readlink(link) != "../" + destination + link.name:
            raise ValueError(f"Invalid bundled resource link {relative}")
        if link.suffix == ".bundle" and os.path.lexists(contents / destination / link.name / "Contents/_CodeSignature"):
            raise ValueError(f"Unexpected signature on resource bundle {relative}")
    for dependency in DEPENDENCIES:
        required(dependency)
    for notice in NOTICES.read_text().splitlines():
        required("Resources/" + notice)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="Path to EngineRouter.app")
    args = parser.parse_args()
    try:
        check_bundle(args.app)
    except (OSError, ValueError) as error:
        parser.exit(1, f"EngineRouter release check failed. {error}\n")
    print(f"Verified release payload for {', '.join(ENGINES)}.")
