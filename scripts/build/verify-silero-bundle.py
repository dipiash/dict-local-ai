#!/usr/bin/env python3
"""Check the Silero VAD model inside the built app against the pinned sha256 list."""

import hashlib
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
MANIFEST = ROOT / "Sources/DictLocalAI/Platform/Speech/VoiceModelManifest.swift"


def pinned() -> tuple[str, dict[str, str]]:
    body = MANIFEST.read_text().split("static let vad = Folder(")[1].split("])")[0]
    folder = re.search(r'folder:\s*"([^"]+)"', body).group(1)
    return folder, dict(re.findall(r'"([^"]+)":\s*"([0-9a-f]{64})"', body))


def check(bundle: pathlib.Path) -> None:
    folder, files = pinned()
    if not files:
        raise ValueError("no pinned files found in the manifest")
    root = bundle / "Contents/Resources/Models" / folder
    for name, digest in files.items():
        path = root / name
        if not path.is_file():
            raise ValueError(f"missing {folder}/{name}")
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise ValueError(f"sha256 mismatch for {folder}/{name}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: verify-silero-bundle.py '/path/to/Dict Local AI.app'")
    try:
        check(pathlib.Path(sys.argv[1]))
    except (OSError, ValueError) as error:
        raise SystemExit(f"ERROR: Silero VAD model in the app is wrong: {error}")
    print("PASS: the app ships the pinned Silero VAD model")
