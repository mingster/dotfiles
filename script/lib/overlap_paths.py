#!/usr/bin/env python3
"""Shared Allowed-files extraction and path overlap matching for fleet-watch, check-issue-overlap, and issue-label-gate (#3340).

CLI forms:
  overlap_paths.py meet <a> <b>
      Exit 0 when paths a and b can name the same file (exact, folder/, {a,b} braces, or globs), else 1.
  overlap_paths.py extract [--file PATH]
      Read issue/brief text from PATH or stdin and print extracted, brace-expanded Allowed files one per line.
  overlap_paths.py check [--config PATH]
      Read JSON {"mine": [...], "targets": [{"id": ..., "paths": [...]} or {"id": ..., "body": "..."}]}
      from stdin; print JSON {"overlaps": [...], "shared": [...]} and exit 1 when any non-shared overlap exists, else 0.
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import sys

DEFAULT_OVERLAP_SHARED_PATHS = (
    'locales/*/translation.json',
    '*/locales/*/translation.json',
    'changelog.d/',
    '*/changelog.d/',
)

_ALLOWED_START_RE = re.compile(
    r'^(?:#{1,6}\s*Allowed files\b|(?:\*\*Allowed files:\*\*|Allowed files:)(.*))',
    re.I,
)
_ALLOWED_STOP_RE = re.compile(r'^(?:#|(?:- )?\*\*[^*]+:\*\*|[A-Z][A-Za-z -]*: )')
_ALLOWED_VIA_NOTE_RE = re.compile(r'\(\s*via\b[^)]*\)', re.I)
_BRACE_GROUP_RE = re.compile(r'\{([^{},]+(?:,[^{},]+)+)\}')
_PATH_LIKE_RE = re.compile(r'/|\.[A-Za-z0-9]+$')


def norm_allowed_path(path):
    """Normalize an Allowed files path by trimming whitespace and leading './'."""
    norm = str(path or '').strip()
    while norm.startswith('./'):
        norm = norm[2:]
    return norm


def split_allowed_tokens(line):
    """Split an Allowed files line on whitespace and top-level commas while preserving `{a,b}` brace lists."""
    tokens, buf, depth = [], [], 0
    for ch in line:
        if ch == '{':
            depth += 1
            buf.append(ch)
        elif ch == '}' and depth > 0:
            depth -= 1
            buf.append(ch)
        elif ch.isspace() or (ch == ',' and depth == 0):
            if buf:
                tokens.append(''.join(buf))
                buf = []
        else:
            buf.append(ch)
    if buf:
        tokens.append(''.join(buf))
    return tokens


def expand_brace_path(path, limit=64):
    """Expand simple `{a,b}` brace lists in a path; leave malformed or huge expansions unchanged."""
    text = str(path or '')
    if '{' not in text:
        return [text]
    results = [text]
    while True:
        expanded = []
        changed = False
        for item in results:
            match = _BRACE_GROUP_RE.search(item)
            if not match:
                expanded.append(item)
                continue
            changed = True
            prefix, suffix = item[:match.start()], item[match.end():]
            for option in match.group(1).split(','):
                expanded.append(prefix + option.strip() + suffix)
                if len(expanded) > limit:
                    return [text]
        results = expanded
        if not changed:
            return results


def extract_allowed_paths(text):
    """Extract unique path-like entries under `## Allowed files` or `Allowed files:`, expanding `{a,b}` brace lists."""
    paths = []
    inside = False
    cleaned = re.sub(r'^```.*?^```', '', str(text or '').replace('\r\n', '\n').replace('\r', '\n'), flags=re.M | re.S)
    for line in cleaned.splitlines():
        start = _ALLOWED_START_RE.match(line)
        if start:
            inside = True
            line = start.group(1) or ''
        elif _ALLOWED_STOP_RE.match(line):
            inside = False
        if not inside:
            continue
        cleaned_line = _ALLOWED_VIA_NOTE_RE.sub('', line)
        for word in split_allowed_tokens(cleaned_line):
            raw_name = word.lstrip('-*([`"\'').rstrip('.,;:)]`"\'')
            raw_name = norm_allowed_path(raw_name)
            if not raw_name or raw_name == 'N/A':
                continue
            for name in expand_brace_path(raw_name):
                name = norm_allowed_path(name)
                if name and name != 'N/A' and _PATH_LIKE_RE.search(name):
                    paths.append(name)
    return list(dict.fromkeys(paths))


def seg_globs_meet(p, q):
    """True when some segment string matches both single-segment globs p and q (`*` and `?`)."""
    if p == q:
        return True
    if '*' not in p and '?' not in p and '*' not in q and '?' not in q:
        return False
    m, n = len(p), len(q)
    memo = {}

    def dp(i, j):
        key = (i, j)
        if key in memo:
            return memo[key]
        if i == m and j == n:
            res = True
        elif i < m and p[i] == '*':
            res = dp(i + 1, j) or (j < n and (dp(i, j + 1) or dp(i + 1, j + 1)))
        elif j < n and q[j] == '*':
            res = dp(i, j + 1) or (i < m and (dp(i + 1, j) or dp(i + 1, j + 1)))
        elif i < m and j < n and (p[i] == q[j] or p[i] == '?' or q[j] == '?'):
            res = dp(i + 1, j + 1)
        else:
            res = False
        memo[key] = res
        return res

    return dp(0, 0)


def path_to_segments(path):
    """Split a normalized path into segment tokens, mapping trailing `/` or `/*` to `**`."""
    norm = norm_allowed_path(path)
    if not norm:
        return []
    is_dir = norm.endswith('/')
    segs = [s for s in norm.rstrip('/').split('/') if s]
    if is_dir:
        segs.append('**')
    elif segs and segs[-1] == '*':
        segs[-1] = '**'
    return segs


def single_paths_meet(one, other):
    """True when two brace-free path patterns can name the same file."""
    segs_a = path_to_segments(one)
    segs_b = path_to_segments(other)
    if not segs_a or not segs_b:
        return False
    if segs_a == segs_b:
        return True
    m, n = len(segs_a), len(segs_b)
    memo = {}

    def dp(i, j):
        key = (i, j)
        if key in memo:
            return memo[key]
        if i == m and j == n:
            res = True
        elif i < m and segs_a[i] == '**':
            res = dp(i + 1, j) or (j < n and (dp(i, j + 1) or dp(i + 1, j + 1)))
        elif j < n and segs_b[j] == '**':
            res = dp(i, j + 1) or (i < m and (dp(i + 1, j) or dp(i + 1, j + 1)))
        elif i < m and j < n and seg_globs_meet(segs_a[i], segs_b[j]):
            res = dp(i + 1, j + 1)
        else:
            res = False
        memo[key] = res
        return res

    return dp(0, 0)


def paths_meet(one, other):
    """True when two allowed file entries (exact paths, `dir/`, `{a,b}`, or globs) can name the same file (#3327, #3340)."""
    if not one or not other:
        return False
    expanded_one = expand_brace_path(str(one))
    expanded_other = expand_brace_path(str(other))
    return any(single_paths_meet(a, b) for a in expanded_one for b in expanded_other)


def load_shared_paths(config=None, config_path=None):
    """Return default shared append-only globs plus any valid overlap_shared_paths from config or config_path."""
    globs = list(DEFAULT_OVERLAP_SHARED_PATHS)
    cfg = config if isinstance(config, dict) else None
    if cfg is None and config_path and os.path.isfile(config_path):
        try:
            with open(config_path, encoding='utf-8') as fh:
                parsed = json.load(fh)
            if isinstance(parsed, dict):
                cfg = parsed
        except (OSError, ValueError):
            cfg = None
    configured = cfg.get('overlap_shared_paths') if isinstance(cfg, dict) else None
    if isinstance(configured, list):
        globs.extend(str(g) for g in configured if isinstance(g, str) and g.strip())
    return globs


def is_shared_path(path, config=None, shared_globs=None):
    """True when ``path`` matches a shared append-only glob (locales, changelog.d/, or overlap_shared_paths)."""
    norm = norm_allowed_path(path)
    if not norm:
        return False
    globs = list(shared_globs) if shared_globs is not None else load_shared_paths(config=config)
    expanded = expand_brace_path(norm)
    for candidate in expanded:
        c_norm = norm_allowed_path(candidate)
        matched = False
        for raw_glob in globs:
            glob = norm_allowed_path(raw_glob)
            if not glob:
                continue
            if fnmatch.fnmatchcase(c_norm, glob):
                matched = True
                break
            if glob.endswith('/') and c_norm.endswith('/*') and fnmatch.fnmatchcase(c_norm[:-1], glob):
                matched = True
                break
        if not matched:
            return False
    return bool(expanded)


def _expand_entries(entries):
    out = []
    for item in entries or ():
        if not item:
            continue
        for expanded in expand_brace_path(str(item)):
            norm = norm_allowed_path(expanded)
            if norm:
                out.append(norm)
    return list(dict.fromkeys(out))


def find_overlaps(mine, theirs, config=None, shared_globs=None):
    """Compare mine vs theirs paths, returning (overlaps, shared_ignored).

    overlaps is a list of (a, b) pairs (at most one per entry in mine);
    shared_ignored is a list of shared paths encountered on matching pairs.
    """
    globs = list(shared_globs) if shared_globs is not None else load_shared_paths(config=config)
    mine_exp = _expand_entries(mine)
    theirs_exp = _expand_entries(theirs)
    overlaps = []
    shared_ignored = []
    for a in mine_exp:
        if '<issue>' in a:
            continue
        for b in theirs_exp:
            if '<issue>' in b:
                continue
            if single_paths_meet(a, b):
                if is_shared_path(a, shared_globs=globs):
                    if a not in shared_ignored:
                        shared_ignored.append(a)
                    continue
                if is_shared_path(b, shared_globs=globs):
                    if b not in shared_ignored:
                        shared_ignored.append(b)
                    continue
                overlaps.append((a, b))
                break
    return overlaps, shared_ignored


def paths_overlap_ignoring_shared(mine, theirs, config=None, shared_globs=None):
    """True when any non-placeholder, non-shared allowed file entry overlaps across two lists."""
    overlaps, _shared = find_overlaps(mine, theirs, config=config, shared_globs=shared_globs)
    return bool(overlaps)


def _cmd_meet(args):
    return 0 if paths_meet(args.a, args.b) else 1


def _cmd_extract(args):
    if args.file:
        with open(args.file, encoding='utf-8') as fh:
            text = fh.read()
    else:
        text = sys.stdin.read()
    for path in extract_allowed_paths(text):
        print(path)
    return 0


def _cmd_check(args):
    payload = json.loads(sys.stdin.read() or '{}')
    mine = payload.get('mine')
    if mine is None and 'mine_body' in payload:
        mine = extract_allowed_paths(payload.get('mine_body') or '')
    globs = load_shared_paths(config=payload.get('config'), config_path=args.config or None)
    all_overlaps = []
    all_shared = []
    for target in payload.get('targets') or []:
        if not isinstance(target, dict):
            continue
        tid = target.get('id')
        theirs = target.get('paths')
        if theirs is None:
            theirs = extract_allowed_paths(target.get('body') or '')
        overlaps, shared_ignored = find_overlaps(mine or [], theirs or [], shared_globs=globs)
        for path in shared_ignored:
            all_shared.append({'id': tid, 'path': path})
        for a, b in overlaps:
            all_overlaps.append({'id': tid, 'mine': a, 'theirs': b})
    print(json.dumps({'overlaps': all_overlaps, 'shared': all_shared}))
    return 1 if all_overlaps else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description='Shared Allowed-files path extraction and overlap matcher.')
    sub = parser.add_subparsers(dest='cmd', required=True)

    p_meet = sub.add_parser('meet', help='Exit 0 if path a and path b can name the same file, else 1.')
    p_meet.add_argument('a')
    p_meet.add_argument('b')
    p_meet.set_defaults(func=_cmd_meet)

    p_ext = sub.add_parser('extract', help='Extract Allowed files paths from stdin or --file.')
    p_ext.add_argument('--file', default='')
    p_ext.set_defaults(func=_cmd_extract)

    p_chk = sub.add_parser('check', help='Check mine against target path lists from JSON on stdin.')
    p_chk.add_argument('--config', default='')
    p_chk.set_defaults(func=_cmd_check)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == '__main__':
    sys.exit(main())
