#!/usr/bin/env python3
"""Turn budget and post-worker_done lock for Orca workers in the agent team.

Applies only to an Orca worker: the session runs inside an Orca worktree
(~/orca/workspaces/) and its first message is the worker brief carrying a Dispatch
id (`--dispatch-id ctx_`). Orca puts that id in no environment variable, so Elon's
and the owner's sessions, which start without a brief, are never capped. Counts assistant turns in
the transcript (state kept in ~/.claude/state, outside every repo).

PostToolUse: past WARN turns, tells the worker to finish the slice and report.
PreToolUse: once a worker sends `orca orchestration send ... --type worker_done` for its
active `--dispatch-id ctx_<id>`, denies any subsequent non-read tool call until a newer
user message names a new dispatch or is an Orca follow-up, or `orca orchestration check`,
which stays allowed, returns new mail (#3029). Past STOP turns, denies every tool except
reading and the `orca` commands a worker needs to send worker_done or ask.
Exit 0 always; anything it cannot parse is let through.
"""
import json, os, re, shlex, subprocess, sys

WARN, STOP = 120, 200
WORKSPACES = os.path.realpath(os.path.expanduser("~/orca/workspaces"))
STATE_DIR = os.path.expanduser("~/.claude/state/worker-budget")
DISPATCH_RE = re.compile(r"--dispatch-id[=\s]+(ctx_[A-Za-z0-9_-]+)")
DISPATCH_LABEL_RE = re.compile(r"\bdispatch:\s*(ctx_[A-Za-z0-9_-]+)", re.I)
# The messages Orca delivers when mail reopens a finished worker. None of them has to name the new dispatch.
FOLLOW_UP_RE = re.compile(r"^\s*New messages\s*$|^\s*You have (?:\d+ )?(?:new )?orchestration messages?\b"
                          r"|^From:\s*(?:dispatch:|peer:|run:|term_|coordinator\b)|\borca(?:-dev)?\s+orchestration\s+check\b", re.M)
# Reading mail stays open while locked. One command only: no chaining, pipe, redirect or expansion.
MAIL_CHECK_RE = re.compile(r"\s*orca(?:-dev)?[ \t]+orchestration[ \t]+check(?:[ \t]+[A-Za-z0-9_:=.,/-]+)*\s*")
MAIL_ID_RE = re.compile(r"msg_[0-9a-f]{12}(?![0-9a-f])")
WORKER_DONE_RE = re.compile(r"(?:^|[\r\n]|&&|\|\||;)\s*orca(?:-dev)?\s+orchestration\s+send\b[^\n]*--type(?:=|\s+)['\"]?worker_done\b")
LEFTOVER_PROC_RE = re.compile(
    r"(?i)(?:xcrun\s+simctl\b|\bsimctl\b|Simulator\.app|qemu-system|\bemulator\b[^\n]*-avd|"
    r"\bnext\s+dev\b|\bvite\b|\bbun\s+(?:run\s+)?dev\b|\b(?:npm|pnpm|yarn)\s+(?:run\s+)?dev\b|"
    r"live-check-server|dev-server|\buvicorn\b|\bflask\s+run\b|\brails\s+server\b|http\.server|"
    r"webpack-dev-server|--remote-debugging-port|(?:chrome|chromium)[^\n]*--user-data-dir|"
    r"playwright[^\n]*server|\bagent-browser\b)"
)
AGENT_STATE_REF_RE = re.compile(r"(?:~|\$HOME|/[A-Za-z0-9._/-]*)/agent-state(?:/|\b)")
COMMIT_SHA_RE = re.compile(r"(?<![A-Za-z0-9_])(?=[0-9a-f]*\d)[0-9a-f]{7,40}(?![A-Za-z0-9_])")
HOST_PROVENANCE_RE = re.compile(
    r"(?i)(?:\bhost\s*[:=]\s*[A-Za-z0-9._-]+|"
    r"(?<![A-Za-z0-9._/-])[A-Za-z][A-Za-z0-9._-]*:(?:~|\$HOME|/[A-Za-z0-9._/-]*)/agent-state|"
    r"\bon\s+host\s+[A-Za-z0-9._-]+|"
    r"\b[A-Za-z0-9-]+\.local\b)"
)


def worktree_leftover_processes(cwd):
    """R20: return list of (pid, cmd) for simulator/dev-server/debug-browser processes owned by cwd."""
    found = []
    targets = {cwd, os.path.realpath(cwd)}
    targets = {t for t in targets if t and t != "/"}
    skip_pids = {os.getpid(), os.getppid()}
    try:
        out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True, timeout=5).stdout
    except Exception:
        out = ""
    target_res = [re.compile(re.escape(t) + r"(?:$|[\s/:'\"=),;])") for t in targets]
    for line in out.splitlines():
        m = re.match(r"^\s*(\d+)\s+(.*)$", line)
        if not m:
            continue
        pid = int(m.group(1))
        pcmd = m.group(2).strip()
        if pid in skip_pids or "orchestration send" in pcmd:
            continue
        if any(rx.search(pcmd) for rx in target_res) and LEFTOVER_PROC_RE.search(pcmd):
            found.append((pid, pcmd[:160]))
    seen = {p for p, _ in found}
    for folder in (cwd, os.path.join(cwd, ".scratch")):
        if not os.path.isdir(folder):
            continue
        try:
            entries = os.listdir(folder)
        except OSError:
            continue
        for name in entries:
            if not name.endswith(".pid") or not re.search(r"dev|server|browser|sim|emulator", name, re.I):
                continue
            try:
                raw = open(os.path.join(folder, name), encoding="utf-8", errors="replace").read().strip()
                pid = int(raw.splitlines()[0].strip())
                if pid in skip_pids or pid in seen:
                    continue
                os.kill(pid, 0)
                found.append((pid, f"pidfile {name}"))
                seen.add(pid)
            except Exception:
                continue
    return found


def worker_done_message_text(cmd, cwd):
    """Extract only the message payload (--subject, --body, --body-file, --report-path) from worker_done."""
    segs = [s for s in shell_segments(cmd) if WD_SEGMENT_RE.match(s)]
    if not segs:
        return ""
    parts = []
    for seg in segs:
        try:
            toks = shlex.split(seg)
        except ValueError:
            toks = seg.split()
        i = 0
        while i < len(toks):
            t = toks[i]
            flag, val = (t.split("=", 1) if t.startswith("--") and "=" in t else (t, None))
            if flag in ("--subject", "--body", "--body-file", "--report-path"):
                if val is None and i + 1 < len(toks):
                    val = toks[i + 1]
                    i += 1
                if val:
                    if flag in ("--body-file", "--report-path") and val != "-":
                        parts.append(val)
                        try:
                            full = os.path.join(cwd, os.path.expanduser(val))
                            if os.path.isfile(full):
                                with open(full, encoding="utf-8", errors="replace") as fh:
                                    parts.append(fh.read(65536))
                        except OSError:
                            pass
                    else:
                        parts.append(val)
            i += 1
    return "\n".join(parts)


def agent_state_missing_provenance(cmd, cwd):
    """R20: if worker_done cites ~/agent-state, require a hostname or commit SHA in the message payload."""
    text = worker_done_message_text(cmd, cwd)
    if not AGENT_STATE_REF_RE.search(text):
        return ""
    if HOST_PROVENANCE_RE.search(text) or COMMIT_SHA_RE.search(text):
        return ""
    return (
        "worker_done cites `~/agent-state` without a hostname or commit SHA (R20; team.md, Agent-state paths). "
        "Include the host (for example `host=niteking` or `niteking:~/agent-state/...`) or commit SHA "
        "(`git -C ~/agent-state rev-parse --short HEAD`) and resend worker_done."
    )


def unread_messages():
    """Unread orchestration mail for this worker's terminal, [] when none or when it cannot be read."""
    handle = os.environ.get("ORCA_TERMINAL_HANDLE", "")
    if not handle:
        return []
    try:
        out = subprocess.run(["orca", "orchestration", "check", "--terminal", handle, "--json"],
                             capture_output=True, text=True, timeout=20).stdout
        msgs = json.loads(out).get("result", {}).get("messages", [])
    except Exception:
        return []
    return msgs if isinstance(msgs, list) else []


def user_message_text(obj):
    if not isinstance(obj, dict) or obj.get("type") != "user" or obj.get("isMeta") or obj.get("toolUseResult"):
        return None
    msg = obj.get("message")
    if not isinstance(msg, dict):
        return None
    content = msg.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        if any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
            return None
        parts = [b["text"] for b in content if isinstance(b, dict) and b.get("type") == "text" and isinstance(b.get("text"), str)]
        return "\n".join(parts) if parts else None
    return None


def incoming_text(obj):
    """The text of a message sent to the session, also one queued mid-turn. None for a task notification
    or a compaction summary, which only quote earlier text."""
    if not isinstance(obj, dict) or obj.get("isCompactSummary"):
        return None
    att = obj.get("attachment")
    if isinstance(att, dict) and att.get("type") == "queued_command" and att.get("commandMode") == "prompt":
        text, origin = att.get("prompt"), att.get("origin")
    else:
        text, origin = user_message_text(obj), obj.get("origin")
    if not isinstance(text, str) or (isinstance(origin, dict) and origin.get("kind") == "task-notification"):
        return None
    return text


def tool_results_from_line(obj):
    if not isinstance(obj, dict):
        return []
    if obj.get("type") == "tool_result":
        return [obj]
    if obj.get("type") == "user":
        msg = obj.get("message")
        content = msg.get("content") if isinstance(msg, dict) else None
        if isinstance(content, list):
            return [b for b in content if isinstance(b, dict) and b.get("type") == "tool_result"]
    return []


def is_worker_done_cmd(cmd, active_ctx, any_ctx=False):
    """any_ctx: a follow-up reopened the worker, and its new dispatch id may be one no message named."""
    if not active_ctx or not isinstance(cmd, str) or not WORKER_DONE_RE.search(cmd):
        return False
    matches = DISPATCH_RE.findall(cmd)
    return any_ctx or not matches or active_ctx in matches


def tool_result_succeeded(res):
    if res is None:
        return False
    if isinstance(res, dict):
        if res.get("is_error") is True or res.get("isError") is True:
            return False
        if res.get("exit_code") not in (None, 0) or res.get("returncode") not in (None, 0):
            return False
        if "ok" in res and isinstance(res["ok"], bool):
            if not res["ok"] or res.get("error"):
                return False
            return "worker_identity_changed" not in json.dumps(res).lower()
        if res.get("error"):
            return False
        c = res.get("content")
        if isinstance(c, dict):
            return tool_result_succeeded(c)
        parts = []
        if isinstance(c, str):
            parts.append(c)
        elif isinstance(c, list):
            for item in c:
                if isinstance(item, dict) and isinstance(item.get("text"), str):
                    parts.append(item["text"])
                elif isinstance(item, str):
                    parts.append(item)
        for k in ("stdout", "stderr", "output"):
            v = res.get(k)
            if isinstance(v, str) and v:
                parts.append(v)
        text = "\n".join(parts).strip()
    elif isinstance(res, str):
        text = res.strip()
    else:
        return False
    if not text or "worker_identity_changed" in text.lower():
        return False
    try:
        d = json.loads(text)
        if isinstance(d, dict):
            return d.get("ok") is True and not d.get("error") and not d.get("is_error")
    except Exception:
        pass
    for ln in text.splitlines():
        s = ln.strip()
        if s.startswith("{") and s.endswith("}"):
            try:
                d = json.loads(s)
                if isinstance(d, dict) and "ok" in d:
                    return d.get("ok") is True and not d.get("error") and not d.get("is_error")
            except Exception:
                pass
    if re.search(r'"ok"\s*:\s*false\b|\bok\s*[:=]\s*false\b|\b(error|failed|fatal|exception|rejected|denied)\b', text, re.I):
        return False
    return bool(re.search(r'"ok"\s*:\s*true\b|\bok\s*[:=]?\s*true\b|\bmessageId=msg_[A-Za-z0-9_-]+|\blifecycle=completed\b', text, re.I))


def is_worker(transcript):
    with open(transcript, "rb") as f:
        for raw in f:
            try:
                obj = json.loads(raw)
            except Exception:
                continue
            utext = user_message_text(obj)
            if utext is not None:
                return "dispatched worker" in utext and "--dispatch-id ctx_" in utext
    return False


BUILDER_ROLE_RE = re.compile(r"^Worker role:\s*(fullstack-dev(?:-[A-Za-z0-9_-]+)?|builder)\s*$", re.M)
_HERE = os.path.realpath(__file__)
for _ in range(4):  # hooks, .claude, agent-team, templates
    _HERE = os.path.dirname(_HERE)
REVIEW_CHECK = os.path.join(os.path.dirname(_HERE), "script", "check-builder-review.sh")
if not os.path.isfile(REVIEW_CHECK):  # a copy installed in a project: use the dotfiles checkout
    REVIEW_CHECK = os.path.expanduser("~/dotfiles/script/check-builder-review.sh")


def is_builder(transcript):
    """True when the brief stamps a builder role (`Worker role: fullstack-dev`)."""
    with open(transcript, "rb") as f:
        for raw in f:
            try:
                utext = user_message_text(json.loads(raw))
            except Exception:
                continue
            if utext is not None:
                return bool(BUILDER_ROLE_RE.search(utext))
    return False


WD_SEGMENT_RE = re.compile(r"\s*orca(?:-dev)?\s+orchestration\s+send\b.*--type(?:=|\s+)['\"]?worker_done\b", re.S)


def shell_segments(cmd):
    """The command split on &&, ||, ;, | and newlines outside quotes; the whole command when its quotes do not balance."""
    segs, cur, quote, i = [], [], None, 0
    while i < len(cmd):
        c = cmd[i]
        if quote:
            if c == "\\" and quote == '"' and i + 1 < len(cmd):
                cur.append(cmd[i:i + 2]); i += 2; continue
            if c == quote:
                quote = None
        elif c == "\\" and i + 1 < len(cmd):
            cur.append(cmd[i:i + 2]); i += 2; continue
        elif c in "'\"":
            quote = c
        elif c in ";|\n" or cmd.startswith("&&", i):
            segs.append("".join(cur)); cur = []
            i += 2 if cmd.startswith(("&&", "||"), i) else 1
            continue
        cur.append(c); i += 1
    segs.append("".join(cur))
    return [cmd] if quote else segs


def command_outcome(cmd):
    """The --outcome of the one worker_done command in cmd. "" (gate applies) unless it carries exactly one outcome or only failed ones."""
    segs = [s for s in shell_segments(cmd) if WD_SEGMENT_RE.match(s)]
    if len(segs) != 1:
        return ""
    seg = segs[0]
    try:
        toks = shlex.split(seg)
    except ValueError:
        # shlex cannot read $( ... ) bodies with odd quotes. Only a failed report is honoured from the text, so blocked and succeeded are still checked.
        return "failed" if re.search(r"--outcome(?:=|\s+)['\"]?failed\b", seg) else ""
    vals, i = [], 0
    while i < len(toks):
        t = toks[i]
        if t in ("--body", "--subject"):
            i += 2; continue
        if t == "--outcome":
            vals.append(toks[i + 1] if i + 1 < len(toks) else "")
            i += 2; continue
        if t.startswith("--outcome="):
            vals.append(t.split("=", 1)[1])
        i += 1
    if len(vals) == 1:
        return vals[0]
    return "failed" if vals and all(v == "failed" for v in vals) else ""


def missing_review(cwd, outcome=""):
    """The check script's message when this worktree's PR head has no `Review: PASS head=<sha>`, else ''.
    A missing script, a timeout or any other failure lets the worker_done through (#1675)."""
    if not os.path.isfile(REVIEW_CHECK):
        return ""
    try:
        r = subprocess.run(["bash", REVIEW_CHECK, "--worktree", cwd, *(["--outcome", outcome] if outcome else [])], capture_output=True, text=True, timeout=60)
    except Exception:
        return ""
    return r.stderr.strip() if r.returncode == 1 else ""


def inspect_session(transcript, session):
    path = os.path.join(STATE_DIR, re.sub(r"[^A-Za-z0-9_-]", "", session)[:64] + ".json")
    try:
        st = json.load(open(path))
    except Exception:
        st = {}
    ids = 0
    last = ""
    active_ctx = ""
    any_ctx = False
    known_ctx = set()
    reopened_at = -1
    pos = 0
    done_in_transcript = False
    pending_wd_ids = set()
    check_ids = set()
    seen_mail = set()
    last_tool_was_wd = False
    with open(transcript, "rb") as f:
        for raw in f:
            start, pos = pos, pos + len(raw)
            try:
                obj = json.loads(raw)
            except Exception:
                continue
            if not isinstance(obj, dict):
                continue
            utext = incoming_text(obj)
            if utext is not None:
                matches = DISPATCH_RE.findall(utext)
                labels = set(DISPATCH_LABEL_RE.findall(utext))
                if matches and matches[-1] != active_ctx:
                    active_ctx = matches[-1]
                    any_ctx = False
                    done_in_transcript = False
                    reopened_at = start
                    pending_wd_ids.clear()
                    last_tool_was_wd = False
                elif labels - known_ctx or FOLLOW_UP_RE.search(utext):
                    any_ctx = True
                    done_in_transcript = False
                    reopened_at = start
                known_ctx.update(matches, labels)
                continue
            trs = tool_results_from_line(obj)
            if trs:
                if not obj.get("is_error"):
                    for tr in trs:
                        tid = tr.get("tool_use_id") or tr.get("id") or ""
                        mail = set(MAIL_ID_RE.findall(json.dumps(tr.get("content"))))
                        if tid in check_ids and mail - seen_mail:
                            any_ctx = True
                            done_in_transcript = False
                            reopened_at = start
                        seen_mail |= mail
                        if tid:
                            was_wd = tid in pending_wd_ids
                            pending_wd_ids.discard(tid)
                        else:
                            was_wd = last_tool_was_wd
                        last_tool_was_wd = False
                        if was_wd and tool_result_succeeded(tr):
                            done_in_transcript = True
                else:
                    pending_wd_ids.clear()
                    last_tool_was_wd = False
                continue
            if obj.get("type") == "assistant":
                msg = obj.get("message") if isinstance(obj.get("message"), dict) else {}
                mid = msg.get("id")
                if isinstance(mid, str) and mid.startswith("msg_") and mid != last:
                    ids += 1
                    last = mid
                content = msg.get("content")
                if isinstance(content, list):
                    for block in content:
                        if isinstance(block, dict) and block.get("type") == "tool_use":
                            tid = block.get("id") or ""
                            is_wd = False
                            if block.get("name") == "Bash":
                                inp = block.get("input")
                                bcmd = inp.get("command") if isinstance(inp, dict) else ""
                                is_wd = is_worker_done_cmd(bcmd, active_ctx, any_ctx)
                                if is_wd:
                                    known_ctx.update(DISPATCH_RE.findall(bcmd))
                                if tid and isinstance(bcmd, str) and MAIL_CHECK_RE.fullmatch(bcmd):
                                    check_ids.add(tid)
                            if tid:
                                if is_wd:
                                    pending_wd_ids.add(tid)
                                else:
                                    pending_wd_ids.discard(tid)
                            last_tool_was_wd = is_wd
        size = f.tell()
    st["offset"] = size
    st["ids"] = ids
    st["last"] = last
    if st.get("done_ctx") and (st.get("done_ctx") != active_ctx or size < st.get("done_size", 0)
                               or reopened_at >= st.get("done_size", 0)):
        st.pop("done_ctx", None)
        st.pop("done_size", None)
    os.makedirs(STATE_DIR, exist_ok=True)
    json.dump(st, open(path, "w"))
    is_done = done_in_transcript or (bool(active_ctx) and st.get("done_ctx") == active_ctx)
    return ids, active_ctx, any_ctx, is_done, path, st, size


def main():
    data = json.load(sys.stdin)
    cwd = os.path.realpath(data.get("cwd") or os.getcwd())
    if not cwd.startswith(WORKSPACES + os.sep):
        return
    # Merge workers run in a lead-* worktree; they are never capped.
    parts = cwd[len(WORKSPACES) + 1:].split(os.sep)
    if len(parts) > 1 and parts[1].startswith("lead-"):
        return
    transcript = data["transcript_path"]
    if not is_worker(transcript):
        return
    n, active_ctx, any_ctx, is_done, state_path, st, size = inspect_session(transcript, str(data.get("session_id", "unknown")))
    event = data.get("hook_event_name")
    tool = data.get("tool_name", "")
    cmd = (data.get("tool_input") or {}).get("command", "")

    if event == "PostToolUse":
        if tool == "Bash" and is_worker_done_cmd(cmd, active_ctx, any_ctx) and tool_result_succeeded(data.get("tool_response")):
            st["done_ctx"] = active_ctx
            st["done_size"] = size
            json.dump(st, open(state_path, "w"))
        if n >= WARN:
            msg = (f"Worker budget: {n} turns (stop at {STOP}). Finish the current step, "
                   "push your branch and send worker_done now, or ask Elon with the preamble's ask command.")
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": msg}}))
        return

    if event == "PreToolUse":
        if tool == "Bash" and is_worker_done_cmd(cmd, active_ctx, any_ctx):
            msgs = unread_messages()
            if msgs:
                body = "\n".join(json.dumps(m)[:500] for m in msgs[:5])
                print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                    "permissionDecisionReason": "You have unread orchestration messages. Handle them, then send worker_done again, "
                    "or Orca opens a 'New messages' follow-up dispatch on your finished terminal.\n" + body}}))
                return
            leftover = worktree_leftover_processes(cwd)
            if leftover:
                summary = "; ".join(f"pid {pid}: {pcmd}" for pid, pcmd in leftover[:5])
                print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                    "permissionDecisionReason": (
                        f"Worktree still owns running simulator/dev-server/debug-browser process(es) ({summary}) (R20). "
                        "Stop them first (`kill <pid>`, `xcrun simctl shutdown <udid>`, or "
                        "`kill $(lsof -ti tcp:<port> -sTCP:LISTEN)`), then resend worker_done."
                    )}}))
                return
            provenance_err = agent_state_missing_provenance(cmd, cwd)
            if provenance_err:
                print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                    "permissionDecisionReason": provenance_err}}))
                return
            outcome = command_outcome(cmd)
            if outcome != "failed" and is_builder(transcript):
                why = missing_review(cwd, outcome)
                if why:
                    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                        "permissionDecisionReason": why}}))
            return
        if is_done:
            if tool in ("Read", "Grep", "Glob") or (tool == "Bash" and MAIL_CHECK_RE.fullmatch(cmd)):
                return
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                "permissionDecisionReason": f"worker_done was already sent for {active_ctx}; return to an idle prompt until a new dispatch or an Orca follow-up message arrives."}}))
            return
        if n >= STOP:
            if tool in ("Read", "Grep", "Glob") or re.match(r"^\s*(orca|orca-dev|git (status|diff|log|push))\b", cmd):
                return
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                "permissionDecisionReason": f"Worker budget spent ({n} turns). Push, then send worker_done "
                "(--outcome failed if unfinished) with what is left, so Elon can re-dispatch it fresh."}}))


try:
    main()
except Exception:
    pass
sys.exit(0)
