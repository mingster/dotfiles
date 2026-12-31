#!/usr/bin/env bash
# Check unassigned ready-for-agent supply against the fleet floor (work_order.ready_floor, default 12; refill target = ready_floor + min_active)
# and list merged docs/intent/*/tickets.md files ready to convert with /to-tickets (#2744).
# Usage: check-backlog-floor.sh [-h | --help] [--config FILE] [--repo owner/name]... [--root owner/name=/path]... [--floor N] [--target N]
# Config discovery: --config, $FLEET_WATCH_CONFIG, ~/.claude/state/fleet-watch-elon.json,
# or ~/.config/fleet-watch/config.json (reads top-level repo_roots, issue_scan, pr_watch, babysit.repo_roots).
# Exit 0: supply >= floor. Exit 1: supply < floor. Exit 2: usage, config, or gh failure.
set -euo pipefail

usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit "${1:-2}"; }

cfg=""
cfg_set=0
floor=""
target=""
repos=()
roots=()

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage 0 ;;
    --config)
      [ $# -ge 2 ] || usage 2
      cfg=$2
      cfg_set=1
      shift 2
      ;;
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

if [ "$cfg_set" -eq 1 ]; then
  [ -n "$cfg" ] && [ -r "$cfg" ] || { echo "check-backlog-floor: cannot read config: $cfg" >&2; exit 2; }
elif [ -n "${FLEET_WATCH_CONFIG:-}" ]; then
  cfg=${FLEET_WATCH_CONFIG/#\~/$HOME}
  [ -r "$cfg" ] || { echo "check-backlog-floor: cannot read config: $cfg" >&2; exit 2; }
elif [ -r "$HOME/.claude/state/fleet-watch-elon.json" ]; then
  cfg="$HOME/.claude/state/fleet-watch-elon.json"
elif [ -r "$HOME/.config/fleet-watch/config.json" ]; then
  cfg="$HOME/.config/fleet-watch/config.json"
fi

# Pass repeated flags safely as JSON arrays via python3.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$SCRIPT_DIR" CFG_PATH="$cfg" FLOOR_ARG="$floor" TARGET_ARG="$target" \
  REPOS_LINES="$(printf '%s\n' ${repos[@]+"${repos[@]}"})" \
  ROOTS_LINES="$(printf '%s\n' ${roots[@]+"${roots[@]}"})" \
  python3 - <<'PY'
import glob
import importlib.util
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
# Capture a closing keyword followed by one or more comma/and-separated issue refs.
CLOSING_CLAUSE_RE = re.compile(
    r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|refs?)\b:?\s+"
    r"((?:[\w.-]+/[\w.-]+)?#\d+(?:\s*(?:,|and)\s*(?:[\w.-]+/[\w.-]+)?#\d+)*)",
    re.I,
)
ISSUE_REF_RE = re.compile(r"((?:[\w.-]+/[\w.-]+)?#\d+)(?!\d)")
BRANCH_ISSUE_RE = re.compile(r"(?<!\d)(\d+)(?!\d)")
TICKETS_PATH_RE = re.compile(r"^docs/intent/[^/]+/tickets\.md$")
GITHUB_URL_PREFIXES = (
    "git@github.com:",
    "ssh://git@github.com/",
    "git://github.com/",
    "https://github.com/",
    "http://github.com/",
)
GH_LIMIT = 200


def die(msg):
    print(f"check-backlog-floor: {msg}", file=sys.stderr)
    sys.exit(2)


def warn(msg):
    print(f"check-backlog-floor: warning: {msg}", file=sys.stderr)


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
        if not isinstance(item, str):
            continue
        item = item.strip()
        if item and item not in seen:
            seen.add(item)
            out.append(item)
    return out


def github_repo_from_url(url):
    text = (url or "").strip().rstrip("/")
    rest = None
    for prefix in GITHUB_URL_PREFIXES:
        if text.startswith(prefix):
            rest = text[len(prefix):]
            break
    if rest is None:
        return None
    if rest.endswith(".git"):
        rest = rest[:-4]
    owner, sep, name = rest.partition("/")
    if not sep or not owner or not name or "/" in name:
        return None
    return f"{owner}/{name}"


def github_repo_from_origin(path):
    if not path or not os.path.isdir(path):
        return None
    try:
        proc = subprocess.run(
            ["git", "-C", path, "config", "--get", "remote.origin.url"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    return github_repo_from_url(proc.stdout)


def iter_repo_root_entries(value):
    """Yield (explicit_repo_or_none, expanded_path) from dict, list, or string repo_roots."""
    if isinstance(value, str) and value.strip():
        yield None, os.path.expanduser(value.strip())
    elif isinstance(value, list):
        for item in value:
            yield from iter_repo_root_entries(item)
    elif isinstance(value, dict):
        for key, item in value.items():
            key_repo = key.strip() if isinstance(key, str) and "/" in key else None
            if isinstance(item, str) and item.strip():
                yield key_repo, os.path.expanduser(item.strip())
            else:
                yield from iter_repo_root_entries(item)


def repos_from_roots_value(value):
    """Return (derived_repos, repo_to_path) matching fleet-watch.py repos_from_roots."""
    derived_repos = []
    mapping = {}
    for key_repo, path in iter_repo_root_entries(value):
        repo = key_repo or github_repo_from_origin(path)
        if not repo:
            continue
        if repo not in mapping:
            mapping[repo] = path
            derived_repos.append(repo)
    return derived_repos, mapping


def run_gh_json_list(args, context):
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
        data = json.loads(proc.stdout or "null")
    except ValueError as exc:
        die(f"invalid JSON from gh for {context}: {exc}")
    if not isinstance(data, list):
        die(f"expected JSON list from gh for {context}, got {type(data).__name__}")
    if len(data) >= GH_LIMIT:
        warn(f"{context} reached --limit {GH_LIMIT}; results may be truncated")
    return data


def open_pr_issue_numbers(prs, repo):
    nums = set()
    repo_l = repo.lower()
    for pr in prs:
        if not isinstance(pr, dict):
            continue
        text = f"{pr.get('title') or ''}\n{pr.get('body') or ''}"
        for clause in CLOSING_CLAUSE_RE.findall(text):
            for ref in ISSUE_REF_RE.findall(clause):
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
            except (OSError, subprocess.SubprocessError) as exc:
                warn(f"git rev-parse {ref} failed in {root}: {exc}")
                verify = None
            if verify and verify.returncode == 0:
                try:
                    tree = subprocess.run(
                        ["git", "-C", root, "ls-tree", "-r", "--name-only", ref, "--", "docs/intent"],
                        capture_output=True,
                        text=True,
                        timeout=15,
                        check=False,
                    )
                except (OSError, subprocess.SubprocessError) as exc:
                    warn(f"git ls-tree {ref} failed in {root}: {exc}")
                    tree = None
                if tree and tree.returncode == 0:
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
    except (OSError, subprocess.SubprocessError) as exc:
        warn(f"gh api tree lookup failed for {repo}: {exc}")
        return []
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout).strip()
        warn(f"gh api tree lookup failed for {repo}: {err or f'exit {proc.returncode}'}")
        return []
    try:
        data = json.loads(proc.stdout or "{}")
    except ValueError as exc:
        warn(f"invalid JSON from gh api tree lookup for {repo}: {exc}")
        return []
    if not isinstance(data, dict):
        warn(f"unexpected JSON from gh api tree lookup for {repo}: expected object")
        return []
    if data.get("truncated"):
        warn(f"gh api git tree for {repo} is truncated; tickets.md list may be incomplete")
    paths = [
        entry.get("path", "")
        for entry in (data.get("tree") or [])
        if isinstance(entry, dict)
        and entry.get("type") == "blob"
        and TICKETS_PATH_RE.match(entry.get("path") or "")
    ]
    return sorted(unique_keep_order(paths))


cfg = load_config(os.environ.get("CFG_PATH") or "")
issue_scan_cfg = cfg.get("issue_scan") if isinstance(cfg.get("issue_scan"), dict) else {}
pr_watch_cfg = cfg.get("pr_watch") if isinstance(cfg.get("pr_watch"), dict) else {}
babysit_cfg = cfg.get("babysit") if isinstance(cfg.get("babysit"), dict) else {}
work_order_cfg = cfg.get("work_order") if isinstance(cfg.get("work_order"), dict) else {}

top_repos, top_roots = repos_from_roots_value(cfg.get("repo_roots"))
scan_root_repos, scan_roots = repos_from_roots_value(issue_scan_cfg.get("repo_roots"))
babysit_root_repos, babysit_roots = repos_from_roots_value(babysit_cfg.get("repo_roots"))

roots = {}
for src in (babysit_roots, scan_roots, top_roots):
    roots.update(src)
for line in os.environ.get("ROOTS_LINES", "").splitlines():
    if "=" in line:
        k, v = line.split("=", 1)
        if k.strip() and v.strip():
            roots[k.strip()] = os.path.expanduser(v.strip())

cli_repos = [line for line in os.environ.get("REPOS_LINES", "").splitlines() if line.strip()]
if cli_repos:
    repos = unique_keep_order(cli_repos)
else:
    scan_repos = issue_scan_cfg.get("repos") if isinstance(issue_scan_cfg.get("repos"), list) else []
    pr_repos = pr_watch_cfg.get("repos") if isinstance(pr_watch_cfg.get("repos"), list) else []
    repos = unique_keep_order(top_repos + scan_repos + pr_repos + scan_root_repos + babysit_root_repos)

if not repos:
    die("no repos configured; pass --repo owner/name or configure repo_roots / issue_scan.repos / pr_watch.repos")

if "backlog_floor" in work_order_cfg:
    warn("work_order.backlog_floor is removed; use work_order.ready_floor instead (ignoring old value)")
if "backlog_refill_target" in issue_scan_cfg:
    warn("issue_scan.backlog_refill_target is removed; refill target is ready_floor + min_active (ignoring old value)")

raw_floor = work_order_cfg.get("ready_floor")
if "ready_floor" in work_order_cfg and (isinstance(raw_floor, bool) or not isinstance(raw_floor, int) or raw_floor < 0):
    warn(f"work_order.ready_floor={raw_floor!r} is not zero or a positive integer; ignored")
cfg_floor = raw_floor if isinstance(raw_floor, int) and not isinstance(raw_floor, bool) and raw_floor >= 0 else 12

floor_arg = os.environ.get("FLOOR_ARG") or ""
floor = int(floor_arg) if floor_arg else cfg_floor

raw_min_active = work_order_cfg.get("min_active")
if isinstance(raw_min_active, int) and not isinstance(raw_min_active, bool) and raw_min_active >= 1:
    min_active = raw_min_active
else:
    min_active = cfg_floor if cfg_floor > 0 else 12

target_arg = os.environ.get("TARGET_ARG") or ""
if target_arg:
    target = int(target_arg)
else:
    target = 0 if floor == 0 else (floor + min_active)

def load_fleet_watch():
    script_dir = os.environ.get("SCRIPT_DIR") or ""
    if not script_dir:
        return None
    fw_path = os.path.join(script_dir, "fleet-watch.py")
    if not os.path.isfile(fw_path):
        return None
    spec = importlib.util.spec_from_file_location("_cbf_fleet_watch", fw_path)
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    sys.modules["_cbf_fleet_watch"] = mod
    spec.loader.exec_module(mod)
    return mod


fw = load_fleet_watch()
total_ready = 0
repo_blocks = []
ticket_entries = []

for repo in repos:
    issues = run_gh_json_list(
        [
            "issue", "list", "-R", repo,
            "--state", "open",
            "--label", "ready-for-agent",
            "--limit", str(GH_LIMIT),
            "--json", "number,title,body,labels,assignees",
        ],
        f"issues in {repo}",
    )
    claimed_raw = run_gh_json_list(
        [
            "issue", "list", "-R", repo,
            "--state", "open",
            "--label", CLAIM_LABEL,
            "--limit", str(GH_LIMIT),
            "--json", "number,title,body,labels",
        ],
        f"claimed issues in {repo}",
    )
    claimed = [
        row for row in claimed_raw
        if isinstance(row, dict) and CLAIM_LABEL in {
            entry.get("name")
            for entry in (row.get("labels") or [])
            if isinstance(entry, dict) and entry.get("name")
        }
    ]
    prs = run_gh_json_list(
        [
            "pr", "list", "-R", repo,
            "--state", "open",
            "--limit", str(GH_LIMIT),
            "--json", "number,title,body,headRefName,files,state",
        ],
        f"PRs in {repo}",
    )
    pr_nums = open_pr_issue_numbers(prs, repo)

    eligible_rows = []
    excluded_in_progress = 0
    excluded_assigned = 0
    excluded_open_pr = 0
    excluded_hold = 0
    excluded_overlap = 0

    for issue in issues:
        if not isinstance(issue, dict):
            continue
        num = issue.get("number")
        labels = {
            entry.get("name")
            for entry in (issue.get("labels") or [])
            if isinstance(entry, dict) and entry.get("name")
        }
        if "ready-for-agent" not in labels:
            continue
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
        if fw is not None and (claimed or prs):
            is_fix = fw.fix_round_ready_issue(issue)
            if fw.cross_pass_overlap_blocker(
                repo, issue, claimed_issues=claimed, pr_rows=prs, config=cfg, is_fix_round=is_fix,
            ) is not None:
                excluded_overlap += 1
                continue
        eligible_rows.append(issue)

    if fw is not None:
        disjoint_ready = fw.ready_supply(
            [(repo, row) for row in eligible_rows],
            lambda _r, _i: False,
            claimed_by_repo={repo: claimed},
            prs_by_repo={repo: prs},
            config=cfg,
        )
    else:
        disjoint_ready = len(eligible_rows)
    collapsed = max(0, len(eligible_rows) - disjoint_ready)
    total_ready += disjoint_ready
    overlap_note = f", {excluded_overlap} active-overlap, {collapsed} pairwise-overlap" if (excluded_overlap or collapsed) else ""
    summary = (
        f"  {repo}: {disjoint_ready} ready "
        f"(excluded: {excluded_in_progress} in-progress, {excluded_assigned} assigned, "
        f"{excluded_open_pr} open-pr, {excluded_hold} hold{overlap_note})"
    )
    lines = [summary]
    for row in eligible_rows:
        lines.append(f"    #{row.get('number')} {row.get('title') or ''}")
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
