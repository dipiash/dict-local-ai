import argparse
import json
from pathlib import Path
from corpus_manifest import validate, require
from score_people import score as score_people
from score_der import score_corpus


def evaluate(manifest, probes, baseline, candidate, audio_root=None):
    metadata = validate(manifest, audio_root)
    records = {r['recording_id']: r for r in manifest['recordings']}
    gallery = {s: {} for s in ('calibration', 'holdout')}
    for r in records.values():
        if r['role'] == 'enrollment':
            gallery[r['split']].setdefault(r['speakers'][0], set()).add(r['session'])
    require(isinstance(probes, list) and probes, 'nonempty probe array required')
    for p in probes:
        r = records.get(p.get('recording_id'))
        require(r is not None and r['role'] == 'evaluation' and p['split'] == r['split'] and p['session'] == r['session'] and p['speaker'] in r['speakers'], 'probe must reference matching evaluation recording')
        entries = gallery[p['split']]
        require(type(p['known']) is bool and p['known'] == (p['speaker'] in entries), 'known label contradicts enrollment gallery')
        require(p['predicted'] is None or p['predicted'] in entries, 'prediction not in enrollment gallery')
        if p['known']:
            require(p.get('enrollment_session') in entries[p['speaker']], 'enrollment session not in gallery')
    identity = score_people(probes)
    expected = {r['recording_id'] for r in records.values() if r['split'] == 'holdout' and r['role'] == 'evaluation'}
    require(isinstance(baseline, list) and isinstance(candidate, list), 'DER inputs must be arrays')
    b = {r['recording_id']: r for r in baseline}
    c = {r['recording_id']: r for r in candidate}
    require(set(b) == set(c) == expected and len(b) == len(baseline) and len(c) == len(candidate), 'DER comparison must cover the same complete holdout evaluation recordings')
    for key in expected:
        require(b[key]['duration'] == c[key]['duration'] == records[key]['duration'], 'DER durations differ')
        canonical = lambda items: sorted((s['start'], s['end'], s['speaker']) for s in items)
        require(canonical(b[key]['reference']) == canonical(c[key]['reference']), 'DER ground truth differs')
    der_base, der_candidate = score_corpus(baseline), score_corpus(candidate)
    wer_full = identity['wer_scored_probes'] == identity['holdout_probes'] and identity['wer_reference_words'] > 0
    no_word_changes = wer_full and all(p['baseline_words'] == p['candidate_words'] for p in probes if p['split'] == 'holdout')
    der_available = der_base['der'] is not None and der_candidate['der'] is not None
    der_delta = der_candidate['der'] - der_base['der'] if der_available else None
    return {'corpus': metadata, 'identity': identity, 'der_baseline': der_base, 'der_candidate': der_candidate, 'der_delta': der_delta, 'identity_only_words_unchanged': no_word_changes, 'wer_full_probe_coverage': wer_full, 'numeric_diagnostics': {'point_identity_targets_met': identity['point_targets_met'], 'row_confidence_targets_met': identity['row_level_confidence_targets_met'], 'der_no_regression': der_available and der_delta <= 0, 'wer_no_regression': wer_full and identity['wer_candidate'] <= identity['wer_baseline']}, 'release_gate': 'NOT ESTABLISHED', 'remaining_gates': ['Independent review of real corpus and consent', 'Cluster-aware confidence and prespecified thresholds', 'Exact timestamp/cluster invariants, manual assignment priority, privacy and native tests']}


def main():
    p = argparse.ArgumentParser(description='Evaluate matched holdout results without granting automatic release approval.')
    for name in ('manifest', 'probes', 'baseline', 'candidate'):
        p.add_argument(name, type=Path)
    p.add_argument('--audio-root', type=Path)
    p.add_argument('--out', type=Path, required=True)
    a = p.parse_args()
    result = evaluate(*(json.loads(getattr(a, name).read_text()) for name in ('manifest', 'probes', 'baseline', 'candidate')), audio_root=a.audio_root)
    with a.out.open('x') as stream:
        json.dump(result, stream, indent=2)


if __name__ == '__main__':
    main()
