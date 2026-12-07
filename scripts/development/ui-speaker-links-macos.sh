#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=/dev/null
source ./ui-data-dir-lib.sh
ui_start

PEOPLE_DB="$UI_DATA/People/people.sqlite3"
HISTORY_DB="$UI_DATA/recordings.sqlite3"

sqlite3 "$HISTORY_DB" ".timeout 5000" \
  "UPDATE recordings SET meta = CAST(json_set(CAST(meta AS TEXT), '\$.speakerNames.S1', 'Typed') AS BLOB)" \
  || ui_fail "Could not seed the typed name"
[[ "$(sqlite3 -readonly "$HISTORY_DB" "SELECT json_extract(CAST(meta AS TEXT), '\$.speakerNames.S1') FROM recordings LIMIT 1")" == Typed ]] \
  || ui_fail "The typed name was not seeded"

history_sql() { sqlite3 -readonly "$HISTORY_DB" "$1" 2>/dev/null || true; }

wait_history() {
  local waited=0
  until [[ "$(history_sql "$1")" == "$2" ]]; do
    sleep 0.5
    waited=$((waited + 1))
    [[ "$waited" -le 20 ]] || ui_fail "$3 (got: '$(history_sql "$1")')"
  done
}

record_fingerprint() {
  sqlite3 -readonly "$HISTORY_DB" \
    "SELECT group_concat(start || '|' || end || '|' || text || '|' || coalesce(speaker_id, ''), ';') FROM recording_segments;
     SELECT coalesce(json_extract(CAST(meta AS TEXT), '\$.speakerNames'), '') FROM recordings LIMIT 1" |
    shasum -a 256 | cut -d' ' -f1
}

read -r -d '' MENU_HANDLERS <<'HANDLERS' || true
on collectMenuItems(btn)
  set found to {}
  tell application "System Events"
    set roots to {}
    try
      set end of roots to (entire contents of btn)
    end try
    tell (first process whose unix id is uiPid)
      repeat with w in every window
        try
          set end of roots to (entire contents of w)
        end try
      end repeat
    end tell
    repeat with els in roots
      repeat with e in els
        try
          if (value of attribute "AXRole" of e) is "AXMenuItem" then set end of found to (contents of e)
        end try
      end repeat
    end repeat
  end tell
  return found
end collectMenuItems

on describeMenuItems(menuEls)
  set seen to {}
  tell application "System Events"
    repeat with e in menuEls
      try
        set end of seen to (title of e) as text
      end try
    end repeat
  end tell
  set AppleScript's text item delimiters to " | "
  set joined to seen as text
  set AppleScript's text item delimiters to ""
  return "found " & (count of menuEls) & " menu items: " & joined
end describeMenuItems
HANDLERS

pick_menu() {
  ui_osascript <<APPLESCRIPT
$MENU_HANDLERS
set titles to {"$1", "$2"}
my requireFront()
set btn to my waitById("speaker-link-menu-S1", 10)
tell application "System Events" to click btn
set theItem to missing value
set menuEls to {}
repeat 10 times
  set menuEls to my collectMenuItems(btn)
  tell application "System Events"
    repeat with e in menuEls
      try
        if (title of e) is in titles then set theItem to (contents of e)
      end try
    end repeat
  end tell
  if theItem is not missing value then exit repeat
  delay 0.5
end repeat
if theItem is missing value then error "Menu item not found: " & (item 1 of titles) & "; " & my describeMenuItems(menuEls)
my requireFront()
tell application "System Events" to click theItem
APPLESCRIPT
}

screen_state() {
  ui_osascript <<APPLESCRIPT
set found to missing value
repeat 20 times
  set found to my findById("speaker-link-state-S1")
  if "$1" is "absent" and found is missing value then return
  if "$1" is "contains" and found is not missing value then
    if (my attrOf(found, "AXValue")) contains "$2" then return
  end if
  delay 0.5
end repeat
if found is missing value then error "State line of S1 is not on the screen, expected $1 $2"
error "State line of S1 says '" & (my attrOf(found, "AXValue")) & "', expected $1 $2"
APPLESCRIPT
}

screen_header() {
  ui_osascript <<APPLESCRIPT
set value_ to ""
repeat 20 times
  set el to my findById("transcript-segment-header-0")
  if el is not missing value then
    set value_ to my attrOf(el, "AXValue")
    if "$1" is "contains" and value_ contains "$2" then return
    if "$1" is "absent" and not (value_ contains "$2") then return
  end if
  delay 0.5
end repeat
error "Segment header says '" & value_ & "', expected $1 $2"
APPLESCRIPT
}

BEFORE="$(record_fingerprint)"

NAV="$(ui_log_count 'section_selected section=history')"
ui_osascript <<'APPLESCRIPT'
my openSection("4", {"UI test recording"}, "History")
my clickText({"UI test recording"})
-- "Speaker Names" is a disclosure group in the record, not a row of the list.
-- Its triangle has no title, and it is the only disclosure in the record view.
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
my waitById("speaker-link-menu-S1", 10)
APPLESCRIPT
ui_wait_for_log_event 'section_selected section=history' "$NAV" 10 || ui_fail "History was not opened"
[[ ! -e "$UI_DATA/People" ]] || ui_fail "Opening the record created the People folder"
echo "PASS: the link menu is shown and nothing is created"

pick_menu "New Person…" "Новый человек…"
ui_osascript <<'APPLESCRIPT'
my requireFront()
my typeInto("speaker-link-new-name-S1", "Anna")
my requireFront()
tell application "System Events" to click (my waitById("speaker-link-create-S1", 5))
set stateText to my waitById("speaker-link-state-S1", 10)
if not ((my attrOf(stateText, "AXValue")) contains "Anna") then error "The state does not name Anna: " & (my attrOf(stateText, "AXValue"))
APPLESCRIPT
[[ "$(sqlite3 -readonly "$PEOPLE_DB" "SELECT count(*) FROM people WHERE display_name='Anna'")" == 1 ]] || ui_fail "Profile Anna is not stored"
ANNA="$(sqlite3 -readonly "$PEOPLE_DB" "SELECT id FROM people WHERE display_name='Anna'")"
wait_history "SELECT kind || ':' || person_id FROM speaker_assignments WHERE speaker_slot='S1'" "manual_assign:$ANNA" "The link to Anna is not stored"
screen_state contains Anna
screen_header contains Anna
[[ "$(record_fingerprint)" == "$BEFORE" ]] || ui_fail "Linking changed the text, times or names of the record"
echo "PASS: a person created from the link is stored and linked, the record is unchanged"

pick_menu "Not Anna" "Это не Anna"
wait_history "SELECT kind || ':' || person_id FROM speaker_assignments WHERE speaker_slot='S1'" "manual_reject:$ANNA" "The reject is not stored"
screen_state absent Anna
screen_header absent Anna
screen_header contains Typed
echo "PASS: reject replaces the link"

pick_menu "Anna" "Anna"
wait_history "SELECT kind || ':' || person_id FROM speaker_assignments WHERE speaker_slot='S1'" "manual_assign:$ANNA" "The link to Anna did not come back"
screen_state contains Anna
screen_header contains Anna
echo "PASS: linking the rejected person again clears the reject"

pick_menu "Remove Link" "Убрать связь"
wait_history "SELECT count(*) FROM speaker_assignments" "0" "The link was not removed"
screen_state absent Anna
screen_header absent Anna
screen_header contains Typed
[[ "$(history_sql "SELECT state_version FROM slot_state WHERE speaker_slot='S1'")" -ge 4 ]] || ui_fail "The slot version did not grow with the actions"
[[ "$(record_fingerprint)" == "$BEFORE" ]] || ui_fail "The actions changed the text, times or names of the record"
echo "PASS: remove clears the slot and the record is unchanged"
echo "PASS: ui:speaker-links"
