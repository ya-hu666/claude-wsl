"""Exercise the binary paste protocol in private homes. No live clipboard."""
import base64
from contextlib import redirect_stdout
import hashlib
import io
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch

LINUX = Path(__file__).resolve().parents[1] / 'linux'
files = runpy.run_path(str(LINUX / 'claude-clipboard-files'))
BATCH = '20261226-103000-' + 'e' * 32


def record(index, name, content=None):
    encoded = base64.b64encode(name.encode()).decode()
    if content is None:
        return f'D {index} 0 {encoded}\n'.encode()
    h = hashlib.sha256(content).hexdigest()
    return f'F {index} {len(content)} {encoded}\n'.encode() + content + f'H {h}\n'.encode()


class Files(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = Path(home.name)
        self.receiver = files['store']

    def send(self, data, count=1, dest='saved', active=True):
        return self.receiver(io.BytesIO(data + b'E\n'), self.home, dest, BATCH, count, lambda: active)

    def test_windows_preamble(self):
        for prefix in (b'', b'\xef\xbb\xbf'):
            self.assertEqual(files['line'](io.BytesIO(prefix + b'file-paste-1\n'), first=True), 'file-paste-1')
        with self.assertRaises(UnicodeDecodeError):
            files['line'](io.BytesIO(b'\xef\xbb\xbfE\n'))

    def test_mixed_selection(self):
        code = b'#!/bin/bash\r\nprintf hi\r\n'
        blob = bytes(range(256)) * 8193
        stream = (record(0, '资料') + record(0, '资料/empty') + record(0, '资料/.git') +
                  record(0, '资料/.git/config', b'unchanged') + record(0, '资料/a.sh', code) +
                  record(1, 'same.bin', blob) + record(2, 'same.bin', b'') +
                  record(3, '资料') + record(3, "资料/a b'$", b'$'))
        paths = self.send(stream, 4)
        self.assertEqual([p.name for p in paths], ['资料', 'same.bin', 'same (2).bin', '资料 (2)'])
        self.assertEqual(paths[0].parent, self.home / 'ClipboardFiles' / BATCH)
        self.assertTrue((paths[0] / 'empty').is_dir())
        self.assertEqual((paths[0] / '.git/config').read_bytes(), b'unchanged')
        self.assertEqual((paths[0] / 'a.sh').read_bytes(), code)
        self.assertEqual(paths[1].read_bytes(), blob)
        self.assertEqual(paths[2].read_bytes(), b'')
        self.assertEqual((paths[3] / "a b'$").read_bytes(), b'$')
        with self.assertRaises(FileExistsError):
            self.send(stream, 4)
        self.assertEqual(paths[1].read_bytes(), blob)
        self.assertEqual(self.send(record(0, 'x', b''), dest='imports')[0].parent,
                         self.home / 'Downloads/Imports' / BATCH)

    def test_existing_and_partial_desktop(self):
        desktop = self.home / 'Desktop'
        desktop.mkdir(mode=0o700)
        (desktop / 'a').write_bytes(b'mine')
        (desktop / 'b').symlink_to(self.home / 'missing')
        paths = self.send(record(0, 'a', b'first') + record(1, 'b'), 2, 'desktop')
        self.assertEqual([p.name for p in paths], ['a (2)', 'b (2)'])
        self.assertEqual((desktop / 'a').read_bytes(), b'mine')
        self.assertTrue((desktop / 'b').is_symlink())
        real = files['publish']
        def fail_second(src, dst):
            if dst.name == 'second':
                raise OSError('interrupted')
            real(src, dst)
        result = io.StringIO()
        with patch.dict(self.receiver.__globals__, publish=fail_second), redirect_stdout(result), self.assertRaises(OSError):
            self.send(record(0, 'first', b'x') + record(1, 'second', b'y'), 2, 'desktop')
        self.assertIn('"status":"partial"', result.getvalue())
        self.assertEqual((desktop / 'first').read_bytes(), b'x')
        self.assertFalse((desktop / 'second').exists())

    def test_rejection(self):
        dest = self.home / 'ClipboardFiles'
        for item in ['../outside', '/outside', 'x/../../y', 'a\\b', 'x\nb', '.', 'a//b', '']:
            with self.assertRaises(ValueError):
                self.send(record(0, item, b'hi'))
        good = record(0, 'name', b'abcdef')
        for broken in [good[:-3], good[:-72], good.replace(b'abcdef', b'ABCDEF'), record(1, 'x'),
                       record(0, 'x') + record(0, 'x/../y'), record(0, 'x') + record(0, 'z/file', b'bad')]:
            with self.assertRaises(ValueError):
                self.send(broken)
        with self.assertRaises(ValueError):
            self.send(good, active=False)
        self.assertFalse(list(dest.iterdir()))
        dest.rmdir()
        dest.symlink_to(self.home)
        with self.assertRaises(ValueError):
            self.send(good)
        self.assertFalse((self.home / BATCH).exists())

    def test_changed_after_publication(self):
        def corrupt(src, dst):
            files['publish'](src, dst)
            (dst / 'data').write_bytes(b'lost')
        with patch.dict(self.receiver.__globals__, publish=corrupt), redirect_stdout(io.StringIO()), self.assertRaises(ValueError):
            self.send(record(0, 'data', b'good'))

    def test_old_cleanup_excludes_moved_files(self):
        import re
        import subprocess
        import sys
        source = (LINUX.parents[1] / 'outputs/Manage-Projects.ps1').read_text(encoding='utf-8-sig')
        cleanup = re.search(r"^\$imports = @'\n(.*?)\n'@", source, re.S | re.M)[1]
        moved = self.send(record(0, 'x', b'keep'))[0]
        copied = self.send(record(0, 'x', b'copy'), dest='imports')[0]
        subprocess.run([sys.executable, '-I', '-c', cleanup, BATCH], check=True, env=dict(os.environ, HOME=str(self.home)))
        self.assertEqual(moved.read_bytes(), b'keep')
        self.assertFalse(copied.exists())


if __name__ == '__main__':
    unittest.main()
