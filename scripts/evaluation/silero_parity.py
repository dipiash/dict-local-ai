"""Pure metrics of the Silero 6.3 Core ML parity check: probabilities, speech decisions,
recurrent state drift and the acceptance criteria. Nothing here reads audio or runs a model."""
import hashlib
import math
import re

import vad_metrics as vm

CRITERIA = {
    'max_abs_probability': 1e-3,
    'p99_abs_probability': 1e-4,
    'meeting_disagreement_ms': 0.0,
    'state_max_abs': 1e-3,
    'state_drift_ratio': 2.0,
    'state_drift_floor': 1e-5,
    'chunked_max_abs': 0.0,
    'rtf_max': 0.02,
    'rss_growth_mb_max': 100.0,
}
STREAM_PIECE_SAMPLES = 16_000
SETS = ('synthetic', 'long', 'commonvoice')
CHECKPOINT_EVERY = 31
LONG_CHUNKED_FEED = 1000
SHORT_CHUNKED_FEED = 511


def percentile(values, share):
    """Nearest-rank percentile of a list; 0 for an empty list."""
    if not values:
        return 0.0
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, max(0, math.ceil(share * len(ordered)) - 1))]


def probability_summary(reference, candidate):
    if len(reference) != len(candidate):
        raise ValueError(f'frame counts differ: {len(reference)} and {len(candidate)}')
    diffs = [abs(a - b) for a, b in zip(reference, candidate)]
    worst = max(range(len(diffs)), key=diffs.__getitem__) if diffs else None
    return {'frames': len(diffs), 'max_abs': max(diffs, default=0.0), 'p99_abs': percentile(diffs, 0.99),
            'mean_abs': sum(diffs) / len(diffs) if diffs else 0.0, 'worst_frame': worst}


def frame_flips(reference, candidate, threshold):
    """Frames where the two sides fall on different sides of a threshold; `farthest` is how far the
    probability of the reference is from the threshold at the worst flip (a flip is borderline when small)."""
    flips = [(abs(a - threshold)) for a, b in zip(reference, candidate) if (a >= threshold) != (b >= threshold)]
    return {'threshold': threshold, 'flips': len(flips), 'farthest': max(flips, default=0.0)}


def symmetric_difference(left, right):
    """Time where exactly one of two interval lists says speech."""
    left, right = vm.merge(left), vm.merge(right)
    points = sorted({edge for part in (left, right) for pair in part for edge in pair})
    runs = []
    for a, b in zip(points, points[1:]):
        middle = (a + b) / 2
        in_left = any(s <= middle < e for s, e in left)
        in_right = any(s <= middle < e for s, e in right)
        if in_left != in_right:
            runs.append((a, b))
    return vm.merge(runs, gap=1e-9)


def decision_summary(reference_segments, candidate_segments, duration):
    runs = symmetric_difference(reference_segments, candidate_segments)
    lengths = sorted(((b - a) * 1000 for a, b in runs), reverse=True)
    return {'segments_reference': len(reference_segments), 'segments_candidate': len(candidate_segments),
            'disagreement_ms': sum(lengths), 'disagreement_share': sum(lengths) / 1000 / duration if duration else 0.0,
            'runs': len(lengths), 'longest_run_ms': lengths[0] if lengths else 0.0, 'run_ms': lengths[:10]}


def state_error(reference_h, reference_c, h, c):
    return max([abs(a - b) for a, b in zip(reference_h, h)] + [abs(a - b) for a, b in zip(reference_c, c)])


def drift_summary(points, frames_total, buckets=6):
    """`points` are (frames_done, error) pairs of one recording. The error of the first and of the last
    quarter and the worst error per equal time bucket show whether the state moves away over time."""
    if not points:
        return {'points': 0}
    quarter = max(1, len(points) // 4)
    first = [e for _, e in points[:quarter]]
    last = [e for _, e in points[-quarter:]]
    per_bucket = [0.0] * buckets
    for frames, error in points:
        index = min(buckets - 1, int(buckets * (frames - 1) / max(1, frames_total)))
        per_bucket[index] = max(per_bucket[index], error)
    steady = all(frames == (n + 1) * CHECKPOINT_EVERY for n, (frames, _) in enumerate(points))
    return {'points': len(points), 'steady': steady, 'first_frame': points[0][0], 'last_frame': points[-1][0],
            'frames_total': frames_total, 'max': max(e for _, e in points), 'first_quarter_mean': sum(first) / len(first),
            'last_quarter_mean': sum(last) / len(last), 'per_bucket_max': per_bucket}


def drift_ratio(summary):
    """Last-quarter mean over first-quarter mean; None for a recording without points."""
    if not summary.get('points'):
        return None
    first = summary['first_quarter_mean']
    return summary['last_quarter_mean'] / first if first else (0.0 if not summary['last_quarter_mean'] else math.inf)


def verdict(name, value, limit, ok, diagnostic=False):
    return {'criterion': name, 'value': value, 'limit': limit, 'passed': bool(ok), 'diagnostic': diagnostic}


def decisive_passed(rows):
    return all(r['passed'] for r in rows if not r.get('diagnostic'))


def pairs_digest(pairs):
    """One hash of (id, sha256 of the audio) pairs: it pins the ids and the content of every input."""
    return hashlib.sha256('\n'.join(f'{i}\t{h}' for i, h in sorted(pairs)).encode()).hexdigest()


EXPECTED_INPUTS = None


def validate_expected_inputs(value):
    """Require a local, complete set of input pins; do not embed historical corpus fingerprints."""
    if not isinstance(value, dict) or set(value) != set(SETS):
        raise ValueError('Input manifest must contain synthetic, long and commonvoice groups')
    for spec in value.values():
        if (not isinstance(spec, dict) or set(spec) != {'count', 'pairs_sha256'}
                or type(spec['count']) is not int or spec['count'] < 1
                or not isinstance(spec['pairs_sha256'], str)
                or re.fullmatch(r'[0-9a-f]{64}', spec['pairs_sha256']) is None):
            raise ValueError('Each input group requires a positive count and a SHA-256 digest')
    return value


def drift_gap(row):
    """Why a long recording has no usable state check: no checkpoints, a sequence that is not every
    CHECKPOINT_EVERY frames from the first to the last full step, or a final state that was not compared."""
    state = row['state']
    drift = state['drift']
    if not drift.get('points'):
        return 'no state checkpoints'
    wanted = drift['frames_total'] // CHECKPOINT_EVERY
    if drift['points'] != wanted or not drift['steady']:
        return f'state checkpoints are not every {CHECKPOINT_EVERY} frames up to the end ({drift["points"]} of {wanted})'
    if state.get('final_frames') != drift['frames_total']:
        return 'final state was not compared'
    return None


def acceptance_problems(rows, limit, chunked, profile_problems, expected=None):
    """Why a run is only a diagnostic: another list of inputs than the local reference corpus, a long recording without
    state checkpoints at its start and end, a missing chunked feed, or a profile that is not the local reference configuration."""
    expected = EXPECTED_INPUTS if expected is None else expected
    problems = ['--limit was used'] if limit else []
    if not expected:
        problems.append('No local input manifest supplied')
    for group, spec in (expected or {}).items():
        found = [(r['id'], r.get('audio_sha256')) for r in rows if r['group'] == group]
        if len(found) != spec['count'] or pairs_digest(found) != spec['pairs_sha256']:
            problems.append(f'inputs of {group}: {len(found)} found, the local reference corpus has {spec["count"]} '
                            '(ids or audio content differ)')
    long_ids = set()
    for row in rows:
        if row['group'] == 'long':
            long_ids.add(row['id'])
            gap = drift_gap(row)
            if gap:
                problems.append(f"{row['id']}: {gap}")
    fed = {c['chunk_samples']: c['id'] for c in chunked}
    if fed.get(LONG_CHUNKED_FEED) not in long_ids:
        problems.append(f'no chunked feed of {LONG_CHUNKED_FEED} samples on a long recording')
    if SHORT_CHUNKED_FEED not in fed:
        problems.append(f'no chunked feed of {SHORT_CHUNKED_FEED} samples')
    problems += [f'profile: {p}' for p in profile_problems]
    return problems


def evaluate(probability, meeting_disagreement_ms, state, drift_summaries, chunked_max_abs, rtf, rss_growth_mb,
             one_call_rss_mb=None):
    """Pass/fail rows for the criteria in `CRITERIA`; `probability` and `state` are worst values over all inputs."""
    c = CRITERIA
    rows = [verdict('max |dp| per frame', probability['max_abs'], c['max_abs_probability'],
                    probability['max_abs'] <= c['max_abs_probability']),
            verdict('p99 |dp| per frame', probability['p99_abs'], c['p99_abs_probability'],
                    probability['p99_abs'] <= c['p99_abs_probability']),
            verdict('meeting profile speech/silence disagreement (ms)', meeting_disagreement_ms,
                    c['meeting_disagreement_ms'], meeting_disagreement_ms <= c['meeting_disagreement_ms']),
            verdict('max |dh|, |dc| at checkpoints', state, c['state_max_abs'], state <= c['state_max_abs'])]
    for name, summary in drift_summaries.items():
        ratio = drift_ratio(summary)
        if ratio is None:
            continue
        small = summary['last_quarter_mean'] <= c['state_drift_floor']
        rows.append(verdict(f'state drift, last/first quarter ({name})', ratio, c['state_drift_ratio'],
                            small or ratio <= c['state_drift_ratio']))
    rows.append(verdict('chunked feed vs whole feed, max |dp|', chunked_max_abs, c['chunked_max_abs'],
                        chunked_max_abs <= c['chunked_max_abs']))
    rows.append(verdict('Core ML RTF (model loop / audio seconds)', rtf, c['rtf_max'], rtf <= c['rtf_max']))
    rows.append(verdict(f'RSS growth, fed in {STREAM_PIECE_SAMPLES}-sample pieces (MB)', rss_growth_mb,
                        c['rss_growth_mb_max'], rss_growth_mb <= c['rss_growth_mb_max']))
    if one_call_rss_mb is not None:
        rows.append(verdict('diagnostic: whole file in one call, RSS growth (MB); not the app path',
                            one_call_rss_mb, c['rss_growth_mb_max'], one_call_rss_mb <= c['rss_growth_mb_max'],
                            diagnostic=True))
    return rows
