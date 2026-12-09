#!/usr/bin/env python3
import argparse
from collections import Counter
from datetime import datetime
import json
from pathlib import Path
import re
import sys

SIGNATURES = {
    "swiftui_publication": "Publishing changes from within view updates is not allowed",
    "hosting_layout": "NSHostingView is being laid out reentrantly",
    "picker_selection": "is invalid and does not have an associated tag",
    "security_main_thread": "This method should not be called on the main thread",
    "audio_overload": "skipping cycle due to overload",
    "audio_invalid_element": "throwing -10877",
}
HEADER = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+[+-]\d{4})\s+\S+\s+\S+\s+\S+\s+(\d+)\s+\d+\s+DictLocalAI:")
MAX_LINE = 64 * 1024


def check(stream, pid, start, end, include_tcc=False):
    counts = Counter()
    observed = 0
    tcc = 0
    for line in stream:
        if len(line) > MAX_LINE:
            raise ValueError("Oversized log line; export a smaller or complete interval")
        match = HEADER.match(line)
        if not match or int(match.group(2)) != pid:
            continue
        at = datetime.fromisoformat(match.group(1))
        if not start <= at <= end:
            continue
        observed += 1
        if include_tcc and "TCCAccessRequest() IPC" in line:
            tcc += 1
        for key, signature in SIGNATURES.items():
            if signature.casefold() in line.casefold():
                counts[key] += 1
    result = {"observed": observed, "faults": dict(sorted(counts.items()))}
    if include_tcc:
        result["tcc_ipc"] = tcc
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description="Check a scoped macOS unified-log export for runtime regressions")
    parser.add_argument("log", type=Path)
    parser.add_argument("--pid", type=int, required=True)
    parser.add_argument("--start", type=datetime.fromisoformat, required=True)
    parser.add_argument("--end", type=datetime.fromisoformat, required=True)
    parser.add_argument("--include-tcc", action="store_true", help="Count scoped TCC IPC events without treating them as faults")
    args = parser.parse_args(argv)
    if args.pid <= 0 or args.start.tzinfo is None or args.end.tzinfo is None or args.start >= args.end:
        parser.error("Require a positive PID and an increasing timezone-aware interval")
    with args.log.open(encoding="utf-8", errors="replace") as stream:
        try:
            result = check(iter(lambda: stream.readline(MAX_LINE + 1), ""),
                           args.pid, args.start, args.end, include_tcc=args.include_tcc)
        except ValueError as exc:
            parser.error(str(exc))
    print(json.dumps(result, sort_keys=True))
    if not result["observed"]:
        return 2
    return 1 if result["faults"] else 0


if __name__ == "__main__":
    sys.exit(main())
