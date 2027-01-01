#!/usr/bin/env bash
# Crashes of the real app on an Android emulator (requirements 8.6;
# docs/ARCHITECTURE.md, section 6). Android itself makes them, nothing in
# the app does: `am crash` throws an uncaught exception into it, `kill
# -SEGV` ends it as a crash of native code. The next start must take what
# the crash left into the log and offer the report. A process without an
# activity must leave the mark of its crash too.
#
# Usage: tools/android_crash_test.sh   (from android_emulator_tests.sh)
#
# Only on an emulator, with a debug build of the app installed (its log
# goes to logcat, `run-as` works). ITS DATA ARE CLEARED.
set -euo pipefail

app=io.github.notoboto.mnemos
serial=${ANDROID_SERIAL:-$(adb get-serialno)}
case "$serial" in
  emulator-*) export ANDROID_SERIAL=$serial ;;
  *) echo "FAIL: '$serial' is not an emulator" >&2; exit 2 ;;
esac

fail() { echo "FAIL: $*" >&2; adb logcat -d -s flutter AndroidRuntime | tail -40 >&2; exit 1; }
log() { adb logcat -d -s flutter | tr -d '\r'; }
mark() { adb shell "run-as $app cat files/diag/native_crash 2>/dev/null" | tr -d '\r' || true; }
running() { adb shell pidof "$app" > /dev/null; }
# until_ok <what> <command...>: at most 60 s.
until_ok() {
  local what=$1 end=$((SECONDS + 60))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || fail "not within 60 s: $what"
    sleep 1
  done
}
gone() { ! running; }
says() { grep -q -F -e "$1" <<< "$(log)"; }
start() {
  adb logcat -c
  adb shell am start -W -n "$app/.MainActivity" > /dev/null
}
seen_exits() { [ -n "$(adb shell "run-as $app cat files/diag/exit_seen 2>/dev/null" | tr -d '\r')" ]; }
offered() {
  adb shell uiautomator dump /sdcard/mnemos-ui.xml > /dev/null 2>&1 || return 1
  adb shell cat /sdcard/mnemos-ui.xml 2>/dev/null | grep -q -F -e "$offer_en" -e "$offer_ru"
}
offer_en='Last time Mnemos ran into an error'
offer_ru='В прошлый раз в Mnemos произошла ошибка'

adb shell settings put global hide_error_dialogs 1
adb shell pm clear "$app" > /dev/null
start
until_ok 'the first start remembers the time' seen_exits

echo "1. an uncaught exception"
adb shell am crash "$app"
until_ok 'the app is gone' gone
left=$(mark)
[ "$(head -1 <<< "$left")" = 'mnemos-crash 1 java' ] || fail "no mark of the handler: $left"
grep -q '^ex android\.' <<< "$left" || fail "no exception in the mark: $left"
grep -q '^at ' <<< "$left" || fail "no frames in the mark: $left"
start
until_ok 'the entry of the handler' says 'mnemos.diag error last run: native crash'
until_ok 'the entry of the exit reason' says 'mnemos.diag error last run: process exit'
[ -z "$(mark)" ] || fail 'the mark was not taken'
until_ok 'the offer of the report' offered

echo "2. a crash of native code"
adb shell "run-as $app kill -SEGV $(adb shell pidof "$app" | tr -d '\r')"
until_ok 'the app is gone' gone
start
until_ok 'the entry of the exit reason' says 'mnemos.diag error last run: process exit'
! says 'last run: native crash' || fail 'a mark of the Java handler after a native crash'
until_ok 'the offer of the report' offered

echo "3. an uncaught exception in a process without an activity"
# As a service or WorkManager starts it: here the receiver of
# androidx.profileinstaller, which the shell may call.
adb shell am force-stop "$app"
until_ok 'the app is gone' gone
adb shell am broadcast --include-stopped-packages \
  -a androidx.profileinstaller.action.SKIP_FILE \
  -n "$app/androidx.profileinstaller.ProfileInstallReceiver" > /dev/null
until_ok 'the process without an activity' running
activities=$(adb shell dumpsys activity activities) || fail 'dumpsys failed'
[ -n "$activities" ] || fail 'dumpsys gave nothing'
! grep -q "ActivityRecord{.*$app/" <<< "$activities" || fail 'an activity runs'
[ -z "$(mark)" ] || fail 'a mark before the crash'
adb shell am crash "$app"
until_ok 'the app is gone' gone
[ "$(mark | head -1)" = 'mnemos-crash 1 java' ] || fail "no mark without an activity: $(mark)"

adb shell rm -f /sdcard/mnemos-ui.xml
echo "OK: the crashes are in the log of the next start, and the report is offered; one without an activity leaves its mark"
