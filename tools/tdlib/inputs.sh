#!/usr/bin/env bash
# Prints the build-inputs id of a TDLib target: SHA-256 over the git blob ids of every
# file that decides what the target's archive contains:
#   tools/tdlib.version, tools/tdlib/common.sh, tools/tdlib/build-<target>.sh,
#   tools/tdlib/deps.sh (build tools), tools/tdlib/package.sh (packing, licenses),
#   tools/tdlib/runners.txt (CI runner of each target), tools/tdlib/licenses/*.txt.
# The same id is the cache key in .github/workflows/tdlib.yml. Blob ids do not depend on
# the checkout's line endings, so the id is the same on every runner and on a dev machine.
# tools/tdlib.inputs records the id each archive of the pre-release was built from.
# Not covered (cannot be hashed): the runner image and the versions of the packages
# deps.sh installs — see the release procedure in .github/workflows/tdlib.yml.
#
# Usage: tools/tdlib/inputs.sh <target>    (android windows linux apple web)
set -euo pipefail
export LC_ALL=C
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
case "${1:-}" in
  android|windows|linux|apple|web) ;;
  *) echo "usage: $0 <android|windows|linux|apple|web>" >&2; exit 2 ;;
esac
ids="$(cd "$root" && git hash-object tools/tdlib.version tools/tdlib/common.sh \
  "tools/tdlib/build-$1.sh" tools/tdlib/deps.sh tools/tdlib/package.sh \
  tools/tdlib/runners.txt tools/tdlib/licenses/*.txt)"
if command -v sha256sum >/dev/null; then printf '%s\n' "$ids" | sha256sum | cut -d' ' -f1
else printf '%s\n' "$ids" | shasum -a 256 | cut -d' ' -f1; fi
