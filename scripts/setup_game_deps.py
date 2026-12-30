#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = []
# ///
"""Prepare the foreign game runtime libraries in the shared workspace cache."""

import concurrent.futures
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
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
    "AppKit": "", "Foundation": "", "QuartzCore": "CACurrentMediaTime",
    "CoreFoundation": "CFDictionaryCreateMutable CFDictionarySetValue CFNumberCreate CFRelease "
                      "kCFBooleanTrue kCFTypeDictionaryKeyCallBacks kCFTypeDictionaryValueCallBacks",
    "CoreGraphics": "CGEventGetLocation",
    "IOSurface": "IOSurfaceCreate IOSurfaceGetID IOSurfaceLookup IOSurfaceGetWidth "
                 "IOSurfaceGetHeight IOSurfaceGetPixelFormat kIOSurfaceBytesPerElement kIOSurfaceHeight "
                 "kIOSurfaceIsGlobal kIOSurfacePixelFormat kIOSurfaceWidth",
    "Metal": "MTLCommandBufferEncoderInfoErrorKey MTLCopyAllDevices MTLCreateSystemDefaultDevice",
    "objc": "class_respondsToSelector objc_getMetaClass objc_lookUpClass objc_msgSend sel_registerName",
}


def cc(target, src, obj, flags):
    subprocess.run([TOOL, "cc", "-target", target, "-O2", "-c", src, "-o", obj,
                    *flags], check=True)


TARGETS = {
    "linux_x86_64": ("x86_64-linux-gnu.2.31", linux),
    "windows_x86_64": ("x86_64-windows-gnu", windows),
    "darwin_arm64": ("aarch64-macos.13.0", darwin),
}


def overlay_tree(source, dest, private):
    # Only the two directories that receive new import libraries need writable copies.
    if not private:
        if os.name != "nt":
            dest.symlink_to(source, target_is_directory=source.is_dir())
        elif source.is_dir():
            shutil.copytree(source, dest, copy_function=link_or_copy)
        else:
            link_or_copy(source, dest)
        return
    dest.mkdir()
    for item in source.iterdir():
        if item.name in private and private[item.name] is None:
            continue
        overlay_tree(item, dest / item.name, private.get(item.name))


def link_or_copy(source, dest):
    try:
        os.link(source, dest)
    except OSError:
        shutil.copyfile(source, dest)


def runtime(folder, odin, platform, target):
    overlay = folder / "odin"
    overlay.mkdir()
    for name in ("base", "core", "shared"):
        overlay_tree(odin / name, overlay / name, {})
    overlay_tree(odin / "vendor", overlay / "vendor",
                 {"stb": {"lib": None}, "sdl3": {"SDL3.lib": None}})
    win = platform == "windows_x86_64"
    libs = overlay / "vendor/stb/lib"
    if platform == "darwin_arm64":
        libs /= "darwin"
    libs.mkdir(parents=True, exist_ok=True)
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


def prune_kits(cache):
    # prepare.lock serializes selection, but other worktrees can still be linking recent kits.
    cutoff = time.time() - 30 * 86400
    for platform in TARGETS:
        try:
            current = (cache / (platform + ".key")).read_text(encoding="ascii")
            if not re.fullmatch("[0-9a-f]{64}", current):
                continue
            keys = list(cache.iterdir())
        except (OSError, UnicodeError):
            continue
        for key in keys:
            if key.name == current or not re.fullmatch("[0-9a-f]{64}", key.name):
                continue
            folder = key / platform
            ready = folder / ".ready"
            try:
                if key.is_symlink() or key.is_junction() or folder.is_symlink() or folder.is_junction():
                    continue
                if ready.stat().st_mtime < cutoff and ready.read_bytes() == key.name.encode():
                    shutil.rmtree(folder)
                    key.rmdir()  # Only if no other platform or unrelated file remains.
            except OSError:
                continue


def prepare(platform, compiler, spec):
    odin = Path(subprocess.check_output([compiler, "root"], text=True).strip()).resolve()
    libs = json.loads(spec)
    compiler = shutil.which(compiler) or compiler
    digest = hashlib.sha256(Path(__file__).read_bytes())
    digest.update(f"{spec}:{odin}:{ZIG}:{Path(compiler).stat().st_mtime_ns}".encode())
    for lib in libs:
        root = ROOT / "third_party" / lib["name"]
        for path in sorted(root.rglob("*")):
            if path.suffix in (".h", ".c", ".inc"):
                digest.update(path.read_bytes())
    for path in sorted((odin / "vendor/stb/src").glob("*.[ch]")):
        digest.update(path.read_bytes())
    key = digest.hexdigest()
    folder = CACHE / key / platform
    stamp = folder / ".ready"
    if stamp.exists() and stamp.read_text() == key:
        stamp.touch()
        return folder
    if folder.exists():
        shutil.rmtree(folder)
    folder.mkdir(parents=True)
    target, prepare_sdl = TARGETS[platform]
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
    stamp.write_text(key)
    return folder


def package_runtime(folder, archive):
    # Exclude the machine-specific cache key. Equal inputs share a download.
    digest = hashlib.sha256()
    # Keep the release filename out of the gzip header too.
    packed = io.BytesIO()
    with tarfile.open(fileobj=packed, mode="w:gz", mtime=0) as tar:
        for path in sorted(folder.iterdir()):
            if not path.is_file() or path.name in (".ready", "ms.obj.obj"):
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
    platform, compiler, spec, archive, cache, zig = sys.argv[1:]
    CACHE, TOOL = Path(cache), Path(zig)
    ZIG = TOOL.parent
    if platform not in TARGETS:
        sys.exit("Unsupported game platform")
    folder = prepare(platform, compiler, spec)
    (CACHE / (platform + ".key")).write_text(folder.parent.name)
    if archive:
        package_runtime(folder, archive)
    prune_kits(CACHE)
