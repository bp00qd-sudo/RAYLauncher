"""Verify the Minecraft 26.3 development IPA before SideStore re-signing."""

import argparse
import hashlib
from io import BytesIO
import json
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import BadZipFile, ZipFile

from m0a_baseline import JAVA_RUNTIME, JNA_NATIVE_VERSION, JNA_VERSION, PACKAGED_NATIVE, file_digest


IOS_MINIMUM = "27.0"
IOS_SDK = "27.2"
SUN_SHADOW_PACK = "amethyst.sun-shadow.metal4pack"

NATIVE_SYMBOLS = {
    "liblwjgl.dylib": (
        "JNI_OnLoad", "Java_org_lwjgl_system_MemoryUtil_ngetPageSize",
        "Java_org_lwjgl_system_MemoryUtil_ngetCacheLineSize", "Java_org_lwjgl_system_MemoryAccessJNI_getPointerSize",
        "Java_org_lwjgl_system_Upcalls_getCallbackHandler",
        "Java_org_lwjgl_system_libffi_LibFFI_nffi_1call_1plan_1alloc",
    ),
    "liblwjgl_opengl.dylib": ("Java_org_lwjgl_opengl_GL32C_glDeleteSync",),
    "liblwjgl_stb.dylib": ("Java_org_lwjgl_stb_STBImage_nstbi_1load__JJJJI",),
    "liblwjgl_vma.dylib": ("Java_org_lwjgl_util_vma_Vma_nvmaCreateAllocator",),
    "libSDL3.dylib": ("SDL_Vulkan_CreateSurface", "SDL_GetWindowProperties", "RAYSDL_AttachView"),
    "libopenal.dylib": ("alcOpenDevice",),
    "libfreetype.dylib": ("FT_Init_FreeType",),
    "libjnidispatch.dylib": (
        "JNI_OnLoad", "Java_com_sun_jna_Native_getNativeVersion",
        "Java_com_sun_jna_Native_getAPIChecksum", "Java_com_sun_jna_Native_initIDs",
    ),
    "libshaderc.dylib": ("shaderc_compile_into_spv", "shaderc_compile_options_set_include_callbacks"),
    "libspirv-cross.dylib": ("spvc_context_create", "spvc_compiler_compile"),
    "libMoltenVK.dylib": ("vkGetInstanceProcAddr", "vkExportMetalObjectsEXT"),
    "libRAYVulkan.dylib": (
        "vkGetInstanceProcAddr", "vkGetDeviceProcAddr", "vkAcquireNextImageKHR", "vkAcquireNextImage2KHR",
        "vkQueueSubmit", "vkQueueSubmit2", "vkQueueSubmit2KHR", "vkQueuePresentKHR",
        "vkCreateInstance", "vkDestroyInstance", "vkCreateDevice", "vkDestroyDevice",
        "vkQueueWaitIdle", "vkDeviceWaitIdle", "RAYVulkanInitialize", "RAYVulkanSetActive", "RAYVulkanEnterBackground",
        "RAYVulkanWillResignActive", "RAYVulkanConfigureM0b", "RAYVulkanM0bBegin", "RAYVulkanM0bAbort",
        "RAYVulkanM0bMarkHandoff", "RAYVulkanM0bSetEnhancement", "RAYVulkanM0bRecording",
        "RAYVulkanM1SetHost", "RAYVulkanConfigureM1", "RAYVulkanM1Create", "RAYVulkanM1Configure",
        "RAYVulkanM1Acquire", "RAYVulkanM1CanScale", "RAYVulkanM1Begin", "RAYVulkanM1Abort",
        "RAYVulkanM1SetBenchmark", "RAYVulkanM1SetHitchTrace", "RAYVulkanM1Close",
        "Java_net_kdt_pojavlaunch_SceneGate_isSceneInactive", "Java_net_kdt_pojavlaunch_SceneGate_awaitForeground",
    ),
    "libamethyst_metal4.dylib": (
        "Java_dev_amethyst_metal4_Metal4Diagnostics_nativeProbeXor", "Java_dev_amethyst_metal4_M0bFrame_nativeOpen",
        "Java_dev_amethyst_metal4_M0bFrame_nativeBegin", "Java_dev_amethyst_metal4_M0bFrame_nativeAbort",
        "Java_dev_amethyst_metal4_M0bFrame_nativeMarkHandoff", "Java_dev_amethyst_metal4_M0bFrame_nativeSetEnhancement",
        "Java_dev_amethyst_metal4_M0bFrame_nativeRecording",
        "Java_dev_amethyst_metal4_M1Native_nativeOpen", "Java_dev_amethyst_metal4_M1Native_nativeCreate",
        "Java_dev_amethyst_metal4_M1Native_nativeConfigure", "Java_dev_amethyst_metal4_M1Native_nativeIsSuboptimal",
        "Java_dev_amethyst_metal4_M1Native_nativeAcquire", "Java_dev_amethyst_metal4_M1Native_nativeCanScale",
        "Java_dev_amethyst_metal4_M1Native_nativeBegin", "Java_dev_amethyst_metal4_M1Native_nativeAbort",
        "Java_dev_amethyst_metal4_M1Native_nativeSetBenchmark", "Java_dev_amethyst_metal4_M1Native_nativeClose",
    ),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def tool(*command):
    result = subprocess.run(command, text=True, capture_output=True, check=False)
    if result.returncode:
        raise ValueError(f"{' '.join(str(part) for part in command)}: {result.stderr.strip()}")
    return result.stdout


def digest_member(ipa, name):
    with ipa.open(name) as stream:
        digest = hashlib.sha256()
        for block in iter(lambda: stream.read(2**20), b""):
            digest.update(block)
    return digest.hexdigest()


def version_tuple(version):
    fields = tuple(int(part) for part in version.split("."))
    return fields + (0,) * (3 - len(fields))


def verify_macho(path, prebuilt=False):
    require(tool("xcrun", "lipo", "-archs", path).strip() == "arm64", f"{path.name}: expected arm64")
    details = tool("xcrun", "vtool", "-show-build", path)
    fields = dict(re.findall(r"^\s*(platform|minos|sdk)\s+(\S+)", details, re.MULTILINE))
    require(fields.get("platform") == "IOS", f"{path.name}: expected the iOS device platform")
    actual = version_tuple(fields.get("minos", "999"))
    requested = version_tuple(IOS_MINIMUM)
    require(actual <= requested if prebuilt else actual == requested,
            f"{path.name}: incompatible deployment version {fields.get('minos')}")
    if not prebuilt:
        require(version_tuple(fields.get("sdk", "0")) == version_tuple(IOS_SDK),
                f"{path.name}: expected iOS {IOS_SDK} SDK")
    return fields


def materialize(ipa, member, directory):
    path = directory / PurePosixPath(member).name
    with ipa.open(member) as source, path.open("wb") as output:
        shutil.copyfileobj(source, output)
    return path


def text_digest(path):
    output = tool("xcrun", "otool", "-X", "-s", "__TEXT", "__text", path).strip()
    require(output, f"{path.name}: Mach-O code section is empty")
    return hashlib.sha256(output.encode()).hexdigest()


def verify_dylib(path, bundle_dir=""):
    official = path.name == "libMoltenVK.dylib"
    details = verify_macho(path, prebuilt=official)
    symbols = {line.split()[-1] for line in tool("xcrun", "nm", "-gU", path).splitlines() if line.split()}
    required = {"_" + name for name in NATIVE_SYMBOLS[path.name]}
    require(required <= symbols, f"{path.name}: missing symbols {sorted(required - symbols)}")
    install_name = tool("xcrun", "otool", "-D", path).splitlines()[1].strip()
    expected_install_name = "@rpath/MoltenVK.framework/MoltenVK" if official else f"@rpath/{path.name}"
    require(install_name == expected_install_name, f"{path.name}: unexpected install name {install_name}")
    load_commands = tool("xcrun", "otool", "-L", path).splitlines()
    if path.name == "libjnidispatch.dylib":
        require(f"current version {JNA_NATIVE_VERSION})" in load_commands[1],
                f"{path.name}: expected JNA native ABI {JNA_NATIVE_VERSION}")
    dependencies = [line.strip().split(" (", 1)[0] for line in load_commands[2:]]
    for dependency in dependencies:
        if dependency.startswith(("/usr/lib/", "/System/Library/")):
            continue
        prefix = "@loader_path/"
        relative = dependency.removeprefix(prefix)
        require(dependency.startswith(prefix) and relative in PACKAGED_NATIVE and bundle_dir == "minecraft26",
                f"{path.name}: unresolved or ambiguous dependency {dependency}")
    return {**details, "installName": install_name, "dependencies": dependencies, "sha256": file_digest(path)}


def verify_ipa(ipa, runtime, metal4):
    names = ipa.namelist()
    require(len(set(names)) == len(names), "Duplicate IPA member names")
    manifests = [name for name in names if re.fullmatch(r"Payload/[^/]+\.app/Info.plist", name)]
    require(len(manifests) == 1, "Expected one launcher app in the IPA")
    info_path = manifests[0]
    info = plistlib.loads(ipa.read(info_path))
    supports_game_mode = info.get("LSSupportsGameMode")
    require(supports_game_mode is True, "Development IPA must declare LSSupportsGameMode as true")
    require(info.get("UIFileSharingEnabled") is True and info.get("LSSupportsOpeningDocumentsInPlace") is True,
            "Development IPA must expose Documents logs in Files")
    app = info_path.removesuffix("Info.plist")
    java_dir = f"{app}libs/minecraft26/"
    native_dir = f"{app}Frameworks/minecraft26/"
    java_home = f"{app}java_runtimes/java-25-openjdk/"

    expected_manifest = (runtime / "runtime.json").read_bytes()
    require(ipa.read(f"{java_dir}runtime.json") == expected_manifest, "Packaged runtime manifest differs from staging")
    manifest = json.loads(expected_manifest)
    require(manifest["schema"] == 1 and manifest["minecraft"] == "26.3" and manifest["lwjgl"] == "3.4.3"
            and manifest["javaRuntime"] == JAVA_RUNTIME and manifest["jna"] == JNA_VERSION
            and manifest["jnaNative"] == JNA_NATIVE_VERSION, "Expected the pinned Minecraft 26.3 runtime")
    packaged_jars = {name.removeprefix(java_dir) for name in names if name.startswith(java_dir) and name.endswith(".jar")}
    require(packaged_jars == manifest["java"].keys(), "Unexpected packaged Java modules")
    for name, digest in manifest["java"].items():
        require(digest_member(ipa, f"{java_dir}{name}") == digest, f"{name}: archive digest mismatch")
    for module in ("jna", "jna-platform"):
        name = f"{module}-{JNA_VERSION}.jar"
        require(name in packaged_jars, f"{name}: missing runtime module")
        with ZipFile(BytesIO(ipa.read(f"{java_dir}{name}"))) as jar:
            require(f"Bundle-Version: {JNA_VERSION}" in jar.read("META-INF/MANIFEST.MF").decode().splitlines(),
                    f"{name}: Java library version mismatch")
    agent = "raylauncher-minecraft26-agent.jar"
    agent_digest = digest_member(ipa, f"{app}{agent}")
    require(agent_digest == file_digest(runtime / agent), "Packaged Minecraft 26.3 agent differs from staging")
    packaged_native = {name.removeprefix(native_dir) for name in names if name.startswith(native_dir) and name.endswith(".dylib")}
    require(packaged_native == manifest["native"].keys() == PACKAGED_NATIVE, "Unexpected Minecraft 26.3 native libraries")
    require(any(name.startswith(f"{app}minecraft26-licenses/") and not name.endswith("/") for name in names),
            "Native runtime licenses are missing from the IPA")
    release = ipa.read(f"{java_home}release").decode()
    require(f'JAVA_RUNTIME_VERSION="{JAVA_RUNTIME}"' in release, "Java 25 release metadata mismatch")
    pack_path = f"{app}{SUN_SHADOW_PACK}"
    pack_digest = digest_member(ipa, pack_path)
    require(pack_digest == file_digest(metal4 / SUN_SHADOW_PACK), "Packaged shader pack differs from the MSL 4.1 build")
    with ZipFile(BytesIO(ipa.read(pack_path))) as pack:
        descriptor = json.loads(pack.read("pipeline.json"))
        require(descriptor["id"] == "amethyst.sun-shadow" and descriptor["formatVersion"] == 1,
                "Unexpected bundled shader pack")
        require(pack.read(descriptor["library"]).startswith(b"MTLB"), "Bundled Metal library is missing")
        pack.getinfo(descriptor["source"])

    with TemporaryDirectory(prefix="minecraft26-ipa-") as temporary:
        directory = Path(temporary)
        executable = materialize(ipa, f"{app}{info['CFBundleExecutable']}", directory)
        executable_build = verify_macho(executable)
        require(version_tuple(info["MinimumOSVersion"]) == version_tuple(executable_build["minos"]),
                "Bundle and launcher deployment versions differ")
        entitlements = plistlib.loads(tool("ldid", "-e", executable).encode())
        require(entitlements.get("get-task-allow") is True, "Development IPA lacks get-task-allow")
        require(entitlements.get("com.apple.developer.kernel.increased-memory-limit") is True,
                "Development IPA lacks increased-memory-limit")
        native_evidence = {}
        for name in sorted(PACKAGED_NATIVE):
            staged = runtime / "native" / name
            require(file_digest(staged) == manifest["native"][name], f"{name}: staged native digest mismatch")
            packaged = materialize(ipa, f"{native_dir}{name}", directory)
            evidence = verify_dylib(packaged, "minecraft26")
            # Re-signing may replace the signature and change __LINKEDIT. The compiled __TEXT sections must match.
            evidence["codeSha256"] = text_digest(packaged)
            require(evidence["codeSha256"] == text_digest(staged), f"{name}: packaged native code differs")
            native_evidence[name] = evidence
        metal = materialize(ipa, f"{app}Frameworks/libamethyst_metal4.dylib", directory)
        native_evidence[metal.name] = verify_dylib(metal)
        for name in ("lib/libjli.dylib", "lib/server/libjvm.dylib"):
            library = materialize(ipa, f"{java_home}{name}", directory)
            native_evidence[library.name] = {**verify_macho(library, prebuilt=True), "sha256": file_digest(library)}

    return {
        "bundleIdentifier": info["CFBundleIdentifier"],
        "minimumOS": info["MinimumOSVersion"],
        "supportsGameMode": supports_game_mode,
        "executable": executable_build,
        "packagingEntitlements": entitlements,
        "javaRuntime": JAVA_RUNTIME,
        "jna": JNA_VERSION,
        "jnaNative": JNA_NATIVE_VERSION,
        "agentSha256": agent_digest,
        "bundledShaderPack": {"name": SUN_SHADOW_PACK, "sha256": pack_digest},
        "java": manifest["java"],
        "native": native_evidence,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--runtime", type=Path, required=True)
    parser.add_argument("--metal4", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    try:
        with ZipFile(args.ipa) as ipa:
            report = verify_ipa(ipa, args.runtime, args.metal4)
        report["sha256"] = file_digest(args.ipa)
        args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    except (BadZipFile, KeyError, IndexError, OSError, ValueError) as error:
        print(f"IPA verification failed: {error}", file=sys.stderr)
        return 1
    print(f"Verified {args.ipa.name}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
