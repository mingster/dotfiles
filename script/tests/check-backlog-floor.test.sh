#!/usr/bin/env bash
# Tests for script/check-backlog-floor.sh (#2744). A fake gh answers from files in $FAKE.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
SCRIPT="$ROOT/script/check-backlog-floor.sh"
TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" FAKE="$TMP/fake"
mkdir -p "$HOME" "$TMP/bin" "$FAKE"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

cat >"$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
if [ "${GH_FAIL:-0}" = "1" ]; then
  echo "gh: simulated API failure" >&2
  exit 1
fi
repo=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  if [ "${args[i]}" = "-R" ] || [ "${args[i]}" = "--repo" ]; then
    repo="${args[i+1]}"
  fi
done
key="${repo//\//_}"
case "$1 $2" in
  "issue list")
    if [ -f "$FAKE/issues-$key.json" ]; then cat "$FAKE/issues-$key.json"; else echo '[]'; fi
    ;;
  "pr list")
    if [ -f "$FAKE/prs-$key.json" ]; then cat "$FAKE/prs-$key.json"; else echo '[]'; fi
    ;;
  "api repos/"*)
    api_repo=$(sed -E 's|^repos/([^/]+/[^/]+)/.*|\1|' <<<"$2")
    api_key="${api_repo//\//_}"
    if [ -f "$FAKE/tree-$api_key.json" ]; then cat "$FAKE/tree-$api_key.json"; else echo '{"tree":[]}'; fi
    ;;
  *)
    echo "unexpected gh call: $*" >&2
    exit 1
    ;;
esac
GH
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

run() { out=$(bash "$SCRIPT" "$@" 2>&1); rc=$?; }

# Usage and error handling
run --help
if [ "$rc" -eq 0 ] && grep -qF "Usage: check-backlog-floor.sh" <<<"$out"; then
  ok "--help prints usage and exits 0"
else
  bad "--help (rc=$rc, $out)"
fi

run --bogus
if [ "$rc" -eq 2 ]; then ok "unknown flag exits 2"; else bad "unknown flag (rc=$rc, $out)"; fi

run --config "$TMP/missing.json"
if [ "$rc" -eq 2 ]; then ok "missing config exits 2"; else bad "missing config (rc=$rc, $out)"; fi

# Empty repos in config exits 2
cat >"$TMP/empty.json" <<'JSON'
{"work_order": {"ready_floor": 12}}
JSON
run --config "$TMP/empty.json"
if [ "$rc" -eq 2 ]; then ok "config with no repos exits 2"; else bad "empty repos (rc=$rc, $out)"; fi

# Setup local git repo with one merged tickets.md on origin/main and one unmerged tickets.md
make_git_repo() {
  local dir="$1" bare="$1.git"
  git init --bare -q "$bare"
  git init -q -b main "$dir"
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test"
  mkdir -p "$dir/docs/intent/alpha-feature"
  printf '# Alpha tickets\n' >"$dir/docs/intent/alpha-feature/tickets.md"
  git -C "$dir" add .
  git -C "$dir" commit -q -m "initial merged tickets"
  git -C "$dir" remote add origin "$bare"
  git -C "$dir" push -q -u origin main
  git -C "$dir" fetch -q origin
  # Create unmerged branch-only tickets.md and untracked tickets.md
  mkdir -p "$dir/docs/intent/unmerged-feature"
  printf '# Unmerged\n' >"$dir/docs/intent/unmerged-feature/tickets.md"
}
make_git_repo "$TMP/repo-alpha"

# Config with two repos (issue_scan.repos + pr_watch.repos, with duplicate acme/alpha)
cat >"$TMP/config.json" <<JSON
{
  "work_order": {"ready_floor": 12},
  "issue_scan": {
    "repos": ["acme/alpha"],
    "repo_roots": {"acme/alpha": "$TMP/repo-alpha"}
  },
  "pr_watch": {
    "repos": ["acme/alpha", "acme/beta"]
  }
}
JSON

# acme/alpha: 10 issues, only 2 eligible (#1 and #8; #9 tests unrelated PR #9 & cross-repo ref, so #1, #8, #9 => 3 eligible)
cat >"$FAKE/issues-acme_alpha.json" <<'JSON'
[
  {"number": 1, "title": "Eligible one", "body": "## Allowed files\n- src/f1.py\n", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 2, "title": "In progress", "body": "## Allowed files\n- src/f2.py\n", "labels": [{"name": "ready-for-agent"}, {"name": "status:進行中"}], "assignees": []},
  {"number": 3, "title": "Blocked hold", "body": "## Allowed files\n- src/f3.py\n", "labels": [{"name": "ready-for-agent"}, {"name": "blocked"}], "assignees": []},
  {"number": 4, "title": "Assigned issue", "body": "## Allowed files\n- src/f4.py\n", "labels": [{"name": "ready-for-agent"}], "assignees": [{"login": "alice"}]},
  {"number": 5, "title": "Closed by PR body", "body": "## Allowed files\n- src/f5.py\n", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 6, "title": "Referenced by PR branch", "body": "## Allowed files\n- src/f6.py\n", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 7, "title": "Needs triage hold", "body": "## Allowed files\n- src/f7.py\n", "labels": [{"name": "ready-for-agent"}, {"name": "needs-triage"}], "assignees": []},
  {"number": 8, "title": "Eligible two", "body": "## Allowed files\n- src/f8.py\n", "labels": [{"name": "ready-for-agent"}, {"name": "P1"}], "assignees": []},
  {"number": 9, "title": "Same num as unrelated PR and cross-repo ref", "body": "## Allowed files\n- src/f9.py\n", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 10, "title": "Closed with full repo ref", "body": "## Allowed files\n- src/f10.py\n", "labels": [{"name": "ready-for-agent"}], "assignees": []}
]
JSON
cat >"$FAKE/prs-acme_alpha.json" <<'JSON'
[
  {"number": 9, "title": "Unrelated PR", "body": "Fixes other/repo#9", "headRefName": "feat/unrelated"},
  {"number": 50, "title": "Fix five", "body": "Closes #5\nRefs acme/alpha#10", "headRefName": "fix/five"},
  {"number": 51, "title": "Branch fix", "body": "No closing keyword", "headRefName": "mingster/issue-6"}
]
JSON

# acme/beta: 1 eligible issue, no local root -> falls back to gh api tree lookup
cat >"$FAKE/issues-acme_beta.json" <<'JSON'
[
  {"number": 21, "title": "Beta ready", "body": "## Allowed files\n- src/b21.py\n", "labels": [{"name": "ready-for-agent"}], "assignees": []}
]
JSON
echo '[]' >"$FAKE/prs-acme_beta.json"
cat >"$FAKE/tree-acme_beta.json" <<'JSON'
{
  "tree": [
    {"path": "docs/intent/beta-flow/tickets.md", "type": "blob"},
    {"path": "docs/intent/beta-flow/intent.md", "type": "blob"},
    {"path": "docs/other/tickets.md", "type": "blob"}
  ]
}
JSON

run --config "$TMP/config.json"
if [ "$rc" -eq 1 ] && grep -qF "backlog floor: 4 unassigned ready-for-agent across 2 repo(s) (floor 12, target 24)" <<<"$out"; then
  ok "counts 4 eligible issues across deduplicated repos and exits 1 under floor 12"
else
  bad "under floor count (rc=$rc, $out)"
fi
if grep -qF "STATUS: UNDER FLOOR" <<<"$out" && grep -qF "/to-tickets" <<<"$out" && grep -qF ">= 24" <<<"$out"; then
  ok "reports UNDER FLOOR status with /to-tickets and target 24"
else
  bad "UNDER FLOOR message ($out)"
fi
if grep -qF "acme/alpha: docs/intent/alpha-feature/tickets.md" <<<"$out" && ! grep -qF "unmerged-feature" <<<"$out"; then
  ok "lists merged origin/main tickets.md and excludes unmerged file"
else
  bad "merged tickets.md filter ($out)"
fi
if grep -qF "acme/beta: docs/intent/beta-flow/tickets.md" <<<"$out" && ! grep -qF "beta-flow/intent.md" <<<"$out" && ! grep -qF "docs/other/tickets.md" <<<"$out"; then
  ok "falls back to gh api tree lookup for repos without local checkout"
else
  bad "gh api tree fallback ($out)"
fi
if grep -qF "#1 Eligible one" <<<"$out" && grep -qF "#8 Eligible two" <<<"$out" && grep -qF "#9 Same num" <<<"$out" && grep -qF "#21 Beta ready" <<<"$out"; then
  ok "lists all eligible issues including unrelated PR number collision"
else
  bad "eligible issue listing ($out)"
fi
for excluded in "#2 In progress" "#3 Blocked hold" "#4 Assigned issue" "#5 Closed by PR body" "#6 Referenced by PR branch" "#7 Needs triage hold" "#10 Closed with full repo ref"; do
  if [ "$rc" -eq 1 ] && ! grep -qF "$excluded" <<<"$out"; then ok "excluded $excluded"; else bad "should exclude $excluded (rc=$rc, $out)"; fi
done

# Supply meeting --floor 4 exits 0 with STATUS: OK
run --config "$TMP/config.json" --floor 4
if [ "$rc" -eq 0 ] && grep -qF "STATUS: OK" <<<"$out"; then
  ok "supply meeting floor exits 0 with STATUS: OK"
else
  bad "at floor (rc=$rc, $out)"
fi

# Config work_order.ready_floor drives default floor and computed target (ready_floor + min_active) when omitted
cat >"$TMP/config-low.json" <<'JSON'
{
  "work_order": {"ready_floor": 3},
  "issue_scan": {"repos": ["acme/alpha"]}
}
JSON
run --config "$TMP/config-low.json"
if [ "$rc" -eq 0 ] && grep -qF "(floor 3, target 6)" <<<"$out"; then
  ok "reads work_order.ready_floor from config and computes target ready_floor + min_active"
else
  bad "config ready_floor (rc=$rc, $out)"
fi

# Legacy work_order.backlog_floor warns once naming ready_floor and keeps floor at 12 (target 24)
cat >"$TMP/config-legacy.json" <<'JSON'
{
  "work_order": {"backlog_floor": 15},
  "issue_scan": {"repos": ["acme/alpha"], "backlog_refill_target": 40}
}
JSON
run --config "$TMP/config-legacy.json"
if [ "$rc" -eq 1 ] && grep -qF "(floor 12, target 24)" <<<"$out" \
  && grep -qF "ready_floor" <<<"$out"; then
  ok "legacy backlog_floor and backlog_refill_target warn naming ready_floor and keep floor 12, target 24"
else
  bad "legacy backlog_floor warning (rc=$rc, $out)"
fi

# Explicit --repo overrides config and --root overrides repo root
run --config "$TMP/config.json" --repo acme/alpha --root "acme/alpha=$TMP/repo-alpha" --floor 3
if [ "$rc" -eq 0 ] && grep -qF "across 1 repo(s)" <<<"$out" && ! grep -qF "acme/beta:" <<<"$out"; then
  ok "--repo and --root override config"
else
  bad "--repo/--root override (rc=$rc, $out)"
fi

# gh failure exits 2 instead of falsely reporting 0 supply
GH_FAIL=1 run --config "$TMP/config.json"
if [ "$rc" -eq 2 ] && grep -qiF "failed" <<<"$out"; then
  ok "gh failure exits 2"
else
  bad "gh failure (rc=$rc, $out)"
fi

# Unrelated PR prefix edge case: issue-60 must not exclude issue 6
cat >"$FAKE/prs-acme_alpha.json" <<'JSON'
[
  {"number": 60, "title": "Sixty", "body": "", "headRefName": "mingster/issue-60"}
]
JSON
run --config "$TMP/config.json" --repo acme/alpha --floor 5
if [ "$rc" -eq 0 ] && grep -qF "#6 Referenced by PR branch" <<<"$out"; then
  ok "branch issue-60 does not exclude issue #6"
else
  bad "branch digit boundary (rc=$rc, $out)"
fi

# --config "" must exit 2 instead of silently falling through to default config
mkdir -p "$HOME/.claude/state"
cat >"$HOME/.claude/state/fleet-watch-elon.json" <<'JSON'
{"work_order": {"ready_floor": 1}, "issue_scan": {"repos": ["acme/alpha"]}}
JSON
run --config ""
if [ "$rc" -eq 2 ] && grep -qiF "config" <<<"$out"; then ok "--config empty string exits 2"; else bad "--config empty (rc=$rc, $out)"; fi
rm -f "$HOME/.claude/state/fleet-watch-elon.json"

# Set GitHub remote origin URL on local repo for repo_roots origin derivation
git -C "$TMP/repo-alpha" remote set-url origin "https://github.com/acme/alpha.git"

# Top-level list-form repo_roots only (real coordinator config shape)
cat >"$TMP/config-toplevel-list.json" <<JSON
{
  "work_order": {"ready_floor": 12},
  "repo_roots": ["$TMP/repo-alpha"]
}
JSON
cat >"$FAKE/prs-acme_alpha.json" <<'JSON'
[
  {"number": 50, "title": "Multi close", "body": "Closes #5, #10", "headRefName": "feat/multi"},
  {"number": 51, "title": "Numeric branch", "body": "", "headRefName": "fix/6-foo"}
]
JSON
run --config "$TMP/config-toplevel-list.json"
if [ "$rc" -eq 1 ] && grep -qF "backlog floor: 3 unassigned ready-for-agent across 1 repo(s) (floor 12, target 24)" <<<"$out" \
  && grep -qF "acme/alpha: docs/intent/alpha-feature/tickets.md" <<<"$out" \
  && ! grep -qF "#5 Closed by PR body" <<<"$out" \
  && ! grep -qF "#10 Closed with full repo ref" <<<"$out" \
  && ! grep -qF "#6 Referenced by PR branch" <<<"$out"; then
  ok "top-level list repo_roots derives origin, reads local tickets.md, and matches multi-close and numeric branch"
else
  bad "top-level list repo_roots (rc=$rc, $out)"
fi

# Top-level dict-form repo_roots alongside pr_watch.repos uses local checkout
cat >"$TMP/config-toplevel-dict.json" <<JSON
{
  "repo_roots": {"acme/alpha": "$TMP/repo-alpha"},
  "pr_watch": {"repos": ["acme/alpha"]}
}
JSON
run --config "$TMP/config-toplevel-dict.json"
if [ "$rc" -eq 1 ] && grep -qF "acme/alpha: docs/intent/alpha-feature/tickets.md" <<<"$out"; then
  ok "top-level dict repo_roots supplies local checkout alongside pr_watch.repos"
else
  bad "top-level dict repo_roots (rc=$rc, $out)"
fi

# List-form issue_scan.repo_roots must not crash with AttributeError / exit 1
cat >"$TMP/config-scan-list.json" <<JSON
{
  "work_order": {"ready_floor": true},
  "issue_scan": {
    "repos": ["acme/alpha"],
    "repo_roots": ["$TMP/repo-alpha"]
  }
}
JSON
run --config "$TMP/config-scan-list.json"
if [ "$rc" -eq 1 ] && grep -qF "(floor 12, target 24)" <<<"$out" \
  && grep -qF "acme/alpha: docs/intent/alpha-feature/tickets.md" <<<"$out" \
  && ! grep -qF "Traceback" <<<"$out"; then
  ok "list-form issue_scan.repo_roots works and boolean ready_floor falls back to 12"
else
  bad "list-form issue_scan.repo_roots / bool ready_floor (rc=$rc, $out)"
fi

# babysit.repo_roots supplies local checkout
cat >"$TMP/config-babysit-roots.json" <<JSON
{
  "pr_watch": {"repos": ["acme/alpha"]},
  "babysit": {"repo_roots": {"acme/alpha": "$TMP/repo-alpha"}}
}
JSON
run --config "$TMP/config-babysit-roots.json"
if [ "$rc" -eq 1 ] && grep -qF "acme/alpha: docs/intent/alpha-feature/tickets.md" <<<"$out"; then
  ok "babysit.repo_roots supplies local checkout"
else
  bad "babysit.repo_roots (rc=$rc, $out)"
fi

# gh api tree truncation warns on stderr
cat >"$FAKE/tree-acme_beta.json" <<'JSON'
{"truncated": true, "tree": [{"path": "docs/intent/beta-flow/tickets.md", "type": "blob"}]}
JSON
run --config "$TMP/config.json" --repo acme/beta
if [ "$rc" -eq 1 ] && grep -qiF "truncated" <<<"$out"; then
  ok "truncated gh api tree warns on stderr"
else
  bad "truncated gh api tree (rc=$rc, $out)"
fi

# gh api tree invalid JSON warns on stderr
printf 'not json\n' >"$FAKE/tree-acme_beta.json"
run --config "$TMP/config.json" --repo acme/beta
if [ "$rc" -eq 1 ] && grep -qiF "warning:" <<<"$out"; then
  ok "invalid gh api tree JSON warns on stderr"
else
  bad "invalid gh api tree JSON (rc=$rc, $out)"
fi

# Default floor is 12 when the config sets no work_order (#3340): 12 passes, 11 with merged tickets.md is under floor
cat >"$TMP/config-default-floor.json" <<JSON
{"repo_roots": {"acme/delta": "$TMP/repo-alpha"}}
JSON
ready_issues() {
  python3 -c 'import json, sys
print(json.dumps([{"number": n, "title": f"Ready {n}", "body": f"## Allowed files\n- src/r{n}.py\n- changelog.d/\n", "labels": [{"name": "ready-for-agent"}], "assignees": []} for n in range(1, int(sys.argv[1]) + 1)]))' "$1"
}
ready_issues 12 >"$FAKE/issues-acme_delta.json"
run --config "$TMP/config-default-floor.json"
if [ "$rc" -eq 0 ] && grep -qF "(floor 12, target 24)" <<<"$out" && grep -qF "STATUS: OK (supply 12 >= floor 12)" <<<"$out"; then
  ok "supply 12 meets the default floor and exits 0"
else
  bad "supply 12 at default floor (rc=$rc, $out)"
fi
ready_issues 11 >"$FAKE/issues-acme_delta.json"
run --config "$TMP/config-default-floor.json"
if [ "$rc" -eq 1 ] && grep -qF "STATUS: UNDER FLOOR (supply 11 < floor 12;" <<<"$out" \
  && grep -qF "acme/delta: docs/intent/alpha-feature/tickets.md" <<<"$out"; then
  ok "supply 11 with merged tickets.md is under the default floor and exits 1"
else
  bad "supply 11 at default floor (rc=$rc, $out)"
fi

# work_order.min_active is a worker count and never moves the floor (#2892, #3340)
for workers in 3 20; do
  cat >"$TMP/config-min-active.json" <<JSON
{"work_order": {"min_active": $workers}, "repo_roots": {"acme/delta": "$TMP/repo-alpha"}}
JSON
  run --config "$TMP/config-min-active.json"
  if [ "$rc" -eq 1 ] && grep -qF "STATUS: UNDER FLOOR (supply 11 < floor 12;" <<<"$out"; then
    ok "min_active $workers does not move ready_floor (stays 12)"
  else
    bad "min_active $workers should not move ready_floor (rc=$rc, $out)"
  fi
done

# Non-list JSON from gh issue list exits 2 instead of crashing with exit 1
printf '{"unexpected": true}\n' >"$FAKE/issues-acme_gamma.json"
run --config "$TMP/config.json" --repo acme/gamma
if [ "$rc" -eq 2 ] && grep -qiF "expected JSON list" <<<"$out"; then
  ok "non-list JSON from gh issue list exits 2"
else
  bad "non-list JSON (rc=$rc, $out)"
fi

# Disjoint startable supply (#3280): overlapping ready issues collapse, open PR files and claimed issues subtract, changelog.d/ does not collapse
cat >"$FAKE/issues-acme_overlap.json" <<'JSON'
[
  {"number": 1, "title": "Shared A", "body": "## Allowed files\n- src/shared.py\n- changelog.d/\n", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 2, "title": "Shared B", "body": "## Allowed files\n- src/shared.py\n- changelog.d/\n", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 3, "title": "Blocked by open PR", "body": "## Allowed files\n- src/pr_file.py\n", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 4, "title": "Blocked by claimed issue", "body": "## Allowed files\n- src/claimed_file.py\n", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 5, "title": "Disjoint with changelog", "body": "## Allowed files\n- src/unique.py\n- changelog.d/\n", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 6, "title": "Claimed holder", "body": "## Allowed files\n- src/claimed_file.py\n", "labels": [{"name": "status:進行中"}], "assignees": []}
]
JSON
cat >"$FAKE/prs-acme_overlap.json" <<'JSON'
[
  {"number": 99, "title": "Active PR", "body": "", "headRefName": "dev/active", "state": "OPEN", "files": [{"path": "src/pr_file.py"}]}
]
JSON
run --config "$TMP/config.json" --repo acme/overlap --floor 3
if [ "$rc" -eq 1 ] && grep -qF "backlog floor: 2 unassigned ready-for-agent across 1 repo(s) (floor 3, target 15)" <<<"$out" \
  && grep -qF "STATUS: UNDER FLOOR (supply 2 < floor 3;" <<<"$out"; then
  ok "disjoint startable supply collapses overlapping issues, subtracts open PR & claimed overlaps, and ignores changelog.d/"
else
  bad "disjoint startable supply (rc=$rc, $out)"
fi

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
