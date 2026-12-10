import unittest
from score_der import score, score_corpus


def seg(a,b,s): return dict(start=a,end=b,speaker=s)


class DERTest(unittest.TestCase):
    def test_permutation_and_overlap(self):
        r=dict(duration=5,reference=[seg(0,4,'a'),seg(2,5,'b')],hypothesis=[seg(0,4,'Y'),seg(2,5,'X')])
        self.assertEqual(score(r)['der'],0)
        self.assertEqual(score(r)['reference_speaker_seconds'],7)

    def test_miss_false_alarm_confusion(self):
        r=dict(duration=5,reference=[seg(0,2,'a'),seg(2,4,'b')],hypothesis=[seg(0,1,'X'),seg(2,5,'X')])
        result=score(r)
        self.assertEqual(result['miss_seconds'],1)
        self.assertEqual(result['false_alarm_seconds'],1)
        self.assertEqual(result['confusion_seconds'],1)
        self.assertEqual(result['der'],.75)

    def test_silence_contributes_false_alarm(self):
        a=dict(recording_id='a',duration=1,reference=[],hypothesis=[seg(0,1,'X')])
        b=dict(recording_id='b',duration=2,reference=[seg(0,2,'a')],hypothesis=[seg(0,2,'Y')])
        self.assertEqual(score_corpus([a,b])['der'],.5)

    def test_split_and_merge_diagnostics_are_independent_of_label_names(self):
        split=dict(recording_id='a',duration=4,reference=[seg(0,4,'a')],hypothesis=[seg(0,2,'X'),seg(2,4,'Y')])
        merged=dict(recording_id='b',duration=4,reference=[seg(0,2,'a'),seg(2,4,'b')],hypothesis=[seg(0,4,'X')])
        self.assertEqual(score(split)['extra_hypothesis_labels'],1)
        self.assertEqual(score(split)['split_reference_labels'],1)
        self.assertEqual(score(merged)['missing_hypothesis_labels'],1)
        self.assertEqual(score(merged)['merged_hypothesis_labels'],1)
        totals=score_corpus([split,merged])
        self.assertEqual(totals['split_reference_labels'],1)
        self.assertEqual(totals['merged_hypothesis_labels'],1)

    def test_overlap_alone_does_not_count_as_fragmentation(self):
        r=dict(duration=4,reference=[seg(0,4,'a'),seg(0,4,'b')],hypothesis=[seg(0,4,'X'),seg(0,4,'Y')])
        self.assertEqual(score(r)['split_reference_labels'],0)
        self.assertEqual(score(r)['merged_hypothesis_labels'],0)
        self.assertEqual(score(r)['der'],0)

    def test_invalid_bounds(self):
        with self.assertRaises(ValueError):
            score(dict(duration=1,reference=[seg(0,2,'a')],hypothesis=[]))
