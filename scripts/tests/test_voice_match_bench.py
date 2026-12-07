import contextlib
import importlib.util
import io
import json
import math
import pathlib
import tempfile
import types
import unittest

EVAL = pathlib.Path(__file__).resolve().parents[1] / 'evaluation'


def load(name):
    spec = importlib.util.spec_from_file_location(f'{name}_under_test', EVAL / f'{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


vm = load('voice_match_bench')


def at(degrees):
    r = math.radians(degrees)
    return [math.cos(r), math.sin(r), 0.0, 0.0]


PROFILES = {'A': [at(0)], 'B': [at(90)]}


def turn(i, speaker, seconds, vector):
    return {'id': i, 'speaker': speaker, 'seconds': seconds, 'vector': vector}


class DecideTest(unittest.TestCase):
    def test_threshold_and_margin(self):
        people = vm.units_of(PROFILES)
        strict = {**vm.SETTINGS, 'threshold': 0.8, 'margin': 0.3}
        self.assertEqual(vm.decide(people, at(10), strict)['verdict'], 'match')
        self.assertEqual(vm.decide(people, at(45), strict)['verdict'], 'unknown')
        close = vm.decide(people, at(40), {**vm.SETTINGS, 'threshold': 0.5, 'margin': 0.3})
        self.assertEqual((close['candidate'], close['verdict']), ('A', 'unknown'))

    def test_one_profile_has_no_margin_and_bad_vectors_are_unknown(self):
        people = vm.units_of({'A': [at(0)]})
        self.assertIsNone(vm.decide(people, at(20))['margin'])
        for bad in (None, [0, 0, 0, 0], [1, 2], [float('nan'), 0, 0, 0]):
            decision = vm.decide(people, bad)
            self.assertEqual((decision['candidate'], decision['verdict']), (None, 'unknown'))


class Float32Test(unittest.TestCase):
    def test_a_score_on_the_threshold_rounds_like_swift(self):
        people = vm.units_of({'A': [[1.0, 0.0]]})
        self.assertEqual(vm.decide(people, [0.9, 1.2])['verdict'], 'unknown')
        self.assertEqual(vm.decide(people, [0.6, 0.8])['verdict'], 'match')


class MatchTest(unittest.TestCase):
    def test_leader_with_sixty_percent_names_the_speaker(self):
        outcome = vm.match(PROFILES, [turn(0, 's', 6, at(5)), turn(1, 's', 2, at(85)), turn(2, 's', 2, at(10))])
        self.assertEqual(outcome['speakers'][0]['candidate'], 'A')
        self.assertEqual(outcome['speakers'][0]['verdict'], 'match')

    def test_a_split_speaker_is_unknown_and_replies_still_match(self):
        outcome = vm.match(PROFILES, [turn(0, 's', 4, at(5)), turn(1, 's', 3.9, at(85))])
        self.assertEqual(outcome['speakers'][0]['verdict'], 'unknown')
        self.assertEqual([r['candidate'] for r in outcome['replies']], ['A', 'B'])

    def test_confident_reply_overrides_and_short_reply_stays_unknown(self):
        outcome = vm.match(PROFILES, [turn(0, 's', 9, at(5)), turn(1, 's', 2, at(85)), turn(2, 's', 0.9, at(5)),
                                      turn(3, 's', 0.4, None)])
        self.assertEqual([r['candidate'] for r in outcome['replies']], ['A', 'B', None, None])
        self.assertEqual([r['overridesSpeaker'] for r in outcome['replies']], [False, True, True, True])


    def test_merged_slot_does_not_give_the_leader_name_to_another_voice(self):
        outcome = vm.match({'A': [at(0)]}, [turn(0, 's', 8, at(5)), turn(1, 's', 3, at(78)), turn(2, 's', 3, at(84))])
        self.assertEqual(outcome['speakers'][0]['candidate'], 'A')
        self.assertEqual([r['candidate'] for r in outcome['replies']], ['A', None, None])

    def test_leader_takes_a_reply_just_below_the_threshold_but_not_far_below(self):
        two = {'A': [at(0)], 'B': [at(180)]}
        outcome = vm.match(two, [turn(0, 's', 8, at(5)), turn(1, 's', 3, at(55)), turn(2, 's', 3, at(65))])
        self.assertEqual([r['candidate'] for r in outcome['replies']], ['A', 'A', None])

    def test_one_profile_uses_the_threshold_without_tolerance(self):
        outcome = vm.match({'A': [at(0)]}, [turn(0, 's', 8, at(5)), turn(1, 's', 3, at(55))])
        self.assertEqual([r['candidate'] for r in outcome['replies']], ['A', None])


class MeasureTest(unittest.TestCase):
    def folds(self):
        return [{'who': 'A', 'vector': at(5), 'profiles': {k: v[0] for k, v in PROFILES.items()}},
                {'who': 'A', 'vector': at(40), 'profiles': {k: v[0] for k, v in PROFILES.items()}},
                {'who': 'B', 'vector': at(80), 'profiles': {k: v[0] for k, v in PROFILES.items()}},
                {'who': 'C', 'vector': at(5), 'profiles': {k: v[0] for k, v in PROFILES.items()}}]

    def test_cross_validation_counts_correct_false_and_unknown(self):
        got = vm.cross_validate(self.folds(), {**vm.SETTINGS, 'threshold': 0.6, 'margin': 0.2})
        self.assertEqual((got['correct'], got['false'], got['unknown'], got['n']), (0.5, 0.25, 0.25, 4))

    def test_choose_takes_the_most_correct_names_within_the_false_limit(self):
        table = {(0.05, 0.5): {'correct': 0.9, 'false': 0.10}, (0.05, 0.6): {'correct': 0.7, 'false': 0.03},
                 (0.05, 0.7): {'correct': 0.7, 'false': 0.0}}
        self.assertEqual(vm.choose(table), (0.05, 0.7))

    def test_choose_without_an_allowed_row_takes_the_fewest_false_names(self):
        table = {(0.05, 0.5): {'correct': 0.9, 'false': 0.20}, (0.05, 0.6): {'correct': 0.4, 'false': 0.10}}
        self.assertEqual(vm.choose(table), (0.05, 0.6))

    def test_truth_needs_half_of_the_reply_inside_one_piece(self):
        pieces = [{'who': 'A', 'start': 110.0, 'end': 114.0}, {'who': 'B', 'start': 114.0, 'end': 118.0}]
        self.assertEqual(vm.truth_of({'start': 4.0, 'end': 10.0}, pieces, 110.0), 'B')
        self.assertIsNone(vm.truth_of({'start': 3.0, 'end': 13.0}, pieces, 110.0))


class HeldOutAndCliTest(unittest.TestCase):
    PIECES = [{'who': 'A', 'start': 110.0, 'end': 130.0}, {'who': 'B', 'start': 130.0, 'end': 140.0}]
    SECRET = 'SECRETNAME'

    def replies(self):
        return [{'index': 0, 'speaker': 's', 'start': -50.0, 'end': -40.0, 'vector': at(2)},
                {'index': 1, 'speaker': 's', 'start': -40.0, 'end': -30.0, 'vector': at(3)},
                {'index': 2, 'speaker': 's', 'start': 1.0, 'end': 5.0, 'vector': at(55)},
                {'index': 3, 'speaker': 's', 'start': 21.0, 'end': 24.0, 'vector': at(55)}]

    def test_the_vote_reads_only_the_held_out_replies(self):
        profiles = {'A': [at(0)], 'B': [at(180)]}
        settings = {**vm.SETTINGS, 'threshold': 0.6}
        replies = self.replies()
        with_calibration = vm.match(profiles, vm.turns_of(replies), settings)
        self.assertEqual(with_calibration['replies'][3]['candidate'], 'A')
        final, own, outcome = vm.held_out(profiles, replies, self.PIECES, 110.0, settings)
        self.assertEqual([r['id'] for r in outcome['replies']], [2, 3])
        self.assertEqual(final['n'], 2)
        self.assertEqual((final['correct'], final['false'], final['unknown']), (0.0, 0.0, 1.0))

    def test_a_reply_without_a_vector_runs_through_the_bench_as_unknown(self):
        replies = [{'index': 0, 'speaker': 's', 'start': 1.0, 'end': 5.0},
                   {'index': 1, 'speaker': 's', 'start': 21.0, 'end': 24.0, 'vector': at(2)}]
        final, _, outcome = vm.held_out({'A': [at(0)]}, replies, self.PIECES, 110.0, vm.SETTINGS)
        self.assertIsNone(outcome['replies'][0]['own']['candidate'])
        self.assertEqual(final['n'], 2)

    def test_measure_with_a_missing_vector_prints_no_label(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / 'profiles').mkdir()
            (root / 'profiles' / f'{self.SECRET}.json').write_text(json.dumps({'vectors': [at(0)]}))
            fold = {'who': self.SECRET, 'seconds': 3.0, 'profiles': {self.SECRET: at(0)}}
            (root / 'folds.json').write_text(json.dumps([{**fold, 'vector': at(3)}, fold]))
            (root / 'replies.json').write_text(json.dumps(
                [{'index': 0, 'speaker': 's', 'start': 1.0, 'end': 5.0}]))
            (root / 'reference.json').write_text(json.dumps(
                {'labels': [{'who': self.SECRET, 'start': 110.0, 'end': 130.0}]}))
            args = types.SimpleNamespace(dir=str(root), reference_test=str(root / 'reference.json'), offset=110.0,
                                         ungated=False, cli_report=None)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(vm.command_measure(args), 0)
            self.assertNotIn(self.SECRET, out.getvalue())
            self.assertIn('n=1', out.getvalue())

    def cli_report(self, **changes):
        row = {'segment': 2, 'start': 1.0, 'end': 5.0, 'speaker': 's', 'assigned': self.SECRET,
               'candidate': self.SECRET, 'similarity': 1.0, 'margin': None, 'decision': 'match'}
        speaker = {'speaker': 's', 'candidate': self.SECRET, 'similarity': 1.0, 'margin': None, 'decision': 'match'}
        return {'speaker_matches': {'threshold': 0.6, 'minimum_margin': 0.05, 'speakers': [speaker],
                                    'replies': [{**row, **changes}]}}

    def compare(self, report):
        replies = [{'index': 0, 'speaker': 's', 'start': 0.0, 'end': 0.4},
                   {'index': 1, 'speaker': 's', 'start': 0.5, 'end': 0.9},
                   {'index': 2, 'speaker': 's', 'start': 1.0, 'end': 5.0, 'vector': at(0)}]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = vm.compare_with_cli(report, replies, {self.SECRET: [at(0)]})
        return code, out.getvalue()

    def test_compare_finds_a_different_decision_and_names_no_one(self):
        unnamed = [{'segment': i, 'start': 0.0, 'end': 0.4, 'speaker': 's', 'similarity': 0.0,
                    'decision': 'unknown'} for i in (0, 1)]
        code, text = self.compare({'speaker_matches': {**self.cli_report()['speaker_matches'], 'replies': unnamed}})
        self.assertEqual(code, 0)
        self.assertIn('same', text)
        code, text = self.compare(self.cli_report())
        self.assertEqual(code, 1)
        self.assertIn('differs: reply rows', text)
        self.assertNotIn(self.SECRET, text)

    def test_compare_checks_the_numbers_of_a_row_not_only_the_name(self):
        report = {'speaker_matches': {**self.cli_report()['speaker_matches'],
                                      'speakers': [{'speaker': 's', 'candidate': self.SECRET,
                                                    'similarity': 0.5, 'margin': None, 'decision': 'unknown'}],
                                      'replies': []}}
        code, text = self.compare(report)
        self.assertEqual(code, 1)
        self.assertIn('speaker row 0, similarity', text)
        self.assertIn('speaker row 0, decision', text)
        self.assertNotIn(self.SECRET, text)


class ParityFixtureTest(unittest.TestCase):
    path = vm.FIXTURE

    def test_committed_fixture_is_what_the_generator_writes(self):
        self.assertEqual(json.loads(self.path.read_text(encoding='utf-8')),
                         json.loads(json.dumps(vm.parity_document())))

    def test_fixture_covers_both_verdicts_and_overrides(self):
        cases = json.loads(self.path.read_text(encoding='utf-8'))['cases']
        self.assertGreater(len(cases), 50)
        replies = [r for c in cases for r in c['expected']['replies']]
        self.assertTrue(any(r['own']['verdict'] == 'match' for r in replies))
        self.assertTrue(any(r['own']['verdict'] == 'unknown' for r in replies))
        self.assertTrue(any(r['overridesSpeaker'] for r in replies))
        self.assertTrue(any(c['expected']['speakers'] == [] for c in cases))


if __name__ == '__main__':
    unittest.main()
