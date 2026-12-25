#!/usr/bin/env bash
# worker-watch.sh <run_id>
# Flags Orca workers stopped by a provider limit or network error (STOPPED), at an
# empty input prompt without busy markers (IDLE), waiting on a dialog (BLOCKED_DIALOG) or a
# tool approval prompt (BLOCKED_APPROVAL)
# or near full context (LOW_CONTEXT). A worker whose screen reads OK but whose terminal has printed
# nothing for its silence limit is SILENT <minutes>. The limit is 15 minutes for a verifier
# (qa-sdet, secops-finops), else by the issue's size label (size:S 10, size:M 20, size:L or no label
# 30); the label is read only for a checkout on this machine, so any other worker gets 30.
# WORKER_WATCH_SILENT_MINUTES sets one limit for every worker. A terminal with no known output time
# is never SILENT. A worker on another host is read there (its handle comes from worker-show on that
# host); a row whose screen cannot be read prints UNKNOWN_COVERAGE, never OK.
# It also lists open PRs GitHub marks CONFLICTING
# (CONFLICTING_PR <repo>#<pr> <branch>), so the builder merges origin/main at once instead of
# waiting on CI that never runs. Repos: WORKER_WATCH_PR_REPOS (space separated), else the repo of
# the current folder. A gh error or timeout (WORKER_WATCH_GH_TIMEOUT, default 20s) only prints a
# note; WORKER_WATCH_SKIP_PR_CONFLICTS=1 skips the check.
# Heartbeats and a live terminal do not prove progress, so read the screen.
# Exit 0 all OK, 4 any STOPPED, IDLE, BLOCKED_DIALOG, BLOCKED_APPROVAL, LOW_CONTEXT, SILENT, UNKNOWN_COVERAGE
# or CONFLICTING_PR, 2 usage or orca error.
# fleet-watch acts on a stall by itself (#1842): it nudges a stalled worker once after 2 stall
# windows with no new commit, then after 3 windows stops and releases it, sets its card to archived
# and puts its issue back in ready-for-agent. A worker with unpushed commits or changed files is
# never stopped. This script only reports; use it to recover a worker by hand before that.
set -u

[ $# -eq 1 ] && [ -n "$1" ] || { echo "usage: worker-watch.sh <run_id>" >&2; exit 2; }
run="$1"

orca=${ORCA_CLI_COMMAND:-orca}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

cursor=""
seen_cursors=" "
while :; do
  args=(orchestration worker-list --run "$run" --include-remote --limit 100 --json)
  [ -z "$cursor" ] || args+=(--cursor "$cursor")
  raw=$("$orca" "${args[@]}" 2>/dev/null) \
    || { echo "worker-watch: worker-list failed for $run" >&2; exit 2; }
  next_info=$(printf '%s' "$raw" | WATCH_HERE="$(cd "$(dirname "$0")" && pwd)" python3 -c '
import json, os, sys
sys.path.insert(0, os.environ["WATCH_HERE"]); import worker_state as ws
try:
    d = json.load(sys.stdin)
    cursor = ws.next_cursor(d.get("result"))
    with open(sys.argv[1], "a") as f:
        f.write(json.dumps(d) + "\n")
    print(cursor)
except Exception:
    sys.exit(3)
' "$tmp/pages.jsonl") || { echo "worker-watch: cannot parse worker-list output" >&2; exit 2; }
  [ -n "$next_info" ] || break
  case "$seen_cursors" in *" $next_info "*) echo "worker-watch: worker-list cursor repeated for $run" >&2; exit 2 ;; esac
  seen_cursors="$seen_cursors$next_info "
  cursor="$next_info"
done

# One line per unsettled dispatch: <dispatch_id>, <terminal_handle>, <environment>, <disconnected>, split by the
# unit separator. A tab would not do: read drops an empty field between two tabs, so a local row (no
# environment) took its disconnected flag as the environment.
rows=$(WATCH_HERE="$(cd "$(dirname "$0")" && pwd)" python3 - "$tmp/pages.jsonl" <<'PY'
import json, os, sys
sys.path.insert(0, os.environ["WATCH_HERE"]); import worker_state as ws
workers = []
try:
    with open(sys.argv[1]) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            data = json.loads(line)
            workers.extend(data.get("result", {}).get("workers") or [])
except Exception:
    sys.exit(3)

for w in workers:
    p = w.get("projection") or {}
    status = w.get("dispatchStatus") or (p.get("stage") or {}).get("dispatch")
    handle = ws.terminal(w)
    if p.get("outcome", "in_progress") != "in_progress" or status in ("completed", "failed", "cancelled", "released") or ws.is_final(w):
        continue
    host = p.get("host") if isinstance(p.get("host"), dict) else {}
    # Current Orca rows are flat: host is a name, and a worker on another host has no terminal here.
    flat = w.get("host") if isinstance(w.get("host"), str) else ""
    server = w.get("server")
    if isinstance(server, dict):
        server = server.get("environmentId") or server.get("name") or server.get("id")
    server = server if isinstance(server, str) else ""
    disc = "0"
    if host.get("connected") is False or w.get("connected") is False or p.get("connected") is False or (w.get("resource") or {}).get("connected") is False:
        disc = "1"
    if host.get("status") == "disconnected" or (p.get("liveness") or {}).get("verdict") == "disconnected":
        disc = "1"
    env = ""
    if host.get("kind") == "remote" or (host.get("id") and host.get("id") != "local") or w.get("environment") or p.get("environment") or server or flat not in ("", "local"):
        env = (w.get("environment") or p.get("environment") or server or host.get("environment") or host.get("endpoint") or host.get("id") or (w.get("resource") or {}).get("environment") or flat or "")
        if env == "local":
            env = ""
    if not handle and not env:
        continue
    print("\x1f".join((w["dispatchId"], handle, env, disc)))
PY
) || { echo "worker-watch: cannot parse worker-list output" >&2; exit 2; }

gh_timeout=()
command -v timeout >/dev/null 2>&1 && gh_timeout=(timeout "${WORKER_WATCH_GH_TIMEOUT:-20}")

# silent_minutes <handle> <environment>: "<minutes>|<issue>|<role>|<checkout>" for a terminal whose last output
# time is known, else nothing. One terminal list per host, kept for the run.
silent_minutes() {
  local list largs=()
  list="$tmp/terms-$(printf '%s' "$2" | cksum | cut -d' ' -f1).json"
  [ -z "$2" ] || largs=(--environment "$2")
  [ -f "$list" ] || "$orca" terminal list ${largs[@]+"${largs[@]}"} --json > "$list" 2>/dev/null </dev/null \
    || echo '{}' > "$list"
  python3 - "$list" "$1" <<'PY' 2>/dev/null || true
import json, re, sys, time
with open(sys.argv[1]) as f:
    terms = (json.load(f).get("result") or {}).get("terminals") or []
row = next((t for t in terms if isinstance(t, dict) and t.get("handle") == sys.argv[2]), None)
last = (row or {}).get("lastOutputAt")
if isinstance(last, bool) or not isinstance(last, (int, float)) or last <= 0:
    sys.exit(0)  # no known output time: never silent
if last > 1e11:
    last /= 1000.0
title = re.match(r"#(\d+)\|([A-Za-z-]+)", str(row.get("title") or ""))
print("%d|%s|%s|%s" % (max(0, time.time() - last) // 60, title.group(1) if title else "",
                       title.group(2) if title else "", row.get("worktreePath") or ""))
PY
}

# silence_limit <minutes> <issue> <role> <checkout> <environment>: the worker's silence limit in minutes.
silence_limit() {
  local minutes=$1 issue=$2 role=$3 path=$4 env=$5 repo labels
  case "${WORKER_WATCH_SILENT_MINUTES:-}" in *[!0-9]*|"") ;; *) echo "$WORKER_WATCH_SILENT_MINUTES"; return ;; esac
  case "$role" in qa-sdet|secops-finops) echo 15; return ;; esac
  # The label can only lower the limit, so it is read only for a worker already silent 10 to 29 minutes.
  if [ "$minutes" -ge 10 ] && [ "$minutes" -lt 30 ] && [ -z "$env" ] && [ -n "$issue" ] && [ -d "$path" ] \
      && command -v gh >/dev/null 2>&1; then
    repo=$(git -C "$path" remote get-url origin 2>/dev/null </dev/null | sed -E 's#\.git$##; s#^.*[:/]([^/]+/[^/]+)$#\1#')
    if [ -n "$repo" ] && labels=$(${gh_timeout[@]+"${gh_timeout[@]}"} gh issue view "$issue" --repo "$repo" \
        --json labels --jq '.labels[].name' 2>/dev/null </dev/null); then
      case " $(printf '%s' "$labels" | tr '\n' ' ') " in
        *" size:S "*) echo 10; return ;;
        *" size:M "*) echo 20; return ;;
      esac
    fi
  fi
  echo 30
}

status=0
while IFS=$'\x1f' read -r dispatch handle env disc; do
  [ -n "$dispatch" ] || continue
  eargs=()
  [ -z "$env" ] || eargs=(--environment "$env")
  if [ "$disc" != "1" ] && [ -z "$handle" ]; then
    # A worker on another host has no terminal in this host's row: ask its own host.
    handle=$("$orca" orchestration worker-show --dispatch "$dispatch" ${eargs[@]+"${eargs[@]}"} --json 2>/dev/null </dev/null \
      | WATCH_HERE="$(cd "$(dirname "$0")" && pwd)" python3 -c '
import json, os, sys
sys.path.insert(0, os.environ["WATCH_HERE"]); import worker_state as ws
try:
    r = json.load(sys.stdin).get("result") or {}
except Exception:
    sys.exit(0)
if isinstance(r.get("worker"), dict) and not r.get("terminal"):
    r = r["worker"]
print("FINAL" if ws.is_final(r) else ws.terminal(r))
' 2>/dev/null) || handle=""
    [ "$handle" != FINAL ] || continue  # its own host says it has ended
  fi
  if [ "$disc" = "1" ] || [ -z "$handle" ]; then
    verdict="UNKNOWN_COVERAGE"
  else
    if ! raw=$("$orca" terminal read ${eargs[@]+"${eargs[@]}"} --terminal "$handle" --screen --json 2>/dev/null); then
      verdict="UNKNOWN_COVERAGE"
    else
      verdict=$(printf '%s' "$raw" | python3 -c '
import json, re, sys
try:
    tail = json.load(sys.stdin)["result"]["terminal"]["tail"]
except Exception:
    sys.exit(3)
tail = [l.rstrip() for l in tail[-30:]]
# Only the providers actual stop messages, never bare words.
stop = re.compile(
    r"Individual quota reached|\bResets in \d|hit your weekly limit"
    r"|spendLimitHit: true|usage limit reached|limit will reset|Context limit reached"
    r"|Run /compact to|You.ve hit your usage limit|Switch to a different model or set a Spend Limit|Selected model is at capacity", re.I)
dialog = re.compile(r"Workspace Trust Required", re.I)
approval = re.compile(r"Do you want to (?:proceed|make this edit|create)\?|Would you like to run the following command\?|Yes, proceed \(y\)", re.I)
network = re.compile(r"^\s*(?:⚠\s*)?There was a network issue connecting to the server, please try again\.\s*$", re.I)
marker = re.compile(r"^\s*[⚠■✗✖!]")
# Source, diffs and shell lines are not provider notices.
code = re.compile(r"^\s*(\d+\s*[:|│]|[+\-#]|[│|])|[`=]|\b(grep|printf|echo|check|pattern|re\.compile)\b|[\x27\"]")
ui = tail[-8:]
for l in tail[-8:]:
    if dialog.search(l):
        print("BLOCKED_DIALOG", l.strip()[:160]); sys.exit(0)
for l in tail[-8:]:
    if approval.search(l) and not code.search(l):
        print("BLOCKED_APPROVAL", l.strip()[:160]); sys.exit(0)
for l in tail:
    if network.fullmatch(l) and (l in ui or marker.match(l)):
        print("STOPPED", l.strip()[:160]); sys.exit(0)
    if re.match(r"^\s*You.ve hit your usage limit", l) and l in ui:
        print("STOPPED", l.strip()[:160]); sys.exit(0)
    if stop.search(l) and (l in ui or marker.match(l)) and (marker.match(l) or not code.search(l)):
        print("STOPPED", l.strip()[:160]); sys.exit(0)
for l in tail[-5:]:
    m = re.search(r"ctx:\s*(\d+)%", l)
    if m and int(m.group(1)) >= 80:
        print("LOW_CONTEXT", l.strip()[:160]); sys.exit(0)
# Empty provider input prompts indicate an ended turn unless the UI is busy.
recent = [l for l in ui if l.strip()]
busy = re.compile(r"[\u2801-\u28ff]|\b(?:Running|Thinking)\b|esc to interrupt", re.I)
if recent and re.fullmatch(r"\s*[>›❯]\s*", recent[-1]) and not any(
    busy.search(l) and not code.search(l) for l in ui
):
    print("IDLE", recent[-1].strip()); sys.exit(0)
print("OK")
') || verdict="UNKNOWN_COVERAGE"
      if [ "$verdict" = OK ]; then
        IFS='|' read -r quiet issue role path <<< "$(silent_minutes "$handle" "$env")"
        if [ -n "$quiet" ] && [ "$quiet" -ge "$(silence_limit "$quiet" "$issue" "$role" "$path" "$env")" ]; then
          verdict="SILENT $quiet"
        fi
      fi
    fi
  fi
  echo "$dispatch ${handle:--} $verdict"
  case "$verdict" in OK) ;; *) status=4 ;; esac
done <<< "$rows"

# Open PRs with merge conflicts. Never fails the watch: a gh problem is a note on stderr.
pr_conflicts() {
  local limit=${WORKER_WATCH_GH_TIMEOUT:-20} repo out
  local tcmd=()
  command -v timeout >/dev/null 2>&1 && tcmd=(timeout "$limit")
  for repo in ${WORKER_WATCH_PR_REPOS:-.}; do
    local rargs=()
    [ "$repo" = "." ] || rargs=(--repo "$repo")
    if ! out=$(${tcmd[@]+"${tcmd[@]}"} gh pr list ${rargs[@]+"${rargs[@]}"} --state open --limit 100 \
        --json number,headRefName,mergeable,url 2>/dev/null); then
      echo "worker-watch: PR conflict check skipped for $repo (gh failed or timed out)" >&2
      continue
    fi
    printf '%s' "$out" | python3 -c '
import json, re, sys
try:
    rows = json.load(sys.stdin)
except ValueError:
    sys.exit(3)
for r in rows if isinstance(rows, list) else []:
    if r.get("mergeable") == "CONFLICTING":
        m = re.search(r"github\.com/([^/]+/[^/]+)/pull/", r.get("url") or "")
        print("CONFLICTING_PR %s#%s %s" % (m.group(1) if m else sys.argv[1], r.get("number"), r.get("headRefName") or "?"))
' "$repo" || echo "worker-watch: PR conflict check skipped for $repo (unreadable gh output)" >&2
  done
}
if [ "${WORKER_WATCH_SKIP_PR_CONFLICTS:-0}" != 1 ] && command -v gh >/dev/null 2>&1; then
  conflicts=$(pr_conflicts)
  if [ -n "$conflicts" ]; then
    printf '%s\n' "$conflicts"
    status=4
  fi
fi

exit $status
