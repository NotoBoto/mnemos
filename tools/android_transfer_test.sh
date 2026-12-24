#!/usr/bin/env bash
# "Phone to phone" transfer on an emulator (plan/AUTOTESTS.md, row 2): Android's
# own backup engine with its local transport in device-transfer mode. Plants a
# file in every backup domain and asks for a transfer: the app must offer
# nothing. Called by tools/android_emulator_tests.sh, which has checked that the
# device is an emulator and that the app there is its own (a debug build).
#
# Usage: ANDROID_SERIAL=emulator-<port> tools/android_transfer_test.sh
#
# What the outcomes mean (API 34, checked on an APK without the rules):
#   "Transport rejected package": the app's agent walked its folders and
#     measured 0 bytes, the only case in which the local transport rejects;
#   "Success", "Size quota exceeded": files were on their way out;
#   "Backup is not allowed": the app took no part, the test proves nothing.
set -euo pipefail

case "${ANDROID_SERIAL:-}" in
  emulator-*) ;;
  *) echo "FAIL: ANDROID_SERIAL does not name an emulator" >&2; exit 2 ;;
esac
app=io.github.notoboto.mnemos
transport=com.android.localtransport/.LocalTransport
fail() { echo "FAIL: $*" >&2; exit 1; }
device() { adb shell "$@" | tr -d '\r'; }

enabled=$(device bmgr enabled)
old_transport=$(device bmgr list transports | sed -n 's/^ *\* //p')
cleanup() {
  adb shell bmgr wipe "$transport" "$app" > /dev/null 2>&1 || true
  adb shell settings delete secure backup_local_transport_parameters > /dev/null 2>&1 || true
  [ -z "$old_transport" ] || adb shell bmgr transport "$old_transport" > /dev/null 2>&1 || true
  case "$enabled" in *disabled*) adb shell bmgr enable false > /dev/null 2>&1 || true ;; esac
}
trap cleanup EXIT

adb shell bmgr enable true
for _ in $(seq 1 30); do
  transports=$(device bmgr list transports)
  grep -qF "$transport" <<<"$transports" && break
  sleep 1
done
device bmgr transport "$transport"
adb shell settings put secure backup_local_transport_parameters is_device_transfer=true

# Android backs up no app that was never started. The process is enough: the
# first frame can take long on a CI emulator.
adb shell am start -n "$app/.MainActivity"
for _ in $(seq 1 30); do
  pid=$(device pidof "$app" || true)
  [ -n "$pid" ] && break
  sleep 1
done
[ -n "$pid" ] || fail "the app did not start"
adb shell input keyevent KEYCODE_HOME

# One file in each of the nine domains. run-as does not reach the external
# folder; the shell user does, but the app must be able to read its file.
ce=/data/user/0/$app de=/data/user_de/0/$app
external=/sdcard/Android/data/$app/files/canary
files="$ce/app_canary/canary $ce/files/canary $ce/databases/canary $ce/shared_prefs/canary $de/app_canary/canary $de/files/canary $de/databases/canary $de/shared_prefs/canary"
adb shell "run-as $app sh -c 'for f in $files; do mkdir -p \${f%/*} && echo canary > \$f; done'"
adb shell "mkdir -p ${external%/*} && echo canary > $external && chmod 666 $external"
planted=$(device "run-as $app sh -c 'cat $files'; cat $external" | grep -c '^canary$' || true)
[ "$planted" = 9 ] || fail "$planted of 9 canaries were planted"

result=$(device bmgr backupnow "$app" | grep -F "Package $app with result:" || true)
echo "$result"
case "$result" in
  *"Transport rejected package"*) echo "OK: a device transfer takes nothing of the app" ;;
  *) fail "expected an empty transfer (see the outcomes above)" ;;
esac
