"""A test must not build a session or an app service with the real keyboard tap (Hotkeys() with no arguments).

DictationSession installs the tap in its init, so a test must pass a Hotkeys with a fake driver; Hotkeys has no default driver.
"""
import re
import unittest
from pathlib import Path

TESTS = Path(__file__).resolve().parent.parent.parent / 'Tests'
FORBIDDEN = [
    re.compile(r'DictationSession\([^)]*hotkeys:\s*Hotkeys\(\)', re.S),
    re.compile(r'\bAppServices\(\)'),
    re.compile(r'DictationSession\((?:(?!hotkeys:)[^)])*\)'),
    re.compile(r'\b(?:tapDriver|driver):\s*\.system'),
    re.compile(r'\bHotkeys\((?:(?!tapDriver:)[^)])*\)'),
]


class NoRealEventTapTests(unittest.TestCase):
    def test_no_test_creates_a_session_or_services_with_the_real_tap(self):
        found = []
        files = sorted(TESTS.rglob('*.swift'))
        self.assertGreater(len(files), 50)
        for path in files:
            text = path.read_text()
            for pattern in FORBIDDEN:
                if pattern.search(text):
                    found.append(f'{path.name}: {pattern.pattern}')
        self.assertEqual(found, [])

    def test_the_contract_flags_the_calls_that_reached_the_system_driver(self):
        bad = [
            'Hotkeys(secureInput: fake.probe).install()',
            'Hotkeys()',
            'Hotkeys(accessibility: { true })',
            'Hotkeys(tapDriver: .system)',
            'ShortcutEventTap(decide: { _, _ in false }, disabled: {}, driver: .system)',
        ]
        for text in bad:
            self.assertTrue(any(p.search(text) for p in FORBIDDEN), text)
        self.assertFalse(any(p.search('Hotkeys(secureInput: x, tapDriver: .inert)') for p in FORBIDDEN))


if __name__ == '__main__':
    unittest.main()
