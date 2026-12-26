# /// script
# requires-python = ">=3.15"
# dependencies = ["psutil>=6"]
# ///
"""Run with uv run scripts/tests/test_bench_build.py."""

import argparse
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import bench_build


@patch.object(bench_build, "main_checkout", lambda checkout: checkout)
class BuildTimingTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        args = argparse.Namespace(before=self.root, after=self.root, out=self.root)
        with patch.object(bench_build, "Processor"):
            self.bench = bench_build.Bench(args)
        self.bench.processor.seconds.return_value = 0

    def test_forced_builds_use_the_cli_modes(self):
        for step, flags in (("engine_fast_force", []), ("engine_speed_force", ["--release"])):
            with self.subTest(step=step), patch.object(self.bench, "mirai", return_value="") as run:
                self.bench.step(step, "after", self.root)
                run.assert_called_once_with(self.root, "build", "engine", *flags, "--force")

    def test_failed_incremental_build_restores_source_and_records_no_time(self):
        editor = self.root / "editor" / "editor.odin"
        editor.parent.mkdir()
        editor.write_bytes(b"package editor\n")
        ok = subprocess.CompletedProcess([], 0, "", "")
        failed = subprocess.CompletedProcess([], 2, "", "unknown option")
        with patch.object(subprocess, "run", side_effect=[ok, failed, ok]):
            with self.assertRaisesRegex(SystemExit, "unknown option"):
                self.bench.step("editor_fast", "after", self.root)
        self.assertEqual(editor.read_bytes(), b"package editor\n")
        self.assertEqual(self.bench.runs, [])


if __name__ == "__main__":
    unittest.main()
