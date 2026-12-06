import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

DEV = Path(__file__).resolve().parents[1] / "development"
sys.path.insert(0, str(DEV))
from layout_hash import layout_hash  # noqa: E402


class LayoutHashTests(unittest.TestCase):
    def test_matches_the_value_pinned_by_the_swift_test(self):
        segments = [(0, 1.5, "S1"), (1.5, 3.0, "S2"), (3.0, 4.2, "S1"), (4.2, 5, None)]
        self.assertEqual(layout_hash(segments), "a7f9edb5a3d39a2c")

    def test_order_and_unassigned_segments_do_not_change_it(self):
        a = [(0, 1, "S1"), (1, 2, "S2")]
        self.assertEqual(layout_hash(a), layout_hash(list(reversed(a)) + [(2, 3, None)]))
        self.assertNotEqual(layout_hash(a), layout_hash([(0, 1, "S1"), (1, 2.5, "S2")]))

    def test_cli_reads_the_segments_of_one_recording(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "history.sqlite3"
            database = sqlite3.connect(path)
            database.execute("CREATE TABLE recording_segments(recording_id TEXT, start REAL, end REAL, speaker_id TEXT)")
            database.executemany(
                "INSERT INTO recording_segments VALUES('r',?,?,?)",
                [(0, 1.5, "S1"), (1.5, 3.0, "S2"), (3.0, 4.2, "S1"), (4.2, 5, None)])
            database.commit()
            database.close()
            result = subprocess.run(
                [sys.executable, "-I", str(DEV / "layout_hash.py"), str(path), "r"],
                capture_output=True, text=True, check=True)
            self.assertEqual(result.stdout.strip(), "a7f9edb5a3d39a2c")


if __name__ == "__main__":
    unittest.main()
