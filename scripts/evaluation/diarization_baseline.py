#!/usr/bin/env python3
"""baseline of the current diarization (Nemotron 3 + OfflineTranscriptAligner).

Reads saved recognizer outputs of synthetic runs (`synthetic_bench.py run`: the synthetic recognition corpus and the
diarization-baseline corpus), checks that each output belongs to the current corpus files, and splits
the errors into classes: merged or split speakers, short replies, overlaps, boundaries, speakers
the app left unnamed, and artifacts of the reference labels. The audio is synthetic (macOS `say`):
the result is a baseline for comparison, not evidence of quality on real meetings."""
import argparse
import hashlib
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import corpus  # noqa: E402
import score  # noqa: E402
import diarization_metrics as dm  # noqa: E402
import synthetic_bench as sb  # noqa: E402

EVAL = Path(__file__).resolve().parent
RECOGNITION_SPEC = EVAL / 'corpus' / 'synthetic-spec.json'
DIAR_SPEC = EVAL / 'corpus' / 'diarization-baseline-spec.json'
DEFAULT_BASE = Path.home() / 'Library' / 'Caches' / 'dict-local-ai' / 'bench'
ANALYZER_VERSION = 1
BANNER = ('SYNTHETIC baseline: macOS "say" voices, exact labels from generation. It is not evidence of '
          'quality on real meetings.')
DURATION_BINS = (('<1 s', 0, 1), ('1-2 s', 1, 2), ('2-5 s', 2, 5), ('>=5 s', 5, 1e9))
CODE_FACTS = [
    'Diarizer: NVIDIA Nemotron 3 Diarization, Core ML, preset fast32 in meetings (MeetingNemotronTrack.swift:7), '
    'fast128 for files (NemotronFileDiarizer.swift:8). It returns activity probabilities for 8 speaker slots '
    'every 10 ms (threshold 0.5, minimum turn 0.12 s: NemotronSpeakerActivity.swift:12); a slot is an '
    'arrival-ordered number, not a voice. No voice embedding leaves the model.',
    'Slot to speaker id: MeetingRecognitionPipeline.stableTurns gives ids "1", "2", ... in order of first '
    'appearance (MeetingRecognitionPipeline.swift:136).',
    'Words to speakers: OfflineTranscriptAligner takes the ASR word starts, ends each word at start + 0.55 s '
    'or the next start (OfflineTranscriptAligner.swift:145), and for each word picks the turn with the most '
    'support in [start - 0.12, end + 0.12]. It names a speaker only with support >= 0.12 s and a share >= 0.65, '
    'otherwise the word stays unnamed (reasons no_turn, low_support, ambiguous_overlap; :176-190). '
    'A one-word gap between the same speaker is bridged (stabilize, :195).',
    'Segments: a new segment starts when the speaker changes, after a 2 s silence, or after 95 words '
    '(OfflineTranscriptAligner.swift:104-116). A segment without a speaker has speaker_id nil.',
]


def pyannote_der(reference_turns, hypothesis_turns, duration, collar, skip_overlap):
    from pyannote.core import Annotation, Segment, Timeline
    from pyannote.metrics.diarization import DiarizationErrorRate
    reference, hypothesis = Annotation(uri='x'), Annotation(uri='x')
    for index, (speaker, start, end) in enumerate(reference_turns):
        reference[Segment(start, end), index] = speaker
    for index, (speaker, start, end) in enumerate(hypothesis_turns):
        if end > start:
            hypothesis[Segment(start, end), index] = speaker
    metric = DiarizationErrorRate(collar=collar, skip_overlap=skip_overlap)
    detail = metric(reference, hypothesis, uem=Timeline(segments=[Segment(0, duration)]), detailed=True)
    return {'total': float(detail['total']), 'errors': float(detail['confusion'] + detail['missed detection']
                                                              + detail['false alarm'])}


ALIGNED_KEYS = ('correct', 'wrong', 'unknown', 'ambiguous', 'in_overlap', 'in_overlap_unknown', 'word_error',
                'missing', 'extra')
AMBIGUITY_WINDOW = 5


def aligned_word_attribution(words, reference_lines, reference_turns, mapping, reference_frames=None, frame_count=0):
    """Match recognized words to the labelled reference words (Levenshtein on normalized tokens) and judge
    the speaker only where the word itself was recognized AND the match is clear.
    correct/wrong/unknown (the headline): speaker named right, other, or not at all, for a word whose match is
    unambiguous and whose start is outside a reference overlap.
    ambiguous: the same word is also said by another speaker within AMBIGUITY_WINDOW reference words, so the
    alignment could have picked either; not judged. in_overlap: the word starts where two reference speakers
    talk; not judged, in_overlap_unknown of them got no speaker.
    word_error: the word text was recognized wrongly; missing: reference word the recognizer dropped; extra:
    recognized word with no reference word. None when lines and turns do not match 1:1."""
    if len(reference_lines) != len(reference_turns):
        return None
    reference, truth = [], []
    for line, (speaker, _, _) in zip(reference_lines, reference_turns):
        for token in score.normalize(line):
            reference.append(token)
            truth.append(speaker)
    hypothesis, owner = [], []
    for index, word in enumerate(words):
        for token in score.normalize(word['text']):
            hypothesis.append(token)
            owner.append(index)
    counts = dict.fromkeys(ALIGNED_KEYS, 0)
    for kind, i, j in score.align_tokens(reference, hypothesis):
        if kind == 'del':
            counts['missing'] += 1
        elif kind == 'ins':
            counts['extra'] += 1
        elif kind == 'sub':
            counts['word_error'] += 1
        else:
            word = words[owner[j]]
            assigned = word.get('speaker')
            if reference_frames is not None and frame_count:
                frame = min(frame_count - 1, max(0, int(word['start'] / dm.FRAME)))
                if len(reference_frames[frame]) > 1:
                    counts['in_overlap'] += 1
                    counts['in_overlap_unknown'] += assigned is None
                    continue
            near = range(max(0, i - AMBIGUITY_WINDOW), min(len(reference), i + AMBIGUITY_WINDOW + 1))
            if any(k != i and reference[k] == reference[i] and truth[k] != truth[i] for k in near):
                counts['ambiguous'] += 1
            elif assigned is None:
                counts['unknown'] += 1
            elif mapping.get(assigned) == truth[i]:
                counts['correct'] += 1
            else:
                counts['wrong'] += 1
    return counts


def analyze_record(record, base, report):
    """All error measures of one recognized record."""
    row = sb.score_record(record, base, report)
    duration = row['audio_seconds'] or corpus.wav_duration(base / record['audio'])
    reference_turns = corpus.read_rttm(base / record['rttm'])
    speech_spans = [(s, e) for _, s, e in corpus.read_rttm(base / record['speech_rttm'])]
    hypothesis_turns = [(str(t['id']), t['start'], t['end']) for t in report['diarizer_turns']]
    count = dm.frame_count(duration)
    reference = dm.to_frames(reference_turns, count)
    hypothesis = dm.to_frames(hypothesis_turns, count)
    shared = dm.shared_frames(reference, hypothesis)
    shared_all = dm.shared_frames(reference, hypothesis, single_only=False)
    references = {s for s, _, _ in reference_turns}
    slots = {s for s, _, _ in hypothesis_turns}
    mapping = dm.best_mapping(shared_all, references, slots)
    errors = dm.frame_errors(reference, hypothesis, mapping)
    totals = dm.speaker_totals(reference)
    merged, split = dm.merge_split_events(shared, totals)
    speech = dm.span_mask(speech_spans, count)
    pause = [bool(refs) and not speech[i] for i, refs in enumerate(reference)]
    events = {}
    classes = dm.classify_frames(
        reference, hypothesis, mapping, errors, dm.edge_distances(reference_turns, count), pause,
        dm.short_turn_mask(reference_turns, count), dm.first_turn_mask(reference_turns, count), merged, split,
        events)
    words, segments = report.get('words', []), report.get('segments', [])
    attribution, wrong_words = dm.word_attribution(words, reference, mapping, count)
    reference_lines = (base / record['reference_text']).read_text(encoding='utf-8').splitlines()
    aligned = aligned_word_attribution(words, reference_lines, reference_turns, mapping, reference, count)
    named = [s for s in segments if s.get('speaker') is not None]
    unnamed = [s for s in segments if s.get('speaker') is None]
    slot_seconds = {}
    for frames in hypothesis:
        for slot in frames:
            slot_seconds[slot] = slot_seconds.get(slot, 0) + dm.FRAME
    examples = []
    for name, frames in events.items():
        for start, end in dm.runs(frames):
            middle = int((start + end) / 2 / dm.FRAME)
            middle = min(middle, count - 1)
            snippet = [w['text'].strip() for w in words if start - 0.3 <= w['start'] <= end + 0.3][:8]
            examples.append({'class': name, 'record': record['id'], 'language': record['language'], 'start': round(start, 2), 'end': round(end, 2),
                             'seconds': round(end - start, 2), 'reference': sorted(reference[middle]),
                             'hypothesis': sorted(hypothesis[middle]), 'words': ' '.join(snippet)})
    return {
        'id': record['id'], 'split': record['split'], 'language': record['language'],
        'categories': record['categories'], 'layout_overlap': 'overlap' in record['categories'],
        'seconds': duration, 'reference_speech_seconds': sum(len(r) for r in reference) * dm.FRAME,
        'missed_seconds': sum(m for m, _, _ in errors) * dm.FRAME,
        'false_alarm_seconds': sum(f for _, f, _ in errors) * dm.FRAME,
        'confusion_seconds': sum(c for _, _, c in errors) * dm.FRAME,
        'der_collar0': pyannote_der(reference_turns, hypothesis_turns, duration, 0.0, False),
        'der_collar025': pyannote_der(reference_turns, hypothesis_turns, duration, dm.BOUNDARY_SECONDS, False),
        'der_without_overlap': pyannote_der(reference_turns, hypothesis_turns, duration, 0.0, True),
        'der_pyannote_parts': row['der_parts'], 'der_transcript_parts': row['der_transcript_parts'],
        'wer': row['wer'], 'ref_words': row['ref_words'], 'wer_edits': row['sub'] + row['ins'] + row['del'],
        'classes': classes, 'examples': examples,
        'reference_speakers': len(references), 'slots_used': sum(1 for v in slot_seconds.values() if v >= 1.0),
        'slot_seconds': {k: round(v, 2) for k, v in sorted(slot_seconds.items())},
        'mapping': mapping, 'merged_slots': {k: v for k, v in merged.items()},
        'split_speakers': {k: v for k, v in split.items()},
        'turns': dm.turn_outcomes(reference_turns, reference, hypothesis, mapping),
        'overlap': dm.overlap_summary(reference, hypothesis, mapping),
        'words_attribution': attribution, 'wrong_words': wrong_words[:20], 'words_aligned': aligned,
        'wer_bag_errors': row['bag_errors'],
        'unknown_words_cause': dm.unknown_causes(words, hypothesis_turns),
        'segments': len(segments), 'segments_unnamed': len(unnamed),
        'segments_unnamed_seconds': sum(s['end'] - s['start'] for s in unnamed),
        'segments_seconds': sum(s['end'] - s['start'] for s in segments),
        'segments_mixed': dm.segment_mixing(named, words, reference, count),
        'reference_turns': len(reference_turns),
        'shared_voice_families': record.get('shared_voice_families', []),
        'words_digest': hashlib.sha256(json.dumps([[w['text'], w['start'], w['end']] for w in words]).encode()).hexdigest(),
    }


def checked_records(base, run_id, spec_path, mode):
    """(record, meta, report) of every saved output that passes the provenance checks, and the refusals."""
    base, spec = Path(base), sb.load_spec(spec_path)
    spec_hash = sb.spec_sha256(spec)
    manifest = corpus.load_manifest(base / 'corpus.json')
    problems = []
    if manifest.get('spec_sha256') != spec_hash:
        return [], ['the corpus was generated from a different spec']
    problems += sb.manifest_spec_problems(manifest, spec)
    errors, _ = corpus.validate_manifest(manifest, base)
    problems += errors
    manifest_hash = sb.manifest_sha256(manifest)
    dependent = sb.spec_dependent_families(spec)
    run_dir = base / 'runs' / run_id
    items = []
    for record in manifest['records']:
        record = {**record, 'shared_voice_families': dependent.get(record['id'], [])}
        meta = sb.load_json(run_dir / f"{record['id']}.meta.json")
        found = sb.provenance_problems(meta, record, base, spec_hash, manifest_hash, mode)
        output = run_dir / f"{record['id']}.json"
        if not found and meta.get('report_sha256') != sb.file_sha(output):
            found.append('saved recognizer output changed after the run')
        if not found and meta.get('exit_code') != 0:
            found.append(f"recognizer exit {meta.get('exit_code')}")
        if found:
            problems += [f"{record['id']}: {text}" for text in found]
            continue
        report = sb.load_json(output)
        if 'diarizer_turns' not in report:
            problems.append(f"{record['id']}: the recognizer report has no diarizer_turns")
            continue
        items.append((record, meta, report))
    return items, problems


def load_source(name, base, run_id, spec_path, mode):
    """Rows and refusals for one corpus and one run, with the same checks as the scoring run."""
    items, problems = checked_records(base, run_id, spec_path, mode)
    rows = []
    for record, meta, report in items:
        row = analyze_record(record, Path(base), report)
        row.update(binary_sha256=meta.get('binary_sha256'), models=report.get('models', {}),
                   code=(report.get('code_sha'), report.get('code_dirty')), source=name,
                   input_hashes=meta.get('hashes'))
        rows.append(row)
    return rows, problems


def add(total, row, keys):
    for key in keys:
        total[key] = total.get(key, 0) + row[key]


def aggregate(rows):
    keys = ['reference_speech_seconds', 'missed_seconds', 'false_alarm_seconds', 'confusion_seconds',
            'seconds', 'ref_words', 'wer_edits', 'wer_bag_errors', 'segments', 'segments_unnamed', 'segments_unnamed_seconds',
            'segments_seconds', 'segments_mixed', 'reference_turns']
    result = {'records': len(rows)}
    for row in rows:
        add(result, row, keys)
    speech = result['reference_speech_seconds'] or None
    errors = result['missed_seconds'] + result['false_alarm_seconds'] + result['confusion_seconds']
    result['der'] = errors / speech if speech else None
    for name in ('der_collar0', 'der_collar025', 'der_without_overlap'):
        total = sum(r[name]['total'] for r in rows)
        result[name] = sum(r[name]['errors'] for r in rows) / total if total else None
    result['wer'] = result['wer_edits'] / result['ref_words'] if result['ref_words'] else None
    result['wer_bag'] = result['wer_bag_errors'] / result['ref_words'] if result['ref_words'] else None
    aligned = [r['words_aligned'] for r in rows]
    result['words_aligned_records'] = sum(1 for a in aligned if a is not None)
    result['words_aligned'] = {k: sum(a[k] for a in aligned if a is not None) for k in ALIGNED_KEYS}
    transcript = [r['der_transcript_parts'] for r in rows]
    if rows and all(transcript):
        total = sum(p['total'] for p in transcript)
        result['der_transcript'] = sum(p['confusion'] + p['missed'] + p['false_alarm'] for p in transcript) / total
    else:
        result['der_transcript'] = None
    result['classes'] = {name: sum(r['classes'][name] for r in rows) for name in dm.ERROR_CLASSES}
    result['merged_records'] = sum(1 for r in rows if r['merged_slots'])
    result['merged_events'] = sum(len(r['merged_slots']) for r in rows)
    result['split_records'] = sum(1 for r in rows if r['split_speakers'])
    result['split_events'] = sum(len(r['split_speakers']) for r in rows)
    result['speaker_count_exact'] = sum(1 for r in rows if r['slots_used'] == r['reference_speakers'])
    result['speaker_count_fewer'] = sum(1 for r in rows if r['slots_used'] < r['reference_speakers'])
    result['speaker_count_more'] = sum(1 for r in rows if r['slots_used'] > r['reference_speakers'])
    overlap = {k: sum(r['overlap'][k] for r in rows) for k in ('reference_seconds', 'detected_seconds', 'both_matched_seconds')}
    result['overlap'] = overlap
    words = {k: sum(r['words_attribution'][k] for r in rows) for k in ('correct', 'wrong', 'unknown', 'overlap', 'outside')}
    result['words_attribution'] = words
    plain = [r for r in rows if not r['merged_slots'] and not r['split_speakers']]
    result['words_attribution_without_merge'] = {k: sum(r['words_attribution'][k] for r in plain)
                                                 for k in ('correct', 'wrong', 'unknown', 'overlap', 'outside')}
    result['records_without_merge'] = len(plain)
    result['unknown_words_cause'] = {k: sum(r['unknown_words_cause'][k] for r in rows)
                                     for k in ('no_turn_near_word', 'turn_present_but_unassigned')}
    bins = {}
    for label, low, high in DURATION_BINS:
        counts = {'right': 0, 'missed': 0, 'confused': 0, 'overlapped': 0}
        for row in rows:
            for turn in row['turns']:
                if low <= turn['end'] - turn['start'] < high:
                    counts[turn['outcome']] += 1
        bins[label] = counts
    result['turn_outcomes'] = bins
    return result


def build_groups(rows):
    groups = {'all': rows}
    for source in sorted({r['source'] for r in rows}):
        groups[f'corpus:{source}'] = [r for r in rows if r['source'] == source]
    for split in sorted({r['split'] for r in rows}):
        groups[f'split:{split}'] = [r for r in rows if r['split'] == split]
    for language in sorted({r['language'] for r in rows}):
        groups[f'language:{language}'] = [r for r in rows if r['language'] == language]
    for category in sorted({c for r in rows for c in r['categories']}):
        groups[f'category:{category}'] = [r for r in rows if category in r['categories']]
    return {name: aggregate(group) for name, group in groups.items() if group}


def pct(value):
    return 'n/a' if value is None else f'{100 * value:.1f}%'


def sec(value):
    return f'{value:.1f}'


def error_budget(group):
    errors = group['missed_seconds'] + group['false_alarm_seconds'] + group['confusion_seconds']
    ranked = sorted(group['classes'].items(), key=lambda item: -item[1])
    return errors, [(name, seconds, seconds / errors if errors else 0) for name, seconds in ranked if seconds > 0]


def top_examples(rows, class_name, limit=3):
    items = [e for r in rows for e in r['examples'] if e['class'] == class_name]
    return sorted(items, key=lambda e: (e['language'] != 'en', -e['seconds']))[:limit]


def render_text(report):
    groups, rows = report['groups'], report['records']
    lines = [BANNER, '', f"analyzer v{report['analyzer']['version']} | sources: "
             + ', '.join(f"{s['name']} run {s['run']} build {str(s['binary_sha256'])[:12]}" for s in report['sources'])
             + f" | records {len(rows)} | mode {report['mode']}",
             'models: ' + ', '.join(f"{k} {v.get('name')} {v.get('revision')} preset {v.get('preset')}"
                                    for k, v in sorted(report['models'].items())),
             f"code: HEAD {report['code']['sha']} {'+uncommitted changes' if report['code']['dirty'] else ''}",
             'valid_for_quality_claims: false (synthetic)', '', 'HOW IT WORKS NOW (checked against the code)']
    lines += [f'- {text}' for text in CODE_FACTS]
    lines += ['', 'DER (frame based, collar 0, overlap counted) = (missed + false alarm + confusion) / reference speech.',
              'DER0 = pyannote collar 0; DER.25 = collar 0.25 s; DERnoov = overlap skipped; DERt = transcript segments.',
              f"{'group':<26}{'n':>3}{'ref s':>8}{'miss':>7}{'FA':>6}{'conf':>7}{'DER':>7}{'DER0':>7}{'DER.25':>8}{'DERnoov':>9}{'DERt':>7}{'WERlin':>8}{'WERbag':>8}"]
    for name, g in groups.items():
        lines.append(f"{name:<26}{g['records']:>3}{sec(g['reference_speech_seconds']):>8}{sec(g['missed_seconds']):>7}"
                     f"{sec(g['false_alarm_seconds']):>6}{sec(g['confusion_seconds']):>7}{pct(g['der']):>7}"
                     f"{pct(g['der_collar0']):>7}{pct(g['der_collar025']):>8}{pct(g['der_without_overlap']):>9}"
                     f"{pct(g['der_transcript']):>7}{pct(g['wer']):>8}{pct(g['wer_bag']):>8}")
    lines.append('Seconds are summed over records. miss/FA/conf are seconds of reference time.')
    total = groups['all']
    errors, ranked = error_budget(total)
    lines += ['', f"ERROR BUDGET, all records: {sec(errors)} s of error in {sec(total['reference_speech_seconds'])} s of reference speech"]
    lines.append(f"{'class':<24}{'seconds':>9}{'share':>8}   kind")
    kinds = {'pause_in_turn': 'artifact of the reference (pause inside a turn label)',
             'boundary_missed': 'boundary precision (within 0.25 s of a turn edge)',
             'boundary_false_alarm': 'boundary precision', 'boundary_confusion': 'boundary precision',
             'short_turn': 'real: error inside a reply shorter than 1 s (all of it is near an edge)', 'overlap_missed': 'real: second voice not found',
             'overlap_confusion': 'real: wrong voice during overlap', 'merged_speakers': 'real: two speakers in one slot',
             'missed_new_speaker': 'real: the first turn of a speaker is not detected (late onset)',
             'split_speaker': 'real: one speaker in two slots', 'other_confusion': 'real: wrong speaker, other cause',
             'false_alarm_other': 'real: speech claimed where the reference is silent',
             'missed_other': 'real: speech not detected'}
    for name, seconds, share in ranked:
        lines.append(f'{name:<24}{seconds:>9.1f}{pct(share):>8}   {kinds[name]}')
    artifact = sum(total['classes'][n] for n in dm.ARTIFACT_CLASSES)
    boundary = sum(total['classes'][n] for n in dm.BOUNDARY_CLASSES)
    real = errors - artifact - boundary
    lines.append(f"artifact {pct(artifact / errors if errors else None)} | boundary {pct(boundary / errors if errors else None)} "
                 f"| real {pct(real / errors if errors else None)} of all error seconds; "
                 f"DER without artifact and boundary classes: {pct(real / total['reference_speech_seconds'])}")
    shown = [n for n in ('all', 'language:en', 'language:ru', 'language:mixed', 'split:test') if n in groups]
    lines += ['', 'ERROR SECONDS BY CLASS AND GROUP (EN: different engine voices; RU and mixed: one engine voice at other pitches)',
              f"{'class':<24}" + ''.join(f'{n:>16}' for n in shown)]
    for name, _, _ in ranked:
        lines.append(f'{name:<24}' + ''.join(f"{groups[n]['classes'][name]:>16.1f}" for n in shown))
    lines.append(f"{'total error s':<24}" + ''.join(
        f"{groups[n]['missed_seconds'] + groups[n]['false_alarm_seconds'] + groups[n]['confusion_seconds']:>16.1f}" for n in shown))
    lines.append(f"{'reference speech s':<24}" + ''.join(f"{groups[n]['reference_speech_seconds']:>16.1f}" for n in shown))
    lines += ['', 'MAIN ERROR CLASSES with examples (synthetic clips; times in seconds of the clip)']
    for name, seconds, share in [r for r in ranked if r[0] not in dm.ARTIFACT_CLASSES][:6]:
        lines.append(f'- {name}: {seconds:.1f} s, {pct(share)}')
        for e in top_examples(rows, name):
            lines.append(f"    [{e['language']}] {e['record']} {e['start']}-{e['end']} s: reference {e['reference']} hypothesis slots "
                         f"{e['hypothesis']} | \"{e['words']}\"")
    lines += ['', 'SPEAKER COUNT and merge/split (a slot covering two speakers; one speaker over two slots; '
                  f'significant = at least {dm.MERGE_MIN_SECONDS} s and {int(100 * dm.MERGE_MIN_SHARE)}% of that speaker)']
    lines.append(f"{'group':<26}{'n':>3}{'count ok':>9}{'fewer':>7}{'more':>6}{'merge rec':>10}{'merges':>7}{'split rec':>10}{'splits':>7}")
    for name, g in groups.items():
        lines.append(f"{name:<26}{g['records']:>3}{g['speaker_count_exact']:>9}{g['speaker_count_fewer']:>7}"
                     f"{g['speaker_count_more']:>6}{g['merged_records']:>10}{g['merged_events']:>7}"
                     f"{g['split_records']:>10}{g['split_events']:>7}")
    lines += ['', 'PER RECORD (reference speakers / slots used >= 1 s / merged / split / DER parts in seconds)']
    for r in rows:
        merged = '; '.join(f"slot {s} = {'+'.join(x for x, _ in v)}" for s, v in r['merged_slots'].items()) or '-'
        split = '; '.join(f"{s} -> slots {'+'.join(x for x, _ in v)}" for s, v in r['split_speakers'].items()) or '-'
        lines.append(f"{r['id']:<22}{r['reference_speakers']}/{r['slots_used']} merged {merged} | split {split} | "
                     f"miss {r['missed_seconds']:.1f} FA {r['false_alarm_seconds']:.1f} conf {r['confusion_seconds']:.1f} "
                     f"of {r['reference_speech_seconds']:.1f}")
    lines += ['', 'TURNS BY LENGTH (reference turns; right = the mapped slot covers >= 60% of the turn)']
    lines.append(f"{'length':<8}{'right':>7}{'missed':>8}{'confused':>10}{'overlapped':>12}{'right %':>9}")
    for label, counts in total['turn_outcomes'].items():
        count = sum(counts.values()) - counts['overlapped']
        lines.append(f"{label:<8}{counts['right']:>7}{counts['missed']:>8}{counts['confused']:>10}"
                     f"{counts['overlapped']:>12}{pct(counts['right'] / count if count else None):>9}")
    overlap = total['overlap']
    lines += ['', 'OVERLAP: reference overlap '
              f"{sec(overlap['reference_seconds'])} s; two or more slots active in {sec(overlap['detected_seconds'])} s "
              f"({pct(overlap['detected_seconds'] / overlap['reference_seconds'] if overlap['reference_seconds'] else None)}); "
              f"both speakers matched in {sec(overlap['both_matched_seconds'])} s "
              f"({pct(overlap['both_matched_seconds'] / overlap['reference_seconds'] if overlap['reference_seconds'] else None)}).",
              'Two different numbers for a second voice that is not found: '
              f"{overlap['reference_seconds'] - overlap['detected_seconds']:.2f} s of the {overlap['reference_seconds']:.2f} s "
              'of reference overlap have fewer than two active slots (direct count of frames); '
              f"{total['classes']['overlap_missed']:.1f} s is the error class overlap_missed, which counts only the frames "
              'left after the priority rules (frames already counted as boundary, merged speakers or short turn are not repeated).']
    aligned = total['words_aligned']
    judged = aligned['correct'] + aligned['wrong'] + aligned['unknown']
    lines += ['', 'WORDS, MATCHED TO THE REFERENCE WORDS (each recognized word is aligned to a labelled word of the reference; '
                  'the speaker is judged only for a word that was recognized, that passes a local filter (no same word by another '
                  f'speaker within {AMBIGUITY_WINDOW} reference words) and whose start is outside a reference overlap; this is an '
                  'estimate under that filter, a strict alignment of ties is not done)',
              f"records {total['words_aligned_records']} of {total['records']} | correct {aligned['correct']} "
              f"({pct(aligned['correct'] / judged if judged else None)}) | wrong {aligned['wrong']} "
              f"({pct(aligned['wrong'] / judged if judged else None)}) | unknown {aligned['unknown']} "
              f"({pct(aligned['unknown'] / judged if judged else None)}) | not judged: word recognized wrongly "
              f"{aligned['word_error']}, reference words missing {aligned['missing']}, extra recognized words {aligned['extra']}",
              f"set apart, not judged: ambiguous matches (same word by another speaker within {AMBIGUITY_WINDOW} words) "
              f"{aligned['ambiguous']}; words starting inside a reference overlap {aligned['in_overlap']}, "
              f"{aligned['in_overlap_unknown']} of them with no speaker"]
    words = total['words_attribution']
    scored = words['correct'] + words['wrong'] + words['unknown']
    lines += ['', 'WORDS BY TIMECODE (a HEURISTIC: the speaker at the recognizer word start in the reference timeline, no match '
                  'to the reference word; a word shifted over a turn edge counts as wrong; overlapped words and words '
                  'outside every reference turn are not scored)',
              f"correct {words['correct']} ({pct(words['correct'] / scored if scored else None)}) | wrong {words['wrong']} "
              f"({pct(words['wrong'] / scored if scored else None)}) | unknown {words['unknown']} "
              f"({pct(words['unknown'] / scored if scored else None)}) | overlapped {words['overlap']} | outside turns {words['outside']}"]
    plain = total['words_attribution_without_merge']
    scored_plain = plain['correct'] + plain['wrong'] + plain['unknown']
    lines.append(f"records with no merged or split speaker ({total['records_without_merge']}): correct {plain['correct']} "
                 f"({pct(plain['correct'] / scored_plain if scored_plain else None)}) | wrong {plain['wrong']} "
                 f"({pct(plain['wrong'] / scored_plain if scored_plain else None)}) | unknown {plain['unknown']} "
                 f"({pct(plain['unknown'] / scored_plain if scored_plain else None)}): what the aligner and the turn "
                 'edges cost when the diarizer separated the voices')
    cause = total['unknown_words_cause']
    lines.append(f"words without a speaker in the audit: {cause['no_turn_near_word'] + cause['turn_present_but_unassigned']} "
                 f"(every word, also inside overlaps; no diarizer turn near the word {cause['no_turn_near_word']}, "
                 f"a turn exists but the aligner named nobody {cause['turn_present_but_unassigned']}). The timecode "
                 "heuristic above scores only a subset: it skips words inside an overlap or near two turns.")
    lines += ['', 'SEGMENTS WITHOUT SPEAKER (speaker_id nil) and segments that hold two speakers',
              f"{'group':<26}{'segments':>9}{'unnamed':>9}{'unnamed s':>11}{'of seconds':>12}{'mixed':>7}"]
    for name, g in groups.items():
        share = g['segments_unnamed_seconds'] / g['segments_seconds'] if g['segments_seconds'] else None
        lines.append(f"{name:<26}{g['segments']:>9}{g['segments_unnamed']:>9}{sec(g['segments_unnamed_seconds']):>11}"
                     f"{pct(share):>12}{g['segments_mixed']:>7}")
    lines += ['', 'LIMITATIONS'] + [f'- {text}' for text in report['limitations']]
    return '\n'.join(lines) + '\n'


LIMITATIONS = [
    'Synthetic `say` audio: the turns are clean, separate takes mixed on a timeline. Real rooms, microphones, '
    'crosstalk and codecs are not present.',
    'Russian has one engine voice (Milena); its speakers differ in pitch only. RU results show the diarizer on '
    'pitch-shifted copies of one voice, not on different Russian people.',
    'The reference marks a whole `say` take as speech, including short pauses inside it; the pause_in_turn class '
    'estimates that artifact from amplitude (quiet runs of 0.1 s or more).',
    'Boundary classes use a fixed 0.25 s zone around reference turn edges; some of that is real late switching, '
    'some is label precision. They are reported separately, not called artifacts.',
    'Merge and split need at least 1 s and 20% of a speaker; smaller leaks are in the other classes.',
    'Words are judged at their start time. The recognizer start of a word can be up to 0.3 s early after a '
    'pause (timing corpus), which moves words across a turn edge.',
    'Unknown-word causes are derived from diarizer turns near the word, not read from the aligner audit.',
    'Meeting mode only (preset fast32, streaming). The file preset fast128 was not measured.',
    'Not measured: similar voices of real people, more than 6 speakers, long meetings, noise, music, reverberation.',
]


def run(args):
    wanted = [('recognition', Path(args.base), args.recognition_run, RECOGNITION_SPEC),
              ('diarization', Path(args.base) / 'diarization', args.diarization_run, DIAR_SPEC)]
    sources, problems, rows = [], [], []
    for name, folder, run_id, spec_path in wanted:
        if not run_id:
            continue
        got, found = load_source(name, folder, run_id, spec_path, args.mode)
        problems += [f'{name}: {text}' for text in found]
        rows += got
        sources.append({'name': name, 'run': run_id, 'binary_sha256': got[0]['binary_sha256'] if got else None})
    if not sources:
        problems.append('give --recognition-run and/or --diarization-run')
    problems += sb.build_problems([{**r, 'binary_sha256': r['binary_sha256'], 'models': r['models']} for r in rows])
    if problems:
        return sb.refuse('Refusing to analyze:', problems)
    first = rows[0]
    report = {
        'synthetic': True, 'valid_for_quality_claims': False, 'banner': BANNER, 'mode': args.mode,
        'analyzer': {'version': ANALYZER_VERSION, 'script_sha256': sb.file_sha(Path(__file__)),
                     'metrics_sha256': sb.file_sha(EVAL / 'diarization_metrics.py')},
        'parameters': {'frame_seconds': dm.FRAME, 'boundary_seconds': dm.BOUNDARY_SECONDS,
                       'short_turn_seconds': dm.SHORT_TURN_SECONDS, 'merge_min_seconds': dm.MERGE_MIN_SECONDS,
                       'merge_min_share': dm.MERGE_MIN_SHARE, 'turn_majority': dm.TURN_MAJORITY},
        'sources': sources, 'code': {'sha': first['code'][0], 'dirty': bool(first['code'][1])},
        'models': {k: v for k, v in first['models'].items()}, 'groups': build_groups(rows),
        'records': rows, 'limitations': LIMITATIONS, 'code_facts': CODE_FACTS}
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    (out / f'{args.label}.json').write_text(json.dumps(report, ensure_ascii=False, indent=1) + '\n', encoding='utf-8')
    text = render_text(report)
    (out / f'{args.label}.txt').write_text(text, encoding='utf-8')
    print(text)
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base', type=Path, default=DEFAULT_BASE)
    parser.add_argument('--recognition-run', help='run id of `synthetic_bench.py run` on the synthetic recognition corpus (under --base)')
    parser.add_argument('--diarization-run', help='run id of `synthetic_bench.py run --spec diarization-baseline-spec.json '
                                                  '--out <base>/diarization`')
    parser.add_argument('--mode', choices=['file', 'meeting'], default='meeting')
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--label', default='diarization-report')
    return run(parser.parse_args(argv))


if __name__ == '__main__':
    sys.exit(main())
