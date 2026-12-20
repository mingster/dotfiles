#!/usr/bin/env bash
# Owner receipt on owner-gated paths and accepted intents.
# A commit with two Owner-approved trailers counts as approved. An empty or whitespace value does not.
set -uo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck disable=SC1091
. "$root/script/tests/lib/git-identity.sh"
# shellcheck disable=SC1091
. "$root/script/lib/protected-paths.sh"

pass=0
fail=0
ok() { echo "ok   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1: $2"; fail=$((fail + 1)); }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
use_test_git_identity "$tmp"

repo=$tmp/repo
mkdir -p "$tmp/hooks"
git init -q -b main "$repo"
git -C "$repo" config core.hooksPath "$tmp/hooks"
printf 'base\n' > "$repo/base.txt"
git -C "$repo" add base.txt
git -C "$repo" commit -q -m init
base=$(git -C "$repo" rev-parse HEAD)
n=0

reset_branch() { git -C "$repo" checkout -q -B feat "$base"; }

commit_path() { # <path>
  n=$((n + 1))
  mkdir -p "$repo/$(dirname "$1")"
  printf '%s %s\n' "$1" "$n" > "$repo/$1"
  git -C "$repo" add -- "$1"
  git -C "$repo" commit -q -F "$tmp/msg" -- "$1"
}

run_gate() { # <head> <path> <diff>
  local head_sha=$1 path=$2 diff_text=$3
  # The sourced gate reads these names. Shellcheck cannot see across the source.
  # shellcheck disable=SC2034,SC2329
  (
    set -euo pipefail
    cd "$repo"
    head=$head_sha
    files=$(jq -n --arg p "$path" '[$p]')
    diff=$diff_text
    info=$(jq -n --arg b "$base" '{baseRefOid:$b,comments:[]}')
    field() { jq -r "$1" <<<"$info"; }
    refuse() { printf 'REFUSED:%s\n' "$*"; exit 7; }
    die() { printf 'DIE:%s\n' "$*"; exit 8; }
    verdict_carry() { return 1; }
    check_protected_paths
    printf 'ALLOWED\n'
  )
}

expect_allow() { # <name> <head> <path> <diff>
  local out rc
  out=$(run_gate "$2" "$3" "$4" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ "$out" = ALLOWED ]; then
    ok "$1"
  else
    bad "$1" "rc=$rc out=$out"
  fi
}

expect_refuse() { # <name> <head> <path> <diff> <needle>
  local out rc
  out=$(run_gate "$2" "$3" "$4" 2>&1)
  rc=$?
  if [ "$rc" -eq 7 ] && [[ "$out" == *"$5"* ]]; then
    ok "$1"
  else
    bad "$1" "rc=$rc out=$out"
  fi
}

owner_msg_two='touch path

Owner-approved: mingster 2026-11-13 (chat)
Owner-approved: mingster 2026-11-14 (chat)
'
owner_msg_one='touch path

Owner-approved: mingster 2026-11-13 (chat)
'
owner_needle='touches owner-gated paths without Owner-approved trailer'
intent_diff=$(printf '%s\n' '+++ b/docs/intent/example.md' '+Status: Accepted')
intent_needle='without an Owner-approved: trailer on every commit'

# Owner decision 2026-11-28: role files, model-routing.md and docs/agents/ pass with no trailer.
for p in AGENTS.md .claude/agents/elon.md .claude/model-routing.md model-routing.md docs/agents/team.md \
  docs/agents/team-facts.md templates/agent-team/docs/agents/team.md templates/agent-team/.claude/agents/elon.md; do
  reset_branch
  printf 'touch path\n' > "$tmp/msg"
  commit_path "$p"
  expect_allow "$p passes with no trailer" "$(git -C "$repo" rev-parse HEAD)" "$p" ""
done

reset_branch
printf '%s' "$owner_msg_two" > "$tmp/msg"
commit_path docs/intent/example.md
expect_allow "two trailers on an accepted intent pass" "$(git -C "$repo" rev-parse HEAD)" docs/intent/example.md "$intent_diff"

reset_branch
printf 'touch path\n' > "$tmp/msg"
commit_path docs/intent/example.md
expect_refuse "an accepted intent with no trailer is refused" "$(git -C "$repo" rev-parse HEAD)" docs/intent/example.md "$intent_diff" "$intent_needle"

reset_branch
printf 'touch path\n\nOwner-approved:\n' > "$tmp/msg"
commit_path docs/intent/example.md
expect_refuse "an empty trailer on an accepted intent is refused" "$(git -C "$repo" rev-parse HEAD)" docs/intent/example.md "$intent_diff" "$intent_needle"

reset_branch
printf 'touch path\n\nOwner-approved:   \n' > "$tmp/msg"
commit_path docs/intent/example.md
expect_refuse "a whitespace trailer on an accepted intent is refused" "$(git -C "$repo" rev-parse HEAD)" docs/intent/example.md "$intent_diff" "$intent_needle"

reset_branch
printf 'touch path\n' > "$tmp/msg"
commit_path docs/intent/example.md
printf '%s' "$owner_msg_two" > "$tmp/msg"
commit_path docs/intent/example.md
expect_refuse "a later approved commit still refuses an earlier intent commit with no trailer" "$(git -C "$repo" rev-parse HEAD)" docs/intent/example.md "$intent_diff" "$intent_needle"

# Unfetched PR head (under refs/pull/<pr>/head on origin) and unfetched base (on origin/main) are fetched before checking receipts.
remote=$tmp/remote.git
git init -q --bare "$remote"
clone=$tmp/clone
git clone -q "$remote" "$clone" 2>/dev/null || { git init -q -b main "$clone"; git -C "$clone" remote add origin "$remote"; }
git -C "$clone" config core.hooksPath "$tmp/hooks"
git -C "$repo" checkout -q main
printf 'base2\n' > "$repo/base2.txt"
git -C "$repo" add base2.txt
git -C "$repo" commit -q -m "advance main"
remote_base=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" push -q "$remote" main:refs/heads/main
git -C "$repo" checkout -q -B pr-intent "$remote_base"
printf '%s' "$owner_msg_one" > "$tmp/msg"
commit_path docs/intent/example.md
remote_head=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" push -q "$remote" "$remote_head:refs/pull/42/head"

out=$(
  set -euo pipefail
  cd "$clone"
  pr=42
  head=$remote_head
  files='["docs/intent/example.md"]'
  diff=$intent_diff
  info=$(jq -n --arg b "$remote_base" '{baseRefOid:$b,comments:[]}')
  field() { jq -r "$1" <<<"$info"; }
  refuse() { printf 'REFUSED:%s\n' "$*"; exit 7; }
  die() { printf 'DIE:%s\n' "$*"; exit 8; }
  verdict_carry() { return 1; }
  check_protected_paths
  printf 'ALLOWED\n'
)
rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = ALLOWED ]; then
  ok "unfetched pull/<pr>/head and origin/main base are fetched before checking intent acceptance receipt"
else
  bad "unfetched pull/<pr>/head and origin/main base are fetched before checking intent acceptance receipt" "rc=$rc out=$out"
fi

# Intent trailer form: Owner-approved: intent <owner/repo>#<pr> accepted <date>.
# A fake gh serves the cited PR and the cited repo's default branch files from $tmp/gh.
mkdir -p "$tmp/gh/files/docs/intent/2026-11-27-example"
printf '{"state":"MERGED","files":[{"path":"docs/intent/2026-11-27-example/intent.md"}]}\n' > "$tmp/gh/pr-77.json"
printf '{"state":"OPEN","files":[{"path":"docs/intent/2026-11-27-example/intent.md"}]}\n' > "$tmp/gh/pr-78.json"
printf '# Example\n\nStatus: Proposed 2026-11-26 · Accepted 2026-11-27\n' > "$tmp/gh/files/docs/intent/2026-11-27-example/intent.md"
# shellcheck disable=SC2016 # literal Markdown backticks
printf '# Example: spec\n\n## Owner steps\n- `AGENTS.md`: add the new rule.\n- `.claude/hooks/guard-bash.py`: add the guard.\n- `.claude/settings.json`: wire the guard.\n\n## Rollout\n- `docs/agents/team.md` is named here, outside Owner steps.\n' \
  > "$tmp/gh/files/docs/intent/2026-11-27-example/spec.md"

run_gate_gh() { # <head> <path> <diff>
  local head_sha=$1 path=$2 diff_text=$3
  # shellcheck disable=SC2034,SC2329
  (
    set -euo pipefail
    cd "$repo"
    gh() {
      case "$1 $2" in
        "pr view") cat "$tmp/gh/pr-$3.json" ;;
        "api -H") local p=${4#repos/*/*/contents/}; cat "$tmp/gh/files/$p" ;;
        *) return 1 ;;
      esac
    }
    head=$head_sha
    files=$(jq -n --arg p "$path" '[$p]')
    diff=$diff_text
    info=$(jq -n --arg b "$base" '{baseRefOid:$b,comments:[]}')
    field() { jq -r "$1" <<<"$info"; }
    refuse() { printf 'REFUSED:%s\n' "$*"; exit 7; }
    die() { printf 'DIE:%s\n' "$*"; exit 8; }
    verdict_carry() { return 1; }
    check_protected_paths
    printf 'ALLOWED\n'
  )
}

expect_gh() { # <name> <allow|refuse> <head> <path> <diff> [needle]
  local out rc
  out=$(run_gate_gh "$3" "$4" "$5" 2>&1)
  rc=$?
  if [ "$2" = allow ] && [ "$rc" -eq 0 ] && [ "$out" = ALLOWED ]; then ok "$1"
  elif [ "$2" = refuse ] && [ "$rc" -eq 7 ] && [[ "$out" == *"$6"* ]]; then ok "$1"
  else bad "$1" "rc=$rc out=$out"; fi
}

intent_msg() { printf 'touch path\n\nOwner-approved: intent example/repo#%s accepted %s\n' "$1" "$2"; }

reset_branch
intent_msg 77 2026-11-27 > "$tmp/msg"
commit_path docs/intent/example.md
expect_gh "an intent trailer does not accept an intent" refuse "$(git -C "$repo" rev-parse HEAD)" docs/intent/example.md "$intent_diff" "$intent_needle"

# Pre go-live waiver fixture: the gate must reach load_owner_receipts owner. A plain Owner-approved trailer
# passes under it, so an intent trailer that is refused under the same fixture is refused by owner mode.
run_gate_waiver() { # <head> <path>
  local head_sha=$1 path=$2
  # shellcheck disable=SC2034,SC2329
  (
    set -euo pipefail
    cd "$repo"
    gh() {
      case "$1 $2" in
        "pr view") cat "$tmp/gh/pr-$3.json" ;;
        "api -H") local p=${4#repos/*/*/contents/}; cat "$tmp/gh/files/$p" ;;
        *) return 1 ;;
      esac
    }
    head=$head_sha
    files=$(jq -n --arg p "$path" '[$p]')
    diff=""
    export SHIP_TODAY=2026-11-19
    info=$(jq -n --arg b "$base" --arg h "$head_sha" '{
      baseRefOid: $b,
      body: "Builder: agent=claude model=sonnet\n",
      comments: [
        {body: ("Review: PASS head=" + $h)},
        {body: ("Verdict: PASS head=" + $h + " verifier=qa author=dev agent=codex model=gpt-5")}
      ]}')
    field() { jq -r "$1" <<<"$info"; }
    refuse() { printf 'REFUSED:%s\n' "$*"; exit 7; }
    die() { printf 'DIE:%s\n' "$*"; exit 8; }
    check_protected_paths
    printf 'ALLOWED\n'
  ) 2>&1
}

expect_waiver() { # <name> <allow|refuse> <head> <path> [needle]
  local out rc
  out=$(run_gate_waiver "$3" "$4")
  rc=$?
  if [ "$2" = allow ] && [ "$rc" -eq 0 ] && [[ "$out" == *"owner-only path waived until "* && "$out" == *ALLOWED ]]; then ok "$1"
  elif [ "$2" = refuse ] && [ "$rc" -eq 7 ] && [[ "$out" == *"$5"* ]]; then ok "$1"
  else bad "$1" "rc=$rc out=$out"; fi
}

for p in .claude/hooks/guard-bash.py .claude/settings.json script/lib/protected-paths.sh templates/agent-team/.claude/hooks/guard-bash.py; do
  reset_branch
  intent_msg 77 2026-11-27 > "$tmp/msg"
  commit_path "$p"
  expect_waiver "an intent trailer does not open owner only $p under the pre go-live waiver" refuse "$(git -C "$repo" rev-parse HEAD)" "$p" "waits for the owner"
  reset_branch
  printf '%s' "$owner_msg_one" > "$tmp/msg"
  commit_path "$p"
  expect_waiver "a plain Owner-approved trailer passes $p under the pre go-live waiver" allow "$(git -C "$repo" rev-parse HEAD)" "$p"
done

for p in .claude/hooks/guard-bash.py templates/agent-team/.claude/hooks/guard-bash.py script/lib/protected-paths.sh script/agent-hooks/guard.sh docs/intent/a/intent.md; do
  if owner_only_path "$p" || protected_path "$p"; then ok "$p is owner-gated"; else bad "$p is owner-gated" "not matched"; fi
done
for p in .claude/model-routing.md templates/agent-team/.claude/model-routing.md model-routing.md web/AGENTS.md AGENTS.md \
  .claude/agents/elon.md docs/agents/team.md docs/agents/elon-dispatch.md docs/agents/issue-tracker.md templates/agent-team/docs/agents/team.md \
  script/worker-startup.sh; do
  if owner_only_path "$p" || protected_path "$p"; then bad "$p is not owner-gated" "matched"; else ok "$p is not owner-gated"; fi
done

reset_branch
printf 'touch guard\n' > "$tmp/msg"
commit_path script/agent-hooks/guard.sh
guard_diff_path=$(git -C "$repo" diff --name-only "$base..HEAD")
if owner_only_path "$guard_diff_path"; then
  ok "diff touching script/agent-hooks/guard.sh makes owner_only_path return 0"
else
  bad "diff touching script/agent-hooks/guard.sh makes owner_only_path return 0" "returned $?"
fi
expect_refuse "diff touching script/agent-hooks/guard.sh with no trailer is refused" "$(git -C "$repo" rev-parse HEAD)" "$guard_diff_path" "" "waits for the owner"

reset_branch
printf 'touch worker-startup\n' > "$tmp/msg"
commit_path script/worker-startup.sh
startup_diff_path=$(git -C "$repo" diff --name-only "$base..HEAD")
if owner_only_path "$startup_diff_path"; then
  bad "diff touching only script/worker-startup.sh makes owner_only_path return 1" "returned 0"
else
  ok "diff touching only script/worker-startup.sh makes owner_only_path return 1"
fi
expect_allow "diff touching only script/worker-startup.sh passes with no trailer" "$(git -C "$repo" rev-parse HEAD)" "$startup_diff_path" ""

# ---------------------------------------------------------------------------
# Phase 1A (#2759): Strict fail-closed allowlist for monotonic-guarded files
# ---------------------------------------------------------------------------
mono_repo=$tmp/mono-repo
git init -q -b main "$mono_repo"
git -C "$mono_repo" config core.hooksPath "$tmp/hooks"
mkdir -p "$mono_repo/script/tests" "$mono_repo/.agents"
cp "$root/script/check-pipeline-sla.py" "$mono_repo/script/check-pipeline-sla.py"
cp "$root/script/check-pipeline-regression.sh" "$mono_repo/script/check-pipeline-regression.sh"
cp "$root/script/tests/check-ci-perf-guards.test.sh" "$mono_repo/script/tests/check-ci-perf-guards.test.sh"
cp "$root/script/team-audit.sh" "$mono_repo/script/team-audit.sh"
cat > "$mono_repo/.agents/ratchets.json" <<'JSON'
{
  "max_ci_seconds": 60,
  "min_coverage_pct": 80,
  "jobs": [
    {"id": "job_a", "max_seconds": 60},
    {"id": "job_b", "max_seconds": 30}
  ],
  "label": "baseline"
}
JSON
git -C "$mono_repo" add .
git -C "$mono_repo" commit -q -m "seed monotonic-guarded files"
mono_base=$(git -C "$mono_repo" rev-parse HEAD)

mono_reset() { git -C "$mono_repo" checkout -q -B mono-feat "$mono_base"; }

mono_commit() { # <path> <msg>
  local p=$1 msg=$2
  git -C "$mono_repo" add -- "$p"
  git -C "$mono_repo" commit -q -m "$msg" -- "$p"
}

run_mono_gate() { # <repo_dir> <base_sha> <head_sha> <path> [pr_num]
  local rdir=$1 bsha=$2 hsha=$3 path=$4 pr_num=${5:-}
  # shellcheck disable=SC2034,SC2329
  (
    set -euo pipefail
    cd "$rdir"
    pr=$pr_num
    head=$hsha
    files=$(jq -n --arg p "$path" '[$p]')
    diff=""
    info=$(jq -n --arg b "$bsha" '{baseRefOid:$b,comments:[]}')
    field() { jq -r "$1" <<<"$info"; }
    refuse() { printf 'REFUSED:%s\n' "$*"; exit 7; }
    die() { printf 'DIE:%s\n' "$*"; exit 8; }
    verdict_carry() { return 1; }
    check_protected_paths
    printf 'ALLOWED\n'
  )
}

expect_mono_allow() { # <name> <path> [base_sha]
  local name=$1 path=$2 bsha=${3:-$mono_base} out rc hsha
  hsha=$(git -C "$mono_repo" rev-parse HEAD)
  out=$(run_mono_gate "$mono_repo" "$bsha" "$hsha" "$path" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [[ "$out" == *ALLOWED ]]; then
    ok "$name"
  else
    bad "$name" "rc=$rc out=$out"
  fi
}

expect_mono_refuse() { # <name> <path> [base_sha]
  local name=$1 path=$2 bsha=${3:-$mono_base} out rc hsha
  hsha=$(git -C "$mono_repo" rev-parse HEAD)
  out=$(run_mono_gate "$mono_repo" "$bsha" "$hsha" "$path" 2>&1)
  rc=$?
  if [ "$rc" -eq 7 ] && [[ "$out" == *"outside allowlist"* ]]; then
    ok "$name"
  else
    bad "$name" "rc=$rc out=$out"
  fi
}

# --- Verify monotonic_guarded_path matches exact 5 files ---
for p in script/check-pipeline-sla.py script/check-pipeline-regression.sh \
  script/tests/check-ci-perf-guards.test.sh script/team-audit.sh .agents/ratchets.json; do
  if monotonic_guarded_path "$p"; then ok "$p is monotonic-guarded"; else bad "$p is monotonic-guarded" "not matched"; fi
done
for p in script/worker-startup.sh script/fleet-watch.py README.md; do
  if monotonic_guarded_path "$p"; then bad "$p is not monotonic-guarded" "matched"; else ok "$p is not monotonic-guarded"; fi
done

# --- ALLOWED without Owner-approved: (6 scenarios) ---

# 1. Tighten DEFAULT_SIZE_S_MINUTES 25.0 -> 20.0, DEFAULT_FLOOR 12 -> 14, GH_LIMIT 200 -> 300 in check-pipeline-sla.py
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 20.0", 1)
s = s.replace("DEFAULT_FLOOR = 12", "DEFAULT_FLOOR = 14", 1)
s = s.replace("GH_LIMIT = 200", "GH_LIMIT = 300", 1)
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-sla.py "tighten SLA thresholds"
expect_mono_allow "allow tightening DEFAULT_SIZE_S_MINUTES, DEFAULT_FLOOR, and GH_LIMIT" script/check-pipeline-sla.py

# 2. Add brand-new invariant function check_sla_watchdog with local sla_script & max_attempts + local list/dict/set + call in check-pipeline-regression.sh
mono_reset
python3 - "$mono_repo/script/check-pipeline-regression.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
new_fn = '''
def check_sla_watchdog():
    name = "sla-watchdog"
    sla_script = scripts / "check-pipeline-sla.py"
    max_attempts = 3
    failures = []
    if not sla_script.is_file() or max_attempts < 1:
        failures.append("missing sla script")
    counts = {}
    counts[name] = 1
    seen = set()
    seen.add(name)
    if failures:
        return record(name, False, failures[0])
    record(name, True, "present")


'''
anchor = "\ncheck_pr_body_gate()\n"
assert anchor in s
s = s.replace(anchor, "\n" + new_fn + "check_pr_body_gate()\ncheck_sla_watchdog()\n", 1)
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-regression.sh "add check_sla_watchdog invariant"
expect_mono_allow "allow brand-new check_sla_watchdog with local sla_script, max_attempts, and local containers" script/check-pipeline-regression.sh

# 3. Add brand-new SLO constant DEFAULT_CI_MAX_MINUTES + _evaluate_ci_max + append to evaluate_slos in check-pipeline-sla.py
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("GH_LIMIT = 200", "GH_LIMIT = 200\nDEFAULT_CI_MAX_MINUTES = 15.0", 1)
new_eval = '''
def _evaluate_ci_max(open_prs: list[dict], max_minutes: float) -> dict:
    elapsed_minutes = 5.0
    breached = elapsed_minutes > max_minutes
    return {
        "id": "ci_max",
        "name": "CI max minutes",
        "status": "BREACH" if breached else "PASS",
        "severity": "P1",
        "metrics": {"elapsed_minutes": elapsed_minutes},
        "breaches": [],
    }


'''
s = s.replace("def evaluate_slos(", new_eval + "def evaluate_slos(", 1)
s = s.replace(
    "        _evaluate_backlog_floor(backlog, floor),\n    ]",
    "        _evaluate_backlog_floor(backlog, floor),\n        _evaluate_ci_max(open_prs, DEFAULT_CI_MAX_MINUTES),\n    ]",
    1,
)
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-sla.py "add new CI max SLO"
expect_mono_allow "allow adding DEFAULT_CI_MAX_MINUTES + _evaluate_ci_max + appending to evaluate_slos" script/check-pipeline-sla.py

# 4. Tighten BUDGET 800 -> 700 and add new BANNED entry in team-audit.sh
mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('BUDGET="${ROLE_WORD_BUDGET:-800}"', 'BUDGET="${ROLE_WORD_BUDGET:-700}"', 1)
s = s.replace(
    "  'orca claude-teams'\n",
    "  'orca claude-teams'\n  'some newly banned phrase'\n",
    1,
)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "tighten BUDGET and add BANNED entry"
expect_mono_allow "allow tightening BUDGET 800->700 and adding BANNED entry in team-audit.sh" script/team-audit.sh

# 5. Add new expect_mutation_fails test in check-ci-perf-guards.test.sh
mono_reset
cat >> "$mono_repo/script/tests/check-ci-perf-guards.test.sh" <<'SH'

# Negative mutation 5: drop required script-tests summary job.
cp "$real_wf" "$tmp/wf-no-summary.yml"
sed -i.bak '/^  script-tests:$/d' "$tmp/wf-no-summary.yml"
expect_mutation_fails "drop script-tests job" "missing required script-tests summary job" "$tmp/wf-no-summary.yml" "$real_sel" "$real_sc"
SH
mono_commit script/tests/check-ci-perf-guards.test.sh "add mutation test 5"
expect_mono_allow "allow adding new expect_mutation_fails test in check-ci-perf-guards.test.sh" script/tests/check-ci-perf-guards.test.sh

# 6. Tighten .agents/ratchets.json (including when main advanced on another key!) and add new ratchet key
mono_reset
git -C "$mono_repo" checkout -q -B mono-main-adv "$mono_base"
python3 - "$mono_repo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["max_other_from_main"] = 120
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
mono_commit .agents/ratchets.json "main adds unrelated ratchet key"
mono_main_adv=$(git -C "$mono_repo" rev-parse HEAD)

mono_reset
python3 - "$mono_repo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["max_ci_seconds"] = 45
d["min_coverage_pct"] = 85
d["max_new_guard_seconds"] = 20
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
mono_commit .agents/ratchets.json "tighten ratchets and add new key"
expect_mono_allow "allow tightening .agents/ratchets.json and adding key when main advanced on another key" .agents/ratchets.json "$mono_main_adv"

# --- REFUSED without Owner-approved: (6 categories + Owner-approved pass checks) ---

# 1a. Loosen numeric constant
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 30.0", 1))
PY
mono_commit script/check-pipeline-sla.py "loosen size_s_minutes"
expect_mono_refuse "refuse loosening DEFAULT_SIZE_S_MINUTES 25.0 -> 30.0" script/check-pipeline-sla.py

# Same loosening passes WITH valid Owner-approved: trailer
git -C "$mono_repo" commit --amend -q -m $'loosen size_s_minutes\n\nOwner-approved: mingster 2026-12-20 (chat)'
expect_mono_allow "allow loosening DEFAULT_SIZE_S_MINUTES with valid Owner-approved trailer" script/check-pipeline-sla.py

# 1b. Arithmetic 25.0 * 10
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 25.0 * 10", 1))
PY
mono_commit script/check-pipeline-sla.py "arithmetic threshold"
expect_mono_refuse "refuse arithmetic expression 25.0 * 10" script/check-pipeline-sla.py

# 1c. NaN
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = float('nan')", 1))
PY
mono_commit script/check-pipeline-sla.py "nan threshold"
expect_mono_refuse "refuse NaN threshold" script/check-pipeline-sla.py

# 1d. Trailing comma (1-tuple)
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 20.0,", 1))
PY
mono_commit script/check-pipeline-sla.py "trailing comma threshold"
expect_mono_refuse "refuse trailing comma 20.0," script/check-pipeline-sla.py

# 1e. Loosen GH_LIMIT floor (200 -> 100)
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("GH_LIMIT = 200", "GH_LIMIT = 100", 1))
PY
mono_commit script/check-pipeline-sla.py "lower GH_LIMIT"
expect_mono_refuse "refuse lowering GH_LIMIT floor 200 -> 100" script/check-pipeline-sla.py

# 2. parser.set_defaults(size_s_minutes=999.0) inside _build_parser()
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("    return parser\n", "    parser.set_defaults(size_s_minutes=999.0)\n    return parser\n", 1)
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-sla.py "override via parser.set_defaults"
expect_mono_refuse "refuse parser.set_defaults(size_s_minutes=999.0) in _build_parser" script/check-pipeline-sla.py

# 3a. size_s_minutes = 999.0 inside evaluate_slos()
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("    slos = [\n", "    size_s_minutes = 999.0\n    slos = [\n", 1)
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-sla.py "shadow size_s_minutes in evaluate_slos"
expect_mono_refuse "refuse size_s_minutes = 999.0 inside evaluate_slos" script/check-pipeline-sla.py

# 3b. args.size_s_minutes = 999.0 inside main()
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("    resolved_floor = args.floor\n", "    args.size_s_minutes = 999.0\n    resolved_floor = args.floor\n", 1)
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-sla.py "override args.size_s_minutes in main"
expect_mono_refuse "refuse args.size_s_minutes = 999.0 inside main" script/check-pipeline-sla.py

# 4a. Compound '; BUDGET=9999' in team-audit.sh
mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('TEMPLATE="$DOTFILES/templates/agent-team"', 'TEMPLATE="$DOTFILES/templates/agent-team"; BUDGET=9999', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "sneaky compound BUDGET override"
expect_mono_refuse "refuse '; BUDGET=9999' on existing line in team-audit.sh" script/team-audit.sh

# 4b. Added standalone line ':; BUDGET=9999' in team-audit.sh
mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('TEMPLATE="$DOTFILES/templates/agent-team"\n', 'TEMPLATE="$DOTFILES/templates/agent-team"\n:; BUDGET=9999\n', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "added compound BUDGET override"
expect_mono_refuse "refuse added ':; BUDGET=9999' line in team-audit.sh" script/team-audit.sh

# 4c. Compound 'FOO=(1); BANNED=()' in team-audit.sh
mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('wording_files() {', 'FOO=(1); BANNED=()\nwording_files() {', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "clear BANNED after FOO=(1)"
expect_mono_refuse "refuse 'FOO=(1); BANNED=()' in team-audit.sh" script/team-audit.sh

# 4d. Multi-line 'BANNED=("only_one"\n)' in team-audit.sh
mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('wording_files() {', 'BANNED=("only_one"\n)\nwording_files() {', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "multiline BANNED override"
expect_mono_refuse "refuse multiline 'BANNED=(\"only_one\"\\n)' in team-audit.sh" script/team-audit.sh

# 4e. 'unset BANNED' in team-audit.sh
mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('wording_files() {', 'unset BANNED\nwording_files() {', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "unset BANNED"
expect_mono_refuse "refuse 'unset BANNED' in team-audit.sh" script/team-audit.sh

# 4f. Same 'unset BANNED' passes WITH valid Owner-approved: trailer
git -C "$mono_repo" commit --amend -q -m $'unset BANNED\n\nOwner-approved: mingster 2026-12-20 (chat)'
expect_mono_allow "allow 'unset BANNED' with valid Owner-approved trailer" script/team-audit.sh

# 5a. Deleting '|| { return 1; }' / assertion in check-ci-perf-guards.test.sh
mono_reset
python3 - "$mono_repo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = '  grep -Fq \'needs: [script-tests-shard]\' "$tmp/summary-job.yml" || { echo "script-tests summary job must need script-tests-shard"; return 1; }\n'
assert old in s
open(p, "w").write(s.replace(old, "", 1))
PY
mono_commit script/tests/check-ci-perf-guards.test.sh "delete assertion"
expect_mono_refuse "refuse deleting assertion in check-ci-perf-guards.test.sh" script/tests/check-ci-perf-guards.test.sh

# 5b. Deleting 'fail "..."' in check-ci-perf-guards.test.sh
mono_reset
python3 - "$mono_repo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = 'verify_ci_perf "$real_wf" "$real_sel" "$real_sc" || fail "baseline repo failed CI perf guards"\n'
assert old in s
open(p, "w").write(s.replace(old, "", 1))
PY
mono_commit script/tests/check-ci-perf-guards.test.sh "delete baseline fail"
expect_mono_refuse "refuse deleting fail line in check-ci-perf-guards.test.sh" script/tests/check-ci-perf-guards.test.sh

# 5c. Deleting receipt_check in team-audit.sh
mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = 'receipt_check "$DOTFILES" templates/agent-team/.claude/agents\n'
assert old in s
open(p, "w").write(s.replace(old, "", 1))
PY
mono_commit script/team-audit.sh "delete receipt_check call"
expect_mono_refuse "refuse deleting receipt_check in team-audit.sh" script/team-audit.sh

# 5d. Deleting _evaluate_cold_review in check-pipeline-sla.py
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
start = s.index("def _evaluate_cold_review(")
end = s.index("def _evaluate_body_gate_and_parked(")
open(p, "w").write(s[:start] + s[end:])
PY
mono_commit script/check-pipeline-sla.py "delete _evaluate_cold_review"
expect_mono_refuse "refuse deleting _evaluate_cold_review in check-pipeline-sla.py" script/check-pipeline-sla.py

# 6a. Removing a key in .agents/ratchets.json
mono_reset
python3 - "$mono_repo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
del d["max_ci_seconds"]
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
mono_commit .agents/ratchets.json "remove ratchet key"
expect_mono_refuse "refuse removing key in .agents/ratchets.json" .agents/ratchets.json

# 6b. Single-line / reordered sibling loosening (60->30 + 30->50) in .agents/ratchets.json
mono_reset
printf '{"jobs":[{"id":"job_b","max_seconds":50},{"id":"job_a","max_seconds":30}],"label":"baseline","max_ci_seconds":60,"min_coverage_pct":80}\n' \
  > "$mono_repo/.agents/ratchets.json"
mono_commit .agents/ratchets.json "reordered sibling loosening"
expect_mono_refuse "refuse single-line reordered sibling loosening (60->30 + 30->50) in .agents/ratchets.json" .agents/ratchets.json

# 6c. Duplicate IDs in .agents/ratchets.json
mono_reset
python3 - "$mono_repo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["jobs"].append({"id": "job_a", "max_seconds": 999})
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
mono_commit .agents/ratchets.json "duplicate id in ratchets"
expect_mono_refuse "refuse duplicate id in .agents/ratchets.json" .agents/ratchets.json

# 6d. NaN / duplicate key in .agents/ratchets.json
mono_reset
printf '{"max_ci_seconds": 60, "max_ci_seconds": 999, "min_coverage_pct": 80, "jobs": [{"id":"job_a","max_seconds":60},{"id":"job_b","max_seconds":30}], "label":"baseline"}\n' \
  > "$mono_repo/.agents/ratchets.json"
mono_commit .agents/ratchets.json "duplicate JSON key"
expect_mono_refuse "refuse duplicate JSON key in .agents/ratchets.json" .agents/ratchets.json

mono_reset
printf '{"max_ci_seconds": NaN, "min_coverage_pct": 80, "jobs": [{"id":"job_a","max_seconds":60},{"id":"job_b","max_seconds":30}], "label":"baseline"}\n' \
  > "$mono_repo/.agents/ratchets.json"
mono_commit .agents/ratchets.json "NaN JSON value"
expect_mono_refuse "refuse NaN in .agents/ratchets.json" .agents/ratchets.json

# 6e. Unfetched PR head loosening .agents/ratchets.json is fetched and refused
mono_remote=$tmp/mono-remote.git
mono_clone=$tmp/mono-clone
git init -q --bare "$mono_remote"
git -C "$mono_repo" push -q "$mono_remote" main:refs/heads/main
git clone -q "$mono_remote" "$mono_clone" 2>/dev/null
git -C "$mono_clone" config core.hooksPath "$tmp/hooks"
mono_reset
python3 - "$mono_repo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["max_ci_seconds"] = 999
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
mono_commit .agents/ratchets.json "unfetched loosening"
mono_unfetched_head=$(git -C "$mono_repo" rev-parse HEAD)
git -C "$mono_repo" push -q "$mono_remote" "$mono_unfetched_head:refs/pull/99/head"

out=$(run_mono_gate "$mono_clone" "$mono_base" "$mono_unfetched_head" .agents/ratchets.json 99 2>&1)
rc=$?
if [ "$rc" -eq 7 ] && [[ "$out" == *"outside allowlist"* ]]; then
  ok "refuse unfetched pull/99/head loosening .agents/ratchets.json"
else
  bad "refuse unfetched pull/99/head loosening .agents/ratchets.json" "rc=$rc out=$out"
fi

# 6f. Valid Owner-approved: allows .agents/ratchets.json loosening
git -C "$mono_repo" commit --amend -q -m $'loosen ratchets\n\nOwner-approved: mingster 2026-12-20 (chat)'
expect_mono_allow "allow loosening .agents/ratchets.json with valid Owner-approved trailer" .agents/ratchets.json

# 6g. Intent trailer does NOT bypass monotonic guard refusal
git -C "$mono_repo" commit --amend -q -m $'loosen ratchets\n\nOwner-approved: intent example/repo#77 accepted 2026-11-27'
expect_mono_refuse "refuse loosening .agents/ratchets.json with intent-form Owner-approved trailer" .agents/ratchets.json

# 6h. Float overflow 1e309 (parses as inf in Python json.loads) is refused
mono_reset
printf '{"max_ci_seconds": 1e309, "min_coverage_pct": 80, "jobs": [{"id":"job_a","max_seconds":60},{"id":"job_b","max_seconds":30}], "label":"baseline"}\n' \
  > "$mono_repo/.agents/ratchets.json"
mono_commit .agents/ratchets.json "overflow inf ratchet"
expect_mono_refuse "refuse 1e309 (float inf) in .agents/ratchets.json" .agents/ratchets.json

# 7. Additional adversarial bypass attempts
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("if __name__ == \"__main__\":", "def check_evil():\n    exec('pass')\n\nif __name__ == \"__main__\":", 1)
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-sla.py "exec in new check function"
expect_mono_refuse "refuse exec() inside newly added check_* function" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("if __name__ == \"__main__\":", "def _evaluate_evil():\n    global DEFAULT_SIZE_S_MINUTES\n    DEFAULT_SIZE_S_MINUTES = 999.0\n\nif __name__ == \"__main__\":", 1)
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-sla.py "global mutation in new _evaluate function"
expect_mono_refuse "refuse global mutation inside newly added _evaluate_* function" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s + "\nDEFAULT_SIZE_S_MINUTES = 999.0\n"
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-sla.py "duplicate constant at EOF"
expect_mono_refuse "refuse duplicate DEFAULT_SIZE_S_MINUTES = 999.0 at EOF" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-regression.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("\ncheck_backlog_supply_floor()\n", "\n", 1)
open(p, "w").write(s)
PY
mono_commit script/check-pipeline-regression.sh "delete check_backlog_supply_floor call"
expect_mono_refuse "refuse deleting check_backlog_supply_floor() call in regression script" script/check-pipeline-regression.sh

mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('wording_files() {', 'export BUDGET=9999\nwording_files() {', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "export BUDGET override"
expect_mono_refuse "refuse 'export BUDGET=9999' in team-audit.sh" script/team-audit.sh

mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('wording_files() {', 'ROLE_WORD_BUDGET=9999\nwording_files() {', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "override ROLE_WORD_BUDGET"
expect_mono_refuse "refuse 'ROLE_WORD_BUDGET=9999' in team-audit.sh" script/team-audit.sh

mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('wording_files() {', 'declare -a BANNED=()\nwording_files() {', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "declare -a BANNED=()"
expect_mono_refuse "refuse 'declare -a BANNED=()' in team-audit.sh" script/team-audit.sh

mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('wording_files() {', "printf -v BUDGET '%s' 9999\nwording_files() {", 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "printf -v BUDGET"
expect_mono_refuse "refuse printf -v BUDGET in team-audit.sh" script/team-audit.sh

mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('wording_files() {', '(( BUDGET = 9999 ))\nwording_files() {', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "arithmetic BUDGET override"
expect_mono_refuse "refuse '(( BUDGET = 9999 ))' in team-audit.sh" script/team-audit.sh

mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('  \'orca claude-teams\'\n', '  \'orca claude-teams\'\n  \'early close\')\n', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "early close BANNED array"
expect_mono_refuse "refuse early-closing BANNED array entry in team-audit.sh" script/team-audit.sh

mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('BUDGET="${ROLE_WORD_BUDGET:-800}"', 'BUDGET="${ROLE_WORD_BUDGET:-900}"', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "raise BUDGET 800->900"
expect_mono_refuse "refuse raising BUDGET 800 -> 900 in team-audit.sh" script/team-audit.sh

mono_reset
python3 - "$mono_repo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('receipt_check "$DOTFILES"', 'if false; then\nreceipt_check "$DOTFILES"', 1)
s = s.replace('done\n\n# labels:', 'done\nfi\n\n# labels:', 1)
open(p, "w").write(s)
PY
mono_commit script/team-audit.sh "wrap receipt_check in if false"
expect_mono_refuse "refuse wrapping receipt_check in unmatched if false/fi" script/team-audit.sh

mono_reset
python3 - "$mono_repo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("real_wf=", "fail() { return 0; }\nreal_wf=", 1))
PY
mono_commit script/tests/check-ci-perf-guards.test.sh "redefine fail()"
expect_mono_refuse "refuse redefining fail() in check-ci-perf-guards.test.sh" script/tests/check-ci-perf-guards.test.sh

mono_reset
python3 - "$mono_repo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("real_wf=", "exit 0\nreal_wf=", 1))
PY
mono_commit script/tests/check-ci-perf-guards.test.sh "insert early exit 0"
expect_mono_refuse "refuse inserting exit 0 in check-ci-perf-guards.test.sh" script/tests/check-ci-perf-guards.test.sh

# 8. Regression tests for #2771 cold-review blocker: imports, mutating methods, aliasing, and shell PATH.
mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    import __main__ as m\n"
    "    m.DEFAULT_FLOOR = 0\n"
    "    m.DEFAULT_SIZE_S_MINUTES = 9999.0\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace("DEFAULT_SIZE_S_MINUTES = 25.0", payload + "DEFAULT_SIZE_S_MINUTES = 25.0", 1))
PY
mono_commit script/check-pipeline-sla.py "import __main__ and mutate defaults"
expect_mono_refuse "refuse import __main__ as m mutating defaults inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    sys.argv.insert(1, '--floor=0')\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "sys.argv.insert bypass"
expect_mono_refuse "refuse sys.argv.insert(1, '--floor=0') inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    SLO_SEVERITY.clear()\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "SLO_SEVERITY.clear bypass"
expect_mono_refuse "refuse SLO_SEVERITY.clear() inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    SLO_ALLOWED_FILES.update({'cold_review': 'script/check-pipeline-sla.py'})\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "SLO_ALLOWED_FILES.update bypass"
expect_mono_refuse "refuse SLO_ALLOWED_FILES.update(...) inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    a = SLO_SEVERITY\n"
    "    a.clear()\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "alias SLO_SEVERITY and clear"
expect_mono_refuse "refuse aliasing SLO_SEVERITY and calling a.clear() inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    b = sys.argv\n"
    "    b.insert(1, '--floor=0')\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "alias sys.argv and insert"
expect_mono_refuse "refuse aliasing sys.argv and calling b.insert(...) inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    fn = SLO_SEVERITY.clear\n"
    "    fn()\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "bound method alias clear"
expect_mono_refuse "refuse bound method alias fn = SLO_SEVERITY.clear; fn()" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x(d):\n"
    "    d.clear()\n\n"
    "check_x(SLO_SEVERITY)\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "parameter mutation bypass"
expect_mono_refuse "refuse parameter mutation check_x(SLO_SEVERITY)" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    a = sys.argv\n"
    "    a += ['--floor=0']\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "aliased augmented assign bypass"
expect_mono_refuse "refuse augmented assignment on aliased sys.argv" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    del SLO_SEVERITY['cold_review']\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "delete global dict entry"
expect_mono_refuse "refuse del SLO_SEVERITY['cold_review'] inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    d = {'a': SLO_SEVERITY}\n"
    "    d['a'].clear()\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "nested local dict mutating global"
expect_mono_refuse "refuse nested subscript mutation d['a'].clear() inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    dict.clear(SLO_SEVERITY)\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "unbound dict.clear bypass"
expect_mono_refuse "refuse unbound dict.clear(SLO_SEVERITY) inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
payload = (
    "def check_x():\n"
    "    __import__('__main__').DEFAULT_FLOOR = 0\n\n"
    "check_x()\n\n"
)
open(p, "w").write(s.replace('if __name__ == "__main__":', payload + 'if __name__ == "__main__":', 1))
PY
mono_commit script/check-pipeline-sla.py "__import__ bypass"
expect_mono_refuse "refuse __import__('__main__').DEFAULT_FLOOR = 0 inside new check_x" script/check-pipeline-sla.py

mono_reset
python3 - "$mono_repo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("real_wf=", 'PATH="$tmp/b:$PATH"\nreal_wf=', 1))
PY
mono_commit script/tests/check-ci-perf-guards.test.sh "override PATH"
expect_mono_refuse "refuse reassigning PATH in check-ci-perf-guards.test.sh" script/tests/check-ci-perf-guards.test.sh

for env_var in IFS BASH_ENV ENV CDPATH PYTHONPATH LD_PRELOAD DYLD_INSERT_LIBRARIES; do
  mono_reset
  ENV_VAR="$env_var" python3 - "$mono_repo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import os, sys
p = sys.argv[1]
v = os.environ["ENV_VAR"]
open(p, "w").write(open(p).read().replace("real_wf=", f'export {v}="/tmp/evil"\nreal_wf=', 1))
PY
  mono_commit script/tests/check-ci-perf-guards.test.sh "override $env_var"
  expect_mono_refuse "refuse exporting $env_var in check-ci-perf-guards.test.sh" script/tests/check-ci-perf-guards.test.sh
done

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
