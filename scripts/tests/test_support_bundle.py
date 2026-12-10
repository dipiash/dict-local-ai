import importlib.util
import io
import json
import os
import plistlib
import re
import shutil
import tempfile
import unittest
import zipfile
from collections import Counter
from contextlib import redirect_stdout, redirect_stderr
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "development" / "support-bundle.py"
spec = importlib.util.spec_from_file_location("support_bundle", SCRIPT)
bundle = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bundle)

USER = "fixture.redaction"
HOME = f"/Users/{USER}"
UUID = "3f2a9c1e-7b4d-4e8a-9c55-0a1b2c3d4e5f"

MARKERS = [
    "MarkerEventQ7", "zzleakarea", "zzkeyM8", "MARKERVALUEX9", "markerEnumW3",
    "987654", "abcdefab", "12345678", "recordfragZ2", "synthetic-note-a", "QmFzZTY0TWFya2Vy",
    "redaction", "FixtureUser", "synthetic transcript words", "sk-test-test-test", "abc.def.ghi",
    "clipboardmarker77", "birthday cake", "receiptmailR5", "receiptpathR6",
    "receipttokenR7", "plistmailP4", "Quarterly-Budget", "3f2a9c1e", "20261101", "101010",
    "4242", "outsidefileO1",
]

LOG = "\n".join([
    "[+0.008s] [history-db] open_ok schema=1 wal=true",
    "[+0.009s] [zzleakarea] MarkerEventQ7 ms=1",
    "[+0.010s] [history] reload count=3 zzkeyM8=1",
    "[+0.011s] [history] reload count=MARKERVALUEX9",
    "[+0.012s] [history] reload reason=markerEnumW3",
    "[+0.013s] [app] launch pid=987654",
    "[+0.014s] [history] reload id=abcdefab record=recordfragZ2",
    "[+0.015s] [history] reload id=12345678",
    "[+0.016s] [history] reload reason=QmFzZTY0TWFya2Vy",
    "[+0.017s] [dictation] result text=synthetic-note-a chars=29",
    "[+0.018s] [dictation] result chars=29 note synthetic transcript words words",
    f"[+0.019s] [app] launch bundle={HOME}/Applications/Dict Local AI.app",
    f"[+0.020s] [history] reload count=2 fileName=Quarterly-Budget.mp3 id={UUID}",
    "[+0.021s] [history] reload count=3 mail=FixtureUser@redaction.example owner=fixture.redaction",
    "[+0.022s] [history] reload count=4 key=sk-test-test-test auth=Bearer abc.def.ghi",
    "[+0.023s] [history] reload clip=clipboardmarker77 birthday cake recipe",
    "[+0.024s] [history] reload count=5 id=9f8e7d6c",
    "[+0.025s] [meeting] chunk track=system index=3 peak=0.5",
    "",
])


def source_events(sources):
    events, keys = set(), set()
    for path in sorted(Path(sources).rglob("*.swift")):
        text = path.read_text(encoding="utf-8", errors="replace")
        for match in re.finditer(r"\.event\(", text):
            depth, i, quoted = 1, match.end(), False
            while i < len(text) and depth:
                char = text[i]
                if char == "\\" and quoted:
                    i += 2
                    continue
                if char == '"':
                    quoted = not quoted
                elif not quoted:
                    depth += char == "("
                    depth -= char == ")"
                i += 1
            call = text[match.end():i]
            keys |= set(re.findall(r"(?<![\w.])([A-Za-z_]\w*)=", call))
            area = re.match(r'\s*"([^"]+)"', call)
            if area:
                head = call[area.end():].split("=")[0]
                events |= {f"{area.group(1)}/{n}" for n in re.findall(r'"([A-Za-z_]\w*)"', head)}
    return events, keys


def run(args, env=None):
    out, err = io.StringIO(), io.StringIO()
    clean = {k: v for k, v in os.environ.items() if not k.startswith("DICT_")}
    with mock.patch.dict(os.environ, {**clean, **(env or {})}, clear=True), \
            redirect_stdout(out), redirect_stderr(err):
        code = bundle.main(args)
    return code, out.getvalue(), err.getvalue()


class Fixture:
    def __init__(self, test):
        self.addCleanup = test.addCleanup
        self.tmp = tempfile.TemporaryDirectory()
        test.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name).resolve()
        self.root = root
        self.logs, self.data, self.out = root / "Logs", root / "Support", root / "out"
        self.app = root / "Dict Local AI.app"
        self.logs.mkdir()
        (self.logs / "session-20261101-101010-4242.log").write_text(LOG, encoding="utf-8")
        (self.logs / "voice.wav").write_bytes(b"RIFF" + b"\x00" * 64)
        models = self.data / "Models"
        verified = models / "Verified/ultra" / UUID
        verified.mkdir(parents=True)
        (verified / "weights.bin").write_bytes(b"x" * 100)
        self.outside = root / "outside"
        self.outside.mkdir()
        (self.outside / "outsidefileO1.bin").write_bytes(b"y" * 5000)
        (models / "receipts").mkdir()
        self.receipt("ultra", {"repository": "FluidInference/parakeet-ultra-coreml",
                               "revision": "a" * 40, "localPath": str(verified),
                               "sha256": {"w.bin": "f" * 64}, "format": 2})
        (self.data / "Audio").mkdir()
        (self.data / "Audio" / f"{UUID}.caf").write_bytes(b"audio")
        (self.data / "recordings.sqlite3").write_bytes(b"SQLite synthetic transcript words")
        (self.app / "Contents").mkdir(parents=True)
        self.plist({"CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45"})

    def receipt(self, name, data, raw=None):
        path = self.data / "Models/receipts" / f"{name}.json"
        path.write_text(raw if raw is not None else json.dumps(data), encoding="utf-8")

    def plist(self, data):
        with (self.app / "Contents/Info.plist").open("wb") as handle:
            plistlib.dump(data, handle)

    def args(self, *extra):
        return ["--logs-dir", str(self.logs), "--data-dir", str(self.data), "--app", str(self.app),
                "--home", HOME, *extra]

    def snapshot(self, *extra):
        code, out, _ = run(self.args(*extra))
        assert code == 0
        path = re.search(r"Snapshot \(private, mode 0700\): (\S+)", out).group(1)
        digest = re.search(r"SHA-256: ([0-9a-f]{64})", out).group(1)
        self.addCleanup(shutil.rmtree, path, True)
        return Path(path), digest, out

    def pack(self, *extra):
        snap, digest, _ = self.snapshot()
        return run(self.args("--pack", str(snap), "--sha256", digest, *extra))

    def tree(self):
        return sorted((str(p.relative_to(self.root)), p.stat().st_size, p.stat().st_mtime_ns)
                      for p in self.root.rglob("*") if p.is_file() and self.out not in p.parents)


def archive_text(path):
    with zipfile.ZipFile(path) as archive:
        parts = [archive.comment.decode("latin-1")]
        for info in archive.infolist():
            parts += [info.filename, info.comment.decode("latin-1"), repr(info.extra),
                      archive.read(info).decode("utf-8")]
    return "\n".join(parts)


def written(output):
    return Path(output.split("Archive written: ")[1].strip())


class LeakTests(unittest.TestCase):
    def test_no_marker_fragment_reaches_the_snapshot_or_preview(self):
        fx = Fixture(self)
        snap, _, preview = fx.snapshot("--redact", "FixtureUser", "--redact", "redaction.example")
        text = preview + "\n".join(
            p.name + p.read_text(encoding="utf-8") for p in snap.rglob("*") if p.is_file())
        for marker in MARKERS:
            self.assertNotIn(marker.lower(), text.lower(), marker)
        self.assertIn("history/reload", text)
        self.assertNotIn(str(fx.root), text)

    def test_no_marker_fragment_reaches_the_archive(self):
        fx = Fixture(self)
        fx.receipt("ultra", None, raw=json.dumps({
            "repository": "receiptmailR5@x.example", "revision": "receipttokenR7",
            "localPath": f"{HOME}/receiptpathR6", "sha256": {}, "format": 2}))
        fx.plist({"CFBundleShortVersionString": "plistmailP4@x.example", "CFBundleVersion": "1"})
        (fx.data / "Models/receipts/receiptmailR5@x.example.json").write_text("{}")
        code, out, _ = fx.pack("--out-dir", str(fx.out))
        self.assertEqual(code, 0)
        text = archive_text(written(out))
        for marker in MARKERS:
            self.assertNotIn(marker.lower(), text.lower(), marker)

    def test_archive_contains_only_log_and_json_with_ordinal_names(self):
        fx = Fixture(self)
        _, out, _ = fx.pack("--out-dir", str(fx.out))
        with zipfile.ZipFile(written(out)) as archive:
            self.assertEqual(sorted(archive.namelist()),
                             ["logs/session-01.log", "models.json", "summary.json",
                              "versions.json"])
            for info in archive.infolist():
                self.assertEqual(info.date_time, (1980, 1, 1, 0, 0, 0))
                self.assertEqual(info.comment, b"")
                self.assertEqual(info.extra, b"")

    def line(self, text):
        return bundle.Filter().line(text + "\n", bundle.Counter())[0]

    def test_unknown_event_is_dropped_even_if_its_words_are_in_the_code(self):
        self.assertIsNone(self.line("[+0.1s] [history-db] system_ok ms=1"))
        self.assertIsNone(self.line("[+0.1s] [zzarea] zzname ms=1"))

    def test_allowed_word_in_another_field_is_dropped(self):
        self.assertEqual(self.line("[+0.1s] [app] quit_confirmation_failed reason=system"),
                         "[+0.1s] [app] quit_confirmation_failed\n")
        self.assertEqual(self.line("[+0.1s] [models] installed model=system"),
                         "[+0.1s] [models] installed\n")
        self.assertEqual(self.line("[+0.1s] [models] installed model=ultra"),
                         "[+0.1s] [models] installed model=ultra\n")

    def test_hook_events_keep_only_numbers_and_reasons(self):
        self.assertEqual(
            self.line("[+0.1s] [hooks] run event=meeting.saved index=0 exit=0 ms=12 bytes=5 "
                      "reason=none command=/Users/x/secret.sh args=private"),
            "[+0.1s] [hooks] run event=meeting.saved index=0 exit=0 ms=12 bytes=5 reason=none\n")
        self.assertEqual(self.line("[+0.1s] [hooks] run event=other.event reason=my-text"),
                         "[+0.1s] [hooks] run\n")
        self.assertEqual(self.line("[+0.1s] [hooks] chain_timeout event=dictation.before_insert"),
                         "[+0.1s] [hooks] chain_timeout event=dictation.before_insert\n")
        self.assertEqual(self.line("[+0.1s] [hooks] config_invalid reason=relative_command"),
                         "[+0.1s] [hooks] config_invalid reason=relative_command\n")

    def test_big_numbers_are_dropped_or_rounded(self):
        self.assertEqual(self.line("[+0.1s] [history-db] open_ok chars=6505550123"),
                         "[+0.1s] [history-db] open_ok\n")
        self.assertEqual(self.line("[+0.1s] [history] reload count=6505550123"),
                         "[+0.1s] [history] reload\n")
        self.assertEqual(self.line("[+0.1s] [history] reload count=1234567"),
                         "[+0.1s] [history] reload count=1200000\n")
        self.assertEqual(self.line("[+0.1s] [history] reload count=999"),
                         "[+0.1s] [history] reload count=999\n")

    def test_time_header_is_range_checked_and_rounded(self):
        self.assertIsNone(self.line("[+6505550123.000s] [app] launch"))
        self.assertEqual(self.line("[+86400.5s] [app] launch"), "[+86400.5s] [app] launch\n")
        self.assertIsNone(self.line("[+999999.5s] [app] launch"))
        self.assertEqual(self.line("[+12.345s] [app] launch"), "[+12.3s] [app] launch\n")
        self.assertEqual(self.line("[+0.008s] [app] launch"), "[+0.0s] [app] launch\n")

    def test_decimal_metrics_are_rounded_and_printed_from_the_number(self):
        for raw, safe in (("650555.0123", "650000"), ("123.456789", "120"), ("1.2345", "1.23"),
                          ("0.00004", "0"), ("1.5s", "1.5s"), ("7.0", "7")):
            self.assertEqual(self.line(f"[+0.1s] [dictation] asr_no_updates elapsed={raw}"),
                             f"[+0.1s] [dictation] asr_no_updates elapsed={safe}\n", raw)
        self.assertEqual(self.line("[+0.1s] [dictation] asr_no_updates elapsed=1000000.5"),
                         "[+0.1s] [dictation] asr_no_updates\n")

    def test_filter_is_idempotent(self):
        text = "[+0.1s] [dictation] asr_no_updates elapsed=123.456789\n"
        once = bundle.Filter().line(text, bundle.Counter())[0]
        self.assertEqual(bundle.Filter().line(once, bundle.Counter())[0], once)

    def test_empty_key_set_allows_no_field(self):
        self.assertEqual(self.line("[+0.1s] [app] launch pid=5 ms=1 foo=bar"),
                         "[+0.1s] [app] launch\n")

    def test_unstructured_text_and_wrong_types_are_dropped(self):
        self.assertIsNone(self.line("free text"))
        self.assertEqual(self.line("[+0.1s] [history] reload free text count=3"),
                         "[+0.1s] [history] reload count=3\n")
        self.assertEqual(self.line("[+0.1s] [history] reload count=abc zzkey=1"),
                         "[+0.1s] [history] reload\n")
        self.assertEqual(self.line("[+0.1s] [app] launch\n[+0.2s] [history] reload count=4"),
                         None)

    def test_every_event_and_key_in_sources_is_taken_or_listed_as_not_taken(self):
        events, keys = source_events(bundle.SOURCES)
        used = {k for fields in bundle.SCHEMA.values() for k in fields}
        self.assertEqual(sorted(e for e in events
                                if e not in bundle.SCHEMA and e not in bundle.NOT_TAKEN_EVENTS), [])
        self.assertEqual(sorted(k for k in keys
                                if k not in used and k not in bundle.NOT_TAKEN_KEYS), [])
        self.assertEqual(set(bundle.NOT_TAKEN_EVENTS) & set(bundle.SCHEMA), set())

    def test_people_events_are_never_taken(self):
        for component in ("people-db", "history-db", "people"):
            for event in ("people_open_ok", "people_purge_ok", "people_purge_anomaly",
                          "people_sample_add_failed", "people_assign_ok"):
                self.assertNotIn(f"{component}/{event}", bundle.SCHEMA)
                self.assertIsNone(
                    self.line(f"[+0.1s] [{component}] {event} scope=person ms=1 count=1"),
                    f"{component}/{event}")

    def test_identifier_keys_are_in_no_schema_event(self):
        used = {k for fields in bundle.SCHEMA.values() for k in fields}
        for key in ("pid", "id", "record", "raw", "bundle", "sha", "error_type", "type", "value"):
            self.assertNotIn(key, used)

    def test_base_rules_come_from_the_app_sanitizer(self):
        self.assertGreaterEqual(len(bundle.load_base_rules()), 4)

    def test_script_has_no_network_code(self):
        source = SCRIPT.read_text(encoding="utf-8")
        for token in ("urllib", "requests", "http.client", "smtplib", "socket.socket"):
            self.assertNotIn(token, source)


class MetadataTests(unittest.TestCase):
    def versions(self, fx):
        snap, _, _ = fx.snapshot()
        return json.loads((snap / "versions.json").read_text())

    def models(self, fx):
        snap, _, _ = fx.snapshot()
        return json.loads((snap / "models.json").read_text())

    def test_valid_receipt_gives_size_inside_the_models_tree(self):
        fx = Fixture(self)
        models = self.models(fx)
        self.assertEqual(models[0]["model"], "ultra")
        self.assertEqual(models[0]["size_bytes"], 100)

    def test_linked_receipts_are_skipped(self):
        for kind in ("symlink", "hardlink"):
            with self.subTest(kind=kind):
                fx = Fixture(self)
                receipt = fx.data / "Models/receipts/ultra.json"
                outside = fx.outside / "receipt.json"
                receipt.rename(outside)
                if kind == "symlink":
                    receipt.symlink_to(outside)
                else:
                    os.link(outside, receipt)
                snap, _, _ = fx.snapshot()
                self.assertEqual(json.loads((snap / "models.json").read_text()), [])
                self.assertEqual(json.loads((snap / "summary.json").read_text())
                                 ["dropped"]["receipt_skipped"], 1)

    def test_receipt_directory_symlink_is_skipped(self):
        fx = Fixture(self)
        receipts = fx.data / "Models/receipts"
        moved = fx.outside / "receipts"
        receipts.rename(moved)
        receipts.symlink_to(moved, target_is_directory=True)
        self.assertEqual(self.models(fx), [])

    def test_oversized_receipt_is_skipped(self):
        fx = Fixture(self)
        fx.receipt("ultra", None, raw="x" * 1_000_001)
        self.assertEqual(self.models(fx), [])

    def test_receipt_array_is_skipped_without_crash(self):
        fx = Fixture(self)
        fx.receipt("ultra", None, raw="[1, 2]")
        self.assertEqual(self.models(fx), [])

    def test_local_path_outside_models_tree_is_not_walked(self):
        fx = Fixture(self)
        fx.receipt("ultra", {"repository": "FluidInference/parakeet-ultra-coreml",
                             "revision": "a" * 40, "localPath": str(fx.outside),
                             "sha256": {}, "format": 2})
        self.assertEqual(self.models(fx), [])

    def test_symlink_in_place_of_model_folder_is_not_walked(self):
        fx = Fixture(self)
        folder = fx.data / "Models/Verified/ultra"
        (fx.outside / UUID).mkdir()
        (fx.outside / UUID / "outsidefileO1.bin").write_bytes(b"z" * 7)
        shutil.rmtree(folder)
        folder.symlink_to(fx.outside)
        fx.receipt("ultra", {"repository": "FluidInference/parakeet-ultra-coreml",
                             "revision": "a" * 40, "localPath": str(fx.outside / UUID),
                             "sha256": {}, "format": 2})
        self.assertEqual(self.models(fx), [])

    def test_model_scan_skips_symlinks_and_hardlinks(self):
        fx = Fixture(self)
        model = fx.data / "Models/Verified/ultra" / UUID
        external = fx.outside / "outsidefileO1.bin"
        (model / "link").symlink_to(fx.outside, target_is_directory=True)
        os.link(external, model / "hardlink")
        self.assertEqual(self.models(fx)[0]["size_bytes"], 100)

    def test_model_scan_rejects_directory_replaced_by_symlink(self):
        fx = Fixture(self)
        model = fx.data / "Models/Verified/ultra" / UUID
        nested = model / "nested"
        nested.mkdir()
        original_open = os.open

        def swap_before_open(name, flags, *args, **kwargs):
            if name == "nested" and kwargs.get("dir_fd") is not None:
                nested.rename(fx.outside / "moved-nested")
                nested.symlink_to(fx.outside, target_is_directory=True)
            return original_open(name, flags, *args, **kwargs)

        with mock.patch.object(bundle.os, "open", side_effect=swap_before_open):
            self.assertEqual(bundle.model_info(fx.data, Counter()), [])

    def test_model_scan_rejects_entry_limit(self):
        fx = Fixture(self)
        model = fx.data / "Models/Verified/ultra" / UUID
        (model / "second.bin").write_bytes(b"x")
        with mock.patch.object(bundle, "MODEL_TREE_MAX_ENTRIES", 1):
            self.assertEqual(self.models(fx), [])

    def test_verified_or_models_folder_that_is_a_symlink_is_skipped(self):
        for name in ("Verified", ""):
            fx = Fixture(self)
            models = fx.data / "Models"
            target = models / name if name else models
            moved = fx.root / ("moved-" + (name or "models"))
            target.rename(moved)
            target.symlink_to(moved)
            self.assertEqual(self.models(fx), [], name)

    def test_local_path_with_nul_is_skipped_without_crash(self):
        fx = Fixture(self)
        fx.receipt("ultra", {"repository": "FluidInference/parakeet-ultra-coreml",
                             "revision": "a" * 40, "localPath": "/tmp/x\u0000y",
                             "sha256": {}, "format": 2})
        self.assertEqual(self.models(fx), [])

    def test_bad_revision_or_repository_is_skipped_and_counted(self):
        fx = Fixture(self)
        fx.receipt("ultra", {"repository": "evil/repo", "revision": "a" * 40, "sha256": {},
                             "format": 2})
        snap, _, _ = fx.snapshot()
        self.assertEqual(json.loads((snap / "models.json").read_text()), [])
        self.assertEqual(json.loads((snap / "summary.json").read_text())["dropped"]
                         ["receipt_skipped"], 1)

    def test_plist_values_must_look_like_versions(self):
        fx = Fixture(self)
        fx.plist({"CFBundleShortVersionString": "me@example.com", "CFBundleVersion": "7"})
        versions = self.versions(fx)
        self.assertIsNone(versions["app_version"])
        self.assertEqual(versions["app_build"], "7")

    def test_linked_or_oversized_app_plist_is_ignored(self):
        for kind in ("symlink", "hardlink", "oversized"):
            with self.subTest(kind=kind):
                fx = Fixture(self)
                source = fx.app / "Contents/Info.plist"
                if kind == "oversized":
                    source.write_bytes(b"x" * 1_000_001)
                else:
                    moved = fx.outside / "Info.plist"
                    source.rename(moved)
                    if kind == "symlink":
                        source.symlink_to(moved)
                    else:
                        os.link(moved, source)
                versions = self.versions(fx)
                self.assertIsNone(versions["app_version"])
                self.assertIsNone(versions["app_build"])

    def test_linked_app_directories_are_ignored(self):
        for component in ("app", "contents", "parent"):
            with self.subTest(component=component):
                fx = Fixture(self)
                if component == "parent":
                    parent = fx.root / "linked-parent"
                    parent.symlink_to(fx.root, target_is_directory=True)
                    versions = bundle.app_versions(parent / fx.app.name)
                else:
                    source = fx.app if component == "app" else fx.app / "Contents"
                    moved = fx.outside / component
                    source.rename(moved)
                    source.symlink_to(moved, target_is_directory=True)
                    versions = self.versions(fx)
                self.assertIsNone(versions["app_version"])
                self.assertIsNone(versions["app_build"])

    @unittest.skipUnless(bundle.sys.platform == "darwin", "macOS system aliases")
    def test_macos_system_aliases_are_accepted(self):
        fx = Fixture(self)
        root = str(fx.root)
        if root.startswith("/private/var/"):
            alias = "/var" + root[len("/private/var"):]
        elif root.startswith("/private/tmp/"):
            alias = "/tmp" + root[len("/private/tmp"):]
        else:
            self.skipTest("temporary directory does not use a system alias")
        self.assertEqual(bundle.app_versions(Path(alias) / fx.app.name)["app_version"], "1.2.3")
        self.assertEqual(bundle.model_info(Path(alias) / fx.data.name, Counter())[0]["model"], "ultra")


class PackTests(unittest.TestCase):
    def test_preview_writes_no_archive_and_snapshot_is_private(self):
        fx = Fixture(self)
        snap, _, out = fx.snapshot()
        self.assertFalse(fx.out.exists())
        self.assertEqual(snap.stat().st_mode & 0o777, 0o700)
        self.assertIn("== logs/session-01.log", out)

    def test_pack_zips_exactly_the_previewed_snapshot(self):
        fx = Fixture(self)
        snap, digest, _ = fx.snapshot()
        code, out, _ = run(fx.args("--pack", str(snap), "--sha256", digest,
                                   "--out-dir", str(fx.out)))
        self.assertEqual(code, 0)
        with zipfile.ZipFile(written(out)) as archive:
            for name in archive.namelist():
                self.assertEqual(archive.read(name), (snap / name).read_bytes())

    def test_changed_snapshot_or_wrong_hash_writes_nothing(self):
        fx = Fixture(self)
        snap, digest, _ = fx.snapshot()
        (snap / "versions.json").write_text("{}")
        code, _, _ = run(fx.args("--pack", str(snap), "--sha256", digest,
                                 "--out-dir", str(fx.out)))
        self.assertEqual(code, 1)
        self.assertFalse(fx.out.exists())
        code, _, _ = run(fx.args("--pack", str(snap), "--sha256", "0" * 64,
                                 "--out-dir", str(fx.out)))
        self.assertEqual(code, 1)

    def test_symlink_swapped_in_after_the_hash_check_is_not_packed(self):
        fx = Fixture(self)
        snap, digest, _ = fx.snapshot()
        original = (snap / "summary.json").read_bytes()
        real = bundle.digest

        def swap_after_hash(items):
            result = real(items)
            (snap / "summary.json").unlink()
            (snap / "summary.json").symlink_to(fx.data / "recordings.sqlite3")
            return result

        with mock.patch.object(bundle, "digest", swap_after_hash):
            code, out, _ = run(fx.args("--pack", str(snap), "--sha256", digest,
                                       "--out-dir", str(fx.out)))
        self.assertEqual(code, 0)
        with zipfile.ZipFile(written(out)) as archive:
            self.assertEqual(archive.read("summary.json"), original)
            self.assertNotIn(b"SQLite", b"".join(archive.read(n) for n in archive.namelist()))

    def test_symlink_in_snapshot_is_refused(self):
        fx = Fixture(self)
        snap, _, _ = fx.snapshot()
        (snap / "summary.json").unlink()
        (snap / "summary.json").symlink_to(fx.data / "recordings.sqlite3")
        code, _, err = run(fx.args("--pack", str(snap), "--sha256", "0" * 64,
                                   "--out-dir", str(fx.out)))
        self.assertEqual(code, 1)
        self.assertIn("follow", err)
        self.assertFalse(fx.out.exists())

    def test_extra_file_or_folder_in_snapshot_is_refused(self):
        fx = Fixture(self)
        for extra in ("recordings.sqlite3", "logs/other.txt", "notes/x.log"):
            snap, digest, _ = fx.snapshot()
            target = snap / extra
            target.parent.mkdir(exist_ok=True)
            target.write_bytes(b"SQLite")
            code, _, err = run(fx.args("--pack", str(snap), "--sha256", digest,
                                       "--out-dir", str(fx.out)))
            self.assertEqual(code, 1, extra)
            self.assertIn("Unexpected", err)
        self.assertFalse(fx.out.exists())

    def test_hash_has_no_collision_through_separators(self):
        self.assertNotEqual(bundle.digest([("a\0b", b"c")]), bundle.digest([("a", b"b\0c")]))
        self.assertNotEqual(bundle.digest([("a", b"x"), ("b", b"")]),
                            bundle.digest([("a", b"x\0b\0")]))

    def test_temp_dir_inside_log_or_data_folder_is_refused_and_leaves_nothing(self):
        fx = Fixture(self)
        for env, base in (({}, fx.logs / "tmp"), ({"DICT_DATA_DIR": str(fx.root / "iso")},
                                                   fx.root / "iso" / "tmp")):
            base.mkdir(parents=True)
            with mock.patch.object(bundle.tempfile, "tempdir", str(base)):
                code, _, err = run(fx.args(), env)
            self.assertEqual(code, 1)
            self.assertIn("Refusing", err)
            self.assertEqual(list(base.iterdir()), [])

    def test_temp_dir_inside_log_folder_from_environment_is_refused(self):
        fx = Fixture(self)
        other = fx.root / "env-logs"
        (other / "tmp").mkdir(parents=True)
        (other / "session-20261101-101010-1.log").write_text(LOG)
        args = [a for a in fx.args() if a not in ("--logs-dir", str(fx.logs))]
        with mock.patch.object(bundle.tempfile, "tempdir", str(other / "tmp")):
            code, _, _ = run(args, {"DICT_LOG_DIR": str(other)})
        self.assertEqual(code, 1)
        self.assertEqual(list((other / "tmp").iterdir()), [])

    def test_out_dir_inside_env_data_or_log_folder_is_refused(self):
        fx = Fixture(self)
        isolated, logs = fx.root / "iso", fx.root / "env-logs"
        isolated.mkdir(); logs.mkdir()
        snap, digest, _ = fx.snapshot()
        for env, target in (({"DICT_DATA_DIR": str(isolated)}, isolated / "out"),
                            ({"DICT_LOG_DIR": str(logs)}, logs / "out")):
            code, _, err = run(fx.args("--pack", str(snap), "--sha256", digest,
                                       "--out-dir", str(target)), env)
            self.assertEqual(code, 1)
            self.assertFalse(target.exists())

    def forge(self, fx, files):
        folder = fx.root / "forged"
        for name, data in files.items():
            (folder / name).parent.mkdir(parents=True, exist_ok=True)
            (folder / name).write_bytes(data)
        return folder, bundle.digest(bundle.read_snapshot(folder))

    def pack_forged(self, fx, files):
        folder, digest = self.forge(fx, files)
        code, _, err = run(fx.args("--pack", str(folder), "--sha256", digest,
                                   "--out-dir", str(fx.out)))
        return code, err

    def good_files(self, fx):
        snap, _, _ = fx.snapshot()
        return {str(p.relative_to(snap)): p.read_bytes() for p in snap.rglob("*") if p.is_file()}

    def test_forged_snapshot_with_matching_hash_is_refused(self):
        fx = Fixture(self)
        good = self.good_files(fx)
        summary = json.loads(good["summary.json"])
        cases = {
            "only one binary file": {"summary.json": b"\x00\x01SQLite format 3"},
            "missing models": {k: v for k, v in good.items() if k != "models.json"},
            "not utf-8": {**good, "logs/session-01.log": b"\xff\xfe"},
            "changed log line": {**good, "logs/session-01.log":
                                 b"[+0.1s] [history] reload count=3 pid=1\n"},
            "free text log": {**good, "logs/session-01.log": b"hello transcript\n"},
            "extra json key": {**good, "summary.json": json.dumps({**summary, "x": 1}).encode()},
            "bad types": {**good, "versions.json": b'{"macos": "me@example.invalid", "arch": null, '
                                                   b'"app_version": null, "app_build": null}'},
            "wrong log count": {**good, "summary.json": json.dumps(
                {**summary, "sessions": 3}).encode()},
            "model path in json": {**good, "models.json": b'[{"model": "ultra", "path": "/x"}]'},
        }
        for label, files in cases.items():
            code, _ = self.pack_forged(fx, files)
            self.assertEqual(code, 1, label)
        self.assertFalse(fx.out.exists())

    def test_snapshot_without_logs_is_valid_when_summary_says_so(self):
        fx = Fixture(self)
        for log in fx.logs.glob("session-*.log"):
            log.unlink()
        code, out, _ = fx.pack("--out-dir", str(fx.out))
        self.assertEqual(code, 0)
        with zipfile.ZipFile(written(out)) as archive:
            self.assertEqual(json.loads(archive.read("summary.json"))["sessions"], 0)

    def test_output_folder_swapped_for_a_symlink_after_the_check_is_not_used(self):
        fx = Fixture(self)
        fx.out.mkdir()
        before = sorted(p.name for p in fx.logs.iterdir())
        real_open = os.open

        def swap_then_open(path, flags, *a, **kw):
            if flags & os.O_DIRECTORY and Path(path) == fx.out.resolve():
                fx.out.rmdir()
                fx.out.symlink_to(fx.logs)
            return real_open(path, flags, *a, **kw)

        with mock.patch.object(bundle.os, "open", swap_then_open):
            code, _, err = fx.pack("--out-dir", str(fx.out))
        self.assertEqual(code, 1)
        self.assertEqual(sorted(p.name for p in fx.logs.iterdir()), before)

    def test_parent_swapped_for_a_symlink_after_the_check_is_caught_on_the_descriptor(self):
        fx = Fixture(self)
        (fx.logs / "out").mkdir()
        parent = fx.root / "parent"
        (parent / "out").mkdir(parents=True)
        before = sorted(p.name for p in (fx.logs / "out").iterdir())
        real_open = os.open

        def swap_then_open(path, flags, *a, **kw):
            if flags & os.O_DIRECTORY and Path(path) == (parent / "out").resolve():
                (parent / "out").rmdir()
                parent.rmdir()
                parent.symlink_to(fx.logs)
            return real_open(path, flags, *a, **kw)

        with mock.patch.object(bundle.os, "open", swap_then_open):
            code, _, err = fx.pack("--out-dir", str(parent / "out"))
        self.assertEqual(code, 1)
        self.assertIn("Refusing", err)
        self.assertEqual(sorted(p.name for p in (fx.logs / "out").iterdir()), before)

    def test_tmpdir_inside_app_folder_is_refused_before_any_file_is_made(self):
        fx = Fixture(self)
        base = fx.logs / "newtmp"
        before = sorted(p.name for p in fx.logs.iterdir())
        with mock.patch.object(bundle.tempfile, "tempdir", None):
            code, _, err = run(fx.args(), {"TMPDIR": str(base)})
        self.assertEqual(code, 1)
        self.assertIn("Refusing", err)
        self.assertFalse(base.exists())
        self.assertEqual(sorted(p.name for p in fx.logs.iterdir()), before)

    def test_max_sessions_must_fit_the_file_name_format(self):
        fx = Fixture(self)
        for value in ("0", "100", "abc", "-1"):
            with self.assertRaises(SystemExit):
                run(fx.args("--max-sessions", value))
        self.assertEqual(run(fx.args("--max-sessions", "99"))[0], 0)

    def test_out_dir_inside_app_folders_is_refused_even_through_symlink(self):
        fx = Fixture(self)
        link = fx.root / "link"
        link.symlink_to(fx.data)
        for target in (fx.logs, fx.data / "Audio", link / "Audio"):
            code, _, err = fx.pack("--out-dir", str(target))
            self.assertEqual(code, 1)
            self.assertIn("Refusing", err)
        self.assertEqual(list(fx.logs.glob("*.zip")), [])

    def test_existing_symlink_at_archive_name_is_not_followed(self):
        fx = Fixture(self)
        fx.out.mkdir()
        victim = fx.root / "victim.txt"
        victim.write_text("keep")
        (fx.out / "dict-local-ai-support-deadbeef.zip").symlink_to(victim)
        with mock.patch.object(bundle.secrets, "token_hex", side_effect=["aa", "deadbeef"]):
            with self.assertRaises(FileExistsError):
                fx.pack("--out-dir", str(fx.out))
        self.assertEqual(victim.read_text(), "keep")
        self.assertEqual([p.name for p in fx.out.iterdir()],
                         ["dict-local-ai-support-deadbeef.zip"])

    def test_archive_is_created_private_from_the_first_byte(self):
        fx = Fixture(self)
        modes = []
        real = os.open

        def spy(path, flags, mode=0o777, **kw):
            if str(path).endswith(".tmp"):
                modes.append((flags, mode))
            return real(path, flags, mode, **kw)

        with mock.patch.object(bundle.os, "open", spy):
            code, out, _ = fx.pack("--out-dir", str(fx.out))
        flags, mode = modes[0]
        self.assertEqual(mode, 0o600)
        self.assertTrue(flags & os.O_EXCL and flags & os.O_NOFOLLOW)
        self.assertEqual(written(out).stat().st_mode & 0o777, 0o600)
        self.assertEqual([p.name for p in fx.out.iterdir() if p.suffix == ".tmp"], [])

    def test_default_output_is_a_new_temporary_folder(self):
        fx = Fixture(self)
        code, out, _ = fx.pack()
        self.assertEqual(code, 0)
        path = written(out)
        self.addCleanup(lambda: (path.unlink(), path.parent.rmdir()))
        self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)

    def test_app_folders_are_only_read(self):
        fx = Fixture(self)
        before = fx.tree()
        fx.pack("--out-dir", str(fx.out))
        self.assertEqual(before, fx.tree())

    def test_missing_log_directory_fails(self):
        fx = Fixture(self)
        code, _, err = run(fx.args("--logs-dir", str(fx.logs / "nope")))
        self.assertEqual(code, 1)
        self.assertIn("not found", err)


if __name__ == "__main__":
    unittest.main()
