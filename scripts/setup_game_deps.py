#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["ziglang==0.14.1"]
# ///
"""Prepare the foreign game runtime libraries in this checkout's build cache."""

import concurrent.futures
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import urllib.request
import zipfile

import ziglang

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "bin" / "game-deps"
ZIG = Path(ziglang.__file__).parent
TOOL = ZIG / ("zig.exe" if os.name == "nt" else "zig")
SDL = "https://github.com/libsdl-org/SDL/releases/download/release-3.4.2/SDL3-"
STB = ("stb_image", "stb_image_resize2", "stb_image_write")


def download(url, digest):
    path = CACHE / url.split("/")[-1]
    if not path.exists() or hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        print(f"Downloading {url}", flush=True)
        with urllib.request.urlopen(url, timeout=90) as response:
            data = response.read()
        if hashlib.sha256(data).hexdigest() != digest:
            sys.exit(f"SHA-256 mismatch for {url}")
        path.write_bytes(data)
    return path


def windows(folder):
    archive = download(
        SDL + "devel-3.4.2-VC.zip",
        "fd4c60400634df13a86b69432b22b32f23bccd6a2f4c6a34b42b471c65eb4fd2",
    )
    with zipfile.ZipFile(archive) as package:
        for name in ("SDL3.dll", "SDL3.lib"):
            (folder / name).write_bytes(package.read("SDL3-3.4.2/lib/x64/" + name))
    (folder / "windows-runtime.txt").write_text(
        "Zig compiler runtime\n" + (ZIG / "LICENSE").read_text()
        + "\nMinGW-w64\n" + (ZIG / "lib/libc/mingw/COPYING").read_text()
    )


def conda(folder, package, digest, members):
    archive = download("https://conda.anaconda.org/conda-forge/" + package, digest)
    with zipfile.ZipFile(archive) as z:
        for name in z.namelist():
            if not name.endswith(".tar.zst"):
                continue
            with z.open(name) as stream, tarfile.open(fileobj=stream, mode="r|zst") as files:
                for item in files:
                    if item.name in members and item.isfile():
                        (folder / members.pop(item.name)).write_bytes(files.extractfile(item).read())
    if members:
        sys.exit(f"Missing files in {package}: {list(members)}")


def linux(folder):
    conda(folder, "linux-64/sdl3-3.4.2-hdeec2a5_0.conda",
          "64b982664550e01c25f8f09333c0ee54d4764a80fe8636b8aaf881fe6e8a0dbe",
          {"lib/libSDL3.so.0.4.2": "libSDL3.so.0"})
    conda(folder, "linux-64/libiconv-1.18-h0cb94f2_3.conda",
          "f943117edb9cd4d9c61cc972eee5a34291dc55ea7a6e9e38da104995841cbcb6",
          {"lib/libiconv.so.2.7.0": "libiconv.so.2", "info/licenses/COPYING.LIB": "libiconv.txt"})


def darwin(folder):
    conda(folder, "osx-arm64/sdl3-3.4.2-h6fa9c73_0.conda",
          "e0589f700a9e9c188ba54c7ba5482885dc2e025f01de30fab098896cd6fda0a3",
          {"lib/libSDL3.0.dylib": "libSDL3.0.dylib"})
    # Link only the framework APIs used by the runtime. New imports must resolve at link time.
    for name, symbols in FRAMEWORKS.items():
        version = "C" if name in ("AppKit", "Foundation") else "A"
        path = f"/System/Library/Frameworks/{name}.framework/Versions/{version}/{name}"
        if name == "objc":
            path = "/usr/lib/libobjc.A.dylib"
        exports = ", ".join("_" + symbol for symbol in symbols.split())
        (folder / (name + ".tbd")).write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-macos ]\n"
            f"install-name: '{path}'\nexports:\n  - targets: [ arm64-macos ]\n"
            f"    symbols: [ {exports} ]\n...\n"
        )


FRAMEWORKS = {
    "AppKit": "", "Foundation": "", "QuartzCore": "",
    "CoreFoundation": "CFDictionaryCreateMutable CFDictionarySetValue CFNumberCreate CFRelease "
                      "kCFBooleanTrue kCFTypeDictionaryKeyCallBacks kCFTypeDictionaryValueCallBacks",
    "CoreGraphics": "CGEventGetLocation",
    "IOSurface": "IOSurfaceCreate IOSurfaceGetID kIOSurfaceBytesPerElement kIOSurfaceHeight "
                 "kIOSurfaceIsGlobal kIOSurfacePixelFormat kIOSurfaceWidth",
    "Metal": "MTLCommandBufferEncoderInfoErrorKey MTLCopyAllDevices MTLCreateSystemDefaultDevice",
    "objc": "objc_lookUpClass objc_msgSend sel_registerName",
}


def cc(target, src, obj, flags):
    subprocess.run([TOOL, "cc", "-target", target, "-O2", "-c", src, "-o", obj,
                    *flags], check=True)


TARGETS = {
    "linux_x86_64": ("x86_64-linux-gnu.2.31", linux),
    "windows_x86_64": ("x86_64-windows-gnu", windows),
    "darwin_arm64": ("aarch64-macos.13.0", darwin),
}


def runtime(folder, odin, platform, target):
    # Odin resolves foreign imports relative to its own vendor tree. Keep that tree intact.
    overlay = folder / "odin"
    overlay.mkdir()
    for name in ("base", "core", "shared", "vendor"):
        if name == "vendor" or os.name == "nt":
            shutil.copytree(odin / name, overlay / name)
        else:
            (overlay / name).symlink_to(odin / name)
    win = platform == "windows_x86_64"
    libs = overlay / "vendor/stb/lib"
    if platform == "darwin_arm64":
        libs /= "darwin"
    libs.mkdir(exist_ok=True)
    for name in STB:
        obj = folder / (name + ".o")
        cc(target, odin / "vendor/stb/src" / (name + ".c"), obj, [])
        lib = libs / (name + (".lib" if win else ".a"))
        lib.unlink(missing_ok=True)
        subprocess.run([TOOL, "ar", "rcs", lib, obj], check=True)
    if win:
        shutil.copyfile(folder / "SDL3.lib", overlay / "vendor/sdl3/SDL3.lib")
        subprocess.run([
            TOOL, "build-obj", ZIG / "lib/compiler_rt.zig", "-target",
            "x86_64-windows-msvc", "-O", "ReleaseFast", "-femit-bin=" + str(folder / "ms.obj"),
        ], check=True)


def prepare(platform, compiler, spec):
    odin = Path(subprocess.check_output([compiler, "root"], text=True).strip()).resolve()
    libs = json.loads(spec)
    compiler = shutil.which(compiler) or compiler
    folder = CACHE / platform
    digest = hashlib.sha256(Path(__file__).read_bytes())
    digest.update(f"{spec}:{odin}:{ZIG}:{Path(compiler).stat().st_mtime_ns}".encode())
    for lib in libs:
        root = ROOT / "third_party" / lib["name"]
        for path in sorted(root.rglob("*")):
            if path.suffix in (".h", ".c", ".inc"):
                digest.update(path.read_bytes())
    for path in sorted((odin / "vendor/stb/src").glob("*.[ch]")):
        digest.update(path.read_bytes())
    stamp = folder / ".ready"
    if stamp.exists() and stamp.read_text() == digest.hexdigest():
        return
    if folder.exists():
        shutil.rmtree(folder)
    folder.mkdir(parents=True)
    target, prepare_sdl = TARGETS[platform]
    (folder / ".zig").write_text(TOOL.as_posix(), encoding="utf-8")
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        jobs = []
        for lib in libs:
            root = ROOT / "third_party" / lib["name"]
            flags = ["-I" + str(root / inc) for inc in lib["includes"] or []]
            flags.extend("-D" + d for d in lib["definitions"])
            for source in lib["sources"]:
                obj = folder / (Path(source).stem + ".o")
                jobs.append(pool.submit(cc, target, root / source, obj, flags))
        prepare_sdl(folder)
        runtime(folder, odin, platform, target)
        for job in jobs:
            job.result()
    stamp.write_text(digest.hexdigest())


def package_runtime(folder, archive):
    # Exclude the machine-specific compiler path and cache key. Equal inputs share a download.
    digest = hashlib.sha256()
    # Keep the release filename out of the gzip header too.
    packed = io.BytesIO()
    with tarfile.open(fileobj=packed, mode="w:gz", mtime=0) as tar:
        for path in sorted(folder.iterdir()):
            if not path.is_file() or path.name in (".zig", ".ready", "ms.obj.obj"):
                continue
            data = path.read_bytes()
            info = tarfile.TarInfo(path.name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
            digest.update(path.name.encode() + b"\0" + hashlib.sha256(data).digest())
        stamp = digest.hexdigest().encode()
        info = tarfile.TarInfo(".ready")
        info.size = len(stamp)
        tar.addfile(info, io.BytesIO(stamp))
    Path(archive).write_bytes(packed.getbuffer())


if __name__ == "__main__":
    platform, compiler, spec, archive = sys.argv[1:]
    if platform not in TARGETS:
        sys.exit("Unsupported game platform")
    prepare(platform, compiler, spec)
    if archive:
        package_runtime(CACHE / platform, archive)
