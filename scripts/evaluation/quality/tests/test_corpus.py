import hashlib
from pathlib import Path
import tempfile
import unittest
from corpus_manifest import validate


def fixture():
    records = []
    for index, (split, role, speaker, session) in enumerate([
        ('calibration', 'enrollment', 'a', 's0'), ('calibration', 'evaluation', 'a', 's1'),
        ('holdout', 'enrollment', 'b', 's2'), ('holdout', 'evaluation', 'b', 's3'),
        ('holdout', 'evaluation', 'c', 's4')]):
        records.append(dict(recording_id=f'r{index}', split=split, role=role, kind='synthetic', speaker=speaker, speakers=[speaker], session=session, consent_confirmed=True, annotation_reviewed=True, annotation_version='v1', language='ru', condition='quiet', duration=1, audio_sha256=hashlib.sha256(str(index).encode()).hexdigest(), audio_file=f'{index}.raw'))
    return {'schema_version': 1, 'recordings': records}


class CorpusTest(unittest.TestCase):
    def test_metadata_and_bytes(self):
        manifest = fixture()
        with tempfile.TemporaryDirectory() as tmp:
            for i in range(5):
                (Path(tmp) / f'{i}.raw').write_bytes(str(i).encode())
            result = validate(manifest, tmp)
            self.assertTrue(result['hashes_verified_against_audio'])
            self.assertFalse(result['declared_real_only'])
            self.assertEqual(result['release_gate'], 'NOT ESTABLISHED')
            (Path(tmp) / '4.raw').write_bytes(b'changed')
            with self.assertRaises(ValueError):
                validate(manifest, tmp)

    def test_leakage_and_missing_consent(self):
        for field, value in [('speakers', ['a']), ('session', 's0'), ('consent_confirmed', False), ('annotation_reviewed', False)]:
            manifest = fixture()
            manifest['recordings'][-1][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate(manifest)

    def test_duplicate_audio(self):
        manifest = fixture()
        manifest['recordings'][-1]['audio_sha256'] = manifest['recordings'][0]['audio_sha256']
        with self.assertRaises(ValueError):
            validate(manifest)

    def test_traversal(self):
        manifest = fixture()
        manifest['recordings'][0]['audio_file'] = '../private.raw'
        with tempfile.TemporaryDirectory() as tmp, self.assertRaises(ValueError):
            validate(manifest, tmp)
