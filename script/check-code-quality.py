#!/usr/bin/env python3
"""Per-repo code quality, design rot, runtime performance, and speed ratchet checker (#2776).

Stdlib Python 3 only. Scans git-tracked source files for deterministic bad-code
patterns and design-rot metrics, optionally reads runtime/execution-speed metrics
from ``--timings-json``, and evaluates every measured metric against monotonic
high-water mark ceilings in ``.agents/quality-ratchets.json``.

Exit codes:
  0  all measured metrics are <= their ceilings (or ``--report-only``)
  1  one or more measured metrics exceeded their ceilings
  2  usage error, invalid repo root, missing/malformed ratchet file, or invalid timings JSON
"""
from __future__ import annotations

import argparse
import ast
import io
import json
import math
import pathlib
import re
import subprocess
import sys
import tokenize
import warnings
from dataclasses import dataclass
from typing import Any

SCHEMA_VERSION = 1
TOP_OFFENDERS_LIMIT = 10
TIGHTEN_MIN_IMPROVEMENT = 0.15
TIGHTEN_EPSILON = 1e-9

GOD_FILE_LINE_THRESHOLD = 600
GOD_FUNCTION_LINE_THRESHOLD = 120

DEFAULT_RATCHETS_REL = ".agents/quality-ratchets.json"

ROUTING_AUTO_FILE = "auto_file"
ROUTING_DIGEST_ONLY = "digest_only"

STATUS_PASS = "PASS"
STATUS_BREACH = "BREACH"
STATUS_REPORT_ONLY = "REPORT_ONLY"
STATUS_NOT_MEASURED = "NOT_MEASURED"

SOURCE_EXTENSIONS = frozenset((".ts", ".tsx", ".js", ".py", ".sh", ".swift", ".kt"))
JS_TS_EXTENSIONS = frozenset((".ts", ".tsx", ".js"))
BRACE_EXTENSIONS = frozenset((".ts", ".tsx", ".js", ".swift", ".kt"))

SKIP_DIR_NAMES = frozenset((
    "node_modules",
    "vendor",
    "dist",
    "build",
    "out",
    ".next",
    "generated",
    "__generated__",
    "coverage",
    ".turbo",
    ".venv",
    "venv",
    "target",
    "pods",
    "deriveddata",
    "__pycache__",
    "test",
    "tests",
    "__tests__",
    "__mocks__",
    "fixtures",
    "e2e",
    "spec",
    "specs",
))

SKIP_SUFFIXES = (
    ".d.ts",
    ".min.js",
    ".bundle.js",
)

SKIP_FILE_RE = re.compile(
    r"(?:\.(?:test|spec|generated|gen|pb)\.(?:ts|tsx|js|py|sh|swift|kt)$"
    r"|_test\.(?:ts|tsx|js|py|sh|swift|kt)$"
    r"|^test_.*\.py$)",
    re.IGNORECASE,
)

METRIC_META: dict[str, dict[str, Any]] = {
    "console_log_count": {
        "category": "bad_code_pattern",
        "routing": ROUTING_AUTO_FILE,
        "kind": "int",
    },
    "empty_catch_count": {
        "category": "bad_code_pattern",
        "routing": ROUTING_AUTO_FILE,
        "kind": "int",
    },
    "suppression_debt_count": {
        "category": "bad_code_pattern",
        "routing": ROUTING_AUTO_FILE,
        "kind": "int",
    },
    "unbounded_find_many_count": {
        "category": "bad_code_pattern",
        "routing": ROUTING_AUTO_FILE,
        "kind": "int",
    },
    "loop_await_query_count": {
        "category": "bad_code_pattern",
        "routing": ROUTING_AUTO_FILE,
        "kind": "int",
    },
    "god_files_gt_600": {
        "category": "design_rot",
        "routing": ROUTING_AUTO_FILE,
        "kind": "int",
    },
    "god_functions_gt_120": {
        "category": "design_rot",
        "routing": ROUTING_DIGEST_ONLY,
        "kind": "int",
    },
    "slowest_test_file_seconds": {
        "category": "runtime_speed",
        "routing": ROUTING_AUTO_FILE,
        "kind": "float",
    },
    "test_suite_p95_seconds": {
        "category": "runtime_speed",
        "routing": ROUTING_AUTO_FILE,
        "kind": "float",
    },
    "build_duration_seconds": {
        "category": "runtime_speed",
        "routing": ROUTING_AUTO_FILE,
        "kind": "float",
    },
    "max_route_bundle_kb": {
        "category": "runtime_speed",
        "routing": ROUTING_AUTO_FILE,
        "kind": "float",
    },
}

ALL_METRICS = tuple(METRIC_META.keys())
STATIC_METRICS = tuple(m for m in ALL_METRICS if METRIC_META[m]["category"] != "runtime_speed")
TIMING_METRICS = tuple(m for m in ALL_METRICS if METRIC_META[m]["category"] == "runtime_speed")

CONSOLE_LOG_RE = re.compile(r"\bconsole\.log\s*\(")
EMPTY_CATCH_RE = re.compile(r"\bcatch\s*(?:\([^)]*\))?\s*\{\s*\}")
SUPPRESSION_RE = re.compile(
    r"@ts-ignore\b"
    r"|@ts-expect-error\b"
    r"|\beslint-disable(?:-next-line|-line)?\b"
    r"|\bbiome-ignore\b"
    r"|\bshellcheck\s+disable\b"
)
FIND_MANY_RE = re.compile(r"\.findMany\s*\(")
BOUND_KEY_RE = re.compile(r"\b(?:take|cursor)\s*(?:[:},]|$)")

PRISMA_QUERY_METHODS = (
    "findUnique",
    "findUniqueOrThrow",
    "findFirst",
    "findFirstOrThrow",
    "findMany",
    "create",
    "createMany",
    "update",
    "updateMany",
    "upsert",
    "delete",
    "deleteMany",
    "count",
    "aggregate",
    "groupBy",
    r"\$queryRaw",
    r"\$queryRawUnsafe",
    r"\$executeRaw",
    r"\$executeRawUnsafe",
)
DB_RECEIVER_NAMES = r"(?:prisma|sqlClient|db|tx|pool|conn|knex|orm)"
AWAIT_DB_QUERY_RE = re.compile(
    r"\bawait\s+(?:"
    + DB_RECEIVER_NAMES
    + r"\b[^;{}\n]*?\.\s*(?:[A-Za-z_$][\w$]*|\$(?:queryRaw|executeRaw)(?:Unsafe)?)\s*(?:<[^>]*>)?\s*\(?"
    + r"|\bclient\s*\.\s*(?:query|execute)\s*\("
    + r"|[A-Za-z_$][\w$.]*\.\s*(?:"
    + "|".join(PRISMA_QUERY_METHODS)
    + r")\b)"
)

PY_DB_METHODS = frozenset((
    "execute",
    "executemany",
    "executescript",
    "query",
    "fetch",
    "fetchone",
    "fetchall",
    "fetchmany",
    "fetchval",
    "find_one",
    "find_many",
    "find_first",
    "find_unique",
    "create",
    "update",
    "delete",
    "insert",
    "upsert",
))
PY_DB_RECEIVERS = frozenset((
    "db",
    "conn",
    "connection",
    "cursor",
    "cur",
    "session",
    "prisma",
    "client",
    "pool",
    "engine",
    "sql",
))

JS_LOOP_HEADER_RE = re.compile(r"\b(?:for\s*(?:await\s*)?|while)\s*\(")
JS_MAP_CALL_RE = re.compile(r"\.map\s*\(")

JS_CONTROL_KEYWORDS = frozenset((
    "if",
    "for",
    "while",
    "switch",
    "catch",
    "with",
    "do",
    "else",
    "return",
    "try",
    "finally",
    "new",
    "super",
    "class",
    "interface",
    "type",
    "namespace",
    "enum",
))
JS_FUNC_DECL_RE = re.compile(
    r"\b(?:async\s+)?function\s*\*?\s*(?P<name>[A-Za-z_$][\w$]*)?\s*(?:<[^>{;]*>)?\s*\("
)
JS_ARROW_DECL_RE = re.compile(
    r"\b(?:const|let|var)\s+(?P<name>[A-Za-z_$][\w$]*)\s*(?::[^=;]+)?=\s*"
    r"(?:async\s*)?(?:<[^>{;]*>)?\s*(?:\([^)]*\)|[A-Za-z_$][\w$]*)\s*(?::[^=>{;]+)?=>\s*\{"
)
JS_METHOD_LINE_RE = re.compile(
    r"^[ \t]*(?:(?:public|private|protected|static|async|override|readonly|get|set)\s+)*"
    r"(?P<name>[A-Za-z_$][\w$]*)\s*(?:<[^>{;]*>)?\s*\(",
    re.MULTILINE,
)
SWIFT_FUNC_RE = re.compile(r"\b(?:func|init)\s*(?P<name>[A-Za-z_][\w]*)?\s*(?:<[^>{;]*>)?\s*\(")
KT_FUNC_RE = re.compile(
    r"\b(?:suspend\s+)?fun\s+(?:<[^>{;]*>\s*)?(?P<name>[A-Za-z_][\w.<>]*)\s*\("
)
SH_FUNC_RE = re.compile(
    r"^[ \t]*(?:function[ \t]+(?P<fname>[A-Za-z_][\w-]*)(?:[ \t]*\(\s*\))?"
    r"|(?P<pname>[A-Za-z_][\w-]*)[ \t]*\(\s*\))[ \t]*\{",
    re.MULTILINE,
)

REGEX_PREV_CHARS = frozenset("=(,[!&|?:;{}~^+-*%")


class QualityError(RuntimeError):
    """Raised on usage, repo, ratchet, or timings validation failures (exit 2)."""


@dataclass(frozen=True)
class Offender:
    location: str
    detail: str = ""
    sort_value: float = 0.0

    def to_dict(self) -> dict[str, str]:
        data = {"location": self.location}
        if self.detail:
            data["detail"] = self.detail
        return data


@dataclass
class ScanResult:
    files_scanned: int
    metrics: dict[str, int]
    offenders: dict[str, list[Offender]]


def _is_finite_number(value: Any) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(float(value))
    )


def _percentile(values: list[float], p: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    idx = max(0, math.ceil(p * len(ordered)) - 1)
    return float(ordered[idx])


def _line_number_at(text: str, index: int) -> int:
    return text.count("\n", 0, index) + 1


def _should_skip_relpath(rel_path: str) -> bool:
    posix = rel_path.replace("\\", "/").lstrip("./")
    if not posix:
        return True
    parts = posix.split("/")
    dir_parts = parts[:-1]
    filename = parts[-1]
    if any(part.lower() in SKIP_DIR_NAMES for part in dir_parts):
        return True
    lower_name = filename.lower()
    if any(lower_name.endswith(suffix) for suffix in SKIP_SUFFIXES):
        return True
    if SKIP_FILE_RE.search(filename):
        return True
    ext = pathlib.PurePosixPath(filename).suffix.lower()
    return ext not in SOURCE_EXTENSIONS


def list_tracked_source_files(repo_root: pathlib.Path) -> list[str]:
    if not repo_root.is_dir():
        raise QualityError(f"Repository root does not exist or is not a directory: {repo_root}")
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo_root), "ls-files", "-z"],
            capture_output=True,
            check=False,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise QualityError(f"Failed to run git ls-files in {repo_root}: {exc}") from exc
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise QualityError(f"git ls-files failed in {repo_root}: {err or 'not a git repository'}")
    raw_paths = proc.stdout.decode("utf-8", errors="replace").split("\0")
    selected: list[str] = []
    for rel in raw_paths:
        if not rel or _should_skip_relpath(rel):
            continue
        full = repo_root / rel
        if full.is_symlink() or not full.is_file():
            continue
        selected.append(rel.replace("\\", "/"))
    selected.sort()
    return selected


def _split_c_like_code_and_comments(text: str) -> tuple[str, str]:
    """Return (code_only, comments_only) with identical length and line breaks."""
    n = len(text)
    code = [" "] * n
    comments = [" "] * n
    i = 0
    prev_sig = ""
    while i < n:
        ch = text[i]
        if ch == "\n":
            code[i] = "\n"
            comments[i] = "\n"
            i += 1
            continue
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            start = i
            i += 2
            while i < n and text[i] != "\n":
                comments[i] = text[i]
                i += 1
            comments[start] = "/"
            comments[start + 1] = "/"
            continue
        if ch == "/" and nxt == "*":
            comments[i] = "/"
            comments[i + 1] = "*"
            i += 2
            while i < n:
                if text[i] == "\n":
                    code[i] = "\n"
                    comments[i] = "\n"
                    i += 1
                    continue
                if text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    comments[i] = "*"
                    comments[i + 1] = "/"
                    i += 2
                    break
                comments[i] = text[i]
                i += 1
            continue
        if ch in ("'", '"', "`"):
            quote = ch
            code[i] = " "
            i += 1
            while i < n:
                c = text[i]
                if c == "\n":
                    code[i] = "\n"
                    comments[i] = "\n"
                    i += 1
                    continue
                if c == "\\" and i + 1 < n:
                    if text[i + 1] == "\n":
                        code[i + 1] = "\n"
                        comments[i + 1] = "\n"
                    i += 2
                    continue
                if c == quote:
                    i += 1
                    break
                i += 1
            prev_sig = quote
            continue
        if ch == "/" and (not prev_sig or prev_sig in REGEX_PREV_CHARS):
            j = i + 1
            in_class = False
            closed = False
            while j < n and text[j] != "\n":
                cj = text[j]
                if cj == "\\" and j + 1 < n:
                    j += 2
                    continue
                if cj == "[":
                    in_class = True
                elif cj == "]":
                    in_class = False
                elif cj == "/" and not in_class:
                    closed = True
                    j += 1
                    break
                j += 1
            if closed:
                while j < n and text[j].isalpha():
                    j += 1
                i = j
                prev_sig = "/"
                continue
        code[i] = ch
        if not ch.isspace():
            prev_sig = ch
        i += 1
    return "".join(code), "".join(comments)


def _extract_python_comments(text: str) -> str:
    """Return comments_only string with preserved line breaks using stdlib tokenize."""
    lines = text.splitlines(keepends=True)
    if not lines:
        return ""
    comment_map: dict[int, list[tuple[int, str]]] = {}
    try:
        tokens = tokenize.generate_tokens(io.StringIO(text).readline)
        for tok in tokens:
            if tok.type == tokenize.COMMENT:
                comment_map.setdefault(tok.start[0], []).append((tok.start[1], tok.string))
    except (tokenize.TokenError, IndentationError):
        out_lines = []
        for line in lines:
            nl = "\n" if line.endswith("\n") else ""
            idx = line.find("#")
            out_lines.append((" " * idx + line[idx:].rstrip("\n") + nl) if idx >= 0 else nl)
        return "".join(out_lines)
    out: list[str] = []
    for lineno, line in enumerate(lines, start=1):
        nl = "\n" if line.endswith("\n") else ""
        if lineno not in comment_map:
            out.append(nl)
            continue
        buf = [" "] * len(line.rstrip("\r\n"))
        for col, s in comment_map[lineno]:
            end = col + len(s)
            if end > len(buf):
                buf.extend([" "] * (end - len(buf)))
            for offset, ch in enumerate(s):
                buf[col + offset] = ch
        out.append("".join(buf) + nl)
    return "".join(out)


def _split_shell_code_and_comments(text: str) -> tuple[str, str]:
    """Return (code_only, comments_only) for shell scripts with preserved line breaks."""
    n = len(text)
    code = [" "] * n
    comments = [" "] * n
    i = 0
    in_single = False
    in_double = False
    prev_ws = True
    while i < n:
        ch = text[i]
        if ch == "\n":
            code[i] = "\n"
            comments[i] = "\n"
            prev_ws = True
            i += 1
            continue
        if in_single:
            if ch == "'":
                in_single = False
            prev_ws = False
            i += 1
            continue
        if in_double:
            if ch == "\\" and i + 1 < n:
                if text[i + 1] == "\n":
                    code[i + 1] = "\n"
                    comments[i + 1] = "\n"
                i += 2
                prev_ws = False
                continue
            if ch == '"':
                in_double = False
            prev_ws = False
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            if text[i + 1] == "\n":
                code[i + 1] = "\n"
                comments[i + 1] = "\n"
            i += 2
            prev_ws = False
            continue
        if ch == "'":
            in_single = True
            prev_ws = False
            i += 1
            continue
        if ch == '"':
            in_double = True
            prev_ws = False
            i += 1
            continue
        if ch == "#" and prev_ws:
            while i < n and text[i] != "\n":
                comments[i] = text[i]
                i += 1
            continue
        code[i] = ch
        prev_ws = ch.isspace() or ch in ";|&()"
        i += 1
    return "".join(code), "".join(comments)


def _find_matching_delim(text: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    n = len(text)
    for i in range(open_idx, n):
        ch = text[i]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i
    return -1


def _has_top_level_bound_key(args_text: str) -> bool:
    """True when ``take:`` or ``cursor:`` (or shorthand) appears at top-level object depth 1."""
    brace_depth = 0
    paren_depth = 0
    bracket_depth = 0
    n = len(args_text)
    i = 0
    while i < n:
        ch = args_text[i]
        if ch == "{":
            brace_depth += 1
        elif ch == "}":
            brace_depth = max(0, brace_depth - 1)
        elif ch == "(":
            paren_depth += 1
        elif ch == ")":
            paren_depth = max(0, paren_depth - 1)
        elif ch == "[":
            bracket_depth += 1
        elif ch == "]":
            bracket_depth = max(0, bracket_depth - 1)
        elif brace_depth == 1 and paren_depth == 0 and bracket_depth == 0:
            if (i == 0 or not (args_text[i - 1].isalnum() or args_text[i - 1] in "_$")) and (
                args_text.startswith("take", i) or args_text.startswith("cursor", i)
            ):
                m = BOUND_KEY_RE.match(args_text, i)
                if m:
                    return True
        i += 1
    return False


def _scan_unbounded_find_many(rel: str, code: str) -> list[Offender]:
    offenders: list[Offender] = []
    for m in FIND_MANY_RE.finditer(code):
        open_paren = m.end() - 1
        close_paren = _find_matching_delim(code, open_paren, "(", ")")
        args_text = code[open_paren + 1 : close_paren] if close_paren > open_paren else ""
        if not _has_top_level_bound_key(args_text):
            line = _line_number_at(code, m.start())
            offenders.append(Offender(location=f"{rel}:{line}", detail="findMany missing take/cursor"))
    return offenders


def _scan_js_loop_await_queries(rel: str, code: str) -> list[Offender]:
    spans: list[tuple[int, int]] = []
    n = len(code)
    for m in JS_LOOP_HEADER_RE.finditer(code):
        open_paren = m.end() - 1
        close_paren = _find_matching_delim(code, open_paren, "(", ")")
        if close_paren < 0:
            continue
        j = close_paren + 1
        while j < n and code[j].isspace():
            j += 1
        if j < n and code[j] == "{":
            close_brace = _find_matching_delim(code, j, "{", "}")
            if close_brace > j:
                spans.append((j, close_brace))
        else:
            semi = code.find(";", j)
            nl = code.find("\n", j)
            candidates = [pos for pos in (semi, nl) if pos != -1]
            end_pos = min(candidates) if candidates else n
            spans.append((j, end_pos))
    for m in JS_MAP_CALL_RE.finditer(code):
        open_paren = m.end() - 1
        close_paren = _find_matching_delim(code, open_paren, "(", ")")
        if close_paren > open_paren:
            spans.append((open_paren, close_paren))
    if not spans:
        return []
    seen_lines: set[int] = set()
    offenders: list[Offender] = []
    for start, end in spans:
        body = code[start:end]
        for qm in AWAIT_DB_QUERY_RE.finditer(body):
            line = _line_number_at(code, start + qm.start())
            if line in seen_lines:
                continue
            seen_lines.add(line)
            offenders.append(Offender(location=f"{rel}:{line}", detail="await query inside loop"))
    offenders.sort(key=lambda o: o.location)
    return offenders


def _py_is_empty_except_body(body: list[ast.stmt]) -> bool:
    meaningful = []
    for stmt in body:
        if isinstance(stmt, ast.Pass):
            continue
        if isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Constant):
            if stmt.value.value is Ellipsis or isinstance(stmt.value.value, str):
                continue
        meaningful.append(stmt)
    return not meaningful


def _py_dotted_name(node: ast.AST) -> list[str]:
    parts: list[str] = []
    cur: ast.AST | None = node
    while isinstance(cur, ast.Attribute):
        parts.append(cur.attr)
        cur = cur.value
    if isinstance(cur, ast.Name):
        parts.append(cur.id)
    parts.reverse()
    return parts


def _py_is_db_await(node: ast.Await) -> bool:
    val = node.value
    if not isinstance(val, ast.Call):
        return False
    parts = [p.lower() for p in _py_dotted_name(val.func)]
    if not parts:
        return False
    method = parts[-1]
    if method in PY_DB_METHODS:
        if method in ("execute", "executemany", "executescript", "query", "fetchone", "fetchall", "fetchmany", "fetchval", "find_one", "find_many", "find_first", "find_unique"):
            return True
        if any(p in PY_DB_RECEIVERS for p in parts[:-1]):
            return True
    return False


def _py_collect_loop_awaits(node: ast.AST, seen: set[int]) -> None:
    stack: list[ast.AST] = list(ast.iter_child_nodes(node))
    while stack:
        cur = stack.pop()
        if isinstance(cur, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            continue
        if isinstance(cur, ast.Await) and _py_is_db_await(cur):
            seen.add(cur.lineno)
        stack.extend(ast.iter_child_nodes(cur))


def _scan_python_ast(rel: str, text: str) -> tuple[list[Offender], list[Offender], list[Offender]]:
    empty_catches: list[Offender] = []
    loop_awaits: list[Offender] = []
    god_functions: list[Offender] = []
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", SyntaxWarning)
            tree = ast.parse(text, filename=rel)
    except SyntaxError:
        return empty_catches, loop_awaits, god_functions
    seen_await_lines: set[int] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.ExceptHandler):
            if _py_is_empty_except_body(node.body):
                empty_catches.append(Offender(location=f"{rel}:{node.lineno}", detail="empty except handler"))
        elif isinstance(node, (ast.For, ast.AsyncFor, ast.While, ast.ListComp, ast.SetComp, ast.DictComp, ast.GeneratorExp)):
            _py_collect_loop_awaits(node, seen_await_lines)
        elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            end_lineno = getattr(node, "end_lineno", None)
            if isinstance(end_lineno, int):
                span = end_lineno - node.lineno + 1
                if span > GOD_FUNCTION_LINE_THRESHOLD:
                    god_functions.append(
                        Offender(
                            location=f"{rel}:{node.lineno}",
                            detail=f"{node.name} ({span} lines)",
                            sort_value=float(span),
                        )
                    )
    for lineno in sorted(seen_await_lines):
        loop_awaits.append(Offender(location=f"{rel}:{lineno}", detail="await query inside loop"))
    return empty_catches, loop_awaits, god_functions


def _extract_brace_function_body(code: str, open_paren: int) -> tuple[int, int] | None:
    close_paren = _find_matching_delim(code, open_paren, "(", ")")
    if close_paren < 0:
        return None
    j = close_paren + 1
    n = len(code)
    depth = 0
    while j < n:
        ch = code[j]
        if ch == "<":
            depth += 1
        elif ch == ">" and depth > 0:
            depth -= 1
        elif depth == 0:
            if ch == "{":
                close_brace = _find_matching_delim(code, j, "{", "}")
                if close_brace > j:
                    return j, close_brace
                return None
            if ch in (";", "="):
                # Allow arrow return types only if not an assignment
                if ch == "=" and j + 1 < n and code[j + 1] == ">":
                    j += 2
                    continue
                return None
        j += 1
    return None


def _scan_brace_god_functions(rel: str, ext: str, code: str) -> list[Offender]:
    seen_spans: set[tuple[int, int]] = set()
    offenders: list[Offender] = []

    def _record(start_idx: int, open_brace: int, close_brace: int, name: str) -> None:
        start_line = _line_number_at(code, start_idx)
        end_line = _line_number_at(code, close_brace)
        key = (start_line, end_line)
        if key in seen_spans:
            return
        seen_spans.add(key)
        span = end_line - start_line + 1
        if span > GOD_FUNCTION_LINE_THRESHOLD:
            offenders.append(
                Offender(
                    location=f"{rel}:{start_line}",
                    detail=f"{name} ({span} lines)",
                    sort_value=float(span),
                )
            )

    if ext in JS_TS_EXTENSIONS:
        for m in JS_FUNC_DECL_RE.finditer(code):
            body = _extract_brace_function_body(code, m.end() - 1)
            if body:
                _record(m.start(), body[0], body[1], m.group("name") or "<anonymous>")
        for m in JS_ARROW_DECL_RE.finditer(code):
            open_brace = m.end() - 1
            close_brace = _find_matching_delim(code, open_brace, "{", "}")
            if close_brace > open_brace:
                _record(m.start(), open_brace, close_brace, m.group("name"))
        for m in JS_METHOD_LINE_RE.finditer(code):
            name = m.group("name")
            if name in JS_CONTROL_KEYWORDS:
                continue
            body = _extract_brace_function_body(code, m.end() - 1)
            if body:
                _record(m.start(), body[0], body[1], name)
    elif ext == ".swift":
        for m in SWIFT_FUNC_RE.finditer(code):
            body = _extract_brace_function_body(code, m.end() - 1)
            if body:
                _record(m.start(), body[0], body[1], m.group("name") or "init")
    elif ext == ".kt":
        for m in KT_FUNC_RE.finditer(code):
            body = _extract_brace_function_body(code, m.end() - 1)
            if body:
                _record(m.start(), body[0], body[1], m.group("name"))
    return offenders


def _scan_shell_god_functions(rel: str, code: str) -> list[Offender]:
    offenders: list[Offender] = []
    for m in SH_FUNC_RE.finditer(code):
        name = m.group("fname") or m.group("pname") or "<function>"
        open_brace = m.end() - 1
        close_brace = _find_matching_delim(code, open_brace, "{", "}")
        if close_brace <= open_brace:
            continue
        start_line = _line_number_at(code, m.start())
        end_line = _line_number_at(code, close_brace)
        span = end_line - start_line + 1
        if span > GOD_FUNCTION_LINE_THRESHOLD:
            offenders.append(
                Offender(
                    location=f"{rel}:{start_line}",
                    detail=f"{name} ({span} lines)",
                    sort_value=float(span),
                )
            )
    return offenders


def scan_repository(repo_root: pathlib.Path) -> ScanResult:
    rel_paths = list_tracked_source_files(repo_root)
    offenders: dict[str, list[Offender]] = {m: [] for m in STATIC_METRICS}
    for rel in rel_paths:
        full_path = repo_root / rel
        try:
            text = full_path.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            raise QualityError(f"Failed to read {full_path}: {exc}") from exc
        line_count = len(text.splitlines())
        if line_count > GOD_FILE_LINE_THRESHOLD:
            offenders["god_files_gt_600"].append(
                Offender(
                    location=f"{rel}:1",
                    detail=f"{line_count} lines",
                    sort_value=float(line_count),
                )
            )
        ext = pathlib.PurePosixPath(rel).suffix.lower()
        if ext == ".py":
            comments = _extract_python_comments(text)
            for m in SUPPRESSION_RE.finditer(comments):
                offenders["suppression_debt_count"].append(
                    Offender(location=f"{rel}:{_line_number_at(comments, m.start())}", detail=m.group(0))
                )
            py_empty, py_loop, py_god_fn = _scan_python_ast(rel, text)
            offenders["empty_catch_count"].extend(py_empty)
            offenders["loop_await_query_count"].extend(py_loop)
            offenders["god_functions_gt_120"].extend(py_god_fn)
        elif ext == ".sh":
            code, comments = _split_shell_code_and_comments(text)
            for m in SUPPRESSION_RE.finditer(comments):
                offenders["suppression_debt_count"].append(
                    Offender(location=f"{rel}:{_line_number_at(comments, m.start())}", detail=m.group(0))
                )
            offenders["god_functions_gt_120"].extend(_scan_shell_god_functions(rel, code))
        elif ext in BRACE_EXTENSIONS:
            code, comments = _split_c_like_code_and_comments(text)
            for m in SUPPRESSION_RE.finditer(comments):
                offenders["suppression_debt_count"].append(
                    Offender(location=f"{rel}:{_line_number_at(comments, m.start())}", detail=m.group(0))
                )
            for m in EMPTY_CATCH_RE.finditer(code):
                offenders["empty_catch_count"].append(
                    Offender(location=f"{rel}:{_line_number_at(code, m.start())}", detail="empty catch block")
                )
            offenders["god_functions_gt_120"].extend(_scan_brace_god_functions(rel, ext, code))
            if ext in JS_TS_EXTENSIONS:
                for m in CONSOLE_LOG_RE.finditer(code):
                    offenders["console_log_count"].append(
                        Offender(location=f"{rel}:{_line_number_at(code, m.start())}", detail="console.log(")
                    )
                offenders["unbounded_find_many_count"].extend(_scan_unbounded_find_many(rel, code))
                offenders["loop_await_query_count"].extend(_scan_js_loop_await_queries(rel, code))

    for metric in STATIC_METRICS:
        if metric in ("god_files_gt_600", "god_functions_gt_120"):
            offenders[metric].sort(key=lambda o: (-o.sort_value, o.location))
        else:
            offenders[metric].sort(key=lambda o: o.location)

    metrics = {m: len(offenders[m]) for m in STATIC_METRICS}
    return ScanResult(files_scanned=len(rel_paths), metrics=metrics, offenders=offenders)


def _parse_named_measurements(raw: Any, label_key: str, value_key: str, field_name: str) -> list[tuple[str, float]]:
    items: list[tuple[str, float]] = []
    if raw is None:
        return items
    if isinstance(raw, dict):
        for name, val in raw.items():
            if not _is_finite_number(val) or float(val) < 0:
                raise QualityError(f"timings.{field_name}[{name!r}] must be a non-negative number")
            items.append((str(name), float(val)))
        return items
    if isinstance(raw, list):
        for idx, entry in enumerate(raw):
            if not isinstance(entry, dict):
                raise QualityError(f"timings.{field_name}[{idx}] must be an object")
            name = entry.get(label_key)
            val = entry.get(value_key)
            if not isinstance(name, str) or not name.strip():
                raise QualityError(f"timings.{field_name}[{idx}].{label_key} must be a non-empty string")
            if not _is_finite_number(val) or float(val) < 0:
                raise QualityError(f"timings.{field_name}[{idx}].{value_key} must be a non-negative number")
            items.append((name.strip(), float(val)))
        return items
    raise QualityError(f"timings.{field_name} must be an array or object")


def load_timings(timings_path: pathlib.Path | None) -> tuple[dict[str, float | None], dict[str, list[Offender]]]:
    metrics: dict[str, float | None] = {m: None for m in TIMING_METRICS}
    offenders: dict[str, list[Offender]] = {m: [] for m in TIMING_METRICS}
    if timings_path is None:
        return metrics, offenders
    if not timings_path.is_file():
        raise QualityError(f"Timings file does not exist: {timings_path}")
    try:
        data = json.loads(timings_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise QualityError(f"Failed to parse timings JSON {timings_path}: {exc}") from exc
    if not isinstance(data, dict):
        raise QualityError(f"Timings JSON must be an object: {timings_path}")

    for metric in TIMING_METRICS:
        if metric in data and data[metric] is not None:
            val = data[metric]
            if not _is_finite_number(val) or float(val) < 0:
                raise QualityError(f"timings.{metric} must be a non-negative finite number")
            metrics[metric] = round(float(val), 2)

    test_files = _parse_named_measurements(data.get("test_files"), "path", "seconds", "test_files")
    if test_files:
        test_files.sort(key=lambda item: (-item[1], item[0]))
        if metrics["slowest_test_file_seconds"] is None:
            metrics["slowest_test_file_seconds"] = round(test_files[0][1], 2)
        if metrics["test_suite_p95_seconds"] is None:
            p95 = _percentile([sec for _, sec in test_files], 0.95)
            metrics["test_suite_p95_seconds"] = round(p95, 2) if p95 is not None else None
        for path, sec in test_files:
            off = Offender(location=path, detail=f"{sec:.2f}s", sort_value=sec)
            offenders["slowest_test_file_seconds"].append(off)
            offenders["test_suite_p95_seconds"].append(off)

    routes = _parse_named_measurements(data.get("routes"), "route", "bundle_kb", "routes")
    if routes:
        routes.sort(key=lambda item: (-item[1], item[0]))
        if metrics["max_route_bundle_kb"] is None:
            metrics["max_route_bundle_kb"] = round(routes[0][1], 2)
        for route, kb in routes:
            offenders["max_route_bundle_kb"].append(
                Offender(location=route, detail=f"{kb:.2f} KB", sort_value=kb)
            )

    if metrics["build_duration_seconds"] is not None:
        label = str(data.get("build_label") or "build").strip() or "build"
        offenders["build_duration_seconds"].append(
            Offender(
                location=label,
                detail=f"{metrics['build_duration_seconds']:.2f}s",
                sort_value=float(metrics["build_duration_seconds"]),
            )
        )
    return metrics, offenders


def load_ratchets(ratchets_path: pathlib.Path, allow_missing: bool) -> tuple[dict[str, int | float] | None, str]:
    if not ratchets_path.exists():
        if allow_missing:
            return None, "missing_report_only"
        raise QualityError(f"Ratchet file missing: {ratchets_path}")
    if not ratchets_path.is_file():
        raise QualityError(f"Ratchet path is not a file: {ratchets_path}")
    try:
        data = json.loads(ratchets_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise QualityError(f"Malformed ratchet JSON {ratchets_path}: {exc}") from exc
    if not isinstance(data, dict):
        raise QualityError(f"Ratchet file must be a JSON object: {ratchets_path}")
    if "schema_version" in data:
        sv = data["schema_version"]
        if isinstance(sv, bool) or sv != SCHEMA_VERSION:
            raise QualityError(f"Unsupported ratchet schema_version {sv!r}; expected {SCHEMA_VERSION}")
    raw_ceilings = data.get("ceilings")
    if not isinstance(raw_ceilings, dict):
        raise QualityError(f"Ratchet file must contain a 'ceilings' object: {ratchets_path}")
    ceilings: dict[str, int | float] = {}
    for metric, value in raw_ceilings.items():
        if metric not in METRIC_META:
            raise QualityError(f"Unknown ratchet metric {metric!r} in {ratchets_path}")
        if not _is_finite_number(value) or float(value) < 0:
            raise QualityError(f"Ratchet ceiling for {metric!r} must be a non-negative finite number")
        if METRIC_META[metric]["kind"] == "int":
            if isinstance(value, float) or isinstance(value, bool):
                raise QualityError(f"Ratchet ceiling for integer metric {metric!r} must be an integer")
            ceilings[metric] = int(value)
        else:
            ceilings[metric] = float(value)
    return ceilings, "loaded"


def propose_tightened_ceilings(
    ceilings: dict[str, int | float],
    metrics: dict[str, int | float | None],
) -> tuple[dict[str, int | float], list[dict[str, Any]]]:
    proposed: dict[str, int | float] = {}
    tightened: list[dict[str, Any]] = []
    for metric, ceiling in ceilings.items():
        measured = metrics.get(metric)
        if measured is None or ceiling <= 0 or measured >= ceiling:
            proposed[metric] = ceiling
            continue
        improvement = (float(ceiling) - float(measured)) / float(ceiling)
        if improvement + TIGHTEN_EPSILON >= TIGHTEN_MIN_IMPROVEMENT:
            if METRIC_META[metric]["kind"] == "int":
                new_val: int | float = int(measured)
            else:
                new_val = round(float(measured), 2)
            # Enforce strict monotonicity: never exceed the old ceiling.
            if new_val < ceiling:
                proposed[metric] = new_val
                tightened.append({
                    "metric": metric,
                    "old_ceiling": ceiling,
                    "new_ceiling": new_val,
                    "measured": measured,
                    "improvement_pct": round(improvement * 100.0, 2),
                })
                continue
        proposed[metric] = ceiling
    return proposed, tightened


def evaluate(
    repo_root: pathlib.Path,
    ratchets_path: pathlib.Path,
    timings_path: pathlib.Path | None,
    report_only: bool,
    propose_tighten: bool,
) -> tuple[dict[str, Any], int]:
    allow_missing = report_only
    ceilings, ratchets_status = load_ratchets(ratchets_path, allow_missing=allow_missing)
    scan = scan_repository(repo_root)
    timing_metrics, timing_offenders = load_timings(timings_path)

    metrics: dict[str, int | float | None] = {**scan.metrics, **timing_metrics}
    offenders: dict[str, list[Offender]] = {**scan.offenders, **timing_offenders}

    statuses: dict[str, str] = {}
    findings: list[dict[str, Any]] = []
    design_advisories: list[dict[str, Any]] = []

    for metric in ALL_METRICS:
        meta = METRIC_META[metric]
        measured = metrics[metric]
        if measured is None:
            statuses[metric] = STATUS_NOT_MEASURED
            continue
        if ceilings is None or metric not in ceilings:
            statuses[metric] = STATUS_REPORT_ONLY
            if meta["routing"] == ROUTING_DIGEST_ONLY and measured > 0:
                affected_files = len({o.location.rsplit(":", 1)[0] for o in offenders[metric]})
                design_advisories.append({
                    "metric": metric,
                    "routing": ROUTING_DIGEST_ONLY,
                    "current_value": measured,
                    "affected_files": affected_files,
                    "top_offenders": [o.to_dict() for o in offenders[metric][:TOP_OFFENDERS_LIMIT]],
                })
            continue
        ceiling = ceilings[metric]
        if float(measured) > float(ceiling):
            statuses[metric] = STATUS_BREACH
            finding = {
                "metric": metric,
                "status": STATUS_BREACH,
                "baseline_ceiling": ceiling,
                "current_value": measured,
                "routing": meta["routing"],
                "category": meta["category"],
                "offenders": [o.to_dict() for o in offenders[metric][:TOP_OFFENDERS_LIMIT]],
            }
            findings.append(finding)
            if meta["routing"] == ROUTING_DIGEST_ONLY:
                affected_files = len({o.location.rsplit(":", 1)[0] for o in offenders[metric]})
                design_advisories.append({
                    "metric": metric,
                    "routing": ROUTING_DIGEST_ONLY,
                    "baseline_ceiling": ceiling,
                    "current_value": measured,
                    "affected_files": affected_files,
                    "top_offenders": finding["offenders"],
                })
        else:
            statuses[metric] = STATUS_PASS

    auto_file_count = sum(1 for f in findings if f["routing"] == ROUTING_AUTO_FILE)
    digest_only_count = sum(1 for f in findings if f["routing"] == ROUTING_DIGEST_ONLY)

    payload: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "repo_root": str(repo_root),
        "ratchets_path": str(ratchets_path),
        "ratchets_status": ratchets_status,
        "mode": "report_only" if report_only else "enforce",
        "files_scanned": scan.files_scanned,
        "metrics": metrics,
        "ceilings": ceilings if ceilings is not None else {},
        "statuses": statuses,
        "findings": findings,
        "design_advisories": design_advisories,
        "breach_count": len(findings),
        "auto_file_count": auto_file_count,
        "digest_only_count": digest_only_count,
    }

    if propose_tighten:
        base_ceilings = ceilings if ceilings is not None else {}
        proposed, tightened = propose_tightened_ceilings(base_ceilings, metrics)
        payload["proposed_ceilings"] = proposed
        payload["tightened"] = tightened

    exit_code = 0 if (report_only or not findings) else 1
    return payload, exit_code


def format_human_report(payload: dict[str, Any]) -> str:
    lines = [
        f"Code quality ratchet check ({payload['mode']}): {payload['repo_root']}",
        f"Files scanned: {payload['files_scanned']} | Ratchets: {payload['ratchets_status']}",
    ]
    ceilings = payload["ceilings"]
    for metric in ALL_METRICS:
        val = payload["metrics"][metric]
        status = payload["statuses"][metric]
        val_str = "n/a" if val is None else str(val)
        ceil_str = str(ceilings[metric]) if metric in ceilings else "-"
        lines.append(f"  {metric:28s} value={val_str:>8s}  ceiling={ceil_str:>8s}  status={status}")

    if payload["findings"]:
        lines.append("")
        lines.append(f"Breaches ({payload['breach_count']} total: {payload['auto_file_count']} auto_file, {payload['digest_only_count']} digest_only):")
        for finding in payload["findings"]:
            lines.append(
                f"  [{finding['routing']}] {finding['metric']}: {finding['current_value']} > {finding['baseline_ceiling']}"
            )
            for off in finding["offenders"]:
                detail = f" ({off['detail']})" if "detail" in off else ""
                lines.append(f"    - {off['location']}{detail}")

    if "tightened" in payload:
        lines.append("")
        if payload["tightened"]:
            lines.append("Proposed tightened ceilings:")
            for item in payload["tightened"]:
                lines.append(
                    f"  {item['metric']}: {item['old_ceiling']} -> {item['new_ceiling']} "
                    f"(measured={item['measured']}, -{item['improvement_pct']}%)"
                )
        else:
            lines.append("Proposed tightened ceilings: none (no metric improved by >= 15%)")
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Evaluate per-repo code quality, design rot, and speed metrics against monotonic ratchets."
    )
    parser.add_argument("--repo-root", default=".", help="Path to the git repository root (default: .)")
    parser.add_argument(
        "--ratchets",
        default=None,
        help=f"Path to ratchet JSON (default: <repo-root>/{DEFAULT_RATCHETS_REL})",
    )
    parser.add_argument(
        "--timings-json",
        default=None,
        help="Optional JSON snapshot containing test, build, and bundle timing metrics",
    )
    parser.add_argument("--json", action="store_true", help="Emit JSON output")
    parser.add_argument(
        "--report-only",
        action="store_true",
        help="Exit 0 even when the ratchet file is missing or metrics exceed ceilings",
    )
    parser.add_argument(
        "--propose-tighten",
        action="store_true",
        help="Propose strictly lower ceilings whenever measured values beat ceilings by >= 15%%",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    repo_root = pathlib.Path(args.repo_root).resolve()
    ratchets_path = (
        pathlib.Path(args.ratchets).resolve()
        if args.ratchets is not None
        else repo_root / DEFAULT_RATCHETS_REL
    )
    timings_path = pathlib.Path(args.timings_json).resolve() if args.timings_json is not None else None
    try:
        payload, exit_code = evaluate(
            repo_root=repo_root,
            ratchets_path=ratchets_path,
            timings_path=timings_path,
            report_only=args.report_only,
            propose_tighten=args.propose_tighten,
        )
    except QualityError as exc:
        if args.json:
            print(json.dumps({"error": str(exc)}, indent=2))
        else:
            print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(payload, indent=2))
    else:
        print(format_human_report(payload))
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
