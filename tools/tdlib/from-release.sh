#!/usr/bin/env bash
# Takes a target's archive from the pre-release named in tools/tdlib.inputs instead of
# building it, so TDLib is built in full once per change of its inputs (a cache saved on
# a stage-* branch is not visible to main). The archive is taken only when both hold:
#   - the target's build inputs (tools/tdlib/inputs.sh) equal the id recorded in
#     tools/tdlib.inputs, i.e. the release was built by the scripts in this checkout;
#   - its SHA-256 equals the one committed in tools/tdlib.sha256.
# Otherwise it exits 1 and leaves nothing behind (it removes <out-dir> and the archive in
# <dist-dir> on any failure): the caller builds. <out-dir> must not exist or be empty.
#
# Usage: tools/tdlib/from-release.sh <target> <out-dir> <dist-dir>
#   <out-dir>  gets the unpacked archive (the layout the build writes, cached by CI);
#   <dist-dir> gets the archive itself, byte for byte as released.
# TDLIB_ARCHIVE_DIR=<dir> takes the archive from a local folder (for tests).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[ $# -eq 3 ] || { echo "usage: $0 <target> <out-dir> <dist-dir>" >&2; exit 2; }
target="$1" out="$2" dist="$3"
if [ -e "$out" ] && [ -n "$(ls -A "$out")" ]; then
  echo "TDLib $target: $out is not empty: build"; exit 1
fi

eval "$(grep -E '^TDLIB_(VERSION|COMMIT)=[0-9a-f.]+$' "$root/tools/tdlib.version")"
tag="$(awk '$1 == "release" { print $2 }' "$root/tools/tdlib.inputs")"
tag="${tag:-tdlib-${TDLIB_COMMIT:0:7}}"
archive="tdlib-$target.tar.gz"

current="$(bash "$root/tools/tdlib/inputs.sh" "$target")"
recorded="$(awk -v t="$target" '$1 == t { print $2 }' "$root/tools/tdlib.inputs")"
if [ "$current" != "$recorded" ]; then
  echo "TDLib $target: build inputs $current differ from the release's ${recorded:-<none>}: build"
  exit 1
fi
expected="$(awk -v f="$archive" '$2 == f || $2 == "*" f { print $1 }' "$root/tools/tdlib.sha256")"
[ -n "$expected" ] || { echo "TDLib $target: no checksum in tools/tdlib.sha256: build"; exit 1; }

work="$(mktemp -d)"
ok=0
cleanup() {
  rm -rf "$work"
  if [ "$ok" != 1 ]; then rm -rf "$out"; rm -f "$dist/$archive"; fi
}
trap cleanup EXIT
if [ -n "${TDLIB_ARCHIVE_DIR:-}" ]; then
  cp "$TDLIB_ARCHIVE_DIR/$archive" "$work/$archive" || { echo "TDLib $target: no local archive: build"; exit 1; }
elif ! curl -sSfL --retry 3 -o "$work/$archive" \
    "https://github.com/NotoBoto/mnemos/releases/download/$tag/$archive"; then
  echo "TDLib $target: $tag/$archive not downloadable: build"
  exit 1
fi
if command -v sha256sum >/dev/null; then actual="$(sha256sum "$work/$archive" | cut -d' ' -f1)"
else actual="$(shasum -a 256 "$work/$archive" | cut -d' ' -f1)"; fi
if [ "$actual" != "$expected" ]; then
  echo "TDLib $target: checksum $actual, expected $expected: build"
  exit 1
fi
mkdir -p "$work/out"
tar -xzf "$work/$archive" -C "$work/out"
mkdir -p "$out" "$dist"
cp -R "$work/out/." "$out/"
cp "$work/$archive" "$dist/$archive"
ok=1
echo "TDLib $target: taken from release $tag (inputs $current, sha256 $actual)"
