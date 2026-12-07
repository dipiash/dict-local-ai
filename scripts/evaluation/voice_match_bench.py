#!/usr/bin/env python3
"""Profile matching reference implementation and local evaluation.

`decide`, `vote` and `match` are the twins of `VoiceProfileMatcher` (Sources/DictCore/Voice). The parity fixture
scripts/tests/fixtures/voice_match_parity.json keeps both on the same decisions; the Swift test reads it.
`measure` reads the vectors that the Swift harness wrote (VOICE_MATCH_MEASURE, outside the repository) and
prints the table by threshold. Audio and texts never reach the output: only numbers.
Subcommands: parity [--fixture PATH], measure --dir DIR --reference-test FILE [--cli-report FILE].
"""
import argparse
import json
import math
import sys
from pathlib import Path

import numpy as np

SETTINGS = {'threshold': 0.60, 'margin': 0.05, 'minimum_turn_seconds': 1.0, 'leader_share': 0.6,
            'leader_tolerance': 0.1}
FIXTURE = Path(__file__).resolve().parent.parent / 'tests' / 'fixtures' / 'voice_match_parity.json'
PARITY_MARGIN = 1e-3


def unit(vector):
    """Unit vector as Swift builds it: float32 input, then float64 sums in order. None for a non-finite or
    (almost) zero vector. numpy sums in another order and would flip a score at the threshold."""
    if vector is None:
        return None
    values = [float(x) for x in np.asarray(vector, dtype=np.float32)]
    if not all(math.isfinite(x) for x in values):
        return None
    total = 0.0
    for x in values:
        total += x * x
    norm = math.sqrt(total)
    return None if norm <= 1e-6 else [x / norm for x in values]


def dot(a, b):
    total = 0.0
    for x, y in zip(a, b):
        total += x * y
    return total


def ssum(values):
    """Sum in order like Swift `reduce`; the builtin sum is compensated on Python 3.12+."""
    total = 0.0
    for v in values:
        total += v
    return total


def units_of(profiles):
    """{label: [unit vectors]}, in label order; the first of equal scores wins."""
    return {label: [unit(v) for v in profiles[label]] for label in sorted(profiles)}


def scores_of(people, vector):
    u = unit(vector)
    if u is None or len(u) != len(next(iter(people.values()))[0]):
        return None
    return [(label, max(dot(x, u) for x in vectors)) for label, vectors in people.items()]


def decide(people, vector, settings=SETTINGS):
    """One vector against all people. `people` comes from `units_of`."""
    scores = scores_of(people, vector)
    if scores is None:
        return {'candidate': None, 'similarity': 0.0, 'margin': None, 'verdict': 'unknown'}
    best = 0
    for i, (_, score) in enumerate(scores):
        if score > scores[best][1]:
            best = i
    others = [s for i, (_, s) in enumerate(scores) if i != best]
    margin = None if not others else scores[best][1] - max(others)
    sure = scores[best][1] >= settings['threshold'] and (margin is None or margin >= settings['margin'])
    return {'candidate': scores[best][0], 'similarity': scores[best][1], 'margin': margin,
            'verdict': 'match' if sure else 'unknown'}


def vote(turns, own, settings=SETTINGS):
    """Speaker vote for the turns of one speaker (indexes into `own`): weight is seconds times similarity."""
    total = 0.0
    weights = {}
    for i in turns['indexes']:
        weight = turns['seconds'][i] * max(own[i]['similarity'], 0.0)
        total += weight
        if own[i]['verdict'] == 'match':
            weights[own[i]['candidate']] = weights.get(own[i]['candidate'], 0.0) + weight
    if not weights:
        return {'candidate': None, 'similarity': 0.0, 'margin': None, 'verdict': 'unknown'}
    leader = sorted(weights, key=lambda label: (-weights[label], label))[0]
    leading = [i for i in turns['indexes'] if own[i]['verdict'] == 'match' and own[i]['candidate'] == leader]
    seconds = ssum(turns['seconds'][i] for i in leading)
    similarity = ssum(turns['seconds'][i] * own[i]['similarity'] for i in leading) / seconds
    margins = [(turns['seconds'][i], own[i]['margin']) for i in leading if own[i]['margin'] is not None]
    margin = ssum(s * m for s, m in margins) / ssum(s for s, _ in margins) if margins else None
    return {'candidate': leader, 'similarity': similarity, 'margin': margin,
            'verdict': 'match' if weights[leader] >= settings['leader_share'] * total else 'unknown'}


def close_to_leader(people, vector, leader, own, settings):
    """The leader takes a reply that scores at least threshold - tolerance unless another person is confidently ahead."""
    scores = scores_of(people, vector)
    if scores is None or len(people) < 2:
        return False
    leader_score = dict(scores)[leader]
    if leader_score < settings['threshold'] - settings['leader_tolerance']:
        return False
    return own['candidate'] == leader or own['similarity'] - leader_score < settings['margin']


def match(profiles, turns, settings=SETTINGS):
    """turns: [{'id', 'speaker', 'seconds', 'vector' or None}]. Returns speakers (sorted) and replies."""
    people = units_of(profiles)
    nothing = {'candidate': None, 'similarity': 0.0, 'margin': None, 'verdict': 'unknown'}
    own = [decide(people, t['vector'], settings) if t['seconds'] >= settings['minimum_turn_seconds'] else nothing
           for t in turns]
    speakers = {}
    for i, t in enumerate(turns):
        speakers.setdefault(t['speaker'], []).append(i)
    seconds = [t['seconds'] for t in turns]
    result = {s: vote({'indexes': speakers[s], 'seconds': seconds}, own, settings) for s in sorted(speakers)}
    replies = []
    for i, t in enumerate(turns):
        overall = result[t['speaker']]
        person = overall['candidate'] if overall['verdict'] == 'match' else None
        candidate = own[i]['candidate'] if own[i]['verdict'] == 'match' else None
        if t['seconds'] < settings['minimum_turn_seconds']:
            candidate = None
        elif person is not None and close_to_leader(people, t['vector'], person, own[i], settings):
            candidate = person
        replies.append({'id': t['id'], 'speaker': t['speaker'], 'own': own[i], 'candidate': candidate,
                        'overridesSpeaker': candidate != person})
    return {'speakers': [{'speaker': s, **result[s]} for s in sorted(result)], 'replies': replies}



def tight(profiles, turns, settings):
    """True when a decision of the case sits within PARITY_MARGIN of a tie or an edge."""
    people = units_of(profiles)
    for t in turns:
        scores = scores_of(people, t['vector'])
        if scores is None or t['seconds'] < settings['minimum_turn_seconds']:
            continue
        values = sorted((s for _, s in scores), reverse=True)
        if abs(values[0] - settings['threshold']) < PARITY_MARGIN:
            return True
        if len(values) > 1 and values[0] - values[1] < PARITY_MARGIN:
            return True
        if any(abs(v - (settings['threshold'] - settings['leader_tolerance'])) < PARITY_MARGIN
               or abs(values[0] - v - settings['margin']) < PARITY_MARGIN for v in values):
            return True
    outcome = match(profiles, turns, settings)
    own = {r['id']: r['own'] for r in outcome['replies']}
    for speaker in {t['speaker'] for t in turns}:
        total, weights = 0.0, {}
        for t in turns:
            if t['speaker'] != speaker:
                continue
            o = own[t['id']]
            weight = t['seconds'] * max(o['similarity'], 0.0)
            total += weight
            if o['verdict'] == 'match':
                weights[o['candidate']] = weights.get(o['candidate'], 0.0) + weight
        ordered = sorted(weights.values(), reverse=True)
        if ordered and abs(ordered[0] - settings['leader_share'] * total) < PARITY_MARGIN:
            return True
        if len(ordered) > 1 and ordered[0] - ordered[1] < PARITY_MARGIN:
            return True
    return False


def f32(values):
    """Round to float32 and back, so Swift (Float) and Python read the same numbers."""
    return [float(x) for x in np.asarray(values, dtype=np.float32)]


def parity_cases(seed=36, dimension=8):
    rng = np.random.default_rng(seed)
    cases = []

    def add(name, profiles, turns, settings=SETTINGS, edge=False):
        profiles = {k: [f32(v) for v in vs] for k, vs in profiles.items()}
        turns = [{**t, 'vector': None if t['vector'] is None else f32(t['vector'])} for t in turns]
        if not edge and tight(profiles, turns, settings):
            return False
        outcome = match(profiles, turns, settings)
        cases.append({'name': name, 'settings': settings, 'profiles': profiles, 'turns': turns,
                      'expected': outcome})
        return True

    number = 0
    while len(cases) < 90:
        number += 1
        people = int(rng.integers(1, 5))
        centres = {f'p{k}': rng.normal(size=dimension) for k in range(people)}
        profiles = {label: [c + 0.3 * rng.normal(size=dimension) for _ in range(int(rng.integers(1, 4)))]
                    for label, c in centres.items()}
        labels = sorted(centres)
        turns = []
        for i in range(int(rng.integers(1, 11))):
            noise = float(rng.choice([0.2, 0.8, 2.0]))
            vector = rng.normal(size=dimension) if rng.random() < 0.2 else \
                centres[labels[int(rng.integers(0, people))]] + noise * rng.normal(size=dimension)
            turns.append({'id': i * 3, 'speaker': f's{int(rng.integers(0, 3))}',
                          'seconds': float(np.round(rng.choice([0.5, 1.2, 2.5, 4.0, 7.0]) + rng.random(), 3)),
                          'vector': None if rng.random() < 0.05 else vector})
        settings = {'threshold': float(rng.choice([0.45, 0.55, 0.65, 0.75])),
                    'margin': float(rng.choice([0.0, 0.05, 0.1])), 'minimum_turn_seconds': 1.0,
                    'leader_share': float(rng.choice([0.5, 0.6, 0.8])), 'leader_tolerance': 0.1}
        add(f'random-{number}', profiles, turns, settings)
    v = rng.normal(size=dimension)
    w = rng.normal(size=dimension)
    one = {'only': [v]}
    near = v + 0.05 * rng.normal(size=dimension)
    add('single-profile-has-no-margin', one, [{'id': 0, 'speaker': 'a', 'seconds': 3.0, 'vector': near}])
    add('single-profile-far', one, [{'id': 0, 'speaker': 'a', 'seconds': 3.0, 'vector': -v}])
    add('short-reply-takes-the-speaker', {'x': [v], 'y': [w]},
        [{'id': 0, 'speaker': 'a', 'seconds': 4.0, 'vector': near},
         {'id': 1, 'speaker': 'a', 'seconds': 0.5, 'vector': w}])
    add('confident-reply-overrides-the-speaker', {'x': [v], 'y': [w]},
        [{'id': 0, 'speaker': 'a', 'seconds': 9.0, 'vector': near},
         {'id': 1, 'speaker': 'a', 'seconds': 2.0, 'vector': w + 0.02 * rng.normal(size=dimension)}])
    add('doubtful-replies-keep-the-speaker-unknown', {'x': [v], 'y': [w]},
        [{'id': 0, 'speaker': 'a', 'seconds': 2.0, 'vector': near},
         {'id': 1, 'speaker': 'a', 'seconds': 6.0, 'vector': v + w},
         {'id': 2, 'speaker': 'a', 'seconds': 6.0, 'vector': rng.normal(size=dimension)}])
    add('zero-vector', {'x': [v], 'y': [w]}, [{'id': 0, 'speaker': 'a', 'seconds': 3.0, 'vector': [0.0] * dimension}])
    add('wrong-size', {'x': [v], 'y': [w]}, [{'id': 0, 'speaker': 'a', 'seconds': 3.0, 'vector': [1.0, 2.0]}])
    add('no-turns', {'x': [v]}, [])
    one, two = {'a': [[1.0, 0.0, 0.0, 0.0]]}, {'a': [[1.0, 0.0, 0.0, 0.0]], 'b': [[0.0, 1.0, 0.0, 0.0]]}
    for k, vector in enumerate(([0.6, 0.8], [0.9, 1.2], [0.6000001, 0.8], [0.5999999, 0.8])):
        add(f'edge-threshold-{k}', one, [{'id': 0, 'speaker': 'a', 'seconds': 3.0, 'vector': vector + [0.0, 0.0]}],
            edge=True)
    angle = math.acos(SETTINGS['margin'] / math.sqrt(2)) - math.pi / 4
    for k, delta in enumerate((0.0, 1e-6, -1e-6)):
        vector = [math.cos(angle + delta), math.sin(angle + delta), 0.0, 0.0]
        add(f'edge-margin-{k}', two, [{'id': 0, 'speaker': 'a', 'seconds': 3.0, 'vector': vector}], edge=True)
    behind = {'a': [[1.0, 0.0, 0.0, 0.0]], 'b': [[-1.0, 0.0, 0.0, 0.0]]}
    for k, x in enumerate((0.5, 0.5000001, 0.4999999)):
        reply = [x, math.sqrt(1 - x * x), 0.0, 0.0]
        add(f'edge-tolerance-{k}', behind,
            [{'id': 0, 'speaker': 's', 'seconds': 8.0, 'vector': [1.0, 0.05, 0.0, 0.0]},
             {'id': 1, 'speaker': 's', 'seconds': 3.0, 'vector': reply}], edge=True)
    return cases


def parity_document():
    return {'cases': parity_cases()}


def command_parity(args):
    document = parity_document()
    target = Path(args.fixture) if args.fixture else FIXTURE
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(document, indent=0) + '\n', encoding='utf-8')
    print(f"{len(document['cases'])} cases in {target}")
    return 0



GRID = [round(0.45 + 0.05 * i, 2) for i in range(7)]
MARGINS = (0.0, 0.05, 0.10)
FALSE_NAME_MAX = 0.05


def read_json(path):
    return json.loads(Path(path).read_text(encoding='utf-8'))


def shares(counts):
    total = sum(counts.values())
    return {k: (v / total if total else 0.0) for k, v in counts.items()} | {'n': total}


def cross_validate(folds, settings, key='profiles'):
    """Leave-one-piece-out: every piece against the profiles that were built without it."""
    known = {label for f in folds for label in f[key]}
    counts = {'correct': 0, 'false': 0, 'unknown': 0}
    for f in folds:
        truth = f['who'] if f['who'] in known else None
        if not f[key] or f.get('vector') is None:
            counts['unknown'] += 1
            continue
        d = decide(units_of({k: [v] for k, v in f[key].items()}), f.get('vector'), settings)
        if d['verdict'] == 'unknown':
            counts['unknown'] += 1
        elif d['candidate'] == truth:
            counts['correct'] += 1
        else:
            counts['false'] += 1
    return shares(counts)


def choose(table):
    """table: {(margin, threshold): shares}. Most correct names with false names within the limit; ties go to
    the larger threshold, then the larger margin. Fixed before the held-out pieces were looked at."""
    allowed = [k for k, v in table.items() if v['false'] <= FALSE_NAME_MAX + 1e-9]
    if allowed:
        return max(allowed, key=lambda k: (table[k]['correct'], k[1], k[0]))
    return min(table, key=lambda k: (table[k]['false'], -table[k]['correct'], -k[1], -k[0]))


def truth_of(reply, pieces, offset):
    """The person whose piece overlaps the reply most, if that is at least half of the reply."""
    best, who = 0.0, None
    for p in pieces:
        overlap = min(reply['end'], p['end'] - offset) - max(reply['start'], p['start'] - offset)
        if overlap > best:
            best, who = overlap, p['who']
    return who if best >= 0.5 * (reply['end'] - reply['start']) else None


def turns_of(replies):
    """Turns for `match`. A reply without a vector (the VAD found no speech, or it is short) has no `vector` key."""
    return [{'id': r['index'], 'speaker': r['speaker'], 'seconds': r['end'] - r['start'], 'vector': r.get('vector')}
            for r in replies]


def inside(replies, pieces, offset):
    """Replies whose middle lies in the time span of the held-out pieces. The vote must not read the
    calibration replies that share a slot with them."""
    first = min(p['start'] for p in pieces) - offset
    last = max(p['end'] for p in pieces) - offset
    return [r for r in replies if first <= (r['start'] + r['end']) / 2 <= last]


def held_out(profiles, replies, pieces, offset, settings):
    replies = inside(replies, pieces, offset)
    turns = turns_of(replies)
    outcome = match(profiles, turns, settings)
    final = {'correct': 0, 'false': 0, 'unknown': 0}
    own = {'correct': 0, 'false': 0, 'unknown': 0}
    by_id = {r['index']: r for r in replies}
    for item in outcome['replies']:
        truth = truth_of(by_id[item['id']], pieces, offset)
        if truth is None:
            continue
        for bucket, name, sure in ((final, item['candidate'], item['candidate'] is not None),
                                   (own, item['own']['candidate'], item['own']['verdict'] == 'match')):
            if not sure:
                bucket['unknown'] += 1
            elif name == truth:
                bucket['correct'] += 1
            else:
                bucket['false'] += 1
    return shares(final), shares(own), outcome


def command_measure(args):
    out = Path(args.dir)
    folds = read_json(out / 'folds.json')
    replies = read_json(out / 'replies.json')
    pieces = read_json(args.reference_test)['labels']
    key = 'ungated' if args.ungated else 'profiles'
    folder = out / ('profiles-ungated' if args.ungated else 'profiles')
    profiles = {p.stem: read_json(p)['vectors'] for p in sorted(folder.glob('*.json'))}
    cv = {(m, t): cross_validate(folds, {**SETTINGS, 'margin': m, 'threshold': t}, key) for m in MARGINS for t in GRID}
    margin = SETTINGS['margin']
    _, threshold = choose({k: v for k, v in cv.items() if k[0] == margin})
    result = {'variant': key, 'folds': len(folds), 'profiles': len(profiles), 'chosen': {'threshold': threshold, 'margin': margin},
              'cross_validation': [{'threshold': t, 'margin': m, **v} for (m, t), v in cv.items()], 'held_out': []}
    for t in GRID:
        final, own, _ = held_out(profiles, replies, pieces, args.offset, {**SETTINGS, 'margin': margin, 'threshold': t})
        result['held_out'].append({'threshold': t, 'final': final, 'own': own})
    (out / ('measure-ungated.json' if args.ungated else 'measure.json')).write_text(json.dumps(result, indent=1) + '\n', encoding='utf-8')
    pct = lambda x: f'{100 * x:.1f}%'
    print(f"profiles {len(profiles)}, leave-one-out pieces {len(folds)}; chosen threshold {threshold}, margin {margin}")
    print('\nCross-validation on pieces 1-37 (margin %.2f): threshold | correct | false | unknown' % margin)
    for t in GRID:
        v = cv[(margin, t)]
        print(f"{t:.2f} | {pct(v['correct'])} | {pct(v['false'])} | {pct(v['unknown'])} | n={v['n']}")
    print('\nHeld-out replies of pieces 38-62 (margin %.2f), after the vote: threshold | correct | false | unknown'
          ' || own decision only: correct | false | unknown' % margin)
    for row in result['held_out']:
        f, o = row['final'], row['own']
        print(f"{row['threshold']:.2f} | {pct(f['correct'])} | {pct(f['false'])} | {pct(f['unknown'])} | n={f['n']}"
              f" || {pct(o['correct'])} | {pct(o['false'])} | {pct(o['unknown'])}")
    if args.cli_report:
        return compare_with_cli(read_json(args.cli_report), replies, profiles)
    return 0


TOLERANCE = 1e-3


def close(a, b):
    if a is None or b is None:
        return a is None and b is None
    return abs(a - b) <= TOLERANCE


def compare_with_cli(report, replies, profiles):
    """The Python twin on the same vectors must give the rows that the CLI wrote (same settings). It prints counts
    and the names of the fields that differ, never a person label."""
    block = report['speaker_matches']
    settings = {**SETTINGS, 'threshold': block['threshold'], 'margin': block['minimum_margin']}
    outcome = match(profiles, turns_of(replies), settings)
    differences = []
    if len(outcome['speakers']) != len(block['speakers']):
        differences.append(('speakers', 'count'))
    for number, (mine, theirs) in enumerate(zip(outcome['speakers'], block['speakers'])):
        for field, same in (('speaker', mine['speaker'] == theirs['speaker']),
                            ('candidate', mine['candidate'] == theirs.get('candidate')),
                            ('similarity', close(mine['similarity'], theirs['similarity'])),
                            ('margin', close(mine['margin'], theirs.get('margin'))),
                            ('decision', mine['verdict'] == theirs['decision'])):
            if not same:
                differences.append((f'speaker row {number}', field))
    mine_rows = {r['id']: r for r in outcome['replies'] if r['overridesSpeaker']}
    theirs_rows = {r['segment']: r for r in block['replies']}
    if sorted(mine_rows) != sorted(theirs_rows):
        differences.append(('reply rows', 'segments'))
    for segment in sorted(set(mine_rows) & set(theirs_rows)):
        mine, theirs = mine_rows[segment], theirs_rows[segment]
        for field, same in (('speaker', mine['speaker'] == theirs['speaker']),
                            ('assigned', mine['candidate'] == theirs.get('assigned')),
                            ('candidate', mine['own']['candidate'] == theirs.get('candidate')),
                            ('similarity', close(mine['own']['similarity'], theirs['similarity'])),
                            ('margin', close(mine['own']['margin'], theirs.get('margin'))),
                            ('decision', mine['own']['verdict'] == theirs['decision'])):
            if not same:
                differences.append((f'reply segment {segment}', field))
    print(f"\nCLI parity: speakers {len(outcome['speakers'])} vs {len(block['speakers'])}, "
          f"overrides {len(mine_rows)} vs {len(theirs_rows)}: {'same' if not differences else 'DIFFERENT'}")
    for where, field in differences:
        print(f'  differs: {where}, {field}')
    return 0 if not differences else 1


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    parity = sub.add_parser('parity')
    parity.add_argument('--fixture', help='write the fixture of the Swift test to this path (default: the repo file)')
    measure = sub.add_parser('measure')
    measure.add_argument('--dir', required=True, help='folder with folds.json, replies.json and profiles/')
    measure.add_argument('--reference-test', required=True, help='markup of the held-out pieces')
    measure.add_argument('--offset', type=float, default=1110.0, help='file second where the clip starts')
    measure.add_argument('--ungated', action='store_true', help='diagnostic: profiles embedded without the gate')
    measure.add_argument('--cli-report', help='report of --match-profiles on the same clip, to compare with')
    args = parser.parse_args(argv)
    return {'parity': command_parity, 'measure': command_measure}[args.command](args)


if __name__ == '__main__':
    sys.exit(main())
