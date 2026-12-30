#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = []
# ///
"""Install pinned target tools without executing the target compiler."""
from pathlib import Path
import shutil
import sys
import tarfile
import tempfile
import zipfile

import setup_game_deps as deps

ODIN = {
    "windows-amd64": "d5553b2200d810cdaf8b0a5bb9926a9b69d5626e7d857640327395a8045400d3",
    "linux-amd64": "891edd28dd430925b1d22de0d73e731eb9a74d049bf16ee50244e970b94c00c3",
    "macos-arm64": "01f5c5149b86472ada5637d78bd8f21d65ff33c50039516bcc6358f321c138a1",
}
SPIRV = {
    "linux-amd64": (
        ("linux-64/spirv-tools-2026.5-h7148c6a_0.conda",
         "2df656506e65e7c522a1eb9c8cc90649abf667b1bc363de49c6145947cd676d4"),
        ("linux-64/spirv-cross-1.4.370.0-h4dbf13b_0.conda",
         "7ed8d2e77d3a4329c0d7e10ff858883bee930b892af02dddcb3e10d6b4cac14b"),
    ),
    "windows-amd64": (
        ("win-64/spirv-tools-2026.5-ha52be66_0.conda",
         "720b222d90cb8948ad4a3820b31245995881b50e3949ae38c05e47486b32f14a"),
        ("win-64/spirv-cross-1.4.370.0-h18f690b_0.conda",
         "64215edead75721129179ec1f2d7ac7275b13965e6b8c76448ecf084e73224a6"),
    ),
    "macos-arm64": (
        ("osx-arm64/spirv-tools-2026.5-h0f53146_0.conda",
         "8bdc6e63fb1cdeeafb327717919bf9c5438ca2529f173672c99fb0b008f3f7d1"),
        ("osx-arm64/spirv-cross-1.4.370.0-he2592e3_0.conda",
         "e867fab39cd698b585ed371cb56b38166d240d78c2a1062b2558f36137269fa0"),
    ),
}


def extract(archive, dest):
    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as z:
            z.extractall(dest)
    else:
        with tarfile.open(archive) as tar:
            tar.extractall(dest, filter="data")


def spirv(platform, dest):
    win = platform == "windows-amd64"
    prefix, ext = ("Library/bin/", ".exe") if win else ("bin/", "")
    dest.mkdir(parents=True, exist_ok=True)
    if win:
        runtime = {name: name for name in ("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll")}
        runtime["info/licenses/LICENSE.TXT"] = "vc-runtime-license.txt"
        deps.conda(dest, "win-64/vc14_runtime-14.44.35211-hb23f87c_46.conda",
                   "b30991eb5d5142bb97f062f9d56b737f4b0d024b0623c5ae117ca985943ba0ef", runtime)
    else:
        (dest / "lib").mkdir(exist_ok=True)
    if platform == "macos-arm64":
        deps.conda(dest, "osx-arm64/libcxx-22.1.8-h55c6f16_1.conda",
                   "03966d2a3b8e314421fc775af491b8c844ae0288532191cd89d0603f7a22381b",
                   {"lib/libc++.1.0.dylib": "lib/libc++.1.dylib",
                    "info/licenses/libcxx/LICENSE.TXT": "libcxx-license.txt"})
    if platform == "linux-amd64":
        deps.conda(dest, "linux-64/libstdcxx-15.3.0-h934c35e_10.conda",
                   "448a93957c2ed3c801ce64de3e865c03d4b2630f36fa7bf4db2b774c250968b0",
                   {"lib/libstdc++.so.6.0.34": "lib/libstdc++.so.6",
                    "share/licenses/libstdc++/RUNTIME.LIBRARY.EXCEPTION": "gcc-exception.txt"})
        deps.conda(dest, "linux-64/libgcc-15.3.0-h3363355_10.conda",
                   "6014bfcf44c48c11cc7fd03252a31270e6566e0b2453fad719df42fdff20d41f",
                   {"lib/libgcc_s.so.1": "lib/libgcc_s.so.1"})
    for (package, digest), name in zip(SPIRV[platform], ("spirv-val", "spirv-cross")):
        binary = ("" if win else "bin/") + name + ext
        (dest / binary).parent.mkdir(exist_ok=True)
        files = {prefix + name + ext: binary, "info/licenses/LICENSE": name + "-license.txt"}
        if name == "spirv-val":
            lib = {"windows-amd64": "Library/bin/SPIRV-Tools.dll",
                   "linux-amd64": "lib/libSPIRV-Tools.so",
                   "macos-arm64": "lib/libSPIRV-Tools.dylib"}[platform]
            files[lib] = Path(lib).name if win else lib
        deps.conda(dest, package, digest, files)
        (dest / binary).chmod(0o755)


def install(platform, out, version, slang, digest, kit, work):
    win = platform == "windows-amd64"
    ext = ".zip" if win else ".tar.gz"
    name = f"odin-{platform}-{version}-christmas{ext}"
    archive = deps.download(
        f"https://github.com/odin-lang/Odin/releases/download/{version}/{name}", ODIN[platform])
    dest = out / ".deps"
    odin = dest / ("linux-amd64/odin" if platform == "linux-amd64" else "odin/dist")
    with tempfile.TemporaryDirectory(dir=deps.CACHE) as tmp:
        extract(archive, tmp)
        exe = next(f for f in Path(tmp).rglob("odin.exe" if win else "odin") if f.is_file())
        shutil.copytree(exe.parent, odin, ignore=shutil.ignore_patterns(
            "examples", "tests", "misc", "docs", "ci", ".git", ".github"))
    if win:
        for name in ("SDL3.dll", "SDL3.lib"):
            shutil.copyfile(kit / name, odin / "vendor/sdl3" / name)
    else:
        lib = dest / platform / "sdl3/lib"
        lib.mkdir(parents=True)
        for file in kit.glob("lib*.*"):
            if file.suffix != ".txt":
                shutil.copyfile(file, lib / file.name)
        suffix = ".so" if platform == "linux-amd64" else ".dylib"
        shutil.copyfile(next(kit.glob("libSDL3.*")), lib / ("libSDL3" + suffix))
    folder = {"linux-amd64": "linux", "macos-arm64": "macos-arm64", "windows-amd64": "windows"}[platform]
    for lib in (work / "c").glob("*.lib" if win else "*.a"):
        path = out / "third_party" / lib.stem / folder
        if lib.stem == "cgltf":
            path = odin / "vendor/cgltf/lib"
            if platform == "macos-arm64":
                path /= "darwin"
        path.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(lib, path / lib.name)
    spirv(platform, dest / "spirv-tools")
    extract(deps.download(slang, digest), work / "slang")


if __name__ == "__main__":
    platform, out, version, slang, digest, kit, work = sys.argv[1:]
    deps.CACHE = deps.ROOT / ".mirai/cache/package"
    install(platform, Path(out), version, slang, digest, Path(kit), Path(work))
