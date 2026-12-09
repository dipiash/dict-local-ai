# Testing

Run `task check` on an Apple Silicon Mac. `DictCoreTests` covers transcript and recognition rules. `DictApplicationTests` covers dictation delivery, file and meeting workflows, and model setup. `DictStorageTests` exercises the SQLite adapter. `DictMacTests` covers native API contracts and adapters; Python tests guard packaging, paths and source-level layout contracts. On Linux the manifest excludes the macOS executable and native tests. Optional DER evaluation tests require `pyannote.metrics`; record any skips.

| Command                  | Included checks                                                                                        |
| ------------------------ | ------------------------------------------------------------------------------------------------------ |
| `task test:contracts`    | System audio contract, UI tokens and Python tests in `scripts/tests` and the evaluation quality suite. |
| `task test`              | `test:contracts`, then compilation and execution of all four Swift test suites.                        |
| `task check`             | `lint`, then `test`. Debug compilation is already included in `test`.                                  |
| `task test:ui`           | Safe UI checks of the installed app: smoke, geometry, history audio, storage.                          |
| `task test:ui:live`      | Live UI scenarios: `ui:busy-notice` (real meeting), `ui:clipboard-restore`.                            |
| `task test:localization` | Build a DMG and check language selection and localized resources at runtime.                           |
| `task test:all`          | `lint` and `test` with stage timeouts and a report; no GUI, no install.                                |
| `task test:unattended`   | Preflight, `lint`, `test`, unattended install, `test:ui`; `-- --live` adds live.                       |

Stages run sequentially and stop on failure. Individual tests can be skipped
when optional requirements are unavailable; check the reported skip count.
`test` and `check` do not run the desktop UI or localization DMG scenarios, build
a release app, or evaluate recognition quality on real recordings. Run the
applicable scenarios below before release.

## Test levels

- **Unit tests** check pure logic without files, threads or the system. Most of `DictCoreTests` (transcript and recognition rules) and `DictApplicationTests` (workflows with fake adapters) are unit tests.
- **Integration tests** use real parts: `DictStorageTests` run against a real SQLite database, and some `DictApplicationTests` and `DictMacTests` use audio files, threads and native adapters. `DictMacTests` also holds the checks for the macOS adapters.
- Execute both test levels with `task check`. `scripts/development/test.sh` points `DICT_LOG_DIR` and `DICT_DATA_DIR` at temporary directories, to prevent tests from writing to the installed app’s history database or live logs. Every test class in `DictMacTests` inherits `IsolatedTestCase`: before the first service starts, `TestBootstrap` creates temp data and log folders and sets `DICT_DATA_DIR` and `DICT_LOG_DIR` (child processes inherit them). If these variables already point at the installed app's folder or a subfolder, also through a symlink, the test run aborts before opening those paths. Application code does not contain test-specific path switching. `task test:all` gives the `test` stage its own `DICT_TEST_ROOT`; the fault tests mount their disk images only inside it, and the runner detaches what is left there and fails the stage if it cannot. Failure-injection tests (`StorageFaultTests`, `AudioFaultTests`, `ProcessKillTests`) use a 3 MB disk image under the temp folder for "no space" and kill a child test process; the actual system disk is never filled.
- **Hotkey concurrency.** The regular suite checks event order, Escape handling and tap shutdown. Run `task test:shortcut-concurrency` on Apple Silicon to repeat these tests with Thread Sanitizer. The macOS CI job runs both modes.

- **Contracts.** `task test:contracts` runs the Python tests in `scripts/tests`: packaging, paths, UI tokens and source-level layout rules.
- **Localization.** `task test:localization` builds a DMG and checks language selection and localized resources at runtime.
- **UI checks** require Accessibility permission for the executing terminal. `task test:ui` is safe: `ui:smoke` checks navigation, `ui:geometry` checks window size, `ui:history-audio` checks listening in History (Listen and Stop button, segment play buttons, with facts taken from the log) and `ui:storage-settings` checks Settings > Storage (audio size, "Delete all audio", the "Save audio" switch, the logs button) and `ui:speaker-links` checks the manual link of a speaker to a person in History (create a profile from the link, "Not this person", link again, remove; the record text, times and typed names stay the same) and `ui:people-settings` checks Settings > People (the `People/` folder appears only with the first profile, add, switch off, rename, "Add my profile", delete and merge with linked records, the count shown in the dialog, the "remove the name" switch). Every UI scenario, including the live ones, runs a separate copy of the installed app on a throw-away data folder: it sets `DICT_DATA_DIR` and `DICT_LOG_DIR` to a `dict-ui-*` temp folder and seed one record with a short synthetic voice (`--add-history-fixture`, development only). Your history, audio and settings are not touched. The scripts refuse to run if a recording or meeting is in progress, close the regular app, and open it again at the end. They need an installed build that supports `DICT_DATA_DIR`. Scenarios using voice profiles seed verified models into the temporary data folder. Only one install or UI scenario runs at a time: they share a lock file in `~/Library/Caches/dict-local-ai/` and stop with exit code 75 while another one holds it. `task test:ui:live` starts a real meeting in the test copy, moves windows and presses menu items, and `ui:clipboard-restore` dictates into a TextEdit document and checks that the app puts the clipboard back after a paste (the test saves your whole clipboard with every type, uses its own text and gives your clipboard back at the end; it uses the microphone and speaks through the speakers; for the run it turns the sound on and sets the volume to 50 if it is under 30, then sets both back; a TextEdit it started is quit at the end). Run it only when you are away from the computer and no real meeting is running. Neither task can check Fn-key behavior: a synthetic Fn event does not reach the app.
- **Kept test data.** If a `ui:*` scenario fails, its `dict-ui-*` temp folder stays and the logs of the test copy are copied to `~/Library/Logs/Dict Local AI/ui-tests/<scenario>-<time>/` (the path is the last line printed); `UI_KEEP=1` keeps the folder after a pass too. Only `dict-ui-*` folders in the temp area are ever deleted.
- **Manual checks in History** (the AX automation could not drive them reliably): dragging the slider with the mouse and setting its value (`play_seek source=slider` in the log; setting the slider value through accessibility does not seek). `ui:history-audio` covers the rest on a one-minute synthetic track. It makes one slider step through accessibility, then a real mouse click on the slider and the right and left arrows. Each arrow reads the slider value and a monotonic clock in one process around the key and subtracts the normal run of the track, so only a jump of about one step counts; a measurement longer than 1.5 s fails. It also types in a segment while the sound plays (the sound must not stop, arrows stay in the field), leaves the field by a click (the edit must stay) and checks that the arrows seek again. System Events `click at` makes no NSEvent, so real input comes from `scripts/development/ui-event.js`. A key goes to the test copy only (`CGEventPostToPid`) and the script checks the focused element in the same process before it sends. The window server may drop a mouse event addressed to a process ID, so a click goes to the pointer position. The script checks right before the button goes down and again before it goes up that the test copy is in front and that the element under the point is the playback slider, and a failed check sends nothing. A race remains between the last check and the event, so the click scenario needs a GUI session where nobody works at the same time. `scripts/tests/test_ui_event.py` proves with a dry run that a failed check sends nothing. The slider is found by role and description, because its identifier is taken over by the toolbar around it. The scripts stop with "Test window is not active" if the test copy loses focus; do not switch windows while `task test:ui` runs.
- **Manual only.** Check on a live meeting: hold-to-talk and hands-free shortcuts with the real Fn key, Bluetooth headset switching, and meeting sound (system audio and microphone).

## Unattended runs

`scripts/development/unattended.py` runs the existing tasks without a person at the
Mac and writes a report. It never asks for a password, never edits TCC or Keychain
settings and never closes a system dialog: a step that would wait for one times out
and is reported as `BLOCKED`.

| Command                          | What it does                                                                                     |
| -------------------------------- | ------------------------------------------------------------------------------------------------ |
| `task setup:doctor`              | Read-only readiness check for the unattended suite (`-- --live` also checks the live scenarios). |
| `task test:all`                  | `task lint` and `task test` with timeouts and a report.                                          |
| `task test:unattended`           | Preflight, `lint`, `test`, `install-local.sh --unattended`, `task test:ui`, report.              |
| `task test:unattended -- --live` | The same plus `task test:ui:live`. Only on a prepared test Mac with no real meeting.             |
| `task test:report`               | Print the last report and return its exit code; nothing runs.                                    |

Each stage gets one status: `PASS`, `FAIL`, `BLOCKED` (the environment is not
ready: a missing tool, a locked screen, no signing access, a busy app), `SKIPPED`
(opt-in not requested or a previous stage failed) or `UNVERIFIED` (needs a person:
the physical Fn key, Bluetooth switching, real meeting audio). The exit code is `0`
when every required stage passes, `1` on any `FAIL`, `3` when a required stage is
`BLOCKED`, and `75` when another run holds the app lock. `task` itself reports
any failure as `201`; run `python3 scripts/development/unattended.py run --suite …`
or `task test:report` to get the exact code. Reports go to
`~/Library/Logs/Dict Local AI/unattended/<run>/` (`report.json`, `report.txt` and a
log per stage); `latest` points to the last run. Set `DICT_RUNNER_DIR` to use
another folder. Reports hold the HEAD, tool versions, statuses and durations, and
no file names, clipboard, audio or transcript text.

The runner keeps the Mac awake with `caffeinate` while it runs and does not change
screen lock settings. Each stage runs in its own process group. On timeout, and
when a stage leaves processes behind, the runner stops that whole group (the UI
scripts get 15 s to clean up their temp folder) and then stops app copies the UI
stage started on temp data; the regular app is not touched. The report says what
was stopped. Before the UI stages the runner checks the GUI session and
Accessibility again, because the build takes long. With `--live` it also starts
the installed app on temp data to read its current Microphone and Accessibility
grants; System Audio Recording has no query API and stays `UNVERIFIED`. Stage
reasons in the report are fixed texts; command output stays in the stage logs. The
install stage closes the installed app only when its log shows no recording or
meeting, keeps the stable signature and designated requirement checks and the
rollback of `install-local.sh`, and does not open the app at the end. UI scenarios
use the same `dict-ui-*` temp data folders as `task test:ui`; models are read from
the normal place and never downloaded by the runner.

### One-time preparation of a test Mac

Do these steps once, by hand, in the GUI session of the test account. They are not
repeated by the runner.

1. Install full Xcode, accept its license, and run `task setup`.
2. Run `task signing:setup`, then `task install`. When macOS asks whether
   `codesign` may use the key "Dict Local AI Local Signing", enter the login
   password and choose **Always Allow**. This allows only `/usr/bin/codesign`;
   do not allow all applications.
3. Open the app and install the models in Settings. Grant the app Microphone,
   Accessibility and, for meetings, System Audio Recording.
4. Grant Accessibility and Automation (System Events) to the terminal or runner
   process that will start `task test:unattended`.
5. Keep the account logged in and the screen unlocked while the runner works.
6. Run `task setup:doctor`. Every line must be `PASS`.

The runner does not repeat these steps and does not try to fix a `BLOCKED` item.
It never runs `sudo`, `tccutil`, `security unlock-keychain` or
`set-key-partition-list`, and does not touch SIP, Gatekeeper, TCC or FileVault.

## Continuous integration

The Check workflow runs on pushes to `main`, pull requests and manual dispatches. Its
independent Linux static-checks job runs actionlint against GitHub workflows,
Biome formatting checks against tracked JSON, JSONC, YAML and Markdown files
(excluding third-party license texts), and Python syntax checks against every
tracked Python file. Biome and actionlint versions and download SHA-256 hashes
are pinned in the workflow. Formatting checks do not rewrite files.

The other jobs scan files and Git history for secrets, validate the tracked
source tree, run portable tests on Linux, and run `task check` plus
`task test:localization` on macOS ARM64. The macOS job also runs the pinned voice model checks, synthetic file enrollment and MCP protocol smoke test. Desktop UI tests and real recording
acceptance scenarios remain separate. The source-release workflow requires
all Check jobs to pass before it creates a draft release.

### Desktop CI

The desktop workflow runs `task test:ui` and `task test:ui:live` on trusted updates to `main` and can be started manually on that branch. It also checks live Secure Input detection and the voice key lifecycle. Enable it with the repository variable `DICT_DESKTOP_CI=true` and an Apple Silicon runner labeled `dict-local-ai-desktop`. The runner needs a dedicated, logged-in test account with Xcode, a stable app signing identity, installed recognition models, and working audio input and output. Grant Accessibility and Automation to the runner's test process, and microphone and system audio permissions to the signed app. Keep personal apps, files and recordings out of that account.

Physical Fn-key checks, Bluetooth switching, and other manual hardware acceptance scenarios still require a Mac with the relevant hardware. The desktop workflow does not run on pull requests.

## Native acceptance (release gate)

- Clean source checkout; resolve FluidAudio, compare lock pin, build, test and lint on ARM64. Install both models from clean cache and run inference. Reopen offline with the current verified cache; no background downloads.
- Check all six sections, Settings subpages, Cmd+Tab, Dock/tray, close/reopen, history with long transcripts, save/discard/cancel and quit guards. `task test:ui` runs the navigation and window geometry checks together; both remain individually available as `ui:smoke` and `ui:geometry`. `task test:ui:live` adds the busy-notice scenario that starts a meeting.
- Hold-to-talk and hands-free dictation: bb/Monaco, browser ChatGPT, own editor, app/field switch while recording, missing target fallback, secure field. No duplicated text or lost result.
- File transcription with/without speakers, mixed language and timestamps, and MP4/MOV/M4V video files (`VideoImportTests` builds small synthetic videos: sound and picture, two audio tracks, no sound, damaged); test long input, cancel and partial output. Test meeting capture using only system audio, including when microphone permission is denied, exports and local retention.
- Check local permissions and identity before/after updating with `task install`. Verify DMG contents, original icon and Applications link, no Finder window during build; open manually and inspect layout. Test distribution separately on a clean Mac.

Never use real private recordings as public fixtures. Tests passing in CI cannot alone certify macOS interactive behavior or model quality.

# Runtime log regression checks

For native investigations, `scripts/development/check-runtime-faults.py` can count a limited set of known signatures in a compact unified-log export scoped to a process ID and a timezone-aware time interval. Keep the export and output private and review them before sharing. The checker returns a failure for matching signatures and refuses intervals with no matching process events; a clean result alone does not establish that the intended scenario ran or that other faults are absent.
