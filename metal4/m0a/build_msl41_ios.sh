#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/../.." && pwd)"
out_dir="${1:?usage: build_msl41_ios.sh OUTPUT_DIR}"

xcode_version="$(xcodebuild -version)"
sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
if [[ "$xcode_version" != $'Xcode 27.2\n'* || "$sdk_version" != 27.2 ]]; then
    printf 'Expected Xcode 27.2 with the iOS 27.2 SDK. Found %s, SDK %s\n' "$xcode_version" "$sdk_version" >&2
    exit 1
fi

sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
app="$tmp/Payload/AmethystMSL41.app"
mkdir -p "$app" "$out_dir"

xcrun --sdk iphoneos clang++ -arch arm64 -isysroot "$sdk" -miphoneos-version-min=27.0 \
    -std=c++17 -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter -DAME_MSL41_PROBE=1 \
    "$script_dir/ProbeApp.mm" "$script_dir/MSLProbe.mm" \
    -framework Foundation -framework UIKit -framework Metal \
    -o "$app/AmethystMSL41"

shadow="$repo_dir/metal4/packs/amethyst.sun-shadow/lighting.metal"
cp "$shadow" "$app/lighting.metal"
xcrun --sdk iphoneos metal -std=metal4.1 -mios-version-min=27.0 -c "$shadow" -o "$tmp/lighting.air"
xcrun --sdk iphoneos metallib "$tmp/lighting.air" -o "$tmp/lighting.metallib"

cp "$script_dir/Info.plist" "$app/Info.plist"
plutil -replace CFBundleDisplayName -string 'Amethyst MSL 4.1' "$app/Info.plist"
plutil -replace CFBundleExecutable -string AmethystMSL41 "$app/Info.plist"
plutil -replace CFBundleIdentifier -string org.angelauramc.amethyst.msl41 "$app/Info.plist"
plutil -replace CFBundleName -string AmethystMSL41 "$app/Info.plist"
plutil -replace CFBundleShortVersionString -string 0.1 "$app/Info.plist"
plutil -replace CFBundleVersion -string 1 "$app/Info.plist"
plutil -replace MinimumOSVersion -string 27.0 "$app/Info.plist"
revision="${GITHUB_SHA:-$(git -C "$repo_dir" rev-parse --short=12 HEAD)}"
if [[ -n "$(git -C "$repo_dir" status --porcelain)" ]]; then revision="${revision}-local"; fi
plutil -insert ProbeRevision -string "$revision" "$app/Info.plist"
plutil -insert DTXcodeBuild -string "$(xcodebuild -version | awk '/Build version/ {print $3}')" "$app/Info.plist"
plutil -insert DTSDKName -string "iphoneos$sdk_version" "$app/Info.plist"
plutil -lint "$app/Info.plist"

[[ "$(xcrun lipo -archs "$app/AmethystMSL41")" == arm64 ]]
build_info="$(xcrun vtool -show-build "$app/AmethystMSL41")"
printf '%s\n' "$build_info"
[[ "$build_info" == *'platform IOS'* && "$build_info" == *'minos 27.0'* && "$build_info" == *'sdk 27.2'* ]]

destination="$(cd "$out_dir" && pwd)/AmethystMSL41-unsigned.ipa"
(cd "$tmp" && zip -q -r AmethystMSL41-unsigned.ipa Payload)
mv -f "$tmp/AmethystMSL41-unsigned.ipa" "$destination"
shasum -a 256 "$destination"
