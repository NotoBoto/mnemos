#!/usr/bin/env bash
# Builds libtdjson.so for Android (arm64-v8a, armeabi-v7a, x86_64) with TDLib's own
# scripts from example/android (OpenSSL 1.1.1 static, libc++ static, JSON interface).
# Needs: Linux, $ANDROID_HOME with cmdline-tools, JDK, gperf, php, perl, make.
# Output: <out>/android/<abi>/libtdjson.so
source "$(dirname "$0")/common.sh"
usage_and_dirs "$@"

ndk=23.2.8568313 # default of TDLib's example scripts
api=26           # app minSdk (app/android/app/build.gradle.kts)
abis="arm64-v8a armeabi-v7a x86_64"
sdk="${ANDROID_HOME:?ANDROID_HOME is not set}"

{ yes || true; } | "$sdk/cmdline-tools/latest/bin/sdkmanager" --install "ndk;$ndk" "cmake;3.22.1" >/dev/null

cd "$td/example/android"
./build-openssl.sh "$sdk" "$ndk" third-party/openssl
./build-tdlib.sh "$sdk" "$ndk" third-party/openssl c++_static JSON "$api" "$abis"

for abi in $abis; do
  mkdir -p "$out/android/$abi"
  cp "tdlib/libs/$abi/libtdjson.so" "$out/android/$abi/"
done
copy_license
