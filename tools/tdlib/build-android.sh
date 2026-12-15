#!/usr/bin/env bash
# Builds libtdjson.so for Android (arm64-v8a, armeabi-v7a, x86_64): OpenSSL 3.5 LTS
# (common.sh) built here, statically; TDLib with its own example/android/build-tdlib.sh
# (libc++ static, JSON interface). TDLib's example/android/build-openssl.sh is not used:
# it pins OpenSSL 1.1.1 (end-of-life, GPL-incompatible).
# Needs: Linux, $ANDROID_HOME with cmdline-tools, JDK, gperf, php, perl, make, curl.
# Output: <out>/android/<abi>/libtdjson.so
source "$(dirname "$0")/common.sh"
usage_and_dirs "$@"

ndk=23.2.8568313 # default of TDLib's example scripts
api=26           # app minSdk (app/android/app/build.gradle.kts)
abis="arm64-v8a armeabi-v7a x86_64"
sdk="${ANDROID_HOME:?ANDROID_HOME is not set}"

{ yes || true; } | "$sdk/cmdline-tools/latest/bin/sdkmanager" --install "ndk;$ndk" "cmake;3.22.1" >/dev/null

# OpenSSL: the same Configure targets and flags as TDLib's build-openssl.sh, at the
# app's minSdk; only libcrypto and libssl are built.
ssl_src="$td/example/android/openssl-src"
# Physical path: TDLib's build-tdlib.sh resolves it with pwd -P, and CMake caches that.
ssl_dir="$(cd "$td/example/android" && pwd -P)/third-party/openssl"
fetch_openssl "$ssl_src"
rm -rf "$ssl_dir"
(
  export ANDROID_NDK_ROOT="$sdk/ndk/$ndk"
  export PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin:$PATH"
  cd "$ssl_src"
  for abi in $abis; do
    case "$abi" in
      arm64-v8a) target=android-arm64 extra=() ;;
      armeabi-v7a) target=android-arm extra=(-D__ARM_MAX_ARCH__=8) ;;
      x86_64) target=android-x86_64 extra=() ;;
    esac
    LDFLAGS=-Wl,-z,max-page-size=16384 ./Configure "$target" no-shared no-tests \
      -U__ANDROID_API__ "-D__ANDROID_API__=$api" "${extra[@]}"
    sed -i 's/-O3/-O3 -ffunction-sections -fdata-sections/g' Makefile
    make -j"$(nproc)" -s build_libs
    mkdir -p "$ssl_dir/$abi/lib"
    cp libcrypto.a libssl.a "$ssl_dir/$abi/lib/"
    cp -r include "$ssl_dir/$abi/"
    make -s distclean
  done
)
grep -q "OPENSSL_VERSION_STR \"$openssl_version\"" "$ssl_dir/arm64-v8a/include/openssl/opensslv.h"

cd "$td/example/android"
./build-tdlib.sh "$sdk" "$ndk" third-party/openssl c++_static JSON "$api" "$abis"

for abi in $abis; do
  mkdir -p "$out/android/$abi"
  cp "tdlib/libs/$abi/libtdjson.so" "$out/android/$abi/"
done
# TDLib must have been configured with the OpenSSL built above, not another one.
for abi in $abis; do
  grep -qE "^OPENSSL_INCLUDE_DIR:[A-Z]+=$ssl_dir/$abi/include\$" "build-$api-$abi-JSON/CMakeCache.txt"
done
copy_license
