#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=/dev/null
source ./ui-data-dir-lib.sh

MARKER="clipboard-marker-$RANDOM-$RANDOM"
CLIPBOARD_SAVED=0
CLIPBOARD_DIR=""
DOC_NAME=""
TEXTEDIT_WAS_RUNNING=0
SOUND_SAVED=0
WAS_MUTED=""
OLD_VOLUME=""
pgrep -xq TextEdit && TEXTEDIT_WAS_RUNNING=1

snapshot() { osascript -l JavaScript ./clipboard-snapshot.js "$@" >/dev/null; }

restore_environment() {
  if [[ "$CLIPBOARD_SAVED" == 1 ]] && ! snapshot restore "$CLIPBOARD_DIR/saved"; then
    echo "FAIL: the clipboard could not be restored, its copy is kept in $CLIPBOARD_DIR/saved" >&2
    CLIPBOARD_DIR=""
  fi
  [[ -z "$CLIPBOARD_DIR" ]] || rm -rf "$CLIPBOARD_DIR"
  if [[ "$SOUND_SAVED" == 1 ]]; then
    osascript -e "set volume output volume $OLD_VOLUME" >/dev/null 2>&1 || echo "WARNING: could not set the volume back to $OLD_VOLUME" >&2
    [[ "$WAS_MUTED" != true ]] || osascript -e 'set volume with output muted' >/dev/null 2>&1 || echo "WARNING: could not mute the sound again" >&2
  fi
  if [[ -n "$DOC_NAME" ]] && ! osascript -e "tell application \"TextEdit\" to close document \"$DOC_NAME\" saving no" >/dev/null 2>&1; then
    echo "WARNING: the TextEdit document \"$DOC_NAME\" was not closed" >&2
  fi
  if [[ "$TEXTEDIT_WAS_RUNNING" == 0 ]] && pgrep -xq TextEdit; then
    osascript -e 'tell application "TextEdit" to if (count of documents) is 0 then quit' >/dev/null 2>&1 || true
  fi
}
# shellcheck disable=SC2034
UI_CLEANUP_HOOK=restore_environment

# shellcheck disable=SC2034
UI_SEED_MODELS=1
ui_start
ui_wait_for_models ultra
osascript -e 'tell application "TextEdit" to count documents' >/dev/null 2>&1 \
  || ui_fail "The runner cannot control TextEdit (Automation permission?); nothing was changed."
CLIPBOARD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dict-clipboard.XXXXXX")"
chmod 700 "$CLIPBOARD_DIR"
mkdir "$CLIPBOARD_DIR/saved" "$CLIPBOARD_DIR/check"

snapshot save "$CLIPBOARD_DIR/saved" || ui_fail "Cannot save the clipboard; nothing was changed."
CLIPBOARD_SAVED=1
printf '%s' "$MARKER" | pbcopy

DOC_NAME="$(osascript <<'APPLESCRIPT'
tell application "TextEdit"
  activate
  set d to make new document
  return name of d
end tell
APPLESCRIPT
)"
sleep 1


WAS_MUTED="$(osascript -e 'output muted of (get volume settings)')"
osascript -e 'set volume without output muted'
OLD_VOLUME="$(osascript -e 'output volume of (get volume settings)')"
SOUND_SAVED=1
[[ "$OLD_VOLUME" -ge 30 ]] || osascript -e 'set volume output volume 50'

STARTS="$(ui_log_count 'dictation] microphone_started')"
ui_osascript <<'APPLESCRIPT'
tell application "System Events"
  tell (first process whose unix id is uiPid)
    click menu bar item 1 of menu bar 2
    click (first menu item of menu 1 of menu bar item 1 of menu bar 2 whose name is "Hands-free Recording" or name is "Запись без удержания")
  end tell
end tell
APPLESCRIPT
ui_wait_for_log_event 'dictation] microphone_started' "$STARTS" 30 || ui_fail "Dictation did not start (models or microphone permission?)"
sleep 1
say "This is a short clipboard restore test."
sleep 1
RESTORED="$(ui_log_count 'insertion] clipboard_restor')"
ui_osascript <<'APPLESCRIPT'
tell application "System Events"
  tell (first process whose unix id is uiPid)
    click menu bar item 1 of menu bar 2
    click (first menu item of menu 1 of menu bar item 1 of menu bar 2 whose name is "Hands-free Recording" or name is "Запись без удержания")
  end tell
end tell
APPLESCRIPT
if ! ui_wait_for_log_event 'insertion] clipboard_restor' "$RESTORED" 90; then
  grep -q 'decoded segments=0' "$UI_LOG_FILE" && ui_fail "Nothing was recognized: the microphone did not hear the phrase (sound, volume or microphone?)"
  ui_fail "No clipboard_restored event after the dictation"
fi
grep -q 'clipboard_restored' "$UI_LOG_FILE" || ui_fail "The clipboard was not restored: $(grep 'clipboard_restore_skipped' "$UI_LOG_FILE" | tail -1)"
[[ "$(pbpaste)" == "$MARKER" ]] || ui_fail "The clipboard does not hold the original text after the dictation"
INSERTED="$(osascript -e "tell application \"TextEdit\" to get text of document \"$DOC_NAME\"")"
[[ -n "$INSERTED" ]] || ui_fail "The dictated text was not pasted into TextEdit"
snapshot restore "$CLIPBOARD_DIR/saved" || ui_fail "The clipboard could not be restored"
snapshot save "$CLIPBOARD_DIR/check" || ui_fail "Cannot read the restored clipboard"
diff -r "$CLIPBOARD_DIR/saved" "$CLIPBOARD_DIR/check" >/dev/null || ui_fail "The restored clipboard differs from the saved one"
CLIPBOARD_SAVED=0
echo "PASS: ui:clipboard-restore"
