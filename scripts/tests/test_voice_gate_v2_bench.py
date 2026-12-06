import importlib.util
import pathlib
import sys
import unittest

import numpy as np

EVAL = pathlib.Path(__file__).resolve().parents[1] / 'evaluation'
sys.path.insert(0, str(EVAL))


def load(name):
    spec = importlib.util.spec_from_file_location(f'{name}_under_test', EVAL / f'{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


vg = load('voice_gate_bench')
v2 = load('voice_gate_v2_bench')
RATE = v2.RATE


def unit_at(angle, dimension=4):
    v = np.zeros(dimension)
    v[0], v[1] = np.cos(angle), np.sin(angle)
    return v


def windows_of(angles, window=2.0, runs=None):
    """Half-step windows of `window` s over one continuous speech run, vectors at the given angles."""
    step = int(window * RATE / 2)
    starts = [i * step for i in range(len(angles))]
    end = starts[-1] + int(window * RATE)
    runs = runs or [(0.0, end / RATE)]
    prefix = v2.speech_prefix(runs, end // v2.FRAME + 1)
    return v2.Windows([unit_at(a) for a in angles], starts, window, prefix)


MEDOID = {'rule': 'medoid_consensus', 'a': 0.5, 'b': 0.6}


class UnionSpeechTest(unittest.TestCase):
    def test_overlapping_windows_count_speech_once(self):
        prefix = v2.speech_prefix([(0.0, 10.0)], 1001)
        self.assertEqual(v2.union_speech([0, 100, 200], 200, prefix), 400)

    def test_pause_inside_a_window_is_not_speech(self):
        prefix = v2.speech_prefix([(0.0, 1.0), (2.0, 3.0)], 301)
        self.assertEqual(v2.union_speech([0], 300, prefix), 200)

class MedoidTest(unittest.TestCase):
    def test_one_voice_is_accepted_and_the_vector_is_the_mean(self):
        windows = windows_of([0.0, 0.1, 0.2, 0.3])
        verdict, vector = v2.decide(windows, MEDOID)
        self.assertEqual(verdict, 'accepted')
        self.assertAlmostEqual(float(np.linalg.norm(vector)), 1.0)

    def test_one_odd_window_is_cleaned_not_refused(self):
        windows = windows_of([0.0, 0.1, 0.2, 0.3, 0.4, np.pi / 2])
        verdict, vector = v2.decide(windows, MEDOID)
        self.assertEqual(verdict, 'accepted')
        self.assertGreater(float(vector @ unit_at(0.2)), 0.99)

    def test_refused_when_kept_windows_cover_too_little_speech(self):
        windows = windows_of([0.0, 0.1, np.pi / 2, np.pi / 2 + 0.1, np.pi / 2 + 0.2, np.pi / 2 + 0.3])
        self.assertEqual(v2.decide(windows, {**MEDOID, 'b': 0.9})[0], 'several_voices')

    def test_coverage_counts_speech_not_windows(self):
        step = int(2.0 * RATE / 2)
        starts = [i * step for i in range(6)]
        end = starts[-1] + 2 * RATE
        runs = [(0.0, 4.0), (9.9, 10.0)]
        windows = v2.Windows([unit_at(a) for a in (0, 0.1, 0.2, np.pi / 2, np.pi / 2, np.pi / 2)], starts, 2.0,
                             v2.speech_prefix(runs, end // v2.FRAME + 1))
        self.assertEqual(v2.decide(windows, {**MEDOID, 'b': 0.9})[0], 'accepted')

    def test_cosine_equal_to_t_is_kept(self):
        angles = [0.0, np.arccos(0.5), 0.0, 0.0]
        windows = windows_of(angles)
        coverage, _ = windows.medoid(0.5 - 1e-9)
        self.assertAlmostEqual(coverage, 1.0)

    def test_window_count_codes_come_first(self):
        self.assertEqual(v2.decide(windows_of([0.0, 0.1]), MEDOID)[0], 'too_few_windows')
        self.assertEqual(v2.decide(windows_of([0.0] * 65), MEDOID)[0], 'too_many_windows')

if __name__ == "__main__":
    unittest.main()
