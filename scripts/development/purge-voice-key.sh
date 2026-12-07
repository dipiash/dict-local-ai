#!/bin/bash
set -uo pipefail
service=${1:?service}
keychain=${2:-$HOME/Library/Keychains/login.keychain-db}
account='voice-key-1'
security_bin=${SECURITY_BIN:-/usr/bin/security}
manual="Remove it by hand: open Keychain Access, choose the login keychain, search for \"$service\" and delete the item."
fail() { echo "Voice key removal is not confirmed: $1. $manual" >&2; exit 1; }
[[ -f $keychain ]] || fail "the keychain file $keychain does not exist"
present() {
    local err
    err=$("$security_bin" find-generic-password -s "$service" -a "$account" "$keychain" 2>&1 >/dev/null)
    local code=$?
    [[ $code -eq 0 ]] && return 0
    [[ $code -eq 44 && $err == *'could not be found in the keychain'* ]] && return 1
    fail "the lookup failed (exit $code: $err)"
}
for _ in 1 2 3 4 5; do
    present || break
    "$security_bin" delete-generic-password -s "$service" -a "$account" "$keychain" >/dev/null 2>&1 || true
done
if present; then fail "the record is still there"; fi
echo "Voice key record removed: $service"
