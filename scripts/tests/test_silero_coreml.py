import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'evaluation'))
import silero_coreml as sc  # noqa: E402
import silero_parity as sp  # noqa: E402


def digest(data):
    return hashlib.sha256(data).hexdigest()


class ModelFiles(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.base = Path(self._tmp.name)
        self.folder = sc.model_dir(self.base)
        self.root = self.folder / sc.MODEL_NAME
        (self.root / 'weights').mkdir(parents=True)
        self.contents = {'model.mil': b'graph', 'weights/weight.bin': b'weights', 'coremldata.bin': b'random-id'}
        for name, data in self.contents.items():
            (self.root / name).write_bytes(data)
        self.pinned = {name: digest(self.contents[name]) for name in ('model.mil', 'weights/weight.bin')}
        self.write_receipt({name: digest(data) for name, data in self.contents.items()})

    def write_receipt(self, files):
        (self.folder / sc.RECEIPT_NAME).write_text(json.dumps({'files': files}), encoding='utf-8')

    def test_matching_files_have_no_problems(self):
        self.assertEqual(sc.model_problems(self.base, self.pinned), [])

    def test_empty_pin_is_refused(self):
        with mock.patch.object(sc, 'COREML_FILES', {}):
            self.assertIn('no sha256', sc.model_problems(self.base)[0])

    def test_missing_receipt_is_refused(self):
        (self.folder / sc.RECEIPT_NAME).unlink()
        self.assertIn('receipt', sc.model_problems(self.base, self.pinned)[0])

    def test_changed_file_differs_from_the_receipt(self):
        (self.root / 'coremldata.bin').write_bytes(b'other')
        self.assertTrue(any('differs from the receipt' in p for p in sc.model_problems(self.base, self.pinned)))

    def test_missing_file_is_reported(self):
        (self.root / 'weights' / 'weight.bin').unlink()
        self.assertTrue(any('is missing' in p for p in sc.model_problems(self.base, self.pinned)))

    def test_extra_file_is_reported(self):
        (self.root / 'extra.bin').write_bytes(b'x')
        self.assertTrue(any('not in the receipt' in p for p in sc.model_problems(self.base, self.pinned)))

    def test_receipt_that_disagrees_with_the_pin_is_refused(self):
        wrong = dict(self.pinned, **{'model.mil': digest(b'other graph')})
        self.assertTrue(any('does not match the pinned' in p for p in sc.model_problems(self.base, wrong)))

    def test_the_pinned_hashes_of_the_script_cover_graph_and_weights(self):
        self.assertEqual(set(sc.COREML_FILES), {'metadata.json', 'model.mil', 'weights/weight.bin'})
        self.assertTrue(all(len(v) == 64 for v in sc.COREML_FILES.values()))


class InputFiles(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.base = Path(self._tmp.name)
        (self.base / 'vad' / 'audio').mkdir(parents=True)
        items = []
        for name, kind in (('a', 'variant'), ('b', 'variant'), ('long', 'meeting-long')):
            data = name.encode()
            (self.base / 'vad' / 'audio' / f'{name}.wav').write_bytes(data)
            items.append({'id': name, 'kind': kind, 'audio': f'audio/{name}.wav', 'hashes': {'audio': digest(data)}})
        self.items = items
        self.write()

    def write(self):
        (self.base / 'vad' / 'vad-corpus.json').write_text(json.dumps({'items': self.items}), encoding='utf-8')

    def test_synthetic_set_has_the_short_items_and_long_set_the_meetings(self):
        self.assertEqual([i[0] for i in sc.input_files(self.base, 'synthetic')], ['a', 'b'])
        self.assertEqual([i[0] for i in sc.input_files(self.base, 'long')], ['long'])

    def test_limit_keeps_the_first_files(self):
        self.assertEqual([i[0] for i in sc.input_files(self.base, 'synthetic', limit=1)], ['a'])

    def test_audio_that_differs_from_the_manifest_is_refused(self):
        (self.base / 'vad' / 'audio' / 'a.wav').write_bytes(b'changed')
        with self.assertRaises(SystemExit):
            sc.input_files(self.base, 'synthetic')

    def test_commonvoice_set_reads_the_fixed_folder(self):
        folder = self.base / 'cv'
        folder.mkdir()
        (folder / 'cv-vad-01.wav').write_bytes(b'x')
        with mock.patch.object(sc, 'CV_AUDIO', folder):
            self.assertEqual([i[0] for i in sc.input_files(self.base, 'commonvoice')], ['cv-vad-01'])
        with mock.patch.object(sc, 'CV_AUDIO', self.base / 'none'), self.assertRaises(SystemExit):
            sc.input_files(self.base, 'commonvoice')


class Paths(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name) / 'root'
        self.root.mkdir()
        self.outside = Path(self._tmp.name) / 'outside'
        self.outside.mkdir()

    def test_path_inside_the_root_is_allowed(self):
        self.assertEqual(sc.path_problems(self.root / 'a' / 'b.json', self.root), [])

    def test_path_outside_or_escaping_with_dots_is_refused(self):
        self.assertTrue(sc.path_problems(self.outside / 'b.json', self.root))
        self.assertTrue(sc.path_problems(self.root / '..' / 'outside' / 'b.json', self.root))
        self.assertTrue(sc.path_problems(self.root, self.root))

    def test_symlink_component_is_refused(self):
        (self.root / 'link').symlink_to(self.outside)
        self.assertTrue(any('symlink' in p for p in sc.path_problems(self.root / 'link' / 'b.json', self.root)))

    def test_root_that_is_a_symlink_or_missing_is_refused(self):
        link = Path(self._tmp.name) / 'rootlink'
        link.symlink_to(self.root)
        self.assertTrue(sc.path_problems(link / 'a', link))
        self.assertTrue(sc.path_problems(self.root / 'a', Path(self._tmp.name) / 'none'))

    def test_main_refuses_a_cache_root_that_is_a_symlink(self):
        link = Path(self._tmp.name) / 'rootlink'
        link.symlink_to(self.root)
        with mock.patch.object(sc, 'CACHE_ROOT', link), mock.patch.object(sc, 'BASE', link / 'bench'):
            self.assertEqual(sc.main(['check']), 2)
            self.assertEqual(sc.main(['check-paths']), 2)

    def test_check_paths_covers_the_venv_and_the_uv_folders(self):
        self.assertEqual(sc.ENV_DIRS, ('venv-silero-coreml', 'uv-cache', 'uv-python'))
        bench = self.root / 'bench'
        bench.mkdir()
        with mock.patch.object(sc, 'CACHE_ROOT', self.root), mock.patch.object(sc, 'BASE', bench):
            self.assertEqual(sc.main(['check-paths']), 0)
            for name in sc.ENV_DIRS:
                (bench / name).symlink_to(self.outside)
                self.assertEqual(sc.main(['check-paths']), 2, name)
                (bench / name).unlink()

    def test_there_are_no_path_options(self):
        for option in ('--base', '--out'):
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                sc.main(['parity', option, '/tmp/x'])


class DerivedPaths(unittest.TestCase):
    """Every write goes through `safe`: a symlink anywhere on the way to a derived path is refused."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        tmp = Path(self._tmp.name)
        self.root, self.outside = tmp / 'root', tmp / 'outside'
        self.base = self.root / 'bench'
        self.base.mkdir(parents=True)
        self.outside.mkdir()
        patcher = mock.patch.object(sc, 'CACHE_ROOT', self.root)
        patcher.start()
        self.addCleanup(patcher.stop)

    def link_output_folder(self):
        (self.base / 'silero-coreml').symlink_to(self.outside)

    def test_report_through_a_linked_output_folder_is_refused(self):
        self.link_output_folder()
        with self.assertRaises(SystemExit):
            sc.write_report(self.base, 'parity', {}, 'text')
        self.assertEqual(list(self.outside.iterdir()), [])

    def test_a_linked_txt_report_stops_both_writes(self):
        folder = self.base / 'silero-coreml'
        folder.mkdir()
        (folder / 'parity.txt').symlink_to(self.outside / 'victim.txt')
        with self.assertRaises(SystemExit):
            sc.write_report(self.base, 'parity', {}, 'text')
        self.assertFalse((folder / 'parity.json').exists())
        self.assertFalse((self.outside / 'victim.txt').exists())

    def test_report_files_are_written_inside_the_cache(self):
        paths = sc.write_report(self.base, 'parity', {'a': 1}, 'text')
        self.assertEqual([p.name for p in paths], ['parity.json', 'parity.txt'])
        self.assertEqual(json.loads(paths[0].read_text()), {'a': 1})

    def test_work_dir_is_inside_the_cache_and_removed_and_refuses_a_link(self):
        with sc.work_dir(self.base, 'convert-') as path:
            self.assertEqual(path.parent, self.base / 'silero-coreml')
            self.assertTrue(path.is_dir())
        self.assertFalse(path.exists())
        shutil.rmtree(self.base / 'silero-coreml')
        self.link_output_folder()
        with self.assertRaises(SystemExit), sc.work_dir(self.base, 'convert-'):
            pass
        self.assertEqual(list(self.outside.iterdir()), [])

    def test_work_dir_ignores_tmpdir(self):
        with mock.patch.dict(os.environ, {'TMPDIR': str(self.outside)}), sc.work_dir(self.base, 'p-') as path:
            self.assertTrue(str(path).startswith(str(self.root)))

    def test_helper_build_is_refused_before_swift_runs(self):
        self.link_output_folder()
        with mock.patch.object(sc.subprocess, 'run') as run, self.assertRaises(SystemExit):
            sc.build_helper(self.base)
        run.assert_not_called()

    def test_helper_build_scratch_is_inside_the_cache(self):
        done = mock.Mock(returncode=0, stdout=str(self.base / 'bin'))
        with mock.patch.object(sc.subprocess, 'run', return_value=done) as run:
            sc.build_helper(self.base)
        self.assertIn(str(self.base / 'silero-coreml' / 'build'), run.call_args_list[0].args[0])

    def test_installing_the_model_through_a_linked_target_is_refused(self):
        part = self.base / 'part'
        part.mkdir()
        link = self.base / 'model'
        link.symlink_to(self.outside)
        with self.assertRaises(SystemExit):
            sc.install_model(part, link, {'m': 'x'}, {'m': 'x'})
        self.assertTrue(self.outside.exists())


class Subprocesses(unittest.TestCase):
    def test_python_is_started_without_bytecode(self):
        script = (Path(sc.__file__).parent / 'bench-silero-coreml.sh').read_text()
        self.assertEqual(script.count('-B -I scripts/evaluation/silero_coreml.py'), 2)
        self.assertNotIn('python3 -I', script)
        self.assertIn('UV_CACHE_DIR="$bench/uv-cache"', script)
        self.assertIn('UV_PYTHON_INSTALL_DIR="$bench/uv-python"', script)
        self.assertNotIn('DICT_BENCH_DIR', script)
        self.assertNotIn('--base', script)
        seen = []
        done = mock.Mock(returncode=0, stdout=json.dumps({'seconds': 1, 'audio_seconds': 10, 'rss_growth_bytes': 0}))

        def run(command, **kwargs):
            seen.append(command)
            return done
        helper = {'chunk_samples': 0, 'vad_seconds': 1, 'load_seconds': 0, 'rtf': 0, 'rss_growth_mb': 0,
                  'peak_rss_mb': 0}
        with mock.patch.object(sc.subprocess, 'run', run), mock.patch.object(sc, 'helper_speed', return_value=helper):
            sc.speed_runs('bin', 'base', 'cpuOnly', 'a.wav', 'work')
        self.assertTrue(seen and all(c[1:3] == ['-B', '-I'] for c in seen))

    @staticmethod
    def observed(samples, chunk, calls=None, biggest=None, smallest=None):
        """What a helper that really fed `chunk`-sample blocks reports (the last block may be shorter)."""
        if chunk == 0:
            return {'appendCalls': calls or 1, 'appendMaxSamples': biggest or samples,
                    'appendMinSamples': smallest or samples}
        full, rest = divmod(samples, chunk)
        return {'appendCalls': calls or full + (1 if rest else 0), 'appendMaxSamples': biggest or chunk,
                'appendMinSamples': smallest or (rest or chunk)}

    def fake_helper(self, asked, **faults):
        def fake(binary, audio, base, units, report, chunk=0, state_every=0):
            asked.append(chunk)
            return {'chunkSamples': chunk, 'samples': 160500, 'vadSeconds': 1.0, 'loadSeconds': 0.1,
                    'residentBytesAfter': 10, 'residentBytesBeforeLoad': 5, 'peakResidentBytes': 20,
                    **self.observed(160500, chunk, **faults)}
        return fake

    def test_speed_run_feeds_the_acceptance_call_pieces_of_16000_and_the_diagnostic_call_the_whole_file(self):
        asked = []
        done = mock.Mock(returncode=0, stdout=json.dumps({'seconds': 1, 'audio_seconds': 10, 'rss_growth_bytes': 0}))
        with mock.patch.object(sc, 'run_helper', self.fake_helper(asked)), mock.patch.object(
                sc.subprocess, 'run', return_value=done):
            result = sc.speed_runs('bin', 'b', 'cpuOnly', 'a.wav', 'w')
        self.assertEqual(asked, [16000] * sc.SPEED_REPEATS + [0] * sc.SPEED_REPEATS)
        self.assertEqual((result['coreml']['chunk_samples'], result['coreml']['observed_max_block'],
                          result['coreml']['append_calls']), (16000, 16000, 11))
        self.assertEqual((result['coreml_one_call']['chunk_samples'], result['coreml_one_call']['append_calls']), (0, 1))

    def test_blocks_that_differ_from_the_request_are_refused(self):
        for faults in (dict(biggest=160500, calls=1, smallest=160500), dict(calls=3), dict(biggest=8000),
                       dict(smallest=16001)):
            with mock.patch.object(sc, 'run_helper', self.fake_helper([], **faults)), self.assertRaises(SystemExit):
                sc.helper_speed('bin', 'b', 'cpuOnly', 'a.wav', 'w', sc.STREAM_PIECE)

    def test_a_whole_file_call_reported_for_a_one_call_request_must_be_one_call(self):
        with mock.patch.object(sc, 'run_helper', self.fake_helper([], calls=5)), self.assertRaises(SystemExit):
            sc.helper_speed('bin', 'b', 'cpuOnly', 'a.wav', 'w', 0)

    def test_the_accepted_piece_is_one_second(self):
        self.assertEqual(sc.STREAM_PIECE, 16000)
        self.assertEqual(sp.STREAM_PIECE_SAMPLES, 16000)


class InstallModel(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        base = Path(self._tmp.name)
        patcher = mock.patch.object(sc, 'CACHE_ROOT', base)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.target, self.part = base / 'model', base / 'model.part'
        for folder, text in ((self.target, 'old'), (self.part, 'new')):
            folder.mkdir()
            (folder / 'f').write_text(text)

    def test_pin_mismatch_keeps_the_working_model_and_drops_the_new_files(self):
        changed = sc.install_model(self.part, self.target, {'model.mil': 'other'}, {'model.mil': 'pinned'})
        self.assertEqual(changed, ['model.mil'])
        self.assertEqual((self.target / 'f').read_text(), 'old')
        self.assertFalse(self.part.exists())

    def test_matching_pin_replaces_the_working_model(self):
        self.assertEqual(sc.install_model(self.part, self.target, {'model.mil': 'x'}, {'model.mil': 'x'}), [])
        self.assertEqual((self.target / 'f').read_text(), 'new')
        self.assertFalse(self.part.exists())


class ChunkedCheck(unittest.TestCase):
    def test_the_base_is_one_append_of_the_whole_file_without_checkpoints(self):
        calls = []

        def fake(binary, audio, base, units, report, chunk=0, state_every=0):
            calls.append((chunk, state_every))
            return {'probabilities': [0.5, 0.25]}
        items = [('long1', 'long', Path('l.wav')), ('short1', 'synthetic', Path('s.wav'))]
        with mock.patch.object(sc, 'run_helper', fake):
            rows = sc.chunked_check(items, 'b', 'cpuOnly', 'bin', 'work')
        self.assertEqual(calls, [(0, 0), (1000, 0), (0, 0), (511, 0)])
        self.assertEqual([(r['id'], r['chunk_samples'], r['max_abs']) for r in rows],
                         [('long1', 1000, 0), ('short1', 511, 0)])

    def test_a_difference_between_base_and_chunked_feed_is_reported(self):
        def fake(binary, audio, base, units, report, chunk=0, state_every=0):
            return {'probabilities': [0.5, 0.25 + (0.01 if chunk else 0)]}
        with mock.patch.object(sc, 'run_helper', fake):
            rows = sc.chunked_check([('l', 'long', Path('l.wav'))], 'b', 'cpuOnly', 'bin', 'work')
        self.assertAlmostEqual(rows[0]['max_abs'], 0.01)


class CorpusPins(unittest.TestCase):
    def test_pinned_digests_cover_ids_and_audio_content(self):
        items = {'synthetic': [('a', 'synthetic', Path('a.wav')), ('b', 'synthetic', Path('b.wav'))]}
        hashes = {'a': 'h1', 'b': 'h2'}
        expected = {'synthetic': {'count': 2, 'pairs_sha256': sp.pairs_digest([('a', 'h1'), ('b', 'h2')])}}
        self.assertEqual(sc.corpus_problems(items, hashes, expected), [])
        self.assertTrue(sc.corpus_problems(items, {'a': 'h1', 'b': 'changed'}, expected))
        self.assertTrue(sc.corpus_problems({'synthetic': items['synthetic'][:1]}, hashes, expected))

    def test_inputs_are_hashed_from_the_files_not_from_the_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            wav = Path(tmp) / 'x.wav'
            wav.write_bytes(b'content')
            with mock.patch.object(sc, 'input_files', return_value=[('x', 'commonvoice', wav)]):
                _, hashes = sc.hash_inputs(tmp, ('commonvoice',), 0)
            self.assertEqual(hashes, {'x': digest(b'content')})

    def test_missing_local_manifest_is_not_an_acceptance_run(self):
        self.assertIsNone(sp.EXPECTED_INPUTS)
        self.assertTrue(sc.corpus_problems({}, {}))


class FrozenProfiles(unittest.TestCase):
    def test_names_are_compared_with_the_frozen_protocol(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / 'vad').mkdir()
            settings = {'meeting': {'name': 'M'}, 'dictation': {'name': 'D'}}
            self.assertIn('not compared', sc.frozen_profile_problems(tmp, settings)[0])
            frozen = {'chosen': {'C': {'meeting': {'name': 'M'}, 'dictation': {'name': 'D'}}}}
            (Path(tmp) / 'vad' / 'frozen-protocol.json').write_text(json.dumps(frozen), encoding='utf-8')
            self.assertEqual(sc.frozen_profile_problems(tmp, settings), [])
            self.assertEqual(len(sc.frozen_profile_problems(tmp, {**settings, 'meeting': {'name': 'X'}})), 1)


class Report(unittest.TestCase):
    def row(self, identity, group='synthetic', max_abs=1e-7, disagreement=0.0, points=40):
        decision = {'segments_reference': 1, 'segments_candidate': 1, 'disagreement_ms': disagreement,
                    'disagreement_share': 0, 'runs': 1 if disagreement else 0, 'longest_run_ms': disagreement,
                    'run_ms': []}
        checkpoints = [(i * 31, 1e-6) for i in range(1, points + 1)]
        return {'id': identity, 'group': group, 'audio_sha256': f'sha-{identity}',
                'seconds': 1800 if group == 'long' else 10,
                'probability': {'frames': 100, 'max_abs': max_abs, 'p99_abs': 1e-8, 'mean_abs': 1e-9,
                                'worst_frame': 1},
                'decisions': {n: dict(decision) for n in ('meeting', 'dictation', 'as_is')},
                'flips': [sp.frame_flips([0.1], [0.1], t) for t in sc.FLIP_THRESHOLDS],
                'state': {'max': 1e-6, 'final': 1e-6, 'final_frames': 1250,
                          'drift': sp.drift_summary(checkpoints, 1250)},
                'vad_seconds': 0.1, 'load_seconds': 0.01}

    def rows(self):
        return [self.row('a'), self.row('long', 'long'), self.row('cv', 'commonvoice')]

    def build(self, rows=None, diffs=(1e-7,), limit=0, chunked=None, profile_ok=True, expected=True):
        rows = rows or self.rows()
        fixed = {g: {'count': len([r for r in rows if r['group'] == g]),
                     'pairs_sha256': sp.pairs_digest([(r['id'], r['audio_sha256']) for r in rows if r['group'] == g])}
                 for g in ('synthetic', 'long', 'commonvoice')}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(sp, 'EXPECTED_INPUTS',
                                                                      fixed if expected else sp.EXPECTED_INPUTS):
            folder = sc.model_dir(tmp)
            folder.mkdir(parents=True)
            (folder / sc.RECEIPT_NAME).write_text(json.dumps({'files': {}, 'tools': {}}), encoding='utf-8')
            speed = {'audio_seconds': 1800, 'coreml': {'rtf': 0.004, 'vad_seconds': 7, 'load_seconds': 0.1,
                                                     'rss_growth_mb': 20, 'peak_rss_mb': 300},
                     'coreml_one_call': {'rtf': 0.004, 'vad_seconds': 7, 'load_seconds': 0.1, 'rss_growth_mb': 130,
                                         'peak_rss_mb': 400},
                     'onnx_cpu_1_thread': {'rtf': 0.005, 'vad_seconds': 9, 'rss_growth_mb': 40}}
            args = type('Args', (), {'base': tmp, 'set': 'all', 'compute_units': 'cpuOnly', 'limit': limit})
            settings = {n: {'name': n} for n in ('meeting', 'dictation', 'as_is')}
            if profile_ok:
                (Path(tmp) / 'vad').mkdir()
                frozen = {'chosen': {'C': {n: {'name': n} for n in ('meeting', 'dictation')}}}
                (Path(tmp) / 'vad' / 'frozen-protocol.json').write_text(json.dumps(frozen), encoding='utf-8')
            chunked = chunked if chunked is not None else [
                {'id': 'long', 'chunk_samples': 1000, 'max_abs': 0.0, 'frames': 5},
                {'id': 'a', 'chunk_samples': 511, 'max_abs': 0.0, 'frames': 5}]
            return sc.build_report(args, rows, list(diffs), chunked, speed, settings, 'sha')

    def test_good_rows_pass_every_criterion_and_render(self):
        report = self.build()
        self.assertTrue(sp.decisive_passed(report['criteria']))
        self.assertEqual(report['acceptance'], {'problems': [], 'verdict': 'ACCEPTANCE PASS'})
        self.assertEqual(list(report['drift']), ['long'])
        text = sc.render(report)
        self.assertIn('Verdict: ACCEPTANCE PASS', text)
        self.assertIn('FAIL (diagnostic, not counted)', text)

    def test_a_decision_disagreement_fails_the_meeting_criterion(self):
        rows = self.rows()
        rows[0] = self.row('a', disagreement=32.0)
        report = self.build(rows)
        failed = [r['criterion'] for r in report['criteria'] if not r['passed'] and not r['diagnostic']]
        self.assertEqual(failed, ['meeting profile speech/silence disagreement (ms)'])
        self.assertEqual(report['acceptance']['verdict'], 'ACCEPTANCE FAIL')

    def test_one_call_rss_fail_is_listed_but_does_not_decide(self):
        diagnostic = [r for r in self.build()['criteria'] if r['diagnostic']]
        self.assertEqual(len(diagnostic), 1)
        self.assertFalse(diagnostic[0]['passed'])

    def test_partial_runs_and_a_wrong_profile_are_diagnostic_only(self):
        cases = {'limit': dict(limit=2), 'no chunked': dict(chunked=[]), 'profile': dict(profile_ok=False),
                 'not the fixed corpus': dict(expected=False),
                 'long recording without checkpoints': dict(rows=[self.row('a'), self.row('long', 'long', points=0),
                                                                  self.row('cv', 'commonvoice')])}
        for name, extra in cases.items():
            report = self.build(**extra)
            self.assertEqual(report['acceptance']['verdict'], 'DIAGNOSTIC', name)
            self.assertTrue(report['acceptance']['problems'], name)

    def test_pooled_values_come_from_all_frames(self):
        report = self.build(diffs=[0.0] * 98 + [2e-4, 3e-4])
        self.assertEqual(report['probability']['frames'], 100)
        self.assertAlmostEqual(report['probability']['max_abs'], 3e-4)
        self.assertAlmostEqual(report['probability']['p99_abs'], 2e-4)


if __name__ == '__main__':
    unittest.main()
