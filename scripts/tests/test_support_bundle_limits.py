import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "support_bundle_limits", Path(__file__).resolve().parents[1] / "development/support-bundle.py"
)
BUNDLE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BUNDLE)


class LimitsTests(unittest.TestCase):
    def test_long_line_stops_without_reading_private_tail(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "session-example.log").write_bytes(b"x" * (BUNDLE.MAX_LOG_LINE_BYTES + 1)
                                                       + b"\n[+1.0s] [app] launch\n")
            entries, events = BUNDLE.collect_logs(root, BUNDLE.Filter([]), 5)
            self.assertEqual(entries[0]["content"], "")
            self.assertEqual(entries[0]["dropped"]["source_truncated"], 1)
            self.assertFalse(events)

    def test_budget_does_not_export_partial_line(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "session-example.log").write_text("[+1.0s] [app] launch\n" * 10)
            with patch.object(BUNDLE, "MAX_LOG_INPUT_BYTES", 25):
                entries, events = BUNDLE.collect_logs(root, BUNDLE.Filter([]), 5)
            self.assertEqual(sum(events.values()), 1)
            self.assertGreaterEqual(entries[0]["dropped"]["source_truncated"], 1)

    def test_linked_source_is_not_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "unrelated.txt"
            source.write_text("[+1.0s] [app] launch\n")
            os.link(source, root / "session-example.log")
            entries, events = BUNDLE.collect_logs(root, BUNDLE.Filter([]), 5)
            self.assertEqual(entries[0]["dropped"]["source_skipped"], 1)
            self.assertFalse(events)

    def test_symlink_directory_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "actual").mkdir()
            (root / "link").symlink_to(root / "actual", target_is_directory=True)
            with self.assertRaises(BUNDLE.Refusal):
                BUNDLE.collect_logs(root / "link", BUNDLE.Filter([]), 5)

    def test_snapshot_rejects_symlinked_logs_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "real").mkdir()
            (root / "logs").symlink_to(root / "real", target_is_directory=True)
            with self.assertRaises(BUNDLE.Refusal):
                BUNDLE.read_snapshot(root)

    def test_snapshot_rejects_oversized_input(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "summary.json").write_bytes(b"x" * 32)
            with patch.object(BUNDLE, "MAX_SNAPSHOT_BYTES", 16):
                with self.assertRaises(BUNDLE.Refusal):
                    BUNDLE.read_snapshot(root)
