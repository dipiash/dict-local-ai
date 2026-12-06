from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class TestLogIsolationTests(unittest.TestCase):
    def test_swift_test_logs_go_to_an_isolated_directory(self):
        script = (ROOT / "scripts/development/test.sh").read_text()
        self.assertIn('DICT_LOG_DIR="$log_dir"', script)
        self.assertIn("mktemp -d", script)
        self.assertIn("rm -rf", script)

    def test_swift_test_history_goes_to_an_isolated_directory(self):
        script = (ROOT / "scripts/development/test.sh").read_text()
        self.assertIn('DICT_DATA_DIR="$data_dir"', script)
        self.assertRegex(script, r"trap 'rm -rf [^']*\$data_dir[^']*' EXIT")

    def test_concurrency_run_uses_isolated_logs_and_history(self):
        script = (ROOT / "scripts/development/test-shortcut-concurrency.sh").read_text()
        self.assertIn('DICT_LOG_DIR="$work/logs"', script)
        self.assertIn('DICT_DATA_DIR="$work/data"', script)

    def test_task_delegates_swift_tests_to_development_script(self):
        taskfile = (ROOT / "Taskfile.yml").read_text()
        self.assertNotIn("swift test", taskfile)
        self.assertNotIn("xctest", taskfile)
        self.assertIn("scripts/development/test.sh", taskfile)

    def test_every_mac_test_class_uses_the_isolating_base_class(self):
        import re
        offenders = []
        for path in sorted((ROOT / "Tests/DictMacTests").glob("*.swift")):
            for match in re.finditer(r"class\s+(\w+)\s*:\s*XCTestCase\b", path.read_text()):
                if match.group(1) != "IsolatedTestCase":
                    offenders.append(f"{path.name}:{match.group(1)}")
        self.assertEqual(offenders, [])

    def test_the_app_does_not_switch_paths_for_tests(self):
        for path in (ROOT / "Sources").rglob("*.swift"):
            text = path.read_text()
            self.assertNotIn("XCTestCase", text, path.name)
            self.assertNotIn("TestRunIsolation", text, path.name)


if __name__ == "__main__":
    unittest.main()
