#!/usr/bin/env python3
"""Synthetic audio preparation and the pinned Silero ONNX reference used by Core ML parity checks.

Generated data is local. This module does not compare production ASR policies or select runtime thresholds.
"""
import argparse
import array
import hashlib
import importlib.metadata
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import types

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import corpus
import synthetic_bench as sb
import timing_bench as tb
import vad_metrics as vm


DEFAULT_BASE = Path.home() / 'Library' / 'Caches' / 'dict-local-ai' / 'bench'

RATE = 16_000

SEED = 20261201

BANNER = ('SYNTHETIC benchmark: macOS "say" speech with synthetic noise and chords. Labels are exact '
          'for this construction but this is not evidence of quality on real speech.')

C_VERSION = '6.3'

C_WHEEL_SHA256 = '4ac390372ab796e13051684f3f61bb87e2ee49ed947626285f4d55a19e6a3b90'

C_UTILS_SHA256 = 'bc924159a5db3797350848d3b4ecf0b85823a934420bcb55bdd2c1414daa22a7'

C_ONNX_SHA256 = 'f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31'

VARIANTS = [
    ('clean', {}), ('quiet-20', {'gain_db': -20}), ('quiet-30', {'gain_db': -30}),
    ('quiet-40', {'gain_db': -40}),
    ('white-20', {'noise': 'white', 'snr_db': 20}), ('white-10', {'noise': 'white', 'snr_db': 10}),
    ('white-5', {'noise': 'white', 'snr_db': 5}),
    ('pink-20', {'noise': 'pink', 'snr_db': 20}), ('pink-10', {'noise': 'pink', 'snr_db': 10}),
    ('pink-5', {'noise': 'pink', 'snr_db': 5}),
    ('music-10', {'noise': 'music', 'snr_db': 10}), ('music-0', {'noise': 'music', 'snr_db': 0})]

SHORT_WORDS = {'ru': ['да', 'нет', 'окей', 'да', 'нет', 'окей'],
               'en': ['yes', 'no', 'okay', 'yes', 'no', 'okay']}

SHORT_PROFILES = {('ru', 'calibration'): 'ru_cal_a', ('ru', 'test'): 'ru_test_a',
                  ('en', 'calibration'): 'en_cal_a', ('en', 'test'): 'en_test_a'}

LONGGAP_SOURCES = {'calibration': ['cal-tech-en', 'cal-qa-ru', 'cal-similar-en'],
                   'test': ['test-tech-en', 'test-qa-ru', 'test-similar-en']}

LONGGAP_KINDS = {'zero': None, 'white': 20, 'pink': 20, 'music': 10}

LONGGAP_SECONDS = 45

NONSPEECH_SECONDS = 30

NONSPEECH_RMS = {'white': 0.02, 'pink': 0.02, 'music': 0.03}

def read_int16(path):
    samples, rate = sb.read_wav(path)
    if rate != RATE:
        raise ValueError(f'{path}: expected {RATE} Hz')
    return np.frombuffer(samples.tobytes(), dtype='<i2').copy()

def write_int16(path, samples):
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    sb.write_wav(path, array.array('h', np.asarray(samples, dtype='<i2').tobytes()), RATE)

def to_int16(signal):
    return np.clip(np.rint(signal), -32768, 32767).astype('<i2')

def rms(signal):
    return float(np.sqrt(np.mean(np.square(signal)))) if len(signal) else 0.0

def seeded(*parts):
    digest = hashlib.sha256(':'.join([str(SEED), *map(str, parts)]).encode()).hexdigest()
    return np.random.default_rng(int(digest[:16], 16))

def white_noise(count, rng):
    return rng.standard_normal(count)

def pink_noise(count, rng):
    spectrum = np.fft.rfft(rng.standard_normal(count))
    frequency = np.arange(len(spectrum), dtype=np.float64)
    frequency[0] = 1.0
    return np.fft.irfft(spectrum / np.sqrt(frequency), n=count)

def music(count, rng):
    """Chords of three notes with four harmonics and a plucked envelope; no speech, no noise."""
    out, position, time_axis = np.zeros(count), 0, None
    while position < count:
        length = int(rng.uniform(0.8, 2.4) * RATE)
        root = 48 + int(rng.integers(0, 13))
        intervals = (0, 4, 7) if rng.random() < 0.5 else (0, 3, 7)
        time_axis = np.arange(length) / RATE
        chord = np.zeros(length)
        for step in intervals:
            frequency = 440.0 * 2 ** ((root + step - 69) / 12)
            for harmonic in range(1, 5):
                chord += np.sin(2 * np.pi * frequency * harmonic * time_axis) / harmonic
        envelope = np.minimum(1.0, time_axis / 0.02) * np.exp(-time_axis * 1.2)
        chord *= envelope
        end = min(count, position + length)
        out[position:end] += chord[:end - position]
        position += length
    return out

NOISES = {'white': white_noise, 'pink': pink_noise, 'music': music}

def scaled_noise(kind, count, rng, level_rms):
    noise = NOISES[kind](count, rng)
    return noise * (level_rms / max(rms(noise), 1e-12))

def spans_samples(spans):
    return [(int(round(s * RATE)), int(round(e * RATE))) for s, e in spans]

def speech_rms(signal, spans):
    parts = [signal[a:b] for a, b in spans_samples(spans) if b > a]
    return rms(np.concatenate(parts)) if parts else rms(signal)

def apply_variant(samples, spans, params, rng, noise_kind=None):
    signal = samples.astype(np.float64)
    if 'gain_db' in params:
        signal = signal * 10 ** (params['gain_db'] / 20)
    if 'noise' in params:
        level = speech_rms(signal, spans) / 10 ** (params['snr_db'] / 20)
        signal = signal + scaled_noise(params['noise'], len(signal), rng, level)
    return to_int16(signal)

def sha(path):
    return corpus.sha256_file(path)

def base_problems(base, spec):
    """The synthetic recognition manifest must pass the synthetic recognition validator and match its spec before any PCM is read."""
    manifest = corpus.load_manifest(Path(base) / 'corpus.json')
    errors, _ = corpus.validate_manifest(manifest, Path(base))
    problems = list(errors)
    if manifest.get('spec_sha256') != sb.spec_sha256(spec):
        problems.append('manifest was generated from a different spec')
    problems += sb.manifest_spec_problems(manifest, spec)
    return manifest, problems

def load_sources(base, manifest):
    """synthetic recognition records (calibration and test split kept) with reference spans taken before any mixing.
    Origin, consent and annotation come from the manifest; excluded records are refused."""
    sources = []
    for record in manifest['records']:
        if corpus.usage(record) == 'excluded':
            raise SystemExit(f"{record['id']}: record is excluded (consent or annotation); not read")
        spans = [(a, b) for _, a, b in corpus.read_rttm(base / record['speech_rttm'])]
        sources.append({
            'id': record['id'], 'split': record['split'], 'language': record['language'],
            'categories': list(record['categories']), 'samples': read_int16(base / record['audio']),
            'spans': spans, 'text': (base / record['reference_text']).read_text(encoding='utf-8'),
            'rttm': corpus.read_rttm(base / record['rttm']), 'origin': record['origin'],
            'consent': record['consent'], 'annotation': record['annotation']})
    return sources

LONG_TRACKS = {'calibration': ('ru', 'en'), 'test': ('ru-b', 'en-b')}

def long_input_problems(base, spec, name, truth):
    """timing truth file against the timing spec and its own audio: schema, spec hash, type, rate, phrases."""
    problems = []
    schema = tb.schema_problem(truth, name)
    if schema:
        return [schema]
    if truth.get('track') != name or truth.get('type') != 'long':
        problems.append(f'{name}: truth file is not the long track {name}')
    if truth['track_spec_sha256'] != tb.track_hash(spec, name):
        problems.append(f'{name}: truth file was made from a different timing spec')
    if truth.get('sample_rate') != RATE:
        problems.append(f'{name}: sample rate is not {RATE}')
    previous = 0.0
    for phrase in truth.get('phrases', []):
        if not (0 <= phrase['start'] < phrase['end'] <= truth['duration'] + 0.01) or phrase['start'] < previous:
            problems.append(f"{name}: phrase times are not ordered inside the track ({phrase['start']})")
            break
        previous = phrase['end']
    if not truth.get('phrases'):
        problems.append(f'{name}: no phrases')
    if sha(Path(base) / 'timing' / name / 'audio.wav') != truth['audio_sha256']:
        problems.append(f'{name}: audio does not match its truth file')
    return problems

def long_inputs(base):
    """Hashes that tie the long items to the timing spec and truth files they came from."""
    spec = tb.load_spec()
    inputs, problems = {}, []
    for names in LONG_TRACKS.values():
        for name in names:
            folder = Path(base) / 'timing' / name
            truth_path = folder / 'truth.json'
            if not truth_path.is_file():
                raise SystemExit(f'{name}: timing truth file is missing; build the timing corpus first')
            truth = json.loads(truth_path.read_text(encoding='utf-8'))
            problems += long_input_problems(base, spec, name, truth)
            if not problems:
                inputs[name] = {'truth_sha256': sha(truth_path), 'audio_sha256': truth['audio_sha256'],
                                'track_spec_sha256': truth['track_spec_sha256']}
    if problems:
        raise SystemExit('The timing tracks are not valid; nothing was read:\n' + '\n'.join(problems[:12]))
    return inputs

def long_sources(base):
    """timing tracks of 30 minutes (pauses 0.2-10 s) as long meetings; phrase edges are the clip trim
    boundaries. The -b tracks are other phrases of the same voices, so they are not voice independent."""
    long_inputs(base)
    sources = []
    for split, names in LONG_TRACKS.items():
        for name in names:
            folder = Path(base) / 'timing' / name
            truth = json.loads((folder / 'truth.json').read_text(encoding='utf-8'))
            phrases = truth['phrases']
            sources.append({
                'id': f'meeting-long-{name}', 'split': split, 'language': truth['language'],
                'categories': ['meeting-long'], 'samples': read_int16(folder / 'audio.wav'),
                'spans': [(p['start'], p['end']) for p in phrases],
                'text': '\n'.join(p['text'] for p in phrases) + '\n',
                'rttm': [('spk', p['start'], p['end']) for p in phrases], 'origin': 'synthetic',
                'consent': 'synthetic', 'annotation': 'synthetic_exact', 'kind': 'meeting-long'})
    return sources

def short_source(language, split, out_dir, spec):
    """Short answers (yes/no/okay) separated by pauses; spans are the clip edges before mixing.
    `say` is not bit-exact, so an existing rendering is kept."""
    track_id = f'short-{language}-{split}'
    audio_path, rttm_path = out_dir / f'{track_id}.wav', out_dir / f'{track_id}.rttm'
    words = SHORT_WORDS[language]
    if audio_path.is_file() and rttm_path.is_file():
        samples = read_int16(audio_path)
        spans = [(a, b) for _, a, b in corpus.read_rttm(rttm_path)]
    else:
        profile = spec['profiles'][SHORT_PROFILES[(language, split)]]
        rng = seeded('short', language, split)
        clips, cursor, spans = [], 0.3, []
        with tempfile.TemporaryDirectory() as work:
            for word in words:
                clip = np.frombuffer(sb.render_utterance(profile, word, RATE, work).tobytes(), dtype='<i2')
                clips.append((cursor, clip))
                spans.append((cursor, cursor + len(clip) / RATE))
                cursor += len(clip) / RATE + float(rng.uniform(0.6, 1.5))
        track = np.zeros(int(round((cursor - 0.6 + 0.3) * RATE)), dtype=np.int32)
        for start, clip in clips:
            offset = int(round(start * RATE))
            track[offset:offset + len(clip)] += clip
        samples = to_int16(track)
        write_int16(audio_path, samples)
        rttm_path.write_text(''.join(sb.rttm_line(track_id, 'spk', a, b) for a, b in spans), encoding='utf-8')
    return {'id': track_id, 'split': split, 'language': language, 'categories': ['short'],
            'samples': samples, 'spans': spans, 'text': '\n'.join(words) + '\n',
            'rttm': [('spk', a, b) for a, b in spans], 'origin': 'synthetic', 'consent': 'synthetic',
            'annotation': 'synthetic_exact'}

def shift_rttm(rows, offset, tag):
    return [(f'{tag}{speaker}', a + offset, b + offset) for speaker, a, b in rows]

def longgap_source(kind, split, sources):
    """Three utterances separated by 45 s gaps of zero, noise or chords (clean speech)."""
    rng = seeded('longgap', kind, split)
    by_id = {s['id']: s for s in sources}
    parts = [by_id[i] for i in LONGGAP_SOURCES[split]]
    gap_samples = LONGGAP_SECONDS * RATE
    lead = 2 * RATE
    pieces, spans, rttm, texts, cursor = [], [], [], [], 0
    reference_rms = float(np.mean([speech_rms(p['samples'].astype(np.float64), p['spans']) for p in parts]))

    def gap(count):
        if LONGGAP_KINDS[kind] is None:
            return np.zeros(count, dtype='<i2')
        level = reference_rms / 10 ** (LONGGAP_KINDS[kind] / 20)
        return to_int16(scaled_noise(kind, count, rng, level))
    pieces.append(gap(lead))
    cursor = lead
    for index, part in enumerate(parts):
        offset = cursor / RATE
        pieces.append(part['samples'])
        spans += [(a + offset, b + offset) for a, b in part['spans']]
        rttm += shift_rttm(part['rttm'], offset, f'{index}-')
        texts.append(part['text'].strip())
        cursor += len(part['samples'])
        tail = gap_samples if index < len(parts) - 1 else lead
        pieces.append(gap(tail))
        cursor += tail
    return {'id': f'longgap-{kind}-{split}', 'split': split, 'language': 'mixed',
            'categories': ['longgap'], 'samples': np.concatenate(pieces), 'spans': spans,
            'text': '\n'.join(texts) + '\n', 'rttm': rttm, 'origin': 'synthetic', 'consent': 'synthetic',
            'annotation': 'synthetic_exact'}

def nonspeech_source(kind, split):
    rng = seeded('nonspeech', kind, split)
    count = NONSPEECH_SECONDS * RATE
    if kind == 'zero':
        samples = np.zeros(count, dtype='<i2')
    else:
        samples = to_int16(scaled_noise(kind, count, rng, NONSPEECH_RMS[kind] * 32768))
    return {'id': f'nonspeech-{kind}-{split}', 'split': split, 'language': 'none',
            'categories': ['nonspeech'], 'samples': samples, 'spans': [], 'text': '', 'rttm': [],
            'origin': 'synthetic', 'consent': 'synthetic', 'annotation': 'synthetic_exact'}

FILE_KEYS = ('audio', 'reference_text', 'rttm', 'speech_rttm')

def item_hashes(out_dir, item):
    return {key: sha(Path(out_dir) / item[key]) for key in FILE_KEYS}

def build_items(base, manifest, out_dir, spec):
    """Write every item and return the manifest records with the hashes of all four files."""
    out_dir = Path(out_dir)
    for name in ('audio', 'reference', 'rttm', 'speech', 'sources'):
        (out_dir / name).mkdir(parents=True, exist_ok=True)
    sources = load_sources(Path(base), manifest)
    for language in ('ru', 'en'):
        for split in ('calibration', 'test'):
            sources.append(short_source(language, split, out_dir / 'sources', spec))
    items = []

    def emit(identity, source, samples, spans, rttm, text, extra):
        audio_path = out_dir / 'audio' / f'{identity}.wav'
        write_int16(audio_path, samples)
        (out_dir / 'speech' / f'{identity}.rttm').write_text(
            ''.join(sb.rttm_line(identity, 'speech', a, b) for a, b in vm.merge(spans)), encoding='utf-8')
        (out_dir / 'rttm' / f'{identity}.rttm').write_text(
            ''.join(sb.rttm_line(identity, speaker, a, b) for speaker, a, b in rttm), encoding='utf-8')
        (out_dir / 'reference' / f'{identity}.txt').write_text(text, encoding='utf-8')
        item = {
            'id': identity, 'split': source['split'], 'language': source['language'],
            'categories': source['categories'], 'origin': source['origin'], 'source': source['id'],
            'speakers': sorted({r[0] for r in rttm}), 'audio': f'audio/{identity}.wav',
            'reference_text': f'reference/{identity}.txt', 'rttm': f'rttm/{identity}.rttm',
            'speech_rttm': f'speech/{identity}.rttm', 'consent': source['consent'],
            'annotation': source['annotation'], 'duration': len(samples) / RATE, **extra}
        item['hashes'] = item_hashes(out_dir, item)
        items.append(item)
    for source in sources:
        for name, params in VARIANTS:
            identity = f"{source['id']}.{name}"
            samples = apply_variant(source['samples'], source['spans'], params, seeded('variant', identity))
            emit(identity, source, samples, source['spans'], source['rttm'], source['text'],
                 {'kind': 'variant', 'variant': name, 'family': name.split('-')[0], 'params': params})
    for source in long_sources(Path(base)):
        emit(source['id'], source, source['samples'], source['spans'], source['rttm'], source['text'],
             {'kind': 'meeting-long', 'variant': 'clean', 'family': 'meeting-long', 'params': {}})
    for split in ('calibration', 'test'):
        for kind in LONGGAP_KINDS:
            source = longgap_source(kind, split, sources)
            emit(source['id'], source, source['samples'], source['spans'], source['rttm'], source['text'],
                 {'kind': 'longgap', 'variant': kind, 'family': 'longgap', 'params': {'gap_s': LONGGAP_SECONDS}})
        for kind in ('white', 'pink', 'music', 'zero'):
            source = nonspeech_source(kind, split)
            emit(source['id'], source, source['samples'], [], [], '',
                 {'kind': 'nonspeech', 'variant': kind, 'family': 'nonspeech', 'params': {}})
    return items

def expected_layout(base_manifest):
    """{item id: (split, kind, variant, family, source, origin)} that the corpus must have, derived from
    the synthetic recognition manifest and the constants of this file. A saved corpus with another split or set is refused."""
    layout = {}

    def add(source, split, origin, variants):
        for name, kind, variant, family in variants:
            layout[f'{source}.{name}' if name else source] = (split, kind, variant, family, source, origin)
    plain = [(name, 'variant', name, name.split('-')[0]) for name, _ in VARIANTS]
    for record in base_manifest['records']:
        add(record['id'], record['split'], record['origin'], plain)
    for language in ('ru', 'en'):
        for split in ('calibration', 'test'):
            add(f'short-{language}-{split}', split, 'synthetic', plain)
    for split, names in LONG_TRACKS.items():
        for name in names:
            add(f'meeting-long-{name}', split, 'synthetic', [(None, 'meeting-long', 'clean', 'meeting-long')])
    for split in ('calibration', 'test'):
        for kind in LONGGAP_KINDS:
            add(f'longgap-{kind}-{split}', split, 'synthetic', [(None, 'longgap', kind, 'longgap')])
        for kind in ('white', 'pink', 'music', 'zero'):
            add(f'nonspeech-{kind}-{split}', split, 'synthetic', [(None, 'nonspeech', kind, 'nonspeech')])
    return layout

def corpus_problems(out_dir, manifest, base_manifest_sha, base_manifest=None, base=None):
    """Hash check of every file of every item and of the synthetic recognition manifest, plus the composition: the set of
    items, the split, kind, variant and origin of each, and the hashes of the timing inputs."""
    problems = []
    if manifest.get('base_manifest_sha256') != base_manifest_sha:
        problems.append('the synthetic recognition manifest changed since this corpus was built')
    for item in manifest['items']:
        for key, digest in item_hashes(out_dir, item).items():
            if item['hashes'].get(key) != digest:
                problems.append(f"{item['id']}: {key} changed on disk")
    if base_manifest is not None:
        wanted = expected_layout(base_manifest)
        saved = {i['id']: i for i in manifest['items']}
        if len(saved) != len(manifest['items']):
            problems.append('the corpus manifest repeats an item id')
        for name in sorted(set(wanted) ^ set(saved)):
            problems.append(f'{name}: item is not in both the expected layout and the corpus')
        for name in sorted(set(wanted) & set(saved)):
            item = saved[name]
            actual = (item['split'], item['kind'], item['variant'], item['family'], item['source'],
                      item['origin'])
            if actual != wanted[name]:
                problems.append(f'{name}: split, kind, variant, family, source or origin differs from the layout')
        by_source = {}
        for item in manifest['items']:
            by_source.setdefault(item['source'], set()).add(item['split'])
        problems += [f'{name}: one source in two splits' for name, splits in by_source.items() if len(splits) > 1]
    if base is not None:
        if manifest.get('timing_spec_sha256') != sha(tb.SPEC_PATH):
            problems.append('the timing timing spec changed since this corpus was built')
        try:
            current = long_inputs(base)
        except SystemExit as error:
            problems.append(str(error))
        else:
            if manifest.get('long_inputs') != current:
                problems.append('the timing truth files or audio changed since this corpus was built')
    return problems

def build_corpus(base, out_dir, spec, regenerate=False):
    base, out_dir = Path(base), Path(out_dir)
    base_manifest, problems = base_problems(base, spec)
    if problems:
        raise SystemExit('The synthetic recognition corpus is not valid; nothing was read:\n' + '\n'.join(problems[:12]))
    base_sha = sha(base / 'corpus.json')
    manifest_path = out_dir / 'vad-corpus.json'
    if manifest_path.is_file() and not regenerate:
        manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
        stale = corpus_problems(out_dir, manifest, base_sha, base_manifest, base)
        if stale:
            raise SystemExit('Saved VAD corpus does not match its inputs (use --regenerate):\n'
                             + '\n'.join(stale[:12]))
        return manifest
    items = build_items(base, base_manifest, out_dir, spec)
    manifest = {'banner': BANNER, 'seed': SEED, 'sample_rate': RATE,
                'speech_method': sb.SPEECH_METHOD + '; short answers, long-gap and 30-minute items use '
                                                    'clip edges',
                'base_manifest_sha256': base_sha, 'spec_sha256': sb.spec_sha256(spec),
                'timing_spec_sha256': sha(tb.SPEC_PATH), 'long_inputs': long_inputs(base),
                'variants': [v[0] for v in VARIANTS], 'items': items}
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=1) + '\n', encoding='utf-8')
    built = corpus_problems(out_dir, manifest, base_sha, base_manifest, base)
    if built:
        raise SystemExit('The corpus that was just built fails its own check:\n' + '\n'.join(built[:12]))
    return manifest

def setting(system, threshold, negative, min_speech, min_silence, pad):
    name = f'{system}|t{threshold:g}|n{negative:g}|ms{min_speech:g}|sl{min_silence:g}|p{pad:g}'
    return {'name': name, 'system': system, 'threshold': threshold, 'negative': negative,
            'min_speech': min_speech, 'min_silence': min_silence, 'pad': pad}

AS_IS = {'C': setting('C', 0.5, 0.35, 0.25, 0.1, 0.03)}

def silero_package_dir():
    spec = importlib.util.find_spec('silero_vad')
    if spec is None or not spec.submodule_search_locations:
        raise SystemExit('silero-vad is not installed in this venv (see scripts/evaluation/bench-silero-coreml.sh)')
    return Path(spec.submodule_search_locations[0])

class _Anything:
    def __call__(self, *args, **kwargs):
        return _Anything()

    def __getattr__(self, name):
        return _Anything()

def load_official_segmenter(package_dir, expected_sha=C_UTILS_SHA256):
    """Load `get_speech_timestamps_from_probs` from the official wheel without torch: the function is
    plain Python, only the module header imports torch, so a stub stands in for it during import.
    The source is hashed first and the same bytes are compiled, so a changed file never runs."""
    source = (package_dir / 'utils_vad.py').read_bytes()
    if hashlib.sha256(source).hexdigest() != expected_sha:
        raise SystemExit('utils_vad.py differs from the pinned silero-vad 6.3 file; it was not executed')
    stub = types.ModuleType('torch')
    stub.__getattr__ = lambda name: _Anything()
    saved = sys.modules.get('torch')
    sys.modules['torch'] = stub
    try:
        module = types.ModuleType('silero_utils_vad')
        exec(compile(source, str(package_dir / 'utils_vad.py'), 'exec'), module.__dict__)
    finally:
        if saved is None:
            del sys.modules['torch']
        else:
            sys.modules['torch'] = saved
    return module.get_speech_timestamps_from_probs

def c_provenance(package_dir):
    version = importlib.metadata.version('silero-vad')
    onnx = package_dir / 'data' / 'silero_vad.onnx'
    problems = []
    if version != C_VERSION:
        problems.append(f'silero-vad is {version}, expected {C_VERSION}')
    if sha(onnx) != C_ONNX_SHA256:
        problems.append('silero_vad.onnx sha256 differs from the pinned one')
    if problems:
        raise SystemExit('; '.join(problems))
    import onnxruntime
    return {'package': f'silero-vad {version}',
            'wheel_sha256_pinned': C_WHEEL_SHA256, 'wheel_check': 'hash-pinned environment in bench-silero-coreml.sh',
            'utils_vad_sha256': C_UTILS_SHA256, 'onnx_file': 'data/silero_vad.onnx',
            'onnx_sha256': C_ONNX_SHA256, 'onnxruntime': onnxruntime.__version__,
            'providers': ['CPUExecutionProvider'], 'frame_seconds': 512 / RATE, 'sample_rate': RATE}

def onnx_probabilities(session, samples):
    signal = samples.astype(np.float32) / 32768.0
    state = np.zeros((2, 1, 128), np.float32)
    context = np.zeros((1, 64), np.float32)
    sr = np.array(16000, dtype='int64')
    probabilities = []
    for start in range(0, len(signal), 512):
        chunk = signal[start:start + 512]
        if len(chunk) < 512:
            chunk = np.pad(chunk, (0, 512 - len(chunk)))
        data = np.concatenate([context, chunk[None]], axis=1)
        output, state = session.run(None, {'input': data, 'state': state, 'sr': sr})
        context = data[:, -64:]
        probabilities.append(float(output[0][0]))
    return probabilities

def c_segments(segmenter, probabilities, sample_count, config):
    found = segmenter(
        probabilities, sampling_rate=RATE, threshold=config['threshold'], neg_threshold=config['negative'],
        min_speech_duration_ms=round(config['min_speech'] * 1000),
        min_silence_duration_ms=round(config['min_silence'] * 1000),
        speech_pad_ms=round(config['pad'] * 1000), return_seconds=True, time_resolution=3,
        audio_length_samples=sample_count)
    return [(g['start'], g['end']) for g in found]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['prepare'])
    parser.add_argument('--regenerate', action='store_true')
    args = parser.parse_args(argv)
    target = DEFAULT_BASE / 'vad'
    target.mkdir(parents=True, exist_ok=True)
    manifest = build_corpus(DEFAULT_BASE, target, sb.load_spec(), args.regenerate)
    print(f"Prepared {len(manifest['items'])} synthetic items in the local cache.")
    return 0


if __name__ == '__main__':
    sys.exit(main())
