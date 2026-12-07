"""Interval union for synthetic corpus preparation and probability parity."""


def merge(intervals, gap=0.0):
    merged = []
    for start, end in sorted((s, e) for s, e in intervals if e > s):
        if merged and start - merged[-1][1] <= gap:
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    return merged
