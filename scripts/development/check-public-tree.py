#!/usr/bin/env python3
"""Fail closed on prohibited tracked artifact paths. Run inside the public Git repo."""
import hashlib
import pathlib
import re
import unicodedata
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
raw = subprocess.check_output(["git", "ls-files", "--stage", "-z"], cwd=ROOT)
entries = [entry.split(b"\t", 1) for entry in raw.split(b"\0") if entry]
blocked_dirs = {".build", ".swiftpm", ".tools", ".private", "local-data", "logs", "dist",
                "__pycache__", ".idea", ".vscode", "fixtures", "deriveddata",
                "xcuserdata", "transcripts", "recordings", "review-kit", ".dev-certs", ".pytest_cache", ".ruff_cache"}
blocked_suffixes = {".pyc", ".pyo", ".dmg", ".app", ".zip", ".key", ".p8", ".p12",
                    ".pfx", ".pem", ".cer", ".log", ".wav", ".mp3", ".m4a", ".aac",
                    ".flac", ".aiff", ".caf", ".sqlite", ".sqlite3", ".db", ".mlmodel",
                    ".mlpackage", ".mlmodelc", ".safetensors", ".pt", ".pth", ".onnx",
                    ".gguf", ".nemo", ".mobileprovision", ".provisionprofile", ".xcarchive", ".dsym", ".tar.gz"}
allowed_benchmarks = {"benchmarks/readme.md", "benchmarks/references.json"}
public_schema_sources = {'scripts/evaluation/quality/corpus_manifest.py'}
private_review = re.compile(r"(?:^|[-_. ])(?:handoff|manifest|private[-_. ]review(?:[-_. ]kit)?|independent[-_. ]review|"
                            r"public[-_. ]checklist|public[-_. ]preparation[-_. ]prompt)(?:[-_. (]|$)")
pinned_assets = {
    'scripts/tests/fixtures/voice_match_parity.json':
        '85323a7c8f0dab51bdc1522b7ac4e948cf8aebfecb4f579e5b7a724babb2ffab',
    'Resources/Models/silero_vad_v63.mlmodelc/analytics/coremldata.bin':
        '145d7d973d25449308e1dc1943099b535c2eea6afba71968adcfff1fd133f993',
    'Resources/Models/silero_vad_v63.mlmodelc/coremldata.bin':
        'fb26b51a63bba93bcd80dd9be0bc2c99e150754a4b87845289b034e3781cba35',
    'Resources/Models/silero_vad_v63.mlmodelc/metadata.json':
        'f5e693734ce6c4d4decafdbd462ebd2639d03483cab49e07ecffc8609add1578',
    'Resources/Models/silero_vad_v63.mlmodelc/model.mil':
        '1a06697525115a0f15f032e92adf33b82fa6180a298110ee4a5e83009cc6d20f',
    'Resources/Models/silero_vad_v63.mlmodelc/weights/weight.bin':
        '959f10cc85fcec2bb38d3c94b453f08535a5a1d930db023581c2172dca8b8b5d',
    'scripts/tests/fixtures/voice_gate_medoid_parity.json':
        '60d41cbe154b3a5b1119f93eef55c8b3c50c38795f612e14242260b6957428ae',
}
errors = []
seen = set()
for metadata, raw_path in entries:
    original = raw_path.decode()
    name = unicodedata.normalize("NFC", original).casefold()
    path = pathlib.PurePosixPath(name)
    mode, oid, stage = metadata.split()
    if original in pinned_assets and mode == b"100644" and stage == b"0" and name not in seen:
        content = subprocess.check_output(["git", "cat-file", "blob", oid.decode()], cwd=ROOT)
        if hashlib.sha256(content).hexdigest() == pinned_assets[original]:
            seen.add(name)
            continue
    if (mode not in (b"100644", b"100755") or stage != b"0" or name in seen
            or blocked_dirs.intersection(path.parts)
            or (private_review.search(path.name) and original not in public_schema_sources)
            or any(part.startswith(".venv") or part.lower().endswith(tuple(blocked_suffixes))
                   for part in path.parts)
            or path.name.startswith('.env') and path.name != '.env.example'
            or path.name.endswith(('-diarization-audit.json', '.sample.txt', '-wal', '-shm'))
            or path.name.startswith('session-') and path.name.endswith('.json')
            or path.name in {'weight.bin', '.ds_store'}
            or path.parts[0] == 'benchmarks' and name not in allowed_benchmarks):
        errors.append(original)
    seen.add(name)
if errors:
    print('Prohibited tracked paths:', *errors, sep='\n', file=sys.stderr)
    sys.exit(1)
print(f'PASS: {len(entries)} tracked paths passed the public-tree gate')
