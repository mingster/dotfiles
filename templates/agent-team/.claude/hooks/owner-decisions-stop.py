#!/usr/bin/env python3
"""Stop hook, coordinator only: do not ask the owner what the owner already decided (#1283).

When the last assistant reply has a line that asks the owner something about an issue (#N or
owner/repo#N on a line with a "?", an "A or B" choice, or "needs you" wording), run
`script/owner-decisions.sh <repo> <N>`. If the decision is recorded on that issue itself (a "#N:" or
"asks log:" line, not one printed from an issue it links, and not an asks-log line that only awaits,
negates or quotes "owner approved/answered", such as the coordinator's own new ask), block the reply: "already answered on #N,
apply it" (#1827: progress reports and referenced issues' decisions pass). Dispatched workers (their first message is the Orca task
preamble) and a second pass after a block (stop_hook_active) are left alone. Anything unexpected,
including a script or gh failure, exits 0: this is a seatbelt, not a gate.

Test overrides: OWNER_DECISIONS_SCRIPT, OWNER_DECISIONS_REPO (bare #N only).
"""
import json
import os
import re
import subprocess
import sys

MAX_ISSUES = 5
REF = re.compile(r"(?<![\w/])([\w.-]+/[\w.-]+)?#(\d+)")
ASK = re.compile(r"[?？]|\bA\s*(?:/|or)\s*B\b|\bneeds? (?:you|the owner|owner)\b", re.I)
LINE_START = re.compile(r"^(?:#\d+: |asks log: )")
MARKER = re.compile(r"owner (?:approved|answered)", re.I)
# A marker that is only mentioned: quoted, negated, or still awaited ("waiting until owner approved") (#2698).
NOT_YET = re.compile(r"(?:[\"'`“「]|\b(?:not|until|unless|once|before|if|whether|await(?:s|ing)?|waiting(?: for)?|pending|"
                     r"needs?|has|have)\b(?:\s+\w+){0,2}?\s+)owner (?:approved|answered)", re.I)
PM_ROLE = re.compile(r"(?m)^(?:Worker role|Role):\s*architect-pm\b")
QUOTA_LEAK_RE = re.compile(
    r"(?i)(?:\busage[-_]gate(?:\.py)?\b|"
    r"\b(?:claude|anthropic|antigravity|gemini|grok|provider|oauth)\b[^\n]{0,60}"
    r"\b(?:quota|headroom|ceiling|cooldown|weekly\s+(?:limit|usage|percent|cap|pool)|usage\s+(?:gate|limit|pct|percent|reading)|9[059]%)\b|"
    r"\b(?:quota|headroom|weekly\s+(?:limit|usage|percent|cap|pool)|provider\s+ceiling)\b[^\n]{0,60}"
    r"\b(?:claude|anthropic|antigravity|gemini|grok|reset|9[059]%|\d+%)\b|"
    r"(?:配額|額度|用量上限)[^\n]{0,40}(?:claude|antigravity|gemini|grok|週上限|重置|%))"
)
ROUTINE_QUOTA_RE = re.compile(
    r"(?i)(?:\busage[-_]gate(?:\.py)?\b|"
    r"\b(?:headroom|ceiling|cooldown|reset(?:s|ting)?)\b|"
    r"\bweekly\s+(?:limit|usage|percent|cap|pool)\b|"
    r"\busage\s+(?:gate|limit|pct|percent|reading)\b|"
    r"\d+%|週上限|重置|冷卻|剩餘)"
)
SENTENCE_SPLIT_RE = re.compile(r"(?:(?<=[.!?])\s+|(?<=[。！？；])\s*|\n+|;\s+)")
RESOURCE_NOUN_EN = r"\b(?:quota|subscriptions?|accounts?|credits?|seats?|tools?|credentials?)\b"
RESOURCE_NOUN_ZH = r"(?:配額|額度|訂閱|帳號|點數|席位|工具|憑證)"
RESOURCE_ASK_VERBS_EN = (
    r"(?:add|provide|approve|upgrade|top\s*up|buy|get|give|enable|supply|grant|provision)"
)
RESOURCE_ASK_VERBS_ZH = r"(?:提供|補充|新增|開啟|購買|核准|加購|申請|給予|升級)"
RESOURCE_ASK_RE = re.compile(
    r"(?i)(?:\b(?:(?:please|kindly)\s+|(?:could|can|would)\s+you\s+(?:please\s+)?|"
    r"need(?:s)?\s+(?:you|your|the\s+owner|owner)\s+(?:help\s+)?to\s+|"
    r"ask(?:ing)?\s+(?:you|the\s+owner)\s+to\s+)"
    + RESOURCE_ASK_VERBS_EN + r"\b[^\n]{0,80}" + RESOURCE_NOUN_EN + r"|"
    r"\bask(?:ing)?\s+(?:you|the\s+owner)\s+for\b[^\n]{0,80}" + RESOURCE_NOUN_EN + r"|"
    r"(?:(?:請|麻煩)(?:您)?(?:(?:協助|幫(?:忙|我))再?|再(?:協助|幫(?:忙|我))?)?|"
    r"(?:需要您|能否)(?:協助)?再?)"
    + RESOURCE_ASK_VERBS_ZH + r"[^\n]{0,40}" + RESOURCE_NOUN_ZH + r")"
)
SHORTAGE_RE = re.compile(
    r"(?i)(?:\b(?:exhaust(?:ed|ing)?|deplet(?:ed|ing)?|shortage|out\s+of|ran\s+out|run(?:ning)?\s+out|used\s+up|"
    r"unavailable|no\s+(?:\w+\s+){0,2}(?:quota|accounts?)\s+left)\b|"
    r"耗盡|用盡|短缺|不足|用完)"
)
BLOCKING_SHORTAGE_RE = re.compile(
    r"(?i)(?:\b(?:exhaust(?:ed|ing)?|deplet(?:ed|ing)?|shortage|out\s+of|ran\s+out|run(?:ning)?\s+out|used\s+up|"
    r"unblock(?:s|ed|ing)?|block(?:s|ed|ing)?)\b|"
    r"\b(?:cannot|can't|unable\s+to)\s+(?:continue|proceed|finish|ship|complete|run|build)\b|"
    r"耗盡|用盡|短缺|不足|用完|卡住|阻擋|阻塞|無法繼續)"
)
FLEET_FULL_CLAIM_RE = re.compile(
    r"(?i)(?:\b(?:fleet|slots?|capacity|workers?|lanes?)\s+(?:is|are|now|currently|all\s+are|are\s+all|are\s+now|is\s+now|at)?\s*full\b|"
    r"\bfull\s+(?:fleet|capacity|slots?)\b|"
    r"\b(?:at|reached|hit)\s+full\s+capacity\b|"
    r"(?:滿載|席位已滿|工人已滿|slot\s*全滿))"
)
FLEET_WORKERS_PROOF_RE = re.compile(
    r"(?i)(?:fleet-workers(?:\.py)?[^\n]{0,80}\d+\s*/\s*\d+|"
    r"\bmin_active\b[^\n]{0,40}\bmax_workers\b|"
    r"\bmax_workers\b[^\n]{0,40}\bmin_active\b)"
)


def is_architect_pm(first_user):
    if (os.environ.get("WORKER_ROLE") or "").strip().lower() == "architect-pm":
        return True
    return bool(PM_ROLE.search(first_user or ""))


def coordinator_reply_block_reason(reply):
    """R21: block routine provider quota/usage-gate chatter (allowing explicit goal-blocking owner resource asks) or unproved fleet-full claims."""
    if not reply:
        return ""
    if QUOTA_LEAK_RE.search(reply):
        sentences = [s for s in SENTENCE_SPLIT_RE.split(reply) if s.strip()]
        quota_sentences = [s for s in sentences if QUOTA_LEAK_RE.search(s)]
        has_resource_ask = any(RESOURCE_ASK_RE.search(s) for s in sentences)
        has_blocking_shortage = bool(BLOCKING_SHORTAGE_RE.search(reply))
        every_quota_sentence_allowed = all(
            SHORTAGE_RE.search(s) or RESOURCE_ASK_RE.search(s) for s in quota_sentences
        )
        if ROUTINE_QUOTA_RE.search(reply) or not (
            has_resource_ask and has_blocking_shortage and every_quota_sentence_allowed
        ):
            return (
                "Do not report routine provider quota, headroom, percentages, or usage-gate details to the owner "
                "(R21; elon.md, Provider quota). Remove routine quota chatter and rewrite the reply. "
                "Only an explicit ask for tools, subscriptions, or AI quota to unblock a goal is allowed."
            )
    if FLEET_FULL_CLAIM_RE.search(reply) and not FLEET_WORKERS_PROOF_RE.search(reply):
        return (
            "Do not claim the fleet is full without exact counts from `~/dotfiles/script/fleet-workers.py` "
            "against `min_active` and `max_workers` (R21; elon.md, Must 9). "
            "Run `~/dotfiles/script/fleet-workers.py` and include the exact counts."
        )
    return ""


def asked_refs(reply):
    """Refs that share a line with a question to the owner."""
    return [m for line in reply.splitlines() if ASK.search(line) for m in REF.findall(line)]


def own_decisions(out, n):
    """Keep only the decision blocks the script printed for issue n itself (and the asks log)."""
    keep, on = [], False
    for line in out.splitlines():
        if LINE_START.match(line):
            if line.startswith("asks log: "):
                on = bool(MARKER.search(NOT_YET.sub("", line)))
            else:
                on = line.startswith(f"#{n}: ")
        if on:
            keep.append(line)
    return "\n".join(keep)


def text_of(content):
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    return "\n".join(p.get("text") or "" for p in content if isinstance(p, dict) and p.get("type") == "text")


def is_real_user(rec, msg):
    """A user record that is neither meta nor a tool result."""
    if rec.get("isMeta") or rec.get("toolUseResult"):
        return False
    content = msg.get("content")
    return not (isinstance(content, list)
                and any(isinstance(p, dict) and p.get("type") == "tool_result" for p in content))


def read_transcript(path):
    """First real user message, and the assistant text of the current turn (since the last real user)."""
    first_user, turn = "", []
    try:
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                try:
                    rec = json.loads(line)
                    msg = rec.get("message") or {}
                    role = msg.get("role") or rec.get("type")
                    if role == "user" and is_real_user(rec, msg):
                        first_user = first_user or text_of(msg.get("content"))
                        turn = []
                    elif role == "assistant":
                        t = text_of(msg.get("content"))
                        if t.strip():
                            turn.append(t)
                except (ValueError, AttributeError):
                    continue
    except OSError:
        pass
    return first_user, "\n".join(turn)


def current_repo(payload):
    repo = os.environ.get("OWNER_DECISIONS_REPO")
    if repo:
        return repo
    return subprocess.run(["gh", "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
                          capture_output=True, text=True, timeout=30,
                          cwd=payload.get("cwd") or None).stdout.strip()


def main():
    payload = json.load(sys.stdin)
    if payload.get("stop_hook_active"):
        return
    first_user, reply = read_transcript(payload.get("transcript_path") or "")
    reply = payload.get("last_assistant_message") or reply
    is_worker = "dispatched worker" in first_user
    if is_worker and not is_architect_pm(first_user):
        return
    if not is_worker:
        leak_reason = coordinator_reply_block_reason(reply)
        if leak_reason:
            print(json.dumps({"decision": "block", "reason": leak_reason}))
            return
    refs = asked_refs(reply)
    script = os.environ.get("OWNER_DECISIONS_SCRIPT") or os.path.expanduser("~/dotfiles/script/owner-decisions.sh")
    if not refs or not os.path.isfile(script):
        return
    repo = current_repo(payload) if any(not r for r, _ in refs) else ""
    pairs = list(dict.fromkeys((r or repo, n) for r, n in refs))[:MAX_ISSUES]
    answered = []
    for r_repo, n in pairs:
        if not r_repo:
            continue
        r = subprocess.run(["bash", script, r_repo, n], capture_output=True, text=True, timeout=60)
        own = own_decisions(r.stdout, n) if r.returncode == 0 else ""
        if own:
            answered.append((n, own))
    if answered:
        nums = ", ".join(f"#{n}" for n, _ in answered)
        detail = "\n".join(d for _, d in answered)
        print(json.dumps({"decision": "block",
                          "reason": f"already answered on {nums}, apply it. Do not ask the owner again.\n{detail}"}))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
    sys.exit(0)
