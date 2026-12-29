import unittest
from unittest.mock import patch
from urllib.error import HTTPError

import yt_dlp

import video_frames as frames


class VideoFramesTest(unittest.TestCase):
    source = ['https://example.org/video', '--chapters']

    def test_runtimes(self):
        for executable in ('qjs', 'quickjs'):
            paths = {name: f'/bin/{name}' for name in ('deno', 'node', 'bun', executable)}
            with self.subTest(executable=executable), patch('shutil.which', paths.get):
                runtimes = frames.js_runtimes()
            expected = {name: {'path': path} for name, path in paths.items()}
            expected['quickjs'] = expected.pop(executable)
            with yt_dlp.YoutubeDL({'js_runtimes': runtimes}) as ydl:
                self.assertEqual(ydl.params['js_runtimes'], expected)

    def test_cookies(self):
        for flag, value, key, expected in (
            ('--cookies', __file__, 'cookiefile', __file__),
            ('--cookies-from-browser', 'firefox:work::personal', 'cookiesfrombrowser',
             ('firefox', 'work', None, 'personal')),
        ):
            args = frames.arguments([*self.source, flag, value])
            with patch('yt_dlp.YoutubeDL') as downloader:
                frames.resolve(args)
            options = downloader.call_args.args[0]
            self.assertEqual(options[key], expected)
            self.assertEqual(options['js_runtimes'], frames.js_runtimes())

    def test_invalid_cookies(self):
        for flags in (['--cookies', __file__ + '.missing'],
                      ['--cookies-from-browser', 'invalid'],
                      ['--cookies', __file__, '--cookies-from-browser', 'firefox']):
            with self.subTest(flags=flags), patch('sys.stderr'), self.assertRaises(SystemExit) as e:
                frames.arguments([*self.source, *flags])
            self.assertEqual(e.exception.code, 2)

    def test_stream_rejection(self):
        for code, node, hint in ((403, None, 'Install deno or node'),
                                 (403, '/bin/node', 'Do not retry in a loop'),
                                 (429, None, 'Do not retry in a loop')):
            error = HTTPError(self.source[0], code, 'Rejected', {}, None)
            with (self.subTest(code=code, node=node),
                  patch('shutil.which', {'node': node}.get),
                  patch('urllib.request.urlopen', side_effect=error),
                  self.assertRaisesRegex(SystemExit, f'HTTP {code}.*{hint}')):
                frames.stream_input({'url': self.source[0]})


if __name__ == '__main__':
    unittest.main()
