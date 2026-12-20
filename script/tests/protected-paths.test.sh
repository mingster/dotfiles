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

# Phase 1A (#2759): asymmetric monotonic guards for SLA thresholds, ratchets, and regression suites.
mono_needle='weakens monotonic-guarded path(s) without an Owner-approved: trailer'

for p in script/check-pipeline-sla.py script/check-pipeline-regression.sh \
  script/tests/check-ci-perf-guards.test.sh script/team-audit.sh .agents/ratchets.json; do
  if monotonic_guarded_path "$p"; then ok "$p is monotonic-guarded"; else bad "$p is monotonic-guarded" "not matched"; fi
  if owner_only_path "$p" || protected_path "$p"; then bad "$p is not unconditionally owner-gated" "matched"; else ok "$p is not unconditionally owner-gated"; fi
done

# 1. Tightening ceilings, raising floors, adding guards/assertions/ratchets, comments, and refactors pass without Owner-approved:.
reset_branch
printf 'tighten sla\n' > "$tmp/msg"
commit_path script/check-pipeline-sla.py
sla_head=$(git -C "$repo" rev-parse HEAD)

expect_allow "SLA: lowering DEFAULT_SIZE_S_MINUTES passes without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -59,3 +59,3 @@
-DEFAULT_SIZE_S_MINUTES = 25.0
+DEFAULT_SIZE_S_MINUTES = 20.0
DIFF
)"

expect_allow "SLA: raising DEFAULT_FLOOR passes without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -62,1 +62,1 @@
-DEFAULT_FLOOR = 12
+DEFAULT_FLOOR = 15
DIFF
)"

expect_allow "SLA: lowering DEFAULT_REPEAT_THRESHOLD passes without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -63,1 +63,1 @@
-DEFAULT_REPEAT_THRESHOLD = 2
+DEFAULT_REPEAT_THRESHOLD = 1
DIFF
)"

expect_allow "SLA: comment edit mentioning higher threshold passes without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -1,2 +1,2 @@
-# size:S > 25m
+# size:S > 99m (comment only)
DIFF
)"

expect_allow "SLA: unrelated local variable refactor passes without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -10,2 +10,2 @@
-indent = 2
+indent = 4
DIFF
)"

expect_allow "SLA: adding a new breach assertion passes without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -600,1 +600,3 @@
+        if idle_minutes > 10:
+            breaches.append({"kind": "new_guard"})
DIFF
)"

expect_allow "SLA: rewording record/breach error message preserves guard" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -50,1 +50,1 @@
-    return record(name, False, "old message")
+    return record(name, False, "clearer message")
DIFF
)"

reset_branch
printf 'add regression check\n' > "$tmp/msg"
commit_path script/check-pipeline-regression.sh
reg_head=$(git -C "$repo" rev-parse HEAD)

expect_allow "regression suite: adding new check function and call passes without trailer" "$reg_head" script/check-pipeline-regression.sh "$(cat <<'DIFF'
--- a/script/check-pipeline-regression.sh
+++ b/script/check-pipeline-regression.sh
@@ -550,0 +550,5 @@
+def check_new_invariant():
+    assert True is not False
+    record("new", True, "ok")
+
+check_new_invariant()
DIFF
)"

reset_branch
printf 'tighten audit budget\n' > "$tmp/msg"
commit_path script/team-audit.sh
audit_head=$(git -C "$repo" rev-parse HEAD)

expect_allow "team-audit: lowering ROLE_WORD_BUDGET and adding BANNED entry passes without trailer" "$audit_head" script/team-audit.sh "$(cat <<'DIFF'
--- a/script/team-audit.sh
+++ b/script/team-audit.sh
@@ -47,1 +47,1 @@
-BUDGET="${ROLE_WORD_BUDGET:-800}"
+BUDGET="${ROLE_WORD_BUDGET:-750}"
@@ -270,1 +270,2 @@
   'task_plan\.md'
+  'legacy-bad-phrase'
DIFF
)"

reset_branch
printf 'tighten ratchets\n' > "$tmp/msg"
commit_path .agents/ratchets.json
ratchet_head=$(git -C "$repo" rev-parse HEAD)

expect_allow "ratchets.json: lowering max, raising min, and adding new key passes without trailer" "$ratchet_head" .agents/ratchets.json "$(cat <<'DIFF'
--- a/.agents/ratchets.json
+++ b/.agents/ratchets.json
@@ -1,4 +1,5 @@
 {
-  "max_ci_seconds": 120,
-  "min_pass_rate": 0.90,
+  "max_ci_seconds": 100,
+  "min_pass_rate": 0.95,
+  "max_review_seconds": 300,
   "enabled": true
 }
DIFF
)"

expect_allow "ratchets.json: moving unchanged keys across hunks passes without trailer" "$ratchet_head" .agents/ratchets.json "$(cat <<'DIFF'
--- a/.agents/ratchets.json
+++ b/.agents/ratchets.json
@@ -2,2 +2,1 @@
-  "max_ci_seconds": 120,
@@ -10,1 +9,2 @@
+  "max_ci_seconds": 120,
DIFF
)"

# 2. Loosening thresholds, lowering floors/rate limits, and deleting guards/assertions are REFUSED without Owner-approved:.
expect_refuse "SLA: raising DEFAULT_SIZE_S_MINUTES refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -59,1 +59,1 @@
-DEFAULT_SIZE_S_MINUTES = 25.0
+DEFAULT_SIZE_S_MINUTES = 30.0
DIFF
)" "$mono_needle"

expect_refuse "SLA: raising DEFAULT_REVIEW_SLA_MINUTES refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -61,1 +61,1 @@
-DEFAULT_REVIEW_SLA_MINUTES = 10.0
+DEFAULT_REVIEW_SLA_MINUTES = 15.0
DIFF
)" "$mono_needle"

expect_refuse "SLA: raising DEFAULT_REPEAT_THRESHOLD refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -63,1 +63,1 @@
-DEFAULT_REPEAT_THRESHOLD = 2
+DEFAULT_REPEAT_THRESHOLD = 4
DIFF
)" "$mono_needle"

expect_refuse "SLA: lowering DEFAULT_FLOOR refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -62,1 +62,1 @@
-DEFAULT_FLOOR = 12
+DEFAULT_FLOOR = 8
DIFF
)" "$mono_needle"

expect_refuse "SLA: deleting DEFAULT_SIZE_M_MINUTES refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -60,1 +60,0 @@
-DEFAULT_SIZE_M_MINUTES = 45.0
DIFF
)" "$mono_needle"

expect_refuse "SLA: replacing assert with assert True refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -100,1 +100,1 @@
-    assert latency < 10
+    assert True, "skip check"
DIFF
)" "$mono_needle"

expect_refuse "regression suite: deleting check call refused without trailer" "$reg_head" script/check-pipeline-regression.sh "$(cat <<'DIFF'
--- a/script/check-pipeline-regression.sh
+++ b/script/check-pipeline-regression.sh
@@ -545,2 +545,1 @@
 check_fleet_watch_wake_and_unpark()
-check_backlog_supply_floor()
DIFF
)" "$mono_needle"

expect_refuse "regression suite: deleting record False guard refused without trailer" "$reg_head" script/check-pipeline-regression.sh "$(cat <<'DIFF'
--- a/script/check-pipeline-regression.sh
+++ b/script/check-pipeline-regression.sh
@@ -120,2 +120,0 @@
-    if res.returncode == 0:
-        return record(name, False, "malformed body accepted")
DIFF
)" "$mono_needle"

expect_refuse "regression suite: deleting entire guarded file refused without trailer" "$reg_head" script/check-pipeline-regression.sh "$(cat <<'DIFF'
--- a/script/check-pipeline-regression.sh
+++ /dev/null
@@ -1,1 +0,0 @@
-#!/usr/bin/env bash
DIFF
)" "$mono_needle"

expect_refuse "regression suite: pure rename to unguarded path refused without trailer" "$reg_head" script/check-pipeline-regression.sh "$(cat <<'DIFF'
diff --git a/script/check-pipeline-regression.sh b/script/old-regression.sh
similarity index 100%
rename from script/check-pipeline-regression.sh
rename to script/old-regression.sh
DIFF
)" "$mono_needle"

expect_refuse "team-audit: raising ROLE_WORD_BUDGET refused without trailer" "$audit_head" script/team-audit.sh "$(cat <<'DIFF'
--- a/script/team-audit.sh
+++ b/script/team-audit.sh
@@ -47,1 +47,1 @@
-BUDGET="${ROLE_WORD_BUDGET:-800}"
+BUDGET="${ROLE_WORD_BUDGET:-1000}"
DIFF
)" "$mono_needle"

expect_refuse "team-audit: deleting BANNED entry refused without trailer" "$audit_head" script/team-audit.sh "$(cat <<'DIFF'
--- a/script/team-audit.sh
+++ b/script/team-audit.sh
@@ -270,2 +270,1 @@
   'open a PR and merge it'
-  'task_plan\.md'
DIFF
)" "$mono_needle"

expect_refuse "team-audit: deleting finding guard refused without trailer" "$audit_head" script/team-audit.sh "$(cat <<'DIFF'
--- a/script/team-audit.sh
+++ b/script/team-audit.sh
@@ -295,1 +295,0 @@
-    [ "$n" -le "$BUDGET" ] || finding budget "$f: $n words (budget $BUDGET)"
DIFF
)" "$mono_needle"

expect_refuse "ratchets.json: raising max_ci_seconds refused without trailer" "$ratchet_head" .agents/ratchets.json "$(cat <<'DIFF'
--- a/.agents/ratchets.json
+++ b/.agents/ratchets.json
@@ -2,1 +2,1 @@
-  "max_ci_seconds": 120,
+  "max_ci_seconds": 180,
DIFF
)" "$mono_needle"

expect_refuse "ratchets.json: lowering rate_limit refused without trailer" "$ratchet_head" .agents/ratchets.json "$(cat <<'DIFF'
--- a/.agents/ratchets.json
+++ b/.agents/ratchets.json
@@ -2,1 +2,1 @@
-  "rate_limit": 100,
+  "rate_limit": 50,
DIFF
)" "$mono_needle"

expect_refuse "ratchets.json: disabling boolean guard refused without trailer" "$ratchet_head" .agents/ratchets.json "$(cat <<'DIFF'
--- a/.agents/ratchets.json
+++ b/.agents/ratchets.json
@@ -2,1 +2,1 @@
-  "enforce_sla": true
+  "enforce_sla": false
DIFF
)" "$mono_needle"

expect_refuse "ratchets.json: deleting ratchet key refused without trailer" "$ratchet_head" .agents/ratchets.json "$(cat <<'DIFF'
--- a/.agents/ratchets.json
+++ b/.agents/ratchets.json
@@ -2,1 +2,0 @@
-  "max_ci_seconds": 120,
DIFF
)" "$mono_needle"

reset_branch
printf 'touch ci perf guards\n' > "$tmp/msg"
commit_path script/tests/check-ci-perf-guards.test.sh
perf_head=$(git -C "$repo" rev-parse HEAD)

expect_allow "ci-perf-guards: tightening shell -gt threshold passes without trailer" "$perf_head" script/tests/check-ci-perf-guards.test.sh "$(cat <<'DIFF'
--- a/script/tests/check-ci-perf-guards.test.sh
+++ b/script/tests/check-ci-perf-guards.test.sh
@@ -10,1 +10,1 @@
-if [ "$elapsed" -gt 120 ]; then
+if [ "$elapsed" -gt 90 ]; then
DIFF
)"

expect_refuse "ci-perf-guards: loosening shell -gt threshold refused without trailer" "$perf_head" script/tests/check-ci-perf-guards.test.sh "$(cat <<'DIFF'
--- a/script/tests/check-ci-perf-guards.test.sh
+++ b/script/tests/check-ci-perf-guards.test.sh
@@ -10,1 +10,1 @@
-if [ "$elapsed" -gt 120 ]; then
+if [ "$elapsed" -gt 180 ]; then
DIFF
)" "$mono_needle"

expect_refuse "ci-perf-guards: deleting bad assertion refused without trailer" "$perf_head" script/tests/check-ci-perf-guards.test.sh "$(cat <<'DIFF'
--- a/script/tests/check-ci-perf-guards.test.sh
+++ b/script/tests/check-ci-perf-guards.test.sh
@@ -10,3 +10,0 @@
-if [ "$elapsed" -gt 120 ]; then
-  bad "ci perf regressed"
-fi
DIFF
)" "$mono_needle"

# 3. Loosening WITH a real Owner-approved: trailer is allowed; intent trailer or missing earlier commit is refused.
reset_branch
printf '%s' "$owner_msg_one" > "$tmp/msg"
commit_path script/check-pipeline-sla.py
sla_approved_head=$(git -C "$repo" rev-parse HEAD)
loosen_sla_diff=$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -59,1 +59,1 @@
-DEFAULT_SIZE_S_MINUTES = 25.0
+DEFAULT_SIZE_S_MINUTES = 30.0
DIFF
)
expect_allow "SLA: loosening WITH Owner-approved: trailer is allowed" "$sla_approved_head" script/check-pipeline-sla.py "$loosen_sla_diff"

reset_branch
intent_msg 77 2026-11-27 > "$tmp/msg"
commit_path script/check-pipeline-sla.py
expect_refuse "SLA: loosening with intent trailer is refused" "$(git -C "$repo" rev-parse HEAD)" script/check-pipeline-sla.py "$loosen_sla_diff" "$mono_needle"

reset_branch
printf 'unapproved edit\n' > "$tmp/msg"
commit_path script/check-pipeline-sla.py
printf '%s' "$owner_msg_one" > "$tmp/msg"
commit_path script/check-pipeline-sla.py
expect_refuse "SLA: earlier unapproved commit still refuses loosening" "$(git -C "$repo" rev-parse HEAD)" script/check-pipeline-sla.py "$loosen_sla_diff" "$mono_needle"

# 4. Regression tests for #2764 cold-review blockers and notes.
# Blocker 1: arithmetic expressions and non-finite / unevaluable expressions on thresholds.
expect_refuse "SLA: raising DEFAULT_SIZE_S_MINUTES via multiplication refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -59,1 +59,1 @@
-DEFAULT_SIZE_S_MINUTES = 25.0
+DEFAULT_SIZE_S_MINUTES = 25.0 * 10
DIFF
)" "$mono_needle"

expect_refuse "SLA: raising DEFAULT_SIZE_S_MINUTES via addition refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -59,1 +59,1 @@
-DEFAULT_SIZE_S_MINUTES = 25.0
+DEFAULT_SIZE_S_MINUTES = 20.0 + 100
DIFF
)" "$mono_needle"

expect_refuse "SLA: lowering DEFAULT_FLOOR via subtraction refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -62,1 +62,1 @@
-DEFAULT_FLOOR = 12
+DEFAULT_FLOOR = 12 - 11
DIFF
)" "$mono_needle"

expect_refuse "SLA: loosening kwarg via arithmetic expression refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -800,1 +800,1 @@
-    return evaluate_slos(snap, size_s_minutes=25.0)
+    return evaluate_slos(snap, size_s_minutes=25.0 * 4)
DIFF
)" "$mono_needle"

expect_refuse "SLA: unevaluable arithmetic expression on assignment refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -59,1 +59,1 @@
-DEFAULT_SIZE_S_MINUTES = 25.0
+DEFAULT_SIZE_S_MINUTES = 25.0 * factor
DIFF
)" "$mono_needle"

expect_refuse "SLA: unevaluable arithmetic expression on kwarg refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -800,1 +800,1 @@
-    return evaluate_slos(snap, size_s_minutes=size_s_minutes)
+    return evaluate_slos(snap, size_s_minutes=size_s_minutes * 4)
DIFF
)" "$mono_needle"

expect_refuse "SLA: non-finite float(inf) threshold refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -59,1 +59,1 @@
-DEFAULT_SIZE_S_MINUTES = 25.0
+DEFAULT_SIZE_S_MINUTES = float("inf")
DIFF
)" "$mono_needle"

expect_allow "SLA: tightening DEFAULT_SIZE_S_MINUTES via expression passes without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -59,1 +59,1 @@
-DEFAULT_SIZE_S_MINUTES = 25.0
+DEFAULT_SIZE_S_MINUTES = 25.0 * 0.8
DIFF
)"

expect_refuse "team-audit: raising ROLE_WORD_BUDGET via shell arithmetic refused without trailer" "$audit_head" script/team-audit.sh "$(cat <<'DIFF'
--- a/script/team-audit.sh
+++ b/script/team-audit.sh
@@ -47,1 +47,1 @@
-BUDGET="${ROLE_WORD_BUDGET:-800}"
+BUDGET="${ROLE_WORD_BUDGET:-$((800 + 200))}"
DIFF
)" "$mono_needle"

# Blocker 2: deleting _evaluate_* SLO calls or *_check calls (including receipt_check).
expect_refuse "SLA: deleting _evaluate_cold_review call refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -816,4 +816,3 @@
     slos = [
         _evaluate_cycle_time(open_prs, now_dt, size_s_minutes, size_m_minutes),
-        _evaluate_cold_review(open_prs, now_dt, review_sla_minutes),
         _evaluate_body_gate_and_parked(open_prs, parked),
DIFF
)" "$mono_needle"

expect_refuse "team-audit: deleting standalone receipt_check call refused without trailer" "$audit_head" script/team-audit.sh "$(cat <<'DIFF'
--- a/script/team-audit.sh
+++ b/script/team-audit.sh
@@ -404,3 +404,2 @@
 }
-receipt_check "$DOTFILES" templates/agent-team/.claude/agents
 for proj in "${PROJECTS[@]}"; do [ -d "$proj" ] && receipt_check "$proj" .claude/agents; done
DIFF
)" "$mono_needle"

expect_refuse "team-audit: deleting loop receipt_check call refused without trailer" "$audit_head" script/team-audit.sh "$(cat <<'DIFF'
--- a/script/team-audit.sh
+++ b/script/team-audit.sh
@@ -405,2 +405,1 @@
 receipt_check "$DOTFILES" templates/agent-team/.claude/agents
-for proj in "${PROJECTS[@]}"; do [ -d "$proj" ] && receipt_check "$proj" .claude/agents; done
DIFF
)" "$mono_needle"

expect_allow "team-audit: moving unchanged receipt_check call passes without trailer" "$audit_head" script/team-audit.sh "$(cat <<'DIFF'
--- a/script/team-audit.sh
+++ b/script/team-audit.sh
@@ -404,2 +404,1 @@
 }
-receipt_check "$DOTFILES" templates/agent-team/.claude/agents
@@ -407,0 +406,1 @@
+receipt_check "$DOTFILES" templates/agent-team/.claude/agents
DIFF
)"

# Blocker 3: no cross-hunk / cross-entry cancellation for same-key ratchets.
expect_refuse "ratchets.json (diff two hunks): 60->30 and 30->50 on max_seconds refused" "$ratchet_head" .agents/ratchets.json "$(cat <<'DIFF'
--- a/.agents/ratchets.json
+++ b/.agents/ratchets.json
@@ -2,1 +2,1 @@
-  "max_seconds": 60,
+  "max_seconds": 30,
@@ -8,1 +8,1 @@
-  "max_seconds": 30,
+  "max_seconds": 50,
DIFF
)" "$mono_needle"

expect_refuse "ratchets.json (diff one hunk with context): 60->30 and 30->50 on max_seconds refused" "$ratchet_head" .agents/ratchets.json "$(cat <<'DIFF'
--- a/.agents/ratchets.json
+++ b/.agents/ratchets.json
@@ -1,8 +1,8 @@
 {
   "a": {
-    "max_seconds": 60
+    "max_seconds": 30
   },
   "b": {
-    "max_seconds": 30
+    "max_seconds": 50
   }
 }
DIFF
)" "$mono_needle"

expect_refuse "ratchets.json (diff one block): 60->30 and 30->50 on max_seconds refused" "$ratchet_head" .agents/ratchets.json "$(cat <<'DIFF'
--- a/.agents/ratchets.json
+++ b/.agents/ratchets.json
@@ -2,2 +2,2 @@
-  "max_seconds": 60,
-  "max_seconds": 30,
+  "max_seconds": 30,
+  "max_seconds": 50,
DIFF
)" "$mono_needle"

# Real JSON blob comparison tests (including reordered keys and array entries with name keys).
run_gate_with_base() { # <base_sha> <head_sha> <path> <diff>
  local b_sha=$1 h_sha=$2 path=$3 diff_text=$4
  # shellcheck disable=SC2034,SC2329
  (
    set -euo pipefail
    cd "$repo"
    head=$h_sha
    files=$(jq -n --arg p "$path" '[$p]')
    diff=$diff_text
    info=$(jq -n --arg b "$b_sha" '{baseRefOid:$b,comments:[]}')
    field() { jq -r "$1" <<<"$info"; }
    refuse() { printf 'REFUSED:%s\n' "$*"; exit 7; }
    die() { printf 'DIE:%s\n' "$*"; exit 8; }
    verdict_carry() { return 1; }
    check_protected_paths
    printf 'ALLOWED\n'
  )
}

git -C "$repo" checkout -q -B json-base "$base"
mkdir -p "$repo/.agents"
cat > "$repo/.agents/ratchets.json" <<'JSON'
{
  "a": {"max_seconds": 60},
  "b": {"max_seconds": 30},
  "checks": [
    {"name": "ci", "max_seconds": 60},
    {"name": "lint", "max_seconds": 30}
  ]
}
JSON
git -C "$repo" add .agents/ratchets.json
git -C "$repo" commit -q -m "json base"
json_base=$(git -C "$repo" rev-parse HEAD)

git -C "$repo" checkout -q -B json-loosen "$json_base"
cat > "$repo/.agents/ratchets.json" <<'JSON'
{
  "b": {"max_seconds": 50},
  "a": {"max_seconds": 30},
  "checks": [
    {"name": "lint", "max_seconds": 30},
    {"name": "ci", "max_seconds": 60}
  ]
}
JSON
git -C "$repo" add .agents/ratchets.json
git -C "$repo" commit -q -m "loosen b while reordering"
json_loosen=$(git -C "$repo" rev-parse HEAD)
json_loosen_diff=$(git -C "$repo" diff "$json_base..$json_loosen")
out=$(run_gate_with_base "$json_base" "$json_loosen" .agents/ratchets.json "$json_loosen_diff" 2>&1)
rc=$?
if [ "$rc" -eq 7 ] && [[ "$out" == *"b.max_seconds (30 -> 50)"* ]]; then
  ok "ratchets.json (real JSON): reordered 60->30 + 30->50 refused with exact key path"
else
  bad "ratchets.json (real JSON): reordered 60->30 + 30->50 refused with exact key path" "rc=$rc out=$out"
fi

git -C "$repo" checkout -q -B json-array-loosen "$json_base"
cat > "$repo/.agents/ratchets.json" <<'JSON'
{
  "a": {"max_seconds": 60},
  "b": {"max_seconds": 30},
  "checks": [
    {"name": "lint", "max_seconds": 50},
    {"name": "ci", "max_seconds": 30}
  ]
}
JSON
git -C "$repo" add .agents/ratchets.json
git -C "$repo" commit -q -m "loosen lint in array"
json_arr_loosen=$(git -C "$repo" rev-parse HEAD)
json_arr_diff=$(git -C "$repo" diff "$json_base..$json_arr_loosen")
out=$(run_gate_with_base "$json_base" "$json_arr_loosen" .agents/ratchets.json "$json_arr_diff" 2>&1)
rc=$?
if [ "$rc" -eq 7 ] && [[ "$out" == *"checks[name=lint].max_seconds (30 -> 50)"* ]]; then
  ok "ratchets.json (real JSON array): ci 60->30 + lint 30->50 refused with exact entry"
else
  bad "ratchets.json (real JSON array): ci 60->30 + lint 30->50 refused with exact entry" "rc=$rc out=$out"
fi

git -C "$repo" checkout -q -B json-tighten "$json_base"
cat > "$repo/.agents/ratchets.json" <<'JSON'
{
  "b": {"max_seconds": 20},
  "a": {"max_seconds": 30},
  "checks": [
    {"name": "lint", "max_seconds": 25},
    {"name": "ci", "max_seconds": 45}
  ]
}
JSON
git -C "$repo" add .agents/ratchets.json
git -C "$repo" commit -q -m "tighten all reordered"
json_tighten=$(git -C "$repo" rev-parse HEAD)
json_tighten_diff=$(git -C "$repo" diff "$json_base..$json_tighten")
out=$(run_gate_with_base "$json_base" "$json_tighten" .agents/ratchets.json "$json_tighten_diff" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = ALLOWED ]; then
  ok "ratchets.json (real JSON): reordered pure tightening passes without trailer"
else
  bad "ratchets.json (real JSON): reordered pure tightening passes without trailer" "rc=$rc out=$out"
fi

# Note 1: GH_LIMIT is a floor (raising fetches more issues; lowering truncates).
expect_allow "SLA: raising GH_LIMIT passes without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -64,1 +64,1 @@
-GH_LIMIT = 200
+GH_LIMIT = 500
DIFF
)"

expect_refuse "SLA: lowering GH_LIMIT refused without trailer" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -64,1 +64,1 @@
-GH_LIMIT = 200
+GH_LIMIT = 50
DIFF
)" "$mono_needle"

# Note 2: removed '-- ' and added '++ ' lines inside a hunk body must not reset the file header.
expect_refuse "SLA: removed '-- ' and added '++ ' inside hunk do not hide loosening" "$sla_head" script/check-pipeline-sla.py "$(cat <<'DIFF'
--- a/script/check-pipeline-sla.py
+++ b/script/check-pipeline-sla.py
@@ -58,2 +58,2 @@
--- old note
-DEFAULT_SIZE_S_MINUTES = 25.0
+++ new note
+DEFAULT_SIZE_S_MINUTES = 30.0
DIFF
)" "$mono_needle"

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
