#!/usr/bin/env bash
# A release build never contains the app's test backend
# (docs/ARCHITECTURE.md, section 10, «Тестовый бэкенд приложения»;
# plan/AUTOTESTS.md, T1: a way around the real backend must not ship).
#
# Usage: tools/check_no_test_backend.sh <file>...
#   <file>: the compiled Dart code of a release build (`app.so`,
#   `libapp.so`, on Android taken out of the APK) or the Windows runner
#   (`*.exe`).
#
# Each file must contain its control strings - text of the real code next
# to the test backend, so the check is known to see strings of that kind -
# and none of the test backend's. Run it on an ordinary release build and
# on one built WITH --dart-define=MNEMOS_TEST_BACKEND=inmemory: the second
# is the stronger one, it checks that the definition does nothing outside
# a debug build.
set -euo pipefail

# The marker of InMemoryProfileOpener, its class, the core's channel in
# memory, the data folder and the runner's mutex suffix, the Android
# application id of a test-backend build.
forbidden=(
  'mnemos-inmemory-profile-opener'
  'InMemoryProfileOpener'
  'InMemoryChannelBackend'
  'test-backend'
  'mnemos.testbackend'
)

[ "$#" -gt 0 ] || { echo "usage: $0 <file>..." >&2; exit 2; }

failed=0
for f in "$@"; do
  if [ ! -f "$f" ]; then
    echo "FAIL $f: no such file" >&2
    failed=1
    continue
  fi
  case "$f" in
    # The runner: the real single-instance mutex (UTF-16 in the file).
    *.exe) controls=('io.github.notoboto.mnemos.single') ;;
    # Dart: an error text and the class of the real opener.
    *) controls=('another storage in the channel' 'TdlibProfileOpener') ;;
  esac
  # Without the zero bytes UTF-16 text reads as ASCII.
  text=$(mktemp)
  tr -d '\0' <"$f" >"$text"
  for s in "${controls[@]}"; do
    if ! grep -a -q -F -e "$s" "$text"; then
      echo "FAIL $f: control string '$s' not found: the check sees nothing" >&2
      failed=1
    fi
  done
  for s in "${forbidden[@]}"; do
    if grep -a -q -F -e "$s" "$text"; then
      echo "FAIL $f: contains '$s' (the test backend is in a release build)" >&2
      failed=1
    fi
  done
  rm -f "$text"
  echo "checked $f"
done

if [ "$failed" -ne 0 ]; then
  exit 1
fi
echo "OK: no test backend in $# file(s)"
