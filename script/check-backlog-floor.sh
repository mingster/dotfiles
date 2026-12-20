#!/usr/bin/env bash
# Check unassigned ready-for-agent supply against the fleet floor (min_active, default 12)
# and list merged docs/intent/*/tickets.md files ready to convert with /to-tickets (#2744).
# Usage: check-backlog-floor.sh [-h | --help] [--config FILE] [--repo owner/name]... [--root owner/name=/path]... [--floor N] [--target N]
# Config discovery: --config, $FLEET_WATCH_CONFIG, ~/.claude/state/fleet-watch-elon.json,
# or ~/.config/fleet-watch/config.json.
# Exit 0: supply >= floor. Exit 1: supply < floor. Exit 2: usage, config, or gh failure.
set -euo pipefail

usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit "${1:-2}"; }

cfg=""
floor=""
target=15
repos=()
roots=()

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage 0 ;;
    --config) [ $# -ge 2 ] || usage 2; cfg=$2; shift 2 ;;
    --repo) [ $# -ge 2 ] || usage 2; repos+=("$2"); shift 2 ;;
    --root)
      [ $# -ge 2 ] || usage 2
      case "$2" in *=*) ;; *) usage 2 ;; esac
      roots+=("$2")
      shift 2
      ;;
    --floor)
      [ $# -ge 2 ] || usage 2
      case "$2" in ''|*[!0-9]*) usage 2 ;; esac
      floor=$2
      shift 2
      ;;
    --target)
      [ $# -ge 2 ] || usage 2
      case "$2" in ''|*[!0-9]*) usage 2 ;; esac
      target=$2
      shift 2
      ;;
    *) usage 2 ;;
  esac
done

if [ -n "$cfg" ]; then
  [ -r "$cfg" ] || { echo "check-backlog-floor: cannot read config: $cfg" >&2; exit 2; }
elif [ -n "${FLEET_WATCH_CONFIG:-}" ]; then
  cfg=${FLEET_WATCH_CONFIG/#\~/$HOME}
  [ -r "$cfg" ] || { echo "check-backlog-floor: cannot read config: $cfg" >&2; exit 2; }
elif [ -r "$HOME/.claude/state/fleet-watch-elon.json" ]; then
  cfg="$HOME/.claude/state/fleet-watch-elon.json"
elif [ -r "$HOME/.config/fleet-watch/config.json" ]; then
  cfg="$HOME/.config/fleet-watch/config.json"
fi

# Pass repeated flags safely as JSON arrays via python3.
CFG_PATH="$cfg" FLOOR_ARG="$floor" TARGET_ARG="$target" \
  REPOS_LINES="$(printf '%s\n' ${repos[@]+"${repos[@]}"})" \
  ROOTS_LINES="$(printf '%s\n' ${roots[@]+"${roots[@]}"})" \
  python3 - <<'PY'
import glob
import json
import os
import re
import subprocess
import sys

HOLD_LABELS = frozenset((
    "blocked", "owner", "deferred", "tracking",
    "needs-triage", "needs-elon", "needs-redesign",
))
CLAIM_LABEL = "status:\u9032\u884c\u4e2d"
CLOSING_RE = re.compile(
    r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|refs?)\b:?\s+((?:[\w.-]+/[\w.-]+)?#\d+)\b",
    re.I,
)
BRANCH_ISSUE_RE = re.compile(r"\bissue-(\d+)\b", re.I)
TICKETS_PATH_RE = re.compile(r"^docs/intent/[^/]+/tickets\.md$")


def die(msg):
    print(f"check-backlog-floor: {msg}", file=sys.stderr)
    sys.exit(2)


def load_config(path):
    if not path:
        return {}
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        die(f"cannot parse config {path}: {exc}")
    if not isinstance(data, dict):
        die(f"config {path} must be a JSON object")
    return data


def unique_keep_order(items):
    seen = set()
    out = []
    for item in items:
        item = (item or "").strip()
        if item and item not in seen:
            seen.add(item)
            out.append(item)
    return out


def run_gh_json(args, context):
    try:
        proc = subprocess.run(
            ["gh", *args],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        die(f"gh failed for {context}: {exc}")
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout).strip()
        die(f"gh failed for {context}: {err or f'exit {proc.returncode}'}")
    try:
        return json.loads(proc.stdout or "null")
    except ValueError as exc:
        die(f"invalid JSON from gh for {context}: {exc}")


def open_pr_issue_numbers(prs, repo):
    nums = set()
    repo_l = repo.lower()
    for pr in prs or []:
        if not isinstance(pr, dict):
            continue
        text = f"{pr.get('title') or ''}\n{pr.get('body') or ''}"
        for ref in CLOSING_RE.findall(text):
            if "#" not in ref:
                continue
            prefix, num = ref.rsplit("#", 1)
            if prefix and prefix.lower() != repo_l:
                continue
            nums.add(int(num))
        branch = pr.get("headRefName") or ""
        for m in BRANCH_ISSUE_RE.finditer(branch):
            nums.add(int(m.group(1)))
    return nums


def merged_tickets_files(repo, root):
    if root and os.path.isdir(root):
        for ref in ("origin/main", "HEAD"):
            try:
                verify = subprocess.run(
                    ["git", "-C", root, "rev-parse", "--verify", ref],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
            except (OSError, subprocess.SubprocessError):
                verify = None
            if verify and verify.returncode == 0:
                tree = subprocess.run(
                    ["git", "-C", root, "ls-tree", "-r", "--name-only", ref, "--", "docs/intent"],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                if tree.returncode == 0:
                    paths = [
                        line.strip()
                        for line in tree.stdout.splitlines()
                        if TICKETS_PATH_RE.match(line.strip())
                    ]
                    return sorted(unique_keep_order(paths))
        pattern = os.path.join(root, "docs", "intent", "*", "tickets.md")
        return sorted(
            os.path.relpath(p, root).replace(os.sep, "/")
            for p in glob.glob(pattern)
            if os.path.isfile(p)
        )
    try:
        proc = subprocess.run(
            ["gh", "api", f"repos/{repo}/git/trees/HEAD?recursive=1"],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return []
    if proc.returncode != 0:
        return []
    try:
        data = json.loads(proc.stdout or "{}")
    except ValueError:
        return []
    paths = [
        entry.get("path", "")
        for entry in (data.get("tree") or [])
        if isinstance(entry, dict)
        and entry.get("type") == "blob"
        and TICKETS_PATH_RE.match(entry.get("path") or "")
    ]
    return sorted(unique_keep_order(paths))


cfg = load_config(os.environ.get("CFG_PATH") or "")

cli_repos = [line for line in os.environ.get("REPOS_LINES", "").splitlines() if line.strip()]
if cli_repos:
    repos = unique_keep_order(cli_repos)
else:
    scan_repos = (cfg.get("issue_scan") or {}).get("repos") or []
    pr_repos = (cfg.get("pr_watch") or {}).get("repos") or []
    repos = unique_keep_order(list(scan_repos) + list(pr_repos))

if not repos:
    die("no repos configured; pass --repo owner/name or configure issue_scan.repos / pr_watch.repos")

roots = {}
for k, v in ((cfg.get("issue_scan") or {}).get("repo_roots") or {}).items():
    if isinstance(k, str) and isinstance(v, str) and v.strip():
        roots[k] = os.path.expanduser(v.strip())
for line in os.environ.get("ROOTS_LINES", "").splitlines():
    if "=" in line:
        k, v = line.split("=", 1)
        if k.strip() and v.strip():
            roots[k.strip()] = os.path.expanduser(v.strip())

floor_arg = os.environ.get("FLOOR_ARG") or ""
if floor_arg:
    floor = int(floor_arg)
else:
    raw_min = (cfg.get("work_order") or {}).get("min_active")
    floor = int(raw_min) if isinstance(raw_min, int) and raw_min >= 0 else 12
target = int(os.environ.get("TARGET_ARG") or "15")

total_ready = 0
repo_blocks = []
ticket_entries = []

for repo in repos:
    issues = run_gh_json(
        [
            "issue", "list", "-R", repo,
            "--state", "open",
            "--label", "ready-for-agent",
            "--limit", "200",
            "--json", "number,title,labels,assignees",
        ],
        f"issues in {repo}",
    ) or []
    prs = run_gh_json(
        [
            "pr", "list", "-R", repo,
            "--state", "open",
            "--limit", "200",
            "--json", "number,title,body,headRefName",
        ],
        f"PRs in {repo}",
    ) or []
    pr_nums = open_pr_issue_numbers(prs, repo)

    eligible = []
    excluded_in_progress = 0
    excluded_assigned = 0
    excluded_open_pr = 0
    excluded_hold = 0

    for issue in issues:
        if not isinstance(issue, dict):
            continue
        num = issue.get("number")
        labels = {
            entry.get("name")
            for entry in (issue.get("labels") or [])
            if isinstance(entry, dict) and entry.get("name")
        }
        assignees = issue.get("assignees") or []
        if CLAIM_LABEL in labels:
            excluded_in_progress += 1
            continue
        if labels & HOLD_LABELS:
            excluded_hold += 1
            continue
        if assignees:
            excluded_assigned += 1
            continue
        if isinstance(num, int) and num in pr_nums:
            excluded_open_pr += 1
            continue
        eligible.append((num, issue.get("title") or ""))

    total_ready += len(eligible)
    summary = (
        f"  {repo}: {len(eligible)} ready "
        f"(excluded: {excluded_in_progress} in-progress, {excluded_assigned} assigned, "
        f"{excluded_open_pr} open-pr, {excluded_hold} hold)"
    )
    lines = [summary]
    for num, title in eligible:
        lines.append(f"    #{num} {title}")
    repo_blocks.append("\n".join(lines))

    for path in merged_tickets_files(repo, roots.get(repo, "")):
        ticket_entries.append(f"  {repo}: {path}")

print(
    f"backlog floor: {total_ready} unassigned ready-for-agent "
    f"across {len(repos)} repo(s) (floor {floor}, target {target})"
)
for block in repo_blocks:
    print(block)

print("merged tickets.md ready to feed:")
if ticket_entries:
    for entry in ticket_entries:
        print(entry)
else:
    print("  none found")

if total_ready >= floor:
    print(f"STATUS: OK (supply {total_ready} >= floor {floor})")
    sys.exit(0)

print(
    f"STATUS: UNDER FLOOR (supply {total_ready} < floor {floor}; "
    f"run /to-tickets on merged docs/intent/*/tickets.md or triage backlog to reach >= {target})"
)
sys.exit(1)
PY
