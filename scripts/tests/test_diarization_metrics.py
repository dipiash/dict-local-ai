import importlib.util
import pathlib
import unittest

EVAL = pathlib.Path(__file__).resolve().parents[1] / 'evaluation'
spec = importlib.util.spec_from_file_location('diarization_metrics_under_test', EVAL / 'diarization_metrics.py')
dm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dm)


def setup(reference_turns, hypothesis_turns, duration):
    count = dm.frame_count(duration)
    reference = dm.to_frames(reference_turns, count)
    hypothesis = dm.to_frames(hypothesis_turns, count)
    shared = dm.shared_frames(reference, hypothesis)
    mapping = dm.best_mapping(dm.shared_frames(reference, hypothesis, single_only=False), {s for s, _, _ in reference_turns}, {s for s, _, _ in hypothesis_turns})
    return count, reference, hypothesis, shared, mapping


def total(errors):
    return [round(sum(row[i] for row in errors) * dm.FRAME, 2) for i in range(3)]


class FrameTests(unittest.TestCase):
    def test_a_frame_belongs_to_an_interval_when_its_centre_is_inside(self):
        frames = dm.to_frames([('a', 0.0, 0.03)], 5)
        self.assertEqual([bool(f) for f in frames], [True, True, True, False, False])

    def test_interval_end_is_clamped_to_the_audio(self):
        self.assertEqual(sum(1 for f in dm.to_frames([('a', 0.0, 99.0)], 4) if f), 4)

    def test_span_mask(self):
        self.assertEqual(dm.span_mask([(0.01, 0.03)], 5), [False, True, True, False, False])


class MappingTests(unittest.TestCase):
    def test_swapped_labels_are_mapped_back(self):
        _, _, _, _, mapping = setup([('a', 0, 2), ('b', 2, 4)], [('x', 0, 2), ('y', 2, 4)], 4)
        self.assertEqual(mapping, {'x': 'a', 'y': 'b'})
        _, _, _, _, swapped = setup([('a', 0, 2), ('b', 2, 4)], [('y', 0, 2), ('x', 2, 4)], 4)
        self.assertEqual(swapped, {'y': 'a', 'x': 'b'})

    def test_two_slots_cannot_share_one_reference_speaker(self):
        _, _, _, _, mapping = setup([('a', 0, 4)], [('x', 0, 3), ('y', 3, 4)], 4)
        self.assertEqual(mapping, {'x': 'a'})

    def test_overlapped_frames_do_not_decide_the_mapping(self):
        reference, hypothesis = [{'a', 'b'}, {'a'}], [{'x'}, {'x'}]
        self.assertEqual(dm.shared_frames(reference, hypothesis), {('a', 'x'): 1})
        self.assertEqual(dm.shared_frames(reference, hypothesis, single_only=False),
                         {('a', 'x'): 2, ('b', 'x'): 1})


class ErrorTests(unittest.TestCase):
    def test_perfect_hypothesis_has_no_error(self):
        _, reference, hypothesis, _, mapping = setup([('a', 0, 2), ('b', 2, 4)], [('x', 0, 2), ('y', 2, 4)], 4)
        self.assertEqual(total(dm.frame_errors(reference, hypothesis, mapping)), [0, 0, 0])

    def test_missed_false_alarm_and_confusion_are_counted_apart(self):
        _, reference, hypothesis, _, mapping = setup([('a', 0, 3), ('b', 3, 6)], [('x', 0, 2), ('x', 3, 6), ('y', 7, 8)], 8)
        errors = dm.frame_errors(reference, hypothesis, mapping)
        self.assertEqual(mapping, {'x': 'b'})
        self.assertEqual(total(errors), [1.0, 1.0, 2.0])

    def test_merged_speakers_become_confusion(self):
        _, reference, hypothesis, _, mapping = setup([('a', 0, 3), ('b', 3, 6)], [('x', 0, 6)], 6)
        self.assertEqual(total(dm.frame_errors(reference, hypothesis, mapping)), [0.0, 0.0, 3.0])

    def test_overlap_with_one_slot_is_missed_for_the_second_speaker(self):
        _, reference, hypothesis, _, mapping = setup([('a', 0, 4), ('b', 2, 4)], [('x', 0, 4)], 4)
        self.assertEqual(total(dm.frame_errors(reference, hypothesis, mapping)), [2.0, 0.0, 0.0])

    @unittest.skipUnless(importlib.util.find_spec('pyannote'), 'needs pyannote.metrics')
    def test_total_matches_pyannote_der(self):
        from pyannote.core import Annotation, Segment, Timeline
        from pyannote.metrics.diarization import DiarizationErrorRate
        ref = [('a', 0, 3.2), ('b', 3.4, 6.1), ('a', 5.0, 8.0)]
        hyp = [('x', 0, 2.9), ('y', 3.5, 6.0), ('x', 6.2, 8.3), ('z', 9.0, 9.4)]
        count, reference, hypothesis, shared, mapping = setup(ref, hyp, 10)
        mine = sum(sum(row) for row in dm.frame_errors(reference, hypothesis, mapping)) * dm.FRAME
        a, h = Annotation(uri='u'), Annotation(uri='u')
        for i, (s, b, e) in enumerate(ref):
            a[Segment(b, e), i] = s
        for i, (s, b, e) in enumerate(hyp):
            h[Segment(b, e), i] = s
        detail = DiarizationErrorRate(collar=0.0)(a, h, uem=Timeline([Segment(0, 10)]), detailed=True)
        theirs = detail['confusion'] + detail['missed detection'] + detail['false alarm']
        self.assertAlmostEqual(mine, theirs, delta=0.05)


class EventTests(unittest.TestCase):
    def test_merge_needs_seconds_and_share_of_each_speaker(self):
        totals = {'a': 1000, 'b': 1000}
        merged, split = dm.merge_split_events({('a', 'x'): 400, ('b', 'x'): 300}, totals)
        self.assertEqual(sorted(merged), ['x'])
        self.assertEqual(split, {})
        merged, _ = dm.merge_split_events({('a', 'x'): 900, ('b', 'x'): 50}, totals)
        self.assertEqual(merged, {})

    def test_split_when_one_speaker_fills_two_slots(self):
        _, split = dm.merge_split_events({('a', 'x'): 300, ('a', 'y'): 300}, {'a': 600})
        self.assertEqual(sorted(split), ['a'])


def classify(reference_turns, hypothesis_turns, duration, pause_spans=(), **kwargs):
    count, reference, hypothesis, shared, mapping = setup(reference_turns, hypothesis_turns, duration)
    errors = dm.frame_errors(reference, hypothesis, mapping)
    merged, split = dm.merge_split_events(shared, dm.speaker_totals(reference))
    quiet = dm.span_mask(pause_spans, count)
    pause = [bool(refs) and quiet[i] for i, refs in enumerate(reference)]
    events = {}
    classes = dm.classify_frames(
        reference, hypothesis, mapping, errors, dm.edge_distances(reference_turns, count), pause,
        dm.short_turn_mask(reference_turns, count), dm.first_turn_mask(reference_turns, count), merged, split, events)
    return {k: round(v, 2) for k, v in classes.items() if v}, events


class ClassTests(unittest.TestCase):
    def test_missed_speech_in_a_quiet_gap_inside_a_turn_is_an_artifact(self):
        classes, _ = classify([('a', 0, 10)], [('x', 0, 4), ('x', 6, 10)], 10, pause_spans=[(4, 6)])
        self.assertEqual(classes, {'pause_in_turn': 2.0})

    def test_merged_speakers_are_not_blamed_on_the_boundary(self):
        classes, _ = classify([('a', 0, 10), ('b', 10, 20)], [('x', 0, 20)], 20)
        self.assertEqual(classes['merged_speakers'], 9.5)
        self.assertNotIn('missed_other', classes)

    def test_confusion_at_a_turn_edge_is_boundary_precision(self):
        classes, _ = classify([('a', 0, 10), ('b', 10, 20)], [('x', 0, 10.2), ('y', 10.2, 20)], 20)
        self.assertEqual(classes, {'boundary_confusion': 0.2})

    def test_error_inside_a_reply_shorter_than_one_second(self):
        classes, _ = classify([('a', 0, 5), ('b', 5, 5.6), ('a', 5.6, 10)], [('x', 0, 10)], 10)
        self.assertEqual(classes['short_turn'], 0.6)

    def test_first_turn_of_a_new_speaker_that_is_not_detected(self):
        classes, _ = classify([('a', 0, 5), ('b', 5, 12)], [('x', 0, 5)], 12)
        self.assertAlmostEqual(classes['missed_new_speaker'], 6.5, places=2)

    def test_false_alarm_far_from_any_turn(self):
        classes, _ = classify([('a', 0, 2)], [('x', 0, 2), ('x', 5, 6)], 8)
        self.assertEqual(classes, {'false_alarm_other': 1.0})

    def test_overlap_not_found(self):
        classes, _ = classify([('a', 0, 10), ('b', 4, 8)], [('x', 0, 10)], 10)
        self.assertEqual(classes, {'overlap_missed': 3.5, 'boundary_missed': 0.5})

    def test_events_list_the_frames_of_each_class_and_runs_join_them(self):
        _, events = classify([('a', 0, 10), ('b', 10, 20)], [('x', 0, 20)], 20)
        runs = dm.runs(events['merged_speakers'])
        self.assertEqual(len(runs), 1)
        self.assertAlmostEqual(runs[0][1] - runs[0][0], 9.5, places=2)


class TurnAndWordTests(unittest.TestCase):
    def test_turn_outcomes(self):
        turns = [('a', 0, 4), ('b', 5, 9), ('a', 10, 14)]
        count, reference, hypothesis, _, mapping = setup(turns, [('x', 0, 4), ('x', 5, 9)], 14)
        outcomes = [t['outcome'] for t in dm.turn_outcomes(turns, reference, hypothesis, mapping)]
        self.assertEqual(outcomes, ['right', 'confused', 'missed'])

    def test_overlap_summary(self):
        _, reference, hypothesis, _, mapping = setup(
            [('a', 0, 10), ('b', 4, 8), ('b', 12, 14)], [('x', 0, 10), ('y', 4, 6), ('y', 12, 14)], 14)
        summary = dm.overlap_summary(reference, hypothesis, mapping)
        self.assertEqual(summary['reference_seconds'], 4.0)
        self.assertAlmostEqual(summary['detected_seconds'], 2.0, places=2)
        self.assertAlmostEqual(summary['both_matched_seconds'], 2.0, places=2)

    def test_word_attribution(self):
        count, reference, _, _, _ = setup([('a', 0, 4), ('b', 4, 8), ('a', 6, 8)], [], 20)
        mapping = {'1': 'a', '2': 'b'}
        words = [{'start': 1.0, 'speaker': '1'}, {'start': 1.5, 'speaker': '2'}, {'start': 2.0, 'speaker': None},
                 {'start': 7.0, 'speaker': '1'}, {'start': 15.0, 'speaker': '1'}]
        counts, wrong = dm.word_attribution(words, reference, mapping, count)
        self.assertEqual(counts, {'correct': 1, 'wrong': 1, 'unknown': 1, 'overlap': 1, 'outside': 1})
        self.assertEqual(wrong[0]['truth'], 'a')

    def test_a_word_just_outside_a_turn_counts_for_the_near_speaker(self):
        count, reference, _, _, _ = setup([('a', 1, 4)], [], 10)
        counts, _ = dm.word_attribution([{'start': 0.9, 'speaker': '1'}], reference, {'1': 'a'}, count)
        self.assertEqual(counts['correct'], 1)

    def test_unknown_word_causes(self):
        words = [{'start': 1.0, 'end': 1.3, 'speaker': None}, {'start': 5.0, 'end': 5.3, 'speaker': None},
                 {'start': 5.0, 'end': 5.3, 'speaker': '1'}]
        causes = dm.unknown_causes(words, [('1', 0.5, 1.5)])
        self.assertEqual(causes, {'no_turn_near_word': 1, 'turn_present_but_unassigned': 1})

    def test_segment_mixing_needs_two_words_of_each_speaker(self):
        count, reference, _, _, _ = setup([('a', 0, 4), ('b', 4, 8)], [], 8)
        words = [{'start': t} for t in (0.5, 1.0, 4.5, 5.0)]
        self.assertEqual(dm.segment_mixing([{'start': 0, 'end': 8}], words, reference, count), 1)
        self.assertEqual(dm.segment_mixing([{'start': 0, 'end': 4.2}], words, reference, count), 0)


if __name__ == '__main__':
    unittest.main()
