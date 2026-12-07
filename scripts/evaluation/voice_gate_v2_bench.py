#!/usr/bin/env python3
"""Independent reference for the shipped medoid enrollment gate and synthetic parity fixtures."""
import argparse
import json
import random
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import voice_gate_bench as vg


RATE = vg.RATE

FRAME = 160

def normalize(vector):
    norm = float(np.sqrt((vector ** 2).sum()))
    return vector / norm if norm > 1e-6 else None

def speech_prefix(runs, frames):
    """Prefix sums of the 10 ms frames that are speech: `prefix[b] - prefix[a]` is the speech in frames [a, b)."""
    flags = np.zeros(frames, dtype=np.int64)
    for begin, end in runs:
        flags[int(round(begin * RATE)) // FRAME:int(round(end * RATE)) // FRAME] = 1
    return np.concatenate(([0], np.cumsum(flags)))

def union_speech(starts, size, prefix):
    """Frames of speech inside the union of windows [start, start + size) given in frames."""
    total, edge = 0, -1
    for start in sorted(starts):
        begin, end = max(start, edge), min(start + size, len(prefix) - 1)
        if end > begin:
            total += int(prefix[end] - prefix[begin])
            edge = end
    return total

class Windows:
    """Unit vectors, cosines and speech geometry of one sample at one window length and hop."""

    def __init__(self, vectors, starts, window, prefix):
        self.count = len(vectors)
        self.invalid = False
        units = []
        for vector in vectors:
            values = np.asarray(vector, dtype=np.float64)
            unit = normalize(values) if np.isfinite(values).all() else None
            if unit is None:
                self.invalid = True
                break
            units.append(unit)
        self.units = np.stack(units) if units and not self.invalid else np.zeros((0, 1))
        self.cos = self.units @ self.units.T if not self.invalid and units else np.zeros((0, 0))
        self.starts = [s // FRAME for s in starts]
        self.size = int(round(window * RATE)) // FRAME
        self.prefix = prefix
        self.all_speech = union_speech(self.starts, self.size, prefix) if self.starts else 0
        self.cache = {}

    def share(self, indices):
        if not self.all_speech:
            return 0.0
        return union_speech([self.starts[i] for i in indices], self.size, self.prefix) / self.all_speech

    def medoid(self, t):
        key = ('medoid', t)
        if key not in self.cache:
            centre = int(np.argmax(self.cos.sum(axis=1)))
            kept = [i for i in range(self.count) if self.cos[centre, i] >= t]
            self.cache[key] = (self.share(kept), normalize(self.units[kept].sum(axis=0)))
        return self.cache[key]

def window_checks(windows, settings=vg.GATE):
    """Refusal code of the window-count and vector checks shared by every rule, or None."""
    if windows.count > settings['maximum_windows']:
        return 'too_many_windows'
    if windows.invalid:
        return 'invalid_vector'
    if windows.count < settings['minimum_windows']:
        return 'too_few_windows'
    return None

def decide(windows, config, settings=vg.GATE):
    """Return the accepted medoid-consensus decision and normalized sample vector."""
    code = window_checks(windows, settings)
    if code:
        return code, None
    if config['rule'] != 'medoid_consensus':
        raise ValueError('unsupported enrollment rule')
    coverage, vector = windows.medoid(config['a'])
    if coverage < config['b'] or vector is None:
        return 'several_voices', None
    return 'accepted', vector

PARITY_WINDOW = 2.0

PARITY_MARGIN = 1e-3

def gate_decision(case, settings=vg.GATE):
    """(verdict, vector or None) of the whole gate for one case, in the order of `VoiceEnrollmentGate`."""
    speech = vg.net_speech(case['segments'])
    code = 'invalid_input' if speech is None else vg.precheck(speech, case['clipped'], case['quiet'], settings)
    if code:
        return code, None
    end = max([b for _, b in case['segments']] + [0.0])
    windows = Windows(case['vectors'], case['starts'], PARITY_WINDOW,
                      speech_prefix(case['segments'], int(round(end * RATE)) // FRAME + 1 + 400))
    verdict, vector = decide(windows, {'rule': 'medoid_consensus', 'a': case['t'], 'b': case['c']}, settings)
    return verdict, vector

def has_margin(case):
    """False when a decision of the case sits within PARITY_MARGIN of a tie or a threshold."""
    end = max([b for _, b in case['segments']] + [0.0])
    windows = Windows(case['vectors'], case['starts'], PARITY_WINDOW,
                      speech_prefix(case['segments'], int(round(end * RATE)) // FRAME + 1 + 400))
    if windows.invalid or windows.count < vg.GATE['minimum_windows'] or windows.count > vg.GATE['maximum_windows']:
        return True
    sums = np.sort(windows.cos.sum(axis=1))[::-1]
    if sums[0] - sums[1] < PARITY_MARGIN:
        return False
    centre = int(np.argmax(windows.cos.sum(axis=1)))
    if np.abs(windows.cos[centre] - case['t']).min() < PARITY_MARGIN:
        return False
    coverage, _ = windows.medoid(case['t'])
    return abs(coverage - case['c']) >= PARITY_MARGIN

def parity_cases(seed=vg.SEED, dimension=8):
    rng = np.random.default_rng(seed)
    cases = []

    def add(name, segments, vectors, starts, t=0.35, c=0.9, clipped=0.0, quiet=0.1):
        cases.append({'name': name, 'segments': segments, 'clipped': clipped, 'quiet': quiet, 't': t, 'c': c,
                      'starts': [int(x) for x in starts], 'vectors': [np.asarray(v).tolist() for v in vectors]})

    grid = [i * 16000 for i in range(12)]
    for number in range(120):
        voice, other = rng.normal(size=dimension), rng.normal(size=dimension)
        count = int(rng.integers(3, 12))
        foreign = int(rng.choice([0, 0, 1, 2, 4]))
        noise = float(rng.choice([0.05, 0.3]))
        vectors = [voice + noise * rng.normal(size=dimension) for _ in range(count)]
        for k in rng.choice(count, size=min(foreign, count), replace=False):
            vectors[int(k)] = other + noise * rng.normal(size=dimension)
        starts = sorted(rng.choice(len(grid), size=count, replace=False))
        starts = [grid[i] + int(rng.integers(0, 3)) * 53 for i in starts]
        gaps = int(rng.integers(0, 3))
        segments = [[0.0, 14.0]] if not gaps else [[0.0, 4.0 + gaps], [6.0 + gaps, 14.0], [3.0, 5.5]]
        add(f'random-{number}', segments, vectors, starts, t=float(rng.choice([0.2, 0.35, 0.5, 0.7])),
            c=float(rng.choice([0.6, 0.8, 0.9])))
    voice = rng.normal(size=dimension)
    good = [voice + 0.05 * rng.normal(size=dimension) for _ in range(6)]
    add('too-few', [[0, 12]], good[:2], grid[:2])
    add('too-many', [[0, 12]], [voice + 0.05 * rng.normal(size=dimension) for _ in range(65)], [0] * 65)
    add('zero-vector', [[0, 12]], good[:3] + [np.zeros(dimension)], grid[:4])
    add('short', [[0, 2.9]], good, grid[:6])
    add('below-minimum', [[0, 7.9]], good, grid[:6])
    add('clipping', [[0, 12]], good, grid[:6], clipped=0.02)
    add('quiet', [[0, 12]], good, grid[:6], quiet=0.7)
    add('bad-share', [[0, 12]], good, grid[:6], clipped=1.5)
    add('bad-segment', [[5, 4]], good, grid[:6])
    add('overlap', [[0, 5], [2, 6], [6, 6.5], [20, 24]], good, grid[:6])
    add('no-speech-cover', [[0, 10]], good, [20 * 16000 + i for i in range(6)])
    add('replies-outside-windows', [[0, 8], [9, 10.3], [12, 13.3], [15, 16.3]],
        [voice + 0.05 * rng.normal(size=dimension) for _ in range(7)], grid[:7])
    kept = []
    for case in cases:
        if has_margin(case):
            verdict, vector = gate_decision(case)
            kept.append({**case, 'expected': verdict,
                         'expectedVector': None if vector is None else [float(x) for x in vector]})
    return kept

def cut_cases(seed=vg.SEED):
    rng = random.Random(seed)
    cases = []
    for number in range(12):
        count = rng.choice([48000, 64000, 100001, 160000, 250000])
        segments = []
        edge = 0.0
        for _ in range(rng.randint(2, 5)):
            begin = edge + rng.uniform(0, 1)
            end = begin + rng.uniform(1, 4)
            segments.append([round(begin, 4), round(end, 4)])
            edge = end
        starts, _ = vg.keep_speech_windows(np.zeros(count), segments, PARITY_WINDOW), None
        cases.append({'name': f'cut-{number}', 'segments': segments, 'sampleCount': count, 'windowSamples': 32000,
                      'expected': [int(s) for s, _ in starts]})
    return cases

def signal_cases(seed=vg.SEED):
    rng = np.random.default_rng(seed)
    cases = []
    for number, (loud, scale) in enumerate([(0, 3000), (5, 3000), (0, 8), (0, 200), (40, 12000)]):
        data = (rng.normal(size=4800) * scale).astype(np.int32)
        data[:loud] = 32767
        data = np.clip(data, -32768, 32767).astype(np.int16)
        segments = [[0.0, 0.2], [0.21, 0.29]]
        clipped, quiet = vg.signal_stats(data, [tuple(x) for x in segments])
        cases.append({'name': f'signal-{number}', 'segments': segments, 'samples': [int(x) for x in data],
                      'clipped': clipped, 'quiet': quiet})
    return cases

def parity_document():
    return {'cases': parity_cases(), 'cuts': cut_cases(), 'signals': signal_cases()}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['parity'])
    parser.add_argument('--fixture', type=Path, required=True)
    args = parser.parse_args(argv)
    args.fixture.parent.mkdir(parents=True, exist_ok=True)
    args.fixture.write_text(json.dumps(parity_document(), indent=0) + '\n', encoding='utf-8')
    return 0


if __name__ == '__main__':
    sys.exit(main())
