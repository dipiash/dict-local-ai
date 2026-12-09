#!/usr/bin/env python3
"""Build an anonymised support bundle from local logs, versions and model receipts.

It only reads your data and never uses the network. A log line stays only if its event is
in SCHEMA below, and each field must have a key and a value of the type the schema gives.

Step 1: `support-bundle.py` writes a private snapshot, prints it and its SHA-256.
Step 2: `support-bundle.py --pack SNAPSHOT --sha256 HASH [--out-dir DIR]` zips exactly
those bytes after checking the hash.
"""
import argparse
import fcntl
import getpass
import hashlib
import json
import os
import platform
import plistlib
import re
import secrets
import socket
import stat
import struct
import sys
import tempfile
import zipfile
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "Sources"
SWIFT_SANITIZER = SOURCES / "DictCore/Diagnostics/DiagnosticSanitizer.swift"
HOME = Path.home()
DEFAULT_APP = HOME / "Applications/Dict Local AI.app"
DEFAULT_LOGS = HOME / "Library/Logs/Dict Local AI"
DEFAULT_DATA = HOME / "Library/Application Support/Dict Local AI"
ZIP_TIME = (1980, 1, 1, 0, 0, 0)

MS, SECONDS, COUNT, CHARS, SAMPLES = 36_000_000, 1_000_000.0, 10_000_000, 1_000_000, 10**9
MODEL = ("ultra", "nemotron", "voice")
HOTKEY_STATUS = ("ready", "accessibility_missing", "tap_stopped", "tap_disabled", "secure_input")
HOOK_EVENTS = ("dictation.before_insert", "dictation.inserted", "meeting.saved", "file.transcribed")
HOOK_REASONS = ("none", "command_unavailable", "sandbox_unavailable", "launch_failed", "timeout",
                "exit_code", "empty_output", "output_too_large", "invalid_output", "memory_limit",
                "limits_failed", "chain_timeout", "cancelled")
MCP_VERSIONS = ("2025-11-25", "2025-06-18", "2024-11-05")
MCP_RESULTS = ("ok", "disabled", "busy", "bad_arguments", "failed", "invalid", "cancelled")
HISTORY_OPS = ("create", "append", "replace", "finish", "load", "list", "delete", "deleteAll",
               "prune", "clearSavedAudio", "removeAllAudio")

SCHEMA = {
    "app/launch": {}, "app/terminate": {}, "app/shutdown_begin": {},
    "app/shutdown_end": {"ms": MS}, "app/shutdown_timeout": {"ms": MS}, "app/quit_confirmation_failed": {},
    "audio/engine_init_begin": {}, "audio/engine_init_end": {},
    "audio/engine_start_begin": {}, "audio/engine_start_end": {},
    "audio/engine_start_timeout": {"after": SECONDS},
    "dictation/start": {}, "dictation/start_failed": {}, "dictation/recognition_failed": {},
    "dictation/empty_capture": {},
    "dictation/finish": {"samples": SAMPLES}, "dictation/completed": {"chars": CHARS},
    "dictation/asr_no_updates": {"elapsed": SECONDS}, "dictation/audio_backpressure": {},
    "dictation/audio_file_opened": {"temporary": "bool"},
    "dictation/audio_file_discarded": {"temporary": "bool"},
    "dictation/audio_file_unavailable": {"temporary": "bool"},
    "dictation/temp_audio_removed": {"files": COUNT},
    "dictation/record_delete_failed": {}, "dictation/retry_refused": {},
    "meeting/retry_begun": {},
    "export/completed": {"bytes": SAMPLES, "segments": COUNT}, "export/failed": {},
    "file/start": {}, "file/audio_tracks": {"count": COUNT, "enabled": COUNT}, "file/audio_short_end": {"missing": COUNT}, "file/decode_begin": {"duration": SECONDS},
    "file/finished": {"duration": SECONDS, "segments": COUNT},
    "hooks/run": {"event": HOOK_EVENTS, "index": COUNT, "exit": 255, "ms": MS, "bytes": SAMPLES,
                  "reason": HOOK_REASONS},
    "hooks/dropped": {"event": HOOK_EVENTS},
    "hooks/chain_timeout": {"event": HOOK_EVENTS},
    "hooks/cleanup_incomplete": {"event": HOOK_EVENTS, "index": COUNT},
    "hooks/config_invalid": {"reason": ("unreadable", "invalid", "relative_command", "timeout")},
    "mcp/start": {}, "mcp/stop": {}, "mcp/overlap": {}, "mcp/initialize": {"version": MCP_VERSIONS},
    "mcp/call": {"tool": ("transcribe_file", "status", "unknown"), "ms": MS, "result": MCP_RESULTS},
    "history/reload": {"count": COUNT}, "history/clear_failed": {}, "history/delete_failed": {},
    "history/load_failed": {}, "history/reload_failed": {}, "history/save_failed": {},
    "history/update_failed": {}, "history/rename_failed": {},
    "history-audio/write_failed": {}, "history-audio/open_failed": {},
    "history-audio/play_failed": {}, "history-audio/microphone_skipped": {},
    "history-audio/copy_failed": {},
    "history-audio/usage_failed": {}, "history-audio/remove_all_failed": {},
    "history-audio/quit_wait": {"ms": MS}, "history-audio/close_failed": {},
    "history-audio/link_failed": {}, "history-audio/finish_failed": {}, "history-audio/finish_timeout": {},
    "history-audio/stopped_low_space": {"free_mb": COUNT},
    "history-audio/stopped_backlog": {"limit_frames": SAMPLES}, "history-audio/unlink_failed": {},
    "history-audio/removed_all": {"files": COUNT, "mb": SECONDS, "skipped_active": COUNT},
    "history-db/open_ok": {"schema": 99, "wal": "bool"},
    "history-db/audio_recovery_failed": {},
    "history-db/initialization_failed": {}, "history-db/audio_removed": {"files": COUNT},
    "history-meeting/autosave_failed": {}, "history-meeting/recovery_failed": {},
    "history-meeting/create_retry": {"attempt": COUNT},
    "history-audio/pending_name_failed": {"attempt": COUNT},
    "history-audio/clock_rewound": {"samples": COUNT},
    "history-meeting/recovered": {"count": COUNT},
    "hotkeys/slow_callback": {"ms": MS}, "hotkeys/tap_started": {}, "hotkeys/tap_stopped": {},
    "hotkeys/tap_reenabled": {}, "hotkeys/secure_input_changed": {},
    "insertion/clipboard_restored": {}, "insertion/clipboard_restore_skipped": {},
    "insertion/clipboard_changed_before_copy": {}, "insertion/clipboard_changed_before_paste": {},
    "insertion/paste_skipped_copied": {}, "keychain/main_thread_call": {},
    "insertion/delivery_unavailable": {}, "insertion/manual_copy_failed": {},
    "insertion/paste_posted_unconfirmed": {}, "insertion/target_unavailable": {},
    "insertion/fallback_clipboard": {"chars": CHARS, "success": "bool"},
    "insertion/unicode_posted_unconfirmed": {"chars": CHARS},
    "insertion/target_recheck_failed": {"sameProcess": "bool", "sameWindow": "bool",
                                        "secure": "bool"},
    "meeting/start": {}, "meeting/stop": {"elapsed": SECONDS}, "meeting/output_device_changed": {},
    "meeting/finished": {"segments": COUNT, "silent_at_stop_seconds": SECONDS},
    "meeting/system_audio_silent": {"audio_seen": "bool", "seconds": SECONDS},
    "meeting/system_audio_resumed": {"silent_seconds": SECONDS},
    "models/installed": {"model": MODEL}, "models/installation_failed": {"model": MODEL},
    "models/installation_cancelled": {"model": MODEL},
    "models/receipt_verification_failed": {"model": MODEL},
    "models/restore_failed": {"model": MODEL}, "models/restored": {"model": MODEL},
    "models/verify_timing": {"model": MODEL, "ms": MS, "success": "bool"},
    "models/load_timing": {"model": MODEL, "ms": MS},
    "models/warmup_timing": {"model": MODEL, "ms": MS},
    "nemotron3/model_ready": {"cached": "bool"}, "nemotron3/full_run_failed": {},
    "nemotron3/full_summary": {"duration": SECONDS, "turns": COUNT},
    "nemotron3-meeting/finalize_failed": {},
    "performance/file_asr_complete": {"audio_seconds": SECONDS, "seconds": SECONDS,
                                      "tokens": COUNT},
    "performance/file_diarization_complete": {"seconds": SECONDS, "turns": COUNT},
    "performance/file_pipeline_complete": {"audio_seconds": SECONDS, "wall_seconds": SECONDS,
                                           "transcript_segments": COUNT},
    "performance/file_pipeline_start": {"duration_seconds": SECONDS},
    "permissions/initial": {}, "permissions/changed": {},
    "pipeline/failed": {}, "pipeline/decode_failed": {}, "pipeline/append_failed": {},
    "pipeline/clock_rewound": {"samples": COUNT},
    "system-audio/tap_started": {"sampleRate": 400_000}, "system-audio/output_changed": {},
    "system-audio/rebuild_failed": {}, "watchdog/main_thread_stall": {"seconds": 86_400},
}
PERMISSION_FIELDS = {"mic": 3, "ax": "bool", "input": "bool", "hotkeys": "bool",
                     "hotkey_status": HOTKEY_STATUS, "secure_input": ("active", "inactive"),
                     "system_audio": ("not_queryable",)}
SCHEMA["permissions/initial"] = SCHEMA["permissions/changed"] = PERMISSION_FIELDS
for _op in HISTORY_OPS:
    SCHEMA[f"history-db/{_op}_ok"] = {"ms": MS, "days": 3650, "count": COUNT}
    SCHEMA[f"history-db/{_op}_failed"] = {}

NOT_TAKEN_EVENTS = """
people-rematch/record_skipped microphone-speakers/owner_match microphone-speakers/owner_match_failed microphone-speakers/speech_store_failed
meeting/own_voice_not_started meeting/own_voice_started meeting/own_voice_stopped
app/quit_confirmation_accepted app/quit_confirmation_cancelled app/quit_confirmation_presented
app/quit_confirmation_required app/quit_without_confirmation asr/file_engine asr/file_window
asr/preview_window asr/window asr/window_skipped asr/windows_skipped diarization/alignment_summary
diarization/human_confirmed_local_merge diarization/manual_speaker_override
dictation/action_message dictation/cancel dictation/cancel_preparation_by_toggle dictation/decoded dictation/preview
dictation/hotkey_toggle dictation/interrupted dictation/microphone_start_requested
dictation/microphone_started dictation/models_ready dictation/notice
dictation/recognition_finishing dictation/start_rejected export/cancelled file/asr_only
file/audit_export_failed file/audit_export_success file/cancel_all file/cancel_waiting file/dictation_requested file/dictation_wait_expired
file/export_failed file/export_success file/queued
file/update files-ui/page_appeared files-ui/page_disappeared history-audio/closed
history-audio/copy_stopped history-audio/discarded history-audio/play_ended
history-audio/play_seek history-audio/play_started history-audio/seek_out_of_range
history-meeting/begin_queued history-meeting/finish_queued history-meeting/queue_flushed
history-ui/arrow_key history-ui/click history-ui/draft_discarded history-ui/draft_saved
history-ui/draft_selected history-ui/filter_changed history-ui/navigation_blocked_unsaved history-ui/record_renamed
history-ui/speaker_link_failed history-ui/speaker_link_read_failed
history-ui/unsaved_change_prompted history-ui/window_close_blocked_unsaved history/draft_refreshed
history/draft_save_blocked insertion/local_editor_inserted insertion/target_captured
meeting/autosave_resumed navigation/workspace_closed navigation/workspace_open
nemotron3-meeting/chunk nemotron3-meeting/final_alignment nemotron3-meeting/final_flush
nemotron3-meeting/speaker_assigned nemotron3-meeting/timeline_error
nemotron3-meeting/track_complete nemotron3/comparison_complete nemotron3/comparison_failed
nemotron3/possible_false_split nemotron3/progress nemotron3/run_complete
nemotron3/speaker_disagreement nemotron3/unassigned_asr_speech performance/file_replay_complete
pipeline/cancel pipeline/decoded pipeline/finish_requested pipeline/preview_failed system-audio/non_silent_audio_confirmed
usage/action usage/lifecycle usage/navigation usage/navigation_requested usage/section_selected
usage/setting_changed usage/settings_requested usage/sidebar_visibility
window/workspace_host_ready window/workspace_host_zero_bounds window/workspace_resize_by_user
window/workspace_resize_outside_drag window/workspace_size_policy
""".split()
NOT_TAKEN_KEYS = """
clusters written matched activeSlotFrames added asr at audio before bundle busy category changed changes choice chunks claimed complete
completion_target coverage data_dir diarizer distinctSpeakers end engine error error_type expected
focus format frames from fromFrame full got handled handsFree has_selection has_transcript height
id index inputSamples insertion kind labeled local min_height min_width mode name outcome peak
phase pid playing preset processed processedSamples profile raw raw_tokens reason reasons
rebuild_in record responder rms running screen section segment selected_tokens sha source speakerSlots
speakers stable start startSample state tab target thread threshold to track type unknown
unknown_words unknown_words_by_start until value voice_review waiting width window window_seconds windows
words
""".split()

NUMBER = re.compile(r"^\d{1,12}(?:\.\d{1,6})?(?:s|ms)?$")
MAX_ELAPSED = 999_999.0
LINE = re.compile(
    r"^\[\+(\d{1,6}\.\d{1,6})s\] \[([a-z0-9-]{1,32})\] ([A-Za-z_][A-Za-z0-9_]{0,63})(?: (.*))?$")
HEX40 = re.compile(r"^[0-9a-f]{40}$")
SNAPSHOT_NAME = re.compile(r"^(?:summary\.json|versions\.json|models\.json|logs/session-\d{2}\.log)$")


class Refusal(Exception):
    pass


def load_base_rules(path=SWIFT_SANITIZER):
    rules = []
    for line in path.read_text(encoding="utf-8").splitlines():
        match = re.search(r'\(#"(.+)"#, "(.+)"\),', line.strip())
        if match:
            rules.append((re.compile(match.group(1)), match.group(2)))
    if len(rules) < 4:
        raise SystemExit(f"Cannot read redaction rules from {path}")
    return rules


def coarse(number):
    """Keep two significant digits from 1000 up, so a big number cannot be an identifier."""
    if number < 1000:
        return str(number)
    digits = len(str(number))
    return str(round(number, 2 - digits))


def fixed(number):
    """Round a decimal to 0.01, or to two significant digits from 100 up, and print it plainly."""
    if number >= 100:
        number = round(number, 2 - len(str(int(number))))
    return f"{round(number, 2):.2f}".rstrip("0").rstrip(".")


def clean_value(spec, value):
    """The safe form of value, or None when it does not fit the schema type."""
    if spec == "bool":
        return value if value in ("true", "false") else None
    if isinstance(spec, tuple):
        return value if value in spec else None
    if not NUMBER.match(value):
        return None
    unit = re.search(r"(ms|s)$", value)
    body = value[:unit.start()] if unit else value
    if isinstance(spec, int):
        if not body.isdigit() or int(body) > spec:
            return None
        return coarse(int(body)) + (unit.group(1) if unit else "")
    number = float(body)
    if number > spec:
        return None
    return fixed(number) + (unit.group(1) if unit else "")


class Filter:
    def __init__(self, names=()):
        self.base = load_base_rules()
        self.names = [n.lower() for n in names if n and len(n) >= 2]

    def line(self, raw, counts):
        match = LINE.match(raw.rstrip("\r\n"))
        event = match and f"{match.group(2)}/{match.group(3)}"
        if event not in SCHEMA:
            counts["line_not_in_schema"] += 1
            return None, None
        elapsed = float(match.group(1))
        if elapsed > MAX_ELAPSED:
            counts["line_bad_time"] += 1
            return None, None
        allowed, rest = SCHEMA[event], match.group(4) or ""
        for rx, replacement in self.base:
            rest = rx.sub(replacement, rest)
        fields, seen = [], set()
        for token in filter(None, rest.split(" ")):
            key, sep, value = token.partition("=")
            safe = clean_value(allowed[key], value) if sep and key in allowed else None
            if safe is None or key in seen:
                counts["field_dropped"] += 1
                continue
            seen.add(key)
            fields.append(f"{key}={safe}")
        out = f"[+{elapsed:.1f}s] [{match.group(2)}] {match.group(3)}"
        out += (" " + " ".join(fields)) if fields else ""
        if any(n in out.lower() for n in self.names):
            counts["line_dropped_name"] += 1
            return None, None
        return out + "\n", event


MAX_LOG_INPUT_BYTES = 2 * 1024 * 1024
MAX_LOG_LINE_BYTES = 16 * 1024
MAX_BUNDLE_LOG_BYTES = 16 * 1024 * 1024


def collect_logs(logs_dir, flt, max_sessions):
    try:
        directory = os.open(logs_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError as exc:
        raise Refusal("Cannot open log directory safely") from exc
    try:
        files = sorted((name for name in os.listdir(directory)
                        if name.startswith("session-") and name.endswith(".log")),
                       reverse=True)[:max_sessions]
        entries, events = [], Counter()
        budget = min(MAX_LOG_INPUT_BYTES, MAX_BUNDLE_LOG_BYTES // max(1, len(files)))
        for index, source in enumerate(reversed(files), start=1):
            counts, lines = Counter(), []
            try:
                fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                             dir_fd=directory)
            except OSError:
                counts["source_skipped"] += 1
            else:
                with os.fdopen(fd, "rb") as handle:
                    metadata = os.fstat(handle.fileno())
                    if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
                        counts["source_skipped"] += 1
                    else:
                        consumed = 0
                        while consumed < budget:
                            limit = min(MAX_LOG_LINE_BYTES + 1, budget - consumed)
                            raw = handle.readline(limit)
                            if not raw:
                                break
                            consumed += len(raw)
                            if len(raw) > MAX_LOG_LINE_BYTES or not raw.endswith(b"\n"):
                                counts["source_truncated"] += 1
                                break
                            cleaned, event = flt.line(raw.decode("utf-8", errors="replace"), counts)
                            if cleaned:
                                lines.append(cleaned)
                                events[event] += 1
                        if metadata.st_size > consumed and consumed >= budget:
                            counts["source_truncated"] += 1
            entries.append({"name": f"logs/session-{index:02d}.log", "content": "".join(lines),
                            "dropped": dict(counts)})
        return entries, events
    finally:
        os.close(directory)


def version_text(value):
    ok = isinstance(value, str) and re.fullmatch(r"\d{1,4}(?:\.\d{1,4}){0,3}", value)
    return value if ok else None


def open_directory_chain(path):
    """Open directory components without links, except macOS's standard aliases."""
    absolute = os.path.abspath(path)
    if sys.platform == "darwin":
        for alias, destination in (("/tmp", "/private/tmp"), ("/var", "/private/var")):
            if absolute == alias or absolute.startswith(alias + "/"):
                try:
                    if os.path.normpath(os.path.join("/", os.readlink(alias))) == destination:
                        absolute = destination + absolute[len(alias):]
                except OSError:
                    pass
                break
    components = Path(absolute).parts
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    parent = os.open(components[0], flags)
    try:
        for component in components[1:]:
            child = os.open(component, flags, dir_fd=parent)
            os.close(parent)
            parent = child
        return parent
    except BaseException:
        os.close(parent)
        raise


def app_versions(app):
    machine = platform.machine()
    info = {"macos": version_text(platform.mac_ver()[0]),
            "arch": machine if machine in ("arm64", "x86_64") else None}
    descriptors = []
    try:
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
        parent = open_directory_chain(app)
        descriptors.append(parent)
        parent = os.open("Contents", flags, dir_fd=parent)
        descriptors.append(parent)
        fd = os.open("Info.plist", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        with os.fdopen(fd, "rb") as handle:
            metadata = os.fstat(handle.fileno())
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
                raise ValueError("unsafe app metadata")
            if metadata.st_size > 1_000_000:
                raise ValueError("app metadata too large")
            raw = handle.read(1_000_001)
            if len(raw) > 1_000_000:
                raise ValueError("app metadata too large")
        data = plistlib.loads(raw)
        data = data if isinstance(data, dict) else {}
    except (OSError, plistlib.InvalidFileException, ValueError):
        data = {}
    finally:
        for fd in reversed(descriptors):
            os.close(fd)
    info["app_version"] = version_text(data.get("CFBundleShortVersionString"))
    info["app_build"] = version_text(data.get("CFBundleVersion"))
    return info


MODEL_REPOSITORIES = {"ultra": "FluidInference/parakeet-ultra-coreml",
                      "nemotron": "FluidInference/nemotron-3-diarization-coreml"}

MODEL_TREE_MAX_ENTRIES = 200_000
MODEL_TREE_MAX_DEPTH = 64
MODEL_TREE_MAX_BYTES = 10**12


def tree_size(base):
    total, count = 0, 0
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW

    def visit(directory, depth):
        nonlocal total, count
        if depth > MODEL_TREE_MAX_DEPTH:
            raise ValueError("model tree is too deep")
        with os.scandir(directory) as entries:
            for entry in entries:
                count += 1
                if count > MODEL_TREE_MAX_ENTRIES:
                    raise ValueError("model tree has too many entries")
                metadata = entry.stat(follow_symlinks=False)
                if stat.S_ISDIR(metadata.st_mode):
                    child = os.open(entry.name, flags, dir_fd=directory)
                    try:
                        opened = os.fstat(child)
                        if (opened.st_dev, opened.st_ino) != (metadata.st_dev, metadata.st_ino):
                            raise ValueError("model directory changed during scan")
                        visit(child, depth + 1)
                    finally:
                        os.close(child)
                elif stat.S_ISREG(metadata.st_mode) and metadata.st_nlink == 1:
                    total += metadata.st_size
                    if total > MODEL_TREE_MAX_BYTES:
                        raise ValueError("model tree is too large")

    directory = open_directory_chain(base)
    try:
        visit(directory, 0)
    finally:
        os.close(directory)
    return total


def read_receipt(data_dir, name):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    descriptors = []
    try:
        parent = open_directory_chain(data_dir)
        descriptors.append(parent)
        for component in ("Models", "receipts"):
            parent = os.open(component, flags, dir_fd=parent)
            descriptors.append(parent)
        fd = os.open(f"{name}.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                     dir_fd=parent)
        with os.fdopen(fd, "rb") as handle:
            info = os.fstat(handle.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise ValueError("unsafe receipt")
            if info.st_size > 1_000_000:
                raise ValueError("receipt too large")
            raw = handle.read(1_000_001)
            if len(raw) > 1_000_000:
                raise ValueError("receipt too large")
        data = json.loads(raw.decode("utf-8"))
    finally:
        for fd in reversed(descriptors):
            os.close(fd)
    revision, fmt, digests = data["revision"], data["format"], data["sha256"]
    if (data["repository"] != MODEL_REPOSITORIES[name] or not isinstance(revision, str)
            or not HEX40.match(revision) or type(fmt) is not int or not 0 <= fmt < 100
            or not isinstance(digests, dict) or not isinstance(data["localPath"], str)):
        raise ValueError("receipt fields")
    return data, revision, fmt, len(digests)


def model_info(data_dir, counts):
    models, verified = [], data_dir / "Models/Verified"
    for name in sorted(MODEL_REPOSITORIES):
        try:
            data, revision, fmt, files = read_receipt(data_dir, name)
        except FileNotFoundError:
            continue
        except (OSError, ValueError, KeyError, TypeError, RuntimeError):
            counts["receipt_skipped"] += 1
            continue
        try:
            if verified.resolve(strict=True) != data_dir.resolve() / "Models/Verified":
                raise ValueError("models folder")
            folder, root = verified / name, verified.resolve(strict=True)
            if folder.is_symlink() or folder.resolve(strict=True).parent != root:
                raise ValueError("model folder")
            target = Path(data["localPath"]).resolve(strict=True)
            if folder.resolve() not in target.parents:
                raise ValueError("local path")
            size = tree_size(target)
        except (OSError, ValueError, KeyError, TypeError, RuntimeError):
            counts["receipt_skipped"] += 1
            continue
        models.append({"model": name, "repository": MODEL_REPOSITORIES[name],
                       "revision": revision, "format": fmt, "files_verified": files,
                       "size_bytes": size})
    return models


def build(args):
    counts = Counter()
    names = [Path(args.home).name, getpass.getuser(), socket.gethostname().split(".")[0],
             *args.redact]
    logs, events = collect_logs(Path(args.logs_dir), Filter(names), args.max_sessions)
    models = model_info(Path(args.data_dir), counts)
    totals = Counter(counts)
    for entry in logs:
        totals.update(entry["dropped"])
    summary = {"sessions": len(logs), "events": dict(sorted(events.items())),
               "dropped": dict(sorted(totals.items()))}
    files = [("versions.json", json.dumps(app_versions(Path(args.app)), indent=2) + "\n"),
             ("models.json", json.dumps(models, indent=2) + "\n"),
             ("summary.json", json.dumps(summary, indent=2) + "\n"),
             *[(e["name"], e["content"]) for e in logs]]
    return [(n, c.encode("utf-8")) for n, c in files], {e["name"]: e["dropped"] for e in logs}


def digest(items):
    """SHA-256 over length-prefixed names and data, so two file sets never share a hash."""
    h = hashlib.sha256()
    for name, data in sorted(items):
        raw = name.encode("utf-8")
        h.update(struct.pack(">Q", len(raw)) + raw + struct.pack(">Q", len(data)) + data)
    return h.hexdigest()


MAX_SNAPSHOT_BYTES = 64 * 1024 * 1024
MAX_SNAPSHOT_FILES = 103


def read_snapshot(directory):
    """Read bounded, regular snapshot members through opened directory descriptors."""
    items = []
    remaining = MAX_SNAPSHOT_BYTES
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW

    def read_member(parent, name, rel):
        nonlocal remaining
        if not SNAPSHOT_NAME.fullmatch(rel) or len(items) >= MAX_SNAPSHOT_FILES:
            raise Refusal("Unexpected snapshot member")
        try:
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        except OSError as exc:
            raise Refusal("Cannot open snapshot member without following links") from exc
        with os.fdopen(fd, "rb") as handle:
            info = os.fstat(handle.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise Refusal("Snapshot member must be a regular, unlinked file")
            if info.st_size > remaining:
                raise Refusal("Snapshot exceeds the input limit")
            data = handle.read(remaining + 1)
            if len(data) > remaining:
                raise Refusal("Snapshot exceeds the input limit")
            remaining -= len(data)
            items.append((rel, data))

    try:
        top = os.open(directory, flags)
    except OSError as exc:
        raise Refusal("Cannot open snapshot directory safely") from exc
    try:
        for name in sorted(os.listdir(top)):
            if name == "logs":
                try:
                    logs = os.open(name, flags, dir_fd=top)
                except OSError as exc:
                    raise Refusal("Cannot open snapshot logs directory safely") from exc
                try:
                    for entry in sorted(os.listdir(logs)):
                        read_member(logs, entry, f"logs/{entry}")
                finally:
                    os.close(logs)
            else:
                read_member(top, name, name)
    finally:
        os.close(top)
    return items

def protected_dirs(args):
    candidates = [args.logs_dir, args.data_dir, DEFAULT_LOGS, DEFAULT_DATA,
                  os.environ.get("DICT_LOG_DIR"), os.environ.get("DICT_DATA_DIR")]
    return [Path(c).resolve() for c in candidates if c]


def check_outside(path, args):
    resolved = Path(path).resolve()
    for banned in protected_dirs(args):
        if resolved == banned or banned in resolved.parents:
            raise Refusal(f"Refusing to write inside an app data folder: {resolved}")
    return resolved


def temp_base(args):
    """The temp folder, checked before tempfile can create a probe file in it."""
    for candidate in (tempfile.tempdir, *(os.environ.get(v) for v in ("TMPDIR", "TEMP", "TMP"))):
        if candidate:
            check_outside(candidate, args)
    return check_outside(tempfile.gettempdir(), args)


def make_snapshot(items, args):
    directory = Path(tempfile.mkdtemp(prefix="dict-support-snapshot-", dir=temp_base(args)))
    for name, data in items:
        target = directory / name
        target.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
    return directory


def preview(directory, items, per_file):
    print(f"Snapshot (private, mode 0700): {directory}")
    for name, data in items:
        text = data.decode("utf-8")
        dropped = ", ".join(f"{k}={v}" for k, v in sorted(per_file.get(name, {}).items())) or "none"
        print(f"\n== {name}: {len(text.splitlines())} lines; dropped: {dropped}")
        if name.endswith(".json"):
            print(text.rstrip())
        else:
            lines = text.splitlines()
            print("\n".join(lines[:10]) + ("\n..." if len(lines) > 10 else ""))
    print("\nNever included: transcripts, audio, embeddings, history database, clipboard, secrets.")
    print(f"SHA-256: {digest(items)}")
    print("Read every file in the snapshot, then run:\n"
          f"  task support:bundle -- --pack '{directory}' --sha256 {digest(items)}")


LOG_ERRORS = ("line_not_in_schema", "line_bad_time", "field_dropped", "line_dropped_name",
              "receipt_skipped", "source_skipped", "source_truncated")


def text_of(data, name):
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise Refusal(f"{name} is not UTF-8 text")
    if re.search(r"[\x00-\x08\x0b-\x1f\x7f]", text):
        raise Refusal(f"{name} has control characters")
    return text


def is_count(value, top=10**12):
    return type(value) is int and 0 <= value <= top


def check_json(name, value):
    if name == "versions.json":
        ok = (isinstance(value, dict)
              and set(value) == {"macos", "arch", "app_version", "app_build"}
              and all(value[k] is None or version_text(value[k]) for k in
                      ("macos", "app_version", "app_build"))
              and value["arch"] in (None, "arm64", "x86_64"))
    elif name == "models.json":
        ok = isinstance(value, list) and all(
            isinstance(m, dict)
            and set(m) == {"model", "repository", "revision", "format", "files_verified",
                           "size_bytes"}
            and m["model"] in MODEL_REPOSITORIES
            and m["repository"] == MODEL_REPOSITORIES[m["model"]]
            and isinstance(m["revision"], str) and HEX40.match(m["revision"])
            and is_count(m["format"], 99) and is_count(m["files_verified"], 10**6)
            and is_count(m["size_bytes"]) for m in value)
    else:
        ok = (isinstance(value, dict) and set(value) == {"sessions", "events", "dropped"}
              and is_count(value["sessions"], 99)
              and isinstance(value["events"], dict)
              and all(k in SCHEMA and is_count(v) for k, v in value["events"].items())
              and isinstance(value["dropped"], dict)
              and all(k in LOG_ERRORS and is_count(v) for k, v in value["dropped"].items()))
    if not ok:
        raise Refusal(f"{name} does not match the bundle format")


def validate_snapshot(items):
    """Refuse a snapshot that the preview step could not have produced."""
    files = dict(items)
    logs = sorted(n for n in files if n.startswith("logs/"))
    if not {"summary.json", "versions.json", "models.json"} <= set(files):
        raise Refusal("The snapshot is missing summary.json, versions.json or models.json")
    if logs != [f"logs/session-{i:02d}.log" for i in range(1, len(logs) + 1)]:
        raise Refusal("The snapshot log files are not numbered from 01")
    flt = Filter()
    for name, data in items:
        text = text_of(data, name)
        if name.endswith(".json"):
            try:
                check_json(name, json.loads(text))
            except ValueError:
                raise Refusal(f"{name} is not valid JSON")
        else:
            for line in text.splitlines(keepends=True):
                if flt.line(line, Counter())[0] != line:
                    raise Refusal(f"{name} has a line the filter would change")
    if json.loads(files["summary.json"])["sessions"] != len(logs):
        raise Refusal("summary.json does not match the number of logs")


def open_output_dir(path, args):
    """Open the folder once; check that very descriptor and use only it from then on."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError:
        raise Refusal(f"Cannot open the output folder: {path}")
    try:
        try:
            if sys.platform == "darwin":
                current = os.fsdecode(fcntl.fcntl(fd, fcntl.F_GETPATH, b"\0" * 1024).split(b"\0")[0])
            elif sys.platform == "linux":
                current = os.readlink(f"/proc/self/fd/{fd}")
                if not current.startswith("/") or current.endswith(" (deleted)"):
                    raise OSError("the output directory no longer has a filesystem path")
            else:
                raise OSError("descriptor path lookup is unavailable on this platform")
        except OSError as error:
            raise Refusal("Cannot verify the opened output folder.") from error
        check_outside(current, args)
    except BaseException:
        os.close(fd)
        raise
    return fd


def pack(args):
    items = read_snapshot(Path(args.pack))
    if digest(items) != args.sha256:
        raise Refusal("The snapshot hash does not match; nothing written.")
    validate_snapshot(items)
    if args.out_dir:
        out = check_outside(args.out_dir, args)
        out.mkdir(parents=True, exist_ok=True)
    else:
        out = Path(tempfile.mkdtemp(prefix="dict-support-", dir=temp_base(args)))
    dfd = open_output_dir(out, args)
    try:
        temp = f".dict-support-{secrets.token_hex(8)}.tmp"
        final = f"dict-local-ai-support-{secrets.token_hex(4)}.zip"
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
        try:
            with os.fdopen(fd, "wb") as handle, zipfile.ZipFile(handle, "w") as archive:
                for name, data in sorted(items):
                    info = zipfile.ZipInfo(name, ZIP_TIME)
                    info.compress_type = zipfile.ZIP_DEFLATED
                    info.external_attr = 0o600 << 16
                    archive.writestr(info, data)
            os.link(temp, final, src_dir_fd=dfd, dst_dir_fd=dfd)
        finally:
            os.unlink(temp, dir_fd=dfd)
    finally:
        os.close(dfd)
    print(f"Archive written: {out / final}")
    return 0


def session_count(text):
    if not text.isdigit() or not 1 <= int(text) <= 99:
        raise argparse.ArgumentTypeError("must be a whole number from 1 to 99")
    return int(text)


def parser():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    p.add_argument("--logs-dir", default=os.environ.get("DICT_LOG_DIR") or str(DEFAULT_LOGS))
    p.add_argument("--data-dir", default=str(DEFAULT_DATA),
                   help="Application Support folder that holds Models")
    p.add_argument("--app", default=str(DEFAULT_APP))
    p.add_argument("--home", default=str(HOME))
    p.add_argument("--max-sessions", type=session_count, default=5,
                   help="How many newest logs to include, 1-99")
    p.add_argument("--redact", action="append", default=[], metavar="WORD",
                   help="Extra name or word: lines containing it are dropped; repeatable")
    p.add_argument("--pack", metavar="SNAPSHOT", help="Zip a previewed snapshot")
    p.add_argument("--sha256", help="Hash printed by the preview, required with --pack")
    p.add_argument("--out-dir", help="Folder for the archive (default: a new temporary folder)")
    return p


def main(argv=None):
    args = parser().parse_args(argv)
    try:
        if args.pack:
            if not args.sha256:
                raise Refusal("--pack needs --sha256 from the preview.")
            return pack(args)
        if not Path(args.logs_dir).is_dir():
            raise Refusal(f"Log directory not found: {args.logs_dir}")
        items, per_file = build(args)
        preview(make_snapshot(items, args), items, per_file)
        return 0
    except Refusal as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
