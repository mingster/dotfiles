#!/usr/bin/env python3
"""Shared pure Python validator for the Cause/Evidence intake contract and PM P3 promotion gate (#3668).

Used by:
  - Layer 1: templates/agent-team/.claude/hooks/rule-checks.py (creation contract)
  - Layer 2: script/issue-label-gate.sh (promotion gate for --add-label ready-for-agent)
  - Layer 3: script/brief-lint.sh (--issue-body --labels ...ready-for-agent... dispatch backstop)

Owner decisions encoded (2027-01-02, Reinforced Option B):
  - 1A: PM may autonomously promote P0/P1/P2 valid-cause issues AND P3 + Cause: accepted-spec.
  - 2A: Non-coordinator gh issue create allows only needs-triage (enforced in rule-checks.py).
  - 3A: Elon-approved: verified via append-only coordinator ledger (elon-approvals.tsv);
        Owner-approved: verified via script/owner-decisions.sh or owner-authored GitHub comment.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any, Iterable, Sequence

VALID_CAUSES = frozenset(
    {
        "incident",
        "user-bug",
        "security-money-data",
        "accepted-spec",
        "owner-request",
    }
)
ALLOWED_CAUSES_TEXT = "incident, user-bug, security-money-data, accepted-spec, owner-request"
REFACTOR_ALLOWED_CAUSES = frozenset({"incident", "security-money-data", "accepted-spec"})

FENCE_RE = re.compile(r"^\s*(?:```|~~~)")
CAUSE_LINE_RE = re.compile(r"^\s*(?:[-*]\s+)?(?:\*\*)?Cause:(?:\*\*)?\s*(.*?)\s*$", re.I)
EVIDENCE_LINE_RE = re.compile(r"^\s*(?:[-*]\s+)?(?:\*\*)?Evidence:(?:\*\*)?\s*(.*?)\s*$", re.I)
GRILL_LINE_RE = re.compile(r"^\s*(?:[-*]\s+)?(?:\*\*)?Grill approved:(?:\*\*)?\s*(.*?)\s*$", re.I)
PRIO_LINE_RE = re.compile(r"^\s*(?:[-*]\s+)?(?:\*\*)?(?:Priority|Severity):(?:\*\*)?\s*(P[0-3])\b", re.I)
REFS_REPO_ISSUE_RE = re.compile(
    r"(?i)\b(?:Refs|Closes|Fixes|Resolves):?\s+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)\b"
)
ELON_APPROVAL_LINE_RE = re.compile(r"^\s*(?:[-*]\s+)?(?:\*\*)?Elon-approved:(?:\*\*)?\s*(.+?)\s*$", re.I)
OWNER_APPROVAL_LINE_RE = re.compile(r"^\s*(?:[-*]\s+)?(?:\*\*)?Owner-approved:(?:\*\*)?\s*(.+?)\s*$", re.I)

PLACEHOLDER_EVIDENCE_RE = re.compile(
    r"^(?:tbd|todo|to-do|n/?a|none|null|nil|pending|unknown|\?+|-+|\.+)$",
    re.I,
)
ACCEPTED_SPEC_PTR_RE = re.compile(r"docs/intent/|#[0-9]+")
OWNER_REQUEST_PTR_RE = re.compile(r"\b\d{4}-\d{2}-\d{2}\b|#[0-9]+|elon-owner-asks\.md", re.I)
REVIEW_NOTE_RE = re.compile(r"(?i)\b(review:\s*pass|pass\+notes|passing\s+review\s+note|job\s*1d)\b")
CANNED_GRILL_RE = re.compile(
    r"(?i)^\s*(?:fleet-watch\s+(?:head-checks\s+fix|rework)\s+of|main-red\s+auto-file\s+rule|red-gate\s+auto-file\s+rule)"
)
REFACTOR_PREFIX_RE = re.compile(r"(?i)^\s*(?:#+\s*)?(?:refactor|chore|cleanup|clean[- ]up)(?:\([^)]*\))?\s*:")
TECH_DEBT_RE = re.compile(r"(?i)\btech(?:nical)?\s+debt\b")
LEDGER_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
OWNER_COMMENT_APPROVE_RE = re.compile(
    r"(?i)(?:^|\b)(?:owner-approved:|owner\s+decision\b|approved?\b|lgtm\b|go\s+ahead\b|proceed\b|yes\b|\+1)"
)
OWNER_COMMENT_NEGATE_RE = re.compile(
    r"(?i)\b(?:not\s+approved|do\s+not|don't|dont|reject(?:ed)?|hold\s+off|wait\b|skip\b|close\s+(?:this|it|as)|not\s+planned|no\b)\b"
)

PRIO_ORDER = {"P0": 0, "P1": 1, "P2": 2, "P3": 3}


def _strip_outer_md(raw: str) -> str:
    text = raw.strip()
    while len(text) >= 2 and (
        (text.startswith("`") and text.endswith("`"))
        or (text.startswith("**") and text.endswith("**"))
        or (text.startswith("*") and text.endswith("*"))
        or (text.startswith("_") and text.endswith("_"))
    ):
        if text.startswith("**") and text.endswith("**"):
            text = text[2:-2].strip()
        else:
            text = text[1:-1].strip()
    return text


def iter_non_fenced_lines(body: str) -> list[str]:
    """Return lines of body outside fenced code blocks."""
    out: list[str] = []
    in_fence = False
    for raw in (body or "").splitlines():
        line = raw.rstrip("\r")
        if FENCE_RE.match(line):
            in_fence = not in_fence
            continue
        if not in_fence:
            out.append(line)
    return out


def parse_intake_fields(body: str) -> dict[str, Any]:
    """Extract Cause, Evidence, Grill approved, Priority, Refs, and approval markers outside code fences."""
    cause = ""
    evidence = ""
    grill = ""
    body_prio = ""
    ref_repo = ""
    ref_issue: int | None = None
    has_approval_marker = False
    non_oos_lines: list[str] = []
    in_oos = False

    for line in iter_non_fenced_lines(body):
        if line.startswith("## "):
            in_oos = bool(re.match(r"^##\s+(?:Out of scope|Non-goals|Scope)(?:\s|$)", line, re.I))
        elif re.match(r"^(?:-\s+)?\*\*(?:Out of scope|Non-goals|Allowed files / scope boundaries):\*\*", line, re.I):
            in_oos = True
            continue
        elif line.startswith("**") and ":**" in line:
            in_oos = False

        if not in_oos:
            non_oos_lines.append(line)

        if not cause:
            m = CAUSE_LINE_RE.match(line)
            if m:
                cause = _strip_outer_md(m.group(1)).rstrip(".;").strip()
        if not evidence:
            m = EVIDENCE_LINE_RE.match(line)
            if m:
                evidence = _strip_outer_md(m.group(1)).strip()
        if not grill:
            m = GRILL_LINE_RE.match(line)
            if m:
                grill = _strip_outer_md(m.group(1)).strip()
        if not body_prio:
            m = PRIO_LINE_RE.match(line)
            if m:
                body_prio = m.group(1).upper()
        if not ref_repo:
            m = REFS_REPO_ISSUE_RE.search(line)
            if m:
                ref_repo = m.group(1)
                ref_issue = int(m.group(2))
        if not line.lstrip().startswith(">"):
            if ELON_APPROVAL_LINE_RE.match(line) or OWNER_APPROVAL_LINE_RE.match(line):
                has_approval_marker = True

    return {
        "cause": cause,
        "cause_norm": cause.lower(),
        "evidence": evidence,
        "grill": grill,
        "canned": bool(grill and CANNED_GRILL_RE.match(grill)),
        "body_priority": body_prio,
        "ref_repo": ref_repo,
        "ref_issue": ref_issue,
        "has_approval_marker": has_approval_marker,
        "non_oos_lines": non_oos_lines,
    }


def has_approval_stamp_outside_quotes(text: str) -> bool:
    """True when text introduces Elon-approved: or Owner-approved: outside code fences and `>` quotes."""
    for line in iter_non_fenced_lines(text):
        if line.lstrip().startswith(">"):
            continue
        if ELON_APPROVAL_LINE_RE.match(line) or OWNER_APPROVAL_LINE_RE.match(line):
            return True
    return False


def validate_cause_evidence(body: str, allow_review_note: bool = False) -> list[str]:
    """Validate Cause: and Evidence: contract outside code fences. Returns list of error strings."""
    fields = parse_intake_fields(body)
    errors: list[str] = []
    cause_raw = fields["cause"]
    cause = fields["cause_norm"]
    evidence = fields["evidence"]

    if not cause_raw:
        errors.append(f"missing Cause: (allowed: {ALLOWED_CAUSES_TEXT})")
    elif cause not in VALID_CAUSES:
        errors.append(f"invalid Cause: '{cause_raw}' (allowed: {ALLOWED_CAUSES_TEXT})")

    if not evidence:
        errors.append("missing Evidence: (provide a concrete verifiable pointer matching Cause:)")
    elif PLACEHOLDER_EVIDENCE_RE.fullmatch(evidence):
        errors.append(f"placeholder Evidence: '{evidence}' is not allowed")
    else:
        if cause == "accepted-spec" and not ACCEPTED_SPEC_PTR_RE.search(evidence):
            errors.append("Evidence: for Cause: accepted-spec must cite a docs/intent/ path or #<N>")
        elif cause == "owner-request" and not OWNER_REQUEST_PTR_RE.search(evidence):
            errors.append("Evidence: for Cause: owner-request must cite a date (YYYY-MM-DD), #<N>, or elon-owner-asks.md")
        if not allow_review_note and REVIEW_NOTE_RE.search(evidence):
            errors.append(
                "review-note-only Evidence: (Review: PASS / PASS+NOTES / Job 1d) is rejected without verified "
                "Elon-approved: or Owner-approved:"
            )
    return errors


def effective_priority(labels: Iterable[str], body_priority: str = "") -> str:
    """Resolve effective priority P0..P3 from labels, falling back to body Severity/Priority, else P2."""
    best: str | None = None
    for raw in labels:
        up = (raw or "").strip().upper()
        if up in PRIO_ORDER:
            if best is None or PRIO_ORDER[up] < PRIO_ORDER[best]:
                best = up
    if best is not None:
        return best
    if body_priority in PRIO_ORDER:
        return body_priority
    return "P2"


def is_review_note_followup(title: str, evidence: str) -> bool:
    return bool(REVIEW_NOTE_RE.search(evidence or "") or REVIEW_NOTE_RE.search(title or ""))


def is_speculative_refactor(title: str, non_oos_lines: Sequence[str], cause_norm: str) -> bool:
    if cause_norm in REFACTOR_ALLOWED_CAUSES:
        return False
    if title and (REFACTOR_PREFIX_RE.match(title) or TECH_DEBT_RE.search(title)):
        return True
    for line in non_oos_lines:
        if line.startswith("## ") and re.match(
            r"^##\s+(?:Acceptance|Verify|Allowed files|Finish)(?:\s|$)", line, re.I
        ):
            break
        if REFACTOR_PREFIX_RE.match(line) or TECH_DEBT_RE.search(line):
            return True
    return False


def is_elon_approved_in_ledger(repo: str, issue: int | None, ledger_path: str) -> bool:
    """Check append-only coordinator ledger (<repo>#<issue>\\t<YYYY-MM-DD>\\t<reason>)."""
    if not repo or issue is None or not ledger_path or not os.path.isfile(ledger_path):
        return False
    want = f"{repo}#{issue}".lower()
    try:
        with open(ledger_path, encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                line = raw.rstrip("\r\n")
                if not line.strip() or line.lstrip().startswith("#"):
                    continue
                parts = line.split("\t")
                if len(parts) < 3:
                    continue
                key, date_s, reason = parts[0].strip().lower(), parts[1].strip(), parts[2].strip()
                if key == want and LEDGER_DATE_RE.fullmatch(date_s) and reason:
                    return True
    except OSError:
        return False
    return False


def is_owner_approved(
    repo: str,
    issue: int | None,
    comments: Sequence[dict[str, Any]] | None = None,
    owner_decisions_script: str | None = None,
    repo_owner: str | None = None,
) -> bool:
    """Verify Owner-approved: via repo-owner GitHub comment or script/owner-decisions.sh exit 0."""
    allowed_owners = set()
    if repo_owner and repo_owner.strip():
        allowed_owners.add(repo_owner.strip().lower())
    else:
        if repo and "/" in repo:
            allowed_owners.add(repo.split("/", 1)[0].strip().lower())
        allowed_owners.add("mingster")

    for comment in comments or ():
        if not isinstance(comment, dict):
            continue
        author = comment.get("author")
        login = ""
        if isinstance(author, dict):
            login = str(author.get("login") or "").strip().lower()
        elif isinstance(author, str):
            login = author.strip().lower()
        body_text = str(comment.get("body") or "").strip()
        if login and login in allowed_owners and body_text:
            unquoted = "\n".join(
                ln for ln in iter_non_fenced_lines(body_text) if not ln.lstrip().startswith(">")
            )
            if OWNER_COMMENT_APPROVE_RE.search(unquoted) and not OWNER_COMMENT_NEGATE_RE.search(unquoted):
                return True

    if repo and issue is not None and owner_decisions_script and os.path.isfile(owner_decisions_script):
        try:
            proc = subprocess.run(
                ["bash", owner_decisions_script, repo, str(issue)],
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            if proc.returncode == 0:
                return True
        except (OSError, subprocess.SubprocessError):
            pass
    return False


def restriction_reasons(
    priority: str,
    cause_norm: str,
    title: str,
    evidence: str,
    non_oos_lines: Sequence[str],
) -> list[str]:
    """Return list of PM restriction reasons (empty when PM may promote autonomously)."""
    reasons: list[str] = []
    if priority == "P3" and cause_norm != "accepted-spec":
        reasons.append("P3 issue (only P3 with Cause: accepted-spec is autonomously promotable by PM)")
    if is_review_note_followup(title, evidence):
        reasons.append("review-note follow-up (Review: PASS / PASS+NOTES / Job 1d)")
    if is_speculative_refactor(title, non_oos_lines, cause_norm):
        reasons.append("speculative refactor/chore/tech-debt without incident, security-money-data, or accepted-spec cause")
    return reasons


def evaluate_promotion(
    *,
    repo: str = "",
    issue: int | None = None,
    actor: str = "pm",
    labels: Iterable[str] = (),
    body: str = "",
    title: str = "",
    comments: Sequence[dict[str, Any]] | None = None,
    ledger_path: str | None = None,
    owner_decisions_script: str | None = None,
    repo_owner: str | None = None,
    lint_only: bool = False,
) -> tuple[bool, list[str]]:
    """Evaluate intake + PM promotion gate. Returns (allowed, errors)."""
    fields = parse_intake_fields(body)
    if lint_only and fields["canned"]:
        return True, []

    resolved_repo = repo or fields["ref_repo"]
    resolved_issue = issue if issue is not None else fields["ref_issue"]
    resolved_ledger = ledger_path or os.environ.get("ELON_APPROVALS_LEDGER") or os.path.expanduser(
        "~/.claude/state/elon-approvals.tsv"
    )
    resolved_owner_decisions = owner_decisions_script
    if resolved_owner_decisions is None:
        cand = Path(__file__).resolve().parent.parent / "owner-decisions.sh"
        resolved_owner_decisions = str(cand) if cand.is_file() else ""

    actor_norm = (actor or "pm").strip().lower()
    verified_approval = (
        actor_norm in ("coordinator", "owner")
        or is_elon_approved_in_ledger(resolved_repo, resolved_issue, resolved_ledger)
        or is_owner_approved(
            resolved_repo,
            resolved_issue,
            comments=comments,
            owner_decisions_script=resolved_owner_decisions,
            repo_owner=repo_owner,
        )
    )

    if actor_norm != "owner":
        intake_errors = validate_cause_evidence(body, allow_review_note=verified_approval)
        if intake_errors:
            return False, intake_errors

    if actor_norm in ("coordinator", "owner"):
        return True, []

    prio = effective_priority(labels, fields["body_priority"])
    reasons = restriction_reasons(prio, fields["cause_norm"], title, fields["evidence"], fields["non_oos_lines"])
    if not reasons:
        return True, []

    if verified_approval:
        return True, []

    target = f"{resolved_repo}#{resolved_issue}" if resolved_repo and resolved_issue is not None else "this issue"
    detail = "; ".join(reasons)
    return False, [
        f"refusing ready-for-agent on {target} ({detail} requires verified Elon-approved: via "
        f"script/elon-approve-issue.sh or Owner-approved: via script/owner-decisions.sh / owner comment). "
        f"Close 'not planned' or leave needs-triage / move to owner for Elon's daily batch."
    ]


def _detect_coordinator_for_lint() -> str:
    """In --lint-only mode, check if running directly from Elon's verified coordinator handle."""
    actor_py = Path(__file__).resolve().with_name("verify-gate-actor.py")
    if not actor_py.is_file():
        return "pm"
    try:
        spec = importlib.util.spec_from_file_location("_verify_gate_actor", str(actor_py))
        if spec is None or spec.loader is None:
            return "pm"
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        role, err = mod.verify_actor(requested_actor="")
        if err is None and role == "coordinator":
            return "coordinator"
    except Exception:
        return "pm"
    return "pm"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate issue Cause/Evidence intake contract and PM P3 gate.")
    parser.add_argument("--repo", default="", help="owner/repo")
    parser.add_argument("--issue", type=int, default=None, help="Issue number")
    parser.add_argument("--actor", default="pm", help="Verified actor role (pm, cron, coordinator, owner)")
    parser.add_argument("--labels", default="", help="Comma-separated label names")
    parser.add_argument("--body-file", default="", help="Path to issue body file")
    parser.add_argument("--issue-json", default="", help="Path to gh issue view JSON (body, labels, comments, title)")
    parser.add_argument("--title", default="", help="Issue title")
    parser.add_argument("--ledger", default="", help="Override elon-approvals.tsv path")
    parser.add_argument("--owner-decisions", default="", help="Path to owner-decisions.sh")
    parser.add_argument("--lint-only", action="store_true", help="Dispatch backstop mode (brief-lint.sh)")
    parser.add_argument("--check-restricted", action="store_true", help="Exit 0 if issue is restricted (P3/review-note/refactor), 1 otherwise")
    args = parser.parse_args(argv)

    body = ""
    title = args.title
    comments: list[dict[str, Any]] = []
    labels = [x.strip() for x in args.labels.split(",") if x.strip()]

    if args.issue_json:
        try:
            with open(args.issue_json, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError) as exc:
            print(f"issue-label-gate: could not read issue JSON: {exc}", file=sys.stderr)
            return 2
        if not isinstance(data, dict):
            print("issue-label-gate: malformed issue JSON", file=sys.stderr)
            return 2
        body = str(data.get("body") or "")
        if not title:
            title = str(data.get("title") or "")
        if isinstance(data.get("comments"), list):
            comments = [c for c in data["comments"] if isinstance(c, dict)]
        if not labels and isinstance(data.get("labels"), list):
            labels = [
                str(lbl.get("name")).strip()
                for lbl in data["labels"]
                if isinstance(lbl, dict) and lbl.get("name")
            ]
    elif args.body_file:
        try:
            with open(args.body_file, encoding="utf-8", errors="replace") as fh:
                body = fh.read()
        except OSError as exc:
            print(f"brief-lint: cannot read {args.body_file}: {exc}", file=sys.stderr)
            return 2
    else:
        print("issue_intake_gate: pass --issue-json or --body-file", file=sys.stderr)
        return 2

    if args.check_restricted:
        fields = parse_intake_fields(body)
        prio = effective_priority(labels, fields["body_priority"])
        reasons = restriction_reasons(prio, fields["cause_norm"], title, fields["evidence"], fields["non_oos_lines"])
        return 0 if reasons else 1

    actor = _detect_coordinator_for_lint() if args.lint_only else args.actor
    ok, errors = evaluate_promotion(
        repo=args.repo,
        issue=args.issue,
        actor=actor,
        labels=labels,
        body=body,
        title=title,
        comments=comments,
        ledger_path=args.ledger or None,
        owner_decisions_script=args.owner_decisions or None,
        lint_only=args.lint_only,
    )
    if ok:
        return 0
    prefix = "brief-lint: " if args.lint_only else "issue-label-gate: "
    stream = sys.stdout if args.lint_only else sys.stderr
    for err in errors:
        print(f"{prefix}{err}", file=stream)
    return 1


if __name__ == "__main__":
    sys.exit(main())
