from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'evaluation'))
import numpy as np  # noqa: E402
import perturbation as p  # noqa: E402


class PerturbationTests(unittest.TestCase):
    def test_variants_are_fixed_and_start_with_the_original(self):
        names = [v['name'] for v in p.variants(5)]
        self.assertEqual(names, ['original', 'phase80ms', 'noise2', 'phase160ms', 'noise4'])
        self.assertEqual(p.variants(5), p.variants(5))
        self.assertEqual([v['noise_seed'] for v in p.variants(5)], [None, None, 1002, None, 1004])
        with self.assertRaises(ValueError):
            p.variants(0)

    def test_phase_adds_leading_silence_and_noise_moves_each_sample_by_at_most_one(self):
        samples = np.array([5, -7, 32767, -32768] * 100, dtype=np.int16)
        shifted = p.apply(samples, 16000, {'name': 'x', 'phase_ms': 80, 'noise_seed': None})
        self.assertEqual(len(shifted), len(samples) + 1280)
        self.assertTrue((shifted[:1280] == 0).all())
        self.assertTrue((shifted[1280:] == samples).all())
        noisy = p.apply(samples, 16000, {'name': 'y', 'phase_ms': 0, 'noise_seed': 1002})
        self.assertLessEqual(int(np.abs(noisy.astype(np.int32) - samples).max()), 1)
        self.assertTrue((noisy != samples).any())
        again = p.apply(samples, 16000, {'name': 'y', 'phase_ms': 0, 'noise_seed': 1002})
        self.assertTrue((noisy == again).all())

    def test_unshift_moves_every_time_back_and_keeps_the_duration_consistent(self):
        report = {'input': {'duration': 10.08}, 'segments': [{'start': 0.08, 'end': 1.0, 'text': 'a'}],
                  'words': [{'start': 0.5, 'end': 0.6, 'text': 'a'}],
                  'diarizer_turns': [{'id': '1', 'start': 0.0, 'end': 2.08}]}
        back = p.unshift(report, 0.08)
        self.assertAlmostEqual(back['input']['duration'], 10.0)
        self.assertEqual(back['segments'][0]['start'], 0.0)
        self.assertAlmostEqual(back['words'][0]['start'], 0.42)
        self.assertAlmostEqual(back['diarizer_turns'][0]['end'], 2.0)
        self.assertIs(p.unshift(report, 0), report)

    def test_summary_gives_median_and_spread(self):
        stats = p.summarize([0.30, 0.20, 0.25, None])
        self.assertEqual((stats['n'], stats['median']), (3, 0.25))
        self.assertAlmostEqual(stats['spread'], 0.10)
        self.assertEqual(p.summarize([None])['median'], None)

    def test_a_change_needs_a_better_median_and_a_spread_that_does_not_grow(self):
        before = p.summarize([0.20, 0.25, 0.30])
        self.assertTrue(p.accepts(before, p.summarize([0.15, 0.18, 0.20])))
        self.assertFalse(p.accepts(before, p.summarize([0.10, 0.18, 0.40])), 'better median, wider spread')
        self.assertFalse(p.accepts(before, p.summarize([0.26, 0.26, 0.26])), 'narrower, but worse median')
        self.assertFalse(p.accepts(before, p.summarize([])))


if __name__ == '__main__':
    unittest.main()
