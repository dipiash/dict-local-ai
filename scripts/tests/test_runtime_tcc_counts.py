from datetime import datetime
import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location(
    "runtime_faults", Path(__file__).resolve().parents[1] / "development/check-runtime-faults.py"
)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class RuntimeTCCCountTests(unittest.TestCase):
    def test_tcc_counts_are_scoped_and_not_failures(self):
        start = datetime.fromisoformat("2000-01-01T10:00:00+00:00")
        end = datetime.fromisoformat("2000-01-01T10:01:00+00:00")
        def line(at, pid):
            return f"2000-01-01 {at}.000000+0000 0x1 Default 0x0 {pid} 14 DictLocalAI: TCCAccessRequest() IPC\n"
        rows = [line("10:00:10", 123), line("10:00:12", 456), line("09:59:59", 123)]
        self.assertEqual(MODULE.check(rows, 123, start, end, include_tcc=True),
                         {"observed": 1, "faults": {}, "tcc_ipc": 1})
        self.assertEqual(MODULE.check(rows, 123, start, end), {"observed": 1, "faults": {}})
