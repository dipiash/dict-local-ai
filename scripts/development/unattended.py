#!/usr/bin/env python3
"""Unattended test runner: preflight, regular checks, build/install and safe UI checks with a report.

Commands:
  doctor [--suite all|unattended] [--live]   check machine readiness, change nothing
  run --suite all|unattended [--live]        run the suite and write a report
  report [--run DIR]                         print the last report and return its exit code

The runner never asks for a password, never edits TCC or Keychain settings and never
closes system dialogs. A check that waits for a dialog times out and is reported as BLOCKED.
"""
from __future__ import annotations

import argparse
import dataclasses
import fcntl
import datetime as dt
import json
import os
import platform
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Callable

ROOT = Path(__file__).resolve().parents[2]
HOME = Path.home()
BUNDLE_ID = "app.dictlocalai.desktop"
APP_PATH = HOME / "Applications/Dict Local AI.app"
PIN_FILE = HOME / ".config/dict-local-ai/signing-identity"
MODEL_RECEIPTS = HOME / "Library/Application Support/Dict Local AI/Models/receipts"
APP_LOG_DIR = HOME / "Library/Logs/Dict Local AI"
MIN_FREE_BYTES = 10 * 1024**3
CERT_WARNING_SECONDS = 14 * 24 * 3600

PASS, FAIL, BLOCKED, SKIPPED, UNVERIFIED = "PASS", "FAIL", "BLOCKED", "SKIPPED", "UNVERIFIED"
EXIT_OK, EXIT_FAIL, EXIT_BLOCKED, EXIT_BUSY = 0, 1, 3, 75
BLOCKING_EXIT_CODES = {
    69: "a required dependency is missing",
    75: "the app or the runner is busy",
    77: "code signing is not possible",
    78: "the machine configuration needs a manual fix",
}
GRACE_SECONDS = 15


def runner_root() -> Path:
    override = os.environ.get("DICT_RUNNER_DIR")
    if override:
        return Path(override)
    if sys.platform == "darwin":
        return APP_LOG_DIR / "unattended"
    return HOME / ".cache/dict-local-ai/unattended"


@dataclasses.dataclass
class Result:
    name: str
    status: str
    reason: str = ""
    required: bool = True
    duration: float = 0.0
    exit_code: int | None = None
    log: str | None = None




@dataclasses.dataclass
class Completed:
    code: int | None
    output: str
    cleanup: str = ""


def run_command(argv: list[str], timeout: float, log: Path | None = None, env: dict | None = None) -> Completed:
    """Run a command in its own process group; on timeout stop only that group."""
    out = open(log, "w") if log else tempfile.TemporaryFile("w+")
    try:
        try:
            proc = subprocess.Popen(argv, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=out,
                                    stderr=subprocess.STDOUT, start_new_session=True, text=True,
                                    env=env, pass_fds=LOCK_FDS)
        except OSError as error:
            out.write(f"{argv[0]}: {error}\n")
            out.flush()
            return Completed(127, f"{argv[0]}: {error}")
        CURRENT.append(proc)
        cleanup = ""
        try:
            code: int | None = proc.wait(timeout=timeout)
            if group_alive(proc.pid):
                cleanup = "stopped processes the stage left running" if stop_group(proc) else \
                    "processes the stage left running survived SIGKILL"
        except subprocess.TimeoutExpired:
            code = None
            cleanup = "stopped the stage's processes" if stop_group(proc) else \
                "some of the stage's processes survived SIGKILL"
        finally:
            CURRENT.remove(proc)
        out.flush()
        if log:
            text = log.read_text(errors="replace")
        else:
            out.seek(0)
            text = out.read()
        return Completed(code, text, cleanup)
    finally:
        out.close()


CURRENT: list[subprocess.Popen] = []
LOCK_FDS: tuple[int, ...] = ()


def process_stat(path: Path) -> tuple[str, int] | None:
    try:
        # The process name may contain spaces and parentheses.
        values = path.read_text().rsplit(")", 1)[1].split()
        return values[0], int(values[2])
    except (OSError, IndexError, ValueError):
        return None


def group_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    if sys.platform == "linux" and Path("/proc/self/stat").is_file():
        return any(
            process is not None and process[1] == pgid and process[0] not in {"Z", "X"}
            for process in map(process_stat, Path("/proc").glob("[0-9]*/stat"))
        )
    return True



def stop_group(proc: subprocess.Popen) -> bool:
    """Stop the whole group, not only its leader; True when nothing of it is left."""
    for sig, wait in ((signal.SIGTERM, GRACE_SECONDS), (signal.SIGKILL, 5)):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            pass
        deadline = time.monotonic() + wait
        while time.monotonic() < deadline:
            if proc.poll() is not None and not group_alive(proc.pid):
                return True
            time.sleep(0.1)
    return proc.poll() is not None and not group_alive(proc.pid)


def quick(argv: list[str], timeout: float = 30) -> Completed:
    return run_command(argv, timeout)



Check = Callable[[], "tuple[str, str]"]


def check_platform() -> tuple[str, str]:
    if sys.platform != "darwin":
        return BLOCKED, "macOS is required"
    if platform.machine() != "arm64":
        return BLOCKED, f"Apple Silicon is required, found {platform.machine()}"
    return PASS, f"macOS {platform.mac_ver()[0]} arm64"


def check_xcode() -> tuple[str, str]:
    selected = quick(["xcode-select", "-p"])
    if selected.code != 0:
        return BLOCKED, "Xcode is not selected: install Xcode and run xcode-select once"
    developer = Path(selected.output.strip())
    agent = developer / "Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest"
    if not agent.exists():
        return BLOCKED, "xctest is missing: Command Line Tools alone cannot run the Swift tests, install full Xcode"
    license_check = quick(["xcodebuild", "-license", "check"], timeout=60)
    if license_check.code is None:
        return BLOCKED, "xcodebuild -license check timed out"
    if license_check.code != 0:
        return BLOCKED, "the Xcode license is not accepted: accept it once by hand with xcodebuild -license"
    return PASS, str(developer)


def check_tools() -> tuple[str, str]:
    missing = [tool for tool in ("brew", "task", "swiftlint", "shellcheck", "git") if shutil.which(tool) is None]
    if quick(["xcrun", "--find", "swift-format"]).code != 0:
        missing.append("swift-format")
    if missing:
        return BLOCKED, f"missing tools: {', '.join(missing)}; run task setup once"
    return PASS, "brew, task, swiftlint, shellcheck, swift-format, git"


def check_disk() -> tuple[str, str]:
    free = shutil.disk_usage(ROOT).free
    gib = free / 1024**3
    if free < MIN_FREE_BYTES:
        return BLOCKED, f"{gib:.1f} GiB free, at least {MIN_FREE_BYTES // 1024**3} GiB is needed"
    return PASS, f"{gib:.1f} GiB free"


def check_workdir() -> tuple[str, str]:
    build = ROOT / ".build"
    try:
        build.mkdir(exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=build, prefix="runner-probe-"):
            pass
    except OSError as error:
        return BLOCKED, f"the checkout is not writable: {error.strerror}"
    return PASS, "the checkout and .build are writable"


def check_models() -> tuple[str, str]:
    problems = []
    for name in ("ultra", "nemotron"):
        try:
            receipt = json.loads((MODEL_RECEIPTS / f"{name}.json").read_text())
            directory = Path(receipt["localPath"])
            files = list(receipt["sha256"])
        except (OSError, ValueError, KeyError, TypeError):
            problems.append(f"{name}: no readable receipt")
            continue
        if not files or not all((directory / item).is_file() for item in files):
            problems.append(f"{name}: files listed in the receipt are missing")
    if problems:
        return BLOCKED, "; ".join(problems) + "; install the models once in Settings"
    return PASS, "receipts are readable and every listed model file exists; hashes are checked by the app"


def pinned_identity() -> str | None:
    try:
        value = PIN_FILE.read_text().splitlines()[0].strip()
    except (OSError, IndexError):
        return None
    return value or None


def certificate_end(identity: str) -> tuple[str, str] | None:
    """Return (status, reason) for the certificate expiry, or None if it can't be read."""
    listing = quick(["/usr/bin/security", "find-certificate", "-a", "-Z", "-p"])
    if listing.code != 0:
        return None
    pem = None
    for block in listing.output.split("SHA-1 hash: ")[1:]:
        digest, _, rest = block.partition("\n")
        if digest.strip().upper() == identity.upper():
            match = re.search(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", rest, re.S)
            pem = match.group(0) if match else None
            break
    if pem is None:
        return None
    with tempfile.NamedTemporaryFile("w", suffix=".pem") as handle:
        handle.write(pem)
        handle.flush()
        end = quick(["/usr/bin/openssl", "x509", "-noout", "-enddate", "-in", handle.name])
        soon = quick(["/usr/bin/openssl", "x509", "-noout", "-checkend", str(CERT_WARNING_SECONDS), "-in", handle.name])
        now = quick(["/usr/bin/openssl", "x509", "-noout", "-checkend", "0", "-in", handle.name])
    date = end.output.strip().removeprefix("notAfter=")
    if now.code != 0:
        return BLOCKED, f"the signing certificate expired on {date}"
    if soon.code != 0:
        return PASS, f"the signing certificate expires soon: {date}"
    return PASS, f"valid until {date}"


def write_probe_bundle(directory: Path) -> Path:
    app = directory / "SigningProbe.app"
    macos = app / "Contents/MacOS"
    macos.mkdir(parents=True)
    shutil.copyfile("/usr/bin/true", macos / "probe")
    (macos / "probe").chmod(0o755)
    info = {"CFBundleIdentifier": "app.dictlocalai.signing-probe", "CFBundleExecutable": "probe",
            "CFBundlePackageType": "APPL", "CFBundleName": "SigningProbe"}
    with open(app / "Contents/Info.plist", "wb") as handle:
        plistlib.dump(info, handle)
    return app


def check_signing() -> tuple[str, str]:
    identity = pinned_identity()
    if identity is None:
        return BLOCKED, "no pinned signing identity: run task signing:setup and task install once by hand"
    listing = quick(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"])
    if listing.code is None:
        return BLOCKED, "security find-identity timed out"
    if identity not in listing.output:
        return BLOCKED, (f"pinned identity {identity} is not a valid code signing identity: "
                         "check the private key, trust and expiry in Keychain Access")
    expiry = certificate_end(identity)
    if expiry is not None and expiry[0] != PASS:
        return expiry
    with tempfile.TemporaryDirectory(prefix="dict-sign-probe-") as work:
        app = write_probe_bundle(Path(work))
        signed = run_command(["/usr/bin/codesign", "--force", "--timestamp=none", "--sign", identity, str(app)],
                             timeout=60)
        if signed.code is None:
            return BLOCKED, ("codesign waited for Keychain approval: run task install once in a GUI session and "
                             "choose Always Allow for /usr/bin/codesign")
        if signed.code != 0:
            if "errSecInternalComponent" in signed.output or "User interaction is not allowed" in signed.output:
                return BLOCKED, "the login keychain is locked or the key is not available to codesign in this session"
            return BLOCKED, f"codesign could not sign a probe bundle (exit {signed.code}); run task install by hand"
        verify = quick(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)])
        requirement = quick(["/usr/bin/codesign", "-d", "-r-", str(app)])
        if verify.code != 0:
            return BLOCKED, "the probe signature does not verify"
        if "cdhash " in requirement.output or "designated =>" not in requirement.output:
            return BLOCKED, "the probe signature has no stable designated requirement"
    reason = f"pinned identity {identity[:8]}… signs a probe bundle"
    if expiry is not None:
        reason += f"; {expiry[1]}"
    return PASS, reason


def console_sessions() -> list[dict]:
    raw = run_command(["/usr/sbin/ioreg", "-n", "Root", "-d1", "-a"], 30)
    if raw.code != 0:
        return []
    try:
        root = plistlib.loads(raw.output.encode())
    except Exception:  # noqa: BLE001 - unreadable output means no session data
        return []
    if isinstance(root, list):
        root = root[0] if root else {}
    return list(root.get("IOConsoleUsers", []))


def check_gui() -> tuple[str, str]:
    user = os.environ.get("USER") or HOME.name
    sessions = [s for s in console_sessions() if s.get("kCGSSessionUserNameKey") == user]
    active = [s for s in sessions if s.get("kCGSSessionOnConsoleKey")]
    if not active:
        return BLOCKED, f"no GUI session of {user} on the console: log in on the test Mac"
    if any(s.get("CGSSessionScreenIsLocked") for s in active):
        return BLOCKED, "the screen is locked: UI checks need an unlocked session"
    return PASS, f"{user} is logged in on the console and the screen is unlocked"


def check_accessibility() -> tuple[str, str]:
    script = 'tell application "System Events" to count UI elements of process "Dock"'
    probe = quick(["/usr/bin/osascript", "-e", script], timeout=20)
    if probe.code is None:
        return BLOCKED, "osascript waited for a permission dialog: grant Automation and Accessibility to the runner once"
    if probe.code != 0:
        if "-1743" in probe.output:
            return BLOCKED, "Automation of System Events is not allowed for the runner's terminal"
        if "-25211" in probe.output or "-1719" in probe.output or "assistive" in probe.output:
            return BLOCKED, "Accessibility is not granted to the runner's terminal"
        return BLOCKED, f"System Events is not scriptable (osascript exit {probe.code})"
    return PASS, "the runner's terminal can drive System Events"


def running_app_pids() -> set[int]:
    found = quick(["/usr/bin/pgrep", "-x", "DictLocalAI"])
    return {int(pid) for pid in found.output.split()} if found.code == 0 else set()


def process_identity(pid: int) -> str | None:
    """Start time and binary of a process; a reused pid has another start time."""
    found = quick(["/bin/ps", "-o", "lstart=,comm=", "-p", str(pid)])
    return " ".join(found.output.split()) or None if found.code == 0 else None


def is_installed_app(pid: int, identity: str | None = None) -> bool:
    """True when the pid still runs the installed app binary and, if given, is the same process as registered."""
    current = process_identity(pid)
    if current is None or not current.endswith(str(APP_PATH / "Contents/MacOS/DictLocalAI")):
        return False
    return identity is None or current == identity


def stop_pid(pid: int, identity: str | None = None) -> bool:
    """Stop one test copy; True when it is gone."""
    identity = identity or process_identity(pid)
    for sig, wait in ((signal.SIGTERM, 10), (signal.SIGKILL, 5)):
        if not pid_alive(pid):
            return True
        if not is_installed_app(pid, identity):
            return True
        os.kill(pid, sig)
        deadline = time.monotonic() + wait
        while time.monotonic() < deadline:
            if not pid_alive(pid):
                return True
            time.sleep(0.2)
    return not pid_alive(pid)


def new_registry() -> Path:
    handle, name = tempfile.mkstemp(prefix="dict-ui-pids-")
    os.close(handle)
    return Path(name)


def stop_registered_copies(registry: Path) -> list[str]:
    """Stop the test copies whose pids the UI scripts registered (ui_start writes UI_PID here)."""
    entries: dict[int, str | None] = {}
    try:
        for line in registry.read_text().splitlines():
            pid, _, identity = line.strip().partition(" ")
            if pid.isdigit():
                entries[int(pid)] = " ".join(identity.split()) or None
    except OSError:
        return []
    alive = [pid for pid in sorted(entries) if pid_alive(pid) and is_installed_app(pid, entries[pid])]
    survived = [pid for pid in alive if not stop_pid(pid, entries[pid])]
    notes = []
    if alive:
        notes.append(f"stopped {len(alive) - len(survived)} test copies of the app the stage left running")
    if survived:
        notes.append(f"{len(survived)} test copies survived SIGKILL")
    return notes


def fresh_app_permissions(wait: float = 30) -> tuple[str | None, bool]:
    """Start the installed app on throw-away data; return its permissions line and whether it was stopped."""
    root = Path(tempfile.mkdtemp(prefix="dict-ui-", dir=os.environ.get("TMPDIR", "/tmp")))
    data, logs = root / "data", root / "ui-test-logs"
    data.mkdir()
    logs.mkdir()
    line = None
    try:
        quick(["/usr/bin/open", "-n", "-g", "-a", str(APP_PATH), "--env", f"DICT_DATA_DIR={data}",
               "--env", f"DICT_LOG_DIR={logs}"])
        deadline = time.monotonic() + wait
        while line is None and time.monotonic() < deadline:
            for log in logs.glob("session-*.log"):
                lines = [item for item in log.read_text(errors="replace").splitlines() if "[permissions]" in item]
                if lines:
                    line = lines[-1]
            if line is None:
                time.sleep(0.5)
    finally:
        stopped = True
        for log in logs.glob("session-*-*.log"):
            pid = log.stem.rsplit("-", 1)[-1]
            if pid.isdigit():
                stopped = stop_pid(int(pid)) and stopped
        shutil.rmtree(root, ignore_errors=True)
    return line, stopped


def check_app_permissions() -> tuple[str, str]:
    if not APP_PATH.is_dir():
        return BLOCKED, "the app is not installed"
    if running_app_pids():
        return BLOCKED, "the app is running; quit it so a fresh test copy can report its permissions"
    line, stopped = fresh_app_permissions()
    if not stopped:
        return FAIL, "the test copy started for the probe did not stop"
    if line is None:
        return BLOCKED, "the installed app did not report its permissions in 30 s"
    fields = dict(re.findall(r"(\w+)=(\S+)", line))
    if fields.get("mic") != "3":
        return BLOCKED, f"the installed app has no Microphone access (mic={fields.get('mic')})"
    if fields.get("ax") != "true":
        return BLOCKED, "the installed app has no Accessibility access"
    return PASS, "the installed app reported Microphone and Accessibility access just now"


def check_system_audio() -> tuple[str, str]:
    return UNVERIFIED, "System Audio Recording has no query API; the live meeting scenario is the functional check"




@dataclasses.dataclass
class Step:
    name: str
    check: Check | None = None
    command: list[str] | None = None
    timeout: float = 60
    required: bool = True
    needs: tuple[str, ...] = ()
    skip_reason: str | None = None
    unverified_reason: str | None = None
    drives_app: bool = False
    mounts_test_images: bool = False


def plan(suite: str, live: bool) -> list[Step]:
    base = ("preflight:platform", "preflight:xcode", "preflight:tools", "preflight:workdir")
    steps = [
        Step("preflight:platform", check_platform),
        Step("preflight:xcode", check_xcode, needs=("preflight:platform",)),
        Step("preflight:tools", check_tools, needs=("preflight:platform",)),
        Step("preflight:disk", check_disk),
        Step("preflight:workdir", check_workdir),
    ]
    if suite == "unattended":
        steps += [
            Step("preflight:signing", check_signing, needs=("preflight:platform",)),
            Step("preflight:gui", check_gui, needs=("preflight:platform",)),
            Step("preflight:accessibility", check_accessibility, needs=("preflight:gui",)),
            Step("preflight:models", check_models, required=live),
        ]
    steps += [
        Step("lint", command=["task", "lint"], timeout=1200, needs=base),
        Step("test", command=["task", "test"], timeout=3600, needs=base, mounts_test_images=True),
    ]
    if suite == "unattended":
        install_needs = (*base, "preflight:disk", "preflight:signing", "lint", "test")
        steps += [
            Step("install", command=["bash", "scripts/development/install-local.sh", "--unattended"],
                 timeout=2400, needs=install_needs),
            Step("ui:gui", check_gui, needs=("install",)),
            Step("ui:accessibility", check_accessibility, needs=("ui:gui",)),
            Step("ui", command=["task", "test:ui"], timeout=1200, needs=("ui:accessibility",), drives_app=True),
        ]
        if live:
            steps += [
                Step("live:gui", check_gui, needs=("ui",)),
                Step("live:accessibility", check_accessibility, needs=("live:gui",)),
                Step("live:app-permissions", check_app_permissions, needs=("live:accessibility",)),
                Step("live:system-audio", check_system_audio, required=False),
                Step("ui-live", command=["task", "test:ui:live"], timeout=1200,
                     needs=("ui", "preflight:models", "live:app-permissions"), drives_app=True),
            ]
        else:
            steps.append(Step("ui-live", required=False,
                              skip_reason="opt-in: run with --live on a prepared test Mac without a real meeting"))
        steps.append(Step("hardware", required=False,
                          unverified_reason="physical Fn key, Bluetooth switching and real meeting audio need a person"))
    return steps


def blocked_by(step: Step, results: dict[str, Result]) -> Result | None:
    for need in step.needs:
        dependency = results.get(need)
        if dependency is None or dependency.status == PASS:
            continue
        status = BLOCKED if dependency.status in (BLOCKED, UNVERIFIED) else SKIPPED
        return Result(step.name, status, f"not run: {need} is {dependency.status}", step.required)
    return None


def clean_test_root(root: Path) -> list[str]:
    """Detach the disk images mounted from inside `root`, then delete `root`.

    Images outside the root (for example from a parallel swift test) are never touched.
    A note starting with "FAIL:" must fail the stage: an unreadable inventory or an image that stays.
    """
    info = quick(["hdiutil", "info", "-plist"], timeout=30)
    try:
        if info.code != 0:
            raise ValueError(f"exit {info.code}")
        images = plistlib.loads(info.output.encode()).get("images", [])
    except Exception as error:  # noqa: BLE001 - any unreadable answer means we cannot prove a clean state
        return [f"FAIL: could not list disk images ({type(error).__name__}); test images may be left"]
    base = os.path.realpath(root)
    notes: list[str] = []
    for image in images:
        path = os.path.realpath(str(image.get("image-path", "")))
        if not path.startswith(base + os.sep):
            continue
        devices = [e["dev-entry"] for e in image.get("system-entities", []) if "dev-entry" in e]
        done = quick(["hdiutil", "detach", min(devices, key=len), "-force"], timeout=60) if devices else None
        if done is not None and done.code == 0:
            notes.append("FAIL: a test disk image was left mounted and was detached")
        else:
            notes.append("FAIL: a test disk image is still mounted: detach it by hand")
    if not any("still mounted" in note for note in notes):
        shutil.rmtree(root, ignore_errors=True)
    return notes


def execute(step: Step, results: dict[str, Result], logs: Path | None) -> Result:
    if step.skip_reason:
        return Result(step.name, SKIPPED, step.skip_reason, step.required)
    if step.unverified_reason:
        return Result(step.name, UNVERIFIED, step.unverified_reason, step.required)
    dependency = blocked_by(step, results)
    if dependency:
        return dependency
    started = time.monotonic()
    if step.check is not None:
        try:
            status, reason = step.check()
        except Exception as error:  # noqa: BLE001 - a broken check must not hide the rest
            status, reason = FAIL, f"check crashed: {error!r}"
        return Result(step.name, status, reason, step.required, round(time.monotonic() - started, 2))
    log = logs / f"{step.name.replace(':', '-')}.log" if logs else None
    registry = new_registry() if step.drives_app else None
    test_root = Path(tempfile.mkdtemp(prefix="dict-test-root-")) if step.mounts_test_images else None
    env = None
    if registry or test_root:
        env = {**os.environ}
        if registry:
            env["DICT_UI_PID_REGISTRY"] = str(registry)
        if test_root:
            env["DICT_TEST_ROOT"] = str(test_root)
    copies: list[str] = []
    images: list[str] = []
    try:
        done = run_command(step.command, step.timeout, log, env)
    finally:
        if test_root:
            images = clean_test_root(test_root)
        if registry:
            copies = stop_registered_copies(registry)
            registry.unlink(missing_ok=True)
    notes = [done.cleanup] if done.cleanup else []
    notes += copies
    notes += images
    duration = round(time.monotonic() - started, 2)
    log_path = str(log) if log else None
    if done.code is None:
        status, reason = FAIL, f"timeout after {int(step.timeout)} s"
    elif done.code == 0:
        status, reason = PASS, ""
    elif done.code in BLOCKING_EXIT_CODES:
        status, reason = BLOCKED, f"exit {done.code}: {BLOCKING_EXIT_CODES[done.code]}; see the stage log"
    else:
        status, reason = FAIL, f"exit {done.code}; see the stage log"
    if any("survived" in note or note.startswith("FAIL:") for note in notes):
        status = FAIL
    reason = "; ".join(part for part in (reason, *notes) if part)
    return Result(step.name, status, reason, step.required, duration, done.code, log_path)


def run_plan(steps: list[Step], logs: Path | None, on_result: Callable[[Result], None] = lambda r: None) -> list[Result]:
    results: dict[str, Result] = {}
    for step in steps:
        result = execute(step, results, logs)
        results[step.name] = result
        on_result(result)
    return list(results.values())


def overall_exit(results: list[Result]) -> int:
    if any(r.status == FAIL for r in results):
        return EXIT_FAIL
    if any(r.required and r.status != PASS for r in results):
        return EXIT_BLOCKED
    return EXIT_OK




def environment() -> dict:
    head = quick(["git", "rev-parse", "HEAD"]).output.strip()
    dirty = quick(["git", "status", "--porcelain"]).output.splitlines()
    swift = quick(["swift", "--version"], timeout=60).output.strip().splitlines()
    xcode = quick(["xcodebuild", "-version"], timeout=60).output.strip().splitlines()
    return {
        "head": head or None,
        "changed_files": len(dirty),
        "os": f"macOS {platform.mac_ver()[0]}" if sys.platform == "darwin" else platform.platform(),
        "arch": platform.machine(),
        "python": platform.python_version(),
        "swift": swift[0] if swift else None,
        "xcode": " ".join(xcode[:2]) if xcode else None,
    }


def render_text(report: dict) -> str:
    env = report["environment"]
    lines = [
        f"Dict Local AI unattended run: {report['result']} (exit {report['exit_code']})",
        f"Suite: {report['suite']}{' + live' if report['live'] else ''}",
        f"HEAD: {env.get('head')} ({env.get('changed_files')} changed files)",
        f"Environment: {env.get('os')} {env.get('arch')}; {env.get('xcode')}; {env.get('swift')}",
        f"Started: {report['started']}  Duration: {report['duration']} s",
        f"Diagnostics: {report['diagnostics']}",
        "",
    ]
    width = max((len(r["name"]) for r in report["stages"]), default=10)
    for stage in report["stages"]:
        flag = "" if stage["required"] else " (optional)"
        duration = f"{stage['duration']:>8.1f}s" if stage["duration"] else " " * 9
        lines.append(f"{stage['status']:<10} {stage['name']:<{width}} {duration}  {stage['reason']}{flag}".rstrip())
    return "\n".join(lines) + "\n"


def write_report(run_dir: Path, report: dict) -> None:
    (run_dir / "report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    (run_dir / "report.txt").write_text(render_text(report))
    latest = run_dir.parent / "latest"
    temp = run_dir.parent / f".latest.{os.getpid()}"
    if temp.is_symlink():
        temp.unlink()
    temp.symlink_to(run_dir.name)
    os.replace(temp, latest)


def result_word(code: int) -> str:
    return {EXIT_OK: PASS, EXIT_FAIL: FAIL}.get(code, BLOCKED)




def app_lock_path() -> Path:
    return Path(os.environ.get("DICT_TEST_APP_LOCK") or HOME / "Library/Caches/dict-local-ai/app.lock")


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    if sys.platform == "linux" and (state := process_stat(Path(f"/proc/{pid}/stat"))):
        return state[0] not in {"Z", "X"}
    return True


def acquire_app_lock() -> int | None:
    """Take the kernel lock; the fd is passed to stages, whose app-lock.sh then locks the same description."""
    global LOCK_FDS
    path = app_lock_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    os.set_inheritable(fd, True)
    os.environ["DICT_APP_LOCK_FD"] = str(fd)
    LOCK_FDS = (fd,)
    return fd


def release_app_lock(fd: int) -> None:
    global LOCK_FDS
    LOCK_FDS = ()
    os.environ.pop("DICT_APP_LOCK_FD", None)
    os.close(fd)


def keep_awake() -> subprocess.Popen | None:
    if not Path("/usr/bin/caffeinate").exists():
        return None
    return subprocess.Popen(["/usr/bin/caffeinate", "-dims", "-w", str(os.getpid())],
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def print_result(result: Result) -> None:
    print(f"{result.status:<10} {result.name}  {result.reason}".rstrip(), flush=True)


def command_doctor(args) -> int:
    steps = []
    for step in plan(args.suite, args.live):
        if step.check is None or step.name.startswith("ui:") or step.name in ("live:gui", "live:accessibility"):
            continue
        if step.name == "live:app-permissions":
            step = dataclasses.replace(step, needs=("preflight:gui", "preflight:accessibility"))
        steps.append(step)
    lock = None
    if args.live:
        lock = acquire_app_lock()
        if lock is None:
            print("BLOCKED    doctor  another install or UI run uses the installed app; try again later")
            return EXIT_BLOCKED
    try:
        results = run_plan(steps, None, print_result)
    finally:
        if lock is not None:
            release_app_lock(lock)
    code = overall_exit(results)
    print(f"\nReady for suite '{args.suite}'." if code == EXIT_OK else
          f"\nNot ready for suite '{args.suite}': fix the items above that are not PASS.")
    return code


def command_run(args) -> int:
    root = runner_root()
    root.mkdir(parents=True, exist_ok=True)
    lock = acquire_app_lock()
    if lock is None:
        print("Another run uses the installed app (see the app lock); not starting.", file=sys.stderr)
        return EXIT_BUSY
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    run_dir = Path(tempfile.mkdtemp(prefix=f"{stamp}-", dir=root))
    logs = run_dir / "logs"
    logs.mkdir()
    awake = keep_awake()
    started_at = time.monotonic()
    report = {"format": 1, "suite": args.suite, "live": args.live,
              "started": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
              "diagnostics": str(run_dir), "environment": environment(), "stages": []}

    def interrupted(signum, _frame):
        for proc in list(CURRENT):
            stop_group(proc)
        raise KeyboardInterrupt(signal.Signals(signum).name)

    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, interrupted)
    results: list[Result] = []

    def collect(result: Result) -> None:
        results.append(result)
        print_result(result)

    try:
        run_plan(plan(args.suite, args.live), logs, collect)
        code = overall_exit(results)
    except KeyboardInterrupt as stop:
        results.append(Result("runner", FAIL, f"interrupted by {stop.args[0] if stop.args else 'SIGINT'}"))
        code = EXIT_FAIL
    finally:
        if awake:
            awake.terminate()
    report.update(stages=[dataclasses.asdict(r) for r in results], exit_code=code, result=result_word(code),
                  duration=round(time.monotonic() - started_at, 1))
    write_report(run_dir, report)
    print(f"\n{report['result']} (exit {code}). Report: {run_dir / 'report.txt'}")
    release_app_lock(lock)
    return code


def command_report(args) -> int:
    run_dir = Path(args.run) if args.run else runner_root() / "latest"
    path = run_dir / "report.json"
    if not path.is_file():
        print(f"No report found at {path}. Run task test:unattended or task test:all first.", file=sys.stderr)
        return 2
    report = json.loads(path.read_text())
    sys.stdout.write(render_text(report))
    return int(report["exit_code"])


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("doctor", "run"):
        item = sub.add_parser(name)
        item.add_argument("--suite", choices=("all", "unattended"), default="unattended" if name == "doctor" else None,
                          required=name == "run")
        item.add_argument("--live", action="store_true", help="also run live UI scenarios (opt-in)")
    report = sub.add_parser("report")
    report.add_argument("--run", help="run folder; the last run by default")
    args = parser.parse_args(argv)
    if getattr(args, "live", False) and args.suite != "unattended":
        parser.error("--live needs --suite unattended")
    return {"doctor": command_doctor, "run": command_run, "report": command_report}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
