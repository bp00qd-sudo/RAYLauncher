"""Print, download, or verify the published Amethyst Metal 4 M0a inputs."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass
import hashlib
from http.client import HTTPException
import json
from pathlib import Path
import shutil
import sys
from tempfile import NamedTemporaryFile
from urllib.request import Request, urlopen
from zipfile import ZipFile


@dataclass(frozen=True)
class Artifact:
    version: str
    filename: str
    url: str
    algorithm: str
    digest: str


JAVA_RUNTIME = "25.0.5.0.3-internal-adhoc.runner.openjdk-25"
JAVA_RUNTIME_TARBALL = "jre25-ios-arm64-20261030-release.tar.xz"
JNA_VERSION = "5.17.0"
JNA_NATIVE_VERSION = "7.0.4"

ARTIFACTS = {
    "minecraft-manifest": Artifact(
        "26.3", "26.3.json",
        "https://piston-meta.mojang.com/v1/packages/daeed026145a189ff7234dcd8ed5b916dc18fa9b/26.3.json",
        "sha1", "daeed026145a189ff7234dcd8ed5b916dc18fa9b",
    ),
    "minecraft-client": Artifact(
        "26.3", "26.3-client.jar",
        "https://piston-data.mojang.com/v1/objects/e877b6a07acd633fb3bb475002175cec036e7b87/client.jar",
        "sha1", "e877b6a07acd633fb3bb475002175cec036e7b87",
    ),
    "fabric-profile": Artifact(
        "0.19.5-26.3", "fabric-loader-0.19.5-26.3.json",
        "https://meta.fabricmc.net/v2/versions/loader/26.3/0.19.5/profile/json",
        "sha256-fabric-profile", "b607511943b20dc1aec2549b6e3a520faa636aa79ee9acfd6041677916f9b1a5",
    ),
    "fabric-loader": Artifact(
        "0.19.5", "fabric-loader-0.19.5.jar",
        "https://maven.fabricmc.net/net/fabricmc/fabric-loader/0.19.5/fabric-loader-0.19.5.jar",
        "sha256", "93044e4dd46de5d8136701292f05e868da096d2c9fddb4793e4fdbcc63efc695",
    ),
    # This release contains the exact API module versions Vitrail compiles against.
    "fabric-api": Artifact(
        "0.166.2+26.3", "fabric-api-0.166.2+26.3.jar",
        "https://maven.fabricmc.net/net/fabricmc/fabric-api/fabric-api/0.166.2%2B26.3/"
        "fabric-api-0.166.2%2B26.3.jar",
        "sha512", "fb686a9fa923248328107a12498229d6951e316257f18b7d0e4cbd6885ba447ed5"
        "0a44076a8a5ba47cfe2043b329db3587ab000aeab1face26b2587a5d4ba6b5",
    ),
    "sodium": Artifact(
        "0.9.2+mc26.3", "sodium-fabric-0.9.2+mc26.3.jar",
        "https://cdn.modrinth.com/data/AANobbMI/versions/bAZQdGpg/sodium-fabric-0.9.2%2Bmc26.3.jar",
        "sha512", "f3f260f204b8ce5e8777c2c73f537956755ec61f3817b0b78b5e5568e8aa40f14"
        "891f146475075109747665c7c88a45ca0ca9a8df3c68d79c58ecdaa8d8c4b93",
    ),
    "vitrail": Artifact(
        "0.13.0-beta+mc26.3", "vitrail-0.13.0-beta+mc26.3.jar",
        "https://github.com/avpbynf/vitrail-shaders/releases/download/v0.13.0-beta/"
        "vitrail-0.13.0-beta+mc26.3.jar",
        "sha256", "611fab38ac39f9d1b150c93c31daa1a77a605d828a4a11d99835dbcbcb4e3c88",
    ),
    "complementary": Artifact(
        "r5.9", "ComplementaryUnbound_r5.9.zip",
        "https://cdn.modrinth.com/data/R6NEzAwj/versions/w6dISYOd/ComplementaryUnbound_r5.9.zip",
        "sha512", "2485490c52c4bf9fa35e015a926d4f7863c2b74f4d8f82fa93432490a361f5d6a"
        "36070ee5b3033fa9d90c51a768823a688d2660fb2a736366ae37541438d798e",
    ),
    "java-ios": Artifact(
        JAVA_RUNTIME, "jre25-ios-aarch64.zip",
        "https://github.com/Raymon82777/angelauramc-openjdk-build/releases/download/"
        "jre25-ios-upcallstub-20261030/jre25-ios-aarch64.zip",
        "sha256", "e6d1179deebcca9f1d68a3d231e074c58030f03ed357be8ca819407253fbd7fd",
    ),
    "moltenvk": Artifact(
        "v1.4.2", "MoltenVK-ios.tar",
        "https://github.com/KhronosGroup/MoltenVK/releases/download/v1.4.2/MoltenVK-ios.tar",
        "sha256", "b5d947b1660e6e9fed40b9cd2387e160aaab9e80b775c0cef7e14059405178c1",
    ),
}

SOURCES = {
    "amethyst-ios": (
        "https://github.com/AngelAuraMC/Amethyst-iOS", "f98c4133c72d39e06ceac42b57cc4477c52105fc",
    ),
    "prisma-sdl3": (
        "https://github.com/Gsjsjzhznsz/Prisma-Minecraft-iOS-Launcher2",
        "147a119075aa3f9d83c260f9310ae5e0593fea5b",
    ),
    "java-ios": (
        "https://github.com/Raymon82777/angelauramc-openjdk-build", "a7f5e21f64e0beee0828bc5abb3b590373f8f4d6",
    ),
    "vitrail": ("https://github.com/avpbynf/vitrail-shaders", "7a3cdcbe1dfd7e04fb2b3021ee8352d341e7647e"),
    "moltenvk": ("https://github.com/KhronosGroup/MoltenVK", "db66022459ffb663aa2b50f6b018bc2e124f5edf"),
    "lwjgl": ("https://github.com/LWJGL/lwjgl3", "30fac9b95f99cda97312232be25ba55297bf9951"),
    "jna": ("https://github.com/java-native-access/jna", "695ae749e7bfd92f88324147c5d96b7129efec3e"),
    "sdl": ("https://github.com/libsdl-org/SDL", "147a8ee32dbf9ac02f3794964490687b6bbda1bc"),
}

RUNTIME_JAVA_MODULES = {
    "org.lwjgl": {
        "lwjgl": "3.4.3",
        "lwjgl-freetype": "3.4.3-mojang-2.15.0",
        "lwjgl-jemalloc": "3.4.3",
        "lwjgl-openal": "3.4.3",
        "lwjgl-opengl": "3.4.3",
        "lwjgl-sdl": "3.4.3",
        "lwjgl-shaderc": "3.4.3",
        "lwjgl-spvc": "3.4.3",
        "lwjgl-stb": "3.4.3",
        "lwjgl-vma": "3.4.3",
        "lwjgl-vulkan": "3.4.3",
    },
    "net.java.dev.jna": {"jna": JNA_VERSION, "jna-platform": JNA_VERSION},
}
PACKAGED_NATIVE = {
    "liblwjgl.dylib", "liblwjgl_opengl.dylib", "liblwjgl_stb.dylib", "liblwjgl_vma.dylib",
    "libSDL3.dylib", "libopenal.dylib", "libfreetype.dylib", "libshaderc.dylib",
    "libspirv-cross.dylib", "libMoltenVK.dylib", "libRAYVulkan.dylib", "libjnidispatch.dylib",
}


def file_digest(path, algorithm="sha256"):
    with path.open("rb") as source:
        return hashlib.file_digest(source, algorithm).hexdigest()


def verify(path, artifact):
    if artifact.algorithm == "sha256-fabric-profile":
        # Fabric regenerates these timestamps even when the Loader profile is unchanged.
        profile = json.loads(path.read_bytes())
        if not isinstance(profile, dict):
            raise ValueError(f"{artifact.filename}: expected a JSON object")
        for field in ("time", "releaseTime"):
            profile.pop(field, None)
        canonical = json.dumps(profile, sort_keys=True, separators=(",", ":")).encode("utf-8")
        digest = hashlib.sha256(canonical).hexdigest()
    else:
        digest = file_digest(path, artifact.algorithm)
    if digest != artifact.digest:
        raise ValueError(f"{artifact.filename}: {artifact.algorithm} mismatch ({digest})")


def download(path, artifact):
    if path.exists():
        try:
            verify(path, artifact)
            return
        except ValueError:
            pass

    request = Request(artifact.url, headers={"User-Agent": "Amethyst-Metal4-M0a/1.0"})
    for attempt in range(3):
        temporary_path = None
        try:
            with urlopen(request, timeout=30) as response:
                with NamedTemporaryFile(dir=path.parent, prefix=f".{path.name}.", delete=False) as temporary:
                    temporary_path = Path(temporary.name)
                    shutil.copyfileobj(response, temporary, length=1024 * 1024)
            verify(temporary_path, artifact)
            temporary_path.replace(path)
            return
        except (OSError, HTTPException) as error:
            if attempt == 2:
                raise OSError(f"{artifact.url}: {error}") from error
        finally:
            if temporary_path is not None:
                temporary_path.unlink(missing_ok=True)


def runtime_java_artifacts(manifest_path):
    verify(manifest_path, ARTIFACTS["minecraft-manifest"])
    manifest = json.loads(manifest_path.read_bytes())
    libraries = {}
    for library in manifest["libraries"]:
        coordinates = library["name"].split(":")
        if len(coordinates) != 3 or coordinates[0] not in RUNTIME_JAVA_MODULES:
            continue
        group, module, version = coordinates
        if RUNTIME_JAVA_MODULES[group].get(module) != version or module in libraries:
            raise ValueError(f"Unexpected Minecraft 26.3 runtime dependency {library['name']}")
        artifact = library["downloads"]["artifact"]
        filename = f"{module}-{version}.jar"
        libraries[module] = Artifact(version, filename, artifact["url"], "sha1", artifact["sha1"])
    expected_modules = {module for group in RUNTIME_JAVA_MODULES.values() for module in group}
    if libraries.keys() != expected_modules:
        raise ValueError(f"Missing Minecraft 26.3 runtime modules: {expected_modules - libraries.keys()}")
    return libraries


def stage_runtime(dist, cache):
    java_dir = dist / "java"
    java_dir.mkdir(parents=True, exist_ok=True)
    libraries = runtime_java_artifacts(cache / ARTIFACTS["minecraft-manifest"].filename)
    if {p.name for p in java_dir.glob("*.jar")} - {artifact.filename for artifact in libraries.values()}:
        raise ValueError(f"Unexpected JARs in {java_dir}")
    if check_artifacts(libraries, java_dir, download):
        raise ValueError("Minecraft 26.3 Java library staging failed")

    native_dir = dist / "native"
    native = {entry.name: file_digest(entry) for entry in sorted(native_dir.glob("*.dylib"))}
    if native.keys() != PACKAGED_NATIVE:
        raise ValueError(f"Unexpected iOS native files: {native.keys() ^ PACKAGED_NATIVE}")
    if not any((native_dir / "licenses").iterdir()):
        raise ValueError("Native runtime licenses are missing")

    java_artifact = ARTIFACTS["java-ios"]
    java_path = cache / java_artifact.filename
    verify(java_path, java_artifact)
    with ZipFile(java_path) as archive:
        tarballs = [name for name in archive.namelist() if name.endswith(".tar.xz")]
        if tarballs != [JAVA_RUNTIME_TARBALL]:
            raise ValueError("Unexpected Java 25 iOS archive layout")
        destination = dist / "jre25-ios-arm64-release.tar.xz"
        with archive.open(JAVA_RUNTIME_TARBALL) as source, destination.open("wb") as output:
            shutil.copyfileobj(source, output)

    metadata = {
        "schema": 1,
        "minecraft": "26.3",
        "javaRuntime": JAVA_RUNTIME,
        "lwjgl": "3.4.3",
        "jna": JNA_VERSION,
        "jnaNative": JNA_NATIVE_VERSION,
        "java": {jar.name: file_digest(jar) for jar in sorted(java_dir.glob("*.jar"))},
        "native": native,
    }
    (dist / "runtime.json").write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")
    print(f"Staged Minecraft 26.3 iOS runtime at {dist}")


def check_artifacts(selected, directory, operation):
    failures = 0
    with ThreadPoolExecutor(max_workers=4) as pool:
        work = {name: pool.submit(operation, directory / item.filename, item) for name, item in selected.items()}
        for name, result in work.items():
            try:
                result.result()
                print(f"{name}: verified {selected[name].filename}")
            except (OSError, ValueError) as error:
                failures += 1
                print(f"{name}: {error}", file=sys.stderr)
    return int(failures > 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--download", type=Path, metavar="DIRECTORY", help="Download and verify pinned inputs.")
    mode.add_argument("--verify", type=Path, metavar="DIRECTORY", help="Verify pinned inputs offline.")
    mode.add_argument("--stage-runtime", type=Path, metavar="DIRECTORY", help="Stage Java and finalize an iOS runtime.")
    parser.add_argument("--cache", type=Path, metavar="DIRECTORY", help="Verified baseline cache for --stage-runtime.")
    parser.add_argument("--only", action="append", choices=ARTIFACTS, help="Select an artifact. Repeat as needed.")
    args = parser.parse_args()
    if args.stage_runtime:
        if args.cache is None or args.only:
            parser.error("--stage-runtime requires --cache and takes no --only filters")
        try:
            stage_runtime(args.stage_runtime, args.cache)
        except (OSError, ValueError) as error:
            print(error, file=sys.stderr)
            return 1
        return 0
    if args.cache is not None:
        parser.error("--cache requires --stage-runtime")

    selected = {name: ARTIFACTS[name] for name in args.only or ARTIFACTS}
    directory = args.download or args.verify
    if directory is None:
        print(json.dumps({
            "artifacts": {name: asdict(artifact) for name, artifact in selected.items()},
            "source_commits": {name: {"repo": repo, "commit": commit} for name, (repo, commit) in SOURCES.items()},
            "lwjgl_version": "3.4.3",
            "jna_version": JNA_VERSION,
            "jna_native_version": JNA_NATIVE_VERSION,
            "xcode_version": "27.2",
            "ios_sdk_version": "27.2",
            "ios_minimum_version": "27.0",
            "metal_shading_language_version": "4.1",
        }, indent=2))
        return 0

    if args.download is not None:
        directory.mkdir(parents=True, exist_ok=True)
    operation = download if args.download is not None else verify
    return check_artifacts(selected, directory, operation)


if __name__ == "__main__":
    sys.exit(main())
