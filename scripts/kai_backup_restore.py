#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["cryptography>=46"]
# [tool.uv]
# required-version = ">=0.13"
# ///
"""Offline Kai recovery for Linux. Stop writers and include the 64-byte key in the root.

Store both outputs off-host and keep the passphrase separately. Restore to an empty local
ext4/XFS folder with --verify-bin pointing at the target's Kai build. Compare the final source
and restored manifests before starting one writer. Preserve any external service config too.
"""

import argparse
from contextlib import closing, nullcontext
import getpass
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import zlib

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.scrypt import Scrypt


MAGIC = b"KAI-BACKUP\x01"
BLOCK = 1 << 20
GB = 10**9
RESERVE = 4 << 30  # --disk-reserve of the server, as it starts
ACCOUNTS = "accounts.db"
SIDECARS = {ACCOUNTS + suffix for suffix in ("-wal", "-shm", "-journal")}


def passphrase(args):
    if args.passphrase_file:
        secret = args.passphrase_file.read_bytes().rstrip(b"\r\n")
    elif args.passphrase_env:
        secret = os.environ.pop(args.passphrase_env, "").encode()
    else:
        secret = getpass.getpass().encode()
        if args.command == "backup" and secret != getpass.getpass("Confirm: ").encode():
            raise ValueError("passphrases differ")
    if not secret:
        raise ValueError("missing or empty passphrase")
    return secret


def cipher(secret, salt):
    key = Scrypt(salt=salt, length=32, n=2**16, r=8, p=1).derive(secret)
    return AESGCM(key)


# A fresh salt gives each archive a separate key. Each 1 MiB record has a 16-byte tag
# binding its index and manifest. A final short record (possibly empty) is mandatory.
class Encrypt:
    def __init__(self, output, secret, manifest):
        salt = os.urandom(16)
        output.write(MAGIC + salt)
        self.output = output
        self.aead = cipher(secret, salt)
        self.aad = MAGIC + hashlib.sha256(manifest).digest()
        self.pending = bytearray()
        self.index = 0

    def emit(self, data):
        nonce = self.index.to_bytes(12)
        self.output.write(self.aead.encrypt(nonce, data, self.aad))
        self.index += 1

    def write(self, data):
        self.pending.extend(data)
        while len(self.pending) >= BLOCK:
            self.emit(self.pending[:BLOCK])
            del self.pending[:BLOCK]
        return len(data)


class Decrypt:
    def __init__(self, source, secret, manifest):
        if source.read(len(MAGIC)) != MAGIC:
            raise ValueError("invalid Kai backup or unsupported version")
        salt = source.read(16)
        if len(salt) != 16:
            raise ValueError("truncated backup")
        self.source = source
        self.aead = cipher(secret, salt)
        self.aad = MAGIC + hashlib.sha256(manifest).digest()
        self.pending = memoryview(b"")
        self.index = 0
        self.done = False

    def read(self, size):
        if not self.pending and not self.done:
            record = self.source.read(BLOCK + 16)
            if len(record) < 16:
                raise ValueError("truncated backup")
            plain = self.aead.decrypt(self.index.to_bytes(12), record, self.aad)
            self.pending = memoryview(plain)
            self.done = len(plain) < BLOCK
            self.index += 1
        data, self.pending = self.pending[:size], self.pending[size:]
        return bytes(data)


def check_path(name):
    if "\\" in name or ":" in name or "\0" in name or any(
        part in ("", ".", "..") for part in name.split("/")
    ):
        raise ValueError(f"unsafe archive path {name!r}")


def check_accounts(path):
    # Inspect only the archived bytes, without creating WAL sidecars in the restored root.
    with closing(sqlite3.connect(path.as_uri() + "?immutable=1", uri=True)) as db:
        if not path.stat().st_size or db.execute("PRAGMA integrity_check").fetchone() != ("ok",):
            raise ValueError("accounts.db failed SQLite integrity_check")


def snapshot_accounts(path, snapshot):
    if not path.stat().st_size:
        raise ValueError("empty accounts.db")
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as source:
        with closing(sqlite3.connect(snapshot)) as target:
            source.backup(target)
    check_accounts(snapshot)


def inventory(root, snapshot=None):
    if not (root / "key").is_file() or (root / "key").stat().st_size != 64:
        raise ValueError("expected a 64-byte Kai key under --root")
    if not (root / "state").is_dir():
        raise ValueError("missing state directory")
    for name in SIDECARS:
        if (root / name).is_symlink():
            raise ValueError(f"symlink under Kai root {name!r}")
    files, dirs = {}, []
    for parent, folders, names in root.walk(on_error=raise_io):
        for leaf in folders + names:
            path = parent / leaf
            name = path.relative_to(root).as_posix()
            check_path(name)
            if path.is_symlink():
                raise ValueError(f"symlink under Kai root {name!r}")
            if path.is_dir():
                dirs.append(name)
            elif name in SIDECARS:
                continue
            elif path.is_file():
                if name == ACCOUNTS and snapshot is not None:
                    snapshot_accounts(path, snapshot)
                    path = snapshot
                with path.open("rb") as source:
                    digest = hashlib.file_digest(source, "sha256").hexdigest()
                files[name] = {"size": path.stat().st_size, "sha256": digest}
            else:
                raise ValueError(f"unsupported file {name!r}")
    return {"version": 1, "dirs": sorted(dirs), "files": files}


def raise_io(error):
    raise error


def write_tar(root, manifest, encrypted, snapshot):
    with gzip.GzipFile(filename="", mode="wb", fileobj=encrypted, mtime=0) as gz:
        with tarfile.open(mode="w|", fileobj=gz, bufsize=BLOCK) as tar:
            for name in manifest["dirs"]:
                info = tarfile.TarInfo(name)
                info.type, info.mode = tarfile.DIRTYPE, 0o700
                tar.addfile(info)
            for name, data in sorted(manifest["files"].items()):
                info = tarfile.TarInfo(name)
                info.size, info.mode = data["size"], 0o600
                path = snapshot if name == ACCOUNTS else root / name
                with path.open("rb") as source:
                    tar.addfile(info, source)
    encrypted.emit(encrypted.pending)


def parse_manifest(raw):
    doc = json.loads(raw)
    if not isinstance(doc, dict) or doc.get("version") != 1:
        raise ValueError("unsupported Kai manifest")
    files, dirs = doc.get("files"), doc.get("dirs")
    if not isinstance(files, dict) or not isinstance(dirs, list) or "state" not in dirs:
        raise ValueError("invalid inventory")
    for name, data in files.items():
        if name in SIDECARS:
            raise ValueError(f"unexpected SQLite sidecar {name!r}")
        if not isinstance(data, dict) or not isinstance(data.get("size"), int):
            raise ValueError("invalid file metadata")
        digest = data.get("sha256")
        if not isinstance(digest, str) or len(digest) != 64 or len(bytes.fromhex(digest)) != 32:
            raise ValueError("invalid SHA-256")
    if "key" not in files or files["key"]["size"] != 64:
        raise ValueError("missing Kai identity")
    return doc


def verify_tar(tar, manifest, dest):
    files = manifest["files"].copy()
    dirs = set(manifest["dirs"])
    for item in tar:
        name = item.name
        check_path(name)
        if item.isdir() and name in dirs:
            dirs.remove(name)
            if dest:
                (dest / name).mkdir(mode=0o700)
            continue
        data = files.pop(name, None)
        if item.type != tarfile.REGTYPE or not data or item.size != data["size"]:
            raise ValueError(f"unexpected member or size {name!r}")
        digest = hashlib.sha256()
        with tar.extractfile(item) as source:
            target = (dest / name).open("xb") if dest else nullcontext()
            with target as output:
                if output:
                    os.fchmod(output.fileno(), 0o600)
                while chunk := source.read(BLOCK):
                    digest.update(chunk)
                    if output:
                        output.write(chunk)
        if digest.hexdigest() != data["sha256"]:
            raise ValueError(f"SHA-256 mismatch for {name!r}")
    if files or dirs:
        raise ValueError("incomplete backup")


def verify(archive, secret, raw, dest=None):
    with archive.open("rb") as source:
        decrypted = Decrypt(source, secret, raw)
        with gzip.GzipFile(mode="rb", fileobj=decrypted) as gz:
            with tarfile.open(mode="r|", fileobj=gz, bufsize=BLOCK) as tar:
                manifest = parse_manifest(raw)
                verify_tar(tar, manifest, dest)
            # Tar ends before the gzip checksum and potentially the final GCM record.
            while gz.read(BLOCK):
                pass
        return manifest


def backup(args):
    root = args.root.resolve(strict=True)
    for path in args.out, args.manifest:
        if path.resolve().is_relative_to(root):
            raise ValueError("write backup and manifest outside the Kai root")
    secret = passphrase(args)
    with tempfile.TemporaryDirectory(dir=args.out.parent.resolve()) as tmp:
        snapshot = Path(tmp) / ACCOUNTS
        manifest = inventory(root, snapshot)
        raw = (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode()
        archive = Path(tmp) / "backup"
        with archive.open("xb") as output:
            os.fchmod(output.fileno(), 0o600)
            write_tar(root, manifest, Encrypt(output, secret, raw), snapshot)
        verify(archive, secret, raw)
        with args.manifest.open("xb") as output:
            os.fchmod(output.fileno(), 0o600)
            output.write(raw)
        try:
            os.link(archive, args.out)
        except OSError:
            args.manifest.unlink()
            raise
    print(f"Verified {len(manifest['files'])} files. Keep both outputs off-host.")


def headroom(manifest, quota, cache_quota, folder):
    if quota is None and cache_quota is None:
        print("Check --quota and --cache-quota for this host with --max-quota-gb and "
              "--max-cache-quota-gb before enabling writes.")
        return
    if quota is None or cache_quota is None or quota <= 0 or cache_quota < 0:
        raise ValueError("give both --max-quota-gb (above 0) and "
                         "--max-cache-quota-gb (0: no cache)")
    files = manifest["files"]
    owners = {name.split("/")[2] for name in files if name.startswith(("state/user/", "state/team/"))}
    # A repository stays in place when it changes hands. Read its current owner
    # from the verified KAU2 header, id and owner fields (docs/KAI_FORMAT.md).
    repositories = {}
    for name in files:
        if name.startswith("state/repo/"):
            with (folder / name).open("rb") as doc:
                prefix = doc.read(41)
            if (len(prefix) != 41 or prefix[:8] != b"KAU2\x03\0\x01\0" or prefix[24] > 1
                    or prefix[8:24].hex() != name.removeprefix("state/repo/")):
                raise ValueError(f"cannot determine quota owner of {name}")
            owner = prefix[25:].hex()
            owners.add(owner)
            repositories[name.removeprefix("state/repo/")] = owner
    held = {}
    for name, data in files.items():
        parts = name.split("/")
        if len(parts) < 3 or parts[0] not in ("repos", "cache"):
            continue
        owner = repositories.get(parts[1]) if parts[0] == "repos" else parts[1]
        if owner in owners:
            place = owner, parts[0]
            held[place] = held.get(place, 0) + data["size"]
    count = max(1, len(owners))
    growth = (quota + cache_quota) * GB * count
    for (_, space), size in held.items():
        growth -= min(size, (quota if space == "repos" else cache_quota) * GB)
    used = sum(data["size"] for data in manifest["files"].values())
    free = min(40 * GB - used, shutil.disk_usage(folder).free)
    remaining = free - growth
    if remaining <= RESERVE:
        raise ValueError(f"unsafe --quota and --cache-quota for {count} owner(s): a 40 GB host "
                         f"or this disk would be left {remaining / GB:.2f} GB, under the reserve")
    print(f"--quota {quota * GB} --cache-quota {cache_quota * GB} for {count} owner(s) leave "
          f"{remaining / GB:.2f} GB for the OS, releases, uploads and --disk-reserve")


def restore(args):
    dest = args.dest
    existed = dest.exists()
    if dest.is_symlink() or existed and (not dest.is_dir() or any(dest.iterdir())):
        raise ValueError("--dest must be absent or an empty directory")
    secret = passphrase(args)
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp) / "root"
        stage.mkdir(mode=0o700)
        manifest = verify(args.archive, secret, args.manifest.read_bytes(), stage)
        if ACCOUNTS in manifest["files"]:
            check_accounts(stage / ACCOUNTS)
        headroom(manifest, args.max_quota_gb, args.max_cache_quota_gb, stage)
        stage.rename(dest)
        if args.verify_bin:
            command = [str(args.verify_bin)]
            if not Path(args.verify_bin).name.startswith(("mirai-hub", "mirai-kai")):
                command.append("kai")
            try:
                subprocess.run([*command, "serve", "--verify", "--root", str(dest)], check=True)
            except (OSError, subprocess.CalledProcessError):
                dest.rename(stage)
                if existed:
                    dest.mkdir(mode=0o700)
                raise
    print(f"Restored {len(manifest['files'])} verified files")


def compare_heads(args):
    def heads(path):
        files = parse_manifest(path.read_bytes())["files"]
        return {
            name: data["sha256"] for name, data in files.items()
            if name.startswith(("state/", "releases/"))
            and not name.startswith(("releases/objects/", "releases/uploads/"))
        }

    before, after = heads(args.before), heads(args.after)
    for name in sorted(before.keys() | after.keys()):
        if before.get(name) != after.get(name):
            print(f"{name}: {before.get(name, 'missing')} -> {after.get(name, 'missing')}")
    if before != after:
        raise ValueError("Kai authority documents differ")
    print(f"All {len(before)} authority documents match")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for action, paths in (
        (backup, ("root", "out", "manifest")),
        (restore, ("archive", "manifest", "dest")),
        (compare_heads, ("before", "after")),
    ):
        sub = commands.add_parser(action.__name__.replace("_", "-"))
        sub.set_defaults(action=action)
        for path in paths:
            sub.add_argument("--" + path, type=Path, required=True)
        if action != compare_heads:
            group = sub.add_mutually_exclusive_group()
            group.add_argument("--passphrase-file", type=Path)
            group.add_argument("--passphrase-env")
        if action == restore:
            sub.add_argument("--verify-bin")
            sub.add_argument("--max-quota-gb", type=int)
            sub.add_argument("--max-cache-quota-gb", type=int)
    args = parser.parse_args()
    try:
        args.action(args)
    except InvalidTag:
        parser.error("authentication failed (passphrase, archive or manifest)")
    except (
        OSError, EOFError, ValueError, sqlite3.Error, tarfile.TarError, zlib.error,
        subprocess.SubprocessError,
    ) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
