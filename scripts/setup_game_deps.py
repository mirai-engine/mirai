#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["ziglang==0.14.1"]
# ///
"""Prepare the foreign game runtime libraries in this checkout's build cache."""

import concurrent.futures
import hashlib
import json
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


def windows(folder, odin):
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
    # Odin checks these libraries relative to its vendor bindings during type checking.
    overlay = folder / "odin"
    overlay.mkdir()
    for name in ("base", "core", "shared"):
        (overlay / name).symlink_to(odin / name)
    shutil.copytree(odin / "vendor", overlay / "vendor", symlinks=True)
    for name in STB:
        obj = folder / (name + ".o")
        cc("x86_64-windows-gnu", odin / "vendor/stb/src" / (name + ".c"), obj, [])
        lib = overlay / "vendor/stb/lib" / (name + ".lib")
        lib.unlink(missing_ok=True)
        subprocess.run([ZIG / "zig", "ar", "rcs", lib, obj], check=True)
    subprocess.run([
        ZIG / "zig", "build-obj", ZIG / "lib/compiler_rt.zig", "-target",
        "x86_64-windows-msvc", "-O", "ReleaseFast", "-femit-bin=" + str(folder / "ms.obj"),
    ], check=True)


def darwin(folder, odin):
    archive = download(
        SDL + "3.4.2.dmg",
        "383da24667fcd5216b78ace9adf63b795b980e877911272fb0a615755869d87b",
    )
    seven = download(
        "https://github.com/ip7z/7zip/releases/download/26.06/7z2606-linux-x64.tar.xz",
        "2b539cf067b2ad48e1baa5093dbaa8818b73542d1222a0ffde9dc5f2922ea62e",
    )
    with tarfile.open(seven) as package:
        package.extract("7zz", folder, filter="data")
    subprocess.run([
        folder / "7zz", "e", "-y", archive,
        "SDL3/SDL3.xcframework/macos-arm64_x86_64/SDL3.framework/Versions/A/SDL3",
    ], cwd=folder, check=True, stdout=subprocess.DEVNULL)
    for name in STB:
        (folder / (name + ".a")).symlink_to(odin / "vendor/stb/lib/darwin" / (name + ".a"))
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
    subprocess.run([ZIG / "zig", "cc", "-target", target, "-O2", "-c", src, "-o", obj,
                    *flags], check=True)


def prepare(platform, compiler, spec):
    odin = Path(subprocess.check_output([compiler, "root"], text=True).strip()).resolve()
    libs = json.loads(spec)
    folder = CACHE / platform
    digest = hashlib.sha256(Path(__file__).read_bytes())
    digest.update(f"{spec}:{odin}:{ZIG}:{Path(compiler).stat().st_mtime_ns}".encode())
    for lib in libs:
        root = ROOT / "third_party" / lib["name"]
        for path in sorted(root.rglob("*")):
            if path.suffix in (".h", ".c", ".inc"):
                digest.update(path.read_bytes())
    stamp = folder / ".ready"
    if stamp.exists() and stamp.read_text() == digest.hexdigest():
        return
    if folder.exists():
        shutil.rmtree(folder)
    folder.mkdir(parents=True)
    (folder / "ziglang").symlink_to(ZIG)
    win = platform == "windows_x86_64"
    target = "x86_64-windows-gnu" if win else "aarch64-macos.13.0"
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        jobs = []
        for lib in libs:
            root = ROOT / "third_party" / lib["name"]
            flags = ["-I" + str(root / inc) for inc in lib["includes"] or []]
            flags.extend("-D" + d for d in lib["definitions"])
            for source in lib["sources"]:
                obj = folder / (Path(source).stem + ".o")
                jobs.append(pool.submit(cc, target, root / source, obj, flags))
        (windows if win else darwin)(folder, odin)
        for job in jobs:
            job.result()
    stamp.write_text(digest.hexdigest())


if __name__ == "__main__":
    platform, compiler, spec = sys.argv[1:]
    if platform not in ("windows_x86_64", "darwin_arm64"):
        sys.exit("Unsupported game platform")
    prepare(platform, compiler, spec)
