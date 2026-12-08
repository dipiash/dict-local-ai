#!/usr/bin/env python3
"""Score private, annotated People probes; this does not perform diarization or ASR."""
import argparse
import collections
import json
import math
from pathlib import Path


def wilson(k, n, z=1.959963984540054):
    if n == 0:
        return None
    p = k / n
    denominator = 1 + z*z/n
    midpoint = (p + z*z/(2*n))/denominator
    half = z*math.sqrt(p*(1-p)/n + z*z/(4*n*n))/denominator
    return [max(0, midpoint-half), min(1, midpoint+half)]


def edits(ref, hyp):
    row = list(range(len(hyp)+1))
    for i, a in enumerate(ref, 1):
        nxt = [i]
        for j, b in enumerate(hyp, 1):
            nxt.append(min(row[j]+1, nxt[-1]+1, row[j-1]+(a != b)))
        row = nxt
    return row[-1]


def score(rows):
    if not isinstance(rows, list) or not rows:
        raise ValueError('expected nonempty JSON array')
    groups = {s: {'speaker': set(), 'session': set()} for s in ('calibration','holdout')}
    ids = set()
    known = correct = unknown = false_accepts = wrong_known = rejected_known = 0
    accepted = total = 0
    words = base_edits = new_edits = 0
    has_wer = 0
    clusters = collections.Counter()
    strata = collections.defaultdict(collections.Counter)
    for r in rows:
        if r['split'] not in groups or not all(isinstance(r[k], str) and r[k] for k in ('probe_id','speaker','session','stratum')):
            raise ValueError('invalid split or identifier')
        if r['probe_id'] in ids:
            raise ValueError('duplicate probe_id')
        ids.add(r['probe_id'])
        if type(r['known']) is not bool:
            raise ValueError('known must be boolean')
        if r['predicted'] is not None and (not isinstance(r['predicted'], str) or not r['predicted']):
            raise ValueError('predicted must be nonempty identity or null')
        if r['known']:
            if not isinstance(r.get('enrollment_session'), str) or not r['enrollment_session'] or r['enrollment_session']==r['session']:
                raise ValueError('known speaker requires separate enrollment session')
        groups[r['split']]['speaker'].add(r['speaker'])
        groups[r['split']]['session'].add(r['session'])
        if r['known']:
            groups[r['split']]['session'].add(r['enrollment_session'])
        if r['split'] != 'holdout':
            continue
        total += 1
        clusters[(r['speaker'],r['session'])] += 1
        st = strata[r['stratum']]
        accepted += r['predicted'] is not None
        st['total'] += 1
        if r['known']:
            known += 1
            st['known'] += 1
            if r['predicted'] == r['speaker']:
                correct += 1
                st['correct_known'] += 1
            elif r['predicted'] is None:
                rejected_known += 1
            else:
                wrong_known += 1
        else:
            unknown += 1
            st['unknown'] += 1
            if r['predicted'] is not None:
                false_accepts += 1
                st['false_accepts'] += 1
        keys = ('reference_words','baseline_words','candidate_words')
        if any(k in r for k in keys):
            if not all(isinstance(r.get(k), list) and all(isinstance(w,str) for w in r[k]) for k in keys):
                raise ValueError('WER requires all three pre-normalized token arrays')
            words += len(r['reference_words'])
            base_edits += edits(r['reference_words'],r['baseline_words'])
            new_edits += edits(r['reference_words'],r['candidate_words'])
            has_wer += 1
    for k in ('speaker','session'):
        if groups['calibration'][k] & groups['holdout'][k]:
            raise ValueError(f'{k} leakage across calibration/holdout')
    if not all(groups[s]['speaker'] for s in groups):
        raise ValueError('both splits required')
    acc_ci = wilson(correct,known)
    fa_ci = wilson(false_accepts,unknown)
    point_pass = bool(known and unknown and correct/known>=.95 and false_accepts/unknown<=.01)
    confidence_pass = bool(acc_ci and fa_ci and acc_ci[0]>=.95 and fa_ci[1]<=.01)
    return {
        'holdout_probes': total,'known':known,'correct_known':correct,'rejected_known':rejected_known,'wrong_known':wrong_known,'unknown':unknown,'false_accepts_unknown':false_accepts,
        'known_correct_rate':correct/known if known else None,'unknown_false_accept_rate':false_accepts/unknown if unknown else None,'coverage':accepted/total if total else None,
        'known_correct_wilson_95':acc_ci,'unknown_false_accept_wilson_95':fa_ci,
        'point_targets_met':point_pass,'row_level_confidence_targets_met':confidence_pass,'speaker_session_clusters':len(clusters),'max_probes_per_cluster':max(clusters.values(),default=0),
        'wer_baseline':base_edits/words if words else None,'wer_candidate':new_edits/words if words else None,'wer_scored_probes':has_wer,'wer_reference_words':words,
        'strata':dict(strata),'DER':'NOT RUN (requires timestamped reference/hypothesis and global speaker mapping)', 'release_gate':'NOT ESTABLISHED',
        'limitations':['Rows are not necessarily statistically independent; confidence intervals are descriptive. Require independent clusters and cluster-aware uncertainty.','No validation of consent, true identity, gallery membership, audio quality or pre-normalization.','Do not treat synthetic data as a representative real corpus.','Manual-assignment priority, privacy, WER/DER regression and native scenarios are separate gates.']
    }


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('input',type=Path)
    p.add_argument('--out',type=Path,required=True)
    a=p.parse_args()
    result=score(json.loads(a.input.read_text()))
    with a.out.open('x') as f:
        json.dump(result,f,ensure_ascii=False,indent=2)
    print('Evaluation metrics saved; release approval remains pending.')


if __name__=='__main__':
    main()
