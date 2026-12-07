import argparse
import collections
import hashlib
import json
import math
from pathlib import Path, PurePosixPath
import re


def require(condition, message):
    if not condition:
        raise ValueError(message)


def valid_id(value):
    return isinstance(value, str) and bool(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_-]{0,79}', value))


def validate(document, audio_root=None):
    require(isinstance(document, dict) and document.get('schema_version') == 1, 'unsupported corpus manifest schema')
    recordings = document.get('recordings')
    require(isinstance(recordings, list) and recordings, 'recordings must be a nonempty array')
    ids, hashes = set(), set()
    split_sets = {s: {'sessions': set(), 'speakers': set()} for s in ('calibration', 'holdout')}
    counts = collections.Counter()
    durations = collections.Counter()
    for record in recordings:
        require(isinstance(record, dict), 'invalid record')
        rid = record.get('recording_id')
        require(valid_id(rid) and rid not in ids, 'invalid or duplicate recording ID')
        ids.add(rid)
        split, role, kind = (record.get(k) for k in ('split', 'role', 'kind'))
        require(split in split_sets and role in ('enrollment', 'evaluation') and kind in ('real', 'synthetic'), f'{rid}: invalid split, role or kind')
        require(record.get('consent_confirmed') is True, f'{rid}: consent/authorization not confirmed')
        require(record.get('annotation_reviewed') is True and valid_id(record.get('annotation_version')), f'{rid}: annotation review/version missing')
        session, speakers = record.get('session'), record.get('speakers')
        require(valid_id(session) and isinstance(speakers, list) and speakers and all(valid_id(s) for s in speakers) and len(set(speakers)) == len(speakers), f'{rid}: invalid speaker/session IDs')
        require(role != 'enrollment' or len(speakers) == 1, f'{rid}: enrollment must contain one speaker')
        require(record.get('language') in ('ru', 'en', 'mixed', 'other') and valid_id(record.get('condition')), f'{rid}: missing language/condition')
        duration = record.get('duration')
        require(type(duration) in (float, int) and math.isfinite(duration) and duration > 0, f'{rid}: invalid duration')
        digest = record.get('audio_sha256')
        require(isinstance(digest, str) and bool(re.fullmatch(r'[0-9a-f]{64}', digest)) and digest not in hashes, f'{rid}: invalid or duplicate audio hash')
        hashes.add(digest)
        split_sets[split]['sessions'].add(session)
        split_sets[split]['speakers'].update(speakers)
        counts[f'{split}/{role}/{kind}'] += 1
        durations[f'{split}/{role}/{kind}'] += duration
        if audio_root is not None:
            raw_path = record.get('audio_file')
            require(isinstance(raw_path, str) and raw_path and '\\' not in raw_path, f'{rid}: invalid audio path')
            rel = PurePosixPath(raw_path)
            require(not rel.is_absolute() and '..' not in rel.parts and not re.match(r'^[A-Za-z]:', raw_path), f'{rid}: unsafe audio path')
            root = Path(audio_root).resolve()
            path = root.joinpath(*rel.parts)
            require(path.resolve().is_relative_to(root) and path.is_file() and not any(root.joinpath(*rel.parts[:i]).is_symlink() for i in range(1, len(rel.parts)+1)), f'{rid}: audio missing or unsafe')
            with path.open('rb') as stream:
                actual = hashlib.file_digest(stream, 'sha256').hexdigest() if hasattr(hashlib, 'file_digest') else digest_stream(stream)
            require(actual == digest, f'{rid}: audio hash mismatch')
    for key in ('sessions', 'speakers'):
        require(not split_sets['calibration'][key] & split_sets['holdout'][key], f'{key}: leakage across splits')
    for split in split_sets:
        require(any(r['split'] == split and r['role'] == 'evaluation' for r in recordings), f'{split}: evaluation recordings missing')
    return {'recordings': len(recordings), 'counts': dict(counts), 'duration_seconds': dict(durations), 'declared_real_only': all(r['kind'] == 'real' for r in recordings), 'hashes_verified_against_audio': audio_root is not None, 'metadata_checks': 'PASS', 'release_gate': 'NOT ESTABLISHED', 'limitations': ['Declarations are not independent proof of consent, annotation accuracy, speaker independence or representativeness.', 'Exact file hashes do not detect edited duplicates or shared underlying audio.']}


def digest_stream(stream):
    digest = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b''):
        digest.update(chunk)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description='Check a private corpus manifest without collecting or exporting recordings.')
    parser.add_argument('manifest', type=Path)
    parser.add_argument('--audio-root', type=Path)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    result = validate(json.loads(args.manifest.read_text()), args.audio_root)
    with args.out.open('x') as stream:
        json.dump(result, stream, indent=2)


if __name__ == '__main__':
    main()
