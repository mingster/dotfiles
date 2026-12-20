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
{"work_order": {"min_active": 12}}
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
  "work_order": {"min_active": 12},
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
  {"number": 1, "title": "Eligible one", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 2, "title": "In progress", "labels": [{"name": "ready-for-agent"}, {"name": "status:進行中"}], "assignees": []},
  {"number": 3, "title": "Blocked hold", "labels": [{"name": "ready-for-agent"}, {"name": "blocked"}], "assignees": []},
  {"number": 4, "title": "Assigned issue", "labels": [{"name": "ready-for-agent"}], "assignees": [{"login": "alice"}]},
  {"number": 5, "title": "Closed by PR body", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 6, "title": "Referenced by PR branch", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 7, "title": "Needs triage hold", "labels": [{"name": "ready-for-agent"}, {"name": "needs-triage"}], "assignees": []},
  {"number": 8, "title": "Eligible two", "labels": [{"name": "ready-for-agent"}, {"name": "P1"}], "assignees": []},
  {"number": 9, "title": "Same num as unrelated PR and cross-repo ref", "labels": [{"name": "ready-for-agent"}], "assignees": []},
  {"number": 10, "title": "Closed with full repo ref", "labels": [{"name": "ready-for-agent"}], "assignees": []}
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
  {"number": 21, "title": "Beta ready", "labels": [{"name": "ready-for-agent"}], "assignees": []}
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
if [ "$rc" -eq 1 ] && grep -qF "backlog floor: 4 unassigned ready-for-agent across 2 repo(s) (floor 12, target 15)" <<<"$out"; then
  ok "counts 4 eligible issues across deduplicated repos and exits 1 under floor 12"
else
  bad "under floor count (rc=$rc, $out)"
fi
if grep -qF "STATUS: UNDER FLOOR" <<<"$out" && grep -qF "/to-tickets" <<<"$out" && grep -qF ">= 15" <<<"$out"; then
  ok "reports UNDER FLOOR status with /to-tickets and target 15"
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

# Config work_order.min_active drives default floor when --floor is omitted
cat >"$TMP/config-low.json" <<'JSON'
{
  "work_order": {"min_active": 3},
  "issue_scan": {"repos": ["acme/alpha"]}
}
JSON
run --config "$TMP/config-low.json"
if [ "$rc" -eq 0 ] && grep -qF "(floor 3, target 15)" <<<"$out"; then
  ok "reads work_order.min_active from config"
else
  bad "config min_active (rc=$rc, $out)"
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

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
