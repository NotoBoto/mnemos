#!/usr/bin/env bash
# Builds tdweb (TDLib compiled to WebAssembly + JS wrapper) with TDLib's own scripts
# from example/web and the emsdk version they require (3.1.1 for TDLib 1.8.71).
# Needs: Linux, git, python3, cmake, gperf, make, curl.
# Output: <out>/web/tdweb/ (contents of tdweb's dist/)
source "$(dirname "$0")/common.sh"
usage_and_dirs "$@"

emsdk_version=3.1.1
emsdk_commit=2c09626c34d4778ca648992146c01454ea508ce7 # emsdk tag 3.1.1
emsdk="$td/emsdk"
if [ ! -d "$emsdk/.git" ]; then
  git init -q "$emsdk"
  git -C "$emsdk" fetch -q --depth 1 https://github.com/emscripten-core/emsdk.git "$emsdk_commit"
  git -C "$emsdk" checkout -q FETCH_HEAD
fi
"$emsdk/emsdk" install "$emsdk_version"
"$emsdk/emsdk" activate "$emsdk_version"
# shellcheck disable=SC1091
source "$emsdk/emsdk_env.sh"

cd "$td/example/web"
./build-openssl.sh
./build-tdlib.sh
./copy-tdlib.sh
./build-tdweb.sh

mkdir -p "$out/web/tdweb"
cp -R tdweb/dist/. "$out/web/tdweb/"
copy_license
