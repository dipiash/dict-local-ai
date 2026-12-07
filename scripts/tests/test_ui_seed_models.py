import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts' / 'development'))
import ui_seed_models as seed  # noqa: E402

UUID = '00000000-0000-4000-8000-000000000001'


class SeedModelsTests(unittest.TestCase):
    def make_source(self, root):
        models = root / 'real' / 'Models'
        folder = models / 'Verified' / 'ultra' / UUID
        (folder / 'Encoder.mlmodelc').mkdir(parents=True)
        (folder / 'Encoder.mlmodelc' / 'weight.bin').write_bytes(b'weights')
        (models / 'receipts').mkdir()
        receipt = {'repository': 'r', 'revision': 'a' * 40, 'localPath': str(folder), 'sha256': {'k': 'v'},
                   'installedAt': 1.0, 'format': 2}
        (models / 'receipts' / 'ultra.json').write_text(json.dumps(receipt))
        return models

    def test_models_and_receipts_land_in_the_isolated_root_and_the_source_is_unchanged(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            models = self.make_source(root)
            before = (models / 'receipts' / 'ultra.json').read_text()
            data = root / 'data'
            self.assertEqual(seed.seed(models, data), ['ultra'])
            copied = data / 'Models' / 'Verified' / 'ultra' / UUID
            self.assertEqual((copied / 'Encoder.mlmodelc' / 'weight.bin').read_bytes(), b'weights')
            receipt = json.loads((data / 'Models' / 'receipts' / 'ultra.json').read_text())
            self.assertEqual(receipt['localPath'], str(copied.resolve()))
            self.assertEqual(receipt['sha256'], {'k': 'v'})
            self.assertEqual((models / 'receipts' / 'ultra.json').read_text(), before)
            (copied / 'Encoder.mlmodelc' / 'weight.bin').write_bytes(b'changed')
            self.assertEqual((models / 'Verified' / 'ultra' / UUID / 'Encoder.mlmodelc' / 'weight.bin').read_bytes(),
                             b'weights')

    def test_a_receipt_pointing_outside_the_verified_folder_is_skipped(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            models = self.make_source(root)
            path = models / 'receipts' / 'ultra.json'
            receipt = json.loads(path.read_text())
            receipt['localPath'] = str(root)
            path.write_text(json.dumps(receipt))
            self.assertEqual(seed.seed(models, root / 'data'), [])

    def test_destination_inside_the_source_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            models = self.make_source(Path(folder))
            with self.assertRaises(SystemExit):
                seed.seed(models, models / 'inner')

    def test_both_live_scenarios_ask_for_the_models_before_start(self):
        for name in ('ui-busy-notice-macos.sh', 'ui-clipboard-restore-macos.sh'):
            lines = (ROOT / 'scripts' / 'development' / name).read_text().splitlines()
            self.assertLess(lines.index('UI_SEED_MODELS=1'), lines.index('ui_start'), name)

    def test_the_library_seeds_only_on_request(self):
        text = (ROOT / 'scripts' / 'development' / 'ui-data-dir-lib.sh').read_text()
        self.assertIn('if [[ "$UI_SEED_MODELS" == 1 ]]; then ui_seed_models; fi', text)


if __name__ == '__main__':
    unittest.main()
