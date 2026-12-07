import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
NOTICES = (ROOT / "THIRD_PARTY_NOTICES.md").read_text()
LICENSE = ROOT / "Resources/Licenses/Silero-VAD-6.3-MIT-LICENSE.txt"


class VoiceNoticeTests(unittest.TestCase):
    def test_silero_ships_the_full_mit_text(self):
        text = LICENSE.read_text()
        self.assertIn("Copyright (c) 2020-present Silero Team", text)
        self.assertIn("Permission is hereby granted, free of charge", text)
        self.assertIn("The above copyright notice and this permission notice shall be included", text)
        self.assertIn("THE SOFTWARE IS PROVIDED \"AS IS\"", text)
        self.assertIn(LICENSE.name, NOTICES)

    def test_resnet_attribution_names_pyannote_and_the_changes(self):
        line = next(x for x in NOTICES.splitlines() if x.startswith("- WeSpeaker ResNet34-LM"))
        for needed in (
            "pyannote/wespeaker-voxceleb-resnet34-LM",
            "Fluid Inference",
            "fbank",
            "fixed input shapes",
            "8-bit palettized",
            "CC BY 4.0",
            "NOTICE.md#legacy-artifacts",
        ):
            self.assertIn(needed, line)


if __name__ == "__main__":
    unittest.main()
