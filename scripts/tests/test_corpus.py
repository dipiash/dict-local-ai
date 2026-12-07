import copy
import importlib.util
import json
import pathlib
import shutil
import tempfile
import unittest
import wave

EVAL = pathlib.Path(__file__).resolve().parents[1] / 'evaluation'
spec = importlib.util.spec_from_file_location('corpus_under_test', EVAL / 'corpus.py')
corpus = importlib.util.module_from_spec(spec)
spec.loader.exec_module(corpus)


def record(name, split, speaker, source, **extra):
    base = {
        'id': name, 'language': 'en', 'categories': ['qa'], 'split': split, 'origin': 'synthetic',
        'source': source, 'speakers': [speaker], 'audio': f'{name}.wav',
        'reference_text': f'{name}.txt', 'rttm': f'{name}.rttm',
        'consent': 'synthetic', 'annotation': 'synthetic_exact',
    }
    base.update(extra)
    return base


def write_files(root, name, speaker='s1', seconds=2):
    with wave.open(str(root / f'{name}.wav'), 'wb') as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(8000)
        audio.writeframes(bytes([ord(name[0]) % 256]) * (2 * 8000 * seconds))
    (root / f'{name}.txt').write_text(f'hello world from {name}\n', encoding='utf-8')
    (root / f'{name}.rttm').write_text(
        f'SPEAKER {name} 1 0.100 1.000 <NA> <NA> {speaker} <NA> <NA>\n', encoding='utf-8')


class CorpusValidationTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.directory.name)
        self.addCleanup(self.directory.cleanup)
        write_files(self.root, 'a', 'spk_a')
        write_files(self.root, 'b', 'spk_b')
        self.manifest = {'schema_version': 1, 'records': [
            record('a', 'calibration', 'spk_a', 'src_a'),
            record('b', 'test', 'spk_b', 'src_b'),
        ]}

    def validate(self, manifest=None):
        return corpus.validate_manifest(manifest or self.manifest, self.root)

    def test_valid_corpus_has_no_errors(self):
        errors, warnings = self.validate()
        self.assertEqual(errors, [])
        self.assertEqual(warnings, [])

    def test_speaker_shared_between_splits_is_an_error(self):
        self.manifest['records'][1]['speakers'] = ['spk_a']
        write_files(self.root, 'b', 'spk_a')
        errors, _ = self.validate()
        self.assertTrue(any('speaker shared' in e for e in errors), errors)

    def test_source_shared_between_splits_is_an_error(self):
        self.manifest['records'][1]['source'] = 'src_a'
        errors, _ = self.validate()
        self.assertTrue(any('source shared' in e for e in errors), errors)

    def test_same_audio_content_in_both_splits_is_an_error_without_any_declared_hash(self):
        shutil.copy(self.root / 'a.wav', self.root / 'b.wav')
        errors, _ = self.validate()
        self.assertTrue(any('the same audio' in e for e in errors), errors)

    def test_wrong_declared_hash_is_an_error_and_right_one_passes(self):
        self.manifest['records'][0]['audio_sha256'] = 'f' * 64
        errors, _ = self.validate()
        self.assertTrue(any('a: audio_sha256 does not match' in e for e in errors), errors)
        self.manifest['records'][0]['audio_sha256'] = corpus.sha256_file(self.root / 'a.wav')
        self.assertEqual(self.validate()[0], [])

    def test_declared_hash_cannot_hide_shared_audio(self):
        shutil.copy(self.root / 'a.wav', self.root / 'b.wav')
        self.manifest['records'][1]['audio_sha256'] = 'e' * 64
        errors, _ = self.validate()
        self.assertTrue(any('b: audio_sha256 does not match' in e for e in errors), errors)
        self.assertTrue(any('the same audio' in e for e in errors), errors)

    def test_same_reference_line_in_both_splits_is_an_error_after_normalization(self):
        (self.root / 'a.txt').write_text('Shared line, here!\nonly a\n', encoding='utf-8')
        (self.root / 'b.txt').write_text('shared   LINE here\nonly b\n', encoding='utf-8')
        errors, _ = self.validate()
        self.assertTrue(any('1 normalized reference lines appear in both' in e for e in errors), errors)

    def test_composed_and_decomposed_lines_count_as_the_same_line(self):
        (self.root / 'a.txt').write_text('отчёт готов\n', encoding='utf-8')
        (self.root / 'b.txt').write_text('отче\u0308т готов\n', encoding='utf-8')
        errors, _ = self.validate()
        self.assertTrue(any('normalized reference lines appear' in e for e in errors), errors)

    def test_empty_null_or_blank_source_and_speaker_ids_are_errors(self):
        for bad in ('', None, '   ', 5):
            self.manifest['records'][0]['source'] = bad
            errors, _ = self.validate()
            self.assertTrue(any('source must be a non-empty id' in e for e in errors), (bad, errors))
        self.manifest['records'][0]['source'] = 'src_a'
        for bad in ([''], [None], ['  '], ['x', 'x']):
            self.manifest['records'][0]['speakers'] = bad
            errors, _ = self.validate()
            self.assertTrue(any('a: speakers' in e for e in errors), (bad, errors))

    def test_reference_with_only_punctuation_has_no_words(self):
        (self.root / 'a.txt').write_text('... ?!\n', encoding='utf-8')
        errors, _ = self.validate()
        self.assertTrue(any('no words after normalization' in e for e in errors), errors)

    def test_speech_rttm_is_checked_when_present(self):
        self.manifest['records'][0]['speech_rttm'] = 'a.speech.rttm'
        errors, _ = self.validate()
        self.assertTrue(any('speech_rttm file not found' in e for e in errors), errors)
        (self.root / 'a.speech.rttm').write_text(
            'SPEAKER a 1 0.100 5.000 <NA> <NA> speech <NA> <NA>\n', encoding='utf-8')
        errors, _ = self.validate()
        self.assertTrue(any('speech_rttm span ends after' in e for e in errors), errors)
        (self.root / 'a.speech.rttm').write_text(
            'SPEAKER a 1 0.100 1.000 <NA> <NA> speech <NA> <NA>\n', encoding='utf-8')
        self.assertEqual(self.validate()[0], [])

    def test_dependent_test_records_are_listed_by_shared_voice_family(self):
        self.manifest['speakers'] = {'spk_a': {'family': 'v'}, 'spk_b': {'family': 'v'}}
        self.assertEqual(corpus.shared_voice_families(self.manifest), {'b': ['v']})
        self.manifest['speakers']['spk_b'] = {'family': 'w'}
        self.assertEqual(corpus.shared_voice_families(self.manifest), {})

    def test_shared_voice_family_is_only_a_warning(self):
        self.manifest['speakers'] = {'spk_a': {'family': 'v'}, 'spk_b': {'family': 'v'}}
        errors, warnings = self.validate()
        self.assertEqual(errors, [])
        self.assertTrue(any('family' in w for w in warnings), warnings)

    def test_missing_files_are_errors(self):
        (self.root / 'a.wav').unlink()
        (self.root / 'a.txt').unlink()
        errors, _ = self.validate()
        self.assertTrue(any('a: audio file not found' in e for e in errors), errors)
        self.assertTrue(any('a: reference_text file not found' in e for e in errors), errors)

    def test_missing_fields_and_unknown_values_are_errors(self):
        broken = copy.deepcopy(self.manifest)
        del broken['records'][0]['rttm']
        broken['records'][1]['categories'] = ['karaoke']
        broken['records'][1]['split'] = 'holdout'
        errors, _ = self.validate(broken)
        self.assertTrue(any('missing fields rttm' in e for e in errors), errors)
        self.assertTrue(any("unknown category 'karaoke'" in e for e in errors), errors)
        self.assertTrue(any('split must be' in e for e in errors), errors)

    def test_duplicate_ids_are_errors(self):
        self.manifest['records'][1]['id'] = 'a'
        errors, _ = self.validate()
        self.assertTrue(any('duplicate id' in e for e in errors), errors)

    def test_rttm_speaker_outside_record_is_an_error(self):
        write_files(self.root, 'a', 'stranger')
        errors, _ = self.validate()
        self.assertTrue(any('rttm speakers not in speakers' in e for e in errors), errors)

    def test_rttm_turn_after_audio_end_is_an_error(self):
        (self.root / 'a.rttm').write_text(
            'SPEAKER a 1 1.500 1.000 <NA> <NA> spk_a <NA> <NA>\n', encoding='utf-8')
        errors, _ = self.validate()
        self.assertTrue(any('ends after the audio ends' in e for e in errors), errors)

    def test_malformed_rttm_is_an_error(self):
        (self.root / 'a.rttm').write_text('garbage\n', encoding='utf-8')
        errors, _ = self.validate()
        self.assertTrue(any('RTTM SPEAKER line' in e for e in errors), errors)

    def test_empty_reference_is_an_error(self):
        (self.root / 'a.txt').write_text('  \n', encoding='utf-8')
        errors, _ = self.validate()
        self.assertTrue(any('no words after normalization' in e for e in errors), errors)

    def test_synthetic_and_real_origins_cannot_borrow_each_other_labels(self):
        self.manifest['records'][0]['annotation'] = 'verified'
        self.manifest['records'][1].update(origin='real', consent='granted')
        errors, _ = self.validate()
        self.assertTrue(any('a: synthetic records need' in e for e in errors), errors)
        self.assertTrue(any('b: real records cannot use' in e for e in errors), errors)

    def test_wrong_schema_version_and_empty_records(self):
        errors, _ = corpus.validate_manifest({'schema_version': 2, 'records': []}, self.root)
        self.assertEqual(len(errors), 2)


class CorpusUsageTests(unittest.TestCase):
    def real(self, consent, annotation):
        return record('r', 'test', 's', 'src', origin='real', consent=consent, annotation=annotation)

    def test_no_consent_means_excluded_from_metrics(self):
        self.assertEqual(corpus.usage(self.real('not_granted', 'verified')), 'excluded')
        self.assertFalse(corpus.valid_for_quality_claims(self.real('not_granted', 'verified')))

    def test_excluded_records_do_not_need_their_files(self):
        manifest = {'schema_version': 1, 'records': [
            self.real('not_granted', 'unverified') | {'speakers': ['s']}]}
        with tempfile.TemporaryDirectory() as directory:
            errors, warnings = corpus.validate_manifest(manifest, directory)
        self.assertEqual(errors, [])
        self.assertTrue(any('excluded from metrics' in w for w in warnings))

    def test_unverified_annotation_is_diagnostic_only(self):
        item = self.real('granted', 'unverified')
        self.assertEqual(corpus.usage(item), 'unverified')
        self.assertFalse(corpus.valid_for_quality_claims(item))

    def test_only_verified_real_records_support_quality_claims(self):
        self.assertTrue(corpus.valid_for_quality_claims(self.real('granted', 'verified')))
        synthetic = record('s', 'test', 's', 'src')
        self.assertEqual(corpus.usage(synthetic), 'synthetic')
        self.assertFalse(corpus.valid_for_quality_claims(synthetic))


class CorpusTemplateTests(unittest.TestCase):
    def test_template_is_valid_and_excluded_until_a_human_fills_it(self):
        path = EVAL / 'corpus' / 'corpus.template.json'
        manifest = json.loads(path.read_text(encoding='utf-8'))
        errors, _ = corpus.validate_manifest(manifest, path.parent)
        self.assertEqual(errors, [])
        self.assertTrue(all(corpus.usage(r) == 'excluded' for r in manifest['records']))


if __name__ == '__main__':
    unittest.main()
