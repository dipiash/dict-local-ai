#!/usr/bin/env python3
"""Generate a reproducible synthetic RU/EN benchmark with macOS `say` and score the app on it.

The audio, exact reference texts and RTTM labels come from the generator itself, so the labels
are exact. The result still says nothing about real speech: reports are marked synthetic."""
import argparse
import array
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
import wave

sys.path.insert(0, str(Path(__file__).resolve().parent))
import corpus  # noqa: E402
import score  # noqa: E402
import perturbation  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
SPEC_PATH = Path(__file__).resolve().parent / 'corpus' / 'synthetic-spec.json'
DEFAULT_OUT = Path.home() / 'Library' / 'Caches' / 'dict-local-ai' / 'bench'
RECOGNIZER = ROOT / 'scripts' / 'development' / 'recognize-audio.sh'
BANNER = ('SYNTHETIC benchmark: macOS "say" voices. Labels are exact, but this is not '
          'evidence of quality on real speech.')
SILENCE_FLOOR = 0.02
SCORER_VERSION = 3
SPEECH_METHOD = ('amplitude heuristic: a quiet run (|sample| <= 2% of the mix peak) of at least 0.1 s is a '
                 'pause; not independently annotated, so it cannot measure recall of quiet speech')
DEFAULT_MIN_PAUSE = 0.1
SAY_TIMEOUT_SECONDS = 60


class DiarizationUnavailable(RuntimeError):
    pass


def spec_sha256(spec):
    return hashlib.sha256(json.dumps(spec, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def load_spec(path=SPEC_PATH):
    return json.loads(Path(path).read_text(encoding='utf-8'))


def trim_silence(samples):
    """Cut leading and trailing silence so the RTTM turn equals the voiced span."""
    peak = max((abs(x) for x in samples), default=0)
    if peak == 0:
        return samples[:0]
    floor = max(1, int(peak * SILENCE_FLOOR))
    first = next(i for i, x in enumerate(samples) if abs(x) > floor)
    last = len(samples) - next(i for i, x in enumerate(reversed(samples)) if abs(x) > floor)
    return samples[first:last]


def speech_spans(samples, min_pause_samples):
    """Voiced spans (start, end) in samples of a trimmed clip; quiet runs that are at least
    min_pause_samples long are pauses, shorter ones stay inside speech."""
    peak = max((abs(x) for x in samples), default=0)
    floor = max(1, int(peak * SILENCE_FLOOR))
    spans, begin, quiet_from = [], None, None
    for index, value in enumerate(samples):
        if abs(value) > floor:
            if begin is None:
                begin = index
            quiet_from = None
        elif begin is not None:
            if quiet_from is None:
                quiet_from = index
            if index + 1 - quiet_from >= min_pause_samples:
                spans.append((begin, quiet_from))
                begin, quiet_from = None, None
    if begin is not None:
        spans.append((begin, len(samples) if quiet_from is None else quiet_from))
    return spans


def read_wav(path):
    with wave.open(str(path), 'rb') as audio:
        samples = array.array('h')
        samples.frombytes(audio.readframes(audio.getnframes()))
        if sys.byteorder == 'big':
            samples.byteswap()
        return samples, audio.getframerate()


def write_speech_rttm(audio_path, rttm_path, uri, min_pause=DEFAULT_MIN_PAUSE):
    """Speech labels of the final mix: quiet runs of at least min_pause seconds are pauses."""
    samples, rate = read_wav(audio_path)
    spans = speech_spans(samples, int(round(min_pause * rate)))
    Path(rttm_path).write_text(
        ''.join(rttm_line(uri, 'speech', a / rate, b / rate) for a, b in spans), encoding='utf-8')


def plan_layout(layout, durations, rng, gap, overlap, lead):
    """Return a start time in seconds for every turn. Odd turns overlap in `overlap` layouts."""
    starts, end_max, previous_end = [], lead, lead
    for index, duration in enumerate(durations):
        if index == 0:
            start = lead
        elif layout == 'overlap' and index % 2 == 1:
            shift = min(rng.uniform(*overlap), 0.6 * duration, 0.6 * durations[index - 1])
            start = previous_end - shift
        else:
            start = end_max + rng.uniform(*gap)
        start = round(start, 3)
        starts.append(start)
        previous_end = start + duration
        end_max = max(end_max, previous_end)
    return starts


def mix(clips, rate, total_seconds):
    """Sum int16 clips given as (start_second, samples) into one clipped int16 track."""
    mixed = array.array('i', bytes(4 * int(round(total_seconds * rate))))
    for start, samples in clips:
        offset = int(round(start * rate))
        for index, value in enumerate(samples):
            mixed[offset + index] += value
    return array.array('h', (max(-32768, min(32767, v)) for v in mixed))


def say_command(profile, text, path, rate):
    spoken = f"[[pbas {profile['pbas']}]] {text}" if 'pbas' in profile else text
    return ['say', '-v', profile['voice'], '-r', str(profile['rate']),
            '-o', str(path), f'--data-format=LEI16@{rate}', spoken]


def render_utterance(profile, text, rate, workdir):
    path = Path(workdir) / 'utterance.wav'
    try:
        subprocess.run(say_command(profile, text, path, rate), check=True, timeout=SAY_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f'Speech synthesis timed out after {SAY_TIMEOUT_SECONDS} seconds') from None
    with wave.open(str(path), 'rb') as audio:
        if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (rate, 1, 2):
            raise RuntimeError('say did not produce 16-bit mono audio at the requested rate')
        samples = array.array('h')
        samples.frombytes(audio.readframes(audio.getnframes()))
    return trim_silence(samples)


def write_wav(path, samples, rate):
    with wave.open(str(path), 'wb') as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(rate)
        if sys.byteorder == 'big':
            samples = array.array('h', samples)
            samples.byteswap()
        audio.writeframes(samples.tobytes())


def rttm_line(uri, speaker, start, end):
    return f'SPEAKER {uri} 1 {start:.3f} {end - start:.3f} <NA> <NA> {speaker} <NA> <NA>\n'


def generate_item(item, spec, out_dir):
    rate = spec['sample_rate']
    rng = random.Random(f"{spec['seed']}:{item['id']}")
    clips = []
    with tempfile.TemporaryDirectory() as workdir:
        for turn in item['turns']:
            clips.append(render_utterance(spec['profiles'][turn['speaker']], turn['text'], rate, workdir))
    durations = [len(c) / rate for c in clips]
    starts = plan_layout(item['layout'], durations, rng, item.get('gap_seconds', spec['gap_seconds']),
                         item.get('overlap_seconds', spec['overlap_seconds']), spec['lead_seconds'])
    ends = [s + d for s, d in zip(starts, durations)]
    track = mix(list(zip(starts, clips)), rate, max(ends) + spec['tail_seconds'])
    audio_path = out_dir / 'audio' / f"{item['id']}.wav"
    write_wav(audio_path, track, rate)
    write_speech_rttm(audio_path, out_dir / 'speech' / f"{item['id']}.rttm", item['id'])
    order = sorted(range(len(starts)), key=lambda i: starts[i])
    (out_dir / 'reference').joinpath(f"{item['id']}.txt").write_text(
        '\n'.join(item['turns'][i]['text'] for i in order) + '\n', encoding='utf-8')
    (out_dir / 'rttm').joinpath(f"{item['id']}.rttm").write_text(
        ''.join(rttm_line(item['id'], item['turns'][i]['speaker'], starts[i], ends[i]) for i in order),
        encoding='utf-8')
    return hashlib.sha256(audio_path.read_bytes()).hexdigest()


def spec_dependent_families(spec):
    """Test items that share a voice family with calibration, computed from the spec voices."""
    profiles = spec['profiles']

    def voices(item):
        return {profiles[t['speaker']]['voice'] for t in item['turns']}
    calibration = set().union(*(voices(i) for i in spec['items'] if i['split'] == 'cal'))
    shared = {i['id']: sorted(voices(i) & calibration) for i in spec['items'] if i['split'] == 'test'}
    return {name: families for name, families in shared.items() if families}


def manifest_spec_problems(manifest, spec):
    """Differences between the saved manifest and what the spec defines (split, language,
    categories, speakers, voices, dependency flags)."""
    problems = []
    dependent = spec_dependent_families(spec)
    wanted = {i['id']: build_record(i, spec, None) for i in spec['items']}
    saved = {r.get('id'): r for r in manifest.get('records', [])}
    for name in sorted(set(wanted) ^ set(saved), key=str):
        problems.append(f'{name}: record is not in both the spec and the manifest')
    for name in sorted(set(wanted) & set(saved)):
        expected = {k: v for k, v in wanted[name].items() if k != 'audio_sha256'}
        actual = {k: v for k, v in saved[name].items() if k not in ('audio_sha256', 'shared_voice_families')}
        if expected != actual:
            keys = sorted(k for k in set(expected) | set(actual) if expected.get(k) != actual.get(k))
            problems.append(f"{name}: manifest differs from spec in {', '.join(keys)}")
        if saved[name].get('shared_voice_families', []) != dependent.get(name, []):
            problems.append(f'{name}: shared_voice_families differs from the voices in the spec')
    voices = {n: {'family': p['voice']} for n, p in spec['profiles'].items()}
    if manifest.get('speakers') != voices:
        problems.append('speaker voice families differ from the spec')
    return problems


def manifest_sha256(manifest):
    return hashlib.sha256(json.dumps(manifest, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def build_record(item, spec, digest):
    speakers = sorted({t['speaker'] for t in item['turns']})
    return {
        'id': item['id'], 'language': item['language'], 'categories': item['categories'],
        'split': 'calibration' if item['split'] == 'cal' else item['split'],
        'origin': 'synthetic', 'source': item['source'], 'speakers': speakers,
        'audio': f"audio/{item['id']}.wav", 'audio_sha256': digest,
        'reference_text': f"reference/{item['id']}.txt", 'rttm': f"rttm/{item['id']}.rttm",
        'speech_rttm': f"speech/{item['id']}.rttm",
        'consent': 'synthetic', 'annotation': 'synthetic_exact',
    }


def generate(spec, out_dir):
    out_dir = Path(out_dir)
    for name in ('audio', 'reference', 'rttm', 'speech'):
        (out_dir / name).mkdir(parents=True, exist_ok=True)
    records = [build_record(item, spec, generate_item(item, spec, out_dir)) for item in spec['items']]
    families = {name: {'family': p['voice']} for name, p in spec['profiles'].items()}
    manifest = {
        'schema_version': corpus.SCHEMA_VERSION, 'corpus_id': 'synthetic-say', 'seed': spec['seed'],
        'spec_sha256': spec_sha256(spec),
        'generator': {'tool': 'macOS say', 'macos': platform.mac_ver()[0], 'banner': BANNER,
                      'speech_rttm_method': SPEECH_METHOD},
        'speakers': families, 'records': records,
    }
    shared_by_item = spec_dependent_families(spec)
    for record in records:
        if record['id'] in shared_by_item:
            record['shared_voice_families'] = shared_by_item[record['id']]
    (out_dir / 'corpus.json').write_text(
        json.dumps(manifest, ensure_ascii=False, indent=1) + '\n', encoding='utf-8')
    return manifest


def diarization_error(reference_turns, hypothesis_turns, duration):
    """Components of DER with the same policy as score.py (no collar, overlap counted)."""
    try:
        from pyannote.core import Annotation, Segment, Timeline
        from pyannote.metrics.diarization import DiarizationErrorRate
    except ImportError as error:
        raise DiarizationUnavailable(
            'pyannote.metrics is missing; run via task bench:synthetic or '
            'pip install -r scripts/evaluation/requirements.txt') from error
    reference, hypothesis = Annotation(uri='x'), Annotation(uri='x')
    for index, (speaker, start, end) in enumerate(reference_turns):
        reference[Segment(start, end), index] = speaker
    for index, (speaker, start, end) in enumerate(hypothesis_turns):
        if end > start:
            hypothesis[Segment(start, end), index] = speaker
    metric = DiarizationErrorRate(collar=0.0, skip_overlap=False)
    detail = metric(reference, hypothesis, uem=Timeline(segments=[Segment(0, duration)]), detailed=True)
    return {'total': float(detail['total']), 'confusion': float(detail['confusion']),
            'missed': float(detail['missed detection']), 'false_alarm': float(detail['false alarm'])}


def diarizer_turns(report):
    """Diarizer intervals (the audit rawTurns, as score.py uses). None when the key is absent
    (no audit); an empty list is a valid empty hypothesis."""
    turns = report.get('diarizer_turns')
    if not isinstance(turns, list):
        return None
    return [(t['id'], t['start'], t['end']) for t in turns]


def transcript_turns(report):
    return [(s['speaker'], s['start'], s['end']) for s in report.get('segments', [])
            if s.get('speaker') is not None]


def score_record(record, base, report):
    """WER from transcript text; `der_parts` from diarizer turns, `der_transcript_parts` from
    transcript segments (a different quantity: it moves with ASR word timing and attribution)."""
    text = ' '.join(s['text'] for s in report.get('segments', []))
    reference = (base / record['reference_text']).read_text(encoding='utf-8')
    if not score.normalize(reference):
        raise ValueError(f"{record['id']}: reference has no words after normalization")
    edits = score.word_edits(reference, text)
    row = {'id': record['id'], 'split': record['split'], 'language': record['language'],
           'categories': record['categories'], 'usage': corpus.usage(record),
           'shared_voice_families': record.get('shared_voice_families', []),
           'ref_words': edits['hits'] + edits['sub'] + edits['del'],
           'sub': edits['sub'], 'ins': edits['ins'], 'del': edits['del'],
           'audio_seconds': (report.get('input') or {}).get('duration')}
    row['wer'] = (edits['sub'] + edits['ins'] + edits['del']) / row['ref_words']
    row['bag_errors'] = score.bag_edits(reference, text)['errors']
    row['wer_bag'] = row['bag_errors'] / row['ref_words']
    duration = row['audio_seconds'] or corpus.wav_duration(base / record['audio']) or 0.0
    reference_turns = corpus.read_rttm(base / record['rttm'])
    row['der_parts'] = row['der_transcript_parts'] = None
    try:
        hypothesis = diarizer_turns(report)
        if hypothesis is None:
            row['der_unavailable'] = 'recognizer report has no diarizer_turns'
        else:
            row['der_parts'] = diarization_error(reference_turns, hypothesis, duration)
        row['der_transcript_parts'] = diarization_error(
            reference_turns, transcript_turns(report), duration)
    except DiarizationUnavailable as error:
        row['der_unavailable'] = str(error)
    return row


def pooled_der(rows, key):
    parts = [r[key] for r in rows]
    if not rows or not all(parts):
        return {}
    total = sum(p['total'] for p in parts)
    names = ('confusion', 'missed', 'false_alarm')
    sums = {n: sum(p[n] for p in parts) for n in names}
    return {**sums, 'reference_speech_seconds': total,
            'der': sum(sums.values()) / total if total else None}


def aggregate(rows):
    ref = sum(r['ref_words'] for r in rows)
    errors = sum(r['sub'] + r['ins'] + r['del'] for r in rows)
    result = {'records': len(rows), 'ref_words': ref, 'sub': sum(r['sub'] for r in rows),
              'ins': sum(r['ins'] for r in rows), 'del': sum(r['del'] for r in rows),
              'wer': errors / ref if ref else None}
    result['wer_bag'] = (sum(r['bag_errors'] for r in rows) / ref
                         if ref and all('bag_errors' in r for r in rows) else None)
    diarizer = pooled_der(rows, 'der_parts')
    result.update(diarizer)
    result.setdefault('der', None)
    result['der_transcript'] = pooled_der(rows, 'der_transcript_parts').get('der')
    audio = sum(r['audio_seconds'] or 0 for r in rows)

    def pooled(key):
        values = [r.get(key) for r in rows]
        return sum(values) if rows and all(v is not None for v in values) else None
    wall, processing = pooled('wall_seconds'), pooled('processing_seconds')
    result.update({'audio_seconds': audio, 'wall_seconds': wall, 'processing_seconds': processing,
                   'rtf': processing / audio if processing is not None and audio else None,
                   'rtf_wall': wall / audio if wall is not None and audio else None,
                   'dependent_records': sum(1 for r in rows if r['shared_voice_families'])})
    return result


def score_variant(record, base, run_dir, variant, mode, binary, extra):
    """Recognize one perturbed copy of the record and score it against the original labels.
    Returns (row, None) or (None, reason)."""
    samples, rate = read_wav(base / record['audio'])
    audio = run_dir / f"{record['id']}.{variant['name']}.wav"
    write_wav(audio, perturbation.apply(samples, rate, variant), rate)
    output = run_dir / f"{record['id']}.{variant['name']}.json"
    try:
        status, _, tail = recognize(audio, mode, output, binary=binary, extra=extra)
    finally:
        audio.unlink(missing_ok=True)
    if status != 0:
        return None, f"{record['id']} {variant['name']}: recognizer exit {status}: {tail.strip()}"
    report = load_json(output)
    if report is None:
        return None, f"{record['id']} {variant['name']}: no recognition output at {output}"
    return score_record(record, base, perturbation.unshift(report, variant['phase_ms'] / 1000)), None


def perturbation_result(rows, variant_rows, n, selected_ids):
    """Pooled metrics of every variant that covers all selected records, then their median and spread."""
    wanted = sorted(selected_ids)
    per_variant = {}
    incomplete = []
    for variant in perturbation.variants(n):
        name = variant['name']
        picked = rows if name == 'original' else variant_rows.get(name, [])
        if sorted(r['id'] for r in picked) == wanted:
            per_variant[name] = aggregate(picked)
        else:
            incomplete.append(name)
    keys = ('wer', 'der', 'der_transcript')
    return {'requested': n, 'incomplete': incomplete,
            'per_variant': {name: {k: agg.get(k) for k in keys} for name, agg in per_variant.items()},
            'summary': {k: perturbation.summarize([agg.get(k) for agg in per_variant.values()]) for k in keys},
            'rule': 'accept a change only if the median is better and the spread does not grow '
                    '(docs/evaluation-corpus.md, Perturbation protocol)'}


def perturbation_text(result):
    lines = ['', f"Perturbations ({len(result['per_variant'])} of {result['requested']} variants complete):"]
    for key, stats in result['summary'].items():
        if stats['n']:
            lines.append(f"  {key}: median {stats['median']:.4f}, spread {stats['spread']:.4f} (n={stats['n']})")
    if result['incomplete']:
        lines.append(f"  incomplete variants, not counted: {', '.join(result['incomplete'])}")
    return '\n'.join(lines) + '\n'


def build_groups(rows):
    groups = {}
    categories = sorted({c for r in rows for c in r['categories']})
    languages = sorted({r['language'] for r in rows})
    for split in ['all'] + sorted({r['split'] for r in rows}):
        subset = [r for r in rows if split == 'all' or r['split'] == split]
        slices = [('all', subset),
                  ('without:overlap', [r for r in subset if 'overlap' not in r['categories']]),
                  ('voice_family:shared_with_calibration', [r for r in subset if r['shared_voice_families']]),
                  ('voice_family:independent',
                   [r for r in subset if not r['shared_voice_families'] and r['split'] == 'test'])]
        slices += [(f'category:{c}', [r for r in subset if c in r['categories']]) for c in categories]
        slices += [(f'language:{x}', [r for r in subset if r['language'] == x]) for x in languages]
        for name, picked in slices:
            if picked:
                groups[f'{split}|{name}'] = aggregate(picked)
    return groups


def git_state():
    def git(*args):
        return subprocess.run(['git', *args], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    return {'sha': git('rev-parse', 'HEAD') or 'unknown', 'dirty': bool(git('status', '--porcelain'))}


def recognize(audio, mode, output, timeout=1800, binary=None, extra=()):
    started = time.monotonic()
    env = {**os.environ, 'DICT_RECOGNIZER_BINARY': str(binary)} if binary else None
    process = subprocess.run(['bash', str(RECOGNIZER), str(audio), mode, str(output), *extra],
                             cwd=ROOT, capture_output=True, text=True, timeout=timeout, env=env)
    return process.returncode, time.monotonic() - started, process.stderr[-500:]


def file_sha(path):
    path = Path(path)
    return corpus.sha256_file(path) if path.is_file() else None


def record_hashes(record, base):
    keys = {'audio': 'audio', 'reference': 'reference_text', 'rttm': 'rttm', 'speech_rttm': 'speech_rttm'}
    return {name: file_sha(base / record[key]) for name, key in keys.items() if key in record}


def processing_seconds(timings, mode):
    """Recognition time from CLI timings: no build and no cold model load."""
    keys = ('feed_and_decode', 'finish_and_final_alignment') if mode == 'meeting' else ('recognize_total',)
    values = [(timings or {}).get(key) for key in keys]
    ok = all(isinstance(v, (int, float)) and not isinstance(v, bool) for v in values)
    return sum(values) if ok else None


def build_recognizer():
    """Build the recognizer once and return the folder with the executable, or None."""
    base = ['/usr/bin/arch', '-arm64', 'swift', 'build', '--scratch-path', '.build/apple-silicon',
            '--arch', 'arm64']
    try:
        built = subprocess.run(base + ['--product', 'DictLocalAI'], cwd=ROOT, capture_output=True, timeout=3600)
        done = subprocess.run(base + ['--show-bin-path'], cwd=ROOT, capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError):
        return None
    if built.returncode != 0 or done.returncode != 0 or not done.stdout.strip():
        return None
    return Path(done.stdout.strip())


def prepare_recognizer(run_dir):
    """Copy the built executable (and its resource bundles) into the run folder and hash the copy.
    Every record of the run then uses this copy, so a rebuild in the shared folder cannot change
    what was measured or its fingerprint. Returns (path, sha256) or None."""
    source = build_recognizer()
    if source is None or not (source / 'DictLocalAI').is_file():
        return None
    target = Path(run_dir) / 'recognizer'
    target.mkdir(parents=True)
    for bundle in source.glob('*.bundle'):
        shutil.copytree(bundle, target / bundle.name)
    copy = target / 'DictLocalAI'
    shutil.copy2(source / 'DictLocalAI', copy)
    copy.chmod(0o555)
    return copy, corpus.sha256_file(copy)


def provenance_problems(meta, record, base, spec_hash, manifest_hash, mode):
    """Reasons why a saved recognizer output must not be scored against the current corpus."""
    if meta is None:
        return ['no provenance file for the saved output']
    problems = []
    for name, digest in record_hashes(record, base).items():
        if meta.get('hashes', {}).get(name) != digest:
            problems.append(f'{name} differs from the one that was recognized')
    if meta.get('spec_sha256') != spec_hash:
        problems.append('spec differs from the one that was recognized')
    if meta.get('manifest_sha256') != manifest_hash:
        problems.append('manifest (split, language, categories, speakers, voices) differs '
                        'from the one that was recognized')
    if meta.get('mode') != mode:
        problems.append(f"saved output is mode {meta.get('mode')}, not {mode}")
    return problems


def build_problems(rows):
    """Records scored together must come from one recognizer build and one set of models."""
    problems = []
    if any(not r.get('binary_sha256') for r in rows):
        problems.append('a record has no recognizer build fingerprint')
    builds = {r.get('binary_sha256') for r in rows}
    if len(builds) > 1:
        problems.append('records come from different recognizer builds: '
                        + ', '.join(sorted(str(b)[:12] for b in builds)))
    models = {json.dumps(r['models'], sort_keys=True) for r in rows}
    if len(models) > 1:
        problems.append('records were recognized with different models')
    return problems


def percent(value):
    return 'n/a' if value is None else f'{100 * value:.1f}%'


def number(value):
    return 'n/a' if value is None else f'{value:.2f}'


def render_text(report):
    code = report['code']
    lines = [BANNER, '',
             f"build {str(code.get('binary_sha256'))[:12]} (HEAD {code['sha'][:12]}"
             f"{' +uncommitted changes' if code['dirty'] else ''}) | runs {', '.join(report['runs'])}"
             f" | mode {report['mode']} | seed {report['seed']} | records {len(report['records'])}"
             f" | failed {len(report['failures'])}",
             f"scorer v{report['scorer']['version']} | models "
             + ', '.join(f"{k} {v.get('revision')}" for k, v in sorted(report['models'].items())),
             'valid_for_quality_claims: false (synthetic)',
             'DER = diarizer intervals; DERt = transcript segments (different quantity).',
             'RTF = CLI processing time / audio (no build, no cold model load); '
             'RTFw = full wall time of the recognizer command / audio.',
             'WER (linear): the reference is one sequence of whole turns in start order, so when two voices overlap '
             'and the recognizer interleaves them, the order costs errors. WERbag ignores word order (a floor); '
             'the without:overlap rows are the WER without overlapped layouts.',
             f"Speech labels (speech/*.rttm): {SPEECH_METHOD}.", '']
    lines += [f'WARNING: {w}' for w in report['warnings']]
    lines += [f'NOTE: {n}' for n in report['notes']]
    lines += ['', f"{'group':<44}{'n':>3}{'words':>7}{'WERlin':>8}{'WERbag':>8}{'DER':>8}{'DERt':>8}{'RTF':>7}{'RTFw':>7}"]
    for key, g in report['groups'].items():
        mark = '*' if g['dependent_records'] and key.split('|')[0] != 'calibration' else ' '
        lines.append(f"{key:<44}{g['records']:>3}{g['ref_words']:>7}{percent(g['wer']):>8}"
                     f"{percent(g.get('wer_bag')):>8}{percent(g['der']):>8}{percent(g['der_transcript']):>8}"
                     f"{number(g['rtf']):>7}{number(g['rtf_wall']):>6}{mark}")
    lines.append('* includes test records whose voice family also appears in calibration '
                 '(not independent of calibration)')
    for failure in report['failures']:
        lines.append(f"FAILED {failure['id']}: {failure['reason']}")
    total = report['groups']['all|all']
    lines += ['', 'processing time: ' + ('n/a' if total['processing_seconds'] is None
                                         else f"{total['processing_seconds']:.0f} s")
              + ' | wall time of recognizer commands: '
              + ('n/a' if total['wall_seconds'] is None else f"{total['wall_seconds']:.0f} s")
              + f" | audio {total['audio_seconds']:.0f} s"]
    return '\n'.join(lines) + '\n'


def load_json(path):
    try:
        return json.loads(Path(path).read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return None


def refuse(title, messages):
    print(title, *messages, sep='\n', file=sys.stderr)
    return 2


def run(args):
    out_dir = Path(args.out)
    perturb = getattr(args, 'perturb', 0)
    if perturb and (args.mode != 'meeting' or args.no_recognize):
        return refuse('--perturb needs --mode meeting and a new recognition: it cannot rescore saved outputs.', [])
    spec = load_spec(args.spec or SPEC_PATH)
    spec_hash = spec_sha256(spec)
    manifest_path = out_dir / 'corpus.json'
    if args.no_recognize and (args.regenerate or not manifest_path.is_file()):
        return refuse('--no-recognize scores saved outputs of an existing corpus: it cannot be '
                      'combined with --regenerate and needs a ready corpus.', [])
    if not manifest_path.is_file() or args.regenerate:
        generate(spec, out_dir)
    manifest = corpus.load_manifest(manifest_path)
    if manifest.get('spec_sha256') != spec_hash:
        return refuse('The saved corpus was generated from a different spec; use --regenerate '
                      '(saved recognizer outputs of that corpus then no longer apply).', [])
    differences = manifest_spec_problems(manifest, spec)
    if differences:
        return refuse('The manifest does not match the spec:', differences)
    errors, warnings = corpus.validate_manifest(manifest, out_dir)
    if errors:
        return refuse('Corpus is invalid:', errors)
    manifest_hash = manifest_sha256(manifest)
    dependent = spec_dependent_families(spec)
    code = git_state()
    runs_root = out_dir / 'runs'
    if args.no_recognize:
        run_ids = list(dict.fromkeys(args.run or []))
        if not run_ids:
            return refuse('--no-recognize needs the run ids to score: --run RUN_ID [--run RUN_ID]', [])
        run_dirs = {rid: runs_root / rid for rid in run_ids}
        missing = [rid for rid, directory in run_dirs.items() if not directory.is_dir()]
        if missing:
            return refuse('Unknown runs:', missing)
    else:
        run_ids = [uuid.uuid4().hex[:12]]
        run_dirs = {run_ids[0]: runs_root / run_ids[0]}
        run_dirs[run_ids[0]].mkdir(parents=True)
        prepared = prepare_recognizer(run_dirs[run_ids[0]])
        if prepared is None:
            return refuse('Cannot build the recognizer to fix a copy for this run.', [])
        (run_dirs[run_ids[0]] / 'run.json').write_text(json.dumps({
            'run_id': run_ids[0], 'label': args.label, 'mode': args.mode, 'spec_sha256': spec_hash,
            'manifest_sha256': manifest_hash, 'binary_sha256': prepared[1],
            'started_at': time.strftime('%Y-%m-%dT%H:%M:%S%z')}, indent=1) + '\n', encoding='utf-8')
    label = args.label or '+'.join(run_ids)
    rows, failures, refusals, started = [], [], [], time.monotonic()
    variant_rows = {}
    selected_ids = []
    for record in manifest['records']:
        if corpus.usage(record) == 'excluded' or (args.split and record['split'] != args.split):
            continue
        selected_ids.append(record['id'])
        record = {**record, 'shared_voice_families': dependent.get(record['id'], [])}
        if args.no_recognize:
            holders = [rid for rid, d in run_dirs.items() if (d / f"{record['id']}.meta.json").is_file()]
            if len(holders) != 1:
                refusals.append(f"{record['id']}: saved in {len(holders)} of the given runs, need exactly one")
                continue
            run_id = holders[0]
            output = run_dirs[run_id] / f"{record['id']}.json"
            meta = load_json(run_dirs[run_id] / f"{record['id']}.meta.json")
            problems = provenance_problems(meta, record, out_dir, spec_hash, manifest_hash, args.mode)
            if not problems and meta.get('report_sha256') != file_sha(output):
                problems.append('saved recognizer output changed after the run')
            if problems:
                refusals.append(f"{record['id']}: " + '; '.join(problems))
                continue
            status, wall, tail = meta['exit_code'], meta['wall_seconds'], meta.get('stderr_tail', '')
        else:
            run_id = run_ids[0]
            output = run_dirs[run_id] / f"{record['id']}.json"
            status, wall, tail = recognize(out_dir / record['audio'], args.mode, output, binary=prepared[0],
                                           extra=args.recognizer_arg or ())
            meta = {'record': record['id'], 'run_id': run_id, 'mode': args.mode, 'spec_sha256': spec_hash,
                    'manifest_sha256': manifest_hash, 'hashes': record_hashes(record, out_dir),
                    'exit_code': status, 'wall_seconds': wall, 'stderr_tail': tail.strip(), 'code': code,
                    'binary_sha256': prepared[1], 'report_sha256': file_sha(output),
                    'recognizer_args': list(args.recognizer_arg or [])}
            (run_dirs[run_id] / f"{record['id']}.meta.json").write_text(
                json.dumps(meta, indent=1) + '\n', encoding='utf-8')
        if status != 0:
            failures.append({'id': record['id'], 'reason': f'recognizer exit {status}: {tail.strip()}'})
            continue
        report = load_json(output)
        if report is None:
            failures.append({'id': record['id'], 'reason': f'no recognition output at {output}'})
            continue
        row = score_record(record, out_dir, report)
        row.update(wall_seconds=wall, timings=report.get('timings', {}), models=report.get('models', {}),
                   processing_seconds=processing_seconds(report.get('timings'), args.mode),
                   run_id=run_id, binary_sha256=meta.get('binary_sha256'),
                   recognized_with={'sha': report.get('code_sha'), 'dirty': report.get('code_dirty')})
        rows.append(row)
        print(f"{record['id']}: WER {percent(row['wer'])}", flush=True)
        for variant in perturbation.variants(perturb)[1:] if perturb > 1 else []:
            scored, reason = score_variant(record, out_dir, run_dirs[run_id], variant, args.mode,
                                           prepared[0], args.recognizer_arg or ())
            if reason:
                failures.append({'id': record['id'], 'reason': reason})
            else:
                variant_rows.setdefault(variant['name'], []).append(scored)
    refusals += build_problems(rows)
    if refusals:
        return refuse('Refusing to score:', refusals)
    if not rows:
        print('No record was scored.', file=sys.stderr)
        return 1
    notes = [w for w in warnings if 'excluded from metrics' not in w]
    models = rows[0]['models']
    first = rows[0]['recognized_with']
    result = {'synthetic': True, 'valid_for_quality_claims': False, 'banner': BANNER,
              'code': {'sha': first['sha'] or 'unknown', 'dirty': bool(first['dirty']),
                       'binary_sha256': rows[0]['binary_sha256']},
              'runs': run_ids, 'mode': args.mode, 'seed': manifest['seed'], 'label': label,
              'spec_sha256': spec_hash, 'manifest_sha256': manifest_hash, 'models': models,
              'warnings': notes, 'notes': manifest.get('provenance_notes', []),
              'scorer': {'version': SCORER_VERSION, 'score_py_sha256': file_sha(Path(score.__file__))},
              'metric_policy': {
                  'collar': 0.0, 'skip_overlap': False,
                  'wer': 'score.word_edits (NFC, casefold, punctuation removed, Levenshtein)',
                  'wer_order': 'reference turns ordered by start time; in overlaps the recognizer '
                               'may order words differently, so read WER next to the without:overlap slice',
                  'der': 'diarizer intervals from the recognizer report (diarizer_turns = audit rawTurns)',
                  'der_transcript': 'transcript segments with a speaker label (not the diarizer output)',
                  'rttm': 'turn-level labels; pauses inside a turn count as speech there',
                  'speech_rttm': SPEECH_METHOD,
                  'rtf': 'CLI processing time (feed/decode and final alignment, or recognize_total) '
                         'divided by audio; rtf_wall also includes build and cold model load',
                  'voice_dependency': 'computed from the voices in the spec, not from manifest flags'},
              'groups': build_groups(rows), 'records': rows, 'failures': failures,
              'wall_seconds': time.monotonic() - started}
    if perturb > 1:
        result['perturbation'] = perturbation_result(rows, variant_rows, perturb, selected_ids)
    (out_dir / f'report-{label}.json').write_text(
        json.dumps(result, ensure_ascii=False, indent=1) + '\n', encoding='utf-8')
    text = render_text(result)
    if 'perturbation' in result:
        text += perturbation_text(result['perturbation'])
    (out_dir / f'report-{label}.txt').write_text(text, encoding='utf-8')
    print(text)
    return 1 if failures else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    gen = sub.add_parser('generate', help='write audio, references and RTTM')
    gen.add_argument('--out', type=Path, default=DEFAULT_OUT)
    gen.add_argument('--spec', type=Path, default=SPEC_PATH)
    bench = sub.add_parser('run', help='generate if needed, recognize and score')
    bench.add_argument('--out', type=Path, default=DEFAULT_OUT)
    bench.add_argument('--spec', type=Path, default=SPEC_PATH)
    bench.add_argument('--mode', choices=['file', 'meeting'], default='meeting')
    bench.add_argument('--split', choices=sorted(corpus.SPLITS))
    bench.add_argument('--label', help='name of the report files; the run itself gets its own id')
    bench.add_argument('--regenerate', action='store_true')
    bench.add_argument('--recognizer-arg', action='append',
                       help='extra option for the recognizer command (repeatable), e.g. an experimental flag')
    bench.add_argument('--perturb', type=int, default=0, metavar='N',
                       help='meeting mode: recognize N variants of every record (window grid shifted by 80 ms steps, '
                            '1-LSB noise with fixed seeds) and report the median and spread of WER and DER')
    bench.add_argument('--no-recognize', action='store_true', help='rescore saved recognition outputs')
    bench.add_argument('--run', action='append', help='run id to rescore (with --no-recognize), repeatable')
    args = parser.parse_args(argv)
    if args.command == 'generate':
        generate(load_spec(args.spec), args.out)
        print(f'Generated corpus in {args.out}')
        return 0
    return run(args)


if __name__ == '__main__':
    sys.exit(main())
