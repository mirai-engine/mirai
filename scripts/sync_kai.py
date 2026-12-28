#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = []
# [tool.uv]
# required-version = ">=0.13"
# ///
"""Copies Kai at one commit of mirai-engine/kai into this checkout, and writes kai.lock.

    uv run scripts/sync_kai.py <checkout of mirai-engine/kai>

A change to kai/, store/ or transport/ lands in mirai-engine/kai first, with its tests, which are
not copied. a_copy_of_kai_is_the_one_its_lock_names (cook/kai) fails while the copy is not the one
kai.lock names.
"""

import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
REPOSITORY = "https://github.com/mirai-engine/kai"
FOLDERS = ("kai", "store", "transport")
FILES = {"docs/FORMAT.md": "docs/KAI_FORMAT.md"}  # there: here
OWN = "LICENSE"  # what this repository says of a folder: neither copied, removed nor hashed


def git(checkout, *arguments):
    return subprocess.run(["git", "-C", checkout, *arguments], check=True, text=True,
                          encoding="utf-8", stdout=subprocess.PIPE).stdout


def left_out(path):
    return path.endswith(("_test.odin", "_test.mjs", f"/{OWN}")) or "/testdata/" in path


def copied(checkout):
    """Each file Mirai holds of the commit of checkout, by its path here."""
    tracked = git(checkout, "ls-files", "-z", "--", *FOLDERS).split("\0")
    files = {path: path for path in tracked if path and not left_out(path)}
    return files | {here: there for there, here in FILES.items()}


def tree_hash(root, paths):
    """SHA-256 of a line for each path, in the order of their bytes: its own hash and its name."""
    lines = (f"{hashlib.sha256((root / path).read_bytes()).hexdigest()} {path}\n"
             for path in sorted(paths, key=str.encode))
    return hashlib.sha256("".join(lines).encode()).hexdigest()


def sync(checkout, root, commit):
    files = copied(checkout)
    for folder in FOLDERS:
        for path in (root / folder).rglob("*"):
            if path.is_file() and path.name != OWN:
                path.unlink()
    for here, there in files.items():
        (root / here).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(checkout / there, root / here)
    (root / "kai.lock").write_text(
        "# Written by scripts/sync_kai.py: the commit of Kai whose copy this checkout holds.\n"
        f"repository {REPOSITORY}\ncommit {commit}\nsha256 {tree_hash(root, files)}\n",
        encoding="utf-8", newline="\n")
    return len(files)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("checkout", type=Path, help="a clean checkout of mirai-engine/kai")
    checkout = parser.parse_args().checkout.resolve()
    if git(checkout, "remote", "get-url", "origin").strip().removesuffix(".git") != REPOSITORY:
        sys.exit(f"sync_kai: {checkout} is no checkout of {REPOSITORY}")
    if git(checkout, "status", "--porcelain").strip():
        sys.exit(f"sync_kai: {checkout} has changes no commit holds: commit them first")
    commit = git(checkout, "rev-parse", "HEAD").strip()
    if not git(checkout, "branch", "--remotes", "--contains", commit).strip():
        sys.exit(f"sync_kai: {commit} is not on {REPOSITORY}: push it first")
    if own := git(ROOT, "status", "--porcelain", "--", *FOLDERS, *FILES.values()).strip():
        sys.exit(f"sync_kai: these changes of this checkout would be lost, take them to Kai:\n{own}")
    count = sync(checkout, ROOT, commit)
    print(f"{count} files of Kai {commit}.")


if __name__ == "__main__":
    main()
