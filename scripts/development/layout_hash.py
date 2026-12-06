#!/usr/bin/env python3
"""Prints the speaker layout hash of one recording, as SpeakerLayout.hash does in the app.

Used by UI scenarios to write a link with a real layout hash into a throw-away history database.
Usage: layout_hash.py <recordings.sqlite3> <recording id>
"""
import math
import sqlite3
import sys


def millis(seconds):
    return int(math.floor(seconds * 1000 + 0.5))


def layout_hash(segments):
    """segments: (start seconds, end seconds, speaker id or None)."""
    ranges = {}
    for start, end, slot in segments:
        if slot is not None:
            ranges.setdefault(slot, []).append((millis(start), millis(end)))
    canonical = ";".join(
        f"{len(slot)}:{slot}=" + ",".join(f"{a}-{b}" for a, b in sorted(ranges[slot]))
        for slot in sorted(ranges, key=lambda value: value.encode("utf-8"))
    )
    value = 0xCBF29CE484222325
    for byte in canonical.encode("utf-8"):
        value = ((value ^ byte) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"{value:016x}"


def main(argv):
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    database = sqlite3.connect(f"file:{argv[1]}?mode=ro", uri=True)
    rows = database.execute(
        "SELECT start,end,speaker_id FROM recording_segments WHERE recording_id=?", (argv[2],)
    ).fetchall()
    if not rows:
        print("no segments", file=sys.stderr)
        return 1
    print(layout_hash(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
