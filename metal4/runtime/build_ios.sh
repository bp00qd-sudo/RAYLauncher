#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 3 ]]; then
    printf 'Usage: %s OUTPUT_DIR MOLTENVK_IOS_TAR JDK25_HOME\n' "$0" >&2
    exit 2
fi
script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_dir="$(cd "$script_dir/../.." && pwd)"
out_dir="$1"
archive="$2"
jdk="$3"
source "$script_dir/native-pins.env"

xcode_version="$(xcodebuild -version)"
sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
if [[ "$(head -n 1 <<< "$xcode_version")" != 'Xcode 26.2' || "$sdk_version" != '26.2' ]]; then
    printf 'Expected Xcode 26.2 and iPhoneOS SDK 26.2. Found %s, SDK %s\n' "$xcode_version" "$sdk_version" >&2
    exit 1
fi
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
clang="$(xcrun --sdk iphoneos --find clang)"
clangxx="$(xcrun --sdk iphoneos --find clang++)"
ar="$(xcrun --sdk iphoneos --find ar)"
ranlib="$(xcrun --sdk iphoneos --find ranlib)"
min_ios=26.0
if [[ ! -f "$jdk/include/jni.h" || ! -f "$jdk/include/darwin/jni_md.h" ]]; then
    printf 'JDK 25 Darwin JNI headers unavailable in %s\n' "$jdk" >&2
    exit 1
fi
printf '%s  %s\n' "$MOLTENVK_IOS_SHA256" "$archive" | shasum -a 256 -c -

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
source_dir="$tmp/source"
build_dir="$tmp/build"
stage_dir="$tmp/native"
mkdir -p "$source_dir" "$build_dir" "$stage_dir/licenses" "$stage_dir/include"
jobs="${CMAKE_BUILD_PARALLEL_LEVEL:-$(sysctl -n hw.logicalcpu)}"

fetch_source() {
    local name="$1" repo="$2" revision="$3"
    local checkout="$source_dir/$name"
    git init -q "$checkout"
    git -C "$checkout" fetch --quiet --depth 1 "$repo" "$revision"
    git -C "$checkout" checkout --quiet --detach FETCH_HEAD
    [[ "$(git -C "$checkout" rev-parse HEAD)" == "$revision" ]]
}

cmake_ios() {
    local src="$1" out="$2"
    shift 2
    cmake -G Ninja -S "$src" -B "$out" \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" \
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET="$min_ios" \
        -DCMAKE_C_COMPILER="$clang" -DCMAKE_CXX_COMPILER="$clangxx" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DCMAKE_BUILD_WITH_INSTALL_NAME_DIR=ON -DCMAKE_INSTALL_NAME_DIR=@rpath \
        -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_SKIP_RPATH=ON \
        -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY \
        -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY "$@"
}

stage_dylib() {
    local src="$1" name="$2"
    local dst="$stage_dir/$name"
    cp -L "$src" "$dst"
    chmod u+w "$dst"
    if [[ "$(xcrun otool -D "$dst" | sed -n '2p')" != "@rpath/$name" ]]; then
        xcrun install_name_tool -id "@rpath/$name" "$dst"
    fi
}

stage_license() {
    cp "$2" "$stage_dir/licenses/$1"
}

build_lwjgl() {
    fetch_source lwjgl https://github.com/LWJGL/lwjgl3.git "$LWJGL_COMMIT"
    fetch_source libffi https://github.com/LWJGL-CI/libffi.git "$LIBFFI_COMMIT"

    local ffi="$source_dir/libffi"
    local prefix="$build_dir/ffi-install"
    mkdir -p "$build_dir/ffi"
    (
        cd "$ffi"
        ./autogen.sh
    )
    (
        cd "$build_dir/ffi"
        export CC="$clang" AR="$ar" RANLIB="$ranlib"
        export CFLAGS="-target arm64-apple-ios$min_ios -isysroot $sdk -fPIC -O2"
        export LDFLAGS="-target arm64-apple-ios$min_ios -isysroot $sdk"
        "$ffi/configure" --build="$(sh "$ffi/config.guess")" --host=aarch64-apple-ios \
            --prefix="$prefix" --libdir="$prefix/lib" --disable-shared --enable-static \
            --disable-docs --disable-multi-os-directory
        make -j"$jobs"
        make install
    )
    if ! grep -Eq '^#define FFI_EXEC_TRAMPOLINE_TABLE 1$' "$build_dir/ffi/fficonfig.h"; then
        printf 'libffi did not select Darwin static callback trampolines\n' >&2
        exit 1
    fi

    cmake_ios "$script_dir" "$build_dir/lwjgl" -DLWJGL_SOURCE_DIR="$source_dir/lwjgl" \
        -DJDK25_HOME="$jdk" -DLIBFFI_PREFIX="$prefix"
    cmake --build "$build_dir/lwjgl" --parallel "$jobs"
    for library in liblwjgl liblwjgl_opengl liblwjgl_stb liblwjgl_vma; do
        stage_dylib "$build_dir/lwjgl/$library.dylib" "$library.dylib"
    done
    stage_license LWJGL.txt "$source_dir/lwjgl/LICENSE.md"
    stage_license libffi.txt "$ffi/LICENSE"
}

build_moltenvk() {
    local framework='MoltenVK/MoltenVK/dynamic/MoltenVK.xcframework/ios-arm64/MoltenVK.framework/MoltenVK'
    tar -xf "$archive" -C "$tmp" "$framework" MoltenVK/LICENSE
    stage_dylib "$tmp/$framework" libMoltenVK.dylib
    stage_license MoltenVK.txt "$tmp/MoltenVK/LICENSE"
}

verify_library() {
    local name="$1" path="$stage_dir/$1"
    shift
    local build symbols dependency
    [[ "$(xcrun lipo -archs "$path")" == arm64 ]]
    build="$(xcrun vtool -show-build "$path")"
    [[ "$build" == *'platform IOS'* ]]
    if [[ "$name" != 'libMoltenVK.dylib' ]]; then
        [[ "$build" == *'minos 26.0'* && "$build" == *'sdk 26.2'* ]]
    fi
    symbols="$(xcrun nm -gUj "$path")"
    for symbol in "$@"; do
        if ! grep -Fqx "_$symbol" <<<"$symbols"; then
            printf '%s is missing export %s\n' "$name" "$symbol" >&2
            exit 1
        fi
    done
    while IFS= read -r dependency; do
        case "$dependency" in
            /System/Library/*|/usr/lib/*|"@rpath/$name") ;;
            *)
                printf '%s depends on unexpected image %s\n' "$name" "$dependency" >&2
                exit 1
                ;;
        esac
    done < <(xcrun otool -L "$path" | awk 'NR > 1 { print $1 }')
}

source "$script_dir/build_providers.sh"
build_lwjgl
build_moltenvk
build_providers
verify_library liblwjgl.dylib JNI_OnLoad \
    Java_org_lwjgl_system_MemoryUtil_ngetPageSize Java_org_lwjgl_system_MemoryUtil_ngetCacheLineSize \
    Java_org_lwjgl_system_MemoryAccessJNI_getPointerSize Java_org_lwjgl_system_Upcalls_getCallbackHandler \
    Java_org_lwjgl_system_libffi_LibFFI_nffi_1call_1plan_1alloc
verify_library liblwjgl_opengl.dylib Java_org_lwjgl_opengl_GL32C_glDeleteSync
verify_library liblwjgl_stb.dylib Java_org_lwjgl_stb_STBImage_nstbi_1load__JJJJI
verify_library liblwjgl_vma.dylib Java_org_lwjgl_util_vma_Vma_nvmaCreateAllocator
verify_library libMoltenVK.dylib vkGetInstanceProcAddr vkExportMetalObjectsEXT
verify_library libSDL3.dylib SDL_Vulkan_CreateSurface SDL_GetWindowProperties RAYSDL_AttachView
verify_library libshaderc.dylib shaderc_compile_into_spv shaderc_compile_options_set_include_callbacks
verify_library libspirv-cross.dylib spvc_context_create spvc_compiler_compile
verify_library libopenal.dylib alcOpenDevice
verify_library libfreetype.dylib FT_Init_FreeType

mkdir -p "$out_dir"
cp -R "$stage_dir/." "$out_dir/"
