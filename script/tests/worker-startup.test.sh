#!/usr/bin/env bash
# Tests for worker-startup.sh: host-check (pull, pins, conditional bun install) and --run delegation.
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
cat >"$bin/bun" <<'EOS'
#!/usr/bin/env bash
if [ "$1" = --version ] || [ "$1" = -v ]; then echo 1.0.0; exit 0; fi
echo "install $(pwd) $*" >>"${BUN_LOG:?}"
exit 0
EOS
chmod +x "$bin/bun"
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
for form in 'Refs: #7' 'Closes #7' 'Refs a/b#7'; do
  sed "s|^Refs #968\$|$form|" "$nofin_spec" >"$tmp/refsform.txt"
  ws968_run "$tmp/orca-refsform.log" run_refsform "$tmp/refsform.txt"
  [ "$ec_968" = 0 ] && ! grep -q '^Refs #1$' "$tmp/orca-refsform.log" && ok || bad "'$form' is a Refs line, so none is injected ($ec_968) $(cat "$tmp/run-968.err")"
done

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
dispatch_run() { # <spec_file> [repo selector]
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-dispatch.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    WORKER_STARTUP_STATE="$launch_state" \
    bash --noprofile --norc "$script" --run run_x --spec "$1" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name n1 --repo "${2:-path:$clean}" >/dev/null 2>&1
  set -e
}
sed 's#^Refs \#1#Refs mingster/dotfiles\#816#' "$spec_file" >"$tmp/spec-repo.txt"
dispatch_run "$tmp/spec-repo.txt"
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
WORKER_PLACEMENT_RECENT_FILE="$tmp/bind-recent.json" orca_stub="$tmp/orca-bind-order" dispatch_run "$tmp/spec-repo.txt"
[ "$(jq -r '.starts[-1].dispatch // empty' "$tmp/bind-recent.json" 2>/dev/null)" = ctx_9495d9c62de4 ] \
  && ok || bad "placed start binds its claim to the new dispatch ($(cat "$tmp/bind-recent.json" 2>&1))"
[ "$(jq -r '.starts[-1].dispatch // empty' "$tmp/bind-at-show.json" 2>/dev/null)" = ctx_9495d9c62de4 ] \
  && ok || bad "the claim is bound before the readiness wait ($(cat "$tmp/bind-at-show.json" 2>&1))"
# Short Refs #N: owner/repo comes from the origin of --repo id:<id> or a bare directory path
mkdir -p "$tmp/gh-repo"
git -C "$tmp/gh-repo" init -q
git -C "$tmp/gh-repo" remote add origin git@github.com:acme/widgets.git
sed 's#^Refs \#1#Refs \#817#' "$spec_file" >"$tmp/spec-short.txt"
dispatch_run "$tmp/spec-short.txt" id:repo_gh
grep -qE '^817'$'\t''[0-9T:Z-]+'$'\t''acme/widgets'$'\t''fullstack-dev$' "$TEAM_AUDIT_DISPATCHES" \
  && ok || bad "short Refs #N with --repo id:<id> resolves owner/repo ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
sed 's#^Refs \#1#Refs \#818#' "$spec_file" >"$tmp/spec-short2.txt"
dispatch_run "$tmp/spec-short2.txt" "$tmp/gh-repo"
grep -qE '^818'$'\t''[0-9T:Z-]+'$'\t''acme/widgets'$'\t''fullstack-dev$' "$TEAM_AUDIT_DISPATCHES" \
  && ok || bad "short Refs #N with a bare directory --repo resolves owner/repo ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
# An existing zero byte log still gets the header
: >"$TEAM_AUDIT_DISPATCHES"
dispatch_run "$tmp/spec-repo.txt"
[ "$(head -1 "$TEAM_AUDIT_DISPATCHES")" = $'issue\tdispatched_at\trepo\trole' ] \
  && ok || bad "zero byte dispatch log gets the header ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
# 1839: an older 3 column log keeps its header and rows; a new start appends a 4 column row after them.
printf 'issue\tdispatched_at\trepo\n815\t2026-11-01T00:00:00Z\tmingster/dotfiles\n' >"$TEAM_AUDIT_DISPATCHES"
dispatch_run "$tmp/spec-repo.txt"
[ "$(head -2 "$TEAM_AUDIT_DISPATCHES")" = $'issue\tdispatched_at\trepo\n815\t2026-11-01T00:00:00Z\tmingster/dotfiles' ] \
  && grep -qE '^816'$'\t''[0-9T:Z-]+'$'\t''mingster/dotfiles'$'\t''fullstack-dev$' "$TEAM_AUDIT_DISPATCHES" \
  && ok || bad "1839: a 3 column log keeps its rows and gets a 4 column row ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
: >"$TEAM_AUDIT_DISPATCHES"
dispatch_run "$tmp/spec-repo.txt"
rows_before=$(wc -l <"$TEAM_AUDIT_DISPATCHES")
# brief-lint accepts a multi-slash ref the dispatch parser does not read: no issue number, so no row
sed 's#^Refs \#1#Refs a/b/c\#5#' "$spec_file" >"$tmp/spec-noref.txt"
dispatch_run "$tmp/spec-noref.txt"
[ "$(wc -l <"$TEAM_AUDIT_DISPATCHES")" = "$rows_before" ] && ! grep -qE '^'$'\t' "$TEAM_AUDIT_DISPATCHES" \
  && ok || bad "brief without a parsable Refs ...#N appends no row ($(cat "$TEAM_AUDIT_DISPATCHES" 2>&1))"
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
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_y --spec "$spec_file" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --worktree-path /abs/wt 2>"$tmp/cursor.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "cursor run exits 0 ($ec)"
grep -q -- '--run run_y' "$tmp/cursor.args" && grep -q composer-2.5 "$tmp/cursor.args" && ok || bad "cursor helper args"

# Cursor receives the same Finish block: a PR stays in review, and no PR goes to Done.
rm -f "$tmp/cursor.args"
set +e
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_cursor_fin --spec "$nofin_spec" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --worktree-path /abs/wt 2>"$tmp/cursor-fin.err"
ec_cfin=$?
set -e
[ "$ec_cfin" = 0 ] && ok || bad "cursor no-Finish brief exits 0 ($ec_cfin) $(cat "$tmp/cursor-fin.err")"
cursor_spec="$tmp/cursor.spec"
grep -q 'workspace-status in-review' "$cursor_spec" && ok || bad "cursor Finish should set in-review when there is a PR ($(cat "$cursor_spec" 2>/dev/null))"
grep -q 'Read these files before any work' "$cursor_spec" && ok || bad "cursor spec should carry the role preamble"
grep -q 'workspace-status completed' "$cursor_spec" && ok || bad "cursor Finish should set completed when there is no PR"
grep -q 'no pull request' "$cursor_spec" && ok || bad "cursor Finish should name the no-PR case"

# --- AGENT_STATE_DIR config resolution + state dir fast-forward in host-check ---
state_repo="$tmp/agent-state"
state_bare="$tmp/agent-state.git"
make_repo "$state_repo" "$state_bare"
app_from_state="$tmp/app-from-state"
app_from_state_bare="$tmp/app-from-state.git"
make_repo "$app_from_state" "$app_from_state_bare"
cat >"$state_repo/fleet-pull.json" <<EOF
{"hosts":[],"repos":["$app_from_state"]}
EOF
git -C "$state_repo" add fleet-pull.json
git -C "$state_repo" commit -qm state-cfg
git -C "$state_repo" push -q origin main
origin_commit "$state_bare"
origin_commit "$app_from_state_bare"
state_tip=$(git --git-dir="$state_bare" rev-parse refs/heads/main)
app_state_tip=$(git --git-dir="$app_from_state_bare" rev-parse refs/heads/main)
set +e
env -u FLEET_PULL_CONFIG PATH="$bin:$PATH" AGENT_STATE_DIR="$state_repo" bash "$script" --host-check 2>"$tmp/h-state.err"
ec=$?
set -e
[ "$ec" = 0 ] && ok || bad "host-check with AGENT_STATE_DIR/fleet-pull.json exits 0 ($ec) $(cat "$tmp/h-state.err")"
[ "$(git -C "$state_repo" rev-parse HEAD)" = "$state_tip" ] && ok || bad "host-check fast-forwards AGENT_STATE_DIR"
[ "$(git -C "$app_from_state" rev-parse HEAD)" = "$app_state_tip" ] && ok || bad "host-check fast-forwards repo from AGENT_STATE_DIR config"

# --- Remote start (--on): pulls dotfiles, app checkout and state dir on target host, and refuses on failure ---
rem_home="$tmp/rem-home"
mkdir -p "$rem_home"
rem_dotfiles="$rem_home/dotfiles"
rem_dotfiles_bare="$tmp/rem-dotfiles.git"
make_repo "$rem_dotfiles" "$rem_dotfiles_bare"
mkdir -p "$rem_dotfiles/script"
cp "$script" "$rem_dotfiles/script/worker-startup.sh"
cp "$here/../worker-preamble.py" "$rem_dotfiles/script/worker-preamble.py"
chmod +x "$rem_dotfiles/script/worker-startup.sh"
git -C "$rem_dotfiles" add script/worker-startup.sh script/worker-preamble.py
git -C "$rem_dotfiles" commit -qm add-startup
git -C "$rem_dotfiles" push -q origin main

rem_state="$rem_home/agent-state"
rem_state_bare="$tmp/rem-state.git"
make_repo "$rem_state" "$rem_state_bare"
rem_app="$tmp/rem-app"
rem_app_bare="$tmp/rem-app.git"
make_repo "$rem_app" "$rem_app_bare"
cat >"$rem_state/fleet-pull.json" <<EOF
{"hosts":[],"repos":["$rem_dotfiles","$rem_app"]}
EOF
git -C "$rem_state" add fleet-pull.json
git -C "$rem_state" commit -qm rem-cfg
git -C "$rem_state" push -q origin main

origin_commit "$rem_dotfiles_bare"
origin_commit "$rem_state_bare"
origin_commit "$rem_app_bare"
rem_dotfiles_tip=$(git --git-dir="$rem_dotfiles_bare" rev-parse refs/heads/main)
rem_state_tip=$(git --git-dir="$rem_state_bare" rev-parse refs/heads/main)
rem_app_tip=$(git --git-dir="$rem_app_bare" rev-parse refs/heads/main)

cat >"$bin/claude" <<'EOS'
#!/bin/sh
exit 0
EOS
chmod +x "$bin/claude"

orca_remote_stub="$tmp/orca-remote"
cat >"$orca_remote_stub" <<EOS
#!/usr/bin/env bash
set -e
log="\${ORCA_STUB_LOG:-/dev/null}"
printf '%s\n' "\$0 \$*" >>"\$log"
case " \$* " in
  *" repo list "*)
    for d in "$tmp"/*/; do printf '{"id":"repo_fx_%s","path":"%s"}\n' "\$(basename "\$d")" "\${d%/}"; done | jq -cs '{ok:true,result:{repos:.}}'
    exit 0
    ;;
  *" worktree create "*)
    printf '%s\n' "{\"ok\":true,\"result\":{\"worktree\":{\"path\":\"$wt_proof\"}}}"
    exit 0
    ;;
  *" terminal create "*)
    cmd=""
    while [ \$# -gt 0 ]; do
      if [ "\$1" = "--command" ]; then cmd=\$2; break; fi
      shift
    done
    set +e
    HOME="$rem_home" AGENT_STATE_DIR="$rem_state" FLEET_PULL_CONFIG="" PATH="$bin:/usr/bin:/bin" bash -c "\$cmd" >"$tmp/rem-term.out" 2>&1
    rc=\$?
    set -e
    printf '%s' "\$rc" >"$tmp/rem-term.rc"
    printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_rem_1"}}}'
    exit 0
    ;;
  *" terminal wait "*)
    rc=\$(cat "$tmp/rem-term.rc")
    printf '%s\n' "{\"ok\":true,\"result\":{\"wait\":{\"satisfied\":true,\"status\":\"exited\",\"exitCode\":\$rc}}}"
    exit 0
    ;;
  *" terminal close "*)
    printf '%s\n' '{"ok":true,"result":{}}'
    exit 0
    ;;
  *" orchestration worker-start "*)
    printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_rem","state":"ready","terminal":"term_rem_worker"}}'
    exit 0
    ;;
  *" terminal rename "*|*" terminal set-pane-title "*)
    printf '%s\n' '{"ok":true,"result":{}}'
    exit 0
    ;;
  *" terminal list "*)
    printf '%s\n' '{"ok":true,"result":{"terminals":[{"handle":"term_rem_worker","worktreePath":"$wt_proof"},{"handle":"term_rem_extra","worktreePath":"$wt_proof"},{"handle":"term_rem_other","worktreePath":"/elsewhere/other"}]}}'
    exit 0
    ;;
  *" orchestration task-list "*|*" orchestration worker-list "*)
    printf '%s\n' '{"ok":true,"result":{"tasks":[],"workers":[]}}'
    exit 0
    ;;
esac
exit 99
EOS
chmod +x "$orca_remote_stub"

# Dirty remote app checkout -> remote start must refuse before worker-start
echo dirty_change >>"$rem_app/README"
: >"$tmp/orca-rem-fail.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-rem-fail.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_rem_dirty --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on rem-env --name n_rem --repo "path:$rem_app" 2>"$tmp/rem-dirty.err"
ec_rem_dirty=$?
set -e
[ "$ec_rem_dirty" -ne 0 ] && ok || bad "remote start with dirty target app checkout should exit non-zero"
grep -q 'orchestration worker-start' "$tmp/orca-rem-fail.log" && bad "remote start should not worker-start when target host check fails" || ok

# Clean remote checkouts -> remote start pulls dotfiles, state dir, and app checkout on target host and starts worker
git -C "$rem_app" checkout -q -- README
: >"$tmp/orca-rem-ok.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-rem-ok.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_rem_ok --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on rem-env --name n_rem --repo "path:$rem_app" 2>"$tmp/rem-ok.err"
ec_rem_ok=$?
set -e
[ "$ec_rem_ok" = 0 ] && ok || bad "remote start with clean target checkouts exits 0 ($ec_rem_ok) $(cat "$tmp/rem-ok.err") $(cat "$tmp/rem-term.out" 2>/dev/null)"
[ "$(git -C "$rem_dotfiles" rev-parse HEAD)" = "$rem_dotfiles_tip" ] && ok || bad "remote dotfiles fast-forwarded"
[ "$(git -C "$rem_state" rev-parse HEAD)" = "$rem_state_tip" ] && ok || bad "remote state dir fast-forwarded"
[ "$(git -C "$rem_app" rev-parse HEAD)" = "$rem_app_tip" ] && ok || bad "remote app checkout fast-forwarded"
grep -q 'orchestration worker-start' "$tmp/orca-rem-ok.log" && ok || bad "remote start dispatches after target host check"
# 2136: a start with --on naming another host gates on that host; the gate stub records the arguments
grep -Fq -- 'usage-gate check --provider claude --model claude-sonnet-5-5-medium --host rem-env' "$gate_invoked" && ok \
  || bad "remote start passes --host rem-env to usage-gate check ($(tail -3 "$gate_invoked"))"

# --- Stall restart mode (--task + --retry-of + --worktree) ---
: >"$tmp/orca-retry.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-retry.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_retry --task task_123 --retry-of disp_old --worktree "wt::/p" \
  --agent claude --from term_coord 2>"$tmp/retry.err"
ec_retry=$?
set -e
[ "$ec_retry" = 0 ] && ok || bad "stall restart via worker-startup exits 0 ($ec_retry) $(cat "$tmp/retry.err")"
grep -q 'orchestration worker-start.*--task task_123.*--retry-of disp_old' "$tmp/orca-retry.log" && ok || bad "stall restart forwards --task and --retry-of to worker-start"

# --- worker placement (fake load source + worker-placement.py) ---
cat >"$tmp/load-overflow.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=15.0 15.0 15.0\n'
printf 'host-overflow cores=8 load=2.0 2.0 2.0\n'
printf 'host-skip cores=8 load=1.0 unreachable\n'
EOS
chmod +x "$tmp/load-overflow.sh"
cat >"$tmp/load-all-over.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=15.0 15.0 15.0\n'
printf 'host-overflow cores=8 load=9.0 9.0 9.0\n'
EOS
chmod +x "$tmp/load-all-over.sh"
# Primary busier than overflow: the local host ranks on share then load per core (#2086), so overflow wins on load, not on order.
cat >"$tmp/load-primary-busy.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=3.0 3.0 3.0\n'
printf 'host-overflow cores=8 load=1.0 1.0 1.0\n'
printf 'host-skip cores=8 load=1.0 1.0 unreachable\n'
EOS
chmod +x "$tmp/load-primary-busy.sh"
set +e
out_overflow=$(FLEET_LOAD_SCRIPT="$tmp/load-overflow.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" 2>"$tmp/placement1.err")
ec_overflow=$?
set -e
[ "$ec_overflow" = 0 ] && ok || bad "placement picks overflow when primary over limit ($ec_overflow)"
grep -q 'host=host-overflow load_1m=2.0' <<<"$out_overflow" && ok || bad "overflow placement line ($out_overflow)"

set +e
out_refuse=$(FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" 2>"$tmp/placement2.err")
ec_refuse=$?
set -e
[ "$ec_refuse" -ne 0 ] && ok || bad "placement refuses when every host is over ($ec_refuse)"
grep -Fq 'host-overflow=load(9.0/8.0) host-primary=load(15.0/12.0)' <<<"$out_refuse" && ok || bad "refuse names each host's load reason (#2671) ($out_refuse)"

set +e
out_skip=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-busy.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" 2>"$tmp/placement3.err")
ec_skip=$?
set -e
[ "$ec_skip" = 0 ] && ok || bad "placement skips unreadable host ($ec_skip)"
grep -q 'host=host-overflow' <<<"$out_skip" && ok || bad "skipped unreadable host, busier primary loses to overflow ($out_skip)"

set +e
out_pickonly=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-busy.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  bash "$script" --pick-host-only --spec "$spec_file" 2>"$tmp/pickonly.err")
ec_pickonly=$?
set -e
[ "$ec_pickonly" = 0 ] && ok || bad "--pick-host-only exits 0 ($ec_pickonly)"
grep -q 'worker-placement: host=host-overflow' <<<"$out_pickonly" && ok || bad "pick-host-only output ($out_pickonly)"

# Explicit --on: remote start still uses the given environment (placement not applied)
: >"$tmp/orca-explicit-on.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-explicit-on.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_explicit_on --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on rem-env --name n_rem --repo "path:$rem_app" 2>"$tmp/explicit-on.err"
ec_explicit=$?
set -e
[ "$ec_explicit" = 0 ] && ok || bad "explicit --on run exits 0 despite all-over load sensor ($ec_explicit)"
grep -q 'worker-placement:' "$tmp/explicit-on.err" && bad "explicit --on must not run placement" || ok

# Local host: 0.75 load per core (9 on 12) is over — overflow wins under ceiling
cat >"$tmp/load-local-percore.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=12 load=9.0 9.0 9.0\n'
printf 'host-overflow cores=8 load=2.0 2.0 2.0\n'
EOS
chmod +x "$tmp/load-local-percore.sh"
set +e
out_percore=$(FLEET_LOAD_SCRIPT="$tmp/load-local-percore.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" 2>"$tmp/placement-percore.err")
ec_percore=$?
set -e
[ "$ec_percore" = 0 ] && ok || bad "local 0.75 per core picks overflow ($ec_percore)"
grep -q 'host=host-overflow load_1m=2.0' <<<"$out_percore" && ok || bad "per-core overflow line ($out_percore)"

# Browser routing: prose "secrets" stays code; explicit Host role: browser uses browser host
secrets_spec="$tmp/secrets-spec.txt"
printf 'Never record secrets in the brief.\nDo code work.\n' >"$secrets_spec"
set +e
out_secrets=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-busy.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$secrets_spec" 2>"$tmp/placement-secrets.err")
ec_secrets=$?
set -e
[ "$ec_secrets" = 0 ] && ok || bad "secrets prose stays code ($ec_secrets)"
grep -q 'host=host-overflow' <<<"$out_secrets" && ok || bad "code host for secrets prose ($out_secrets)"
browser_spec="$tmp/browser-spec.txt"
printf 'Host role: browser\n\nOpen staging and check UI.\n' >"$browser_spec"
cat >"$tmp/load-browser.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-browser cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-browser.sh"
set +e
out_browser=$(FLEET_LOAD_SCRIPT="$tmp/load-browser.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$browser_spec" 2>"$tmp/placement-browser.err")
ec_browser=$?
set -e
[ "$ec_browser" = 0 ] && ok || bad "browser role line picks browser host ($ec_browser)"
grep -q 'host=host-browser' <<<"$out_browser" && ok || bad "browser host placement ($out_browser)"

# Remote repo map: translated id on worktree create for auto-picked remote host
cat >"$tmp/load-remote-map.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=15.0 15.0 15.0\n'
printf 'host-remote cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-remote-map.sh"
set +e
out_map_json=$(FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" --repo "id:local-app-id" --json 2>"$tmp/repo-map-pick.err")
ec_map_json=$?
set -e
[ "$ec_map_json" = 0 ] && ok || bad "repo map pick exits 0 ($ec_map_json)"
grep -q '"repo":"id:remote-app-id"' <<<"$out_map_json" && ok || bad "pick JSON includes mapped repo ($out_map_json)"
: >"$tmp/orca-repo-map.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-repo-map.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$script" --run run_repo_map --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_map --repo "id:local-app-id" 2>"$tmp/repo-map.err"
ec_repo_map=$?
set -e
[ "$ec_repo_map" = 0 ] && ok || bad "remote repo map run exits 0 ($ec_repo_map) $(cat "$tmp/repo-map.err")"
grep -q 'worktree create' "$tmp/orca-repo-map.log" && ok || bad "repo map worktree create logged"
grep -q 'id:remote-app-id' "$tmp/orca-repo-map.log" && ok || bad "worktree create uses mapped remote repo id ($(cat "$tmp/orca-repo-map.log"))"

# Explicit --on (#1230): a local repo id maps through worker_placement.repos; a remote id passes as given.
for on_case in local-app-id remote-app-id; do
  : >"$tmp/orca-on-$on_case.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-on-$on_case.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
    bash --noprofile --norc "$script" --run "run_on_$on_case" --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --on host-remote --name "n_on_$on_case" --repo "id:$on_case" 2>"$tmp/on-$on_case.err"
  ec_on=$?
  set -e
  [ "$ec_on" = 0 ] && ok || bad "--on host-remote --repo id:$on_case exits 0 ($ec_on) $(cat "$tmp/on-$on_case.err")"
  grep 'worktree create' "$tmp/orca-on-$on_case.log" | grep -q -- '--repo id:remote-app-id' && ok \
    || bad "--on with id:$on_case creates the worktree from id:remote-app-id ($(grep 'worktree create' "$tmp/orca-on-$on_case.log"))"
done

# Remote worker titles: terminal rename and set-pane-title must carry --environment <host> (the local orca cannot see a remote handle).
for t in rename set-pane-title; do
  grep "terminal $t" "$tmp/orca-on-remote-app-id.log" | grep -q -- '--environment host-remote' && ok \
    || bad "remote worker: terminal $t must pass --environment host-remote ($(grep "terminal $t" "$tmp/orca-on-remote-app-id.log"))"
done

# #1653: the remote start closes the extra terminal on that host, keeps the worker and other worktrees.
grep -q -- "terminal close --terminal term_rem_extra --environment host-remote" "$tmp/orca-on-remote-app-id.log" && ok \
  || bad "remote extra terminal should be closed with --environment host-remote ($(grep 'terminal close' "$tmp/orca-on-remote-app-id.log"))"
grep "terminal close" "$tmp/orca-on-remote-app-id.log" | grep -q -e term_rem_worker -e term_rem_other && bad "remote close must keep the worker and other worktrees" || ok

# Brief lint with --on (#1233): lint_dir comes from the local --repo, so checks-local is required only for repos that have it.
sed 's#Run bash script/checks-local.sh\.#Run npm test.#' "$spec_file" >"$tmp/spec-no-checks.txt"
mkdir -p "$tmp/lint-nochecks" "$tmp/lint-haschecks/script"
: >"$tmp/lint-haschecks/script/checks-local.sh"
for lint_case in nochecks:0 haschecks:1; do
  lc_name=${lint_case%%:*}
  lc_want=${lint_case##*:}
  : >"$tmp/orca-lint-on-$lc_name.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-lint-on-$lc_name.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
    bash --noprofile --norc "$script" --run "run_lint_on_$lc_name" --spec "$tmp/spec-no-checks.txt" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --on host-remote --name "n_lint_$lc_name" --repo "id:repo_fx_lint-$lc_name" 2>"$tmp/lint-on-$lc_name.err"
  lc_ec=$?
  set -e
  if [ "$lc_want" = 0 ]; then
    [ "$lc_ec" = 0 ] && ok || bad "--on remote with a repo lacking checks-local passes lint ($lc_ec) $(cat "$tmp/lint-on-$lc_name.err")"
  else
    [ "$lc_ec" -ne 0 ] && grep -q 'checks-local' "$tmp/lint-on-$lc_name.err" && ok \
      || bad "--on remote with a repo having checks-local still requires it ($lc_ec) $(cat "$tmp/lint-on-$lc_name.err")"
  fi
done

# --repo path:<dir> resolves to its Orca repo id before placement, so it places like id:.
mkdir -p "$tmp/pathapp"
sed 's/"local-app-id"/"repo_fx_pathapp"/' "$tmp/fleet-placement.json" >"$tmp/fleet-placement-path.json"
for case_dir in pathapp:0 pathunknown:1; do
  cd_name=${case_dir%%:*}
  : >"$tmp/orca-path-$cd_name.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-path-$cd_name.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-placement-path.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
    bash --noprofile --norc "$script" --run "run_$cd_name" --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name "n_$cd_name" --repo "path:$tmp/$cd_name" >"$tmp/path-$cd_name.out" 2>"$tmp/path-$cd_name.err"
  ec_path=$?
  set -e
  if [ "$cd_name" = pathapp ]; then
    [ "$ec_path" = 0 ] && ok || bad "path: repo run exits 0 ($ec_path) $(cat "$tmp/path-$cd_name.err")"
    grep -q 'worker-placement: host=host-remote' "$tmp/path-$cd_name.out" && ok || bad "path: repo is placed on the remote host ($(cat "$tmp/path-$cd_name.out"))"
    grep -q 'id:remote-app-id' "$tmp/orca-path-$cd_name.log" && ok || bad "path: repo uses the mapped remote repo id ($(cat "$tmp/orca-path-$cd_name.log"))"
  else
    [ "$ec_path" != 0 ] && ok || bad "unknown path: repo must be refused"
    grep -q 'refused: no Orca repo id for path:' "$tmp/path-$cd_name.err" && ok || bad "unknown path: names the refusal ($(cat "$tmp/path-$cd_name.err"))"
  fi
done

# #2348: bare local path --repo <dir> (without path:) maps to remote hosts via Orca repo id or repo_roots.
mkdir -p "$tmp/bareapp"
cat >"$tmp/fleet-placement-bare.json" <<EOF
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12},
  "repo_roots": {"mingster/bare-app": "$tmp/bareapp"},
  "worker_placement": {
    "order": ["host-primary", "host-remote"],
    "repos": {"host-remote": {"mingster/bare-app": "id:remote-bare-id"}}
  }
}
EOF
: >"$tmp/orca-bareapp.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-bareapp.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement-bare.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$script" --run run_bareapp --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_bareapp --repo "$tmp/bareapp" >"$tmp/bareapp.out" 2>"$tmp/bareapp.err"
ec_bare=$?
set -e
[ "$ec_bare" = 0 ] && ok || bad "2348: bare local path --repo exits 0 ($ec_bare) $(cat "$tmp/bareapp.err")"
grep -q 'worker-placement: host=host-remote' "$tmp/bareapp.out" && ok || bad "2348: bare local path places on host-remote ($(cat "$tmp/bareapp.out"))"
grep -q 'id:remote-bare-id' "$tmp/orca-bareapp.log" && ok || bad "2348: bare local path uses mapped remote repo id ($(cat "$tmp/orca-bareapp.log"))"

# Cursor on a placed remote host must receive that host's repo selector, not the caller's.
rm -f "$tmp/cursor.args"
set +e
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_cursor_map --spec "$spec_file" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --name n_cmap --repo "id:local-app-id" 2>"$tmp/cursor-map.err"
ec_cmap=$?
set -e
[ "$ec_cmap" = 0 ] && ok || bad "cursor placed remote run exits 0 ($ec_cmap) $(cat "$tmp/cursor-map.err")"
grep -q -- '--on host-remote' "$tmp/cursor.args" && ok || bad "cursor helper receives the placed host ($(cat "$tmp/cursor.args" 2>/dev/null))"
grep -q -- '--repo id:remote-app-id' "$tmp/cursor.args" && ok || bad "cursor helper receives the placed repo ($(cat "$tmp/cursor.args" 2>/dev/null))"
grep -q 'id:local-app-id' "$tmp/cursor.args" && bad "cursor helper must not keep the local repo id ($(cat "$tmp/cursor.args"))" || ok

# Missing fleet config: skip placement and start locally; malformed config still refuses
no_cfg_path="$tmp/no-fleet-placement.json"
set +e
out_no_cfg=$(FLEET_WATCH_CONFIG="$no_cfg_path" \
  bash "$script" --pick-host-only --spec "$spec_file" 2>"$tmp/placement-nocfg.err")
ec_no_cfg=$?
set -e
[ "$ec_no_cfg" = 0 ] && ok || bad "--pick-host-only without fleet config exits 0 ($ec_no_cfg)"
grep -q 'worker-placement: skipped (no fleet config)' "$tmp/placement-nocfg.err" && ok || bad "missing config skip line ($(cat "$tmp/placement-nocfg.err"))"
printf '{not-json' >"$tmp/fleet-broken.json"
set +e
out_broken=$(FLEET_WATCH_CONFIG="$tmp/fleet-broken.json" bash "$script" --pick-host-only --spec "$spec_file" 2>"$tmp/placement-broken.err")
ec_broken=$?
set -e
[ "$ec_broken" -ne 0 ] && ok || bad "malformed fleet config refuses ($ec_broken)"
: >"$tmp/orca-nocfg.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-nocfg.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$no_cfg_path" \
  bash --noprofile --norc "$script" --run run_nocfg --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_nc --repo "path:$clean" 2>"$tmp/run-nocfg.err"
ec_run_nocfg=$?
set -e
[ "$ec_run_nocfg" = 0 ] && ok || bad "--run without fleet config starts locally ($ec_run_nocfg)"
grep -q 'worker-placement: skipped (no fleet config)' "$tmp/run-nocfg.err" && ok || bad "run skip placement stderr ($(cat "$tmp/run-nocfg.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-nocfg.log" && ok || bad "local worker-start without fleet config"

# Follow-up 1: --worktree-path stays local, placement is not applied
: >"$tmp/orca-wtpath.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-wtpath.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$script" --run run_wtpath --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --worktree-path "$clean" --repo "id:local-app-id" 2>"$tmp/wtpath.err"
ec_wtpath=$?
set -e
[ "$ec_wtpath" = 0 ] && ok || bad "--worktree-path run exits 0 ($ec_wtpath) $(cat "$tmp/wtpath.err")"
grep -q 'worker-placement:' "$tmp/wtpath.err" && bad "--worktree-path must not run placement" || ok

# #759 case: --worktree-path with no --repo also skips placement
: >"$tmp/orca-wtpath-norepo.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-wtpath-norepo.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_wtpath2 --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --worktree-path "$clean" 2>"$tmp/wtpath-norepo.err"
ec_wtpath2=$?
set -e
[ "$ec_wtpath2" = 0 ] && ok || bad "--worktree-path without --repo exits 0 ($ec_wtpath2) $(cat "$tmp/wtpath-norepo.err")"
grep -q 'worker-placement:' "$tmp/wtpath-norepo.err" && bad "--worktree-path without --repo must not run placement" || ok

# T6 (#2217) on the start path: a worker's worktree links at start, and relinks when its lockfile moved to a new key.
# A Setup: none brief links nothing.
t6wt="$tmp/wt-t6"
git init -q -b main "$t6wt"
mkdir -p "$t6wt/web"; echo '{}' >"$t6wt/web/package.json"; echo lock-a >"$t6wt/web/bun.lock"
git -C "$t6wt" add -A; git -C "$t6wt" commit -qm t6
t6_run() { # <run id> <spec>
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-t6.log" BUN_LOG="$tmp/bun-t6.log" \
    HOME="$tmp/home-t6" NODE_MODULES_STORE="$tmp/store-t6" FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$no_cfg_path" \
    bash --noprofile --norc "$script" --run "$1" --spec "$2" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --worktree-path "$t6wt" 2>>"$tmp/t6.err"
}
mkdir -p "$tmp/home-t6"
grep -v '^Setup:' "$spec_file" >"$tmp/spec-t6-none.txt"; echo 'Setup: none' >>"$tmp/spec-t6-none.txt"
set +e
unset -f python3 2>/dev/null || true
t6_run run_t6_none "$tmp/spec-t6-none.txt"
[ ! -e "$t6wt/web/node_modules" ] && ok || bad "a Setup: none start links nothing"
t6_run run_t6a "$spec_file"; ec_t6a=$?
t6_first=$(cat "$t6wt/web/node_modules/.node-modules-store-key")
echo lock-b >"$t6wt/web/bun.lock"
t6_run run_t6b "$spec_file"; ec_t6b=$?
set -e
[ "$ec_t6a" = 0 ] && [ "$ec_t6b" = 0 ] && ok || bad "T6 starts exit 0 ($ec_t6a $ec_t6b) $(tail -5 "$tmp/t6.err")"
[ -n "$t6_first" ] && [ -d "$tmp/store-t6/$t6_first/node_modules" ] && ok || bad "T6 the start clones the worktree from the store ($t6_first)"
t6_second=$(cat "$t6wt/web/node_modules/.node-modules-store-key")
[ -n "$t6_second" ] && [ "$t6_second" != "$t6_first" ] && [ -d "$tmp/store-t6/$t6_first" ] && ok || bad "T6 a lockfile change relinks at the next start ($t6_first -> $t6_second)"

# Load sensor failure and timeout: refusal line, exit 4, not a generic failure
cat >"$tmp/load-fail.sh" <<'EOS'
#!/usr/bin/env bash
exit 7
EOS
cat >"$tmp/load-hang.sh" <<'EOS'
#!/usr/bin/env bash
sleep 30
EOS
chmod +x "$tmp/load-fail.sh" "$tmp/load-hang.sh"
for sensor_case in fail hang; do
  set +e
  WORKER_PLACEMENT_TIMEOUT=1 FLEET_LOAD_SCRIPT="$tmp/load-$sensor_case.sh" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
    bash "$script" --pick-host-only --spec "$spec_file" >"$tmp/sensor-$sensor_case.out" 2>"$tmp/sensor-$sensor_case.err"
  ec_sensor=$?
  set -e
  [ "$ec_sensor" = 4 ] && ok || bad "load sensor $sensor_case exits 4 ($ec_sensor)"
  grep -q '^worker-placement: refused (load sensor' "$tmp/sensor-$sensor_case.err" && ok || bad "load sensor $sensor_case refusal line ($(cat "$tmp/sensor-$sensor_case.err"))"
done

# Follow-up 2: cursor agent passes the usage gate before the helper is exec'd
: >"$PYTHON3_RUN_ORDER_LOG"
rm -f "$tmp/cursor.args"
set +e
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_gate --spec "$spec_file" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --worktree-path /abs/wt 2>"$tmp/cursor-gate.err"
set -e
grep -q 'stub-gate-ran' "$PYTHON3_RUN_ORDER_LOG" && ok || bad "cursor run must pass the usage gate before exec"
cat >"$tmp/deny-python3" <<EOS
#!/usr/bin/env bash
case "\$1" in *.py) [ "\${2:-}" = check ] && exit 1 ;; esac
exec "$PYTHON" "\$@"
EOS
chmod +x "$tmp/deny-python3"
rm -f "$tmp/cursor.args"
set +e
env -u BASH_ENV \
  PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$tmp/deny-python3" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_gate2 --spec "$spec_file" --title "#1|release-manager" --agent cursor --model composer-2.5 \
  --from term_coord --worktree-path /abs/wt 2>"$tmp/cursor-deny.err"
ec_cdeny=$?
set -e
[ "$ec_cdeny" = 3 ] && ok || bad "cursor run refused by the usage gate exits 3 ($ec_cdeny)"
[ -e "$tmp/cursor.args" ] && bad "cursor helper must not run when the gate refuses" || ok

# Follow-up 3: every host skipped for a missing repo mapping says so
cat >"$tmp/fleet-nomap.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12},
  "worker_placement": {"order": ["host-remote"], "repos": {}}
}
EOF
set +e
out_nomap=$(FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" FLEET_WATCH_CONFIG="$tmp/fleet-nomap.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" --repo "id:local-app-id" 2>/dev/null)
ec_nomap=$?
set -e
[ "$ec_nomap" -ne 0 ] && ok || bad "unmapped repo on every host refuses ($ec_nomap)"
grep -q 'no host has a repo mapping' <<<"$out_nomap" && ok || bad "unmapped refusal names the repo mapping ($out_nomap)"
grep -q 'no readable load' <<<"$out_nomap" && bad "unmapped refusal must not say no readable load" || ok

# Every remote host skipped for no mapping, while the local host has no readable load.
cat >"$tmp/fleet-remote-unmapped.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4, "host-remote-2": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12, "host-remote-2": 12},
  "worker_placement": {"order": ["host-primary", "host-remote", "host-remote-2"], "repos": {}}
}
EOF
cat >"$tmp/load-primary-missing.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-remote cores=8 load=1.0 1.0 1.0\n'
printf 'host-remote-2 cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-primary-missing.sh"
set +e
out_remote_nomap=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-missing.sh" FLEET_WATCH_CONFIG="$tmp/fleet-remote-unmapped.json" \
  "$python3_real" "$placement_py" pick --spec "$spec_file" --repo "id:local-app-id" 2>/dev/null)
ec_remote_nomap=$?
set -e
[ "$ec_remote_nomap" -ne 0 ] && ok || bad "every remote unmapped refuses ($ec_remote_nomap)"
grep -q 'no host has a repo mapping' <<<"$out_remote_nomap" && ok || bad "every remote unmapped names the repo mapping ($out_remote_nomap)"
grep -q 'no readable load' <<<"$out_remote_nomap" && bad "every remote unmapped must not say no readable load" || ok

# The shell refusal line, the one --run prints, says the same thing.
set +e
out_shell_nomap=$(FLEET_LOAD_SCRIPT="$tmp/load-primary-missing.sh" FLEET_WATCH_CONFIG="$tmp/fleet-remote-unmapped.json" \
  bash "$script" --pick-host-only --spec "$spec_file" --repo "id:local-app-id" 2>"$tmp/nomap-shell.err")
ec_shell_nomap=$?
set -e
[ "$ec_shell_nomap" = 4 ] && ok || bad "shell unmapped refusal exits 4 ($ec_shell_nomap) $(cat "$tmp/nomap-shell.err")"
grep -q 'no host has a repo mapping' "$tmp/nomap-shell.err" && ok || bad "shell refusal names the repo mapping ($(cat "$tmp/nomap-shell.err"))"
grep -q 'no readable load' "$tmp/nomap-shell.err" && bad "shell refusal must not say no readable load" || ok

# The route, antigravity, live verifier and duplicate start cases are in worker-startup-route-{1,2}.test.sh.
setup_route_fixtures

# 1221: a worker that vanishes at startup is started once more; a healthy or non-startup failure is not retried.
cat >"$tmp/orca-retry" <<'EOS'
#!/usr/bin/env bash
set -e
printf '%s\n' "$*" >>"$RETRY_LOG"
case "$*" in
  *"worktree create"*)
    printf '%s\n' "{\"ok\":true,\"result\":{\"worktree\":{\"path\":\"${AGY_WT:?}\"}}}"
    ;;
  *"orchestration worker-start"*)
    n=$(grep -c 'orchestration worker-start' "$RETRY_LOG")
    if [ "$RETRY_MODE" = exit_first ] && [ "$n" = 1 ]; then
      echo 'terminal_exited at agent_readiness' >&2
      exit 1
    fi
    printf '{"ok":true,"result":{"dispatchId":"ctx_r%s","taskId":"task_r","runId":"run_r","state":"ready","terminal":"term_r"}}\n' "$n"
    ;;
  *"orchestration worker-show"*)
    if [ "$RETRY_MODE" = ready_then_vanish ] && [[ "$*" == *ctx_r1* ]]; then
      c=$(grep -c 'orchestration worker-show' "$RETRY_LOG")
      if [ "$c" -lt 2 ]; then
        echo '{"ok":true,"result":{"dispatchId":"ctx_r1","state":"ready","stage":"agent_readiness"}}'
      else
        echo '{"ok":true,"result":{"dispatchId":"ctx_r1","state":"failed","stage":"agent_readiness","lastError":"timeout"}}'
      fi
    elif [ "$RETRY_MODE" = vanish_first ] && [[ "$*" == *ctx_r1* ]]; then
      echo '{"ok":true,"result":{"dispatchId":"ctx_r1","state":"failed","stage":{"detail":"agent_readiness"},"lastError":"terminal_exited"}}'
    elif [ "$RETRY_MODE" = other_failure ]; then
      echo '{"ok":true,"result":{"dispatchId":"ctx_r1","state":"failed","lastError":"budget exhausted"}}'
    else
      echo '{"ok":true,"result":{"state":"ready","liveness":"live","terminal":"term_r"}}'
    fi
    ;;
  *"orchestration worker-release"*) echo '{"ok":true,"result":{}}' ;;
  *"orchestration task-list"*|*"orchestration worker-list"*) echo '{"ok":true,"result":{"tasks":[],"workers":[]}}' ;;
  *"terminal read"*) echo '{"ok":true,"result":{"terminal":{"tail":[]}}}' ;;
  *) printf 'unexpected orca: %s\n' "$*" >&2; exit 99 ;;
esac
EOS
chmod +x "$tmp/orca-retry"
retry_run() { # <mode>
  : >"$tmp/orca-retry.log"
  set +e
  unset -f python3 2>/dev/null || true
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-retry" RETRY_LOG="$tmp/orca-retry.log" RETRY_MODE="$1" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" FLEET_WATCH_CONFIG="$tmp/no-agy-fleet.json" WORKER_STARTUP_READINESS_WAIT=2 \
    PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" AGY_WT="$wt_proof" \
    bash --noprofile --norc "$script" --run run_r --spec "$spec_file" --title "#1|fullstack-dev" \
    --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name nretry --repo "path:$clean" >"$tmp/retry.out" 2>"$tmp/retry.err"
  retry_ec=$?
  set -e
  retry_starts=$(grep -c 'orchestration worker-start' "$tmp/orca-retry.log" || true)
}
retry_run vanish_first
[ "$retry_ec" = 0 ] && [ "$retry_starts" = 2 ] && ok || bad "dispatch that failed at startup is started once more (ec=$retry_ec starts=$retry_starts) $(cat "$tmp/retry.err")"
grep -q 'orchestration worker-release --dispatch ctx_r1' "$tmp/orca-retry.log" && ok || bad "failed startup dispatch is released before the retry"
grep 'orchestration worker-start' "$tmp/orca-retry.log" | sed -n 2p | grep -q -- '--task task_r --retry-of ctx_r1' && ok || bad "startup retry reuses the task (--task task_r --retry-of ctx_r1)"
grep 'orchestration worker-start' "$tmp/orca-retry.log" | sed -n 2p | grep -q -- '--task-title' && bad "startup retry must not create a second task" || ok
retry_run ready_then_vanish
[ "$retry_ec" = 0 ] && [ "$retry_starts" = 2 ] && ok || bad "ready then agent_readiness timeout is retried once (ec=$retry_ec starts=$retry_starts) $(cat "$tmp/retry.err")"
retry_run exit_first
[ "$retry_ec" = 0 ] && [ "$retry_starts" = 2 ] && ok || bad "worker-start exiting with terminal_exited is retried once (ec=$retry_ec starts=$retry_starts)"
retry_run healthy
[ "$retry_ec" = 0 ] && [ "$retry_starts" = 1 ] && ok || bad "healthy start is not retried (ec=$retry_ec starts=$retry_starts)"
retry_run other_failure
[ "$retry_starts" = 1 ] && ok || bad "failure that is not a startup exit is not retried (starts=$retry_starts)"

# 1270: a remote start that reports ready and then fails at startup is released and retried once on the same task.
cat >"$tmp/orca-remote-retry" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *" orchestration worker-start "*)
    printf '%s\n' "\$(printf '%s ' "\$@" | tr '\n' ' ')" >>"$tmp/remote-retry.log"
    n=\$(grep -c . "$tmp/remote-retry.log")
    printf '{"ok":true,"result":{"dispatchId":"ctx_rr%s","taskId":"task_rr","state":"ready","terminal":"term_rr"}}\n' "\$n"
    ;;
  *" orchestration worker-show "*)
    if [[ "\$*" == *ctx_rr1* ]]; then
      echo '{"ok":true,"result":{"state":"failed","stage":"agent_readiness","lastError":"agent_not_in_foreground"}}'
    else
      echo '{"ok":true,"result":{"state":"running","terminal":"term_rr"}}'
    fi
    ;;
  *" orchestration worker-release "*)
    printf '%s\n' "\$*" >>"$tmp/remote-release.log"
    echo '{"ok":true,"result":{}}'
    ;;
  *) exec "$orca_remote_stub" "\$@" ;;
esac
EOS
chmod +x "$tmp/orca-remote-retry"
: >"$tmp/remote-retry.log"; : >"$tmp/remote-release.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-remote-retry" ORCA_STUB_LOG="$tmp/orca-rem-retry.log" WORKER_STARTUP_READINESS_WAIT=2 \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  bash --noprofile --norc "$script" --run run_rem_retry --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on rem-env --name n_rem --repo "path:$rem_app" >"$tmp/rem-retry.out" 2>"$tmp/rem-retry.err"
ec_rem_retry=$?
set -e
[ "$ec_rem_retry" = 0 ] && ok || bad "remote startup retry exits 0 ($ec_rem_retry) $(cat "$tmp/rem-retry.err")"
[ "$(grep -c . "$tmp/remote-retry.log")" = 2 ] && ok || bad "remote startup failure starts twice ($(cat "$tmp/remote-retry.log"))"
grep -q -- '--dispatch ctx_rr1 --environment rem-env' "$tmp/remote-release.log" && ok || bad "failed remote dispatch is released on its environment ($(cat "$tmp/remote-release.log"))"
sed -n 2p "$tmp/remote-retry.log" | grep -q -- '--task task_rr --retry-of ctx_rr1' && ok || bad "remote retry reuses the task ($(sed -n 2p "$tmp/remote-retry.log"))"
sed -n 2p "$tmp/remote-retry.log" | grep -q -- '--task-title' && bad "remote retry must not create a second task" || ok

# 1019: --on this host starts locally. --on another host still passes --environment.
cat >"$bin/hostname" <<'EOS'
#!/bin/sh
if [ "${1:-}" = "-s" ]; then
  printf '%s\n' thishost
else
  printf '%s\n' thishost.local
fi
EOS
chmod +x "$bin/hostname"
: >"$tmp/orca-own-host.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-own-host.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_own_host --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on thishost --force-host chrome-dev --name n_own --repo "path:$clean" 2>"$tmp/own-host.err"
ec_own=$?
set -e
[ "$ec_own" = 0 ] && ok || bad "own-host --on exits 0 ($ec_own) $(cat "$tmp/own-host.err")"
grep -q 'worktree create' "$tmp/orca-own-host.log" && ok || bad "own-host start creates a worktree ($(cat "$tmp/orca-own-host.log"))"
grep -q 'orchestration worker-start' "$tmp/orca-own-host.log" && ok || bad "own-host start reaches worker-start"
grep -q -- '--environment' "$tmp/orca-own-host.log" && bad "own-host start must not pass --environment ($(cat "$tmp/orca-own-host.log"))" || ok
grep -q 'worker-placement:' "$tmp/own-host.err" && bad "own-host --on must not run placement" || ok
# 2474: a bare Orca repo id (no id: prefix) on the local host is an id, not a folder path.
bare_uuid=c4009797-3242-469c-8e8f-b59a8c39c777
: >"$tmp/orca-bare-id.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-bare-id.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_bare_id --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on thishost --force-host chrome-dev --name n_bare --repo "$bare_uuid" 2>"$tmp/bare-id.err"
ec_bare=$?
set -e
[ "$ec_bare" = 0 ] && ok || bad "bare repo id start exits 0 ($ec_bare) $(cat "$tmp/bare-id.err")"
grep 'worktree create' "$tmp/orca-bare-id.log" | grep -q -- "--repo id:$bare_uuid" && ok \
  || bad "bare repo id becomes id:<uuid>, not path: ($(grep 'worktree create' "$tmp/orca-bare-id.log"))"
# 2474: a short hex id that is not a folder is refused before placement and starts nothing.
short_hex=c4009797
: >"$tmp/orca-short-id.log"
set +e
unset -f python3 2>/dev/null || true
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-short-id.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_short_id --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_short --repo "$short_hex" 2>"$tmp/short-id.err"
ec_short=$?
set -e
[ "$ec_short" = 2 ] && ok || bad "short repo id exits 2 ($ec_short) $(cat "$tmp/short-id.err")"
grep -qx "worker-startup: --repo $short_hex looks like a short repo id; pass the full id (orca repo list) or a folder path" "$tmp/short-id.err" \
  && ok || bad "short repo id message ($(cat "$tmp/short-id.err"))"
[ ! -s "$tmp/orca-short-id.log" ] && ok || bad "short repo id must not start ($(cat "$tmp/orca-short-id.log"))"
grep -q 'worker-placement:' "$tmp/short-id.err" && bad "short repo id must not place ($(cat "$tmp/short-id.err"))" || ok
# 2474: a folder whose name is a short hex id still starts as path: (the folder check wins).
mkdir -p "$tmp/hexcwd/$short_hex"
: >"$tmp/orca-short-dir.log"
set +e
unset -f python3 2>/dev/null || true
(
  cd "$tmp/hexcwd"
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-short-dir.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
    bash --noprofile --norc "$script" --run run_short_dir --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --on thishost --force-host chrome-dev --name n_shortdir --repo "$short_hex" 2>"$tmp/short-dir.err"
)
ec_shortdir=$?
set -e
[ "$ec_shortdir" = 0 ] && ok || bad "short hex folder starts ($ec_shortdir) $(cat "$tmp/short-dir.err")"
short_dir_create=$(grep 'worktree create' "$tmp/orca-short-dir.log" || true)
grep -q -- '--repo path:' <<<"$short_dir_create" && grep -q "$short_hex" <<<"$short_dir_create" && ok \
  || bad "short hex folder starts as path: ($short_dir_create)"
grep -q -- "--repo id:$short_hex" <<<"$short_dir_create" && bad "short hex folder must not become an id ($short_dir_create)" || ok
: >"$tmp/orca-own-host-case.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-own-host-case.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-all-over.sh" \
  bash --noprofile --norc "$script" --run run_own_host --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on THISHOST --force-host host-file --name n_own_case --repo "path:$clean" 2>"$tmp/own-host-case.err"
ec_case=$?
set -e
[ "$ec_case" = 0 ] && ok || bad "own-host --on THISHOST exits 0 ($ec_case) $(cat "$tmp/own-host-case.err")"
grep -q -- '--environment' "$tmp/orca-own-host-case.log" && bad "own-host THISHOST must not pass --environment ($(cat "$tmp/orca-own-host-case.log"))" || ok
grep -q -- '--environment rem-env' "$tmp/orca-rem-ok.log" && ok || bad "remote --on still passes --environment ($(cat "$tmp/orca-rem-ok.log"))"
# Forced --on: load check, --force-host, coordinator host gate, live worker spread
cat >"$tmp/load-forced-hot.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-overflow cores=8 load=9.0 9.0 9.0\n'
EOS
cat >"$tmp/load-forced-ok.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-overflow cores=8 load=2.0 2.0 2.0\n'
EOS
chmod +x "$tmp/load-forced-hot.sh" "$tmp/load-forced-ok.sh"
forced_start() { # <load script> <--on host> [extra args...] -> sets forced_ec, stderr in $tmp/forced.err
  local load=$1 on=$2; shift 2
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-forced.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="${forced_cfg:-$tmp/fleet-placement.json}" FLEET_LOAD_SCRIPT="$load" \
    bash --noprofile --norc "$script" --run run_forced --spec "$spec_file" --title "${forced_title:-#1|fullstack-dev}" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --on "$on" --name n_forced --repo "path:$rem_app" "$@" 2>"$tmp/forced.err"
  forced_ec=$?
  set -e
}
: >"$tmp/orca-forced.log"
forced_start "$tmp/load-forced-hot.sh" host-overflow
[ "$forced_ec" = 4 ] && ok || bad "forced --on over the limit exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'host-primary' "$tmp/forced.err" && ok || bad "refusal names the alternative host ($(cat "$tmp/forced.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-forced.log" && bad "refused forced start must not reach worker-start" || ok
forced_start "$tmp/load-forced-ok.sh" host-overflow
[ "$forced_ec" = 0 ] && ok || bad "forced --on under the limit passes ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-hot.sh" host-overflow --force-host "owner asked for this host"
[ "$forced_ec" = 0 ] && ok || bad "--force-host passes over the limit ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'force-host: owner asked for this host' "$tmp/forced.err" && ok || bad "--force-host logs the reason ($(cat "$tmp/forced.err"))"
# #2505: over twice its limit (load 20 on limit 8), --force-host alone is refused naming the least loaded host.
cat >"$tmp/load-forced-melt.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-overflow cores=8 load=20.0 20.0 20.0\n'
EOS
chmod +x "$tmp/load-forced-melt.sh"
: >"$tmp/orca-forced.log"
forced_start "$tmp/load-forced-melt.sh" host-overflow --force-host "owner asked for this host"
[ "$forced_ec" = 4 ] && ok || bad "--force-host over twice the limit exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'host-primary' "$tmp/forced.err" && ok || bad "2x refusal names the least loaded host ($(cat "$tmp/forced.err"))"
grep -q -- '--owner-named-host' "$tmp/forced.err" && ok || bad "2x refusal hints --owner-named-host ($(cat "$tmp/forced.err"))"
grep -q 'orchestration worker-start' "$tmp/orca-forced.log" && bad "2x refused start must not reach worker-start" || ok
forced_start "$tmp/load-forced-melt.sh" host-overflow --force-host "owner asked" --owner-named-host "owner named this host in chat"
[ "$forced_ec" = 0 ] && ok || bad "--owner-named-host lifts the 2x refusal ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'owner-named-host: owner named this host in chat' "$tmp/forced.err" && ok || bad "--owner-named-host logs the reason ($(cat "$tmp/forced.err"))"
# Review FAIL: --owner-named-host is not a general force reason. Alone it lifts neither a plain over limit refusal
# nor the over twice one (that still needs --force-host for the load refusal under it).
forced_start "$tmp/load-forced-hot.sh" host-overflow --owner-named-host "owner named this host in chat"
[ "$forced_ec" = 4 ] && ok || bad "--owner-named-host alone does not lift a plain over limit refusal ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-melt.sh" host-overflow --owner-named-host "owner named this host in chat"
[ "$forced_ec" = 4 ] && ok || bad "--owner-named-host without --force-host stays refused ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-melt.sh" host-overflow --owner-named-host ""
[ "$forced_ec" = 2 ] && ok || bad "--owner-named-host with an empty reason exits 2 ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-melt.sh" host-overflow --owner-named-host
[ "$forced_ec" = 2 ] && ok || bad "--owner-named-host with no value exits 2 ($forced_ec) $(cat "$tmp/forced.err")"

# #1756: a release-manager or qa-sdet --on a host outside browser_hosts exits 4 naming browser_hosts; --force-host overrides.
jq '. + {browser_hosts: ["host-primary"]}' "$tmp/fleet-placement.json" >"$tmp/fleet-placement-browser.json"
for bh_title in '#1|release-manager' '#1|qa-sdet'; do
  : >"$tmp/orca-forced.log"
  forced_title=$bh_title forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow
  [ "$forced_ec" = 4 ] && ok || bad "$bh_title --on a non-browser host exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
  grep -q 'browser_hosts' "$tmp/forced.err" && ok || bad "$bh_title refusal names browser_hosts ($(cat "$tmp/forced.err"))"
  grep -q 'orchestration worker-start' "$tmp/orca-forced.log" && bad "$bh_title refused start must not reach worker-start" || ok
  forced_title=$bh_title forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow --force-host "browser installed by hand"
  [ "$forced_ec" = 0 ] && ok || bad "$bh_title --force-host overrides browser_hosts ($forced_ec) $(cat "$tmp/forced.err")"
  # Review FAIL: --owner-named-host lifts only the over twice mark, never a browser_hosts refusal.
  forced_title=$bh_title forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow --owner-named-host "owner named it"
  [ "$forced_ec" = 4 ] && ok || bad "$bh_title --owner-named-host alone does not lift browser_hosts ($forced_ec) $(cat "$tmp/forced.err")"
  # No browser_hosts key: unchanged.
  forced_title=$bh_title forced_start "$tmp/load-forced-ok.sh" host-overflow
  [ "$forced_ec" = 0 ] && ok || bad "$bh_title with no browser_hosts key is unchanged ($forced_ec) $(cat "$tmp/forced.err")"
done
# A role with no browser gate is not held to browser_hosts.
forced_title='#1|fullstack-dev' forced_cfg="$tmp/fleet-placement-browser.json" forced_start "$tmp/load-forced-ok.sh" host-overflow
[ "$forced_ec" = 0 ] && ok || bad "fullstack-dev is not held to browser_hosts ($forced_ec) $(cat "$tmp/forced.err")"

# #2229: the coordinator host takes work by workload (5 small or 1 heavy job), not by a fixed refusal. No reason is needed.
forced_start "$tmp/load-forced-ok.sh" thishost
[ "$forced_ec" = 0 ] && ok || bad "coordinator host with room takes a start without a reason ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-ok.sh" thishost --force-host because
[ "$forced_ec" = 0 ] && ok || bad "coordinator host with any reason and room passes ($forced_ec) $(cat "$tmp/forced.err")"
forced_start "$tmp/load-forced-ok.sh" thishost --force-host line-desktop
[ "$forced_ec" = 0 ] && ok || bad "coordinator host with an allowed reason passes ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'refused forced host=thishost (the coordinator host)' "$tmp/forced.err" && bad "the old fixed coordinator refusal is gone ($(cat "$tmp/forced.err"))" || ok
# Over budget on the coordinator host exits 4: five recent small starts, then a heavy-free 6th small job.
now_s=$(date +%s)
printf '{"starts":[%s]}\n' "$(for i in 1 2 3 4 5; do printf '{"host":"thishost","at":%s},' "$now_s"; done | sed 's/,$//')" >"$tmp/recent-2229.json"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" forced_start "$tmp/load-forced-ok.sh" thishost
[ "$forced_ec" = 4 ] && grep -q '5 small jobs' "$tmp/forced.err" && ok || bad "6th small job on the coordinator host exits 4 ($forced_ec) $(cat "$tmp/forced.err")"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" forced_start "$tmp/load-forced-ok.sh" thishost --force-host because
[ "$forced_ec" = 0 ] && ok || bad "--force-host lifts the 5 small job limit ($forced_ec) $(cat "$tmp/forced.err")"
# --force-host never lifts the heavy rule: a heavy claim on the host holds even with a reason.
printf '{"starts":[{"host":"thishost","at":%s,"heavy":true}]}\n' "$now_s" >"$tmp/recent-2229.json"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" forced_start "$tmp/load-forced-ok.sh" thishost --force-host because
[ "$forced_ec" = 4 ] && grep -q 'does not lift the heavy rule' "$tmp/forced.err" && ok || bad "--force-host does not lift the heavy rule ($forced_ec) $(cat "$tmp/forced.err")"
grep -q 'worker-startup: live workers' "$tmp/forced.err" && ok || bad "start prints the live worker spread ($(cat "$tmp/forced.err"))"

# No --on: still goes through placement
: >"$tmp/orca-noon.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-noon.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
  bash --noprofile --norc "$script" --run run_noon --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --name n_noon --repo "path:$clean" >"$tmp/noon.out" 2>"$tmp/noon.err"
set -e
grep -q 'worker-placement: host=' "$tmp/noon.err" "$tmp/noon.out" && ok || bad "no --on goes through placement ($(cat "$tmp/noon.err"))"

# --force-host REASON picks the mapped host without --on
cat >"$tmp/fleet-reasons.json" <<'EOS'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-overflow": 4},
  "host_load_ceilings": {"host-primary": 12, "host-overflow": 8},
  "worker_placement": {
    "order": ["host-primary", "host-overflow"],
    "reasons": {"chrome-dev": "host-overflow", "line-desktop": "host-overflow", "host-file": "host-overflow"}
  }
}
EOS
: >"$tmp/orca-reason.log"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-reason.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-reasons.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
  bash --noprofile --norc "$script" --run run_reason --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --force-host chrome-dev --name n_reason --repo "path:$rem_app" 2>"$tmp/reason.err"
ec_reason=$?
set -e
[ "$ec_reason" = 0 ] && ok || bad "--force-host chrome-dev without --on exits 0 ($ec_reason) $(cat "$tmp/reason.err")"
grep -q 'reason chrome-dev -> host=host-overflow' "$tmp/reason.err" && ok || bad "reason names the mapped host ($(cat "$tmp/reason.err"))"
grep -q 'worker-placement: host=' "$tmp/reason.err" && bad "reason start must not run placement" || ok

# #2699: --local-only, and --force-host host-file without --on, stay on this host and never consult the reason map.
local_start() { # <label> <worker-startup args...>; sets lo_ec; logs in $tmp/orca-local.log and $tmp/local.err
  shift
  : >"$tmp/orca-local.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_remote_stub" ORCA_STUB_LOG="$tmp/orca-local.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-reasons.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2699.json" \
    bash --noprofile --norc "$script" --run run_local --spec "$spec_file" --title "#1|fullstack-dev" --agent claude \
    --model claude-sonnet-5-5-medium --from term_coord --name n_local --repo "path:$clean" "$@" 2>"$tmp/local.err"
  lo_ec=$?
  set -e
}
for lo_case in "--local-only" "--force-host host-file" "--local-only --force-host chrome-dev" "--local-only --on thishost"; do
  # shellcheck disable=SC2086
  local_start "$lo_case" $lo_case
  [ "$lo_ec" = 0 ] && ok || bad "2699 $lo_case exits 0 ($lo_ec) $(cat "$tmp/local.err")"
  grep -q 'orchestration worker-start' "$tmp/orca-local.log" && ok || bad "2699 $lo_case reaches worker-start"
  grep -q -- '--environment' "$tmp/orca-local.log" && bad "2699 $lo_case must stay local ($(cat "$tmp/orca-local.log"))" || ok
  grep -Eq 'worker-placement: (host=|reason )' "$tmp/local.err" && bad "2699 $lo_case must not place ($(cat "$tmp/local.err"))" || ok
done
local_start "conflict" --local-only --on host-overflow
[ "$lo_ec" = 2 ] && ok || bad "2699 --local-only --on <remote> exits 2 ($lo_ec) $(cat "$tmp/local.err")"
grep -q -- '--local-only conflicts with --on host-overflow' "$tmp/local.err" && ok || bad "2699 conflict message ($(cat "$tmp/local.err"))"
[ ! -s "$tmp/orca-local.log" ] && ok || bad "2699 conflict must not reach orca ($(cat "$tmp/orca-local.log"))"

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
role_stamp_start "sweep" architect-pm --run run_x --spec "$spec_file" --title "#0|architect-pm" --agent claude \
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
  role_stamp_start "$label" "$want" --run run_x --spec "$cspec" --title "$title" --agent "$cagent" \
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

rm -f "$bin/hostname"

# #2508: --pr checks out the open PR branch, refuses a closed or merged PR, and refuses a branch a live worker already has.
# owner/name resolves through an Orca repo whose origin slug is mingster/dotfiles. Fetch uses a local bare
# repo via insteadOf, so the test never talks to GitHub. git on this host is outside /usr/bin.
pr_checkout=$tmp/pr-checkout
pr_origin=$tmp/pr-origin.git
make_repo "$pr_checkout" "$pr_origin"
git -C "$pr_checkout" checkout -q -b mingster/fix-13347
echo branch >>"$pr_checkout/README"
git -C "$pr_checkout" commit -qam branch
git -C "$pr_checkout" push -q origin mingster/fix-13347
git -C "$pr_checkout" checkout -q main
git -C "$pr_checkout" remote set-url origin git@github.com:mingster/dotfiles.git
git -C "$pr_checkout" config url."$pr_origin".insteadOf git@github.com:mingster/dotfiles.git
ln -sfn "$(command -v git)" "$bin/git"
mkdir -p "$tmp/gh-pr"
cat >"$tmp/gh-pr/gh" <<'EOS'
#!/bin/sh
printf '%s\n' "$*" >>"${GH_CALL_LOG:-/dev/null}"
case "$*" in
  *"pr view 2508"*) printf '%s\n' '{"state":"OPEN","mergedAt":null,"headRefName":"mingster/fix-13347"}' ;;
  *"pr view 2509"*) printf '%s\n' '{"state":"CLOSED","mergedAt":null,"headRefName":"mingster/fix-13347"}' ;;
  *"pr view 2510"*) printf '%s\n' '{"state":"MERGED","mergedAt":"2026-12-13T00:00:00Z","headRefName":"mingster/fix-13347"}' ;;
  *"pr view 2511"*) printf '%s\n' '{"state":"OPEN","mergedAt":null,"isCrossRepository":true,"headRefName":"fork/fix"}' ;;
esac
exit 0
EOS
chmod +x "$tmp/gh-pr/gh"
cat >"$tmp/orca-pr" <<EOS
#!/usr/bin/env bash
log="\${ORCA_STUB_LOG:-/dev/null}"
case " \$* " in
  *" worktree list "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    if [ -n "\${PR_WT_JSON:-}" ]; then printf '%s\n' "\$PR_WT_JSON"; else printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'; fi
    exit 0
    ;;
  *" orchestration worker-list "*)
    if [ -n "\${PR_WORKERS_JSON:-}" ]; then
      printf '%s\n' "\$0 \$*" >>"\$log"
      printf '%s\n' "\$PR_WORKERS_JSON"
      exit 0
    fi
    ;;
  *" orchestration worker-start "*)
    if [ "\${PR_START_FAIL:-}" = 1 ]; then
      printf '%s\n' "\$0 \$*" >>"\$log"
      printf '%s\n' '{"ok":false,"error":{"code":"runtime_error","message":"branch mingster/fix-13347 is already used"}}'
      exit 1
    fi
    ;;
esac
exec "$orca_stub" "\$@"
EOS
chmod +x "$tmp/orca-pr"
pr_run() { # <log> <err> <run-id> <title> <pr>
  : >"$1"
  set +e
  env -u BASH_ENV \
    PATH="$tmp/gh-pr:$run_path" ORCA_CLI_COMMAND="$tmp/orca-pr" ORCA_STUB_LOG="$1" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    bash --noprofile --norc "$script" --run "$3" --spec "$spec_file" --title "$4" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name "n_$3" --repo mingster/dotfiles --pr "$5" >"$2.out" 2>"$2"
  pr_ec=$?
  set -e
}
pr_run "$tmp/orca-pr-open.log" "$tmp/pr-open.err" run_pr_open "#2508|fullstack-dev" 2508
[ "$pr_ec" = 0 ] && ok || bad "--pr on an open PR exits 0 ($pr_ec) $(cat "$tmp/pr-open.err")"
pr_create=$(grep 'worktree create' "$tmp/orca-pr-open.log" || true)
printf '%s\n' "$pr_create" | grep -q -- '--branch mingster/fix-13347' \
  && printf '%s\n' "$pr_create" | grep -q -- '--base-branch origin/mingster/fix-13347' \
  && printf '%s\n' "$pr_create" | grep -q -- '--repo id:repo_fx_pr-checkout' \
  && ! printf '%s\n' "$pr_create" | grep -q 'path:mingster/dotfiles' \
  && ok || bad "--pr on an open PR checks out that branch from the Orca repo id ($pr_create)"
grep -q "You are on PR #2508's branch mingster/fix-13347" "$tmp/orca-pr-open.log" \
  && grep -q 'Do not open a new PR' "$tmp/orca-pr-open.log" \
  && ok || bad "--pr brief tells the builder to push to the PR branch ($(grep 'worker-start' "$tmp/orca-pr-open.log" | head -1))"
cat >"$tmp/orca-pr-remote" <<EOS
#!/usr/bin/env bash
log="\${ORCA_STUB_LOG:-/dev/null}"
case " \$* " in
  *" worktree list "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'
    exit 0
    ;;
  *" terminal read "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    line=\$(grep -E '^(PR_FETCH_RC|PR_UPSTREAM_RC)=' "$tmp/rem-term.out" 2>/dev/null | tail -1)
    [ -n "\$line" ] || line='PR_FETCH_RC=1'
    printf '%s\n' "{\"ok\":true,\"result\":{\"terminal\":{\"tail\":[\"\$line\"]}}}"
    exit 0
    ;;
esac
exec "$orca_remote_stub" "\$@"
EOS
chmod +x "$tmp/orca-pr-remote"
: >"$tmp/orca-pr-remote.log"
: >"$tmp/rem-term.out"
if git -C "$pr_checkout" rev-parse --verify -q refs/remotes/origin/mingster/fix-13347 >/dev/null; then
  git -C "$pr_checkout" update-ref -d refs/remotes/origin/mingster/fix-13347
fi
set +e
env -u BASH_ENV \
  PATH="$tmp/gh-pr:$run_path" ORCA_CLI_COMMAND="$tmp/orca-pr-remote" ORCA_STUB_LOG="$tmp/orca-pr-remote.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" \
  bash --noprofile --norc "$script" --run run_pr_remote --spec "$spec_file" --title "#2508|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
  --from term_coord --on host-remote --name n_pr_remote --repo mingster/dotfiles --pr 2508 >"$tmp/pr-remote.out" 2>"$tmp/pr-remote.err"
pr_ec=$?
set -e
[ "$pr_ec" = 0 ] && ok || bad "--pr on a remote host exits 0 ($pr_ec) $(cat "$tmp/pr-remote.err")"
pr_remote_create=$(grep 'worktree create' "$tmp/orca-pr-remote.log" || true)
printf '%s\n' "$pr_remote_create" | grep -q -- '--environment host-remote' \
  && printf '%s\n' "$pr_remote_create" | grep -q -- '--branch mingster/fix-13347' \
  && printf '%s\n' "$pr_remote_create" | grep -q -- '--base-branch origin/mingster/fix-13347' \
  && printf '%s\n' "$pr_remote_create" | grep -q -- '--repo id:repo_fx_pr-checkout' \
  && ! printf '%s\n' "$pr_remote_create" | grep -q 'path:mingster/dotfiles' \
  && ok || bad "--pr on a remote host checks out that branch there ($pr_remote_create)"
fetch_at=$(grep -n 'fetch --quiet origin' "$tmp/orca-pr-remote.log" | head -1 | cut -d: -f1 || true)
create_at=$(grep -n 'worktree create' "$tmp/orca-pr-remote.log" | head -1 | cut -d: -f1 || true)
[ -n "$fetch_at" ] && [ -n "$create_at" ] && [ "$fetch_at" -lt "$create_at" ] \
  && grep 'fetch --quiet origin' "$tmp/orca-pr-remote.log" | head -1 | grep -q -- '--environment host-remote' \
  && grep 'fetch --quiet origin' "$tmp/orca-pr-remote.log" | head -1 | grep -q 'mingster/fix-13347' \
  && git -C "$pr_checkout" rev-parse --verify -q refs/remotes/origin/mingster/fix-13347 >/dev/null \
  && ok || bad "remote --pr fetches the PR branch on the target host before worktree create (fetch=$fetch_at create=$create_at)"
upstream_at=$(grep -n 'set-upstream-to' "$tmp/orca-pr-remote.log" | head -1 | cut -d: -f1 || true)
[ -n "$upstream_at" ] || bad "set_pr_upstream did not run on the remote host"
if [ -n "$upstream_at" ]; then
  after=$(tail -n +"$((upstream_at + 1))" "$tmp/orca-pr-remote.log")
  read_at=$(printf '%s\n' "$after" | grep -n 'terminal read' | head -1 | cut -d: -f1 || true)
  close_at=$(printf '%s\n' "$after" | grep -n 'terminal close' | head -1 | cut -d: -f1 || true)
  [ -n "$read_at" ] && [ -n "$close_at" ] && [ "$read_at" -lt "$close_at" ] \
    && ok || bad "set_pr_upstream closes the helper before the git command finishes (read=$read_at close=$close_at)"
fi
pr_run "$tmp/orca-pr-closed.log" "$tmp/pr-closed.err" run_pr_closed "#2509|fullstack-dev" 2509
[ "$pr_ec" != 0 ] && ok || bad "closed PR --pr should refuse ($pr_ec)"
grep -q 'PR #2509 is closed' "$tmp/pr-closed.err" && ok || bad "closed PR refusal names the PR ($(cat "$tmp/pr-closed.err"))"
grep -q 'worktree create' "$tmp/orca-pr-closed.log" && bad "closed PR must not create a worktree" || ok
pr_run "$tmp/orca-pr-merged.log" "$tmp/pr-merged.err" run_pr_merged "#2510|fullstack-dev" 2510
[ "$pr_ec" != 0 ] && ok || bad "merged PR --pr should refuse ($pr_ec)"
grep -q 'PR #2510 is merged' "$tmp/pr-merged.err" && ok || bad "merged PR refusal names the PR ($(cat "$tmp/pr-merged.err"))"
grep -q 'worktree create' "$tmp/orca-pr-merged.log" && bad "merged PR must not create a worktree" || ok
PR_WT_JSON='{"ok":true,"result":{"worktrees":[{"path":"/abs/live-pr","branch":"refs/heads/mingster/fix-13347","isArchived":false}]}}'
PR_WORKERS_JSON='{"ok":true,"result":{"tasks":[{"id":"task_live","title":"#99|fullstack-dev"}],"workers":[{"dispatchId":"ctx_live","taskId":"task_live","title":"#99|fullstack-dev","workspace":"repo::/abs/live-pr","state":"running","liveness":"live","terminalState":"active"}]}}'
export PR_WT_JSON PR_WORKERS_JSON
pr_run "$tmp/orca-pr-live.log" "$tmp/pr-live.err" run_pr_live "#2508|fullstack-dev" 2508
unset PR_WT_JSON PR_WORKERS_JSON
[ "$pr_ec" != 0 ] && ok || bad "live PR branch should refuse ($pr_ec)"
grep -q 'ctx_live' "$tmp/pr-live.err" && grep -q '#99|fullstack-dev' "$tmp/pr-live.err" \
  && ok || bad "live branch refusal names the worker ($(cat "$tmp/pr-live.err"))"
grep -q 'worktree create' "$tmp/orca-pr-live.log" && bad "a live PR branch must not create a worktree" || ok
PR_START_FAIL=1
export PR_START_FAIL
pr_run "$tmp/orca-pr-err.log" "$tmp/pr-err.err" run_pr_err "#2508|fullstack-dev" 2508
unset PR_START_FAIL
grep -q 'branch mingster/fix-13347 is already used' "$tmp/pr-err.err" \
  && ok || bad "runtime_error from a start prints its message ($(cat "$tmp/pr-err.err"))"
pr_run "$tmp/orca-pr-fork.log" "$tmp/pr-fork.err" run_pr_fork "#2511|fullstack-dev" 2511
[ "$pr_ec" = 2 ] && ok || bad "fork PR --pr should exit 2 ($pr_ec) $(cat "$tmp/pr-fork.err")"
grep -q 'PR #2511 is from a fork' "$tmp/pr-fork.err" && ok || bad "fork PR refusal names the PR ($(cat "$tmp/pr-fork.err"))"
grep -q 'worktree create' "$tmp/orca-pr-fork.log" && bad "a fork PR must not create a worktree" || ok

# --- #2704: a --run start pulls only the host the worker lands on ---
scope="$tmp/scope-app" scope_bare="$tmp/scope-app.git"
make_repo "$scope" "$scope_bare"
printf '{"hosts":["host-a","host-b"],"repos":["%s"]}\n' "$scope" >"$tmp/fleet-scope.json"
scope_tip() { git --git-dir="$scope_bare" rev-parse refs/heads/main; }
scope_head() { git -C "$scope" rev-parse HEAD; }
scope_run() { # <orca stub> <worker-startup args...>; sets scope_ec
  local stub=$1; shift
  : >"$tmp/orca-scope.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$stub" ORCA_STUB_LOG="$tmp/orca-scope.log" FLEET_PULL_TTL_SEC=0 \
    FLEET_PULL_CONFIG="$tmp/fleet-scope.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    bash --noprofile --norc "$script" --run run_scope --spec "$spec_file" --title "#1|fullstack-dev" --agent claude \
    --model claude-sonnet-5-5-medium --from term_coord --name n_scope --repo "path:$rem_app" "$@" >"$tmp/scope.out" 2>"$tmp/scope.err"
  scope_ec=$?
  set -e
}
origin_commit "$scope_bare"
origin_commit "$rem_app_bare"
scope_before=$(scope_head)
scope_run "$orca_remote_stub" --on rem-env
[ "$scope_ec" = 0 ] && ok || bad "2704: --on start exits 0 ($scope_ec) $(cat "$tmp/scope.err")"
[ "$(scope_head)" = "$scope_before" ] && ok || bad "2704: --on start must not pull the coordinator checkout"
[ "$(git -C "$rem_app" rev-parse HEAD)" = "$(git --git-dir="$rem_app_bare" rev-parse refs/heads/main)" ] && ok \
  || bad "2704: --on start pulls the target host"
FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" FLEET_LOAD_SCRIPT="$tmp/load-remote-map.sh" scope_run "$orca_remote_stub" --repo id:local-app-id
[ "$scope_ec" = 0 ] && grep -q 'worker starts on host-remote' "$tmp/scope.err" && ok \
  || bad "2704: an auto-placed remote start skips the coordinator pull ($scope_ec) $(cat "$tmp/scope.err")"
[ "$(scope_head)" = "$scope_before" ] && ok || bad "2704: auto-placed remote start must not pull the coordinator checkout"

# The target host cannot pull (diverged): no worker starts
git -C "$rem_app" commit -q --allow-empty -m local-only
origin_commit "$rem_app_bare"
scope_run "$orca_remote_stub" --on rem-env
[ "$scope_ec" != 0 ] && ok || bad "2704: a target host that cannot pull stops the start"
grep -q 'orchestration worker-start' "$tmp/orca-scope.log" && bad "2704: no worker-start on a stale target" || ok
git -C "$rem_app" reset -q --hard origin/main

scope_run "$orca_remote_stub" --on rem-env --force-pull
[ "$scope_ec" = 0 ] && [ "$(scope_head)" = "$(scope_tip)" ] && ok || bad "2704: --force-pull pulls the coordinator too ($scope_ec)"
origin_commit "$scope_bare"
scope_run "$orca_stub"
[ "$scope_ec" = 0 ] && [ "$(scope_head)" = "$(scope_tip)" ] && ok || bad "2704: a local start pulls this host ($scope_ec) $(cat "$tmp/scope.err")"

# A local pull that fails after placement starts nothing and drops the recent-start claim
printf '#!/bin/sh\necho "host-primary cores=8 load=1.0 1.0 1.0"\n' >"$tmp/load-scope-local.sh"
chmod +x "$tmp/load-scope-local.sh"
git -C "$scope" commit -q --allow-empty -m local-only
origin_commit "$scope_bare"
mkdir -p "$tmp/scope-recent"
WORKER_PLACEMENT_RECENT_FILE="$tmp/scope-recent/recent.json" FLEET_WATCH_CONFIG="$tmp/fleet-placement.json" \
  FLEET_LOAD_SCRIPT="$tmp/load-scope-local.sh" scope_run "$orca_stub"
[ "$scope_ec" != 0 ] && grep -q 'not fast-forward' "$tmp/scope.err" && ok || bad "2704: a failed local pull stops the start ($scope_ec) $(cat "$tmp/scope.err")"
grep -q 'orchestration worker-start' "$tmp/orca-scope.log" && bad "2704: no worker-start after a failed local pull" || ok
grep -q 'host=host-primary' "$tmp/scope.out" && [ -s "$tmp/scope-recent/recent.json" ] \
  && ! grep -q host-primary "$tmp/scope-recent/recent.json" && ok \
  || bad "2704: a failed local pull drops the claim ($(cat "$tmp/scope.out" "$tmp/scope-recent/recent.json" 2>&1))"
git -C "$scope" reset -q --hard "$scope_before"

# fleet-pull.sh --host: one host only. The ssh stub logs the host and fails for host-b.
mkdir -p "$tmp/scope-bin"
cat >"$tmp/scope-bin/ssh" <<EOS
#!/bin/sh
while [ "\$1" = -o ]; do shift 2; done
echo "\$1" >>"$tmp/scope-ssh.log"
cat >/dev/null
[ "\$1" != host-b ] || exit 255
EOS
chmod +x "$tmp/scope-bin/ssh"
host_pull() { # <fleet-pull args...>; sets scope_ec
  : >"$tmp/scope-ssh.log"
  set +e
  PATH="$tmp/scope-bin:$PATH" AGENT_STATE_DIR="$tmp/no-state" SECRETS_GATE="$tmp/no-gate" FLEET_PULL_CONFIG="$tmp/fleet-scope.json" \
    bash "$here/../fleet-pull.sh" "$@" >"$tmp/scope-pull.out" 2>&1
  scope_ec=$?
  set -e
}
host_pull --host host-a
[ "$scope_ec" = 0 ] && [ "$(cat "$tmp/scope-ssh.log")" = host-a ] && [ "$(scope_head)" = "$scope_before" ] && ok \
  || bad "2704: --host host-a pulls only host-a ($scope_ec) $(cat "$tmp/scope-pull.out")"
host_pull --host host-b
[ "$scope_ec" != 0 ] && grep -q 'fail host-b .*unreachable host' "$tmp/scope-pull.out" && ok \
  || bad "2704: an unreachable --host fails ($scope_ec) $(cat "$tmp/scope-pull.out")"
for bad_args in "--host nope" "--host host" "--host" "--host host-a --host host-b"; do
  # shellcheck disable=SC2086
  host_pull $bad_args
  [ "$scope_ec" = 2 ] && [ ! -s "$tmp/scope-ssh.log" ] && [ "$(scope_head)" = "$scope_before" ] && ok \
    || bad "2704: fleet-pull $bad_args exits 2 and pulls nothing ($scope_ec) $(cat "$tmp/scope-pull.out")"
done
host_pull --host local
[ "$scope_ec" = 0 ] && [ ! -s "$tmp/scope-ssh.log" ] && [ "$(scope_head)" = "$(scope_tip)" ] && ok \
  || bad "2704: --host local pulls only this host ($scope_ec) $(cat "$tmp/scope-pull.out")"
host_pull
[ "$scope_ec" != 0 ] && [ "$(tr '\n' ' ' <"$tmp/scope-ssh.log")" = "host-a host-b " ] && ok \
  || bad "2704: no --host still pulls every host ($scope_ec) $(cat "$tmp/scope-pull.out")"

# #2702: one start at a time pulls a checkout. A held lock refuses with 4 (try again next pass) and pulls nothing.
set +e
lock_pull() { PATH="$bin:$PATH" FLEET_PULL_CONFIG="$tmp/fleet.json" bash "$script" --host-check; }
origin_commit "$clean_bare"
lock_before=$(git -C "$clean" rev-parse HEAD)
"$python3_real" -c '
import fcntl, sys, time
fh = open(sys.argv[1], "w")
fcntl.flock(fh, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(60)
' "$clean/.git/fleet-pull.lock" "$tmp/lock-held" &
lock_holder=$!
for _ in $(seq 1 100); do [ -e "$tmp/lock-held" ] && break; sleep 0.1; done
FLEET_PULL_LOCK_WAIT_SEC=1 lock_pull >"$tmp/lock.out" 2>&1
lock_ec=$?
[ "$lock_ec" = 4 ] && grep -q 'pull lock busy' "$tmp/lock.out" && [ "$(git -C "$clean" rev-parse HEAD)" = "$lock_before" ] && ok \
  || bad "2702: a held pull lock exits 4 and pulls nothing ($lock_ec) $(cat "$tmp/lock.out")"
# A start that waits gets the lock once the holder dies, though the lock file stays: nothing to clean up.
lock_pull >"$tmp/lock2.out" 2>&1 &
lock_waiter=$!
sleep 1
kill -9 "$lock_holder"
wait "$lock_holder" 2>/dev/null
wait "$lock_waiter"
lock_ec=$?
[ "$lock_ec" = 0 ] && [ "$(git -C "$clean" rev-parse HEAD)" = "$(git --git-dir="$clean_bare" rev-parse refs/heads/main)" ] && ok \
  || bad "2702: a dead holder frees the pull lock ($lock_ec) $(cat "$tmp/lock2.out")"
# Three starts at the same time all pull the same checkout without a git lock error.
origin_commit "$clean_bare"
lock_pids=()
for n in 1 2 3; do lock_pull >"$tmp/lock-par$n.out" 2>&1 & lock_pids+=($!); done
lock_ec=0
for n in "${lock_pids[@]}"; do wait "$n" || lock_ec=1; done
[ "$lock_ec" = 0 ] && [ "$(git -C "$clean" rev-parse HEAD)" = "$(git --git-dir="$clean_bare" rev-parse refs/heads/main)" ] && ok \
  || bad "2702: three overlapping pulls all succeed $(cat "$tmp"/lock-par?.out)"

# --- #2818: every Claude start pins bypass permissions on its host and fails fast on an interactive Claude prompt ---
cc_dir="$tmp/claude-2818"
cc_orca="$tmp/orca-2818"
# The worker terminal shows CC_SCREEN on the first read and CC_SCREEN_NEXT (default the same) after that. The settings
# terminal on the remote host (term_rem_1) shows what its command printed.
cat >"$cc_orca" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *" terminal read "*term_rem_1*)
    printf '%s\n' "\$0 \$*" >>"\${ORCA_STUB_LOG:-/dev/null}"
    jq -Rsc '{ok:true,result:{terminal:{tail:split("\n")}}}' "$tmp/rem-term.out"
    exit 0 ;;
  *" terminal read "*)
    printf '%s\n' "\$0 \$*" >>"\${ORCA_STUB_LOG:-/dev/null}"
    [ -n "\${CC_SCREEN:-}" ] || exit 1
    n=\$(cat "$tmp/cc-reads" 2>/dev/null || echo 0); echo \$((n + 1)) >"$tmp/cc-reads"
    t=\$CC_SCREEN; [ "\$n" = 0 ] || t=\${CC_SCREEN_NEXT-\$CC_SCREEN}
    jq -cn --arg t "\$t" '{ok:true,result:{terminal:{tail:(\$t | split("\n"))}}}'
    exit 0 ;;
  *" orchestration worker-stop "*|*" orchestration worker-release "*|*" worktree rm "*)
    printf '%s\n' "\$0 \$*" >>"\${ORCA_STUB_LOG:-/dev/null}"
    exit 0 ;;
esac
exec "$orca_remote_stub" "\$@"
EOS
chmod +x "$cc_orca"
cc_run() { # <PATH> worker-startup args...; sets cc_ec; stderr in $tmp/cc.err, orca calls in $tmp/orca-cc.log
  local p=$1
  shift
  : >"$tmp/orca-cc.log"
  rm -f "$tmp/cc-reads"
  set +e
  env -u BASH_ENV \
    PATH="$p" ORCA_CLI_COMMAND="$cc_orca" ORCA_STUB_LOG="$tmp/orca-cc.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-reasons.json" FLEET_LOAD_SCRIPT="$tmp/load-forced-ok.sh" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2818.json" CLAUDE_CONFIG_DIR="${CC_CONFIG_DIR-$cc_dir}" \
    FLEET_AUTOMATIONS_PATH_EXTRA=/usr/bin:/bin FLEET_ORCA_APP_BIN="$tmp/no-orca-app" \
    WORKER_STARTUP_CLAUDE_WAIT=0 WORKER_STARTUP_CLAUDE_SETTLE=0 WORKER_STARTUP_AGY_WAIT=0 WORKER_STARTUP_AGY_SETTLE=0 \
    bash --noprofile --norc "$script" "$@" 2>"$tmp/cc.err"
  cc_ec=$?
  set -e
}
cc_start() { # <agent> <model> [PATH]: a local start in a new worktree
  cc_run "${3:-$run_path}" --run run_cc --spec "$spec_file" --title "#1|fullstack-dev" --agent "$1" \
    --model "$2" --from term_coord --name n_cc --repo "path:$clean" --local-only
}
cc_remote() { # <agent> <model>: a start --on rem-env. The remote terminal gets no CLAUDE_CONFIG_DIR, so it uses its own HOME.
  CC_CONFIG_DIR='' cc_run "$run_path" --run run_cc_rem --spec "$spec_file" --title "#1|fullstack-dev" --agent "$1" \
    --model "$2" --from term_coord --on rem-env --name n_cc_rem --repo "path:$rem_app"
}
cc_settings='{
  "env": {"API_TOKEN": "keep-me"},
  "permissions": {"defaultMode": "auto", "allow": ["Bash(ls:*)"]},
  "hooks": {"PreToolUse": [{"matcher": "Bash"}]}
}'
cc_others='.["env"]["API_TOKEN"] == "keep-me" and .permissions.allow == ["Bash(ls:*)"] and .hooks.PreToolUse[0].matcher == "Bash"'
cc_pinned='.permissions.defaultMode == "bypassPermissions" and .skipDangerousModePermissionPrompt == true'
cc_modal="Make auto mode your default permission mode?
 ❯ 1. Yes, set auto mode as my default permission mode
   2. No, keep bypass permissions
 Enter to confirm · Esc to cancel"
mkdir -p "$cc_dir"
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"
chmod 600 "$cc_dir/settings.json"
cc_start claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && ok || bad "2818: local claude start exits 0 ($cc_ec) $(cat "$tmp/cc.err")"
jq -e "$cc_pinned" "$cc_dir/settings.json" >/dev/null && ok || bad "2818: local start pins bypassPermissions ($(cat "$cc_dir/settings.json"))"
jq -e "$cc_others" "$cc_dir/settings.json" >/dev/null && ok || bad "2818: local start keeps secrets and other keys ($(cat "$cc_dir/settings.json"))"
[ "$(stat -c %a "$cc_dir/settings.json" 2>/dev/null || stat -f %Lp "$cc_dir/settings.json")" = 600 ] && ok \
  || bad "2818: settings.json keeps its file mode"
[ -z "$(find "$cc_dir" -name '.settings.json.*')" ] && ok || bad "2818: no temp file left behind"
cc_sum=$(cksum <"$cc_dir/settings.json")
cc_start claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && [ "$(cksum <"$cc_dir/settings.json")" = "$cc_sum" ] && ! grep -q 'claude-settings: set' "$tmp/cc.err" && ok \
  || bad "2818: a pinned settings.json is not rewritten ($cc_ec) $(cat "$tmp/cc.err")"

# Remote (--on): the pin runs on the target host, in a terminal there, against that host's HOME, before worker-start.
rem_cc="$rem_home/.claude"
mkdir -p "$rem_cc"
printf '%s\n' "$cc_settings" >"$rem_cc/settings.json"
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"
cc_local_sum=$(cksum <"$cc_dir/settings.json")
cc_remote claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && ok || bad "2818: remote claude start exits 0 ($cc_ec) $(cat "$tmp/cc.err")"
grep -q 'terminal create --environment rem-env .*claude_settings_pin.*CLAUDE_SETTINGS_RC' "$tmp/orca-cc.log" && ok \
  || bad "2818: remote start runs the pin in a terminal on rem-env ($(grep 'terminal create' "$tmp/orca-cc.log"))"
cc_pin_line=$(grep -n 'claude_settings_pin' "$tmp/orca-cc.log" | head -1 | cut -d: -f1 || true)
cc_start_line=$(grep -n 'orchestration worker-start' "$tmp/orca-cc.log" | head -1 | cut -d: -f1 || true)
[ -n "$cc_pin_line" ] && [ -n "$cc_start_line" ] && [ "$cc_pin_line" -lt "$cc_start_line" ] && ok \
  || bad "2818: the remote pin runs before worker-start ($cc_pin_line < $cc_start_line)"
jq -e "$cc_pinned and $cc_others" "$rem_cc/settings.json" >/dev/null && ok \
  || bad "2818: remote start pins the remote host's settings and keeps its other keys ($(cat "$rem_cc/settings.json"))"
[ "$(cksum <"$cc_dir/settings.json")" = "$cc_local_sum" ] && ok || bad "2818: a remote start leaves this host's settings alone"
# A malformed settings.json on the remote host refuses the start there, before worker-start, and keeps its bytes.
printf '{"permissions": "auto"}\n' >"$rem_cc/settings.json"
cc_sum=$(cksum <"$rem_cc/settings.json")
cc_remote claude claude-sonnet-5-5-medium
[ "$cc_ec" = 2 ] && grep -q 'Claude settings on rem-env refused the start' "$tmp/cc.err" && ok \
  || bad "2818: malformed remote settings exit 2 with a diagnostic ($cc_ec) $(cat "$tmp/cc.err")"
[ "$(cksum <"$rem_cc/settings.json")" = "$cc_sum" ] && ok || bad "2818: malformed remote settings keep their bytes"
grep -q 'orchestration worker-start' "$tmp/orca-cc.log" && bad "2818: malformed remote settings never reach worker-start" || ok
printf '%s\n' "$cc_settings" >"$rem_cc/settings.json"
# A stuck prompt on a remote worker stops and releases it on that host and here.
CC_SCREEN=$cc_modal cc_remote claude claude-sonnet-5-5-medium
[ "$cc_ec" = 11 ] && tail -1 "$tmp/cc.err" | grep -q '^claude-prompt: .*rem-env' && ok \
  || bad "2818: a remote prompt exits 11 naming the host ($cc_ec) $(tail -2 "$tmp/cc.err")"
grep -q 'worker-stop --dispatch ctx_rem --environment rem-env' "$tmp/orca-cc.log" \
  && grep -q 'worker-release --dispatch ctx_rem --environment rem-env' "$tmp/orca-cc.log" && ok \
  || bad "2818: a remote prompt stops and releases on rem-env ($(grep -E 'worker-(stop|release)' "$tmp/orca-cc.log"))"
# Non-Claude remote starts never open the pin terminal.
cc_remote codex gpt-5.5-codex
grep -q 'claude_settings_pin' "$tmp/orca-cc.log" && bad "2818: a remote codex start never pins Claude settings" || ok

# Negative: a malformed or unreadable local settings.json refuses the start and keeps its bytes.
for cc_bad in '{"permissions": {"defaultMode": "auto",' '[1, 2]' '{"permissions": "auto"}'; do
  printf '%s\n' "$cc_bad" >"$cc_dir/settings.json"
  cc_sum=$(cksum <"$cc_dir/settings.json")
  cc_start claude claude-sonnet-5-5-medium
  [ "$cc_ec" = 2 ] && grep -q 'claude-settings: .* not a JSON object' "$tmp/cc.err" && ok \
    || bad "2818: settings.json '$cc_bad' exits 2 with a diagnostic ($cc_ec) $(cat "$tmp/cc.err")"
  [ "$(cksum <"$cc_dir/settings.json")" = "$cc_sum" ] && ok || bad "2818: settings.json '$cc_bad' keeps its bytes"
  grep -q 'orchestration worker-start' "$tmp/orca-cc.log" && bad "2818: settings.json '$cc_bad' never reaches worker-start" || ok
  grep -q 'worktree rm' "$tmp/orca-cc.log" && ok || bad "2818: a refused start removes the worktree it created"
done
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"
chmod 000 "$cc_dir/settings.json"
if cat "$cc_dir/settings.json" >/dev/null 2>&1; then
  ok # running as a user that reads a mode 000 file: the unreadable branch cannot be reached here
else
  cc_start claude claude-sonnet-5-5-medium
  [ "$cc_ec" = 2 ] && grep -q 'unreadable' "$tmp/cc.err" && ok || bad "2818: unreadable settings.json exits 2 ($cc_ec) $(cat "$tmp/cc.err")"
fi
chmod 600 "$cc_dir/settings.json"
[ "$(jq -r .permissions.defaultMode "$cc_dir/settings.json")" = auto ] && ok || bad "2818: unreadable settings.json stays unchanged"
# A read-only config dir: the write fails, the start is refused, and the file is kept.
chmod 500 "$cc_dir"
if ( : >"$cc_dir/.probe" ) 2>/dev/null; then
  rm -f "$cc_dir/.probe"; ok
else
  cc_start claude claude-sonnet-5-5-medium
  [ "$cc_ec" = 1 ] && grep -q 'claude-settings: cannot create a temp file' "$tmp/cc.err" && ok \
    || bad "2818: an unwritable config dir refuses the start ($cc_ec) $(cat "$tmp/cc.err")"
fi
chmod 700 "$cc_dir"
[ "$(jq -r .permissions.defaultMode "$cc_dir/settings.json")" = auto ] && ok || bad "2818: an unwritable dir keeps settings.json"
# A linked settings.json (a tracked file) is never written through.
printf '%s\n' "$cc_settings" >"$tmp/cc-tracked.json"
rm -f "$cc_dir/settings.json"
ln -s "$tmp/cc-tracked.json" "$cc_dir/settings.json"
cc_start claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && [ -L "$cc_dir/settings.json" ] && [ "$(jq -r .permissions.defaultMode "$tmp/cc-tracked.json")" = auto ] \
  && grep -q 'is a link and is never written' "$tmp/cc.err" && ok \
  || bad "2818: a linked settings.json is left as it is and named ($cc_ec) $(cat "$tmp/cc.err")"
rm -f "$cc_dir/settings.json"
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"

# Negative: with no claude CLI the start warns and writes nothing.
cc_nobin="$tmp/cc-nobin"
mkdir -p "$cc_nobin"
for t in "$bin"/*; do [ "$(basename "$t")" = claude ] || ln -sf "$t" "$cc_nobin/$(basename "$t")"; done
cc_path="$cc_nobin:$tmp/gh-default:/usr/bin:/bin"
if PATH="$cc_path" command -v claude >/dev/null 2>&1 || [ -e "$HOME/.local/bin/claude" ]; then
  bad "2818: the no-CLI fixture still finds a claude CLI"
else
  cc_sum=$(cksum <"$cc_dir/settings.json")
  cc_start claude claude-sonnet-5-5-medium "$cc_path"
  grep -q 'claude-settings: no claude CLI on this host' "$tmp/cc.err" && ok || bad "2818: no claude CLI is named ($cc_ec) $(cat "$tmp/cc.err")"
  [ "$(cksum <"$cc_dir/settings.json")" = "$cc_sum" ] && ok || bad "2818: no claude CLI keeps settings.json"
fi

# Non-Claude agents never check the Claude CLI, settings or screen, even with none of them usable.
printf 'not json\n' >"$cc_dir/settings.json"
cc_sum=$(cksum <"$cc_dir/settings.json")
for cc_pair in "grok grok-4.7" "codex gpt-5.5-codex" "antigravity gemini-4-neon-medium"; do
  CC_SCREEN=$cc_modal cc_start "${cc_pair%% *}" "${cc_pair#* }" "$cc_path"
  grep -qE 'claude-settings|claude-prompt' "$tmp/cc.err" && bad "2818: ${cc_pair%% *} start never checks Claude ($(cat "$tmp/cc.err"))" || ok
  grep -q 'worker-stop' "$tmp/orca-cc.log" && bad "2818: ${cc_pair%% *} start is not stopped for a Claude prompt" || ok
  [ "$(cksum <"$cc_dir/settings.json")" = "$cc_sum" ] && ok || bad "2818: ${cc_pair%% *} start leaves the Claude settings alone"
done
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"

# An interactive Claude prompt stops the dispatch and exits 11. The modal's own "Esc to cancel" footer, and even an
# "esc to interrupt" left on screen, never count as work: prompt markers are read first.
for cc_screen in "$cc_modal" "  Yes, set auto mode as my default permission mode
  No, keep bypass permissions
Enter to confirm · Esc to cancel
✻ Thinking… (esc to interrupt)" "│ ❯ 1. Yes, use auto mode next time too │
│ Enter to confirm · Esc to cancel     │" " Do you trust the files in this folder?
 ❯ 1. Yes, proceed
   2. No, exit
 Enter to confirm · Esc to exit" "Welcome to Claude Code
Choose the text style that looks best with your terminal" "Select login method:
 ❯ 1. Claude account with subscription"; do
  CC_SCREEN=$cc_screen cc_start claude claude-sonnet-5-5-medium
  cc_first=$(printf '%s\n' "$cc_screen" | head -1)
  [ "$cc_ec" = 11 ] && ok || bad "2818: prompt '$cc_first' exits 11, not active work ($cc_ec) $(cat "$tmp/cc.err")"
  tail -1 "$tmp/cc.err" | grep -q '^claude-prompt: terminal shows "[^"]' && ok || bad "2818: last stderr line names the prompt ($(tail -1 "$tmp/cc.err"))"
  grep -q 'orchestration worker-stop --dispatch ctx_rem' "$tmp/orca-cc.log" \
    && grep -q 'orchestration worker-release --dispatch ctx_rem' "$tmp/orca-cc.log" && grep -q 'worktree rm' "$tmp/orca-cc.log" && ok \
    || bad "2818: prompt '$cc_first' stops, releases and cleans up ($(cat "$tmp/orca-cc.log"))"
  grep -q 'terminal send' "$tmp/orca-cc.log" && bad "2818: nothing is typed into the prompt" || ok
done
# A screen with work under way, a brief that quotes the prompt inside a sentence, or a prompt gone on the second read
# passes and is not stopped.
for cc_screen in "> Fix the worker start
✻ Reading the brief… (esc to interrupt)" "> The modal said Yes, set auto mode as my default permission mode / No, keep bypass permissions
  and its footer read Enter to confirm · Esc to cancel
✻ Working… (esc to interrupt)" "> The prompt said: Yes, set auto mode as my default permission mode"; do
  CC_SCREEN=$cc_screen cc_start claude claude-sonnet-5-5-medium
  [ "$cc_ec" = 0 ] && ! grep -q 'worker-stop' "$tmp/orca-cc.log" && ok \
    || bad "2818: a working or quoting screen exits 0 unstopped ($cc_ec) $(cat "$tmp/cc.err")"
done
CC_SCREEN=" ❯ 1. Yes, proceed
 Enter to confirm · Esc to exit" CC_SCREEN_NEXT="> brief
✻ Working… (esc to interrupt)" cc_start claude claude-sonnet-5-5-medium
[ "$cc_ec" = 0 ] && ! grep -q 'worker-stop' "$tmp/orca-cc.log" && ok \
  || bad "2818: a dialog answered by the second read is left alone ($cc_ec) $(cat "$tmp/cc.err")"

# A stall restart (--task --retry-of) on claude pins the settings and fails fast on a prompt too.
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"
CC_SCREEN=$cc_modal cc_run "$run_path" --run run_cc_retry --task task_123 --retry-of disp_old \
  --worktree "path:$clean" --agent claude --from term_coord
[ "$cc_ec" = 11 ] && tail -1 "$tmp/cc.err" | grep -q '^claude-prompt: ' && ok \
  || bad "2818: a stall restart on a prompt exits 11 ($cc_ec) $(cat "$tmp/cc.err")"
jq -e "$cc_pinned and $cc_others" "$cc_dir/settings.json" >/dev/null && ok || bad "2818: a stall restart pins the settings"
grep -q 'orchestration worker-stop --dispatch ctx_rem' "$tmp/orca-cc.log" && ok || bad "2818: a stall restart on a prompt is stopped"

echo "worker-startup: $pass passed, $fail failed"
[ "$fail" = 0 ]
