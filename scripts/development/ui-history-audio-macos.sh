#!/usr/bin/env bash
# Checks listening in History on a seeded test data folder: Listen button and per-segment play buttons.
# Facts come from the screen and from the log of the test copy.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=/dev/null
source ./ui-data-dir-lib.sh
export UI_FIXTURE_REPEAT=9
ui_start

STARTED='history-audio] play_started'
ENDED='history-audio] play_ended'

NAV="$(ui_log_count 'section_selected section=history')"
ui_osascript <<'APPLESCRIPT'
my openSection("4", {"UI test recording"}, "History")
my clickText({"UI test recording"})
APPLESCRIPT
ui_wait_for_log_event 'section_selected section=history' "$NAV" 10 || ui_fail "History was not opened"
ui_wait_for_log_event 'history-ui] draft_selected has_selection=true' 0 10 || ui_fail "The seeded record was not selected"
echo "PASS: History opens and the seeded record is selected"

# 1. Listen button on the toolbar starts and stops the sound.
BEFORE="$(ui_log_count "$STARTED")"
ui_osascript <<'APPLESCRIPT'
set b to my waitByAttr("AXButton", "AXHelp", {"Listen", "Stop", "Прослушать", "Остановить"}, 10)
my requireFront()
tell application "System Events" to click b
APPLESCRIPT
ui_wait_for_log_event "$STARTED" "$BEFORE" 10 || ui_fail "No play_started after the Listen button"
echo "PASS: Listen button starts the sound"
END_BEFORE="$(ui_log_count "$ENDED")"
ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitByAttr("AXButton", "AXHelp", {"Listen", "Stop", "Прослушать", "Остановить"}, 5))
APPLESCRIPT
ui_wait_for_log_event "$ENDED" "$END_BEFORE" 10 || ui_fail "No play_ended after the second press"
echo "PASS: second press stops the sound"

# 2. Play button next to the first segment starts the sound from the segment.
BEFORE="$(ui_log_count "$STARTED")"
ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("history-segment-play-0", 10))
APPLESCRIPT
ui_wait_for_log_event "$STARTED" "$BEFORE" 10 || ui_fail "No play_started after the segment button"
echo "PASS: segment play button starts the sound"

# 3. The record plays, so one slider step (AX increment, like an arrow key) is a seek.
SEEKS="$(ui_log_count 'history-audio] play_seek.*source=slider')"
ui_osascript <<'APPLESCRIPT'
set theSlider to my waitByAttr("AXSlider", "AXDescription", {"Playback position", "Позиция воспроизведения"}, 10)
my requireFront()
tell application "System Events" to perform action "AXIncrement" of theSlider
APPLESCRIPT
ui_wait_for_log_event 'history-audio] play_seek.*source=slider' "$SEEKS" 10 || ui_fail "No play_seek after a slider step"
echo "PASS: slider step seeks (play_seek source=slider)"

ui_fail_with_log() {
  echo "--- last history-ui and history-audio lines of the test copy ---" >&2
  grep -E 'history-(ui|audio)\]' "$UI_LOG_FILE" | tail -n 15 >&2 || true
  ui_fail "$*"
}
press_arrow() {
  local seeks arrows x y measured from to elapsed
  seeks="$(ui_log_count 'history-audio] play_seek.*source=slider')"
  arrows="$(ui_log_count 'history-ui] arrow_key.*playing=true handled=true')"
  read -r x y < <(ui_slider_point 0.9)
  measured="$(ui_slider_arrow "$1" "$x" "$y")" || ui_fail_with_log "The $2 arrow was not sent"
  read -r from to elapsed <<<"$measured"
  ui_wait_for_log_event 'history-ui] arrow_key.*playing=true handled=true' "$arrows" 10 || ui_fail_with_log "The $2 arrow was not taken by the panel"
  ui_wait_for_log_event 'history-audio] play_seek.*source=slider' "$seeks" 10 || ui_fail_with_log "No play_seek after the $2 arrow"
  awk -v e="$elapsed" 'BEGIN { exit !(e <= 1.5) }' || ui_fail_with_log "The measurement took too long: $elapsed s between the two readings"
  if [[ "$2" == right ]]; then
    awk -v a="$from" -v b="$to" -v e="$elapsed" 'BEGIN { exit !((b - a) - e >= 3) }' || ui_fail_with_log "The sound did not jump forward after the right arrow: $from -> $to s in $elapsed s"
  else
    awk -v a="$from" -v b="$to" -v e="$elapsed" 'BEGIN { exit !((b - a) - e <= -3) }' || ui_fail_with_log "The sound did not jump back after the left arrow: $from -> $to s in $elapsed s"
  fi
  echo "PASS: $2 arrow jumped the slider value $from -> $to s in $elapsed s"
}

BEFORE="$(ui_log_count 'history-audio] play_(started|seek)')"
ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("history-segment-play-0", 10))
APPLESCRIPT
ui_wait_for_log_event 'history-audio] play_(started|seek)' "$BEFORE" 10 || ui_fail_with_log "No play_started after the segment button before the slider click"
DURATION="$(grep -E 'history-audio\] play_started' "$UI_LOG_FILE" | tail -1 | sed -E 's/.*duration=([0-9.]+).*/\1/')"
awk -v d="$DURATION" 'BEGIN { exit !(d >= 50) }' || ui_fail "The fixture is too short for a seek test: duration=$DURATION"
CLICKS="$(ui_log_count 'history-ui] click')"
read -r X Y < <(ui_slider_point 0.3)
ui_slider_click "$X" "$Y" || ui_fail_with_log "The click on the slider was not sent"
ui_wait_for_log_event 'history-ui] click' "$CLICKS" 10 || ui_fail_with_log "The click on the slider did not reach the History window"
echo "PASS: a real click on the slider reaches the History window"
sleep 1
press_arrow 124 right
press_arrow 123 left

FIELD_AS='
set theField to missing value
tell application "System Events"
  tell (first process whose unix id is uiPid)
    set els to entire contents of front window
    repeat with uiItem in els
      try
        set theRole to (value of attribute "AXRole" of uiItem) as text
        if theRole is "AXTextField" or theRole is "AXTextArea" then
          set theField to contents of uiItem
          exit repeat
        end if
      end try
    end repeat
  end tell
end tell
if theField is missing value then error "No segment text field was found"'
SEGMENT_BEFORE="$(ui_osascript_out <<APPLESCRIPT
$FIELD_AS
tell application "System Events" to return (value of theField) as text
APPLESCRIPT
)"
ENDS="$(ui_log_count "$ENDED")"
FIELD_ARROWS="$(ui_log_count 'history-ui] arrow_key.*focus=textInput.*handled=false')"
SEEKS="$(ui_log_count 'history-audio] play_seek')"
ui_osascript <<APPLESCRIPT
my requireFront()
$FIELD_AS
tell application "System Events" to set focused of theField to true
delay 0.5
APPLESCRIPT
ui_key 0 AXTextField || ui_fail_with_log "Typing was not sent: the segment field has no focus"
SEGMENT_TYPED="$(ui_osascript_out <<APPLESCRIPT
$FIELD_AS
tell application "System Events" to return (value of theField) as text
APPLESCRIPT
)"
[[ "$SEGMENT_TYPED" != "$SEGMENT_BEFORE" ]] || ui_fail_with_log "Typing did not change the segment text"
echo "PASS: typed in the segment while the sound plays"
ui_key 124 AXTextField || ui_fail_with_log "The arrow was not sent: the segment field has no focus"
ui_wait_for_log_event 'history-ui] arrow_key.*focus=textInput.*handled=false' "$FIELD_ARROWS" 10 || ui_fail_with_log "The arrow in the text field was not left to the field"
[[ "$(ui_log_count 'history-audio] play_seek')" -eq "$SEEKS" ]] || ui_fail_with_log "An arrow in the text field moved the sound"
[[ "$(ui_log_count "$ENDED")" -eq "$ENDS" ]] || ui_fail_with_log "Typing stopped the sound"
echo "PASS: arrows inside the text field do not seek and typing does not stop the sound"
CLICKS="$(ui_log_count 'history-ui] click.*focus=textInput.*released=true')"
read -r X Y < <(ui_slider_point 0.6)
ui_slider_click "$X" "$Y" || ui_fail_with_log "The click outside the field was not sent"
ui_wait_for_log_event 'history-ui] click.*focus=textInput.*released=true' "$CLICKS" 10 || ui_fail_with_log "The click outside did not leave the text field"
SEGMENT_AFTER="$(ui_osascript_out <<APPLESCRIPT
$FIELD_AS
tell application "System Events" to return (value of theField) as text
APPLESCRIPT
)"
[[ "$SEGMENT_AFTER" == "$SEGMENT_TYPED" ]] || ui_fail_with_log "The typed text did not stay after leaving the field"
[[ "$(ui_log_count "$ENDED")" -eq "$ENDS" ]] || ui_fail_with_log "The sound stopped while the text was edited"
echo "PASS: the typed character stays in the segment after leaving the field"
press_arrow 124 right
echo "PASS: after leaving the field the arrows seek again"

BEFORE="$(ui_log_count 'history-audio] play_(started|seek)')"
ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitById("history-segment-play-1", 10))
APPLESCRIPT
ui_wait_for_log_event 'history-audio] play_(started|seek)' "$BEFORE" 10 || ui_fail "No play_started or play_seek after the second segment button"
echo "PASS: second segment button plays from its segment"

# Slider drag, setting its value, and typing in a segment while the sound plays, are manual checks: see docs/testing.md.
ui_osascript <<'APPLESCRIPT'
my requireFront()
tell application "System Events" to click (my waitByAttr("AXButton", "AXHelp", {"Listen", "Stop", "Прослушать", "Остановить"}, 5))
APPLESCRIPT
echo "PASS: ui:history-audio"
