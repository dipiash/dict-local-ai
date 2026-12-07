"""N perturbations of one meeting recording: a shifted window grid and 1-LSB noise with fixed seeds.

The diarizer is chaotic: one recording gives a spread of results for inputs that differ by nothing a
person can hear. A change is judged on the median of the variants and on their spread, not on one run."""
import statistics

PHASE_STEP_MS = 80
NOISE_SEED_BASE = 1000


def variants(n):
    """The original, then phase shifts of 80, 160, ... ms and noise variants alternately."""
    if n < 1:
        raise ValueError('at least one variant (the original) is needed')
    result = [{'name': 'original', 'phase_ms': 0, 'noise_seed': None}]
    for i in range(1, n):
        if i % 2 == 1:
            phase = PHASE_STEP_MS * ((i + 1) // 2)
            result.append({'name': f'phase{phase}ms', 'phase_ms': phase, 'noise_seed': None})
        else:
            result.append({'name': f'noise{i}', 'phase_ms': 0, 'noise_seed': NOISE_SEED_BASE + i})
    return result


def apply(samples, rate, variant):
    """int16 samples of the variant: leading silence for the phase, then +-1 LSB noise."""
    import numpy as np
    data = np.asarray(samples, dtype=np.int16)
    lead = int(round(variant['phase_ms'] * rate / 1000))
    if lead:
        data = np.concatenate([np.zeros(lead, dtype=np.int16), data])
    if variant['noise_seed'] is not None:
        noise = np.random.default_rng(variant['noise_seed']).integers(-1, 2, size=data.size)
        data = np.clip(data.astype(np.int32) + noise, -32768, 32767).astype(np.int16)
    return data


def unshift(report, phase_seconds):
    """Move the times of a recognizer report back by the leading silence, so it scores against the original."""
    if not phase_seconds:
        return report

    def back(value):
        return max(0.0, value - phase_seconds)

    result = dict(report)
    for key in ('segments', 'words'):
        result[key] = [{**item, 'start': back(item['start']), 'end': back(item['end'])}
                       for item in report.get(key, [])]
    if isinstance(report.get('diarizer_turns'), list):
        result['diarizer_turns'] = [{**t, 'start': back(t['start']), 'end': back(t['end'])}
                                    for t in report['diarizer_turns']]
    if isinstance(report.get('input'), dict) and report['input'].get('duration') is not None:
        result['input'] = {**report['input'], 'duration': back(report['input']['duration'])}
    return result


def summarize(values):
    values = [v for v in values if v is not None]
    if not values:
        return {'n': 0, 'median': None, 'spread': None}
    return {'n': len(values), 'median': statistics.median(values), 'spread': max(values) - min(values)}


def accepts(before, after, lower_is_better=True):
    """A change is accepted only if the median is better and the spread does not grow."""
    if before['median'] is None or after['median'] is None:
        return False
    better = after['median'] < before['median'] if lower_is_better else after['median'] > before['median']
    return better and after['spread'] <= before['spread']
