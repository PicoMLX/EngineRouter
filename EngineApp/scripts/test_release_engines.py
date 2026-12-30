"""Offline tests for the release payload check. No signing or inference required."""

import json
from pathlib import Path
import tempfile
import unittest

import check_release_engines as release


class ReleaseEngineTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = Path(directory.name) / "EngineRouter.app"
        self.contents = self.app / "Contents"
        self.record = [
            {
                "name": name,
                "isExclusive": True,
                "acceptsMemoryLimit": name == "mlx-serve",
                "buildInfo": {"revision": revision, "tag": tag, "dirty": True},
                "modelSupport": {"architectures": ["llama"], "weightFormats": ["affine"]},
                "samplingSettings": [],
            }
            for name, (revision, tag) in release.RELEASE_SOURCES.items()
        ]
        self.write("Resources/engines.json", json.dumps(self.record))
        for name, path in release.ENGINES.items():
            revision, _ = release.RELEASE_SOURCES[name]
            binary = self.write(path, self.mlx_info(revision) if name == "mlx-serve" else revision)
            if path.startswith("Helpers/"):
                binary.chmod(0o755)
        for dependency in release.DEPENDENCIES:
            self.write(dependency)
        for relative in release.RESOURCE_LINKS:
            link = self.contents / relative
            link.symlink_to(("../Resources/VMLX/" if link.suffix == ".bundle" else "../Resources/") + link.name)
        for notice in release.NOTICES.read_text().splitlines():
            self.write("Resources/" + notice)

    @staticmethod
    def mlx_info(revision):
        tag = release.RELEASE_SOURCES["mlx-serve"][1]
        return json.dumps({"revision": revision, "tag": tag, "dirty": True}, separators=(",", ":"))

    def write(self, relative, text="fixture"):
        file = self.contents / relative
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        return file

    def test_accepts_complete_four_engine_build(self):
        release.check_bundle(self.app)

    def test_requires_exact_loader_links(self):
        for relative in release.RESOURCE_LINKS:
            link = self.contents / relative
            link.unlink()
            for target in (None, "../Resources/../Resources/" + link.name, str(self.contents / "Resources" / link.name)):
                with self.subTest(relative=relative, target=target):
                    if target:
                        link.symlink_to(target)
                    else:
                        link.write_text("stale standalone signature")
                    with self.assertRaisesRegex(ValueError, relative):
                        release.check_bundle(self.app)
                    link.unlink()
            link.symlink_to(("../Resources/VMLX/" if link.suffix == ".bundle" else "../Resources/") + link.name)

    def test_rejects_linked_data_and_signed_resource_bundles(self):
        metal = self.contents / "Resources/mlx.metallib"
        metal.unlink()
        metal.symlink_to("engines.json")
        with self.assertRaisesRegex(ValueError, "Resources/mlx.metallib"):
            release.check_bundle(self.app)
        metal.unlink()
        metal.write_text("fixture")
        self.write("Resources/VMLX/mlx-swift_Cmlx.bundle/Contents/_CodeSignature/CodeResources")
        with self.assertRaisesRegex(ValueError, "Unexpected signature"):
            release.check_bundle(self.app)

    def test_rejects_malformed_partial_duplicate_and_extra_records(self):
        for record in (None, {}, [None], [{"name": []}], [], self.record[:1],
                       self.record[:-1] + self.record[:1], self.record + [{"name": "local-code"}]):
            with self.subTest(record=record), self.assertRaisesRegex(ValueError, "engines.json"):
                release.check_record(record)

    def test_vmlx_must_be_exclusive(self):
        for flag in (False, None, 1, "true"):
            self.record[-1]["isExclusive"] = flag
            with self.subTest(flag=flag), self.assertRaisesRegex(ValueError, "vmlx must be exclusive"):
                release.check_record(self.record)

    def test_rejects_incomplete_descriptors(self):
        for key in ("buildInfo", "modelSupport", "samplingSettings", "acceptsMemoryLimit"):
            item = self.record[2].copy()
            del item[key]
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "magnitude"):
                release.check_record(self.record[:2] + [item] + self.record[3:])

    def test_rejects_stale_record_or_library_independently(self):
        old = "dbabaeac907f19587a9a304d1a5bd961df361c44"
        self.record[0]["buildInfo"]["revision"] = old
        with self.assertRaisesRegex(ValueError, "mlx-serve .* in engines.json"):
            release.check_record(self.record)
        self.write("Frameworks/libPicoMlxServe.dylib", self.mlx_info(old) + release.RELEASE_SOURCES["mlx-serve"][0])
        with self.assertRaisesRegex(ValueError, "libPicoMlxServe"):
            release.check_bundle(self.app)

    def test_rejects_stale_engine_sources_and_incorrect_versions(self):
        for index, item in enumerate(self.record):
            for key, value in (("revision", "f" * 40), ("tag", "v0.0.1")):
                stale = dict(item, buildInfo={**item["buildInfo"], key: value})
                with self.subTest(engine=item["name"], key=key), self.assertRaisesRegex(ValueError, item["name"]):
                    release.check_record(self.record[:index] + [stale] + self.record[index + 1:])

    def test_rejects_worker_from_another_revision(self):
        self.write("Helpers/enginerouter-vmlx-helper", "a" * 40)
        with self.assertRaisesRegex(ValueError, "Expected .* in Helpers/enginerouter-vmlx-helper"):
            release.check_bundle(self.app)

    def test_rejects_unlisted_local_code(self):
        for path in ("Frameworks/PicoLocalCodeNative.dylib", "Resources/LocalCode-Licenses"):
            leftover = self.write(path)
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "development-only"):
                release.check_bundle(self.app)
            leftover.unlink()

    def test_rejects_nonexecutable_worker(self):
        (self.contents / "Helpers/enginerouter-magnitude").chmod(0o644)
        with self.assertRaisesRegex(ValueError, "not executable"):
            release.check_bundle(self.app)

    def test_rejects_missing_or_empty_dependencies_and_notices(self):
        for path in (*release.DEPENDENCIES, "Resources/MLXServe-Licenses/NOTICE", "Resources/Magnitude-LICENSE.txt",
                     "Resources/TensorFold-Licenses/THIRD_PARTY_NOTICES.md",
                     "Resources/VMLX-Licenses/Libraries/MLXCXGrammar/xgrammar/NOTICE"):
            with self.subTest(path=path):
                file = self.contents / path
                file.unlink()
                with self.assertRaisesRegex(ValueError, path):
                    release.check_bundle(self.app)
                self.write(path, "")
                with self.assertRaisesRegex(ValueError, path):
                    release.check_bundle(self.app)
                self.write(path)


if __name__ == "__main__":
    unittest.main()
