#!/usr/bin/env bash
# Builds tdjson.xcframework (macOS universal, iOS device, iOS simulator) with TDLib's
# own example/ios/build.sh, limited to macOS and iOS. OpenSSL 3.5 LTS (common.sh) is
# built here, statically; TDLib's example/ios/build-openssl.sh is not used: it takes
# OpenSSL 3.1 (end-of-life) from Python-Apple-support. The dylibs are wrapped into
# frameworks, because App Store and CocoaPods expect frameworks, not bare dylibs.
# Needs: macOS with Xcode, Homebrew bash (>= 4; macOS ships 3.2), gperf, coreutils, cmake.
# Output: <out>/apple/tdjson.xcframework
source "$(dirname "$0")/common.sh"
usage_and_dirs "$@"

ios_min=15.0  # MNEMOS_REQUIREMENTS.md §2
mac_min=12.0

# TDLib's iOS scripts need pregenerated sources (example/ios/README.md).
cmake -S "$td" -B "$td/native-build" -DTD_GENERATE_SOURCE_FILES=ON
cmake --build "$td/native-build"

# fetch_openssl checks the tarball with sha256sum, which macOS may not have.
command -v sha256sum >/dev/null || sha256sum() { shasum -a 256 "$@"; }

# OpenSSL: one static libcrypto/libssl per platform in the layout TDLib's build.sh
# reads (third_party/openssl/<platform>/{lib,include}); a platform with two
# architectures gets fat libraries (lipo). Only libcrypto and libssl are built.
ssl_src="$td/example/ios/openssl-src"
ssl_work="$td/example/ios/openssl-arch"
ssl_dir="$td/example/ios/third_party/openssl"
fetch_openssl "$ssl_src"
rm -rf "$ssl_dir" "$ssl_work"
ssl_arch() { # ssl_arch <Configure target> <min-OS flag>
  (
    cd "$ssl_src"
    ./Configure "$1" no-shared no-tests "$2"
    ZERO_AR_DATE=1 make -j"$(sysctl -n hw.ncpu)" -s build_libs
    mkdir -p "$ssl_work/$1/lib"
    cp libcrypto.a libssl.a "$ssl_work/$1/lib/"
    cp -r include "$ssl_work/$1/"
    make -s distclean
  )
}
ssl_platform() { # ssl_platform <platform> <min-OS flag> <target>...
  local platform="$1" flag="$2" t lib libs
  shift 2
  for t in "$@"; do ssl_arch "$t" "$flag"; done
  mkdir -p "$ssl_dir/$platform/lib"
  for lib in libcrypto.a libssl.a; do
    libs=()
    for t in "$@"; do libs+=("$ssl_work/$t/lib/$lib"); done
    lipo -create "${libs[@]}" -output "$ssl_dir/$platform/lib/$lib"
  done
  # The headers of the first target; the others' are shown if they differ
  # (configuration.h names the target; the APIs are the same).
  cp -r "$ssl_work/$1/include" "$ssl_dir/$platform/"
  for t in "${@:2}"; do diff -r "$ssl_work/$1/include" "$ssl_work/$t/include" || true; done
  lipo -info "$ssl_dir/$platform/lib/libcrypto.a"
}
ssl_platform macOS "-mmacosx-version-min=$mac_min" darwin64-arm64 darwin64-x86_64
ssl_platform iOS "-mios-version-min=$ios_min" ios64-xcrun
ssl_platform iOS-simulator "-mios-simulator-version-min=$ios_min" \
  iossimulator-arm64-xcrun iossimulator-x86_64-xcrun
for p in macOS iOS iOS-simulator; do
  grep -q "OPENSSL_VERSION_STR \"$openssl_version\"" "$ssl_dir/$p/include/openssl/opensslv.h"
done

cd "$td/example/ios"
sed -e 's/^platforms=.*/platforms="macOS iOS"/' \
    -e "s/-DCMAKE_BUILD_TYPE=Release\"/-DCMAKE_BUILD_TYPE=Release -DIOS_DEPLOYMENT_TARGET=$ios_min\"/" \
    build.sh > build-mnemos.sh
grep -q "IOS_DEPLOYMENT_TARGET=$ios_min" build-mnemos.sh
export MACOSX_DEPLOYMENT_TARGET="$mac_min" # macOS slice (CMake default for CMAKE_OSX_DEPLOYMENT_TARGET)
bash ./build-mnemos.sh
# TDLib must have been configured with the OpenSSL built above, and the dylibs must
# carry it (the version string is compiled into libcrypto).
for p in macOS iOS iOS-simulator; do
  grep -qE "^OPENSSL_INCLUDE_DIR:[A-Z]+=$(cd "$ssl_dir/$p" && pwd -P)/include\$" "build/build-$p/CMakeCache.txt"
  grep -aq "OpenSSL $openssl_version " "tdjson/$p/lib/libtdjson.dylib"
done

plist() { # plist <file> <min-os-key> <min-os> <platform>
  cat > "$1" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>tdjson</string>
  <key>CFBundleIdentifier</key><string>io.github.notoboto.mnemos.tdjson</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>tdjson</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$TDLIB_VERSION</string>
  <key>CFBundleVersion</key><string>$TDLIB_VERSION</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$4</string></array>
  <key>$2</key><string>$3</string>
</dict>
</plist>
PLIST
}

fw="$td/example/ios/frameworks"
rm -rf "$fw"
# macOS: versioned bundle.
m="$fw/macOS/tdjson.framework"
mkdir -p "$m/Versions/A/Resources"
cp tdjson/macOS/lib/libtdjson.dylib "$m/Versions/A/tdjson"
install_name_tool -id @rpath/tdjson.framework/Versions/A/tdjson "$m/Versions/A/tdjson"
plist "$m/Versions/A/Resources/Info.plist" LSMinimumSystemVersion "$mac_min" MacOSX
ln -s A "$m/Versions/Current"
ln -s Versions/Current/tdjson "$m/tdjson"
ln -s Versions/Current/Resources "$m/Resources"
# iOS device and simulator: flat bundles.
for p in iOS iOS-simulator; do
  f="$fw/$p/tdjson.framework"
  mkdir -p "$f"
  cp "tdjson/$p/lib/libtdjson.dylib" "$f/tdjson"
  install_name_tool -id @rpath/tdjson.framework/tdjson "$f/tdjson"
  if [ "$p" = iOS ]; then platform=iPhoneOS; else platform=iPhoneSimulator; fi
  plist "$f/Info.plist" MinimumOSVersion "$ios_min" "$platform"
done

mkdir -p "$out/apple"
rm -rf "$out/apple/tdjson.xcframework"
xcodebuild -create-xcframework \
  -framework "$fw/macOS/tdjson.framework" \
  -framework "$fw/iOS/tdjson.framework" \
  -framework "$fw/iOS-simulator/tdjson.framework" \
  -output "$out/apple/tdjson.xcframework"
copy_license
