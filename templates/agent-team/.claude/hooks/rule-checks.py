#!/usr/bin/env python3
"""Mechanical CLAUDE.md and AGENTS.md rules, checked instead of only written down.

One hook, registered once per event (PreToolUse on Bash|Write|Edit|MultiEdit, PostToolUse on Write|Edit|MultiEdit).

PreToolUse Bash: `gh pr|issue create|edit|comment` is denied when its title, body or body file
  names the assistant product, or has a "Test plan" heading.
PreToolUse Bash: `gh pr create` (drafts too; skipped for --fill with no body) and `gh pr edit` with a
  body are denied when script/pr-body-gate.py finish_block_reason or the repo's bin/check-pr-body.sh
  rejects the body (#2805). A body the hook cannot read (a shell variable, a pipe) is let through.
PreToolUse Write|Edit: an edit to CHANGELOG.md is denied when the repo has changelog.d/.
PostToolUse Write|Edit: a warning for a spaced dash between two words in written markdown
  (outside code), and for an AGENTS.md over 200 lines.

Anything unexpected exits 0 and lets the call through: this is a seatbelt, not a gate. The one
exception is bin/check-pr-body.sh failing or timing out, which denies, since the body went unchecked.
"""
import importlib.util
import json
import os
import re
import shlex
import signal
import subprocess
import sys

GH_TEXT = re.compile(r"(^|[;&|(]\s*|\s)gh\s+(pr|issue)\s+(create|edit|comment)\b")
PRODUCT = re.compile("claude" + r"[\s-]*code", re.I)
TEST_PLAN = re.compile(r"^\s*(#{1,6}\s*|\*\*)test\s+plan\b", re.I | re.M)
DASH = re.compile(r"(?<=\w) (?:—|–|-) (?=\w)")
FENCE = re.compile(r"^\s*(```|~~~)")
INLINE_CODE = re.compile(r"`[^`\n]*`")
AGENTS_LIMIT = 200
GH_PR_BODY = re.compile(r"(^|[;&|(]\s*|\s)gh\s+pr\s+(create|edit)\b")
HEREDOC = re.compile(r"<<-?[ \t]*(['\"]?)(\w+)\1[^\n]*\n(.*?)\n[ \t]*\2[ \t]*(?=\n|\)|$)", re.S)
HEREDOC_REF = re.compile(r"__HEREDOC(\d+)__")
CAT_FILE = re.compile(r"^\$\((?:cat\s+|<\s*)([^\s$()`]+)\s*\)$")
OPERATORS = ("&&", "||", ";", "|", "&", "(", ")")
BODY_FLAGS = ("--body", "-b", "--body-file", "-F")
BUILDER_EXAMPLE = ("Valid example: 'Builder: agent=claude model=opus' "
                   "(agent is the provider: claude, antigravity, grok or cursor).")


def emit(event, **fields):
    print(json.dumps({"hookSpecificOutput": dict(hookEventName=event, **fields)}))


def deny(reason):
    emit("PreToolUse", permissionDecision="deny", permissionDecisionReason=reason)


def body_files(command, cwd):
    try:
        tokens = shlex.split(command, posix=True)
    except ValueError:
        tokens = command.split()
    paths = []
    for i, t in enumerate(tokens):
        value = None
        if t in ("--body-file", "-F") and i + 1 < len(tokens):
            value = tokens[i + 1]
        elif t.startswith("--body-file="):
            value = t.split("=", 1)[1]
        if value and value != "-":
            paths.append(os.path.join(cwd, os.path.expanduser(value)))
    return paths


def gh_pr_args(command):
    """Verb and arguments of the first `gh pr create|edit` in command, plus the heredoc texts it holds."""
    heredocs = []

    def hold(match):
        heredocs.append(match.group(3))
        return "<< __HEREDOC%d__" % (len(heredocs) - 1)

    lexer = shlex.shlex(HEREDOC.sub(hold, command), posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    tokens = list(lexer)
    for i in range(len(tokens) - 2):
        if tokens[i:i + 2] == ["gh", "pr"] and tokens[i + 2] in ("create", "edit"):
            args = []
            for t in tokens[i + 3:]:
                if t in OPERATORS:
                    break
                args.append(t)
            return tokens[i + 2], args, heredocs
    return None, [], heredocs


def read_file(path, cwd):
    try:
        with open(os.path.join(cwd, os.path.expanduser(path)), errors="replace") as f:
            return f.read()
    except OSError:
        return None


def resolve_body(flag, value, args, heredocs, cwd):
    """The body text a body flag gives, or None when it comes from somewhere the hook cannot see."""
    held = HEREDOC_REF.search(value)
    if held:
        return heredocs[int(held.group(1))]
    if flag in ("--body-file", "-F"):
        if value != "-":
            return read_file(value, cwd)
        stdin = [args[j + 1] for j in range(len(args) - 1) if args[j] == "<<" and HEREDOC_REF.fullmatch(args[j + 1])]
        return heredocs[int(HEREDOC_REF.fullmatch(stdin[0]).group(1))] if stdin else None
    cat = CAT_FILE.match(value)
    if cat:
        return read_file(cat.group(1), cwd)
    return None if "$" in value or "`" in value else value


def pr_body(command, cwd):
    """(True, body) when the PR body is gated (body None when unreadable), (False, None) when not."""
    verb, args, heredocs = gh_pr_args(command)
    if verb is None:
        return False, None
    found, body = False, None
    for i, t in enumerate(args):
        flag, value = t.split("=", 1) if t.startswith("--") and "=" in t else (t, None)
        if flag not in BODY_FLAGS:
            continue
        if value is None:
            if i + 1 >= len(args):
                continue
            value = args[i + 1]
        found = True
        body = resolve_body(flag, value, args, heredocs, cwd)
    if found:
        return True, body
    if verb == "edit" or any(a.split("=", 1)[0] in ("--fill", "--fill-first", "--fill-verbose") for a in args):
        return False, None
    return True, ""


def repo_root(cwd):
    path = os.path.abspath(cwd)
    while not os.path.exists(os.path.join(path, ".git")):
        parent = os.path.dirname(path)
        if parent == path:
            return None
        path = parent
    return path


def gate_reason(body):
    dotfiles = os.environ.get("DOTFILES_DIR") or os.path.expanduser("~/dotfiles")
    path = os.environ.get("PR_BODY_GATE") or os.path.join(dotfiles, "script", "pr-body-gate.py")
    if not os.path.isfile(path):
        return None
    spec = importlib.util.spec_from_file_location("pr_body_gate", path)
    gate = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(gate)
    return gate.finish_block_reason(body)


def repo_check_output(body, cwd):
    """What the repo's bin/check-pr-body.sh printed when it rejected the body, else None."""
    root = repo_root(cwd)
    script = os.path.join(root, "bin", "check-pr-body.sh") if root else None
    if not script or not os.path.isfile(script):
        return None
    proc = subprocess.Popen(["bash", script, "-"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True, cwd=root, start_new_session=True)
    try:
        output, _ = proc.communicate(body, timeout=5)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()
        return "bin/check-pr-body.sh timed out after 5s, so the body was not checked."
    if proc.returncode == 0:
        return None
    return output.strip() or "bin/check-pr-body.sh exited %d" % proc.returncode


def check_pr_body(command, cwd):
    gated, body = pr_body(command, cwd)
    if not gated or body is None:
        return
    reason = gate_reason(body)
    if reason:
        deny("PR body rejected by pr-body-gate.py before the PR was sent: %s. %s" % (reason, BUILDER_EXAMPLE))
        return
    output = repo_check_output(body, cwd)
    if output:
        deny("PR body rejected by bin/check-pr-body.sh before the PR was sent:\n" + output)


def check_bash(data):
    command = data.get("tool_input", {}).get("command", "")
    if "gh" not in command or not GH_TEXT.search(command):
        return
    cwd = data.get("cwd") or os.getcwd()
    text = command
    for path in body_files(command, cwd):
        try:
            with open(path, errors="replace") as f:
                text += "\n" + f.read()
        except OSError:
            pass
    if PRODUCT.search(text):
        deny("PR and issue text never names the assistant product name (CLAUDE.md, Using GitHub). Remove it and retry.")
    elif TEST_PLAN.search(text):
        deny('PR text has no "Test plan" section (CLAUDE.md, Using GitHub). Remove that heading and retry.')
    elif GH_PR_BODY.search(command):
        check_pr_body(command, cwd)


def file_path(data):
    path = data.get("tool_input", {}).get("file_path", "")
    return path if os.path.isabs(path) else os.path.join(data.get("cwd") or os.getcwd(), path)


def check_changelog(data):
    path = file_path(data)
    if os.path.basename(path) == "CHANGELOG.md" and os.path.isdir(os.path.join(os.path.dirname(path), "changelog.d")):
        deny("Never edit CHANGELOG.md in a PR. Add a changelog.d/<issue>-<slug>.md fragment instead.")


def dash_lines(text):
    lines, in_fence = [], False
    for n, line in enumerate(text.splitlines(), 1):
        if FENCE.match(line):
            in_fence = not in_fence
        elif not in_fence and DASH.search(INLINE_CODE.sub("", line)):
            lines.append(n)
    return lines


def edited_dash_lines(path, tool_input):
    """Dash lines of an Edit or MultiEdit, numbered and fenced by the whole file on disk."""
    if "new_string" in tool_input:
        pieces = [tool_input["new_string"]]
    else:
        pieces = [e.get("new_string", "") for e in tool_input.get("edits", [])]
    try:
        with open(path, errors="replace") as f:
            full = f.read()
    except OSError:
        return [n for piece in pieces for n in dash_lines(piece)]
    file_dashes = set(dash_lines(full))
    lines = []
    for piece in pieces:
        if not piece:
            continue
        piece_dashes = [i for i, line in enumerate(piece.splitlines()) if DASH.search(INLINE_CODE.sub("", line))]
        starts = [m.start() for m in re.finditer(re.escape(piece), full)]
        if not starts:
            lines.extend(dash_lines(piece))
        for start in starts:
            first = full.count("\n", 0, start) + 1
            lines.extend(first + i for i in piece_dashes if first + i in file_dashes)
    return sorted(set(lines))


def check_written(data):
    tool_input = data.get("tool_input", {})
    path = file_path(data)
    notes = []
    if path.endswith(".md"):
        lines = dash_lines(tool_input["content"]) if "content" in tool_input else edited_dash_lines(path, tool_input)
        if lines:
            shown = ", ".join(str(n) for n in lines[:10])
            notes.append(f"{os.path.basename(path)} line {shown}: a dash is used as punctuation. "
                         "Docs use periods, commas or parentheses instead (CLAUDE.md, Writing docs).")
    if os.path.basename(path) == "AGENTS.md":
        count = len(tool_input["content"].splitlines()) if "content" in tool_input else 0
        if not count:
            try:
                with open(path, errors="replace") as f:
                    count = sum(1 for _ in f)
            except OSError:
                pass
        if count > AGENTS_LIMIT:
            notes.append(f"AGENTS.md has {count} lines, over the {AGENTS_LIMIT} limit. Move area specific text to docs/<area>/<topic>.md behind a pointer.")
    if notes:
        emit("PostToolUse", additionalContext=" ".join(notes))


def main():
    try:
        data = json.load(sys.stdin)
        event, tool = data.get("hook_event_name"), data.get("tool_name")
        if event == "PreToolUse" and tool == "Bash":
            check_bash(data)
        elif event == "PreToolUse" and tool in ("Write", "Edit", "MultiEdit"):
            check_changelog(data)
        elif event == "PostToolUse" and tool in ("Write", "Edit", "MultiEdit"):
            check_written(data)
    except Exception:
        pass


main()
