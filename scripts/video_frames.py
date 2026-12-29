#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["yt-dlp>=2026.10.26", "pillow>=13"]
# [tool.uv]
# required-version = ">=0.13"
# ///
"""Inspect video chapters, preview a span or extract native reference frames with FFmpeg."""

import argparse
import json
import math
import optparse
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request

from PIL import Image, ImageDraw, ImageFont

WORK = Path(__file__).resolve().parents[1] / '.mirai' / 'tmp' / 'video_frames'
SEEK_GAP = 3  # seconds between samples above which to seek separately


def run(command):
    try:
        return subprocess.run(command, check=True, stdout=subprocess.PIPE).stdout
    except FileNotFoundError:
        sys.exit(f'{command[0]} not found. Install FFmpeg and put it on PATH.')
    except subprocess.CalledProcessError:
        sys.exit(f'{command[0]} failed (see diagnostics above)')


def js_runtimes():
    runtimes = {}
    for name in ('deno', 'node', 'bun'):
        if path := shutil.which(name):
            runtimes[name] = {'path': path}
    if path := shutil.which('qjs') or shutil.which('quickjs'):
        runtimes['quickjs'] = {'path': path}
    return runtimes


def browser_spec(value):
    import yt_dlp
    try:
        parsed = yt_dlp.parse_options(['--ignore-config', '--cookies-from-browser', value])
    except optparse.OptParseError as error:
        raise argparse.ArgumentTypeError(str(error).strip().splitlines()[-1]) from error
    return parsed.ydl_opts['cookiesfrombrowser']


def resolve(args):
    if not args.source.startswith(('http://', 'https://')) and Path(args.source).is_file():
        path = Path(args.source).resolve()
        info = {'id': path.stem, 'url': str(path)}
        if args.chapters or args.end is None:
            data = json.loads(run(['ffprobe', '-v', 'error', '-of', 'json', '-show_chapters',
                                   '-show_entries', 'format=duration', str(path)]))
            info['duration'] = data['format'].get('duration')
            info['chapters'] = [
                dict(c, title=c.get('tags', {}).get('title')) for c in data['chapters']
            ]
        return info

    import yt_dlp
    options = {
        'quiet': True, 'playlist_items': str(args.item), 'js_runtimes': js_runtimes(),
        'cookiefile': args.cookies, 'cookiesfrombrowser': args.cookies_from_browser,
    }
    if args.chapters:
        options['ignore_no_formats_error'] = True
    else:
        # Select direct streams so every seek can be serviced by HTTP byte ranges.
        direct = '[protocol~="^https?$"]'
        options['format'] = (f'bv{direct}+ba{direct}/b{direct}' if args.audio
                             else f'bv*{direct}')
    with yt_dlp.YoutubeDL(options) as ydl:
        try:
            info = ydl.extract_info(args.source, download=False)
        except yt_dlp.utils.DownloadError as error:
            sys.exit(str(error))
    if 'entries' in info:
        info = next((item for item in info['entries'] if item), None)
        if not info:
            sys.exit(f'no video at item {args.item}')
    return info


def stream_input(stream):
    url = stream['url']
    if not url.startswith(('http://', 'https://')):
        return ['-i', url]
    headers = {k: v for k, v in stream.get('http_headers', {}).items()
               if k.lower() not in ('range', 'accept-encoding')}
    # Refuse sequential-only servers before FFmpeg can scan a longplay to reach a late seek.
    request = urllib.request.Request(url, headers={**headers, 'Range': 'bytes=0-0'})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            if response.status != 206:
                sys.exit('server does not support byte ranges, refusing a sequential download')
    except urllib.error.HTTPError as error:
        error.close()
        message = f'HTTP {error.code} probing video stream'
        if error.code == 403 and not js_runtimes():
            sys.exit(f'{message}: no JavaScript runtime on PATH. Install deno or node for YouTube.')
        if error.code in (403, 429):
            sys.exit(f'{message}: stream rejected or rate-limited. '
                     'For YouTube, check sign-in or wait. Do not retry in a loop.')
        sys.exit(f'{message}: {error.reason}')
    fields = ''.join(f'{k}: {v}\r\n' for k, v in headers.items())
    return ['-seekable', '1', '-headers', fields, '-i', url]


def ffmpeg(start):
    return ['ffmpeg', '-nostdin', '-v', 'error', '-y', '-ss', f'{start:.6f}']


def decode(video, start, end, step, count, width, folder):
    # Keep the preceding keyframe. Rounding each PTS up to its first output tick selects
    # the last frame already on screen, even when the requested time falls between frames.
    filters = [f'fps=1/{step:.12f}:start_time=0:round=up']
    if width:
        filters.append(f'scale={width}:-1:flags=lanczos')
    # Seek over large gaps instead of decoding the entire span for a handful of tiles.
    batch = 1 if step > SEEK_GAP else count
    for i in range(0, count, batch):
        t = start + i * step
        duration = min(end - t, batch * step)
        run(ffmpeg(t) + ['-noaccurate_seek'] + video + [
            '-map', '0:v:0', '-t', f'{duration:.6f}', '-vf', ','.join(filters),
            '-frames:v', str(batch), '-start_number', str(i), '-compression_level', '1',
            str(folder / '%08d.png'),
        ])
        if not (folder / f'{i + batch - 1:08d}.png').exists():
            sys.exit('could not extract all requested frames, check the end of the video')


def montage(folder, times, width, columns, out, sheet):
    with Image.open(folder / '00000000.png') as first:
        height = max(1, round(width * first.height / first.width))
    rows = math.ceil(len(times) / columns)
    if columns * width * rows * height > Image.MAX_IMAGE_PIXELS:
        sys.exit('image too large, reduce --width or request fewer frames')
    image = Image.new('RGB', (columns * width, rows * height))
    draw = ImageDraw.Draw(image)
    font = ImageFont.load_default(size=max(12, min(width // 8, height // 10)))
    for i, t in enumerate(times):
        file = folder / f'{i:08d}.png'
        x, y = (i % columns) * width, (i // columns) * height
        with Image.open(file) as frame:
            tile = frame.resize((width, height), Image.Resampling.LANCZOS, reducing_gap=3)
            image.paste(tile, (x, y))
        label = f'{t:.3f}s'
        box = draw.textbbox((x + 4, y + 2), label, font=font)
        draw.rectangle((x, y, box[2] + 4, box[3] + 2), fill='black')
        draw.text((x + 4, y + 2), label, fill='white', font=font)
        if not sheet:
            file.replace(out / 'frames' / f'{t:08.3f}.png')
    path = out / ('sheet.png' if sheet else 'strip.png')
    image.save(path)
    return str(path)


def grid(value):
    match = re.fullmatch(r'([1-9]\d*)[xX×]([1-9]\d*)', value)
    if not match:
        raise argparse.ArgumentTypeError('expected COLSxROWS, e.g. 4x4')
    return tuple(map(int, match.groups()))


def output_folder(requested, default):
    out = requested or WORK / 'out' / default
    if not out.is_absolute() and not out.resolve().is_relative_to(WORK):
        out = WORK / out
    out = out.resolve()
    if not out.is_relative_to(WORK):
        sys.exit(f'--out must stay under {WORK}')
    for name in ('frames', 'strip.png', 'sheet.png', 'audio.wav'):
        if (out / name).is_symlink():
            sys.exit(f'refusing to overwrite a symbolic link: {out / name}')
    return out


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', help='video URL or local file')
    cookies = parser.add_mutually_exclusive_group()
    cookies.add_argument('--cookies', metavar='FILE', help='Netscape cookies file for yt-dlp')
    cookies.add_argument('--cookies-from-browser', metavar='SPEC', type=browser_spec,
                         help='yt-dlp browser cookie source, e.g. firefox:work')
    parser.add_argument('--item', type=int, default=1, help='video in a post, starting at 1')
    parser.add_argument('--start', type=float, default=0, help='first second (default 0)')
    parser.add_argument('--end', type=float, help='exclusive end in seconds (required for frames)')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--chapters', action='store_true', help='list chapter times without media')
    mode.add_argument('--sheet', nargs='?', const='4x4', type=grid, metavar='COLSxROWS',
                      help='preview the span or whole video in sheet.png (default 4x4)')
    mode.add_argument('--fps', type=float, help='frames per second (default 10)')
    mode.add_argument('--every', type=float, help='seconds between frames')
    parser.add_argument('--columns', type=int, default=6, help='columns in strip.png')
    parser.add_argument('--width', type=int, default=480, help='tile width only (default 480)')
    parser.add_argument('--audio', action='store_true', help='also extract mono 48 kHz audio.wav')
    parser.add_argument('--out', type=Path, help='output folder under .mirai/tmp/video_frames/')
    args = parser.parse_args(argv)
    if args.cookies is not None and not Path(args.cookies).is_file():
        parser.error('--cookies requires an existing file')
    if min(args.item, args.columns, args.width) < 1:
        parser.error('--item, --columns and --width must be positive')
    if args.audio and (args.sheet or args.chapters):
        parser.error('--audio requires frame extraction')
    if not args.sheet and not args.chapters and args.end is None:
        parser.error('give --end for frame extraction')
    for value in (args.fps, args.every):
        if value is not None and not 0 < value < math.inf:
            parser.error('--fps and --every must be finite and positive')

    return args


def main():
    args = arguments()
    info = resolve(args)
    duration = float(info['duration']) if info.get('duration') else None
    if args.chapters:
        chapters = [{'title': c.get('title'), 'start': float(c['start_time']),
                     'end': float(c['end_time']) if c.get('end_time') is not None else duration}
                    for c in info.get('chapters') or []]
        print(json.dumps({'duration': duration, 'chapters': chapters}, indent=1))
        return

    start = args.start
    end = args.end if args.end is not None else duration
    if end is None or not 0 <= start < end < math.inf:
        sys.exit('give a finite span with 0 <= start < end')
    streams = info.get('requested_formats') or [info]
    if args.sheet:
        columns, rows = args.sheet
        count = columns * rows
        step = (end - start) / count
        suffix = f'{columns}x{rows}'
    else:
        columns = args.columns
        step = args.every or 1 / (args.fps or 10)
        if not math.isfinite((end - start) / step):
            sys.exit('too many samples')
        count = max(1, round((end - start) / step))
        suffix = f'{1 / step:g}fps'
    if not 0.001 <= step < math.inf:
        sys.exit('timestamps must be at least one millisecond apart')
    remote = streams[0]['url'].startswith(('http://', 'https://'))
    if remote and end - start >= 3600 and (args.audio or step <= SEEK_GAP):
        sys.exit('use a sparse sheet or extract a remote section shorter than one hour')
    if max(columns, count) * args.width > Image.MAX_IMAGE_PIXELS:
        sys.exit('image too large, reduce --width or request fewer frames')

    slug = re.sub(r'[^A-Za-z0-9]+', '_', info['id'])
    out = output_folder(args.out, f'{slug}_{start:g}-{end:g}_{suffix}')
    video = stream_input(streams[0])
    out.mkdir(parents=True, exist_ok=True)
    times = [start + i * step for i in range(count)]
    result = {'source': args.source}
    with tempfile.TemporaryDirectory(dir=WORK) as tmp:
        folder = Path(tmp)
        decode(video, start, end, step, count, args.width if args.sheet else None, folder)
        if not args.sheet:
            frames = out / 'frames'
            frames.mkdir(exist_ok=True)
            for file in frames.glob('*.png'):
                if re.fullmatch(r'\d+\.\d{3}\.png', file.name):
                    file.unlink()
            result.update(frames=count, folder=str(frames))
        else:
            result['times'] = times
        result['sheet' if args.sheet else 'strip'] = montage(
            folder, times, args.width, columns, out, args.sheet)
    if args.audio:
        sound = video if len(streams) == 1 else stream_input(streams[-1])
        result['audio'] = str(out / 'audio.wav')
        run(ffmpeg(start) + sound + ['-t', f'{end - start:.6f}', '-map', '0:a:0',
                                     '-ac', '1', '-ar', '48000', result['audio']])
    print(json.dumps(result, indent=1))


if __name__ == '__main__':
    try:
        main()
    except OSError as error:
        sys.exit(str(error))
