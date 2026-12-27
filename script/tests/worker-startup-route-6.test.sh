#!/usr/bin/env bash
# Tests for worker-startup.sh, route shard 6: a symlinked repo, the fleet pull TTL, and signed-in admin briefs.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
set -e

# The helper copy of worker-startup.sh finds these two beside it.
cp "$here/../agy-signin.py" "$helper_dir/agy-signin.py"
cp "$here/../check-issue-overlap.sh" "$helper_dir/check-issue-overlap.sh"

# Orca registers the physical checkout. A symlink selector must be rewritten before worktree create.
link_real="$tmp/link-real"
make_repo "$link_real" "$tmp/link-real.git"
ln -s "$link_real" "$tmp/link-repo"
link_physical=$(cd "$tmp/link-repo" && pwd -P)
cat >"$tmp/orca-link" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${ORCA_STUB_LOG:?}"
case " $* " in
  *" worktree create "*)
    printf '%s\n' '{"ok":true,"result":{"worktree":{"path":"/tmp/wt-link"}}}'
    exit 0 ;;
  *" orchestration worker-start "*)
    printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_link","taskId":"task_link","runId":"run_x","state":"ready","agent":"claude","model":"sonnet"}}'
    exit 0 ;;
  *" orchestration task-list "*|*" orchestration worker-list "*) printf '%s\n' '{"ok":true,"result":{"tasks":[],"workers":[]}}'; exit 0 ;;
esac
exit 99
EOS
chmod +x "$tmp/orca-link"
set +e
env -u BASH_ENV \
  PATH="$run_path" ORCA_CLI_COMMAND="$tmp/orca-link" ORCA_STUB_LOG="$tmp/orca-link.log" \
  FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
  WORKER_STARTUP_STATE="$tmp/link-state" \
  bash --noprofile --norc "$script" --run run_x --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model sonnet \
  --from term_coord --name nlink --repo "path:$tmp/link-repo" >"$tmp/link.out" 2>"$tmp/link.err"
ec_link=$?
set -e
[ "$ec_link" = 0 ] && ok || bad "symlink repo run exits 0 ($ec_link) $(cat "$tmp/link.err")"
grep -F "path:$link_physical" "$tmp/orca-link.log" >/dev/null && ok || bad "worktree create uses the physical repo ($link_physical) $(cat "$tmp/orca-link.log")"
grep -F "path:$tmp/link-repo" "$tmp/orca-link.log" >/dev/null && bad "worktree create kept the symlink repo" || ok

# #3097: on a --run start, ~/dotfiles and the target --repo ($clean) always strictly fast-forward even when
# fleet-pull.stamp is inside FLEET_PULL_TTL_SEC (default 180). Secondary repos in fleet-pull.json still honor the TTL.
route_state_saved=$route_state
route_state="$tmp/route-state-ttl"
mkdir -p "$route_state"
ttl_stamp="$route_state/fleet-pull.stamp"
secondary="$tmp/secondary-ttl"
make_repo "$secondary" "$tmp/secondary-ttl.git"
printf '{"hosts":[],"repos":["%s","%s"]}\n' "$clean" "$secondary" >"$tmp/fleet-ttl.json"
fleet_saved_json=$(cat "$tmp/fleet.json")
cp "$tmp/fleet-ttl.json" "$tmp/fleet.json"
pulled() { grep -q "^ok   $clean " "$tmp/route.out"; }
dotfiles_pulled() { grep -q "^ok   $DOTFILES_DIR " "$tmp/route.out"; }
sec_pulled() { grep -q "^ok   $secondary " "$tmp/route.out"; }
skipped() { grep -q '^fleet-pull: skipped secondary repos' "$tmp/route.err"; }
ttl_pulls() { # <label>
  [ "$route_ec" = 0 ] && pulled && dotfiles_pulled && sec_pulled && ! skipped && ok || bad "$1: should pull all repos (ec=$route_ec) $(cat "$tmp/route.out" "$tmp/route.err")"
}
ttl_skips_secondary_only() { # <label>
  [ "$route_ec" = 0 ] && pulled && dotfiles_pulled && ! sec_pulled && skipped && ok || bad "$1: should still pull dotfiles and target repo while skipping secondary (ec=$route_ec) $(cat "$tmp/route.out" "$tmp/route.err")"
}
stamp_key() { cut -d' ' -f2 "$ttl_stamp" 2>/dev/null || true; }
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "3097: no stamp pulls all"
grep -Eq '^[0-9]+ [0-9]+$' "$ttl_stamp" && ok || bad "3097: a clean pull writes '<epoch> <key>' ($(cat "$ttl_stamp" 2>&1))"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_skips_secondary_only "3097: second start inside TTL still fast-forwards dotfiles and target repo"
grep -q 'orchestration worker-start' "$tmp/orca-route.log" && ok || bad "3097: a start with fresh stamp still starts the worker"
FLEET_PULL_TTL_SEC=0 PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "3097: FLEET_PULL_TTL_SEC=0"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium --force-pull
ttl_pulls "3097: --force-pull"
key=$(stamp_key)
printf '%s %s\n' "$(( $(date +%s) - 181 ))" "$key" >"$ttl_stamp"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "3097: a stamp older than 180 s"
printf '%s %s\n' "$(( $(date +%s) - 100 ))" "$key" >"$ttl_stamp"
FLEET_PULL_TTL_SEC=60 PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "3097: a stamp older than a custom FLEET_PULL_TTL_SEC"
printf '%s %s\n' "$(( $(date +%s) - 100 ))" "$key" >"$ttl_stamp"
PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_skips_secondary_only "3097: a 100 s old stamp skips secondary only"
for bad_stamp in 'garbage' "12x $key" '' "$(( $(date +%s) + 600 )) $key" "$(date +%s) 999"; do
  printf '%s\n' "$bad_stamp" >"$ttl_stamp"
  PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
  ttl_pulls "3097: stamp '$bad_stamp' is rejected"
done
rm -f "$ttl_stamp"
FLEET_PULL_TTL_SEC=abc PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
FLEET_PULL_TTL_SEC=abc PICK_STUB_MODE=sonnet route_run "#5|fullstack-dev" claude claude-sonnet-5-5-medium
ttl_pulls "3097: a malformed FLEET_PULL_TTL_SEC always pulls"
printf '%s\n' "$fleet_saved_json" >"$tmp/fleet.json"
route_state=$route_state_saved

# #2819: a qa-sdet or ux-uat brief that signs in as the admin stays on this host, where the Playground password
# is; --on still forces a host, and an anonymous-only brief places normally (here on host-remote).
cat >"$helper_dir/start-remote-worker.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/signin-remote.args"
printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_signin","state":"ready"}}'
exit 0
EOS
chmod +x "$helper_dir/start-remote-worker.sh"
cat >"$tmp/load-signin.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=15.0 15.0 15.0\n'
printf 'host-remote cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-signin.sh"
cat >"$tmp/fleet-signin.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12},
  "worker_placement": {"order": ["host-primary", "host-remote"],
                       "repos": {"host-remote": {"repo_fx_clean": "id:remote-clean"}}}
}
EOF
signin_spec="$tmp/signin-spec.txt"
signin_start() { # <title> <brief text> [extra args...]; sets si_ec, logs in $tmp/orca-signin.log and $tmp/signin.err
  { printf '%s\n\n' "$2"; tail -n +2 "$spec_file"; } >"$signin_spec"
  : >"$tmp/orca-signin.log"
  rm -f "$tmp/signin-remote.args"
  set +e
  env -u BASH_ENV \
    PATH="$helper_dir:$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-signin.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    FLEET_WATCH_CONFIG="$tmp/fleet-signin.json" FLEET_LOAD_SCRIPT="$tmp/load-signin.sh" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2819.json" WORKER_STARTUP_STATE="$route_state" \
    bash --noprofile --norc "$helper_dir/worker-startup.sh" --run run_signin --spec "$signin_spec" --title "$1" \
    --agent claude --model claude-sonnet-5-5-medium --from term_coord --name n_signin --repo "path:$clean" "${@:3}" \
    >"$tmp/signin.out" 2>"$tmp/signin.err"
  si_ec=$?
  set -e
  rm -f "$tmp/recent-2819.json"
}
signin_local() { # <label>
  [ "$si_ec" = 0 ] && ok || bad "$1 exits 0 ($si_ec) $(cat "$tmp/signin.err")"
  grep -q 'orchestration worker-start' "$tmp/orca-signin.log" && [ ! -e "$tmp/signin-remote.args" ] && ok \
    || bad "$1 starts on this host ($(cat "$tmp/signin-remote.args" 2>/dev/null))"
  grep -q 'signed-in admin brief' "$tmp/signin.err" && ok || bad "$1 says why it stayed here ($(cat "$tmp/signin.err"))"
}
signin_remote() { # <label>
  [ "$si_ec" = 0 ] && ok || bad "$1 exits 0 ($si_ec) $(cat "$tmp/signin.err")"
  grep -q -- '--on host-remote' "$tmp/signin-remote.args" 2>/dev/null && ok \
    || bad "$1 starts on host-remote ($(cat "$tmp/signin-remote.args" 2>/dev/null)) $(cat "$tmp/signin.err")"
  grep -q 'signed-in admin brief' "$tmp/signin.err" && bad "$1 must not pin to this host" || ok
}
signin_start "#5|qa-sdet" "Staging smoke: run ~/dotfiles/script/playground-sign-in.sh, then walk the admin pages."
signin_local "2819: a qa-sdet brief naming playground-sign-in.sh"
signin_start "#5|ux-uat" "Walk staging as the Signed-in admin and check the store settings."
signin_local "2819: a ux-uat brief naming the signed-in admin"
signin_start "#5|qa-sdet" "Staging smoke, anonymous pages only: home, pricing, sign-up form."
signin_remote "2819: an anonymous-only qa-sdet brief"
signin_start "#5|qa-sdet" "Staging smoke, anonymous only, no signed-in admin and no playground-sign-in.sh."
signin_remote "2819: a qa-sdet brief that rules out the signed-in admin"
signin_start "#5|qa-sdet" "Staging smoke: run playground-sign-in.sh, then walk the admin pages." --on host-remote
signin_remote "2819: --on forces a signed-in qa-sdet brief onto another host"
signin_start "#5|fullstack-dev" "Fix the admin page; playground-sign-in.sh is how qa-sdet will check it."
grep -q 'signed-in admin brief' "$tmp/signin.err" && bad "2819: a builder brief is not pinned" || ok

echo "worker-startup-route-6: $pass passed, $fail failed"
[ "$fail" = 0 ]
