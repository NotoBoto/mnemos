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

# copy_license: every archive carries TDLib's license (Boost Software License 1.0).
copy_license() {
  cp "$td/LICENSE_1_0.txt" "$out/TDLIB_LICENSE_1_0.txt"
}
