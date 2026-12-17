"""Run with uv run --python 3.15 scripts/tests/test_setup_game_deps.py."""

import importlib.util
import os
from pathlib import Path
import tempfile
import unittest


spec = importlib.util.spec_from_file_location(
    "setup_game_deps", Path(__file__).resolve().parents[1] / "setup_game_deps.py"
)
deps = importlib.util.module_from_spec(spec)
spec.loader.exec_module(deps)


class KitCleanupTest(unittest.TestCase):
    def test_only_expired_superseded_kits_are_removed(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            linux, windows = "linux_x86_64", "windows_x86_64"

            def kit(key, platform=linux, recent=False):
                folder = cache / key / platform
                folder.mkdir(parents=True)
                stamp = folder / ".ready"
                stamp.write_text(key)
                if not recent:
                    os.utime(stamp, (1, 1))
                return folder

            current = kit("a" * 64)
            obsolete = kit("b" * 64)
            shared = kit("b" * 64, windows)
            recent = kit("c" * 64, recent=True)
            invalid = kit("d" * 64)
            (invalid / ".ready").write_text("invalid")
            os.utime(invalid / ".ready", (1, 1))
            unrelated = kit("downloads")
            expired = kit("e" * 64)
            for folder in (current, shared):
                (cache / (folder.name + ".key")).write_text(folder.parent.name)
            deps.prune_kits(cache)
            self.assertFalse(obsolete.exists())
            self.assertFalse(expired.parent.exists())
            for folder in (current, shared, recent, invalid, unrelated):
                self.assertTrue(folder.is_dir(), folder)


if __name__ == "__main__":
    unittest.main()
