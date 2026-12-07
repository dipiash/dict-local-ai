# Testing

Run `task check` on an Apple Silicon Mac. `DictCoreTests` covers transcript and recognition rules. `DictApplicationTests` covers dictation delivery, file and meeting workflows, and model setup. `DictStorageTests` exercises the SQLite adapter. `DictMacTests` covers native API contracts and adapters; Python tests guard packaging, paths and source-level layout contracts. On Linux the manifest excludes the macOS executable and native tests. Optional DER evaluation tests require `pyannote.metrics`; record any skips.

| Command                  | Included checks                                                                 |
| ------------------------ | ------------------------------------------------------------------------------- |
| `task test:contracts`    | System audio contract, UI tokens and all Python tests in `scripts/tests`.       |
| `task test`              | `test:contracts`, then compilation and execution of all four Swift test suites. |
| `task check`             | `lint`, then `test`. Debug compilation is already included in `test`.           |
| `task test:ui`           | Safe UI checks of the installed app: smoke, geometry, history audio, storage.   |
| `task test:ui:live`      | Live UI scenarios: `ui:busy-notice` (real meeting), `ui:clipboard-restore`.     |
| `task test:localization` | Build a DMG and check language selection and localized resources at runtime.    |

Stages run sequentially and stop on failure. Individual tests can be skipped
when optional requirements are unavailable; check the reported skip count.
`test` and `check` do not run the desktop UI or localization DMG scenarios, build
a release app, or evaluate recognition quality on real recordings. Run the
applicable scenarios below before release.

## Test levels

- **Unit tests** check pure logic without files, threads or the system. Most of `DictCoreTests` (transcript and recognition rules) and `DictApplicationTests` (workflows with fake adapters) are unit tests.
- **Integration tests** use real parts: `DictStorageTests` run against a real SQLite database, and some `DictApplicationTests` and `DictMacTests` use audio files, threads and native adapters. `DictMacTests` also holds the checks for the macOS adapters.
- Run both levels with `task check`. `scripts/development/test.sh` sets `DICT_LOG_DIR` to a temporary folder, so tests never write into the live log folder of the installed app.
- The macOS test launcher isolates application data and logs in temporary directories, including Thread Sanitizer runs. Direct XCTest runs refuse overrides that point into the installed app’s data or logs.
- **Hotkey concurrency.** The regular suite checks event order, Escape handling and tap shutdown. Run `task test:shortcut-concurrency` on Apple Silicon to repeat these tests with Thread Sanitizer. The macOS CI job runs both modes.

- **Contracts.** `task test:contracts` runs the Python tests in `scripts/tests`: packaging, paths, UI tokens and source-level layout rules.
- **Localization.** `task test:localization` builds a DMG and checks language selection and localized resources at runtime.
- **UI checks** need Accessibility access for the terminal that runs them. `task test:ui` is safe: `ui:smoke` checks navigation, `ui:geometry` checks window size, `ui:history-audio` checks listening in History (Listen and Stop button, segment play buttons, with facts taken from the log) and `ui:storage-settings` checks Settings > Storage (audio size, "Delete all audio", the "Save audio" switch, the logs button). The last two run a separate copy of the installed app on a throw-away data folder: they set `DICT_DATA_DIR` and `DICT_LOG_DIR` to a `dict-ui-*` temp folder and seed one record with a short synthetic voice (`--add-history-fixture`, development only). Your history, audio and settings are not touched. The scripts refuse to run if a recording or meeting is in progress, close the regular app, and open it again at the end. They need an installed build that supports `DICT_DATA_DIR`. Models are read from the normal place. `task test:ui:live` starts a real meeting, moves windows and presses menu items, and `ui:clipboard-restore` dictates into a TextEdit document and checks that your clipboard comes back (it changes your clipboard, uses the microphone and speaks through the speakers). Run it only when you are away from the computer and no real meeting is running. Neither task can check Fn-key behavior: a synthetic Fn event does not reach the app.
- **Kept test data.** If a `ui:*` scenario fails, its `dict-ui-*` temp folder stays and the logs of the test copy are copied to `~/Library/Logs/Dict Local AI/ui-tests/<scenario>-<time>/` (the path is the last line printed); `UI_KEEP=1` keeps the folder after a pass too. Only `dict-ui-*` folders in the temp area are ever deleted.
- **Manual checks in History** (the AX automation could not drive them reliably): seek with the slider by mouse drag or click (`play_seek source=slider` in the log; the script covers one slider step through accessibility, but setting the slider value through accessibility does not seek), and typing in a segment while the sound plays (the text must stay and the sound must not stop). The scripts stop with "Test window is not active" if the test copy loses focus, so they never type into another window; do not switch windows while `task test:ui` runs.
- **Manual only.** Check on a live meeting: hold-to-talk and hands-free shortcuts with the real Fn key, Bluetooth headset switching, and meeting sound (system audio and microphone).

## Continuous integration

The Check workflow runs on pushes to `main`, pull requests and manual dispatches. Its
independent Linux static-checks job runs actionlint against GitHub workflows,
Biome formatting checks against tracked JSON, JSONC, YAML and Markdown files
(excluding third-party license texts), and Python syntax checks against every
tracked Python file. Biome and actionlint versions and download SHA-256 hashes
are pinned in the workflow. Formatting checks do not rewrite files.

The other jobs scan files and Git history for secrets, validate the tracked
source tree, run portable tests on Linux, and run `task check` plus
`task test:localization` on macOS ARM64. Desktop UI tests and real recording
acceptance scenarios remain separate. The source-release workflow requires
all Check jobs to pass before it creates a draft release.

### Desktop CI

The desktop workflow runs `task test:ui` and `task test:ui:live` on trusted updates to `main` and can be started manually on that branch. Enable it with the repository variable `DICT_DESKTOP_CI=true` and an Apple Silicon runner labeled `dict-local-ai-desktop`. The runner needs a dedicated, logged-in test account with Xcode, a stable app signing identity, installed recognition models, and working audio input and output. Grant Accessibility and Automation to the runner's test process, and microphone and system audio permissions to the signed app. Keep personal apps, files and recordings out of that account.

Physical Fn-key checks, Bluetooth switching, and other manual hardware acceptance scenarios still require a Mac with the relevant hardware. The desktop workflow does not run on pull requests.

## Native acceptance (release gate)

- Clean source checkout; resolve FluidAudio, compare lock pin, build, test and lint on ARM64. Install both models from clean cache and run inference. Reopen offline with the current verified cache; no background downloads.
- Check all six sections, Settings subpages, Cmd+Tab, Dock/tray, close/reopen, history with long transcripts, save/discard/cancel and quit guards. `task test:ui` runs the navigation and window geometry checks together; both remain individually available as `ui:smoke` and `ui:geometry`. `task test:ui:live` adds the busy-notice scenario that starts a meeting.
- Hold-to-talk and hands-free dictation: bb/Monaco, browser ChatGPT, own editor, app/field switch while recording, missing target fallback, secure field. No duplicated text or lost result.
- File transcription with/without speakers, mixed language and timestamps; test long input, cancel and partial output. Test meeting capture using only system audio, including when microphone permission is denied, exports and local retention.
- Check local permissions and identity before/after updating with `task install`. Verify DMG contents, original icon and Applications link, no Finder window during build; open manually and inspect layout. Test distribution separately on a clean Mac.

Never use real private recordings as public fixtures. Tests passing in CI cannot alone certify macOS interactive behavior or model quality.
