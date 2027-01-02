#!/usr/bin/env bash
# Tests for script/check-pr-body.sh (#1676): the pr-body-gate check, run before a PR opens.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
SCRIPT="$ROOT/script/check-pr-body.sh"
TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT
pass=0 fail=0
cd "$TMP" || exit 1  # outside any checkout, so no branch diff applies unless a case sets one up
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

good() {
  cat <<'B'
Closes #5

Builder: agent=claude model=claude-sonnet-5-5

## Self-check
$ bash script/checks-local.sh 2>&1 | tail -3
all checks passed
B
}
run() { out=$(bash "$SCRIPT" "$@" 2>&1); rc=$?; }

# Stub gh (#2334): every body closes an issue, so the acceptance check always reads it. An issue
# lookup prints $TMP/issue-<n>.md for the body (empty when absent), and fails when $TMP/gh-fail exists.
mkdir "$TMP/bin"
cat >"$TMP/bin/gh" <<EOS
#!/usr/bin/env bash
echo "\$*" >>"$TMP/gh.args"
[ -e "$TMP/gh-fail" ] && { echo "HTTP 502" >&2; exit 1; }
n=\${2##*/}
case "\$*" in
  *".body"*) [ -f "$TMP/issue-\$n.md" ] && cat "$TMP/issue-\$n.md"; exit 0 ;;
  *) echo "\$n" ;;
esac
EOS
chmod +x "$TMP/bin/gh"
PATH="$TMP/bin:$PATH"

good >"$TMP/good.md"
run "$TMP/good.md"
[ "$rc" -eq 0 ] && ok "a full body passes" || bad "full body (rc=$rc, $out)"

grep -v '^## Self-check' "$TMP/good.md" >"$TMP/nosc.md"
run "$TMP/nosc.md"
if [ "$rc" -eq 1 ] && grep -qF "## Self-check" <<<"$out"; then ok "a body with no Self-check heading is refused and names the section"; else bad "no Self-check (rc=$rc, $out)"; fi

sed '/^\$ bash/d;/^all checks/d' "$TMP/good.md" >"$TMP/empty.md"
run "$TMP/empty.md"
if [ "$rc" -eq 1 ] && grep -qF "## Self-check" <<<"$out" && grep -qi "command" <<<"$out"; then ok "an empty Self-check is refused"; else bad "empty Self-check (rc=$rc, $out)"; fi

grep -v '^Builder:' "$TMP/good.md" >"$TMP/nob.md"
run "$TMP/nob.md"
if [ "$rc" -eq 1 ] && grep -qF "Builder:" <<<"$out"; then ok "a body with no Builder line is refused and names it"; else bad "no Builder (rc=$rc, $out)"; fi

run --issue 5 "$TMP/good.md"
[ "$rc" -eq 0 ] && ok "--issue with its closing line passes" || bad "--issue pass (rc=$rc, $out)"
run --issue 6 "$TMP/good.md"
if [ "$rc" -eq 1 ] && grep -qF "Closes #6" <<<"$out"; then ok "--issue without its closing line is refused"; else bad "--issue 6 (rc=$rc, $out)"; fi

run --issue '#6' "$TMP/good.md"
[ "$rc" -eq 1 ] && ok "--issue '#6' is read as 6 and refused without its closing line" || bad "hash issue (rc=$rc, $out)"
run --issue abc "$TMP/good.md"
[ "$rc" -eq 2 ] && ok "a non numeric --issue is a usage error" || bad "abc (rc=$rc)"

# --title runs check-pr-body-issues.sh (#1688): a body that skips a title issue fails.
run --title "fix: thing (#5)" "$TMP/good.md"
[ "$rc" -eq 0 ] && ok "--title whose issue the body closes passes" || bad "title pass (rc=$rc, $out)"
run --title "fix: thing (#5) (#7)" "$TMP/good.md"
if [ "$rc" -eq 1 ] && grep -qF "#7" <<<"$out"; then ok "--title naming an issue the body skips is refused"; else bad "title skip (rc=$rc, $out)"; fi

: >"$TMP/gh.args"
run --title "fix: thing (#5)" --repo o/r "$TMP/good.md"
if [ "$rc" -eq 0 ] && grep -qF "repos/o/r/issues/5" "$TMP/gh.args"; then ok "--repo is passed to the issue lookup"; else bad "--repo (rc=$rc, $(cat "$TMP/gh.args"))"; fi

# #1882: --diff turns on the Readers: rule, --asked no the Decisions: rule.
cat >"$TMP/shared.diff" <<'D'
diff --git a/lib/shared.py b/lib/shared.py
--- a/lib/shared.py
+++ b/lib/shared.py
@@ -1,2 +1,2 @@ def shared(x):
-    return x
+    return x + 1
D
run --diff "$TMP/shared.diff" "$TMP/good.md"
if [ "$rc" -eq 1 ] && grep -qF "Readers:" <<<"$out" && grep -qF "shared" <<<"$out"; then ok "--diff changing a shared function refuses a body without Readers:"; else bad "--diff no Readers (rc=$rc, $out)"; fi
{ cat "$TMP/good.md"; printf '\nReaders:\n- shared: script/tests/test_shared.py covers both callers\n'; } >"$TMP/readers.md"
run --diff "$TMP/shared.diff" "$TMP/readers.md"
[ "$rc" -eq 0 ] && ok "--diff with a Readers: section naming the function passes" || bad "--diff Readers (rc=$rc, $out)"
run --asked no "$TMP/good.md"
if [ "$rc" -eq 1 ] && grep -qF "Decisions:" <<<"$out"; then ok "--asked no refuses a body without Decisions:"; else bad "--asked no (rc=$rc, $out)"; fi
run --asked yes "$TMP/good.md"
[ "$rc" -eq 0 ] && ok "--asked yes needs no Decisions:" || bad "--asked yes (rc=$rc, $out)"
run --asked maybe "$TMP/good.md"
[ "$rc" -eq 2 ] && ok "--asked other than yes or no is a usage error" || bad "--asked maybe (rc=$rc)"

# With no --diff, a checkout's branch diff against origin/main is the diff (the PR is not open yet).
g() { git -C "$TMP/repo" -c user.name=t -c user.email=t@example.test "$@" >/dev/null 2>&1; }
git init -q --bare "$TMP/origin.git"
git init -q -b main "$TMP/repo"
mkdir "$TMP/repo/lib"
printf 'def shared(x):\n    a = x\n    b = a\n    c = b\n    return c\n' >"$TMP/repo/lib/shared.py"
g add -A; g commit -m base; g remote add origin "$TMP/origin.git"; g push origin main; g fetch origin
g checkout -b feat
printf 'def shared(x):\n    a = x\n    b = a\n    c = b\n    return c + 1\n' >"$TMP/repo/lib/shared.py"
g commit -am change
out=$(cd "$TMP/repo" && bash "$SCRIPT" "$TMP/good.md" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "Readers:" <<<"$out"; then ok "no --diff: the branch diff against origin/main turns on Readers:"; else bad "git default diff (rc=$rc, $out)"; fi
out=$(cd "$TMP/repo" && bash "$SCRIPT" "$TMP/readers.md" 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "no --diff: a Readers: section passes the branch diff" || bad "git default Readers (rc=$rc, $out)"

# #2065: a "# perf-paths:" line in the checkout's head-checks.conf asks for a Perf: line.
mkdir -p "$TMP/repo/.agents"
echo '# perf-paths: web/src/' >"$TMP/repo/.agents/head-checks.conf"
printf 'diff --git a/web/src/a.ts b/web/src/a.ts\n+x\n' >"$TMP/web.diff"
out=$(cd "$TMP/repo" && bash "$SCRIPT" --diff "$TMP/web.diff" "$TMP/good.md" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "because the diff touches web/src/a.ts" <<<"$out"; then ok "a perf path without Perf: is refused"; else bad "perf refused (rc=$rc, $out)"; fi
{ cat "$TMP/good.md"; printf '\nPerf: n/a: no data reads changed\n'; } >"$TMP/perf.md"
out=$(cd "$TMP/repo" && bash "$SCRIPT" --diff "$TMP/web.diff" "$TMP/perf.md" 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "a Perf: line passes a perf path" || bad "perf pass (rc=$rc, $out)"
# #2070: run from outside the target checkout.
run --repo-dir "$TMP/repo" --diff "$TMP/web.diff" "$TMP/good.md"
if [ "$rc" -eq 1 ] && grep -qF "because the diff touches web/src/a.ts" <<<"$out"; then ok "--repo-dir from outside the checkout refuses a missing Perf:"; else bad "repo-dir perf (rc=$rc, $out)"; fi
run --repo-dir "$TMP/repo" "$TMP/good.md"
if [ "$rc" -eq 1 ] && grep -qF "Readers:" <<<"$out"; then ok "--repo-dir without --diff reads the target checkout's branch diff"; else bad "repo-dir diff (rc=$rc, $out)"; fi
run --repo-dir "$TMP/nowhere" "$TMP/good.md"
[ "$rc" -eq 2 ] && ok "a missing --repo-dir is a usage error" || bad "repo-dir missing (rc=$rc)"

# #2334: each acceptance box of the linked issue needs its own ## Self-check list entry.
cat >"$TMP/issue-5.md" <<'I'
## Problem
text

## Acceptance
- [ ] `script/check-pr-body.sh` refuses a missing box, naming it.
- [x] The changelog fragment is added.

```
- [ ] fenced box is not acceptance
```

## Out of scope
- [ ] not an acceptance box
I
self() { { good | sed '/^## Self-check/,$d'; echo '## Self-check'; cat; } >"$TMP/sc.md"; }
printf -- '- nothing about boxes\n$ x\ny\n' | self
run "$TMP/sc.md"
if [ "$rc" -eq 1 ] && grep -qF 'acceptance lines of #5' <<<"$out" && grep -qF -- '- `script/check-pr-body.sh` refuses a missing box, naming it.' <<<"$out" \
  && grep -qF -- '- The changelog fragment is added.' <<<"$out" && ! grep -q 'fenced box\|not an acceptance' <<<"$out"; then
  ok "both missing boxes are refused and named, fenced and other-section boxes are not"; else bad "missing both (rc=$rc, $out)"; fi
printf -- '- script/check-pr-body.sh refuses a missing box: ok\n$ x\ny\n' | self
run "$TMP/sc.md"
if [ "$rc" -eq 1 ] && grep -qF 'The changelog fragment' <<<"$out" && ! grep -qF 'refuses a missing box' <<<"$out"; then ok "one missing box is refused alone"; else bad "one missing (rc=$rc, $out)"; fi
printf -- '- [x] **`script/check-pr-body.sh`** refuses a missing box! (`bash script/check-pr-body.test.sh` -> passed)\n1. The changelog\n   fragment is added: n/a: static file in changelog.d/x.md\n\n$ x\ny\n' | self
run "$TMP/sc.md"
[ "$rc" -eq 0 ] && ok "all boxes matched through markup, punctuation and a wrapped continuation line" || bad "all matched (rc=$rc, $out)"
printf -- '- script/check-pr-body.sh refuses a missing box and the changelog fragment is added\n$ x\ny\n' | self
run "$TMP/sc.md"
[ "$rc" -eq 1 ] && grep -qF 'acceptance lines of #5' <<<"$out" && [ "$(grep -c '^  - ' <<<"$out")" -eq 1 ] && ok "one entry holding every box prefix satisfies only one box" || bad "single entry (rc=$rc, $out)"
printf -- '```\n- script/check-pr-body.sh refuses a missing box\n- the changelog fragment is added\n```\n$ x\ny\n' | self
{ cat "$TMP/sc.md"; printf '\n## Readers\n- script/check-pr-body.sh refuses a missing box\n- the changelog fragment is added\n'; } >"$TMP/sc2.md"
run "$TMP/sc2.md"
[ "$rc" -eq 1 ] && grep -qF 'acceptance lines of #5' <<<"$out" && [ "$(grep -c '^  - ' <<<"$out")" -eq 2 ] && ok "bullets inside a fence or outside ## Self-check do not count" || bad "fenced/outside (rc=$rc, $out)"
printf '## Acceptance\n- [ ] the gate refuses bad bodies\n- [ ] the gate refuses bad titles\n' >"$TMP/issue-5.md"
printf -- '- the gate refuses bad bodies and titles\n$ x\ny\n' | self
run "$TMP/sc.md"
[ "$rc" -eq 1 ] && grep -qF 'acceptance lines of #5' <<<"$out" && [ "$(grep -c '^  - ' <<<"$out")" -eq 1 ] && ok "two boxes with the same 4-word prefix need two entries" || bad "dup one entry (rc=$rc, $out)"
printf -- '- the gate refuses bad: bodies (`bash script/check-pr-body.test.sh` -> ok)\n- the gate refuses bad: titles (`bash script/check-pr-body.test.sh` -> ok)\n$ x\ny\n' | self
run "$TMP/sc.md"
[ "$rc" -eq 0 ] && ok "two boxes with the same 4-word prefix pass with two entries" || bad "dup two entries (rc=$rc, $out)"
printf -- '- the gate refuses bad: bodies (`bash script/check-pr-body.test.sh` -> ok)\n\t- the gate refuses bad: titles (`bash script/check-pr-body.test.sh` -> ok)\n$ x\ny\n' | self
run "$TMP/sc.md"
[ "$rc" -eq 0 ] && ok "a tab-indented list item starts its own entry" || bad "tab item (rc=$rc, $out)"
: >"$TMP/gh.args"
run "$TMP/good.md"
grep -qF 'repos/{owner}/{repo}/issues/5' "$TMP/gh.args" && ok "a plain Closes #5 reads the current repo's issue" || bad "default repo ($(cat "$TMP/gh.args"))"
printf '## Acceptance\n- [ ] alpha beta\n- [ ] alpha beta gamma delta\n' >"$TMP/issue-5.md"
printf -- '- alpha beta gamma delta: n/a: verified by fixture\n- alpha beta: n/a: verified by fixture\n$ x\ny\n' | self
run "$TMP/sc.md"
[ "$rc" -eq 0 ] && ok "a shorter key does not starve a longer one" || bad "starve (rc=$rc, $out)"
run --issue 5 "$TMP/good.md"
if [ "$rc" -eq 1 ] && grep -qF 'alpha beta' <<<"$out"; then ok "--issue reads that issue's acceptance"; else bad "--issue acceptance (rc=$rc, $out)"; fi
: >"$TMP/gh.args"
sed 's/^Closes #5/Fixes o2\/r2#5/' "$TMP/good.md" >"$TMP/qual.md"
run "$TMP/qual.md"
if [ "$rc" -eq 1 ] && grep -qF 'repos/o2/r2/issues/5' "$TMP/gh.args"; then ok "a qualified directive reads that repo's issue"; else bad "qualified (rc=$rc, $(cat "$TMP/gh.args"))"; fi
touch "$TMP/gh-fail"
run "$TMP/good.md"
if [ "$rc" -eq 1 ] && grep -qF 'cannot read issue #5 (gh api failed)' <<<"$out"; then ok "a failed issue lookup fails closed and names #5"; else bad "gh fail (rc=$rc, $out)"; fi
grep -v '^Builder:' "$TMP/good.md" >"$TMP/nob2.md"
: >"$TMP/gh.args"
run "$TMP/nob2.md"
if [ "$rc" -eq 1 ] && grep -qF "Builder:" <<<"$out" && [ ! -s "$TMP/gh.args" ]; then ok "pr-body-gate refuses before any gh call"; else bad "gate first (rc=$rc, $out)"; fi
rm -f "$TMP/gh-fail" "$TMP/issue-5.md"

# #2353: /bin/bash (3.2 on macOS) runs check-pr-body.sh with zero syntax error and enforces acceptance.
printf '## Acceptance\n- [ ] alpha beta gamma delta\n' >"$TMP/issue-5.md"
printf -- '- alpha beta gamma delta: `bash script/check-pr-body.test.sh` -> ok\n$ x\ny\n' | self
out=$(/bin/bash "$SCRIPT" "$TMP/sc.md" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then ok "/bin/bash runs check-pr-body.sh cleanly with zero syntax error"; else bad "/bin/bash pass (rc=$rc, $out)"; fi
out=$(/bin/bash "$SCRIPT" "$TMP/good.md" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -qF 'acceptance lines of #5' <<<"$out" && ! grep -Eqi 'syntax error|unexpected EOF' <<<"$out"; then
  ok "/bin/bash executes the #2334 acceptance check on a missing box"; else bad "/bin/bash refuse (rc=$rc, $out)"; fi
rm -f "$TMP/issue-5.md"

# #2741: without --branch, check-pr-body.sh auto-detects the checked-out branch from --repo-dir and refuses a mismatch.
g checkout -b mingster/issue-42
out=$(bash "$SCRIPT" --repo-dir "$TMP/repo" "$TMP/readers.md" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "branch mingster/issue-42 is for issue #42 but the body closes #5" <<<"$out"; then
  ok "no --branch: auto-detected issue branch refuses a mismatched closing line"; else bad "auto branch mismatch (rc=$rc, $out)"; fi
sed 's/^Closes #5/Closes #42/' "$TMP/readers.md" >"$TMP/readers-42.md"
: >"$TMP/issue-42.md"
out=$(bash "$SCRIPT" --repo-dir "$TMP/repo" "$TMP/readers-42.md" 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "no --branch: auto-detected issue branch passes when closing #42" || bad "auto branch match (rc=$rc, $out)"
out=$(bash "$SCRIPT" --repo-dir "$TMP/repo" --branch feat-override "$TMP/readers.md" 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "explicit --branch overrides the checked-out branch" || bad "branch override (rc=$rc, $out)"
g checkout feat
rm -f "$TMP/issue-42.md" "$TMP/readers-42.md"

# #2820: bare Refs #<N> on <user>/issue-<N> still fails, and the refusal names both fixes.
sed 's/^Closes #5/Refs #42/' "$TMP/good.md" >"$TMP/refs-42.md"
run --branch mingster/issue-42 "$TMP/refs-42.md"
if [ "$rc" -eq 1 ] && grep -qF "the body needs Closes #42" <<<"$out" && grep -qF "(a) if this PR finishes #42, write Closes #42" <<<"$out" \
  && grep -qF "Closes #<child> plus Refs #42 followed by the concrete follow-up work" <<<"$out" && grep -qF "Refs #42 alone never passes" <<<"$out"; then
  ok "bare Refs #42 on mingster/issue-42 is refused with both fixes named"; else bad "refs hint (rc=$rc, $out)"; fi
rm -f "$TMP/refs-42.md"

# #2741: refusal hint names Readers:, Perf:, and Decisions: alongside the core sections.
run "$TMP/nosc.md"
if [ "$rc" -eq 1 ] && grep -qF "Readers:" <<<"$out" && grep -qF "Perf:" <<<"$out" && grep -qF "Decisions:" <<<"$out"; then
  ok "refusal hint names Readers:, Perf:, and Decisions:"; else bad "refusal hint (rc=$rc, $out)"; fi

# #3269: top-level Python edits ignore def hunk headers; inline Readers: stops at sibling metadata labels.
cat >"$TMP/py-top-level.diff" <<'D'
diff --git a/lib/guard.py b/lib/guard.py
--- a/lib/guard.py
+++ b/lib/guard.py
@@ -40,4 +40,4 @@ def check_command(command):
 OTHER = 1
-MUGGLE_SKILLS = {"a"}
+MUGGLE_SKILLS = {"a", "unslop"}
D
run --diff "$TMP/py-top-level.diff" "$TMP/good.md"
[ "$rc" -eq 0 ] && ok "top-level Python edit under def hunk header requires no Readers:" || bad "py top-level (rc=$rc, $out)"
{ cat "$TMP/good.md"; printf '\nReaders: shared is covered by script/tests/test_shared.py\nPerf: n/a: no data reads changed\nMobile parity: n/a (dotfiles)\nDecisions: none\n'; } >"$TMP/readers-sibling.md"
run --diff "$TMP/shared.diff" "$TMP/readers-sibling.md"
[ "$rc" -eq 0 ] && ok "inline Readers: followed directly by sibling metadata labels passes" || bad "readers sibling (rc=$rc, $out)"
{ cat "$TMP/good.md"; printf '\nReaders:\nshared: caller only\nPerf: n/a: no data reads changed\nMobile parity: n/a (dotfiles)\n'; } >"$TMP/readers-bare-sibling.md"
run --diff "$TMP/shared.diff" "$TMP/readers-bare-sibling.md"
refusal_line=$(head -1 <<<"$out")
if [ "$rc" -eq 1 ] && grep -qF "shared: caller only" <<<"$refusal_line" && ! grep -qF "Perf:" <<<"$refusal_line" && ! grep -qF "Mobile parity:" <<<"$refusal_line"; then
  ok "bare Readers: item before sibling metadata labels still fails without flagging sibling labels"; else bad "readers bare sibling (rc=$rc, $out)"; fi
rm -f "$TMP/py-top-level.diff" "$TMP/readers-sibling.md" "$TMP/readers-bare-sibling.md"

# #3308: when the target checkout has bin/check-mobile-parity.ts (or web/bin/check-mobile-parity.ts),
# bun is installed, and the diff touches mobile or Store Admin paths, check-pr-body.sh runs it on the draft body.
mkdir -p "$TMP/bun-bin"
cat >"$TMP/bun-bin/bun" <<EOS
#!/usr/bin/env bash
printf '%s | %s\n' "\$PWD" "\$*" >>"$TMP/bun.log"
script_arg=\${1:-}
[ "\$script_arg" = "bin/check-mobile-parity.ts" ] || { echo "unexpected script: \$script_arg" >&2; exit 2; }
base_arg="" head_arg="" body_arg=""
shift
while [ \$# -gt 0 ]; do
  case "\$1" in
    --base) base_arg=\${2:-}; shift 2 ;;
    --head) head_arg=\${2:-}; shift 2 ;;
    --body) body_arg=\${2:-}; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "\$base_arg" ] && [ "\$head_arg" = "HEAD" ] && [ -f "\$body_arg" ] || { echo "missing flags" >&2; exit 2; }
if grep -qE '^Mobile parity: (paired|deferred) #[0-9]+[[:space:]]*\$' "\$body_arg"; then
  echo "Mobile parity line found"
  exit 0
fi
echo "web-only does not cover ios/App/Model.swift: this change touches mobile code." >&2
exit 1
EOS
chmod +x "$TMP/bun-bin/bun"
PATH_WITH_BUN="$TMP/bun-bin:$PATH"
PATH_NO_BUN=$(python3 -c 'import os; print(":".join(d for d in os.environ["PATH"].split(":") if d and not os.path.isfile(os.path.join(d, "bun"))))')

gp() { git -C "$TMP/parity-repo" -c user.name=t -c user.email=t@example.test "$@" >/dev/null 2>&1; }
git init -q --bare "$TMP/parity-origin.git"
git init -q -b main "$TMP/parity-repo"
mkdir -p "$TMP/parity-repo/docs" "$TMP/parity-repo/web"
echo "base" >"$TMP/parity-repo/docs/notes.md"
gp add -A; gp commit -m base; gp remote add origin "$TMP/parity-origin.git"; gp push origin main; gp fetch origin
parity_base=$(git -C "$TMP/parity-repo" rev-parse origin/main)

{ cat "$TMP/good.md"; printf '\nMobile parity: web-only (wrong for mobile)\n'; } >"$TMP/parity-bad.md"
{ cat "$TMP/good.md"; printf '\nMobile parity: deferred #99\n'; } >"$TMP/parity-good.md"

# Negative path 1: mobile diff without check-mobile-parity.ts skips cleanly without invoking bun.
gp checkout -b ios-change
mkdir -p "$TMP/parity-repo/ios/App"
echo "struct Model {}" >"$TMP/parity-repo/ios/App/Model.swift"
gp add -A; gp commit -m "add ios model"
: >"$TMP/bun.log"
out=$(PATH="$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo" "$TMP/parity-bad.md" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ] && [ ! -s "$TMP/bun.log" ]; then
  ok "mobile diff in repo without check-mobile-parity.ts skips without invoking bun"
else
  bad "no parity script (rc=$rc, out=$out, bun=$(cat "$TMP/bun.log"))"
fi

# #3636: a repo without check-mobile-parity.ts prints nothing new on missing bun, missing merge base, or failed git diff.
real_git=$(command -v git)
mkdir -p "$TMP/git-diff-fail"
cat >"$TMP/git-diff-fail/git" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *" diff --name-only "*) exit 1 ;;
esac
exec "$real_git" "\$@"
EOS
chmod +x "$TMP/git-diff-fail/git"

PATH="$PATH_NO_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo" "$TMP/parity-bad.md" >"$TMP/p.out" 2>"$TMP/p.err"; rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$TMP/p.out" ] && [ ! -s "$TMP/p.err" ]; then
  ok "repo without check-mobile-parity.ts prints nothing new when bun is missing"
else
  bad "no parity script + no bun (rc=$rc, out=$(cat "$TMP/p.out"), err=$(cat "$TMP/p.err"))"
fi

PATH="$TMP/git-diff-fail:$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo" "$TMP/parity-bad.md" >"$TMP/p.out" 2>"$TMP/p.err"; rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$TMP/p.out" ] && [ ! -s "$TMP/p.err" ]; then
  ok "repo without check-mobile-parity.ts prints nothing new when git diff fails"
else
  bad "no parity script + git diff fail (rc=$rc, out=$(cat "$TMP/p.out"), err=$(cat "$TMP/p.err"))"
fi

git init -q -b main "$TMP/no-parity-nobase"
echo "base" >"$TMP/no-parity-nobase/a.txt"
git -C "$TMP/no-parity-nobase" -c user.name=t -c user.email=t@example.test add -A >/dev/null 2>&1
git -C "$TMP/no-parity-nobase" -c user.name=t -c user.email=t@example.test commit -m base >/dev/null 2>&1
PATH="$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/no-parity-nobase" "$TMP/parity-bad.md" >"$TMP/p.out" 2>"$TMP/p.err"; rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$TMP/p.out" ] && [ ! -s "$TMP/p.err" ]; then
  ok "repo without check-mobile-parity.ts prints nothing new when merge base is missing"
else
  bad "no parity script + no merge base (rc=$rc, out=$(cat "$TMP/p.out"), err=$(cat "$TMP/p.err"))"
fi

# Negative path 2: checker present, diff touches only unrelated files -> skips without invoking bun.
gp checkout -b docs-only origin/main
mkdir -p "$TMP/parity-repo/bin"
echo "// stub" >"$TMP/parity-repo/bin/check-mobile-parity.ts"
echo "updated" >>"$TMP/parity-repo/docs/notes.md"
gp add -A; gp commit -m "docs only"
: >"$TMP/bun.log"
out=$(PATH="$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo" "$TMP/parity-bad.md" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ] && [ ! -s "$TMP/bun.log" ]; then
  ok "unrelated diff with check-mobile-parity.ts skips without invoking bun"
else
  bad "unrelated diff (rc=$rc, out=$out, bun=$(cat "$TMP/bun.log"))"
fi

# Positive fail + pass paths with bin/check-mobile-parity.ts (and relative body path + before gh call).
gp checkout ios-change
mkdir -p "$TMP/parity-repo/bin"
echo "// stub" >"$TMP/parity-repo/bin/check-mobile-parity.ts"
gp add bin/check-mobile-parity.ts; gp commit -m "add parity script"
: >"$TMP/bun.log"
: >"$TMP/gh.args"
out=$(cd "$TMP" && PATH="$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo" parity-bad.md 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "web-only does not cover ios/App/Model.swift" <<<"$out" \
  && grep -qF "$TMP/parity-repo | bin/check-mobile-parity.ts --base $parity_base --head HEAD --body $TMP/parity-bad.md" "$TMP/bun.log" \
  && [ ! -s "$TMP/gh.args" ]; then
  ok "mobile diff with invalid Mobile parity fails with checker error before gh call"
else
  bad "mobile fail (rc=$rc, out=$out, bun=$(cat "$TMP/bun.log"), gh=$(cat "$TMP/gh.args"))"
fi

: >"$TMP/bun.log"
out=$(cd "$TMP" && PATH="$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo" parity-good.md 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ] && [ -s "$TMP/bun.log" ]; then
  ok "mobile diff with valid Mobile parity passes cleanly"
else
  bad "mobile pass (rc=$rc, out=$out, bun=$(cat "$TMP/bun.log"))"
fi

# Subdirectory --repo-dir still resolves the repo root's bin/check-mobile-parity.ts.
: >"$TMP/bun.log"
out=$(PATH="$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo/web" "$TMP/parity-bad.md" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "web-only does not cover ios/App/Model.swift" <<<"$out"; then
  ok "--repo-dir pointing to a subdir still invokes root bin/check-mobile-parity.ts"
else
  bad "subdir repo-dir (rc=$rc, out=$out)"
fi

# #3636: in a repo with check-mobile-parity.ts, missing bun, missing merge base, or failed git diff
# prints one line on stderr saying mobile parity did not run and why, without changing the exit code.
PATH="$PATH_NO_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo" "$TMP/parity-bad.md" >"$TMP/p.out" 2>"$TMP/p.err"; rc=$?
err_lines=$(wc -l <"$TMP/p.err" | tr -d ' ')
if [ "$rc" -eq 0 ] && [ ! -s "$TMP/p.out" ] && [ "$err_lines" -eq 1 ] \
  && grep -qi 'mobile parity' "$TMP/p.err" && grep -qi 'skipped' "$TMP/p.err" && grep -qi 'bun' "$TMP/p.err"; then
  ok "missing bun in parity repo prints one stderr notice and keeps exit 0"
else
  bad "no bun notice (rc=$rc, lines=$err_lines, out=$(cat "$TMP/p.out"), err=$(cat "$TMP/p.err"))"
fi

git init -q -b main "$TMP/parity-nobase"
mkdir -p "$TMP/parity-nobase/bin" "$TMP/parity-nobase/ios/App"
echo "// stub" >"$TMP/parity-nobase/bin/check-mobile-parity.ts"
echo "struct Model {}" >"$TMP/parity-nobase/ios/App/Model.swift"
git -C "$TMP/parity-nobase" -c user.name=t -c user.email=t@example.test add -A >/dev/null 2>&1
git -C "$TMP/parity-nobase" -c user.name=t -c user.email=t@example.test commit -m base >/dev/null 2>&1
: >"$TMP/bun.log"
PATH="$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-nobase" "$TMP/parity-bad.md" >"$TMP/p.out" 2>"$TMP/p.err"; rc=$?
err_lines=$(wc -l <"$TMP/p.err" | tr -d ' ')
if [ "$rc" -eq 0 ] && [ ! -s "$TMP/p.out" ] && [ "$err_lines" -eq 1 ] && [ ! -s "$TMP/bun.log" ] \
  && grep -qi 'mobile parity' "$TMP/p.err" && grep -qi 'skipped' "$TMP/p.err" && grep -qi 'merge base' "$TMP/p.err"; then
  ok "missing merge base in parity repo prints one stderr notice and keeps exit 0"
else
  bad "no merge base notice (rc=$rc, lines=$err_lines, out=$(cat "$TMP/p.out"), err=$(cat "$TMP/p.err"))"
fi

: >"$TMP/bun.log"
PATH="$TMP/git-diff-fail:$PATH_WITH_BUN" /bin/bash "$SCRIPT" --repo-dir "$TMP/parity-repo" "$TMP/parity-bad.md" >"$TMP/p.out" 2>"$TMP/p.err"; rc=$?
err_lines=$(wc -l <"$TMP/p.err" | tr -d ' ')
if [ "$rc" -eq 0 ] && [ ! -s "$TMP/p.out" ] && [ "$err_lines" -eq 1 ] && [ ! -s "$TMP/bun.log" ] \
  && grep -qi 'mobile parity' "$TMP/p.err" && grep -qi 'skipped' "$TMP/p.err" && grep -qi 'git diff' "$TMP/p.err"; then
  ok "failed git diff in parity repo prints one stderr notice and keeps exit 0 (/bin/bash)"
else
  bad "git diff fail notice (rc=$rc, lines=$err_lines, out=$(cat "$TMP/p.out"), err=$(cat "$TMP/p.err"))"
fi

# Fallback layout web/bin/check-mobile-parity.ts + Store Admin path (web/src/actions/storeAdmin/*).
gp checkout -b store-admin origin/main
mkdir -p "$TMP/parity-repo/web/bin" "$TMP/parity-repo/web/src/actions/storeAdmin"
echo "// stub" >"$TMP/parity-repo/web/bin/check-mobile-parity.ts"
echo "export const x = 1;" >"$TMP/parity-repo/web/src/actions/storeAdmin/save.ts"
gp add -A; gp commit -m "storeAdmin action"
: >"$TMP/bun.log"
out=$(PATH="$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo" "$TMP/parity-bad.md" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "web-only does not cover" <<<"$out" \
  && grep -qF "$TMP/parity-repo/web | bin/check-mobile-parity.ts --base $parity_base --head HEAD --body $TMP/parity-bad.md" "$TMP/bun.log"; then
  ok "Store Admin diff with web/bin/check-mobile-parity.ts refuses invalid body"
else
  bad "storeAdmin fail (rc=$rc, out=$out, bun=$(cat "$TMP/bun.log"))"
fi
: >"$TMP/bun.log"
out=$(PATH="$PATH_WITH_BUN" bash "$SCRIPT" --repo-dir "$TMP/parity-repo" "$TMP/parity-good.md" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -s "$TMP/bun.log" ]; then
  ok "Store Admin diff with web/bin/check-mobile-parity.ts passes valid body"
else
  bad "storeAdmin pass (rc=$rc, out=$out, bun=$(cat "$TMP/bun.log"))"
fi

run "$TMP/missing.md"
[ "$rc" -eq 2 ] && ok "a missing file is a usage error" || bad "missing file (rc=$rc)"
run
[ "$rc" -eq 2 ] && ok "no arguments is a usage error" || bad "usage (rc=$rc)"

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
