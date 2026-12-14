#!/usr/bin/env bash
# Builds libtdjson.so for Linux x64 (system OpenSSL 3 and zlib, linked dynamically).
# Run on the oldest supported distro (Ubuntu 22.04) so that the glibc floor stays low.
# Needs: clang, cmake, ninja, gperf, libssl-dev, zlib1g-dev.
# Output: <out>/linux/libtdjson.so
source "$(dirname "$0")/common.sh"
usage_and_dirs "$@"

build="$td/build-linux"
cmake -S "$td" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++
cmake --build "$build" --target tdjson

mkdir -p "$out/linux"
cp "$build/libtdjson.so.$TDLIB_VERSION" "$out/linux/libtdjson.so"
strip --strip-unneeded "$out/linux/libtdjson.so"
copy_license
