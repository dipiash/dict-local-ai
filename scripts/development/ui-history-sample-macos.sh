#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
HERE="$(pwd)"
# shellcheck source=/dev/null
source ./ui-data-dir-lib.sh

export UI_FIXTURE_REPEAT=3
# shellcheck disable=SC2034 # read by ui_start in the sourced library
UI_SEED_MODELS=1
ui_start

purge_test_key() {
  local service
  service="$(python3 -I - "$UI_DATA" <<'PY'
import os, sys
value = 0xcbf29ce484222325
for byte in os.path.realpath(sys.argv[1]).encode():
    value = ((value ^ byte) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
print('Dict Local AI voice key %016x' % value)
PY
)"
  bash "$HERE/purge-voice-key.sh" "$service"
}
# shellcheck disable=SC2034 # read by ui_cleanup in the sourced library
UI_CLEANUP_HOOK=purge_test_key

PEOPLE="$UI_DATA/People"
PEOPLE_DB="$PEOPLE/people.sqlite3"
HISTORY_DB="$UI_DATA/recordings.sqlite3"

people_sql() { [[ -f "$PEOPLE_DB" ]] && sqlite3 -readonly "$PEOPLE_DB" "$1" 2>/dev/null || true; }
history_sql() { sqlite3 -readonly "$HISTORY_DB" "$1" 2>/dev/null || true; }

wait_for() {
  local waited=0
  until [[ "$("$1" "$2")" == "$3" ]]; do
    sleep 0.5
    waited=$((waited + 1))
    [[ "$waited" -le 20 ]] || ui_fail "$4 (got: '$("$1" "$2")')"
  done
}

add_manual_link() {
  local recording layout
  recording="$(history_sql 'SELECT id FROM recordings LIMIT 1')"
  layout="$(python3 -I ./layout_hash.py "$HISTORY_DB" "$recording")" || ui_fail "No layout hash"
  sqlite3 "$HISTORY_DB" ".timeout 5000" \
    "INSERT INTO speaker_assignments(recording_id,speaker_slot,person_id,kind,layout_hash,stale,created_at) VALUES('$recording','S1','$1','manual_assign','$layout',0,strftime('%s','now'))" \
    || ui_fail "Could not add a test link"
}

record_fingerprint() {
  sqlite3 -readonly "$HISTORY_DB" \
    "SELECT group_concat(start || '|' || end || '|' || text || '|' || coalesce(speaker_id, ''), ';') FROM recording_segments" |
    shasum -a 256 | cut -d' ' -f1
}

open_record() {
  ui_osascript <<'APPLESCRIPT'
my openSection("4", {"UI test recording"}, "History")
my clickText({"UI test recording"})
-- The disclosure may still be open from an earlier visit: a click would close it.
if my findById("speaker-link-menu-S1") is missing value then
  set toggle to missing value
  repeat 20 times
    tell application "System Events"
      tell (first process whose unix id is uiPid)
        set els to entire contents of front window
        repeat with e in els
          try
            if ((value of attribute "AXRole" of e) as text) is "AXDisclosureTriangle" then
              set toggle to contents of e
              exit repeat
            end if
          end try
        end repeat
      end tell
    end tell
    if toggle is not missing value then exit repeat
    delay 0.5
  end repeat
  if toggle is missing value then error "The Speaker Names disclosure was not found"
  my requireFront()
  tell application "System Events" to click toggle
end if
my waitById("speaker-link-menu-S1", 10)
APPLESCRIPT
}

BEFORE="$(record_fingerprint)"

ui_osascript <<'APPLESCRIPT'
my openSection("5", {"General", "Основные"}, "Settings")
my clickText({"People", "Люди"})
my waitById("people-empty", 10)
my requireFront()
my typeInto("people-new-name", "Eva")
my requireFront()
tell application "System Events" to click (my waitById("people-add", 5))
if not my waitForText({"Eva"}, 10) then error "Missing on screen: the new profile Eva"
APPLESCRIPT
wait_for people_sql "SELECT count(*) FROM people WHERE display_name='Eva'" 1 "Profile Eva is not stored"
EVA="$(people_sql "SELECT id FROM people WHERE display_name='Eva'")"
add_manual_link "$EVA"
open_record
ui_osascript <<'APPLESCRIPT'
set stateText to my waitById("speaker-link-state-S1", 10)
if not ((my attrOf(stateText, "AXValue")) contains "Eva") then error "The state does not name Eva"
my waitById("speaker-link-sample-S1", 10)
APPLESCRIPT
echo "PASS: a linked speaker offers Add Voice Sample"

ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("speaker-link-sample-S1", 5))
set startButton to my waitById("speaker-link-sample-start-S1", 10)
if (my attrOf(startButton, "AXEnabled")) is "true" then error "The check button is on before the user agreed"
my requireFront()
tell application "System Events" to click (my waitById("speaker-link-sample-cancel-S1", 5))
my waitById("speaker-link-sample-S1", 10)
APPLESCRIPT
[[ "$(people_sql 'SELECT count(*) FROM voice_samples')" == 0 ]] || ui_fail "Cancel stored a sample"
echo "PASS: the check needs consent; cancel stores nothing"

ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("speaker-link-sample-S1", 5))
set agree to my waitById("speaker-link-sample-agree-S1", 10)
my requireFront()
tell application "System Events" to click agree
my requireFront()
tell application "System Events" to click (my waitById("speaker-link-sample-start-S1", 5))
my waitById("speaker-link-sample-saved-S1", 120)
my requireFront()
tell application "System Events" to click (my waitById("speaker-link-sample-close-S1", 5))
my waitById("speaker-link-sample-S1", 10)
APPLESCRIPT
wait_for people_sql "SELECT count(*) FROM voice_samples WHERE source_kind='history_turns'" 1 "The history sample is not stored"
[[ "$(people_sql 'SELECT count(*) FROM consents')" == 1 ]] || ui_fail "The sample has no consent record"
[[ "$(find "$PEOPLE" -type f ! -name 'people.sqlite3*' | wc -l | tr -d ' ')" == 0 ]] || ui_fail "People/ holds a file other than the database"
! grep -rqa "fixture" "$PEOPLE" || ui_fail "A file name was stored"
[[ "$(record_fingerprint)" == "$BEFORE" ]] || ui_fail "The sample changed the text, times or speakers of the record"
echo "PASS: the sample from the replies is saved with consent, no path or sound kept, the record is unchanged"

RUN=(env "DICT_DATA_DIR=$UI_DATA" "DICT_LOG_DIR=$UI_LOGS" "$APP_BIN" --reidentify-history)
[[ "$("${RUN[@]}")" == "changes=0" ]] || ui_fail "A manual link was counted as a change"
[[ "$(history_sql "SELECT kind FROM speaker_assignments")" == manual_assign ]] || ui_fail "The manual link was changed"
sqlite3 "$HISTORY_DB" ".timeout 5000" "DELETE FROM speaker_assignments" || ui_fail "Could not remove the link"
[[ "$("${RUN[@]}" --dry-run)" == "changes=1" ]] || ui_fail "The dry run did not count one change"
[[ "$(history_sql 'SELECT count(*) FROM speaker_assignments')" == 0 ]] || ui_fail "The dry run wrote a link"
[[ "$("${RUN[@]}")" == "changes=1" ]] || ui_fail "The re-match did not change one slot"
[[ "$(history_sql "SELECT kind || ':' || mode || ':' || person_id FROM speaker_assignments")" == "auto:suggested:$EVA" ]] \
  || ui_fail "The slot has no suggestion for Eva"
[[ "$("${RUN[@]}")" == "changes=0" ]] || ui_fail "A second run changed something"
[[ "$(record_fingerprint)" == "$BEFORE" ]] || ui_fail "The re-match changed the text, times or speakers of the record"
echo "PASS: re-match keeps manual links, counts changes and is stable"

ui_osascript <<'APPLESCRIPT'
my openSection("5", {"General", "Основные"}, "Settings")
APPLESCRIPT
open_record
ui_osascript <<'APPLESCRIPT'
set c to my waitById("speaker-link-candidate-S1", 10)
if c is missing value then error "The row shows no stored suggestion"
if my waitById("speaker-link-accept-S1", 5) is missing value then error "The suggestion has no Accept button"
if my waitById("speaker-link-reject-S1", 5) is missing value then error "The suggestion has no Not them button"
if not (my waitForText({"Eva"}, 5)) then error "The suggestion does not name Eva"
APPLESCRIPT
sqlite3 "$HISTORY_DB" ".timeout 5000" "UPDATE speaker_assignments SET mode='applied'" || ui_fail "Could not apply the stored link"
[[ "$(history_sql "SELECT mode FROM speaker_assignments")" == applied ]] || ui_fail "The stored link is not an applied one"
ui_osascript <<'APPLESCRIPT'
my openSection("5", {"General", "Основные"}, "Settings")
APPLESCRIPT
open_record
ui_osascript <<'APPLESCRIPT'
if my findById("speaker-link-candidate-S1") is not missing value then error "An applied link is still offered as a suggestion"
if my waitById("speaker-link-state-S1", 10) is missing value then error "The row does not show the applied link"
if my waitById("speaker-link-reject-applied-S1", 5) is missing value then error "The applied link has no Not them button"
if not (my waitForText({"Eva"}, 5)) then error "The applied link does not name Eva"
APPLESCRIPT
echo "PASS: a stored suggestion is offered with Accept and Not them, an applied link shows the name with Not them"

sqlite3 "$HISTORY_DB" ".timeout 5000" "DELETE FROM speaker_assignments" || ui_fail "Could not remove the suggestion"
add_manual_link "$EVA"
rm -f "$UI_DATA"/Audio/*
ui_osascript <<'APPLESCRIPT'
my openSection("5", {"General", "Основные"}, "Settings")
APPLESCRIPT
open_record
ui_osascript <<'APPLESCRIPT'
set b to my waitById("speaker-link-sample-S1", 10)
if (my attrOf(b, "AXEnabled")) is "true" then error "The action is on although the audio is gone"
my waitById("speaker-link-sample-unavailable-S1", 10)
APPLESCRIPT
echo "PASS: without the audio the action is off with a reason"
echo "PASS: ui:history-sample"
