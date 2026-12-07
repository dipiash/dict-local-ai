"""Error analysis of speaker diarization on labelled audio, pure Python.

Everything works on 10 ms frames. A frame is active for a speaker when its centre lies inside one of
the speaker's intervals. DER parts follow the pyannote definition (collar 0, overlap counted):
missed = max(0, n_ref - n_hyp), false alarm = max(0, n_hyp - n_ref),
confusion = min(n_ref, n_hyp) - n_correct, with the hypothesis speakers mapped to reference speakers
by the assignment that maximizes the shared time."""
import math

FRAME = 0.01
BOUNDARY_SECONDS = 0.25
SHORT_TURN_SECONDS = 1.0
MERGE_MIN_SECONDS = 1.0
MERGE_MIN_SHARE = 0.2
TURN_MAJORITY = 0.6
WORD_OUTSIDE_TOLERANCE = 0.3
ERROR_CLASSES = ('pause_in_turn', 'boundary_missed', 'boundary_false_alarm', 'boundary_confusion',
                 'short_turn', 'missed_new_speaker', 'overlap_missed', 'overlap_confusion', 'merged_speakers', 'split_speaker',
                 'other_confusion', 'false_alarm_other', 'missed_other')
ARTIFACT_CLASSES = ('pause_in_turn',)
BOUNDARY_CLASSES = ('boundary_missed', 'boundary_false_alarm', 'boundary_confusion')


def frame_count(duration):
    return int(math.ceil(duration / FRAME))


def to_frames(turns, count):
    """Per frame, the set of speakers whose interval contains the frame centre."""
    frames = [set() for _ in range(count)]
    for speaker, start, end in turns:
        first = max(0, int(math.ceil(start / FRAME - 0.5)))
        last = min(count, int(math.ceil(end / FRAME - 0.5)))
        for index in range(first, last):
            frames[index].add(speaker)
    return frames


def span_mask(spans, count):
    """True for frames whose centre is inside any span."""
    mask = [False] * count
    for start, end in spans:
        first = max(0, int(math.ceil(start / FRAME - 0.5)))
        last = min(count, int(math.ceil(end / FRAME - 0.5)))
        for index in range(first, last):
            mask[index] = True
    return mask


def shared_frames(reference, hypothesis, single_only=True):
    """(reference speaker, hypothesis speaker) -> frames where both are active. With single_only,
    only frames with exactly one speaker on each side count, so overlapped speech does not decide
    who is who (used for merge and split); without it every active pair counts, as pyannote's
    mapping does (used for the DER assignment)."""
    shared = {}
    for refs, hyps in zip(reference, hypothesis):
        if single_only and not (len(refs) == 1 and len(hyps) == 1):
            continue
        for ref in refs:
            for hyp in hyps:
                shared[(ref, hyp)] = shared.get((ref, hyp), 0) + 1
    return shared


def best_mapping(shared, references, hypotheses):
    """Hypothesis speaker -> reference speaker that maximizes shared frames, one to one.
    Hypothesis speakers left without a partner are absent from the result."""
    references, hypotheses = sorted(references), sorted(hypotheses)
    memo = {}

    def solve(index, used):
        if index == len(hypotheses):
            return 0, ()
        if (index, used) not in memo:
            top = solve(index + 1, used)
            for position, reference in enumerate(references):
                gain = shared.get((reference, hypotheses[index]), 0)
                if used >> position & 1 or gain == 0:
                    continue
                value, path = solve(index + 1, used | 1 << position)
                if gain + value > top[0]:
                    top = (gain + value, ((hypotheses[index], reference),) + path)
            memo[(index, used)] = top
        return memo[(index, used)]
    return {hypothesis: reference for hypothesis, reference in solve(0, 0)[1]}


def frame_errors(reference, hypothesis, mapping):
    """Per frame (missed, false_alarm, confusion) in frames."""
    rows = []
    for refs, hyps in zip(reference, hypothesis):
        n_ref, n_hyp = len(refs), len(hyps)
        correct = len({mapping[h] for h in hyps if h in mapping} & refs)
        rows.append((max(0, n_ref - n_hyp), max(0, n_hyp - n_ref), min(n_ref, n_hyp) - correct))
    return rows


def edge_distances(reference_turns, count):
    """Seconds from each frame centre to the nearest reference turn edge."""
    edges = sorted({edge for _, start, end in reference_turns for edge in (start, end)})
    distance, pointer = [], 0
    for index in range(count):
        centre = (index + 0.5) * FRAME
        while pointer + 1 < len(edges) and edges[pointer + 1] <= centre:
            pointer += 1
        near = [abs(centre - edges[i]) for i in (pointer, pointer + 1) if 0 <= i < len(edges)]
        distance.append(min(near) if near else math.inf)
    return distance


def speaker_totals(reference):
    totals = {}
    for refs in reference:
        for speaker in refs:
            totals[speaker] = totals.get(speaker, 0) + 1
    return totals


def merge_split_events(shared, reference_totals):
    """Merged slots (one hypothesis speaker covers several reference speakers) and split speakers
    (one reference speaker spread over several slots). A share counts only with at least
    MERGE_MIN_SECONDS and MERGE_MIN_SHARE of that reference speaker's time."""
    def significant(reference, frames):
        return frames * FRAME >= max(MERGE_MIN_SECONDS, MERGE_MIN_SHARE * reference_totals[reference] * FRAME)
    by_slot, by_reference = {}, {}
    for (reference, slot), frames in shared.items():
        if significant(reference, frames):
            by_slot.setdefault(slot, []).append((reference, frames * FRAME))
            by_reference.setdefault(reference, []).append((slot, frames * FRAME))
    merged = {slot: sorted(items) for slot, items in by_slot.items() if len(items) > 1}
    split = {reference: sorted(items) for reference, items in by_reference.items() if len(items) > 1}
    return merged, split


def classify_frames(reference, hypothesis, mapping, errors, distance, pause, short_turn, first_turn, merged,
                    split, events=None):
    """Seconds of error per class. One class per error frame; the order of the checks is the priority:
    pause inside a turn (reference artifact), inside a turn shorter than SHORT_TURN_SECONDS (a one-word
    reply is all edge), near a turn edge, the first turn of a speaker that was missed, overlap, merge, split,
    the rest. When `events` is a dict, it gets the frames of every class."""
    seconds = {name: 0.0 for name in ERROR_CLASSES}
    for index, (missed, false_alarm, confusion) in enumerate(errors):
        if not (missed or false_alarm or confusion):
            continue
        refs, hyps = reference[index], hypothesis[index]
        near = distance[index] <= BOUNDARY_SECONDS
        for kind, amount in (('missed', missed), ('false_alarm', false_alarm), ('confusion', confusion)):
            if not amount:
                continue
            if kind == 'missed' and pause[index]:
                name = 'pause_in_turn'
            elif short_turn[index] and kind != 'false_alarm':
                name = 'short_turn'
            elif near:
                name = f'boundary_{kind}'
            elif kind == 'false_alarm':
                name = 'false_alarm_other'
            elif kind == 'missed' and first_turn[index] and len(refs) == 1:
                name = 'missed_new_speaker'
            elif len(refs) >= 2:
                name = 'overlap_missed' if kind == 'missed' else 'overlap_confusion'
            elif kind == 'missed':
                name = 'missed_other'
            else:
                slot_refs = {r for h in hyps for r, _ in merged.get(h, [])}
                if slot_refs & refs:
                    name = 'merged_speakers'
                elif any(r in refs for r in split):
                    name = 'split_speaker'
                else:
                    name = 'other_confusion'
            seconds[name] += amount * FRAME
            if events is not None:
                events.setdefault(name, []).append(index)
    return seconds


def runs(frames, gap_frames=5):
    """(start_s, end_s) of runs of frame indexes; frames closer than gap_frames belong to one run."""
    result, start, last = [], None, None
    for index in sorted(frames):
        if start is None:
            start = last = index
        elif index - last <= gap_frames:
            last = index
        else:
            result.append((start * FRAME, (last + 1) * FRAME))
            start = last = index
    if start is not None:
        result.append((start * FRAME, (last + 1) * FRAME))
    return result


def short_turn_mask(reference_turns, count):
    """Frames inside a reference turn shorter than SHORT_TURN_SECONDS."""
    return span_mask([(s, e) for _, s, e in reference_turns if e - s < SHORT_TURN_SECONDS], count)


def first_turn_mask(reference_turns, count):
    """Frames inside the first turn of every reference speaker."""
    first = {}
    for speaker, start, end in sorted(reference_turns, key=lambda t: t[1]):
        first.setdefault(speaker, (start, end))
    return span_mask(list(first.values()), count)


def turn_outcomes(reference_turns, reference, hypothesis, mapping):
    """One row per reference turn: duration, outcome right|missed|confused. A turn is right when the
    mapped hypothesis speaker covers at least TURN_MAJORITY of its single-speaker frames, missed when
    no hypothesis speaker is active in that share of them, confused otherwise."""
    rows = []
    for speaker, start, end in reference_turns:
        first, last = max(0, int(math.ceil(start / FRAME - 0.5))), min(len(reference), int(math.ceil(end / FRAME - 0.5)))
        frames = [i for i in range(first, last) if len(reference[i]) == 1]
        if not frames:
            rows.append({'speaker': speaker, 'start': start, 'end': end, 'outcome': 'overlapped'})
            continue
        right = sum(1 for i in frames if any(mapping.get(h) == speaker for h in hypothesis[i]))
        silent = sum(1 for i in frames if not hypothesis[i])
        if right / len(frames) >= TURN_MAJORITY:
            outcome = 'right'
        elif silent / len(frames) >= TURN_MAJORITY:
            outcome = 'missed'
        else:
            outcome = 'confused'
        rows.append({'speaker': speaker, 'start': start, 'end': end, 'outcome': outcome})
    return rows


def overlap_summary(reference, hypothesis, mapping):
    """Seconds of reference overlap, of those with two or more hypothesis speakers active, and with
    every reference speaker matched."""
    total = detected = matched = 0
    for refs, hyps in zip(reference, hypothesis):
        if len(refs) < 2:
            continue
        total += 1
        detected += len(hyps) >= 2
        matched += refs <= {mapping[h] for h in hyps if h in mapping}
    return {'reference_seconds': total * FRAME, 'detected_seconds': detected * FRAME,
            'both_matched_seconds': matched * FRAME}


def word_attribution(words, reference, mapping, count):
    """Classify every recognized word by who really speaks at its start and who the app named.
    outside: no reference speaker within WORD_OUTSIDE_TOLERANCE (recognizer time off or a word the
    reference does not have). overlap: two reference speakers. unknown: the app gave no speaker."""
    tolerance = int(round(WORD_OUTSIDE_TOLERANCE / FRAME))
    counts = {'correct': 0, 'wrong': 0, 'unknown': 0, 'overlap': 0, 'outside': 0}
    wrong = []
    for word in words:
        centre = min(count - 1, max(0, int(word['start'] / FRAME)))
        speakers = reference[centre]
        if not speakers:
            near = set()
            for index in range(max(0, centre - tolerance), min(count, centre + tolerance + 1)):
                near |= reference[index]
            if not near:
                counts['outside'] += 1
                continue
            speakers = near
        if len(speakers) > 1:
            counts['overlap'] += 1
            continue
        truth = next(iter(speakers))
        assigned = word.get('speaker')
        if assigned is None:
            counts['unknown'] += 1
        elif mapping.get(assigned) == truth:
            counts['correct'] += 1
        else:
            counts['wrong'] += 1
            wrong.append({'start': word['start'], 'truth': truth, 'assigned': assigned})
    return counts, wrong


def unknown_causes(words, hypothesis_turns):
    """Why a word has no speaker, judged from the diarizer turns: no turn near the word, or turns
    exist and the aligner still found no speaker (low support or an ambiguous overlap)."""
    causes = {'no_turn_near_word': 0, 'turn_present_but_unassigned': 0}
    for word in words:
        if word.get('speaker') is not None:
            continue
        start, end = word['start'] - 0.12, max(word['end'], word['start'] + 0.12) + 0.12
        near = any(t_end > start and t_start < end for _, t_start, t_end in hypothesis_turns)
        causes['turn_present_but_unassigned' if near else 'no_turn_near_word'] += 1
    return causes


def segment_mixing(segments, words, reference, count):
    """Transcript segments that contain words of two reference speakers (each at least two words):
    a speaker change the app did not split."""
    mixed = 0
    for segment in segments:
        speakers = {}
        for word in words:
            if segment['start'] - 1e-6 <= word['start'] < segment['end'] + 1e-6:
                index = min(count - 1, max(0, int(word['start'] / FRAME)))
                if len(reference[index]) == 1:
                    speaker = next(iter(reference[index]))
                    speakers[speaker] = speakers.get(speaker, 0) + 1
        if sum(1 for n in speakers.values() if n >= 2) >= 2:
            mixed += 1
    return mixed
