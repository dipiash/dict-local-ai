import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts' / 'evaluation'))
import silero_coreml as sc  # noqa: E402

MANIFEST = (ROOT / 'Sources/DictLocalAI/Platform/Speech/VoiceModelManifest.swift').read_text()


def swift_files(name):
    body = MANIFEST.split(f'static let {name} = Folder(')[1].split('])')[0]
    return dict(re.findall(r'"([^"]+)":\s*"([0-9a-f]{64})"', body))


class VoiceModelManifestTests(unittest.TestCase):
    """The app installs the models the benches pin: one revision, one sha256 per file."""

    def test_resnet34_is_pinned_by_revision_and_a_sha256_per_file(self):
        self.assertRegex(MANIFEST, r'static let revision = "[0-9a-f]{40}"')
        self.assertIn('folder: "wespeaker_v2.mlmodelc"', MANIFEST)
        self.assertEqual(
            set(swift_files('embedding')),
            {'analytics/coremldata.bin', 'coremldata.bin', 'metadata.json', 'model.mil', 'weights/weight.bin'})

    def test_silero_files_match_the_converter_and_the_shipped_copy(self):
        self.assertIn(f'folder: "{sc.MODEL_NAME}"', MANIFEST)
        files = swift_files('vad')
        for name, digest in sc.COREML_FILES.items():
            self.assertEqual(files[name], digest)
        self.assertTrue((ROOT / 'Resources/Models' / sc.MODEL_NAME / 'weights/weight.bin').is_file())


if __name__ == '__main__':
    unittest.main()
