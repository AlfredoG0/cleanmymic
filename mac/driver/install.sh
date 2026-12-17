#!/bin/sh
# Installs the virtual mic for all users. Core Audio restarts after a successful
# replacement, so all sound stops briefly. To uninstall: ./install.sh remove
set -eu
unset CDPATH
cd -P "$(dirname "$0")"
case "$#:${1:-}" in
  0:) action=install ;;
  1:remove) action=remove ;;
  *) echo "Usage: $0 [remove]" >&2; exit 2 ;;
esac

# Pass the transaction as a quoted argument, not a mutable script in /tmp.
# The privileged shell only works in the fixed, physical HAL directory.
driver_transaction() {
  cat <<'TRANSACTION'
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
fail() { echo "$*" >&2; exit 1; }
action=$1
source_driver=$2
expected_hash=$3
hal=/Library/Audio/Plug-Ins/HAL
test "$(cd -P "$hal" && pwd)" = "$hal" || fail "Unexpected HAL directory."
target="$hal/CleanMyMic.driver"
check_driver() {
  test -d "$1" && test ! -L "$1" || fail "Unexpected driver: $1"
  unusual=$(find "$1" ! -type d ! -type f -print -quit)
  test -z "$unusual" || fail "Unexpected file type: $unusual"
  plist="$1/Contents/Info.plist"
  test "$(plutil -extract CFBundleIdentifier raw "$plist")" = dev.vaze.CleanMyMic.driver &&
    test "$(plutil -extract CFBundleExecutable raw "$plist")" = CleanMyMic &&
    test "$(plutil -extract CFBundlePackageType raw "$plist")" = BNDL ||
    fail "Unexpected driver bundle: $1"
}
verify_candidate() {
  check_driver "$1"
  codesign --verify --deep --strict "$1"
  actual_hash=$(codesign -d --verbose=4 "$1" 2>&1 | awk -F= '/^CandidateCDHashFull sha256=/ {print $2}')
  test -n "$expected_hash" && test "$actual_hash" = "$expected_hash" ||
    fail "Driver signature changed during installation."
}

test ! -L "$target" || fail "Refusing a driver symlink."
if [ -e "$target" ]; then check_driver "$target"; fi
case "$action" in
  remove) test -d "$target" || exit 0 ;;
  install) test -d "$source_driver" && test ! -L "$source_driver" || fail "Missing driver." ;;
  *) fail "Invalid action." ;;
esac
stage=$(mktemp -d "$hal/.cleanmymic.XXXXXX")
pending="$stage/CleanMyMic.driver"
previous="$stage/previous.driver"
candidate_inode=''
finish() {
  status=$?
  trap - EXIT HUP INT TERM
  if [ "$status" != 0 ]; then
    if [ -n "$candidate_inode" ] && [ "$(stat -f '%d:%i' "$target" 2>/dev/null || true)" = "$candidate_inode" ]; then
      mv "$target" "$stage/rejected.driver" || exit 1
    fi
    if [ -d "$previous" ]; then
      [ ! -e "$target" ] && [ ! -L "$target" ] && mv "$previous" "$target" ||
        fail "Restore the previous driver from $previous"
    fi
  fi
  rm -rf -- "$stage"
  exit "$status"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM
if [ "$action" = install ]; then
  cp -RP "$source_driver" "$pending"
  check_driver "$pending"
  chown -RP root:wheel "$pending"
  chmod -R u=rwX,go=rX "$pending"
  verify_candidate "$pending"
  candidate_inode=$(stat -f '%d:%i' "$pending")
fi
test ! -L "$target" || fail "Refusing a driver symlink."
if [ -e "$target" ]; then
  check_driver "$target"
  mv "$target" "$previous"
fi
if [ "$action" = install ]; then
  mv "$pending" "$target"
  verify_candidate "$target"
fi
killall -9 coreaudiod
TRANSACTION
}
transaction=$(driver_transaction)

source_driver=''
expected_hash=''
if [ "$action" = install ]; then
  driver=build/CleanMyMic.driver
  test ! -L build && test -d "$driver" && test ! -L "$driver" || {
    echo 'Run ./build.sh first. Symlinks are not accepted.' >&2
    exit 1
  }
  # Administrator scripts may not have access to a checkout in ~/Documents.
  scratch=$(mktemp -d /private/tmp/cleanmymic.XXXXXX)
  trap 'rm -rf -- "$scratch"' EXIT
  trap 'exit 1' HUP INT TERM
  source_driver="$scratch/CleanMyMic.driver"
  cp -RP "$driver" "$source_driver"
  test "$(plutil -extract CFBundleIdentifier raw "$source_driver/Contents/Info.plist")" = dev.vaze.CleanMyMic.driver
  lipo "$source_driver/Contents/MacOS/CleanMyMic" -verify_arch arm64
  codesign --verify --strict --deep "$source_driver"
  expected_hash=$(codesign -d --verbose=4 "$source_driver" 2>&1 | awk -F= '/^CandidateCDHashFull sha256=/ {print $2}')
  test -n "$expected_hash" || { echo "Missing driver signature hash." >&2; exit 1; }
fi
/usr/bin/osascript - "$transaction" "$action" "$source_driver" "$expected_hash" <<'APPLESCRIPT'
on run argv
    set commandLine to "/bin/sh -c " & quoted form of (item 1 of argv) & " cleanmymic"
    repeat with argumentValue in items 2 thru 4 of argv
        set commandLine to commandLine & " " & quoted form of (argumentValue as text)
    end repeat
    do shell script commandLine with administrator privileges
end run
APPLESCRIPT
