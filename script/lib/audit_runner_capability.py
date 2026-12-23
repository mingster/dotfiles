#!/usr/bin/env python3
"""Find repeated head-checks failures on a runner that lacks a needed capability (#2849).

Usage: audit_runner_capability.py --repo <owner/name> [--repo ...] [--now <ISO>]

Reads the `Checks: FAIL` receipts that head-checks.sh posted on PRs in the last 24h. Prints one line per
result for team-audit.sh: `F<TAB><detail>` for a finding, `W<TAB><detail>` when a repo could not be read.
Always exits 0 unless the arguments are wrong.

A missing browser counts only when the failing step reports it, never when head-checks skipped the browser
tests (#2871). The other patterns name a missing capability, not always the cause of the failure. The detail
gives the host split so a reader can judge.
"""
import argparse
import collections
import datetime as dt
import json
import re
import subprocess
import sys

WINDOW = dt.timedelta(hours=24)
THRESHOLD = 2
MAX_PRS = 5

# Matched to the lines the checks write, so a receipt that only names a skipped browser test does not count.
PATTERNS = (
    ("playwright-browser", re.compile(
        # Playwright's own launch error. Checks stop at the failing step, so no passed step may follow it.
        r"Executable doesn't exist at (?![\s\S]*^Result: exit 0)", re.M)),
    ("missing-tool", re.compile(r"^SKIPPED: .*not on this host; rerun on a host that has it", re.M)),
    ("database-host", re.compile(r"^Result: host fault; this host has no reachable local Postgres", re.M)),
    ("runner-os", re.compile(r"^.*\b(?:xcodebuild|xcrun): (?:command )?not found", re.M)),
)
PR_URL = re.compile(r"/pull/(\d+)#")


def parse_ts(text):
    parsed = dt.datetime.fromisoformat(text.strip().replace("Z", "+00:00"))
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)


def fetch_comments(repo, since):
    """Issue and PR comments updated since `since`. Raises RuntimeError when gh or the API fails."""
    path = f"repos/{repo}/issues/comments?per_page=100&since={since.strftime('%Y-%m-%dT%H:%M:%SZ')}"
    try:
        proc = subprocess.run(["gh", "api", "--paginate", "--slurp", path],
                              capture_output=True, text=True, timeout=90, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        raise RuntimeError(str(exc)) from exc
    if proc.returncode != 0:
        raise RuntimeError(((proc.stderr or "").strip().splitlines() or [f"gh exit {proc.returncode}"])[-1])
    try:
        pages = json.loads(proc.stdout)
        return [(c["html_url"], parse_ts(c["created_at"]), c["body"] or "") for page in pages for c in page]
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        raise RuntimeError(f"unexpected API response ({type(exc).__name__})") from exc


def host_os(body):
    if "/home/" in body:
        return "linux"
    return "mac" if "/Users/" in body else "unknown"


def findings(repo, comments, now):
    """One detail line per pattern that at least THRESHOLD failed receipts in the window name."""
    hits = collections.defaultdict(list)
    for url, created, body in comments:
        pr = PR_URL.search(url)
        if not pr or not body.startswith("Checks: FAIL ") or not now - WINDOW <= created <= now:
            continue
        for name, regex in PATTERNS:
            if regex.search(body):
                hits[name].append((int(pr.group(1)), host_os(body)))
    lines = []
    for name, _ in PATTERNS:
        runs = hits[name]
        if len(runs) < THRESHOLD:
            continue
        hosts = collections.Counter(host for _, host in runs)
        prs = sorted({pr for pr, _ in runs}, reverse=True)
        more = f" and {len(prs) - MAX_PRS} more" if len(prs) > MAX_PRS else ""
        lines.append(
            f"{repo}: {len(runs)} head-checks runs failed with runner capability mismatch in 24h "
            f"({name}; hosts {', '.join(f'{h} {n}' for h, n in sorted(hosts.items()))}; "
            f"PRs {', '.join(f'#{p}' for p in prs[:MAX_PRS])}{more})")
    return lines


def main(argv=None):
    parser = argparse.ArgumentParser(description="Find repeated runner capability failures in head-checks receipts.")
    parser.add_argument("--repo", action="append", required=True)
    parser.add_argument("--now", type=parse_ts, default=dt.datetime.now(dt.timezone.utc))
    args = parser.parse_args(argv)
    for repo in args.repo:
        try:
            comments = fetch_comments(repo, args.now - WINDOW)
        except RuntimeError as exc:
            print(f"W\t{repo}: could not read PR comments ({exc}); skipped")
            continue
        for line in findings(repo, comments, args.now):
            print(f"F\t{line}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
