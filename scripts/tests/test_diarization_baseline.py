import array
import copy
import importlib.util
import json
import pathlib
import re
import shutil
import sys
import tempfile
import unittest
from unittest import mock

EVAL = pathlib.Path(__file__).resolve().parents[1] / 'evaluation'
sys.path.insert(0, str(EVAL))
spec = importlib.util.spec_from_file_location('diarization_baseline_under_test', EVAL / 'diarization_baseline.py')
baseline = importlib.util.module_from_spec(spec)
spec.loader.exec_module(baseline)
sb, corpus, dm = baseline.sb, baseline.corpus, baseline.dm
try:
    import pyannote.metrics  # noqa: F401
    HAS_DER = True
except ImportError:
    HAS_DER = False

SPEC = json.loads((EVAL / 'corpus' / 'diarization-baseline-spec.json').read_text(encoding='utf-8'))

MINI = {
    'schema_version': 1, 'seed': 3, 'sample_rate': 16000, 'lead_seconds': 0.3, 'tail_seconds': 0.3,
    'gap_seconds': [0.4, 0.8], 'overlap_seconds': [0.3, 0.5],
    'profiles': {'a': {'voice': 'Samantha', 'rate': 175}, 'b': {'voice': 'Daniel', 'rate': 175},
                 'c': {'voice': 'Fred', 'rate': 175}, 'd': {'voice': 'Moira', 'rate': 175}},
    'items': [
        {'id': 'cal-x', 'split': 'cal', 'language': 'en', 'categories': ['qa', 'short_reply'], 'layout': 'sequential',
         'source': 's-cal', 'gap_seconds': [0.1, 0.1],
         'turns': [{'speaker': 'a', 'text': 'one two three four'}, {'speaker': 'b', 'text': 'yes'},
                   {'speaker': 'a', 'text': 'five six seven eight'}, {'speaker': 'b', 'text': 'sure'}]},
        {'id': 'test-x', 'split': 'test', 'language': 'en', 'categories': ['qa', 'short_reply'], 'layout': 'sequential',
         'source': 's-test', 'turns': [{'speaker': 'c', 'text': 'nine ten eleven twelve'},
                                       {'speaker': 'd', 'text': 'indeed'}, {'speaker': 'c', 'text': 'thirteen fourteen'},
                                       {'speaker': 'd', 'text': 'right'}]},
    ],
}


def fake_render(profile, text, rate, workdir):
    return array.array('h', [2000, -2000] * (8000 * len(text.split())))


class SpecTests(unittest.TestCase):
    def test_every_speaker_has_a_profile_and_the_splits_share_no_speaker_source_or_english_voice(self):
        groups, sources, voices = {'cal': set(), 'test': set()}, {'cal': set(), 'test': set()}, {'cal': set(), 'test': set()}
        for item in SPEC['items']:
            sources[item['split']].add(item['source'])
            for turn in item['turns']:
                self.assertIn(turn['speaker'], SPEC['profiles'])
                groups[item['split']].add(turn['speaker'])
                if item['language'] == 'en':
                    voices[item['split']].add(SPEC['profiles'][turn['speaker']]['voice'])
        self.assertFalse(groups['cal'] & groups['test'])
        self.assertFalse(sources['cal'] & sources['test'])
        self.assertFalse(voices['cal'] & voices['test'])

    def test_categories_are_known_and_each_split_covers_the_diarization_classes(self):
        for split in ('cal', 'test'):
            found = {c for i in SPEC['items'] if i['split'] == split for c in i['categories']}
            self.assertTrue(found <= corpus.CATEGORIES, found - corpus.CATEGORIES)
            self.assertTrue({'short_reply', 'multi_speaker', 'single_speaker', 'rapid_exchange', 'return', 'overlap',
                             'similar_voices'} <= found, split)

    def test_item_overrides_are_pairs_of_increasing_numbers(self):
        for item in SPEC['items']:
            for key in ('gap_seconds', 'overlap_seconds'):
                if key in item:
                    low, high = item[key]
                    self.assertLessEqual(low, high)
                    self.assertGreaterEqual(low, 0)

    def test_texts_avoid_digits(self):
        for item in SPEC['items']:
            for turn in item['turns']:
                self.assertIsNone(re.search(r'\d', turn['text']), turn['text'])

    def test_the_corpus_is_valid_without_files(self):
        manifest = {'schema_version': 1, 'records': [sb.build_record(i, SPEC, None) for i in SPEC['items']],
                    'speakers': {n: {'family': p['voice']} for n, p in SPEC['profiles'].items()}}
        errors, _ = corpus.validate_manifest(manifest, '.', check_files=False)
        self.assertEqual(errors, [])


class OverrideTests(unittest.TestCase):
    def test_an_item_can_change_the_gap_between_turns(self):
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        for name in ('audio', 'reference', 'rttm', 'speech'):
            (folder / name).mkdir()
        with mock.patch.object(sb, 'render_utterance', fake_render):
            sb.generate_item(MINI['items'][0], MINI, folder)
            sb.generate_item({**MINI['items'][0], 'gap_seconds': [0.9, 0.9]}, MINI, folder)
        turns = corpus.read_rttm(folder / 'rttm' / 'cal-x.rttm')
        gaps = [b[1] - a[2] for a, b in zip(turns, turns[1:])]
        self.assertTrue(all(abs(g - 0.9) < 0.01 for g in gaps), gaps)


def perfect_report(base, record):
    turns = corpus.read_rttm(base / record['rttm'])
    ids = {s: str(i + 1) for i, s in enumerate(dict.fromkeys(t[0] for t in turns))}
    words = [{'text': f' w{i}', 'start': start + 0.05, 'end': start + 0.3, 'speaker': ids[s]}
             for i, (s, start, end) in enumerate(turns)]
    return {'input': {'duration': corpus.wav_duration(base / record['audio'])}, 'models': {},
            'segments': [{'start': w['start'], 'end': w['end'], 'speaker': w['speaker'], 'text': 'w'} for w in words],
            'words': words, 'timings': {}, 'diarizer_turns': [{'id': ids[s], 'start': a, 'end': b} for s, a, b in turns]}


@unittest.skipUnless(HAS_DER, 'needs pyannote.metrics')
class AnalysisTests(unittest.TestCase):
    def setUp(self):
        self.folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.folder)
        with mock.patch.object(sb, 'render_utterance', fake_render):
            self.manifest = sb.generate(MINI, self.folder)
        self.record = self.manifest['records'][0]

    def test_a_perfect_diarizer_has_no_error_and_no_merge(self):
        row = baseline.analyze_record(self.record, self.folder, perfect_report(self.folder, self.record))
        self.assertAlmostEqual(row['confusion_seconds'], 0.0, places=2)
        self.assertAlmostEqual(row['missed_seconds'], 0.0, places=2)
        self.assertEqual(row['merged_slots'], {})
        self.assertEqual(row['reference_speakers'], row['slots_used'])
        self.assertEqual(row['words_attribution']['wrong'], 0)

    def test_one_slot_for_two_speakers_is_a_merge_and_costs_confusion(self):
        report = perfect_report(self.folder, self.record)
        for turn in report['diarizer_turns']:
            turn['id'] = '1'
        for word in report['words']:
            word['speaker'] = '1'
        row = baseline.analyze_record(self.record, self.folder, report)
        self.assertEqual(sorted(row['merged_slots']), ['1'])
        self.assertGreater(row['confusion_seconds'], 0.5)
        self.assertGreater(row['words_attribution']['wrong'], 0)
        self.assertGreater(row['classes']['merged_speakers'] + row['classes']['short_turn'], 0.4)

    def test_classes_add_up_to_the_error_seconds(self):
        report = perfect_report(self.folder, self.record)
        report['diarizer_turns'] = report['diarizer_turns'][:2]
        row = baseline.analyze_record(self.record, self.folder, report)
        errors = row['missed_seconds'] + row['false_alarm_seconds'] + row['confusion_seconds']
        self.assertAlmostEqual(sum(row['classes'].values()), errors, places=2)

    def test_frame_der_agrees_with_pyannote_within_a_hundredth(self):
        report = perfect_report(self.folder, self.record)
        report['diarizer_turns'][1]['end'] -= 0.2
        row = baseline.analyze_record(self.record, self.folder, report)
        mine = row['missed_seconds'] + row['false_alarm_seconds'] + row['confusion_seconds']
        self.assertAlmostEqual(mine, row['der_collar0']['errors'], delta=0.05)

    def test_unnamed_segments_and_their_share_are_counted(self):
        report = perfect_report(self.folder, self.record)
        report['segments'][0]['speaker'] = None
        report['words'][0]['speaker'] = None
        row = baseline.analyze_record(self.record, self.folder, report)
        self.assertEqual(row['segments_unnamed'], 1)
        self.assertEqual(row['words_attribution']['unknown'], 1)

    def test_aligned_attribution_ignores_timing_and_judges_the_matched_word(self):
        turns = [('A', 0.0, 2.0), ('B', 2.0, 4.0)]
        lines = ['one two', 'three four']
        words = [{'text': 'one', 'speaker': '1'}, {'text': 'Two.', 'speaker': '1'},
                 {'text': 'three', 'speaker': '1'}, {'text': 'four', 'speaker': '2'}]
        got = baseline.aligned_word_attribution(words, lines, turns, {'1': 'A', '2': 'B'})
        self.assertEqual((got['correct'], got['wrong'], got['unknown']), (3, 1, 0))

    def test_aligned_attribution_counts_missing_extra_and_wrong_words_apart(self):
        turns, names = [('A', 0.0, 2.0)], {'1': 'A'}

        def run(line, texts, speaker='1'):
            return baseline.aligned_word_attribution([{'text': t, 'speaker': speaker} for t in texts], [line], turns, names)
        self.assertEqual(run('one two three', ['one', 'three'])['missing'], 1)
        self.assertEqual(run('one', ['one', 'extra'])['extra'], 1)
        self.assertEqual(run('one two', ['one', 'twice'])['word_error'], 1)
        self.assertEqual(run('one two', ['one', 'two'], speaker=None)['unknown'], 2)

    def test_the_same_word_by_two_speakers_is_ambiguous_not_a_speaker_error(self):
        turns = [('A', 0.0, 1.0), ('B', 1.0, 2.0)]
        words = [{'text': 'yes', 'speaker': '1', 'start': 0.1}]
        got = baseline.aligned_word_attribution(words, ['yes', 'yes'], turns, {'1': 'A'})
        self.assertEqual((got['wrong'], got['correct'], got['ambiguous']), (0, 0, 1))
        self.assertEqual(got['missing'], 1)

    def test_a_word_that_only_one_speaker_says_is_judged(self):
        turns = [('A', 0.0, 1.0), ('B', 1.0, 2.0)]
        words = [{'text': 'yes', 'speaker': '2', 'start': 0.1}]
        got = baseline.aligned_word_attribution(words, ['yes', 'no'], turns, {'1': 'A', '2': 'B'})
        self.assertEqual((got['wrong'], got['ambiguous']), (1, 0))

    def test_a_word_starting_inside_an_overlap_is_set_apart(self):
        turns = [('A', 0.0, 1.0), ('B', 0.0, 1.0)]
        frames = dm.to_frames(turns, 120)
        words = [{'text': 'hello', 'speaker': None, 'start': 0.5}]
        got = baseline.aligned_word_attribution(words, ['hello', 'other'], turns, {}, frames, 120)
        self.assertEqual((got['in_overlap'], got['in_overlap_unknown'], got['unknown']), (1, 1, 0))

    def test_aligned_attribution_is_none_when_lines_and_turns_differ(self):
        self.assertIsNone(baseline.aligned_word_attribution([], ['a', 'b'], [('A', 0, 1)], {}))

    def test_a_perfect_run_matches_every_word_and_the_bag_wer_is_zero(self):
        report = perfect_report(self.folder, self.record)
        turns = corpus.read_rttm(self.folder / self.record['rttm'])
        lines = (self.folder / self.record['reference_text']).read_text(encoding='utf-8').splitlines()
        ids = {s: str(i + 1) for i, s in enumerate(dict.fromkeys(t[0] for t in turns))}
        report['words'] = [{'text': token, 'start': start, 'end': start + 0.2, 'speaker': ids[speaker]}
                           for (speaker, start, _), line in zip(turns, lines) for token in line.split()]
        report['segments'] = [{'start': 0.0, 'end': 1.0, 'speaker': '1', 'text': ' '.join(lines)}]
        row = baseline.analyze_record(self.record, self.folder, report)
        aligned = row['words_aligned']
        self.assertEqual((aligned['wrong'], aligned['unknown'], aligned['missing'], aligned['extra']), (0, 0, 0, 0))
        self.assertEqual(aligned['correct'], sum(len(line.split()) for line in lines))
        self.assertEqual(row['wer_bag_errors'], 0)

    def test_aggregate_sums_seconds_and_counts_merges(self):
        report = perfect_report(self.folder, self.record)
        good = baseline.analyze_record(self.record, self.folder, report)
        for turn in report['diarizer_turns']:
            turn['id'] = '1'
        bad = baseline.analyze_record(self.record, self.folder, report)
        total = baseline.aggregate([good, bad])
        self.assertEqual(total['records'], 2)
        self.assertEqual(total['merged_records'], 1)
        self.assertEqual(total['records_without_merge'], 1)
        self.assertAlmostEqual(total['confusion_seconds'], good['confusion_seconds'] + bad['confusion_seconds'])
        self.assertIn('merged_speakers', total['classes'])


@unittest.skipUnless(HAS_DER, 'needs pyannote.metrics')
class SourceTests(unittest.TestCase):
    def setUp(self):
        self.folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.folder)
        self.spec_path = self.folder / 'spec.json'
        self.spec_path.write_text(json.dumps(MINI), encoding='utf-8')
        self.base = self.folder / 'corpus'
        with mock.patch.object(sb, 'render_utterance', fake_render):
            self.manifest = sb.generate(MINI, self.base)
        self.run_dir = self.base / 'runs' / 'r1'
        self.run_dir.mkdir(parents=True)
        self.save()

    def save(self, drop_turns=False, binary='aa'):
        spec_hash = sb.spec_sha256(MINI)
        manifest_hash = sb.manifest_sha256(corpus.load_manifest(self.base / 'corpus.json'))
        for record in self.manifest['records']:
            report = perfect_report(self.base, record)
            if drop_turns:
                del report['diarizer_turns']
            output = self.run_dir / f"{record['id']}.json"
            output.write_text(json.dumps(report), encoding='utf-8')
            meta = {'record': record['id'], 'mode': 'meeting', 'spec_sha256': spec_hash,
                    'manifest_sha256': manifest_hash, 'hashes': sb.record_hashes(record, self.base),
                    'exit_code': 0, 'binary_sha256': binary, 'report_sha256': sb.file_sha(output)}
            (self.run_dir / f"{record['id']}.meta.json").write_text(json.dumps(meta), encoding='utf-8')

    def test_a_clean_run_is_analyzed(self):
        rows, problems = baseline.load_source('x', self.base, 'r1', self.spec_path, 'meeting')
        self.assertEqual(problems, [])
        self.assertEqual(len(rows), 2)

    def test_a_report_without_diarizer_turns_is_refused(self):
        self.save(drop_turns=True)
        rows, problems = baseline.load_source('x', self.base, 'r1', self.spec_path, 'meeting')
        self.assertEqual(rows, [])
        self.assertTrue(any('diarizer_turns' in p for p in problems))

    def test_changed_audio_is_refused(self):
        audio = self.base / self.manifest['records'][0]['audio']
        audio.write_bytes(audio.read_bytes()[:-2] + b'\x01\x01')
        _, problems = baseline.load_source('x', self.base, 'r1', self.spec_path, 'meeting')
        self.assertTrue(problems)

    def test_a_changed_saved_output_is_refused(self):
        path = self.run_dir / f"{self.manifest['records'][0]['id']}.json"
        data = json.loads(path.read_text(encoding='utf-8'))
        data['segments'] = []
        path.write_text(json.dumps(data), encoding='utf-8')
        _, problems = baseline.load_source('x', self.base, 'r1', self.spec_path, 'meeting')
        self.assertTrue(any('changed after the run' in p for p in problems))

    def test_a_spec_that_differs_from_the_corpus_is_refused(self):
        other = copy.deepcopy(MINI)
        other['seed'] = 99
        path = self.folder / 'other.json'
        path.write_text(json.dumps(other), encoding='utf-8')
        _, problems = baseline.load_source('x', self.base, 'r1', path, 'meeting')
        self.assertTrue(any('different spec' in p for p in problems))

    def test_the_wrong_mode_is_refused(self):
        _, problems = baseline.load_source('x', self.base, 'r1', self.spec_path, 'file')
        self.assertTrue(any('mode' in p for p in problems))


if __name__ == '__main__':
    unittest.main()
