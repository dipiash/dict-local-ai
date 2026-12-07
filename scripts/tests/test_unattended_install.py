"""Fault injection for the install replacement, the shared app lock and the isolated UI scenarios."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEV = ROOT / "scripts/development"


def bash(script, cwd=None, env_extra=""):
    return subprocess.run(["bash", "-c", env_extra + script], capture_output=True, text=True, timeout=60, cwd=cwd)


class AppReplaceTests(unittest.TestCase):
    """The replacement runs with fake verify and register steps on temp folders."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="replace-test-"))
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.app, self.staging, self.backup = self.dir / "App.app", self.dir / "staging.app", self.dir / "backup.app"
        self.staging.mkdir()
        (self.staging / "version").write_text("new")

    def install_old(self):
        self.app.mkdir()
        (self.app / "version").write_text("old")

    def replace(self, verify="return 0", register="return 0"):
        script = f"""
source '{DEV}/app-replace.sh'
dict_app_verify() {{ {verify}; }}
dict_app_register() {{ {register}; }}
trap dict_app_replace_cleanup EXIT
trap 'exit 143' TERM
dict_app_replace '{self.staging}' '{self.app}' '{self.backup}' || exit 1
"""
        return bash(script)

    def version(self):
        return (self.app / "version").read_text() if self.app.exists() else None

    def test_success_installs_the_new_copy_and_drops_the_backup(self):
        self.install_old()
        self.assertEqual(self.replace().returncode, 0)
        self.assertEqual(self.version(), "new")
        self.assertFalse(self.backup.exists())
        self.assertFalse(self.staging.exists())

    def test_failed_verification_restores_the_previous_copy(self):
        self.install_old()
        result = self.replace(verify="return 1")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.version(), "old")
        self.assertFalse(self.backup.exists())

    def test_failed_registration_restores_the_previous_copy(self):
        self.install_old()
        self.assertEqual(self.replace(register="return 1").returncode, 1)
        self.assertEqual(self.version(), "old")

    def test_signal_during_verification_restores_the_previous_copy(self):
        self.install_old()
        result = self.replace(verify="kill -TERM $$; sleep 1; return 0")
        self.assertEqual(result.returncode, 143)
        self.assertEqual(self.version(), "old")
        self.assertFalse(self.backup.exists())

    def test_first_install_never_leaves_an_unverified_copy(self):
        self.assertEqual(self.replace(verify="return 1").returncode, 1)
        self.assertIsNone(self.version())


class AppLockTests(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="lock-test-"))
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.lock = self.dir / "app.lock"

    def take(self, extra="", hold=0):
        script = f"source '{DEV}/app-lock.sh'; dict_app_lock; status=$?; echo status=$status; sleep {hold}"
        return subprocess.Popen(["bash", "-c", f"export DICT_TEST_APP_LOCK='{self.lock}'; unset DICT_APP_LOCK_FD; {extra} {script}"],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def status(self, proc):
        out, err = proc.communicate(timeout=60)
        return out.strip().splitlines()[0], err

    def test_free_lock_is_taken_and_ends_with_the_process(self):
        self.assertEqual(self.status(self.take())[0], "status=0")
        self.assertEqual(self.status(self.take())[0], "status=0")

    def test_a_holder_blocks_others_with_75(self):
        holder = self.take(hold=30)
        self.addCleanup(lambda: (holder.kill(), holder.wait()))
        self.assertEqual(holder.stdout.readline().strip(), "status=0")
        status, err = self.status(self.take())
        self.assertEqual(status, "status=75")
        self.assertIn("Another install or UI run", err)

    def test_two_simultaneous_contenders_get_one_lock(self):
        first, second = self.take(hold=2), self.take(hold=2)
        self.assertEqual(sorted([self.status(first)[0], self.status(second)[0]]), ["status=0", "status=75"])

    def test_a_foreign_descriptor_in_the_environment_does_not_bypass_the_lock(self):
        holder = self.take(hold=30)
        self.addCleanup(lambda: (holder.kill(), holder.wait()))
        holder.stdout.readline()
        other = self.dir / "other"
        status, _ = self.status(self.take(extra=f"exec 7>>'{other}'; export DICT_APP_LOCK_FD=7;"))
        self.assertEqual(status, "status=75")


class ContractTests(unittest.TestCase):
    def test_install_takes_the_lock_and_rolls_back_through_the_library(self):
        script = (DEV / "install-local.sh").read_text()
        self.assertIn("dict_app_lock || exit 75", script)
        self.assertNotIn("kill", script)
        self.assertIn("trap dict_app_replace_cleanup EXIT", script)
        self.assertIn('DICT_REPLACE_STAGING="$staging"', script)
        self.assertLess(script.index("/Applications/Dict Local AI.app' ]]"), script.index("\nquit_idle_app\n"))

    def test_build_bounds_codesign_and_reports_signing_failures_as_77(self):
        build = (ROOT / "scripts/build/build.sh").read_text()
        signing = build[build.index("[4/5] Signing"):build.index("[5/5] Verifying")]
        self.assertIn("alarm shift; exec @ARGV", signing)
        self.assertIn("DICT_CODESIGN_TIMEOUT", signing)
        self.assertNotIn("exit 1\n", signing)

    def test_every_ui_scenario_runs_an_isolated_copy(self):
        for name in ("ui-smoke-macos.sh", "ui-window-geometry-macos.sh", "ui-busy-notice-macos.sh",
                     "ui-history-audio-macos.sh", "ui-storage-settings-macos.sh", "ui-people-settings-macos.sh", "ui-speaker-links-macos.sh", "ui-history-sample-macos.sh",
                     "ui-clipboard-restore-macos.sh"):
            with self.subTest(name=name):
                script = (DEV / name).read_text()
                self.assertIn("source ./ui-data-dir-lib.sh", script)
                self.assertIn("\nui_start\n", script)
                self.assertNotIn('open "$APP"', script)

    def test_ui_scenarios_address_the_test_copy_by_pid_and_guard_keystrokes(self):
        for name in ("ui-data-dir-lib.sh", "ui-smoke-macos.sh", "ui-window-geometry-macos.sh",
                     "ui-busy-notice-macos.sh", "ui-clipboard-restore-macos.sh"):
            script = (DEV / name).read_text()
            with self.subTest(name=name):
                self.assertNotIn('tell process "Dict Local AI"', script)
                lines = script.splitlines()
                for index, line in enumerate(lines):
                    if " keystroke " in f" {line.strip()} " and not line.strip().startswith("--"):
                        self.assertIn("requireFront", lines[index - 1], f"{name}:{index + 1}")

    def test_clipboard_scenario_saves_the_whole_clipboard_and_restores_it_first(self):
        script = (DEV / "ui-clipboard-restore-macos.sh").read_text()
        self.assertNotIn("clipboard info", script)
        self.assertNotIn("pbpaste >", script)
        self.assertNotIn("UI_ROOT/clipboard", script)
        self.assertLess(script.index('tell application "TextEdit" to count documents'), script.index('snapshot save "$CLIPBOARD_DIR/saved"'))
        self.assertIn('diff -r "$CLIPBOARD_DIR/saved" "$CLIPBOARD_DIR/check"', script)
        hook = script[script.index("restore_environment() {"):]
        self.assertLess(hook.index("snapshot restore"), hook.index("close document"))
        self.assertLess(script.index("pgrep -xq TextEdit && TEXTEDIT_WAS_RUNNING=1"), script.index("count documents"))
        self.assertLess(hook.index("close document"), hook.index("then quit"))
        helper = (DEV / "clipboard-snapshot.js").read_text()
        self.assertIn("pasteboardItems", helper)
        self.assertIn("has no data", helper)

    def test_ui_start_registers_the_test_copy(self):
        lib = (DEV / "ui-data-dir-lib.sh").read_text()
        self.assertIn('echo "$UI_PID $UI_PID_ID" >> "$DICT_UI_PID_REGISTRY"', lib)
        stop = lib[lib.index("ui_stop_test_app() {"):lib.index("ui_cleanup() {")]
        self.assertLess(stop.index("if ui_is_test_copy; then"), stop.index('kill -TERM "$UI_PID"'))
        self.assertNotIn("to quit", stop)

    def test_ui_start_takes_the_app_lock(self):
        lib = (DEV / "ui-data-dir-lib.sh").read_text()
        start = lib[lib.index("ui_start() {"):]
        self.assertLess(start.index("dict_app_lock || exit 75"), start.index("ui_quit_regular_app"))


if __name__ == "__main__":
    unittest.main()
