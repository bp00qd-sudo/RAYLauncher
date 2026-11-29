#!/usr/bin/env bash

build_sdl() {
    fetch_source sdl https://github.com/libsdl-org/SDL.git "$SDL_COMMIT"
    local sdl="$source_dir/sdl"
    local patch="$repo_dir/Natives/runtime26/sdl-uikit.patch"
    git -C "$sdl" apply --check "$patch"
    git -C "$sdl" apply "$patch"
    cmake_ios "$sdl" "$build_dir/sdl" \
        -DCMAKE_LIBRARY_OUTPUT_DIRECTORY="$build_dir/sdl/lib" \
        -DCMAKE_C_FLAGS=-fblocks -DSDL_SHARED=ON -DSDL_STATIC=OFF \
        -DSDL_VULKAN=ON -DSDL_METAL=ON -DSDL_TEST_LIBRARY=OFF \
        -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF
    cmake --build "$build_dir/sdl" --target SDL3-shared --parallel "$jobs"
    stage_dylib "$build_dir/sdl/lib/libSDL3.dylib" libSDL3.dylib
    cp -R "$sdl/include/SDL3" "$stage_dir/include/"
    stage_license SDL.txt "$sdl/LICENSE.txt"
}

build_shaderc() {
    fetch_source shaderc https://github.com/google/shaderc.git "$SHADERC_COMMIT"
    fetch_source glslang https://github.com/KhronosGroup/glslang.git "$GLSLANG_COMMIT"
    fetch_source spirv-headers https://github.com/KhronosGroup/SPIRV-Headers.git "$SPIRV_HEADERS_COMMIT"
    fetch_source spirv-tools https://github.com/KhronosGroup/SPIRV-Tools.git "$SPIRV_TOOLS_COMMIT"
    local shaderc="$source_dir/shaderc"
    cmake_ios "$shaderc" "$build_dir/shaderc" \
        -DCMAKE_LIBRARY_OUTPUT_DIRECTORY="$build_dir/shaderc/lib" \
        -DBUILD_SHARED_LIBS=OFF -DSPIRV_TOOLS_BUILD_STATIC=ON \
        -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON \
        -DSHADERC_SKIP_EXECUTABLES=ON -DSHADERC_SKIP_COPYRIGHT_CHECK=ON \
        -DSHADERC_ENABLE_WERROR_COMPILE=OFF \
        -DSHADERC_GLSLANG_DIR="$source_dir/glslang" \
        -DSHADERC_SPIRV_HEADERS_DIR="$source_dir/spirv-headers" \
        -DSHADERC_SPIRV_TOOLS_DIR="$source_dir/spirv-tools" \
        -DCMAKE_SHARED_LINKER_FLAGS=-Wl,-exported_symbols_list,"$script_dir/shaderc.exports"
    cmake --build "$build_dir/shaderc" --target shaderc_shared --parallel "$jobs"
    stage_dylib "$build_dir/shaderc/lib/libshaderc_shared.dylib" libshaderc.dylib
    stage_license shaderc.txt "$shaderc/LICENSE"
    stage_license glslang.txt "$source_dir/glslang/LICENSE.txt"
    stage_license SPIRV-Headers.txt "$source_dir/spirv-headers/LICENSE"
    stage_license SPIRV-Tools.txt "$source_dir/spirv-tools/LICENSE"
}

build_providers() {
    build_sdl
    build_shaderc

    fetch_source spirv-cross https://github.com/KhronosGroup/SPIRV-Cross.git "$SPIRV_CROSS_COMMIT"
    cmake_ios "$source_dir/spirv-cross" "$build_dir/spirv-cross" \
        -DCMAKE_LIBRARY_OUTPUT_DIRECTORY="$build_dir/spirv-cross/lib" \
        -DSPIRV_CROSS_SHARED=ON -DSPIRV_CROSS_STATIC=OFF \
        -DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF \
        -DSPIRV_CROSS_ENABLE_MSL=ON
    cmake --build "$build_dir/spirv-cross" --target spirv-cross-c-shared --parallel "$jobs"
    stage_dylib "$build_dir/spirv-cross/lib/libspirv-cross-c-shared.dylib" libspirv-cross.dylib
    stage_license SPIRV-Cross.txt "$source_dir/spirv-cross/LICENSE"

    fetch_source openal https://github.com/kcat/openal-soft.git "$OPENAL_COMMIT"
    cmake_ios "$source_dir/openal" "$build_dir/openal" \
        -DCMAKE_LIBRARY_OUTPUT_DIRECTORY="$build_dir/openal/lib" \
        -DLIBTYPE=SHARED -DALSOFT_UTILS=OFF -DALSOFT_EXAMPLES=OFF -DALSOFT_TESTS=OFF \
        -DALSOFT_BACKEND_COREAUDIO=ON -DALSOFT_REQUIRE_COREAUDIO=ON
    cmake --build "$build_dir/openal" --target OpenAL --parallel "$jobs"
    stage_dylib "$build_dir/openal/lib/libopenal.dylib" libopenal.dylib
    stage_license OpenAL-Soft.txt "$source_dir/openal/COPYING"
    stage_license OpenAL-pffft.txt "$source_dir/openal/LICENSE-pffft"

    fetch_source freetype https://github.com/freetype/freetype.git "$FREETYPE_COMMIT"
    cmake_ios "$source_dir/freetype" "$build_dir/freetype" \
        -DCMAKE_LIBRARY_OUTPUT_DIRECTORY="$build_dir/freetype/lib" \
        -DBUILD_SHARED_LIBS=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON \
        -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON
    cmake --build "$build_dir/freetype" --target freetype --parallel "$jobs"
    stage_dylib "$build_dir/freetype/lib/libfreetype.dylib" libfreetype.dylib
    stage_license FreeType.txt "$source_dir/freetype/docs/FTL.TXT"
}
