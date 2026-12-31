#!/usr/bin/env bash
# Memory of a 32 MiB container downloaded whole (SYNC-4.5-d; #155), one, two
# and four at once, each in a fresh process of Mnemos Lab (a separate app: the
# Mnemos app and its data are not touched). No Telegram, no login.
#
#   tools/lab/container_memory.sh            on the phone connected by USB
#   tools/lab/container_memory.sh windows    on this PC
#
# With several devices attached, ANDROID_SERIAL names one. Run from Git Bash.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
adb="${ADB:-${LOCALAPPDATA:-}/Android/Sdk/platform-tools/adb.exe}"
[ -x "$adb" ] || adb=adb
run="$root/tools/lab/run.sh"

if [ "${1:-}" = windows ]; then
  bash "$run" windows-build
  results="$(cygpath "$LOCALAPPDATA")/mnemos-dev/lab/results/mem.json"
else
  "$adb" get-state >/dev/null || { echo "no phone connected" >&2; exit 2; }
  bash "$root/tools/fetch_tdlib.sh" android # the build needs it; the check does not
  bash "$run" android-install profile
fi

for n in 0 1 2 4; do
  args=(--lab-run=mem "--lab-param=parallel=$n" --lab-exit)
  if [ "${1:-}" = windows ]; then
    old="$(cksum "$results" 2>/dev/null || true)"
    bash "$run" windows "${args[@]}"
    [ "$old" != "$(cksum "$results" 2>/dev/null || true)" ] ||
      { echo "no result for parallel=$n" >&2; exit 1; }
    # The last entry only: a failed one is shorter than the others.
    line="$(tac "$results" | sed '/^ {/q' | tac | tr -d '\n')"
  else
    "$adb" logcat -c
    bash "$run" android "${args[@]}" >/dev/null
    line=""
    for _ in $(seq 60); do
      line="$("$adb" logcat -d -s flutter:I | grep 'MNEMOS_LAB result' | tail -1 || true)"
      [ -n "$line" ] && break
      sleep 1
    done
    [ -n "$line" ] || { echo "no result for parallel=$n in 60 s" >&2; exit 1; }
  fi
  grep -q '"passed": *true' <<<"$line" ||
    { echo "the check failed for parallel=$n: $line" >&2; exit 1; }
  [ "$n" = 0 ] && continue
  field() { grep -o "\"$1\": *[0-9]*" <<<"$line" | tail -1 | grep -o '[0-9]*$'; }
  printf 'containers at once: %s  before: %s MiB  peak: +%s MiB  time: %s ms\n' \
    "$n" "$(field before_mib)" "$(field peak_growth_mib)" "$(field read_ms)"
done
