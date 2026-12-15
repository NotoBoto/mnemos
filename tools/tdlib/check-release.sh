#!/usr/bin/env bash
# Checks that the TDLib pre-release named in tools/tdlib.inputs matches this checkout
# (review of stage 0, V2), so the app is never built or tested with a TDLib other than
# the one tools/tdlib.version and tools/tdlib/build-*.sh describe:
#   - the release tag is tdlib-<short TDLIB_COMMIT> or tdlib-<short TDLIB_COMMIT>-r<N>;
#   - for every target, tools/tdlib/inputs.sh <target> equals the id in tools/tdlib.inputs;
#   - every target has a checksum in tools/tdlib.sha256.
# Run by tools/fetch_tdlib.sh and by the required CI job "Format, analyze, test (Dart)"
# for all targets. Not a build input (tools/tdlib/inputs.sh does not hash it).
#
# Usage: tools/tdlib/check-release.sh [<target>...]   (default: all five)
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
eval "$(grep -E '^TDLIB_(VERSION|COMMIT)=[0-9a-f.]+$' "$root/tools/tdlib.version")"
: "${TDLIB_COMMIT:?no TDLIB_COMMIT in tools/tdlib.version}"
targets=("$@")
[ ${#targets[@]} -gt 0 ] || targets=(android apple linux web windows)

fail() {
  echo "check-release: $1" >&2
  echo "check-release: a new TDLib pre-release is needed (plan/README.md, section 6)" >&2
  exit 1
}

tag="$(awk '$1 == "release" { print $2 }' "$root/tools/tdlib.inputs")"
short="${TDLIB_COMMIT:0:7}"
[[ "$tag" =~ ^tdlib-$short(-r[0-9]+)?$ ]] ||
  fail "release '${tag:-<none>}' in tools/tdlib.inputs is not tdlib-$short[-rN] (tools/tdlib.version)"

for t in "${targets[@]}"; do
  case "$t" in android|apple|linux|web|windows) ;; *)
    echo "check-release: unknown target '$t'" >&2; exit 2 ;;
  esac
  current="$(bash "$root/tools/tdlib/inputs.sh" "$t")"
  recorded="$(awk -v t="$t" '$1 == t { print $2 }' "$root/tools/tdlib.inputs")"
  [ "$current" = "$recorded" ] ||
    fail "$t: build inputs $current differ from ${recorded:-<none>} of release $tag"
  grep -qE "^[0-9a-f]{64} [ *]?tdlib-$t\.tar\.gz$" "$root/tools/tdlib.sha256" ||
    fail "$t: no checksum in tools/tdlib.sha256"
done
echo "TDLib release $tag matches tools/tdlib.version and the build scripts (${targets[*]})"
