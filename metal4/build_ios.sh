#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/.." && pwd)"
out="${1:?usage: build_ios.sh OUTPUT_DIR}"
mkdir -p "$out"

xcode_version="$(xcodebuild -version)"
sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
if [[ "${xcode_version%%$'\n'*}" != 'Xcode 27.2' || "$sdk_version" != 27.2 ]]; then
    printf 'Expected Xcode 27.2 with the iOS 27.2 SDK. Found %s, SDK %s\n' "$xcode_version" "$sdk_version" >&2
    exit 1
fi
library="$out/libamethyst_metal4.dylib"
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=27.0 -O2 \
    -Wall -Wextra -Werror -I"$root/Natives" -dynamiclib "$script_dir/m0a/JniDiagnostics.c" \
    "$script_dir/m0b/JniCapture.c" "$script_dir/m0b/JniPresent.c" \
    -install_name @rpath/libamethyst_metal4.dylib -o "$library"
[[ "$(xcrun lipo -archs "$library")" == arm64 ]]
build="$(xcrun vtool -show-build "$library")"
[[ "$build" == *"platform IOS"* && "$build" == *"minos 27.0"* && "$build" == *"sdk 27.2"* ]]

pack_source="$script_dir/packs/amethyst.sun-shadow"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
xcrun --sdk iphoneos metal -std=metal4.1 -DAMETHYST_REQUIRE_MSL_4_1 -O2 -fno-fast-math -mios-version-min=27.0 \
    -c "$pack_source/lighting.metal" -o "$tmp/lighting.air"
xcrun --sdk iphoneos metallib "$tmp/lighting.air" -o "$tmp/lighting.metallib"
python3 - "$pack_source" "$tmp/lighting.metallib" "$out/amethyst.sun-shadow.metal4pack" <<'PY'
from pathlib import Path
import sys
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

source, library, output = map(Path, sys.argv[1:])
with ZipFile(output, "w") as archive:
    for path in (source / "pipeline.json", source / "lighting.metal", library):
        info = ZipInfo(path.name)
        info.create_system = 3
        info.external_attr = 0o100644 << 16
        archive.writestr(info, path.read_bytes(), compress_type=ZIP_DEFLATED)
PY
