import importlib.util
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "verify_silero_bundle", ROOT / "scripts/build/verify-silero-bundle.py"
)
CHECKER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECKER)


class SileroBundleTests(unittest.TestCase):
    def fake_app(self, tmp):
        app = pathlib.Path(tmp) / "App.app"
        folder, _ = CHECKER.pinned()
        shutil.copytree(
            ROOT / "Resources/Models" / folder, app / "Contents/Resources/Models" / folder
        )
        return app, folder

    def test_build_runs_the_check_after_copying_models(self):
        build = (ROOT / "scripts/build/build.sh").read_text()
        self.assertLess(
            build.index("Resources/Models"), build.index("verify-silero-bundle.py")
        )

    def test_shipped_copy_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            app, _ = self.fake_app(tmp)
            CHECKER.check(app)

    def test_changed_weights_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            app, folder = self.fake_app(tmp)
            weights = app / "Contents/Resources/Models" / folder / "weights/weight.bin"
            weights.write_bytes(weights.read_bytes() + b"x")
            with self.assertRaises(ValueError):
                CHECKER.check(app)

    def test_missing_model_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ValueError):
                CHECKER.check(pathlib.Path(tmp) / "Empty.app")

    def test_all_five_files_are_trackable_in_git(self):
        folder, files = CHECKER.pinned()
        paths = [f"Resources/Models/{folder}/{name}" for name in files]
        ignored = subprocess.run(
            ["git", "-c", f"safe.directory={ROOT}", "check-ignore", "--no-index", *paths],
            cwd=ROOT, capture_output=True, text=True,
        )
        self.assertEqual(ignored.returncode, 1, ignored.stdout + ignored.stderr)
        self.assertEqual(len(paths), 5)


if __name__ == "__main__":
    unittest.main()
