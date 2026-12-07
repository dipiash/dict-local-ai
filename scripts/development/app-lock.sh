#!/bin/bash
DICT_APP_LOCK="${DICT_TEST_APP_LOCK:-$HOME/Library/Caches/dict-local-ai/app.lock}"

dict_app_lock_fd() {
  /usr/bin/perl -MFcntl=:flock -e '
    open(my $h, ">&=", $ARGV[0]) or exit 3;
    my @fd = stat($h); my @file = stat($ARGV[1]);
    exit 3 unless @file && $fd[0] == $file[0] && $fd[1] == $file[1];
    flock($h, LOCK_EX | LOCK_NB) or exit 75;' "$1" "$DICT_APP_LOCK"
}

dict_app_lock() {
  local status=3
  /bin/mkdir -p "${DICT_APP_LOCK%/*}"
  if [[ "${DICT_APP_LOCK_FD:-}" =~ ^[0-9]+$ ]]; then
    dict_app_lock_fd "$DICT_APP_LOCK_FD" && return 0
    status=$?
  fi
  if [[ "$status" == 3 ]]; then
    exec 9>>"$DICT_APP_LOCK"
    if dict_app_lock_fd 9; then
      DICT_APP_LOCK_FD=9
      export DICT_APP_LOCK_FD
      return 0
    fi
  fi
  echo 'Another install or UI run uses the installed app. Try again when it ends.' >&2
  return 75
}
