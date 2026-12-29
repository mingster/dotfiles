#!/usr/bin/env python3
"""Mechanical CLAUDE.md and AGENTS.md rules, checked instead of only written down.

One hook, registered once per event (PreToolUse on Bash|Write|Edit|MultiEdit, PostToolUse on Write|Edit|MultiEdit).

PreToolUse Bash: `gh pr|issue create|edit|comment` is denied when its title, body or body file
  names the assistant product, or has a "Test plan" heading.
PreToolUse Bash: `gh pr create` (drafts too; skipped for --fill with no body) and `gh pr edit` with a
  body are denied when script/pr-body-gate.py finish_block_reason or the repo's bin/check-pr-body.sh
  rejects the body (#2805). Every such command in a chain or on a later line is checked. A body the
  shell would expand (a variable, command output) or a pipe into --body-file - is let through.
PreToolUse Write|Edit: an edit to CHANGELOG.md is denied when the repo has changelog.d/.
PostToolUse Write|Edit: a warning for a spaced dash between two words in written markdown
  (outside code), and for an AGENTS.md over 200 lines.

Anything unexpected exits 0 and lets the call through: this is a seatbelt, not a gate. The one
exception is pr-body-gate.py raising or bin/check-pr-body.sh failing or timing out, which denies,
since the body went unchecked.
"""
import importlib.machinery
import importlib.util
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import tempfile

GH_TEXT = re.compile(r"(^|[;&|(]\s*|\s)gh\s+(?:pr\s+(?:create|edit|comment|review)|issue\s+(?:create|edit|comment))\b")
PRODUCT = re.compile("claude" + r"[\s-]*code", re.I)
TEST_PLAN = re.compile(r"^\s*(#{1,6}\s*|\*\*)test\s+plan\b", re.I | re.M)
DASH = re.compile(r"(?<=\w) (?:—|–|-) (?=\w)")
FENCE = re.compile(r"^\s*(```|~~~)")
INLINE_CODE = re.compile(r"`[^`\n]*`")
AGENTS_LIMIT = 200
GH_PR_BODY = re.compile(r"(^|[;&|(]\s*|\s)gh\s+pr\s+(create|edit)\b")
GH_COMMENT_OR_REVIEW = re.compile(r"(^|[;&|(]\s*|\s)gh\s+(?:(?:pr|issue)\s+comment|pr\s+review)\b")
GH_ISSUE_CREATE = re.compile(r"(^|[;&|(]\s*|\s)gh\s+issue\s+create\b")
VERDICT_LINE_RE = re.compile(r"(?im)^\s*(?:\*\*)?(?:Review|Verdict|UX-UI-WALK)\s*:\s*\S")
PRIORITY_LABELS = {"p0", "p1", "p2", "p3"}
STATUS_LABELS = {
    "needs-triage", "ready-for-agent", "ready-for-human", "blocked",
    "needs-owner", "needs-elon", "deferred", "tracking",
}
PII_EMAIL_RE = re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b")
PII_PHONE_RE = re.compile(
    r"(?<![A-Za-z0-9-])(?:"
    r"09\d{2}[-\s]?\d{3}[-\s]?\d{3}|"
    r"\+\d{1,3}[-\s]?\d{2,4}[-\s]?\d{3,4}[-\s]?\d{3,4}|"
    r"\(\d{3}\)\s?\d{3}[-\s.]\d{4}|"
    r"0[2-8]-\d{7,8}"
    r")(?![A-Za-z0-9-])"
)
RAW_TOKEN_RE = re.compile(
    r"(?<![A-Za-z0-9_-])(?:"
    r"ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|gho_[A-Za-z0-9]{20,}|"
    r"sk-(?:proj|live|ant|svcacct)-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9]{20,}|"
    r"sk_live_[A-Za-z0-9]{12,}|pk_live_[A-Za-z0-9]{12,}|"
    r"AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{35}|"
    r"Bearer\s+[A-Za-z0-9._~+/=-]{16,}|"
    r"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}|"
    r"-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----)"
)
CONN_STR_RE = re.compile(
    r"\b(?:postgres(?:ql)?|mysql|mariadb|mongodb(?:\+srv)?|redis|rediss|amqp|amqps|mssql|sqlserver)"
    r"://([^/\s:@]+):([^/\s@]+)@([^\s/'\":]+)",
    re.I,
)
LOCAL_DEV_HOSTS = {"localhost", "127.0.0.1", "::1"}
LOCAL_DEV_DEFAULTS = {"postgres", "root", "admin", "dev", "local", "password", "test"}
PLACEHOLDER_SECRET_RE = re.compile(
    r"^(?:<[^>]+>|\.\.\.|\[redacted\]|\$\{?[A-Za-z_][A-Za-z0-9_]*\}?|"
    r"password|pass|pwd|secret|token|changeme|example|dummy|test|xxx+|placeholder|\*+)$",
    re.I,
)
ROLE_LINE_RE = re.compile(r"(?m)^(?:Worker role|Role):\s*([a-z0-9-]+)\b")
HEREDOC_DELIM = re.compile(r"(-?)[ \t]*(\\?)(['\"]?)([\w.-]+)\3")
CAT_HEREDOC = re.compile(r"\$\(\s*cat\s*<<(-?)[ \t]*(\\?)(['\"]?)([\w.-]+)\3[ \t]*\n")
ANSI_C_ESCAPE = re.compile(r"\\(.)", re.S)
CAT_FILE = re.compile(r"^\$\((?:cat\s+|<\s*)(['\"]?)([^\s$()`'\"]+)\1\s*\)$")
ASSIGNMENT = re.compile(r"[A-Za-z_]\w*=")
KEYWORDS = ("then", "do", "else", "!", "{", "time")
OPERATORS = ("<<<", "&>>", "&&", "||", "<<", ">>", ">&", "<&", "&>", ">|")
REDIRECTS = ("<<<", "&>>", "<<", "<", ">", ">>", ">&", "<&", "&>", ">|")
VALUE_FLAGS = ("--title", "-t", "--base", "-B", "--head", "-H", "--label", "-l", "--assignee", "-a",
               "--reviewer", "-r", "--milestone", "-m", "--project", "-p", "--template", "-T", "--repo", "-R",
               "--recover", "--add-label", "--remove-label", "--add-reviewer", "--remove-reviewer",
               "--add-assignee", "--remove-assignee", "--add-project", "--remove-project")
BODY_FLAGS = ("--body", "-b", "--body-file", "-F")
FILL_FLAGS = ("--fill", "--fill-first", "--fill-verbose", "-f")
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


def heredoc_body(text, i, dash, delim, paren=False):
    """(body, end): the heredoc body starting at text[i] and the index just past its delimiter.

    With paren, a delimiter followed by `)` on its line also ends it, as inside `$(...)`.
    An unclosed heredoc runs to the end of the command."""
    body = []
    while i < len(text):
        end = text.find("\n", i)
        end = len(text) if end < 0 else end
        start = i + (len(text[i:end]) - len(text[i:end].lstrip("\t")) if dash else 0)
        line = text[start:end]
        if line == delim and not paren:
            return "".join(body), min(end + 1, len(text))
        if line == delim or (paren and line.startswith(delim) and line[len(delim):].lstrip(" \t").startswith(")")):
            return "".join(body), start + len(delim)
        body.append(line + "\n")
        i = end + 1
    return "".join(body), len(text)


def cat_heredoc(text, i):
    """(body, expands, end) for `$(cat <<DELIM ... DELIM)` starting at text[i], else None."""
    m = CAT_HEREDOC.match(text, i)
    if not m:
        return None
    body, j = heredoc_body(text, m.end(), m.group(1), m.group(4), paren=True)
    close = re.compile(r"\s*\)").match(text, j)
    if not close:
        return None
    return body.rstrip("\n"), not (m.group(2) or m.group(3)) and bool(re.search(r"[$`]", body)), close.end()


def skip_dquote(text, j):
    """Index just past the double quoted string starting at text[j]."""
    k = j + 1
    while text[k] != '"':
        k = skip_subst(text, k) if text[k] == "`" or text.startswith("$(", k) else k + (2 if text[k] == "\\" else 1)
    return k + 1


def skip_subst(text, i):
    """Index just past the `$(...)` or backtick substitution starting at text[i]. An unclosed one raises."""
    if text[i] == "`":
        j = i + 1
        while text[j] != "`":
            j += 2 if text[j] == "\\" else 1
        return j + 1
    depth, j = 0, i + 1
    while True:
        c = text[j]
        if c == "\\":
            j += 2
        elif c == "'":
            j = text.index("'", j + 1) + 1
        elif c == '"':
            j = skip_dquote(text, j)
        elif c == "`" or text.startswith("$(", j):
            j = skip_subst(text, j)
        else:
            depth += {"(": 1, ")": -1}.get(c, 0)
            j += 1
            if depth == 0:
                return j


def shell_words(text):
    """(word, expands) for each shell word, quotes removed; separators and redirections come as (op, None).

    expands is True when the shell would change the word: a $ or backtick that is not escaped and not
    inside single quotes. A `<<DELIM` outside quotes and comments is a heredoc: the word after its
    ("<<", None) is the body, read from the lines after the command line. `$(cat <<DELIM ... DELIM)`
    is read as its body; any other `$(...)` or backtick substitution stays whole in its word. An
    unterminated quote raises, which lets the call through."""
    out, buf, expands, started, pending, i, n = [], [], False, False, [], 0, len(text)
    while i < n:
        c = text[i]
        if c == "\\" and i + 1 < n:
            if text[i + 1] != "\n":
                buf.append(text[i + 1])
                started = True
            i += 2
        elif c == "'":
            end = text.index("'", i + 1)
            buf.append(text[i + 1:end])
            started, i = True, end + 1
        elif c == '"':
            i += 1
            while text[i] != '"':
                held = cat_heredoc(text, i) if text[i] == "$" else None
                if held:
                    buf.append(held[0])
                    expands, i = expands or held[1], held[2]
                    continue
                if text[i] == "`" or text.startswith("$(", i):
                    end = skip_subst(text, i)
                    buf.append(text[i:end])
                    expands, i = True, end
                    continue
                if text[i] == "\\" and text[i + 1] in '$`"\\\n':
                    if text[i + 1] != "\n":
                        buf.append(text[i + 1])
                    i += 2
                    continue
                expands = expands or text[i] in "$`"
                buf.append(text[i])
                i += 1
            started, i = True, i + 1
        elif c == "#" and not started:
            while i < n and text[i] != "\n":
                i += 1
        elif c in " \t\n;&|()<>":
            if started:
                out.append(("".join(buf), expands))
                buf, expands, started = [], False, False
            if c in " \t":
                i += 1
                continue
            op = next(o for o in OPERATORS + (c,) if text.startswith(o, i))
            out.append((op, None))
            i += len(op)
            delim = HEREDOC_DELIM.match(text, i) if op == "<<" else None
            if delim:
                out.append(None)
                pending.append((len(out) - 1, delim.group(1), delim.group(4), delim.group(2) or delim.group(3)))
                i = delim.end()
            elif op == "\n":
                for at, dash, word, quoted in pending:
                    body, i = heredoc_body(text, i, dash, word)
                    out[at] = (body, not quoted and bool(re.search(r"[$`]", body)))
                pending = []
        else:
            held = cat_heredoc(text, i) if c == "$" else None
            if held:
                buf.append(held[0])
                expands, started, i = expands or held[1], True, held[2]
                continue
            if c == "`" or text.startswith("$(", i):
                end = skip_subst(text, i)
                buf.append(text[i:end])
                expands, started, i = True, True, end
                continue
            if text.startswith("$'", i):
                end = i + 2
                while text[end] != "'":
                    end += 2 if text[end] == "\\" else 1
                buf.append(ANSI_C_ESCAPE.sub(lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)),
                                             text[i + 2:end]))
                started, i = True, end + 1
                continue
            expands = expands or c in "$`"
            buf.append(c)
            started, i = True, i + 1
    if started:
        out.append(("".join(buf), expands))
    for at, _, _, _ in pending:
        out[at] = ("", False)
    return out


def at_command_start(words, i):
    """True when words[i] is where a command name goes: after a separator, a keyword or VAR=value."""
    j = i - 1
    while j >= 0 and words[j][1] is not None and (ASSIGNMENT.match(words[j][0]) or words[j][0] in KEYWORDS):
        j -= 1
    return j < 0 or (words[j][1] is None and words[j][0] not in REDIRECTS)


def gh_pr_commands(command):
    """(verb, args) of every `gh pr create|edit` in command, args as shell_words pairs."""
    words = shell_words(command)
    found = []
    for i in range(len(words) - 2):
        if (words[i] == ("gh", False) and words[i + 1] == ("pr", False) and words[i + 2][1] is not None
                and words[i + 2][0] in ("create", "edit") and at_command_start(words, i)):
            args = []
            for word in words[i + 3:]:
                if word[1] is None and word[0] not in REDIRECTS:
                    break
                args.append(word)
            found.append((words[i + 2][0], args))
    return found


def read_file(path, cwd):
    try:
        with open(os.path.join(cwd, os.path.expanduser(path)), errors="replace") as f:
            return f.read()
    except OSError:
        return None


def resolve_body(flag, value, expands, args, cwd):
    """The body text a body flag gives, or None when it comes from somewhere the hook cannot see."""
    if flag in ("--body-file", "-F"):
        if value != "-":
            return None if expands else read_file(value, cwd)
        stdin = [args[j + 1] for j in range(len(args) - 1) if args[j] == ("<<", None)]
        return stdin[-1][0] if stdin and not stdin[-1][1] else None
    cat = CAT_FILE.match(value)
    if cat:
        return read_file(cat.group(2), cwd)
    return None if expands else value


def pr_body(verb, args, cwd):
    """(True, body) when the PR body is gated (body None when unreadable), (False, None) when not."""
    found, fill, body, i = False, False, None, 0
    while i < len(args):
        t, expands = args[i]
        i += 1
        if expands is None or (i > 1 and args[i - 2][1] is None):
            continue
        if t[:2] in ("-b", "-F") and len(t) > 2 and t[2] != "=":
            flag, value = t[:2], t[2:]
        else:
            flag, value = t.split("=", 1) if t.startswith("-") and "=" in t else (t, None)
        fill = fill or flag in FILL_FLAGS
        if flag in VALUE_FLAGS and value is None:
            i += 1
            continue
        if flag not in BODY_FLAGS:
            continue
        if value is None:
            if i >= len(args):
                continue
            value, expands = args[i]
            i += 1
        found = True
        body = resolve_body(flag, value, expands, args, cwd)
    if found:
        return True, body
    if verb == "edit" or fill:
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
    loader = importlib.machinery.SourceFileLoader("pr_body_gate", path)
    gate = importlib.util.module_from_spec(importlib.util.spec_from_loader("pr_body_gate", loader))
    loader.exec_module(gate)
    return gate.finish_block_reason(body)


def repo_check_output(body, cwd):
    """What the repo's bin/check-pr-body.sh printed when it rejected the body, else None."""
    root = repo_root(cwd)
    script = os.path.join(root, "bin", "check-pr-body.sh") if root else None
    if not script or not os.path.isfile(script):
        return None
    with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as f:
        path = f.name
    try:
        with open(path, "w", encoding="utf-8", errors="replace") as f:
            f.write(body)
        proc = subprocess.Popen(["bash", script, path], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, errors="replace", cwd=root, start_new_session=True)
        try:
            output, _ = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.communicate()
            return "bin/check-pr-body.sh timed out after 5s, so the body was not checked."
    finally:
        os.unlink(path)
    if proc.returncode == 0:
        return None
    return output.strip() or "bin/check-pr-body.sh exited %d" % proc.returncode


def check_pr_body(command, cwd):
    for verb, args in gh_pr_commands(command):
        gated, body = pr_body(verb, args, cwd)
        if not gated or body is None:
            continue
        try:
            reason = gate_reason(body)
        except Exception as e:
            deny("pr-body-gate.py failed (%s: %s), so the PR body was not checked." % (type(e).__name__, e))
            return
        if reason:
            deny("PR body rejected by pr-body-gate.py before the PR was sent: %s. %s" % (reason, BUILDER_EXAMPLE))
            return
        try:
            output = repo_check_output(body, cwd)
        except Exception as e:
            output = "bin/check-pr-body.sh could not run (%s), so the body was not checked." % e
        if output:
            deny("PR body rejected by bin/check-pr-body.sh before the PR was sent:\n" + output)
            return


def session_role(data):
    """Best-effort role from transcript brief or WORKER_ROLE env."""
    env_role = (os.environ.get("WORKER_ROLE") or "").strip().lower()
    if env_role:
        return "coordinator" if env_role == "elon" else env_role
    path = data.get("transcript_path") if isinstance(data, dict) else ""
    if not isinstance(path, str) or not path:
        return ""
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            raw = fh.read(65536)
    except OSError:
        return ""
    for line in raw.splitlines():
        try:
            obj = json.loads(line)
        except Exception:
            continue
        if not isinstance(obj, dict) or obj.get("type") != "user" or obj.get("isMeta") or obj.get("toolUseResult"):
            continue
        msg = obj.get("message")
        if not isinstance(msg, dict):
            continue
        content = msg.get("content")
        if isinstance(content, list):
            if any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
                continue
            text = "\n".join(b.get("text") for b in content if isinstance(b, dict) and b.get("type") == "text" and isinstance(b.get("text"), str))
        elif isinstance(content, str):
            text = content
        else:
            continue
        if not text:
            continue
        m = ROLE_LINE_RE.search(text)
        if m:
            role = m.group(1).lower()
            return "coordinator" if role == "elon" else role
        return ""
    return ""


def gh_subcommands(command, noun, verbs):
    """(verb, args) for every `gh <noun> <verb>` in command position."""
    try:
        words = shell_words(command)
    except ValueError:
        return []
    found = []
    for i in range(len(words) - 2):
        if (words[i] == ("gh", False) and words[i + 1] == (noun, False)
                and words[i + 2][1] is not None and words[i + 2][0] in verbs
                and at_command_start(words, i)):
            args = []
            for word in words[i + 3:]:
                if word[1] is None and word[0] not in REDIRECTS:
                    break
                args.append(word)
            found.append((words[i + 2][0], args))
    return found


def gh_comment_bodies(command, cwd):
    bodies = []
    for noun, verbs in (("pr", ("comment", "review")), ("issue", ("comment",))):
        for verb, args in gh_subcommands(command, noun, verbs):
            _gated, body = pr_body("edit", args, cwd)
            if body:
                bodies.append(body)
    return bodies


def check_verdict_role(command, cwd, data):
    """R21: refuse non-qa-sdet posting Review:/Verdict:/UX-UI-WALK: on GitHub."""
    if not GH_COMMENT_OR_REVIEW.search(command):
        return False
    bodies = gh_comment_bodies(command, cwd)
    if not any(VERDICT_LINE_RE.search(b) for b in bodies):
        return False
    if session_role(data) == "qa-sdet":
        return False
    deny(
        "Only `qa-sdet` may post `Review:`, `Verdict:`, or `UX-UI-WALK:` lines on GitHub (R21). "
        "Run `bash ~/dotfiles/script/pr-review.sh <pr> <head_sha>` for cold review, or let `qa-sdet` "
        "post the Verdict with `~/dotfiles/script/post-verdict.sh`."
    )
    return True


def check_issue_create_labels(command):
    """R21: enforce priority + status labels on gh issue create."""
    if not GH_ISSUE_CREATE.search(command):
        return False
    for _verb, args in gh_subcommands(command, "issue", ("create",)):
        labels = []
        i = 0
        while i < len(args):
            tok, expands = args[i]
            i += 1
            if expands is None:
                continue
            val = None
            if tok in ("--label", "-l"):
                if i < len(args):
                    val = args[i][0]
                    i += 1
            elif tok.startswith("--label="):
                val = tok.split("=", 1)[1]
            elif tok.startswith("-l") and len(tok) > 2:
                val = tok[2:]
            if val:
                labels.extend(x.strip().lower() for x in val.split(",") if x.strip())
        has_priority = any(lb in PRIORITY_LABELS for lb in labels)
        has_status = any(lb in STATUS_LABELS or lb.startswith("status:") for lb in labels)
        if not (has_priority and has_status):
            missing = []
            if not has_priority:
                missing.append("priority (`P0`-`P3`)")
            if not has_status:
                missing.append("status (`needs-triage`, `ready-for-agent`, `blocked`, or `status:*`)")
            deny(
                f"`gh issue create` is missing required {' and '.join(missing)} label(s) (R21). "
                'Pass both labels at creation, for example `gh issue create --title "..." --label P2 --label needs-triage`, '
                "then run `~/dotfiles/script/issue-label-gate.sh --apply`."
            )
            return True
    return False


def check_support_csm_pii(command, text, data):
    """R21: scan support-csm GitHub comments/issues for unredacted PII (email, phone, token)."""
    if session_role(data) != "support-csm":
        return False
    cleaned = re.sub(r"\[redacted\]", "", text, flags=re.I)
    hits = []
    if PII_EMAIL_RE.search(cleaned):
        hits.append("email")
    if PII_PHONE_RE.search(cleaned):
        hits.append("phone number")
    if RAW_TOKEN_RE.search(cleaned):
        hits.append("token/secret")
    if hits:
        deny(
            f"`support-csm` GitHub text contains unredacted PII ({', '.join(hits)}) (R21). "
            "Replace every personal email, phone number, and token with `[redacted]` before posting."
        )
        return True
    return False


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
    elif check_verdict_role(command, cwd, data):
        return
    elif check_issue_create_labels(command):
        return
    elif check_support_csm_pii(command, text, data):
        return
    elif GH_PR_BODY.search(command):
        check_pr_body(command, cwd)


def check_markdown_credentials(data):
    """R21: block raw credentials and connection strings in Markdown writes."""
    path = file_path(data)
    if not path.endswith(".md"):
        return
    tool_input = data.get("tool_input", {})
    pieces = []
    if isinstance(tool_input.get("content"), str):
        pieces.append(tool_input["content"])
    if isinstance(tool_input.get("new_string"), str):
        pieces.append(tool_input["new_string"])
    if isinstance(tool_input.get("edits"), list):
        for e in tool_input["edits"]:
            if isinstance(e, dict) and isinstance(e.get("new_string"), str):
                pieces.append(e["new_string"])
    text = "\n".join(pieces)
    if not text:
        return
    for m in CONN_STR_RE.finditer(text):
        pwd = m.group(2).strip()
        host = m.group(3).strip().lower()
        if not pwd or PLACEHOLDER_SECRET_RE.fullmatch(pwd):
            continue
        if host in LOCAL_DEV_HOSTS and pwd.lower() in LOCAL_DEV_DEFAULTS:
            continue
        deny(
            f"{os.path.basename(path)} contains a raw connection string with embedded credentials (R21). "
            'Replace the password with `<password>` or `[redacted]`, or inspect values via `python3 "$HOME/.claude/bin/env-peek.py"`.'
        )
        return
    tok = RAW_TOKEN_RE.search(text)
    if tok:
        prefix = tok.group(0)[:12]
        deny(
            f"{os.path.basename(path)} contains a raw secret token or private key starting with `{prefix}...` (R21). "
            'Remove the raw credential and use a placeholder or `python3 "$HOME/.claude/bin/env-peek.py"`.'
        )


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
            check_markdown_credentials(data)
        elif event == "PostToolUse" and tool in ("Write", "Edit", "MultiEdit"):
            check_written(data)
    except Exception:
        pass


main()
