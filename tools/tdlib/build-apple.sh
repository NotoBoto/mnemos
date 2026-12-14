#!/usr/bin/env bash
# Builds tdjson.xcframework (macOS universal, iOS device, iOS simulator) with TDLib's
# own scripts from example/ios, limited to macOS and iOS. The dylibs are wrapped into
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

cd "$td/example/ios"
sed 's/^platforms=.*/platforms="macOS iOS"/' build-openssl.sh > build-openssl-mnemos.sh
sed -e 's/^platforms=.*/platforms="macOS iOS"/' \
    -e "s/-DCMAKE_BUILD_TYPE=Release\"/-DCMAKE_BUILD_TYPE=Release -DIOS_DEPLOYMENT_TARGET=$ios_min\"/" \
    build.sh > build-mnemos.sh
grep -q "IOS_DEPLOYMENT_TARGET=$ios_min" build-mnemos.sh
export MACOSX_DEPLOYMENT_TARGET="$mac_min" # macOS slice (CMake default for CMAKE_OSX_DEPLOYMENT_TARGET)
bash ./build-openssl-mnemos.sh
bash ./build-mnemos.sh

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
