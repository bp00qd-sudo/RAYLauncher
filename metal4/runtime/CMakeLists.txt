cmake_minimum_required(VERSION 3.22)
project(RAYLWJGL LANGUAGES C CXX)

set(module_dir "${LWJGL_SOURCE_DIR}/modules/lwjgl")
set(core_main "${module_dir}/core/src/main/c")
set(core_generated "${module_dir}/core/src/generated/c")

function(lwjgl_target target)
    target_compile_definitions(${target} PRIVATE LWJGL_MACOS LWJGL_arm64)
    target_compile_features(${target} PRIVATE c_std_11)
    target_include_directories(${target} PRIVATE
        "${JDK25_HOME}/include" "${JDK25_HOME}/include/darwin"
        "${core_main}" "${core_main}/macos")
    set_target_properties(${target} PROPERTIES
        INSTALL_NAME_DIR "@rpath" BUILD_WITH_INSTALL_NAME_DIR YES
        C_VISIBILITY_PRESET hidden CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
endfunction()

file(GLOB core_sources "${core_main}/*.c" "${core_generated}/*.c")
# SDL and MoltenVK do not use the desktop-only CGEvent API. The Objective-C
# runtime wrapper only needs declarations from the public iOS runtime header.
file(READ "${core_generated}/macos/org_lwjgl_system_macosx_ObjCRuntime.c" objc_runtime)
string(REPLACE "<objc/objc-runtime.h>" "<objc/runtime.h>" objc_runtime "${objc_runtime}")
file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/ObjCRuntime.c" "${objc_runtime}")
add_library(lwjgl SHARED ${core_sources}
    "${core_generated}/macos/org_lwjgl_system_macosx_CoreFoundation.c"
    "${core_generated}/macos/org_lwjgl_system_macosx_DynamicLinkLoader.c"
    "${CMAKE_CURRENT_BINARY_DIR}/ObjCRuntime.c")
lwjgl_target(lwjgl)
target_include_directories(lwjgl PRIVATE "${LIBFFI_PREFIX}/include")
target_link_libraries(lwjgl PRIVATE "${LIBFFI_PREFIX}/lib/libffi.a" "-framework CoreFoundation")

file(GLOB gl_sources "${module_dir}/opengl/src/generated/c/*.c")
list(FILTER gl_sources EXCLUDE REGEX "_WGL\\.c$")
add_library(lwjgl_opengl SHARED ${gl_sources})
lwjgl_target(lwjgl_opengl)
target_include_directories(lwjgl_opengl PRIVATE "${module_dir}/opengl/src/main/c")

file(GLOB stb_sources "${module_dir}/stb/src/generated/c/*.c")
add_library(lwjgl_stb SHARED ${stb_sources})
lwjgl_target(lwjgl_stb)
target_include_directories(lwjgl_stb PRIVATE "${module_dir}/stb/src/main/c")

file(GLOB vma_sources "${module_dir}/vma/src/generated/c/*.cpp")
add_library(lwjgl_vma SHARED ${vma_sources})
lwjgl_target(lwjgl_vma)
target_compile_features(lwjgl_vma PRIVATE cxx_std_20)
target_include_directories(lwjgl_vma PRIVATE
    "${module_dir}/vma/src/main/c" "${module_dir}/vulkan/src/main/c")
