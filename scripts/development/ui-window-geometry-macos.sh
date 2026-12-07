#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=/dev/null
source ./ui-data-dir-lib.sh
ui_start
ui_osascript <<'APPLESCRIPT'
on assertClose(actualSize, expectedSize, scenario)
  set differenceWidth to (item 1 of actualSize) - (item 1 of expectedSize)
  set differenceHeight to (item 2 of actualSize) - (item 2 of expectedSize)
  if differenceWidth < 0 then set differenceWidth to -differenceWidth
  if differenceHeight < 0 then set differenceHeight to -differenceHeight
  if (differenceWidth > 3) or (differenceHeight > 3) then
    error scenario & ": changed from " & (expectedSize as text) & " to " & (actualSize as text)
  end if
end assertClose

tell application "System Events"
  tell (first process whose unix id is uiPid)
    set frontmost to true
    if (count of windows) < 1 then error "Workspace window is missing"
    set originalSize to size of front window
  end tell
  try
    my requireFront()
    keystroke "2" using {command down}
    delay 1
    tell (first process whose unix id is uiPid) to set afterFiles to size of front window
    my assertClose(afterFiles, originalSize, "Opening Files")

    my requireFront()
    keystroke "4" using {command down}
    delay 1
    tell (first process whose unix id is uiPid) to set afterHistory to size of front window
    my assertClose(afterHistory, originalSize, "Opening History")

    my requireFront()
    keystroke "5" using {command down}
    delay 1
    tell (first process whose unix id is uiPid) to set afterSettings to size of front window
    my assertClose(afterSettings, originalSize, "Opening Settings")

    set targetHeight to item 2 of originalSize
    if targetHeight > 630 then
      set targetHeight to targetHeight - 60
    else
      set targetHeight to targetHeight + 60
    end if
    set targetSize to {item 1 of originalSize, targetHeight}
    tell (first process whose unix id is uiPid) to set size of front window to targetSize
    delay 1
    tell (first process whose unix id is uiPid) to set afterFirstResize to size of front window
    my assertClose(afterFirstResize, targetSize, "First vertical resize")

    my requireFront()
    keystroke "2" using {command down}
    delay 1
    tell (first process whose unix id is uiPid) to set afterResizeAndFiles to size of front window
    my assertClose(afterResizeAndFiles, targetSize, "Files after manual resize")
  on error messageText number errorNumber
    tell (first process whose unix id is uiPid) to set size of front window to originalSize
    error messageText number errorNumber
  end try
  tell (first process whose unix id is uiPid) to set size of front window to originalSize
end tell
APPLESCRIPT
echo "PASS: section transitions and first resize preserve window dimensions"
