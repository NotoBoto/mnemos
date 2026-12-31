#!/usr/bin/env bash
# The app's integration tests on a running Android emulator
# (plan/AUTOTESTS.md, T1, part 2; docs/ARCHITECTURE.md, section 10,
# «Тестовый бэкенд приложения»). CI job «Integration tests (Android
# emulator)»; runs the same on a local emulator.
#
# Usage: tools/android_emulator_tests.sh <real-app.apk>
#   <real-app.apk>: a debug build of the real app (no test backend), for
#   the emulator's ABI. Installed next to the test-backend app, with
#   canaries in its data folder and where its key store keeps its keys;
#   after the tests the canaries must be as they were and the app still
#   installed: the test backend's wipe never reaches the real app.
#
# Only on an emulator (its serial and ro.kernel.qemu) where the real app
# is NOT installed: the script refuses otherwise, so a developer's
# emulator with a real profile is never overwritten (review A of PR 134,
# 1). The real app it installs is removed at the end, whatever happened.
#
# Each `flutter test` call on Android installs the app and removes it at
# the end, data included. Which app it removes, Flutter decides BEFORE it
# builds: from the APK an earlier build left in build/app/outputs/
# flutter-apk, else from the Gradle project without the test backend's
# suffix - the real app's id (seen on Flutter 3.41: the real app was
# removed). So the test-backend APK is built first and its id checked
# before every call; the canaries below catch any miss. So the restart scenario (two processes over the
# same data, channel_2_restart_test.dart) is Windows-only (CI job
# «Integration tests (Windows)»).
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 <real-app.apk>" >&2; exit 2; }
real_apk=$1
[ -f "$real_apk" ] || { echo "FAIL: no such file: $real_apk" >&2; exit 2; }
real=io.github.notoboto.mnemos
test_id=io.github.notoboto.mnemos.testbackend
define=--dart-define=MNEMOS_TEST_BACKEND=inmemory
root=$(cd "$(dirname "$0")/.." && pwd)

# With more than one device attached, ANDROID_SERIAL names the emulator.
serial=${ANDROID_SERIAL:-$(adb get-serialno)}
case "$serial" in
  emulator-*) export ANDROID_SERIAL=$serial ;;
  *) echo "FAIL: '$serial' is not an emulator" >&2; exit 2 ;;
esac
qemu=$(adb shell getprop ro.kernel.qemu | tr -d '\r')
[ "$qemu" = 1 ] || [ "$(adb shell getprop ro.boot.qemu | tr -d '\r')" = 1 ] \
  || { echo "FAIL: '$serial' does not report itself as an emulator" >&2; exit 2; }

fail() { echo "FAIL: $*" >&2; exit 1; }

sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-${LOCALAPPDATA:-}/Android/Sdk}}
aapt2=$(ls -d "$sdk"/build-tools/*/ | sort -V | tail -1)aapt2
apk_id() { "$aapt2" dump packagename "$1" | tr -d '\r'; }
[ "$(apk_id "$real_apk")" = "$real" ] || fail "$real_apk is not $real"
case "$(adb shell getprop ro.product.cpu.abi | tr -d '\r')" in
  x86_64) abi=android-x64 ;;
  arm64-v8a) abi=android-arm64 ;;
  *) fail "unknown emulator ABI" ;;
esac

# The real app and its canaries: the support folder's test-backend
# subfolder (the test backend's folder, if it were the same app) and the
# preferences file of flutter_secure_storage (the key store).
if adb shell pm list packages "$real" | tr -d '\r' | grep -qx "package:$real"; then
  echo "FAIL: $real is already installed on $serial: its data would be overwritten" >&2
  exit 2
fi
installed=0
cleanup() {
  [ "$installed" = 1 ] && adb uninstall "$real" > /dev/null 2>&1 || true
}
trap cleanup EXIT
adb install "$real_apk"
installed=1
adb shell "run-as $real sh -c 'mkdir -p files/test-backend shared_prefs && echo mnemos-canary > files/test-backend/canary && echo mnemos-canary > shared_prefs/FlutterSecureStorage.xml'"
canaries() {
  adb shell "run-as $real cat files/test-backend/canary shared_prefs/FlutterSecureStorage.xml" | tr -d '\r'
}
expected=$'mnemos-canary\nmnemos-canary'
[ "$(canaries)" = "$expected" ] || fail "the canaries were not planted"

cd "$root/app"
built=build/app/outputs/flutter-apk/app-debug.apk
flutter build apk --debug --target-platform "$abi" "$define"
# One file per call: each runs alone in a fresh install.
for t in key_isolation_test.dart channel_1_public_test.dart; do
  [ "$(apk_id "$built")" = "$test_id" ] \
    || fail "the last build is not $test_id: flutter test would remove another app"
  echo "::group::$t"
  flutter test "integration_test/$t" -d "$serial" "$define"
  echo "::endgroup::"
done

adb shell pm list packages "$real" | tr -d '\r' | grep -qx "package:$real" \
  || fail "the real app is gone"
[ "$(canaries)" = "$expected" ] || fail "the real app's canaries changed"
echo "OK: the real app and its canaries are untouched"

# It plants more files in the real app.
bash "$root/tools/check_android_backup_rules.sh" "$real_apk"
bash "$root/tools/android_transfer_test.sh"
# Last: it clears the real app's data.
bash "$root/tools/android_crash_test.sh"
