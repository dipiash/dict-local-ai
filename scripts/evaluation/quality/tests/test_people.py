import unittest
from score_people import edits, score, wilson

class PeopleTest(unittest.TestCase):
    def row(self,split,speaker,session,known,predicted):
        return dict(probe_id=session,split=split,speaker=speaker,session=session,known=known,predicted=predicted,enrollment_session='enroll-'+session,stratum='synthetic')

    def test_scoring(self):
        rows=[self.row('calibration','a','s0',True,'a'),self.row('holdout','b','s1',True,'b'),self.row('holdout','c','s2',False,None),self.row('holdout','d','s3',True,None),self.row('holdout','e','s4',False,'b')]
        rows[1].update(reference_words=['a','b'],baseline_words=['a'],candidate_words=['a','b'])
        result=score(rows)
        self.assertEqual(result['known_correct_rate'],.5)
        self.assertEqual(result['unknown_false_accept_rate'],.5)
        self.assertEqual(result['coverage'],.5)
        self.assertEqual(result['wer_baseline'],.5)
        self.assertEqual(result['wer_candidate'],0)
        self.assertFalse(result['point_targets_met'])
        self.assertEqual(result['release_gate'],'NOT ESTABLISHED')

    def test_speaker_leakage(self):
        with self.assertRaises(ValueError):
            score([self.row('calibration','a','s0',True,'a'),self.row('holdout','a','s1',True,'a')])

    def test_wer_and_uncertainty(self):
        self.assertEqual(edits(['one','two'],['three','two','four']),2)
        self.assertGreater(wilson(0,20)[1],.01)
        self.assertLess(wilson(0,400)[1],.01)


if __name__=='__main__': unittest.main()
