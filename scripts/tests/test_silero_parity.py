import math
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'evaluation'))
import silero_parity as sp  # noqa: E402


class ProbabilityTests(unittest.TestCase):
    def test_summary_of_identical_lists_is_zero(self):
        summary = sp.probability_summary([0.1, 0.5], [0.1, 0.5])
        self.assertEqual((summary['max_abs'], summary['p99_abs'], summary['mean_abs']), (0, 0, 0))

    def test_summary_finds_the_worst_frame(self):
        summary = sp.probability_summary([0.1, 0.5, 0.9], [0.1, 0.52, 0.9001])
        self.assertAlmostEqual(summary['max_abs'], 0.02)
        self.assertEqual(summary['worst_frame'], 1)
        self.assertEqual(summary['frames'], 3)

    def test_different_lengths_are_refused(self):
        with self.assertRaises(ValueError):
            sp.probability_summary([0.1], [0.1, 0.2])

    def test_percentile_is_nearest_rank(self):
        values = list(range(1, 101))
        self.assertEqual(sp.percentile(values, 0.99), 99)
        self.assertEqual(sp.percentile([], 0.99), 0.0)
        self.assertEqual(sp.percentile([7], 0.99), 7)

    def test_flips_count_frames_on_different_sides_of_the_threshold(self):
        flips = sp.frame_flips([0.19, 0.21, 0.5], [0.21, 0.21, 0.1], 0.2)
        self.assertEqual(flips['flips'], 2)
        self.assertAlmostEqual(flips['farthest'], 0.3)

    def test_a_probability_equal_to_the_threshold_counts_as_speech_on_both_sides(self):
        self.assertEqual(sp.frame_flips([0.2], [0.2], 0.2)['flips'], 0)


class DecisionTests(unittest.TestCase):
    def test_equal_segments_have_no_disagreement(self):
        summary = sp.decision_summary([(1.0, 2.0)], [(1.0, 2.0)], 10)
        self.assertEqual((summary['disagreement_ms'], summary['runs'], summary['longest_run_ms']), (0, 0, 0))

    def test_shifted_edge_gives_one_run_with_its_length(self):
        summary = sp.decision_summary([(1.0, 2.0)], [(1.0, 2.032)], 10)
        self.assertAlmostEqual(summary['disagreement_ms'], 32)
        self.assertEqual(summary['runs'], 1)
        self.assertAlmostEqual(summary['disagreement_share'], 0.0032)

    def test_missing_and_extra_segments_are_separate_runs(self):
        summary = sp.decision_summary([(1.0, 2.0), (5.0, 5.5)], [(1.0, 2.0), (7.0, 7.25)], 10)
        self.assertEqual(summary['runs'], 2)
        self.assertAlmostEqual(summary['longest_run_ms'], 500)
        self.assertAlmostEqual(summary['disagreement_ms'], 750)

    def test_overlapping_segments_of_one_side_are_merged_first(self):
        summary = sp.decision_summary([(0.0, 1.0), (0.5, 1.5)], [(0.0, 1.5)], 10)
        self.assertEqual(summary['disagreement_ms'], 0)

    def test_empty_sides(self):
        self.assertEqual(sp.decision_summary([], [], 5)['disagreement_ms'], 0)
        self.assertAlmostEqual(sp.decision_summary([], [(1, 2)], 5)['disagreement_ms'], 1000)


class DriftTests(unittest.TestCase):
    def test_state_error_is_the_worst_of_h_and_c(self):
        self.assertAlmostEqual(sp.state_error([0, 0], [0, 0], [0.1, 0], [0, -0.3]), 0.3)

    def test_flat_error_gives_ratio_one(self):
        points = [(i * 31, 1e-6) for i in range(1, 41)]
        summary = sp.drift_summary(points, 1240)
        self.assertAlmostEqual(sp.drift_ratio(summary), 1.0)
        self.assertEqual(len(summary['per_bucket_max']), 6)

    def test_growing_error_is_seen_in_the_last_bucket_and_the_ratio(self):
        points = [(i * 31, 1e-6 * i) for i in range(1, 41)]
        summary = sp.drift_summary(points, 1240)
        self.assertGreater(sp.drift_ratio(summary), 5)
        self.assertEqual(summary['per_bucket_max'][-1], max(e for _, e in points))
        self.assertEqual(summary['per_bucket_max'], sorted(summary['per_bucket_max']))

    def test_no_points_gives_no_ratio(self):
        self.assertIsNone(sp.drift_ratio(sp.drift_summary([], 100)))

    def test_zero_first_quarter_with_error_later_is_infinite(self):
        points = [(10, 0.0), (20, 0.0), (30, 0.0), (40, 0.0), (50, 1e-3), (60, 1e-3), (70, 1e-3), (80, 1e-3)]
        self.assertTrue(math.isinf(sp.drift_ratio(sp.drift_summary(points, 80))))


class EvaluateTests(unittest.TestCase):
    good = {'max_abs': 1e-6, 'p99_abs': 1e-7}

    def rows(self, **override):
        values = dict(probability=self.good, meeting_disagreement_ms=0.0, state=1e-5,
                      drift_summaries={'long': sp.drift_summary([(i * 31, 1e-6) for i in range(1, 41)], 1240)},
                      chunked_max_abs=0.0, rtf=0.004, rss_growth_mb=20.0)
        values.update(override)
        return {r['criterion']: r for r in sp.evaluate(**values)}

    def test_all_criteria_pass_for_a_good_run(self):
        self.assertTrue(all(r['passed'] for r in self.rows().values()))

    def test_diagnostic_row_never_decides(self):
        rows = sp.evaluate(self.good, 0.0, 1e-5, {}, 0.0, 0.004, 20.0, one_call_rss_mb=123.0)
        self.assertTrue(rows[-1]['diagnostic'] and not rows[-1]['passed'])
        self.assertTrue(sp.decisive_passed(rows))
        rows[0]['passed'] = False
        self.assertFalse(sp.decisive_passed(rows))

    def test_every_criterion_can_fail(self):
        failing = [dict(probability={'max_abs': 0.01, 'p99_abs': 1e-7}),
                   dict(probability={'max_abs': 1e-6, 'p99_abs': 1e-3}),
                   dict(meeting_disagreement_ms=32.0), dict(state=0.01), dict(chunked_max_abs=1e-9),
                   dict(rtf=0.5), dict(rss_growth_mb=500.0),
                   dict(drift_summaries={'long': sp.drift_summary([(i * 31, 1e-3 * i) for i in range(1, 41)], 1240)})]
        for override in failing:
            self.assertFalse(all(r['passed'] for r in self.rows(**override).values()), override)

    def test_tiny_drift_below_the_floor_passes_whatever_the_ratio(self):
        points = [(i * 31, 1e-9 * i) for i in range(1, 41)]
        rows = self.rows(drift_summaries={'long': sp.drift_summary(points, 1240)})
        self.assertTrue(rows['state drift, last/first quarter (long)']['passed'])


class AcceptanceTests(unittest.TestCase):
    chunked = [{'chunk_samples': 1000, 'id': 'L1'}, {'chunk_samples': 511, 'id': 'S1'}]

    def row(self, identity, group, points=40, total=1250, final=1250, sha=None, steady=True):
        drift = {'points': 0} if not points else {
            'points': points, 'steady': steady, 'first_frame': 31, 'last_frame': points * 31, 'frames_total': total}
        return {'id': identity, 'group': group, 'audio_sha256': sha or f'sha-{identity}',
                'state': {'drift': drift, 'final_frames': final}}

    def rows(self):
        return [self.row('S1', 'synthetic'), self.row('S2', 'synthetic'), self.row('L1', 'long'),
                self.row('C1', 'commonvoice')]

    def expected(self, rows=None):
        rows = rows or self.rows()
        return {g: {'count': len([r for r in rows if r['group'] == g]),
                    'pairs_sha256': sp.pairs_digest([(r['id'], r['audio_sha256']) for r in rows if r['group'] == g])}
                for g in ('synthetic', 'long', 'commonvoice')}

    def problems(self, rows=None, **override):
        values = dict(rows=rows or self.rows(), limit=0, chunked=self.chunked, profile_problems=[])
        values.update(override)
        return sp.acceptance_problems(expected=self.expected(), **values)

    def test_full_run_has_no_problems(self):
        self.assertEqual(self.problems(), [])

    def test_one_file_per_set_is_not_the_fixed_corpus(self):
        rows = [self.row('S1', 'synthetic'), self.row('L1', 'long'), self.row('C1', 'commonvoice')]
        self.assertTrue(any('inputs of synthetic' in p for p in self.problems(rows)))

    def test_same_ids_with_other_audio_content_are_refused(self):
        rows = self.rows()
        rows[3] = self.row('C1', 'commonvoice', sha='changed')
        self.assertTrue(any('inputs of commonvoice' in p for p in self.problems(rows)))

    def test_same_count_with_other_ids_is_refused(self):
        rows = self.rows()
        rows[1] = self.row('OTHER', 'synthetic')
        self.assertTrue(any('inputs of synthetic' in p for p in self.problems(rows)))

    def test_no_historical_corpus_is_embedded(self):
        self.assertIsNone(sp.EXPECTED_INPUTS)
        self.assertIn('No local input manifest supplied',
                      sp.acceptance_problems(self.rows(), 0, self.chunked, []))

    def test_manifest_validation(self):
        manifest = {group: {'count': 1, 'pairs_sha256': 'a' * 64} for group in sp.SETS}
        self.assertEqual(sp.validate_expected_inputs(manifest), manifest)
        for invalid in ({}, {'synthetic': {}}, {**manifest, 'long': {'count': True, 'pairs_sha256': 'a' * 64}},
                        {**manifest, 'long': {'count': 1, 'pairs_sha256': 'bad'}}):
            with self.assertRaises(ValueError):
                sp.validate_expected_inputs(invalid)

    def test_long_recording_without_checkpoints_is_refused(self):
        rows = self.rows()
        rows[2] = self.row('L1', 'long', points=0)
        self.assertIn('L1: no state checkpoints', self.problems(rows))

    def test_a_skipped_middle_of_the_checkpoint_sequence_is_refused(self):
        rows = self.rows()
        rows[2] = self.row('L1', 'long', points=2)
        self.assertTrue(any('L1: state checkpoints are not every 31 frames' in p for p in self.problems(rows)))
        rows[2] = self.row('L1', 'long', steady=False)
        self.assertTrue(any('L1: state checkpoints are not every 31 frames' in p for p in self.problems(rows)))

    def test_final_state_must_be_compared_separately(self):
        rows = self.rows()
        rows[2] = self.row('L1', 'long', final=0)
        self.assertIn('L1: final state was not compared', self.problems(rows))

    def test_drift_summary_marks_a_sequence_with_a_gap_as_not_steady(self):
        self.assertTrue(sp.drift_summary([(31, 0), (62, 0), (93, 0)], 100)['steady'])
        self.assertFalse(sp.drift_summary([(31, 0), (93, 0)], 100)['steady'])
        self.assertFalse(sp.drift_summary([(62, 0), (93, 0)], 100)['steady'])

    def test_each_other_gap_is_a_problem(self):
        for override in (dict(limit=3), dict(chunked=[{'chunk_samples': 511, 'id': 'S1'}]),
                         dict(chunked=[{'chunk_samples': 1000, 'id': 'S1'}, {'chunk_samples': 511, 'id': 'S1'}]),
                         dict(chunked=[{'chunk_samples': 1000, 'id': 'L1'}]),
                         dict(profile_problems=['not found'])):
            self.assertTrue(self.problems(**override), override)


if __name__ == '__main__':
    unittest.main()
