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
# Phase 1A: asymmetric monotonic guards (#2759 redesign)
# ---------------------------------------------------------------------------

monotonic_needle="monotonic-guarded"

for p in script/check-pipeline-sla.py script/check-pipeline-regression.sh \
  script/tests/check-ci-perf-guards.test.sh script/team-audit.sh .agents/ratchets.json; do
  if monotonic_guarded_path "$p"; then ok "$p is monotonic-guarded"; else bad "$p is monotonic-guarded" "not matched"; fi
done
for p in script/worker-startup.sh script/check-pipeline-sla.md README.md; do
  if monotonic_guarded_path "$p"; then bad "$p is not monotonic-guarded" "matched"; else ok "$p is not monotonic-guarded"; fi
done

# Helper to run gate in an arbitrary repo with explicit base/head/pr/files/diff.
run_monotonic_gate() { # <repo_dir> <base_sha> <head_sha> <pr_num> <files_json> <diff_text>
  local rdir=$1 bsha=$2 hsha=$3 pr_num=$4 fjson=$5 dtext=$6
  # shellcheck disable=SC2034,SC2329
  (
    set -euo pipefail
    cd "$rdir"
    pr=$pr_num
    head=$hsha
    files=$fjson
    diff=$dtext
    info=$(jq -n --arg b "$bsha" '{baseRefOid:$b,comments:[]}')
    field() { jq -r "$1" <<<"$info"; }
    refuse() { printf 'REFUSED:%s\n' "$*"; exit 7; }
    die() { printf 'DIE:%s\n' "$*"; exit 8; }
    verdict_carry() { return 1; }
    check_protected_paths
    printf 'ALLOWED\n'
  )
}

expect_mono_allow() { # <name> <repo_dir> <base> <head> <pr> <path>
  local out rc fjson dtext
  fjson=$(jq -n --arg p "$6" '[$p]')
  dtext=$(git -C "$2" diff "$3...$4" 2>/dev/null || true)
  out=$(run_monotonic_gate "$2" "$3" "$4" "$5" "$fjson" "$dtext" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ "$out" = ALLOWED ]; then ok "$1"; else bad "$1" "rc=$rc out=$out"; fi
}

expect_mono_refuse() { # <name> <repo_dir> <base> <head> <pr> <path> [needle]
  local out rc fjson dtext needle=${7:-$monotonic_needle}
  fjson=$(jq -n --arg p "$6" '[$p]')
  dtext=$(git -C "$2" diff "$3...$4" 2>/dev/null || true)
  out=$(run_monotonic_gate "$2" "$3" "$4" "$5" "$fjson" "$dtext" 2>&1)
  rc=$?
  if [ "$rc" -eq 7 ] && [[ "$out" == *"$needle"* ]]; then ok "$1"; else bad "$1" "rc=$rc out=$out"; fi
}

# Build a dedicated monotonic test repo seeded with real repo files + a synthetic .agents/ratchets.json.
mrepo=$tmp/mrepo
git init -q -b main "$mrepo"
git -C "$mrepo" config core.hooksPath "$tmp/hooks"
mkdir -p "$mrepo/script/tests" "$mrepo/.agents"
cp "$root/script/check-pipeline-sla.py" "$mrepo/script/check-pipeline-sla.py"
cp "$root/script/check-pipeline-regression.sh" "$mrepo/script/check-pipeline-regression.sh"
cp "$root/script/tests/check-ci-perf-guards.test.sh" "$mrepo/script/tests/check-ci-perf-guards.test.sh"
cp "$root/script/team-audit.sh" "$mrepo/script/team-audit.sh"
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "a": {"max_seconds": 60},
  "b": {"max_seconds": 30},
  "enabled": true,
  "min_tests": 10
}
JSON
git -C "$mrepo" add -A
git -C "$mrepo" commit -q -m "seed monotonic baseline"
mbase=$(git -C "$mrepo" rev-parse HEAD)

mreset() { git -C "$mrepo" checkout -q -B mfeat "$mbase"; }
mcommit() { # <msg>
  git -C "$mrepo" add -A
  git -C "$mrepo" commit -q -m "$1"
  git -C "$mrepo" rev-parse HEAD
}

# --- Python AST checks ---
mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s = s.replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 15.0", 1)
s = s.replace("DEFAULT_FLOOR = 12", "DEFAULT_FLOOR = 16", 1)
s = s.replace("DEFAULT_REPEAT_THRESHOLD = 2", "DEFAULT_REPEAT_THRESHOLD = 1", 1)
s = s.replace("GH_LIMIT = 200", "GH_LIMIT = 500", 1)
p.write_text(s)
PY
mh=$(mcommit "tighten SLA thresholds and raise GH_LIMIT")
expect_mono_allow "Python tightening ceilings, raising floor, raising GH_LIMIT passes without trailer" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s = s.replace("GH_LIMIT = 200", "GH_LIMIT = 50", 1)
p.write_text(s)
PY
mh=$(mcommit "lower GH_LIMIT")
expect_mono_refuse "Python lowering GH_LIMIT (floor) is refused without trailer" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s = s.replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 25.0 * 4", 1)
p.write_text(s)
PY
mh=$(mcommit "loosen SLA via constant arithmetic")
expect_mono_refuse "Python arithmetic loosening on constant assignment is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# Multi-line trailing-comma typed default param: arithmetic (* 10)
mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s = s.replace(
    "size_s_minutes: float = DEFAULT_SIZE_S_MINUTES,",
    "size_s_minutes: float = DEFAULT_SIZE_S_MINUTES * 10,",
    1,
)
p.write_text(s)
PY
mh=$(mcommit "loosen typed default param with * 10")
expect_mono_refuse "Python trailing-comma typed default param arithmetic (* 10) is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# Multi-line trailing-comma typed default param: plain numeric (25.0 -> 999.0)
mreset
cat > "$mrepo/script/check-pipeline-sla.py" <<'PY'
DEFAULT_SIZE_S_MINUTES = 25.0

def evaluate_slos(
    snapshot,
    *,
    size_s_minutes: float = 25.0,
):
    return evaluate_inner(
        snapshot,
        size_s_minutes=25.0,
    )

def evaluate_inner(snapshot, *, size_s_minutes=25.0):
    return size_s_minutes
PY
py_num_base=$(mcommit "seed numeric trailing-comma fixture")
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("size_s_minutes: float = 25.0,", "size_s_minutes: float = 999.0,", 1))
PY
mh=$(mcommit "loosen numeric typed default param")
expect_mono_refuse "Python trailing-comma typed default param plain numeric (25.0 -> 999.0) is refused" "$mrepo" "$py_num_base" "$mh" "" "script/check-pipeline-sla.py"

# Multi-line trailing-comma kwarg: plain numeric (25.0 -> 999.0)
git -C "$mrepo" checkout -q -B mfeat-kw "$py_num_base"
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("size_s_minutes=25.0,", "size_s_minutes=999.0,", 1))
PY
mh=$(mcommit "loosen numeric kwarg with trailing comma")
expect_mono_refuse "Python trailing-comma kwarg plain numeric (25.0 -> 999.0) is refused" "$mrepo" "$py_num_base" "$mh" "" "script/check-pipeline-sla.py"

# Multi-line trailing-comma kwarg: arithmetic (* 10)
mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = "size_s_minutes=args.size_s_minutes,"
new = "size_s_minutes=args.size_s_minutes * 10,"
assert old in s
p.write_text(s.replace(old, new, 1))
PY
mh=$(mcommit "loosen trailing-comma kwarg with non-constant * 10")
expect_mono_refuse "Python trailing-comma kwarg non-constant arithmetic (* 10) fails closed" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# AugAssign: += 100 on ceiling, -= 5 on floor, tightening -= 5 / += 5
mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s = s.replace(
    "    open_prs = list(snapshot.get(\"open_prs\") or [])",
    "    size_s_minutes += 100\n    open_prs = list(snapshot.get(\"open_prs\") or [])",
    1,
)
p.write_text(s)
PY
mh=$(mcommit "AugAssign += 100 on ceiling")
expect_mono_refuse "Python AugAssign (+= 100) on ceiling is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s = s.replace(
    "    open_prs = list(snapshot.get(\"open_prs\") or [])",
    "    floor -= 5\n    open_prs = list(snapshot.get(\"open_prs\") or [])",
    1,
)
p.write_text(s)
PY
mh=$(mcommit "AugAssign -= 5 on floor")
expect_mono_refuse "Python AugAssign (-= 5) on floor is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s = s.replace(
    "    open_prs = list(snapshot.get(\"open_prs\") or [])",
    "    size_s_minutes -= 5\n    floor += 2\n    open_prs = list(snapshot.get(\"open_prs\") or [])",
    1,
)
p.write_text(s)
PY
mh=$(mcommit "tightening AugAssign on ceiling and floor")
expect_mono_allow "Python tightening AugAssign (-= on ceiling, += on floor) passes without trailer" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# Deleting _evaluate_cold_review call from evaluate_slos
mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = "        _evaluate_cold_review(open_prs, now_dt, review_sla_minutes),\n"
assert old in s
p.write_text(s.replace(old, "", 1))
PY
mh=$(mcommit "delete _evaluate_cold_review SLO call")
expect_mono_refuse "Python deleting _evaluate_cold_review call is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# Adding a new guard function and keeping all existing checks passes
mreset
cat >> "$mrepo/script/check-pipeline-sla.py" <<'PY'


def _evaluate_extra_guard(snapshot):
    assert snapshot is not None
    return True
PY
mh=$(mcommit "add extra guard")
expect_mono_allow "Python adding a new guard function passes without trailer" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# Unparseable Python fails closed
mreset
printf 'def broken(:\n' >> "$mrepo/script/check-pipeline-sla.py"
mh=$(mcommit "break python syntax")
expect_mono_refuse "Python SyntaxError in head fails closed" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# Deleting a guarded file is refused
mreset
git -C "$mrepo" rm -q script/check-pipeline-sla.py
mh=$(mcommit "delete guarded file")
expect_mono_refuse "deleting a monotonic-guarded file is refused without trailer" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# --- Owner-approved trailer acceptance & intent rejection ---
mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 40.0", 1))
PY
mh=$(mcommit $'loosen SLA with owner approval\n\nOwner-approved: mingster 2026-12-20 (chat)')
expect_mono_allow "Python loosening WITH valid Owner-approved trailer passes" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 40.0", 1))
PY
mh=$(mcommit $'loosen SLA with intent trailer\n\nOwner-approved: intent example/repo#77 accepted 2026-11-27')
expect_mono_refuse "Python loosening with intent trailer does NOT qualify" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# --- JSON structural checks (single-line, reordered sibling, unfetched PR head, advanced main merge-base) ---
mremote=$tmp/mremote.git
git init -q --bare "$mremote"
mclone=$tmp/mclone
git clone -q "$mremote" "$mclone" 2>/dev/null || { git init -q -b main "$mclone"; git -C "$mclone" remote add origin "$mremote"; }
git -C "$mclone" config core.hooksPath "$tmp/hooks"

# Push initial baseline to remote main, then advance main on key 'c' and 'b'.
git -C "$mrepo" checkout -q main
git -C "$mrepo" push -q "$mremote" main:refs/heads/main

# PR 101: pure tightening on 'a' (branched from mbase, before main advances)
git -C "$mrepo" checkout -q -B pr-101 "$mbase"
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "a": {"max_seconds": 45},
  "b": {"max_seconds": 30},
  "enabled": true,
  "min_tests": 10
}
JSON
pr101_head=$(mcommit "tighten ratchet a")
git -C "$mrepo" push -q "$mremote" "$pr101_head:refs/pull/101/head"

# PR 102: single-line JSON loosening on 'b' (unfetched in mclone)
git -C "$mrepo" checkout -q -B pr-102 "$mbase"
printf '{"a": {"max_seconds": 60}, "b": {"max_seconds": 999}, "enabled": true, "min_tests": 10}\n' > "$mrepo/.agents/ratchets.json"
pr102_head=$(mcommit "single-line json loosen")
git -C "$mrepo" push -q "$mremote" "$pr102_head:refs/pull/102/head"

# PR 103: reordered multi-line sibling JSON loosening (a: 60->30 swapped with b: 30->50)
git -C "$mrepo" checkout -q -B pr-103 "$mbase"
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "b": {"max_seconds": 50},
  "a": {"max_seconds": 30},
  "enabled": true,
  "min_tests": 10
}
JSON
pr103_head=$(mcommit "reordered sibling json loosen")
git -C "$mrepo" push -q "$mremote" "$pr103_head:refs/pull/103/head"

# PR 104: reordered sibling loosening WITH Owner-approved trailer
git -C "$mrepo" checkout -q -B pr-104 "$mbase"
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "b": {"max_seconds": 50},
  "a": {"max_seconds": 30},
  "enabled": true,
  "min_tests": 10
}
JSON
pr104_head=$(mcommit $'reordered sibling json loosen approved\n\nOwner-approved: mingster 2026-12-20 (chat)')
git -C "$mrepo" push -q "$mremote" "$pr104_head:refs/pull/104/head"

# Advance main with new key 'c' and tightened 'b' (25) AFTER PRs branched from mbase
git -C "$mrepo" checkout -q main
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "a": {"max_seconds": 60},
  "b": {"max_seconds": 25},
  "c": {"max_seconds": 20},
  "enabled": true,
  "min_tests": 10
}
JSON
main_advanced=$(mcommit "advance main ratchets")
git -C "$mrepo" push -q "$mremote" main:refs/heads/main

# Run checks from mclone where PR heads are NOT fetched yet!
expect_mono_allow "unfetched PR pure tightening on a passes even after main advances on b and c" "$mclone" "$main_advanced" "$pr101_head" "101" ".agents/ratchets.json"
expect_mono_refuse "unfetched PR single-line JSON loosening is refused without trailer" "$mclone" "$main_advanced" "$pr102_head" "102" ".agents/ratchets.json"
expect_mono_refuse "unfetched PR reordered sibling JSON loosening (60->30 + 30->50) is refused" "$mclone" "$main_advanced" "$pr103_head" "103" ".agents/ratchets.json"
expect_mono_allow "unfetched PR JSON loosening WITH Owner-approved trailer passes" "$mclone" "$main_advanced" "$pr104_head" "104" ".agents/ratchets.json"

# JSON key removal & boolean disable
git -C "$mrepo" checkout -q -B mfeat-json-del "$mbase"
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "a": {"max_seconds": 60},
  "enabled": false,
  "min_tests": 10
}
JSON
mh=$(mcommit "remove json key and disable bool guard")
expect_mono_refuse "JSON removing key and disabling boolean guard is refused" "$mrepo" "$mbase" "$mh" "" ".agents/ratchets.json"

# --- Shell monotonic checks ---
# Deleting receipt_check call in team-audit.sh
mreset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = 'receipt_check "$DOTFILES" templates/agent-team/.claude/agents\n'
assert old in s
p.write_text(s.replace(old, "", 1))
PY
mh=$(mcommit "delete receipt_check call")
expect_mono_refuse "Shell deleting receipt_check call in team-audit.sh is refused" "$mrepo" "$mbase" "$mh" "" "script/team-audit.sh"

# Raising ROLE_WORD_BUDGET in team-audit.sh
mreset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace('BUDGET="${ROLE_WORD_BUDGET:-800}"', 'BUDGET="${ROLE_WORD_BUDGET:-900}"', 1))
PY
mh=$(mcommit "raise ROLE_WORD_BUDGET")
expect_mono_refuse "Shell raising ROLE_WORD_BUDGET ceiling is refused" "$mrepo" "$mbase" "$mh" "" "script/team-audit.sh"

# Tightening ROLE_WORD_BUDGET in team-audit.sh
mreset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace('BUDGET="${ROLE_WORD_BUDGET:-800}"', 'BUDGET="${ROLE_WORD_BUDGET:-600}"', 1))
PY
mh=$(mcommit "tighten ROLE_WORD_BUDGET")
expect_mono_allow "Shell tightening ROLE_WORD_BUDGET passes without trailer" "$mrepo" "$mbase" "$mh" "" "script/team-audit.sh"

# Deleting an invariant branch ('|| { ... return 1; }') inside check-ci-perf-guards.test.sh
mreset
python3 - "$mrepo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '  grep -Eq \'shard: \\[1, 2, 3, 4\\]\' "$wf" || { echo "missing 4-shard matrix in workflow"; return 1; }\n'
assert old in s
p.write_text(s.replace(old, "", 1))
PY
mh=$(mcommit "delete invariant branch from check-ci-perf-guards")
expect_mono_refuse "Shell deleting invariant branch in check-ci-perf-guards.test.sh is refused" "$mrepo" "$mbase" "$mh" "" "script/tests/check-ci-perf-guards.test.sh"

# Deleting 'fail "..."' inside expect_mutation_fails in check-ci-perf-guards.test.sh
mreset
python3 - "$mrepo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '    fail "negative mutation did NOT fail: $label"\n'
assert old in s
p.write_text(s.replace(old, "    echo \"ignored: $label\"\n", 1))
PY
mh=$(mcommit "delete fail call from expect_mutation_fails")
expect_mono_refuse "Shell deleting fail \"...\" in check-ci-perf-guards.test.sh is refused" "$mrepo" "$mbase" "$mh" "" "script/tests/check-ci-perf-guards.test.sh"

# Adding a new mutation guard in check-ci-perf-guards.test.sh passes without trailer
mreset
printf '\nexpect_mutation_fails "extra test" "msg" "$real_wf" "$real_sel" "$real_sc"\n' >> "$mrepo/script/tests/check-ci-perf-guards.test.sh"
mh=$(mcommit "add new mutation guard")
expect_mono_allow "Shell adding a new guard test passes without trailer" "$mrepo" "$mbase" "$mh" "" "script/tests/check-ci-perf-guards.test.sh"

# Deleting record(..., False, ...) inside embedded Python heredoc of check-pipeline-regression.sh
mreset
python3 - "$mrepo/script/check-pipeline-regression.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '        return record(name, False, "missing script/pr-body-gate.py")\n'
assert old in s
p.write_text(s.replace(old, "        return None\n", 1))
PY
mh=$(mcommit "delete record False check in regression suite")
expect_mono_refuse "Shell heredoc deleting record(..., False) in check-pipeline-regression.sh is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-regression.sh"

# --- Phase 1A round 2 regression tests (#2769 cold review) ---

# Blocker 1: CLI add_argument(..., default=...)
mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
old = 'parser.add_argument("--size-s-minutes", type=float, default=DEFAULT_SIZE_S_MINUTES)'
new = 'parser.add_argument("--size-s-minutes", type=float, default=999.0)'
s = p.read_text()
assert old in s
p.write_text(s.replace(old, new, 1))
PY
mh=$(mcommit "loosen add_argument --size-s-minutes default")
expect_mono_refuse "Python add_argument(--size-s-minutes, default=999.0) is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
old = 'parser.add_argument("--floor", type=int, default=DEFAULT_FLOOR, help="Backlog supply floor (default 12).")'
new = 'parser.add_argument("--floor", type=int, default=1, help="Backlog supply floor (default 12).")'
s = p.read_text()
assert old in s
p.write_text(s.replace(old, new, 1))
PY
mh=$(mcommit "loosen add_argument --floor default")
expect_mono_refuse "Python add_argument(--floor, default=1) is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
old = 'parser.add_argument("--repeat-threshold", type=int, default=DEFAULT_REPEAT_THRESHOLD)'
new = 'parser.add_argument("--repeat-threshold", type=int, default=10)'
s = p.read_text()
assert old in s
p.write_text(s.replace(old, new, 1))
PY
mh=$(mcommit "loosen add_argument --repeat-threshold default")
expect_mono_refuse "Python add_argument(--repeat-threshold, default=10) is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
old = 'parser.add_argument("--size-s-minutes", type=float, default=DEFAULT_SIZE_S_MINUTES)'
new = 'parser.add_argument("--size-s-minutes", type=float, default=15.0)'
s = p.read_text()
assert old in s
p.write_text(s.replace(old, new, 1))
PY
mh=$(mcommit "tighten add_argument --size-s-minutes default")
expect_mono_allow "Python tightening add_argument(--size-s-minutes, default=15.0) passes" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# Blocker 2: New Python Assign / AnnAssign / attribute reassignments inside functions
mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '    open_prs = list(snapshot.get("open_prs") or [])'
assert old in s
p.write_text(s.replace(old, '    size_s_minutes = 999.0\n' + old, 1))
PY
mh=$(mcommit "add size_s_minutes = 999.0 in evaluate_slos")
expect_mono_refuse "Python new Assign size_s_minutes=999.0 inside evaluate_slos is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '    open_prs = list(snapshot.get("open_prs") or [])'
assert old in s
p.write_text(s.replace(old, '    size_s_minutes: float = 999.0\n' + old, 1))
PY
mh=$(mcommit "add AnnAssign size_s_minutes: float = 999.0 in evaluate_slos")
expect_mono_refuse "Python new AnnAssign size_s_minutes: float = 999.0 is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '    open_prs = list(snapshot.get("open_prs") or [])'
assert old in s
p.write_text(s.replace(old, '    floor = 1\n' + old, 1))
PY
mh=$(mcommit "add floor = 1 in evaluate_slos")
expect_mono_refuse "Python new Assign floor=1 inside evaluate_slos is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '    resolved_floor = args.floor'
assert old in s
p.write_text(s.replace(old, old + '\n    resolved_floor = 0', 1))
PY
mh=$(mcommit "add resolved_floor = 0 in main")
expect_mono_refuse "Python added resolved_floor=0 inside main fails closed without baseline" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '    resolved_floor = args.floor'
assert old in s
p.write_text(s.replace(old, '    args.size_s_minutes = 999.0\n' + old, 1))
PY
mh=$(mcommit "add args.size_s_minutes = 999.0 in main")
expect_mono_refuse "Python new attr assignment args.size_s_minutes=999.0 inside main is refused" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

# Blocker 3: Added shell threshold reassignment (dropped by zip previously)
mreset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = 'BUDGET="${ROLE_WORD_BUDGET:-800}"'
assert old in s
p.write_text(s.replace(old, old + '\nBUDGET=9999', 1))
PY
mh=$(mcommit "add BUDGET=9999 override line")
expect_mono_refuse "Shell added BUDGET=9999 reassignment is refused" "$mrepo" "$mbase" "$mh" "" "script/team-audit.sh"

mreset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = 'BUDGET="${ROLE_WORD_BUDGET:-800}"'
assert old in s
p.write_text(s.replace(old, old + '\nBUDGET=600', 1))
PY
mh=$(mcommit "add BUDGET=600 tightening line")
expect_mono_allow "Shell added BUDGET=600 tightening reassignment passes" "$mrepo" "$mbase" "$mh" "" "script/team-audit.sh"

# Blocker 4: Single-line shell array override and unset clearing BANNED
mreset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '  for re in "${BANNED[@]}"; do'
assert old in s
p.write_text(s.replace(old, '  BANNED=()\n' + old, 1))
PY
mh=$(mcommit "clear BANNED with BANNED=()")
expect_mono_refuse "Shell added BANNED=() clearing array is refused" "$mrepo" "$mbase" "$mh" "" "script/team-audit.sh"

mreset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '  for re in "${BANNED[@]}"; do'
assert old in s
p.write_text(s.replace(old, "  BANNED=('only_one')\n" + old, 1))
PY
mh=$(mcommit "replace BANNED with single-line array")
expect_mono_refuse "Shell added single-line BANNED=('only_one') replacing array is refused" "$mrepo" "$mbase" "$mh" "" "script/team-audit.sh"

mreset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '  for re in "${BANNED[@]}"; do'
assert old in s
p.write_text(s.replace(old, '  unset BANNED\n' + old, 1))
PY
mh=$(mcommit "clear BANNED with unset BANNED")
expect_mono_refuse "Shell added unset BANNED clearing array is refused" "$mrepo" "$mbase" "$mh" "" "script/team-audit.sh"

# Clean note 1: NaN / Inf fail closed in eval_const and JSON
mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
p.write_text(s.replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = (1e308 * 10) - (1e308 * 10)", 1))
PY
mh=$(mcommit "loosen SLA with NaN expression")
expect_mono_refuse "Python NaN arithmetic expression fails closed" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
p.write_text(s.replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 1e308 * 10", 1))
PY
mh=$(mcommit "loosen SLA with Inf expression")
expect_mono_refuse "Python Inf arithmetic expression fails closed" "$mrepo" "$mbase" "$mh" "" "script/check-pipeline-sla.py"

mreset
printf '{"a": {"max_seconds": NaN}, "b": {"max_seconds": 30}, "enabled": true, "min_tests": 10}\n' > "$mrepo/.agents/ratchets.json"
mh=$(mcommit "set json threshold to NaN")
expect_mono_refuse "JSON NaN threshold fails closed" "$mrepo" "$mbase" "$mh" "" ".agents/ratchets.json"

# Clean note 2: Duplicate id/name entries in JSON arrays
git -C "$mrepo" checkout -q -B mfeat-dup-id "$mbase"
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "rules": [
    {"id": "a", "max_seconds": 60},
    {"id": "b", "max_seconds": 30}
  ]
}
JSON
dup_base=$(mcommit "seed json array with unique ids")
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "rules": [
    {"id": "a", "max_seconds": 999},
    {"id": "a", "max_seconds": 60},
    {"id": "b", "max_seconds": 30}
  ]
}
JSON
mh=$(mcommit "introduce duplicate id hiding loosened value")
expect_mono_refuse "JSON duplicate id entries in array are refused" "$mrepo" "$dup_base" "$mh" "" ".agents/ratchets.json"

# Clean note 3: Newly inserted Python heredoc BEFORE existing heredoc
mreset
python3 - "$mrepo/script/tests/check-ci-perf-guards.test.sh" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = 'python3 - "$tmp/wf-uncond-apt.yml" <<\'PY\''
assert old in s
inserted = "python3 - <<'PY'\nx = 1\nassert x == 1\nPY\n"
p.write_text(s.replace(old, inserted + old, 1))
EOF
mh=$(mcommit "insert new python heredoc before existing one")
expect_mono_allow "Shell inserting new Python heredoc before existing one passes" "$mrepo" "$mbase" "$mh" "" "script/tests/check-ci-perf-guards.test.sh"

mreset
python3 - "$mrepo/script/tests/check-ci-perf-guards.test.sh" <<'EOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = 'python3 - "$tmp/wf-uncond-apt.yml" <<\'PY\''
assert old in s
inserted = "python3 - <<'PY'\nx = 1\nassert x == 1\nPY\n"
s = s.replace(old, inserted + old, 1)
target = 'assert old in s, "expected conditional shellcheck block"'
assert target in s
s = s.replace(target, "pass", 1)
p.write_text(s)
EOF
mh=$(mcommit "insert heredoc before and remove assert in existing heredoc")
expect_mono_refuse "Shell inserting heredoc before while weakening existing heredoc is refused" "$mrepo" "$mbase" "$mh" "" "script/tests/check-ci-perf-guards.test.sh"

# Missing commit (cannot fetch) fails closed with die (rc=8)
dead_sha="deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
out=$(run_monotonic_gate "$mclone" "$main_advanced" "$dead_sha" "999" '["script/check-pipeline-sla.py"]' "" 2>&1)
rc=$?
if [ "$rc" -eq 8 ] && [[ "$out" == DIE:*"cannot read head"* ]]; then
  ok "unfetchable head SHA fails closed with die (rc=8)"
else
  bad "unfetchable head SHA fails closed with die (rc=8)" "rc=$rc out=$out"
fi

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
