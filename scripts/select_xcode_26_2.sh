#!/usr/bin/env bash
set -euo pipefail

sudo xcode-select --switch /Applications/Xcode_26.2.app/Contents/Developer
version="$(xcodebuild -version)"
sdk="$(xcrun --sdk iphoneos --show-sdk-version)"
printf '%s\niOS SDK %s\n' "$version" "$sdk"
[[ "${version%%$'\n'*}" == 'Xcode 26.2' && "$sdk" == '26.2' ]]
