#!/usr/bin/env python3
"""Copy the verified models and their receipts into a throw-away data folder, for live UI scenarios.

The source is only read. A receipt keeps an absolute path, so each copied receipt points into the new folder;
the app still checks every file hash against the receipt before it uses a model.
Usage: ui_seed_models.py <source Models folder> <destination data folder>
"""
import json
import shutil
import subprocess
import sys
from pathlib import Path


def clone(source, target):
    if subprocess.call(['cp', '-cR', str(source), str(target)], stderr=subprocess.DEVNULL) != 0:
        shutil.rmtree(target, ignore_errors=True)
        shutil.copytree(source, target)


def seed(models, data):
    models, data = models.resolve(), data.resolve()
    if data == models or models in data.parents or data in models.parents:
        raise SystemExit('destination and source folders must be separate')
    copied = []
    for receipt_file in sorted((models / 'receipts').glob('*.json')):
        receipt = json.loads(receipt_file.read_text())
        name = receipt_file.stem
        source = Path(receipt['localPath']).resolve()
        if source.parent != (models / 'Verified' / name).resolve():
            continue
        target = data / 'Models' / 'Verified' / name / source.name
        target.parent.mkdir(parents=True, exist_ok=True)
        clone(source, target)
        receipt['localPath'] = str(target)
        (data / 'Models' / 'receipts').mkdir(parents=True, exist_ok=True)
        (data / 'Models' / 'receipts' / receipt_file.name).write_text(json.dumps(receipt), encoding='utf-8')
        copied.append(name)
    return copied


def main(argv):
    if len(argv) != 3:
        raise SystemExit(__doc__)
    copied = seed(Path(argv[1]), Path(argv[2]))
    if not copied:
        raise SystemExit('no verified models to copy: install them in Settings > Models first')
    print('models ready: ' + ', '.join(copied))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
