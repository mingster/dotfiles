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

# Spec acceptance via sibling intent trailer (#3336).
printf '{"state":"MERGED","files":[{"path":"docs/intent/2026-11-27-example/intent.md","changeType":"DELETED"}]}\n' > "$tmp/gh/pr-79.json"
spec_path="docs/intent/2026-11-27-example/spec.md"
spec_diff=$(printf '%s\n' "+++ b/$spec_path" '+Status: Proposed 2026-11-27 · Accepted 2026-11-27 (inherits intent)')
sibling_intent_path="docs/intent/2026-11-27-example/intent.md"
sibling_intent_diff=$(printf '%s\n' "+++ b/$sibling_intent_path" '+Status: Proposed 2026-11-26 · Accepted 2026-11-27')
other_spec_path="docs/intent/2026-11-27-other/spec.md"
other_spec_diff=$(printf '%s\n' "+++ b/$other_spec_path" '+Status: Accepted 2026-11-27 (inherits intent)')
root_spec_path="docs/intent/spec.md"
root_spec_diff=$(printf '%s\n' "+++ b/$root_spec_path" '+Status: Accepted 2026-11-27 (inherits intent)')

reset_branch
intent_msg 77 2026-11-27 > "$tmp/msg"
commit_path "$spec_path"
expect_gh "a spec passes with the intent trailer when cited merged PR added Accepted sibling intent" allow "$(git -C "$repo" rev-parse HEAD)" "$spec_path" "$spec_diff"

reset_branch
printf '%s' "$owner_msg_one" > "$tmp/msg"
commit_path "$spec_path"
expect_gh "a spec still passes with a plain Owner-approved trailer" allow "$(git -C "$repo" rev-parse HEAD)" "$spec_path" "$spec_diff"

reset_branch
intent_msg 77 2026-11-27 > "$tmp/msg"
commit_path "$sibling_intent_path"
expect_gh "the intent trailer on intent.md is still refused" refuse "$(git -C "$repo" rev-parse HEAD)" "$sibling_intent_path" "$sibling_intent_diff" "$intent_needle"

reset_branch
intent_msg 78 2026-11-27 > "$tmp/msg"
commit_path "$spec_path"
expect_gh "a spec is refused when the cited PR is open" refuse "$(git -C "$repo" rev-parse HEAD)" "$spec_path" "$spec_diff" "is not merged"

reset_branch
intent_msg 77 2026-11-28 > "$tmp/msg"
commit_path "$spec_path"
expect_gh "a spec is refused when the accepted date differs" refuse "$(git -C "$repo" rev-parse HEAD)" "$spec_path" "$spec_diff" "is not Accepted 2026-11-28"

reset_branch
intent_msg 77 2026-11-27 > "$tmp/msg"
commit_path "$other_spec_path"
expect_gh "a spec is refused when the cited intent is in another folder" refuse "$(git -C "$repo" rev-parse HEAD)" "$other_spec_path" "$other_spec_diff" "does not add docs/intent/2026-11-27-other/intent.md"

reset_branch
intent_msg 79 2026-11-27 > "$tmp/msg"
commit_path "$spec_path"
expect_gh "a spec is refused when the cited PR deleted the sibling intent" refuse "$(git -C "$repo" rev-parse HEAD)" "$spec_path" "$spec_diff" "does not add docs/intent/2026-11-27-example/intent.md"

reset_branch
printf 'touch spec without trailer\n' > "$tmp/msg"
commit_path "$spec_path"
intent_msg 77 2026-11-27 > "$tmp/msg"
commit_path "$spec_path"
expect_gh "an earlier spec commit without a trailer still refuses the PR" refuse "$(git -C "$repo" rev-parse HEAD)" "$spec_path" "$spec_diff" "$intent_needle"

reset_branch
intent_msg 77 2026-11-27 > "$tmp/msg"
commit_path "$root_spec_path"
expect_gh "a root docs/intent/spec.md without a folder cannot use the intent trailer" refuse "$(git -C "$repo" rev-parse HEAD)" "$root_spec_path" "$root_spec_diff" "$intent_needle"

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

# --- Phase 1A asymmetric monotonic guard tests (#2759) ---
mrepo=$tmp/mrepo
git init -q -b main "$mrepo"
git -C "$mrepo" config core.hooksPath "$tmp/hooks"
mkdir -p "$mrepo/script/tests" "$mrepo/.agents"
cp "$root/script/check-pipeline-sla.py" "$mrepo/script/check-pipeline-sla.py"
cp "$root/script/check-pipeline-regression.sh" "$mrepo/script/check-pipeline-regression.sh"
cp "$root/script/team-audit.sh" "$mrepo/script/team-audit.sh"
cp "$root/script/tests/check-ci-perf-guards.test.sh" "$mrepo/script/tests/check-ci-perf-guards.test.sh"
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "version": 1,
  "max_cycle_minutes": 25.0,
  "min_supply_floor": 12,
  "gh_limit": 200,
  "owner_note": "keep",
  "rules": [
    {"id": "alpha", "max_minutes": 60},
    {"id": "beta", "max_minutes": 30}
  ],
  "pairs": [
    {"max_minutes": 60},
    {"max_minutes": 30}
  ]
}
JSON
git -C "$mrepo" add -A
git -C "$mrepo" commit -q -m "monotonic base"
mbase=$(git -C "$mrepo" rev-parse HEAD)

m_reset() {
  git -C "$mrepo" checkout -q -B mfeat "$mbase"
  git -C "$mrepo" clean -fdq
}

m_commit() { # <msg> <path>...
  local msg=$1
  shift
  git -C "$mrepo" add -A -- "$@"
  git -C "$mrepo" commit -q -m "$msg"
}

run_mono_gate() { # <dir> <base_sha> <head_sha> <paths_json>
  local dir=$1 bsha=$2 hsha=$3 pjson=$4
  # shellcheck disable=SC2034,SC2329
  (
    set -euo pipefail
    cd "$dir"
    head=$hsha
    files=$pjson
    diff=""
    info=$(jq -n --arg b "$bsha" '{baseRefOid:$b,comments:[]}')
    field() { jq -r "$1" <<<"$info"; }
    refuse() { printf 'REFUSED:%s\n' "$*"; exit 7; }
    die() { printf 'DIE:%s\n' "$*"; exit 8; }
    verdict_carry() { return 1; }
    check_protected_paths
    printf 'ALLOWED\n'
  ) 2>&1
}

expect_mono_allow() { # <name> <path>
  local out rc pjson
  pjson=$(jq -n --arg p "$2" '[$p]')
  out=$(run_mono_gate "$mrepo" "$mbase" "$(git -C "$mrepo" rev-parse HEAD)" "$pjson")
  rc=$?
  if [ "$rc" -eq 0 ] && [ "$out" = ALLOWED ]; then ok "$1"; else bad "$1" "rc=$rc out=$out"; fi
}

expect_mono_refuse() { # <name> <path>
  local out rc pjson
  pjson=$(jq -n --arg p "$2" '[$p]')
  out=$(run_mono_gate "$mrepo" "$mbase" "$(git -C "$mrepo" rev-parse HEAD)" "$pjson")
  rc=$?
  if [ "$rc" -eq 7 ] && [[ "$out" == REFUSED:*monotonic* ]]; then ok "$1"; else bad "$1" "rc=$rc out=$out"; fi
}

expect_mono_refuse_and_owner_allow() { # <name> <path>
  local out rc pjson
  pjson=$(jq -n --arg p "$2" '[$p]')
  out=$(run_mono_gate "$mrepo" "$mbase" "$(git -C "$mrepo" rev-parse HEAD)" "$pjson")
  rc=$?
  if [ "$rc" -ne 7 ] || [[ "$out" != REFUSED:*monotonic* ]]; then
    bad "$1 (without trailer)" "rc=$rc out=$out"
    return
  fi
  git -C "$mrepo" commit -q --amend -m "owner approved change

Owner-approved: mingster 2026-12-20 (chat)"
  out=$(run_mono_gate "$mrepo" "$mbase" "$(git -C "$mrepo" rev-parse HEAD)" "$pjson")
  rc=$?
  if [ "$rc" -eq 0 ] && [ "$out" = ALLOWED ]; then ok "$1"; else bad "$1 (with Owner-approved)" "rc=$rc out=$out"; fi
}

# ALLOWED without Owner-approved: check-pipeline-sla.py strict numeric literal tightening
m_reset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 20.0", 1)
s = s.replace("DEFAULT_FLOOR = 12", "DEFAULT_FLOOR = 14", 1)
s = s.replace("GH_LIMIT = 200", "GH_LIMIT = 300", 1)
open(p, "w").write(s)
PY
m_commit "tighten sla thresholds" script/check-pipeline-sla.py
expect_mono_allow "tightening DEFAULT_SIZE_S_MINUTES/DEFAULT_FLOOR/GH_LIMIT passes without trailer" script/check-pipeline-sla.py

# ALLOWED without Owner-approved: team-audit.sh BUDGET tightening + pure literal quoted BANNED entry
m_reset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('BUDGET="${ROLE_WORD_BUDGET:-800}"', 'BUDGET="${ROLE_WORD_BUDGET:-700}"', 1)
s = s.replace("  'orca claude-teams'\n", "  'orca claude-teams'\n  'banned legacy helper'\n  \"another banned phrase\"\n", 1)
open(p, "w").write(s)
PY
m_commit "tighten team-audit budget and add banned literal" script/team-audit.sh
expect_mono_allow "tightening BUDGET and adding quoted BANNED entries passes without trailer" script/team-audit.sh

# ALLOWED without Owner-approved: brand-new script/tests/check-new-guards.test.sh (status A)
m_reset
printf '#!/usr/bin/env bash\nexit 0\n' > "$mrepo/script/tests/check-new-guards.test.sh"
chmod +x "$mrepo/script/tests/check-new-guards.test.sh"
m_commit "add new guard test" script/tests/check-new-guards.test.sh
expect_mono_allow "adding brand-new script/tests/check-new-guards.test.sh passes without trailer" script/tests/check-new-guards.test.sh

# REFUSED without Owner-approved: symlink at script/tests/check-link-guards.test.sh
m_reset
ln -s /dev/null "$mrepo/script/tests/check-link-guards.test.sh"
m_commit "add symlink guard" script/tests/check-link-guards.test.sh
expect_mono_refuse "symlink at check-link-guards.test.sh is refused" script/tests/check-link-guards.test.sh

# ALLOWED without Owner-approved: append new expect_mutation_fails block to check-ci-perf-guards.test.sh
m_reset
cat >> "$mrepo/script/tests/check-ci-perf-guards.test.sh" <<'SH'

# Negative mutation 5: drop required shellcheck job.
cp "$real_wf" "$tmp/wf-no-sc-job.yml"
sed -i.bak '/^  shellcheck:$/d' "$tmp/wf-no-sc-job.yml"
expect_mutation_fails "drop shellcheck job" "missing required shellcheck job" "$tmp/wf-no-sc-job.yml" "$real_sel" "$real_sc"
SH
m_commit "append new mutation test" script/tests/check-ci-perf-guards.test.sh
expect_mono_allow "appending expect_mutation_fails block to check-ci-perf-guards.test.sh passes" script/tests/check-ci-perf-guards.test.sh

# ALLOWED without Owner-approved: tighten .agents/ratchets.json + add new key (even when main advanced!)
m_reset
cat > "$mrepo/.agents/ratchets.json" <<'JSON'
{
  "version": 1,
  "max_cycle_minutes": 20.0,
  "min_supply_floor": 14,
  "gh_limit": 250,
  "owner_note": "keep",
  "new_max_review_seconds": 300,
  "rules": [
    {"id": "alpha", "max_minutes": 50},
    {"id": "beta", "max_minutes": 25},
    {"id": "gamma", "max_minutes": 10}
  ],
  "pairs": [
    {"max_minutes": 55},
    {"max_minutes": 25}
  ]
}
JSON
m_commit "tighten ratchets and add key" .agents/ratchets.json
mfeat_head=$(git -C "$mrepo" rev-parse HEAD)
git -C "$mrepo" checkout -q main
python3 - "$mrepo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["main_only_cap"] = 10
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
m_commit "main advances on another ratchet key" .agents/ratchets.json
mbase_adv=$(git -C "$mrepo" rev-parse HEAD)
out=$(run_mono_gate "$mrepo" "$mbase_adv" "$mfeat_head" '[".agents/ratchets.json"]')
rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = ALLOWED ]; then
  ok "tightening .agents/ratchets.json passes when main advanced on another key"
else
  bad "tightening .agents/ratchets.json passes when main advanced on another key" "rc=$rc out=$out"
fi

# REFUSED without Owner-approved (and ALLOWED with valid Owner-approved:): SLA thresholds
m_reset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 30.0", 1))
PY
m_commit "loosen size S sla" script/check-pipeline-sla.py
expect_mono_refuse_and_owner_allow "loosening DEFAULT_SIZE_S_MINUTES is refused without trailer" script/check-pipeline-sla.py

m_reset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("DEFAULT_FLOOR = 12", "DEFAULT_FLOOR = 10", 1))
PY
m_commit "loosen floor" script/check-pipeline-sla.py
expect_mono_refuse "lowering DEFAULT_FLOOR is refused without trailer" script/check-pipeline-sla.py

m_reset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("GH_LIMIT = 200", "GH_LIMIT = 100", 1))
PY
m_commit "lower gh limit" script/check-pipeline-sla.py
expect_mono_refuse "lowering GH_LIMIT (floor) is refused without trailer" script/check-pipeline-sla.py

m_reset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = 25.0 * 10", 1))
PY
m_commit "arithmetic threshold" script/check-pipeline-sla.py
expect_mono_refuse "arithmetic expression on threshold is refused" script/check-pipeline-sla.py

m_reset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("DEFAULT_SIZE_S_MINUTES = 25.0", "DEFAULT_SIZE_S_MINUTES = float('nan')", 1))
PY
m_commit "nan threshold" script/check-pipeline-sla.py
expect_mono_refuse "NaN threshold is refused" script/check-pipeline-sla.py

# REFUSED: ANY new Python function or bypass in check-pipeline-sla.py
for entry in \
  "import __main__::def check_x():\n    import __main__ as m\n    m.DEFAULT_FLOOR = 0\ncheck_x()\n" \
  "getattr sys.argv.insert::def check_x():\n    getattr(getattr(sys, 'argv'), 'insert')(1, '--floor=0')\ncheck_x()\n" \
  "getattr SLO_SEVERITY.clear::def check_x():\n    getattr(SLO_SEVERITY, 'clear')()\ncheck_x()\n" \
  "getattr vars sys.modules::def check_x():\n    getattr(vars(getattr(sys, 'modules')['__main__']), 'update')({'DEFAULT_FLOOR': 0})\ncheck_x()\n" \
  "sys.argv.insert::def check_x():\n    sys.argv.insert(1, '--floor=0')\ncheck_x()\n" \
  "parser.set_defaults::def check_x():\n    parser.set_defaults(floor=0)\ncheck_x()\n"; do
  py_label=${entry%%::*}
  py_bypass=${entry#*::}
  m_reset
  python3 - "$mrepo/script/check-pipeline-sla.py" "$py_bypass" <<'PY'
import sys
p, snippet = sys.argv[1], sys.argv[2].replace("\\n", "\n")
s = open(p).read()
s = s.replace('if __name__ == "__main__":', snippet + '\nif __name__ == "__main__":', 1)
open(p, "w").write(s)
PY
  m_commit "inject python bypass" script/check-pipeline-sla.py
  expect_mono_refuse "python bypass refused: $py_label" script/check-pipeline-sla.py
done

# REFUSED: team-audit.sh shell injections and BANNED tampering
m_reset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace('BUDGET="${ROLE_WORD_BUDGET:-800}"', 'BUDGET="${ROLE_WORD_BUDGET:-700}"; BUDGET=9999', 1))
PY
m_commit "append semicolon budget override" script/team-audit.sh
expect_mono_refuse "semicolon BUDGET=9999 override is refused" script/team-audit.sh

m_reset
python3 - "$mrepo/script/team-audit.sh" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("BANNED=(", "BANNED=()\nBANNED=(", 1))
PY
m_commit "clear banned array" script/team-audit.sh
expect_mono_refuse "BANNED=() reset is refused" script/team-audit.sh

m_reset
printf '\nunset BANNED\n' >> "$mrepo/script/team-audit.sh"
m_commit "unset banned" script/team-audit.sh
expect_mono_refuse "unset BANNED is refused" script/team-audit.sh

for bad_entry in \
  "  '\$(whoami)'" \
  '  "$BAD_VAR"' \
  "  'bad; BUDGET=9999'" \
  '  "`id`"'; do
  m_reset
  python3 - "$mrepo/script/team-audit.sh" "$bad_entry" <<'PY'
import sys
p, entry = sys.argv[1], sys.argv[2]
s = open(p).read()
s = s.replace("  'orca claude-teams'\n", "  'orca claude-teams'\n" + entry + "\n", 1)
open(p, "w").write(s)
PY
  m_commit "bad banned entry" script/team-audit.sh
  expect_mono_refuse "non-literal BANNED entry refused: $bad_entry" script/team-audit.sh
done

# REFUSED: check-ci-perf-guards.test.sh deletions and overwrites
m_reset
python3 - "$mrepo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace(' || { echo "selector failed for review-prompt.txt"; return 1; }', '', 1)
open(p, "w").write(s)
PY
m_commit "delete guard return 1" script/tests/check-ci-perf-guards.test.sh
expect_mono_refuse_and_owner_allow "deleting assertion '|| { ... return 1; }' is refused without trailer" script/tests/check-ci-perf-guards.test.sh

m_reset
python3 - "$mrepo/script/tests/check-ci-perf-guards.test.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('fail() { echo "FAIL: $*" >&2; exit 1; }\n', '', 1)
open(p, "w").write(s)
PY
m_commit "delete fail helper" script/tests/check-ci-perf-guards.test.sh
expect_mono_refuse "deleting fail helper line in check-ci-perf-guards.test.sh is refused" script/tests/check-ci-perf-guards.test.sh

m_reset
printf '\nPATH="/tmp/evil:$PATH"\n' >> "$mrepo/script/tests/check-ci-perf-guards.test.sh"
m_commit "overwrite PATH" script/tests/check-ci-perf-guards.test.sh
expect_mono_refuse "overwriting PATH in check-ci-perf-guards.test.sh is refused" script/tests/check-ci-perf-guards.test.sh

m_reset
printf '\nFOO="a b" PATH="/tmp/evil:$PATH" echo hi\n' >> "$mrepo/script/tests/check-ci-perf-guards.test.sh"
m_commit "prefix env overwrite PATH" script/tests/check-ci-perf-guards.test.sh
expect_mono_refuse "quoted-prefix PATH override in check-ci-perf-guards.test.sh is refused" script/tests/check-ci-perf-guards.test.sh

m_reset
printf '\nverify_ci_perf() { return 0; }\n' >> "$mrepo/script/tests/check-ci-perf-guards.test.sh"
m_commit "overwrite verify_ci_perf" script/tests/check-ci-perf-guards.test.sh
expect_mono_refuse "overwriting verify_ci_perf in check-ci-perf-guards.test.sh is refused" script/tests/check-ci-perf-guards.test.sh

m_reset
printf '\nexit 0\n' >> "$mrepo/script/tests/check-ci-perf-guards.test.sh"
m_commit "append exit 0" script/tests/check-ci-perf-guards.test.sh
expect_mono_refuse "appending exit 0 in check-ci-perf-guards.test.sh is refused" script/tests/check-ci-perf-guards.test.sh

m_reset
printf '\nif false; then\n' >> "$mrepo/script/tests/check-ci-perf-guards.test.sh"
m_commit "unclosed if" script/tests/check-ci-perf-guards.test.sh
expect_mono_refuse "unclosed if block in check-ci-perf-guards.test.sh is refused" script/tests/check-ci-perf-guards.test.sh

# REFUSED: .agents/ratchets.json loosening, removal, single-line, reordered sibling, duplicate keys/IDs, NaN/Inf
m_reset
python3 - "$mrepo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["max_cycle_minutes"] = 30.0
open(p, "w").write(json.dumps(d))
PY
m_commit "single-line loosen ratchet" .agents/ratchets.json
expect_mono_refuse_and_owner_allow "single-line loosening in .agents/ratchets.json is refused without trailer" .agents/ratchets.json

m_reset
python3 - "$mrepo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
del d["owner_note"]
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
m_commit "remove ratchet key" .agents/ratchets.json
expect_mono_refuse "removing pre-existing key in .agents/ratchets.json is refused" .agents/ratchets.json

m_reset
python3 - "$mrepo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["rules"] = [{"id": "beta", "max_minutes": 50}, {"id": "alpha", "max_minutes": 30}]
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
m_commit "reordered sibling loosening by id" .agents/ratchets.json
expect_mono_refuse "reordered sibling loosening (id: 60->30 + 30->50) is refused" .agents/ratchets.json

m_reset
python3 - "$mrepo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["pairs"] = [{"max_minutes": 30}, {"max_minutes": 50}]
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
m_commit "sibling loosening positional" .agents/ratchets.json
expect_mono_refuse "sibling loosening (positional: 60->30 + 30->50) is refused" .agents/ratchets.json

m_reset
printf '{"max_cycle_minutes": 10, "max_cycle_minutes": 99}\n' > "$mrepo/.agents/ratchets.json"
m_commit "duplicate json key" .agents/ratchets.json
expect_mono_refuse "duplicate keys in .agents/ratchets.json are refused" .agents/ratchets.json

m_reset
python3 - "$mrepo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["rules"].append({"id": "alpha", "max_minutes": 10})
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
m_commit "duplicate id in array" .agents/ratchets.json
expect_mono_refuse "duplicate id in .agents/ratchets.json array is refused" .agents/ratchets.json

m_reset
printf '{"max_cycle_minutes": NaN}\n' > "$mrepo/.agents/ratchets.json"
m_commit "nan in ratchets" .agents/ratchets.json
expect_mono_refuse "NaN in .agents/ratchets.json is refused" .agents/ratchets.json

m_reset
printf '{"max_cycle_minutes": 1e309}\n' > "$mrepo/.agents/ratchets.json"
m_commit "overflow float in ratchets" .agents/ratchets.json
expect_mono_refuse "1e309 float overflow in .agents/ratchets.json is refused" .agents/ratchets.json

# REFUSED: intent trailer does not waive monotonic guard violation
m_reset
python3 - "$mrepo/script/check-pipeline-sla.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write(open(p).read().replace("DEFAULT_FLOOR = 12", "DEFAULT_FLOOR = 5", 1))
PY
m_commit "loosen floor with intent trailer

Owner-approved: intent example/repo#77 accepted 2026-12-20" script/check-pipeline-sla.py
expect_mono_refuse "intent-form Owner-approved trailer does not waive monotonic violation" script/check-pipeline-sla.py

# Unfetched PR head with .agents/ratchets.json loosening is fetched and refused
mremote=$tmp/mremote.git
git init -q --bare "$mremote"
mclone=$tmp/mclone
git clone -q "$mremote" "$mclone" 2>/dev/null || { git init -q -b main "$mclone"; git -C "$mclone" remote add origin "$mremote"; }
git -C "$mclone" config core.hooksPath "$tmp/hooks"
git -C "$mrepo" push -q "$mremote" main:refs/heads/main
m_reset
python3 - "$mrepo/.agents/ratchets.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["max_cycle_minutes"] = 99.0
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
m_commit "unfetched loosen ratchet" .agents/ratchets.json
mremote_head=$(git -C "$mrepo" rev-parse HEAD)
git -C "$mrepo" push -q "$mremote" "$mremote_head:refs/pull/99/head"
out=$(
  set -euo pipefail
  cd "$mclone"
  pr=99
  head=$mremote_head
  files='[".agents/ratchets.json"]'
  diff=""
  info=$(jq -n --arg b "$mbase" '{baseRefOid:$b,comments:[]}')
  field() { jq -r "$1" <<<"$info"; }
  refuse() { printf 'REFUSED:%s\n' "$*"; exit 7; }
  die() { printf 'DIE:%s\n' "$*"; exit 8; }
  verdict_carry() { return 1; }
  check_protected_paths
  printf 'ALLOWED\n'
) 2>&1
rc=$?
if [ "$rc" -eq 7 ] && [[ "$out" == REFUSED:*monotonic* ]]; then
  ok "unfetched PR head loosening .agents/ratchets.json is fetched and refused"
else
  bad "unfetched PR head loosening .agents/ratchets.json is fetched and refused" "rc=$rc out=$out"
fi

# REFUSED: editing check-pipeline-regression.sh (any line) without Owner-approved:
m_reset
printf '\n# unauthorized edit\n' >> "$mrepo/script/check-pipeline-regression.sh"
m_commit "edit pipeline regression script" script/check-pipeline-regression.sh
expect_mono_refuse_and_owner_allow "editing check-pipeline-regression.sh is refused without trailer" script/check-pipeline-regression.sh

# REFUSED: modifying an existing check-*-guards.test.sh file (non-A status)
m_reset
printf '#!/usr/bin/env bash\nexit 0\n' > "$mrepo/script/tests/check-existing-guards.test.sh"
m_commit "add existing guard fixture" script/tests/check-existing-guards.test.sh
existing_guard_base=$(git -C "$mrepo" rev-parse HEAD)
printf 'echo modified\n' >> "$mrepo/script/tests/check-existing-guards.test.sh"
m_commit "modify existing guard" script/tests/check-existing-guards.test.sh
out=$(run_mono_gate "$mrepo" "$existing_guard_base" "$(git -C "$mrepo" rev-parse HEAD)" '["script/tests/check-existing-guards.test.sh"]')
rc=$?
if [ "$rc" -eq 7 ] && [[ "$out" == REFUSED:*monotonic* ]]; then
  ok "modifying existing check-existing-guards.test.sh is refused"
else
  bad "modifying existing check-existing-guards.test.sh is refused" "rc=$rc out=$out"
fi

# Unreadable/missing commit fails closed with die (exit 8)
out=$(run_mono_gate "$mrepo" "$mbase" "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" '[".agents/ratchets.json"]')
rc=$?
if [ "$rc" -eq 8 ] && [[ "$out" == DIE:* ]]; then
  ok "unreadable head commit fails closed with die"
else
  bad "unreadable head commit fails closed with die" "rc=$rc out=$out"
fi

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
