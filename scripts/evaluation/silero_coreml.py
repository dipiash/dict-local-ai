#!/usr/bin/env python3
"""Build and verify the bundled Silero VAD 6.3 Core ML model against the pinned ONNX reference.

convert  builds the model from the weights of the pinned silero-vad 6.3 wheel, converts it (Core ML, FP32,
         one 32 ms frame per call, state in and out), compiles it and writes a receipt with sha256 of every file.
check    verifies the files against the hashes pinned in this script.
parity   runs the Core ML model (`DictLocalAI --vad-probabilities`) and the ONNX reference on the same audio and
         compares probabilities, speech/silence decisions, the recurrent state over time, speed and memory.

The app uses the bundled model for enrollment. Generated audio and measurement reports stay outside version control."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import silero_parity as sp  # noqa: E402

CV_AUDIO = Path.home() / 'Library' / 'Caches' / 'dict-local-ai' / 'bench' / 'local-parity-audio'
MODEL_FOLDER = 'silero-vad-6.3-coreml'
MODEL_NAME = 'silero_vad_v63.mlmodelc'
RECEIPT_NAME = 'receipt.json'
SAFETENSORS_SHA256 = '64cf7fecff23d5f1c4053940a94290b21959efae78b32b6e535f69758591797d'
COREML_FILES = {
    'metadata.json': 'f5e693734ce6c4d4decafdbd462ebd2639d03483cab49e07ecffc8609add1578',
    'model.mil': '1a06697525115a0f15f032e92adf33b82fa6180a298110ee4a5e83009cc6d20f',
    'weights/weight.bin': '959f10cc85fcec2bb38d3c94b453f08535a5a1d930db023581c2172dca8b8b5d'}
LICENSE = {'name': 'MIT', 'holder': 'Silero Team', 'years': '2020-present',
           'source': 'LICENSE in the silero-vad 6.3 wheel (https://github.com/snakers4/silero-vad)',
           'sha256': 'see the wheel: dist-info/licenses/LICENSE'}
FRAME = 512
CONTEXT = 64
STATE_EVERY = sp.CHECKPOINT_EVERY
FLIP_THRESHOLDS = (0.1, 0.2, 0.35, 0.5)
MEETING_PROFILE = ('C', 0.2, 0.1, 0.06, 0.1, 0.1)
DICTATION_PROFILE = ('C', 0.2, 0.1, 0.06, 0.1, 0.45)
SETS = sp.SETS
SPEED_REPEATS = 3
ENV_DIRS = ('venv-silero-coreml', 'uv-cache', 'uv-python')
STREAM_PIECE = sp.STREAM_PIECE_SAMPLES
CHUNKED_FEEDS = ((sp.LONG_CHUNKED_FEED, 'long'), (sp.SHORT_CHUNKED_FEED, 'short'))
CACHE_ROOT = Path.home() / 'Library' / 'Caches' / 'dict-local-ai'
BASE = CACHE_ROOT / 'bench'


def sha256_file(path):
    with Path(path).open('rb') as file:
        return hashlib.file_digest(file, 'sha256').hexdigest()


def refuse(title, messages):
    print(title, *messages, sep='\n', file=sys.stderr)
    return 2


def path_problems(path, root=None):
    """Reasons why a path may not be written or built into: outside the fixed cache root, the root is not a real
    directory, or the root or a component below it is a symlink."""
    root = Path(CACHE_ROOT if root is None else root)
    if root.is_symlink() or not root.is_dir():
        return [f'{root} is not a real directory']
    candidate = Path(os.path.abspath(os.path.expanduser(str(path))))
    try:
        parts = candidate.relative_to(root).parts
    except ValueError:
        return [f'{candidate} is outside {root}']
    if not parts:
        return [f'{candidate} is the root itself']
    problems, current = [], root
    for part in parts:
        current = current / part
        if current.is_symlink():
            problems.append(f'{current} is a symlink')
    return problems


def name_problems(name):
    """A report name or label is one file name part: letters, digits, dot, underscore, dash; no path and no `..`."""
    return [] if re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', str(name)) and '..' not in str(name) else [
        f'{name!r} is not a plain name (letters, digits, . _ - only; no path, no ..)']


def safe(path, root=None):
    """The path itself, after a check that nothing on the way to it leaves the cache root or is a symlink.
    Called before every write, build and temporary folder."""
    problems = path_problems(path, root)
    if problems:
        raise SystemExit('Refusing to write:\n' + '\n'.join(problems))
    return Path(path)


@contextlib.contextmanager
def work_dir(base, prefix, folder='silero-coreml'):
    """A temporary folder inside the cache (never TMPDIR), removed at the end."""
    parent = safe(Path(base) / folder)
    parent.mkdir(parents=True, exist_ok=True)
    path = Path(tempfile.mkdtemp(prefix=prefix, dir=parent))
    try:
        yield path
    finally:
        shutil.rmtree(path, ignore_errors=True)


def write_report(base, name, report, text, folder='silero-coreml'):
    """Both report files are checked before either is written."""
    problems = name_problems(name)
    if problems:
        raise SystemExit('Refusing to write:\n' + '\n'.join(problems))
    folder = Path(base) / folder
    targets = [safe(folder / f'{name}.json'), safe(folder / f'{name}.txt')]
    folder.mkdir(parents=True, exist_ok=True)
    targets[0].write_text(json.dumps(report, indent=1, sort_keys=True) + '\n', encoding='utf-8')
    targets[1].write_text(text, encoding='utf-8')
    return targets


def pin_mismatch(files, pinned=None):
    pinned = COREML_FILES if pinned is None else pinned
    return [name for name, digest in pinned.items() if files.get(name) != digest]


def install_model(part, target, files, pinned=None):
    """Replace the working model by the converted one only when the pinned hashes match; else drop the new files."""
    changed = pin_mismatch(files, pinned)
    if changed:
        shutil.rmtree(part, ignore_errors=True)
        return changed
    safe(target)
    shutil.rmtree(target, ignore_errors=True)
    Path(part).rename(target)
    return []


def build_helper(base, product='DictLocalAI', folder='silero-coreml'):
    """Build a product with the scratch folder inside the cache; returns the executable or None."""
    scratch = safe(Path(base) / folder / 'build')
    command = ['/usr/bin/arch', '-arm64', 'swift', 'build', '--scratch-path', str(scratch), '--arch', 'arm64']
    root = Path(__file__).resolve().parents[2]
    built = subprocess.run(command + ['--product', product], cwd=root, capture_output=True, text=True)
    path = subprocess.run(command + ['--show-bin-path'], cwd=root, capture_output=True, text=True)
    binary = Path(path.stdout.strip()) / product
    return binary if built.returncode == 0 and path.returncode == 0 and binary.is_file() else None


def model_dir(base, folder=MODEL_FOLDER):
    return Path(base) / 'models' / folder


def file_hashes(root):
    root = Path(root)
    return {str(p.relative_to(root)): sha256_file(p) for p in sorted(root.rglob('*')) if p.is_file()}


def model_problems(base, pinned=None, folder_name=MODEL_FOLDER, model_name=MODEL_NAME):
    """Reasons why the Core ML files must not be used: no pin or receipt, a missing, changed or extra file, or a
    pinned file that the receipt does not name."""
    pinned = COREML_FILES if pinned is None else pinned
    if not pinned:
        return ['no sha256 of the Core ML files is pinned in silero_coreml.py (run convert, then pin the hashes)']
    folder = model_dir(base, folder_name)
    try:
        recorded = json.loads((folder / RECEIPT_NAME).read_text(encoding='utf-8'))['files']
    except (OSError, ValueError, KeyError):
        return [f'{folder / RECEIPT_NAME} is missing or unreadable (run convert)']
    root = folder / model_name
    problems = []
    for name, digest in recorded.items():
        path = root / name
        if not path.is_file():
            problems.append(f'{path} is missing (run convert)')
        elif sha256_file(path) != digest:
            problems.append(f'{path} differs from the receipt')
    problems += [f'{name}: the receipt does not match the pinned sha256' for name, digest in pinned.items()
                 if recorded.get(name) != digest]
    problems += [f'{root / name} is not in the receipt' for name in sorted(set(file_hashes(root)) - set(recorded))
                 ] if root.is_dir() else []
    return problems



def build_module():
    """The Silero 6.3 16 kHz network as plain PyTorch ops. The LSTM cell is written out because the Core ML
    converter has no rule for `LSTMCell`; the gate order is the PyTorch one (input, forget, cell, output)."""
    import torch
    from torch import nn
    import torch.nn.functional as F

    class SileroFrame(nn.Module):
        def __init__(self):
            super().__init__()
            self.stft_conv = nn.Conv1d(1, 258, 256, stride=128, bias=False)
            self.conv1 = nn.Conv1d(129, 128, 3, 1, 1)
            self.conv2 = nn.Conv1d(128, 64, 3, 2, 1)
            self.conv3 = nn.Conv1d(64, 64, 3, 2, 1)
            self.conv4 = nn.Conv1d(64, 128, 3, 1, 1)
            self.lstm_cell = nn.LSTMCell(128, 128)
            self.final_conv = nn.Conv1d(128, 1, 1)

        def forward(self, audio, h, c):
            x = self.stft_conv(F.pad(audio, (0, CONTEXT), 'reflect').unsqueeze(1))
            x = torch.sqrt(x[:, :129] ** 2 + x[:, 129:] ** 2)
            x = F.relu(self.conv1(x))
            x = F.relu(self.conv2(x))
            x = F.relu(self.conv3(x))
            x = F.relu(self.conv4(x)).squeeze(-1)
            cell = self.lstm_cell
            gates = F.linear(x, cell.weight_ih, cell.bias_ih) + F.linear(h, cell.weight_hh, cell.bias_hh)
            gate_i, gate_f = torch.sigmoid(gates[:, 0:128]), torch.sigmoid(gates[:, 128:256])
            gate_g, gate_o = torch.tanh(gates[:, 256:384]), torch.sigmoid(gates[:, 384:512])
            next_c = gate_f * c + gate_i * gate_g
            next_h = gate_o * torch.tanh(next_c)
            probability = torch.sigmoid(self.final_conv(F.relu(next_h).unsqueeze(-1)))
            return probability.squeeze(1).mean(dim=1, keepdim=True), next_h, next_c

    return SileroFrame()


def check_source_against_onnx(module, package):
    """The PyTorch network must give the ONNX reference result before it is converted."""
    import numpy as np
    import onnxruntime
    import torch
    session = onnxruntime.InferenceSession(str(package / 'data' / 'silero_vad.onnx'),
                                           providers=['CPUExecutionProvider'])
    rng = np.random.default_rng(20261201)
    t = np.arange(FRAME * 300) / 16000
    signal = (0.05 * rng.standard_normal(t.size) * (np.sin(2 * np.pi * 0.7 * t) > 0)
              + 0.2 * np.sin(2 * np.pi * 220 * t) * (np.sin(2 * np.pi * 0.4 * t) > 0.3)).astype(np.float32)
    state, context = np.zeros((2, 1, 128), np.float32), np.zeros((1, CONTEXT), np.float32)
    h, c = torch.zeros(1, 128), torch.zeros(1, 128)
    worst_p = worst_s = 0.0
    for start in range(0, signal.size, FRAME):
        data = np.concatenate([context, signal[None, start:start + FRAME]], axis=1)
        out, state = session.run(None, {'input': data, 'state': state, 'sr': np.array(16000, dtype='int64')})
        context = data[:, -CONTEXT:]
        with torch.no_grad():
            p, h, c = module(torch.from_numpy(data), h, c)
        worst_p = max(worst_p, abs(float(out[0][0]) - float(p)))
        worst_s = max(worst_s, float(abs(state[0] - h.numpy()).max()), float(abs(state[1] - c.numpy()).max()))
    return {'frames': signal.size // FRAME, 'max_abs_probability': worst_p, 'max_abs_state': worst_s}


def tool_versions():
    import coremltools
    import torch
    xcode = subprocess.run(['xcodebuild', '-version'], capture_output=True, text=True).stdout.split('\n')[0]
    return {'python': platform.python_version(), 'coremltools': coremltools.__version__, 'torch': torch.__version__,
            'macos': platform.mac_ver()[0], 'xcode': xcode, 'machine': platform.machine()}


def command_convert(args):
    import coremltools as ct
    import numpy as np
    import torch
    from safetensors.torch import load_file
    import vad_bench as vb
    package = vb.silero_package_dir()
    provenance = vb.c_provenance(package)
    weights = package / 'data' / 'silero_vad_16k.safetensors'
    if sha256_file(weights) != SAFETENSORS_SHA256:
        raise SystemExit('silero_vad_16k.safetensors differs from the pinned file; nothing was converted')
    module = build_module()
    module.load_state_dict(load_file(str(weights)))
    module.eval()
    source_check = check_source_against_onnx(module, package)
    if source_check['max_abs_probability'] > 1e-5 or source_check['max_abs_state'] > 1e-3:
        raise SystemExit(f'the PyTorch network does not match the ONNX reference: {source_check}')
    example = (torch.zeros(1, CONTEXT + FRAME), torch.zeros(1, 128), torch.zeros(1, 128))
    traced = torch.jit.trace(module, example)
    converted = ct.convert(
        traced, convert_to='mlprogram', minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT32, compute_units=ct.ComputeUnit.CPU_ONLY,
        inputs=[ct.TensorType('audio', shape=(1, CONTEXT + FRAME), dtype=np.float32),
                ct.TensorType('h', shape=(1, 128), dtype=np.float32),
                ct.TensorType('c', shape=(1, 128), dtype=np.float32)],
        outputs=[ct.TensorType('probability'), ct.TensorType('h_out'), ct.TensorType('c_out')])
    target = model_dir(args.base)
    safe(target.parent).mkdir(parents=True, exist_ok=True)
    with work_dir(args.base, 'convert-') as work:
        package_path = Path(work) / 'silero_vad_v63.mlpackage'
        converted.save(str(package_path))
        compiled = Path(work) / 'compiled'
        done = subprocess.run(['xcrun', 'coremlcompiler', 'compile', str(package_path), str(compiled)],
                              capture_output=True, text=True)
        if done.returncode:
            raise SystemExit(f'coremlcompiler failed: {done.stderr[-400:]}')
        part = safe(target.with_name(target.name + '.part'))
        shutil.rmtree(part, ignore_errors=True)
        part.mkdir(parents=True)
        shutil.copytree(compiled / MODEL_NAME, part / MODEL_NAME)
    files = file_hashes(part / MODEL_NAME)
    receipt = {'format': 1, 'model': 'silero-vad', 'version': '6.3', 'sample_rate': 16000,
               'frame_samples': FRAME, 'context_samples': CONTEXT,
               'inputs': {'audio': [1, CONTEXT + FRAME], 'h': [1, 128], 'c': [1, 128]},
               'outputs': {'probability': [1, 1], 'h_out': [1, 128], 'c_out': [1, 128]},
               'precision': 'float32', 'minimum_deployment_target': 'macOS15',
               'source': {'wheel_sha256_pinned': provenance['wheel_sha256_pinned'],
                          'weights_file': 'silero_vad_16k.safetensors', 'weights_sha256': SAFETENSORS_SHA256,
                          'reference_onnx_sha256': provenance['onnx_sha256']},
               'source_check_against_onnx': source_check, 'tools': tool_versions(), 'files': files,
               'license': LICENSE}
    (part / RECEIPT_NAME).write_text(json.dumps(receipt, indent=1, sort_keys=True) + '\n', encoding='utf-8')
    print(json.dumps(files, indent=1, sort_keys=True))
    changed = install_model(part, target, files)
    if changed:
        print(f'the converted files differ from the pinned hashes ({", ".join(changed)}): other tool versions; '
              'the working model was not replaced', file=sys.stderr)
        return 1
    print(f'Core ML model written to {target / MODEL_NAME}')
    return 0


def command_check(args):
    problems = model_problems(args.base)
    for line in problems:
        print(line, file=sys.stderr)
    print('Core ML model files match the receipt and the pinned sha256' if not problems else 'Core ML model files are NOT usable')
    return 1 if problems else 0



def onnx_session():
    import onnxruntime
    import vad_bench as vb
    package = vb.silero_package_dir()
    vb.c_provenance(package)
    options = onnxruntime.SessionOptions()
    options.inter_op_num_threads = options.intra_op_num_threads = 1
    return onnxruntime.InferenceSession(str(package / 'data' / 'silero_vad.onnx'), sess_options=options,
                                        providers=['CPUExecutionProvider'])


def onnx_trace(session, samples, wanted):
    """The reference loop of `vad_bench.onnx_probabilities`, plus the state after the frames in `wanted`."""
    import numpy as np
    signal = samples.astype(np.float32) / 32768.0
    state, context = np.zeros((2, 1, 128), np.float32), np.zeros((1, CONTEXT), np.float32)
    sr = np.array(16000, dtype='int64')
    probabilities, snapshots = [], {}
    for index, start in enumerate(range(0, len(signal), FRAME), 1):
        chunk = signal[start:start + FRAME]
        if len(chunk) < FRAME:
            chunk = np.pad(chunk, (0, FRAME - len(chunk)))
        data = np.concatenate([context, chunk[None]], axis=1)
        output, state = session.run(None, {'input': data, 'state': state, 'sr': sr})
        context = data[:, -CONTEXT:]
        probabilities.append(float(output[0][0]))
        if index in wanted:
            snapshots[index] = (state[0, 0].tolist(), state[1, 0].tolist())
    return probabilities, snapshots


def current_rss_bytes():
    out = subprocess.run(['ps', '-o', 'rss=', '-p', str(os.getpid())], capture_output=True, text=True).stdout
    return int(out.strip() or 0) * 1024


def command_reference_run(args):
    """One timed ONNX run in a fresh process: the loop of the reference alone, with its memory growth."""
    import vad_bench as vb
    samples = vb.read_int16(Path(args.audio))
    before = current_rss_bytes()
    session = onnx_session()
    import time
    started = time.perf_counter()
    vb.onnx_probabilities(session, samples)
    seconds = time.perf_counter() - started
    print(json.dumps({'seconds': seconds, 'audio_seconds': len(samples) / 16000,
                      'rss_growth_bytes': current_rss_bytes() - before}))
    return 0


def run_helper(binary, audio, base, units, report, chunk=0, state_every=0):
    command = [str(binary), '--vad-probabilities', str(audio), '--vad-model', str(model_dir(base)),
               '--report-json', str(report), '--compute-units', units]
    if chunk:
        command += ['--chunk-samples', str(chunk)]
    if state_every:
        command += ['--state-every', str(state_every)]
    done = subprocess.run(command, capture_output=True, text=True)
    if done.returncode:
        raise SystemExit(f'DictLocalAI --vad-probabilities failed on {Path(audio).name}: {done.stderr[-400:]}')
    return json.loads(Path(report).read_text(encoding='utf-8'))


def input_files(base, selection, limit=0):
    """(id, group, path) of the audio of a set; the synthetic audio is checked against the corpus manifest."""
    if selection == 'commonvoice':
        files = [(p.stem, 'commonvoice', p) for p in sorted(CV_AUDIO.glob('*.wav'))]
    else:
        manifest = json.loads((Path(base) / 'vad' / 'vad-corpus.json').read_text(encoding='utf-8'))
        want_long = selection == 'long'
        files = []
        for item in manifest['items']:
            if (item['kind'] == 'meeting-long') != want_long:
                continue
            path = Path(base) / 'vad' / item['audio']
            if sha256_file(path) != item['hashes']['audio']:
                raise SystemExit(f"{path} differs from the corpus manifest")
            files.append((item['id'], selection, path))
    if not files:
        raise SystemExit(f'no audio for the set {selection}')
    return files[:limit] if limit else files


def profiles():
    import vad_bench as vb
    return {'meeting': vb.setting(*MEETING_PROFILE), 'dictation': vb.setting(*DICTATION_PROFILE),
            'as_is': vb.AS_IS['C']}


def frozen_profile_problems(base, settings):
    """Verify the optional local protocol file against the explicit reference configurations."""
    path = Path(base) / 'vad' / 'frozen-protocol.json'
    if not path.is_file():
        return ['No local protocol file: reference configurations were not compared']
    chosen = json.loads(path.read_text(encoding='utf-8'))['chosen']['C']
    wrong = [f'{key}: {chosen[key]["name"]} != {settings[key]["name"]}' for key in ('meeting', 'dictation')
             if chosen[key]['name'] != settings[key]['name']]
    return wrong


def compare_file(item, binary, base, units, session, segmenter, settings, work, audio_sha256):
    import numpy as np
    import vad_bench as vb
    identity, group, path = item
    samples = vb.read_int16(path)
    duration = len(samples) / 16000
    candidate = run_helper(binary, path, base, units, Path(work) / 'run.json', state_every=STATE_EVERY)
    expected_sum = float(np.sum(samples.astype(np.float32) / np.float32(32768.0), dtype=np.float64))
    wanted = {c['frames'] for c in candidate['checkpoints']} | {candidate['finalState']['frames']}
    reference, snapshots = onnx_trace(session, samples, wanted)
    if abs(candidate['samplesSum'] - expected_sum) > 1e-6 * (1 + abs(expected_sum)) or candidate['samples'] != len(samples):
        raise SystemExit(f'{identity}: Core ML helper read other samples than the reference')
    candidate_p = candidate['probabilities']
    summary = sp.probability_summary(reference, candidate_p)
    decisions = {}
    for name, setting in settings.items():
        ref_segments = vb.c_segments(segmenter, reference, len(samples), setting)
        cand_segments = vb.c_segments(segmenter, candidate_p, len(samples), setting)
        decisions[name] = sp.decision_summary(ref_segments, cand_segments, duration)
    points = [(c['frames'], sp.state_error(*snapshots[c['frames']], c['h'], c['c'])) for c in candidate['checkpoints']]
    final = candidate['finalState']
    final_error = sp.state_error(*snapshots[final['frames']], final['h'], final['c'])
    row = {'id': identity, 'group': group, 'audio_sha256': audio_sha256, 'seconds': duration, 'probability': summary,
           'decisions': decisions, 'flips': [sp.frame_flips(reference, candidate_p, t) for t in FLIP_THRESHOLDS],
           'state': {'max': max([e for _, e in points] + [final_error]), 'final': final_error,
                     'final_frames': final['frames'],
                     'drift': sp.drift_summary(points, len(reference))},
           'vad_seconds': candidate['vadSeconds'], 'load_seconds': candidate['loadSeconds']}
    return row, reference, candidate_p


def chunked_check(items, base, units, binary, work):
    """The same file fed in odd pieces must give exactly the probabilities of one `append` of the whole file."""
    rows = []
    for chunk, kind in CHUNKED_FEEDS:
        pick = next((i for i in items if (i[1] == 'long') == (kind == 'long')), None)
        if pick is None:
            continue
        whole = run_helper(binary, pick[2], base, units, Path(work) / 'whole.json')
        fed = run_helper(binary, pick[2], base, units, Path(work) / 'chunked.json', chunk=chunk)
        diff = sp.probability_summary(whole['probabilities'], fed['probabilities'])
        rows.append({'id': pick[0], 'chunk_samples': chunk, 'max_abs': diff['max_abs'], 'frames': diff['frames']})
    return rows


def block_problems(run, chunk):
    """What the helper handed to `append` against what was asked: pieces of `chunk` samples (the last one may be
    shorter), or the whole recording in one call when `chunk` is 0."""
    calls, biggest, smallest, samples = run['appendCalls'], run['appendMaxSamples'], run['appendMinSamples'], run['samples']
    if chunk == 0:
        return [] if calls == 1 and biggest == samples else [f'{calls} calls, largest block {biggest}, wanted one call of {samples}']
    wanted = -(-samples // chunk)
    if calls != wanted or biggest != chunk or smallest > chunk or smallest < 1:
        return [f'{calls} calls, blocks {smallest}..{biggest}, wanted {wanted} calls of at most {chunk}']
    return []


def helper_speed(binary, base, units, audio, work, chunk):
    runs = [run_helper(binary, audio, base, units, Path(work) / 'speed.json', chunk=chunk)
            for _ in range(SPEED_REPEATS)]
    problems = [p for r in runs for p in block_problems(r, chunk)]
    if problems:
        raise SystemExit('the helper fed other blocks than asked for: ' + '; '.join(sorted(set(problems))))
    seconds = runs[0]['samples'] / 16000
    return {'chunk_samples': chunk, 'observed_max_block': runs[0]['appendMaxSamples'],
            'append_calls': runs[0]['appendCalls'], 'vad_seconds': statistics.median(r['vadSeconds'] for r in runs),
            'load_seconds': statistics.median(r['loadSeconds'] for r in runs),
            'rtf': statistics.median(r['vadSeconds'] for r in runs) / seconds,
            'rss_growth_mb': max(r['residentBytesAfter'] - r['residentBytesBeforeLoad'] for r in runs) / 2**20,
            'peak_rss_mb': max(r['peakResidentBytes'] for r in runs) / 2**20}


def speed_runs(binary, base, units, audio, work):
    """Core ML fed in pieces of one second (how a capture callback delivers audio) and, apart, fed the whole
    recording in one call (two extra copies of the input in memory); the ONNX reference in fresh processes."""
    ref = []
    for _ in range(SPEED_REPEATS):
        done = subprocess.run([sys.executable, '-B', '-I', str(Path(__file__).resolve()), 'reference-run', str(audio)],
                              capture_output=True, text=True)
        if done.returncode:
            raise SystemExit(f'reference run failed: {done.stderr[-400:]}')
        ref.append(json.loads(done.stdout))
    seconds = ref[0]['audio_seconds']
    return {'audio_seconds': seconds,
            'coreml': helper_speed(binary, base, units, audio, work, STREAM_PIECE),
            'coreml_one_call': helper_speed(binary, base, units, audio, work, 0),
            'onnx_cpu_1_thread': {'vad_seconds': statistics.median(r['seconds'] for r in ref),
                                  'rtf': statistics.median(r['seconds'] for r in ref) / seconds,
                                  'rss_growth_mb': max(r['rss_growth_bytes'] for r in ref) / 2**20}}


def hash_inputs(base, selections, limit):
    """The inputs of every set and the sha256 of each audio file, read before anything runs."""
    by_group = {selection: input_files(base, selection, limit) for selection in selections}
    return by_group, {i[0]: sha256_file(i[2]) for items in by_group.values() for i in items}


def corpus_problems(by_group, hashes, expected=None):
    """Sets whose ids and audio content are not the pinned corpus (a hash over the (id, audio sha256) pairs)."""
    expected = sp.EXPECTED_INPUTS if expected is None else expected
    if not expected:
        return ['No local input manifest supplied']
    problems = []
    for group, items in by_group.items():
        if group not in expected:
            problems.append(f'{group}: missing from local input manifest')
            continue
        spec, pairs = expected[group], [(i[0], hashes[i[0]]) for i in items]
        if len(pairs) != spec['count'] or sp.pairs_digest(pairs) != spec['pairs_sha256']:
            problems.append(f'{group}: the {len(pairs)} inputs are not the pinned corpus (ids or audio content differ)')
    return problems


def command_parity(args):
    problems = model_problems(args.base)
    if problems:
        raise SystemExit(refuse('Refusing to run Core ML:', problems))
    import vad_bench as vb
    selections = SETS if args.set == 'all' else (args.set,)
    by_group, hashes = hash_inputs(args.base, selections, args.limit)
    wrong = corpus_problems(by_group, hashes, args.expected_inputs)
    if wrong and args.set == 'all' and not args.limit:
        raise SystemExit(refuse('Refusing to run: the inputs are not the pinned corpus:', wrong))
    binary = build_helper(args.base)
    if binary is None:
        raise SystemExit('Cannot build DictLocalAI.')
    session, segmenter, settings = onnx_session(), vb.load_official_segmenter(vb.silero_package_dir()), profiles()
    rows, diffs, items_all = [], [], []
    with work_dir(args.base, 'parity-') as work:
        for selection in selections:
            items = by_group[selection]
            items_all += items
            for number, item in enumerate(items, 1):
                row, reference, candidate = compare_file(item, binary, args.base, args.compute_units, session, segmenter,
                                                 settings, work, hashes[item[0]])
                rows.append(row)
                diffs += [abs(a - b) for a, b in zip(reference, candidate)]
                print(f"[{selection} {number}/{len(items)}] {item[0]}: max|dp| {row['probability']['max_abs']:.2e} "
                      f"meeting disagreement {row['decisions']['meeting']['disagreement_ms']:.0f} ms "
                      f"state {row['state']['max']:.2e}", flush=True)
        chunked = chunked_check(items_all, args.base, args.compute_units, binary, work)
        long_item = next((i for i in items_all if i[1] == 'long'), None) or max(
            items_all, key=lambda i: next(r['seconds'] for r in rows if r['id'] == i[0]))
        speed = speed_runs(binary, args.base, args.compute_units, long_item[2], work)
    report = build_report(args, rows, diffs, chunked, speed, settings, sha256_file(binary))
    write_report(args.base, f'parity-{args.set}-{args.compute_units}', report, render(report))
    print(render(report))
    if report['acceptance']['problems']:
        return 3
    return 0 if sp.decisive_passed(report['criteria']) else 1


def build_report(args, rows, diffs, chunked, speed, settings, binary_sha):
    pooled = {'max_abs': max(diffs), 'p99_abs': sp.percentile(diffs, 0.99), 'mean_abs': sum(diffs) / len(diffs),
              'frames': len(diffs)}
    state = max(r['state']['max'] for r in rows)
    drift = {r['id']: r['state']['drift'] for r in rows if r['group'] == 'long'}
    meeting_ms = sum(r['decisions']['meeting']['disagreement_ms'] for r in rows)
    chunked_max = max((c['max_abs'] for c in chunked), default=0.0)
    criteria = sp.evaluate(pooled, meeting_ms, state, drift, chunked_max, speed['coreml']['rtf'],
                           speed['coreml']['rss_growth_mb'], speed['coreml_one_call']['rss_growth_mb'])
    profile_problems = frozen_profile_problems(args.base, settings)
    acceptance = sp.acceptance_problems(rows, getattr(args, 'limit', 0), chunked, profile_problems,
                                        getattr(args, 'expected_inputs', None))
    decisions = {name: {'disagreement_ms': sum(r['decisions'][name]['disagreement_ms'] for r in rows),
                        'files_with_disagreement': sum(1 for r in rows if r['decisions'][name]['runs']),
                        'longest_run_ms': max(r['decisions'][name]['longest_run_ms'] for r in rows),
                        'setting': settings[name]['name']} for name in settings}
    flips = {f'{t:g}': {'flips': sum(r['flips'][i]['flips'] for r in rows),
                        'farthest': max(r['flips'][i]['farthest'] for r in rows)}
             for i, t in enumerate(FLIP_THRESHOLDS)}
    receipt = json.loads((model_dir(args.base) / RECEIPT_NAME).read_text(encoding='utf-8'))
    return {'set': args.set, 'compute_units': args.compute_units, 'files': len(rows),
            'audio_seconds': sum(r['seconds'] for r in rows), 'criteria': criteria, 'probability': pooled,
            'decisions': decisions, 'flips': flips, 'state_max': state, 'drift': drift, 'chunked': chunked,
            'speed': speed, 'rows': rows, 'model_files': receipt['files'], 'tools': receipt['tools'],
            'helper_sha256': binary_sha, 'frozen_profile_problems': profile_problems,
            'acceptance': {'problems': acceptance, 'verdict': ('DIAGNOSTIC' if acceptance else
                           ('ACCEPTANCE PASS' if sp.decisive_passed(criteria) else 'ACCEPTANCE FAIL'))},
            'criteria_limits': sp.CRITERIA}


def render(report):
    lines = [f"Silero 6.3 Core ML ({report['compute_units']}) against ONNX CPU: set {report['set']}, "
             f"{report['files']} files, {report['audio_seconds'] / 3600:.2f} h of audio, "
             f"{report['probability']['frames']} frames", '']
    lines.append(f"{'criterion':<66}{'value':>10}{'limit':>10}  result")
    for row in report['criteria']:
        lines.append(f"{row['criterion']:<66}{row['value']:>10.3g}{row['limit']:>10.3g}  "
                     f"{'PASS' if row['passed'] else 'FAIL'}{' (diagnostic, not counted)' if row.get('diagnostic') else ''}")
    lines.append(f"Verdict: {report['acceptance']['verdict']}")
    lines += [f"  not an acceptance run: {p}" for p in report['acceptance']['problems']]
    lines += ['', 'Speech/silence decisions (official segmentation of the probabilities of each side):']
    for name, d in report['decisions'].items():
        lines.append(f"  {name:<10}{d['setting']:<38} disagreement {d['disagreement_ms']:.0f} ms, "
                     f"files {d['files_with_disagreement']}, longest {d['longest_run_ms']:.0f} ms")
    lines.append('Frames on different sides of a threshold: '
                 + ', '.join(f"t={t}: {v['flips']} (farthest {v['farthest']:.1e})" for t, v in report['flips'].items()))
    speed = report['speed']
    lines += ['', f"Speed on {speed['audio_seconds'] / 60:.0f} min of audio (median of {SPEED_REPEATS} runs):"]
    for label, key in (('Core ML, fed in 1 s pieces', 'coreml'), ('Core ML, fed in one call', 'coreml_one_call'),
                       ('ONNX CPU, 1 thread', 'onnx_cpu_1_thread')):
        part = speed[key]
        lines.append(f"  {label:<28} RTF {part['rtf']:.4f} ({part['vad_seconds']:.1f} s), "
                     f"RSS growth {part['rss_growth_mb']:.0f} MB")
    for name, d in report['drift'].items():
        lines.append(f"State error over time, {name}: " + ' '.join(f'{x:.1e}' for x in d['per_bucket_max'])
                     + f" (first/last quarter mean {d['first_quarter_mean']:.1e} / {d['last_quarter_mean']:.1e})")
    for c in report['chunked']:
        lines.append(f"Chunked feed {c['chunk_samples']} samples on {c['id']}: max |dp| {c['max_abs']:.1e}")
    for line in report['frozen_profile_problems']:
        lines.append(f'WARNING: {line}')
    return '\n'.join(lines) + '\n'


def command_check_paths(args):
    """Exit 2 unless the cache root and the venv path are real directories without symlinks."""
    problems = [p for name in ENV_DIRS for p in path_problems(BASE / name)]
    for line in problems:
        print(line, file=sys.stderr)
    return 2 if problems else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    sub.add_parser('check-paths')
    sub.add_parser('convert')
    sub.add_parser('check')
    sub.add_parser('prepare')
    parity = sub.add_parser('parity')
    parity.add_argument('--set', choices=[*SETS, 'all'], default='all')
    parity.add_argument('--compute-units', choices=['cpuOnly', 'cpuAndGPU', 'cpuAndNeuralEngine', 'all'],
                        default='cpuOnly')
    parity.add_argument('--expected-inputs', type=Path, help='Local JSON manifest with counts and audio-pair digests')
    parity.add_argument('--limit', type=int, default=0, help='smoke test: first N files of each set')
    reference = sub.add_parser('reference-run')
    reference.add_argument('audio')
    args = parser.parse_args(argv)
    args.base = str(BASE)
    if args.command == 'parity' and args.expected_inputs is not None:
        try:
            args.expected_inputs = sp.validate_expected_inputs(json.loads(args.expected_inputs.read_text(encoding='utf-8')))
        except (OSError, ValueError) as error:
            parser.error(f'Invalid local input manifest: {error}')
    if args.command not in ('reference-run', 'check-paths'):
        problems = path_problems(BASE)
        if problems:
            print('Refusing to run:\n' + '\n'.join(problems), file=sys.stderr)
            return 2
    if args.command == 'prepare':
        import vad_bench as vb
        return vb.main(['prepare'])
    return {'check-paths': command_check_paths, 'convert': command_convert, 'check': command_check,
            'parity': command_parity, 'reference-run': command_reference_run}[args.command](args)


if __name__ == '__main__':
    sys.exit(main())
