"""Exercise the nightly gates without a compiler, signing identity, or downloads."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("validate.sh").resolve()
ENGINES = ("mlx-serve", "tensorfold", "magnitude", "vmlx")


class ValidationTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="nightly validation ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.inputs = self.root / "inputs"
        self.inputs.mkdir()
        self.out = self.root / "output"
        self.write("models/LFM2 350M/model.gguf")
        self.write("models/MiMo-V2.6-Distill-Qwen-9B-OptiQ-4bit/config.json")
        self.write("EngineApp/scripts/check_release_engines.py", "pass\n")
        self.tool("codesign", ":")
        self.tool("plutil", 'case $2 in CFBundleVersion) echo 6 ;; CFBundleShortVersionString) echo 0.1.1 ;; esac')
        self.tool("cp", '[[ $1 == -cR ]]; shift; /bin/cp -R "$@"')
        self.tool("build-engine", r'''
            [[ $1 == "$(pwd -P)" && $2 == "$PWD" && $3 == "$PWD/output" ]]
            shift 3
            if [[ $1 == python3 ]]; then
                case $3 in
                    */test_worker.py) [[ -s "$5/model.gguf" ]]; echo "Magnitude live sampling checks passed" ;;
                    */test_lifecycle.py) echo OK ;;
                    *) exit 1 ;;
                esac
            else
                [[ $1 == bash ]]
                mkdir "$3"
                cd "$3"
                touch ignored-source
                case "$2" in
                    */MLXServe/*) [[ $PATH == */0.17.1:* ]]; touch libPicoMlxServe.dylib mlx.metallib MLXServe-Licenses ;;
                    */TensorFold/*) [[ $PATH == */0.17.0:* ]]; touch libPicoTensorFold.dylib TensorFold-Licenses ;;
                    */Magnitude/*) touch enginerouter-magnitude Magnitude-LICENSE.txt ;;
                    */VMLX/*) touch enginerouter-vmlx-helper libswiftCompatibilitySpan.dylib \
                        mlx-swift_Cmlx.bundle mlx-swift_VMLXHub.bundle VMLX-Licenses ;;
                    *) exit 1 ;;
                esac
                if [[ $SKIP == privacy ]]; then
                    printf '/Users/example/SourcePackages/checkouts/dependency.cc' > enginerouter-vmlx-helper
                fi
                if [[ $SKIP == link ]]; then
                    ln -sf ignored-source enginerouter-magnitude
                fi
            fi
        ''')
        self.tool("xcodebuild", r'''
            case " $* " in
                *" test-without-building "*)
                    [[ -s "$TEST_RUNNER_ENGINEROUTER_ENGINE_APP_MODEL_DIR/config.json" || \
                       -s "$TEST_RUNNER_ENGINEROUTER_ENGINE_APP_MODEL_DIR/model.gguf" ]]
                    echo "$TEST_RUNNER_ENGINEROUTER_ENGINE_APP_ENGINE" >> observed
                    if [[ $TEST_RUNNER_ENGINEROUTER_ENGINE_APP_ENGINE == "$SKIP" ]]; then
                        echo 'Test "The packaged engine meets the engine contract" skipped'
                    else
                        echo 'Test "The packaged engine meets the engine contract" passed'
                    fi ;;
                *" test "*)
                    if [[ $SKIP == adapter ]]; then echo "Test live skipped"; fi
                    for arg in "$@"; do
                        if [[ $arg == -only-testing:*/* ]]; then echo "Suite ${arg##*/} passed"; fi
                    done
                    echo "Test run with 10 tests in 2 suites passed" ;;
                *" build-for-testing "*) ;;
                *" build "*|*" archive "*)
                    [[ $* == *CURRENT_PROJECT_VERSION=6* && $* == *MARKETING_VERSION=0.1.1* ]]
                    dir=output/Derived/Build/Products/Release
                    if [[ $* == *" archive" ]]; then dir=output/EngineRouter.xcarchive/Products/Applications; fi
                    mkdir -p "$dir/EngineRouter.app/Contents/Resources" ;;
                *) exit 1 ;;
            esac
        ''')

    def write(self, path, text="fixture"):
        target = self.root / path
        target.parent.mkdir(exist_ok=True, parents=True)
        target.write_text(text)
        return target

    def tool(self, name, body):
        self.write(f"tools/{name}", "#!/bin/bash\nset -eu\n" + body).chmod(0o755)

    def validate(self, engine, skip=""):
        result = subprocess.run(
            ["bash", SCRIPT, engine, self.root, self.inputs, self.out, "6", "0.1.1"],
            cwd=self.root, text=True, capture_output=True,
            env=dict(os.environ, PATH=f"{self.root}/tools:{os.environ['PATH']}", SKIP=skip),
        )
        self.assertEqual(result.returncode == 0, not skip, result.stdout + result.stderr)
        return result

    def test_each_engine_stages_only_after_passing(self):
        for engine in ENGINES:
            self.validate(engine)
            self.assertTrue((self.inputs / engine).is_dir())
            self.assertFalse((self.inputs / engine / "ignored-source").exists())
            self.out.rename(self.root / engine)
        self.assertEqual((self.root / "observed").read_text().splitlines(), list(ENGINES))

    def test_home_path_rejected_before_lifecycle_or_adapter(self):
        result = self.validate("vmlx", skip="privacy")
        self.assertIn("Home path found in enginerouter-vmlx-helper", result.stderr)
        for name in ("lifecycle", "adapter", "release"):
            self.assertFalse((self.out / f"{name}.log").exists())
        self.assertFalse((self.inputs / "vmlx").exists())

    def test_worker_symlink_rejected_before_execution(self):
        self.assertIn("Unexpected link", self.validate("magnitude", skip="link").stderr)
        self.assertFalse((self.out / "adapter.log").exists())

    def test_missing_adapter_test_blocks_staging(self):
        self.assertIn("Skipped", self.validate("vmlx", skip="adapter").stderr)
        self.assertFalse((self.inputs / "vmlx").exists())

    def test_silent_packaged_skip_blocks_release(self):
        self.assertIn("packaged-magnitude", self.validate("bundle", skip="magnitude").stderr)
        self.assertFalse((self.out / "EngineRouter.app").exists())

    def test_bundle_checks_all_four_and_preserves_model_free_product(self):
        self.validate("bundle")
        self.assertEqual((self.root / "observed").read_text().splitlines(), list(ENGINES))
        product = self.out / "EngineRouter.app/Contents/Resources"
        self.assertEqual(list(product.iterdir()), [])
        self.assertTrue((self.out / "fixture/EngineRouter.app/Contents/Resources/LFM2 350M/model.gguf").is_file())


if __name__ == "__main__":
    unittest.main()
