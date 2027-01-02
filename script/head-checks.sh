#!/usr/bin/env bash
# Run a repository's ordered checks in an isolated worktree at one exact head.
# Usage: head-checks.sh --repo <dir> (--pr <N> | --ref <sha>) [--base <ref>] [--config <file>] [--train-heads <list>]
#   --repo         repository directory
#   --pr / --ref   the head to check: a PR number or a commit SHA (exactly one)
#   --base         base ref to compare against, instead of the PR base
#   --config       checks file to use instead of .agents/head-checks.conf
#   --train-heads  heads of a merge train, checked together
#   -h, --help     print this Usage block
# Database steps: a .agents/head-checks.conf line that needs Postgres runs on the head_checks_remote host when this
# host has no reachable local Postgres (pg_isready finds no server; having the client tools is not enough). Mark it with a trailing "# db" (bash reads it as a comment), e.g. `bash bin/head-checks-db.sh # db`,
# for a script that calls createdb itself. A line `# app-dir: web` in the checks file names the app sub directory (lockfile, prisma/) the database host installs and regenerates in. A literal createdb/dropdb/psql/pg_dump/pg_restore in the command also counts.
# Browser steps: one at a time per host, on port 3001 or HEAD_CHECKS_BROWSER_PORT (#2881). End the line with "# self-port"
# ("# self-port # db" for a database step) when the step picks and locks its own free port, and it starts at once (#2929).
# Path filter (#3024): end a line with "# when: web/*" (comma-separated globs, e.g. "# when: web/*,package.json") to run it only
# when a changed file matches. Otherwise it logs "Skipped: no matching files changed" and takes no heavy-gate slot, browser port
# lock or database host. It goes before or after "# self-port" and "# db". A "*" also matches "/", and globs start at the repo root.
# An empty or malformed filter fails the run before any line starts. A line without a filter always runs.
# Optional preflight (#1745): a "# db-preflight: <command>" line runs once before the first database step. A non-zero exit
# ends the run as INFRA with "infra: shared database behind main, not this PR", which files "red gate: test-database" (#1746).
# Worktree (#3038): each run gets its own _checks-run-<pid>-<rand> worktree and removes it on exit, so runs never wait for each other here.
# HEAD_CHECKS_NM_CACHE=0 turns off the node_modules cache, which is keyed by the sha256 of the app dir's bun.lock.
# HEAD_CHECKS_DB_TIMEOUT_MS (default 15000): the per-test timeout `bun test` gets in a database step, instead of Bun's own 5000 (#2897).
# HEAD_CHECKS_DB_SLOTS (default 2): how many checkouts on the database host take database steps at the same time (#3039).
# HEAD_CHECKS_FORCE_RECHECK=1: allow re-checking a PR head that already has Checks: PASS when main moved past the prior receipt (#3331).
set -euo pipefail
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Step output is arbitrary bytes. BSD sed aborts with "illegal byte sequence" when the locale cannot read them (#1633).
logsed() { LC_ALL=C sed "$@"; }
print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
# -h/--help must print usage before the preflight, which fetches origin/main.
for arg in "$@"; do
  case "$arg" in -h|--help) print_usage; exit 0 ;; esac
done
# shellcheck source=lib/dotfiles-fresh.sh
. "$script_dir/lib/dotfiles-fresh.sh"
is_tsc_step() {
  case "$1" in
    *head-checks-tsc*|*tsc\ *|*tsc.js*) return 0 ;;
    *) return 1 ;;
  esac
}
head_checks_gate_wrap() {
  local command="$1"
  [ "$name" = dotfiles ] && return 0
  case "$command" in
    *playwright*|*'next build'*|*'run build'*|*test:regression*)
      printf '%s\n' python3 "$script_dir/heavy-gate.py" gate --weight 2 --
      ;;
    *)
      if is_tsc_step "$command"; then
        printf '%s\n' python3 "$script_dir/heavy-gate.py" gate --weight 1 --
      fi
      ;;
  esac
}
# checks_own_path <path>: true only for a real directory this script made for this repo: a _checks-run-<pid>-<rand>
# worktree, or an entry or .tmp-<pid>-<rand> directory in _checks-nm-cache. Never a symlink. Every delete asks it first.
checks_own_path() {
  local path=$1 base=${1##*/} ws="$HOME/orca/workspaces/$name"
  local run_re='^_checks-run-[0-9]+-[A-Za-z0-9]+$' cache_re='^(\.tmp-[0-9]+-[A-Za-z0-9]+|[A-Za-z0-9._-]+-[0-9a-f]{64})$'
  [ ! -L "$path" ] && [ -d "$path" ] || return 1
  case "${path%/*}" in
    "$ws") [[ "$base" =~ $run_re ]] ;;
    "$ws/_checks-nm-cache") [ ! -L "$ws/_checks-nm-cache" ] && [[ "$base" =~ $cache_re ]] ;;
    *) return 1 ;;
  esac
}
checks_remove() {
  checks_own_path "$1" || return 1
  # Forced twice: a run killed inside "worktree add" leaves its worktree locked.
  case "${1##*/}" in _checks-run-*) git -C "$repo" worktree remove --force --force "$1" >/dev/null 2>&1 && return 0 ;; esac
  # Read-only caches need the chmod.
  rm -rf "$1" 2>/dev/null || { chmod -R u+rwX "$1" 2>/dev/null; rm -rf "$1"; }
  git -C "$repo" worktree prune >/dev/null 2>&1 || true
  [ ! -e "$1" ]
}
# A KILLed run runs no trap, so the next run removes what a dead pid left behind. A live pid's directory is never touched.
sweep_dead_runs() {
  local dir pid ws="$HOME/orca/workspaces/$name"
  for dir in "$ws"/_checks-run-* "$ws"/_checks-nm-cache/.tmp-*; do
    checks_own_path "$dir" || continue
    pid=${dir##*/}; pid=${pid#_checks-run-}; pid=${pid#.tmp-}; pid=${pid%%-*}
    # kill -0 also fails for another user's live process, so ps has the last word.
    if kill -0 "$pid" 2>/dev/null || ps -p "$pid" >/dev/null 2>&1; then continue; fi
    checks_remove "$dir" || echo "head-checks: could not remove $dir, left by dead pid $pid" >&2
  done
}
# A non-login ssh run has a bare PATH; keep this line the same as in remote-heavy.sh.
export PATH="$HOME/.bun/bin:$HOME/.asdf/shims:$PATH"
repo="" pr="" pr_title="" ref="" sha="" worktree="" nm_key="" nm_app="" db_lock="" browser_lock="" head_lock="" refused="" dedup_skip="" train_heads=""
override="" changed="" explicit_base="" main_sha="" check_result="" gate_tool="" gate_text="" result_note=""
usage() { echo "head-checks: $*" >&2; exit 1; }
need_value() { echo "head-checks: $1 needs a value" >&2; exit 2; }
# lock_acquire <dir>: take a lock directory. Returns 1 when held (a live pid, or no pid yet and younger than
# 5 seconds, the gap between mkdir and the pid write); the live pid is left in lock_holder. A stale lock is
# renamed aside first, so of two takers only the rename winner proceeds.
lock_acquire() {
  local dir=$1 holder aside mtime
  lock_holder=""
  mkdir "$dir" 2>/dev/null && return 0
  holder=$(cat "$dir/pid" 2>/dev/null || true)
  if [[ "$holder" =~ ^[0-9]+$ ]]; then
    if kill -0 "$holder" 2>/dev/null; then lock_holder=$holder; return 1; fi
  else
    mtime=$(stat -c %Y "$dir" 2>/dev/null || stat -f %m "$dir" 2>/dev/null || date +%s)
    [ $(( $(date +%s) - mtime )) -ge 5 ] || return 1
  fi
  aside="$dir.stale.$$"
  mv "$dir" "$aside" 2>/dev/null || return 1
  if [ "$(cat "$aside/pid" 2>/dev/null || true)" != "$holder" ]; then
    # Another taker replaced the stale lock between our read and the rename: put theirs back.
    [ -e "$dir" ] || mv "$aside" "$dir" 2>/dev/null || true
    return 1
  fi
  rm -rf "$aside"
  mkdir "$dir" 2>/dev/null
}
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) print_usage; exit 0 ;;
    --repo) [ $# -ge 2 ] || need_value "$1"; repo="${2:-}"; shift 2 ;;
    --pr) [ $# -ge 2 ] || need_value "$1"; pr="${2:-}"; shift 2 ;;
    --ref) [ $# -ge 2 ] || need_value "$1"; ref="${2:-}"; shift 2 ;;
    --base) [ $# -ge 2 ] || need_value "$1"; explicit_base="${2:-}"; shift 2 ;;
    --train-heads) [ $# -ge 2 ] || need_value "$1"; train_heads="${2:-}"; shift 2 ;;
    --config) [ $# -ge 2 ] || need_value "$1"; override="${2:-}"; shift 2 ;;
    *) usage "unknown argument $1" ;;
  esac
done
[ -d "$repo" ] || usage "--repo must name a repository directory"
[ -n "$pr" ] || [ -n "$ref" ] || usage "provide --pr N or --ref SHA"
[ -z "$pr" ] || [ -z "$ref" ] || usage "choose --pr or --ref, not both"
[ -z "$explicit_base" ] || [ -n "$ref" ] || usage "--base is only for --ref"
[ -z "$override" ] || { [ -n "$ref" ] && [ -f "$override" ]; } || usage "--config is a local --ref-only checklist override"
[ -z "$train_heads" ] || [ -n "$ref" ] || usage "--train-heads is only for --ref"
[ -z "$train_heads" ] || [[ "$train_heads" =~ ^[0-9a-f]{40}(,[0-9a-f]{40})*$ ]] || usage "--train-heads needs comma-separated full SHAs"
[ -z "$override" ] || override=$(cd "$(dirname "$override")" && printf "%s/%s" "$PWD" "$(basename "$override")")
case "$pr" in *[!0-9]*) usage "--pr must be numeric" ;; esac
repo=$(cd "$repo" && git rev-parse --show-toplevel)
remote=$(git -C "$repo" config --get remote.origin.url || true)
name=$(basename "${remote:-$repo}" .git)
[[ "$name" =~ ^[a-zA-Z0-9._-]+$ ]] || usage "invalid repository name"
db_timeout_ms=${HEAD_CHECKS_DB_TIMEOUT_MS:-15000}
[[ "$db_timeout_ms" =~ ^[1-9][0-9]*$ ]] || usage "HEAD_CHECKS_DB_TIMEOUT_MS must be a positive whole number of milliseconds"
db_slots=${HEAD_CHECKS_DB_SLOTS:-2}
[[ "$db_slots" =~ ^[1-9][0-9]*$ ]] || usage "HEAD_CHECKS_DB_SLOTS must be a positive whole number"
log=$(mktemp); receipt=$(mktemp)
# Fixed cap on the posted receipt; GitHub rejects a comment body over 65536 characters.
receipt_cap=${HEAD_CHECKS_RECEIPT_CAP:-20000}
# Trigger cold pr-review.sh immediately after Checks: PASS posts on an open PR (#2743).
# Runs detached with its own session, log, and lock so it never blocks head-checks.sh or flips exit 0 to non-zero.
trigger_pr_review() {
  local review_flag review_script review_lock_dir review_lock review_log_dir review_log
  local pr_meta pr_state pr_head_now sha_lc pr_head_lc review_check_rc review_pid
  review_flag=${HEAD_CHECKS_TRIGGER_REVIEW:-1}
  case "$review_flag" in
    0|false|no|FALSE|NO) return 0 ;;
  esac
  [ -n "$pr" ] && [ -n "$sha" ] || return 0
  review_script=${HEAD_CHECKS_REVIEW_SCRIPT:-$script_dir/pr-review.sh}
  if [ ! -f "$review_script" ]; then
    echo "head-checks: review script not found ($review_script); skipping review trigger" >&2
    return 0
  fi
  pr_meta=$(cd "$repo" && gh pr view "$pr" --json state,headRefOid,comments 2>/dev/null) || {
    echo "head-checks: could not query PR #$pr state before review trigger; skipping" >&2
    return 0
  }
  pr_state=$(jq -r '.state // empty' <<<"$pr_meta" 2>/dev/null) || pr_state=""
  if [ "$pr_state" != "OPEN" ]; then
    return 0
  fi
  pr_head_now=$(jq -r '.headRefOid // empty' <<<"$pr_meta" 2>/dev/null) || pr_head_now=""
  sha_lc=$(printf '%s' "$sha" | tr '[:upper:]' '[:lower:]')
  pr_head_lc=$(printf '%s' "$pr_head_now" | tr '[:upper:]' '[:lower:]')
  if [ -n "$pr_head_lc" ] && [ "$pr_head_lc" != "$sha_lc" ]; then
    echo "head-checks: PR #$pr moved to $pr_head_now (checked $sha); skipping review trigger" >&2
    return 0
  fi
  # Skip when this head already has a Review: FAIL or a cold Review: PASS (model != none), matching receipt-state.py.
  review_check_rc=0
  if [ -f "$script_dir/receipt-state.py" ]; then
    python3 -c '
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("receipt_state", sys.argv[1])
rs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rs)
head = sys.argv[2]
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
comments = data.get("comments") or []
if rs.cold_review_passed(comments, head):
    sys.exit(10)
if rs.newest_receipt_kind(rs.counted_receipt_comments(comments), "Review", head) == "FAIL":
    sys.exit(10)
sys.exit(0)
' "$script_dir/receipt-state.py" "$sha_lc" <<<"$pr_meta" || review_check_rc=$?
  fi
  if [ "$review_check_rc" -eq 10 ]; then
    echo "head-checks: review already posted for PR #$pr head ${sha:0:12}; skipping trigger" >&2
    return 0
  fi
  review_lock_dir=${HEAD_CHECKS_REVIEW_LOCK_DIR:-$HOME/orca/workspaces/$name}
  review_lock="$review_lock_dir/_review-pr${pr}-${sha:0:12}.lock"
  mkdir -p "$review_lock_dir" 2>/dev/null || {
    echo "head-checks: cannot create review lock dir ($review_lock_dir); skipping trigger" >&2
    return 0
  }
  if ! lock_acquire "$review_lock"; then
    echo "head-checks: review already running for PR #$pr head ${sha:0:12} (pid ${lock_holder:-unknown}); skipping trigger" >&2
    return 0
  fi
  review_log_dir=${HEAD_CHECKS_LOG_DIR:-${TMPDIR:-/tmp}}
  mkdir -p "$review_log_dir" 2>/dev/null || {
    rm -rf "$review_lock"
    echo "head-checks: cannot create review log dir ($review_log_dir); skipping trigger" >&2
    return 0
  }
  review_log="$review_log_dir/pr-review-${name}-pr${pr}-${sha:0:12}.log"
  if ! touch "$review_log" 2>/dev/null; then
    rm -rf "$review_lock"
    echo "head-checks: cannot write review log ($review_log); skipping trigger" >&2
    return 0
  fi
  # Spawn in a new session with SIGTERM/SIGINT restored because finish_reaping sets trap '' TERM INT.
  if ! review_pid=$(python3 -c '
import signal, subprocess, sys
lock, repo_dir, script, pr_num, head_sha, log_path = sys.argv[1:7]
def reset_signals():
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
wrapper = """lock=$1; repo_dir=$2; script=$3; pr_num=$4; head_sha=$5
trap "rm -rf \\"$lock\\"" EXIT
printf "%s\\n" "$$" > "$lock/pid" 2>/dev/null || exit 0
printf "=== head-checks triggered pr-review: pr=%s head=%s pid=%s at %s ===\\n" "$pr_num" "$head_sha" "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cd "$repo_dir" || exit 1
bash "$script" "$pr_num" "$head_sha"
rc=$?
printf "=== pr-review exited rc=%s at %s ===\\n" "$rc" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
exit "$rc"
"""
with open(log_path, "ab") as log_fh:
    proc = subprocess.Popen(
        ["bash", "-c", wrapper, "_", lock, repo_dir, script, pr_num, head_sha],
        stdin=subprocess.DEVNULL,
        stdout=log_fh,
        stderr=subprocess.STDOUT,
        close_fds=True,
        start_new_session=True,
        preexec_fn=reset_signals,
    )
print(proc.pid)
' "$review_lock" "$repo" "$review_script" "$pr" "$sha" "$review_log"); then
    rm -rf "$review_lock"
    echo "head-checks: failed to launch pr-review for PR #$pr head ${sha:0:12}; skipping" >&2
    return 0
  fi
  echo "head-checks: triggered pr-review for PR #$pr head ${sha:0:12} (pid $review_pid, log: $review_log)" >&2
  return 0
}
# pr_already_has_checks_pass <pr_json> <head_sha> <main_sha>: exit 0 when an unflagged Checks: PASS receipt
# already covers <head_sha>, so a duplicate run or comment is skipped (#3331).
# HEAD_CHECKS_FORCE_RECHECK=1 allows a re-check only when main moved (main_sha differs from the PASS receipt).
pr_already_has_checks_pass() {
  local pr_json=$1 target_head=$2 target_main=$3 force=${HEAD_CHECKS_FORCE_RECHECK:-0}
  [ -n "$pr_json" ] && [ -n "$target_head" ] && [ -f "$script_dir/receipt-state.py" ] || return 1
  python3 -c '
import importlib.util, json, re, sys
rs_path, head, main_sha, force = sys.argv[1:5]
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
comments = data.get("comments") if isinstance(data, dict) else None
if not isinstance(comments, list) or not comments:
    sys.exit(1)
spec = importlib.util.spec_from_file_location("receipt_state", rs_path)
rs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rs)
head_lc = head.lower()
counted = rs.counted_receipt_comments(comments)
newest = rs.newest_comment_receipt(counted, "Checks", head_lc)
if not newest:
    sys.exit(1)
first = rs.receipt_first_line(newest.get("body"))
if not first.startswith("Checks: PASS"):
    sys.exit(1)
if force in ("1", "true", "yes", "TRUE", "YES"):
    m = re.search(r"(?:^| )main=([0-9a-f]{40})(?:\s|$)", first)
    prev_main = m.group(1).lower() if m else ""
    if main_sha and prev_main != main_sha.lower():
        sys.exit(1)
sys.exit(0)
' "$script_dir/receipt-state.py" "$target_head" "$target_main" "$force" <<<"$pr_json"
}
finish() {
  local status=${1:-$?} result=${check_result:-FAIL} skip_dup_comment=0 pre_post_json=""
  trap - EXIT
  set +e
  [ -z "$db_lock" ] || rm -rf "$db_lock"
  [ -z "$browser_lock" ] || rm -rf "$browser_lock"
  [ -z "$refused" ] || { [ -z "$head_lock" ] || rm -rf "$head_lock"; [ -z "$worktree" ] || checks_remove "$worktree"; rm -f "$log" "$receipt"; exit 1; }
  [ -z "$dedup_skip" ] || { [ -z "$head_lock" ] || rm -rf "$head_lock"; [ -z "$worktree" ] || checks_remove "$worktree"; rm -f "$log" "$receipt"; exit 0; }
  printf '\nTotal: %ss\n' "$SECONDS" >> "$log"
  [ "$status" -ne 0 ] || result=PASS
  # A broken gate gets one deduped `red gate: <tool>` issue; the receipt names it so the PR waits on it (#1746).
  gate_issue=""
  if [ "$result" = INFRA ] && [ -n "$gate_tool" ] && [ -n "$pr" ] && [ "${HEAD_CHECKS_RED_GATE:-1}" != 0 ]; then
    gate_issue=$(cd "$repo" && printf '%s\n' "$gate_text" | python3 "$script_dir/red-gate.py" file --tool "$gate_tool" 2>/dev/null) || gate_issue=""
  fi
  {
    printf 'Checks: %s head=%s%s%s%s\n\n' "$result" "$sha" "${main_sha:+ main=$main_sha}" "${train_heads:+ train-heads=$train_heads}" "$result_note"
    [ -z "$gate_issue" ] || printf 'blocked by red gate #%s (%s)\n\n' "$gate_issue" "$gate_tool"
    if [ -n "$changed" ]; then
      unchecked_paths=$(logsed -n 's/^UNCHECKED: //p' "$changed.unchecked" 2>/dev/null | sort -u | paste -sd ',' - | sed 's/,/, /g')
      [ -z "$unchecked_paths" ] || printf 'Unchecked paths: %s\n\n' "$unchecked_paths"
      # Readers took a skip named here for the cause of the FAIL (#2866).
      [ -z "$unchecked_paths" ] || [ "$result" != FAIL ] || printf 'Skipped, not failed: the unchecked paths above did not run, so they did not cause this FAIL. See the Result line that is not exit 0.\n\n'
    fi
    cat "$log"
  } | python3 -c '
import os,re,sys
sys.stdin.reconfigure(encoding="utf-8",errors="replace")
text=sys.stdin.read()
for key,value in os.environ.items():
    if len(value)>3 and re.search(r"SECRET|TOKEN|PASSWORD|DATABASE_URL|API_KEY",key,re.I): text=text.replace(value,"[redacted]")
text=re.sub(r"(?:postgres(?:ql)?|mysql|mongodb(?:\+srv)?|redis|sqlserver)://[^\s]+", "[redacted database URL]", text)
cap=int(sys.argv[1]); path=sys.argv[2]
if len(text)>cap:
    # Budget each section once; sorting durations is O(n log n), selection is O(n).
    open(path,"w").write(text)
    lines=text.rstrip("\n").split("\n")
    header=lines.pop(0)
    total=lines.pop() if lines and lines[-1].startswith("Total: ") else ""
    closing=total+"\n" if total else ""
    footer="\nReceipt cut to fit %d characters. Full log: %s\n" % (cap,path)
    dur=re.compile(r"^Duration: (\d+)s$")
    duration_seconds={i:int(m.group(1)) for i,l in enumerate(lines) if (m:=dur.match(l))}
    dur_idx=sorted(duration_seconds, key=lambda i:(-duration_seconds[i],i))
    failures=[i for i,l in enumerate(lines) if l.startswith("Result: ") and not l.startswith("Result: exit 0")]
    # A failing check keeps its own Duration even when the budget is tight.
    failure_duration={i:d for i in failures if (d:=next((j for j in range(i+1,len(lines)) if j in duration_seconds),None)) is not None}
    failure_durations=list(failure_duration.values())
    execution=[i for i,l in enumerate(lines) if l.startswith(("Tests executed: ","Load errors: "))]
    # The output of the failing step, so a long Selected list cannot push out the test that failed (#2949):
    # summary lines first, then its Failing tests list and the 25 lines before that list (or before its Result).
    summary=re.compile(r"\(fail\) |Failing tests:|FAIL|Error:|error:")
    summaries=[]; context=[]
    for i in failures:
        start=next((j+1 for j in range(i-1,-1,-1) if lines[j].startswith("Result: ")),0)
        step=[j for j in range(start,i) if not lines[j].startswith("Selected: ")]
        listed=next((j for j in step if lines[j]=="Failing tests:"),i)
        summaries+=[j for j in step if summary.search(lines[j])]
        context+=[j for j in reversed(step) if j>=listed-25]
    metadata=[i for i,l in enumerate(lines) if l.startswith(("Unchecked paths: ","Skipped, not failed: ","Checklist: ","blocked by red gate "))]
    results=[i for i,l in enumerate(lines) if l.startswith("Result: exit 0")]
    nice=[i for i,l in enumerate(lines) if l.startswith(("Command: ","Scoped tests: ","Selected: ")) or i>=len(lines)-40]
    cut=lambda l: l if len(l)<=300 else l[:300]+"[... line cut]"
    # Reserve the largest possible omission counters, including their newlines.
    omitted_line="[... %d lines omitted]\n" % len(lines)
    omitted_durations="Durations omitted: %d (see full log)\n" % len(dur_idx)
    budget=cap-len(header)-1-len(closing)-len(omitted_line)-len(omitted_durations)
    # A long log path (long TMPDIR) must not crowd out the failing checks: drop
    # the path from the footer when it and the failure lines cannot both fit.
    essential=sum(len(cut(lines[i])+"\n") for i in set(failures)|set(failure_durations)|set(execution))
    if budget-len(footer)<essential:
        footer="\nReceipt cut to fit %d characters. Full log path too long to show.\n" % cap
    budget-=len(footer)
    chosen={}; kept_durations=0
    for group in (failures,failure_durations,execution,summaries,context,metadata,results,dur_idx,nice):
        for i in group:
            if i in chosen: continue
            line=cut(lines[i])+"\n"
            if len(line)<=budget:
                chosen[i]=line
                budget-=len(line)
                kept_durations+=i in duration_seconds
    # Emit failing results first as well as selecting them first.
    out=[header+"\n"]
    # Each failing Result is followed directly by its own Duration.
    for i in failures:
        out.extend(chosen[j] for j in (i,failure_duration.get(i)) if j in chosen)
    failed_indices=set(failures)|set(failure_durations)
    out.extend(chosen[i] for i in sorted(chosen) if i not in failed_indices)
    omitted=len(lines)-len(chosen)
    if omitted: out.append("[... %d lines omitted]\n" % omitted)
    skipped=len(dur_idx)-kept_durations
    if skipped: out.append("Durations omitted: %d (see full log)\n" % skipped)
    text="".join(out)+footer+closing
    if len(text)>cap:
        # Last resort for very small caps or unusually long header/log paths:
        # cut the middle, preserving the complete header and final Total if possible.
        opening=header+"\n"
        available=max(cap-len(opening)-len(closing),0)
        text=opening+text[len(opening):len(opening)+available]+closing
        if len(text)>cap:
            # A cap smaller than the two boundary lines cannot hold both in full.
            text=opening[:max(cap-len(closing),0)]+closing[:cap]

sys.stdout.write(text)
' "$receipt_cap" "${HEAD_CHECKS_LOG_DIR:-${TMPDIR:-/tmp}}/head-checks-${sha:0:12}.log" > "$receipt"
  cat "$receipt"
  if [ -n "$pr" ] && [ -n "$sha" ]; then
    if [ "$status" -eq 0 ]; then
      pre_post_json=$(cd "$repo" && gh pr view "$pr" --json comments 2>/dev/null || true)
      if pr_already_has_checks_pass "$pre_post_json" "$sha" "$main_sha"; then
        echo "head-checks: PR #$pr head ${sha:0:12} already has Checks: PASS; skipping duplicate comment" >&2
        skip_dup_comment=1
      fi
    fi
    if [ "$skip_dup_comment" -eq 0 ]; then
      if (cd "$repo" && gh pr comment "$pr" --body-file "$receipt"); then
        [ "$status" -ne 0 ] || trigger_pr_review || true
      else
        status=1
      fi
    fi
  fi
  [ -z "$head_lock" ] || rm -rf "$head_lock"
  rm -f "$log" "$receipt"
  [ -z "$changed" ] || rm -f "$changed" "$changed.unchecked"
  # Last, so a slow delete never holds back the verdict. A run killed in here is swept by the next one.
  [ "$status" -ne 0 ] || nm_cache_save
  [ -z "$worktree" ] || checks_remove "$worktree" || echo "head-checks: could not remove $worktree" >&2
  [ "$status" -eq 0 ] || exit 1
}
# node_modules cache (#3038): _checks-nm-cache/<app dir>-<sha256 of bun.lock>/ holds bun.lock and node_modules. An entry is
# renamed into place whole and never written again; a run works on its own copy-on-write clone.
nm_cache="$HOME/orca/workspaces/$name/_checks-nm-cache"
sha256_of() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"; else sha256sum "$1"; fi | cut -d' ' -f1; }
nm_cache_valid() {
  checks_own_path "$1" && [ -d "$1/node_modules" ] && [ ! -L "$1/node_modules" ] && [ -f "$1/bun.lock" ] \
    && [ "$(sha256_of "$1/bun.lock")" = "${1##*-}" ]
}
# nm_cache_restore: clone the entry for this bun.lock into the worktree. No entry or a failed clone means a normal install.
nm_cache_restore() {
  local app real entry rc=0
  [ "${HEAD_CHECKS_NM_CACHE:-1}" != 0 ] || return 0
  app=$(db_app_dir)
  real=$(cd "$worktree/$app" 2>/dev/null && pwd -P) || return 0
  # An app dir that is a symlink out of the worktree gets no cache.
  case "$real/" in "$(cd "$worktree" && pwd -P)"/*) ;; *) return 0 ;; esac
  [ -f "$real/bun.lock" ] && [ ! -L "$real/bun.lock" ] || return 0
  [ ! -e "$real/node_modules" ] && [ ! -L "$real/node_modules" ] || return 0
  [ "$app" != . ] || app=root
  nm_app=$real nm_key="${app//\//_}-$(sha256_of "$real/bun.lock")"
  entry="$nm_cache/$nm_key"
  nm_cache_valid "$entry" || { printf 'node_modules cache: miss %s\n' "$nm_key" >> "$log"; return 0; }
  # Its own process group, like a step, so a cancel stops the copy at once.
  set -m
  if [ "$(uname -s)" = Darwin ]; then cp -Rc "$entry/node_modules" "$real/node_modules" >> "$log" 2>&1 &
  else cp -a --reflink=auto "$entry/node_modules" "$real/node_modules" >> "$log" 2>&1 &
  fi
  step_pid=$!
  set +m
  wait "$step_pid" 2>/dev/null || rc=$?
  step_pid=""
  # Pruning renames an entry before it deletes it, so an entry still in place was whole during the copy.
  if [ "$rc" -eq 0 ] && nm_cache_valid "$entry"; then
    touch -c "$entry" 2>/dev/null || true # marks it as recently used for the prune
    printf 'node_modules cache: hit %s\n' "$nm_key" >> "$log"
  else
    rm -rf "$real/node_modules"
    printf 'node_modules cache: clone failed %s\n' "$nm_key" >> "$log"
  fi
}
# nm_cache_drop <entry>: rename the entry aside, then delete it.
nm_cache_drop() {
  local aside
  checks_own_path "$1" && aside=$(mktemp -d "$nm_cache/.tmp-$$-XXXXXX") || return 1
  mv "$1" "$aside/" 2>/dev/null
  checks_remove "$aside"
}
# nm_cache_save: after a passing run without an entry, move node_modules out of the worktree, which is deleted next anyway.
nm_cache_save() {
  local entry="$nm_cache/$nm_key" staging old
  [ -n "$nm_key" ] && [ -d "$nm_app/node_modules" ] && [ ! -L "$nm_app/node_modules" ] || return 0
  # A step that rewrote bun.lock installed something else.
  [ "$(sha256_of "$nm_app/bun.lock")" = "${nm_key##*-}" ] || return 0
  ! nm_cache_valid "$entry" || return 0
  # .cache holds this run's work files (head-checks-tsc.sh makes one even with nothing installed).
  rm -rf "$nm_app/node_modules/.cache"
  [ -n "$(ls -A "$nm_app/node_modules")" ] || return 0
  [ ! -L "$nm_cache" ] && mkdir -p "$nm_cache" && lock_acquire "$entry.lock" || return 0
  printf '%s\n' "$$" > "$entry.lock/pid"
  if ! nm_cache_valid "$entry" && staging=$(mktemp -d "$nm_cache/.tmp-$$-XXXXXX"); then
    [ ! -e "$entry" ] || nm_cache_drop "$entry"
    # mv into an existing directory would nest, so the entry must be gone.
    if ! { cp "$nm_app/bun.lock" "$staging/bun.lock" && mv "$nm_app/node_modules" "$staging/node_modules" \
        && [ ! -e "$entry" ] && [ ! -L "$entry" ] && mv "$staging" "$entry"; }; then
      echo "head-checks: could not save the node_modules cache entry $nm_key" >&2
      checks_remove "$staging"
    fi
  fi
  rm -rf "$entry.lock"
  # Keep the two most recently used entries.
  # The pattern allows only names this script writes, so parsing ls is safe.
  # shellcheck disable=SC2010,SC2012
  ls -1t "$nm_cache" | grep -E -- '-[0-9a-f]{64}$' | tail -n +3 | while IFS= read -r old; do nm_cache_drop "$nm_cache/$old"; done
}
# A cancelled run must not leave its step running: the next job would start beside it.
# Each step runs in its own process group, and reap_step signals the whole group.
step_pid="" watcher_pid="" parent_watcher_pid=""
group_live() {
  # A zombie only group holds nothing, so it must not hold the grace loop.
  ps -axo pgid=,stat= | awk -v g="$1" '$1 == g && $2 !~ /^Z/ { live = 1 } END { exit !live }'
}
# In GitHub Actions, cancelling a job can stop the step shell without signalling head-checks.sh (#3482).
# Watch head-checks.sh's own parent PID and signal ourselves with TERM if it changes.
start_parent_watcher() {
  [ "${GITHUB_ACTIONS:-}" = "true" ] || return 0
  [[ "${PPID:-}" =~ ^[0-9]+$ ]] && [ "$PPID" -gt 1 ] || return 0
  python3 -c '
import os, signal, subprocess, sys, time
signal.signal(signal.SIGINT, signal.SIG_IGN)
self_pid, orig_ppid = int(sys.argv[1]), int(sys.argv[2])
def read_ppid(pid):
    try:
        out = subprocess.check_output(["ps", "-o", "ppid=", "-p", str(pid)], text=True).strip()
    except (OSError, subprocess.CalledProcessError):
        return None
    return int(out) if out.isdigit() else None
while os.getppid() == self_pid:
    cur = read_ppid(self_pid)
    if cur is not None and cur != orig_ppid:
        try:
            os.kill(self_pid, signal.SIGTERM)
        except OSError:
            pass
        break
    time.sleep(0.5)
' "$$" "$PPID" </dev/null >/dev/null 2>&1 &
  parent_watcher_pid=$!
  disown "$parent_watcher_pid" 2>/dev/null || true
}
stop_parent_watcher() {
  [ -z "$parent_watcher_pid" ] || kill "$parent_watcher_pid" 2>/dev/null || true
  parent_watcher_pid=""
}
# A KILLed head-checks runs no trap. The watcher sees its parent change and stops the step group.
# It checks the parent pid, not kill -0: a KILLed head-checks can linger as a zombie.
start_watcher() {
  python3 -c '
import os, signal, sys, time
signal.signal(signal.SIGINT, signal.SIG_IGN)
parent, group = int(sys.argv[1]), int(sys.argv[2])
while os.getppid() == parent:
    time.sleep(1)
def send(sig):
    try:
        os.killpg(group, sig)
        return True
    except OSError:
        return False
if send(signal.SIGTERM):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        time.sleep(0.1)
        if not send(0):
            break
    send(signal.SIGKILL)
' "$$" "$step_pid" > /dev/null 2>&1 &
  watcher_pid=$!
  disown "$watcher_pid" 2>/dev/null || true
}
stop_watcher() {
  [ -z "$watcher_pid" ] || kill "$watcher_pid" 2>/dev/null || true
  watcher_pid=""
}
reap_step() {
  local deadline=$((SECONDS + 5))
  [ -n "$step_pid" ] || return 0
  kill -TERM -- -"$step_pid" 2>/dev/null || true
  # A 5 second grace: the gate's own cleanup (TERM, 3 seconds, KILL) fits inside it, and it ends
  # before the runner follows its INT with TERM (7.5 seconds later) and KILL (2.5 more).
  # A clock deadline, not a try count: each ps call adds time under load.
  while [ "$SECONDS" -lt "$deadline" ] && group_live "$step_pid"; do
    sleep 0.1
  done
  kill -KILL -- -"$step_pid" 2>/dev/null || true
  stop_watcher
  step_pid=""
}
# The runner's cancel sends a second signal while this trap runs; it must not cut the cleanup short.
finish_reaping() { local status=$?; trap '' TERM INT; set +e; stop_parent_watcher; reap_step; rm -f "${output:-}"; finish "$status"; }
trap finish_reaping EXIT
# A killed run must not read as a pass: bash hands the EXIT trap status 0 after SIGTERM.
trap 'exit 143' TERM; trap 'exit 130' INT
start_parent_watcher
if [ -n "$pr" ]; then
  pr_head_wait="${HEAD_CHECKS_PR_HEAD_WAIT_SECONDS:-60}"
  [[ "$pr_head_wait" =~ ^[0-9]+$ ]] || usage "HEAD_CHECKS_PR_HEAD_WAIT_SECONDS must be a whole number"
  local_pushed=$(git -C "$repo" rev-parse HEAD) || usage "cannot resolve local HEAD"
  [[ "$local_pushed" =~ ^[0-9a-f]{40}$ ]] || usage "cannot resolve local HEAD"
  gh_head_attempt=0
  pr_local_branch=0
  while :; do
    if ! info=$(cd "$repo" && gh pr view "$pr" --json headRefOid,baseRefOid,headRefName,title,comments); then
      gh_head_attempt=$((gh_head_attempt + 1))
      [ "$gh_head_attempt" -lt $((pr_head_wait * 2)) ] || {
        refused=1
        usage "gh pr view failed for PR #$pr; waited ${pr_head_wait}s"
      }
      sleep 0.5
      continue
    fi
    sha=$(jq -r .headRefOid <<<"$info"); base=$(jq -r .baseRefOid <<<"$info")
    branch=$(jq -r .headRefName <<<"$info")
    pr_title=$(jq -r '.title // ""' <<<"$info")
    pr_local_branch=0
    if [ -n "$branch" ] && [ "$branch" != null ] && git -C "$repo" show-ref --verify --quiet "refs/heads/$branch"; then
      local_pushed=$(git -C "$repo" rev-parse "refs/heads/$branch")
      pr_local_branch=1
    fi
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && [[ "$base" =~ ^[0-9a-f]{40}$ ]] || usage "invalid head or base SHA from GitHub"
    [ "$pr_local_branch" -eq 0 ] && break
    [ "$sha" = "$local_pushed" ] && break
    # Behind the PR head: the local copy is stale, so check the PR head.
    # Diverged and the PR head is newer: the force-push has landed, so check that head.
    # Strictly ahead, or diverged while the PR head is still older: the push may
    # still be propagating, so wait and refuse only when the wait runs out.
    git -C "$repo" cat-file -e "$sha^{commit}" 2>/dev/null || git -C "$repo" fetch -q origin "$sha" >> "$log" 2>&1 || true
    if git -C "$repo" merge-base --is-ancestor "$local_pushed" "$sha" 2>/dev/null; then
      break
    fi
    if git -C "$repo" cat-file -e "$sha^{commit}" 2>/dev/null \
      && git -C "$repo" cat-file -e "$local_pushed^{commit}" 2>/dev/null \
      && ! git -C "$repo" merge-base --is-ancestor "$sha" "$local_pushed" 2>/dev/null; then
      gh_ts=$(git -C "$repo" log -1 --format=%ct "$sha")
      local_ts=$(git -C "$repo" log -1 --format=%ct "$local_pushed")
      if [ "$gh_ts" -gt "$local_ts" ]; then
        break
      fi
    fi
    gh_head_attempt=$((gh_head_attempt + 1))
    [ "$gh_head_attempt" -lt $((pr_head_wait * 2)) ] || {
      refused=1
      usage "GitHub PR #$pr head is $sha but local pushed head is $local_pushed; waited ${pr_head_wait}s for GitHub to update"
    }
    sleep 0.5
  done
else
  sha=$(git -C "$repo" rev-parse --verify "$ref^{commit}")
  if [ -z "$explicit_base" ] && git -C "$repo" merge-base --is-ancestor "$sha" origin/main; then
    usage "historical --ref requires --base <ref>"
  fi
  base=$(git -C "$repo" rev-parse --verify "${explicit_base:-origin/main}^{commit}")
fi
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] && [[ "$base" =~ ^[0-9a-f]{40}$ ]] || usage "invalid head or base SHA"
pr_base="$base"
for commit in "$sha" "$base"; do
  git -C "$repo" cat-file -e "$commit^{commit}" 2>/dev/null || git -C "$repo" fetch origin "$commit" >> "$log" 2>&1
 done
if [ -n "$train_heads" ]; then
  IFS=, read -ra contained_heads <<<"$train_heads"
  for commit in "${contained_heads[@]}"; do
    git -C "$repo" cat-file -e "$commit^{commit}" 2>/dev/null \
      && git -C "$repo" merge-base --is-ancestor "$commit" "$sha" \
      || usage "train head does not contain $commit"
  done
fi
# The PR merge base always comes from the PR base. The trial merge target is the explicit --base,
# else the current origin/main tip when the remote has one, else the PR base.
base=$(git -C "$repo" merge-base "$base" "$sha") || usage "cannot resolve PR merge base"
main_sha="$pr_base"
if [ -z "$explicit_base" ] && git -C "$repo" remote get-url origin >/dev/null 2>&1; then
  git -C "$repo" fetch -q origin main >> "$log" 2>&1 || true
  main_sha=$(git -C "$repo" rev-parse --verify -q "origin/main^{commit}" || printf '%s' "$pr_base")
fi
wait_seconds="${HEAD_CHECKS_WAIT_SECONDS:-600}"
[[ "$wait_seconds" =~ ^[0-9]+$ ]] || usage "HEAD_CHECKS_WAIT_SECONDS must be a whole number"
mkdir -p "$HOME/orca/workspaces/$name"
# Until the worktree exists nothing is checked, so a run killed before that posts no verdict.
refused=1
if [ -n "$pr" ]; then
  if pr_already_has_checks_pass "${info:-}" "$sha" "$main_sha"; then
    echo "head-checks: PR #$pr head ${sha:0:12} already has Checks: PASS; skipping duplicate run (set HEAD_CHECKS_FORCE_RECHECK=1 after main moves to re-check)" >&2
    refused=""
    dedup_skip=1
    exit 0
  fi
  head_lock_path="$HOME/orca/workspaces/$name/_checks-pr${pr}-${sha:0:12}.lock"
  waited_head_lock=0
  head_lock_deadline=$((SECONDS + wait_seconds))
  while ! lock_acquire "$head_lock_path"; do
    if [ "$waited_head_lock" -eq 0 ]; then
      echo "head-checks: PR #$pr head ${sha:0:12} waiting for active head-checks run (pid ${lock_holder:-unknown})" >&2
      waited_head_lock=1
    fi
    if [ "$SECONDS" -ge "$head_lock_deadline" ]; then
      echo "head-checks: PR #$pr head ${sha:0:12} active head-checks run (pid ${lock_holder:-unknown}) still running after ${wait_seconds}s; refusing without Checks: PASS" >&2
      exit 1
    fi
    sleep 1
  done
  head_lock="$head_lock_path"
  printf '%s\n' "$$" > "$head_lock/pid"
  if [ "$waited_head_lock" -eq 1 ]; then
    post_wait_json=$(cd "$repo" && gh pr view "$pr" --json comments 2>/dev/null || true)
    if pr_already_has_checks_pass "$post_wait_json" "$sha" "$main_sha"; then
      echo "head-checks: PR #$pr head ${sha:0:12} already has Checks: PASS after waiting for active run; skipping duplicate run" >&2
      refused=""
      dedup_skip=1
      exit 0
    fi
  fi
fi
sweep_dead_runs
worktree=$(mktemp -d "$HOME/orca/workspaces/$name/_checks-run-$$-XXXXXX")
refused=""
# Incremental tsc cache is shared by every check worktree of this repo on this host (see head-checks-tsc.sh).
tsc_cache_dir="$HOME/orca/workspaces/$name/tsc-cache"
git -C "$repo" worktree add --detach "$worktree" "$sha" >> "$log" 2>&1
# Test the head as it will land: merge main into the check worktree only, never the caller's checkout.
if ! merge_out=$(git -C "$worktree" -c user.name=head-checks -c user.email=head-checks@localhost.invalid \
    merge --no-edit "$main_sha" 2>&1); then
  conflicts=$(git -C "$worktree" diff --name-only --diff-filter=U | paste -sd ',' - | sed 's/,/, /g')
  git -C "$worktree" merge --abort >> "$log" 2>&1 || git -C "$worktree" reset -q --hard "$sha" >> "$log" 2>&1 || true
  printf 'Trial merge conflict: head %s does not merge with main %s (conflicts: %s). Rebase the PR on main.\n' "$sha" "$main_sha" "${conflicts:-unknown}" >> "$log"
  printf '%s\n' "$merge_out" >> "$log"
  exit 1
fi
printf 'Trial merge: head %s with main %s\n' "$sha" "$main_sha" >> "$log"
config="${override:-$worktree/.agents/head-checks.conf}"
[ -f "$config" ] || usage "missing .agents/head-checks.conf"
if command -v shasum >/dev/null 2>&1; then checklist_sum=$(shasum -a 256 "$config"); else checklist_sum=$(sha256sum "$config"); fi
printf "Checklist: %s\n" "$checklist_sum" >> "$log"
# parse_when <checks line>: split a trailing "# when: <globs>" off the line (#3024). Sets when_command (the line without it, so
# a glob never counts as a playwright, tsc or database step) and when_globs (empty without a filter). Returns 1 with the reason
# in when_error when the filter is malformed.
when_any_re='[[:space:]]#[[:space:]]*when[[:space:]]*:'
when_re='^(.*)[[:space:]]#[[:space:]]*when:([^#]*)((#[[:space:]]*(self-port|db)[[:space:]]*)*)$'
when_glob_re='^[A-Za-z0-9._/@+*?()-]+$'
when_trim_re='^[[:space:]]*(.*[^[:space:]])[[:space:]]*$'
parse_when() {
  local glob rest
  local -a globs
  when_command=$1 when_globs="" when_error=""
  [[ "$1" =~ $when_any_re ]] || return 0
  when_error='end the line with "# when: <glob>[,<glob>]", with only "# self-port" or "# db" after it'
  [[ "$1" =~ $when_re ]] || return 1
  when_command=${BASH_REMATCH[1]} when_globs=${BASH_REMATCH[2]} rest=${BASH_REMATCH[3]}
  [ -z "$rest" ] || when_command="$when_command $rest"
  if [[ "$when_command" =~ $when_any_re ]]; then when_error="only one filter per line"; return 1; fi
  IFS=, read -r -a globs <<<"$when_globs,"
  when_globs=""
  for glob in "${globs[@]}"; do
    [[ "$glob" =~ $when_trim_re ]] || { when_error="empty pattern"; return 1; }
    glob=${BASH_REMATCH[1]}
    [[ "$glob" =~ $when_glob_re ]] || { when_error="pattern '$glob' may hold only letters, digits and . _ / @ + - ( ) * ?"; return 1; }
    # A pattern that can never match a changed path would skip the check on every PR.
    case "$glob" in
      /*|./*|../*|*/|*//*) when_error="pattern '$glob' can never match; write a path from the repo root, such as web/*"; return 1 ;;
    esac
    when_globs="${when_globs:+$when_globs,}$glob"
  done
}
# True when a changed file matches one of when_globs.
when_matches() {
  local file glob
  local -a globs
  IFS=, read -r -a globs <<<"$when_globs"
  while IFS= read -r -d '' file; do
    for glob in "${globs[@]}"; do
      # shellcheck disable=SC2254
      case "$file" in $glob) return 0 ;; esac
    done
  done < "$changed"
  return 1
}
# Every filter is read before any line runs, so a typo never skips a check.
while IFS= read -r command || [ -n "$command" ]; do
  case "$command" in ''|\#*) continue ;; esac
  parse_when "$command" || {
    printf '\nCommand: %s\nResult: malformed "# when:" filter in the checks file: %s; no check ran\n' "$command" "$when_error" >> "$log"
    usage "malformed \"# when:\" filter: $when_error: $command"
  }
done < "$config"
changed=$(mktemp)
: > "$changed.unchecked"
git -C "$worktree" diff --no-renames --name-only -z "$base...$sha" -- > "$changed" 2>> "$log" || usage "cannot determine changed paths"
files=""
while IFS= read -r -d '' file; do
  printf -v quoted '%q' "$file"
  files="$files $quoted"
done < "$changed"
# The base commit's .claude/deploy-guard-paths (one glob per line) lists paths a deploy refuses; a PR cannot add one.
if guards=$(git -C "$worktree" show "$base:.claude/deploy-guard-paths" 2>/dev/null); then
  while IFS= read -r -d '' file; do
    while IFS= read -r glob || [ -n "$glob" ]; do
      case "$glob" in ''|\#*) continue ;; esac
      # shellcheck disable=SC2254
      case "$file" in $glob)
        # A guard refusal checked nothing, so it posts no Checks verdict.
        refused=1
        usage "Deploy guard: PR adds $file, which matches $glob in .claude/deploy-guard-paths" ;;
      esac
    done <<<"$guards"
  done < <(git -C "$worktree" diff --name-only --diff-filter=A -z "$base...$sha" --)
fi
# A PR that deletes the project team files must still pass the gate, so the base tree counts too.
team_files=0
for team_file in .claude/settings.project.json .claude/hooks/guard-config.json; do
  if [ -f "$worktree/$team_file" ] || git -C "$worktree" cat-file -e "$base:$team_file" 2>/dev/null; then
    team_files=1
  fi
done
if [ "$team_files" -eq 1 ]; then
  export DOTFILES="${DOTFILES_DIR:-${DOTFILES:-$(cd "$script_dir/.." && pwd)}}"
  # --pinned: check against the template the project last synced, not the moving dotfiles main (#1247).
  printf '\nCommand: bash "%s/script/agent-team.sh" check --pinned "%s"\n' "$DOTFILES" "$worktree" >> "$log"
  started=$SECONDS
  if bash "$DOTFILES/script/agent-team.sh" check --pinned "$worktree" >> "$log" 2>&1; then
    printf 'Result: exit 0\nDuration: %ss\n' "$((SECONDS - started))" >> "$log"
  else
    status=$?
    printf 'Result: exit %s; remaining checks stopped\nDuration: %ss\n' "$status" "$((SECONDS - started))" >> "$log"
    exit 1
  fi
fi
# R22: Verify every tracked docs/intent/<dir>/spec.md or tickets.md has a tracked regular sibling intent.md.
if [ -f "$script_dir/check-intent-roots.sh" ] && git -C "$worktree" ls-files -- docs/intent | grep -q .; then
  printf '\nCommand: bash "%s/check-intent-roots.sh" "%s"\n' "$script_dir" "$worktree" >> "$log"
  started=$SECONDS
  if bash "$script_dir/check-intent-roots.sh" "$worktree" >> "$log" 2>&1; then
    printf 'Result: exit 0\nDuration: %ss\n' "$((SECONDS - started))" >> "$log"
  else
    status=$?
    printf 'Result: exit %s; remaining checks stopped\nDuration: %ss\n' "$status" "$((SECONDS - started))" >> "$log"
    exit 1
  fi
fi
# R22: Verify UI/UX bugfix diffs carry an invariant/regression scar test and reject unnumbered sequential filenames.
if [ -f "$script_dir/check-ux-scar.sh" ]; then
  ux_scar_trigger=0
  while IFS= read -r -d '' changed_path; do
    case "$changed_path" in
      *ux-invariants*|*.tsx|*.jsx|*.vue|*.svelte|*.css|*.scss|*.sass|*.less|*.html|*.blade.php|*.swift|*.kt|*/components/*|components/*|*/pages/*|pages/*|*/views/*|views/*|*/ui/*|ui/*|*/styles/*|styles/*|*/locales/*|locales/*|*/lang/*|lang/*)
        ux_scar_trigger=1; break ;;
    esac
  done < "$changed"
  if [ "$ux_scar_trigger" -eq 1 ]; then
    ux_scar_args=(--repo "$worktree" --base "$base" --head "$sha")
    if [ -n "$pr" ] && [ -n "$pr_title" ]; then
      ux_scar_args+=(--title "$pr_title")
    fi
    printf '\nCommand: bash "%s/check-ux-scar.sh"' "$script_dir" >> "$log"
    for ux_arg in "${ux_scar_args[@]}"; do printf ' %q' "$ux_arg"; done >> "$log"
    printf '\n' >> "$log"
    started=$SECONDS
    if bash "$script_dir/check-ux-scar.sh" "${ux_scar_args[@]}" >> "$log" 2>&1; then
      printf 'Result: exit 0\nDuration: %ss\n' "$((SECONDS - started))" >> "$log"
    else
      status=$?
      printf 'Result: exit %s; remaining checks stopped\nDuration: %ss\n' "$status" "$((SECONDS - started))" >> "$log"
      exit 1
    fi
  fi
fi
# Read the complete output before tailing it. Bun assertion diagnostics also say
# error:, so use its unhandled-error summary rather than counting all diagnostics.
test_summary() {
  python3 - "$1" <<'PYTEST'
import re, sys
text = open(sys.argv[1], errors="replace").read()
text = re.sub(r"\x1b\[[0-9;]*m", "", text)
if re.search(r"^bun test v", text, re.M):
    executed = sum(int(n) for n in re.findall(r"^\s*(\d+) (?:pass|fail)\s*$", text, re.M))
    errors = sum(int(n) for n in re.findall(r"^\s*(\d+) errors?\s*$", text, re.M))
    # A file can abort before Bun emits the final summary.
    errors = max(errors, len(re.findall(r"^# Unhandled error between tests$", text, re.M)))
    print(f"Tests executed: {executed}\nLoad errors: {errors}")
PYTEST
}
# failing_tests <step output>: the names of failing tests (bun prints "(fail) name"), up to 30, so a long passing log cannot hide them.
failing_tests() {
  python3 - "$1" <<'PYFAIL'
import re, sys
text = re.sub(r"\x1b\[[0-9;]*m", "", open(sys.argv[1], errors="replace").read())
names = list(dict.fromkeys(m for m in re.findall(r"^\(fail\) (.*)$", text, re.M)))[:30]
if names:
    print("Failing tests:\n" + "\n".join(names))
PYFAIL
}
# True when a bun test run printed load errors and zero failing tests.
load_errors_only() {
  python3 - "$1" <<'PYLOAD'
import re, sys
text = re.sub(r"\x1b\[[0-9;]*m", "", open(sys.argv[1], errors="replace").read())
if not re.search(r"^bun test v", text, re.M): sys.exit(1)
fails = sum(int(n) for n in re.findall(r"^\s*(\d+) fail\s*$", text, re.M))
errors = sum(int(n) for n in re.findall(r"^\s*(\d+) errors?\s*$", text, re.M))
errors = max(errors, len(re.findall(r"^# Unhandled error between tests$", text, re.M)))
sys.exit(0 if errors > 0 and fails == 0 else 1)
PYLOAD
}
# A step that needs Postgres runs against the database host (head_checks_remote), never a host without it.
# Without a reachable local Postgres server and no remote host, the step is a host fault: FAIL, never a pass.
db_step_re='(^|[^[:alnum:]_-])(createdb|dropdb|psql|pg_dump|pg_restore)([^[:alnum:]_-]|$)'
db_marker_re='[[:space:]]#[[:space:]]*db[[:space:]]*$'
db_remote_host="" db_remote_repo_dir="" db_remote_dir=""
db_remote_load() {
  local cfg dir
  db_remote_host=${LEAD_MERGE_REMOTE_HOST:-}; db_remote_repo_dir=${LEAD_MERGE_REMOTE_REPO_DIR:-}; db_remote_dir=${LEAD_MERGE_REMOTE_DIR:-}
  [ -z "$db_remote_host" ] || return 0
  cfg=$(python3 "$script_dir/apply-local-overlay.py" "$script_dir/ship.config.example.json" "$script_dir/ship.local.json" 2>/dev/null) || return 0
  [ "$(jq -r --arg r "$name" '(.head_checks_remote.repo // $r) | split("/") | last' <<<"$cfg")" = "$name" ] || return 0
  db_remote_host=$(jq -r '.head_checks_remote.host // ""' <<<"$cfg")
  db_remote_repo_dir=$(jq -r '.head_checks_remote.repo_dir // ""' <<<"$cfg")
  db_remote_dir=$(jq -r '.head_checks_remote.dir // ""' <<<"$cfg")
}
# db_app_dir: the app sub directory (where bun.lock lives) from a "# app-dir: <dir>" line in the checks file; "." without one.
db_app_dir() {
  local dir
  dir=$(sed -n 's/^#[[:space:]]*app-dir:[[:space:]]*\([A-Za-z0-9._\/-]*\)[[:space:]]*$/\1/p' "$config" | head -1)
  case "$dir" in ''|/*|*..*) dir=. ;; esac
  printf '%s' "$dir"
}
# db_step_runner <expanded command>: prints the remote-heavy argv tokens, one per line, when the step must go to the
# database host (without the --dir values, which db_lock_acquire picks); prints nothing when it runs here.
# Returns 1 (a host fault) when it can run nowhere.
db_step_runner() {
  [[ "$1" =~ $db_marker_re || "$1" =~ $db_step_re ]] || return 0
  # The probe is a command line (HEAD_CHECKS_DB_PROBE overrides it in tests). A missing pg_isready counts as no server.
  local -a probe
  read -r -a probe <<<"${HEAD_CHECKS_DB_PROBE:-pg_isready -q -t 2}"
  "${probe[@]}" >/dev/null 2>&1 && return 0
  db_remote_load
  if [ -z "$db_remote_host" ] || [ -z "$db_remote_repo_dir" ] || [ -z "$db_remote_dir" ]; then
    return 1
  fi
  printf '%s\n' bash "${HEAD_CHECKS_REMOTE_HEAVY:-$script_dir/remote-heavy.sh}" --host "$db_remote_host" --repo-dir "$db_remote_repo_dir" --sub "$(db_app_dir)" --max-wait "${HEAD_CHECKS_DB_GATE_WAIT_SECONDS:-600}"
}
# db_wait_receipt <step output>: the remote heavy-gate's wait for admission, so the audit can split wait from run time.
db_wait_receipt() {
  local waited
  waited=$(logsed -n 's/^heavy-gate: waited \([0-9]*\)s for admission$/\1/p; s/^heavy-gate: wait cap of \([0-9.]*\)s reached.*/\1/p; s/^remote-heavy: wait cap of \([0-9]*\)s reached.*/\1/p' "$1" | tail -1)
  [ -z "$waited" ] || printf 'Remote wait: %ss\n' "$waited"
}
# db_lock_acquire: take one of the HEAD_CHECKS_DB_SLOTS checkouts on the database host: <dir>, <dir>-2, ... (#3039).
# Sets db_dir_args to that slot's --dir, then the other slots': the lock covers this host only, so remote-heavy.sh
# moves on to the next slot when another calling host already uses the first one.
# Waits up to HEAD_CHECKS_DB_WAIT_SECONDS (default HEAD_CHECKS_WAIT_SECONDS); returns 1 when it stays busy.
db_lock_acquire() {
  local key attempt=0 limit slot dir lock
  local -a dirs=()
  db_remote_load # db_step_runner ran in a subshell, so load the host here for the lock key
  limit="${HEAD_CHECKS_DB_WAIT_SECONDS:-$wait_seconds}"
  [[ "$limit" =~ ^[0-9]+$ ]] || usage "HEAD_CHECKS_DB_WAIT_SECONDS must be a whole number"
  for ((slot = 1; slot <= db_slots; slot++)); do
    [ "$slot" -eq 1 ] && dirs+=("$db_remote_dir") || dirs+=("${db_remote_dir%/}-$slot")
  done
  while :; do
    for slot in "${dirs[@]}"; do
      key=$(printf '%s_%s' "$db_remote_host" "$slot" | tr -c 'A-Za-z0-9._\n' '_')
      lock="$HOME/orca/workspaces/$name/_db-$key.lock"
      if lock_acquire "$lock"; then
        db_lock=$lock # only now: finish removes db_lock, and a cancel can land while another run holds this one
        printf '%s\n' "$$" > "$db_lock/pid"
        db_dir_args=(--dir "$slot")
        for dir in "${dirs[@]}"; do [ "$dir" = "$slot" ] || db_dir_args+=(--dir "$dir"); done
        return 0
      fi
    done
    [ "$attempt" -lt $((limit * 2)) ] || return 1
    attempt=$((attempt+1)); sleep 0.5
  done
}
# A browser step serves the app on one fixed port (127.0.0.1:3001 by default in the projects), so one run at a time on
# this host may be in such a step, whatever its worktree or repo (#2881). The names are matched on the unexpanded line,
# like the gate weight, so a changed file named playwright.config.ts does not count.
browser_port=${HEAD_CHECKS_BROWSER_PORT:-3001}
is_browser_step() {
  case "$1" in
    *playwright*|*test:regression*|*select-affected-specs*) return 0 ;;
    *) return 1 ;;
  esac
}
# A step whose line ends in "# self-port" picks and locks its own free port, so it takes no lock and no wait here (#2929).
self_port_re='[[:space:]]#[[:space:]]*self-port([[:space:]]+#[[:space:]]*db)?[[:space:]]*$'
browser_port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$browser_port") 2>/dev/null; }
# browser_lock_acquire: take the host's browser port lock, then wait until nothing listens on the port (a server started
# outside head-checks holds no lock). Waits up to HEAD_CHECKS_BROWSER_WAIT_SECONDS; returns 1 with the reason in browser_busy.
browser_lock_acquire() {
  local dir="$HOME/.cache/head-checks/browser-port-$browser_port.lock" limit=${HEAD_CHECKS_BROWSER_WAIT_SECONDS:-1200} begun=$SECONDS
  [[ "$limit" =~ ^[0-9]+$ ]] || usage "HEAD_CHECKS_BROWSER_WAIT_SECONDS must be a whole number"
  [[ "$browser_port" =~ ^[0-9]+$ ]] || usage "HEAD_CHECKS_BROWSER_PORT must be a port number"
  mkdir -p "${dir%/*}"
  while :; do
    if [ -z "$browser_lock" ] && lock_acquire "$dir"; then
      browser_lock=$dir
      printf '%s\n' "$$" > "$dir/pid"
    fi
    if [ -z "$browser_lock" ]; then
      browser_busy="another head-checks run on $(uname -n) (pid ${lock_holder:-unknown}) holds browser port $browser_port"
    elif browser_port_open; then
      browser_busy="a process on $(uname -n) outside head-checks listens on browser port $browser_port"
    else
      return 0
    fi
    [ $((SECONDS - begun)) -lt "$limit" ] || return 1
    sleep 0.5
  done
}
# An asdf shim looks for .tool-versions under the caller's HOME and exits 126 when a test sets its own, so steps get
# the real python3 and node directories first. Resolved once, from the worktree; without asdf the PATH is unchanged.
db_preflight=$(sed -n 's/^#[[:space:]]*db-preflight:[[:space:]]*//p' "$config" | head -1)
db_preflight_done=0
step_path="$PATH"
for tool in python3 node; do
  real=$(cd "$worktree" && asdf which "$tool" 2>/dev/null) && [ -x "$real" ] && step_path="$(dirname "$real"):$step_path"
done
# blueDevil's bash is /bin/bash. A PATH entry named bash with shebang /usr/bin/bash
# makes posix_spawn return ENOENT, which is how the throwaway DB drop died.
if PATH="$step_path" bash -c 'exit 0' >/dev/null 2>&1; then
  bash_bin=$(PATH="$step_path" command -v bash)
else
  bash_bin=""
  for candidate in /bin/bash /usr/bin/bash; do
    if [ -x "$candidate" ] && "$candidate" -c 'exit 0' >/dev/null 2>&1; then
      bash_bin=$candidate
      break
    fi
  done
  [ -n "$bash_bin" ] || usage "bash not found"
  step_path="$(dirname "$bash_bin"):$step_path"
  path_dir="$(dirname "$bash_bin")"
  export PATH="$path_dir:$PATH"
fi
nm_cache_restore
count=0
while IFS= read -r command || [ -n "$command" ]; do
  case "$command" in ''|\#*) continue ;; esac
  count=$((count+1))
  parse_when "$command"
  command=$when_command
  expanded=${command//\{files\}/$files}
  # Decided before the database preflight and every slot or lock, so a skipped line waits for nothing (#3024).
  if [ -n "$when_globs" ] && ! when_matches; then
    printf '\nCommand: %s # when: %s\nSkipped: no matching files changed\nResult: exit 0\nDuration: 0s\n' "$expanded" "$when_globs" >> "$log"
    continue
  fi
  # The project's database preflight runs once, before the first database step, under its own Command line, so a failure
  # names the preflight and a later database failure names the database step. A failure is the shared database, not this
  # PR: the `infra:` line makes the run INFRA and files the red gate through #1746's path.
  if [ -n "$db_preflight" ] && [ "$db_preflight_done" -eq 0 ] && [[ "$expanded" =~ $db_marker_re || "$expanded" =~ $db_step_re ]]; then
    db_preflight_done=1
    printf '\nCommand: %s\n' "$db_preflight" >> "$log"
    started=$SECONDS; pre_status=0
    pre_out=$(cd "$worktree" && env -i PATH="$step_path" HOME="$HOME" LANG="${LANG:-C}" HEAD_CHECK_SHA="$sha" HEAD_CHECK_BASE="$base" "$bash_bin" -euo pipefail -c "$db_preflight" 2>&1) || pre_status=$?
    if [ "$pre_status" -ne 0 ]; then
      check_result=INFRA
      gate_text=$(printf 'infra: shared database behind main, not this PR\n%s\n' "$(printf '%s\n' "$pre_out" | tail -39)")
      gate_tool=$(printf '%s\n' "$gate_text" | python3 "$script_dir/red-gate.py" infra-tool) || gate_tool=""
      printf '%s\n' "$gate_text" >> "$log"
      printf 'Result: preflight exit %s; remaining checks stopped\nDuration: %ss\n' "$pre_status" "$((SECONDS - started))" >> "$log"
      exit 1
    fi
    printf 'Result: exit 0\nDuration: %ss\n' "$((SECONDS - started))" >> "$log"
  fi
  printf '\nCommand: %s\n' "$expanded" >> "$log"
  output=$(mktemp); started=$SECONDS
  step_env=(LANG="${LANG:-C}" DOTFILES_DIR="${DOTFILES_DIR:-}" HEAD_CHECK_SHA="$sha" HEAD_CHECK_BASE="$base" HEAD_CHECKS_TSC_CACHE_DIR="$tsc_cache_dir")
  # A database step starts bun inside the project's own script, so the flag travels in BUN_OPTIONS, which every bun below
  # the step reads. A --timeout the project passes itself still wins.
  if [[ "$expanded" =~ $db_marker_re || "$expanded" =~ $db_step_re ]]; then
    step_env+=(BUN_OPTIONS="--timeout=$db_timeout_ms")
  fi
  browser_env=()
  if is_browser_step "$command"; then
    # The step's environment is cleared, so pass the caller's own choice on: 3001 set by hand differs from the default.
    [ -z "${HEAD_CHECKS_BROWSER_PORT:-}" ] || browser_env=(HEAD_CHECKS_BROWSER_PORT="$HEAD_CHECKS_BROWSER_PORT")
    # Without a caller's port, a self-port step gets none: this run did not reserve 3001 for it.
    if [ -n "${HEAD_CHECKS_BROWSER_PORT:-}" ] || ! [[ "$command" =~ $self_port_re ]]; then
      browser_env+=(PLAYWRIGHT_BASE_URL="http://127.0.0.1:$browser_port" PORT="$browser_port")
    fi
  fi
  run=(env -i PATH="$step_path" HOME="$HOME" "${step_env[@]}" ${browser_env[@]+"${browser_env[@]}"} "$bash_bin" -euo pipefail -c "$expanded")
  gate_prefix=()
  while IFS= read -r token || [ -n "${token:-}" ]; do
    [ -n "${token:-}" ] && gate_prefix+=("$token")
  # The unexpanded line decides the weight: a changed file named playwright.config.ts must not gate shellcheck (#2812).
  done < <(head_checks_gate_wrap "$command" || true)
  if [ ${#gate_prefix[@]} -gt 0 ]; then
    runner=( "${gate_prefix[@]}" "${run[@]}" )
  else
    runner=( "${run[@]}" )
  fi
  db_prefix=()
  if db_out=$(db_step_runner "$expanded"); then
    while IFS= read -r token || [ -n "${token:-}" ]; do
      [ -n "${token:-}" ] && db_prefix+=("$token")
    done <<<"$db_out"
    # The database host has its own PATH and HOME; this host's would break the step there.
    # remote-heavy.sh leaves the command in the app sub directory; checks lines are written for the checkout root.
    remote_cmd=$expanded
    [ "$(db_app_dir)" = . ] || remote_cmd=$'cd "$(git rev-parse --show-toplevel)"\n'$expanded
    if [ ${#db_prefix[@]} -gt 0 ] && ! db_lock_acquire; then
      check_result=INFRA
      printf 'Result: host busy; other runs hold every database host checkout (%s) and the wait ran out, so the database step did not run. Not a verdict on the code; rerun Checks.\nDuration: 0s\n' "$db_remote_host" >> "$log"
      rm -f "$output"
      exit 1
    fi
    [ ${#db_prefix[@]} -eq 0 ] || runner=( "${db_prefix[@]}" "${db_dir_args[@]}" -- env "${step_env[@]}" bash -euo pipefail -c "$remote_cmd" )
  else
    printf 'Result: host fault; this host has no reachable local Postgres (probe: %s) and no head_checks_remote database host is configured, so the database step did not run. Not a pass; run the head checks on the database host.\nDuration: 0s\n' "${HEAD_CHECKS_DB_PROBE:-pg_isready -q -t 2}" >> "$log"
    rm -f "$output"
    exit 1
  fi
  # A step sent to the database host uses that host's ports, not this one's.
  if [ ${#db_prefix[@]} -eq 0 ] && is_browser_step "$command" && ! [[ "$command" =~ $self_port_re ]]; then
    if ! browser_lock_acquire; then
      check_result=INFRA
      printf 'Result: host busy; %s and the wait ran out, so the browser step did not run. Not a verdict on the code; rerun Checks.\nDuration: %ss\n' "$browser_busy" "$((SECONDS - started))" >> "$log"
      rm -f "$output"
      exit 1
    fi
    printf 'Browser port wait: %ss\n' "$((SECONDS - started))" >> "$log"
    started=$SECONDS
  fi
  tsc_attempt=0
  while :; do
    tsc_attempt=$((tsc_attempt + 1))
    # In the background so a TERM or INT trap runs at once (bash defers a trap until a foreground
    # command ends). Job control gives the step its own process group, whose id is step_pid.
    set -m
    (cd "$worktree" && exec "${runner[@]}") > "$output" 2>&1 &
    step_pid=$!
    set +m
    start_watcher
    step_status=0
    wait "$step_pid" 2>/dev/null || step_status=$?
    stop_watcher
    step_pid=""
    if [ "$step_status" -eq 0 ]; then
      logsed -n '/^UNCHECKED: /p' "$output" >> "$changed.unchecked"
      logsed -n '/^Scoped tests: /p; /^Selected: /p' "$output" >> "$log"
      summary=$(test_summary "$output")
      tail -20 "$output" >> "$log"
      [ ${#db_prefix[@]} -eq 0 ] || db_wait_receipt "$output" >> "$log"
      printf 'Result: exit 0\nDuration: %ss\n' "$((SECONDS - started))" >> "$log"
      [ -z "$summary" ] || printf '%s\n' "$summary" >> "$log"
      rm -f "$output"
      [ -z "$db_lock" ] || { rm -rf "$db_lock"; db_lock=""; }
      [ -z "$browser_lock" ] || { rm -rf "$browser_lock"; browser_lock=""; }
      break
    else
      status=$step_status
      logsed -n '/^UNCHECKED: /p' "$output" >> "$changed.unchecked"
      logsed -n '/^Scoped tests: /p; /^Selected: /p' "$output" >> "$log"
      summary=$(test_summary "$output")
      tail -20 "$output" >> "$log"
      failing_tests "$output" >> "$log"
      if [ ${#db_prefix[@]} -gt 0 ]; then
        db_wait_receipt "$output" >> "$log"
        # Exit 75 is the remote heavy-gate, or remote-heavy.sh waiting for the checkout lock, giving up: the step never ran.
        if [ "$status" -eq 75 ] && grep -qE '^(heavy-gate|remote-heavy): wait cap' "$output"; then
          gate_reason=$(logsed -nE 's/^(heavy-gate|remote-heavy): wait cap of [0-9.]*s reached, not admitted: //p' "$output" | tail -1)
          check_result=INFRA
          printf 'Result: host busy; the database host did not admit the step within its wait cap (%s), so the database step did not run. Not a verdict on the code; rerun Checks.\nDuration: %ss\n' "${gate_reason:-no reason reported}" "$((SECONDS - started))" >> "$log"
          rm -f "$output"
          exit 1
        fi
        # Exit 255 with "remote-heavy: remote setup failed" means remote-heavy.sh failed before the command started (#3641).
        if [ "$status" -eq 255 ] && LC_ALL=C grep -qxF 'remote-heavy: remote setup failed' "$output"; then
          check_result=INFRA
          printf 'Result: host fault; remote setup on the database host (%s) failed, so the database step did not run. Not a verdict on the code; rerun Checks.\nDuration: %ss\n' "$db_remote_host" "$((SECONDS - started))" >> "$log"
          rm -f "$output"
          exit 1
        fi
      fi
      # A light-only host refuses a heavy step (heavy-gate exit 3): the step never ran, so this host gave no verdict (#2148).
      if [ "$status" -eq 3 ] && grep -q '^heavy-gate: refused: .* is a light-only host' "$output"; then
        check_result=SKIPPED; result_note=" (host)"
        printf 'Result: host refused; this host is light-only and took no heavy step, so the step did not run. Not a verdict on the code; the CI head-checks job or a heavy host decides.\nDuration: %ss\n' "$((SECONDS - started))" >> "$log"
        rm -f "$output"
        exit 1
      fi
      # A gate tool that says `infra: <tool>: <reason>` (or the database preflight's `infra: <reason>`) broke
      # on its own: not a verdict on the code, and every worker meets it until one fixer repairs it.
      if gate_tool=$(python3 "$script_dir/red-gate.py" infra-tool --output-file "$output"); then
        gate_text=$(tail -40 "$output")
        check_result=INFRA
        printf 'Result: gate broken; %s reported an infra failure (exit %s), the code was not judged. A red gate issue holds this PR until the gate is fixed.\nDuration: %ss\n' "$gate_tool" "$status" "$((SECONDS - started))" >> "$log"
        [ -z "$summary" ] || printf '%s\n' "$summary" >> "$log"
        rm -f "$output"
        exit 1
      fi
      gate_tool=""
      if [ "$status" -eq 137 ] && is_tsc_step "$expanded"; then
        if [ "$tsc_attempt" -eq 1 ]; then
          printf 'Result: exit 137; retryable infra failure (tsc killed by OS, the code was not judged); retrying once when load drops\nDuration: %ss\n' "$((SECONDS - started))" >> "$log"
          [ -z "$summary" ] || printf '%s\n' "$summary" >> "$log"
          : > "$output"
          started=$SECONDS
          continue
        fi
        check_result=INFRA
        printf 'Result: exit 137; retryable infra failure; remaining checks stopped; interrupted by a kill signal, the code was not judged, rerun Checks\nDuration: %ss\n' "$((SECONDS - started))" >> "$log"
        [ -z "$summary" ] || printf '%s\n' "$summary" >> "$log"
        rm -f "$output"
        exit 1
      fi
      # On the database host, a step that only hit load errors (no failing test) never ran the code: a host fault.
      if [ ${#db_prefix[@]} -gt 0 ] && { load_errors_only "$output" || grep -qx 'Tests executed: 0' <<<"$summary"; }; then
        check_result=INFRA
        printf 'Result: host fault; the step on the database host ran no tests or hit load errors (exit %s) and no test failed, so the host checkout is broken or in use (missing install or generated files), not the code. Not a pass; fix the host and rerun Checks.\nDuration: %ss\n' "$status" "$((SECONDS - started))" >> "$log"
        [ -z "$summary" ] || printf '%s\n' "$summary" >> "$log"
        rm -f "$output"
        exit 1
      fi
      # Exit 137 is a kill signal (often the kernel out of memory killer): still a FAIL, but not a verdict on the code.
      note=""; [ "$status" -ne 137 ] || note="; interrupted by a kill signal, the code was not judged, rerun Checks"
      printf 'Result: exit %s; remaining checks stopped%s\nDuration: %ss\n' "$status" "$note" "$((SECONDS - started))" >> "$log"
      [ -z "$summary" ] || printf '%s\n' "$summary" >> "$log"
      rm -f "$output"
      exit 1
    fi
  done
done < "$config"
[ "$count" -gt 0 ] || usage "empty head-checks checklist"
