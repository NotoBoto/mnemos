#!/usr/bin/env bash
# Builds and starts the Lab (plan/STAGE_01.md) with secrets from $MNEMOS_SECRETS
# (telegram.json, test_accounts.json; outside the repository).
#
#   tools/lab/run.sh windows-build            profile build of the Windows app
#   tools/lab/run.sh windows [lab args...]     start it: --lab-run=2 --lab-exit ...
#   tools/lab/run.sh android-install [profile|debug]   build an APK and install it
#   tools/lab/run.sh android [lab args...]     start the Lab on the phone
#
# Lab args: --lab-run=<id>[,<id>] --lab-param=<key>=<value> --lab-exit
# Results: %LOCALAPPDATA%\mnemos-dev\lab\results\<id>.json, log: lab\lab.log.
# On Windows run it from Git Bash.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
secrets="${MNEMOS_SECRETS:?MNEMOS_SECRETS is not set}"
# Next to the other secrets (it lists user_ids), never inside a checkout.
defines="$secrets/lab-defines.json"
adb="${ADB:-${LOCALAPPDATA:-}/Android/Sdk/platform-tools/adb.exe}"
[ -x "$adb" ] || adb=adb
pkg=io.github.notoboto.mnemos

build_args() {
  (cd "$root" && dart tools/lab/defines.dart "$defines" >&2)
  printf '%s\n' "--dart-define-from-file=$secrets/telegram.json" \
    "--dart-define-from-file=$defines"
}

cmd="${1:-}"
shift || true
case "$cmd" in
  windows-build)
    mapfile -t defs < <(build_args)
    (cd "$root/app" && flutter build windows --profile "${defs[@]}")
    ;;
  windows)
    exe="$root/app/build/windows/x64/runner/Profile/mnemos.exe"
    [ -x "$exe" ] || { echo "run: $0 windows-build" >&2; exit 2; }
    "$exe" --lab "$@"
    ;;
  android-install)
    mode="${1:-profile}"
    mapfile -t defs < <(build_args)
    (cd "$root/app" && flutter build apk "--$mode" --target-platform android-arm64 "${defs[@]}")
    "$adb" install -r "$root/app/build/app/outputs/flutter-apk/app-$mode.apk"
    ;;
  android)
    MSYS_NO_PATHCONV=1 "$adb" shell am start -S -n "$pkg/.MainActivity" \
      --es lab_args "'--lab $*'"
    ;;
  *)
    sed -n '2,13p' "$0"
    exit 2
    ;;
esac
