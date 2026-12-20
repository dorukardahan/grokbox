#!/usr/bin/env python3
"""Walk the backup paths applying (approximately) the same excludes as restic and print a JSON
manifest: files, bytes, newest_mtime. Used by the stale-computer guard and for size estimates.
Usage: manifest.py --exclude-file FILE [--venvs 0|1] [--cachedirs 0|1] [--ignore-newest DIR]...
                   [--top N] [--explain] PATH...
--excludes and --ignore-mtime are aliases for --exclude-file and --ignore-newest."""
import argparse, fnmatch, json, os, re, sys, time
from itertools import islice


_GLOB = set('*?[')


def _compile_match(expressions):
    """Match any alternative at the start, keeping large regexes bounded."""
    expressions = iter(expressions)
    matches = []
    while True:
        batch = list(islice(expressions, 256))
        if not batch:
            break
        matches.append(re.compile('|'.join(batch)).match)
    if not matches:
        return lambda value: False
    if len(matches) == 1:
        return matches[0]
    return lambda value: any(match(value) for match in matches)


def compile_excludes(pats):
    """Return a fast predicate and the ordered matcher for --explain."""
    absp = [p for p in pats if p.startswith('/')]
    namep = [p.lstrip('*/') if p.startswith('**/') else p for p in pats if not p.startswith('/')]

    def excluded_slow(path, name):
        for p in namep:
            if fnmatch.fnmatchcase(name, p):
                return p
        for p in absp:
            if fnmatch.fnmatchcase(path, p) or fnmatch.fnmatchcase(path, p.replace('/**/', '/')):
                return p
            if path.startswith(p.rstrip('/') + '/') and not any(c in p for c in '*?['):
                return p
        return None

    # Keep the original spelling for exact matches. A trailing slash on
    # /dir/ matches /dir/file via the prefix rule, but never /dir itself.
    literals = {p for p in absp if _GLOB.isdisjoint(p)}
    try:
        prefix_match = _compile_match(re.escape(p.rstrip('/') + '/') for p in literals)
        # fnmatch.translate supplies its own end anchor for each alternative.
        name_match = _compile_match(fnmatch.translate(p) for p in namep)
        globs = [p for p in absp if p not in literals]
        globs += [p.replace('/**/', '/') for p in globs if '/**/' in p]
        glob_match = _compile_match(fnmatch.translate(p) for p in globs)
    except (re.error, OverflowError, RecursionError, MemoryError):
        # A combined expression can exceed limits even when each glob works.
        return lambda path, name: bool(excluded_slow(path, name)), excluded_slow

    def excluded(path, name):
        if not name:  # A stripped **/ pattern can return an empty string.
            return bool(excluded_slow(path, name))
        return bool(path in literals or prefix_match(path) or name_match(name) or glob_match(path))

    return excluded, excluded_slow


def _expand_aliases(argv):
    # Registering both spellings with argparse breaks existing abbreviations
    # such as --excl and --ignore. Only expand exact options before "--".
    aliases = {'--excludes': '--exclude-file', '--ignore-mtime': '--ignore-newest'}
    args = list(argv)
    for i, arg in enumerate(args):
        if arg == '--':
            break
        key, sep, value = arg.partition('=')
        if key in aliases:
            args[i] = aliases[key] + sep + value
    return args


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument('--exclude-file', required=True)
    ap.add_argument('--venvs', default='0')
    ap.add_argument('--cachedirs', default='0')
    ap.add_argument('--ignore-newest', action='append', default=[],
                    help='files under these dirs do not count for newest_mtime (they change by themselves)')
    ap.add_argument('--top', type=int, default=0)
    ap.add_argument('--explain', action='store_true')
    ap.add_argument('roots', nargs='+')
    a = ap.parse_args(_expand_aliases(sys.argv[1:] if argv is None else argv))

    with open(a.exclude_file) as f:
        pats = [line.rstrip('\n') for line in f if line.strip() and not line.lstrip().startswith('#')]
    excluded, excluded_slow = compile_excludes(pats)
    ignore = [os.path.abspath(d).rstrip('/') + '/' for d in a.ignore_newest]

    tot = {'files': 0, 'bytes': 0, 'newest_mtime': 0}
    per = {}
    why = {}

    def add_why(k, path):
        try:
            s = 0
            if os.path.isdir(path) and not os.path.islink(path):
                for dp, _dn, fn in os.walk(path):
                    for f in fn:
                        try:
                            s += os.lstat(os.path.join(dp, f)).st_blocks * 512
                        except OSError:
                            pass
            else:
                s = os.lstat(path).st_blocks * 512
            why[k] = why.get(k, 0) + s
        except OSError:
            pass

    def walk(d, top):
        try:
            it = list(os.scandir(d))
        except OSError:
            return
        names = {e.name for e in it}
        if d != top and ((a.venvs == '1' and 'pyvenv.cfg' in names) or (a.cachedirs == '1' and 'CACHEDIR.TAG' in names)):
            if a.explain:
                add_why('venv (pyvenv.cfg)' if 'pyvenv.cfg' in names else 'CACHEDIR.TAG', d)
            return
        for e in it:
            p = e.path
            if excluded(p, e.name):
                if a.explain:
                    add_why(excluded_slow(p, e.name), p)
                continue
            try:
                if e.is_dir(follow_symlinks=False):
                    if os.path.ismount(p):
                        continue
                    walk(p, top)
                else:
                    st = e.stat(follow_symlinks=False)
                    tot['files'] += 1
                    tot['bytes'] += st.st_size
                    if st.st_mtime > tot['newest_mtime'] and st.st_mtime < time.time() + 3600 \
                            and not any(os.path.abspath(p).startswith(i) for i in ignore):
                        tot['newest_mtime'] = int(st.st_mtime)
                    if a.top:
                        k = '/'.join(p.split('/')[:3])
                        per[k] = per.get(k, 0) + st.st_size
            except OSError:
                pass

    for r in a.roots:
        if os.path.isdir(r):
            walk(r, r)
    out = dict(tot, roots=a.roots, at=int(time.time()))
    if a.top:
        out['top'] = dict(sorted(per.items(), key=lambda x: -x[1])[:a.top])
    if a.explain:
        out['excluded_bytes'] = dict(sorted(why.items(), key=lambda x: -x[1]))
    print(json.dumps(out, indent=1 if (a.top or a.explain) else None))


if __name__ == '__main__':
    main()
