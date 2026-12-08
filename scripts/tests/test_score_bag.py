import importlib.util
import pathlib
import unittest

EVAL = pathlib.Path(__file__).resolve().parents[1] / 'evaluation'
spec = importlib.util.spec_from_file_location('score_under_test', EVAL / 'score.py')
score = importlib.util.module_from_spec(spec)
spec.loader.exec_module(score)


class BagEditsTests(unittest.TestCase):
    def test_a_swapped_order_costs_the_linear_wer_but_not_the_bag(self):
        reference, hypothesis = 'a b c d', 'c d a b'
        self.assertGreater(score.word_edits(reference, hypothesis)['wer'], 0)
        self.assertEqual(score.bag_edits(reference, hypothesis)['errors'], 0)

    def test_missing_extra_and_wrong_words_are_errors(self):
        self.assertEqual(score.bag_edits('a b c', 'a b')['errors'], 1)
        self.assertEqual(score.bag_edits('a b', 'a b c')['errors'], 1)
        self.assertEqual(score.bag_edits('a b', 'a x')['errors'], 1)

    def test_repeated_words_are_matched_by_count(self):
        self.assertEqual(score.bag_edits('a a b', 'a b b')['errors'], 1)

    def test_punctuation_and_case_are_ignored(self):
        self.assertEqual(score.bag_edits('Hello, World', 'world hello')['errors'], 0)


if __name__ == '__main__':
    unittest.main()
