#!/usr/bin/env bash
# Downloads the pinned TDLib build (tools/tdlib.version) from the GitHub pre-release named
# in tools/tdlib.inputs ("release <tag>"), checks every archive against tools/tdlib.sha256 (committed,
# so a replaced release asset is rejected) and puts the libraries where the
# mnemos_tdlib plugin bundles them. Binaries are never committed (.gitignore).
#
# Usage: tools/fetch_tdlib.sh <target>...   targets: android windows linux apple web all
# On Windows run it from Git Bash. Needs curl, tar, sha256sum (or shasum).
# The apple target needs macOS (the framework contains symlinks).
# TDLIB_ARCHIVE_DIR=<dir> takes the archives from a local folder instead of the
# release (for example, artifacts of a tdlib.yml run before the release exists).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# eval, not source <(...): macOS ships bash 3.2 (apple.yml runs this there).
eval "$(grep -E '^TDLIB_(VERSION|COMMIT)=[0-9a-f.]+$' "$root/tools/tdlib.version")"
tag="$(awk '$1 == "release" { print $2 }' "$root/tools/tdlib.inputs")"
tag="${tag:-tdlib-${TDLIB_COMMIT:0:7}}"
base_url="https://github.com/NotoBoto/mnemos/releases/download/$tag"
sums="$root/tools/tdlib.sha256"
plugin="$root/packages/mnemos_tdlib"

[ $# -gt 0 ] || { sed -n '2,11p' "$0"; exit 2; }
targets=("$@")
[ "${targets[*]}" = all ] && targets=(android windows linux apple web)

# True if every library file of a target is in place (the stamp alone is not enough:
# a library may have been deleted, for example by flutter clean or by hand).
installed() {
  local f
  case "$1" in
    android) for f in arm64-v8a armeabi-v7a x86_64; do
               [ -s "$plugin/android/src/main/jniLibs/$f/libtdjson.so" ] || return 1
             done ;;
    windows) [ -s "$plugin/windows/bin/tdjson.dll" ] ;;
    linux) [ -s "$plugin/linux/lib/libtdjson.so" ] ;;
    apple) for f in ios macos; do
             [ -d "$plugin/$f/Frameworks/tdjson.xcframework" ] || return 1
             [ -f "$plugin/$f/Frameworks/tdjson.xcframework/Info.plist" ] || return 1
           done ;;
    web) [ -s "$root/web/vendor/tdweb/tdweb.js" ] &&
         [ -n "$(ls "$root/web/vendor/tdweb"/*.wasm 2>/dev/null)" ] ;;
  esac
}

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for target in "${targets[@]}"; do
  case "$target" in android|windows|linux|apple|web) ;; *)
    echo "fetch_tdlib: unknown target '$target'" >&2; exit 2 ;;
  esac
  archive="tdlib-$target.tar.gz"
  expected="$(awk -v f="$archive" '$2 == f || $2 == "*" f { print $1 }' "$sums")"
  [ -n "$expected" ] || { echo "fetch_tdlib: no checksum for $archive in $sums" >&2; exit 1; }

  stamp="$plugin/.tdlib-$target.sha256"
  if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$expected" ] && installed "$target"; then
    echo "TDLib $TDLIB_VERSION ($target): already in place"
    continue
  fi

  if [ -n "${TDLIB_ARCHIVE_DIR:-}" ]; then
    cp "$TDLIB_ARCHIVE_DIR/$archive" "$work/$archive"
  else
    curl -sSfL --retry 3 -o "$work/$archive" "$base_url/$archive"
  fi
  actual="$(sha256 "$work/$archive")"
  if [ "$actual" != "$expected" ]; then
    echo "fetch_tdlib: checksum mismatch for $archive: $actual, expected $expected" >&2
    exit 1
  fi
  mkdir -p "$work/$target"
  tar -xzf "$work/$archive" -C "$work/$target"
  src="$work/$target/$target"

  case "$target" in
    android)
      for abi in arm64-v8a armeabi-v7a x86_64; do
        mkdir -p "$plugin/android/src/main/jniLibs/$abi"
        cp "$src/$abi/libtdjson.so" "$plugin/android/src/main/jniLibs/$abi/"
      done ;;
    windows)
      mkdir -p "$plugin/windows/bin"
      cp "$src/tdjson.dll" "$plugin/windows/bin/" ;;
    linux)
      mkdir -p "$plugin/linux/lib"
      cp "$src/libtdjson.so" "$plugin/linux/lib/" ;;
    apple)
      for os in ios macos; do
        rm -rf "$plugin/$os/Frameworks/tdjson.xcframework"
        mkdir -p "$plugin/$os/Frameworks"
        cp -R "$src/tdjson.xcframework" "$plugin/$os/Frameworks/"
      done ;;
    web)
      rm -rf "$root/web/vendor/tdweb"
      mkdir -p "$root/web/vendor"
      cp -R "$src/tdweb" "$root/web/vendor/tdweb" ;;
  esac
  echo "$expected" > "$stamp"
  echo "TDLib $TDLIB_VERSION ($target): installed from $archive"
done
