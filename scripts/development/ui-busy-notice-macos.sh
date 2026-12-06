#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=/dev/null
source ./ui-data-dir-lib.sh
# shellcheck disable=SC2034
UI_SEED_MODELS=1
ui_start
ui_wait_for_models ultra nemotron
LOG_FILE="$UI_LOG_FILE"
count_rejected() { grep -c '\[dictation\] start_rejected.*busy=meeting' "$LOG_FILE" || true; }
BEFORE="$(count_rejected)"

ui_osascript <<'APPLESCRIPT'
-- SwiftUI buttons have no AXTitle, so the panel is the window that holds the finish button's identifier.
on panelFinish()
  tell application "System Events"
    tell (first process whose unix id is uiPid)
      -- "entire contents" works only when stored in a variable first, as in findById.
      repeat with i from 1 to (count of windows)
        set w to window i
        try
          set els to entire contents of w
          repeat with uiItem in els
            try
              if (value of attribute "AXIdentifier" of uiItem) is "meeting-panel-finish" then return {w, uiItem}
            end try
          end repeat
        end try
      end repeat
    end tell
  end tell
  return missing value
end panelFinish

on panelWindow()
  set found to my panelFinish()
  if found is missing value then return missing value
  return item 1 of found
end panelWindow

on panelHasNotice()
  set w to my panelWindow()
  if w is missing value then return false
  tell application "System Events"
    tell (first process whose unix id is uiPid)
      set els to entire contents of w
      repeat with t in els
        try
          set s to value of t as text
          if s contains "Dictation is not available" or s contains "диктовка недоступна" then return true
        end try
      end repeat
    end tell
  end tell
  return false
end panelHasNotice

on bottomEdge(w)
  tell application "System Events"
    tell (first process whose unix id is uiPid)
      set p to position of w
      set z to size of w
      return (item 2 of p) + (item 2 of z)
    end tell
  end tell
end bottomEdge

on finishMeeting()
  set found to my panelFinish()
  if found is missing value then return
  tell application "System Events" to click (item 2 of found)
end finishMeeting

tell application "System Events"
  tell (first process whose unix id is uiPid)
    set frontmost to true
    if (count of windows) < 1 then error "No workspace window"
  end tell
end tell
if my panelWindow() is not missing value then error "A meeting is already running; refusing to touch it"

-- 1. Start a meeting from the Meetings tab.
tell application "System Events"
  my requireFront()
  keystroke "3" using {command down}
  delay 1
end tell
-- SwiftUI buttons have no AXTitle, so find the button by its identifier; the new section can take a few seconds.
set startButton to my waitById("meeting-start", 20)
tell application "System Events" to click startButton

try
  set started to false
  repeat 60 times
    if my panelWindow() is not missing value then
      set started to true
      exit repeat
    end if
    delay 0.5
  end repeat
  if not started then error "Meeting panel did not appear within 30 s"
  delay 1

  -- 2. Drag the panel to another place and remember where it is.
  set w to my panelWindow()
  tell application "System Events"
    tell (first process whose unix id is uiPid)
      set oldPos to position of w
      set newX to (item 1 of oldPos)
      if newX > 400 then
        set newX to newX - 300
      else
        set newX to newX + 300
      end if
      set newY to (item 2 of oldPos)
      if newY > 400 then
        set newY to newY - 250
      else
        set newY to newY + 40
      end if
      set position of w to {newX, newY}
    end tell
  end tell
  delay 0.5
  set w to my panelWindow()
  set movedBottom to my bottomEdge(w)
  tell application "System Events" to tell (first process whose unix id is uiPid) to set movedPos to position of w
  if (item 1 of movedPos) is (item 1 of oldPos) and (item 2 of movedPos) is (item 2 of oldPos) then error "Panel did not move"

  -- 3. Dictation attempt through the menu bar item (no Fn needed).
  tell application "System Events"
    tell (first process whose unix id is uiPid)
      click menu bar item 1 of menu bar 2
      click (first menu item of menu 1 of menu bar item 1 of menu bar 2 whose name is "Hands-free Recording" or name is "Запись без удержания")
    end tell
  end tell
  set clickedAt to (current date)

  -- 4. The notice shows, the panel stays, the notice goes after about 3 s.
  set seen to false
  repeat 12 times
    if my panelHasNotice() then
      set seen to true
      exit repeat
    end if
    delay 0.2
  end repeat
  if not seen then error "Busy notice did not appear in the meeting panel (is dictation enabled?)"
  set w to my panelWindow()
  set noticeBottom to my bottomEdge(w)
  set drift to noticeBottom - movedBottom
  if drift < 0 then set drift to -drift
  tell application "System Events" to tell (first process whose unix id is uiPid) to set noticeFrame to {position of w, size of w}
  if drift > 2 then error "Panel bottom edge moved by " & drift & " pt when the notice appeared (moved to " & (movedPos as text) & ", bottom before " & movedBottom & ", with notice " & (noticeFrame as text) & ")"
  repeat while ((current date) - clickedAt) < 5
    delay 0.2
  end repeat
  if my panelHasNotice() then error "Busy notice is still shown 5 s after the attempt"
on error messageText number errorNumber
  my finishMeeting()
  error messageText number errorNumber
end try

-- 5. Stop the meeting. The saved record stays in History; the test does not delete it.
my finishMeeting()
delay 1
APPLESCRIPT

AFTER="$(count_rejected)"
if [[ "$AFTER" -le "$BEFORE" ]]; then
  ui_fail "no 'dictation start_rejected ... busy=meeting' line in $LOG_FILE"
fi
echo "PASS: busy notice shown, panel kept its place, notice went away, log line present"
echo "NOTE: tray menu was used instead of the Fn key, so the hotkey path itself is not verified"
echo "NOTE: the test meeting is saved only in the temp data folder, which is removed after a pass"
