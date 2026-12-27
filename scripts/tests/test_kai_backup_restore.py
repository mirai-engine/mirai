#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["cryptography>=46"]
# [tool.uv]
# required-version = ">=0.13"
# ///
"""Run with uv run scripts/tests/test_kai_backup_restore.py."""

from contextlib import closing, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import kai_backup_restore as kai


class Recovery(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.root = self.base / "kai"
        self.dest = self.base / "restored"
        self.archive = self.base / "backup.enc"
        self.manifest = self.base / "manifest.json"
        self.password = self.base / "pass"
        self.password.write_text("test secret\n")
        self.files = {
            "key": b"secret-identity!" * 4,
            "state/team/one": b"authority",
            "state/refs/game": b"head",
            "state/releases/game": b"release",
            "releases/another": b"another head",
            "releases/objects/package": b"package",
            "repos/game/pack": os.urandom(kai.BLOCK + 200),
            "config": b"settings",
        }
        for name, data in self.files.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        (self.root / "cache/one").mkdir(parents=True)
        self.backup()

    def backup(self, **kwargs):
        return self.cli("backup", "--root", self.root, "--out", self.archive, "--manifest",
                        self.manifest, "--passphrase-file", self.password, **kwargs)

    def cli(self, *args, ok=True, password="test secret"):
        result = subprocess.run(
            [sys.executable, kai.__file__, *args], capture_output=True, text=True,
            env={**os.environ, "KAI_TEST_PASS": password},
        )
        self.assertEqual(result.returncode == 0, ok, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        return result.stdout + result.stderr

    def restore(self, *extra, **kwargs):
        return self.cli("restore", "--archive", self.archive, "--manifest", self.manifest,
                        "--dest", self.dest, "--passphrase-env", "KAI_TEST_PASS", *extra, **kwargs)

    def test_round_trip_with_offline_verifier(self):
        self.dest.mkdir()
        verifier = self.base / "mirai-hub-linux-amd64"
        verifier.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$0.args"\n')
        verifier.chmod(0o700)
        self.assertIn("--max-quota-gb", self.restore("--verify-bin", verifier))
        args = Path(str(verifier) + ".args").read_text().splitlines()
        self.assertEqual(args, ["serve", "--verify", "--root", str(self.dest)])
        raw = self.manifest.read_bytes()
        self.assertNotIn(self.files["key"], raw)
        self.assertNotIn(self.files["key"].hex().encode(), raw)
        self.assertNotIn(self.files["key"], self.archive.read_bytes())
        doc = json.loads(raw)
        self.assertEqual(kai.inventory(self.dest), doc)
        self.assertEqual((self.dest / "key").stat().st_mode & 0o777, 0o600)
        for name, data in self.files.items():
            self.assertEqual((self.dest / name).read_bytes(), data)
            self.assertEqual(doc["files"][name]["sha256"], hashlib.sha256(data).hexdigest())

    def test_backup_requires_identity_and_state_and_refuses_links(self):
        link = self.root / "link"
        link.symlink_to(self.password)
        with self.assertRaisesRegex(ValueError, "symlink"):
            kai.inventory(self.root)
        link.unlink()
        (self.root / "state").rename(self.root / "other")
        with self.assertRaisesRegex(ValueError, "state"):
            kai.inventory(self.root)
        (self.root / "key").unlink()
        with self.assertRaisesRegex(ValueError, "key"):
            kai.inventory(self.root)

    def test_live_wal_snapshot_includes_only_committed_rows(self):
        self.archive.unlink()
        self.manifest.unlink()
        with closing(sqlite3.connect(self.root / "accounts.db")) as db:
            self.assertEqual(db.execute("PRAGMA journal_mode=WAL").fetchone(), ("wal",))
            db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY)")
            db.execute("INSERT INTO users VALUES (1)")
            db.commit()
            db.execute("INSERT INTO users VALUES (2)")
            self.assertGreater((self.root / "accounts.db-wal").stat().st_size, 0)
            self.backup()
            db.commit()
        self.restore()
        files = json.loads(self.manifest.read_text())["files"]
        self.assertEqual(set(files), set(self.files) | {"accounts.db"})
        restored = self.dest / "accounts.db"
        digest = hashlib.sha256(restored.read_bytes()).hexdigest()
        self.assertEqual(files["accounts.db"]["sha256"], digest)
        self.assertEqual(list(self.dest.glob("accounts.db*")), [restored])
        with closing(sqlite3.connect(restored)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            self.assertEqual(db.execute("SELECT id FROM users").fetchall(), [(1,)])

    def test_corrupt_sqlite_rejected_even_in_authenticated_archive(self):
        self.archive.unlink()
        self.manifest.unlink()
        path = self.root / "accounts.db"
        with closing(sqlite3.connect(path)) as db:
            db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY)")
        # A wrong free-page count survives SQLite's backup API but fails integrity_check.
        with path.open("r+b") as db:
            db.seek(36)
            db.write((1).to_bytes(4, "big"))
        self.assertIn("integrity_check", self.backup(ok=False))
        self.assertFalse(self.archive.exists())
        doc = kai.inventory(self.root)
        raw = json.dumps(doc).encode()
        self.manifest.write_bytes(raw)
        with self.archive.open("xb") as stream:
            kai.write_tar(self.root, doc, kai.Encrypt(stream, b"test secret", raw), path)
        self.assertIn("integrity_check", self.restore(ok=False))
        self.assertFalse(self.dest.exists())

    def test_wrong_passphrase_tamper_truncation_and_changed_manifest(self):
        self.assertIn("authentication failed", self.restore(ok=False, password="wrong"))
        raw = self.archive.read_bytes()
        for bad in (raw[:-1], raw[:len(kai.MAGIC) + 16 + kai.BLOCK + 16],
                    raw[:-1] + bytes([raw[-1] ^ 1])):
            self.archive.write_bytes(bad)
            self.restore(ok=False)
            self.assertFalse(self.dest.exists())
        self.archive.write_bytes(raw)
        self.manifest.write_bytes(self.manifest.read_bytes() + b" ")
        self.assertIn("authentication failed", self.restore(ok=False))
        self.assertFalse(self.dest.exists())

    def test_refuses_overwrite_and_failed_verification(self):
        for limits in (("50", "0"), ("1", "50"), ("0", "1"), ("1", "-1"), ("20", "17")):
            output = self.restore("--max-quota-gb", limits[0], "--max-cache-quota-gb", limits[1],
                                  ok=False)
            self.assertIn("quota", output)
            self.assertFalse(self.dest.exists())
        self.assertIn("give both", self.restore("--max-cache-quota-gb", "1", ok=False))
        verifier = self.base / "mirai"
        verifier.write_text('#!/bin/sh\n[ "$1" = kai ] && exit 1\n')
        verifier.chmod(0o700)
        self.restore("--verify-bin", verifier, ok=False)
        self.assertFalse(self.dest.exists())
        self.dest.mkdir()
        path = self.dest / "existing"
        path.write_text("keep")
        self.assertIn("--dest", self.restore(ok=False))
        self.assertEqual(path.read_text(), "keep")

    def test_headroom_counts_both_limits_and_what_owners_hold(self):
        def left(files, quota, cache_quota, free=10**15):
            sizes = {name: {"size": size * kai.GB} for name, size in files.items()}
            output = io.StringIO()
            usage = SimpleNamespace(free=free)
            disk = patch.object(kai.shutil, "disk_usage", return_value=usage)
            with disk, redirect_stdout(output):
                kai.headroom({"files": sizes}, quota, cache_quota, self.base)
            return output.getvalue()

        user, team, repo = "11" * 16, "22" * 16, "33" * 16
        doc = f"state/repo/{repo}"
        path = self.base / doc
        path.parent.mkdir(parents=True)
        path.write_bytes(b"KAU2\x03\0\x01\0" + bytes.fromhex(repo) + b"\0" + bytes.fromhex(user))
        owners = {f"state/user/{user}": 0, f"state/team/{team}": 0, doc: 0}
        self.assertIn("2 owner(s) leave 28.00 GB", left(owners, 5, 1))
        self.assertIn("--quota 5000000000 --cache-quota 0 for 2 owner(s) leave 30.00 GB",
                      left(owners, 5, 0))
        # Each owner's repository and cache limits are independent, even over quota.
        pack = f"repos/{repo}/pack"
        self.assertIn("leave 28.00 GB", left(owners | {pack: 3, f"cache/{team}/pack": 1}, 5, 1))
        self.assertIn("leave 26.00 GB", left(owners | {pack: 7}, 5, 1))
        self.assertIn("leave 23.00 GB", left(owners | {"releases/objects/x": 5}, 5, 1))
        for limits in ((5, 1, 16 * kai.GB), (18, 0, 10**15)):
            with self.assertRaisesRegex(ValueError, "reserve"):
                left(owners, *limits)

    def test_compare_all_authority_documents(self):
        after = self.base / "after"
        doc = json.loads(self.manifest.read_text())
        doc["files"]["config"]["sha256"] = "1" * 64
        doc["files"]["releases/objects/package"]["sha256"] = "2" * 64
        after.write_text(json.dumps(doc))
        args = ("compare-heads", "--before", self.manifest, "--after", after)
        self.assertIn("4 authority documents match", self.cli(*args))
        for name in ("state/releases/game", "releases/another"):
            doc["files"][name]["sha256"] = "3" * 64
            after.write_text(json.dumps(doc))
            self.assertIn(name, self.cli(*args, ok=False))
        doc["files"]["state/refs/game"]["sha256"] = "0" * 64
        doc["files"]["state/team/two"] = doc["files"].pop("state/team/one")
        after.write_text(json.dumps(doc))
        output = self.cli(*args, ok=False)
        for part in ("state/refs/game", "0" * 64, "state/team/one", "state/team/two"):
            self.assertIn(part, output)

    def test_rejects_unsafe_members_and_wrong_file_hash(self):
        for name, kind in (("../outside", tarfile.REGTYPE), ("/abs", tarfile.REGTYPE),
                           ("link", tarfile.SYMTYPE), ("wrong", tarfile.REGTYPE)):
            stream = io.BytesIO()
            with tarfile.open(fileobj=stream, mode="w") as tar:
                info = tarfile.TarInfo(name)
                info.type = kind
                tar.addfile(info)
            manifest = {"dirs": [], "files": {name: {"size": 0, "sha256": "0" * 64}}}
            stream.seek(0)
            self.dest.mkdir(exist_ok=True)
            with tarfile.open(fileobj=stream) as tar, self.assertRaises(ValueError):
                kai.verify_tar(tar, manifest, self.dest)
            self.assertFalse((self.base / "outside").exists())


if __name__ == "__main__":
    unittest.main()
