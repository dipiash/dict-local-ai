#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
HERE="$(pwd)"
# shellcheck source=/dev/null
source ./ui-data-dir-lib.sh

VOICE_ASSETS="$(mktemp -d "${TMPDIR:-/tmp}/dict-ui-voice-XXXXXX")"
say -o "$VOICE_ASSETS/speech.aiff" "The quick brown fox jumps over the lazy dog. Yesterday we walked along the river, and the weather was warm and calm. Please read this sentence slowly and clearly, the same way every time. The library opens at nine in the morning and closes late in the evening."
say -o "$VOICE_ASSETS/short.aiff" "Hello there."
afconvert -f m4af -d aac -c 1 "$VOICE_ASSETS/speech.aiff" "$VOICE_ASSETS/speech.m4a"
afconvert -f WAVE -d LEI16@16000 -c 1 "$VOICE_ASSETS/short.aiff" "$VOICE_ASSETS/short.wav"
# shellcheck disable=SC2034 # read by ui_start in the sourced library
UI_EXTRA_ENV=("DICT_SAMPLE_FILES=$VOICE_ASSETS/speech.m4a:$VOICE_ASSETS/short.wav")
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
  rm -rf "$VOICE_ASSETS"
}
# shellcheck disable=SC2034 # read by ui_cleanup in the sourced library
UI_CLEANUP_HOOK=purge_test_key

PEOPLE="$UI_DATA/People"
PEOPLE_DB="$PEOPLE/people.sqlite3"
HISTORY_DB="$UI_DATA/recordings.sqlite3"

people_sql() { [[ -f "$PEOPLE_DB" ]] && sqlite3 -readonly "$PEOPLE_DB" "$1" 2>/dev/null || true; }

wait_people() {
  local waited=0
  until [[ "$(people_sql "$1")" == "$2" ]]; do
    sleep 0.5
    waited=$((waited + 1))
    [[ "$waited" -le 20 ]] || ui_fail "$3 (got: '$(people_sql "$1")')"
  done
}

person_id() { people_sql "SELECT id FROM people WHERE display_name='$1'"; }
link_count() { sqlite3 -readonly "$HISTORY_DB" "SELECT count(*) FROM speaker_assignments WHERE person_id='$1'"; }

add_link() {
  local recording layout
  recording="$(sqlite3 -readonly "$HISTORY_DB" 'SELECT id FROM recordings LIMIT 1')"
  [[ -n "$recording" ]] || ui_fail "The seeded record is missing"
  layout="$(python3 -I ./layout_hash.py "$HISTORY_DB" "$recording")" || ui_fail "No layout hash"
  sqlite3 "$HISTORY_DB" ".timeout 5000" \
    "INSERT INTO speaker_assignments(recording_id,speaker_slot,person_id,kind,layout_hash,stale,created_at) VALUES('$recording','${3:-S1}','$1','$2','$layout',0,strftime('%s','now'))" \
    || ui_fail "Could not add a test link"
}

wait_history() {
  local waited=0
  until [[ "$(sqlite3 -readonly "$HISTORY_DB" "$1" 2>/dev/null)" == "$2" ]]; do
    sleep 0.5
    waited=$((waited + 1))
    [[ "$waited" -le 20 ]] || ui_fail "$3"
  done
}

slot_name() {
  sqlite3 -readonly "$HISTORY_DB" \
    "SELECT coalesce(json_extract(CAST(meta AS TEXT), '\$.speakerNames.$1'), '') FROM recordings LIMIT 1"
}

add_profile() {
  ui_osascript <<APPLESCRIPT
my requireFront()
my typeInto("people-new-name", "$1")
my requireFront()
tell application "System Events" to click (my waitById("people-add", 5))
if not my waitForText({"$1"}, 10) then error "Missing on screen: the new profile $1; " & my describeField("people-new-name") & "; " & my describeField("people-add")
APPLESCRIPT
  wait_people "SELECT count(*) FROM people WHERE display_name='$1'" "1" "Profile $1 is not stored"
}

ui_osascript <<'APPLESCRIPT'
my openSection("5", {"General", "Основные"}, "Settings")
my clickText({"People", "Люди"})
my waitById("people-empty", 10)
APPLESCRIPT
[[ ! -e "$PEOPLE" ]] || ui_fail "The People folder exists before the first profile"
echo "PASS: People opens empty and creates nothing"

auto_name_stored() {
  local want=$1 got waited=0
  while ((waited < 50)); do
    got=$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("nameSpeakersAutomatically", False))' "$UI_DATA/preferences.json" 2>/dev/null || echo missing)
    [[ "$got" == "$want" ]] && return 0
    sleep 0.1; waited=$((waited + 1))
  done
  ui_fail "nameSpeakersAutomatically is $got, expected $want"
}
ui_osascript <<'APPLESCRIPT'
set t to my waitById("people-auto-name", 10)
if t is missing value then error "The auto naming switch is missing"
if (my attrOf(t, "AXValue")) is not in {"0", "false"} then error "Auto naming is on by default"
tell application "System Events" to click t
APPLESCRIPT
auto_name_stored True
ui_osascript <<'APPLESCRIPT'
tell application "System Events" to click (my waitById("people-auto-name", 5))
APPLESCRIPT
auto_name_stored False
echo "PASS: auto naming is off by default and the switch is stored"

ui_osascript <<'APPLESCRIPT'
my requireFront()
my typeInto("people-new-name", "Anna")
my requireFront()
tell application "System Events" to click (my waitById("people-add", 5))
if not my waitForText({"Anna"}, 10) then error "Missing on screen: the new profile Anna; " & my describeField("people-new-name") & "; " & my describeField("people-add")
APPLESCRIPT
wait_people "SELECT display_name FROM people" "Anna" "Profile Anna is not in the people database"
[[ "$(stat -f %Lp "$PEOPLE")" == 700 ]] || ui_fail "People folder is not owner-only"
echo "PASS: first profile creates the folder and one row"

ui_osascript <<'APPLESCRIPT'
set toggle to my findSwitchAfterText({"Use for recognition", "Использовать для распознавания"})
if toggle is missing value then error "Recognition switch not found"
my requireFront()
tell application "System Events" to click toggle
APPLESCRIPT
wait_people "SELECT enabled FROM people WHERE display_name='Anna'" "0" "Anna is still enabled"
echo "PASS: disable is stored"

ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("people-rename-Anna", 5))
my requireFront()
my typeInto("people-rename-field", "Anya")
my requireFront()
tell application "System Events" to click (my waitById("people-rename-save", 5))
my requireText({"Anya"}, 10, "the renamed profile")
APPLESCRIPT
wait_people "SELECT count(*) FROM people WHERE display_name='Anya'" "1" "Rename is not stored"
echo "PASS: rename is stored"

ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("people-add-me", 5))
APPLESCRIPT
wait_people "SELECT count(*) FROM people WHERE is_self=1" "1" "The profile marked as me is missing"
echo "PASS: me profile is created"

ANYA="$(person_id Anya)"
add_link "$ANYA" manual_assign
ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("people-delete-Anya", 5))
set impact to my waitById("people-delete-impact", 10)
set shown to my attrOf(impact, "AXValue")
if not (shown contains "1 history record" or shown contains "связана 1 запись") then error "Unexpected impact text: " & shown
set removeNames to my waitById("people-remove-names", 5)
if removeNames is missing value then error "The remove-name switch was not found"
if (my attrOf(removeNames, "AXValue")) is not "0" then error "The remove-name switch must start off"
my requireFront()
tell application "System Events" to click (my waitById("people-delete-confirm", 5))
APPLESCRIPT
wait_people "SELECT count(*) FROM people WHERE display_name='Anya'" "0" "Anya is still in the people database"
wait_history "SELECT count(*) FROM purge_log" "0" "The deletion left a journal row"
[[ "$(link_count "$ANYA")" == 0 ]] || ui_fail "The links of Anya were not removed"
[[ "$(slot_name S1)" == "Anya" ]] || ui_fail "The name Anya was not kept in speakerNames.S1"
echo "PASS: delete with a link counts it, keeps the name as text, and finishes the journal"

add_profile Boris
BORIS="$(person_id Boris)"
add_link "$BORIS" manual_assign S2
ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("people-delete-Boris", 5))
my waitById("people-delete-impact", 10)
set removeNames to my waitById("people-remove-names", 5)
if removeNames is missing value then error "The remove-name switch was not found"
my requireFront()
tell application "System Events" to click removeNames
if (my attrOf(removeNames, "AXValue")) is not "1" then error "The remove-name switch did not turn on"
my requireFront()
tell application "System Events" to click (my waitById("people-delete-confirm", 5))
APPLESCRIPT
wait_people "SELECT count(*) FROM people WHERE display_name='Boris'" "0" "Boris is still in the people database"
wait_history "SELECT count(*) FROM purge_log" "0" "The deletion left a journal row"
[[ "$(link_count "$BORIS")" == 0 ]] || ui_fail "The links of Boris were not removed"
BORIS_NAME="$(slot_name S2)" || ui_fail "Could not read speakerNames.S2"
[[ -z "$BORIS_NAME" ]] || ui_fail "The name Boris was written although remove-name was on"
echo "PASS: delete with remove-name on writes no name"

add_profile Dup
DUP="$(person_id Dup)"
ME="$(people_sql 'SELECT id FROM people WHERE is_self=1')"
add_link "$DUP" manual_assign
add_link "$ME" manual_reject
ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("people-merge-Dup", 5))
set conflicts to my waitById("people-merge-conflicts", 10)
set shown to my attrOf(conflicts, "AXValue")
if not (shown contains "1 slot" or shown contains "1 слоте") then error "Unexpected conflict text: " & shown
my requireFront()
tell application "System Events" to click (my waitById("people-merge-confirm", 5))
APPLESCRIPT
wait_people "SELECT count(*) FROM people WHERE display_name='Dup'" "0" "Dup is still in the people database"
wait_history "SELECT count(*) FROM purge_log" "0" "The merge left a journal row"
[[ "$(link_count "$DUP")" == 0 && "$(link_count "$ME")" == 0 ]] || ui_fail "The conflicting links were not dropped"
echo "PASS: merge shows the conflicts and drops both links"
[[ ! -e "$UI_DATA/Models/receipts/voice.json" ]] || ui_fail "The voice models were installed before the scenario"
ui_osascript <<'APPLESCRIPT'
my openSection("5", {"General", "Основные"}, "Settings")
my clickText({"Models", "Модели"})
my requireFront()
tell application "System Events" to click (my waitById("install-model-voice", 10))
APPLESCRIPT
waited=0
until [[ -f "$UI_DATA/Models/receipts/voice.json" ]]; do
  sleep 2
  waited=$((waited + 2))
  [[ "$waited" -le 600 ]] || ui_fail "The voice models were not installed in 10 minutes"
done
ui_osascript <<'APPLESCRIPT'
my openSection("5", {"General", "Основные"}, "Settings")
my clickText({"People", "Люди"})
APPLESCRIPT
echo "PASS: voice models installed from Settings > Models into the test data folder"
{
  add_profile Eva
  ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("people-import-Eva", 5))
tell application "System Events" to click (my waitById("people-import-choose", 10))
set startButton to my waitById("people-import-start", 5)
if (my attrOf(startButton, "AXEnabled")) is "true" then error "The check button is on before the user agreed"
my requireFront()
tell application "System Events" to click (my waitById("people-import-cancel", 5))
APPLESCRIPT
  [[ "$(people_sql 'SELECT count(*) FROM voice_samples')" == 0 ]] || ui_fail "Cancel stored a sample"
  echo "PASS: check needs consent; cancel stores nothing"

  ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("people-import-Eva", 5))
tell application "System Events" to click (my waitById("people-import-choose", 10))
set agree to my waitById("people-import-agree", 10)
my requireFront()
tell application "System Events" to click agree
my requireFront()
tell application "System Events" to click (my waitById("people-import-start", 5))
my waitById("people-import-saved", 120)
my waitById("people-import-refused", 10)
my requireFront()
tell application "System Events" to click (my waitById("people-import-close", 5))
APPLESCRIPT
  wait_people "SELECT count(*) FROM voice_samples WHERE source_kind='file_range'" "1" "The uploaded sample is not stored"
  [[ "$(people_sql 'SELECT count(*) FROM consents')" == 1 ]] || ui_fail "The sample has no consent record"
  [[ "$(find "$PEOPLE" -type f ! -name 'people.sqlite3*' | wc -l | tr -d ' ')" == 0 ]] || ui_fail "People/ holds a file other than the database"
  ! grep -rqa "speech.m4a" "$PEOPLE" || ui_fail "The file name was stored"
  echo "PASS: one file saved, one refused, no audio and no path kept"
}
echo "PASS: ui:people-settings"
