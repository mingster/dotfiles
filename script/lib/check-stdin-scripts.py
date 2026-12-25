#!/usr/bin/env python3
"""Find scripts that wait on stdin without warning (#2995). team-audit.sh does not run this yet (#2999).

Usage: check-stdin-scripts.py <repo root>...

An agent that runs `check-thing.ts /path/to/file` hangs when the script ignores the path and reads stdin. Every
Python, JavaScript, TypeScript and shell script under bin/ and script/ that reads all of stdin is reported, unless it
  (a) opens a file named by a positional argument,
  (b) exits non-zero when stdin is a terminal (isTTY, isatty or [ -t 0 ]), or
  (c) is on the allowlist: FILTERS below for this repo, or one `<path> <reason>` per line in script/stdin-filters.list
      of any other repo. Only a script that is always fed by a pipe or a hook belongs there.

Each finding is one "F<TAB>detail" line, each file that could not be checked one "W<TAB>detail" line. Exit 1 when there
is a finding, 0 when there is none (a W line alone is still 0), 2 on a usage error or when a repo root is missing or
unreadable (the other roots are still checked). This reads source text and runs nothing: a `while read` loop, and
Python or JavaScript written inside a shell script, are not looked at.
"""
from __future__ import annotations

import ast
import os
import pathlib
import re
import sys

LIST_FILE = "script/stdin-filters.list"
SELF = "script/lib/check-stdin-scripts.py"  # only this repo has it, so FILTERS applies only here
FILTERS = {
    "script/approval-write.sh": "the owner approval script pipes the JSON in through sudo",
    "script/count-agents.sh": "reads stdin only when --stdin asks for it, any other argument exits 2",
    "script/pr-body-gate.py": "check-pr-body.sh pipes the body in, any positional argument exits 2",
    "script/pr-tier.py": "ship.sh pipes the gh file list in",
    "script/receipt-state.py": "a pipe feeds it the PR JSON, an extra argument exits 2",
    "script/red-gate.py": "ship.sh pipes the output in, a terminal reads as empty, an extra argument exits 2",
    "script/self-regression-daily-brief.py": "the daily precheck pipes the audit in, an extra argument exits 2",
    "script/support-bot-digest.py": "the support bot pipes the JSON in, an extra argument exits 2",
    "script/support-bot-policy.py": "the support bot pipes the JSON in, an extra argument exits 2",
    "script/usage-gate-hook.py": "agent hook, the harness writes the tool call to stdin",
    "script/usage-gate.py": "only banner and exhausted read stdin, the worker scripts pipe the screen in",
}

LANGUAGES = {".py": "python", ".sh": "shell", ".bash": "shell",
             **dict.fromkeys((".ts", ".tsx", ".mts", ".cts", ".js", ".mjs", ".cjs"), "js")}
SHEBANGS = ((r"python", "python"), (r"\b(?:bun|node|deno|tsx)\b", "js"), (r"\b(?:ba|z|k|da)?sh\b", "shell"))
SKIP_DIRS = {"node_modules", "tests", "test", "__tests__", "fixtures", "__pycache__"}
SKIP_FILE = re.compile(r"\.(?:test|spec)\.|^test_|_test\.|\.d\.ts$")

JS_READ = re.compile(r"""\bBun\.stdin\b|\bprocess\.stdin\b(?!\s*\??\.\s*(?:isTTY|setRawMode|unref|pause|fd)\b)
                         |\breadFileSync\(\s*(?:0\b|process\.stdin\.fd\b|["'`]/dev/stdin)
                         |\bBun\.file\(\s*(?:0\b|["'`]/dev/stdin)""", re.X)
JS_POSITIONAL = re.compile(r"""\b(?:argv|args)\[\d|\bargv\.slice\(\d\)(?:\[\d|\.(?:at|find|filter|shift)\()
                               |\bargs\.(?:at|find|filter|shift)\(|\bpositionals\b|\]\s*=\s*(?:process\.|Bun\.)?arg[vs]\b""", re.X)
JS_OPEN = re.compile(r"""\b(?:readFileSync|readFile|createReadStream|Bun\.file)\(\s*(?!0\b|["'`)]|process\.stdin)""")
JS_TTY = re.compile(r"isTTY\b.{0,300}?(?:\bexit\(\s*[1-9]|\bexitCode\s*=\s*[1-9]|\bthrow\b)", re.S)

SH_READ = re.compile(r"""(?:^|[;&(`!]|\|\||\b(?:then|do|else|exec)\b|=)[ \t]*cat(?:[ \t]+(?:-|/dev/stdin))?[ \t]*(?=$|[;)`>|&])
                         (?!(?:[^\n;|&]|>&)*<)|\$\([ \t]*<[ \t]*/dev/stdin""", re.X | re.M)
SH_TTY = re.compile(r"(?:\[\[?|\btest)\s+(?:!\s+)?-t\s+0\b.{0,300}?\b(?:(?:exit|return)\s+[1-9]|die\s)", re.S)
SH_ARG = re.compile(r"""\b(\w+)=["']?\$(?:[1-9@*]|\{[1-9@*])""")


def python_reads(tree):
    def is_stdin(node):
        text = ast.unparse(node)
        return text in ("sys.stdin", "sys.stdin.buffer") or re.fullmatch(r"open\((?:0|'/dev/stdin')(?:, .*)?\)", text)

    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            func = node.func
            if isinstance(func, ast.Attribute) and func.attr in ("read", "readlines") and is_stdin(func.value):
                return True
            if any(is_stdin(arg) for arg in node.args):  # json.load(sys.stdin), list(sys.stdin), load(sys.stdin)
                return True
        elif isinstance(node, (ast.For, ast.comprehension)) and is_stdin(node.iter):
            return True
    return False


def python_safe(tree):
    positional = opens = False
    for node in ast.walk(tree):
        if isinstance(node, ast.If) and "isatty()" in ast.unparse(node.test):
            for step in ast.walk(ast.Module(node.body, [])):
                text = ast.unparse(step) if isinstance(step, (ast.Raise, ast.Return, ast.Call)) else ""
                if re.match(r"raise\b|return [1-9]|(?:sys\.|os\._)?exit\((?!0?\))|\w+\.error\(", text):
                    return True
        elif isinstance(node, ast.Subscript) and re.fullmatch(r"(?:sys\.)?argv\[\d+\]|args\[\d+\]", ast.unparse(node)):
            positional = True
        elif isinstance(node, ast.Call):
            name, first = ast.unparse(node.func), node.args[0] if node.args else None
            literal = isinstance(first, ast.Constant)
            if name.endswith(".add_argument") and literal and not str(first.value).startswith("-"):
                # A positional with fixed choices is a subcommand, not a file.
                positional |= not any(word.arg == "choices" for word in node.keywords)
            elif name.endswith((".read_text", ".read_bytes")) or (name in ("open", "io.open") and first and not literal):
                opens = True
    return positional and opens


def js_code(text):
    """The source without comments. Strings stay, so a // inside one is not taken for a comment."""
    return re.sub(r"""("(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`)|//[^\n]*|/\*.*?\*/""",
                  lambda match: match.group(1) or " ", text, flags=re.S)


def shell_code(text):
    """The source without heredoc bodies, comments and single quoted strings, with continued lines joined."""
    lines, kept, at = text.split("\n"), [], 0
    while at < len(lines):
        kept.append(lines[at])
        at += 1
        for delim in re.findall(r"(?<!<)<<-?[ \t]*\\?[\"']?([A-Za-z_]\w*)", kept[-1]):
            end = next((n for n in range(at, len(lines)) if lines[n].strip() == delim), None)
            at = at if end is None else end + 1
    text = "\n".join(kept)
    out, at, double = [], 0, False
    while at < len(text):
        char = text[at]
        if char == "\\":
            out.append(" " if text[at + 1:at + 2] == "\n" else text[at:at + 2])
            at += 2
            continue
        if char == '"':
            double = not double
        elif char == "'" and not double:
            end = text.find("'", at + 1)
            at = len(text) if end < 0 else end + 1
            out.append("''")
            continue
        elif char == "#" and not double and (at == 0 or text[at - 1] in " \t\n;"):
            end = text.find("\n", at)
            at = len(text) if end < 0 else end
            continue
        out.append(char)
        at += 1
    return re.sub(r"\|[ \t]*\n\s*", "| ", "".join(out))


def shell_safe(code):
    if SH_TTY.search(code):
        return True
    names = "|".join([r"[1-9@*]", *sorted(set(SH_ARG.findall(code)))])
    return bool(re.search(rf"""(?:\bcat[ \t]+(?:--[ \t]+)?|(?<!<)<[ \t]*)["']?\$\{{?(?:{names})(?!\w)""", code))


def waits_on_stdin(language, text):
    if language == "python":
        tree = ast.parse(text)
        return python_reads(tree) and not python_safe(tree)
    if language == "js":
        code = js_code(text)
        reads = JS_READ.search(code)
        return bool(reads) and not (JS_TTY.search(code) or (JS_POSITIONAL.search(code) and JS_OPEN.search(code)))
    code = shell_code(text)
    return bool(SH_READ.search(code)) and not shell_safe(code)


def language_of(path, text):
    if path.suffix:
        return LANGUAGES.get(path.suffix)
    first = text.split("\n", 1)[0]
    return next((name for pattern, name in SHEBANGS if first.startswith("#!") and re.search(pattern, first)), None)


def allowlist(root):
    allowed = set(FILTERS) if (root / SELF).is_file() else set()
    if (root / LIST_FILE).is_file():
        for line in (root / LIST_FILE).read_text(encoding="utf-8").splitlines():
            path, _, reason = line.strip().partition(" ")
            if reason.strip() and not path.startswith("#"):
                allowed.add(path)
    return allowed


def scan(root):
    try:
        allowed = allowlist(root)
    except (OSError, ValueError) as exc:
        yield f"W\t{LIST_FILE} in {root} was not read, so its repo was not checked ({type(exc).__name__})"
        return
    for top in ("bin", "script"):
        for path in sorted((root / top).rglob("*")):
            rel = path.relative_to(root)
            if SKIP_DIRS & set(rel.parts[:-1]) or SKIP_FILE.search(path.name) or rel.as_posix() in allowed:
                continue
            if not path.is_file() or path.suffix and path.suffix not in LANGUAGES:
                continue
            try:
                text = path.read_text(encoding="utf-8")
                language = language_of(path, text)
                if language and waits_on_stdin(language, text):
                    yield (f"F\t{rel} in {root} reads all of stdin and ignores a file argument, so it hangs when run by "
                           f"hand. Take a file path, exit non-zero on a terminal, or list a pure filter in {LIST_FILE}")
            except UnicodeDecodeError:
                continue  # a binary
            except (OSError, SyntaxError, ValueError, RecursionError) as exc:
                yield f"W\t{rel} in {root} was not checked ({type(exc).__name__})"


def main(argv):
    if not argv or argv[0].startswith("-"):
        print("Usage: check-stdin-scripts.py <repo root>...", file=sys.stderr)
        return 2
    found = broken = False
    for root in map(pathlib.Path, argv):
        try:
            for folder in (root, *(root / top for top in ("bin", "script") if (root / top).exists())):
                os.listdir(folder)  # rglob finds nothing in a missing or unreadable folder and says nothing
        except OSError as exc:
            print(f"W\t{root} was not checked ({type(exc).__name__})")
            broken = True
            continue
        for line in scan(root):
            print(line)
            found |= line.startswith("F\t")
    return 2 if broken else 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
