import contextlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("unattended", ROOT / "scripts/development/unattended.py")
runner = importlib.util.module_from_spec(SPEC)
sys.modules["unattended"] = runner
SPEC.loader.exec_module(runner)
Completed = runner.Completed


def fake_commands(table):
    """Answer quick()/run_command() calls by the first matching argv prefix."""
    def answer(argv, timeout=30, log=None, env=None):
        for prefix, result in table:
            if argv[: len(prefix)] == prefix:
                return result(argv) if callable(result) else result
        return Completed(0, "")
    return answer


def shell_step(name, script, timeout=30, needs=(), required=True):
    return runner.Step(name, command=["bash", "-c", script], timeout=timeout, needs=needs, required=required)


def temp_dir(test, prefix):
    path = Path(tempfile.mkdtemp(prefix=prefix))
    test.addCleanup(shutil.rmtree, path, True)
    return path


def hold_lock(test, path):
    """A separate process that holds the app lock until the test ends."""
    holder = subprocess.Popen([sys.executable, "-c",
                               "import fcntl, sys, time\n"
                               f"f = open({str(path)!r}, 'a'); fcntl.flock(f, fcntl.LOCK_EX)\n"
                               "print('locked', flush=True); time.sleep(60)"], stdout=subprocess.PIPE, text=True)
    test.addCleanup(lambda: (holder.kill(), holder.wait()))
    with holder.stdout as output:
        output.readline()
    return holder


class StageExecutionTests(unittest.TestCase):
    def setUp(self):
        self.logs = temp_dir(self, "runner-test-")

    def run_one(self, step):
        return runner.execute(step, {}, self.logs)

    def test_zero_exit_is_pass_and_output_goes_to_the_stage_log(self):
        result = self.run_one(shell_step("lint", "echo lint-output"))
        self.assertEqual(result.status, runner.PASS)
        self.assertIn("lint-output", Path(result.log).read_text())

    def test_nonzero_exit_is_fail_and_the_output_stays_in_the_stage_log(self):
        result = self.run_one(shell_step("test", "echo first; echo 'last words' >&2; exit 3"))
        self.assertEqual((result.status, result.exit_code), (runner.FAIL, 3))
        self.assertIn("last words", Path(result.log).read_text())

    def test_environment_exit_codes_are_blocked_not_fail(self):
        for code in (69, 75, 77, 78):
            with self.subTest(code=code):
                result = self.run_one(shell_step("install", f"exit {code}"))
                self.assertEqual(result.status, runner.BLOCKED)
                self.assertEqual(result.exit_code, code)

    def test_timeout_stops_the_whole_process_group_and_fails(self):
        pid_file = self.logs / "child.pid"
        script = f"sleep 300 & echo $! > {pid_file}; wait"
        started = time.monotonic()
        result = self.run_one(shell_step("ui", script, timeout=1))
        self.assertLess(time.monotonic() - started, runner.GRACE_SECONDS + 10)
        self.assertEqual(result.status, runner.FAIL)
        self.assertIn("timeout after 1 s", result.reason)
        child = int(pid_file.read_text())
        time.sleep(0.2)
        self.assertFalse(runner.pid_alive(child))

    def test_children_that_ignore_sigterm_do_not_outlive_a_timeout(self):
        pid_file = self.logs / "stubborn.pid"
        script = f"bash -c 'trap \"\" TERM; echo $$ > {pid_file}; sleep 300' & sleep 300"
        with mock.patch.object(runner, "GRACE_SECONDS", 1):
            result = self.run_one(shell_step("ui", script, timeout=1))
        self.assertEqual(result.status, runner.FAIL)
        self.assertIn("stopped the stage's processes", result.reason)
        child = int(pid_file.read_text())
        self.assertFalse(runner.pid_alive(child))

    def test_processes_left_after_a_normal_exit_are_stopped_and_reported(self):
        pid_file = self.logs / "left.pid"
        result = self.run_one(shell_step("ui", f"(sleep 300 & echo $! > {pid_file}) ; exit 0"))
        self.assertEqual(result.status, runner.PASS)
        self.assertIn("left running", result.reason)
        self.assertFalse(runner.pid_alive(int(pid_file.read_text())))

    def image_info(self, *paths):
        import plistlib
        images = [{"image-path": str(p), "system-entities": [{"dev-entry": "/dev/disk9s1"}, {"dev-entry": "/dev/disk9"}]}
                  for p in paths]
        return Completed(0, plistlib.dumps({"images": images}).decode())

    def run_test_stage(self, answer, script="exit 0", timeout=30):
        step = runner.Step("test", command=["bash", "-c", script], timeout=timeout, mounts_test_images=True)
        with mock.patch.object(runner, "quick", answer):
            return runner.execute(step, {}, self.logs)

    def test_the_test_stage_gets_its_own_root_and_removes_it(self):
        out = self.logs / "root.txt"
        result = self.run_test_stage(lambda argv, **kw: self.image_info(), script=f'echo "$DICT_TEST_ROOT" > {out}')
        root = Path(out.read_text().strip())
        self.assertEqual(result.status, runner.PASS)
        self.assertTrue(root.name.startswith("dict-test-root-"))
        self.assertFalse(root.exists())

    def test_cleanup_detaches_only_images_inside_the_stage_root(self):
        calls = []
        out = self.logs / "root.txt"

        def answer(argv, timeout=30, log=None, env=None):
            calls.append(argv)
            if argv[:2] == ["hdiutil", "info"]:
                root = Path(out.read_text().strip())
                return self.image_info(root / "dict-fault-A" / "volume.dmg",
                                       "/tmp/dict-fault-OTHER/volume.dmg",
                                       "/Users/me/Downloads/volume.dmg")
            return Completed(0, "")

        result = self.run_test_stage(answer, script=f'echo "$DICT_TEST_ROOT" > {out}; sleep 30', timeout=1)
        self.assertEqual(result.status, runner.FAIL)
        self.assertIn("left mounted", result.reason)
        self.assertEqual([c for c in calls if c[:2] == ["hdiutil", "detach"]], [["hdiutil", "detach", "/dev/disk9", "-force"]])

    def test_an_unreadable_image_inventory_fails_the_stage(self):
        for bad in (Completed(1, "boom"), Completed(0, "not a plist")):
            result = self.run_test_stage(lambda argv, bad=bad, **kw: bad)
            self.assertEqual(result.status, runner.FAIL)
            self.assertIn("could not list disk images", result.reason)

    def test_an_image_that_cannot_be_detached_fails_the_stage_and_keeps_its_folder(self):
        out = self.logs / "root.txt"

        def answer(argv, timeout=30, log=None, env=None):
            if argv[:2] == ["hdiutil", "info"]:
                return self.image_info(Path(out.read_text().strip()) / "dict-fault-A" / "volume.dmg")
            return Completed(1, "busy")

        result = self.run_test_stage(answer, script=f'echo "$DICT_TEST_ROOT" > {out}')
        self.assertEqual(result.status, runner.FAIL)
        self.assertIn("still mounted", result.reason)
        self.assertTrue(Path(out.read_text().strip()).exists())
        shutil.rmtree(Path(out.read_text().strip()), ignore_errors=True)

    def test_only_the_test_stage_cleans_images(self):
        steps = {s.name: s for s in runner.plan("all", live=False)}
        self.assertTrue(steps["test"].mounts_test_images)
        self.assertFalse(steps["lint"].mounts_test_images)

    def test_reasons_never_copy_command_output(self):
        result = self.run_one(shell_step("test", "echo 'private text /Users/someone/secret.txt' >&2; exit 4"))
        self.assertEqual(result.status, runner.FAIL)
        self.assertNotIn("private", result.reason)
        result = self.run_one(shell_step("install", "echo 'private text' >&2; exit 75"))
        self.assertEqual(result.status, runner.BLOCKED)
        self.assertNotIn("private", result.reason)

    def test_app_stages_stop_only_the_copies_they_registered(self):
        step = runner.Step("ui", command=["bash", "-c", 'echo 300 >> "$DICT_UI_PID_REGISTRY"'], timeout=5,
                           drives_app=True)
        with mock.patch.object(runner, "pid_alive", return_value=True), \
                mock.patch.object(runner, "is_installed_app", return_value=True), \
                mock.patch.object(runner, "stop_pid", return_value=True) as stop:
            result = runner.execute(step, {}, self.logs)
        stop.assert_called_once_with(300, None)
        self.assertEqual(result.status, runner.PASS)
        self.assertIn("stopped 1 test copies", result.reason)

    def test_a_copy_that_survives_makes_the_stage_fail(self):
        step = runner.Step("ui", command=["bash", "-c", 'echo 300 >> "$DICT_UI_PID_REGISTRY"'], timeout=5,
                           drives_app=True)
        with mock.patch.object(runner, "pid_alive", return_value=True), \
                mock.patch.object(runner, "is_installed_app", return_value=True), \
                mock.patch.object(runner, "stop_pid", return_value=False):
            result = runner.execute(step, {}, self.logs)
        self.assertEqual(result.status, runner.FAIL)
        self.assertIn("survived", result.reason)

    def test_copies_are_stopped_even_when_the_runner_is_interrupted(self):
        step = runner.Step("ui", command=["true"], timeout=5, drives_app=True)
        def interrupted(argv, timeout, log=None, env=None):
            Path(env["DICT_UI_PID_REGISTRY"]).write_text("300\n")
            raise KeyboardInterrupt("SIGTERM")
        with mock.patch.object(runner, "run_command", interrupted), \
                mock.patch.object(runner, "pid_alive", return_value=True), \
                mock.patch.object(runner, "is_installed_app", return_value=True), \
                mock.patch.object(runner, "stop_pid", return_value=True) as stop:
            with self.assertRaises(KeyboardInterrupt):
                runner.execute(step, {}, self.logs)
        stop.assert_called_once_with(300, None)

    def test_a_reused_pid_of_the_same_app_is_left_alone(self):
        binary = str(runner.APP_PATH / "Contents/MacOS/DictLocalAI")
        registered = f"Sat Nov 29 16:00:00 2026 {binary}"
        with mock.patch.object(runner, "process_identity", return_value=f"Sat Nov 29 16:05:00 2026 {binary}"), \
                mock.patch.object(runner, "pid_alive", return_value=True), \
                mock.patch.object(runner.os, "kill") as kill:
            self.assertTrue(runner.stop_pid(12345, registered))
        kill.assert_not_called()

    def test_a_reused_pid_of_another_program_is_left_alone(self):
        with mock.patch.object(runner, "pid_alive", return_value=True), \
                mock.patch.object(runner, "is_installed_app", return_value=False), \
                mock.patch.object(runner.os, "kill") as kill:
            self.assertTrue(runner.stop_pid(12345))
        kill.assert_not_called()

    def test_missing_program_is_fail_not_a_crash(self):
        result = self.run_one(runner.Step("lint", command=["/nonexistent/tool"], timeout=5))
        self.assertEqual(result.status, runner.FAIL)

    def test_crashing_check_is_reported_and_the_run_continues(self):
        def broken():
            raise RuntimeError("boom")
        results = runner.run_plan([runner.Step("preflight:x", broken), shell_step("lint", "true")], self.logs)
        self.assertEqual([r.status for r in results], [runner.FAIL, runner.PASS])


class DependencyTests(unittest.TestCase):
    def test_blocked_dependency_blocks_and_failed_dependency_skips(self):
        steps = [
            runner.Step("preflight:signing", lambda: (runner.BLOCKED, "locked keychain")),
            shell_step("test", "exit 1"),
            shell_step("install", "true", needs=("preflight:signing",)),
            shell_step("ui", "true", needs=("test",)),
        ]
        results = {r.name: r for r in runner.run_plan(steps, None)}
        self.assertEqual(results["install"].status, runner.BLOCKED)
        self.assertIn("preflight:signing is BLOCKED", results["install"].reason)
        self.assertEqual(results["ui"].status, runner.SKIPPED)

    def test_overall_exit_codes(self):
        R = runner.Result
        self.assertEqual(runner.overall_exit([R("a", runner.PASS)]), 0)
        self.assertEqual(runner.overall_exit([R("a", runner.PASS), R("b", runner.FAIL)]), 1)
        self.assertEqual(runner.overall_exit([R("a", runner.BLOCKED)]), 3)
        self.assertEqual(runner.overall_exit([R("a", runner.UNVERIFIED)]), 3)
        self.assertEqual(runner.overall_exit([R("a", runner.PASS), R("o", runner.SKIPPED, required=False),
                                              R("h", runner.UNVERIFIED, required=False)]), 0)


class PlanTests(unittest.TestCase):
    def names(self, suite, live=False):
        return {step.name: step for step in runner.plan(suite, live)}

    def test_all_suite_has_no_gui_install_or_signing(self):
        steps = self.names("all")
        self.assertIn("lint", steps)
        self.assertIn("test", steps)
        for name in ("install", "ui", "ui-live", "preflight:signing", "preflight:gui"):
            self.assertNotIn(name, steps)

    def test_unattended_reuses_existing_tasks(self):
        steps = self.names("unattended")
        self.assertEqual(steps["lint"].command, ["task", "lint"])
        self.assertEqual(steps["test"].command, ["task", "test"])
        self.assertEqual(steps["ui"].command, ["task", "test:ui"])
        self.assertTrue(steps["ui"].drives_app)
        self.assertEqual(steps["ui"].needs, ("ui:accessibility",))
        self.assertEqual(steps["ui:gui"].needs, ("install",))
        self.assertEqual(steps["install"].command[-1], "--unattended")
        self.assertIn("test", steps["install"].needs)
        self.assertIn("preflight:signing", steps["install"].needs)

    def test_live_is_opt_in_and_hardware_is_never_pass(self):
        steps = self.names("unattended")
        self.assertIsNone(steps["ui-live"].command)
        self.assertFalse(steps["ui-live"].required)
        self.assertFalse(steps["hardware"].required)
        results = {r.name: r for r in runner.run_plan([steps["ui-live"], steps["hardware"]], None)}
        self.assertEqual(results["ui-live"].status, runner.SKIPPED)
        self.assertEqual(results["hardware"].status, runner.UNVERIFIED)
        live = self.names("unattended", live=True)
        self.assertEqual(live["ui-live"].command, ["task", "test:ui:live"])
        self.assertTrue(live["ui-live"].required)
        self.assertTrue(live["preflight:models"].required)
        self.assertIn("live:app-permissions", live["ui-live"].needs)
        self.assertFalse(live["live:system-audio"].required)
        self.assertTrue(live["ui-live"].drives_app)

    def test_every_stage_has_a_bounded_timeout(self):
        for step in runner.plan("unattended", True):
            if step.command:
                self.assertLessEqual(step.timeout, 3600, step.name)


class SigningCheckTests(unittest.TestCase):
    IDENTITY = "31F647A47D22A7E5B7A75D06BC772F498BF1A03F"
    LISTING = f'  1) {IDENTITY} "Dict Local AI Local Signing"\n     1 valid identities found\n'

    def check(self, table, pinned=IDENTITY):
        fake = fake_commands(table)
        with mock.patch.object(runner, "pinned_identity", return_value=pinned), \
                mock.patch.object(runner, "quick", fake), \
                mock.patch.object(runner, "run_command", fake), \
                mock.patch.object(runner, "certificate_end", return_value=(runner.PASS, "valid")):
            return runner.check_signing()

    def test_missing_pin_is_blocked(self):
        status, reason = self.check([], pinned=None)
        self.assertEqual(status, runner.BLOCKED)
        self.assertIn("signing:setup", reason)

    def test_identity_missing_from_valid_list_is_blocked(self):
        status, reason = self.check([(["/usr/bin/security", "find-identity"], Completed(0, "0 valid identities found"))])
        self.assertEqual(status, runner.BLOCKED)
        self.assertIn("not a valid code signing identity", reason)

    def test_codesign_waiting_for_a_keychain_dialog_is_blocked(self):
        status, reason = self.check([
            (["/usr/bin/security", "find-identity"], Completed(0, self.LISTING)),
            (["/usr/bin/codesign", "--force"], Completed(None, "")),
        ])
        self.assertEqual(status, runner.BLOCKED)
        self.assertIn("Keychain approval", reason)

    def test_locked_keychain_is_blocked(self):
        status, reason = self.check([
            (["/usr/bin/security", "find-identity"], Completed(0, self.LISTING)),
            (["/usr/bin/codesign", "--force"], Completed(1, "probe: errSecInternalComponent")),
        ])
        self.assertEqual(status, runner.BLOCKED)
        self.assertIn("locked", reason)

    def test_cdhash_requirement_is_blocked(self):
        status, _ = self.check([
            (["/usr/bin/security", "find-identity"], Completed(0, self.LISTING)),
            (["/usr/bin/codesign", "-d", "-r-"], Completed(0, "designated => cdhash H\"00\"")),
        ])
        self.assertEqual(status, runner.BLOCKED)

    def test_expired_certificate_is_blocked(self):
        with mock.patch.object(runner, "pinned_identity", return_value=self.IDENTITY), \
                mock.patch.object(runner, "quick", fake_commands(
                    [(["/usr/bin/security", "find-identity"], Completed(0, self.LISTING))])), \
                mock.patch.object(runner, "certificate_end", return_value=(runner.BLOCKED, "expired")):
            self.assertEqual(runner.check_signing(), (runner.BLOCKED, "expired"))

    def test_working_signature_passes_and_does_not_print_the_full_identity(self):
        status, reason = self.check([
            (["/usr/bin/security", "find-identity"], Completed(0, self.LISTING)),
            (["/usr/bin/codesign", "-d", "-r-"], Completed(0, 'designated => identifier "x" and certificate root = H"1"')),
        ])
        self.assertEqual(status, runner.PASS)
        self.assertNotIn(self.IDENTITY, reason)


class SessionCheckTests(unittest.TestCase):
    def gui(self, sessions):
        with mock.patch.object(runner, "console_sessions", return_value=sessions), \
                mock.patch.dict(os.environ, {"USER": "tester"}):
            return runner.check_gui()

    def test_no_console_session_is_blocked(self):
        self.assertEqual(self.gui([])[0], runner.BLOCKED)
        other = [{"kCGSSessionUserNameKey": "someone", "kCGSSessionOnConsoleKey": True}]
        self.assertEqual(self.gui(other)[0], runner.BLOCKED)

    def test_locked_screen_is_blocked(self):
        locked = [{"kCGSSessionUserNameKey": "tester", "kCGSSessionOnConsoleKey": True,
                   "CGSSessionScreenIsLocked": True}]
        status, reason = self.gui(locked)
        self.assertEqual(status, runner.BLOCKED)
        self.assertIn("locked", reason)

    def test_unlocked_console_session_passes(self):
        session = [{"kCGSSessionUserNameKey": "tester", "kCGSSessionOnConsoleKey": True}]
        self.assertEqual(self.gui(session)[0], runner.PASS)

    def test_accessibility_failures_are_blocked_with_a_reason(self):
        cases = {
            "Automation": Completed(1, "execution error: Not authorized to send Apple events (-1743)"),
            "Accessibility": Completed(1, "osascript is not allowed assistive access. (-25211)"),
            "dialog": Completed(None, ""),
        }
        for word, answer in cases.items():
            with self.subTest(word=word), mock.patch.object(runner, "quick", return_value=answer):
                status, reason = runner.check_accessibility()
                self.assertEqual(status, runner.BLOCKED)
                self.assertIn(word, reason)

    def test_app_permissions_come_from_a_fresh_launch_of_the_installed_app(self):
        line = "[+0.1s] [permissions] initial mic=2 ax=true system_audio=not_queryable"
        app = temp_dir(self, "Fake.app")
        cases = [(line, runner.BLOCKED), (line.replace("mic=2", "mic=3"), runner.PASS),
                 (line.replace("mic=2", "mic=3").replace("ax=true", "ax=false"), runner.BLOCKED),
                 (None, runner.BLOCKED)]
        for answer, expected in cases:
            with self.subTest(answer=answer), mock.patch.object(runner, "APP_PATH", app), \
                    mock.patch.object(runner, "running_app_pids", return_value=set()), \
                    mock.patch.object(runner, "fresh_app_permissions", return_value=(answer, True)):
                self.assertEqual(runner.check_app_permissions()[0], expected)

    def test_app_permissions_fail_when_the_probe_copy_does_not_stop(self):
        line = "[permissions] initial mic=3 ax=true"
        with mock.patch.object(runner, "APP_PATH", temp_dir(self, "app-")), \
                mock.patch.object(runner, "running_app_pids", return_value=set()), \
                mock.patch.object(runner, "fresh_app_permissions", return_value=(line, False)):
            self.assertEqual(runner.check_app_permissions()[0], runner.FAIL)

    def test_models_need_readable_receipts_and_existing_files(self):
        receipts, models = temp_dir(self, "receipts-"), temp_dir(self, "models-")
        (models / "a.bin").write_text("x")
        for name in ("ultra", "nemotron"):
            (receipts / f"{name}.json").write_text(json.dumps({"localPath": str(models), "sha256": {"a.bin": "h"}}))
        with mock.patch.object(runner, "MODEL_RECEIPTS", receipts):
            self.assertEqual(runner.check_models()[0], runner.PASS)
            (models / "a.bin").unlink()
            status, reason = runner.check_models()
            self.assertEqual(status, runner.BLOCKED)
            self.assertIn("missing", reason)
            (receipts / "ultra.json").write_text("{")
            self.assertIn("no readable receipt", runner.check_models()[1])

    def test_app_permissions_refuse_to_run_beside_a_running_app(self):
        with mock.patch.object(runner, "APP_PATH", temp_dir(self, "app-")), \
                mock.patch.object(runner, "running_app_pids", return_value={42}), \
                mock.patch.object(runner, "fresh_app_permissions") as launch:
            self.assertEqual(runner.check_app_permissions()[0], runner.BLOCKED)
        launch.assert_not_called()

    def test_system_audio_is_never_reported_as_pass(self):
        self.assertEqual(runner.check_system_audio()[0], runner.UNVERIFIED)


class RunAndReportTests(unittest.TestCase):
    def setUp(self):
        self.root = temp_dir(self, "runner-root-")
        self.lock = self.root / "app.lock"
        env = mock.patch.dict(os.environ, {"DICT_RUNNER_DIR": str(self.root), "DICT_TEST_APP_LOCK": str(self.lock),
                                           "SECRET_TOKEN": "s3cr3t"})
        env.start()
        self.addCleanup(env.stop)
        fake_env = mock.patch.object(runner, "environment", return_value={"head": "abc", "changed_files": 0})
        fake_env.start()
        self.addCleanup(fake_env.stop)

    def run_cli(self, argv, steps):
        out = io.StringIO()
        with mock.patch.object(runner, "plan", return_value=steps), contextlib.redirect_stdout(out), \
                contextlib.redirect_stderr(io.StringIO()):
            code = runner.main(argv)
        return code, out.getvalue()

    def test_run_writes_json_and_text_reports_and_report_replays_them(self):
        steps = [runner.Step("preflight:gui", lambda: (runner.PASS, "ok")),
                 shell_step("lint", "echo fine; echo $SECRET_TOKEN >&2"),
                 runner.Step("hardware", required=False, unverified_reason="needs a person")]
        code, _ = self.run_cli(["run", "--suite", "unattended"], steps)
        self.assertEqual(code, 0)
        report = json.loads((self.root / "latest/report.json").read_text())
        self.assertEqual(report["result"], "PASS")
        self.assertEqual(report["environment"]["head"], "abc")
        self.assertEqual([s["status"] for s in report["stages"]], ["PASS", "PASS", "UNVERIFIED"])
        self.assertTrue(Path(report["stages"][1]["log"]).is_file())
        text = (self.root / "latest/report.txt").read_text()
        self.assertIn("UNVERIFIED", text)
        self.assertNotIn("s3cr3t", text + json.dumps(report))
        replay_out = io.StringIO()
        with contextlib.redirect_stdout(replay_out):
            self.assertEqual(runner.main(["report"]), 0)
        self.assertIn("hardware", replay_out.getvalue())

    def test_failed_and_blocked_runs_return_nonzero_and_keep_the_status(self):
        code, _ = self.run_cli(["run", "--suite", "all"], [shell_step("test", "exit 1")])
        self.assertEqual(code, 1)
        code, _ = self.run_cli(["run", "--suite", "unattended"],
                               [runner.Step("preflight:gui", lambda: (runner.BLOCKED, "screen locked")),
                                shell_step("ui", "true", needs=("preflight:gui",))])
        self.assertEqual(code, 3)
        report = json.loads((self.root / "latest/report.json").read_text())
        self.assertEqual(report["result"], "BLOCKED")
        self.assertEqual(report["stages"][1]["status"], "BLOCKED")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(runner.main(["report"]), 3)

    def test_second_run_is_refused_while_another_process_holds_the_app_lock(self):
        hold_lock(self, self.lock)
        code, _ = self.run_cli(["run", "--suite", "all"], [shell_step("lint", "true")])
        self.assertEqual(code, runner.EXIT_BUSY)
        self.assertFalse((self.root / "latest").exists())

    def test_stages_pass_the_runner_lock_but_strangers_do_not(self):
        lock_lib = ROOT / "scripts/development/app-lock.sh"
        probe = f"source '{lock_lib}'; dict_app_lock; echo status=$? >> '{self.root}/seen'"
        stranger = "env -u DICT_APP_LOCK_FD bash -c \"{}\"".format(probe.replace("$?", "\\$?"))
        code, _ = self.run_cli(["run", "--suite", "all"], [shell_step("lint", probe), shell_step("test", stranger)])
        self.assertEqual((self.root / "seen").read_text().split(), ["status=0", "status=75"])
        self.assertEqual(code, 0)
        free = subprocess.run(["bash", "-c", f"export DICT_TEST_APP_LOCK='{self.lock}'; {probe}"], timeout=30)
        self.assertEqual(free.returncode, 0)
        self.assertEqual((self.root / "seen").read_text().split()[-1], "status=0")

    def test_report_without_a_run_is_an_error(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(runner.main(["report"]), 2)

    def test_live_needs_the_unattended_suite(self):
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            runner.main(["run", "--suite", "all", "--live"])

    def test_sigterm_stops_the_stage_and_still_writes_a_report(self):
        script = ROOT / "scripts/development/unattended.py"
        harness = (
            "import importlib.util, sys\n"
            f"spec = importlib.util.spec_from_file_location('u', {str(script)!r})\n"
            "u = importlib.util.module_from_spec(spec); sys.modules['u'] = u; spec.loader.exec_module(u)\n"
            "u.environment = lambda: {}\n"
            "u.plan = lambda suite, live: [u.Step('ui', command=['sleep', '300'], timeout=600)]\n"
            "sys.exit(u.main(['run', '--suite', 'all']))\n"
        )
        proc = subprocess.Popen([sys.executable, "-c", harness], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 10
        while not list(self.root.glob("*/logs")) and time.monotonic() < deadline:
            time.sleep(0.1)
        time.sleep(0.5)
        proc.terminate()
        self.assertEqual(proc.wait(timeout=30), 1)
        report = json.loads((self.root / "latest/report.json").read_text())
        self.assertEqual(report["stages"][-1]["name"], "runner")
        self.assertIn("SIGTERM", report["stages"][-1]["reason"])


class ContractTests(unittest.TestCase):
    def test_tasks_exist_and_keep_the_existing_check(self):
        taskfile = (ROOT / "Taskfile.yml").read_text()
        for task in ("setup:doctor:", "test:all:", "test:unattended:", "test:report:"):
            self.assertIn(f"  {task}", taskfile)
        self.assertIn("unattended.py run --suite unattended", taskfile)
        self.assertIn("  check:\n", taskfile)

    def test_unattended_install_never_opens_the_app_or_uses_sudo(self):
        script = (ROOT / "scripts/development/install-local.sh").read_text()
        unattended_exit = script.index("The app was not opened (unattended mode)")
        self.assertLess(unattended_exit, script.index('/usr/bin/open "$app"'))
        self.assertNotIn("sudo", script)
        self.assertNotIn("kill", script)
        for code in ("exit 75", "exit 77", "exit 78"):
            self.assertIn(code, script)
        self.assertIn("ui_session_busy", script)

    def test_install_rejects_unknown_arguments_before_doing_anything(self):
        result = subprocess.run(["bash", str(ROOT / "scripts/development/install-local.sh"), "--bogus"],
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 2)
        self.assertIn("Usage", result.stderr)

    def test_runner_never_touches_tcc_or_keychain_settings(self):
        source = (ROOT / "scripts/development/unattended.py").read_text()
        for forbidden in ("tccutil", "TCC.db", "set-key-partition-list", "unlock-keychain", "sudo", "spctl",
                          "csrutil", "pmset"):
            self.assertNotIn(forbidden, source)

    def test_default_report_folder_is_outside_user_data(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("DICT_RUNNER_DIR", None)
            root = str(runner.runner_root())
        self.assertNotIn("Application Support", root)


if __name__ == "__main__":
    unittest.main()
