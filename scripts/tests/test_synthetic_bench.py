import argparse
import array
import contextlib
import hashlib
import io
import os
import importlib.util
import json
import pathlib
import random
import re
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

EVAL = pathlib.Path(__file__).resolve().parents[1] / 'evaluation'
spec = importlib.util.spec_from_file_location('synthetic_bench_under_test', EVAL / 'synthetic_bench.py')
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)
corpus = bench.corpus
try:
    import pyannote.metrics
    HAS_DER = True
except ImportError:
    HAS_DER = False

MINI_SPEC = {
    'schema_version': 1, 'seed': 7, 'sample_rate': 16000, 'lead_seconds': 0.3, 'tail_seconds': 0.3,
    'gap_seconds': [0.4, 0.8], 'overlap_seconds': [0.3, 0.5],
    'profiles': {'en_cal_a': {'voice': 'Samantha', 'rate': 175},
                 'en_cal_b': {'voice': 'Daniel', 'rate': 175},
                 'en_test_a': {'voice': 'Fred', 'rate': 175},
                 'en_test_b': {'voice': 'Moira', 'rate': 175}},
    'items': [
        {'id': 'cal-x', 'split': 'cal', 'language': 'en', 'categories': ['overlap'], 'layout': 'overlap',
         'source': 'script-cal-x', 'turns': [{'speaker': 'en_cal_a', 'text': 'Hello there, how are you.'},
                                              {'speaker': 'en_cal_b', 'text': 'I am fine, thank you.'}]},
        {'id': 'test-x', 'split': 'test', 'language': 'en', 'categories': ['qa'], 'layout': 'sequential',
         'source': 'script-test-x', 'turns': [{'speaker': 'en_test_a', 'text': 'What time is it now.'},
                                               {'speaker': 'en_test_b', 'text': 'It is almost noon.'}]},
    ],
}


class LayoutTests(unittest.TestCase):
    def test_sequential_turns_never_overlap_and_keep_gaps(self):
        rng = random.Random(1)
        starts = bench.plan_layout('sequential', [2.0, 1.0, 3.0], rng, [0.4, 1.2], [0.6, 1.4], 0.3)
        self.assertEqual(starts[0], 0.3)
        ends = [s + d for s, d in zip(starts, [2.0, 1.0, 3.0])]
        for index in (1, 2):
            self.assertGreaterEqual(starts[index] - ends[index - 1], 0.4 - 0.001)

    def test_overlap_layout_overlaps_odd_turns_within_range(self):
        durations = [3.0, 3.0, 3.0, 3.0]
        starts = bench.plan_layout('overlap', durations, random.Random(2), [0.4, 1.2], [0.6, 1.4], 0.3)
        for index in (1, 3):
            shared = starts[index - 1] + durations[index - 1] - starts[index]
            self.assertTrue(0.6 - 0.001 <= shared <= 1.4 + 0.001, shared)
        self.assertGreater(starts[2], starts[1] + durations[1])

    def test_same_seed_gives_same_layout(self):
        def plan():
            return bench.plan_layout('overlap', [2, 2, 2], random.Random('7:cal-x'), [0.4, 1.2], [0.6, 1.4], 0.3)
        self.assertEqual(plan(), plan())

    def test_overlap_is_limited_for_short_turns(self):
        starts = bench.plan_layout('overlap', [0.5, 0.5], random.Random(3), [0.4, 1.2], [5, 6], 0.0)
        self.assertGreaterEqual(starts[1], 0.5 - 0.6 * 0.5 - 0.001)


class AudioTests(unittest.TestCase):
    def test_synthesis_timeout_does_not_expose_text(self):
        with tempfile.TemporaryDirectory() as directory:
            with mock.patch.object(bench.subprocess, 'run', side_effect=subprocess.TimeoutExpired('secret', 60)) as run:
                with self.assertRaisesRegex(RuntimeError, 'Speech synthesis timed out') as error:
                    bench.render_utterance({'voice': 'Samantha', 'rate': 175}, 'secret', 16000, directory)
                self.assertNotIn('secret', str(error.exception))
                self.assertEqual(run.call_args.kwargs['timeout'], bench.SAY_TIMEOUT_SECONDS)

    def test_trim_silence_keeps_only_voiced_span(self):
        samples = array.array('h', [0] * 10 + [1000, -2000, 1500] + [0] * 7)
        self.assertEqual(list(bench.trim_silence(samples)), [1000, -2000, 1500])
        self.assertEqual(len(bench.trim_silence(array.array('h', [0] * 5))), 0)

    def test_mix_sums_and_clips(self):
        loud = array.array('h', [30000] * 4)
        mixed = bench.mix([(0, loud), (0, loud)], 4, 2)
        self.assertEqual(list(mixed[:4]), [32767] * 4)
        self.assertEqual(len(mixed), 8)

    def test_speech_spans_split_at_pauses_of_min_length_only(self):
        loud, quiet = [1000] * 10, [0] * 5
        samples = array.array('h', loud + quiet + loud + [0] * 2 + loud)
        self.assertEqual(bench.speech_spans(samples, 5), [(0, 10), (15, 37)])
        self.assertEqual(bench.speech_spans(samples, 6), [(0, 37)])
        self.assertEqual(bench.speech_spans(array.array('h', [0] * 4), 2), [])

    def test_speech_rttm_has_a_pause_gap_only_for_quiet_runs_of_min_length(self):
        rate = 1000
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            for name, pause in (('long', 300), ('short', 50)):
                samples = array.array('h', [1000] * 1000 + [0] * pause + [1000] * 1000)
                bench.write_wav(root / f'{name}.wav', samples, rate)
                bench.write_speech_rttm(root / f'{name}.wav', root / f'{name}.rttm', name)
            self.assertEqual(corpus.read_rttm(root / 'long.rttm'),
                             [('speech', 0.0, 1.0), ('speech', 1.3, 2.3)])
            self.assertEqual(corpus.read_rttm(root / 'short.rttm'), [('speech', 0.0, 2.05)])

    def test_say_command_uses_fixed_voice_rate_and_pitch(self):
        command = bench.say_command({'voice': 'Milena', 'rate': 170, 'pbas': 30}, 'Привет', '/tmp/x.wav', 16000)
        self.assertEqual(command[:5], ['say', '-v', 'Milena', '-r', '170'])
        self.assertIn('--data-format=LEI16@16000', command)
        self.assertEqual(command[-1], '[[pbas 30]] Привет')
        plain = bench.say_command({'voice': 'Daniel', 'rate': 175}, 'Hi', '/tmp/x.wav', 16000)
        self.assertEqual(plain[-1], 'Hi')

    def test_rttm_line_format(self):
        self.assertEqual(bench.rttm_line('u', 's', 1.0, 2.5),
                         'SPEAKER u 1 1.000 1.500 <NA> <NA> s <NA> <NA>\n')


class SpecTests(unittest.TestCase):
    def setUp(self):
        self.spec = bench.load_spec()

    def test_every_speaker_has_a_profile_and_splits_are_disjoint(self):
        groups = {'cal': set(), 'test': set()}
        sources = {'cal': set(), 'test': set()}
        for item in self.spec['items']:
            sources[item['split']].add(item['source'])
            for turn in item['turns']:
                self.assertIn(turn['speaker'], self.spec['profiles'])
                groups[item['split']].add(turn['speaker'])
        self.assertFalse(groups['cal'] & groups['test'])
        self.assertFalse(sources['cal'] & sources['test'])

    def test_both_splits_cover_every_language_and_category(self):
        for split in ('cal', 'test'):
            items = [i for i in self.spec['items'] if i['split'] == split]
            self.assertEqual({i['language'] for i in items}, {'ru', 'en', 'mixed'})
            categories = {c for i in items for c in i['categories']}
            self.assertEqual(categories, corpus.CORE_CATEGORIES)
            self.assertTrue(any(i['layout'] == 'overlap' for i in items))

    def test_texts_avoid_digits_so_wer_is_not_about_number_formatting(self):
        for item in self.spec['items']:
            for turn in item['turns']:
                self.assertIsNone(re.search(r'\d', turn['text']), turn['text'])

    def test_similar_voice_items_use_two_distinct_profiles(self):
        for item in self.spec['items']:
            if 'similar_voices' in item['categories']:
                self.assertEqual(len({t['speaker'] for t in item['turns']}), 2)

    def manifest_for(self, spec):
        dependent = bench.spec_dependent_families(spec)
        records = []
        for item in spec['items']:
            record = bench.build_record(item, spec, 'x')
            if item['id'] in dependent:
                record['shared_voice_families'] = dependent[item['id']]
            records.append(record)
        return {'speakers': {n: {'family': p['voice']} for n, p in spec['profiles'].items()},
                'records': records}

    def test_dependency_is_computed_from_spec_voices(self):
        dependent = bench.spec_dependent_families(self.spec)
        self.assertTrue(dependent)
        for name, families in dependent.items():
            self.assertTrue(name.startswith('test-'))
            self.assertEqual(families, ['Milena'])
        self.assertNotIn('test-tech-en', dependent)
        changed = json.loads(json.dumps(self.spec))
        changed['profiles']['en_test_a']['voice'] = 'Samantha'
        self.assertIn('test-tech-en', bench.spec_dependent_families(changed))

    def test_manifest_matching_the_spec_has_no_problems(self):
        self.assertEqual(bench.manifest_spec_problems(self.manifest_for(self.spec), self.spec), [])

    def test_swapped_splits_are_found_even_when_flags_look_fine(self):
        manifest = self.manifest_for(self.spec)
        for record in manifest['records']:
            record['split'] = 'test' if record['split'] == 'calibration' else 'calibration'
        problems = bench.manifest_spec_problems(manifest, self.spec)
        self.assertTrue(any('differs from spec in split' in p for p in problems), problems)

    def test_removed_dependency_flag_is_found(self):
        manifest = self.manifest_for(self.spec)
        for record in manifest['records']:
            record.pop('shared_voice_families', None)
        problems = bench.manifest_spec_problems(manifest, self.spec)
        self.assertTrue(any('shared_voice_families differs' in p for p in problems), problems)

    def test_changed_language_categories_speakers_voices_and_missing_records_are_found(self):
        manifest = self.manifest_for(self.spec)
        manifest['records'][0]['language'] = 'en'
        manifest['records'][1]['categories'] = ['qa']
        manifest['records'][2]['speakers'] = ['ru_cal_c']
        manifest['speakers']['ru_cal_a'] = {'family': 'Daniel'}
        del manifest['records'][3]
        text = ' | '.join(bench.manifest_spec_problems(manifest, self.spec))
        for expected in ('language', 'categories', 'speakers', 'voice families differ',
                         'not in both the spec and the manifest'):
            self.assertIn(expected, text)

    def test_manifest_template_for_spec_is_consistent(self):
        splits = {'cal': 'calibration', 'test': 'test'}
        for item in self.spec['items']:
            record = bench.build_record(item, self.spec, 'abc')
            self.assertEqual(record['split'], splits[item['split']])
            self.assertEqual(corpus.usage(record), 'synthetic')


@unittest.skipUnless(shutil.which('say'), 'macOS say is required')
class GenerationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        cls.out = pathlib.Path(cls.directory.name)
        cls.manifest = bench.generate(MINI_SPEC, cls.out)

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    def test_generated_corpus_validates(self):
        errors, warnings = corpus.validate_manifest(self.manifest, self.out)
        self.assertEqual(errors, [])
        self.assertEqual(warnings, [])

    def test_rttm_matches_reference_order_and_overlaps(self):
        turns = corpus.read_rttm(self.out / 'rttm' / 'cal-x.rttm')
        self.assertEqual([t[0] for t in turns], ['en_cal_a', 'en_cal_b'])
        self.assertLess(turns[1][1], turns[0][2])
        lines = (self.out / 'reference' / 'cal-x.txt').read_text().splitlines()
        self.assertEqual(lines, ['Hello there, how are you.', 'I am fine, thank you.'])
        sequential = corpus.read_rttm(self.out / 'rttm' / 'test-x.rttm')
        self.assertGreaterEqual(sequential[1][1] - sequential[0][2], 0.39)

    def test_speech_rttm_marks_speech_without_inner_pauses_and_validates(self):
        turns = corpus.read_rttm(self.out / 'rttm' / 'test-x.rttm')
        speech = corpus.read_rttm(self.out / 'speech' / 'test-x.rttm')
        self.assertTrue(all(label == 'speech' for label, _, _ in speech))
        turn_seconds = sum(e - s for _, s, e in turns)
        speech_seconds = sum(e - s for _, s, e in speech)
        self.assertLessEqual(speech_seconds, turn_seconds + 1e-6)
        for _, start, end in speech:
            self.assertTrue(any(s - 0.002 <= start and end <= e + 0.002 for _, s, e in turns))
        self.assertGreater(speech[0][1], 0.25)

    def test_manifest_records_spec_hash_and_voice_families_and_audio_hashes(self):
        self.assertEqual(self.manifest['speakers']['en_cal_a']['family'], 'Samantha')
        self.assertEqual(self.manifest['spec_sha256'], bench.spec_sha256(MINI_SPEC))
        self.assertIn('amplitude heuristic', self.manifest['generator']['speech_rttm_method'])
        self.assertTrue(all(len(r['audio_sha256']) == 64 for r in self.manifest['records']))


def fake_report(text, speakers):
    return {'segments': [{'start': s, 'end': e, 'speaker': p, 'text': t}
                         for (s, e, p), t in zip(speakers, text)],
            'diarizer_turns': [{'id': str(p), 'start': s, 'end': e} for s, e, p in speakers
                               if p is not None],
            'input': {'duration': 10.0}, 'timings': {'total': 1.5}}


class ScoringTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.base = pathlib.Path(self.directory.name)
        self.addCleanup(self.directory.cleanup)
        (self.base / 'r.txt').write_text('one two three four\n', encoding='utf-8')
        (self.base / 'r.rttm').write_text(
            'SPEAKER r 1 0.000 2.000 <NA> <NA> a <NA> <NA>\n'
            'SPEAKER r 1 3.000 2.000 <NA> <NA> b <NA> <NA>\n', encoding='utf-8')
        self.record = {'id': 'r', 'split': 'test', 'language': 'en', 'categories': ['qa'],
                       'reference_text': 'r.txt', 'rttm': 'r.rttm', 'audio': 'r.wav',
                       'consent': 'synthetic', 'annotation': 'synthetic_exact'}

    def test_wer_counts_substitution_and_deletion(self):
        report = fake_report(['one too', 'three'], [(0, 2, '1'), (3, 5, '2')])
        row = bench.score_record(self.record, self.base, report)
        self.assertEqual((row['sub'], row['del'], row['ins'], row['ref_words']), (1, 1, 0, 4))
        self.assertAlmostEqual(row['wer'], 0.5)
        self.assertEqual(row['usage'], 'synthetic')

    @unittest.skipUnless(HAS_DER, 'optional pyannote.metrics not installed')
    def test_der_is_zero_for_a_perfect_relabelled_hypothesis(self):
        report = fake_report(['one two', 'three four'], [(0, 2, 'x'), (3, 5, 'y')])
        row = bench.score_record(self.record, self.base, report)
        self.assertAlmostEqual(bench.aggregate([row])['der'], 0.0)

    @unittest.skipUnless(HAS_DER, 'optional pyannote.metrics not installed')
    def test_der_counts_missed_speech_and_confusion(self):
        report = fake_report(['one two', 'three four'], [(0, 1, 'x'), (3, 5, 'x')])
        row = bench.score_record(self.record, self.base, report)
        parts = row['der_parts']
        self.assertAlmostEqual(parts['total'], 4.0)
        self.assertAlmostEqual(parts['missed'], 1.0)
        self.assertAlmostEqual(parts['confusion'], 1.0)
        self.assertAlmostEqual(bench.aggregate([row])['der'], 0.5)

    @unittest.skipUnless(HAS_DER, 'optional pyannote.metrics not installed')
    def test_der_uses_diarizer_turns_and_keeps_transcript_der_separate(self):
        report = fake_report(['one two', 'three four'], [(0, 2, 'x'), (3, 5, 'y')])
        report['diarizer_turns'] = [{'id': 'p', 'start': 0, 'end': 2}, {'id': 'q', 'start': 3, 'end': 4}]
        row = bench.score_record(self.record, self.base, report)
        self.assertAlmostEqual(row['der_parts']['missed'], 1.0)
        self.assertAlmostEqual(row['der_transcript_parts']['missed'], 0.0)
        result = bench.aggregate([row])
        self.assertAlmostEqual(result['der'], 0.25)
        self.assertAlmostEqual(result['der_transcript'], 0.0)

    @unittest.skipUnless(HAS_DER, 'optional pyannote.metrics not installed')
    def test_overlap_in_diarizer_turns_is_scored_but_flat_segments_lose_it(self):
        (self.base / 'r.rttm').write_text(
            'SPEAKER r 1 0.000 3.000 <NA> <NA> a <NA> <NA>\n'
            'SPEAKER r 1 2.000 2.000 <NA> <NA> b <NA> <NA>\n', encoding='utf-8')
        report = fake_report(['one two', 'three four'], [(0, 2, 'x'), (2, 4, 'y')])
        report['diarizer_turns'] = [{'id': 'p', 'start': 0, 'end': 3}, {'id': 'q', 'start': 2, 'end': 4}]
        row = bench.score_record(self.record, self.base, report)
        self.assertAlmostEqual(row['der_parts']['confusion'] + row['der_parts']['missed']
                               + row['der_parts']['false_alarm'], 0.0)
        self.assertGreater(row['der_transcript_parts']['missed'], 0.9)

    def test_missing_diarizer_turns_make_der_unavailable_not_transcript_based(self):
        report = fake_report(['one'], [(0, 2, 'x')])
        del report['diarizer_turns']
        with mock.patch.object(bench, 'diarization_error', return_value={
                'total': 1.0, 'confusion': 0.0, 'missed': 0.0, 'false_alarm': 0.0}):
            row = bench.score_record(self.record, self.base, report)
        self.assertIsNone(row['der_parts'])
        self.assertIn('no diarizer_turns', row['der_unavailable'])
        self.assertIsNotNone(row['der_transcript_parts'])
        self.assertIsNone(bench.aggregate([row])['der'])

    @unittest.skipUnless(HAS_DER, 'optional pyannote.metrics not installed')
    def test_empty_diarizer_result_is_a_valid_hypothesis_with_full_der(self):
        report = fake_report(['one two', 'three four'], [(0, 2, 'x'), (3, 5, 'y')])
        report['diarizer_turns'] = []
        row = bench.score_record(self.record, self.base, report)
        self.assertIsNotNone(row['der_parts'])
        self.assertAlmostEqual(row['der_parts']['missed'], 4.0)
        self.assertAlmostEqual(bench.aggregate([row])['der'], 1.0)
        self.assertNotIn('der_unavailable', row)

    def test_diarizer_turns_reader_tells_absent_from_empty(self):
        self.assertIsNone(bench.diarizer_turns({'segments': []}))
        self.assertEqual(bench.diarizer_turns({'diarizer_turns': []}), [])
        self.assertEqual(bench.diarizer_turns({'diarizer_turns': [{'id': 'a', 'start': 1, 'end': 2}]}),
                         [('a', 1, 2)])

    def test_reference_without_words_is_rejected(self):
        (self.base / 'r.txt').write_text('?!\n', encoding='utf-8')
        with self.assertRaises(ValueError):
            bench.score_record(self.record, self.base, fake_report(['one'], [(0, 2, 'x')]))

    def test_composed_and_decomposed_letters_score_as_equal(self):
        (self.base / 'r.txt').write_text('отчёт готов\n', encoding='utf-8')
        report = fake_report(['отче\u0308т готов'], [(0, 2, 'x')])
        with mock.patch.object(bench, 'diarization_error', side_effect=bench.DiarizationUnavailable('x')):
            row = bench.score_record(self.record, self.base, report)
        self.assertEqual(row['wer'], 0.0)

    @unittest.skipIf(HAS_DER, 'pyannote.metrics is installed')
    def test_missing_pyannote_reports_der_as_unavailable_not_zero(self):
        report = fake_report(['one'], [(0, 2, 'x')])
        row = bench.score_record(self.record, self.base, report)
        self.assertIsNone(row['der_parts'])
        self.assertIn('pyannote', row['der_unavailable'])
        self.assertIsNone(bench.aggregate([row])['der'])

    def test_unlabelled_segments_do_not_become_hypothesis_turns(self):
        report = fake_report(['a', 'b'], [(0, 1, None), (1, 2, 'x')])
        self.assertEqual(bench.transcript_turns(report), [('x', 1, 2)])


def row(split, categories, language, wer_counts, der=None, audio=10.0, wall=5.0, shared=None, processing=2.5):
    sub, ins, dele, words = wer_counts
    return {'id': 'x', 'split': split, 'categories': categories, 'language': language,
            'ref_words': words, 'sub': sub, 'ins': ins, 'del': dele, 'audio_seconds': audio,
            'wall_seconds': wall, 'processing_seconds': processing, 'der_parts': der, 'der_transcript_parts': der,
            'shared_voice_families': shared or []}


class AggregationTests(unittest.TestCase):
    def test_aggregate_pools_edits_instead_of_averaging_rates(self):
        rows = [row('test', ['qa'], 'en', (1, 0, 0, 2)), row('test', ['qa'], 'en', (0, 0, 0, 8))]
        result = bench.aggregate(rows)
        self.assertAlmostEqual(result['wer'], 0.1)
        self.assertAlmostEqual(result['rtf'], 0.25)
        self.assertAlmostEqual(result['rtf_wall'], 0.5)

    def test_der_pools_seconds(self):
        a = {'total': 10.0, 'confusion': 1.0, 'missed': 0.0, 'false_alarm': 0.0}
        b = {'total': 30.0, 'confusion': 0.0, 'missed': 3.0, 'false_alarm': 0.0}
        result = bench.aggregate([row('test', [], 'en', (0, 0, 0, 1), a), row('test', [], 'en', (0, 0, 0, 1), b)])
        self.assertAlmostEqual(result['der'], 0.1)

    def test_one_record_without_der_makes_group_der_unavailable(self):
        a = {'total': 10.0, 'confusion': 1.0, 'missed': 0.0, 'false_alarm': 0.0}
        result = bench.aggregate([row('test', [], 'en', (0, 0, 0, 1), a), row('test', [], 'en', (0, 0, 0, 1))])
        self.assertIsNone(result['der'])

    def test_unknown_times_give_no_rtf_instead_of_zero(self):
        result = bench.aggregate([row('test', [], 'en', (0, 0, 0, 1), wall=None, processing=None)])
        self.assertIsNone(result['rtf'])
        self.assertIsNone(result['rtf_wall'])
        self.assertIsNone(result['wall_seconds'])
        only_wall = bench.aggregate([row('test', [], 'en', (0, 0, 0, 1), processing=None)])
        self.assertIsNone(only_wall['rtf'])
        self.assertAlmostEqual(only_wall['rtf_wall'], 0.5)

    def test_processing_time_comes_from_cli_timings_without_model_load(self):
        timings = {'model_load': 22.0, 'feed_and_decode': 0.5, 'finish_and_final_alignment': 0.125,
                   'total': 23.0, 'recognize_total': 3.0}
        self.assertAlmostEqual(bench.processing_seconds(timings, 'meeting'), 0.625)
        self.assertAlmostEqual(bench.processing_seconds(timings, 'file'), 3.0)
        self.assertIsNone(bench.processing_seconds({'feed_and_decode': 'not_instrumented',
                                                    'finish_and_final_alignment': 1.0}, 'meeting'))
        self.assertIsNone(bench.processing_seconds(None, 'file'))

    def test_variants_missing_records_are_incomplete_even_when_the_original_failed(self):
        def with_id(name):
            return {**row('test', ['qa'], 'en', (0, 0, 0, 4)), 'id': name}
        rows = [with_id('a')]
        variants = {'phase80ms': [with_id('a')], 'noise2': [with_id('a')]}
        result = bench.perturbation_result(rows, variants, 3, ['a', 'b'])
        self.assertEqual(result['incomplete'], ['original', 'phase80ms', 'noise2'])
        self.assertEqual(result['per_variant'], {})
        complete = bench.perturbation_result(
            [with_id('a'), with_id('b')], {'phase80ms': [with_id('b'), with_id('a')]}, 2, ['a', 'b'])
        self.assertEqual(complete['incomplete'], [])
        self.assertEqual(list(complete['per_variant']), ['original', 'phase80ms'])

    def test_overlap_has_its_own_slice_and_a_slice_without_it(self):
        rows = [row('test', ['overlap'], 'en', (4, 0, 0, 8)), row('test', ['qa'], 'en', (0, 0, 0, 8))]
        groups = bench.build_groups(rows)
        self.assertAlmostEqual(groups['test|category:overlap']['wer'], 0.5)
        self.assertEqual(groups['test|without:overlap']['records'], 1)
        self.assertAlmostEqual(groups['test|without:overlap']['wer'], 0.0)

    def test_test_records_sharing_calibration_voice_family_are_sliced_apart(self):
        rows = [row('test', ['qa'], 'ru', (2, 0, 0, 4), shared=['Milena']),
                row('test', ['qa'], 'en', (0, 0, 0, 4)),
                row('calibration', ['qa'], 'ru', (0, 0, 0, 4))]
        groups = bench.build_groups(rows)
        self.assertEqual(groups['test|voice_family:shared_with_calibration']['records'], 1)
        self.assertEqual(groups['test|voice_family:independent']['records'], 1)
        self.assertAlmostEqual(groups['test|voice_family:independent']['wer'], 0.0)
        self.assertEqual(groups['test|all']['dependent_records'], 1)
        self.assertEqual(groups['calibration|all']['dependent_records'], 0)

    def test_groups_split_by_split_category_and_language(self):
        rows = [row('calibration', ['qa'], 'ru', (0, 0, 0, 4)),
                row('test', ['qa', 'overlap'], 'en', (1, 0, 0, 4))]
        groups = bench.build_groups(rows)
        self.assertEqual(groups['all|all']['records'], 2)
        self.assertEqual(groups['calibration|category:qa']['records'], 1)
        self.assertEqual(groups['test|category:overlap']['records'], 1)
        self.assertEqual(groups['all|language:en']['records'], 1)
        self.assertNotIn('calibration|category:overlap', groups)
        self.assertAlmostEqual(groups['all|category:qa']['wer'], 1 / 8)


@unittest.skipUnless(shutil.which('say'), 'macOS say is required')
class RunTests(unittest.TestCase):
    BUILD = 'b' * 64

    def args(self, **extra):
        values = dict(out=self.out, spec=self.spec_file, mode='meeting', split=None, label='t',
                      regenerate=False, no_recognize=False, run=None, recognizer_arg=None)
        values.update(extra)
        return argparse.Namespace(**values)

    def prepare(self, spec):
        self.spec = spec
        self.spec_file.write_text(json.dumps(spec), encoding='utf-8')
        bench.generate(spec, self.out)

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.out = pathlib.Path(self.directory.name) / 'bench'
        self.out.mkdir()
        self.spec_file = pathlib.Path(self.directory.name) / 'spec.json'
        self.addCleanup(self.directory.cleanup)
        self.used_binaries = []
        self.used_extra = []
        self.prepare(MINI_SPEC)
        quiet = contextlib.redirect_stdout(io.StringIO())
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)

    def echo_recognizer(self, fail=(), wall=2.0, revision='rev1'):
        def fake(audio, mode, output, timeout=0, binary=None, extra=()):
            self.used_binaries.append(binary)
            self.used_extra.append(tuple(extra))
            name = pathlib.Path(audio).stem
            if name in fail:
                return 3, 0.1, 'boom'
            text = (self.out / 'reference' / f'{name}.txt').read_text().splitlines()
            turns = corpus.read_rttm(self.out / 'rttm' / f'{name}.rttm')
            segments = [{'start': s, 'end': e, 'speaker': p, 'text': t}
                        for (p, s, e), t in zip(turns, text)]
            report = {'segments': segments, 'input': {'duration': 12.0},
                      'timings': {'model_load': 20.0, 'feed_and_decode': 1.0,
                                  'finish_and_final_alignment': 0.5, 'total': 21.5},
                      'diarizer_turns': [{'id': p, 'start': s, 'end': e} for p, s, e in turns],
                      'models': {'asr': {'name': 'm', 'revision': revision}},
                      'code_sha': 'abc', 'code_dirty': False}
            pathlib.Path(output).write_text(json.dumps(report), encoding='utf-8')
            return 0, wall, ''
        return fake

    def run_bench(self, build=None, revision='rev1', fail=(), **extra):
        with mock.patch.object(bench, 'recognize', self.echo_recognizer(fail=fail, revision=revision)), \
                mock.patch.object(bench, 'prepare_recognizer', side_effect=lambda run_dir: (
                    pathlib.Path(run_dir) / 'recognizer' / 'DictLocalAI', build or self.BUILD)):
            status = bench.run(self.args(**extra))
        report = bench.load_json(self.out / f"report-{extra.get('label', 't')}.json")
        return status, (report or {}).get('runs', [None])[0]

    def rescore(self, runs, **extra):
        with mock.patch.object(bench, 'recognize', side_effect=AssertionError('must not recognize')):
            with contextlib.redirect_stderr(io.StringIO()) as errors:
                status = bench.run(self.args(no_recognize=True, run=runs, **extra))
        return status, errors.getvalue()

    def test_run_writes_a_report_marked_synthetic_with_provenance(self):
        status, run_id = self.run_bench()
        self.assertEqual(status, 0)
        report = json.loads((self.out / 'report-t.json').read_text())
        self.assertTrue(report['synthetic'])
        self.assertFalse(report['valid_for_quality_claims'])
        self.assertEqual(report['groups']['all|all']['wer'], 0.0)
        self.assertEqual({r['split'] for r in report['records']}, {'calibration', 'test'})
        self.assertEqual(report['models']['asr']['revision'], 'rev1')
        self.assertEqual(report['scorer']['version'], bench.SCORER_VERSION)
        self.assertEqual(report['code']['binary_sha256'], self.BUILD)
        self.assertEqual(report['spec_sha256'], bench.spec_sha256(self.spec))
        self.assertEqual(len(report['manifest_sha256']), 64)
        self.assertIn('diarizer intervals', report['metric_policy']['der'])
        self.assertIn('amplitude heuristic', report['metric_policy']['speech_rttm'])
        text = (self.out / 'report-t.txt').read_text()
        for expected in ('not evidence of quality on real speech', 'valid_for_quality_claims: false',
                         'WER (linear)', 'WERbag', 'amplitude heuristic', 'RTFw', f'build {self.BUILD[:12]}'):
            self.assertIn(expected, text)
        meta = json.loads((self.out / 'runs' / run_id / 'cal-x.meta.json').read_text())
        self.assertEqual((meta['mode'], meta['exit_code'], meta['run_id']), ('meeting', 0, run_id))
        self.assertEqual(meta['binary_sha256'], self.BUILD)
        self.assertEqual(meta['manifest_sha256'], report['manifest_sha256'])
        self.assertEqual(set(meta['hashes']), {'audio', 'reference', 'rttm', 'speech_rttm'})
        self.assertTrue((self.out / 'runs' / run_id / 'run.json').is_file())

    def test_rtf_uses_cli_processing_time_and_wall_time_is_separate(self):
        self.run_bench()
        group = json.loads((self.out / 'report-t.json').read_text())['groups']['all|all']
        self.assertAlmostEqual(group['processing_seconds'], 3.0)
        self.assertAlmostEqual(group['rtf'], 3.0 / 24.0)
        self.assertAlmostEqual(group['wall_seconds'], 4.0)
        self.assertAlmostEqual(group['rtf_wall'], 4.0 / 24.0)

    def test_same_label_never_reuses_a_run_directory(self):
        _, first = self.run_bench()
        _, second = self.run_bench()
        self.assertNotEqual(first, second)
        self.assertEqual(len(list((self.out / 'runs').iterdir())), 2)

    def test_failed_recognition_is_reported_and_fails_the_run(self):
        status, _ = self.run_bench(fail={'cal-x'})
        self.assertEqual(status, 1)
        report = json.loads((self.out / 'report-t.json').read_text())
        self.assertEqual([f['id'] for f in report['failures']], ['cal-x'])
        self.assertEqual(len(report['records']), 1)

    def test_rescoring_a_failed_run_still_reports_the_failure(self):
        _, run_id = self.run_bench(fail={'cal-x'})
        status, _ = self.rescore([run_id])
        self.assertEqual(status, 1)
        report = json.loads((self.out / 'report-t.json').read_text())
        self.assertIn('exit 3', report['failures'][0]['reason'])

    def test_rescoring_keeps_original_times(self):
        _, run_id = self.run_bench()
        status, _ = self.rescore([run_id])
        self.assertEqual(status, 0)
        group = json.loads((self.out / 'report-t.json').read_text())['groups']['all|all']
        self.assertAlmostEqual(group['rtf'], 3.0 / 24.0)
        self.assertAlmostEqual(group['wall_seconds'], 4.0)

    def test_rescoring_needs_explicit_runs(self):
        self.run_bench()
        status, errors = self.rescore(None)
        self.assertEqual(status, 2)
        self.assertIn('--run', errors)
        status, errors = self.rescore(['nosuchrun'])
        self.assertEqual((status, 'Unknown runs' in errors), (2, True))

    def test_rescoring_refuses_when_the_audio_was_regenerated(self):
        _, run_id = self.run_bench()
        audio = self.out / 'audio' / 'cal-x.wav'
        audio.write_bytes(audio.read_bytes() + bytes(2))
        manifest = json.loads((self.out / 'corpus.json').read_text())
        for item in manifest['records']:
            if item['id'] == 'cal-x':
                item['audio_sha256'] = corpus.sha256_file(audio)
        (self.out / 'corpus.json').write_text(json.dumps(manifest))
        status, errors = self.rescore([run_id])
        self.assertEqual(status, 2)
        self.assertIn('audio differs', errors)

    def test_rescoring_refuses_changed_reference_or_labels(self):
        _, run_id = self.run_bench()
        (self.out / 'rttm' / 'test-x.rttm').write_text(
            'SPEAKER test-x 1 0.500 1.000 <NA> <NA> en_test_a <NA> <NA>\n', encoding='utf-8')
        status, errors = self.rescore([run_id])
        self.assertEqual(status, 2)
        self.assertIn('rttm differs', errors)

    def test_rescoring_refuses_a_different_mode(self):
        _, run_id = self.run_bench(mode='meeting')
        status, errors = self.rescore([run_id], mode='file')
        self.assertEqual(status, 2)
        self.assertIn('saved output is mode meeting, not file', errors)

    def test_rescoring_refuses_without_provenance_or_with_edited_output(self):
        _, run_id = self.run_bench()
        (self.out / 'runs' / run_id / 'cal-x.meta.json').unlink()
        status, errors = self.rescore([run_id])
        self.assertEqual((status, 'saved in 0 of the given runs' in errors), (2, True))
        _, run_id = self.run_bench()
        output = self.out / 'runs' / run_id / 'test-x.json'
        output.write_text(output.read_text() + ' ', encoding='utf-8')
        status, errors = self.rescore([run_id])
        self.assertEqual((status, 'output changed after the run' in errors), (2, True))

    def test_swapped_splits_in_the_manifest_are_refused_before_scoring(self):
        _, run_id = self.run_bench()
        manifest = json.loads((self.out / 'corpus.json').read_text())
        for record in manifest['records']:
            record['split'] = 'test' if record['split'] == 'calibration' else 'calibration'
        (self.out / 'corpus.json').write_text(json.dumps(manifest))
        status, errors = self.rescore([run_id])
        self.assertEqual(status, 2)
        self.assertIn('manifest does not match the spec', errors)

    def test_removed_dependency_flag_is_refused(self):
        shared = json.loads(json.dumps(MINI_SPEC))
        shared['profiles']['en_test_b'] = {'voice': 'Samantha', 'rate': 175}
        self.prepare(shared)
        _, run_id = self.run_bench()
        manifest = json.loads((self.out / 'corpus.json').read_text())
        for record in manifest['records']:
            record.pop('shared_voice_families', None)
        (self.out / 'corpus.json').write_text(json.dumps(manifest))
        status, errors = self.rescore([run_id])
        self.assertEqual(status, 2)
        self.assertIn('shared_voice_families differs', errors)

    def test_manifest_edit_after_the_run_is_refused_by_the_saved_manifest_hash(self):
        _, run_id = self.run_bench()
        manifest = json.loads((self.out / 'corpus.json').read_text())
        manifest['provenance_notes'] = ['edited later']
        (self.out / 'corpus.json').write_text(json.dumps(manifest))
        status, errors = self.rescore([run_id])
        self.assertEqual(status, 2)
        self.assertIn('manifest (split, language', errors)

    def test_a_corpus_from_another_spec_is_refused(self):
        changed = json.loads(json.dumps(MINI_SPEC))
        changed['items'][0]['turns'][0]['text'] = 'A different sentence.'
        self.spec_file.write_text(json.dumps(changed), encoding='utf-8')
        with contextlib.redirect_stderr(io.StringIO()) as errors:
            status, _ = self.run_bench()
        self.assertEqual(status, 2)
        self.assertIn('different spec', errors.getvalue())

    def test_two_runs_of_different_splits_on_one_build_can_be_scored_together(self):
        _, first = self.run_bench(split='calibration', label='a')
        _, second = self.run_bench(split='test', label='b')
        status, errors = self.rescore([first, second], label='both')
        self.assertEqual((status, errors), (0, ''))
        report = json.loads((self.out / 'report-both.json').read_text())
        self.assertEqual(report['runs'], [first, second])
        self.assertEqual(len(report['records']), 2)

    def test_runs_from_different_builds_are_not_mixed(self):
        _, first = self.run_bench(split='calibration', label='a', build='1' * 64)
        _, second = self.run_bench(split='test', label='b', build='2' * 64)
        status, errors = self.rescore([first, second], label='both')
        self.assertEqual(status, 2)
        self.assertIn('different recognizer builds', errors)

    def test_runs_with_different_model_revisions_are_not_mixed(self):
        _, first = self.run_bench(split='calibration', label='a', revision='old')
        _, second = self.run_bench(split='test', label='b', revision='new')
        status, errors = self.rescore([first, second], label='both')
        self.assertEqual(status, 2)
        self.assertIn('different models', errors)

    def test_recognizer_options_reach_the_command_and_the_provenance_file(self):
        status, run_id = self.run_bench(label='opt', recognizer_arg=['--match-profiles', '/models'])
        self.assertEqual(status, 0)
        self.assertTrue(self.used_extra and all(e == ('--match-profiles', '/models') for e in self.used_extra))
        meta = json.loads((self.out / 'runs' / run_id / 'cal-x.meta.json').read_text())
        self.assertEqual(meta['recognizer_args'], ['--match-profiles', '/models'])

    def test_no_recognizer_options_by_default(self):
        _, run_id = self.run_bench(label='plain')
        self.assertTrue(all(e == () for e in self.used_extra))
        meta = json.loads((self.out / 'runs' / run_id / 'cal-x.meta.json').read_text())
        self.assertEqual(meta['recognizer_args'], [])

    def test_a_record_saved_in_two_runs_is_refused(self):
        _, first = self.run_bench(label='a')
        _, second = self.run_bench(label='b')
        status, errors = self.rescore([first, second], label='both')
        self.assertEqual(status, 2)
        self.assertIn('saved in 2 of the given runs', errors)

    def test_failed_recognizer_build_refuses_the_run(self):
        with mock.patch.object(bench, 'recognize', side_effect=AssertionError('must not recognize')), \
                mock.patch.object(bench, 'build_recognizer', return_value=None), \
                contextlib.redirect_stderr(io.StringIO()) as errors:
            status = bench.run(self.args())
        self.assertEqual(status, 2)
        self.assertIn('Cannot build the recognizer', errors.getvalue())

    def fake_build_dir(self, content=b'A'):
        folder = pathlib.Path(self.directory.name) / 'shared-build'
        (folder / 'Res.bundle').mkdir(parents=True, exist_ok=True)
        (folder / 'Res.bundle' / 'data').write_text('resource')
        binary = folder / 'DictLocalAI'
        binary.write_bytes(content)
        return folder, binary

    def test_prepared_recognizer_is_a_hashed_copy_that_a_rebuild_cannot_change(self):
        folder, original = self.fake_build_dir(b'A')
        run_dir = pathlib.Path(self.directory.name) / 'run'
        run_dir.mkdir()
        with mock.patch.object(bench, 'build_recognizer', return_value=folder):
            copy, digest = bench.prepare_recognizer(run_dir)
        original.write_bytes(b'B')
        self.assertEqual(copy, run_dir / 'recognizer' / 'DictLocalAI')
        self.assertEqual(copy.read_bytes(), b'A')
        self.assertEqual(digest, hashlib.sha256(b'A').hexdigest())
        self.assertEqual(corpus.sha256_file(copy), digest)
        self.assertFalse(os.access(copy, os.W_OK))
        self.assertEqual((run_dir / 'recognizer' / 'Res.bundle' / 'data').read_text(), 'resource')

    def test_replacing_the_shared_binary_during_a_run_changes_neither_copy_nor_fingerprint(self):
        folder, original = self.fake_build_dir(b'A')
        echo = self.echo_recognizer()

        def swap_after_first_record(audio, mode, output, timeout=0, binary=None, extra=()):
            result = echo(audio, mode, output, binary=binary, extra=extra)
            original.write_bytes(b'B')
            return result
        with mock.patch.object(bench, 'build_recognizer', return_value=folder), \
                mock.patch.object(bench, 'recognize', side_effect=swap_after_first_record):
            status = bench.run(self.args())
        self.assertEqual(status, 0)
        report = json.loads((self.out / 'report-t.json').read_text())
        run_id = report['runs'][0]
        wanted = self.out / 'runs' / run_id / 'recognizer' / 'DictLocalAI'
        self.assertEqual(set(self.used_binaries), {wanted})
        self.assertEqual(wanted.read_bytes(), b'A')
        fingerprint = hashlib.sha256(b'A').hexdigest()
        self.assertEqual(report['code']['binary_sha256'], fingerprint)
        for meta in (self.out / 'runs' / run_id).glob('*.meta.json'):
            self.assertEqual(json.loads(meta.read_text())['binary_sha256'], fingerprint)
        self.assertEqual(json.loads((self.out / 'runs' / run_id / 'run.json').read_text())['binary_sha256'],
                         fingerprint)

    def test_rescoring_with_regenerate_is_refused_before_anything_is_written(self):
        _, run_id = self.run_bench()
        before = (self.out / 'corpus.json').read_bytes()
        audio_before = (self.out / 'audio' / 'cal-x.wav').read_bytes()
        status, errors = self.rescore([run_id], regenerate=True)
        self.assertEqual(status, 2)
        self.assertIn('cannot be combined with --regenerate', errors)
        self.assertEqual((self.out / 'corpus.json').read_bytes(), before)
        self.assertEqual((self.out / 'audio' / 'cal-x.wav').read_bytes(), audio_before)

    def test_rescoring_needs_a_ready_corpus_and_does_not_create_one(self):
        empty = pathlib.Path(self.directory.name) / 'empty'
        empty.mkdir()
        with mock.patch.object(bench, 'generate', side_effect=AssertionError('must not generate')), \
                contextlib.redirect_stderr(io.StringIO()) as errors:
            status = bench.run(self.args(out=empty, no_recognize=True, run=['x']))
        self.assertEqual(status, 2)
        self.assertIn('needs a ready corpus', errors.getvalue())
        self.assertEqual(list(empty.iterdir()), [])

    def test_split_filter_scores_only_that_split(self):
        self.run_bench(split='test')
        report = json.loads((self.out / 'report-t.json').read_text())
        self.assertEqual({r['split'] for r in report['records']}, {'test'})

    def test_invalid_corpus_stops_before_recognition(self):
        manifest = json.loads((self.out / 'corpus.json').read_text())
        manifest['records'][1]['source'] = manifest['records'][0]['source']
        (self.out / 'corpus.json').write_text(json.dumps(manifest))
        with mock.patch.object(bench, 'recognize', side_effect=AssertionError('must not recognize')):
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(bench.run(self.args()), 2)

    def test_shared_voice_family_is_marked_in_json_and_text_report(self):
        shared = json.loads(json.dumps(MINI_SPEC))
        shared['profiles']['en_test_b'] = {'voice': 'Samantha', 'rate': 175}
        self.prepare(shared)
        manifest = json.loads((self.out / 'corpus.json').read_text())
        marked = {r['id']: r.get('shared_voice_families') for r in manifest['records']}
        self.assertEqual(marked, {'cal-x': None, 'test-x': ['Samantha']})
        self.assertEqual(self.run_bench()[0], 0)
        report = json.loads((self.out / 'report-t.json').read_text())
        self.assertTrue(any('voice family shared' in w for w in report['warnings']))
        self.assertEqual(report['groups']['test|all']['dependent_records'], 1)
        text = (self.out / 'report-t.txt').read_text()
        self.assertIn('WARNING: speaker voice family shared by calibration and test', text)
        self.assertIn('not independent of calibration', text)
        self.assertIn('test|voice_family:shared_with_calibration', text)

    def test_provenance_notes_of_the_manifest_reach_the_report(self):
        manifest = json.loads((self.out / 'corpus.json').read_text())
        manifest['provenance_notes'] = ['migrated by hand']
        (self.out / 'corpus.json').write_text(json.dumps(manifest))
        self.run_bench()
        self.assertIn('NOTE: migrated by hand', (self.out / 'report-t.txt').read_text())


if __name__ == '__main__':
    unittest.main()
