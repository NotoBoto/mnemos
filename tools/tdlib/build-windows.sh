#!/usr/bin/env bash
# Builds tdjson.dll for Windows x64 with MSVC. OpenSSL and zlib come from a pinned
# vcpkg and are linked statically (triplet x64-windows-static-md), so the result is
# a single DLL. Run from Git Bash; needs Visual Studio 2022 with C++ and CMake.
# Output: <out>/windows/tdjson.dll
source "$(dirname "$0")/common.sh"
usage_and_dirs "$@"

vcpkg_commit=9eec002df1cd109f8f104cd966a763daf9751489 # vcpkg release 2026.10.16
vcpkg="$td/vcpkg"
if [ ! -d "$vcpkg/.git" ]; then
  git init -q "$vcpkg"
  git -C "$vcpkg" fetch -q --depth 1 https://github.com/microsoft/vcpkg.git "$vcpkg_commit"
  git -C "$vcpkg" checkout -q FETCH_HEAD
fi
"$vcpkg/bootstrap-vcpkg.bat" -disableMetrics
"$vcpkg/vcpkg.exe" install --disable-metrics \
  gperf:x64-windows openssl:x64-windows-static-md zlib:x64-windows-static-md
export PATH="$vcpkg/installed/x64-windows/tools/gperf:$PATH"

build="$td/build-windows"
cmake -S "$(cygpath -m "$td")" -B "$(cygpath -m "$build")" -A x64 \
  -DCMAKE_TOOLCHAIN_FILE="$(cygpath -m "$vcpkg/scripts/buildsystems/vcpkg.cmake")" \
  -DVCPKG_TARGET_TRIPLET=x64-windows-static-md
cmake --build "$(cygpath -m "$build")" --target tdjson --config Release

mkdir -p "$out/windows"
cp "$build/Release/tdjson.dll" "$out/windows/"
copy_license
