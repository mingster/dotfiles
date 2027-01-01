#!/usr/bin/env bash
# Tests for worker-startup.sh: host-check (pull, pins, conditional bun install), --run delegation, role stamps, agent hooks.
# Red-green: failure modes and orca stubs before the happy path.
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
export FLEET_WATCH_LOG_PATH
# A claude start pins Claude settings (#2818): never the live Claude config of the shell running these tests.
export CLAUDE_CONFIG_DIR="$tmp/claude-config-unused"

# --- red: missing config (needs stub jq on PATH so we do not hit missing jq first) ---
set +e
out=$(PATH="$bin:$PATH" FLEET_PULL_CONFIG=/no/such.json bash "$script" --host-check 2>&1)
ec=$?
set -e
grep -q "missing config" <<<"$out" && ok || bad "missing config message"
[ "$ec" -ne 0 ] && ok || bad "missing config exits non-zero"
grep -q 'stub-gate-ran' "$tmp/run-order.log" && bad "stub gate must not run for --host-check" || ok

# PATH with only stub bin + usual system dirs (no brew/local) so a real asdf is not picked up
node_match_path() { # <stub_bin_dir> : echoes PATH; links jq/git into stub if missing from system dirs
  local stub sys need origin
  stub=$1
  sys="/usr/bin:/bin"
  mkdir -p "$stub"
  for need in jq git; do
    if PATH="$sys" command -v "$need" >/dev/null 2>&1; then
      continue
    fi
    origin=$(PATH="$bin:/usr/local/bin:/opt/homebrew/bin:$PATH" command -v "$need") || {
      echo "node_match_path: missing $need" >&2
      exit 99
    }
    ln -sf "$origin" "$stub/$need"
  done
  printf '%s:%s' "$stub" "$sys"
}

# Clean repo on main: host-check fast-forwards
clean="$tmp/clean"
clean_bare="$tmp/clean.git"
make_repo "$clean" "$clean_bare"
origin_commit "$clean_bare"
bare_tip=$(git --git-dir="$clean_bare" rev-parse refs/heads/main)
clean_before=$(git -C "$clean" rev-parse HEAD)
[ "$clean_before" != "$bare_tip" ] && ok || bad "fast-forward setup: clone HEAD should differ from bare tip ($clean_before vs $bare_tip)"
cat >"$tmp/fleet.json" <<EOF
{"hosts":[],"repos":["$clean"]}
EOF
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet.json" bash "$script" --host-check 2>"$tmp/h1.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "clean repo host-check exits 0 ($ec) $(cat "$tmp/h1.err")"
clean_head=$(git -C "$clean" rev-parse HEAD)
[ "$clean_head" = "$bare_tip" ] && ok || bad "fast-forward: HEAD $clean_head != bare origin $bare_tip"

# Dirty repo: must not fail the whole host-check (skip line); treat as ok for exit
dirty="$tmp/dirty"
dirty_bare="$tmp/dirty.git"
make_repo "$dirty" "$dirty_bare"
echo x >>"$dirty/README"
cat >"$tmp/fleet-dirty.json" <<EOF
{"hosts":[],"repos":["$clean","$dirty"]}
EOF
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet-dirty.json" bash "$script" --host-check >"$tmp/h2.out" 2>&1
ec=$?
set -e
grep -q "skip $dirty (dirty)" "$tmp/h2.out" && ok || bad "dirty skip logged"
[ "$ec" = 0 ] && ok || bad "dirty skip still exits 0"

# Not on main: skip
side="$tmp/side"
side_bare="$tmp/side.git"
make_repo "$side" "$side_bare"
git -C "$side" checkout -q -b other
cat >"$tmp/fleet2.json" <<EOF
{"hosts":[],"repos":["$side"]}
EOF
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet2.json" bash "$script" --host-check >"$tmp/h3.out" 2>&1
ec=$?
set -e
grep -q "skip $side" "$tmp/h3.out" && ok || bad "non-main skip"
[ "$ec" = 0 ] && ok || bad "non-main exits 0"

# Node pin: mismatch after asdf "install" still fails (stub node keeps wrong version)
pinned="$tmp/pinned"
pinned_bare="$tmp/pinned.git"
make_repo "$pinned" "$pinned_bare"
printf 'python 3.0.0\nnodejs 9.9.9\n' >"$pinned/.tool-versions"
git -C "$pinned" add .tool-versions
git -C "$pinned" commit -qm tv
git -C "$pinned" push -q
cat >"$tmp/fleet3.json" <<EOF
{"hosts":[],"repos":["$pinned"]}
EOF
cat >"$bin/node" <<'EOS'
#!/bin/sh
echo v1.0.0
EOS
chmod +x "$bin/node"
cat >"$bin/asdf" <<'EOS'
#!/usr/bin/env bash
set -e
if [ "$1" = list ] && [ "$2" = nodejs ]; then
  echo ' * 1.0.0'
  exit 0
fi
if [ "$1" = install ] || [ "$1" = local ] || [ "$1" = set ]; then
  exit 0
fi
exit 99
EOS
chmod +x "$bin/asdf"
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet3.json" bash "$script" --host-check 2>"$tmp/h4.err"
ec=$?
set -e
[ "$ec" -ne 0 ] && ok || bad "node pin mismatch should exit non-zero"
grep -q 'after pin fix' "$tmp/h4.err" && ok || bad "node pin mismatch should reach version recheck (after pin fix)"

# Second mismatch: asdf ok but node still wrong after fix attempt
cat >"$bin/node" <<'EOS'
#!/bin/sh
echo v1.0.0
EOS
cat >"$bin/asdf" <<'EOS'
#!/usr/bin/env bash
set -e
if [ "$1" = list ] && [ "$2" = nodejs ]; then
  echo ' * 9.9.9'
  exit 0
fi
if [ "$1" = install ] || [ "$1" = local ] || [ "$1" = set ]; then
  exit 0
fi
exit 99
EOS
chmod +x "$bin/asdf" "$bin/node"
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet3.json" bash "$script" --host-check 2>"$tmp/h4b.err"
ec=$?
set -e
[ "$ec" -ne 0 ] && ok || bad "node recheck failure should exit non-zero"
grep -q 'after pin fix' "$tmp/h4b.err" && ok || bad "recheck failure should mention after pin fix"

# Node matches pin: no asdf on PATH should still succeed
nodeok="$tmp/nodeok"
nodeok_bare="$tmp/nodeok.git"
make_repo "$nodeok" "$nodeok_bare"
printf 'nodejs 9.9.9\n' >"$nodeok/.tool-versions"
git -C "$nodeok" add .tool-versions
git -C "$nodeok" commit -qm tv
git -C "$nodeok" push -q
cat >"$tmp/fleet-nodeok.json" <<EOF
{"hosts":[],"repos":["$nodeok"]}
EOF
mini_stub="$tmp/mini-stub-bin"
mkdir -p "$mini_stub"
cat >"$mini_stub/node" <<'EOS'
#!/bin/sh
echo v9.9.9
EOS
chmod +x "$mini_stub/node"
nm_path=$(node_match_path "$mini_stub")
PATH="$nm_path" command -v asdf >/dev/null 2>&1 && bad "nodeok PATH should not expose asdf" || ok
set +e
PATH="$nm_path" FLEET_PULL_CONFIG="$tmp/fleet-nodeok.json" bash "$script" --host-check 2>"$tmp/h4c.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "node matches pin without asdf should exit 0 ($ec)"

# Fix node stub so pin matches (with asdf on PATH for later bun tests)
cat >"$bin/node" <<'EOS'
#!/bin/sh
echo v9.9.9
EOS
cat >"$bin/asdf" <<'EOS'
#!/usr/bin/env bash
set -e
if [ "$1" = list ] && [ "$2" = nodejs ]; then
  echo ' * 9.9.9'
  exit 0
fi
if [ "$1" = install ] || [ "$1" = local ] || [ "$1" = set ]; then
  exit 0
fi
exit 99
EOS
chmod +x "$bin/asdf" "$bin/node"
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet3.json" bash "$script" --host-check 2>"$tmp/h5.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "node pin satisfied exits 0 ($ec)"

# Bun pin + lockfile: install runs once, skipped second time with same hash
bunrepo="$tmp/bunrepo"
bun_bare="$tmp/bunrepo.git"
make_repo "$bunrepo" "$bun_bare"
printf '{"packageManager":"bun@1.0.0"}\n' >"$bunrepo/package.json"
printf 'lock-bytes\n' >"$bunrepo/bun.lock"
git -C "$bunrepo" add package.json bun.lock
git -C "$bunrepo" commit -qm pkg
git -C "$bunrepo" push -q
cat >"$tmp/fleet4.json" <<EOF
{"hosts":[],"repos":["$bunrepo"]}
EOF
write_bun_stub
export BUN_LOG="$tmp/bun.log"
: >"$BUN_LOG"
cat >"$bin/node" <<'EOS'
#!/bin/sh
echo v9.9.9
EOS
cat >"$bin/asdf" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$bin/asdf" "$bin/node"
mkdir -p "$tmp/home-bun"
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet4.json" HOME="$tmp/home-bun" bash "$script" --host-check 2>"$tmp/h6.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "bun host-check exits 0"
grep -q "install" "$BUN_LOG" && ok || bad "bun install ran"
lines1=$(wc -l <"$BUN_LOG" | tr -d ' ')
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet4.json" HOME="$tmp/home-bun" bash "$script" --host-check 2>>"$tmp/h6.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "second host-check exits 0"
lines2=$(wc -l <"$BUN_LOG" | tr -d ' ')
[ "$lines1" = "$lines2" ] && ok || bad "bun install skipped when lock unchanged ($lines1 vs $lines2)"
# A real node_modules stays while its lockfile is unchanged, and moves to retired/ (never deleted) once it changes.
chmod -R u+w "$bunrepo/node_modules"; rm -rf "$bunrepo/node_modules"; mkdir "$bunrepo/node_modules"; echo mine >"$bunrepo/node_modules/marker"
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet4.json" HOME="$tmp/home-bun" bash "$script" --host-check 2>>"$tmp/h6.err"
[ -d "$bunrepo/node_modules" ] && [ ! -L "$bunrepo/node_modules" ] && ok || bad "a real folder stays while the lockfile is unchanged"
printf 'lock-bytes 2\n' >"$bunrepo/bun.lock"
git -C "$bunrepo" commit -qam lock2
git -C "$bunrepo" push -q
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet4.json" HOME="$tmp/home-bun" bash "$script" --host-check 2>>"$tmp/h6.err"
[ -f "$bunrepo/node_modules/.node-modules-store-key" ] && ok || bad "a lockfile change clones into the real folder's place"
grep -qs mine "$tmp/home-bun/.node-modules-store/retired/"*/node_modules/marker && ok || bad "the real folder is kept in retired/"
unset BUN_LOG

# Root + web lockfiles: separate state per lock; install only in dirs whose lock changed
dual="$tmp/dual"
dual_bare="$tmp/dual.git"
make_repo "$dual" "$dual_bare"
mkdir -p "$dual/web"
printf '{"packageManager":"bun@1.0.0"}\n' >"$dual/package.json"
printf '{"packageManager":"bun@1.0.0"}\n' >"$dual/web/package.json"
printf 'lock-root\n' >"$dual/bun.lock"
printf 'lock-web\n' >"$dual/web/bun.lock"
git -C "$dual" add package.json web/package.json bun.lock web/bun.lock
git -C "$dual" commit -qm dual
git -C "$dual" push -q
cat >"$tmp/fleet-dual.json" <<EOF
{"hosts":[],"repos":["$dual"]}
EOF
export BUN_LOG="$tmp/bun-dual.log"
: >"$BUN_LOG"
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet-dual.json" HOME="$tmp/home-bun" bash "$script" --host-check 2>"$tmp/h7.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "dual-lock host-check exits 0"
dual_lines1=$(wc -l <"$BUN_LOG" | tr -d ' ')
[ "$dual_lines1" = 2 ] && ok || bad "dual lock first run: want 2 bun install lines ($dual_lines1)"
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet-dual.json" HOME="$tmp/home-bun" bash "$script" --host-check 2>>"$tmp/h7.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "dual lock second run exits 0"
dual_lines2=$(wc -l <"$BUN_LOG" | tr -d ' ')
[ "$dual_lines1" = "$dual_lines2" ] && ok || bad "dual lock unchanged skips install"
web_target1=$(cat "$dual/web/node_modules/.node-modules-store-key")
printf '\n' >>"$dual/web/bun.lock"
git -C "$dual" add web/bun.lock
git -C "$dual" commit -qm web-lock
git -C "$dual" push -q
set +e
PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet-dual.json" HOME="$tmp/home-bun" bash "$script" --host-check 2>>"$tmp/h7.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "dual lock web-only change exits 0"
dual_lines3=$(wc -l <"$BUN_LOG" | tr -d ' ')
[ "$dual_lines3" -eq $((dual_lines2 + 1)) ] && ok || bad "web lock change should add one install ($dual_lines2 -> $dual_lines3)"
last_install=$(tail -1 "$BUN_LOG")
grep -q "/dual-web/" <<<"$last_install" && ok || bad "last bun install should build the web store entry ($last_install)"
[ -f "$dual/web/node_modules/.node-modules-store-key" ] && ok || bad "web node_modules is a clone from the store"
# T6 (#2217): the lockfile change relinks the linked folder to a new entry; the old entry stays for its other users.
web_target2=$(cat "$dual/web/node_modules/.node-modules-store-key")
[ -n "$web_target1" ] && [ "$web_target2" != "$web_target1" ] && ok || bad "a lockfile change relinks to a new entry ($web_target1 -> $web_target2)"
[ -d "$tmp/home-bun/.node-modules-store/$web_target1" ] && ok || bad "the old entry stays after a relink"
unset BUN_LOG

setup_orca_fixtures

# Bad brief: refused by brief-lint before any start
bad_spec="$tmp/bad-spec.txt"
printf 'Do the task.\n' >"$bad_spec"
: >"$tmp/orca-lint.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-lint.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_bad_spec --spec "$bad_spec" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n1 --repo "path:$clean" 2>"$tmp/run-lint.err"
ec_lint=$?
set -e
[ "$ec_lint" -ne 0 ] && ok || bad "bad brief --run should exit non-zero"
grep -q 'brief-lint: missing Acceptance' "$tmp/run-lint.err" && ok || bad "bad brief stderr should include brief-lint output ($(cat "$tmp/run-lint.err"))"
grep -q 'brief-lint: missing Refs' "$tmp/run-lint.err" && bad "the title #1 supplies the Refs line, so lint must not report it missing" || ok
grep -q 'orchestration worker-start' "$tmp/orca-lint.log" && bad "orca should not worker-start when brief-lint fails" || ok

# 1328: a passing lint still shows its owner path warning on stderr
warn_spec="$tmp/warn-spec.txt"
{ cat "$spec_file"; printf '\n## Allowed files\n- .claude/settings.json\n'; } >"$warn_spec"
: >"$tmp/orca-warn.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-warn.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_warn --spec "$warn_spec" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n1 --repo "path:$clean" 2>"$tmp/run-warn.err"
set -e
grep -q 'brief-lint: warning: Allowed files names owner gated path .claude/settings.json' "$tmp/run-warn.err" && ok || bad "passing lint should print the owner path warning ($(cat "$tmp/run-warn.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-warn.log" && ok || bad "a warning must not stop the start ($(cat "$tmp/run-warn.err"))"

# 968: a brief with no Finish starts, and the spec the worker gets carries the fixed Finish block
nofin_spec="$tmp/nofin-spec.txt"
cat >"$nofin_spec" <<'EOS'
Refs #968
Role: fullstack-dev.
Grill approved: owner "go" 2026-12-02

## Acceptance
- [ ] Do the task.

## Allowed files
- src/example.sh

## Out of scope
Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOS
ws968_run() { # <log> <run id> <spec> -> exit code in ec_968, stderr in $tmp/run-968.err
  : >"$1"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$1" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    bash --noprofile --norc "$script" --run "$2" --spec "$3" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name n1 --repo "path:$clean" 2>"$tmp/run-968.err"
  ec_968=$?
  set -e
}
ws968_run "$tmp/orca-nofin.log" run_nofin "$nofin_spec"
[ "$ec_968" = 0 ] && ok || bad "brief with no Finish should start ($ec_968) $(cat "$tmp/run-968.err")"
grep -q 'orchestration worker-start' "$tmp/orca-nofin.log" && ok || bad "no-Finish brief should reach worker-start"
grep -q '## Finish' "$tmp/orca-nofin.log" && ok || bad "worker spec should carry a ## Finish block"
grep -q 'workspace-status in-review' "$tmp/orca-nofin.log" && ok || bad "worker spec Finish should set in-review when there is a PR"
grep -q 'workspace-status completed' "$tmp/orca-nofin.log" && ok || bad "worker spec Finish should set completed when there is no PR"
grep -q 'no pull request' "$tmp/orca-nofin.log" && ok || bad "worker spec Finish should name the no-PR case"
grep -q 'to run run_nofin' "$tmp/orca-nofin.log" && bad "worker spec Finish must not name the home run for worker_done (#1220)" || ok
grep -q 'without a `--run` flag' "$tmp/orca-nofin.log" && ok || bad "worker spec Finish should tell workers to send worker_done without --run (#1220)"
grep -q 'Builder: agent=claude model=claude-sonnet-5-5-medium' "$tmp/orca-nofin.log" && ok || bad "builder spec Finish should write the exact Builder agent and model line"
grep -q 'Builder: agent=<agent>' "$tmp/orca-nofin.log" && bad "builder spec Finish must not leave <agent> placeholder" || ok
grep -q '40 hex' "$tmp/orca-nofin.log" && bad "builder spec Finish should not demand a Self-review head sha" || ok
grep -q 'gh pr checks' "$tmp/orca-nofin.log" && ok || bad "builder spec Finish should wait for green checks"
grep -q 'pr-review.sh <pr> <head sha>' "$tmp/orca-nofin.log" && ok || bad "builder spec Finish should tell the builder to run pr-review.sh itself (#1675)"
grep -q 'PR body sections' "$tmp/orca-nofin.log" && grep -q 'check-pr-body.sh' "$tmp/orca-nofin.log" && ok || bad "builder spec Finish should list the PR body sections (#1676)"
grep -q 'hand the PR to fleet-watch' "$tmp/orca-nofin.log" && grep -q 'send `worker_done` at once' "$tmp/orca-nofin.log" && grep -q 'fleet-watch owns the Verdict and the merge' "$tmp/orca-nofin.log" && ok || bad "builder spec Finish should hand the PR to fleet-watch after green Checks and Review PASS (#2361)"
grep -q 'stay on the PR until it merges\|Total budget for the size is spent' "$tmp/orca-nofin.log" && bad "builder spec Finish must not keep the builder idle on the PR until the merge or the Total budget (#2361)" || ok
grep -q '^## Finish' "$nofin_spec" && bad "the original brief file should be untouched" || ok

# 1201: a brief with no Refs line gets "Refs #<issue>" from the title, in a copy. A written Refs form is left alone.
norefs_spec="$tmp/norefs-spec.txt"
sed '/^Refs #968$/d' "$nofin_spec" >"$norefs_spec"
ws968_run "$tmp/orca-norefs.log" run_norefs "$norefs_spec"
[ "$ec_968" = 0 ] && ok || bad "a brief with no Refs should start from the title ($ec_968) $(cat "$tmp/run-968.err")"
grep -q '^Refs #1$' "$tmp/orca-norefs.log" && ok || bad "worker spec should carry Refs #1 from the title"
grep -q 'Refs' "$norefs_spec" && bad "the original brief file should be untouched by the Refs injection" || ok
for form in 'Refs: #1' 'Refs a/b#1' 'Refs #1, other/repo#999'; do
  sed "s|^Refs #968\$|$form|" "$nofin_spec" >"$tmp/refsform.txt"
  ws968_run "$tmp/orca-refsform.log" run_refsform "$tmp/refsform.txt"
  [ "$ec_968" = 0 ] && ! grep -q '^Refs #1$' "$tmp/orca-refsform.log" && ok || bad "'$form' already names the started issue first, so none is injected ($ec_968) $(cat "$tmp/run-968.err")"
done
# 3430: guard-bash.py reads a builder's live Allowed files from the first Refs line, so the started issue goes first.
first_refs_of() { grep -m1 -E '^Refs:?[[:blank:]]' "$1" || true; }
for form in 'Refs other/repo#999' 'Refs #10' 'Refs: #7' 'Closes #7'; do
  sed "s|^Refs #968\$|$form|" "$nofin_spec" >"$tmp/refsform.txt"
  ws968_run "$tmp/orca-refsform.log" run_refsform "$tmp/refsform.txt"
  [ "$ec_968" = 0 ] && [ "$(first_refs_of "$tmp/orca-refsform.log")" = 'Refs #1' ] && ok \
    || bad "'$form' names another issue, so Refs #1 goes first ($ec_968, got '$(first_refs_of "$tmp/orca-refsform.log")') $(cat "$tmp/run-968.err")"
  grep -qxF "$form" "$tmp/orca-refsform.log" && grep -q '^Role: fullstack-dev\.$' "$tmp/orca-refsform.log" && ok \
    || bad "'$form' and the rest of the brief stay in the copy"
  grep -qxF "$form" "$tmp/refsform.txt" && ! grep -q '^Refs #1$' "$tmp/refsform.txt" && ok || bad "the original brief file is untouched for '$form'"
done
# A title with no issue number forges no Refs line, and a verifier title holds a PR number, so its issue line stays first.
printf 'Refs other/repo#999\nRole: fullstack-dev.\n' >"$tmp/refs-other.txt"
printf 'Refs #7\nType: verify\n' >"$tmp/refs-verify.txt"
refs_copy() { # <spec> <title> -> the brief text with_refs_line gives
  (
    # shellcheck disable=SC1090
    . "$script"
    cat "$(with_refs_line "$1" "$2")"
  )
}
[ "$(refs_copy "$tmp/refs-other.txt" 'fullstack-dev')" = "$(cat "$tmp/refs-other.txt")" ] && ok || bad "a title with no issue number must not add a Refs line"
[ "$(refs_copy "$tmp/refs-other.txt" '#x1|fullstack-dev')" = "$(cat "$tmp/refs-other.txt")" ] && ok || bad "a title that is not '#<number>|' must not add a Refs line"
[ "$(refs_copy "$tmp/refs-other.txt" '#1|fullstack-dev' | head -n 1)" = 'Refs #1' ] && ok || bad "the function puts Refs #1 first for an issue title"
[ "$(refs_copy "$tmp/refs-verify.txt" '#55|qa-sdet')" = "$(cat "$tmp/refs-verify.txt")" ] && ok || bad "a verifier brief that names its issue keeps that line first"

# 968: a brief with its own Finish is not given a second one, and a builder with its own Finish still gets the exact Builder line
ownfin_builder="$tmp/ownfin-builder.txt"
cat >"$ownfin_builder" <<'EOS'
Refs #968
Role: fullstack-dev.
Grill approved: owner "go" 2026-12-02

## Acceptance
- [ ] Do the task.

## Allowed files
- src/example.sh

## Out of scope
Unrelated files.

## Verify
Run bash script/checks-local.sh.

## Finish
Self-review, open the PR, then send worker_done.
EOS
ws968_run "$tmp/orca-ownfin.log" run_ownfin "$ownfin_builder"
[ "$(grep -o '## Finish' "$tmp/orca-ownfin.log" | wc -l | tr -d ' ')" = 1 ] && ok || bad "a brief with its own Finish should keep exactly one"
grep -q 'Builder: agent=claude model=claude-sonnet-5-5-medium' "$tmp/orca-ownfin.log" && ok || bad "a builder brief with its own Finish should still carry the exact Builder line"
grep -q 'hand the PR to fleet-watch' "$tmp/orca-ownfin.log" && ok || bad "a builder brief with its own Finish should still get the hand to fleet-watch line (#2361)"
grep -q 'PR body sections' "$tmp/orca-ownfin.log" && grep -q 'pr-review.sh' "$tmp/orca-ownfin.log" && ok || bad "a builder brief with its own Finish should still get the sections and review lines (#2245)"

# 968: a brief with no Acceptance is still refused
noacc_spec="$tmp/noacc-spec.txt"
sed '/^## Acceptance/,/^$/d' "$nofin_spec" >"$noacc_spec"
ws968_run "$tmp/orca-noacc.log" run_noacc "$noacc_spec"
[ "$ec_968" -ne 0 ] && grep -q 'brief-lint: missing Acceptance' "$tmp/run-968.err" && ok || bad "no Acceptance should be refused ($ec_968) $(cat "$tmp/run-968.err")"
grep -q 'orchestration worker-start' "$tmp/orca-noacc.log" && bad "no-Acceptance brief must not start" || ok

# 849: a "release-manager: merge" worker never starts on an overflow host
: >"$tmp/orca-merge.log"
merge_spec_saved=$(cat "$spec_file")
printf '# release-manager merge #849\n\n%s\n' "$merge_spec_saved" >"$spec_file"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-merge.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_merge --spec "$spec_file" --title "#849|release-manager" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on host-overflow --name n_merge --repo "path:$clean" 2>"$tmp/run-merge.err"
ec_merge=$?
set -e
[ "$ec_merge" -ne 0 ] && ok || bad "merge worker --on an overflow host should exit non-zero"
grep -q 'coordinator host only' "$tmp/run-merge.err" && ok || bad "merge worker refusal should name the coordinator host ($(cat "$tmp/run-merge.err"))"
grep -q 'worker-start' "$tmp/orca-merge.log" && bad "orca should not start a merge worker on an overflow host" || ok
printf '%s\n' "$merge_spec_saved" >"$spec_file"

# Owner rule 2026-11-18: --title must be "#<issue>|<role>"
for bad_title in myjob "qa-sdet - verify #5" "#12" "#12|QA" "12|qa-sdet" "#12|qa-sdet extra" "#12|qa-sdet|"; do
  : >"$tmp/orca-title.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-title.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    bash --noprofile --norc "$script" --run run_title --spec "$spec_file" --title "$bad_title" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name n_title --repo "path:$clean" 2>"$tmp/title.err"
  ec_title=$?
  set -e
  [ "$ec_title" = 2 ] && ok || bad "title '$bad_title' should exit 2 ($ec_title)"
  grep -q "#<issue>|<role>" "$tmp/title.err" && ok || bad "title '$bad_title' refusal should show the expected form ($(cat "$tmp/title.err"))"
  [ ! -s "$tmp/orca-title.log" ] && ok || bad "title '$bad_title' must not reach orca"
done
# 1324: a refused title prints the corrected one when the brief heading names the issue.
hint_spec="$tmp/hint-spec.md"
printf '# Build #1324: worker-startup refusals\nRole: fullstack-dev\n' >"$hint_spec"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-title.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_title --spec "$hint_spec" --title "myjob" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_title --repo "path:$clean" 2>"$tmp/title.err"
set -e
grep -q "did you mean '#1324|fullstack-dev'?" "$tmp/title.err" && ok || bad "refused title should print the corrected title ($(cat "$tmp/title.err"))"
: >"$tmp/orca-title.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-title.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_title --spec "$spec_file" --title "#123|qa-sdet" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_title --repo "path:$clean" 2>"$tmp/title.err"
ec_title=$?
set -e
[ "$ec_title" = 0 ] && ok || bad "title '#123|qa-sdet' should start ($ec_title) $(cat "$tmp/title.err")"
grep -q -- "--task-title #123|qa-sdet" "$tmp/orca-title.log" && ok || bad "worker-start should carry the task title"
grep -q -- "terminal rename --terminal term_fixture4242 --title #123|qa-sdet" "$tmp/orca-title.log" && ok || bad "terminal should be renamed to the title ($(cat "$tmp/orca-title.log"))"
grep -q -- "terminal set-pane-title --terminal term_fixture4242 --title #123|qa-sdet" "$tmp/orca-title.log" && ok || bad "pane title should be set"
grep -E "terminal (rename|set-pane-title)" "$tmp/orca-title.log" | grep -q -- '--environment' && bad "a local worker title must not pass --environment" || ok
# #1653: after the start only the worker terminal stays in its new worktree; other worktrees are untouched.
grep -q -- "terminal close --terminal term_extra_shell" "$tmp/orca-title.log" && ok || bad "extra shell terminal should be closed ($(cat "$tmp/orca-title.log"))"
grep -q -- "terminal close --terminal term_extra_setup" "$tmp/orca-title.log" && ok || bad "extra setup terminal should be closed"
grep -q -- "terminal close --terminal term_fixture4242" "$tmp/orca-title.log" && bad "the worker terminal must stay open" || ok
grep -q -- "terminal close --terminal term_other_wt" "$tmp/orca-title.log" && bad "a terminal in another worktree must stay open" || ok
grep "terminal close" "$tmp/orca-title.log" | grep -q -- '--environment' && bad "a local close must not pass --environment" || ok
# Optional suffix: "#<issue>|<role>|free text" starts, and the role is read from the second field.
: >"$tmp/orca-title.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-title.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_title --spec "$spec_file" --title "#123|qa-sdet|another try" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_title --repo "path:$clean" 2>"$tmp/title.err"
ec_title=$?
set -e
[ "$ec_title" = 0 ] && ok || bad "suffix title should start ($ec_title) $(cat "$tmp/title.err")"
grep -q -- "--task-title #123|qa-sdet|another try" "$tmp/orca-title.log" && ok || bad "suffix title should reach worker-start"

# Non-cursor: after host-check, worktree create + worker-start
set +e
unset -f python3 2>/dev/null || true
launch_state="$tmp/ws-launch-state"
mkdir -p "$launch_state/launches"
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$launch_state" \
  bash --noprofile --norc "$script" --run run_x --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n1 --repo "path:$clean" 2>"$tmp/run.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "run claude exits 0 ($ec) $(cat "$tmp/run.err")"
# shellcheck disable=SC1091
. "$here/../lib/pr-review-gates.sh"
export WORKER_STARTUP_STATE="$launch_state"
pair=$(pr_review_gates_worker_agent_model ctx_9495d9c62de4) || true
[ "$pair" = $'claude\tclaude-sonnet-5-5-medium' ] && ok || bad "claude --run writes dispatch launch record ($pair)"
grep -qE '^1'$'\t''[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z'$'\t\t''fullstack-dev$' "$TEAM_AUDIT_DISPATCHES" && [ "$(head -1 "$TEAM_AUDIT_DISPATCHES")" = $'issue\tdispatched_at\trepo\trole' ] \
  && ok || bad "claude --run appends issue<TAB>dispatched_at<TAB>repo<TAB>role to the dispatch log ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"

# #2640: Copilot is retired. The real usage gate (real python, not the check stub) refuses an --agent copilot start before Orca worker-start.
printf '{"hosts":[],"repos":["%s"]}\n' "$clean" >"$tmp/fleet-copilot.json"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-copilot-fresh.log" \
  FLEET_PULL_CONFIG="$tmp/fleet-copilot.json" PYTHON="$python3_real" USAGE_GATE_CLI="$here/../usage-gate.py" \
  WORKER_STARTUP_STATE="$launch_state" \
  bash --noprofile --norc "$script" --run run_x --spec "$spec_file" --title "#1|qa-sdet" --agent copilot --model gpt-6-luna \
  --from term_coord --name n1 --repo "path:$clean" 2>"$tmp/copilot-fresh.err"
ec=$?
set -e
[ "$ec" = 3 ] && grep -q 'refused by the usage gate' "$tmp/copilot-fresh.err" \
  && ok || bad "a copilot start is refused by the usage gate ($ec) $(tail -3 "$tmp/copilot-fresh.err")"
! grep -q 'orchestration worker-start' "$tmp/orca-copilot-fresh.log" 2>/dev/null \
  && ok || bad "a copilot start never reaches worker-start ($(cat "$tmp/orca-copilot-fresh.log"))"

# Dispatch log scoping: owner/repo from the Refs line, and no blank row when no issue number parses
dispatch_run() { # <spec_file> [repo selector] [issue in the title]
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-dispatch.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    WORKER_STARTUP_STATE="$launch_state" \
    bash --noprofile --norc "$script" --run run_x --spec "$1" --title "#${3:-1}|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name n1 --repo "${2:-path:$clean}" >/dev/null 2>&1
  set -e
}
sed 's#^Refs \#1#Refs mingster/dotfiles\#816#' "$spec_file" >"$tmp/spec-repo.txt"
dispatch_run "$tmp/spec-repo.txt" "" 816
grep -qE '^816'$'\t''[0-9T:Z-]+'$'\t''mingster/dotfiles'$'\t''fullstack-dev$' "$TEAM_AUDIT_DISPATCHES" \
  && ok || bad "Refs owner/repo#N records owner/repo in the dispatch log ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
# 1411: a placed start binds its recent-start claim to the dispatch it created, before the readiness wait:
# the first worker-show read already finds the claim tied to the dispatch, so the live worker is not counted twice.
cat >"$tmp/orca-bind-order" <<EOS
#!/usr/bin/env bash
case " \$* " in *" orchestration worker-show "*) cp "$tmp/bind-recent.json" "$tmp/bind-at-show.json" 2>/dev/null ;; esac
exec "$orca_stub" "\$@"
EOS
chmod +x "$tmp/orca-bind-order"
rm -f "$tmp/bind-recent.json" "$tmp/bind-at-show.json"
WORKER_PLACEMENT_RECENT_FILE="$tmp/bind-recent.json" orca_stub="$tmp/orca-bind-order" dispatch_run "$tmp/spec-repo.txt" "" 816
[ "$(jq -r '.starts[-1].dispatch // empty' "$tmp/bind-recent.json" 2>/dev/null)" = ctx_9495d9c62de4 ] \
  && ok || bad "placed start binds its claim to the new dispatch ($(cat "$tmp/bind-recent.json" 2>&1))"
[ "$(jq -r '.starts[-1].dispatch // empty' "$tmp/bind-at-show.json" 2>/dev/null)" = ctx_9495d9c62de4 ] \
  && ok || bad "the claim is bound before the readiness wait ($(cat "$tmp/bind-at-show.json" 2>&1))"
# Short Refs #N: owner/repo comes from the origin of --repo id:<id> or a bare directory path
make_repo "$tmp/gh-repo" "$tmp/gh-repo.git"
git -C "$tmp/gh-repo" remote set-url origin git@github.com:acme/widgets.git
git -C "$tmp/gh-repo" config url."$tmp/gh-repo.git".insteadOf git@github.com:acme/widgets.git
sed 's#^Refs \#1#Refs \#817#' "$spec_file" >"$tmp/spec-short.txt"
dispatch_run "$tmp/spec-short.txt" id:repo_gh 817
grep -qE '^817'$'\t''[0-9T:Z-]+'$'\t''acme/widgets'$'\t''fullstack-dev$' "$TEAM_AUDIT_DISPATCHES" \
  && ok || bad "short Refs #N with --repo id:<id> resolves owner/repo ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
sed 's#^Refs \#1#Refs \#818#' "$spec_file" >"$tmp/spec-short2.txt"
dispatch_run "$tmp/spec-short2.txt" "$tmp/gh-repo" 818
grep -qE '^818'$'\t''[0-9T:Z-]+'$'\t''acme/widgets'$'\t''fullstack-dev$' "$TEAM_AUDIT_DISPATCHES" \
  && ok || bad "short Refs #N with a bare directory --repo resolves owner/repo ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
# An existing zero byte log still gets the header
: >"$TEAM_AUDIT_DISPATCHES"
dispatch_run "$tmp/spec-repo.txt" "" 816
[ "$(head -1 "$TEAM_AUDIT_DISPATCHES")" = $'issue\tdispatched_at\trepo\trole' ] \
  && ok || bad "zero byte dispatch log gets the header ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
# 1839: an older 3 column log keeps its header and rows; a new start appends a 4 column row after them.
printf 'issue\tdispatched_at\trepo\n815\t2026-11-01T00:00:00Z\tmingster/dotfiles\n' >"$TEAM_AUDIT_DISPATCHES"
dispatch_run "$tmp/spec-repo.txt" "" 816
[ "$(head -2 "$TEAM_AUDIT_DISPATCHES")" = $'issue\tdispatched_at\trepo\n815\t2026-11-01T00:00:00Z\tmingster/dotfiles' ] \
  && grep -qE '^816'$'\t''[0-9T:Z-]+'$'\t''mingster/dotfiles'$'\t''fullstack-dev$' "$TEAM_AUDIT_DISPATCHES" \
  && ok || bad "1839: a 3 column log keeps its rows and gets a 4 column row ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
: >"$TEAM_AUDIT_DISPATCHES"
dispatch_run "$tmp/spec-repo.txt" "" 816
rows_before=$(wc -l <"$TEAM_AUDIT_DISPATCHES")
# brief-lint accepts a multi-slash ref the dispatch parser does not read: the row names the started issue from the title (#3430)
sed 's#^Refs \#1#Refs a/b/c\#5#' "$spec_file" >"$tmp/spec-noref.txt"
dispatch_run "$tmp/spec-noref.txt"
[ "$(($(wc -l <"$TEAM_AUDIT_DISPATCHES")))" = "$((rows_before + 1))" ] && ! grep -qE '^'$'\t' "$TEAM_AUDIT_DISPATCHES" \
  && [ "$(tail -n 1 "$TEAM_AUDIT_DISPATCHES" | cut -f1)" = 1 ] \
  && ok || bad "a brief whose Refs ...#N does not parse records the started issue, never a blank row ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
grep -Fq "path:$wt_proof" "$tmp/orca.log" && ok || bad "worktree path with space passed to orchestration ($wt_proof)"
grep -q 'orchestration worker-start' "$tmp/orca.log" && ok || bad "orca log has worker-start"
grep -Fq "worktree set --worktree path:$wt_proof --workspace-status in-progress" "$tmp/orca.log" && ok || bad "new worktree set in-progress on the board ($(cat "$tmp/orca.log"))"
grep -Fq "worktree set --worktree path:$wt_proof --display-name #1|fullstack-dev" "$tmp/orca.log" && ok || bad "card display name is the --title value ($(cat "$tmp/orca.log"))"
grep -Fq 'usage-gate check' "$gate_invoked" && ok || bad "usage gate check recorded"
grep -q 'stub-gate-ran' "$run_order_log" && ok || bad "stub gate ran (logged)"
grep 'stub-gate-ran' "$run_order_log" | head -1 >"$tmp/order.stub"
grep 'orca-after-gate' "$run_order_log" | head -1 >"$tmp/order.orca"
[ -s "$tmp/order.stub" ] && [ -s "$tmp/order.orca" ] && ok || bad "stub gate and orca order markers present"
if ! awk '/stub-gate-ran/{s=NR} /orca-after-gate/{o=NR} END{exit !(s>0 && o>0 && s<o)}' "$run_order_log"; then
  bad "stub usage gate must run before orca worker-start path"
else
  ok
fi

# Automation PATH is ~/.local/bin plus system dirs, with no asdf shims. The start
# command must still run the pinned node from ~/.asdf/shims.
shim_home="$tmp/home-shim"
shim_bin="$shim_home/.asdf/shims"
mkdir -p "$shim_bin" "$shim_home/.local/bin"
shim_log="$tmp/node-shim.log"
: >"$shim_log"
cat >"$shim_bin/node" <<EOS
#!/bin/sh
printf 'node\n' >>"$shim_log"
echo v22.2.2
EOS
chmod +x "$shim_bin/node"
auto_path=$(node_match_path "$shim_home/.local/bin")
case ":$auto_path:" in
  *":$shim_bin:"*) bad "automation-style PATH must not already contain the asdf shims" ;;
  *) ok ;;
esac
shimrepo="$tmp/shimrepo"
shimrepo_bare="$tmp/shimrepo.git"
make_repo "$shimrepo" "$shimrepo_bare"
printf 'nodejs 22.2.2\n' >"$shimrepo/.tool-versions"
git -C "$shimrepo" add .tool-versions
git -C "$shimrepo" commit -qm pin
git -C "$shimrepo" push -q
cat >"$tmp/fleet-shim.json" <<EOF
{"hosts":[],"repos":["$shimrepo"]}
EOF
: >"$tmp/orca-shim.log"
set +e
env -u BASH_ENV -u ASDF_DATA_DIR -u AGENT_STATE_DIR -u REMOTE_REPO \
  HOME="$shim_home" PATH="$tmp/gh-default:$auto_path" \
  ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-shim.log" \
  FLEET_PULL_CONFIG="$tmp/fleet-shim.json" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  FLEET_LOAD_SCRIPT="$tmp/fleet-load.sh" \
  PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$launch_state" \
  bash --noprofile --norc "$script" --run run_shim --spec "$spec_file" \
  --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name nshim --repo "path:$shimrepo" 2>"$tmp/run-shim.err"
ec_shim=$?
set -e
[ "$ec_shim" = 0 ] && ok || bad "minimal PATH start finds pinned node ($ec_shim) $(cat "$tmp/run-shim.err")"
grep -qx node "$shim_log" && ok || bad "pinned node shim was invoked ($(cat "$shim_log" 2>/dev/null))"
grep -q 'orchestration worker-start' "$tmp/orca-shim.log" && ok || bad "start reached worker-start under minimal PATH"

# --run with unfixable bun pin: host-check fails, no worker-start
badbun="$tmp/badbun"
badbun_bare="$tmp/badbun.git"
make_repo "$badbun" "$badbun_bare"
printf '{"packageManager":"bun@9.9.9"}\n' >"$badbun/package.json"
git -C "$badbun" add package.json
git -C "$badbun" commit -qm pin
git -C "$badbun" push -q
cat >"$tmp/fleet-badbun.json" <<EOF
{"hosts":[],"repos":["$badbun"]}
EOF
cat >"$bin/curl" <<'EOS'
#!/bin/sh
exit 1
EOS
chmod +x "$bin/curl"
: >"$tmp/orca-bad.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  HOME="$badbun_home" PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-bad.log" \
  FLEET_PULL_CONFIG="$tmp/fleet-badbun.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" CURL="$bin/curl" \
  bash --noprofile --norc "$script" --run run_bad --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n1 --repo "path:$badbun" 2>"$tmp/run-bad.err"
ec_bad=$?
set -e
[ "$ec_bad" -ne 0 ] && ok || bad "unfixable bun pin --run should exit non-zero"
grep -q 'orchestration worker-start' "$tmp/orca-bad.log" && bad "orca should not worker-start when bun pin fails" || ok

# Cursor: copy script next to stub start-cursor-worker so exec hits the stub
setup_helper_dir
clean_cursor_wt="$tmp/clean-cursor-wt"
git -C "$clean" worktree add -q -b cursor-wt "$clean_cursor_wt" main
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_y --spec "$spec_file" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --worktree-path "$clean_cursor_wt" 2>"$tmp/cursor.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "cursor run exits 0 ($ec) $(cat "$tmp/cursor.err")"
grep -q -- '--run run_y' "$tmp/cursor.args" && grep -q composer-2.5 "$tmp/cursor.args" && ok || bad "cursor helper args"

# Cursor receives the same Finish block: a PR stays in review, and no PR goes to Done.
rm -f "$tmp/cursor.args"
set +e
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_cursor_fin --spec "$nofin_spec" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --worktree-path "$clean_cursor_wt" 2>"$tmp/cursor-fin.err"
ec_cfin=$?
set -e
[ "$ec_cfin" = 0 ] && ok || bad "cursor no-Finish brief exits 0 ($ec_cfin) $(cat "$tmp/cursor-fin.err")"
cursor_spec="$tmp/cursor.spec"
grep -q 'workspace-status in-review' "$cursor_spec" && ok || bad "cursor Finish should set in-review when there is a PR ($(cat "$cursor_spec" 2>/dev/null))"
grep -q 'Read these files before any work' "$cursor_spec" && ok || bad "cursor spec should carry the role preamble"
grep -q 'workspace-status completed' "$cursor_spec" && ok || bad "cursor Finish should set completed when there is no PR"
grep -q 'no pull request' "$cursor_spec" && ok || bad "cursor Finish should name the no-PR case"

# The other worker-startup.sh cases are in worker-startup-*.test.sh. Line 2 of each file names what it covers.
setup_route_fixtures
write_thishost_stub
cat >"$bin/claude" <<'EOS'
#!/bin/sh
exit 0
EOS
chmod +x "$bin/claude"

# --- #1328: the brief copy handed to worker-start starts with "Worker role: <role>" on every dispatch path ---
role_stamp_start() { # <label> <expected role> <worker-startup args...>; checks the brief copy worker-start received
  local label=$1 want=$2 log="$tmp/orca-stamp.log" first ec
  shift 2
  : >"$log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    WORKER_STARTUP_STATE="$launch_state" \
    bash --noprofile --norc "$script" "$@" >/dev/null 2>"$tmp/stamp.err"
  ec=$?
  set -e
  [ "$ec" = 0 ] || { bad "stamp $label: start exits 0 ($ec) $(tail -3 "$tmp/stamp.err")"; return; }
  first=$(grep 'orchestration worker-start' "$log" | head -1 | sed 's/.*--spec //')
  [ "$first" = "Worker role: $want" ] && ok || bad "stamp $label: first line is 'Worker role: $want' (got '$first')"
}
for preset in fullstack-dev fullstack-dev-small fullstack-dev-strong fullstack-dev-debug builder; do
  role_stamp_start "preset $preset" "$preset" --run run_x --spec "$spec_file" --title "#1|$preset" --agent claude \
    --model claude-sonnet-5-5-medium --from term_coord --name n1 --repo "path:$clean"
done
COORDINATOR_FAMILY=gemini role_stamp_start "sweep" architect-pm --run run_x --spec "$spec_file" --title "#0|architect-pm" --agent claude \
  --model claude-sonnet-5-5-medium --from term_coord --name n1 --repo "path:$clean"

# #2501: a non-builder start without --agent and --model names the reason instead of printing the usage block.
nb_start() { # <label> <worker-startup args...>; sets nb_ec, nb_err; the orca stub log is $tmp/orca-nb.log
  local label=$1
  shift
  : >"$tmp/orca-nb.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-nb.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    WORKER_STARTUP_STATE="$launch_state" \
    bash --noprofile --norc "$script" "$@" >/dev/null 2>"$tmp/nb.err"
  nb_ec=$?
  set -e
  nb_err=$(cat "$tmp/nb.err")
  [ ! -s "$tmp/orca-nb.log" ] && ok || bad "2501 $label: must not reach orca ($(cat "$tmp/orca-nb.log"))"
}
nb_msg='worker-startup: architect-pm is not a builder: pass --agent and --model (see .orca/presets.json)'
nb_start "no agent or model" --run run_x --spec "$spec_file" --title "#0|architect-pm" --from term_coord --name n1 --repo "path:$clean"
[ "$nb_ec" -ne 0 ] && ok || bad "2501: architect-pm without --agent/--model exits non-zero ($nb_ec)"
[ "$nb_err" = "$nb_msg" ] && ok || bad "2501: architect-pm without --agent/--model names the reason (got: $nb_err)"
nb_start "agent only" --run run_x --spec "$spec_file" --title "#0|architect-pm" --agent claude --from term_coord --name n1 --repo "path:$clean"
[ "$nb_ec" -ne 0 ] && [ "$nb_err" = "$nb_msg" ] && ok || bad "2501: architect-pm with --agent only names the reason ($nb_ec: $nb_err)"
nb_start "qa-sdet" --run run_x --spec "$spec_file" --title "#3|qa-sdet" --from term_coord --name n1 --repo "path:$clean"
[ "$nb_ec" -ne 0 ] && [ "$nb_err" = 'worker-startup: qa-sdet is not a builder: pass --agent and --model (see .orca/presets.json)' ] && ok \
  || bad "2501: qa-sdet without --agent/--model names the reason ($nb_ec: $nb_err)"
# A builder with --route-override and no --agent/--model is still a malformed call: usage, exit 2, no "not a builder".
nb_start "builder route override" --run run_x --spec "$spec_file" --title "#1|fullstack-dev" --route-override "fixture" \
  --from term_coord --name n1 --repo "path:$clean"
[ "$nb_ec" = 2 ] && grep -q '^usage: worker-startup.sh' <<<"$nb_err" && ! grep -q 'not a builder' <<<"$nb_err" && ok \
  || bad "2501: builder --route-override without --agent/--model keeps usage exit 2 ($nb_ec: $nb_err)"
# A missing --title is malformed too: usage, exit 2.
nb_start "no title" --run run_x --spec "$spec_file" --from term_coord --name n1 --repo "path:$clean"
[ "$nb_ec" = 2 ] && grep -q '^usage: worker-startup.sh' <<<"$nb_err" && ok || bad "2501: missing --title keeps usage exit 2 ($nb_ec: $nb_err)"

# fleet-watch builds the command; the real worker-startup.sh runs it against the stub orca.
fw_cmds="$tmp/fw-cmds.txt"
"$python3_real" - "$here/.." >"$fw_cmds" <<'PY'
import importlib.util, sys
from pathlib import Path
from unittest.mock import patch
root = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(root / 'tests'))
spec = importlib.util.spec_from_file_location('fleet_watch', root / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
from test_fleet_watch_park import REPO, issue_row, scan_config
MODEL = 'claude-sonnet-5-5-medium'
config = scan_config('/work/app')
config['issue_scan'].update({'agent': 'claude', 'model': MODEL, 'role': 'fullstack-dev'})
config['babysit'] = {'enabled': True, 'startup_script': '/x/worker-startup.sh', 'run': 'run_x',
                     'from_terminal': 'term_coord', 'repo_roots': {REPO: '/work/app'}}
repos = {'repos': [{'id': 'repo-1', 'path': '/work/app'}]}
def fake_rpc(*a):
    if a[:2] == ('repo', 'list'):
        return repos
    raise fw.OrcaReadError('unexpected')
pr = {'number': 7, 'headRefOid': 'a' * 40, 'headRefName': 'b', 'title': 't', 'body': '', 'files': ['script/x.sh']}
with patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'pr_base_ref', return_value='main'):
    small = fw.issue_scan_route({'labels': [{'name': 'size:S'}]})
    large = fw.issue_scan_route({'labels': [{'name': 'size:L'}]})
    cases = [
        ('scan size:S', fw.build_issue_start_command(config, REPO, issue_row(11, 'x'), None, (small[0], 'claude', MODEL))),
        ('scan size:L', fw.build_issue_start_command(config, REPO, issue_row(12, 'x'), None, (large[0], 'claude', MODEL))),
        ('scan no label', fw.build_issue_start_command(config, REPO, issue_row(13, 'x'), None, None)),
        ('rework', fw.build_rework_start_command(config, REPO, pr)),
        ('babysit fix', fw.build_babysit_command(config, REPO, pr, 'fix', 'claude', MODEL, None)),
    ]
for label, cmd in cases:
    title = cmd[cmd.index('--title') + 1]
    agent = cmd[cmd.index('--agent') + 1] if '--agent' in cmd else 'claude'
    model = cmd[cmd.index('--model') + 1] if '--model' in cmd else MODEL
    print('\t'.join([label, title.split('|', 1)[1], title, cmd[cmd.index('--spec') + 1], agent, model]))
PY
# A babysit brief says Setup: none, so the start runs git-only setup in the proof worktree: it must be a git clone.
rm -rf "$wt_proof"
git clone -q "$clean" "$wt_proof"
while IFS=$'\t' read -r label want title cspec cagent cmodel; do
  FLEET_WATCH=1 role_stamp_start "$label" "$want" --run run_x --spec "$cspec" --title "$title" --agent "$cagent" \
    --model "$cmodel" --from term_coord --name n1 --repo "path:$clean"
done <"$fw_cmds"
rm -rf "$wt_proof"
mkdir -p "$wt_proof"
# #2131: a sensitive issue start from fleet-watch reaches worker-startup with --sensitive and is not refused.
fw_sens="$tmp/fw-sens.txt"
"$python3_real" - "$here/.." >"$fw_sens" <<'PY'
import importlib.util, sys
from pathlib import Path
from unittest.mock import patch
root = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(root / 'tests'))
spec = importlib.util.spec_from_file_location('fleet_watch', root / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
from test_fleet_watch_park import REPO, issue_row, scan_config
config = scan_config('/work/app')
config['issue_scan'].update({'agent': 'claude', 'model': 'claude-sonnet-5-5-medium', 'role': 'fullstack-dev'})
config['babysit'] = {'enabled': True, 'startup_script': '/x/worker-startup.sh', 'run': 'run_x',
                     'from_terminal': 'term_coord', 'repo_roots': {REPO: '/work/app'}}
repos = {'repos': [{'id': 'repo-1', 'path': '/work/app'}]}
def fake_rpc(*a):
    if a[:2] == ('repo', 'list'):
        return repos
    raise fw.OrcaReadError('unexpected')
with patch.object(fw, 'rpc', side_effect=fake_rpc), patch.object(fw, 'pr_base_ref', return_value='main'):
    spr = {'number': 7, 'headRefOid': 'a' * 40, 'headRefName': 'b', 'title': 'Fix the payments ledger rounding', 'body': ''}
    probes = (
        ('sensitive', fw.build_issue_start_command(config, REPO, dict(issue_row(21, 'x'), title='Fix the payments ledger rounding'), None, None)),
        ('plain', fw.build_issue_start_command(config, REPO, issue_row(22, 'x'), None, None)),
        ('sensitive', fw.build_rework_start_command(dict(config, issue_scan=dict(config['issue_scan'], agent='antigravity', model='gemini-4-neon-medium')), REPO, spr, None, ('claude', 'claude-sonnet-5-5-medium', ''))),
        ('sensitive', fw.build_babysit_command(config, REPO, spr, 'fix', 'claude', 'claude-sonnet-5-5-medium', None)),
        ('plain', fw.build_rework_start_command(config, REPO, dict(spr, title='t'))),
        ('plain', fw.build_babysit_command(config, REPO, dict(spr, title='t'), 'fix', 'claude', 'claude-sonnet-5-5-medium', None)),
    )
    for label, cmd in probes:
        # The flags worker-startup receives are the built ones: nothing here writes --sensitive by hand.
        flags = [part for part in cmd[cmd.index('--repo') + 2:] if part == '--sensitive']
        agent = cmd[cmd.index('--agent') + 1] if '--agent' in cmd else 'claude'
        model = cmd[cmd.index('--model') + 1] if '--model' in cmd else 'claude-sonnet-5-5-medium'
        print('\t'.join([label, flags[0] if flags else 'none', cmd[cmd.index('--spec') + 1], cmd[cmd.index('--title') + 1], agent, model]))
PY
while IFS=$'\t' read -r label built cspec ctitle cagent cmodel; do
  extra=()
  [ "$built" = none ] || extra=("$built")
  if [ "$label" = sensitive ]; then
    [ "$built" = --sensitive ] && ok || bad "fleet-watch sensitive start command must carry --sensitive ($ctitle)"
    PICK_STUB_MODE=sens-claude route_run "$ctitle" "$cagent" "$cmodel" ${extra[@]+"${extra[@]}"}
    [ "$route_ec" = 0 ] && ok || bad "fleet-watch sensitive start is not refused (ec=$route_ec) ($ctitle) $(cat "$tmp/route.err")"
  else
    [ "$built" = none ] && ok || bad "fleet-watch plain start command must not carry --sensitive ($ctitle)"
    PICK_STUB_MODE=sens-claude route_run "$ctitle" "$cagent" "$cmodel" ${extra[@]+"${extra[@]}"}
    [ "$route_ec" = 1 ] && ok || bad "plain claude start is still refused while the pick is antigravity (ec=$route_ec)"
  fi
done <"$fw_sens"
[ "$(wc -l <"$fw_sens" | tr -d ' ')" = 6 ] && ok || bad "fleet-watch built both sensitive probes ($(cat "$fw_sens"))"
[ "$(wc -l <"$fw_cmds" | tr -d ' ')" = 5 ] && ok || bad "stamp: fleet-watch built all five commands ($(cat "$fw_cmds"))"

# A same task retry sends no spec: the task's stored brief is the stamped copy from the first start.
: >"$tmp/orca-stamp-retry.log"
env -u BASH_ENV PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-stamp-retry.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_x --task task_s --retry-of disp_s --worktree "wt::/p" --agent claude \
  --from term_coord >/dev/null 2>&1
retry_line=$(grep 'orchestration worker-start' "$tmp/orca-stamp-retry.log" | head -1)
case "$retry_line" in
  *"--task task_s --retry-of disp_s"*) ;;
  *) retry_line="" ;;
esac
case "$retry_line" in
  "") bad "stamp: same task retry reaches worker-start" ;;
  *"--spec"*) bad "stamp: same task retry must not resend a spec" ;;
  *) ok ;;
esac

# Idempotent: a brief that already carries a stamp gets exactly one, for the title's role.
printf 'Worker role: stale-role\n' >"$tmp/spec-prestamped.md"
cat "$spec_file" >>"$tmp/spec-prestamped.md"
role_stamp_start "prestamped" fullstack-dev --run run_x --spec "$tmp/spec-prestamped.md" --title "#1|fullstack-dev" \
  --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n1 --repo "path:$clean"
[ "$(grep -c 'Worker role:' "$tmp/orca-stamp.log")" = 1 ] && ok || bad "stamp: a prestamped brief ends with one stamp"

# --- #1631: every brief copy a start makes is gone when the start exits ---
leak_tmp="$tmp/leak-tmp"; mkdir -p "$leak_tmp"
: >"$tmp/orca-leak.log"
env -u BASH_ENV TMPDIR="$leak_tmp" \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-leak.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$launch_state" \
  bash --noprofile --norc "$script" --run run_x --spec "$spec_file" --title "#1|fullstack-dev" --agent claude \
  --model claude-sonnet-5-5-medium --from term_coord --name n1 --repo "path:$clean" >/dev/null 2>&1
grep -q 'orchestration worker-start' "$tmp/orca-leak.log" && ok || bad "leak: the start reached worker-start"
[ -z "$(ls -A "$leak_tmp")" ] && ok || bad "leak: TMPDIR is empty after a start (left: $(ls "$leak_tmp" | tr '\n' ' '))"

# 2125: pre-push guard allows fast-forwarding a stage branch over a merged commit on origin/main that carries
# an Owner-approved trailer, while still refusing a new local commit with that trailer.
hook_bare="$tmp/hook-origin.git"
hook_repo="$tmp/hook-repo"
hook_wt="$tmp/hook-wt"
make_repo "$hook_repo" "$hook_bare"
git -C "$hook_repo" push -q origin main:refs/heads/stage
git -C "$hook_repo" commit -q --allow-empty -m $'merged change\n\nOwner-approved: reviewer 2026-11-29'
git -C "$hook_repo" push -q origin main
git -C "$hook_repo" worktree add -q -b stage-ff "$hook_wt" origin/main
bash "$script" --install-agent-hooks "$hook_wt" 2>/dev/null && ok || bad "2125: install-agent-hooks exits 0"
if out=$(git -C "$hook_wt" push -q origin HEAD:refs/heads/stage 2>&1); then
  ok
else
  bad "2125: stage fast-forward over already-on-main Owner-approved commit passes ($out)"
fi
git -C "$hook_wt" commit -q --allow-empty --no-verify -m $'local unmerged\n\nOwner-approved: reviewer 2026-11-29'
if out=$(git -C "$hook_wt" push -q origin HEAD:refs/heads/stage 2>&1); then
  bad "2125: new local commit with Owner-approved trailer is refused on pre-push"
elif grep -q 'Owner-approved' <<<"$out"; then
  ok
else
  bad "2125: pre-push refusal names Owner-approved ($out)"
fi

# --- #3218: dynamic usage-gate backup failover for agy_host_rule and agent_not_in_foreground ---
fo_lock_dir="$tmp/fo-locks"
fo_pick_log="$tmp/fo-pick.log"
fo_orca_log="$tmp/fo-orca.log"
fo_agy_state="$tmp/fo-agy-state.json"
mkdir -p "$fo_lock_dir"
cat >"$tmp/fo-pick.py" <<'EOS'
#!/usr/bin/env python3
import json, os, sys
with open(os.environ["FO_PICK_LOG"], "a") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")
mode = os.environ.get("FO_PICK_MODE", "opus")
is_backup = ("--avoid-provider" in sys.argv and "antigravity" in sys.argv) or ("--failed" in sys.argv)
if not is_backup:
    print(json.dumps({"selected": {"provider": "antigravity", "model": "gemini-4-neon-high", "cli_args": ["--model", "gemini-4-neon-high"]}}))
    raise SystemExit(0)
if mode == "exit3":
    print(json.dumps({"selected": None, "queue": True}))
    print("queue: all backup models paused/blocked", file=sys.stderr)
    raise SystemExit(3)
if mode == "empty":
    print(json.dumps({"selected": None, "queue": True}))
    raise SystemExit(0)
if mode == "same":
    print(json.dumps({"selected": {"provider": "antigravity", "model": "gemini-4-neon-high", "cli_args": ["--model", "gemini-4-neon-high"]}}))
    raise SystemExit(0)
print(json.dumps({"selected": {"provider": "claude", "model": "opus", "cli_args": ["--model", "opus", "--effort", "high"]}}))
raise SystemExit(0)
EOS
chmod +x "$tmp/fo-pick.py"

cat >"$tmp/fo-orca" <<'EOS'
#!/usr/bin/env bash
set -e
log="${ORCA_STUB_LOG:?}"
printf '%s\n' "$*" >>"$log"
case "$1 ${2:-}" in
  "worktree create")
    printf '%s\n' "{\"ok\":true,\"result\":{\"worktree\":{\"path\":\"${FO_WT:?}\"}}}"
    ;;
  "worktree rm"|"worktree set")
    printf '%s\n' '{"ok":true}'
    ;;
  "orchestration worker-start")
    if [[ "$*" == *"--agent antigravity"* ]]; then
      case "${FO_AGY_START:-ok}" in
        sync_fg)
          echo 'error: agent_not_in_foreground at dispatch_input' >&2
          exit 1
          ;;
        async_fg)
          n=$(grep -c 'orchestration worker-start' "$log")
          printf '{"ok":true,"result":{"dispatchId":"ctx_fg%s","taskId":"task_fg","runId":"run_fo","state":"ready","agent":"antigravity","model":"gemini-4-neon-high","terminal":"term_fg%s"}}\n' "$n" "$n"
          ;;
        *)
          printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_agy_fo","taskId":"task_agy_fo","runId":"run_fo","state":"ready","agent":"antigravity","model":"gemini-4-neon-high","terminal":"term_agy_fo"}}'
          ;;
      esac
    else
      printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_bak_fo","taskId":"task_bak_fo","runId":"run_fo","state":"ready","agent":"claude","model":"opus","terminal":"term_bak_fo"}}'
    fi
    ;;
  "orchestration worker-show")
    if [ "${FO_AGY_START:-ok}" = async_fg ] && [[ "$*" == *ctx_fg* ]]; then
      printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_fg","state":"failed","stage":"agent_readiness","lastError":"agent_not_in_foreground"}}'
    else
      printf '%s\n' '{"ok":true,"result":{"state":"running","liveness":"live","terminal":"term_bak_fo"}}'
    fi
    ;;
  "orchestration worker-stop"|"orchestration worker-release")
    printf '%s\n' '{"ok":true}'
    ;;
  "orchestration task-list"|"orchestration worker-list")
    if [ "$2" = worker-list ] && [ -n "${FO_LIVE_AFTER_START:-}" ] && grep -q 'orchestration worker-start' "$log"; then
      printf '{"ok":true,"result":{"workers":[{"dispatchId":"%s","state":"running","liveness":"live","terminalState":"active","workspace":"repo::%s"}]}}\n' "$FO_LIVE_AFTER_START" "${FO_WT:?}"
    else
      printf '%s\n' '{"ok":true,"result":{"tasks":[],"workers":[]}}'
    fi
    ;;
  "terminal list")
    printf '%s\n' '{"ok":true,"result":{"terminals":[]}}'
    ;;
  "terminal rename"|"terminal set-pane-title"|"terminal close")
    printf '%s\n' '{"ok":true}'
    ;;
  "terminal read")
    if [ -n "${FO_SCREEN:-}" ] && [[ "$*" == *term_agy_fo* ]]; then
      "$PYTHON" -c 'import json, os; print(json.dumps({"ok": True, "result": {"terminal": {"tail": open(os.environ["FO_SCREEN"]).read().splitlines()}}}))'
    else
      printf '%s\n' '{"ok":true,"result":{"terminal":{"tail":[]}}}'
    fi
    ;;
  *)
    printf 'unexpected fo-orca: %s\n' "$*" >&2
    exit 99
    ;;
esac
EOS
chmod +x "$tmp/fo-orca"
printf '%s\n' 'You are currently not signed in. Select login method' >"$tmp/fo-login.txt"

fo_run() { # <title> <extra worker-startup args...>
  : >"$fo_pick_log"
  : >"$fo_orca_log"
  rm -rf "$fo_lock_dir"/* 2>/dev/null || true
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$tmp/fo-orca" ORCA_STUB_LOG="$fo_orca_log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" \
    PYTHON="$PYTHON" USAGE_GATE_CLI="${FO_GATE_CLI:-$USAGE_GATE_CLI}" \
    USAGE_GATE_PICK="${FO_PICK_CLI:-$tmp/fo-pick.py}" \
    USAGE_GATE_STATE="${FO_UG_STATE:-$tmp/fo-ug-state}" \
    ${FO_UG_CFG:+USAGE_GATE_CONFIG="$FO_UG_CFG"} \
    FO_PICK_LOG="$fo_pick_log" FO_PICK_MODE="${FO_PICK_MODE:-opus}" \
    FO_AGY_START="${FO_AGY_START:-ok}" FO_WT="$wt_proof" FO_SCREEN="${FO_SCREEN:-}" \
    FO_LIVE_AFTER_START="${FO_LIVE_AFTER_START:-}" \
    WORKER_STARTUP_LOCK_DIR="$fo_lock_dir" WORKER_STARTUP_AGY_WAIT=0 \
    WORKER_STARTUP_READINESS_WAIT=1 AGY_UNAVAILABLE_STATE="$fo_agy_state" \
    bash --noprofile --norc "$script" --run run_fo --spec "$nofin_spec" --title "$1" \
    --agent antigravity --model gemini-4-neon-high \
    --from term_coord --name nfo --repo "path:$clean" "${@:2}" >"$tmp/fo.out" 2>"$tmp/fo.err"
  fo_ec=$?
  set -e
}

# 3218-1: agy_host_rule (before) uses usage-gate.py pick --avoid-provider antigravity preserving role/tier/sensitive/avoid-family.
rm -f "$fo_agy_state"
FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$fo_agy_state" "$PYTHON" "$here/../agy-signin.py" mark thishost >/dev/null
FO_PICK_MODE=opus fo_run "#3218|fullstack-dev" --sensitive --tier strong --avoid-family gemini
[ "$fo_ec" = 0 ] && ok || bad "3218: agy_host_rule before dynamic pick exits 0 ($fo_ec) $(cat "$tmp/fo.err")"
grep -Fq -- '--role fullstack-dev --json --tier strong --sensitive --avoid-family gemini --avoid-provider antigravity' "$fo_pick_log" \
  && ok || bad "3218: agy_host_rule before forwards role/tier/sensitive/avoid-family/avoid-provider ($(cat "$fo_pick_log"))"
grep -Fq -- '--agent claude --model opus --effort high' "$fo_orca_log" && ! grep -Fq -- '--model sonnet' "$fo_orca_log" \
  && ok || bad "3218: agy_host_rule before starts dynamic backup claude/opus, never hard-coded sonnet ($(grep 'worker-start' "$fo_orca_log"))"
grep -Fq 'Builder: agent=claude model=opus' "$fo_orca_log" \
  && ok || bad "3218: agy_host_rule before updates Builder line to dynamic backup"

# 3218-2: agy_host_rule (after sign-in screen) uses usage-gate.py pick --avoid-provider antigravity preserving flags.
rm -f "$fo_agy_state"
FO_PICK_MODE=opus FO_SCREEN="$tmp/fo-login.txt" fo_run "#3218|fullstack-dev" --sensitive --avoid-family gemini
[ "$fo_ec" = 0 ] && ok || bad "3218: agy_host_rule after dynamic pick exits 0 ($fo_ec) $(cat "$tmp/fo.err")"
grep -Fq -- '--role fullstack-dev --json --sensitive --avoid-family gemini --avoid-provider antigravity' "$fo_pick_log" \
  && ok || bad "3218: agy_host_rule after forwards sensitive/avoid-family/avoid-provider ($(cat "$fo_pick_log"))"
grep -Fq 'orchestration worker-stop --dispatch ctx_agy_fo' "$fo_orca_log" \
  && ok || bad "3218: agy_host_rule after stops signed-out agy dispatch"
grep -Fq -- '--agent claude --model opus --effort high' "$fo_orca_log" && ! grep -Fq -- '--model sonnet' "$fo_orca_log" \
  && ok || bad "3218: agy_host_rule after starts dynamic backup claude/opus, never hard-coded sonnet ($(grep 'worker-start' "$fo_orca_log"))"

# 3218-3: agent_not_in_foreground (sync error) after transient retry fails over via pick --failed <provider>:<model>.
rm -f "$fo_agy_state"
FO_PICK_MODE=opus FO_AGY_START=sync_fg fo_run "#3218|fullstack-dev" --sensitive --tier strong --avoid-family gemini
[ "$fo_ec" = 0 ] && ok || bad "3218: sync agent_not_in_foreground failover exits 0 ($fo_ec) $(cat "$tmp/fo.err")"
grep -Fq -- '--role fullstack-dev --json --tier strong --sensitive --avoid-family gemini --failed antigravity:gemini-4-neon-high' "$fo_pick_log" \
  && ok || bad "3218: sync agent_not_in_foreground passes --failed and flags to pick ($(cat "$fo_pick_log"))"
[ "$(grep -c 'orchestration worker-start' "$fo_orca_log")" = 3 ] \
  && ok || bad "3218: sync agent_not_in_foreground runs 2 agy attempts + 1 clean backup start ($(grep -c 'orchestration worker-start' "$fo_orca_log"))"
grep -Fq -- '--agent claude --model opus --effort high' "$fo_orca_log" \
  && ok || bad "3218: sync agent_not_in_foreground backup starts claude/opus --effort high ($(grep 'worker-start' "$fo_orca_log"))"
grep -Fq 'Builder: agent=claude model=opus' "$fo_orca_log" \
  && ok || bad "3218: sync agent_not_in_foreground backup brief updates Builder line"

# 3218-4: agent_not_in_foreground (async worker-show on both attempts) releases both dispatches and fails over once.
rm -f "$fo_agy_state"
FO_PICK_MODE=opus FO_AGY_START=async_fg fo_run "#3218|fullstack-dev" --sensitive
[ "$fo_ec" = 0 ] && ok || bad "3218: async agent_not_in_foreground failover exits 0 ($fo_ec) $(cat "$tmp/fo.err")"
grep -Fq 'orchestration worker-release --dispatch ctx_fg1' "$fo_orca_log" \
  && grep -Fq 'orchestration worker-release --dispatch ctx_fg2' "$fo_orca_log" \
  && ok || bad "3218: async agent_not_in_foreground releases both failed dispatches ($(grep 'worker-release' "$fo_orca_log"))"
grep -Fq -- '--failed antigravity:gemini-4-neon-high' "$fo_pick_log" \
  && ok || bad "3218: async agent_not_in_foreground queries pick --failed ($(cat "$fo_pick_log"))"
[ "$(grep -c 'orchestration worker-start' "$fo_orca_log")" = 3 ] && grep -Fq -- '--agent claude --model opus --effort high' "$fo_orca_log" \
  && ok || bad "3218: async agent_not_in_foreground runs 1 clean backup start ($(grep -c 'orchestration worker-start' "$fo_orca_log"))"

# 3218-5: --route-override pinned start never queries pick --failed or switches models on agent_not_in_foreground.
rm -f "$fo_agy_state"
FO_PICK_MODE=opus FO_AGY_START=sync_fg fo_run "#3218|fullstack-dev" --route-override "pinned antigravity"
[ "$fo_ec" -ne 0 ] && ok || bad "3218: --route-override pinned agent_not_in_foreground exits non-zero ($fo_ec)"
! grep -Fq -- '--failed' "$fo_pick_log" \
  && ok || bad "3218: --route-override pinned start must not call pick --failed ($(cat "$fo_pick_log"))"
[ "$(grep -c 'orchestration worker-start' "$fo_orca_log")" = 2 ] && ! grep -Fq -- '--agent claude' "$fo_orca_log" \
  && ok || bad "3218: --route-override pinned start does not fail over to backup ($(grep 'worker-start' "$fo_orca_log"))"
[ -z "$(ls -A "$fo_lock_dir")" ] && ok || bad "3218: --route-override failure releases startup lock cleanly ($(ls "$fo_lock_dir"))"

# 3218-6: negative paths — pick exit 3 or no alternate fails closed, never falls back to sonnet/paused models, releases lock.
rm -f "$fo_agy_state"
FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$fo_agy_state" "$PYTHON" "$here/../agy-signin.py" mark thishost >/dev/null
FO_PICK_MODE=exit3 fo_run "#3218|fullstack-dev" --sensitive
[ "$fo_ec" = 3 ] && ok || bad "3218: agy_host_rule before with pick exit 3 fails closed with exit 3 ($fo_ec) $(cat "$tmp/fo.err")"
! grep -Fq 'orchestration worker-start' "$fo_orca_log" \
  && ok || bad "3218: agy_host_rule before exit 3 starts no worker ($(grep 'worker-start' "$fo_orca_log"))"
[ -z "$(ls -A "$fo_lock_dir")" ] && ok || bad "3218: agy_host_rule before exit 3 releases startup lock ($(ls "$fo_lock_dir"))"

rm -f "$fo_agy_state"
FO_PICK_MODE=exit3 FO_SCREEN="$tmp/fo-login.txt" fo_run "#3218|fullstack-dev" --sensitive
[ "$fo_ec" = 3 ] && ok || bad "3218: agy_host_rule after with pick exit 3 fails closed with exit 3 ($fo_ec) $(cat "$tmp/fo.err")"
[ "$(grep -c 'orchestration worker-start' "$fo_orca_log")" = 1 ] && ! grep -Fq -- '--agent claude' "$fo_orca_log" \
  && ok || bad "3218: agy_host_rule after exit 3 starts no fallback worker ($(grep 'worker-start' "$fo_orca_log"))"
[ -z "$(ls -A "$fo_lock_dir")" ] && ok || bad "3218: agy_host_rule after exit 3 releases startup lock ($(ls "$fo_lock_dir"))"

for neg_mode in exit3 empty same; do
  rm -f "$fo_agy_state"
  FO_PICK_MODE="$neg_mode" FO_AGY_START=sync_fg fo_run "#3218|fullstack-dev" --sensitive
  [ "$fo_ec" = 3 ] && ok || bad "3218: agent_not_in_foreground ($neg_mode) fails closed with exit 3 ($fo_ec) $(cat "$tmp/fo.err")"
  [ "$(grep -c 'orchestration worker-start' "$fo_orca_log")" = 2 ] && ! grep -Fq -- '--agent claude' "$fo_orca_log" \
    && ok || bad "3218: agent_not_in_foreground ($neg_mode) starts no fallback worker ($(grep 'worker-start' "$fo_orca_log"))"
  [ -z "$(ls -A "$fo_lock_dir")" ] && ok || bad "3218: agent_not_in_foreground ($neg_mode) releases startup lock ($(ls "$fo_lock_dir"))"
done

# 3218-7: real usage-gate.py with paused claude/fable, claude/opus, claude/sonnet, grok -> fails closed (exit 3), never starts paused/sonnet.
fo_real_ug="$tmp/fo-real-ug.py"
fo_ug_state="$tmp/fo-real-ug-state"
fo_ug_cfg="$tmp/fo-real-ug.config.json"
mkdir -p "$fo_ug_state"
cat >"$fo_ug_cfg" <<'EOS'
{
  "default_ceiling": 95,
  "ceilings": {"claude": 99, "antigravity": 95},
  "last_good_max_age_min": 120,
  "reserve_weights": {"default": 1, "strong": 2},
  "pauses": [
    {"provider": "grok", "until": "2099-01-01", "reason": "paused"},
    {"provider": "claude/fable", "until": "2099-01-01", "reason": "fable paused"},
    {"provider": "claude/opus", "until": "2099-01-01", "reason": "opus paused"},
    {"provider": "claude/sonnet", "until": "2099-01-01", "reason": "sonnet paused"},
    {"provider": "claude/haiku", "until": "2099-01-01", "reason": "haiku paused"}
  ]
}
EOS
cat >"$fo_real_ug" <<EOS
#!/usr/bin/env python3
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location("ug_3218", "$here/../usage-gate.py")
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)
now_ts = time.time()
ug.READERS["antigravity"] = lambda now=None: {"gemini-pro": {"pct": 100.0, "resets_at": now_ts + 3600, "observed_at": now_ts}, "gemini-flash": {"pct": 100.0, "resets_at": now_ts + 3600, "observed_at": now_ts}}
ug.READERS["claude"] = lambda now=None: {"pct": 10.0, "resets_at": now_ts + 3600, "observed_at": now_ts, "accounts": 1}
ug.running_reserve = lambda *a, **k: (0, 0.0)
ug.link_presets = lambda: None
raise SystemExit(ug.main(sys.argv[1:]))
EOS
chmod +x "$fo_real_ug"
rm -f "$fo_agy_state"
FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" AGY_UNAVAILABLE_STATE="$fo_agy_state" "$PYTHON" "$here/../agy-signin.py" mark thishost >/dev/null
FO_PICK_CLI="$fo_real_ug" FO_UG_STATE="$fo_ug_state" FO_UG_CFG="$fo_ug_cfg" fo_run "#3218|fullstack-dev" --sensitive
[ "$fo_ec" = 3 ] && ok || bad "3218: real usage-gate.py all-paused backups fail closed with exit 3 ($fo_ec) $(cat "$tmp/fo.err")"
! grep -Fq 'orchestration worker-start' "$fo_orca_log" \
  && ok || bad "3218: real usage-gate.py never starts paused claude/fable, grok, or hard-coded sonnet ($(grep 'worker-start' "$fo_orca_log"))"
[ -z "$(ls -A "$fo_lock_dir")" ] && ok || bad "3218: real usage-gate.py fail-closed releases startup lock ($(ls "$fo_lock_dir"))"

# 3218-8: live dispatch created despite agent_not_in_foreground failure keeps the worktree and never starts a backup.
for live_mode in opus exit3; do
  rm -f "$fo_agy_state"
  FO_PICK_MODE="$live_mode" FO_AGY_START=sync_fg FO_LIVE_AFTER_START=ctx_live_fg fo_run "#3218|fullstack-dev" --sensitive
  [ "$fo_ec" = 0 ] && ok || bad "3218: live dispatch despite agent_not_in_foreground ($live_mode) exits 0 ($fo_ec) $(cat "$tmp/fo.err")"
  grep -Fxq 'ctx_live_fg' "$tmp/fo.out" \
    && ok || bad "3218: live dispatch despite agent_not_in_foreground ($live_mode) prints live dispatch ($(cat "$tmp/fo.out"))"
  ! grep -Fq -- '--failed' "$fo_pick_log" \
    && ok || bad "3218: live dispatch despite agent_not_in_foreground ($live_mode) skips backup pick ($(cat "$fo_pick_log"))"
  [ "$(grep -c 'orchestration worker-start' "$fo_orca_log")" = 2 ] && ! grep -Fq -- '--agent claude' "$fo_orca_log" \
    && ok || bad "3218: live dispatch despite agent_not_in_foreground ($live_mode) starts no second worker ($(grep 'worker-start' "$fo_orca_log"))"
  ! grep -Fq 'worktree rm' "$fo_orca_log" \
    && ok || bad "3218: live dispatch despite agent_not_in_foreground ($live_mode) does not remove worktree"
done

echo "worker-startup: $pass passed, $fail failed"
[ "$fail" = 0 ]
