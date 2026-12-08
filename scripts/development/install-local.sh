#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
# shellcheck source=scripts/development/tcc-signing.sh
source scripts/development/tcc-signing.sh
# shellcheck source=scripts/development/app-lock.sh
source scripts/development/app-lock.sh
# shellcheck source=scripts/development/app-replace.sh
source scripts/development/app-replace.sh
unattended=0
case "${1:-}" in
  '') ;;
  --unattended) unattended=1 ;;
  *) echo 'Usage: install-local.sh [--unattended]' >&2; exit 2 ;;
esac
dict_app_lock || exit 75
app="$HOME/Applications/Dict Local AI.app"
app_session_state() (
    # shellcheck source=scripts/development/ui-data-dir-lib.sh
    source scripts/development/ui-data-dir-lib.sh
    ui_session_busy "$1"
)
quit_idle_app() {
    local pids pid state waited=0
    pids=$(/usr/bin/pgrep -x DictLocalAI || true)
    [[ -n "$pids" ]] || return 0
    if [[ "$unattended" != 1 || "$pids" == *$'\n'* ]]; then
        echo 'Quit every running copy of Dict Local AI and retry.' >&2; exit 75
    fi
    pid="$pids"
    state=$(app_session_state "$pid")
    if [[ "$state" != idle ]]; then
        echo "The running app (pid $pid) is $state: a recording or a meeting may be in progress. Not closing it." >&2
        exit 75
    fi
    /usr/bin/osascript -e 'tell application "Dict Local AI" to quit' >/dev/null 2>&1 || true
    while /usr/bin/pgrep -x DictLocalAI >/dev/null; do
        /bin/sleep 0.5
        waited=$((waited + 1))
        if (( waited > 30 )); then
            echo 'The running app did not quit in 15 s (unsaved changes?). Not forcing it.' >&2; exit 75
        fi
    done
    echo "Closed the idle app (pid $pid) before the update."
}
if [[ -e '/Applications/Dict Local AI.app' ]]; then
    echo 'A second copy was found in /Applications. Keep ~/Applications/Dict Local AI.app.' >&2
    echo 'Quit the app and remove the second copy manually. This operation leaves TCC grants intact.' >&2
    exit 78
fi
quit_idle_app
bash scripts/build/build.sh
quit_idle_app
/bin/mkdir -p "$HOME/Applications"
staging="$HOME/Applications/.Dict Local AI.staging.$$.app"
backup="$HOME/Applications/.Dict Local AI.backup.$$.app"
DICT_REPLACE_STAGING="$staging"
trap dict_app_replace_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
/usr/bin/ditto 'dist/Dict Local AI.app' "$staging"
dict_tcc_assert_stable_signature "$staging" || exit 77
dict_tcc_check_upgrade "$app" "$staging" || exit 77
dict_app_replace "$staging" "$app" "$backup" || exit 1
if [[ "$unattended" == 1 ]]; then
    echo 'Updated with TCC grants preserved. The app was not opened (unattended mode).'
    exit 0
fi
/usr/bin/open "$app"
echo 'Updated with TCC grants preserved. For meeting capture, grant System Audio Recording.'
