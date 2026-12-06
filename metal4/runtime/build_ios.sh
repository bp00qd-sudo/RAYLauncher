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
if [[ "$(head -n 1 <<< "$xcode_version")" != 'Xcode 27.2' || "$sdk_version" != '27.2' ]]; then
    printf 'Expected Xcode 27.2 and iPhoneOS SDK 27.2. Found %s, SDK %s\n' "$xcode_version" "$sdk_version" >&2
    exit 1
fi
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
clang="$(xcrun --sdk iphoneos --find clang)"
clangxx="$(xcrun --sdk iphoneos --find clang++)"
ar="$(xcrun --sdk iphoneos --find ar)"
ranlib="$(xcrun --sdk iphoneos --find ranlib)"
min_ios=27.0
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

build_libffi() {
    fetch_source libffi https://github.com/LWJGL-CI/libffi.git "$LIBFFI_COMMIT"

    local ffi="$source_dir/libffi"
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
            --prefix="$ffi_prefix" --libdir="$ffi_prefix/lib" --disable-shared --enable-static \
            --disable-docs --disable-multi-os-directory
        make -j"$jobs"
        make install
    )
    if ! grep -Eq '^#define FFI_EXEC_TRAMPOLINE_TABLE 1$' "$build_dir/ffi/fficonfig.h"; then
        printf 'libffi did not select Darwin static callback trampolines\n' >&2
        exit 1
    fi
    stage_license libffi.txt "$ffi/LICENSE"
}

build_lwjgl() {
    fetch_source lwjgl https://github.com/LWJGL/lwjgl3.git "$LWJGL_COMMIT"
    cmake_ios "$script_dir" "$build_dir/lwjgl" -DLWJGL_SOURCE_DIR="$source_dir/lwjgl" \
        -DJDK25_HOME="$jdk" -DLIBFFI_PREFIX="$ffi_prefix"
    cmake --build "$build_dir/lwjgl" --parallel "$jobs"
    for library in liblwjgl liblwjgl_opengl liblwjgl_stb liblwjgl_vma; do
        stage_dylib "$build_dir/lwjgl/$library.dylib" "$library.dylib"
    done
    stage_license LWJGL.txt "$source_dir/lwjgl/LICENSE.md"
}

build_jna() {
    fetch_source jna https://github.com/java-native-access/jna.git "$JNA_COMMIT"
    local jna="$source_dir/jna" work="$build_dir/jna"
    local major minor revision checksum version
    major="$(sed -n 's/.*name="jni.major" value="\([0-9]*\)".*/\1/p' "$jna/common.xml")"
    minor="$(sed -n 's/.*name="jni.minor" value="\([0-9]*\)".*/\1/p' "$jna/common.xml")"
    revision="$(sed -n 's/.*name="jni.revision" value="\([0-9]*\)".*/\1/p' "$jna/common.xml")"
    checksum="$(sed -n 's/.*name="jni.md5" value="\([0-9a-f]*\)".*/\1/p' "$jna/common.xml")"
    version="$major.$minor.$revision"
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$checksum" =~ ^[0-9a-f]{32}$ ]]; then
        printf 'Could not read the JNA native API version and checksum\n' >&2
        exit 1
    fi

    mkdir -p "$work/headers" "$work/classes"
    (
        cd "$jna"
        find src -name '*.java' -print > "$work/sources"
        "$jdk/bin/javac" --release 8 -encoding UTF-8 -h "$work/headers" -d "$work/classes" "@$work/sources"
    )
    "$clang" -target "arm64-apple-ios$min_ios" -isysroot "$sdk" -O2 -fPIC -fvisibility=hidden \
        -D_REENTRANT -DNO_JAWT -DTARGET_RT_MAC_CFM=0 -DFFI_STATIC_BUILD \
        "-DJNA_JNI_VERSION=\"$version\"" "-DCHECKSUM=\"$checksum\"" \
        -I"$jdk/include" -I"$jdk/include/darwin" -I"$work/headers" -I"$ffi_prefix/include" \
        -x objective-c "$jna/native/dispatch.c" "$jna/native/callback.c" \
        -x none "$ffi_prefix/lib/libffi.a" -dynamiclib -framework Foundation \
        -install_name @rpath/libjnidispatch.dylib -compatibility_version "$major.0.0" -current_version "$version" \
        -o "$work/libjnidispatch.dylib"
    stage_dylib "$work/libjnidispatch.dylib" libjnidispatch.dylib
    stage_license JNA-Apache-2.0.txt "$jna/AL2.0"
}

build_moltenvk() {
    local framework='MoltenVK/MoltenVK/dynamic/MoltenVK.xcframework/ios-arm64/MoltenVK.framework/MoltenVK'
    tar -xf "$archive" -C "$tmp" "$framework" MoltenVK/LICENSE MoltenVK/MoltenVK/include
    # The shim opens the official image by absolute path. Keep its install name.
    cp "$tmp/$framework" "$stage_dir/libMoltenVK.dylib"
    chmod u+w "$stage_dir/libMoltenVK.dylib"
    stage_license MoltenVK.txt "$tmp/MoltenVK/LICENSE"
}

build_vulkan_shim() {
    local native="$repo_dir/Natives/runtime26" headers="$tmp/MoltenVK/MoltenVK/include"
    local -a includes=(-I"$jdk/include" -I"$jdk/include/darwin" -I"$headers")
    xcrun --sdk macosx clang -std=gnu11 -Wall -Wextra -Werror "${includes[@]}" \
        "$repo_dir/scripts/test_vulkan_shim.c" -o "$tmp/vulkan-shim-test"
    "$tmp/vulkan-shim-test"
    xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -I"$headers" \
        -framework Foundation -framework Metal "$repo_dir/scripts/test_vulkan_lifecycle.mm" -o "$tmp/vulkan-lifecycle-test"
    "$tmp/vulkan-lifecycle-test"
    "$clang" -target "arm64-apple-ios$min_ios" -isysroot "$sdk" -O2 -fvisibility=hidden \
        -std=gnu11 -Wall -Wextra -Werror "${includes[@]}" \
        -c "$native/vulkan-shim.c" -o "$tmp/vulkan-shim.o"
    local shader
    for shader in m0b-enhancement m0b-temporal-depth m1-present; do
        xcrun --sdk iphoneos metal -std=metal4.1 -Wall -Wextra -Werror -O2 -fno-fast-math -mios-version-min="$min_ios" \
            -c "$native/$shader.metal" -o "$tmp/$shader.air"
    done
    xcrun --sdk iphoneos metallib "$tmp/m0b-enhancement.air" "$tmp/m0b-temporal-depth.air" \
        "$tmp/m1-present.air" -o "$tmp/m0b-enhancement.metallib"
    (cd "$tmp" && xxd -i m0b-enhancement.metallib) | sed 's/^unsigned /static const unsigned /' > "$tmp/m0b-enhancement-library.inc"
    "$clangxx" -target "arm64-apple-ios$min_ios" -isysroot "$sdk" -O2 -fvisibility=hidden \
        -std=c++17 -fobjc-arc -Wall -Wextra -Werror "${includes[@]}" -I"$tmp" \
        -framework Foundation -framework Metal -framework MetalFX -framework QuartzCore -framework CoreGraphics \
        -dynamiclib -install_name @rpath/libRAYVulkan.dylib \
        "$tmp/vulkan-shim.o" "$native/m0b-frame.mm" "$native/m0b-lifecycle.mm" \
        "$native/m0b-enhancement.mm" "$native/m0b-temporal.mm" "$native/m1-present.mm" -o "$stage_dir/libRAYVulkan.dylib"
}

verify_library() {
    local name="$1" path="$stage_dir/$1"
    shift
    local build symbols dependency install_name="@rpath/$name"
    [[ "$(xcrun lipo -archs "$path")" == arm64 ]]
    build="$(xcrun vtool -show-build "$path")"
    [[ "$build" == *'platform IOS'* ]]
    if [[ "$name" != 'libMoltenVK.dylib' ]]; then
        [[ "$build" == *"minos $min_ios"* && "$build" == *"sdk $sdk_version"* ]]
    else
        install_name='@rpath/MoltenVK.framework/MoltenVK'
    fi
    [[ "$(xcrun otool -D "$path" | sed -n '2p')" == "$install_name" ]]
    symbols="$(xcrun nm -gUj "$path")"
    for symbol in "$@"; do
        if ! grep -Fqx "_$symbol" <<<"$symbols"; then
            printf '%s is missing export %s\n' "$name" "$symbol" >&2
            exit 1
        fi
    done
    while IFS= read -r dependency; do
        case "$dependency" in
            /System/Library/*|/usr/lib/*|"$install_name") ;;
            *)
                printf '%s depends on unexpected image %s\n' "$name" "$dependency" >&2
                exit 1
                ;;
        esac
    done < <(xcrun otool -L "$path" | awk 'NR > 1 { print $1 }')
}

source "$script_dir/build_providers.sh"
ffi_prefix="$build_dir/ffi-install"
build_moltenvk
build_vulkan_shim
build_libffi
build_lwjgl
build_jna
build_providers
verify_library liblwjgl.dylib JNI_OnLoad \
    Java_org_lwjgl_system_MemoryUtil_ngetPageSize Java_org_lwjgl_system_MemoryUtil_ngetCacheLineSize \
    Java_org_lwjgl_system_MemoryAccessJNI_getPointerSize Java_org_lwjgl_system_Upcalls_getCallbackHandler \
    Java_org_lwjgl_system_libffi_LibFFI_nffi_1call_1plan_1alloc
verify_library liblwjgl_opengl.dylib Java_org_lwjgl_opengl_GL32C_glDeleteSync
verify_library liblwjgl_stb.dylib Java_org_lwjgl_stb_STBImage_nstbi_1load__JJJJI
verify_library liblwjgl_vma.dylib Java_org_lwjgl_util_vma_Vma_nvmaCreateAllocator
verify_library libMoltenVK.dylib vkGetInstanceProcAddr vkGetDeviceProcAddr vkExportMetalObjectsEXT \
    vkAcquireNextImageKHR vkAcquireNextImage2KHR vkQueueSubmit vkQueueSubmit2 vkQueueSubmit2KHR \
    vkQueuePresentKHR vkQueueWaitIdle vkDeviceWaitIdle
verify_library libRAYVulkan.dylib vkGetInstanceProcAddr vkGetDeviceProcAddr \
    vkCreateInstance vkDestroyInstance vkCreateDevice vkDestroyDevice \
    vkAcquireNextImageKHR vkAcquireNextImage2KHR vkQueueSubmit vkQueueSubmit2 vkQueueSubmit2KHR \
    vkQueuePresentKHR vkQueueWaitIdle vkDeviceWaitIdle RAYVulkanInitialize RAYVulkanSetActive RAYVulkanEnterBackground \
    RAYVulkanWillResignActive RAYVulkanConfigureM0b RAYVulkanM0bBegin RAYVulkanM0bAbort RAYVulkanM0bMarkHandoff RAYVulkanM0bSetEnhancement \
    RAYVulkanM0bRecording \
    RAYVulkanM1SetHost RAYVulkanConfigureM1 RAYVulkanM1Create RAYVulkanM1Configure RAYVulkanM1Acquire \
    RAYVulkanM1CanScale RAYVulkanM1Begin RAYVulkanM1Abort RAYVulkanM1SetBenchmark RAYVulkanM1SetHitchTrace RAYVulkanM1Close \
    Java_net_kdt_pojavlaunch_SceneGate_isSceneInactive Java_net_kdt_pojavlaunch_SceneGate_awaitForeground
verify_library libSDL3.dylib SDL_Vulkan_CreateSurface SDL_GetWindowProperties RAYSDL_AttachView
verify_library libshaderc.dylib shaderc_compile_into_spv shaderc_compile_options_set_include_callbacks
verify_library libspirv-cross.dylib spvc_context_create spvc_compiler_compile
verify_library libopenal.dylib alcOpenDevice
verify_library libfreetype.dylib FT_Init_FreeType
verify_library libjnidispatch.dylib JNI_OnLoad Java_com_sun_jna_Native_getNativeVersion \
    Java_com_sun_jna_Native_getAPIChecksum Java_com_sun_jna_Native_initIDs

mkdir -p "$out_dir"
cp -R "$stage_dir/." "$out_dir/"
