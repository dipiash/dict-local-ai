import array
import importlib.util
import json
import pathlib
import random
import unittest

EVAL = pathlib.Path(__file__).resolve().parents[1] / 'evaluation'
spec = importlib.util.spec_from_file_location('timing_bench_under_test', EVAL / 'timing_bench.py')
timing = importlib.util.module_from_spec(spec)
spec.loader.exec_module(timing)
score = timing.score

WORDS = 'alpha beta gamma delta epsilon zeta'.split()


def make_phrases(count, pause=2.0, length=3.0, words_per=4):
    """Phrase i speaks words_per words (unique per phrase) in [start, start + length]."""
    phrases, cursor = [], 1.0
    for i in range(count):
        if i:
            cursor += pause
        text = ' '.join(f'{WORDS[(i + k) % len(WORDS)]}{i}' for k in range(words_per)) + '.'
        phrases.append({'index': i, 'text': text, 'start': cursor, 'end': cursor + length,
                        'pause_before': None if i == 0 else pause})
        cursor += length
    return phrases


def perfect_words(phrases, shift=lambda t, edge: 0.0, drop=(), extra=()):
    """Recognizer words with evenly spread times; shift(time, edge) moves a word edge."""
    words = []
    for phrase in phrases:
        parts = phrase['text'].split()
        step = (phrase['end'] - phrase['start']) / len(parts)
        for k, text in enumerate(parts):
            if (phrase['index'], k) in drop:
                continue
            a, b = phrase['start'] + k * step, phrase['start'] + (k + 1) * step
            words.append({'text': ' ' + text, 'start': a + shift(a, 'start'), 'end': b + shift(b, 'end')})
    words += list(extra)
    return sorted(words, key=lambda w: w['start'])


def run_score(phrases, words, **kwargs):
    kwargs.setdefault('iterations', 60)
    kwargs.setdefault('block_seconds', 20.0)
    return timing.score_timing(phrases, words, phrases[-1]['end'] + 1, **kwargs)


class AlignTokensTests(unittest.TestCase):
    def test_hits_substitution_deletion_and_insertion_are_reported_with_both_indices(self):
        steps = score.align_tokens(['a', 'b', 'c', 'd'], ['a', 'x', 'c', 'e', 'd'])
        self.assertEqual(steps, [('hit', 0, 0), ('sub', 1, 1), ('hit', 2, 2), ('ins', None, 3), ('hit', 3, 4)])
        self.assertEqual(score.align_tokens(['a', 'b'], ['b']), [('del', 0, None), ('hit', 1, 0)])

    def test_edit_count_equals_word_edits(self):
        rng = random.Random(3)
        for _ in range(20):
            ref = [rng.choice('abcd') for _ in range(rng.randint(0, 12))]
            hyp = [rng.choice('abcd') for _ in range(rng.randint(0, 12))]
            errors = sum(1 for s in score.align_tokens(ref, hyp) if s[0] != 'hit')
            expected = score.word_edits(' '.join(ref), ' '.join(hyp))
            self.assertEqual(errors, round(expected['wer'] * len(ref)) if ref else len(hyp))


class HypothesisTokenTests(unittest.TestCase):
    def test_hyphenated_word_shares_its_span_and_punctuation_only_word_is_dropped(self):
        tokens = timing.hypothesis_tokens([
            {'text': ' что-то', 'start': 1.0, 'end': 2.0}, {'text': ' ,', 'start': 2.0, 'end': 2.1}])
        self.assertEqual([t['token'] for t in tokens], ['что', 'то'])
        self.assertEqual((tokens[0]['start'], tokens[0]['end'], tokens[1]['end']), (1.0, 1.5, 2.0))


class AnchorTests(unittest.TestCase):
    def anchor(self, ref, hyp, lo, hi, edge):
        return timing.edge_anchor(ref, timing.index_tokens(ref), hyp, timing.index_tokens(hyp), lo, hi, edge)

    def test_anchor_grows_until_it_is_unique_in_the_reference(self):
        ref = 'a b c x a b c y'.split()
        status, at, n = self.anchor(ref, ref, 0, 4, 'start')
        self.assertEqual((status, at, n), ('measured', 0, 4))

    def test_end_anchor_points_at_the_last_token(self):
        ref = 'q w e r t'.split()
        self.assertEqual(self.anchor(ref, ref, 0, 5, 'end')[:2], ('measured', 4))

    def test_repeated_fragment_in_the_hypothesis_is_ambiguous_not_guessed(self):
        ref = 'a b c d'.split()
        hyp = 'a b c d a b c d'.split()
        self.assertEqual(self.anchor(ref, hyp, 0, 4, 'start')[0], 'ambiguous_in_hypothesis')

    def test_identical_phrases_in_the_reference_are_ambiguous(self):
        ref = 'a b c d a b c d'.split()
        self.assertEqual(self.anchor(ref, ref, 0, 4, 'start')[0], 'ambiguous_in_reference')

    def test_error_inside_the_anchor_means_not_found(self):
        ref = 'a b c d'.split()
        self.assertEqual(self.anchor(ref, 'a x c d'.split(), 0, 4, 'start')[0], 'anchor_not_found')


class ScoreTimingTests(unittest.TestCase):
    def test_exact_words_have_zero_error_and_full_coverage(self):
        phrases = make_phrases(6)
        result = run_score(phrases, perfect_words(phrases))
        self.assertEqual(result['start']['all']['max_abs'], 0)
        self.assertEqual(result['end']['all']['max_abs'], 0)
        self.assertEqual((result['start']['all']['n'], result['start']['all']['total']), (6, 6))
        self.assertEqual(result['start']['coverage'], {'measured': 6})
        self.assertEqual((result['del'], result['ins']), (0, 0))

    def test_known_constant_shift_is_median_and_p90(self):
        phrases = make_phrases(30)
        result = run_score(phrases, perfect_words(phrases, shift=lambda t, e: 0.25))
        for edge in ('start', 'end'):
            self.assertAlmostEqual(result[edge]['all']['median_signed'], 0.25)
            self.assertAlmostEqual(result[edge]['all']['p90_abs'], 0.25)
            self.assertAlmostEqual(result['drift'][edge]['slope_ms_per_min'], 0, places=6)
            self.assertEqual(result['drift'][edge]['verdict'], 'within_tolerance')

    def test_known_drift_exceeds_the_tolerance_and_has_a_tight_interval(self):
        phrases = make_phrases(40)
        result = run_score(phrases, perfect_words(phrases, shift=lambda t, e: 0.001 * t))
        d = result['drift']['start']
        self.assertAlmostEqual(d['slope_ms_per_min'], 60, delta=0.5)
        self.assertLess(d['slope_ci_ms_per_min'][0], 60)
        self.assertGreater(d['slope_ci_ms_per_min'][1], 60)
        self.assertEqual(d['verdict'], 'exceeds_tolerance')
        self.assertGreater(d['decile_shift_ms'], 100)

    def test_noisy_errors_give_an_interval_wider_than_the_tolerance_and_no_verdict(self):
        phrases = make_phrases(40)
        rng = random.Random(11)
        noise = {round(p['start'], 3): rng.uniform(-0.4, 0.4) for p in phrases}
        words = perfect_words(phrases, shift=lambda t, e: noise.get(round(t, 3), 0.0) if e == 'start' else 0.0)
        d = run_score(phrases, words, tolerance=50, iterations=300)['drift']['start']
        low, high = d['total_change_ci_ms']
        self.assertGreater(high - low, 2 * d['tolerance_total_ms'])
        self.assertEqual(d['verdict'], 'inconclusive')

    def test_too_few_measured_phrases_give_no_drift_claim(self):
        phrases = make_phrases(6)
        self.assertIsNone(run_score(phrases, perfect_words(phrases))['drift']['start'])

    def test_error_only_after_a_long_pause_is_reported_for_that_pause_bucket(self):
        phrases = make_phrases(12)
        for phrase in phrases[1:]:
            phrase['pause_before'] = 0.2 if phrase['index'] % 2 else 10.0
        late = {p['start'] for p in phrases if p['pause_before'] == 10.0}
        words = perfect_words(phrases, shift=lambda t, e: 0.4 if e == 'start' and t in late else 0.0)
        by_pause = run_score(phrases, words)['start']['by_pause_before']
        self.assertAlmostEqual(by_pause['>=5 s']['median_signed'], 0.4)
        self.assertAlmostEqual(by_pause['<0.45 s']['max_abs'], 0.0)
        self.assertEqual(by_pause['>=5 s']['total'], 5)

    def test_position_groups_split_the_recording_in_thirds_and_report_coverage(self):
        phrases = make_phrases(9)
        groups = run_score(phrases, perfect_words(phrases))['start']['by_position']
        self.assertEqual({k: (v['n'], v['total']) for k, v in groups.items()},
                         {'first_third': (3, 3), 'middle_third': (3, 3), 'last_third': (3, 3)})

    def test_deleted_first_word_is_excluded_with_its_reason_and_the_end_still_counts(self):
        phrases = make_phrases(4)
        result = run_score(phrases, perfect_words(phrases, drop={(2, 0)}))
        self.assertEqual(result['start']['coverage'], {'measured': 3, 'edge_deleted': 1})
        self.assertEqual(result['end']['coverage'], {'measured': 4})
        self.assertEqual(result['del'], 1)

    def test_substituted_edge_word_is_excluded_but_shown_in_the_alignment_based_line(self):
        phrases = make_phrases(3)
        words = perfect_words(phrases)
        words[0]['text'] = ' wrong'
        words[0]['start'] += 0.3
        result = run_score(phrases, words)
        self.assertEqual(result['start']['coverage'], {'measured': 2, 'edge_substituted': 1})
        self.assertEqual(result['start']['all']['n'], 2)
        aligned = result['start']['alignment_based_including_substituted_edges']
        self.assertEqual(aligned['n'], 3)
        self.assertAlmostEqual(aligned['max_abs'], 0.3)

    def test_a_word_that_could_belong_to_two_neighbour_phrases_is_not_measured_for_either(self):
        phrases = [{'index': 0, 'text': 'a x.', 'start': 1.0, 'end': 2.0, 'pause_before': None},
                   {'index': 1, 'text': 'x b.', 'start': 3.0, 'end': 4.0, 'pause_before': 1.0}]
        words = [{'text': ' a', 'start': 1.0, 'end': 1.5}, {'text': ' x', 'start': 1.5, 'end': 2.0},
                 {'text': ' b', 'start': 3.5, 'end': 4.0}]
        result = run_score(phrases, words)
        self.assertEqual(result['start']['coverage'].get('measured', 0), 1)
        rows = result['phrase_rows']
        self.assertEqual((rows[0]['end']['status'], rows[1]['start']['status']), ('anchor_conflict',) * 2)
        self.assertIsNone(rows[1]['start']['error'])

    def test_two_word_fragment_repeated_at_a_handover_is_one_duplicate_run_near_the_cut(self):
        phrases = make_phrases(4, pause=1.0, length=4.0)
        words = perfect_words(phrases)
        pair = [w for w in words if 6.5 < w['start'] < 8.5]
        copies = [{**w, 'start': at, 'end': at + 0.1} for w, at in zip(pair, (8.3, 8.4))]
        result = run_score(phrases, sorted(words + copies, key=lambda w: w['start']))
        b = result['boundaries']
        dup = b['duplicate_runs']
        self.assertEqual((dup['runs'], dup['words'], dup['longest_run']), (1, 2, 2))
        self.assertEqual((b['derived_from_words']['duplicate_runs_near'], b['nominal_grid']['duplicate_runs_near']), (1, 1))
        self.assertEqual(result['ins'], 2)

    def test_insertion_near_a_cut_is_counted_near_and_a_ghost_in_a_pause_is_a_gap_insertion(self):
        phrases = make_phrases(3, pause=10.0)
        ghost = {'text': ' ghost', 'start': 8.0, 'end': 8.3}
        b = run_score(phrases, perfect_words(phrases, extra=[ghost]))['boundaries']
        self.assertEqual(b['gap_insertions'], 1)
        for grid in ('derived_from_words', 'nominal_grid'):
            self.assertEqual((b[grid]['near']['ins'], b[grid]['far']['ins']), (1, 0), grid)

    def test_errors_per_word_are_split_by_distance_to_the_handover_point(self):
        phrases = make_phrases(4, pause=1.0, length=4.0)
        words = perfect_words(phrases, drop={(1, 2)})
        b = run_score(phrases, words)['boundaries']
        for grid in ('derived_from_words', 'nominal_grid'):
            self.assertEqual((b[grid]['near']['del'], b[grid]['far']['del']), (1, 0), grid)
            self.assertGreater(b[grid]['near']['ref_tokens'], 0)
            self.assertGreater(b[grid]['far']['ref_tokens'], 0)
        self.assertEqual(b['derived_from_words']['cuts'], b['nominal_grid']['cuts'])

    def test_gross_error_is_listed_with_phrase_and_time(self):
        phrases = make_phrases(5)
        words = perfect_words(phrases, shift=lambda t, e: 2.0 if e == 'end' and 1.0 < t < 5.0 else 0.0)
        gross = run_score(phrases, words)['gross_errors']
        self.assertGreaterEqual(gross['count'], 1)
        self.assertEqual(gross['worst'][0]['phrase'], 0)
        self.assertAlmostEqual(gross['worst'][0]['error'], 2.0)


class CutsAndRunsTests(unittest.TestCase):
    def test_cut_moves_to_the_next_word_start_within_one_second_else_stays_nominal(self):
        self.assertEqual(timing.selection_cuts([0.5, 8.4, 20.0], 25.0), [8.4, 16.0, 24.0])
        self.assertEqual(timing.selection_cuts([0.5, 9.5], 12.0), [8.0])

    def test_near_any_uses_the_closest_cut(self):
        self.assertTrue(timing.near_any(8.9, [8.0, 16.0], 1.0))
        self.assertFalse(timing.near_any(12.0, [8.0, 16.0], 1.0))
        self.assertFalse(timing.near_any(1.0, [], 1.0))

    def test_duplicate_runs_catch_single_words_and_fragments_but_not_unrelated_insertions(self):
        hyp = [{'token': t} for t in 'a b c b c d x'.split()]
        steps = [('hit', 0, 0), ('hit', 1, 1), ('hit', 2, 2), ('ins', None, 3), ('ins', None, 4), ('hit', 3, 5),
                 ('ins', None, 6)]
        self.assertEqual(timing.duplicate_runs(steps, hyp), [(3, 2)])


class WordHintTests(unittest.TestCase):
    def test_interior_word_error_is_measured_against_hints_inside_an_anchored_phrase(self):
        phrases = make_phrases(4, words_per=4)
        for phrase in phrases:
            step = (phrase['end'] - phrase['start']) / 4
            phrase['words'] = [{'token': t.rstrip('.'), 'hint': phrase['start'] + k * step}
                               for k, t in enumerate(phrase['text'].split())]
        words = perfect_words(phrases, shift=lambda t, e: 0.2 if e == 'start' else 0.0)
        hints = run_score(phrases, words, calibration={'errors': [0.05, -0.05, 0.1], 'clips_skipped': 1})['word_hints']
        self.assertEqual(hints['disagreement']['interior']['n'], 8)
        self.assertAlmostEqual(hints['disagreement']['interior']['median_signed'], 0.2)
        self.assertAlmostEqual(hints['disagreement']['first']['median_signed'], 0.2)
        self.assertFalse(hints['independent_reference'])
        self.assertIn('not recognizer error', hints['note'])
        self.assertEqual(len(hints['largest_disagreements']), 8)
        self.assertEqual(hints['hint_vs_onset_isolated_words']['n'], 3)
        self.assertEqual(hints['first_word_hint_minus_trim_start']['median_signed'], 0.0)

    def test_hint_offsets_map_character_positions_to_words_and_keep_the_first_event(self):
        starts = timing.word_starts('One two three')
        self.assertEqual(starts, [0, 4, 8])
        self.assertEqual(timing.hint_offsets(starts, [[0, 10], [4, 50], [4, 60], [8, 90]]), [10, 50, 90])
        self.assertEqual(timing.hint_offsets(timing.word_starts('One two'), [[0, 10]]), [10, None])

    def test_calibration_ssml_gives_the_character_position_of_every_word(self):
        ssml, starts = timing.calibration_ssml(['ab', 'cd'], 600)
        self.assertEqual(ssml, '<speak>ab<break time="600ms"/>cd</speak>')
        self.assertEqual([ssml[s:s + 2] for s in starts], ['ab', 'cd'])

    def test_calibration_compares_hints_with_the_amplitude_onset_of_isolated_words(self):
        rate = 1000
        clip = array.array('h', [0] * 100 + [900] * 200 + [0] * 300 + [900] * 200 + [0] * 100)
        errors = timing.calibration_errors(clip, rate, [[7, 90], [40, 620]], [7, 40], 0.1)
        self.assertEqual([round(e, 3) for e in errors], [-0.01, 0.02])
        self.assertIsNone(timing.calibration_errors(clip, rate, [[7, 90]], [7, 40], 0.1))
        self.assertIsNone(timing.calibration_errors(clip, rate, [[7, 90], [40, 620]], [7, 40, 60], 0.1))


    def test_calibration_check_gives_the_reason_for_an_excluded_clip(self):
        rate = 1000
        clip = array.array('h', [0] * 100 + [900] * 600 + [0] * 100)
        self.assertEqual(timing.calibration_check(clip, rate, [[7, 90], [40, 300]], [7, 40], 0.1),
                         {'errors': None, 'reason': '1 voiced spans for 2 words'})
        self.assertEqual(timing.calibration_check(clip, rate, [[7, 90]], [7, 40], 0.1)['reason'],
                         'the synthesizer gave no hint for a word')

    def test_calibration_selection_lists_used_and_excluded_clips_from_saved_helper_output(self):
        import tempfile
        shipped = timing.load_spec()
        shipped['control'].update(calibration_clips=2, calibration_words=2)
        plan = timing.calibration_plan(shipped, 'en-control')
        rate = 1000
        good = array.array('h', [0] * 100 + [900] * 200 + [0] * 300 + [900] * 200 + [0] * 100)
        merged = array.array('h', [900] * 600)
        with tempfile.TemporaryDirectory() as tmp:
            work = pathlib.Path(tmp) / 'en-control' / 'hints'
            work.mkdir(parents=True)
            clips = []
            for k, (samples, offsets) in enumerate(((good, (90, 700)), (merged, (0, 300)))):
                floats = array.array('f', (x / 32767 for x in samples))
                (work / f'clip-{k:03d}.f32').write_bytes(floats.tobytes())
                clips.append({'file': f'clip-{k:03d}.f32', 'marker_events': 0,
                              'range_events': [[plan[k][1][0], offsets[0]], [plan[k][1][1], offsets[1]]]})
            (work / 'hints.json').write_text(json.dumps({'sample_rate': rate, 'clips': clips}))
            selection = timing.calibration_selection(shipped, 'en-control', tmp)
            self.assertIsNone(timing.calibration_selection(shipped, 'ru-control', tmp))
        self.assertEqual((selection['clips'], selection['used'], selection['words_used']), (2, 1, 2))
        self.assertEqual(selection['excluded'], [{'clip': 1, 'reason': '1 voiced spans for 2 words'}])
        self.assertEqual(selection['large_disagreements'], [])


class RepeatTests(unittest.TestCase):
    def test_same_clip_after_different_pauses_reports_the_error_per_pause(self):
        phrases = [{'index': i, 'text': 'one two three.', 'start': 1.0 + 20 * i, 'end': 3.0 + 20 * i,
                    'pause_before': None if i == 0 else (0.2 if i % 2 else 10.0)} for i in range(6)]
        words = []
        for p in phrases:
            late = 0.0 if p['pause_before'] in (None, 0.2) else -0.3
            for k, t in enumerate(('one', 'two', 'three')):
                words.append({'text': t, 'start': p['start'] + late + k * 0.6, 'end': p['start'] + late + k * 0.6 + 0.5})
        by = timing.score_repeat(phrases, words, 120.0)['by_pause']
        self.assertAlmostEqual(by['0.2 s']['start']['median_signed'], 0.0)
        self.assertAlmostEqual(by['10 s']['start']['median_signed'], -0.3)
        self.assertEqual(by['10 s']['total'], 2)


class DuplicateRunTests(unittest.TestCase):
    def steps_for(self, hyp_tokens, matched):
        """steps for a reference that equals the tokens at the `matched` hyp positions; others are inserted."""
        out, i = [], 0
        for j in range(len(hyp_tokens)):
            if j in matched:
                out.append(('hit', i, j))
                i += 1
            else:
                out.append(('ins', None, j))
        return out

    def test_triple_repeat_of_a_two_word_reference_is_found_inside_the_insertion_run(self):
        hyp = [{'token': t} for t in 'a b a b a b'.split()]
        runs = timing.duplicate_runs(self.steps_for(hyp, {0, 1}), hyp)
        self.assertEqual(runs, [(2, 4)])

    def test_a_run_that_is_not_a_copy_of_its_neighbours_is_not_reported(self):
        hyp = [{'token': t} for t in 'a b x y'.split()]
        self.assertEqual(timing.duplicate_runs(self.steps_for(hyp, {0, 1}), hyp), [])


class DriftBlockTests(unittest.TestCase):
    def test_needs_enough_blocks_and_reports_the_resampling_unit(self):
        points = [(float(t), 0.0) for t in range(0, 300, 5)]
        self.assertIsNone(timing.drift_summary(points, 300, 50, 20, block_seconds=200))
        d = timing.drift_summary(points, 300, 50, 20, block_seconds=60)
        self.assertEqual(d['resampling'], 'blocks of 60 s (5 blocks)')
        self.assertEqual(d['verdict'], 'within_tolerance')

    def test_neighbouring_points_move_together_in_the_resample(self):
        points = [(float(t), float(t // 60)) for t in range(0, 600, 10)]
        d = timing.drift_summary(points, 600, 50, 200, block_seconds=60)
        self.assertGreater(d['slope_ci_ms_per_min'][1] - d['slope_ci_ms_per_min'][0], 0)
        self.assertTrue(all(p[1] == p[0] // 60 for p in points))


class CacheTests(unittest.TestCase):
    def test_old_cache_layout_is_refused_with_a_regenerate_hint(self):
        self.assertIn('--regenerate', timing.schema_problem({'schema_version': 1, 'phrases': []}, 'ru'))
        self.assertIn('--regenerate', timing.schema_problem({'schema_version': 2}, 'ru'))
        self.assertIsNone(timing.schema_problem({'schema_version': 2, 'track_spec_sha256': 'x'}, 'ru'))

    def test_rescoring_takes_the_code_state_from_the_saved_run_not_from_the_checkout(self):
        saved = {'sha': 'old', 'dirty': False}
        current = {'sha': 'new', 'dirty': True}
        self.assertEqual(timing.resolve_code([{'code': saved}, {'code': saved}], current), (saved, []))
        self.assertEqual(timing.resolve_code([], current), (current, []))
        self.assertEqual(timing.resolve_code([{'code': saved}, {'code': current}], current)[0], None)
        self.assertEqual(timing.resolve_code([{}], current)[0], None)


class PercentileTests(unittest.TestCase):
    def test_p90_is_nearest_rank(self):
        self.assertEqual(timing.percentile(list(range(1, 11)), 0.9), 9)

    def test_ols_slope(self):
        self.assertAlmostEqual(timing.ols_slope([(0, 1), (1, 3), (2, 5)]), 2.0)


class GenerationTests(unittest.TestCase):
    VOCAB = {'subjects': ['The engineers', 'Both managers'], 'verbs': ['checked', 'moved'],
             'adjectives': ['new', 'old'], 'nouns': ['reports', 'files'],
             'times': ['on Monday', 'this week'], 'connectors': [', and then', ', but']}

    def test_phrase_stream_is_deterministic_unique_and_covers_all_kinds(self):
        def take():
            stream = timing.phrase_stream(self.VOCAB, random.Random('x'), ['S', 'M', 'L', 'XL'])
            return [next(stream) for _ in range(40)]
        first = take()
        self.assertEqual(first, take())
        self.assertEqual(len({text for _, text in first}), 40)
        self.assertEqual({kind for kind, _ in first}, {'S', 'M', 'L', 'XL'})

    def test_layout_puts_each_phrase_after_its_exact_pause(self):
        starts = timing.layout([16000, 8000, 4000], [2.0, 0.5], 16000, 1.0)
        self.assertEqual(starts, [16000, 16000 + 16000 + 32000, 16000 + 16000 + 32000 + 8000 + 8000])

    def test_place_writes_clips_at_their_samples_and_leaves_digital_zero_elsewhere(self):
        track = timing.place([array.array('h', [5] * 3), array.array('h', [-7] * 2)], [2, 8], 12)
        self.assertEqual(list(track), [0, 0, 5, 5, 5, 0, 0, 0, -7, -7, 0, 0])

    def test_pause_cycle_uses_every_pause_evenly(self):
        stream = timing.cycle(random.Random(1), [0.2, 1.0, 10.0])
        taken = [next(stream) for _ in range(9)]
        self.assertEqual({v: taken.count(v) for v in set(taken)}, {0.2: 3, 1.0: 3, 10.0: 3})

    def test_shipped_spec_has_independent_tracks_and_phrases_without_letter_yo(self):
        shipped = timing.load_spec()
        self.assertEqual(timing.track_names(shipped),
                         ['ru', 'en', 'ru-b', 'en-b', 'en-control', 'ru-control', 'en-repeat', 'ru-repeat'])
        self.assertEqual(timing.vocab_of(shipped, 'ru-b')['voice'], 'Milena')
        for language in ('ru', 'en'):
            stream = timing.phrase_stream(timing.vocab_of(shipped, language), random.Random(language), shipped['kinds'])
            texts = [next(stream)[1] for _ in range(60)]
            self.assertFalse(any('ё' in t for t in texts))
        a, b = (timing.phrase_stream(timing.vocab_of(shipped, n), random.Random(f"{shipped['seed']}:{n}"),
                                     shipped['kinds']) for n in ('ru', 'ru-b'))
        self.assertNotEqual([next(a) for _ in range(5)], [next(b) for _ in range(5)])

    def test_track_hash_changes_only_with_what_defines_the_track(self):
        shipped = timing.load_spec()
        before = timing.track_hash(shipped, 'ru')
        shipped['repeat']['repetitions'] += 1
        self.assertEqual(timing.track_hash(shipped, 'ru'), before)
        self.assertNotEqual(timing.track_hash(shipped, 'ru-repeat'), timing.track_hash(timing.load_spec(), 'ru-repeat'))
        shipped['minutes'] = 5
        self.assertNotEqual(timing.track_hash(shipped, 'ru'), before)

    def test_trim_bounds_use_the_two_percent_rule(self):
        clip = array.array('h', [0, 10, 0, 1000, -1000, 15, 0])
        self.assertEqual(timing.trim_bounds(clip), (3, 5))


class ProvenanceTests(unittest.TestCase):
    def test_saved_output_is_refused_when_audio_truth_spec_or_mode_changed(self):
        truth = {'audio_sha256': 'a'}
        good = {'audio_sha256': 'a', 'truth_sha256': 't', 'track_spec_sha256': 's', 'mode': 'file'}
        self.assertEqual(timing.run_meta_problems(good, truth, 't', 's', 'file'), [])
        for bad in ({'audio_sha256': 'b'}, {'truth_sha256': 'x'}, {'track_spec_sha256': 'x'}, {'mode': 'meeting'}):
            self.assertEqual(len(timing.run_meta_problems({**good, **bad}, truth, 't', 's', 'file')), 1, bad)
        self.assertEqual(len(timing.run_meta_problems(None, truth, 't', 's', 'file')), 1)

    def result(self, binary, revision, preset):
        return {'provenance': {'binary_sha256': binary, 'models': {
            'asr': {'name': 'p', 'revision': revision}, 'diarization': {'name': 'n', 'revision': 'r', 'preset': preset}}}}

    def test_results_of_different_builds_or_model_revisions_are_refused_but_presets_may_differ(self):
        ok = {'a': self.result('b1', 'm1', 'fast128'), 'b': self.result('b1', 'm1', 'fast32')}
        self.assertEqual(timing.build_problems(ok), [])
        self.assertEqual(len(timing.build_problems({**ok, 'c': self.result('b2', 'm1', 'fast32')})), 1)
        self.assertEqual(len(timing.build_problems({**ok, 'c': self.result('b1', 'm2', 'fast32')})), 1)
        self.assertEqual(len(timing.build_problems({'a': self.result(None, 'm1', 'fast32')})), 1)


class RenderTests(unittest.TestCase):
    def test_text_report_shows_coverage_provenance_and_the_reference_kind(self):
        phrases = make_phrases(24)
        result = run_score(phrases, perfect_words(phrases))
        result['duration'] = 80.0
        result['provenance'] = {'binary_sha256': 'abcdef1234567', 'audio_sha256': 'a' * 64, 'truth_sha256': 'b' * 64,
                                'diarization_preset': 'fast128'}
        report = {'seed': 1, 'failures': [], 'results': {'en-file': result}}
        text = timing.render_text(report)
        for needle in ('SYNTHETIC', 'trim boundary', 'en-file', 'preset fast128', 'position=first_third', 'pause_before=',
                       'measured/total', 'excluded:', 'bootstrap', 'DIAGNOSTIC ONLY', 'nominal grid', 'not pooled', 'not independent'):
            self.assertIn(needle, text)
        json.dumps(result)


if __name__ == '__main__':
    unittest.main()
