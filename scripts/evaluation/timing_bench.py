#!/usr/bin/env python3
"""Timestamp accuracy on long synthetic recordings (macOS `say` phrases at known offsets).

Tracks (every one has its own audio and truth file):
  long     30 min of phrases after pauses of 0.2-10 s. Reference: the voiced-span edges of each clip,
           found by a 2% amplitude threshold (a trim boundary, not an independent annotation).
  control  ~60 phrases rendered by AVSpeechSynthesizer with word hints (see synth_word_hints.swift)
           for words inside a phrase, plus a calibration of how exact those hints are.
  repeat   one clip repeated after pauses of 0.2, 2 and 10 s: the same audio, only the pause differs.
Recognizer words are matched to the reference by unique n-gram anchors, never by index.
Synthetic data only: it says nothing about timestamps of real speech."""
import argparse
import array
import bisect
import json
import math
import os
from pathlib import Path
import random
import statistics
import subprocess
import sys
import tempfile
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
import corpus  # noqa: E402
import score  # noqa: E402
import synthetic_bench as bench  # noqa: E402

HERE = Path(__file__).resolve().parent
SPEC_PATH = HERE / 'corpus' / 'timing-spec.json'
HELPER_SOURCE = HERE / 'synth_word_hints.swift'
DEFAULT_OUT = Path(os.environ.get('DICT_BENCH_DIR') or bench.DEFAULT_OUT) / 'timing'
REFERENCE_KIND = 'trim boundary of the clip at a 2% amplitude threshold'
BANNER = ('SYNTHETIC timing benchmark: macOS "say" and AVSpeechSynthesizer phrases at known offsets. '
          'The reference of a phrase edge is the trim boundary of its clip (2% amplitude threshold), not an '
          'independent annotation; word times inside a phrase exist only in the control track and are '
          'synthesizer hints; their error was measured only on isolated words against the amplitude onset, '
          'not inside connected speech. Not evidence of timestamp quality on real speech.')
SCORER_VERSION = 2
CHUNK_SECONDS = 8.0
SELECTION_LOOKAHEAD = 1.0
BOUNDARY_NEAR_SECONDS = 1.0
GROSS_ERROR_SECONDS = 1.5
ANCHOR_MIN_TOKENS = 3
PAUSE_BUCKETS = [(0.45, '<0.45 s'), (1.5, '0.45-1.5 s'), (5.0, '1.5-5 s'), (math.inf, '>=5 s')]
MODES = ('file', 'meeting')
POSITIONS = ('first_third', 'middle_third', 'last_third')


def load_spec(path=SPEC_PATH):
    return json.loads(Path(path).read_text(encoding='utf-8'))


def vocab_of(spec, name):
    entry = spec['recordings'][name]
    return {**spec['recordings'][entry['same_as']], **entry} if 'same_as' in entry else entry


def base_language(name):
    return name.split('-')[0]


def track_names(spec):
    languages = sorted({base_language(n) for n in spec['recordings']})
    return (list(spec['recordings']) + [f'{lang}-control' for lang in languages]
            + [f'{lang}-repeat' for lang in languages])


def track_kind(name):
    return name.rsplit('-', 1)[1] if name.endswith(('-control', '-repeat')) else 'long'


def track_spec(spec, name):
    """The part of the spec that defines one track; its hash decides whether saved audio is current."""
    kind = track_kind(name)
    language = base_language(name)
    own = vocab_of(spec, name if kind == 'long' else language)
    shared = {k: spec[k] for k in ('seed', 'sample_rate', 'lead_seconds', 'tail_seconds', 'pause_seconds', 'kinds')}
    extra = {'long': {'minutes': spec['minutes']}, 'control': spec['control'], 'repeat': spec['repeat']}[kind]
    return {'track': name, 'kind': kind, 'vocabulary': own, **shared, **extra}


def track_hash(spec, name):
    return bench.spec_sha256(track_spec(spec, name))



def _clause(vocab, rng, capital):
    subject = rng.choice(vocab['subjects'])
    if not capital:
        subject = subject[0].lower() + subject[1:]
    obj = f"{rng.choice(vocab['adjectives'])} {rng.choice(vocab['nouns'])}"
    return f"{subject} {rng.choice(vocab['verbs'])} {obj}"


def make_phrase(vocab, rng, kind):
    """S: one clause. M: plus time. L: two clauses. XL: three clauses."""
    text = _clause(vocab, rng, True)
    if kind in ('M', 'L', 'XL'):
        text += f" {rng.choice(vocab['times'])}"
    if kind in ('L', 'XL'):
        text += f"{rng.choice(vocab['connectors'])} {_clause(vocab, rng, False)}"
    if kind == 'XL':
        text += f"{rng.choice(vocab['connectors'])} {_clause(vocab, rng, False)} {rng.choice(vocab['times'])}"
    return text + '.'


def cycle(rng, values):
    """Endless stream of shuffled passes over values: every value appears evenly."""
    while True:
        batch = list(values)
        rng.shuffle(batch)
        yield from batch


def phrase_stream(vocab, rng, kinds):
    seen = set()
    for kind in cycle(rng, kinds):
        text = make_phrase(vocab, rng, kind)
        if text not in seen:
            seen.add(text)
            yield kind, text


def layout(durations_samples, pauses, rate, lead):
    """Start sample of every phrase: first after `lead` seconds, the rest after its pause."""
    starts, cursor = [], int(round(lead * rate))
    for index, length in enumerate(durations_samples):
        if index:
            cursor += int(round(pauses[index - 1] * rate))
        starts.append(cursor)
        cursor += length
    return starts


def place(clips, starts, total_samples):
    track = array.array('h', bytes(2 * total_samples))
    for clip, start in zip(clips, starts):
        track[start:start + len(clip)] = clip
    return track


def write_track(spec, name, out_dir, rate, clips, gaps, texts, kinds, extra_words=None, extra=None):
    """Place clips after their pauses, write audio and truth. `gaps[0]` is None."""
    starts = layout([len(c) for c in clips], gaps[1:], rate, spec['lead_seconds'])
    total = starts[-1] + len(clips[-1]) + int(round(spec['tail_seconds'] * rate))
    directory = Path(out_dir) / name
    directory.mkdir(parents=True, exist_ok=True)
    audio_path = directory / 'audio.wav'
    bench.write_wav(audio_path, place(clips, starts, total), rate)
    phrases = [{'index': i, 'text': texts[i], 'kind': kinds[i], 'start': starts[i] / rate,
                'end': (starts[i] + len(clips[i])) / rate, 'pause_before': gaps[i]}
               for i in range(len(clips))]
    for phrase, words in zip(phrases, extra_words or [None] * len(phrases)):
        if words is not None:
            phrase['words'] = words
    truth = {'schema_version': 2, 'track': name, 'type': track_kind(name), 'language': base_language(name),
             'track_spec_sha256': track_hash(spec, name), 'sample_rate': rate, 'duration': total / rate,
             'reference_kind': REFERENCE_KIND, 'audio_sha256': corpus.sha256_file(audio_path),
             'banner': BANNER, 'phrases': phrases, **(extra or {})}
    (directory / 'truth.json').write_text(json.dumps(truth, ensure_ascii=False, indent=1) + '\n',
                                          encoding='utf-8')
    return truth


def generate_long(spec, name, out_dir, progress=True):
    """Render phrases one by one until the target length."""
    rate = spec['sample_rate']
    vocab = vocab_of(spec, name)
    rng = random.Random(f"{spec['seed']}:{name}")
    pauses = cycle(random.Random(f"{spec['seed']}:{name}:pause"), spec['pause_seconds'])
    target = spec['minutes'] * 60
    profile = {'voice': vocab['voice'], 'rate': vocab['rate']}
    clips, texts, kinds, gaps, elapsed = [], [], [], [], spec['lead_seconds']
    with tempfile.TemporaryDirectory() as workdir:
        for kind, text in phrase_stream(vocab, rng, spec['kinds']):
            if elapsed >= target:
                break
            clip = bench.render_utterance(profile, text, rate, workdir)
            gap = next(pauses) if clips else None
            clips.append(clip)
            texts.append(text)
            kinds.append(kind)
            gaps.append(gap)
            elapsed += len(clip) / rate + (gap or 0)
            if progress and len(clips) % 25 == 0:
                print(f'{name}: {len(clips)} phrases, {elapsed / 60:.1f} min', flush=True)
    return write_track(spec, name, out_dir, rate, clips, gaps, texts, kinds)


def generate_repeat(spec, name, out_dir):
    """One clip, repeated after each pause of the spec several times, in a shuffled order."""
    language = base_language(name)
    rate, config = spec['sample_rate'], spec['repeat']
    vocab = vocab_of(spec, language)
    rng = random.Random(f"{spec['seed']}:{name}")
    text = next(t for k, t in phrase_stream(vocab, rng, [config['kind']]))
    with tempfile.TemporaryDirectory() as workdir:
        clip = bench.render_utterance({'voice': vocab['voice'], 'rate': vocab['rate']}, text, rate, workdir)
    pauses = [p for p in config['pauses'] for _ in range(config['repetitions'])]
    random.Random(f"{spec['seed']}:{name}:order").shuffle(pauses)
    gaps = [None] + pauses
    count = len(gaps)
    return write_track(spec, name, out_dir, rate, [clip] * count, gaps, [text] * count, [config['kind']] * count)


def build_helper(out_dir):
    """Compile synth_word_hints.swift once into the cache; returns the executable path."""
    binary = Path(out_dir) / 'bin' / 'synth_word_hints'
    source_mark = binary.with_suffix('.sha')
    digest = corpus.sha256_file(HELPER_SOURCE)
    if binary.is_file() and source_mark.is_file() and source_mark.read_text() == digest:
        return binary
    binary.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(['swiftc', '-O', str(HELPER_SOURCE), '-o', str(binary)], check=True)
    source_mark.write_text(digest)
    return binary


def float_clip(path):
    raw = array.array('f')
    raw.frombytes(Path(path).read_bytes())
    return array.array('h', (max(-32768, min(32767, int(round(x * 32767)))) for x in raw))


def trim_bounds(samples):
    """First and last-exclusive voiced sample under the 2% threshold (same rule as trim_silence)."""
    peak = max((abs(x) for x in samples), default=0)
    floor = max(1, int(peak * bench.SILENCE_FLOOR))
    first = next(i for i, x in enumerate(samples) if abs(x) > floor)
    last = len(samples) - next(i for i, x in enumerate(reversed(samples)) if abs(x) > floor)
    return first, last


def word_starts(text):
    positions, cursor = [], 0
    for word in text.split(' '):
        positions.append(cursor)
        cursor += len(word) + 1
    return positions


def hint_offsets(starts, events):
    """Sample offset of every word (by the character position where it starts): the first event at
    that position; None if the synthesizer reported none."""
    found = {}
    for location, offset in events:
        found.setdefault(location, offset)
    return [found.get(start) for start in starts]


def calibration_ssml(words, pause_ms):
    """Isolated words with a hard pause between them, and the character position of every word."""
    ssml = '<speak>' + f'<break time="{pause_ms}ms"/>'.join(words) + '</speak>'
    starts, cursor = [], 0
    for word in words:
        cursor = ssml.index(word, cursor)
        starts.append(cursor)
        cursor += len(word)
    return ssml, starts


def calibration_check(samples, rate, events, starts, min_pause):
    """hint minus amplitude onset for isolated words (there the onset is unambiguous). `errors` is None,
    with the reason, when the clip does not split into one voiced span per word or a hint is missing."""
    spans = bench.speech_spans(samples, int(round(min_pause * rate)))
    offsets = hint_offsets(starts, events)
    if any(o is None for o in offsets):
        return {'errors': None, 'reason': 'the synthesizer gave no hint for a word'}
    if len(spans) != len(starts):
        return {'errors': None, 'reason': f'{len(spans)} voiced spans for {len(starts)} words'}
    return {'errors': [(o - s[0]) / rate for o, s in zip(offsets, spans)], 'reason': None}


def calibration_errors(samples, rate, events, starts, min_pause):
    return calibration_check(samples, rate, events, starts, min_pause)['errors']


def calibration_plan(spec, name):
    """Isolated-word clips of a control track: (ssml, word start positions, words)."""
    config, vocab = spec['control'], vocab_of(spec, base_language(name))
    pick = random.Random(f"{spec['seed']}:{name}:calibration")
    plan = []
    for _ in range(config['calibration_clips']):
        words = pick.sample(vocab['nouns'], config['calibration_words'])
        ssml, starts = calibration_ssml(words, config['calibration_pause_ms'])
        plan.append((ssml, starts, words))
    return plan


def calibration_selection(spec, name, out_dir, outlier_seconds=0.2):
    """Which calibration clips were used and why the others were not, from the saved helper output.
    None when the helper output is not in the cache."""
    work = Path(out_dir) / name / 'hints'
    if not (work / 'hints.json').is_file():
        return None
    hints = json.loads((work / 'hints.json').read_text(encoding='utf-8'))
    plan = calibration_plan(spec, name)
    offset = len(hints['clips']) - len(plan)
    used, excluded, outliers = 0, [], []
    for k, (_, starts, words) in enumerate(plan):
        clip = hints['clips'][offset + k]
        check = calibration_check(float_clip(work / clip['file']), int(hints['sample_rate']),
                                  clip['range_events'], starts, spec['control']['min_pause_seconds'])
        if check['errors'] is None:
            excluded.append({'clip': k, 'reason': check['reason']})
            continue
        used += 1
        outliers += [{'clip': k, 'word': w, 'disagreement': round(e, 3)}
                     for w, e in zip(words, check['errors']) if abs(e) > outlier_seconds]
    return {'clips': len(plan), 'used': used, 'excluded': excluded, 'words_used': used * len(plan[0][1]),
            'disagreements_above_seconds': outlier_seconds, 'large_disagreements': outliers}


def generate_control(spec, name, out_dir):
    language = base_language(name)
    rate, config = spec['sample_rate'], spec['control']
    vocab = vocab_of(spec, language)
    rng = random.Random(f"{spec['seed']}:{name}")
    stream = phrase_stream(vocab, rng, spec['kinds'])
    phrases = [next(stream) for _ in range(config['phrases'])]
    calibration = calibration_plan(spec, name)
    texts = [t for _, t in phrases] + [ssml for ssml, _, _ in calibration]
    helper = build_helper(out_dir)
    work = Path(out_dir) / name / 'hints'
    work.mkdir(parents=True, exist_ok=True)
    (work / 'texts.json').write_text(json.dumps(texts, ensure_ascii=False), encoding='utf-8')
    subprocess.run([str(helper), vocab['voice'], str(work / 'texts.json'), str(work)], check=True)
    hints = json.loads((work / 'hints.json').read_text(encoding='utf-8'))
    source_rate = int(hints['sample_rate'])
    clips, words, kinds, errors, skipped = [], [], [], [], 0
    markers = sum(c['marker_events'] for c in hints['clips'])
    for index, (kind, text) in enumerate(phrases):
        samples = float_clip(work / hints['clips'][index]['file'])
        first, last = trim_bounds(samples)
        clips.append(samples[first:last])
        kinds.append(kind)
        offsets = hint_offsets(word_starts(text), hints['clips'][index]['range_events'])
        words.append([None if o is None else o - first for o in offsets])
    for k, (_, starts, _) in enumerate(calibration):
        clip = hints['clips'][len(phrases) + k]
        result = calibration_errors(float_clip(work / clip['file']), source_rate, clip['range_events'], starts,
                                    config['min_pause_seconds'])
        if result is None:
            skipped += 1
        else:
            errors += result
    pauses = cycle(random.Random(f"{spec['seed']}:{name}:pause"), spec['pause_seconds'])
    gaps = [None] + [next(pauses) for _ in clips[1:]]
    starts = layout([len(c) for c in clips], gaps[1:], source_rate, spec['lead_seconds'])
    word_rows = []
    for text, start, offsets in zip([t for _, t in phrases], starts, words):
        tokens = [score.normalize(w) for w in text.split(' ')]
        word_rows.append([{'token': t[0], 'hint': None if o is None else (start + o) / source_rate}
                          for t, o in zip(tokens, offsets) if len(t) == 1])
    extra = {'hint_source': 'AVSpeechSynthesizer willSpeakRangeOfSpeechString, stamped with produced samples',
             'marker_callback_events': markers, 'voice': vocab['voice'],
             'hint_calibration': {'words': len(errors), 'clips_skipped': skipped, 'errors': errors}}
    return write_track(spec, name, out_dir, source_rate, clips, gaps, [t for _, t in phrases], kinds,
                       extra_words=word_rows, extra=extra)


def generate_track(spec, name, out_dir, progress=True):
    kind = track_kind(name)
    if kind == 'long':
        return generate_long(spec, name, out_dir, progress)
    return (generate_control if kind == 'control' else generate_repeat)(spec, name, out_dir)



def hypothesis_tokens(words):
    """Normalized tokens of recognizer words with times; a word that normalizes to several tokens
    (for example with a hyphen) shares its span equally, and a punctuation-only word disappears."""
    tokens = []
    for word in words:
        parts = score.normalize(word['text'])
        if not parts:
            continue
        step = (word['end'] - word['start']) / len(parts)
        for k, part in enumerate(parts):
            tokens.append({'token': part, 'start': word['start'] + k * step,
                           'end': word['start'] + (k + 1) * step})
    return tokens


def reference_tokens(phrases):
    tokens, owners, ranges = [], [], []
    for phrase in phrases:
        parts = score.normalize(phrase['text'])
        ranges.append((len(tokens), len(tokens) + len(parts)))
        tokens += parts
        owners += [phrase['index']] * len(parts)
    return tokens, owners, ranges


def index_tokens(tokens):
    index = {}
    for position, token in enumerate(tokens):
        index.setdefault(token, []).append(position)
    return index


def occurrences(tokens, index, pattern):
    return [p for p in index.get(pattern[0], ()) if tokens[p:p + len(pattern)] == pattern]


def edge_anchor(ref, ref_index, hyp, hyp_index, lo, hi, edge):
    """Shortest n-gram (at least 3 tokens) that starts (or ends) the phrase and occurs once in the
    reference; it must also occur once in the hypothesis. Returns (status, hyp token index, n)."""
    length = hi - lo
    for n in range(min(ANCHOR_MIN_TOKENS, length), length + 1):
        pattern = ref[lo:lo + n] if edge == 'start' else ref[hi - n:hi]
        if len(occurrences(ref, ref_index, pattern)) == 1:
            break
    else:
        return 'ambiguous_in_reference', None, None
    found = occurrences(hyp, hyp_index, pattern)
    if not found:
        return 'anchor_not_found', None, n
    if len(found) > 1:
        return 'ambiguous_in_hypothesis', None, n
    return 'measured', found[0] + (0 if edge == 'start' else n - 1), n


def percentile(values, share):
    ordered = sorted(values)
    return ordered[max(0, math.ceil(share * len(ordered)) - 1)]


def stats(errors):
    """Signed error in seconds, late is positive; spread by absolute error."""
    if not errors:
        return {'n': 0}
    absolute = [abs(e) for e in errors]
    return {'n': len(errors), 'median_signed': statistics.median(errors),
            'median_abs': statistics.median(absolute), 'p90_abs': percentile(absolute, 0.9),
            'max_abs': max(absolute)}


def ols_slope(points):
    xs, ys = [p[0] for p in points], [p[1] for p in points]
    mean_x, mean_y = sum(xs) / len(xs), sum(ys) / len(ys)
    spread = sum((x - mean_x) ** 2 for x in xs)
    return sum((x - mean_x) * (y - mean_y) for x, y in points) / spread if spread else 0.0


def decile_shift(points):
    ordered = sorted(points)
    tenth = max(1, len(ordered) // 10)
    return (statistics.median(e for _, e in ordered[-tenth:]) - statistics.median(e for _, e in ordered[:tenth]))


def drift_summary(points, duration, tolerance_ms_per_30min, iterations, block_seconds=60.0, seed=1):
    """OLS slope (a linear drift model) and last-minus-first-decile shift with percentile bootstrap
    intervals. The bootstrap resamples blocks of `block_seconds` of the recording, so neighbouring
    phrases that share a window stay together. The verdict compares the interval of the total change
    over the recording with the tolerance. One track only: no pooled verdict."""
    blocks = {}
    for point in points:
        blocks.setdefault(int(point[0] // block_seconds), []).append(point)
    if len(points) < 20 or len(blocks) < 5:
        return None
    rng = random.Random(seed)
    keys = sorted(blocks)
    slopes, shifts = [], []
    for _ in range(iterations):
        sample = [p for _ in keys for p in blocks[keys[rng.randrange(len(keys))]]]
        slopes.append(ols_slope(sample))
        shifts.append(decile_shift(sample))
    slopes.sort()
    shifts.sort()
    low, high = int(0.025 * iterations), min(iterations - 1, int(0.975 * iterations))
    per_min = 60000
    tolerance = tolerance_ms_per_30min * duration / 1800
    total = [slopes[low] * duration * 1000, slopes[high] * duration * 1000]
    if total[0] >= -tolerance and total[1] <= tolerance:
        verdict = 'within_tolerance'
    elif total[0] > tolerance or total[1] < -tolerance:
        verdict = 'exceeds_tolerance'
    else:
        verdict = 'inconclusive'
    return {'n': len(points), 'slope_ms_per_min': ols_slope(points) * per_min,
            'slope_ci_ms_per_min': [slopes[low] * per_min, slopes[high] * per_min],
            'total_change_ci_ms': total, 'decile_shift_ms': decile_shift(points) * 1000,
            'decile_shift_ci_ms': [shifts[low] * 1000, shifts[high] * 1000],
            'tolerance_total_ms': tolerance, 'verdict': verdict, 'bootstrap': iterations,
            'resampling': f'blocks of {block_seconds:g} s ({len(keys)} blocks)'}


def pause_bucket(pause):
    for upper, label in PAUSE_BUCKETS:
        if pause < upper:
            return label


def position(start, duration):
    return POSITIONS[min(2, int(3 * start / duration))]


def selection_cuts(hyp_starts, duration, chunk=CHUNK_SECONDS):
    """Where recognition windows hand over, derived from WordBoundarySelector: window k keeps words up to
    `upper`, the start of the first word at or after the nominal end (but at most 1 s later), or the
    nominal end itself when there is none. hyp_starts must be sorted."""
    cuts, k = [], 1
    while k * chunk < duration:
        nominal = k * chunk
        at = bisect.bisect_left(hyp_starts, nominal)
        found = at < len(hyp_starts) and hyp_starts[at] <= nominal + SELECTION_LOOKAHEAD
        cuts.append(hyp_starts[at] if found else nominal)
        k += 1
    return cuts


def near_any(moment, cuts, near):
    at = bisect.bisect_left(cuts, moment)
    return any(0 <= i < len(cuts) and abs(moment - cuts[i]) <= near for i in (at - 1, at))


def duplicate_runs(steps, hyp):
    """Runs of inserted hypothesis words that repeat the words just before or just after the run: the
    run is that unit once or several times (`a b` then inserted `a b a b`), for every unit size that
    divides the run length. Returns (first hyp index, length). Repeats that are not whole copies of
    a neighbouring unit are not detected."""
    runs, k = [], 0
    while k < len(steps):
        if steps[k][0] != 'ins':
            k += 1
            continue
        end = k
        while end < len(steps) and steps[end][0] == 'ins':
            end += 1
        first, last = steps[k][2], steps[end - 1][2]
        size = last - first + 1
        run = [h['token'] for h in hyp[first:last + 1]]
        for unit in (u for u in range(1, size + 1) if size % u == 0):
            before = [h['token'] for h in hyp[max(0, first - unit):first]]
            after = [h['token'] for h in hyp[last + 1:last + 1 + unit]]
            if run == before * (size // unit) or run == after * (size // unit):
                runs.append((first, size))
                break
        k = end
    return runs


def locate_phrase(starts, ends, moment, margin=0.5):
    """Index of the phrase whose span (with margin) contains the moment, or None."""
    k = bisect.bisect_right(starts, moment + margin) - 1
    if k >= 0 and moment - margin <= ends[k]:
        return k
    return None


def edge_row(edge, lo, hi, state, expected):
    """Status and error of one phrase edge. Only unique-anchor matches give an error; the alignment
    based `aligned_error` (hit or substituted edge word) is kept only to show the effect of the exclusion."""
    ref, ref_index, hyp, hyp_tokens, hyp_index, ref_op, ref_hyp = state
    if lo == hi:
        return {'status': 'empty', 'error': None, 'aligned_error': None, 'hyp_index': None}
    ref_i = lo if edge == 'start' else hi - 1
    status, at, _ = edge_anchor(ref, ref_index, hyp_tokens, hyp_index, lo, hi, edge)
    field = 'start' if edge == 'start' else 'end'
    error = None if at is None else hyp[at][field] - expected
    aligned = ref_hyp.get(ref_i)
    aligned_error = None if aligned is None else hyp[aligned][field] - expected
    if status != 'measured':
        status = {'del': 'edge_deleted', 'sub': 'edge_substituted'}.get(ref_op.get(ref_i), status)
    return {'status': status, 'error': error, 'aligned_error': aligned_error, 'hyp_index': at}


def mark_conflicts(rows):
    """A recognizer word claimed by two different phrase edges cannot be assigned to either: both are excluded."""
    claims = {}
    for row in rows:
        for edge in ('start', 'end'):
            if row[edge]['hyp_index'] is not None:
                claims.setdefault(row[edge]['hyp_index'], []).append((row, edge))
    for owners in claims.values():
        if len({id(row) for row, _ in owners}) > 1:
            for row, edge in owners:
                row[edge].update(status='anchor_conflict', error=None, hyp_index=None)


def handover_stats(cuts, phrases, ranges, ref_op, hyp, inserted, runs):
    """Deleted and substituted reference words and inserted recognizer words within 1 s of a handover
    point and elsewhere. Reference word times are interpolated inside the phrase."""
    near = {'ref_tokens': 0, 'del': 0, 'sub': 0, 'hyp_tokens': 0, 'ins': 0}
    far = {key: 0 for key in near}
    for phrase, (lo, hi) in zip(phrases, ranges):
        for i in range(lo, hi):
            moment = phrase['start'] + (i - lo + 0.5) / (hi - lo) * (phrase['end'] - phrase['start'])
            bucket = near if near_any(moment, cuts, BOUNDARY_NEAR_SECONDS) else far
            bucket['ref_tokens'] += 1
            bucket['del'] += ref_op.get(i) == 'del'
            bucket['sub'] += ref_op.get(i) == 'sub'
    for j, token in enumerate(hyp):
        bucket = near if near_any((token['start'] + token['end']) / 2, cuts, BOUNDARY_NEAR_SECONDS) else far
        bucket['hyp_tokens'] += 1
        bucket['ins'] += j in inserted
    return {'cuts': len(cuts), 'near': near, 'far': far,
            'duplicate_runs_near': sum(near_any(hyp[first]['start'], cuts, BOUNDARY_NEAR_SECONDS)
                                       for first, _ in runs)}


def score_timing(phrases, words, duration, chunk=CHUNK_SECONDS, tolerance=50, iterations=1000,
                 calibration=None, block_seconds=60.0):
    ref, owners, ranges = reference_tokens(phrases)
    hyp = hypothesis_tokens(words)
    hyp_tokens = [h['token'] for h in hyp]
    steps = score.align_tokens(ref, hyp_tokens)
    ref_op = {i: kind for kind, i, _ in steps if i is not None}
    ref_hyp = {i: j for kind, i, j in steps if kind in ('hit', 'sub')}
    state = (ref, index_tokens(ref), hyp, hyp_tokens, index_tokens(hyp_tokens), ref_op, ref_hyp)
    rows = []
    for phrase, (lo, hi) in zip(phrases, ranges):
        rows.append({'index': phrase['index'], 'start_time': phrase['start'], 'end_time': phrase['end'],
                     'pause_before': phrase['pause_before'],
                     'pause_after': phrases[phrase['index'] + 1]['pause_before']
                     if phrase['index'] + 1 < len(phrases) else None,
                     'ref_words': hi - lo, 'start': edge_row('start', lo, hi, state, phrase['start']),
                     'end': edge_row('end', lo, hi, state, phrase['end']),
                     'position': position(phrase['start'], duration)})
    mark_conflicts(rows)
    inserted = {j for kind, _, j in steps if kind == 'ins'}
    runs = duplicate_runs(steps, hyp)
    grids = {'derived_from_words': selection_cuts(sorted(h['start'] for h in hyp), duration, chunk),
             'nominal_grid': [k * chunk for k in range(1, int(duration // chunk) + 1) if k * chunk < duration]}
    boundaries = {'chunk_seconds': chunk, 'near_seconds': BOUNDARY_NEAR_SECONDS,
                  'diagnostic_only': 'two ways to place the window handovers; neither confirms where the '
                                     'recognizer really cut (the CLI does not report it)'}
    for name, cuts in grids.items():
        boundaries[name] = handover_stats(cuts, phrases, ranges, ref_op, hyp, inserted, runs)
    starts, ends = [p['start'] for p in phrases], [p['end'] for p in phrases]
    boundaries['gap_insertions'] = sum(
        1 for j in inserted if locate_phrase(starts, ends, (hyp[j]['start'] + hyp[j]['end']) / 2) is None)
    boundaries['duplicate_runs'] = {'runs': len(runs), 'words': sum(size for _, size in runs),
                                    'longest_run': max((size for _, size in runs), default=0)}
    result = summarize(rows, steps, duration, tolerance, iterations, boundaries, block_seconds)
    if any('words' in p for p in phrases):
        result['word_hints'] = score_word_hints(phrases, rows, hyp, ref, ranges, calibration)
    return result


def group_stats(rows, edge, label_of):
    groups = {}
    for row in rows:
        label = label_of(row)
        if label is None:
            continue
        group = groups.setdefault(label, {'total': 0, 'errors': []})
        group['total'] += 1
        if row[edge]['error'] is not None:
            group['errors'].append(row[edge]['error'])
    return {label: {**stats(g['errors']), 'total': g['total']} for label, g in sorted(groups.items())}


def coverage(rows, edge):
    counts = {}
    for row in rows:
        status = row[edge]['status']
        counts[status] = counts.get(status, 0) + 1
    return counts


def summarize(rows, steps, duration, tolerance, iterations, boundaries, block_seconds):
    counts = {kind: sum(1 for s in steps if s[0] == kind) for kind in ('hit', 'sub', 'del', 'ins')}
    drift = {}
    for edge in ('start', 'end'):
        points = [(r[f'{edge}_time'], r[edge]['error']) for r in rows if r[edge]['error'] is not None]
        drift[edge] = drift_summary(points, duration, tolerance, iterations, block_seconds)
    ordered = sorted(((abs(r[edge]['error']), edge, r['index'], r[f'{edge}_time'], r[edge]['error'])
                      for r in rows for edge in ('start', 'end') if r[edge]['error'] is not None), reverse=True)
    gross = sum(1 for item in ordered if item[0] > GROSS_ERROR_SECONDS)
    result = {'phrases': len(rows), 'duration': duration, 'ref_words': sum(r['ref_words'] for r in rows), **counts}
    for edge, pause_key in (('start', 'pause_before'), ('end', 'pause_after')):
        measured = [r[edge]['error'] for r in rows if r[edge]['error'] is not None]
        aligned = [r[edge]['aligned_error'] for r in rows if r[edge]['aligned_error'] is not None]
        result[edge] = {
            'all': {**stats(measured), 'total': len(rows)},
            'by_position': group_stats(rows, edge, lambda r: r['position']),
            f'by_{pause_key}': group_stats(
                rows, edge, lambda r, k=pause_key: None if r[k] is None else pause_bucket(r[k])),
            'coverage': coverage(rows, edge),
            'alignment_based_including_substituted_edges': stats(aligned)}
    result.update({
        'drift': drift, 'boundaries': boundaries,
        'gross_errors': {'threshold_seconds': GROSS_ERROR_SECONDS, 'count': gross,
                         'worst': [{'edge': e, 'phrase': i, 'at_seconds': round(t, 2), 'error': round(v, 3)}
                                   for _, e, i, t, v in ordered[:8]]},
        'phrase_rows': rows})
    return result


def score_word_hints(phrases, rows, hyp, ref, ranges, calibration):
    """Disagreement of every word start of the control phrases with the synthesizer hint (recognizer
    word start minus hint). The hints are not an independent reference inside connected speech, so
    this is not a recognizer error and supports no verdict on the middle of phrases. A phrase counts
    only when both of its edges are unique-anchored; its words are then aligned inside that slice."""
    groups = {'first': [], 'interior': [], 'last': []}
    trim_gap, largest = [], []
    skipped = 0
    for phrase, row, (lo, hi) in zip(phrases, rows, ranges):
        first, last = row['start']['hyp_index'], row['end']['hyp_index']
        words = phrase.get('words', [])
        if first is None or last is None or last < first or len(words) != hi - lo:
            skipped += 1
            continue
        local = [h['token'] for h in hyp[first:last + 1]]
        for kind, i, j in score.align_tokens(ref[lo:hi], local):
            if kind != 'hit' or words[i]['hint'] is None:
                continue
            error = hyp[first + j]['start'] - words[i]['hint']
            groups['first' if i == 0 else 'last' if i == hi - lo - 1 else 'interior'].append(error)
            largest.append((abs(error), ref[lo + i], phrase['index'], error))
        if words[0]['hint'] is not None:
            trim_gap.append(words[0]['hint'] - phrase['start'])
    result = {'independent_reference': False,
              'note': 'no independent reference for words in the middle of phrases; disagreement with '
                      'synthesizer hints is not recognizer error',
              'disagreement': {k: stats(v) for k, v in groups.items()},
              'phrases_skipped_without_anchors': skipped,
              'first_word_hint_minus_trim_start': stats(trim_gap),
              'largest_disagreements': [{'word': w, 'phrase': p, 'disagreement': round(e, 3)}
                                        for _, w, p, e in sorted(largest, reverse=True)[:8]]}
    if calibration:
        result['hint_vs_onset_isolated_words'] = {**stats(calibration['errors']),
                                                  'clips_skipped': calibration['clips_skipped']}
    return result


def score_repeat(phrases, words, duration):
    """The same clip repeated: errors of the first and last word per exact pause, by ordinal alignment
    (anchors cannot be unique here)."""
    ref, _, ranges = reference_tokens(phrases)
    hyp = hypothesis_tokens(words)
    steps = score.align_tokens(ref, [h['token'] for h in hyp])
    matched = {i: j for kind, i, j in steps if kind == 'hit'}
    groups = {}
    for phrase, (lo, hi) in zip(phrases, ranges):
        if phrase['pause_before'] is None:
            continue
        group = groups.setdefault(f"{phrase['pause_before']:g} s", {'total': 0, 'start': [], 'end': []})
        group['total'] += 1
        if lo in matched:
            group['start'].append(hyp[matched[lo]]['start'] - phrase['start'])
        if hi - 1 in matched:
            group['end'].append(hyp[matched[hi - 1]]['end'] - phrase['end'])
    return {'phrases': len(phrases), 'alignment': 'ordinal (identical phrases)', 'hit': len(matched),
            'ref_words': len(ref),
            'by_pause': {label: {'total': g['total'], 'start': stats(g['start']), 'end': stats(g['end'])}
                         for label, g in sorted(groups.items(), key=lambda kv: float(kv[0].split()[0]))}}



def ms(value):
    return 'n/a' if value is None else f'{1000 * value:+.0f}'


def stats_line(label, s):
    total = s.get('total')
    shown = f"{s.get('n', 0)}/{total}" if total is not None else f"{s.get('n', 0)}"
    if not s.get('n'):
        return f'  {label:<26}{shown:>8}'
    return (f"  {label:<26}{shown:>8}  median {ms(s['median_signed']):>6} ms  |median| {1000 * s['median_abs']:>5.0f}"
            f"  p90 {1000 * s['p90_abs']:>5.0f}  max {1000 * s['max_abs']:>6.0f}")


def drift_line(label, d):
    if d is None:
        return f'  {label:<8}n/a (fewer than 20 measured phrases)'
    low, high = d['slope_ci_ms_per_min']
    total = d['total_change_ci_ms']
    shift_low, shift_high = d['decile_shift_ci_ms']
    return (f"  {label:<8}slope {d['slope_ms_per_min']:+.2f} ms/min [{low:+.2f}, {high:+.2f}]; total over the "
            f"recording [{total[0]:+.0f}, {total[1]:+.0f}] ms vs tolerance +-{d['tolerance_total_ms']:.0f}; "
            f"last-first decile {d['decile_shift_ms']:+.0f} [{shift_low:+.0f}, {shift_high:+.0f}] ms "
            f"-> {d['verdict']} (n={d['n']})")


def render_long(r):
    lines = []
    for edge, group in (('start', 'by_pause_before'), ('end', 'by_pause_after')):
        lines.append(f' {edge} error (measured/total; anchored only)')
        lines.append(stats_line('all', r[edge]['all']))
        for name in ('by_position', group):
            for label, s in r[edge][name].items():
                lines.append(stats_line(f"{name.split('_', 1)[1]}={label}", s))
        lines.append('  excluded: ' + ', '.join(f'{k} {v}' for k, v in sorted(r[edge]['coverage'].items())
                                                if k != 'measured'))
        lines.append(stats_line('with substituted edges*', r[edge]['alignment_based_including_substituted_edges']))
    lines.append('  * alignment based, not anchor verified: shows what the exclusion of substituted edges hides')
    lines.append(' drift of this track (linear model; bootstrap 95% intervals over blocks of the recording)')
    for edge in ('start', 'end'):
        lines.append(drift_line(edge, r['drift'][edge]))
    b = r['boundaries']
    lines.append(f" window handovers, DIAGNOSTIC ONLY (nominal {b['chunk_seconds']:g} s windows; words within "
                 f"{b['near_seconds']:g} s of a point; reference word times are interpolated). {b['diagnostic_only']}")
    rate = lambda a, n: 'n/a' if not n else f'{100 * a / n:.2f}%'
    for grid, title in (('derived_from_words', 'points derived from recognizer word starts (WordBoundarySelector rule)'),
                        ('nominal_grid', 'nominal grid k * 8 s')):
        g = b[grid]
        lines.append(f"  {title}: {g['cuts']} points, repeated fragments near them {g['duplicate_runs_near']}")
        for name in ('near', 'far'):
            x = g[name]
            lines.append(f"   {name:<5} ref words {x['ref_tokens']:>5} del {x['del']:>3} ({rate(x['del'], x['ref_tokens'])}) "
                         f"sub {x['sub']:>3} ({rate(x['sub'], x['ref_tokens'])}) | recognized words {x['hyp_tokens']:>5} "
                         f"inserted {x['ins']:>3} ({rate(x['ins'], x['hyp_tokens'])})")
    d = b['duplicate_runs']
    lines.append(f"  repeated fragments (an inserted run that is a whole copy, once or several times, of the words "
                 f"before or after it; other repeats are not detected): {d['runs']} runs, {d['words']} words, "
                 f"longest {d['longest_run']}; insertions outside phrases {b['gap_insertions']}")
    g = r['gross_errors']
    lines.append(f" errors above {g['threshold_seconds']:g} s: {g['count']}; worst: "
                 + ', '.join(f"{w['edge']}#{w['phrase']}@{w['at_seconds']}s {ms(w['error'])} ms" for w in g['worst'][:5]))
    if 'word_hints' in r:
        h = r['word_hints']
        lines.append(f" AVSpeechSynthesizer marker callback events received: {r['marker_callback_events']} "
                     '(documented markers; hints come from the range delegate instead)')
        lines.append(' NO INDEPENDENT REFERENCE for words in the middle of phrases: the numbers below are the '
                     'disagreement of recognizer word starts with synthesizer hints, not recognizer error; '
                     f"no verdict on the middle of phrases (phrases without anchors skipped: {h['phrases_skipped_without_anchors']})")
        for label, st in h['disagreement'].items():
            lines.append(stats_line(f'{label} word vs hint', st))
        lines.append('  largest: ' + ', '.join(f"{w['word']}#{w['phrase']} {ms(w['disagreement'])} ms"
                                                for w in h['largest_disagreements'][:6]))
        lines.append(stats_line('first word: hint - trim', h['first_word_hint_minus_trim_start']))
        if 'hint_vs_onset_isolated_words' in h:
            lines.append(stats_line('hint vs onset, isolated', h['hint_vs_onset_isolated_words']))
        sel = h.get('calibration_selection')
        if sel:
            lines.append(f"  calibration clips (isolated words, do not show hint accuracy in connected speech): "
                         f"{sel['used']} of {sel['clips']} used, {sel['words_used']} words")
            lines += [f"   excluded clip {e['clip']}: {e['reason']}" for e in sel['excluded']]
            lines.append(f"   disagreements above {sel['disagreements_above_seconds']:g} s kept in the numbers: "
                         + (', '.join(f"{o['word']} {ms(o['disagreement'])} ms" for o in sel['large_disagreements']) or 'none'))
    return lines


def render_repeat(r):
    lines = [f" same clip, {r['phrases']} repetitions, {r['alignment']}"]
    for label, g in r['by_pause'].items():
        lines.append(stats_line(f'start after {label}', {**g['start'], 'total': g['total']}))
        lines.append(stats_line(f'end, pause after {label}', {**g['end'], 'total': g['total']}))
    return lines


def render_text(report):
    lines = [BANNER, '', f"seed {report['seed']} | scorer v{SCORER_VERSION} | reference: {REFERENCE_KIND}",
             'Errors in ms; positive = recognizer later than the reference.', '']
    for key, r in report['results'].items():
        p = r['provenance']
        lines.append(f"== {key}: {r['phrases']} phrases, {r['duration'] / 60:.1f} min | build {str(p['binary_sha256'])[:12]}"
                     f" | diarization preset {p['diarization_preset']} | audio {p['audio_sha256'][:10]}"
                     f" truth {p['truth_sha256'][:10]}")
        if 'by_pause' in r:
            lines += render_repeat(r)
        else:
            lines.append(f" words: ref {r['ref_words']} hit {r['hit']} sub {r['sub']} del {r['del']} ins {r['ins']}")
            lines += render_long(r)
        lines.append('')
    lines.append('drift verdicts are per track; independent tracks are shown side by side and are not pooled into a verdict.')
    lines.append('file and meeting results of one track use the same audio: they are not independent samples.')
    for failure in report['failures']:
        lines.append(f"FAILED {failure['id']}: {failure['reason']}")
    return '\n'.join(lines) + '\n'



def run_meta_problems(meta, truth, truth_sha, track_hash_value, mode):
    if meta is None:
        return ['no provenance file for the saved output']
    problems = []
    for key, expected, text in (('audio_sha256', truth['audio_sha256'], 'audio'),
                                ('truth_sha256', truth_sha, 'reference (truth file)'),
                                ('track_spec_sha256', track_hash_value, 'track spec')):
        if meta.get(key) != expected:
            problems.append(f'{text} differs from the one that was recognized')
    if meta.get('mode') != mode:
        problems.append(f"saved output is mode {meta.get('mode')}, not {mode}")
    return problems


def schema_problem(truth, name):
    """A cache from an older scorer cannot be used: say so and how to rebuild it."""
    if not isinstance(truth, dict) or truth.get('schema_version') != 2 or 'track_spec_sha256' not in truth:
        return (f'The saved {name} recording uses an older cache layout (no track spec hash). '
                'Regenerate it with --regenerate; the audio and the old runs of that cache no longer apply.')
    return None


def resolve_code(metas, current):
    """Code state of a report: the state saved with the recognized runs when rescoring (their binary was
    built from it), the current checkout otherwise. Returns (code, problems)."""
    if not metas:
        return current, []
    states = {json.dumps(m.get('code'), sort_keys=True) for m in metas}
    if len(states) > 1 or any(m.get('code') is None for m in metas):
        return None, ['saved runs record different or missing code states']
    return metas[0]['code'], []


def build_problems(results):
    """Results of one report must come from one recognizer build and one set of model revisions
    (the diarization preset legitimately differs by mode)."""
    problems = []
    builds = {r['provenance']['binary_sha256'] for r in results.values()}
    if None in builds or len(builds) > 1:
        problems.append('results come from different recognizer builds: '
                        + ', '.join(sorted(str(b)[:12] for b in builds)))
    models = {json.dumps({k: {x: y for x, y in v.items() if x != 'preset'} for k, v in r['provenance']['models'].items()},
                         sort_keys=True) for r in results.values()}
    if len(models) > 1:
        problems.append('results were recognized with different model revisions')
    return problems


def refuse(title, messages):
    print(title, *messages, sep='\n', file=sys.stderr)
    return 2


def run(args):
    out_dir = Path(args.out)
    spec = load_spec(args.spec)
    names = args.track or track_names(spec)
    unknown = [n for n in names if n not in track_names(spec)]
    if unknown:
        return refuse('Unknown tracks:', unknown)
    modes = list(MODES) if args.mode == 'both' else [args.mode]
    if args.no_recognize and (args.regenerate or not args.run):
        return refuse('--no-recognize rescoring needs --run RUN_ID and cannot be combined with --regenerate.', [])
    truths, truth_hashes = {}, {}
    for name in names:
        path = out_dir / name / 'truth.json'
        if args.no_recognize and not path.is_file():
            return refuse(f'No saved recording for {name}.', [])
        if args.regenerate or not path.is_file():
            generate_track(spec, name, out_dir)
        truths[name] = bench.load_json(path)
        problem = schema_problem(truths[name], name)
        if problem:
            return refuse(problem, [])
        truth_hashes[name] = corpus.sha256_file(path)
        if truths[name]['track_spec_sha256'] != track_hash(spec, name):
            return refuse(f'The saved {name} recording was generated from a different spec; use --regenerate.', [])
        if corpus.sha256_file(out_dir / name / 'audio.wav') != truths[name]['audio_sha256']:
            return refuse(f'The {name} audio does not match its truth file; use --regenerate.', [])
    runs_root = out_dir / 'runs'
    code, prepared = bench.git_state(), None
    if args.no_recognize:
        run_ids = list(dict.fromkeys(args.run))
        missing = [r for r in run_ids if not (runs_root / r).is_dir()]
        if missing:
            return refuse('Unknown runs:', missing)
    else:
        run_ids = [uuid.uuid4().hex[:12]]
        (runs_root / run_ids[0]).mkdir(parents=True)
        prepared = bench.prepare_recognizer(runs_root / run_ids[0])
        if prepared is None:
            return refuse('Cannot build the recognizer to fix a copy for this run.', [])
    label = args.label or '+'.join(run_ids)
    tolerance, iterations = spec['drift']['tolerance_ms_per_30min'], spec['drift']['bootstrap']
    block_seconds = spec['drift']['block_seconds']
    results, failures, refusals, metas = {}, [], [], []
    for name in names:
        truth = truths[name]
        for mode in modes:
            key = f'{name}-{mode}'
            holders = [r for r in run_ids if (runs_root / r / f'{key}.meta.json').is_file()]
            if args.no_recognize:
                if len(holders) != 1:
                    refusals.append(f'{key}: saved in {len(holders)} of the given runs, need exactly one')
                    continue
                run_id = holders[0]
                output = runs_root / run_id / f'{key}.json'
                meta = bench.load_json(runs_root / run_id / f'{key}.meta.json')
                problems = run_meta_problems(meta, truth, truth_hashes[name], track_hash(spec, name), mode)
                if not problems and meta.get('report_sha256') != bench.file_sha(output):
                    problems.append('saved recognizer output changed after the run')
                if problems:
                    refusals.append(f'{key}: ' + '; '.join(problems))
                    continue
                status, wall, tail = meta['exit_code'], meta['wall_seconds'], meta.get('stderr_tail', '')
                metas.append(meta)
            else:
                run_id = run_ids[0]
                output = runs_root / run_id / f'{key}.json'
                print(f'recognizing {key} ...', flush=True)
                status, wall, tail = bench.recognize(out_dir / name / 'audio.wav', mode, output,
                                                     timeout=7200, binary=prepared[0])
                meta = {'record': key, 'run_id': run_id, 'mode': mode, 'track_spec_sha256': track_hash(spec, name),
                        'audio_sha256': truth['audio_sha256'], 'truth_sha256': truth_hashes[name],
                        'exit_code': status, 'wall_seconds': wall, 'stderr_tail': tail.strip(), 'code': code,
                        'binary_sha256': prepared[1], 'report_sha256': bench.file_sha(output)}
                (runs_root / run_id / f'{key}.meta.json').write_text(json.dumps(meta, indent=1) + '\n',
                                                                     encoding='utf-8')
            if status != 0:
                failures.append({'id': key, 'reason': f'recognizer exit {status}: {tail.strip()}'})
                continue
            report = bench.load_json(output)
            if report is None or not isinstance(report.get('words'), list):
                failures.append({'id': key, 'reason': f'no recognized words at {output}'})
                continue
            if truth['type'] == 'repeat':
                result = score_repeat(truth['phrases'], report['words'], truth['duration'])
            else:
                result = score_timing(truth['phrases'], report['words'], truth['duration'], tolerance=tolerance,
                                      iterations=iterations, calibration=truth.get('hint_calibration'),
                                      block_seconds=block_seconds)
                if 'word_hints' in result:
                    result['word_hints']['calibration_selection'] = calibration_selection(spec, name, out_dir)
            if truth['type'] == 'control':
                result['marker_callback_events'] = truth['marker_callback_events']
            models = report.get('models', {})
            result.update(duration=truth['duration'], recognizer_seconds=wall, provenance={
                'audio_sha256': truth['audio_sha256'], 'truth_sha256': truth_hashes[name],
                'scorer_version': SCORER_VERSION, 'binary_sha256': meta.get('binary_sha256'),
                'mode': mode, 'run_id': run_id, 'models': models,
                'diarization_preset': (models.get('diarization') or {}).get('preset'),
                'track_spec_sha256': track_hash(spec, name)})
            results[key] = result
            print(f'{key} scored', flush=True)
    refusals += build_problems(results) if results else []
    if refusals:
        return refuse('Refusing to score:', refusals)
    if not results:
        print('Nothing was scored.', file=sys.stderr)
        return 1
    first = next(iter(results.values()))['provenance']
    code, problems = resolve_code(metas, code)
    if problems:
        return refuse('Refusing to score:', problems)
    report = {'synthetic': True, 'valid_for_quality_claims': False, 'banner': BANNER, 'seed': spec['seed'],
              'code': {**code, 'binary_sha256': first['binary_sha256']}, 'runs': run_ids, 'label': label,
              'scorer': {'version': SCORER_VERSION, 'chunk_seconds': CHUNK_SECONDS,
                         'score_py_sha256': bench.file_sha(Path(score.__file__)),
                         'reference': REFERENCE_KIND,
                         'drift_tolerance_ms_per_30min': tolerance},
              'results': results, 'failures': failures}
    (out_dir / f'timing-{label}.json').write_text(
        json.dumps(report, ensure_ascii=False, indent=1) + '\n', encoding='utf-8')
    text = render_text(report)
    (out_dir / f'timing-{label}.txt').write_text(text, encoding='utf-8')
    print(text)
    return 1 if failures else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    for name, text in (('generate', 'render the recordings and their truth'),
                       ('run', 'generate if needed, recognize and score')):
        p = sub.add_parser(name, help=text)
        p.add_argument('--out', type=Path, default=DEFAULT_OUT)
        p.add_argument('--spec', type=Path, default=SPEC_PATH)
        p.add_argument('--track', action='append', help='track name (ru, en-b, ru-control, en-repeat ...); default all')
        if name == 'run':
            p.add_argument('--mode', choices=['file', 'meeting', 'both'], default='both')
            p.add_argument('--label')
            p.add_argument('--regenerate', action='store_true')
            p.add_argument('--no-recognize', action='store_true', help='rescore saved recognition outputs')
            p.add_argument('--run', action='append', help='run id to rescore (with --no-recognize)')
    args = parser.parse_args(argv)
    if args.command == 'generate':
        spec = load_spec(args.spec)
        for name in args.track or track_names(spec):
            generate_track(spec, name, args.out)
        print(f'Generated recordings in {args.out}')
        return 0
    return run(args)


if __name__ == '__main__':
    sys.exit(main())
