#!/bin/bash
DICT_REPLACE_DONE=0
DICT_REPLACE_MOVED=0
DICT_REPLACE_STAGING=""
DICT_REPLACE_APP=""
DICT_REPLACE_BACKUP=""

dict_app_verify() { /usr/bin/codesign --verify --deep --strict "$1"; }
dict_app_register() {
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$1"
}

dict_app_replace_cleanup() {
  /bin/rm -rf "$DICT_REPLACE_STAGING"
  [[ "$DICT_REPLACE_DONE" == 1 || -z "$DICT_REPLACE_APP" ]] && return 0
  if [[ "$DICT_REPLACE_MOVED" == 1 ]]; then /bin/rm -rf "$DICT_REPLACE_APP"; fi
  if [[ -d "$DICT_REPLACE_BACKUP" && ! -e "$DICT_REPLACE_APP" ]]; then
    /bin/mv "$DICT_REPLACE_BACKUP" "$DICT_REPLACE_APP"
  fi
}

dict_app_replace() {
  DICT_REPLACE_STAGING="$1"
  DICT_REPLACE_APP="$2"
  DICT_REPLACE_BACKUP="$3"
  if [[ -d "$DICT_REPLACE_APP" ]]; then /bin/mv "$DICT_REPLACE_APP" "$DICT_REPLACE_BACKUP" || return 1; fi
  DICT_REPLACE_MOVED=1
  if ! /bin/mv "$DICT_REPLACE_STAGING" "$DICT_REPLACE_APP"; then
    echo 'Replacement failed. The previous copy will be restored.' >&2
    return 1
  fi
  if ! dict_app_verify "$DICT_REPLACE_APP"; then
    echo 'The installed app failed verification. Restoring the previous copy.' >&2
    return 1
  fi
  dict_app_register "$DICT_REPLACE_APP" || return 1
  DICT_REPLACE_DONE=1
  /bin/rm -rf "$DICT_REPLACE_BACKUP"
}
