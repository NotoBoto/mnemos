#!/usr/bin/env bash
# Verifies the libsodium source archive that package:sodium builds from
# (its build hook compiles libsodium from <pub-cache>/sodium-*/3rdparty/).
# The archive must carry a valid minisign signature by the libsodium release key.
#
# Needs: minisign (Windows: winget install jedisct1.minisign; Ubuntu: apt install minisign),
#        python3 or python, and a prior `flutter pub get` / `dart pub get` in the repo root.
# Usage: tools/verify_libsodium.sh
set -euo pipefail

# libsodium classic minisign release key. It was published on
# https://doc.libsodium.org/installation until 2026-12-10, when the page switched to
# Minisign 2 post-quantum keys (.minisig2). package:sodium 4.1.5 ships the classic
# .minisig. Switch to the Minisign 2 key once package:sodium ships .minisig2 files.
LIBSODIUM_PUBKEY='RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3'

root="$(cd "$(dirname "$0")/.." && pwd)"
config="$root/.dart_tool/package_config.json"
[ -f "$config" ] || { echo "verify_libsodium: run 'flutter pub get' in the repo root first" >&2; exit 1; }

py="$(command -v python3 || command -v python)"
pkg_dir="$("$py" - "$config" <<'PY'
import json, sys
from urllib.parse import urlparse, unquote
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
for p in cfg["packages"]:
    if p["name"] == "sodium":
        uri = p["rootUri"]
        path = unquote(urlparse(uri).path) if uri.startswith("file:") else uri
        if len(path) > 2 and path[0] == "/" and path[2] == ":":
            path = path[1:]  # /C:/... -> C:/...
        print(path)
        break
else:
    sys.exit("sodium package not found in package_config.json")
PY
)"

shopt -s nullglob
archives=("$pkg_dir"/3rdparty/libsodium-*.tar.gz)
[ ${#archives[@]} -gt 0 ] || { echo "verify_libsodium: no libsodium archive in $pkg_dir/3rdparty" >&2; exit 1; }

for archive in "${archives[@]}"; do
  echo "verify_libsodium: $(basename "$archive")"
  minisign -V -q -P "$LIBSODIUM_PUBKEY" -m "$archive" -x "$archive.minisig"
  sha256sum "$archive" | cut -d' ' -f1 | sed 's/^/  sha256 /'
done
echo "verify_libsodium: OK, signed by the libsodium release key"
