#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = []
# ///
"""Link Odin release units with the desktop game toolchain."""
import concurrent.futures
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import setup_game_deps as deps


def libraries(plan):
    target, _ = deps.TARGETS[plan["target"]]
    deps.TOOL = Path(plan["link"][0])
    dest = Path(plan["work"]) / "c"
    dest.mkdir(exist_ok=True)
    libs = []
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        for lib in plan["libs"]:
            name = lib["name"]
            archive = dest / (name + (".lib" if WIN else ".a"))
            libs.append(archive)
            if archive.exists():
                continue
            root = deps.ROOT / "third_party" / name
            flags = ["-I" + str(root / d) for d in lib["includes"] or []]
            flags.extend("-D" + d for d in lib["definitions"] or [])
            if not WIN:
                flags.append("-fPIC")
            objects = [dest / (Path(src).stem + ".o") for src in lib["sources"]]
            tasks = [pool.submit(deps.cc, target, root / src, obj, flags)
                     for src, obj in zip(lib["sources"], objects)]
            for task in tasks:
                task.result()
            subprocess.run([deps.TOOL, "ar", "rcs", archive, *objects], check=True)
    return libs


def compile_unit(unit, tmp):
    obj = tmp / ("unit.obj" if WIN else "unit.o")
    cmd = [P["compiler"], "build", unit["source"], *unit["flags"],
           "-target:" + {"linux_x86_64": "linux_amd64", "windows_x86_64": "windows_amd64",
                         "darwin_arm64": "darwin_arm64"}[P["target"]],
           "-use-single-module", "-custom-attribute:" + P["attributes"],
           "-path-prefix-map:" + str(deps.ROOT) + "=."]
    if not any(f.startswith("-o:") for f in cmd):
        cmd.append("-o:speed")
    if MAC:
        cmd.append("-minimum-os-version:13.0")
    if unit["library"]:
        # Object mode omits DllMain and the Unix runtime constructors. Ask
        # Odin for its unlinked DLL object, leaving the actual link to Zig.
        cmd += ["-build-mode:dll", "-print-linker-flags", "-keep-temp-files",
                "-reloc-mode:pic", "-out:" + str(tmp / "unit")]
        if WIN and os.name != "nt":
            cmd += ["-linker:lld", "-windows-sdk-root:" + str(KIT)]
    else:
        cmd += ["-build-mode:obj", "-out:" + str(obj)]
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL,
                   env=dict(os.environ, ODIN_ROOT=str(KIT / "odin")))
    if not obj.is_file():
        sys.exit(f"Odin did not emit {obj}")
    return obj


def build(unit, libs, imports):
    out = Path(unit["output"])
    out.parent.mkdir(exist_ok=True, parents=True)
    if out.is_file():
        return
    print("Building", out.name, flush=True)
    with tempfile.TemporaryDirectory(dir=P["work"]) as folder:
        tmp = Path(folder)
        obj = compile_unit(unit, tmp)
        args = list(P["link"])
        if unit["library"]:
            args.append("-shared")
            if WIN:
                args.remove("-municode")
                args.append("-Wl,--out-implib," + str(out.with_suffix(".lib")))
            elif MAC:
                args += ["-Wl,-install_name,@rpath/" + out.name, "-Wl,-rpath,@loader_path"]
                # ld64.lld has no -init. Register Odin's entry in __mod_init_func.
                init = tmp / "init.c"
                init.write_text("extern void _odin_entry_point(void);\n"
                                "__attribute__((constructor)) static void start(void)"
                                "{_odin_entry_point();}\n")
                args.append(init)
            else:
                args += ["-Wl,-soname," + out.name, "-Wl,-init,_odin_entry_point",
                         "-Wl,-fini,_odin_exit_point", "-Wl,-z,defs"]
        if not WIN and not MAC:
            args += ["-Wl,--disable-new-dtags"]
        if WIN:
            args += ["-lcrypt32", "-lwinhttp", "-lcomdlg32", "-lshlwapi", "-lversion"]
        args += [obj, *imports, *libs, *sorted(KIT.glob("stb*.o")), *sorted(KIT.glob("*.tbd"))]
        subprocess.run([*args, "-o", tmp / out.name], check=True)
        (tmp / out.name).replace(out)


if __name__ == "__main__":
    P = json.loads(Path(sys.argv[1]).read_text())
    KIT = Path(P["kit"])
    WIN, MAC = P["target"] == "windows_x86_64", P["target"] == "darwin_arm64"
    libs = libraries(P)
    imports = []
    for unit in P["units"]:
        out = Path(unit["output"])
        build(unit, libs, [] if unit["source"].startswith("tools/") else imports)
        if unit["library"] and out.parent.name == "release":
            imports.append(out.with_suffix(".lib") if WIN else out)
