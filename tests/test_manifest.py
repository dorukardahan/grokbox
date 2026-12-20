"""Regression tests for the manifest walker and its ordered fnmatch reference."""
import io
import json
import os
from pathlib import Path
import re
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from itertools import product
from unittest.mock import patch

import manifest


REPO = Path(manifest.__file__).parent
NOW = 1800000000


class MatcherTests(unittest.TestCase):
    def check_patterns(self, patterns, paths):
        fast, slow = manifest.compile_excludes(patterns)
        for path in paths:
            name = os.path.basename(path)
            self.assertIs(fast(path, name), bool(slow(path, name)), (patterns, path))

    def test_repository_excludes(self):
        paths = [
            '/workspace/restore-123/a', '/workspace/restore', '/home/box/restore-',
            'src/__pycache__', 'src/module.pyc', 'src/module.pyc.old', 'src/module.pyc\n',
            '/home/box/.cache/mesa_shader_cache/file', '/home/box/.cache/mesa_shader_cache2',
            '/home/box/.config/google-chrome-beta/Cache',
            '/home/box/.config/chromium/Default/Cache',
            '/home/box/chrome-profile/A/B/Cache', '/home/box/chrome-profile/SingletonLock',
            'relative/Code Cache', 'relative/BrowserMetrics-1', 'relative/Other',
        ]
        for file in REPO.glob('excludes*.txt'):
            patterns = [p for p in file.read_text().splitlines() if p.strip() and not p.lstrip().startswith('#')]
            examples = [p.replace('**/', '').replace('*', 'sample') for p in patterns]
            self.check_patterns(patterns, paths + examples + [p + '/child' for p in examples])

    def test_synthetic_patterns(self):
        literal = r'/a+b.(c)$^|{d}\file'
        cases = [
            ([], ['/tmp', '/tmp/file', 'name']),
            (['/'], ['/foo', '/', '//dir/file', 'relative']),
            (['/dir', '/logs/', '/multi///'], [
                '/dir', '/dir/', '/dir/sub', '/dir2/sub', '/logs', '/logs/', '/logs/file',
                '/logs2/file', '/multi', '/multi/file', '/multi///', 'prefix/dir/file',
            ]),
            ([literal], [literal, literal + '/sub', literal + 'x', literal.replace('.', 'X') + '/sub']),
            (['**/Cache', '*.tmp', 'a?c', 'file[!0-3]', '[[]', '[', '**/*.pyc'], [
                'x/Cache', 'x/cache', 'x/CacheMore', 'x/f.tmp', 'x/f.tmp\n', 'x/a\nc',
                'x/file2', 'x/file9', 'x/[', 'x/.pyc', 'x/test.pyc', 'x/abc\n',
            ]),
            (['/x/**/file?.[ch]', '/db/*/item', '/a/**/b/**/c', '/dir/[ab]*', '/['], [
                '/x/file1.h', '/x/a/b/file2.c', '/x/file12.c', '/x/file1.h\n',
                '/db/first/second/item', '/db/item', '/a/b/c', '/a/b/z/c', '/a/1/b/2/c',
                '/dir/ax', '/dir/c', '/[', '/[/sub', '/dir/a\nb',
            ]),
            (['**/', '**/*', '/logs/'], ['/logs/', '/logs/file', 'other', '']),
            (['/x/é', '🦊?', '[z-a]', '[]a]', '[!]', 'foo|bar'], [
                '/x/é/\n', '/x/é', '/x/e', '🦊z', 'a', ']', '[!]', 'foo', 'foo|bar',
            ]),
        ]
        for patterns, paths in cases:
            self.check_patterns(patterns, paths)
            for pattern in patterns:
                self.check_patterns([pattern], paths)

    def test_large_batches(self):
        patterns = [p for i in range(1100) for p in (f'/literal/{i}/', f'name{i}.*', f'/p{i}/**/x?')]
        paths = ['/missing', '/literal/1099', '/p1100/x1']
        for i in (0, 255, 256, 512, 1099):
            paths.extend([f'/literal/{i}/sub', f'name{i}.txt', f'/p{i}/x1', f'/p{i}/dir/x2'])
        self.check_patterns(patterns, paths)

    def test_regex_limit_falls_back(self):
        for error in (re.error, OverflowError, RecursionError, MemoryError):
            with patch.object(manifest, '_compile_match', side_effect=error('limit')):
                fast, slow = manifest.compile_excludes(['/dir/', '/x/**/y', '*.tmp'])
            for path in ('/dir', '/dir/file', '/x/y', '/x/a/y', 'a.tmp', 'keep'):
                name = os.path.basename(path)
                self.assertIs(fast(path, name), bool(slow(path, name)))


def render(args, slow=False):
    """Run the same CLI and walker with either predicate and a fixed clock."""
    compile_excludes = manifest.compile_excludes

    def slow_only(patterns):
        _, reference = compile_excludes(patterns)
        return reference, reference

    output = io.StringIO()
    compiler = slow_only if slow else compile_excludes
    with patch.object(manifest, 'compile_excludes', compiler), patch('time.time', lambda: NOW):
        with redirect_stdout(output):
            manifest.main(args)
    return output.getvalue()


class WalkTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=REPO)
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / 'tree'
        self.root.mkdir()
        self.excludes = Path(tmp.name) / 'patterns'
        self.args = ['--exclude-file', str(self.excludes), str(self.root)]

    def test_empty_excludes_and_cli(self):
        self.excludes.write_text('  # comment\n\n')
        (self.root / 'file').write_bytes(b'abc')
        os.utime(self.root / 'file', (20, 20))
        expected = {'files': 1, 'bytes': 3, 'newest_mtime': 20, 'roots': [str(self.root)], 'at': NOW}
        for flags in ([], ['--top', '0']):
            self.assertEqual(render(self.args + flags), json.dumps(expected) + '\n')
        original = render([*self.args, '--ignore-newest', str(self.root)])
        self.assertEqual(json.loads(original)['newest_mtime'], 0)
        self.assertEqual(original, render(['--excl', str(self.excludes), '--ignore', str(self.root),
                                           str(self.root)]))
        self.assertEqual(original, render([f'--excludes={self.excludes}', f'--ignore-mtime={self.root}',
                                           str(self.root)]))
        self.assertEqual(json.loads(render(self.args + ['--', '--excludes']))['roots'][-1], '--excludes')

    def test_json_and_attribution(self):
        root = self.root

        def write(name, size=10, mtime=100):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'x' * size)
            os.utime(path, (mtime, mtime))
            return path

        kept = [write('nested/doc', 21, 300), write('ignored/new', 7, 900),
                write('ignored2/new', 13, 800), write('future', 5, NOW + 4000)]
        for name, target in [('link', 'nested'), ('broken', 'missing')]:
            link = root / name
            link.symlink_to(target)
            os.utime(link, (150, 150), follow_symlinks=False)
            kept.append(link)
        # A relative second root exercises ordering and truncation of top buckets.
        other = root.parent / 'other'
        second = write('../other/big', 200)
        roots = [str(root), os.path.relpath(other)]
        args = self.args + [roots[1]]
        reasons = {
            str(root / 'literal'): [write('literal/sub/data')],
            str(root / 'trailing') + '/': [write('trailing/file')],
            str(root / 'a+b.(c)$^'): [write('a+b.(c)$^/data')],
            str(root / 'glob') + '/**/file?': [write('glob/file1'), write('glob/a/b/file2')],
            '*.tmp': [write('nested/both.tmp'), write('other.tmp')],
            'cache[12]': [write('nested/cache1/f')],
            'venv (pyvenv.cfg)': [write('env/pyvenv.cfg'), write('env/lib/module')],
            'CACHEDIR.TAG': [write('cache/CACHEDIR.TAG'), write('cache/data')],
        }
        # Names win over absolute paths, and the first matching name wins.
        absolute = [key for key in reasons if key.startswith('/')]
        patterns = [str(root / 'nested/both.tmp'), *absolute, '*.tmp', 'both.*', '**/cache[12]']
        self.excludes.write_text('  # comment\n\n' + '\n'.join(patterns))
        ignore = ['--ignore-newest', str(root / 'ignored'), '--ignore-newest', str(root / 'ignored2')]
        toggle = (0, 1)
        for top, explain, venvs, caches, ignored in product((0, 1, 2), toggle, toggle, toggle, toggle):
            flags = ['--top', str(top), '--venvs', str(venvs), '--cachedirs', str(caches)]
            if explain:
                flags.append('--explain')
            if ignored:
                flags.extend(ignore)
            with self.subTest(flags=flags):
                raw = render(args + flags)
                self.assertEqual(raw, render(args + flags, slow=True))
                data = json.loads(raw)
                self.assertEqual(raw, json.dumps(data, indent=1 if top or explain else None) + '\n')

                included = kept.copy()
                excluded = reasons.copy()
                if not venvs:
                    included.extend(excluded.pop('venv (pyvenv.cfg)'))
                if not caches:
                    included.extend(excluded.pop('CACHEDIR.TAG'))
                size = sum(p.lstat().st_size for p in included)
                expected = {
                    'files': len(included) + 1, 'bytes': size + 200, 'newest_mtime': 300 if ignored else 900,
                    'roots': roots, 'at': NOW,
                }
                if top:
                    expected['top'] = {os.path.relpath(second): 200}
                    if top == 2:
                        expected['top']['/'.join(str(root).split('/')[:3])] = size
                if explain:
                    expected['excluded_bytes'] = {
                        key: sum(p.lstat().st_blocks * 512 for p in files) for key, files in excluded.items()
                    }
                self.assertEqual(data, expected)
        aliases = ['--excludes', str(self.excludes), *roots, '--ignore-mtime', str(root / 'ignored'),
                   '--ignore-mtime', str(root / 'ignored2')]
        self.assertEqual(render(aliases), render(args + ignore))

    def test_walk_speed(self):
        for i in range(3000):
            (self.root / f'file{i}.txt').touch()
        patterns = [f'{self.root}/skip{i}' for i in range(200)] + [f'*.ext{i}' for i in range(50)]
        self.excludes.write_text('\n'.join(patterns))
        # Use CPU time on the same warmed tree, so CI scheduling delays don't count.
        expected = render(self.args, slow=True)
        self.assertEqual(json.loads(expected)['files'], 3000)

        def measure(slow):
            start = time.process_time()
            result = render(self.args, slow=slow)
            elapsed = time.process_time() - start
            self.assertEqual(result, expected)
            return elapsed

        slow = min(measure(True) for _ in range(3))
        fast = min(measure(False) for _ in range(3))
        print(f'\n3000 files / 250 patterns: {fast:.3f}s fast, {slow:.3f}s reference ({slow / fast:.1f}x)')
        self.assertLess(fast * 2, slow)


if __name__ == '__main__':
    unittest.main()
