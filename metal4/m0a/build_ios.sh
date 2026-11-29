#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "${script_dir}/../.." && pwd)"
out_dir="${1:?usage: build_ios.sh OUTPUT_DIR MOLTENVK_IOS_TAR}"
archive="${2:?usage: build_ios.sh OUTPUT_DIR MOLTENVK_IOS_TAR}"

xcode_version="$(xcodebuild -version)"
sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
if [[ "${xcode_version%%$'\n'*}" != 'Xcode 26.2' || "${sdk_version}" != '26.2' ]]; then
    printf 'Expected Xcode 26.2 with the iOS 26.2 SDK. Found %s, SDK %s\n' "$xcode_version" "$sdk_version" >&2
    exit 1
fi
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
expected_sha=b5d947b1660e6e9fed40b9cd2387e160aaab9e80b775c0cef7e14059405178c1
printf '%s  %s\n' "$expected_sha" "$archive" | shasum -a 256 -c -

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
tar -xf "$archive" -C "$tmp"
mvk="$tmp/MoltenVK/MoltenVK"
app="$tmp/Payload/AmethystM0a.app"
mkdir -p "$app" "$out_dir"

xcrun --sdk iphoneos clang++ -arch arm64 -isysroot "$sdk" -miphoneos-version-min=26.0 \
    -std=c++17 -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter -I"$mvk/include" \
    "$script_dir/ProbeApp.mm" "$script_dir/MetalFXProbe.mm" "$script_dir/VulkanMetalProbe.mm" \
    "$mvk/static/MoltenVK.xcframework/ios-arm64/libMoltenVK.a" \
    -framework Foundation -framework UIKit -framework Metal -framework MetalFX \
    -framework CoreGraphics -framework QuartzCore -framework IOSurface -framework CoreFoundation \
    -o "$app/AmethystM0a"

cp "$script_dir/Info.plist" "$app/Info.plist"
cp "$tmp/MoltenVK/LICENSE" "$app/MoltenVK-LICENSE.txt"
revision="${GITHUB_SHA:-$(git -C "$repo_dir" rev-parse --short=12 HEAD)}"
if [[ -n "$(git -C "$repo_dir" status --porcelain)" ]]; then revision="${revision}-local"; fi
plutil -insert ProbeRevision -string "$revision" "$app/Info.plist"
plutil -insert DTXcodeBuild -string "$(xcodebuild -version | awk '/Build version/ {print $3}')" "$app/Info.plist"
plutil -insert DTSDKName -string "iphoneos${sdk_version}" "$app/Info.plist"
plutil -lint "$app/Info.plist"

archs="$(xcrun lipo -archs "$app/AmethystM0a")"
[[ "$archs" == arm64 ]]
build_info="$(xcrun vtool -show-build "$app/AmethystM0a")"
printf '%s\n' "$build_info"
[[ "$build_info" == *'platform IOS'* && "$build_info" == *'minos 26.0'* && "$build_info" == *'sdk 26.2'* ]]

destination="$(cd "$out_dir" && pwd)/AmethystM0a-unsigned.ipa"
experimental_bundle="$tmp/AmethystM0a-unsigned.ipa"
(cd "$tmp" && zip -q -r "$experimental_bundle" Payload)
mv -f "$experimental_bundle" "$destination"
shasum -a 256 "$destination"
