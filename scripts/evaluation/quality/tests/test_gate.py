import copy
import unittest
from test_corpus import fixture
from evaluate_gate import evaluate


def evidence():
    m = fixture()
    probes = []
    for rid, sp, sess, split, enrollment in [('r1', 'a', 's1', 'calibration', 's0'), ('r3', 'b', 's3', 'holdout', 's2'), ('r4', 'c', 's4', 'holdout', None)]:
        probes.append(dict(recording_id=rid, probe_id=rid, speaker=sp, session=sess, split=split, enrollment_session=enrollment, known=enrollment is not None, predicted=sp if enrollment else None, stratum='quiet', reference_words=['test'], baseline_words=['test'], candidate_words=['test']))
    der = [dict(recording_id=rid, duration=1, reference=[dict(start=0,end=1,speaker=sp)], hypothesis=[dict(start=0,end=1,speaker='cluster')]) for rid, sp in [('r3','b'), ('r4','c')]]
    return m, probes, der, copy.deepcopy(der)


class GateTest(unittest.TestCase):
    def test_paired_evidence(self):
        result = evaluate(*evidence())
        self.assertTrue(result['numeric_diagnostics']['point_identity_targets_met'])
        self.assertFalse(result['numeric_diagnostics']['row_confidence_targets_met'])
        self.assertTrue(result['identity_only_words_unchanged'])
        self.assertEqual(result['der_delta'], 0)
        self.assertEqual(result['release_gate'], 'NOT ESTABLISHED')

    def test_false_gallery_claim(self):
        m, p, b, c = evidence()
        p[-1]['known'] = True
        with self.assertRaises(ValueError):
            evaluate(m, p, b, c)

    def test_ground_truth_mismatch(self):
        m, p, b, c = evidence()
        c[-1]['reference'][0]['end'] = .9
        with self.assertRaises(ValueError):
            evaluate(m, p, b, c)

    def test_missing_coverage(self):
        m, p, b, c = evidence()
        c.pop()
        with self.assertRaises(ValueError):
            evaluate(m, p, b, c)

    def test_changed_words(self):
        m, p, b, c = evidence()
        p[-1]['candidate_words'] = ['different']
        result = evaluate(m, p, b, c)
        self.assertFalse(result['identity_only_words_unchanged'])
        self.assertFalse(result['numeric_diagnostics']['wer_no_regression'])
