"""Contract of ui-event.js: a failed target check sends nothing (dry run prints SENT instead of posting)."""
import os
import subprocess
import sys
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/development/ui-event.js"
SLIDER = ["AXSlider", "Playback position|Position"]


def osascript(*args, dry=True):
    env = dict(os.environ, DICT_UI_EVENT_DRY_RUN="1" if dry else "0")
    return subprocess.run(["osascript", "-l", "JavaScript", *args], capture_output=True, text=True, timeout=30, env=env)


def front_pid():
    code = "ObjC.import('AppKit'); $.NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier"
    result = osascript("-e", code, dry=False)
    return result.stdout.strip() if result.returncode == 0 and result.stdout.strip().isdigit() else None


@unittest.skipUnless(sys.platform == "darwin", "macOS only")
class UiEventContractTests(unittest.TestCase):
    def setUp(self):
        self.front = front_pid()
        if self.front is None:
            self.skipTest("no frontmost application in this session")

    def run_event(self, *args):
        return osascript(str(SCRIPT), *args)

    def assert_nothing_sent(self, result):
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("SENT", result.stdout + result.stderr)

    def test_dry_run_reports_a_key_when_every_check_passes(self):
        result = self.run_event("key", self.front, "49")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("SENT key 49 down", result.stdout + result.stderr)

    def test_key_to_a_process_that_is_not_in_front_sends_nothing(self):
        other = "1" if self.front != "1" else "2"
        result = self.run_event("key", other, "49")
        self.assert_nothing_sent(result)
        self.assertIn("not active", result.stderr)

    def test_key_with_the_wrong_focus_role_sends_nothing(self):
        result = self.run_event("key", self.front, "49", "AXNoSuchRole")
        self.assert_nothing_sent(result)
        self.assertIn("nothing was sent", result.stderr)

    def test_click_on_another_element_sends_nothing(self):
        result = self.run_event("click", self.front, "1", "1", *SLIDER)
        self.assert_nothing_sent(result)

    def test_click_when_the_process_is_not_in_front_sends_nothing(self):
        other = "1" if self.front != "1" else "2"
        result = self.run_event("click", other, "1", "1", *SLIDER)
        self.assert_nothing_sent(result)
        self.assertIn("not active", result.stderr)

    def test_arrow_when_the_slider_is_not_under_the_point_sends_nothing(self):
        result = self.run_event("arrow", self.front, "124", "1", "1", *SLIDER)
        self.assert_nothing_sent(result)


if __name__ == "__main__":
    unittest.main()
