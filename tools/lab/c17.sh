#!/usr/bin/env bash
# Check 17 (plan/STAGE_01.md): original photo bytes on Android.
# Makes a JPEG with GPS tags (fixed public coordinates) on the PC, pushes it to
# the phone, lets MediaStore index it and runs the Lab check twice: with
# ACCESS_MEDIA_LOCATION granted and revoked. Needs the Lab APK installed
# (tools/lab/run.sh android-install) and ffmpeg, python on the PC.
# Results: lines "MNEMOS_LAB result" in logcat. The photo is removed at the end.
set -euo pipefail
export MSYS_NO_PATHCONV=1
root="$(cd "$(dirname "$0")/../.." && pwd)"
adb="${ADB:-${LOCALAPPDATA:-}/Android/Sdk/platform-tools/adb.exe}"
[ -x "$adb" ] || adb=adb
pkg=io.github.notoboto.mnemos.lab
name=mnemos_gps_test.jpg
remote=/sdcard/Pictures/MnemosLab/$name
tmp="$(mktemp -d)"
# Native Windows tools need a Windows path (MSYS_NO_PATHCONV is on for adb).
command -v cygpath >/dev/null && tmp="$(cygpath -m "$tmp")" && root="$(cygpath -m "$root")"
trap 'rm -rf "$tmp"' EXIT

ffmpeg -loglevel error -y -f lavfi -i testsrc2=size=1600x1200 -frames:v 1 "$tmp/plain.jpg"
sha="$(python "$root/tools/lab/gps_jpeg.py" "$tmp/plain.jpg" "$tmp/$name")"
echo "PC file sha256: $sha"
"$adb" shell mkdir -p /sdcard/Pictures/MnemosLab
"$adb" push "$tmp/$name" "$remote" >/dev/null
"$adb" shell content call --method scan_file --uri content://media --arg "$remote" >/dev/null 2>&1 ||
  "$adb" shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d "file://$remote" >/dev/null
sleep 3

run() {
  "$adb" logcat -c
  "$adb" shell am start -S -n "$pkg/.MainActivity" \
    --es lab_args "'--lab --lab-run=17 --lab-param=name=$name --lab-param=sha256=$sha'" >/dev/null
  for _ in $(seq 1 30); do
    sleep 1
    line="$("$adb" logcat -d -s flutter | grep 'MNEMOS_LAB result' || true)"
    [ -n "$line" ] && { echo "$1: ${line#*MNEMOS_LAB result }"; return; }
  done
  echo "$1: no result" >&2
}

"$adb" shell pm grant "$pkg" android.permission.READ_MEDIA_IMAGES
"$adb" shell pm grant "$pkg" android.permission.ACCESS_MEDIA_LOCATION
run "with ACCESS_MEDIA_LOCATION"
"$adb" shell pm revoke "$pkg" android.permission.ACCESS_MEDIA_LOCATION
run "without ACCESS_MEDIA_LOCATION"
"$adb" shell rm -f "$remote"
"$adb" shell content call --method scan_file --uri content://media --arg "$remote" >/dev/null 2>&1 || true
