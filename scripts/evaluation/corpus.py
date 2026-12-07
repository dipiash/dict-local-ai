#!/usr/bin/env python3
"""Validate a WER/DER corpus manifest and decide which records may feed metrics."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import sys
import wave

sys.path.insert(0, str(Path(__file__).resolve().parent))
import score  # noqa: E402

SCHEMA_VERSION = 1
LANGUAGES = {'ru', 'en', 'mixed'}
CORE_CATEGORIES = {'technical', 'qa', 'similar_voices', 'overlap'}
DIARIZATION_CATEGORIES = {'short_reply', 'multi_speaker', 'single_speaker', 'rapid_exchange', 'return'}
REAL_CLIP_CATEGORIES = {'scripted', 'spontaneous'}
CATEGORIES = CORE_CATEGORIES | DIARIZATION_CATEGORIES | REAL_CLIP_CATEGORIES
SPLITS = {'calibration', 'test'}
ORIGINS = {'real', 'synthetic'}
CONSENT = {'granted', 'not_granted', 'synthetic'}
ANNOTATION = {'verified', 'unverified', 'synthetic_exact'}
REQUIRED = ('id', 'language', 'categories', 'split', 'origin', 'source', 'speakers',
            'audio', 'reference_text', 'rttm', 'consent', 'annotation')
ID_PATTERN = re.compile(r'^[A-Za-z0-9._-]+$')


def usage(record):
    """excluded: no metrics. unverified: diagnostic only. verified: real ground truth.
    synthetic: exact labels from generation, not proof for real speech."""
    if record.get('consent') not in ('granted', 'synthetic'):
        return 'excluded'
    annotation = record.get('annotation')
    if annotation == 'verified':
        return 'verified'
    if annotation == 'synthetic_exact':
        return 'synthetic'
    return 'unverified'


def valid_for_quality_claims(record):
    return usage(record) == 'verified'


def read_rttm(path):
    """Return (speaker, start, end) turns; raise ValueError on a malformed line."""
    turns = []
    for number, line in enumerate(Path(path).read_text(encoding='utf-8').splitlines(), 1):
        if not line.strip():
            continue
        fields = line.split()
        if len(fields) < 8 or fields[0] != 'SPEAKER':
            raise ValueError(f'{path}:{number}: expected an RTTM SPEAKER line')
        try:
            start, duration = float(fields[3]), float(fields[4])
        except ValueError as error:
            raise ValueError(f'{path}:{number}: start or duration is not a number') from error
        if not (math.isfinite(start) and math.isfinite(duration)) or start < 0 or duration <= 0:
            raise ValueError(f'{path}:{number}: invalid start or duration')
        turns.append((fields[7], start, start + duration))
    return turns


def wav_duration(path):
    try:
        with wave.open(str(path), 'rb') as audio:
            return audio.getnframes() / audio.getframerate()
    except (wave.Error, EOFError, OSError):
        return None


def sha256_file(path):
    with Path(path).open('rb') as file:
        return hashlib.file_digest(file, 'sha256').hexdigest()


def normalized_lines(text):
    """Reference lines as normalized word strings, the unit for the split leak check."""
    lines = (' '.join(score.normalize(line)) for line in text.splitlines())
    return {line for line in lines if line}


def shared_voice_families(manifest):
    """Map test record id to voice families it shares with calibration (dependent records)."""
    families = manifest.get('speakers', {})

    def family(speaker):
        entry = families.get(speaker)
        return entry.get('family') if isinstance(entry, dict) else None

    calibration = {family(s) for r in manifest.get('records', []) if r.get('split') == 'calibration'
                   for s in r.get('speakers', [])} - {None}
    result = {}
    for record in manifest.get('records', []):
        if record.get('split') != 'test':
            continue
        shared = sorted({family(s) for s in record.get('speakers', [])} & calibration)
        if shared:
            result[record['id']] = shared
    return result


def load_manifest(path):
    return json.loads(Path(path).read_text(encoding='utf-8'))


def _text_ok(value):
    return isinstance(value, str) and bool(value.strip())


def _check_record(record, base, check_files, errors, facts):
    name = record.get('id', '<no id>')
    missing = [key for key in REQUIRED if key not in record]
    if missing:
        errors.append(f'{name}: missing fields {", ".join(missing)}')
        return
    if not ID_PATTERN.match(str(record['id'])):
        errors.append(f'{name}: id may only use letters, digits, ".", "_" and "-"')
    choices = (('language', LANGUAGES), ('split', SPLITS), ('origin', ORIGINS),
               ('consent', CONSENT), ('annotation', ANNOTATION))
    for key, allowed in choices:
        if record[key] not in allowed:
            errors.append(f'{name}: {key} must be one of {sorted(allowed)}')
    if not isinstance(record['categories'], list):
        errors.append(f'{name}: categories must be a list')
    else:
        for category in record['categories']:
            if category not in CATEGORIES:
                errors.append(f'{name}: unknown category {category!r}')
    speakers = record['speakers']
    if not isinstance(speakers, list) or not speakers or not all(_text_ok(x) for x in speakers):
        errors.append(f'{name}: speakers must be a non-empty list of non-empty ids')
    elif len(set(speakers)) != len(speakers):
        errors.append(f'{name}: speakers has duplicates')
    if not _text_ok(record['source']):
        errors.append(f'{name}: source must be a non-empty id of the recording session')
    if record['origin'] == 'synthetic':
        if record['consent'] != 'synthetic' or record['annotation'] != 'synthetic_exact':
            errors.append(f'{name}: synthetic records need consent=synthetic and annotation=synthetic_exact')
    elif record['origin'] == 'real':
        if record['consent'] == 'synthetic' or record['annotation'] == 'synthetic_exact':
            errors.append(f'{name}: real records cannot use synthetic consent or annotation')
    if not check_files or usage(record) == 'excluded':
        return
    paths = ['audio', 'reference_text', 'rttm'] + (['speech_rttm'] if 'speech_rttm' in record else [])
    for key in paths:
        if not (base / str(record[key])).is_file():
            errors.append(f'{name}: {key} file not found: {record[key]}')
    audio_file = base / str(record['audio'])
    if audio_file.is_file():
        digest = sha256_file(audio_file)
        facts.setdefault(record['id'], {})['audio_sha256'] = digest
        declared = record.get('audio_sha256')
        if declared is not None and declared != digest:
            errors.append(f'{name}: audio_sha256 does not match the audio file')
    speech = base / str(record.get('speech_rttm', ''))
    if 'speech_rttm' in record and speech.is_file():
        try:
            spans = read_rttm(speech)
        except ValueError as error:
            errors.append(f'{name}: {error}')
            spans = []
        length = wav_duration(audio_file)
        if length is not None and spans and max(end for _, _, end in spans) > length + 0.05:
            errors.append(f'{name}: speech_rttm span ends after the audio ends')
    rttm = base / str(record['rttm'])
    if rttm.is_file():
        try:
            turns = read_rttm(rttm)
        except ValueError as error:
            errors.append(f'{name}: {error}')
            return
        if not turns:
            errors.append(f'{name}: rttm has no turns')
        unknown = {speaker for speaker, _, _ in turns} - set(record['speakers'])
        if unknown:
            errors.append(f'{name}: rttm speakers not in speakers: {sorted(unknown)}')
        duration = wav_duration(base / str(record['audio']))
        if duration is not None and turns and max(end for _, _, end in turns) > duration + 0.05:
            errors.append(f'{name}: rttm turn ends after the audio ends')
    reference = base / str(record['reference_text'])
    if reference.is_file():
        lines = normalized_lines(reference.read_text(encoding='utf-8'))
        if not lines:
            errors.append(f'{name}: reference text has no words after normalization')
        facts.setdefault(record['id'], {})['lines'] = lines


def _check_split_overlap(records, facts, errors):
    first = [r for r in records if r.get('split') == 'calibration']
    second = [r for r in records if r.get('split') == 'test']
    for key, label in (('speakers', 'speaker'), ('source', 'source')):
        def values(group):
            found = set()
            for record in group:
                value = record.get(key)
                found.update(value if isinstance(value, list) else [value])
            return found - {None}
        shared = values(first) & values(second)
        if shared:
            errors.append(f'{label} shared by calibration and test: {sorted(shared, key=str)}')

    def digests(group):
        return {facts.get(r.get('id'), {}).get('audio_sha256') or r.get('audio_sha256') for r in group} - {None}
    if digests(first) & digests(second):
        errors.append('the same audio (audio_sha256) appears in calibration and test')

    def lines(group):
        found = {}
        for record in group:
            for line in facts.get(record.get('id'), {}).get('lines', ()):
                found.setdefault(line, record['id'])
        return found
    left, right = lines(first), lines(second)
    common = sorted(set(left) & set(right))
    if common:
        errors.append(f'{len(common)} normalized reference lines appear in both calibration and test '
                      f'(first in records {left[common[0]]} and {right[common[0]]})')


def validate_manifest(manifest, base, check_files=True):
    """Return (errors, warnings). Errors mean the corpus must not be used."""
    errors, warnings = [], []
    base = Path(base)
    if manifest.get('schema_version') != SCHEMA_VERSION:
        errors.append(f'schema_version must be {SCHEMA_VERSION}')
    records = manifest.get('records')
    if not isinstance(records, list) or not records:
        errors.append('records must be a non-empty list')
        return errors, warnings
    seen, facts = set(), {}
    for record in records:
        if record.get('id') in seen:
            errors.append(f"{record.get('id')}: duplicate id")
        seen.add(record.get('id'))
        _check_record(record, base, check_files, errors, facts)
    _check_split_overlap(records, facts, errors)
    shared = sorted({f for names in shared_voice_families(manifest).values() for f in names})
    if shared:
        warnings.append(f'speaker voice family shared by calibration and test: {shared}')
    for record in records:
        if usage(record) == 'excluded':
            warnings.append(f"{record.get('id')}: no consent, excluded from metrics")
        elif usage(record) == 'unverified':
            warnings.append(f"{record.get('id')}: annotation not verified, metrics are diagnostic only")
    return errors, warnings


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('manifest', type=Path)
    args = parser.parse_args()
    manifest = load_manifest(args.manifest)
    errors, warnings = validate_manifest(manifest, args.manifest.resolve().parent)
    for message in warnings:
        print(f'WARNING: {message}')
    for message in errors:
        print(f'ERROR: {message}', file=sys.stderr)
    if errors:
        return 1
    print(f'OK: {len(manifest["records"])} records')
    return 0


if __name__ == '__main__':
    sys.exit(main())
