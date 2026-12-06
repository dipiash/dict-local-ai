"""Deterministic enrollment signal and window helpers for synthetic parity fixtures."""
import numpy as np


RATE = 16_000

SEED = 20261201

GATE = {'minimum_speech': 8.0, 'hard_floor': 3.0, 'minimum_windows': 3, 'maximum_windows': 64,
        'clipped_max': 0.01, 'quiet_max': 0.5}

CLIP_LEVEL = 0.99

QUIET_DBFS = -45.0

FRAME_SECONDS = 0.02

MIN_WINDOW_SPEECH = 0.7

def signal_stats(samples, runs, rate=RATE):
    """(clipped share of all samples, quiet share of 20 ms speech frames): the caller-side metrics of the gate."""
    data = np.asarray(samples, dtype=np.int32)
    clipped = float(np.mean(np.abs(data) >= int(CLIP_LEVEL * 32768))) if data.size else 0.0
    size, floor = int(FRAME_SECONDS * rate), 10 ** (QUIET_DBFS / 20)
    total = quiet = 0
    for begin, end in runs:
        piece = data[int(round(begin * rate)):int(round(end * rate))].astype(np.float64) / 32768.0
        count = len(piece) // size
        if count:
            rms = np.sqrt((piece[:count * size].reshape(count, size) ** 2).mean(axis=1))
            total += count
            quiet += int((rms < floor).sum())
    return clipped, (quiet / total if total else 0.0)

def precheck(speech_seconds, clipped, quiet, settings=GATE):
    """Refusal code in the order of `VoiceEnrollmentGate.precheck`, or None."""
    if not (0 <= clipped <= 1 and 0 <= quiet <= 1 and np.isfinite(speech_seconds) and speech_seconds >= 0):
        return 'invalid_input'
    if speech_seconds < settings['hard_floor']:
        return 'speech_below_hard_floor'
    if speech_seconds < settings['minimum_speech']:
        return 'speech_below_minimum'
    if clipped > settings['clipped_max']:
        return 'clipping'
    if quiet > settings['quiet_max']:
        return 'too_quiet'
    return None

def window_starts(sample_count, window, rate=RATE):
    """Window starts (samples) of the half-step grid; the full-step grid is every second start."""
    size, step = int(round(window * rate)), int(round(window * rate / 2))
    return list(range(0, sample_count - size + 1, step)), size

def keep_speech_windows(samples, runs, window, rate=RATE):
    """[(start sample, grid index)] of the half-step windows with at least MIN_WINDOW_SPEECH of speech."""
    mask = np.zeros(len(samples) + 1, dtype=np.int64)
    flags = np.zeros(len(samples), dtype=np.int64)
    for begin, end in runs:
        flags[int(round(begin * rate)):int(round(end * rate))] = 1
    mask[1:] = np.cumsum(flags)
    starts, size = window_starts(len(samples), window, rate)
    return [(s, k) for k, s in enumerate(starts) if (mask[s + size] - mask[s]) / size >= MIN_WINDOW_SPEECH]

def net_speech(segments):
    """Length of the union of the segments, as `VoiceEnrollmentGate.netSpeechSeconds`; None for a broken segment."""
    if not all(np.isfinite(a) and np.isfinite(b) and a >= 0 and b >= a and b <= 86_400.0 for a, b in segments):
        return None
    total, edge = 0.0, float('-inf')
    for start, end in sorted(segments, key=lambda x: x[0]):
        begin = max(start, edge)
        if end > begin:
            total += end - begin
        edge = max(edge, end)
    return total
