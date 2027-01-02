#!/usr/bin/env python3
"""Deterministic backlog regrouping analyzer using pstack techniques (#3677).

Read-only CLI that scans open `needs-triage` / `ready-for-agent` issues, builds a
hot-file collision graph, classifies risk lanes (owner-gated, money-path, standard)
and platforms (web, ios, android, ops), discovers missing unit/contract tests in
`--repo-root` via real-code co-located + `git grep` blast-radius lookup, emits
`MERGE` / `SPLIT` / `PREFILL` buckets, and prints a `verify-this` Baseline vs
Treatment scorecard.

Usage:
  issue-regroup.py (--repo <owner/name> | --input <issues.json>) --repo-root <dir>
                   [--baseline <before.json>] [--json]
"""
from __future__ import annotations

import argparse
import fnmatch
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
LIB_DIR = SCRIPT_DIR / 'lib'
OVERLAP_PATHS_FILE = LIB_DIR / 'overlap_paths.py'
PROTECTED_PATHS_FILE = LIB_DIR / 'protected-paths.sh'
MONEY_PATHS_FILE = LIB_DIR / 'money-paths.sh'

MAX_MERGE_NON_TEST_FILES = 6
MAX_SINGLE_ISSUE_NON_TEST_FILES = 8
ACTIVE_STATE_LABELS = frozenset({'needs-triage', 'ready-for-agent'})
EXCLUDED_STATE_LABELS = frozenset({'status:進行中', 'tracking'})

_FENCE_RE = re.compile(r'^\s*```')
_ALLOWED_START_RE = re.compile(
    r'^(?:#{1,6}\s*Allowed files\b|(?:\*\*Allowed files:\*\*|Allowed files:)(.*))',
    re.I,
)
_ALLOWED_STOP_RE = re.compile(r'^(?:#|(?:- )?\*\*[^*]+:\*\*|[A-Z][A-Za-z -]*: )')
_TESTS_LINE_RE = re.compile(r'^\s*(?:[-*]\s+)?(?:\*\*)?Tests:(?:\*\*)?\s*(.*)$', re.I)
_VAGUE_TEST_PHRASES_RE = re.compile(
    r'\b(?:matching\s+(?:unit|integration|contract)?\s*tests?|relevant\s+tests?|'
    r'corresponding\s+tests?|existing\s+tests?|unit\s+tests?\s+for\b|'
    r'appropriate\s+tests?|tbd|todo)\b',
    re.I,
)
_CHANGELOG_RE = re.compile(r'(?:^|/)changelog\.d/|(^|/)CHANGELOG\.md$')
_TEST_PATH_RE = re.compile(
    r'(?:^|/)(?:tests?|__tests__|e2e|ux-invariants)(?:/|$)|'
    r'\.(?:test|spec)\.[^/]+$|'
    r'(?:_test|_spec)\.[^/]+$|'
    r'(?:Tests\.swift|Test\.kt|Test\.swift)$|'
    r'(?:^|/)test_[^/]+\.py$'
)
_LOCALE_PATH_RE = re.compile(
    r'(?:^|/)locales(?:/|$)|'
    r'(?:^|/)(?:translation|marketing|mobile|customer)\.json$|'
    r'(?:^|/)staff/[^/]+\.json$|'
    r'\.xcstrings$|'
    r'(?:^|/)strings[^/]*\.xml$'
)
_APP_UI_SWIFT_KT_RE = re.compile(
    r'(?:Screen|Component|View)|(?:^|[^A-Za-z])(?:screen|component|view|ui)s?(?:[^a-z]|$)'
)
_GENERIC_STEMS = frozenset({
    'index', 'page', 'layout', 'route', 'loading', 'error', 'not-found',
    'types', 'utils', 'helpers', 'constants', 'config', 'mod', '__init__', 'main',
})
_CASE_FUNC_RE = re.compile(
    r'^(?:owner_only_path|protected_path)\(\)\s*\{(.*?)^\}',
    re.M | re.S,
)
_CASE_PATTERN_RE = re.compile(r'^\s*([^\s#)\n][^)\n]*)\)\s*return\s+0\b', re.M)
_MONEY_PATTERN_RE = re.compile(r"^REVIEW_MODEL_MONEY='([^']+)'", re.M)
_MONEY_IGNORE_RE = re.compile(r"^SECOPS_MONEY_IGNORE='([^']+)'", re.M)
_PRIORITY_ORDER = {'P0': 0, 'P1': 1, 'P2': 2, 'P3': 3}
_SKIP_WALK_DIRS = frozenset({
    '.git', 'node_modules', '.next', 'dist', 'build', '.venv', '__pycache__',
    '.turbo', '.gradle', 'DerivedData', 'Pods', 'vendor',
})


def _load_overlap_paths():
    if not OVERLAP_PATHS_FILE.is_file():
        raise RuntimeError(f'missing required library: {OVERLAP_PATHS_FILE}')
    spec = importlib.util.spec_from_file_location('_overlap_paths', str(OVERLAP_PATHS_FILE))
    if spec is None or spec.loader is None:
        raise RuntimeError(f'cannot load library: {OVERLAP_PATHS_FILE}')
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def load_protected_globs(path: Path = PROTECTED_PATHS_FILE) -> tuple[str, ...]:
    """Read owner_only_path and protected_path glob patterns from script/lib/protected-paths.sh."""
    try:
        text = path.read_text(encoding='utf-8')
    except OSError as exc:
        raise RuntimeError(f'cannot read protected-paths definition {path}: {exc}') from exc
    globs: list[str] = []
    for func_match in _CASE_FUNC_RE.finditer(text):
        body = func_match.group(1)
        for pat_match in _CASE_PATTERN_RE.finditer(body):
            for raw in pat_match.group(1).split('|'):
                pat = raw.strip()
                if not pat:
                    continue
                if any(ch.isspace() for ch in pat):
                    raise RuntimeError(f'malformed protected-path glob {pat!r} parsed from {path}')
                if pat not in globs:
                    globs.append(pat)
    if not globs:
        raise RuntimeError(f'no protected-path patterns parsed from {path}')
    return tuple(globs)


def load_money_patterns(path: Path = MONEY_PATHS_FILE) -> tuple[re.Pattern[str], re.Pattern[str]]:
    """Read REVIEW_MODEL_MONEY and SECOPS_MONEY_IGNORE regexes from script/lib/money-paths.sh."""
    try:
        text = path.read_text(encoding='utf-8')
    except OSError as exc:
        raise RuntimeError(f'cannot read money-paths definition {path}: {exc}') from exc
    m_money = _MONEY_PATTERN_RE.search(text)
    m_ignore = _MONEY_IGNORE_RE.search(text)
    if not m_money or not m_ignore:
        raise RuntimeError(f'missing REVIEW_MODEL_MONEY or SECOPS_MONEY_IGNORE in {path}')
    try:
        return re.compile(m_money.group(1), re.I), re.compile(m_ignore.group(1), re.I)
    except re.error as exc:
        raise RuntimeError(f'invalid regex in {path}: {exc}') from exc


def is_changelog_path(path: str) -> bool:
    return bool(_CHANGELOG_RE.search(path))


def is_test_path(path: str) -> bool:
    return bool(_TEST_PATH_RE.search(path))


def is_locale_path(path: str) -> bool:
    return bool(_LOCALE_PATH_RE.search(path))


def is_app_ui_path(path: str) -> bool:
    if is_test_path(path):
        return False
    if path.endswith('.tsx'):
        return True
    if path.endswith(('.swift', '.kt')) and _APP_UI_SWIFT_KT_RE.search(path):
        return True
    if not re.search(r'\.[A-Za-z0-9]+$', path) and '/api/' not in f'/{path}/':
        if re.search(r'(?:^|/)(?:web/src/app|components)(?:/|$)', path):
            return True
    return False


def is_protected_path(path: str, protected_globs: tuple[str, ...]) -> bool:
    return any(fnmatch.fnmatchcase(path, pat) for pat in protected_globs)


def is_money_path(path: str, money_re: re.Pattern[str], money_ignore_re: re.Pattern[str]) -> bool:
    return bool(money_re.search(path)) and not bool(money_ignore_re.search(path))


def classify_file_risk(
    path: str,
    protected_globs: tuple[str, ...],
    money_re: re.Pattern[str],
    money_ignore_re: re.Pattern[str],
) -> str:
    if is_protected_path(path, protected_globs):
        return 'owner-gated'
    if is_money_path(path, money_re, money_ignore_re):
        return 'money-path'
    return 'standard'


def classify_file_platform(path: str) -> str | None:
    low = path.lower()
    if (
        re.search(r'(?:^|/)ios(?:/|$)', low)
        or low.endswith(('.swift', '.xcstrings', '.plist', '.storyboard', '.xib'))
    ):
        return 'ios'
    if (
        re.search(r'(?:^|/)android(?:/|$)', low)
        or low.endswith(('.kt', '.kts', '.java', '.gradle'))
        or bool(re.search(r'(?:^|/)res/values[^/]*/strings[^/]*\.xml$', low))
    ):
        return 'android'
    if (
        re.search(r'(?:^|/)web(?:/|$)', low)
        or re.search(r'(?:^|/)locales(?:/|$)', low)
        or low.endswith(('.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs', '.css', '.scss', '.html', '.prisma'))
    ):
        return 'web'
    if (
        re.search(
            r'(?:^|/)(?:script|scripts|bin|templates|\.github|\.claude|\.agents|docker|infra|terraform|deploy)(?:/|$)',
            low,
        )
        or low.endswith(('.sh', '.py', '.yml', '.yaml', '.toml'))
        or os.path.basename(path) in {'Dockerfile', 'Makefile'}
    ):
        return 'ops'
    return None


def _non_fenced_lines(text: str) -> list[str]:
    out: list[str] = []
    in_fence = False
    for raw in str(text or '').replace('\r\n', '\n').replace('\r', '\n').splitlines():
        if _FENCE_RE.match(raw):
            in_fence = not in_fence
            continue
        if not in_fence:
            out.append(raw)
    return out


def _extract_allowed_section_lines(body: str) -> list[str]:
    lines: list[str] = []
    inside = False
    for line in _non_fenced_lines(body):
        start = _ALLOWED_START_RE.match(line)
        if start:
            inside = True
            tail = (start.group(1) or '').strip()
            if tail:
                lines.append(tail)
            continue
        if inside and _ALLOWED_STOP_RE.match(line):
            inside = False
            continue
        if inside and line.strip():
            lines.append(line.strip())
    return lines


def detect_vague_placeholders(body: str, allowed_paths: list[str]) -> list[str]:
    """Detect vague test placeholders (prose phrases or bare test directories/globs)."""
    found: list[str] = []
    for line in _extract_allowed_section_lines(body):
        cleaned = line.replace('`', ' ')
        m = _VAGUE_TEST_PHRASES_RE.search(cleaned)
        if m:
            found.append(f'Allowed files vague test placeholder: "{m.group(0)}"')
    for line in _non_fenced_lines(body):
        tm = _TESTS_LINE_RE.match(line)
        if not tm:
            continue
        val = tm.group(1).strip().strip('`*_')
        if not val:
            found.append('Tests: line is empty')
        elif _VAGUE_TEST_PHRASES_RE.search(val):
            found.append(f'Tests: vague placeholder "{val}"')
        elif val.endswith('/') or '*' in val:
            found.append(f'Tests: bare folder/glob "{val}"')
    for entry in allowed_paths:
        is_folder_or_glob = entry.endswith('/') or '*' in entry
        if is_folder_or_glob and is_test_path(entry):
            found.append(f'Allowed files bare test folder/glob: "{entry}"')
    return sorted(dict.fromkeys(found))


def _has_real_header(joined: str, label: str, *, allow_na: bool = False) -> bool:
    pat = re.compile(rf'^(?:[-*]\s+)?(?:\*\*)?{re.escape(label)}(?:\*\*)?\s*(.*?)\s*$', re.M | re.I)
    bad = {'', 'tbd', 'todo', 'to-do', 'pending', 'none', '?'}
    if not allow_na:
        bad.update({'n/a', 'na'})
    for m in pat.finditer(joined):
        val = m.group(1).strip().strip('`*_').lower()
        if val not in bad:
            return True
    return False


def detect_missing_headers(
    body: str,
    allowed_paths: list[str],
    non_test_files: list[str],
    locale_files: list[str],
    platforms: list[str],
) -> list[str]:
    """Check essential brief-lint headers/sections without mutating or executing external tools."""
    lines = _non_fenced_lines(body)
    joined = '\n'.join(lines)
    missing: list[str] = []

    if not allowed_paths:
        missing.append('Allowed files')
    if not re.search(r'^(?:##\s+Acceptance\b|\*\*Acceptance[^*]*:\*\*)', joined, re.M | re.I):
        missing.append('## Acceptance')
    if not re.search(r'^(?:##\s+Out of scope\b|\*\*Out of scope:\*\*|Out of scope:)', joined, re.M | re.I):
        missing.append('## Out of scope')
    if not re.search(r'^(?:##\s+Verify\b|\*\*Verify:\*\*|Verify:)', joined, re.M | re.I):
        missing.append('## Verify')
    if not _has_real_header(joined, 'Cause:'):
        missing.append('Cause:')
    if not _has_real_header(joined, 'Evidence:'):
        missing.append('Evidence:')
    if not _has_real_header(joined, 'Grill approved:'):
        missing.append('Grill approved:')
    if non_test_files and not _has_real_header(joined, 'Tests:'):
        missing.append('Tests:')

    has_app_ui = any(is_app_ui_path(p) for p in non_test_files)
    has_store_admin = any(
        re.search(r'(?:^|/)web/src/(?:app|actions)/storeAdmin(?:/|$)', p) for p in non_test_files
    )
    if has_app_ui and not (
        _has_real_header(joined, 'UX reviewed:')
        or re.search(r'^(?:[-*]\s+)?(?:\*\*)?UI-MOCKUP:\s*PASS\b', joined, re.M | re.I)
    ):
        missing.append('UX reviewed:')
    if locale_files and not _has_real_header(joined, 'Sales reviewed:'):
        missing.append('Sales reviewed:')
    if (has_app_ui or has_store_admin) and not _has_real_header(joined, 'Mobile parity:', allow_na=True):
        missing.append('Mobile parity:')
    if 'ios' in platforms and not re.search(
        r'^(?:[-*]\s+)?(?:\*\*)?Simulator:(?:\*\*)?\s*(?:yes|no)\b', joined, re.M | re.I
    ):
        missing.append('Simulator:')

    return missing


def _co_located_candidates(rel_path: str, repo_root: Path) -> list[str]:
    """Return existing co-located or sibling-tests-dir test files for rel_path."""
    p = Path(rel_path)
    parent = p.parent
    stem = p.stem
    suffix = p.suffix.lower()
    snake_stem = stem.replace('-', '_')
    candidates: list[Path] = []

    if suffix in {'.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs'}:
        exts = ['.test.ts', '.test.tsx', '.spec.ts', '.spec.tsx', '.test.js', '.spec.js']
        for ext in exts:
            candidates.append(parent / f'{stem}{ext}')
            candidates.append(parent / '__tests__' / f'{stem}{ext}')
            candidates.append(parent / 'tests' / f'{stem}{ext}')
    elif suffix == '.py':
        for name in (f'test_{snake_stem}.py', f'{stem}.test.py', f'{stem}_test.py'):
            candidates.append(parent / name)
            candidates.append(parent / 'tests' / name)
            if parent.name == 'lib':
                candidates.append(parent.parent / 'tests' / name)
    elif suffix == '.sh':
        for name in (f'{stem}.test.sh', f'test_{snake_stem}.py', f'{stem}.test.py'):
            candidates.append(parent / name)
            candidates.append(parent / 'tests' / name)
            if parent.name == 'lib':
                candidates.append(parent.parent / 'tests' / name)
    elif suffix == '.swift':
        candidates.append(parent / f'{stem}Tests.swift')
        candidates.append(parent / f'{stem}Test.swift')
    elif suffix == '.kt':
        candidates.append(parent / f'{stem}Test.kt')

    hits: list[str] = []
    for cand in candidates:
        full = repo_root / cand
        if full.is_file():
            norm = cand.as_posix().lstrip('./')
            if norm not in hits:
                hits.append(norm)
    return hits


def _grep_needles(rel_path: str) -> list[str]:
    """Build specific search needles that identify imports/references to rel_path in tests."""
    p = Path(rel_path)
    stem = p.stem
    suffix = p.suffix.lower()
    needles: list[str] = []

    if suffix in {'.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs'}:
        no_ext = rel_path[: -len(suffix)]
        # Strip leading web/src/ or src/ for alias imports (@/...)
        alias = re.sub(r'^(?:web/)?src/', '@/', no_ext)
        if alias != no_ext:
            needles.append(alias)
        parts = Path(no_ext).parts
        if len(parts) >= 2:
            needles.append('/'.join(parts[-2:]))
        if stem.lower() not in _GENERIC_STEMS and len(stem) >= 4:
            needles.append(f'/{stem}')
    elif suffix in {'.py', '.sh'}:
        needles.append(p.name)
        if suffix == '.py' and stem.lower() not in _GENERIC_STEMS and len(stem) >= 4:
            needles.append(stem.replace('-', '_'))
    elif suffix in {'.swift', '.kt'}:
        if stem.lower() not in _GENERIC_STEMS and len(stem) >= 4:
            needles.append(stem)

    return list(dict.fromkeys(needles))


def _line_references_needle(line: str, needle: str, suffix: str) -> bool:
    if needle not in line:
        return False
    if needle.startswith(('@/', '/')) or '/' in needle or needle.endswith(('.py', '.sh')):
        pat = re.compile(r'(?:^|[\s\'"`(/=.])' + re.escape(needle) + r'(?:$|[\s\'"`/),;:.])')
        return bool(pat.search(line))
    if suffix in {'.py', '.swift', '.kt'}:
        pat = re.compile(r'(?<![A-Za-z0-9_])' + re.escape(needle) + r'(?![A-Za-z0-9_])')
        return bool(pat.search(line))
    return True


def _is_git_repo(repo_root: Path) -> bool:
    try:
        proc = subprocess.run(
            ['git', '-C', str(repo_root), 'rev-parse', '--is-inside-work-tree'],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        return proc.returncode == 0 and proc.stdout.strip() == 'true'
    except (OSError, subprocess.TimeoutExpired):
        return False


def _git_grep_test_matches(rel_path: str, needles: list[str], repo_root: Path) -> list[str]:
    if not needles:
        return []
    suffix = Path(rel_path).suffix.lower()
    cmd = ['git', '-C', str(repo_root), 'grep', '--untracked', '-n', '-F']
    for needle in needles:
        cmd.extend(['-e', needle])
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f'issue-regroup: warning: git grep failed for {rel_path}: {exc}', file=sys.stderr)
        return []
    if proc.returncode not in (0, 1):
        print(
            f'issue-regroup: warning: git grep exited {proc.returncode} for {rel_path}: {proc.stderr.strip()}',
            file=sys.stderr,
        )
        return []
    hits: list[str] = []
    for raw in proc.stdout.splitlines():
        parts = raw.split(':', 2)
        if len(parts) < 3:
            continue
        cand, _lineno, line = parts
        cand = cand.lstrip('./')
        if cand == rel_path or not is_test_path(cand):
            continue
        if any(_line_references_needle(line, n, suffix) for n in needles):
            if cand not in hits:
                hits.append(cand)
    return hits


def _walk_grep_test_matches(rel_path: str, needles: list[str], repo_root: Path) -> list[str]:
    if not needles:
        return []
    suffix = Path(rel_path).suffix.lower()
    hits: list[str] = []
    for root, dirs, files in os.walk(repo_root):
        dirs[:] = [d for d in sorted(dirs) if d not in _SKIP_WALK_DIRS]
        for fname in sorted(files):
            full = Path(root) / fname
            cand = full.relative_to(repo_root).as_posix()
            if cand == rel_path or not is_test_path(cand):
                continue
            try:
                content = full.read_text(encoding='utf-8', errors='replace')
            except OSError:
                continue
            for line in content.splitlines():
                if any(_line_references_needle(line, n, suffix) for n in needles):
                    hits.append(cand)
                    break
    return hits


def _is_covered_by_concrete_allowed(test_file: str, allowed_paths: list[str], op_mod: Any) -> bool:
    for entry in allowed_paths:
        # Bare folders/globs are flagged as vague placeholders, so they do not satisfy concrete test coverage.
        if entry.endswith('/') or '*' in entry:
            continue
        if op_mod.paths_meet(entry, test_file):
            return True
    return False


def discover_missing_tests(
    non_test_files: list[str],
    allowed_paths: list[str],
    repo_root: Path,
    op_mod: Any,
    use_git_grep: bool,
) -> list[dict[str, str]]:
    """Run real-code blast-radius test discovery (co-located + git grep) in repo_root."""
    seen: dict[str, dict[str, str]] = {}
    for src in sorted(non_test_files):
        if is_locale_path(src) or src.endswith('/') or '*' in src:
            continue
        for hit in _co_located_candidates(src, repo_root):
            if _is_covered_by_concrete_allowed(hit, allowed_paths, op_mod):
                continue
            seen.setdefault(hit, {'test_file': hit, 'triggered_by': src, 'method': 'co-located'})
        needles = _grep_needles(src)
        grep_hits = (
            _git_grep_test_matches(src, needles, repo_root)
            if use_git_grep
            else _walk_grep_test_matches(src, needles, repo_root)
        )
        for hit in grep_hits:
            if _is_covered_by_concrete_allowed(hit, allowed_paths, op_mod):
                continue
            seen.setdefault(hit, {'test_file': hit, 'triggered_by': src, 'method': 'git-grep'})
    return sorted(seen.values(), key=lambda item: (item['test_file'], item['triggered_by']))


def _extract_labels(issue: dict[str, Any]) -> list[str]:
    raw = issue.get('labels')
    if not isinstance(raw, list):
        return []
    out: list[str] = []
    for item in raw:
        if isinstance(item, str) and item.strip():
            out.append(item.strip())
        elif isinstance(item, dict) and isinstance(item.get('name'), str) and item['name'].strip():
            out.append(item['name'].strip())
    return sorted(dict.fromkeys(out))


def _issue_priority(labels: list[str], body: str) -> str:
    for prio in ('P0', 'P1', 'P2', 'P3'):
        if prio in labels:
            return prio
    m = re.search(r'^(?:[-*]\s+)?(?:\*\*)?(?:Severity|Priority):(?:\*\*)?\s*(P[0-3])\b', body or '', re.M | re.I)
    return m.group(1).upper() if m else 'P2'


def _should_include_issue(issue: dict[str, Any], labels: list[str]) -> bool:
    state = str(issue.get('state') or 'OPEN').strip().upper()
    if state not in {'OPEN', ''}:
        return False
    label_set = set(labels)
    if label_set & EXCLUDED_STATE_LABELS:
        return False
    return bool(label_set & ACTIVE_STATE_LABELS)


def analyze_issues(
    raw_issues: list[dict[str, Any]],
    repo_root: Path,
    op_mod: Any,
    protected_globs: tuple[str, ...],
    money_re: re.Pattern[str],
    money_ignore_re: re.Pattern[str],
) -> tuple[list[dict[str, Any]], int]:
    """Analyze open needs-triage / ready-for-agent issues."""
    use_git_grep = _is_git_repo(repo_root)
    shared_globs = op_mod.load_shared_paths()
    analyses: list[dict[str, Any]] = []
    skipped = 0

    for item in raw_issues:
        num = item.get('number') if isinstance(item, dict) else None
        if not isinstance(item, dict) or not isinstance(num, int) or isinstance(num, bool):
            raise ValueError('each issue entry must be an object with an integer "number"')
        labels = _extract_labels(item)
        if not _should_include_issue(item, labels):
            skipped += 1
            continue
        body = str(item.get('body') or '')
        title = str(item.get('title') or '')
        allowed_raw = op_mod.extract_allowed_paths(body)

        non_test: list[str] = []
        test_files: list[str] = []
        changelog_files: list[str] = []
        locale_files: list[str] = []

        for path in allowed_raw:
            if is_changelog_path(path):
                changelog_files.append(path)
            elif is_test_path(path):
                test_files.append(path)
            else:
                non_test.append(path)
                if is_locale_path(path):
                    locale_files.append(path)

        file_risks: dict[str, str] = {}
        file_platforms: dict[str, str] = {}
        risk_lanes_set: set[str] = set()
        platforms_set: set[str] = set()

        for path in non_test:
            risk = classify_file_risk(path, protected_globs, money_re, money_ignore_re)
            file_risks[path] = risk
            risk_lanes_set.add(risk)
            plat = classify_file_platform(path)
            if plat is not None:
                file_platforms[path] = plat
                platforms_set.add(plat)

        non_fenced_body = '\n'.join(_non_fenced_lines(body))
        if re.search(r'^\s*Secops:\s*required\b', non_fenced_body, re.M | re.I):
            for path, risk in list(file_risks.items()):
                if risk == 'standard' and not is_locale_path(path):
                    file_risks[path] = 'money-path'
            risk_lanes_set = set(file_risks.values()) | {'money-path'}

        if non_test and not platforms_set:
            platforms_set.add('ops')
            for path in non_test:
                file_platforms.setdefault(path, 'ops')

        risk_lanes = sorted(risk_lanes_set)
        platforms = sorted(platforms_set)
        vague = detect_vague_placeholders(body, allowed_raw)
        missing_tests = discover_missing_tests(non_test, allowed_raw, repo_root, op_mod, use_git_grep)
        missing_headers = detect_missing_headers(body, allowed_raw, non_test, locale_files, platforms)
        core_non_locale = sorted(
            p for p in non_test
            if not is_locale_path(p)
            and not p.endswith('/')
            and '*' not in p
            and not op_mod.is_shared_path(p, shared_globs=shared_globs)
        )

        analyses.append({
            'number': item['number'],
            'title': title,
            'labels': labels,
            'priority': _issue_priority(labels, body),
            'allowed_files': allowed_raw,
            'non_test_files': sorted(non_test),
            'core_non_locale_files': core_non_locale,
            'locale_files': sorted(locale_files),
            'test_files': sorted(test_files),
            'changelog_files': sorted(changelog_files),
            'non_test_count': len(non_test),
            'risk_lanes': risk_lanes,
            'platforms': platforms,
            'file_risks': file_risks,
            'file_platforms': file_platforms,
            'vague_placeholders': vague,
            'missing_tests': missing_tests,
            'missing_headers': missing_headers,
        })

    analyses.sort(key=lambda row: row['number'])
    return analyses, skipped


def build_hot_files(analyses: list[dict[str, Any]], op_mod: Any) -> tuple[list[dict[str, Any]], set[tuple[int, int]]]:
    """Build hot-file collision list (files touched by 2+ open issues) and colliding issue pairs."""
    shared_globs = op_mod.load_shared_paths()
    file_to_issues: dict[str, set[int]] = {}
    colliding_pairs: set[tuple[int, int]] = set()

    for idx, a in enumerate(analyses):
        a_files = [p for p in a['non_test_files'] if not op_mod.is_shared_path(p, shared_globs=shared_globs)]
        for f in a_files:
            file_to_issues.setdefault(f, set()).add(a['number'])
        for b in analyses[idx + 1 :]:
            b_files = [p for p in b['non_test_files'] if not op_mod.is_shared_path(p, shared_globs=shared_globs)]
            overlaps, _shared = op_mod.find_overlaps(a_files, b_files, shared_globs=shared_globs)
            if overlaps:
                pair = (min(a['number'], b['number']), max(a['number'], b['number']))
                colliding_pairs.add(pair)
                for fa, fb in overlaps:
                    key = fa if len(fa) >= len(fb) else fb
                    file_to_issues.setdefault(key, set()).update(pair)

    hot_files = [
        {
            'file': path,
            'issues': sorted(nums),
            'count': len(nums),
            'is_locale': is_locale_path(path),
        }
        for path, nums in file_to_issues.items()
        if len(nums) >= 2
    ]
    hot_files.sort(key=lambda entry: (-entry['count'], entry['file']))
    return hot_files, colliding_pairs


def build_split_candidates(analyses: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Identify issues mixing risk lanes, mixing platforms, or exceeding 8 non-test files."""
    splits: list[dict[str, Any]] = []
    for item in analyses:
        reasons: list[str] = []
        if len(item['risk_lanes']) > 1:
            lane_desc = ', '.join(item['risk_lanes'])
            if 'money-path' in item['risk_lanes'] and item['locale_files']:
                lane_desc += ' (includes ui-copy)'
            reasons.append(f'mixed risk lanes: {lane_desc}')
        if len(item['platforms']) > 1:
            reasons.append(f'mixed platforms: {", ".join(item["platforms"])}')
        if item['non_test_count'] > MAX_SINGLE_ISSUE_NON_TEST_FILES:
            reasons.append(
                f'oversized: {item["non_test_count"]} non-test files (limit {MAX_SINGLE_ISSUE_NON_TEST_FILES})'
            )
        if not reasons:
            continue

        # Propose deterministic slice groupings by (risk_lane, platform) chunked to <= 6 files.
        buckets: dict[tuple[str, str], list[str]] = {}
        for f in item['non_test_files']:
            key = (item['file_risks'].get(f, 'standard'), item['file_platforms'].get(f, 'ops'))
            buckets.setdefault(key, []).append(f)
        suggested_slices: list[dict[str, Any]] = []
        for (lane, plat), files in sorted(buckets.items()):
            for start in range(0, len(files), MAX_MERGE_NON_TEST_FILES):
                chunk = files[start : start + MAX_MERGE_NON_TEST_FILES]
                suggested_slices.append({
                    'risk_lane': lane,
                    'platform': plat,
                    'files': chunk,
                    'file_count': len(chunk),
                })

        splits.append({
            'issue': item['number'],
            'title': item['title'],
            'reasons': reasons,
            'risk_lanes': item['risk_lanes'],
            'platforms': item['platforms'],
            'non_test_count': item['non_test_count'],
            'suggested_slices': suggested_slices,
        })
    return splits


def _shared_core_files(a: dict[str, Any], b: dict[str, Any], op_mod: Any, shared_globs: list[str]) -> list[str]:
    """Return overlapping non-locale, non-test, non-shared core files between issues a and b."""
    overlaps, _shared = op_mod.find_overlaps(
        a['core_non_locale_files'], b['core_non_locale_files'], shared_globs=shared_globs
    )
    shared = []
    for fa, fb in overlaps:
        if is_locale_path(fa) or is_locale_path(fb):
            continue
        shared.append(fa if len(fa) >= len(fb) else fb)
    return sorted(dict.fromkeys(shared))


def build_merge_candidates(
    analyses: list[dict[str, Any]],
    split_issues: set[int],
    op_mod: Any,
) -> list[dict[str, Any]]:
    """Group eligible issues sharing risk lane, platform, core file, and combined non-test files <= 6."""
    shared_globs = op_mod.load_shared_paths()
    eligible = [
        item for item in analyses
        if item['number'] not in split_issues
        and item['priority'] != 'P0'
        and len(item['risk_lanes']) == 1
        and len(item['platforms']) == 1
        and item['core_non_locale_files']
        and item['non_test_count'] <= MAX_MERGE_NON_TEST_FILES
    ]
    by_num = {item['number']: item for item in eligible}

    edges: list[tuple[int, int, int, int, list[str]]] = []
    for idx, a in enumerate(eligible):
        for b in eligible[idx + 1 :]:
            if a['risk_lanes'] != b['risk_lanes'] or a['platforms'] != b['platforms']:
                continue
            shared = _shared_core_files(a, b, op_mod, shared_globs)
            if not shared:
                continue
            combined_count = len(set(a['non_test_files']) | set(b['non_test_files']))
            if combined_count > MAX_MERGE_NON_TEST_FILES:
                continue
            edges.append((-len(shared), combined_count, a['number'], b['number'], shared))

    edges.sort()
    group_of: dict[int, int] = {item['number']: item['number'] for item in eligible}
    groups: dict[int, list[int]] = {item['number']: [item['number']] for item in eligible}
    group_shared: dict[int, set[str]] = {item['number']: set() for item in eligible}

    for _neg_shared, _comb, num_a, num_b, shared in edges:
        ga, gb = group_of[num_a], group_of[num_b]
        if ga == gb:
            group_shared[ga].update(shared)
            continue
        merged_members = groups[ga] + groups[gb]
        union_non_test = set()
        for num in merged_members:
            union_non_test.update(by_num[num]['non_test_files'])
        if len(union_non_test) > MAX_MERGE_NON_TEST_FILES:
            continue
        root = min(ga, gb)
        other = max(ga, gb)
        groups[root] = sorted(merged_members)
        group_shared[root] = group_shared[ga] | group_shared[gb] | set(shared)
        for num in groups[other]:
            group_of[num] = root
        del groups[other]
        del group_shared[other]

    merges: list[dict[str, Any]] = []
    for root, members in sorted(groups.items(), key=lambda kv: kv[1]):
        if len(members) < 2:
            continue
        ordered = sorted(members, key=lambda n: (_PRIORITY_ORDER.get(by_num[n]['priority'], 9), n))
        keep = ordered[0]
        absorb = ordered[1:]
        combined = sorted({f for n in members for f in by_num[n]['non_test_files']})
        sample = by_num[keep]
        shared_list = sorted(group_shared[root])
        merges.append({
            'keep': keep,
            'absorb': absorb,
            'issues': sorted(members),
            'risk_lane': sample['risk_lanes'][0],
            'platform': sample['platforms'][0],
            'shared_files': shared_list,
            'combined_non_test_files': combined,
            'combined_non_test_count': len(combined),
            'reason': (
                f'same risk lane ({sample["risk_lanes"][0]}), same platform ({sample["platforms"][0]}), '
                f'shared core file(s) ({", ".join(shared_list[:3])}), '
                f'{len(combined)} non-test files (<= {MAX_MERGE_NON_TEST_FILES})'
            ),
        })
    return merges


def build_prefill_candidates(analyses: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Collect issues with vague test placeholders, missing discovered tests, or missing brief-lint headers."""
    prefills: list[dict[str, Any]] = []
    for item in analyses:
        if not (item['vague_placeholders'] or item['missing_tests'] or item['missing_headers']):
            continue
        prefills.append({
            'issue': item['number'],
            'title': item['title'],
            'vague_placeholders': item['vague_placeholders'],
            'missing_tests': item['missing_tests'],
            'missing_headers': item['missing_headers'],
        })
    return prefills


def _snapshot_metrics(
    analyses: list[dict[str, Any]],
    colliding_pairs: set[tuple[int, int]],
    splits: list[dict[str, Any]],
    prefills: list[dict[str, Any]],
) -> dict[str, int]:
    return {
        'open_issues': len(analyses),
        'hot_file_collision_pairs': len(colliding_pairs),
        'split_candidates': len(splits),
        'issues_with_test_gaps': sum(
            1 for p in prefills if p['vague_placeholders'] or p['missing_tests']
        ),
        'missing_discovered_tests': sum(len(p['missing_tests']) for p in prefills),
        'issues_with_missing_headers': sum(1 for p in prefills if p['missing_headers']),
    }


def build_projected_scorecard(
    analyses: list[dict[str, Any]],
    colliding_pairs: set[tuple[int, int]],
    merges: list[dict[str, Any]],
    splits: list[dict[str, Any]],
    prefills: list[dict[str, Any]],
) -> dict[str, Any]:
    """Compute a falsifiable verify-this Baseline vs Treatment scorecard for the proposed plan."""
    base = _snapshot_metrics(analyses, colliding_pairs, splits, prefills)

    absorbed_to_keep: dict[int, int] = {}
    for m in merges:
        for num in m['absorb']:
            absorbed_to_keep[num] = m['keep']
    remaining_pairs: set[tuple[int, int]] = set()
    for a, b in colliding_pairs:
        ma = absorbed_to_keep.get(a, a)
        mb = absorbed_to_keep.get(b, b)
        if ma != mb:
            remaining_pairs.add((min(ma, mb), max(ma, mb)))

    added_from_splits = sum(max(len(s['suggested_slices']) - 1, 0) for s in splits)
    removed_from_merges = sum(len(m['absorb']) for m in merges)

    treat = {
        'open_issues': base['open_issues'] - removed_from_merges + added_from_splits,
        'hot_file_collision_pairs': len(remaining_pairs),
        'split_candidates': 0,
        'issues_with_test_gaps': 0,
        'missing_discovered_tests': 0,
        'issues_with_missing_headers': 0,
    }
    return _finalize_scorecard(base, treat, mode='projected')


def _finalize_scorecard(base: dict[str, int], treat: dict[str, int], mode: str) -> dict[str, Any]:
    defect_keys = (
        'hot_file_collision_pairs',
        'split_candidates',
        'issues_with_test_gaps',
        'missing_discovered_tests',
        'issues_with_missing_headers',
    )
    metrics: dict[str, dict[str, Any]] = {}
    for key in ('open_issues', *defect_keys):
        b_val = base[key]
        t_val = treat[key]
        metrics[key] = {
            'baseline': b_val,
            'treatment': t_val,
            'delta': t_val - b_val,
            'threshold': '<= baseline (defect reduction)' if key in defect_keys else 'informational',
        }

    improved = [k for k in defect_keys if treat[k] < base[k]]
    regressed = [k for k in defect_keys if treat[k] > base[k]]
    base_total = sum(base[k] for k in defect_keys)
    treat_total = sum(treat[k] for k in defect_keys)

    if regressed:
        verdict = 'NOT VERIFIED'
        reasoning = f'Regressed on {", ".join(regressed)} (total defects {base_total} -> {treat_total}).'
    elif improved:
        verdict = 'VERIFIED'
        reasoning = (
            f'Reduced defects on {", ".join(improved)} with zero regressions '
            f'(total defects {base_total} -> {treat_total}, mode={mode}).'
        )
    elif base_total == 0:
        verdict = 'VERIFIED'
        reasoning = f'Backlog already clean with 0 regrouping defects (mode={mode}).'
    else:
        verdict = 'NOT VERIFIED'
        reasoning = f'No defect reduction measured (total defects unchanged at {base_total}, mode={mode}).'

    return {
        'mode': mode,
        'verdict': verdict,
        'claim': (
            'Regrouping reduces hot-file collisions, mixed/oversized issues, and '
            'missing-test or brief-header pause risks without introducing regressions.'
        ),
        'metrics': metrics,
        'baseline_total_defects': base_total,
        'treatment_total_defects': treat_total,
        'reasoning': reasoning,
    }


def _load_issues_from_file(path: Path) -> list[dict[str, Any]]:
    try:
        raw = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError) as exc:
        raise ValueError(f'failed to read valid JSON from {path}: {exc}') from exc
    if not isinstance(raw, list):
        raise ValueError(f'expected a JSON array of issues in {path}')
    for entry in raw:
        num = entry.get('number') if isinstance(entry, dict) else None
        if not isinstance(entry, dict) or not isinstance(num, int) or isinstance(num, bool):
            raise ValueError(f'malformed issue object in {path}: missing integer "number"')
    return raw


def _fetch_issues_from_github(repo: str) -> list[dict[str, Any]]:
    cmd = [
        'gh', 'issue', 'list', '--repo', repo, '--state', 'open', '--limit', '200',
        '--json', 'number,title,body,labels,state',
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=30, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(f'gh issue list failed for {repo}: {exc}') from exc
    if proc.returncode != 0:
        raise RuntimeError(f'gh issue list exited {proc.returncode}: {proc.stderr.strip()}')
    try:
        raw = json.loads(proc.stdout or '[]')
    except ValueError as exc:
        raise RuntimeError(f'invalid JSON from gh issue list: {exc}') from exc
    if not isinstance(raw, list):
        raise RuntimeError('expected JSON array from gh issue list')
    return raw


def _run_analysis(
    raw_issues: list[dict[str, Any]],
    repo_root: Path,
    op_mod: Any,
    protected_globs: tuple[str, ...],
    money_re: re.Pattern[str],
    money_ignore_re: re.Pattern[str],
) -> dict[str, Any]:
    analyses, skipped = analyze_issues(
        raw_issues, repo_root, op_mod, protected_globs, money_re, money_ignore_re
    )
    hot_files, colliding_pairs = build_hot_files(analyses, op_mod)
    splits = build_split_candidates(analyses)
    split_nums = {s['issue'] for s in splits}
    merges = build_merge_candidates(analyses, split_nums, op_mod)
    prefills = build_prefill_candidates(analyses)
    scorecard = build_projected_scorecard(analyses, colliding_pairs, merges, splits, prefills)
    return {
        'repo_root': str(repo_root),
        'analyzed_count': len(analyses),
        'skipped_count': skipped,
        'issues': analyses,
        'hot_files': hot_files,
        'actions': {
            'MERGE': merges,
            'SPLIT': splits,
            'PREFILL': prefills,
        },
        'scorecard': scorecard,
        '_colliding_pairs': colliding_pairs,
    }


def format_compact_table(report: dict[str, Any]) -> str:
    """Render a compact, deterministic human-readable report and verify-this scorecard."""
    lines: list[str] = [
        f'Issue Regroup Plan (analyzed={report["analyzed_count"]}, skipped={report["skipped_count"]})',
        '',
    ]
    hot = report['hot_files']
    lines.append(f'Hot Files ({len(hot)}):')
    if hot:
        for h in hot:
            tag = ' [locale]' if h['is_locale'] else ''
            nums = ', '.join(f'#{n}' for n in h['issues'])
            lines.append(f'  - {h["file"]}{tag}: {nums}')
    else:
        lines.append('  (none)')

    actions = report['actions']
    lines.append('')
    lines.append(f'MERGE ({len(actions["MERGE"])}):')
    if actions['MERGE']:
        for m in actions['MERGE']:
            absorb_s = ', '.join(f'#{n}' for n in m['absorb'])
            lines.append(
                f'  - keep #{m["keep"]} <- absorb {absorb_s} '
                f'[{m["risk_lane"]}/{m["platform"]}, {m["combined_non_test_count"]} files]: '
                f'{", ".join(m["shared_files"])}'
            )
    else:
        lines.append('  (none)')

    lines.append('')
    lines.append(f'SPLIT ({len(actions["SPLIT"])}):')
    if actions['SPLIT']:
        for s in actions['SPLIT']:
            lines.append(f'  - #{s["issue"]}: {"; ".join(s["reasons"])}')
    else:
        lines.append('  (none)')

    lines.append('')
    lines.append(f'PREFILL ({len(actions["PREFILL"])}):')
    if actions['PREFILL']:
        for p in actions['PREFILL']:
            parts: list[str] = []
            if p['vague_placeholders']:
                parts.append(f'vague={len(p["vague_placeholders"])}')
            if p['missing_tests']:
                tfiles = ', '.join(t['test_file'] for t in p['missing_tests'][:3])
                parts.append(f'missing_tests={len(p["missing_tests"])} ({tfiles})')
            if p['missing_headers']:
                parts.append(f'missing_headers={", ".join(p["missing_headers"])}')
            lines.append(f'  - #{p["issue"]}: {"; ".join(parts)}')
    else:
        lines.append('  (none)')

    sc = report['scorecard']
    lines.append('')
    lines.append(f'Scorecard ({sc["mode"]}): {sc["verdict"]}')
    lines.append(f'Claim: {sc["claim"]}')
    for key, row in sc['metrics'].items():
        lines.append(
            f'  {key}: baseline={row["baseline"]}, treatment={row["treatment"]}, '
            f'delta={row["delta"]:+d}, threshold={row["threshold"]}'
        )
    lines.append(f'Reasoning: {sc["reasoning"]}')
    return '\n'.join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description='Read-only backlog regrouping analyzer with blast-radius test discovery and verify-this scorecard.'
    )
    src = parser.add_mutually_exclusive_group(required=True)
    src.add_argument('--repo', help='GitHub repo slug (<owner/name>) to fetch open issues via gh.')
    src.add_argument('--input', help='Path to JSON file containing open issues array.')
    parser.add_argument('--repo-root', required=True, help='Path to local repo checkout for blast-radius test discovery.')
    parser.add_argument('--baseline', help='Optional baseline issues JSON for measured Baseline vs Treatment scorecard.')
    parser.add_argument('--json', action='store_true', dest='as_json', help='Emit machine-readable JSON output.')
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    repo_root = Path(os.path.expanduser(args.repo_root)).resolve()
    if not repo_root.is_dir():
        print(f'issue-regroup: --repo-root does not exist or is not a directory: {args.repo_root}', file=sys.stderr)
        return 2

    try:
        op_mod = _load_overlap_paths()
        protected_globs = load_protected_globs()
        money_re, money_ignore_re = load_money_patterns()
    except RuntimeError as exc:
        print(f'issue-regroup: {exc}', file=sys.stderr)
        return 2

    try:
        raw_issues = (
            _load_issues_from_file(Path(os.path.expanduser(args.input)))
            if args.input
            else _fetch_issues_from_github(args.repo)
        )
    except (ValueError, RuntimeError) as exc:
        print(f'issue-regroup: {exc}', file=sys.stderr)
        return 2

    try:
        report = _run_analysis(raw_issues, repo_root, op_mod, protected_globs, money_re, money_ignore_re)
        if args.baseline:
            base_issues = _load_issues_from_file(Path(os.path.expanduser(args.baseline)))
            base_report = _run_analysis(base_issues, repo_root, op_mod, protected_globs, money_re, money_ignore_re)
            base_metrics = _snapshot_metrics(
                base_report['issues'],
                base_report['_colliding_pairs'],
                base_report['actions']['SPLIT'],
                base_report['actions']['PREFILL'],
            )
            treat_metrics = _snapshot_metrics(
                report['issues'],
                report['_colliding_pairs'],
                report['actions']['SPLIT'],
                report['actions']['PREFILL'],
            )
            report['scorecard'] = _finalize_scorecard(base_metrics, treat_metrics, mode='measured')
    except (ValueError, RuntimeError) as exc:
        print(f'issue-regroup: {exc}', file=sys.stderr)
        return 2

    report.pop('_colliding_pairs', None)
    if args.as_json:
        print(json.dumps(report, indent=2, sort_keys=False))
    else:
        print(format_compact_table(report))
    return 0


if __name__ == '__main__':
    sys.exit(main())
