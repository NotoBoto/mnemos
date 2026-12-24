#!/usr/bin/env bash
# Android copies nothing of the app off the phone: neither to the cloud nor to
# another phone (docs/ARCHITECTURE.md, the paragraph on the profile keys).
#
# Usage: tools/check_android_backup_rules.sh <app.apk>
#
# Reads the built APK (merged manifest, compiled rules), not the sources: a
# library or a build type can override the manifest. The rules must be exactly
# "every domain, whole, excluded": an <include> or a missing line fails.
set -euo pipefail

[ "$#" -eq 1 ] && [ -f "$1" ] || { echo "usage: $0 <app.apk>" >&2; exit 2; }
apk=$1
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-${LOCALAPPDATA:-}/Android/Sdk}}
aapt2=$(ls -d "$sdk"/build-tools/*/ | sort -V | tail -1)aapt2
fail() { echo "FAIL $apk: $*" >&2; exit 1; }

# All domains of FullBackup.java (getTokenForXmlDomain). Each on its own: an
# excluded root does not cover the others.
domains='root file database sharedpref external device_root device_file device_database device_sharedpref'
excludes() {
  for d in $domains; do
    printf 'E: exclude\nA: domain="%s"\nA: path="."\n' "$d"
  done
}

manifest=$("$aapt2" dump xmltree "$apk" --file AndroidManifest.xml | tr -d '\r')
resources=$("$aapt2" dump resources "$apk" | tr -d '\r')
grep -qE 'android:allowBackup\([^)]*\)=false' <<<"$manifest" \
  || fail "allowBackup is not false"

# check <manifest attribute> <expected tree>
check() {
  local id file actual
  id=$(sed -nE "s/.*android:$1\([^)]*\)=@(0x[0-9a-f]+).*/\1/p" <<<"$manifest")
  [ -n "$id" ] || fail "the manifest has no $1 file"
  # The path inside the APK: a release build renames it (res/xy.xml).
  file=$(grep -A1 "resource $id " <<<"$resources" \
    | sed -nE 's/.*\(file\) (res\/[^ ]+).*/\1/p')
  [ -n "$file" ] || fail "$1: no single file for resource $id"
  actual=$("$aapt2" dump xmltree "$apk" --file "$file" | tr -d '\r' \
    | sed -E 's/^ +//; s/ \(line=[0-9]+\)$//; s/ \(Raw: .*\)$//')
  diff <(printf '%s\n' "$2") <(printf '%s\n' "$actual") >&2 \
    || fail "$1 does not exclude exactly everything (< expected, > in the APK)"
}

check dataExtractionRules "E: data-extraction-rules
E: cloud-backup
$(excludes)
E: device-transfer
$(excludes)"
check fullBackupContent "E: full-backup-content
$(excludes)"
echo "OK: $apk excludes everything from backup and device transfer"
