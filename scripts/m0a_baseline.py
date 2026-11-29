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


@dataclass(frozen=True)
class Artifact:
    version: str
    filename: str
    url: str
    algorithm: str
    digest: str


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
        "sha256", "38302a0ed02f3d8df2da5e3824c56b6f008e6fe6b0bee320352dbbf50b755735",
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
        "25.0.4-internal-adhoc.ci.openjdk-25 (20260710)", "jre25-ios-aarch64.zip",
        "https://assets.angelauramc.dev/openjdk/ios-arm64/jre25-ios-aarch64.zip",
        "sha256", "3686cc278ff2d394b13cc449907259596451829bab0187786264c598dd6bd888",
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
    "vitrail": ("https://github.com/avpbynf/vitrail-shaders", "7a3cdcbe1dfd7e04fb2b3021ee8352d341e7647e"),
    "moltenvk": ("https://github.com/KhronosGroup/MoltenVK", "db66022459ffb663aa2b50f6b018bc2e124f5edf"),
    "lwjgl": ("https://github.com/LWJGL/lwjgl3", "30fac9b95f99cda97312232be25ba55297bf9951"),
}


def verify(path, artifact):
    digest = hashlib.new(artifact.algorithm)
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != artifact.digest:
        raise ValueError(f"{artifact.filename}: {artifact.algorithm} mismatch ({digest.hexdigest()})")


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--download", type=Path, metavar="DIRECTORY", help="Download and verify pinned inputs.")
    mode.add_argument("--verify", type=Path, metavar="DIRECTORY", help="Verify pinned inputs offline.")
    parser.add_argument("--only", action="append", choices=ARTIFACTS, help="Select an artifact. Repeat as needed.")
    args = parser.parse_args()
    selected = {name: ARTIFACTS[name] for name in args.only or ARTIFACTS}
    directory = args.download or args.verify
    if directory is None:
        print(json.dumps({
            "artifacts": {name: asdict(artifact) for name, artifact in selected.items()},
            "source_commits": {name: {"repo": repo, "commit": commit} for name, (repo, commit) in SOURCES.items()},
            "lwjgl_version": "3.4.3",
            "xcode_version": "26.2",
            "ios_sdk_version": "26.2",
        }, indent=2))
        return 0

    if args.download is not None:
        directory.mkdir(parents=True, exist_ok=True)
    operation = download if args.download is not None else verify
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


if __name__ == "__main__":
    sys.exit(main())
