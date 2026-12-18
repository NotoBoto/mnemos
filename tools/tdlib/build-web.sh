#!/usr/bin/env bash
# Builds tdweb (TDLib compiled to WebAssembly + JS wrapper) with TDLib's own scripts
# from example/web and the emsdk version they require (3.1.1 for TDLib 1.8.71).
# OpenSSL is 3.5 LTS (common.sh), built here: TDLib's example/web/build-openssl.sh pins
# OpenSSL 1.1.0 (end-of-life, GPL-incompatible) and is not used.
# Needs: Linux, git, python3, cmake, gperf, make, curl, perl.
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

# OpenSSL into build/crypto, where build-tdlib.sh expects it. Options as in TDLib's
# build-openssl.sh, plus what OpenSSL 3 needs for a plain wasm32 target: no assembler,
# no AF_ALG engine, no secure heap (mlock), only the libraries.
ssl_src="$td/example/web/openssl-src"
fetch_openssl "$ssl_src"
(
  cd "$ssl_src"
  emconfigure ./Configure linux-generic32 no-shared no-threads no-dso no-engine \
    no-unit-test no-tests no-ui-console no-asm no-afalgeng no-secure-memory
  sed -i 's/CROSS_COMPILE=.*/CROSS_COMPILE=/g' Makefile
  sed -i 's/-ldl //g' Makefile
  sed -i 's/-O3/-Os/g' Makefile
  emmake make -j"$(nproc)" build_libs
)
rm -rf build/crypto
mkdir -p build/crypto/lib
cp "$ssl_src/libcrypto.a" "$ssl_src/libssl.a" build/crypto/lib/
cp -r "$ssl_src/include" build/crypto/
grep -q "OPENSSL_VERSION_STR \"$openssl_version\"" build/crypto/include/openssl/opensslv.h

# build-tdlib.sh hard-codes the version string of OpenSSL 1.1.0l (informational only).
sed "s/1\.1\.0l/$openssl_version/" build-tdlib.sh > build-tdlib-mnemos.sh
grep -qF "OPENSSL_VERSION=\\\"$openssl_version\\\"" build-tdlib-mnemos.sh
sh ./build-tdlib-mnemos.sh
./copy-tdlib.sh
./build-tdweb.sh

mkdir -p "$out/web/tdweb"
cp -R tdweb/dist/. "$out/web/tdweb/"
copy_license
