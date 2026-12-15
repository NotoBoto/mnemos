# Shared helpers for tools/tdlib/build-*.sh. Source it, do not run it.
# shellcheck shell=bash
set -euo pipefail

tdlib_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source <(grep -E '^TDLIB_(VERSION|COMMIT)=' "$tdlib_root/tools/tdlib.version")
: "${TDLIB_VERSION:?}" "${TDLIB_COMMIT:?}"

# usage_and_dirs <td-source-dir> <output-dir>: sets $td and $out (absolute).
usage_and_dirs() {
  if [ $# -ne 2 ]; then
    echo "usage: $0 <tdlib-source-dir> <output-dir>" >&2
    exit 2
  fi
  td="$(cd "$1" && pwd)"
  mkdir -p "$2"
  out="$(cd "$2" && pwd)"
  local head
  head="$(git -C "$td" rev-parse HEAD)"
  if [ "$head" != "$TDLIB_COMMIT" ]; then
    echo "TDLib sources are at $head, tools/tdlib.version pins $TDLIB_COMMIT" >&2
    exit 1
  fi
}

# OpenSSL for the targets that build it themselves (android, web): the 3.5 LTS branch
# (supported until April 2030, Apache License 2.0 — compatible with GPL-3.0). TDLib's own
# example scripts pin OpenSSL 1.1, which is end-of-life and GPL-incompatible
# (review of stage 0, finding V1), so build-android.sh and build-web.sh build OpenSSL here.
openssl_version=3.5.10
openssl_sha256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03

# fetch_openssl <dir>: downloads the pinned OpenSSL release, checks its SHA-256 and
# unpacks it to <dir> (removed first).
fetch_openssl() {
  local dir="$1" tmp tarball actual
  tmp="$(mktemp -d)"
  tarball="$tmp/openssl-$openssl_version.tar.gz"
  curl -sSfL --retry 3 -o "$tarball" \
    "https://github.com/openssl/openssl/releases/download/openssl-$openssl_version/openssl-$openssl_version.tar.gz"
  actual="$(sha256sum "$tarball" | cut -d' ' -f1)"
  if [ "$actual" != "$openssl_sha256" ]; then
    echo "OpenSSL $openssl_version: checksum $actual, expected $openssl_sha256" >&2
    exit 1
  fi
  rm -rf "$dir"
  mkdir -p "$dir"
  tar -xzf "$tarball" -C "$dir" --strip-components=1
  rm -rf "$tmp"
}

# copy_license: every archive carries TDLib's license (Boost Software License 1.0).
copy_license() {
  cp "$td/LICENSE_1_0.txt" "$out/TDLIB_LICENSE_1_0.txt"
}
