#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = []
# ///
"""Archive local desktop packages, check the unpacked host and optionally upload."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

NOTES = """Extract the entire archive into a writable folder.

**Mirai Play** includes Explore, Friends, Account and Settings. Start MiraiPlay
or open Mirai Play.app on macOS.

**Mirai** includes the editor, player, CLI, compiler, shader tools and plugins.
Open Mirai.app on macOS or use bin/mirai. Run `bin/mirai setup path`, then
`mirai new MyGame --template game` and `mirai edit MyGame`.

Run `mirai doctor` to check your system linker. Install Visual Studio Build Tools
with C++ on Windows, clang on Linux or Xcode Command Line Tools on macOS.
The macOS apps are ad-hoc signed and have not been notarized.

Portable game builds download Zig and the selected mirai-tools archives on first use.
"""


def archive(folder, dest, windows):
    if windows:
        return Path(shutil.make_archive(str(dest / folder.name), "zip", folder.parent, folder.name))
    path = dest / (folder.name + ".tar.gz")

    def modes(info):
        if info.isfile():
            with (folder.parent / info.name).open("rb") as f:
                if f.read(4) in (b"\x7fELF", b"\xcf\xfa\xed\xfe"):
                    info.mode |= 0o111
        return info

    with tarfile.open(path, "w:gz", compresslevel=6) as tar:
        tar.add(folder, arcname=folder.name, filter=modes)
    return path


def smoke(work, engine, play, host):
    env = os.environ.copy()
    for name in ("MIRAI_ROOT", "MIRAI_ODIN", "ODIN_ROOT", "MIRAI_SLANG", "MIRAI_SLANGC"):
        env.pop(name, None)

    def run(*args):
        subprocess.run(args, cwd=work, env=env, check=True)

    suffix = ".exe" if os.name == "nt" else ""
    launcher = play / ("MiraiPlay" + suffix)
    if sys.platform == "darwin":
        launcher = play / "Mirai Play.app/Contents/MacOS/Mirai Play"
        for app in (play / "Mirai Play.app", engine / "Mirai.app"):
            run("codesign", "--verify", "--strict", app)
    run(launcher, "--headless", "--no-gpu", "--frames", "2")
    tool = engine / "bin" / ("mirai" + suffix)
    run(tool, "doctor")
    run(tool, "new", "DesktopSmoke", "--template", "game", "--no-kai")
    run(tool, "build", "editor", "DesktopSmoke")
    run(tool, "build", "game", "DesktopSmoke", "--target", "all", "--out", "games")
    run(work / "games" / host / ("DesktopSmoke" + suffix), "--frames", "3", "--no-gpu")


def release(cli, out, version, revision, mode, host, pairs):
    assets = []
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        unpacked = work / "unpacked"
        for pair in pairs:
            target, platform = pair.split("=")
            folders = []
            for kind in ("engine", "play"):
                prefix = "mirai" if kind == "engine" else "mirai-play"
                folder = work / f"{prefix}-{version}-{platform}"
                subprocess.run([cli, "package", kind, "--target", target, "--out", folder], check=True)
                path = archive(folder, out, target == "windows_x86_64")
                assets.append(path)
                if target == host:
                    if path.suffix == ".zip":
                        with zipfile.ZipFile(path) as z:
                            z.extractall(unpacked)
                    else:
                        with tarfile.open(path) as tar:
                            tar.extractall(unpacked, filter="data")
                    folders.append(unpacked / folder.name)
                if kind == "engine":
                    tools = folder.with_name(folder.name + ".tools")
                    dest = out / tools.name
                    shutil.move(tools, dest)
                    assets.extend(sorted(dest.glob("*.tar.gz")))
                    if target == host:
                        shutil.copytree(dest, unpacked / dest.name)
                shutil.rmtree(folder)
            if target == host:
                smoke(unpacked, *folders, host)
    notes = out / "notes.md"
    notes.write_text(NOTES)
    if mode:
        args = ["gh", "release", "create", "v" + version, "--target", revision,
                "--title", "Mirai v" + version, "--notes-file", notes]
        if mode == "--draft":
            args.append(mode)
        elif mode != "--publish":
            sys.exit("Unknown release mode")
        subprocess.run([*args, *assets], check=True)


if __name__ == "__main__":
    cli, out, version, revision, mode, host, *pairs = sys.argv[1:]
    release(cli, Path(out), version, revision, mode, host, pairs)
