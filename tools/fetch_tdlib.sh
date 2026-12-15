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
# Before anything is downloaded, tools/tdlib/check-release.sh checks that the release was
# built from this checkout's tools/tdlib.version and build scripts (tools/tdlib.inputs);
# TDLIB_SKIP_INPUTS_CHECK=1 skips that check (local work only, never in CI).
# Installed libraries are hashed into the stamp, so a library replaced by hand (for
# example a local build) is detected and replaced by the checked one.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# eval, not source <(...): macOS ships bash 3.2 (apple.yml runs this there).
eval "$(grep -E '^TDLIB_(VERSION|COMMIT)=[0-9a-f.]+$' "$root/tools/tdlib.version")"
tag="$(awk '$1 == "release" { print $2 }' "$root/tools/tdlib.inputs")"
tag="${tag:-tdlib-${TDLIB_COMMIT:0:7}}"
base_url="https://github.com/NotoBoto/mnemos/releases/download/$tag"
sums="$root/tools/tdlib.sha256"
plugin="$root/packages/mnemos_tdlib"

[ $# -gt 0 ] || { sed -n '2,16p' "$0"; exit 2; }
targets=("$@")
[ "${targets[*]}" = all ] && targets=(android windows linux apple web)

# The release must have been built from this checkout's TDLib commit and scripts
# (review of stage 0, V2): otherwise a branch that changed tools/tdlib.version or a build
# script would silently be built and tested with the old TDLib. TDLIB_SKIP_INPUTS_CHECK=1
# skips it (local work on a new TDLib build before its pre-release exists).
if [ "${TDLIB_SKIP_INPUTS_CHECK:-}" = 1 ] && [ -n "${CI:-}${GITHUB_ACTIONS:-}" ]; then
  echo "fetch_tdlib: TDLIB_SKIP_INPUTS_CHECK is for local work only, not in CI" >&2
  exit 1
fi
if [ "${TDLIB_SKIP_INPUTS_CHECK:-}" != 1 ]; then
  bash "$root/tools/tdlib/check-release.sh" "${targets[@]}"
fi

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

# Folders a target installs into (relative to the repository).
dirs_of() {
  case "$1" in
    android) echo packages/mnemos_tdlib/android/src/main/jniLibs ;;
    windows) echo packages/mnemos_tdlib/windows/bin ;;
    linux) echo packages/mnemos_tdlib/linux/lib ;;
    apple) echo packages/mnemos_tdlib/ios/Frameworks packages/mnemos_tdlib/macos/Frameworks ;;
    web) echo web/vendor/tdweb ;;
  esac
}

# One hash over every installed file of a target (path and content), kept in the stamp:
# a library replaced or changed by hand no longer matches (review of stage 0, M8).
installed_hash() {
  local d f
  # shellcheck disable=SC2046
  (cd "$root" && for d in $(dirs_of "$1"); do find "$d" -type f; done) | LC_ALL=C sort |
    while IFS= read -r f; do echo "$(sha256 "$root/$f") $f"; done |
    { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; } | cut -d' ' -f1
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
  if [ -f "$stamp" ] && installed "$target" &&
     [ "$(cat "$stamp")" = "$expected $(installed_hash "$target")" ]; then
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
  echo "$expected $(installed_hash "$target")" > "$stamp"
  echo "TDLib $TDLIB_VERSION ($target): installed from $archive"
done
