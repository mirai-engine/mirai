#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["yt-dlp>=2026.10.26", "pillow>=13"]
# [tool.uv]
# required-version = ">=0.13"
# ///
"""Run with uv run scripts/tests/test_video_frames.py."""

from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import wave

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import video_frames as video


class VideoFrames(unittest.TestCase):
    def invoke(self, source, *args):
        output = io.StringIO()
        with patch.object(sys, 'argv', ['video_frames.py', str(source), *args]), \
                redirect_stdout(output):
            video.main()
        return json.loads(output.getvalue())

    def test_outputs_stay_in_private_scratch(self):
        name = Path('reference-shot')
        self.assertEqual(video.output_folder(name, 'unused'), video.WORK / name)
        with self.assertRaisesRegex(SystemExit, 'must stay under'):
            video.output_folder(video.WORK.parent / name, 'unused')

    def test_chapters_need_only_metadata_for_selected_item(self):
        source = 'https://example.org/post'
        entry = {'duration': 150, 'chapters': [{'title': 'Intro', 'start_time': 0,
                                                'end_time': 12.5}]}
        with patch('yt_dlp.YoutubeDL') as ydl, patch.object(video, 'run') as run:
            extract = ydl.return_value.__enter__.return_value.extract_info
            extract.return_value = {'entries': [entry]}
            info = self.invoke(source, '--chapters', '--item', '2')
            extract.assert_called_once_with(source, download=False)
            self.assertEqual(ydl.call_args.args[0]['playlist_items'], '2')
            run.assert_not_called()
        self.assertEqual(info['chapters'], [{'title': 'Intro', 'start': 0, 'end': 12.5}])

    def test_reject_sequential_stream_before_decoding(self):
        with patch('urllib.request.urlopen') as open_url:
            open_url.return_value.__enter__.return_value.status = 200
            with self.assertRaisesRegex(SystemExit, 'byte ranges'):
                video.stream_input({'url': 'https://example.org/movie.mp4'})
            self.assertEqual(open_url.call_args.args[0].get_header('Range'), 'bytes=0-0')

    def test_native_frames_and_labeled_tiles_show_the_frame_at_the_requested_time(self):
        video.WORK.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=video.WORK) as tmp:
            folder = Path(tmp)
            source = folder / 'gray.mp4'
            # Luma rises by 12 every half second, with keyframes every two seconds.
            subprocess.run([
                'ffmpeg', '-v', 'error', '-f', 'lavfi', '-i',
                "nullsrc=s=320x180:r=2:d=8,geq=lum='16+12*N':cb=128:cr=128",
                '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=mono:d=8',
                '-c:v', 'mpeg4', '-g', '4', '-c:a', 'aac', str(source)
            ], check=True)
            clip = self.invoke(source, '--start', '1.4', '--end', '2.4', '--every', '0.5',
                               '--width', '160', '--audio', '--out', str(folder / 'clip'))
            self.assertEqual(clip['frames'], 2)
            with wave.open(clip['audio']) as audio:
                self.assertEqual((audio.getframerate(), audio.getnframes()), (48000, 48000))
            with Image.open(Path(clip['folder']) / '0001.400.png') as frame:
                self.assertEqual(frame.size, (320, 180))
                self.assertAlmostEqual(frame.getpixel((100, 60))[0], 28, delta=3)
            for grid, size, step in [((), (4, 4), 0.5), (('2x1',), (2, 1), 4)]:
                with self.subTest(grid=grid):
                    out = folder / str(step)
                    data = self.invoke(source, '--sheet', *grid, '--width', '160',
                                       '--out', str(out))
                    self.assertEqual(list(out.iterdir()), [out / 'sheet.png'])
                    cols, rows = size
                    self.assertEqual(data['times'], [i * step for i in range(cols * rows)])
                    with Image.open(data['sheet']) as sheet:
                        self.assertEqual(sheet.size, (160 * cols, 90 * rows))
                        for i, t in enumerate(data['times']):
                            x, y = i % cols * 160, i // cols * 90
                            label = sheet.crop((x, y, x + 40, y + 20)).convert('L')
                            low, high = label.getextrema()
                            self.assertEqual(low, 0)
                            self.assertGreater(high, 200)
                            sample = sheet.getpixel((x + 80, y + 45))[0]
                            self.assertAlmostEqual(sample, t * 24 * 255 / 219, delta=3)


if __name__ == '__main__':
    unittest.main()
