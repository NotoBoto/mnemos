#!/usr/bin/env bash
# Packs a built TDLib target: adds the licenses of statically linked libraries
# (tools/tdlib/licenses/README.md) to <out-dir> and writes <dist-dir>/tdlib-<target>.tar.gz.
# Part of the target's build inputs (tools/tdlib/inputs.sh), as are the license files.
#
# Usage: tools/tdlib/package.sh <target> <out-dir> <dist-dir>
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[ $# -eq 3 ] || { echo "usage: $0 <target> <out-dir> <dist-dir>" >&2; exit 2; }
target="$1" out="$2" dist="$3"
lic="$root/tools/tdlib/licenses"
case "$target" in
  android|web) cp "$lic/OpenSSL-1.1.txt" "$out/OPENSSL_LICENSE.txt" ;;
  windows) cp "$lic/OpenSSL-3.txt" "$out/OPENSSL_LICENSE.txt"; cp "$lic/zlib.txt" "$out/ZLIB_LICENSE.txt" ;;
  apple) cp "$lic/OpenSSL-3.txt" "$out/OPENSSL_LICENSE.txt" ;;
  linux) ;;
  *) echo "usage: $0 <android|windows|linux|apple|web> <out-dir> <dist-dir>" >&2; exit 2 ;;
esac
mkdir -p "$dist"
tar -czf "$dist/tdlib-$target.tar.gz" -C "$out" .
tar -tzvf "$dist/tdlib-$target.tar.gz"
