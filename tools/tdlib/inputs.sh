#!/usr/bin/env bash
# Prints the build-inputs id of a TDLib target: SHA-256 over the git blob ids of
# tools/tdlib.version, tools/tdlib/common.sh and tools/tdlib/build-<target>.sh — the
# same files as the cache key in .github/workflows/tdlib.yml. Blob ids do not depend on
# the checkout's line endings, so the id is the same on every runner and on a dev machine.
# tools/tdlib.inputs records the id each archive of the pre-release was built from.
#
# Usage: tools/tdlib/inputs.sh <target>    (android windows linux apple web)
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
case "${1:-}" in
  android|windows|linux|apple|web) ;;
  *) echo "usage: $0 <android|windows|linux|apple|web>" >&2; exit 2 ;;
esac
ids="$(cd "$root" && git hash-object tools/tdlib.version tools/tdlib/common.sh "tools/tdlib/build-$1.sh")"
if command -v sha256sum >/dev/null; then printf '%s\n' "$ids" | sha256sum | cut -d' ' -f1
else printf '%s\n' "$ids" | shasum -a 256 | cut -d' ' -f1; fi
