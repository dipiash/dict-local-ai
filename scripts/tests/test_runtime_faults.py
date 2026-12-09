from datetime import datetime
import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location(
    "runtime_faults", Path(__file__).resolve().parents[1] / "development/check-runtime-faults.py"
)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def line(timestamp, pid, message):
    return f"{timestamp} 0x1 Fault 0x0 {pid} 14 DictLocalAI: {message}\n"


class RuntimeFaultTests(unittest.TestCase):
    def test_only_exact_process_and_interval_are_counted(self):
        start = datetime.fromisoformat("2000-01-01T10:00:00+00:00")
        end = datetime.fromisoformat("2000-01-01T10:01:00+00:00")
        warning = MODULE.SIGNATURES["swiftui_publication"]
        rows = [line("2000-01-01 09:59:00.000000+0000", 123, warning),
                line("2000-01-01 10:00:10.000000+0000", 456, warning),
                line("2000-01-01 10:00:15.000000+0000", 123, warning),
                line("2000-01-01 10:00:20.000000+0000", 123, "intentional storage failure")]
        self.assertEqual(MODULE.check(rows, 123, start, end),
                         {"observed": 2, "faults": {"swiftui_publication": 1}})

    def test_every_target_signature_is_detected(self):
        start = datetime.fromisoformat("2000-01-01T10:00:00+00:00")
        end = datetime.fromisoformat("2000-01-01T10:01:00+00:00")
        rows = [line("2000-01-01 10:00:10.000000+0000", 123, value)
                for value in MODULE.SIGNATURES.values()]
        self.assertEqual(MODULE.check(rows, 123, start, end)["faults"],
                         {key: 1 for key in MODULE.SIGNATURES})
