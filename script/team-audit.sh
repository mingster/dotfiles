#!/usr/bin/env bash
# team-audit.sh: deterministic checks of the agent team files. The judgement part is the team-audit skill.
#
# Usage:
#   ~/dotfiles/script/team-audit.sh [<project-root> ...]   (default: one project root per line in script/team-audit.local.conf, untracked)
#   ~/dotfiles/script/team-audit.sh --check [--config <path>] [--now <ISO>] [<project-root> ...]
#   ~/dotfiles/script/team-audit.sh --report [--config <path>] [--now <ISO>] [<project-root> ...]
#   ~/dotfiles/script/team-audit.sh --auto-file [--dry-run] [--config <path>] [--now <ISO>] [--state-file <path>] [--issue-repo <owner/name>] [<project-root> ...]
#   ~/dotfiles/script/team-audit.sh --log <finding> <evidence>
#   TEAM_AUDIT_RUN_METRICS=1 ~/dotfiles/script/team-audit.sh   (also prints script/team-audit-metrics.ts --repo <owner/name> per project)
#
# Six base checks (default mode), each printed as "FINDING <check>: <detail>":
#   sync      agent-team.sh check passes for each project (a project that is DOTFILES itself is skipped)
#   budget    every role file (.claude/agents/*.md, project and template) is at most ROLE_WORD_BUDGET words (800)
#   wording   no banned wording in team files: implementation workers and release-manager
#             merge PRs, the phrase "open a PR and merge it",
#             task_plan.md or progress.md ledgers, the old orca claude-teams layout,
#             a coordinator wait whose --types omit status
#   skills    every SKILL.md has name and description frontmatter; the skill lock does not track a
#             locally customized skill (LOCAL_SKILLS, default orca-team); the orca-team helper scripts
#             exist; every role file `skills:` entry is a skill in dotfiles, the template, the project
#             or ORCA_SKILLS (Orca bundled, default "orchestration orca-cli")
#   labels    no open issue of a project (repo read from its origin remote) carries ready-for-agent
#             together with a CONFLICT_LABELS label (default: blocked owner deferred tracking
#             needs-triage needs-elon needs-redesign). One gh issue list per project; a gh or network failure prints
#             "WARN labels" and is not a finding.
#   receipt   every non-merge commit touching role files (templates/agent-team/.claude/agents/ in
#             DOTFILES, .claude/agents/ in each project) carries an "Owner-approved:" trailer (owner
#             rule 2026-11-02). Only commits after the baseline count: ROLE_RECEIPT_BASE holds the shas
#             recorded at the last audit (unset or empty: the default set below), space separated,
#             and each repo uses the first one it contains.
#             A repo with none falls back to commits since 2026-11-03.
#
# --check adds unified repo discovery (fleet-watch repo_roots, falling back to script/team-audit.local.conf,
# always including mingster/dotfiles per #2403) and these unified checks:
#   pipeline-regression  script/check-pipeline-regression.sh --root DOTFILES
#   agent-guide          script/check-agent-guide.sh (plus --project when .claude/skills exists)
#   pipeline-sla         script/check-pipeline-sla.py --check --json (or TEAM_AUDIT_SLA_SNAPSHOT)
#   ci-perf              script/check-ci-perf.py --check --json (or TEAM_AUDIT_CI_PERF_SNAPSHOT)
#   runner-capability    script/lib/audit_runner_capability.py: 2 or more failed head-checks receipts in 24h that name a
#                        capability the runner lacks (Playwright browser, tool, database host, Xcode)
#   wrap-up              script/lib/audit_wrap_up.py: P1 when a fleet host's newest wrap-up-daily round failed, is over 16
#                        hours old or missing, or its disk is low (LOW_DISK). An unreadable host is a WARN. Digest only,
#                        never auto-filed: the issue repo is public, and wrap-up.sh files its own issue in the private one
#   fleet-watch          P1 when workers are live and the newest `pass ok` in the fleet-watch log is over 30 minutes old or
#                        missing. A `no coordinator run` pass watches nothing, so it does not count. Digest only
#   stdin-scripts        script/lib/check-stdin-scripts.py: scripts of the projects that ignore a file argument and wait on
#                        stdin. Digest only, never auto-filed: a finding names files and the issue repo is public
#
# --report runs --check, then script/team-audit-metrics.ts per project (two gh calls each, stage
# times from the dispatch log TEAM_AUDIT_DISPATCHES, default ~/agent-state/team-dispatches.tsv, rows of
# issue, dispatched_at, repo and, since #1839, role; 3 column rows still read) and
# prints problems with evidence (FINDING and WARN lines plus the observation log),
# proposals with a recommended option, stage times (median, p75, max, samples, fully verified),
# budget_hit_rate_S/M/L, and worker_starts_per_pr_s/m/l_*.
# On a host with no worker-startup durations log, --report reads the coordinator's over ssh (host from
# TEAM_AUDIT_COORDINATOR_HOST, else coordinator_host in ship.local.json) and names the host it read, or says
# it was unreachable.
#
# --auto-file runs --check plus tier0-audit FAIL rate and observation log (count >= 2), separates
# auto-file domains from digest-only / needs-elon domains (receipt, model-family verdict drops,
# architecture hot spots), and enforces global rate caps on P2/P3 (2/24h, 5/7d; P0/P1 always file), 24h post-close cooldown,
# deduplication, 2-strike circuit breaker (3rd breach in 14d escalates to owner; sync is exempt), and
# brief-lint.sh validation on generated issue bodies. State lives in TEAM_AUDIT_AUTO_FILE_STATE
# (default ~/.claude/state/team-audit-auto-file.json). Add --dry-run to preview without creating issues.
#
# --log appends or bumps a row of the observation log TEAM_AUDIT_LOG (default
# ~/agent-state/team-observations.tsv: date, finding, evidence, count, fix ticket, status) and
# prints "promote: open a fix ticket for <finding>" from count 2.
#
# Time limits: a check that runs gh or another script is stopped with its children after
# TEAM_AUDIT_CHECK_TIMEOUT_S (default 120), and all of them share TEAM_AUDIT_CHECK_BUDGET_S (default 170). A stopped
# check prints "WARN <check>: timed out" and the run is never clean.
#
# Exit 0 when clean, 1 on any finding or timed out check (also for --check and --report), 2 on a usage error,
# 124 when --auto-file ran but a check timed out. Env: DOTFILES (default ~/dotfiles).
set -uo pipefail

DOTFILES="${DOTFILES:-$HOME/dotfiles}"
BUDGET="${ROLE_WORD_BUDGET:-800}"
LOCAL_SKILLS="${LOCAL_SKILLS:-orca-team}"
# Owner reviewed HEADs of 2026-12-19 (#2697). How to bump: docs/agents/team-audit.md.
ROLE_RECEIPT_BASE="${ROLE_RECEIPT_BASE:-eabe2342 990a0bd26e dc9cfb01c}"
HELPERS="worker-pane-close.sh worker-pane-retry.sh worker-watch.sh role-colors.tsv"
TEMPLATE="$DOTFILES/templates/agent-team"
HERE=$(cd "$(dirname "$0")" && pwd)

LOG_FILE="${TEAM_AUDIT_LOG:-$HOME/agent-state/team-observations.tsv}"

if [ "${1:-}" = "--log" ]; then
  if [ $# -ne 3 ] || [ -z "${2:-}" ] || [ -z "${3:-}" ]; then
    echo "team-audit: usage: team-audit.sh --log <finding> <evidence>" >&2
    exit 2
  fi
  mkdir -p "$(dirname "$LOG_FILE")"
  python3 - "$LOG_FILE" "$2" "$3" "${TEAM_AUDIT_DATE:-$(date +%Y-%m-%d)}" <<'PY'
import os, sys

path, finding, evidence, today = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
rows = []
if os.path.exists(path):
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.rstrip("\r\n")
            if not line:
                continue
            parts = line.split("\t")
            while len(parts) < 6:
                parts.append("")
            rows.append(parts[:6])

bumped = 0
for row in rows:
    if row[0] == "date" and row[1] == "finding":
        continue
    if row[1] == finding:
        try:
            cnt = int(row[3]) + 1
        except ValueError:
            cnt = 2
        row[0] = today
        ev_items = [x.strip() for x in row[2].split(",") if x.strip()]
        if evidence not in ev_items:
            ev_items.append(evidence)
        row[2] = ", ".join(ev_items)
        row[3] = str(cnt)
        if not row[4]:
            row[4] = "-"
        if not row[5]:
            row[5] = "open"
        bumped = cnt
        break

if not bumped:
    rows.append([today, finding, evidence, "1", "-", "open"])
    bumped = 1

with open(path, "w", encoding="utf-8") as fh:
    for row in rows:
        fh.write("\t".join(row) + "\n")

if bumped >= 2:
    print(f"promote: open a fix ticket for {finding}")
PY
  exit $?
fi

check_mode=0
report=0
auto_file=0
dry_run=0
CONFIG_OVERRIDE="${FLEET_WATCH_CONFIG:-}"
NOW_OVERRIDE="${TEAM_AUDIT_NOW:-}"
STATE_FILE="${TEAM_AUDIT_AUTO_FILE_STATE:-$HOME/.claude/state/team-audit-auto-file.json}"
ISSUE_REPO="${TEAM_AUDIT_ISSUE_REPO:-mingster/dotfiles}"
PROJECTS=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,76p' "$0"; exit 0 ;;
    --check) check_mode=1; shift ;;
    --report) report=1; shift ;;
    --auto-file) auto_file=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    --config)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "team-audit: --config needs a path" >&2; exit 2; }
      CONFIG_OVERRIDE="$2"; shift 2 ;;
    --now)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "team-audit: --now needs an ISO timestamp" >&2; exit 2; }
      NOW_OVERRIDE="$2"; shift 2 ;;
    --state-file)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "team-audit: --state-file needs a path" >&2; exit 2; }
      STATE_FILE="$2"; shift 2 ;;
    --issue-repo)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "team-audit: --issue-repo needs owner/name" >&2; exit 2; }
      ISSUE_REPO="$2"; shift 2 ;;
    --) shift; while [ $# -gt 0 ]; do PROJECTS+=("$1"); shift; done ;;
    -*) echo "team-audit: unknown flag $1" >&2; exit 2 ;;
    *) PROJECTS+=("$1"); shift ;;
  esac
done

unified_mode=0
if [ "$check_mode" -eq 1 ] || [ "$report" -eq 1 ] || [ "$auto_file" -eq 1 ]; then
  unified_mode=1
fi

repo_of() { # <project root>: owner/name of its GitHub origin, or nothing
  local url repo
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 0
  repo=$(echo "$url" | sed -nE 's#^(https://([^@/]+@)?|ssh://git@|git@)github\.com[:/]([^/]+/[^/]+)$#\3#p')
  echo "${repo%.git}"
}

canonical_dir() { # <dir>: physical path if it exists, else echo input
  if [ -d "$1" ]; then
    (cd "$1" 2>/dev/null && pwd -P) || echo "$1"
  else
    echo "$1"
  fi
}

fleet_watch_config_path() {
  if [ -n "$CONFIG_OVERRIDE" ]; then
    echo "${CONFIG_OVERRIDE/#\~/$HOME}"
    return 0
  fi
  local cand
  for cand in "$HOME/.claude/state/fleet-watch-elon.json" "$HOME/.config/fleet-watch/config.json"; do
    if [ -f "$cand" ] && [ -r "$cand" ]; then
      echo "$cand"
      return 0
    fi
  done
  return 0
}

discover_fleet_watch_entries() { # <config path>: prints "PATH<TAB><dir>" and "REPO<TAB><owner/name>"
  local cfg="$1"
  [ -n "$cfg" ] && [ -f "$cfg" ] || return 0
  python3 - "$cfg" <<'PY'
import json, os, sys

cfg_path = sys.argv[1]
try:
    with open(cfg_path, encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, ValueError):
    sys.exit(0)
if not isinstance(data, dict):
    sys.exit(0)

paths = []
repos = []
seen_paths = set()
seen_repos = set()

def add_path(raw):
    if not isinstance(raw, str) or not raw.strip():
        return
    p = os.path.expanduser(raw.strip())
    if p not in seen_paths:
        seen_paths.add(p)
        paths.append(p)

def add_repo(raw):
    if not isinstance(raw, str):
        return
    r = raw.strip()
    parts = r.split("/")
    if len(parts) == 2 and all(parts) and not r.startswith("/") and r not in seen_repos:
        seen_repos.add(r)
        repos.append(r)

def walk_roots(val):
    if isinstance(val, str):
        add_path(val)
    elif isinstance(val, list):
        for item in val:
            walk_roots(item)
    elif isinstance(val, dict):
        for key, item in val.items():
            if isinstance(key, str) and "/" in key and not key.startswith("/") and len(key.strip().split("/")) == 2:
                add_repo(key)
            if isinstance(item, str):
                add_path(item)
            else:
                walk_roots(item)

walk_roots(data.get("repo_roots"))
for section in ("issue_scan", "babysit"):
    block = data.get(section)
    if isinstance(block, dict):
        walk_roots(block.get("repo_roots"))
for section in ("issue_scan", "pr_watch"):
    block = data.get(section)
    if isinstance(block, dict) and isinstance(block.get("repos"), list):
        for entry in block["repos"]:
            add_repo(entry)

for p in paths:
    print(f"PATH\t{p}")
for r in repos:
    print(f"REPO\t{r}")
PY
}

EXPLICIT_PROJECTS=()
explicit_projects=0
if [ ${#PROJECTS[@]} -gt 0 ]; then
  EXPLICIT_PROJECTS=("${PROJECTS[@]}")
  explicit_projects=1
fi

CONF="${TEAM_AUDIT_CONF:-$DOTFILES/script/team-audit.local.conf}"
FW_REPOS=()
fw_cfg=""
if [ "$unified_mode" -eq 1 ]; then
  if [ -n "$CONFIG_OVERRIDE" ] || [ "$explicit_projects" -eq 0 ]; then
    fw_cfg=$(fleet_watch_config_path)
  fi
fi
if [ "$explicit_projects" -eq 0 ]; then
  if [ "$unified_mode" -eq 1 ] && [ -n "$fw_cfg" ]; then
    while IFS=$'\t' read -r kind val; do
      case "$kind" in
        PATH) [ -n "$val" ] && PROJECTS+=("$val") ;;
        REPO) [ -n "$val" ] && FW_REPOS+=("$val") ;;
      esac
    done < <(discover_fleet_watch_entries "$fw_cfg")
  fi
  if [ ${#PROJECTS[@]} -eq 0 ] && [ -f "$CONF" ]; then
    while IFS= read -r line; do
      case "$line" in ''|'#'*) continue ;; esac
      PROJECTS+=("${line/#\~/$HOME}")
    done < "$CONF"
  fi
fi

# Owner rule #2403: always include mingster/dotfiles in unified modes (--check, --report, --auto-file).
if [ "$unified_mode" -eq 1 ]; then
  dotfiles_real=$(canonical_dir "$DOTFILES")
  has_dotfiles=0
  for proj in "${PROJECTS[@]}"; do
    if [ "$(canonical_dir "$proj")" = "$dotfiles_real" ]; then
      has_dotfiles=1; break
    fi
    if [ "$(repo_of "$proj")" = "mingster/dotfiles" ]; then
      has_dotfiles=1; break
    fi
  done
  if [ "$has_dotfiles" -eq 0 ] && [ -d "$DOTFILES" ]; then
    PROJECTS+=("$DOTFILES")
  fi
fi

[ ${#PROJECTS[@]} -eq 0 ] && { echo "team-audit: pass project roots or list them in $CONF" >&2; exit 2; }
[ -d "$TEMPLATE" ] || { echo "team-audit: missing $TEMPLATE (set DOTFILES)" >&2; exit 2; }

collect_repos() { # prints unique owner/name repos across PROJECTS and FW_REPOS, always including mingster/dotfiles
  local seen=" " r proj
  for proj in "${PROJECTS[@]}"; do
    [ -d "$proj" ] || continue
    r=$(repo_of "$proj")
    if [ -n "$r" ]; then
      case "$seen" in *" $r "*) ;; *) seen="$seen$r "; echo "$r" ;; esac
    fi
  done
  if [ ${#FW_REPOS[@]} -gt 0 ]; then
    for r in "${FW_REPOS[@]}"; do
      case "$seen" in *" $r "*) ;; *) seen="$seen$r "; echo "$r" ;; esac
    done
  fi
  case "$seen" in *" mingster/dotfiles "*) ;; *) echo "mingster/dotfiles" ;; esac
}

# Run a command in its own process group and stop the whole group after <seconds>, so a hung grandchild cannot hold the
# output pipe open. Exit 124 on the limit, else the command's own exit. A TERM or INT to this helper stops the group too.
bounded() { # <seconds> <command...>
  perl -e '
    use POSIX ":sys_wait_h";
    my $limit = shift;
    my $pid = fork;
    exit 127 unless defined $pid;
    if (!$pid) { setpgrp(0, 0); exec { $ARGV[0] } @ARGV; exit 127 }
    setpgrp($pid, $pid);
    my $stop = sub {
      my ($code, $ticks) = @_;
      kill "TERM", -$pid;
      for (1 .. $ticks) { last if waitpid($pid, WNOHANG) != 0; select(undef, undef, undef, 0.1) }
      kill "KILL", -$pid;
      exit $code;
    };
    $SIG{ALRM} = sub { $stop->(124, 20) };
    $SIG{TERM} = sub { $stop->(143, 2) };
    $SIG{INT} = sub { $stop->(130, 2) };
    alarm $limit;
    waitpid($pid, 0);
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
  ' "$@"
}

CHECK_TIMEOUT="${TEAM_AUDIT_CHECK_TIMEOUT_S:-120}"
CHECK_BUDGET="${TEAM_AUDIT_CHECK_BUDGET_S:-170}"
bounded_check() { # <command...>: the per check limit, or what is left of the shared budget when that is less
  local limit=$((CHECK_BUDGET - SECONDS))
  [ "$limit" -gt 0 ] || return 124
  [ "$limit" -le "$CHECK_TIMEOUT" ] || limit=$CHECK_TIMEOUT
  bounded "$limit" "$@"
}
timeouts=0
timed_out() { echo "WARN $1: timed out${2:+ for $2}, so its findings are missing"; timeouts=$((timeouts + 1)); }

if [ "$auto_file" -eq 1 ]; then
  # Limits in seconds from the start: checks end by 200, tier0-audit by 240, filing by 300. The brief needs up to 110
  # more, so the daily job ends before Orca stops it at 600.
  CHECK_BUDGET=240
  af_dir=$(mktemp -d); trap 'rm -rf "$af_dir"' EXIT
  check_args=(--check)
  [ -n "$CONFIG_OVERRIDE" ] && check_args+=(--config "$CONFIG_OVERRIDE")
  [ -n "$NOW_OVERRIDE" ] && check_args+=(--now "$NOW_OVERRIDE")
  if [ "$explicit_projects" -eq 1 ]; then
    checks_out=$(bounded 200 bash "$0" "${check_args[@]}" "${EXPLICIT_PROJECTS[@]}" 2>&1); checks_rc=$?
  else
    checks_out=$(bounded 200 bash "$0" "${check_args[@]}" 2>&1); checks_rc=$?
  fi
  if [ "$checks_rc" -eq 124 ]; then
    checks_out="$checks_out"$'\n'"$(timed_out team-audit)"
    checks_rc=1
  fi
  [ "$checks_rc" -le 1 ] || { echo "$checks_out" >&2; exit "$checks_rc"; }
  printf '%s\n' "$checks_out" > "$af_dir/checks.txt"
  cat "$af_dir/checks.txt"
  timeouts=$(grep -c '^WARN [^:]*: timed out' "$af_dir/checks.txt")

  : > "$af_dir/tier0.tsv"
  if [ -f "$HERE/tier0-audit.py" ]; then
    if [ "${TEAM_AUDIT_SKIP_LIVE_CHECKS:-0}" = "1" ]; then
      echo "WARN tier0-audit: skipped (TEAM_AUDIT_SKIP_LIVE_CHECKS=1)"
    else
      while IFS= read -r r; do
        [ -n "$r" ] || continue
        t_err="$af_dir/tier0.err"
        t_out=$(bounded_check python3 "$HERE/tier0-audit.py" report --repo "$r" 2>"$t_err"); t_rc=$?
        if [ "$t_rc" -eq 124 ]; then timed_out tier0-audit "$r"; continue; fi
        if [ "$t_rc" -ne 0 ]; then
          t_err_line=$(tail -n 1 "$t_err" 2>/dev/null)
          echo "WARN tier0-audit: report failed for $r (${t_err_line:-exit $t_rc})"
          continue
        fi
        if grep -q 'over the bar' <<<"$t_out"; then
          rate_line=$(echo "$t_out" | grep 'over the bar' | head -n 1 | sed 's/^ *//')
          printf 'tier0-audit\t%s: %s\n' "$r" "$rate_line" >> "$af_dir/tier0.tsv"
        fi
      done < <(collect_repos)
    fi
  fi

  PYTHONUNBUFFERED=1 bounded $((300 - SECONDS)) python3 - "$af_dir/checks.txt" "$af_dir/tier0.tsv" "$LOG_FILE" "$STATE_FILE" "$ISSUE_REPO" \
    "$NOW_OVERRIDE" "$dry_run" "$DOTFILES" "$HERE/brief-lint.sh" <<'AUTOFILE'
import datetime as dt
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

(
    checks_path,
    tier0_path,
    obs_path,
    state_path,
    issue_repo,
    now_raw,
    dry_run_raw,
    dotfiles,
    brief_lint,
) = sys.argv[1:10]
dry_run = dry_run_raw == "1"

MAX_PER_24H = 2
MAX_PER_7D = 5
RATE_CAP_EXEMPT = frozenset(("P0", "P1"))
COOLDOWN_SECONDS = 24 * 3600
STRIKE_WINDOW_SECONDS = 14 * 86400
CIRCUIT_BREAKER_STRIKE = 3
# Sync drift is expected after every template merge, so it never goes to the owner (#2951).
CIRCUIT_BREAKER_EXEMPT = frozenset(("sync",))

AUTO_FILE_DOMAINS = frozenset((
    "ci-perf",
    "pipeline-sla",
    "pipeline-regression",
    "sync",
    "budget",
    "wording",
    "skills",
    "labels",
    "agent-guide",
    "tier0-audit",
    "observation",
    "runner-capability",
    "fleet-health",
))

DEFAULT_ALLOWED_FILE = {
    "ci-perf": "script/check-ci-perf.py",
    "pipeline-sla": "script/check-pipeline-sla.py",
    "pipeline-regression": "script/check-pipeline-regression.sh",
    "sync": "script/agent-team.sh",
    "budget": "script/team-audit.sh",
    "wording": "script/team-audit.sh",
    "skills": "script/team-audit.sh",
    "labels": "script/team-audit.sh",
    "agent-guide": "script/check-agent-guide.sh",
    "tier0-audit": "script/tier0-audit.py",
    "observation": "script/team-audit.sh",
    "runner-capability": "script/head-checks.sh",
    "fleet-health": "script/fleet-health-check.sh",
}

DEFAULT_VERIFY_CMD = {
    "ci-perf": "python3 script/check-ci-perf.py --check",
    "pipeline-sla": "python3 script/check-pipeline-sla.py --check",
    "pipeline-regression": "bash script/check-pipeline-regression.sh",
    "agent-guide": "bash script/check-agent-guide.sh",
    "tier0-audit": "python3 script/tier0-audit.py report --repo mingster/dotfiles",
    "fleet-health": "bash script/fleet-health-check.sh --check",
}

P0_SLOS = frozenset(("pr_cycle_time", "cold_review", "body_gate_and_parked"))
CI_PERF_SEVERITY = {
    "single_test_file_outlier": "P2",
}
ISSUE_NUM_RE = re.compile(r"/issues/(\d+)\b")
SLUG_RE = re.compile(r"[^a-z0-9._-]+")
FILE_HINT_RE = re.compile(r"(?:script|templates|docs|\.agents|\.claude)/[A-Za-z0-9._/-]+\.(?:sh|py|ts|md|json)")


def parse_ts(val):
    if not val or not isinstance(val, str):
        return None
    text = val.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def fmt_ts(val):
    return val.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def slugify(text, limit=48):
    s = SLUG_RE.sub("-", text.lower()).strip("-._")
    return (s[:limit].rstrip("-._")) or "item"


def load_state(path):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except FileNotFoundError:
        return {"filed_events": [], "fingerprints": {}}
    except (OSError, ValueError) as exc:
        print(f"team-audit: cannot read auto-file state {path}: {exc}", file=sys.stderr)
        sys.exit(2)
    if not isinstance(data, dict):
        print(f"team-audit: invalid auto-file state {path}: expected JSON object", file=sys.stderr)
        sys.exit(2)
    filed_events = data.get("filed_events", [])
    fingerprints = data.get("fingerprints", {})
    if not isinstance(filed_events, list) or not isinstance(fingerprints, dict):
        print(f"team-audit: invalid auto-file state {path}: filed_events must be list and fingerprints must be object", file=sys.stderr)
        sys.exit(2)
    data["filed_events"] = filed_events
    data["fingerprints"] = fingerprints
    return data


def save_state_atomic(path, data):
    target = pathlib.Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(target.parent), prefix=".team-audit-af-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.replace(tmp_name, target)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def classify_domain(check, detail):
    low_c = check.strip().lower()
    low_d = detail.strip().lower()
    if low_c == "receipt":
        return True, "receipt"
    if low_c in ("verdict-drop", "model-verdict"):
        return True, "verdict-drop"
    if low_c in ("architecture", "arch-hotspot"):
        return True, "architecture"
    if any(k in low_d for k in ("verdict drop", "verdict-drop", "model-family", "model family", "first_pass_verdict_rate")):
        return True, "verdict-drop"
    if any(k in low_d for k in ("architecture hot spot", "architecture hotspot", "arch-hotspot", "hot spot")):
        return True, "architecture"
    if "owner-approved:" in low_d and "receipt" in low_d:
        return True, "receipt"
    if low_c not in AUTO_FILE_DOMAINS:
        return True, low_c or "unknown"
    return False, low_c


def make_fingerprint_and_key(domain, detail, key_hint=None):
    if domain == "ci-perf":
        m = re.match(r"([a-z0-9_]+)\s+breach\b", detail)
        key = m.group(1) if m else slugify(detail.split(":", 1)[0])
    elif domain == "pipeline-sla":
        m = re.match(r"([a-z0-9_]+)\s*\(", detail)
        key = m.group(1) if m else slugify(detail.split(":", 1)[0])
    elif domain == "pipeline-regression":
        key = slugify(detail.split("(", 1)[0].split(":", 1)[0])
    elif domain == "tier0-audit":
        key = slugify(detail.split(":", 1)[0])
    elif domain == "labels":
        m = re.search(r"([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#\d+)", detail)
        key = slugify(m.group(1)) if m else slugify(detail)
    elif domain == "agent-guide":
        parts = detail.split(":", 1)[0].split()
        key = slugify(parts[-1] if parts else detail)
    elif domain == "budget":
        tok = detail.split(":", 1)[0].strip()
        key = slugify(os.path.basename(tok))
    elif domain == "wording":
        tok = detail.split(":", 1)[0].strip()
        key = slugify(os.path.basename(tok))
    elif domain == "skills":
        m = re.search(r"names\s+([A-Za-z0-9_.-]+)", detail)
        if m:
            key = slugify(f"missing-skill-{m.group(1)}")
        else:
            key = slugify(detail.split(":", 1)[0])
    elif domain == "sync":
        tok = detail.split(":", 1)[0].strip()
        key = slugify(os.path.basename(tok))
    elif domain == "observation":
        base = key_hint if key_hint is not None else re.sub(r"\s+\(logged\s.*$", "", detail)
        key = slugify(base)
    elif domain == "runner-capability":
        # Repo and pattern only: the count, hosts and PRs change between runs.
        m = re.match(r"(\S+): .*\(([a-z-]+);", detail)
        key = slugify(f"{m.group(2)}-{m.group(1)}") if m else slugify(detail.split(":", 1)[0])
    elif domain == "fleet-health":
        # Two issues at most: the report itself, and unhealthy hosts. Hosts and checks change between runs.
        key = "report" if re.match(r"report (missing|malformed|stale) ", detail) else "hosts"
    else:
        key = slugify(detail)
    return f"{domain}:{key}", key


def fleet_health_public(short_key, details):
    """Issue text for fleet-health. The issue repo is public, so hosts are counted, never named."""
    if short_key == "report":
        return "\n".join(details)
    hosts = {}
    for line in details:
        check, _, rest = line.partition(": ")
        hosts.setdefault(check, set()).add(rest.split(" ", 1)[0])
    lines = [f"{check}: unhealthy on {len(names)} fleet host(s)" for check, names in sorted(hosts.items())]
    return "\n".join([*lines, "Host names are in self-regression-daily.md on the coordinator."])


def pick_severity(domain, short_key, detail=""):
    if domain == "fleet-health":
        return "P0" if "(P0)" in detail else "P1"
    if domain == "pipeline-sla" and short_key in P0_SLOS:
        return "P0"
    if domain == "ci-perf":
        m = re.search(r"\bbreach \((P[0-2])\):", detail)
        if m:
            return m.group(1)
        return CI_PERF_SEVERITY.get(short_key, "P1")
    return "P1"


def pick_allowed_file(domain, detail):
    m = FILE_HINT_RE.search(detail)
    if m:
        candidate = m.group(0)
        if os.path.isfile(os.path.join(dotfiles, candidate)):
            return candidate
    return DEFAULT_ALLOWED_FILE.get(domain, "script/team-audit.sh")


def strike_text(domain, strike_num):
    if domain in CIRCUIT_BREAKER_EXEMPT:
        return f"breach {strike_num} in 14d"
    return f"strike {strike_num}/2 in 14d"


def build_body(domain, fp, short_key, severity, detail, checked_at, strike_num, escalation=False):
    allowed_file = pick_allowed_file(domain, detail)
    verify_extra = DEFAULT_VERIFY_CMD.get(domain, "bash script/team-audit.sh --check")
    if escalation:
        intro = (
            f"Circuit breaker tripped for `{fp}` (breach {strike_num} in 14 days as of {checked_at}). "
            f"Automated `ready-for-agent` filing is stopped for this fingerprint; owner and Elon review required."
        )
    else:
        intro = (
            f"Automated team-audit detected regression `{fp}` (severity {severity}, {strike_text(domain, strike_num)}, "
            f"checked {checked_at})."
        )
    return (
        f"{intro}\n\n"
        f"Cause: incident\n"
        f"Evidence: automated team-audit regression {fp} ({checked_at})\n"
        f"Domain: `{domain}`\n"
        f"Fingerprint: `{fp}`\n"
        f"Size: S\n\n"
        f"## Evidence\n\n"
        f"```text\n{detail}\n```\n\n"
        f"## Acceptance\n"
        f"- [ ] `{domain}` check for `{short_key}` returns clean without reproducing this regression\n"
        f"- [ ] Negative-path check verifies the failure condition is rejected or reported cleanly\n\n"
        f"## Out of scope\n"
        f"Unrelated pipeline, role, or policy changes outside `{fp}`.\n\n"
        f"## Verify\n"
        f"bash script/checks-local.sh\n"
        f"{verify_extra}\n\n"
        f"## Allowed files\n"
        f"- {allowed_file}\n\n"
        f"Grill approved: owner-approved team-audit auto-file policy (#2761, Decisions 1 and 4, 2026-12-20).\n\n"
        f"<!-- team-audit-fp: {fp} -->\n"
    )


def gh_json(args):
    try:
        proc = subprocess.run(args, capture_output=True, text=True, timeout=30, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        return None, str(exc)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip().splitlines()
        return None, (err[-1] if err else f"exit {proc.returncode}")
    try:
        return json.loads(proc.stdout or "null"), ""
    except ValueError as exc:
        return None, f"invalid JSON: {exc}"


def find_issue_by_title(title, state):
    rows, err = gh_json([
        "gh", "issue", "list", "--repo", issue_repo, "--state", state,
        "--limit", "50", "--search", f'"{title}" in:title',
        "--json", "number,title,closedAt",
    ])
    if err:
        return None, err
    if not isinstance(rows, list):
        return None, ""
    matches = [r for r in rows if isinstance(r, dict) and str(r.get("title") or "").strip() == title]
    if not matches:
        return None, ""
    if state == "closed":
        matches.sort(key=lambda r: r.get("closedAt") or "", reverse=True)
    return matches[0], ""


def view_issue(num):
    data, err = gh_json([
        "gh", "issue", "view", str(num), "--repo", issue_repo,
        "--json", "number,state,closedAt",
    ])
    if err or not isinstance(data, dict):
        return None, err
    return data, ""


def run_brief_lint(body, labels):
    if not os.path.isfile(brief_lint):
        return True, ""
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".md", delete=False) as tf:
        tf.write(body)
        tpath = tf.name
    try:
        proc = subprocess.run(
            ["bash", brief_lint, "--issue-body", "--labels", labels, tpath, dotfiles],
            capture_output=True, text=True, timeout=30, check=False,
        )
        out = (proc.stdout or proc.stderr or "").strip().replace("\n", " | ")
        return proc.returncode == 0, out
    except (OSError, subprocess.SubprocessError) as exc:
        return False, str(exc)
    finally:
        try:
            os.unlink(tpath)
        except OSError:
            pass


def create_issue(title, labels_list, body):
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".md", delete=False) as tf:
        tf.write(body)
        tpath = tf.name
    try:
        cmd = ["gh", "issue", "create", "--repo", issue_repo, "--title", title]
        for lbl in labels_list:
            cmd.extend(["--label", lbl])
        cmd.extend(["--body-file", tpath])
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=30, check=False)
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip().splitlines()
            return None, "", (err[-1] if err else f"exit {proc.returncode}")
        url = (proc.stdout or "").strip().splitlines()
        url_line = url[-1] if url else ""
        m = ISSUE_NUM_RE.search(url_line)
        return (int(m.group(1)) if m else None), url_line, ""
    except (OSError, subprocess.SubprocessError) as exc:
        return None, "", str(exc)
    finally:
        try:
            os.unlink(tpath)
        except OSError:
            pass


now = parse_ts(now_raw) if now_raw else dt.datetime.now(dt.timezone.utc)
if now is None:
    print(f"team-audit: invalid --now timestamp: {now_raw}", file=sys.stderr)
    sys.exit(2)
now_str = fmt_ts(now)

candidates = []
seen_fp = {}


def add_candidate(raw_check, detail, key_hint=None):
    is_digest, domain = classify_domain(raw_check, detail)
    fp, short_key = make_fingerprint_and_key(domain, detail, key_hint=key_hint)
    if fp in seen_fp:
        prev = seen_fp[fp]
        if detail not in prev["details"]:
            prev["details"].append(detail)
        return
    rec = {
        "digest_only": is_digest,
        "domain": domain,
        "fp": fp,
        "short_key": short_key,
        "details": [detail],
    }
    seen_fp[fp] = rec
    candidates.append(rec)


if os.path.isfile(checks_path):
    for raw in open(checks_path, encoding="utf-8"):
        line = raw.rstrip("\r\n")
        if line.startswith("FINDING "):
            rest = line[len("FINDING "):]
            if ":" in rest:
                chk, det = rest.split(":", 1)
                add_candidate(chk.strip(), det.strip())

if os.path.isfile(tier0_path):
    for raw in open(tier0_path, encoding="utf-8"):
        line = raw.rstrip("\r\n")
        if "\t" in line:
            chk, det = line.split("\t", 1)
            add_candidate(chk.strip(), det.strip())

if os.path.isfile(obs_path):
    for raw in open(obs_path, encoding="utf-8"):
        parts = raw.rstrip("\r\n").split("\t")
        if len(parts) < 4 or parts[:2] == ["date", "finding"]:
            continue
        while len(parts) < 6:
            parts.append("")
        date_s, finding_s, ev_s, count_s, ticket_s, status_s = parts[:6]
        if status_s and status_s.lower() not in ("open", "-"):
            continue
        if ticket_s and ticket_s != "-":
            continue
        if not count_s.isdigit() or int(count_s) < 2:
            continue
        add_candidate(
            "observation",
            f"{finding_s} (logged {date_s}, count {count_s}, evidence {ev_s})",
            key_hint=finding_s,
        )

state = load_state(state_path)
filed_events = state["filed_events"]
fp_map = state["fingerprints"]

print(f"## Auto-file summary ({now_str}, repo={issue_repo}, dry_run={'yes' if dry_run else 'no'})")
if not candidates:
    print("AUTO-FILE CLEAN: no actionable findings")
    sys.exit(0)

state_dirty = False
for cand in candidates:
    domain = cand["domain"]
    fp = cand["fp"]
    short_key = cand["short_key"]
    detail = "\n".join(cand["details"])
    if domain == "fleet-health":
        detail = fleet_health_public(short_key, cand["details"])

    if cand["digest_only"]:
        print(f"AUTO-FILE DIGEST-ONLY {domain} ({fp}): {cand['details'][0]} (needs-elon)")
        continue

    title = f"team-audit: {domain} {short_key}"[:120]
    esc_title = f"team-audit escalate: {domain} {short_key}"[:120]
    fp_state = fp_map.setdefault(fp, {
        "open_issue": None,
        "closed_at": None,
        "strikes": [],
        "circuit_broken": False,
        "escalation_issue": None,
        "last_title": title,
    })

    # 1. Deduplication against previously recorded open issue
    prev_num = fp_state.get("open_issue")
    if prev_num:
        info, err = view_issue(prev_num)
        if err:
            print(f"WARN auto-file: could not verify issue #{prev_num} for {fp} ({err}); skipped")
            continue
        if info and str(info.get("state") or "").upper() == "OPEN":
            print(f"AUTO-FILE DEDUP {fp}: already open as #{prev_num}")
            continue
        if info and str(info.get("state") or "").upper() == "CLOSED":
            fp_state["open_issue"] = None
            if info.get("closedAt"):
                fp_state["closed_at"] = info["closedAt"]
            state_dirty = True

    open_match, err = find_issue_by_title(title, "open")
    if err:
        print(f"WARN auto-file: gh open issue lookup failed for {fp} ({err}); skipped")
        continue
    if open_match:
        fp_state["open_issue"] = open_match.get("number")
        state_dirty = True
        print(f"AUTO-FILE DEDUP {fp}: already open as #{open_match.get('number')}")
        continue

    # 2. 24h post-close cooldown per fingerprint (both regular and escalation issues)
    closed_at_dt = parse_ts(fp_state.get("closed_at"))
    esc_num_prev = fp_state.get("escalation_issue")
    if esc_num_prev:
        einfo, eerr = view_issue(esc_num_prev)
        if not eerr and einfo and str(einfo.get("state") or "").upper() == "CLOSED":
            fp_state["escalation_issue"] = None
            esc_closed = parse_ts(einfo.get("closedAt"))
            if esc_closed is not None and (closed_at_dt is None or esc_closed > closed_at_dt):
                closed_at_dt = esc_closed
                fp_state["closed_at"] = fmt_ts(esc_closed)
            state_dirty = True
    lookup_err = ""
    for cand_title in (title, esc_title):
        closed_match, err = find_issue_by_title(cand_title, "closed")
        if err:
            lookup_err = err
            break
        if closed_match:
            remote_closed = parse_ts(closed_match.get("closedAt"))
            if remote_closed is not None and (closed_at_dt is None or remote_closed > closed_at_dt):
                closed_at_dt = remote_closed
                fp_state["closed_at"] = fmt_ts(remote_closed)
                state_dirty = True
    if lookup_err:
        print(f"WARN auto-file: gh closed issue lookup failed for {fp} ({lookup_err}); skipped")
        continue
    if closed_at_dt is not None:
        age_s = (now - closed_at_dt).total_seconds()
        if age_s < COOLDOWN_SECONDS:
            print(f"AUTO-FILE COOLDOWN {fp}: closed at {fmt_ts(closed_at_dt)} (24h cooldown active)")
            continue

    # 3. Prune strikes older than 14d; reset circuit_broken once strikes expire below threshold
    active_strikes = []
    for raw_s in fp_state.get("strikes") or []:
        sdt = parse_ts(raw_s)
        if sdt is not None and 0 <= (now - sdt).total_seconds() <= STRIKE_WINDOW_SECONDS:
            active_strikes.append(fmt_ts(sdt))
    if active_strikes != (fp_state.get("strikes") or []):
        fp_state["strikes"] = active_strikes
        state_dirty = True

    next_strike = len(active_strikes) + 1
    breaker_exempt = domain in CIRCUIT_BREAKER_EXEMPT
    if fp_state.get("circuit_broken") and (breaker_exempt or next_strike < CIRCUIT_BREAKER_STRIKE):
        fp_state["circuit_broken"] = False
        state_dirty = True
    if not breaker_exempt and (fp_state.get("circuit_broken") or next_strike >= CIRCUIT_BREAKER_STRIKE):
        fp_state["circuit_broken"] = True
        state_dirty = True
        esc_num = fp_state.get("escalation_issue")
        if esc_num:
            einfo, eerr = view_issue(esc_num)
            if not eerr and einfo and str(einfo.get("state") or "").upper() == "OPEN":
                print(f"AUTO-FILE CIRCUIT-BREAKER {fp}: auto-file stopped, already escalated as #{esc_num} (owner)")
                continue
        esc_match, eerr = find_issue_by_title(esc_title, "open")
        if eerr:
            print(f"WARN auto-file: gh escalation lookup failed for {fp} ({eerr}); skipped")
            continue
        if esc_match:
            fp_state["escalation_issue"] = esc_match.get("number")
            state_dirty = True
            print(f"AUTO-FILE CIRCUIT-BREAKER {fp}: auto-file stopped, already escalated as #{esc_match.get('number')} (owner)")
            continue

        esc_labels = ["owner", "P1", "role:ops", "size:S"]
        esc_labels_csv = ",".join(esc_labels)
        esc_body = build_body(domain, fp, short_key, "P1", detail, now_str, next_strike, escalation=True)
        lint_ok, lint_out = run_brief_lint(esc_body, esc_labels_csv)
        if not lint_ok:
            print(f"AUTO-FILE REFUSED {fp}: brief-lint failed on escalation ({lint_out})")
            continue
        if dry_run:
            print(f"AUTO-FILE DRY-RUN ESCALATE {fp}: circuit breaker tripped (breach {next_strike} in 14d), would file \"{esc_title}\" labels={esc_labels_csv}")
            continue
        enum, url, cerr = create_issue(esc_title, esc_labels, esc_body)
        if cerr:
            print(f"WARN auto-file: failed to create escalation for {fp} ({cerr})")
            continue
        fp_state["escalation_issue"] = enum
        active_strikes.append(now_str)
        fp_state["strikes"] = active_strikes
        state_dirty = True
        save_state_atomic(state_path, state)  # now, so a stop at the time limit keeps this filing
        print(f"AUTO-FILE ESCALATE {fp}: circuit breaker tripped (breach {next_strike} in 14d) -> {url} (labels={esc_labels_csv})")
        continue

    # 4. Global rate caps across all domains (max 2 / 24h, max 5 / 7d). P0 and P1 are filed past them (#2873).
    severity = pick_severity(domain, short_key, detail)
    recent_24h = 0
    recent_7d = 0
    for ev in filed_events:
        ets = parse_ts(ev.get("ts") if isinstance(ev, dict) else None)
        if ets is None:
            continue
        age_s = (now - ets).total_seconds()
        if 0 <= age_s <= 86400:
            recent_24h += 1
        if 0 <= age_s <= 7 * 86400:
            recent_7d += 1
    cap_hit = ""
    if recent_24h >= MAX_PER_24H:
        cap_hit = f"24h cap {recent_24h}/{MAX_PER_24H}"
    elif recent_7d >= MAX_PER_7D:
        cap_hit = f"7d cap {recent_7d}/{MAX_PER_7D}"
    if cap_hit and severity not in RATE_CAP_EXEMPT:
        print(f"AUTO-FILE RATE-CAP {fp}: skipped ({cap_hit} reached)")
        continue
    past_cap = f", {severity} filed past the {cap_hit}" if cap_hit else ""

    # 5. Brief-lint validation before creating issue
    labels = [severity, "ready-for-agent", "role:ops", "size:S"]
    labels_csv = ",".join(labels)
    body = build_body(domain, fp, short_key, severity, detail, now_str, next_strike, escalation=False)
    lint_ok, lint_out = run_brief_lint(body, labels_csv)
    if not lint_ok:
        print(f"AUTO-FILE REFUSED {fp}: brief-lint failed ({lint_out})")
        continue

    if dry_run:
        filed_events.append({"ts": now_str, "fp": fp, "issue": None, "title": title})
        print(f"AUTO-FILE DRY-RUN FILE {fp}: would file \"{title}\" labels={labels_csv} ({strike_text(domain, next_strike)}{past_cap})")
        continue

    num, url, cerr = create_issue(title, labels, body)
    if cerr:
        print(f"WARN auto-file: failed to create issue for {fp} ({cerr})")
        continue
    filed_events.append({"ts": now_str, "fp": fp, "issue": num, "title": title})
    fp_state["open_issue"] = num
    fp_state["last_title"] = title
    active_strikes.append(now_str)
    fp_state["strikes"] = active_strikes
    state_dirty = True
    save_state_atomic(state_path, state)  # now, so a stop at the time limit keeps this filing
    print(f"AUTO-FILE FILED {fp}: {url} (labels={labels_csv}, {strike_text(domain, next_strike)}{past_cap})")

if state_dirty and not dry_run:
    save_state_atomic(state_path, state)
AUTOFILE
  af_rc=$?
  [ "$af_rc" -ne 124 ] || timed_out auto-file
  if [ "$af_rc" -eq 0 ] && [ "$timeouts" -gt 0 ]; then af_rc=124; fi
  exit "$af_rc"
fi

if [ "$report" -eq 1 ]; then
  check_args=(--check)
  [ -n "$CONFIG_OVERRIDE" ] && check_args+=(--config "$CONFIG_OVERRIDE")
  [ -n "$NOW_OVERRIDE" ] && check_args+=(--now "$NOW_OVERRIDE")
  if [ "$explicit_projects" -eq 1 ]; then
    checks=$(bash "$0" "${check_args[@]}" "${EXPLICIT_PROJECTS[@]}" 2>&1); rc=$?
  else
    checks=$(bash "$0" "${check_args[@]}" 2>&1); rc=$?
  fi
  [ "$rc" -le 1 ] || { echo "$checks" >&2; exit "$rc"; }
  mdir=$(mktemp -d); trap 'rm -rf "$mdir"' EXIT
  dispatches="${TEAM_AUDIT_DISPATCHES:-$HOME/agent-state/team-dispatches.tsv}"
  i=0
  for proj in "${PROJECTS[@]}"; do
    repo=$(repo_of "$proj"); [ -n "$repo" ] || continue
    i=$((i + 1)); echo "$repo" > "$mdir/$i.repo"
    if ! command -v bun >/dev/null 2>&1; then echo "bun unavailable" > "$mdir/$i.err"; continue; fi
    args=(--repo "$repo" --json); [ -f "$dispatches" ] && args+=(--dispatches "$dispatches")
    bun "$HERE/team-audit-metrics.ts" "${args[@]}" > "$mdir/$i.json" 2> "$mdir/$i.err" || true
  done
  printf '%s\n' "$checks" > "$mdir/checks.txt"
  python3 - "$LOG_FILE" "$mdir" "$HERE" <<'REPORT' || exit 2
import glob, json, os, sys

log_path, mdir = sys.argv[1], sys.argv[2]
lines = open(os.path.join(mdir, "checks.txt"), encoding="utf-8").read().splitlines()
found = [l[len("FINDING "):] for l in lines if l.startswith("FINDING ")]
gaps = [l[len("WARN "):] for l in lines if l.startswith("WARN ")]
obs = []
if os.path.isfile(log_path):
    for raw in open(log_path, encoding="utf-8"):
        parts = raw.rstrip("\r\n").split("\t")
        if len(parts) < 2 or parts[:2] == ["date", "finding"]:
            continue
        obs.append((parts + [""] * 6)[:6])

# Recommended option A, then option B, per check.
FIX = {
    "sync": ("run agent-team.sh sync on the project and commit the result", "edit the dotfiles source, then sync"),
    "budget": ("move area detail out of the role file into a docs page it points to", "raise ROLE_WORD_BUDGET with the owner's approval"),
    "wording": ("reword the line to the current rule", "mark the line team-audit: allow when it quotes the old rule on purpose"),
    "skills": ("fix the skill or role file named in the finding", "add the name to ORCA_SKILLS when Orca ships that skill"),
    "labels": ("remove ready-for-agent until the conflicting label is cleared", "remove the conflicting label when the issue is ready"),
    "receipt": ("ask the owner for an Owner-approved: trailer on the commit", "revert the role file change"),
    "pipeline-regression": ("fix the failing invariant reported by check-pipeline-regression.sh", "revert the change that broke the invariant"),
    "agent-guide": ("fix the broken reference or trim the oversized guide file", "update external allowlist in check-agent-guide.sh"),
    "pipeline-sla": ("investigate the breaching SLO in check-pipeline-sla.py", "tune the SLO threshold with owner approval"),
    "ci-perf": ("optimize the slow CI job or reduce full-suite fallback rate", "raise the SLO threshold with owner approval"),
    "tier0-audit": ("audit and fix the failing tier 0 PR class", "tighten tier 0 eligibility"),
    "fleet-health": ("fix the host, or run fleet-health-check.sh again when the report is missing, malformed or stale", "take the host out of the fleet config"),
}

print("## Problems with evidence")
for f in found:
    print(f"- {f}")
for g in gaps:
    print(f"- gap, not checked: {g}")
print("- gap, not checked: transcripts of hosts other than the coordinator (workflow-from-chats reads only this host)")
for d, finding, evidence, count, ticket, status in obs:
    print(f"- {finding} (logged {d}, count {count}, evidence {evidence}, ticket {ticket or '-'}, status {status or 'open'})")

print("\n## Proposals with a recommended option")
for f in found:
    a, b = FIX.get(f.split(":", 1)[0], ("fix the file named in the finding", "record why it is a false positive"))
    print(f"- {f}\n  Recommended: A, {a}. B, {b}.")
for d, finding, evidence, count, ticket, status in obs:
    if count.isdigit() and int(count) >= 2:
        print(f"- {finding}: Recommended: A, open a fix ticket and hand the class to /correct. B, keep observing.")
    else:
        print(f"- {finding}: Recommended: A, keep observing until the count reaches 2. B, open a fix ticket now.")
if not (found or obs):
    print("- none: Recommended: A, keep the current rules. B, none.")

print("\n## Stage times")
repos = sorted(glob.glob(os.path.join(mdir, "*.repo")), key=lambda p: int(os.path.basename(p).split(".")[0]))
if not repos:
    print("No project with a GitHub origin. Samples: 0, fully verified: 0")
for rp in repos:
    base = rp[: -len(".repo")]
    print(f"\n### {open(rp).read().strip()}")
    try:
        m = json.load(open(base + ".json"))
    except (OSError, ValueError):
        err = open(base + ".err").read().strip() if os.path.exists(base + ".err") else ""
        print(f"Metrics unavailable ({err.splitlines()[-1] if err else 'no output'}). Samples: unknown, fully verified: unknown")
        continue
    print(f"Samples: {m['stage_samples']}, fully verified: {m['stage_samples_verified']}")
    print("| stage | median | p75 | max | samples | verified |")
    print("| --- | --- | --- | --- | --- | --- |")
    for st in ("queue", "build", "merge"):
        print(f"| {st} | {m[f'median_stage_{st}_minutes']} | {m[f'p75_stage_{st}_minutes']} | {m[f'max_stage_{st}_minutes']}"
              f" | {m[f'median_stage_{st}_minutes_n']} | {m[f'stage_{st}_verified']} |")
    keys = ("median_ticket_start_to_merge_minutes", "first_pass_checks_fail_rate", "first_pass_verdict_rate",
            "reopened_or_hotfix_rate", "p0_filed_this_month", "p1_filed_this_month")
    print("Delivery: " + ", ".join(f"{k}={m.get(k, 'unknown')}" for k in keys))
    budget_keys = ("budget_hit_rate_S", "budget_hit_rate_M", "budget_hit_rate_L")
    print("Budget hit rate: " + ", ".join(f"{k}={m.get(k, 'unknown')}" for k in budget_keys))
    start_keys = tuple(
        f"worker_starts_per_pr_{sz}_{stat}"
        for sz in ("s", "m", "l")
        for stat in ("median", "p90", "max", "n")
    )
    print("Worker starts per PR: " + ", ".join(f"{k}={m.get(k, 'unknown')}" for k in start_keys))

print("\n## Start and fleet-pull durations")
import re, statistics
home = os.path.expanduser("~")
sources = (
    ("worker-startup", os.path.join(os.environ.get("WORKER_STARTUP_STATE") or os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(home, ".local", "state"), "worker-startup"), "durations.log"), r"duration_s=(\d+)\s*$"),
    ("fleet-pull", os.environ.get("SHIP_FLEET_PULL_LOG") or os.path.join(home, ".claude", "state", "fleet-pull-after-ship.log"), r"^fleet-pull .* duration_s=(\d+)\s*$"),
)
def coordinator_host():
    """The coordinator host from TEAM_AUDIT_COORDINATOR_HOST or coordinator_host in ship.local.json. '' on the coordinator itself."""
    import json, socket, subprocess
    host = os.environ.get("TEAM_AUDIT_COORDINATOR_HOST", "")
    if not host:
        here = sys.argv[3]
        try:
            out = subprocess.run([sys.executable, os.path.join(here, "apply-local-overlay.py"), os.path.join(here, "ship.config.example.json"),
                                  os.path.join(here, "ship.local.json")], capture_output=True, text=True, timeout=10)
            host = json.loads(out.stdout).get("coordinator_host", "") or ""
        except (OSError, ValueError, subprocess.SubprocessError):
            host = ""
    return "" if host == socket.gethostname().split(".")[0] else host


def remote_log(host):
    """(text, error) of the coordinator's worker-startup durations log. text is None when ssh fails."""
    import subprocess
    try:
        r = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", host,
                            'cat "${WORKER_STARTUP_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/worker-startup}/durations.log"'],
                           capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.SubprocessError) as e:
        return None, str(e)
    if r.returncode != 0:
        return None, (r.stderr.strip().splitlines() or [f"ssh exit {r.returncode}"])[-1]
    return r.stdout, ""


print("| step | median_s | max_s | samples |")
print("| --- | --- | --- | --- |")
for name, path, pattern in sources:
    vals = []
    try:
        for raw in open(path, encoding="utf-8"):
            hit = re.search(pattern, raw)
            if hit:
                vals.append(int(hit.group(1)))
    except OSError:
        pass
    if not vals and name == "worker-startup":
        # Off the coordinator host the local log is empty: read the coordinator's over ssh (#1641).
        host = coordinator_host()
        if host:
            text, err = remote_log(host)
            if text is None:
                print(f"worker-startup: coordinator host {host} unreachable ({err}), no durations read")
            else:
                vals = [int(h.group(1)) for h in (re.search(pattern, r) for r in text.splitlines()) if h]
                print(f"worker-startup: read from coordinator host {host}")
    print(f"| {name} | {statistics.median(vals) if vals else 'unknown'} | {max(vals) if vals else 'unknown'} | {len(vals)} |")
REPORT
  # Tier 0 audit results of the past two weeks (#1730): each picked PR, its Audit result, and the FAIL rate against the 5 percent bar.
  for proj in "${PROJECTS[@]}"; do
    repo=$(repo_of "$proj"); [ -n "$repo" ] || continue
    python3 "$HERE/tier0-audit.py" report --repo "$repo" 2>&1 || echo "WARN tier0-audit: report failed for $repo"
  done
  bases=""
  for d in "$DOTFILES" "${PROJECTS[@]}"; do
    sha=$(git -C "$d" rev-parse --short HEAD 2>/dev/null) || continue
    case " $bases " in *" $sha "*) ;; *) bases="$bases $sha" ;; esac
  done
  echo "ROLE_RECEIPT_BASE=\"${bases# }\""
  exit "$rc"
fi

findings=0
finding() { echo "FINDING $1: $2"; findings=$((findings + 1)); }

# Banned wording, as extended regexes. A line may opt out with "team-audit: allow".
BANNED=(
  '(fullstack-dev|qa-sdet|support-csm|sales|architect-pm|teammate)s? merges (the |a |its |team )?PRs?'
  'release-manager merges (the |a |its |team )?PRs?'
  'open a PR and merge it'
  'task_plan\.md'
  '(^|[^_[:alnum:]])progress\.md'
  'orca claude-teams'
  '--types (worker_done|escalation|decision_gate|question|heartbeat)(,(worker_done|escalation|decision_gate|question|heartbeat))*([^,_[:alnum:]]|$)'
)

# Team files of one root: role files, model routing, team skills, team docs.
team_files() {
  local root="$1"
  for f in "$root"/.claude/agents/*.md "$root"/.claude/model-routing.md \
           "$root"/.agents/skills/*/*.md "$root"/docs/agents/*.md "$root"/fileServer/docs/agents/*.md; do
    [ -f "$f" ] && echo "$f"
  done
}

for proj in "${PROJECTS[@]}"; do
  if [ ! -d "$proj" ]; then finding sync "$proj: no such project"; continue; fi
  # dotfiles is the template source, not a consumer: skip the sync check, keep the other checks
  [ "$(cd "$proj" 2>/dev/null && pwd -P)" = "$(cd "$DOTFILES" 2>/dev/null && pwd -P)" ] && continue
  # shellcheck disable=SC2097,SC2098
  out=$(DOTFILES="$DOTFILES" bounded_check bash "$DOTFILES/script/agent-team.sh" check "$proj" 2>&1); sync_rc=$?
  if [ "$sync_rc" -eq 124 ]; then timed_out sync "$proj"
  elif [ "$sync_rc" -ne 0 ]; then finding sync "$proj: $(echo "$out" | head -3 | tr '\n' ' ')"; fi
done

ROOTS=("$TEMPLATE" "${PROJECTS[@]}")

for root in "${ROOTS[@]}"; do
  for f in "$root"/.claude/agents/*.md; do
    [ -f "$f" ] || continue
    n=$(wc -w < "$f" | tr -d ' ')
    [ "$n" -le "$BUDGET" ] || finding budget "$f: $n words (budget $BUDGET)"
  done
done

wording_files() {
  for root in "${ROOTS[@]}"; do [ -d "$root" ] && team_files "$root"; done
  [ -f "$DOTFILES/docs/agents/agent-team-architecture.md" ] && echo "$DOTFILES/docs/agents/agent-team-architecture.md"
}
hits=$(while IFS= read -r f; do
  for re in "${BANNED[@]}"; do
    grep -nE -- "$re" "$f" | grep -v 'team-audit: allow' | sed "s|^|$f:|" | cut -c1-220
  done
done < <(wording_files))
if [ -n "$hits" ]; then
  while IFS= read -r h; do finding wording "$h"; done <<< "$hits"
fi

seen_skill_roots=""
for root in "$DOTFILES" "$TEMPLATE" "${PROJECTS[@]}"; do
  root_real=$(canonical_dir "$root")
  case "$seen_skill_roots" in *"|$root_real|"*) continue ;; esac
  seen_skill_roots="${seen_skill_roots}|$root_real|"
  for f in "$root"/.agents/skills/*/SKILL.md; do
    [ -f "$f" ] || continue
    front=$(awk 'NR==1 && $0!="---"{exit} NR>1 && $0=="---"{exit} NR>1{print}' "$f")
    # A here-string, not echo |: grep -q exits at the first match and pipefail would report the SIGPIPE (#2917).
    grep -qE '^name: *[^ ]' <<<"$front" || finding skills "$f: no name in frontmatter"
    grep -qE '^description: *[^ ]' <<<"$front" || finding skills "$f: no description in frontmatter"
  done
done

LOCK="$DOTFILES/.agents/.skill-lock.json"
if [ -f "$LOCK" ]; then
  for s in $LOCAL_SKILLS; do
    python3 -c 'import json,sys; sys.exit(0 if sys.argv[2] in json.load(open(sys.argv[1])).get("skills",{}) else 1)' "$LOCK" "$s" \
      && finding skills "$LOCK tracks $s, so npx skills update would overwrite it (remove the entry)"
  done
fi

for h in $HELPERS; do
  [ -f "$DOTFILES/.agents/skills/orca-team/$h" ] || finding skills "missing $DOTFILES/.agents/skills/orca-team/$h"
done

ORCA_SKILLS="${ORCA_SKILLS:-orchestration orca-cli}"
for root in "$TEMPLATE" "${PROJECTS[@]}"; do
  for f in "$root"/.claude/agents/*.md; do
    [ -f "$f" ] || continue
    list=$(awk 'NR==1 && $0!="---"{exit} NR>1 && $0=="---"{exit} /^skills:/{print}' "$f" | sed -E 's/^skills: *\[?//; s/\] *$//; s/,/ /g')
    for n in $list; do
      case " $ORCA_SKILLS " in *" $n "*) continue ;; esac
      for d in "$DOTFILES" "$TEMPLATE" "$root"; do [ -f "$d/.agents/skills/$n/SKILL.md" ] && continue 2; done
      finding skills "$f: skills: names $n, which is not a skill in dotfiles, the template or the project"
    done
  done
done

# receipt: commits touching role files carry the Owner-approved: trailer.
# GitHub's squash merge can put a blank line before Co-authored-by:, which pushes Owner-approved: out of
# git's trailer block. The line is still a receipt (#1200).
owner_approved_line() { # <repo root> <sha>
  local msg
  msg=$(git -C "$1" log -1 --format=%B "$2" 2>/dev/null) || return 1
  grep -Eq '^Owner-approved:[[:space:]]*[^[:space:]]' <<<"$msg"
}
receipt_check() { # <repo root> <role path inside it>
  local top rows sha receipt subject base range=() b
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 0
  [ "$(cd "$top" && pwd -P)" = "$(cd "$1" && pwd -P)" ] || return 0
  for b in $ROLE_RECEIPT_BASE; do
    base=$(git -C "$1" rev-parse -q --verify "$b^{commit}" 2>/dev/null) && { range=("$base..HEAD"); break; }
  done
  [ ${#range[@]} -gt 0 ] || range=(--since="2026-11-03 00:00")
  rows=$(git -C "$1" log --no-merges "${range[@]}" \
    --format='%h%x1f%(trailers:key=Owner-approved,valueonly,separator=%x2C)%x1f%s' -- "$2" 2>/dev/null)
  while IFS=$'\x1f' read -r sha receipt subject; do
    [ -n "$sha" ] && [ -z "$receipt" ] && ! owner_approved_line "$1" "$sha" && finding receipt "$1: $sha touches $2 without an Owner-approved: trailer ($subject)"
  done <<< "$rows"
}
receipt_check "$DOTFILES" templates/agent-team/.claude/agents
for proj in "${PROJECTS[@]}"; do [ -d "$proj" ] && receipt_check "$proj" .claude/agents; done

# labels: an open ready-for-agent issue must not also carry a label that says it is not ready.
CONFLICT_LABELS="${CONFLICT_LABELS:-blocked owner deferred tracking needs-triage needs-elon needs-redesign}"
for proj in "${PROJECTS[@]}"; do
  [ -d "$proj" ] || continue
  repo=$(repo_of "$proj"); [ -n "$repo" ] || continue
  ready=$(bounded_check gh issue list --repo "$repo" --label ready-for-agent --state open --limit 500 --json number,labels 2>/dev/null); ready_rc=$?
  if [ "$ready_rc" -eq 124 ]; then timed_out labels "$repo"; continue; fi
  if [ "$ready_rc" -ne 0 ] || ! rows=$(printf '%s' "$ready" | python3 -c 'import json, sys; [print(i["number"], *[l["name"] for l in i["labels"]], sep="\t") for i in json.load(sys.stdin)]'); then
    echo "WARN labels: could not list ready-for-agent issues for $repo (gh or network); skipped"
    continue
  fi
  while IFS= read -r line; do
    num="${line%%$'\t'*}"; names=" ${line//$'\t'/ } "
    [ -n "$num" ] || continue
    hit=""
    for l in $CONFLICT_LABELS; do case "$names" in *" $l "*) hit="$hit $l" ;; esac; done
    [ -n "$hit" ] && finding labels "$repo#$num has ready-for-agent and$hit"
  done <<< "$rows"
done

if [ "$unified_mode" -eq 1 ]; then
  # 1. pipeline-regression (synthetic offline invariant suite)
  reg_script="$HERE/check-pipeline-regression.sh"
  if [ ! -f "$reg_script" ]; then
    echo "WARN pipeline-regression: missing $reg_script; skipped"
  else
    reg_out=$(bounded_check bash "$reg_script" --root "$DOTFILES" 2>&1); reg_rc=$?
    if [ "$reg_rc" -eq 124 ]; then
      timed_out pipeline-regression
    elif [ "$reg_rc" -eq 1 ]; then
      matched=0
      while IFS= read -r line; do
        case "$line" in
          FAIL:*) finding pipeline-regression "${line#FAIL: }"; matched=1 ;;
        esac
      done <<< "$reg_out"
      [ "$matched" -eq 1 ] || finding pipeline-regression "$(echo "$reg_out" | tail -n 1)"
    elif [ "$reg_rc" -ge 2 ]; then
      echo "WARN pipeline-regression: $(echo "$reg_out" | tail -n 1)"
    fi
  fi

  # 2. agent-guide (broken references and size budget)
  guide_script="$HERE/check-agent-guide.sh"
  if [ ! -f "$guide_script" ]; then
    echo "WARN agent-guide: missing $guide_script; skipped"
  elif [ ! -d "$DOTFILES/templates/agent-team/docs/agents" ] && [ ! -d "$DOTFILES/templates/agent-team/.claude" ]; then
    echo "WARN agent-guide: no guide files under $DOTFILES/templates/agent-team; skipped"
  else
    guide_out=$(GUIDE_ROOT="$DOTFILES" bounded_check bash "$guide_script" 2>&1); guide_rc=$?
    if [ "$guide_rc" -eq 124 ]; then
      timed_out agent-guide
    elif [ "$guide_rc" -eq 1 ]; then
      matched=0
      while IFS= read -r line; do
        case "$line" in
          MISSING\ *|TOO\ BIG\ *|NO\ ALIAS\ *|PIN\ *is\ not\ a\ commit*) finding agent-guide "$line"; matched=1 ;;
        esac
      done <<< "$guide_out"
      [ "$matched" -eq 1 ] || finding agent-guide "$(echo "$guide_out" | tail -n 1)"
    elif [ "$guide_rc" -ge 2 ]; then
      echo "WARN agent-guide: $(echo "$guide_out" | tail -n 1)"
    fi
    dotfiles_real=$(canonical_dir "$DOTFILES")
    for proj in "${PROJECTS[@]}"; do
      [ -d "$proj" ] || continue
      [ "$(canonical_dir "$proj")" = "$dotfiles_real" ] && continue
      [ -d "$proj/.claude/skills" ] || continue
      pg_out=$(GUIDE_ROOT="$DOTFILES" bounded_check bash "$guide_script" --project "$proj" 2>&1); pg_rc=$?
      if [ "$pg_rc" -eq 124 ]; then
        timed_out agent-guide "$proj"
      elif [ "$pg_rc" -eq 1 ]; then
        while IFS= read -r line; do
          case "$line" in
            NO\ ALIAS\ *|PIN\ *is\ not\ a\ commit*) finding agent-guide "$proj: $line" ;;
          esac
        done <<< "$pg_out"
      elif [ "$pg_rc" -ge 2 ]; then
        echo "WARN agent-guide: $proj: $(echo "$pg_out" | tail -n 1)"
      fi
    done
  fi

  # Collect unified repo list (always includes mingster/dotfiles per #2403).
  UNIFIED_REPOS=()
  while IFS= read -r r; do
    [ -n "$r" ] && UNIFIED_REPOS+=("$r")
  done < <(collect_repos)

  # 3. pipeline-sla (live PR cycle time, review SLA, bounce/parked, backlog floor)
  sla_script="$HERE/check-pipeline-sla.py"
  if [ ! -f "$sla_script" ]; then
    echo "WARN pipeline-sla: missing $sla_script; skipped"
  elif [ "${TEAM_AUDIT_SKIP_LIVE_CHECKS:-0}" = "1" ] && [ -z "${TEAM_AUDIT_SLA_SNAPSHOT:-}" ]; then
    echo "WARN pipeline-sla: skipped (TEAM_AUDIT_SKIP_LIVE_CHECKS=1)"
  else
    sla_args=(--check --json)
    if [ -n "${TEAM_AUDIT_SLA_SNAPSHOT:-}" ]; then
      sla_args+=(--snapshot "$TEAM_AUDIT_SLA_SNAPSHOT")
    else
      for r in "${UNIFIED_REPOS[@]}"; do sla_args+=(--repo "$r"); done
      seen_sla_roots=" "
      for proj in "${PROJECTS[@]}"; do
        [ -d "$proj" ] || continue
        pr=$(repo_of "$proj")
        [ -n "$pr" ] || continue
        case "$seen_sla_roots" in *" $pr "*) continue ;; esac
        seen_sla_roots="$seen_sla_roots$pr "
        sla_args+=(--root "$pr=$proj")
      done
      [ -n "$fw_cfg" ] && sla_args+=(--config "$fw_cfg")
    fi
    [ -n "$NOW_OVERRIDE" ] && sla_args+=(--now "$NOW_OVERRIDE")
    sla_err=$(mktemp)
    sla_out=$(bounded_check python3 "$sla_script" "${sla_args[@]}" 2>"$sla_err"); sla_rc=$?
    if [ "$sla_rc" -eq 124 ]; then
      timed_out pipeline-sla
    elif [ "$sla_rc" -le 1 ] && [ -n "$sla_out" ]; then
      sla_parsed=$(printf '%s' "$sla_out" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError as exc:
    print(f"invalid JSON: {exc}", file=sys.stderr)
    sys.exit(2)
if not isinstance(data, dict):
    print("invalid JSON: expected object", file=sys.stderr)
    sys.exit(2)
for slo in data.get("slos") or []:
    if slo.get("status") != "PASS":
        sid = slo.get("id", "unknown")
        sev = slo.get("severity", "P1")
        sname = slo.get("name", sid)
        metrics = json.dumps(slo.get("metrics") or {}, sort_keys=True)
        print(f"{sid} ({sev}): {sname} metrics={metrics}")
' 2>"$sla_err"); sla_parse_rc=$?
      if [ "$sla_parse_rc" -ne 0 ]; then
        err_line=$(tail -n 1 "$sla_err" 2>/dev/null)
        echo "WARN pipeline-sla: ${err_line:-invalid JSON (exit $sla_rc)}"
      else
        while IFS= read -r fdetail; do
          [ -n "$fdetail" ] && finding pipeline-sla "$fdetail"
        done <<< "$sla_parsed"
      fi
    else
      err_line=$(tail -n 1 "$sla_err" 2>/dev/null)
      echo "WARN pipeline-sla: ${err_line:-exit $sla_rc}"
    fi
    rm -f "$sla_err"
  fi

  # 4. ci-perf (GitHub Actions CI speed and fallback-rate SLOs)
  ci_script="$HERE/check-ci-perf.py"
  if [ ! -f "$ci_script" ]; then
    echo "WARN ci-perf: missing $ci_script; skipped"
  elif [ "${TEAM_AUDIT_SKIP_LIVE_CHECKS:-0}" = "1" ] && [ -z "${TEAM_AUDIT_CI_PERF_SNAPSHOT:-}" ]; then
    echo "WARN ci-perf: skipped (TEAM_AUDIT_SKIP_LIVE_CHECKS=1)"
  else
    ci_args=(--check --json)
    if [ -n "${TEAM_AUDIT_CI_PERF_SNAPSHOT:-}" ]; then
      ci_args+=(--snapshot "$TEAM_AUDIT_CI_PERF_SNAPSHOT")
    else
      for r in "${UNIFIED_REPOS[@]}"; do ci_args+=(--repo "$r"); done
    fi
    [ -n "$NOW_OVERRIDE" ] && ci_args+=(--now "$NOW_OVERRIDE")
    ci_err=$(mktemp)
    ci_out=$(bounded_check python3 "$ci_script" "${ci_args[@]}" 2>"$ci_err"); ci_rc=$?
    if [ "$ci_rc" -eq 124 ]; then
      timed_out ci-perf
    elif [ "$ci_rc" -le 1 ] && [ -n "$ci_out" ]; then
      ci_parsed=$(printf '%s' "$ci_out" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError as exc:
    print(f"invalid JSON: {exc}", file=sys.stderr)
    sys.exit(2)
if not isinstance(data, dict):
    print("invalid JSON: expected object", file=sys.stderr)
    sys.exit(2)
for w in data.get("warnings") or []:
    detail = (w.get("detail") or w.get("line") or "").strip()
    if detail:
        print(f"W\t{detail}")
for f in data.get("findings") or []:
    detail = (f.get("detail") or f.get("line") or "").strip()
    sev = str(f.get("severity") or "").strip().upper()
    if detail:
        if sev in ("P0", "P1", "P2") and f"({sev})" not in detail:
            if " breach: " in detail:
                detail = detail.replace(" breach: ", f" breach ({sev}): ", 1)
            else:
                detail = f"{detail} ({sev})"
        print(f"F\t{detail}")
' 2>"$ci_err"); ci_parse_rc=$?
      if [ "$ci_parse_rc" -ne 0 ]; then
        err_line=$(tail -n 1 "$ci_err" 2>/dev/null)
        echo "WARN ci-perf: ${err_line:-invalid JSON (exit $ci_rc)}"
      else
        while IFS=$'\t' read -r kind detail; do
          [ -n "$detail" ] || continue
          case "$kind" in
            W) echo "WARN ci-perf: $detail" ;;
            F) finding ci-perf "$detail" ;;
          esac
        done <<< "$ci_parsed"
      fi
    else
      err_line=$(tail -n 1 "$ci_err" 2>/dev/null)
      echo "WARN ci-perf: ${err_line:-exit $ci_rc}"
    fi
    rm -f "$ci_err"
  fi

  # 5. runner-capability (repeated head-checks failures on a runner that lacks a needed capability, #2849)
  rc_script="$HERE/lib/audit_runner_capability.py"
  if [ ! -f "$rc_script" ]; then
    echo "WARN runner-capability: missing $rc_script; skipped"
  elif [ "${TEAM_AUDIT_SKIP_LIVE_CHECKS:-0}" = "1" ]; then
    echo "WARN runner-capability: skipped (TEAM_AUDIT_SKIP_LIVE_CHECKS=1)"
  else
    cap_args=()
    for r in "${UNIFIED_REPOS[@]}"; do cap_args+=(--repo "$r"); done
    [ -n "$NOW_OVERRIDE" ] && cap_args+=(--now "$NOW_OVERRIDE")
    cap_out=$(bounded_check python3 "$rc_script" "${cap_args[@]}" 2>&1); cap_rc=$?
    if [ "$cap_rc" -eq 124 ]; then
      timed_out runner-capability
    elif [ "$cap_rc" -eq 0 ]; then
      while IFS=$'\t' read -r kind detail; do
        case "$kind" in
          W) echo "WARN runner-capability: $detail" ;;
          F) finding runner-capability "$detail" ;;
        esac
      done <<< "$cap_out"
    else
      echo "WARN runner-capability: $(echo "$cap_out" | tail -n 1)"
    fi
  fi

  # 6. wrap-up (daily cleanup result and free disk space per fleet host, #2898)
  wu_script="$HERE/lib/audit_wrap_up.py"
  if [ ! -f "$wu_script" ]; then
    echo "WARN wrap-up: missing $wu_script; skipped"
  elif [ "${TEAM_AUDIT_SKIP_LIVE_CHECKS:-0}" = "1" ] && [ -z "${TEAM_AUDIT_WRAP_UP_PROBE:-}" ]; then
    echo "WARN wrap-up: skipped (TEAM_AUDIT_SKIP_LIVE_CHECKS=1)"
  else
    wu_args=(--config "$fw_cfg")
    [ -n "$NOW_OVERRIDE" ] && wu_args+=(--now "$NOW_OVERRIDE")
    wu_out=$(bounded_check python3 "$wu_script" "${wu_args[@]}" 2>&1); wu_rc=$?
    if [ "$wu_rc" -eq 124 ]; then
      timed_out wrap-up
    elif [ "$wu_rc" -eq 0 ]; then
      while IFS=$'\t' read -r kind detail; do
        case "$kind" in
          W) echo "WARN wrap-up: $detail" ;;
          F) finding wrap-up "$detail" ;;
        esac
      done <<< "$wu_out"
    else
      echo "WARN wrap-up: $(echo "$wu_out" | tail -n 1)"
    fi
  fi

  # 7. fleet-health (the daily fleet-health-check.sh report on this host, #2906). A line names the host, the check and the
  # level only. The report beside the JSON has the detail.
  if [ "${TEAM_AUDIT_SKIP_LIVE_CHECKS:-0}" = "1" ] && [ -z "${TEAM_AUDIT_FLEET_HEALTH_JSON:-}" ]; then
    echo "WARN fleet-health: skipped (TEAM_AUDIT_SKIP_LIVE_CHECKS=1)"
  elif fh_out=$(python3 -c '
import datetime as dt, json, os, re, sys

MAX_AGE_HOURS = 26
report_path, config_path, now_raw = sys.argv[1:4]


def finish(*lines):
    print("\n".join(lines))
    sys.exit(0)


if not report_path:
    # The job runs where the fleet-watch config names the fleet. Any other host has no report to read.
    try:
        with open(config_path, encoding="utf-8") as fh:
            config = json.load(fh)
    except (OSError, ValueError):
        config = None
    if not (isinstance(config, dict) and config.get("host_caps")):
        finish("W\tno fleet hosts configured (host_caps in the fleet-watch config); skipped")
    report_path = os.path.expanduser("~/.local/state/agent-team/fleet-health-daily.json")

# Never print the content or the parser message of a broken file: it can hold anything.
try:
    with open(report_path, encoding="utf-8") as fh:
        report = json.load(fh)
except FileNotFoundError:
    finish("F\treport missing (P1): fleet-health-daily.json is not on this host")
except (OSError, ValueError, RecursionError):
    finish("F\treport malformed (P1): fleet-health-daily.json is not readable JSON")

now = dt.datetime.fromisoformat(now_raw.replace("Z", "+00:00")) if now_raw else dt.datetime.now(dt.timezone.utc)
if now.tzinfo is None:
    now = now.replace(tzinfo=dt.timezone.utc)
bad = []
try:
    age = (now - dt.datetime.fromisoformat(report["generated_at"].replace("Z", "+00:00"))).total_seconds() / 3600
    if age < -1 or not report["hosts"]:
        raise ValueError
    for row in report["hosts"]:
        host, status = row["host"], row["status"]
        checks = [(check["name"], check["level"]) for check in row["checks"]]
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._@-]*", host) or status not in ("healthy", "degraded") or not checks:
            raise ValueError
        for name, level in checks:
            if not re.fullmatch(r"[a-z0-9_]+", name) or level not in ("ok", "skip", "P0", "P1", "P2"):
                raise ValueError
        failing = [(name, level) for name, level in checks if level in ("P0", "P1")]
        if status == "degraded" and not failing:
            failing = [("status", "P1")]
        bad += [f"F\t{name} ({level}): {host} is unhealthy, see fleet-health-daily.md" for name, level in failing]
    if report["status"] not in ("healthy", "degraded") or (report["status"] == "degraded" and not bad):
        raise ValueError
except (KeyError, TypeError, ValueError, AttributeError):
    finish("F\treport malformed (P1): fleet-health-daily.json does not have the expected fields")
if age > MAX_AGE_HOURS:
    finish(f"F\treport stale (P1): fleet-health-daily.json is {age:.1f} hours old (limit {MAX_AGE_HOURS})")
finish(*bad)
' "${TEAM_AUDIT_FLEET_HEALTH_JSON:-}" "$fw_cfg" "$NOW_OVERRIDE" 2>&1); then
    while IFS=$'\t' read -r kind detail; do
      case "$kind" in
        W) echo "WARN fleet-health: $detail" ;;
        F) finding fleet-health "$detail" ;;
      esac
    done <<< "$fh_out"
  else
    echo "WARN fleet-health: $(echo "$fh_out" | tail -n 1)"
  fi

  # 8. fleet-watch (live workers that nothing watches, #2999). Only `pass ok` proves a pass watched the workers (#2997).
  # Workers are counted as fleet-watch counts them: an idle one is live, one whose terminal is gone is not.
  if [ "${TEAM_AUDIT_SKIP_LIVE_CHECKS:-0}" = "1" ]; then
    echo "WARN fleet-watch: skipped (TEAM_AUDIT_SKIP_LIVE_CHECKS=1)"
  else
    fp_out=$(bounded_check python3 -c '
import datetime as dt, json, subprocess, sys

MAX_AGE_MINUTES = 30
log_path, config_path, now_raw, status_script = sys.argv[1:5]


def finish(line=""):
    print(line)
    sys.exit(0)


def when(text):
    parsed = dt.datetime.fromisoformat(text.replace("Z", "+00:00"))
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)


# Fleet-watch runs where its config names the fleet. Any other host has no log to read.
try:
    with open(config_path, encoding="utf-8") as fh:
        config = json.load(fh)
except (OSError, ValueError):
    config = None
if not (isinstance(config, dict) and config.get("host_caps")):
    finish("W\tno fleet hosts configured (host_caps in the fleet-watch config); skipped")

newest = None
try:
    with open(log_path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            stamp, _, message = line.partition(" ")
            if message.startswith("pass ok "):
                try:
                    newest = max(filter(None, (newest, when(stamp))))
                except ValueError:
                    continue
except OSError:
    pass
now = when(now_raw) if now_raw else dt.datetime.now(dt.timezone.utc)
age = None if newest is None else (now - newest).total_seconds() / 60
if age is not None and age <= MAX_AGE_MINUTES:
    finish()
why = "no pass ok in the fleet-watch log" if age is None else f"the newest pass ok is {int(age)} minutes old"

# It exits 1 on any idle worker, so only its JSON tells whether the read worked.
out = subprocess.run([sys.executable, status_script, "--json"], stdout=subprocess.PIPE, text=True).stdout
try:
    hosts = json.loads(out)
    live = sum(h["reported"] - sum(m["kind"] == "gone" for m in h["mismatches"]) for h in hosts)
    unread = sum(not h["listed"] for h in hosts)
except (KeyError, TypeError, ValueError):
    finish(f"W\t{why}, and the live workers could not be read")
if live:
    finish(f"F\tstale pass (P1): {why} (limit {MAX_AGE_MINUTES}) with {live} live worker(s), so nothing watches them. "
           "Read ~/.orca/logs/fleet-watch.log")
if unread:
    finish(f"W\t{why}, and the workers of {unread} host(s) could not be read")
' "${FLEET_WATCH_LOG_PATH:-$HOME/.orca/logs/fleet-watch.log}" "$fw_cfg" "$NOW_OVERRIDE" "$HERE/check-fleet-status.py" 2>&1); fp_rc=$?
    if [ "$fp_rc" -eq 124 ]; then
      timed_out fleet-watch
    elif [ "$fp_rc" -eq 0 ]; then
      while IFS=$'\t' read -r kind detail; do
        case "$kind" in
          W) echo "WARN fleet-watch: $detail" ;;
          F) finding fleet-watch "$detail" ;;
        esac
      done <<< "$fp_out"
    else
      echo "WARN fleet-watch: $(echo "$fp_out" | tail -n 1)"
    fi
  fi

  # 9. stdin-scripts (scripts that ignore a file argument and wait on stdin, #2995). Exit 2 means a repo path could not be
  # read; the others are still checked and printed.
  if [ ! -f "$HERE/lib/check-stdin-scripts.py" ]; then
    echo "WARN stdin-scripts: missing $HERE/lib/check-stdin-scripts.py; skipped"
  else
    si_out=$(bounded_check python3 "$HERE/lib/check-stdin-scripts.py" "${PROJECTS[@]}" 2>&1); si_rc=$?
    if [ "$si_rc" -eq 124 ]; then
      timed_out stdin-scripts
    else
      matched=0
      while IFS=$'\t' read -r kind detail; do
        case "$kind" in
          W) echo "WARN stdin-scripts: $detail"; matched=1 ;;
          F) finding stdin-scripts "$detail"; matched=1 ;;
        esac
      done <<< "$si_out"
      # A crash also exits 1, with no result line.
      [ "$si_rc" -eq 0 ] || [ "$matched" -eq 1 ] || echo "WARN stdin-scripts: $(echo "$si_out" | tail -n 1)"
    fi
  fi
fi

if [ "${TEAM_AUDIT_RUN_METRICS:-0}" = "1" ]; then
  if ! command -v bun >/dev/null 2>&1; then
    echo "WARN metrics: bun unavailable; skipped"
  else
    for proj in "${PROJECTS[@]}"; do
      [ -d "$proj" ] || continue
      repo=$(repo_of "$proj"); [ -n "$repo" ] || continue
      echo "metrics $repo:"
      bun "$HERE/team-audit-metrics.ts" --repo "$repo" 2>&1 | sed 's/^/  /' \
        || echo "WARN metrics: failed for $repo"
    done
  fi
fi

if [ "$timeouts" -gt 0 ]; then echo "team-audit: incomplete, $timeouts check(s) timed out"; fi
if [ "$findings" -eq 0 ] && [ "$timeouts" -eq 0 ]; then echo "team-audit: clean"; exit 0; fi
echo "team-audit: $findings finding(s)"
exit 1
