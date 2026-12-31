# shellcheck shell=bash
# Shared stubs and fixtures for worker-startup.test.sh and worker-startup-*.test.sh (#2373).
# Source it with $here set by this file to the caller's directory (script/tests).
set -uo pipefail
# A gh + gh-rest stub that answers every read with empty JSON and exit 0, so `read_issue_labels` reads as an unlabelled
# issue (a builder start is refused when the labels cannot be read, #2434). GH_CALL_LOG records the calls.
write_gh_stub() { # <dir>
  mkdir -p "$1"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"${GH_CALL_LOG:-/dev/null}"\n' >"$1/gh"
  chmod +x "$1/gh"
  cat >"$1/gh-rest" <<'EOS'
#!/bin/sh
printf '%s\n' "$*" >>"${GH_CALL_LOG:-/dev/null}"
case "$1" in
  get-issue) printf '{"labels":[],"title":""}\n' ;;
  get-pull) printf '{}\n' ;;
  list-issues|list-pulls|list-comments|list-check-runs|search-issues) printf '[]\n' ;;
  *) printf '{}\n' ;;
esac
EOS
  chmod +x "$1/gh-rest"
  export GH_REST_CLI="$1/gh-rest"
}
# A test with its own fixtures takes only write_gh_stub.
[ "${STUBS_ONLY:-}" != 1 ] || return 0
here=$(cd "$(dirname "$0")" && pwd)
# Placement tests use fake hosts; only the worker count tests below read an orca fake.
export WORKER_PLACEMENT_COUNT_WORKERS=0
root=$(cd "$here/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
script="$here/../worker-startup.sh"
pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

if ! command -v jq >/dev/null 2>&1; then
  echo "$(basename "$0"): skip — jq not on PATH (jq-dependent cases not run)" >&2
  exit 0
fi

tmp=$(mktemp -d)
# Pin HOME so light picks never read the real head-checks _checks.lock (#2229); python3_real below is found before any HOME use.
export HOME="$tmp/pinned-home"; mkdir -p "$HOME"
# Starts here are fake and never counted as live workers; an unusable recent file keeps them from filling host caps.
export WORKER_PLACEMENT_RECENT_FILE="$tmp/no-such-dir/placement-recent.json"
mkdir -p "$tmp" && : >"$tmp/no-such-dir"
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
export FLEET_WATCH_LOG_PATH="$tmp/fleet-watch-test.log"
unset -f python3 2>/dev/null || true
# shellcheck source=lib/git-identity.sh
. "$here/lib/git-identity.sh"
use_test_git_identity "$tmp"
export USAGE_GATE_PRESETS="${USAGE_GATE_PRESETS:-$root/.orca/presets.json}"
export WORKER_STARTUP_STATE="$tmp/state" TEAM_AUDIT_DISPATCHES="$tmp/team-dispatches.tsv"
export WORKER_STARTUP_READINESS_WAIT=0
export GROK_HOME="$tmp/grok-home"
# The label gate and the dotfiles first check call gh; they run only in the tests that stub it.
export DOTFILES_REPO=off
mkdir -p "$WORKER_STARTUP_STATE"

# --- stubs: fake jq forwards to the real binary; python3 runs USAGE_GATE_CLI or real python ---
bin="$tmp/bin"
mkdir -p "$bin"
jq_bin=$(command -v jq)
cat >"$bin/jq" <<EOS
#!/usr/bin/env bash
exec "$jq_bin" "\$@"
EOS
chmod +x "$bin/jq"
path_no_asdf=$(printf '%s\n' "${PATH//:/$'\n'}" | grep -v '/\.asdf/shims$' | paste -sd: -)
python3_real=$(PATH="$path_no_asdf" type -P python3 2>/dev/null || true)
[ -x "$python3_real" ] || python3_real="$(ASDF_DATA_DIR="${ASDF_DATA_DIR:-$HOME/.asdf}" asdf which python3 2>/dev/null || true)"
[ -x "$python3_real" ] || { echo "missing python3" >&2; exit 1; }
cat >"$bin/python3" <<EOS
#!/usr/bin/env bash
set -e
case "\$1" in
  *.py)
    if [ "\${2:-}" = check ]; then
      printf 'stub-gate-ran\n' >>"$tmp/run-order.log"
      printf 'usage-gate check %s\n' "\${*:3}" >>"$tmp/gate.invoked"
      printf 'gate-before-worker-start\n' >>"$tmp/run-order.log"
      exit 0
    fi
    ;;
esac
exec "$python3_real" "\$@"
EOS
chmod +x "$bin/python3"
touch "$tmp/gate-stub.py"
export USAGE_GATE_CLI="$tmp/gate-stub.py"
export PYTHON="$bin/python3"
# Log paths for the gate (ordering tests); must exist before the stub runs.
export PYTHON3_GATE_LOG="$tmp/gate.invoked" PYTHON3_RUN_ORDER_LOG="$tmp/run-order.log"
: >"$PYTHON3_GATE_LOG"
: >"$PYTHON3_RUN_ORDER_LOG"

make_repo() { # <workdir> <bare.git> — local main with origin bare, push
  git init -q --bare "$2"
  git init -q "$1"
  git -C "$1" checkout -q -b main
  git -C "$1" remote add origin "$2"
  touch "$1/README"
  git -C "$1" add README
  git -C "$1" commit -qm init
  git -C "$1" push -q -u origin main
  git --git-dir="$2" symbolic-ref HEAD refs/heads/main
  # A real clone has origin/HEAD. start-cursor-worker.sh reads it under set -e, so a missing ref aborts the start.
  git -C "$1" remote set-head origin main
}

origin_commit() { # <bare.git> — second commit on main (clone may not check out until fetch)
  local w
  w=$(mktemp -d)
  git clone -q "$1" "$w"
  git -C "$w" fetch -q origin
  git -C "$w" checkout -q -B main origin/main
  echo more >>"$w/README"
  git -C "$w" add README
  git -C "$w" commit -qm advance
  git -C "$w" push -q origin main
  rm -rf "$w"
}

# Seed a clean bare-backed ~/dotfiles checkout so strict worker startup fast-forward passes in tests (#3097).
make_repo "$HOME/dotfiles" "$tmp/dotfiles.git"
export DOTFILES_DIR="$HOME/dotfiles"
# Seed required pstack kickoff files in the pinned test HOME so fail-closed worker-preamble.py resolves them (#3176).
mkdir -p "$HOME/.agents/skills/poteto-mode" "$HOME/.agents/skills/orca-adapter"
printf 'worker kickoff\n' >"$HOME/.agents/skills/poteto-mode/worker.md"
printf 'poteto skill\n' >"$HOME/.agents/skills/poteto-mode/SKILL.md"
printf 'orca adapter\n' >"$HOME/.agents/skills/orca-adapter/ORCA-ADAPTER.md"

# Orca stub, placement config and load sensor, and the good brief in $spec_file.
setup_orca_fixtures() {
# --- orca stub + --run: records worker-start; delegates start-cursor-worker path ---
gate_invoked="$PYTHON3_GATE_LOG"
run_order_log="$PYTHON3_RUN_ORDER_LOG"
: >"$gate_invoked"
: >"$run_order_log"
orca_stub="$tmp/orca"
# Minimal PATH for --run (PYTHON + USAGE_GATE_CLI exercise the gate stub).
# The default gh sits behind $bin in its own dir, so a test's own gh stub (in $bin or ahead of run_path) wins.
write_gh_stub "$tmp/gh-default"
run_path="$bin:$tmp/gh-default:/usr/bin:/bin"
# Isolate bun from the real home: otherwise ~/.bun/bin can satisfy an extreme pin and skip the failing curl.
badbun_home="$tmp/home-badbun-run"
mkdir -p "$badbun_home"
wt_proof="$tmp/wt proof dir"
mkdir -p "$wt_proof"
cat >"$orca_stub" <<EOS
#!/usr/bin/env bash
# Minimal orca: worktree create + worker-start JSON (recorded from a live worker-start --json receipt).
WT_PROOF="$wt_proof"
GH_REPO_DIR="$tmp/gh-repo"
set -e
log="\${ORCA_STUB_LOG:-/dev/null}"
printf '%s\n' "\$0 \$*" >>"\$log"
printf 'orca-after-gate\n' >>"$run_order_log"
case " \$* " in
  *" repo list "*)
    { printf '%s\n' "{\"id\":\"repo_gh\",\"path\":\"\$GH_REPO_DIR\"}"; for d in "$tmp"/*/; do printf '{"id":"repo_fx_%s","path":"%s"}\n' "\$(basename "\$d")" "\${d%/}"; done; } | jq -cs '{ok:true,result:{repos:.}}'
    exit 0
    ;;
  *" worktree create "*)
    printf '%s\n' "{\"ok\":true,\"result\":{\"worktree\":{\"path\":\"\$WT_PROOF\"}}}"
    exit 0
    ;;
  *" orchestration worker-start "*)
    printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_9495d9c62de4","taskId":"task_bb8ffda3ea2e","runId":"run_4ab48cf93d6c","state":"ready","agent":"claude","model":"claude-sonnet-5-5-medium","mode":"terminal","terminal":"term_fixture4242","workspace":"repo::'"$wt_proof"'","next":"next"}}'
    exit 0
    ;;
  *" terminal create "*disk_preflight_probe*)
    printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_disk_stub"}}}'
    exit 0
    ;;
  *" terminal read "*term_disk_stub*)
    printf '%s\n' '{"ok":true,"result":{"terminal":{"handle":"term_disk_stub","status":"running","tail":["DISK_PREFLIGHT_RC=0"]}}}'
    exit 0
    ;;
  *" terminal read "*)
    printf '%s\n' '{"result":{"terminal":{"handle":"term_fixture","status":"running","tail":[]}}}'
    exit 0
    ;;
  *" worktree set "*)
    exit 0
    ;;
  *" terminal list "*)
    # The worker, a plain shell and a setup shell in this worktree, plus one terminal in another worktree.
    printf '%s\n' '{"ok":true,"result":{"terminals":[{"handle":"term_fixture4242","worktreePath":"'"\$WT_PROOF"'"},{"handle":"term_extra_shell","worktreePath":"'"\$WT_PROOF"'"},{"handle":"term_extra_setup","worktreePath":"'"\$WT_PROOF"'"},{"handle":"term_other_wt","worktreePath":"/elsewhere/other"}]}}'
    exit 0
    ;;
  *" terminal close "*)
    printf '%s\n' '{"ok":true,"result":{}}'
    exit 0
    ;;
  *" orchestration task-list "*|*" orchestration worker-list "*)
    printf '%s\n' '{"ok":true,"result":{"tasks":[],"workers":[]}}'
    exit 0
    ;;
esac
exit 99
EOS
chmod +x "$orca_stub"

cat >"$tmp/fleet-placement.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-overflow": 4, "host-skip": 4, "host-browser": 2, "host-remote": 4},
  "host_load_ceilings": {"host-primary": 12, "host-overflow": 8, "host-skip": 12, "host-browser": 12, "host-remote": 12},
  "worker_placement": {
    "order": ["host-primary", "host-skip", "host-overflow", "host-browser", "host-remote"],
    "roles": {"host-browser": "browser"},
    "repos": {
      "host-remote": {"local-app-id": "id:remote-app-id"}
    }
  }
}
EOF
cat >"$tmp/fleet-load.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-overflow cores=8 load=1.0 1.0 1.0\n'
printf 'host-skip cores=8 load=1.0 1.0 unreachable\n'
EOS
chmod +x "$tmp/fleet-load.sh"
export FLEET_WATCH_CONFIG="$tmp/fleet-placement.json"
export FLEET_LOAD_SCRIPT="$tmp/fleet-load.sh"
placement_py="$here/../worker-placement.py"

spec_file="$tmp/spec.txt"
cat >"$spec_file" <<'EOS'
Refs #1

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
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
1. Self-review: read code-review skill and fix findings.
2. Send worker_done.
EOS
}

# A copy of worker-startup.sh beside stub remote and cursor helpers.
setup_helper_dir() {
# Cursor: copy script next to stub start-cursor-worker so exec hits the stub
helper_dir="$tmp/helpers"
mkdir -p "$helper_dir/lib"
cp "$script" "$helper_dir/worker-startup.sh"
cp "$here/../worker-preamble.py" "$helper_dir/worker-preamble.py"
cp "$here/../issue_state.py" "$helper_dir/issue_state.py"
cp "$here/../lib/pr-review-gates.sh" "$helper_dir/lib/pr-review-gates.sh"
cp "$here/../lib/automation-path.sh" "$helper_dir/lib/automation-path.sh"
cp "$here/../lib/app-path.sh" "$helper_dir/lib/app-path.sh"
cp "$here/../lib/board-status.sh" "$helper_dir/lib/board-status.sh"
cp "$here/../lib/worker-role.sh" "$helper_dir/lib/worker-role.sh"
cp "$here/../lib/node-modules-store.sh" "$helper_dir/lib/node-modules-store.sh"
cp "$here/../lib/dotfiles-fresh.sh" "$helper_dir/lib/dotfiles-fresh.sh"
cp "$here/../lib/protected-paths.sh" "$helper_dir/lib/protected-paths.sh"
cp "$here/../lib/gh-rest.sh" "$helper_dir/lib/gh-rest.sh"
cp "$here/../lib/gh_rest.py" "$helper_dir/lib/gh_rest.py"
cp "$here/../lib/overlap_paths.py" "$helper_dir/lib/overlap_paths.py"
chmod +x "$helper_dir/lib/gh-rest.sh"
[ ! -f "$here/../brief-lint.sh" ] || cp "$here/../brief-lint.sh" "$helper_dir/brief-lint.sh"
cp "$here/../worker-placement.py" "$helper_dir/worker-placement.py"
cp "$here/../grok-trust.sh" "$helper_dir/grok-trust.sh"
cp "$here/../usage-gate.py" "$helper_dir/usage-gate.py"
chmod +x "$helper_dir/worker-startup.sh" "$helper_dir/worker-placement.py"
cat >"$helper_dir/start-cursor-worker.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/cursor.args"
prev=; for a in "\$@"; do [ "\$prev" != --spec ] || cp "\$a" "$tmp/cursor.spec"; prev=\$a; done
exit 0
EOS
chmod +x "$helper_dir/start-cursor-worker.sh"
}

# Pick stub and route_run. route_run skips the 60s antigravity start screen wait.
setup_route_fixtures() {
# Builder route: fullstack-dev and light refuse antigravity, grok and cursor while pick allows Claude.
cat >"$tmp/pick-stub.py" <<'EOS'
#!/usr/bin/env python3
import json, os, sys
_print = print
def print(text, file=None):
    """The usage-gate pick --json contract (#2534): a flag line becomes the selected candidate with its cli_args."""
    if file is not None:
        return _print(text, file=file)
    words = text.split()
    if "--agent" not in words:
        return _print(json.dumps({"selected": None}))
    flag = lambda name: words[words.index(name) + 1] if name in words else ""
    provider, model, effort = flag("--agent"), flag("--model"), flag("--effort")
    cli_args = (["-m", model] if provider == "grok" else ["--model", model]) + (["--effort", effort] if effort else [])
    _print(json.dumps({"selected": {"provider": provider, "model": model, "cli_args": cli_args}}))
mode = os.environ.get("PICK_STUB_MODE", "cursor")
role = sys.argv[sys.argv.index("--role") + 1] if "--role" in sys.argv else ""
tier = sys.argv[sys.argv.index("--tier") + 1] if "--tier" in sys.argv else ""
with open(os.environ["PICK_STUB_LOG"], "a") as handle:
    handle.write(role + (" " + tier if tier else "") + (" --sensitive" if "--sensitive" in sys.argv else "") + (" host=" + sys.argv[sys.argv.index("--host") + 1] if "--host" in sys.argv else "") + "\n")
if mode == "raw":
    print(os.environ["PICK_STUB_FLAGS"])
    raise SystemExit(0)
if mode == "json":
    _print(os.environ["PICK_STUB_JSON"])
    raise SystemExit(0)
if tier == "medium":
    print("--agent claude --model opus --effort medium")
    raise SystemExit(0)
if tier == "strong":
    strong = os.environ.get("PICK_STUB_STRONG", "fable")
    if strong in ("fable", "opus"):
        print("--agent claude --model " + strong + " --effort high")
    elif strong == "neon":
        print("--agent antigravity --model gemini-4-neon-high")
    raise SystemExit(0 if strong in ("fable", "opus", "neon") else 3)
if mode == "cursor":
    print("--agent cursor --model grok-4.7-high")
    raise SystemExit(0)
if mode == "grok":
    print("--agent grok --model grok-4.7")
    raise SystemExit(0)
if mode == "sonnet":
    print("--agent claude --model sonnet --effort medium")
    raise SystemExit(0)
if mode == "antigravity":
    print("--agent antigravity --model gemini-4-neon-medium")
    raise SystemExit(0)
if mode == "sens-claude":
    print("--agent claude --model sonnet --effort medium" if "--sensitive" in sys.argv else "--agent antigravity --model gemini-4-neon-medium")
    raise SystemExit(0)
if mode == "noagent":
    print("queue: no provider is free")
    raise SystemExit(0)
if mode == "haiku":
    print("--agent claude --model haiku")
    raise SystemExit(0)
raise SystemExit(4)
EOS
route_state="$tmp/route-state"
mkdir -p "$route_state"
route_run() { # <title> <agent> <model> [extra args...]
  : >"$tmp/pick-stub.log"
  : >"$tmp/orca-route.log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-route.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
    PICK_STUB_MODE="${PICK_STUB_MODE:-cursor}" PICK_STUB_LOG="$tmp/pick-stub.log" \
    WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
    bash --noprofile --norc "$script" --run run_route --spec "$spec_file" --title "$1" --agent "$2" --model "$3" \
    --from term_coord --name nroute --repo "path:$clean" "${@:4}" \
    >"$tmp/route.out" 2>"$tmp/route.err"
  route_ec=$?
  set -e
}
}

# fail_start: a run whose worker-start exits 7.
setup_fail_start() {
orca_fail_stub="$tmp/orca-fail-stub"
sed 's#^  \*" orchestration worker-start "\*)#  *" worktree rm "*) exit 0 ;;\n  *" orchestration worker-start "*) exit 7 ;;\n  *" orchestration worker-start-unused "*)#' "$orca_stub" >"$orca_fail_stub"
chmod +x "$orca_fail_stub"
fail_start() { # <log> [extra args...]
  local log=$1; shift
  : >"$log"
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_fail_stub" ORCA_STUB_LOG="$log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    WORKER_STARTUP_STATE="$launch_state" \
    bash --noprofile --norc "$script" --run run_x --spec "$spec_file" --title "#1|fullstack-dev" --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord "$@" >/dev/null 2>&1
  fail_ec=$?
  set -e
}
}

# A bun that logs each install to BUN_LOG.
write_bun_stub() {
cat >"$bin/bun" <<'EOS'
#!/usr/bin/env bash
if [ "$1" = --version ] || [ "$1" = -v ]; then echo 1.0.0; exit 0; fi
echo "install $(pwd) $*" >>"${BUN_LOG:?}"
exit 0
EOS
chmod +x "$bin/bun"
}

# This host is named "thishost".
write_thishost_stub() {
cat >"$bin/hostname" <<'EOS'
#!/bin/sh
if [ "${1:-}" = "-s" ]; then
  printf '%s\n' thishost
else
  printf '%s\n' thishost.local
fi
EOS
chmod +x "$bin/hostname"
}

# A remote host with its own dotfiles, state dir and app checkout, each one commit behind its origin, the orca stub that
# runs commands there, and the load and placement files the remote and forced starts share.
setup_remote_fixtures() {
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
  *" terminal read "*)
    if [ -f "$tmp/rem-term.out" ]; then
      jq -Rsc '{ok:true,result:{terminal:{tail:split("\n")}}}' "$tmp/rem-term.out"
    else
      printf '%s\n' '{"ok":true,"result":{"terminal":{"tail":[]}}}'
    fi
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

cat >"$tmp/load-remote-map.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=15.0 15.0 15.0\n'
printf 'host-remote cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-remote-map.sh"
cat >"$tmp/load-forced-ok.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-overflow cores=8 load=2.0 2.0 2.0\n'
EOS
chmod +x "$tmp/load-forced-ok.sh"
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
}

# A hand start on the coordinator host "thishost": a hostname stub, and gh + gh-rest stubs in $ghbin
# whose answers the GH_STUB_* variables set. $ready_issue is one ready dotfiles issue.
setup_hand_start_fixtures() {
ghbin="$tmp/ghbin"
mkdir -p "$ghbin"
spec_saved=$(cat "$spec_file")
run_path_saved=$run_path
export GH_STUB_LOG="$tmp/gh-stub.log"
write_thishost_stub
cat >"$ghbin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
case "$1 $2" in
  "issue list") printf '%s\n' "${GH_STUB_ISSUES:-[]}" ;;
  "api repos/"*) case "$*" in *"--jq .state"*) printf '%s\n' "${GH_STUB_BLOCKER_STATE:-CLOSED}" ;; *) exit 1 ;; esac ;;
  "issue view")
    case "$*" in *"--json state"*) printf '%s\n' "${GH_STUB_BLOCKER_STATE:-CLOSED}" ;; *) printf '%s\n' "${GH_STUB_VIEW:-{\"labels\":[],\"title\":\"feat: x\"}}" ;; esac ;;
  "pr list") printf '[]\n' | jq -r "${@: -1}" ;;
esac
EOS
chmod +x "$ghbin/gh"
cat >"$ghbin/gh-rest" <<'EOS'
#!/usr/bin/env bash
prev=$(tail -n 1 "$GH_STUB_LOG" 2>/dev/null || true)
printf '%s\n' "$*" >>"$GH_STUB_LOG"
view_default='{"labels":[],"title":"feat: x"}'
case "$1" in
  list-issues)
    [ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
    printf '%s\n' "${GH_STUB_ISSUES:-[]}" ;;
  list-comments)
    [ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
    printf '%s\n' "${GH_STUB_COMMENTS:-[]}" ;;
  get-issue)
    # refuse_large_issue reads labels before list-issues/list-pulls; tier lookup reads after (#2434).
    case "$prev" in
      list-issues*|list-pulls*|list-comments*)
        [ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
        [ "${GH_STUB_VIEW_FAIL:-}" != 1 ] || exit 1
        printf '%s\n' "${GH_STUB_VIEW:-$view_default}" ;;
      *)
        printf '%s\n' "${GH_STUB_VIEW:-$view_default}" ;;
    esac ;;
  list-pulls|list-check-runs|search-issues)
    [ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
    printf '[]\n' ;;
  get-pull)
    [ "${GH_STUB_FAIL:-}" != 1 ] || exit 1
    printf '{}\n' ;;
esac
EOS
chmod +x "$ghbin/gh-rest"
ready_issue='[{"number":5,"body":"## Acceptance\n- [ ] x","labels":[{"name":"ready-for-agent"},{"name":"P2"}]}]'
}

# What a shard inherits from the sections that run before it in worker-startup.test.sh:
# a clean repo with its fleet config, the later tool stubs, and the launch state.
setup_shard_fixtures() {
  clean="$tmp/clean"
  make_repo "$clean" "$tmp/clean.git"
  printf '{"hosts":[],"repos":["%s"]}\n' "$clean" >"$tmp/fleet.json"
  printf '#!/bin/sh\necho v9.9.9\n' >"$bin/node"
  printf '#!/bin/sh\nexit 0\n' >"$bin/asdf"
  printf '#!/bin/sh\nexit 0\n' >"$bin/claude"
  printf '#!/bin/sh\nexit 1\n' >"$bin/curl"
  chmod +x "$bin/node" "$bin/asdf" "$bin/claude" "$bin/curl"
  setup_orca_fixtures
  launch_state="$tmp/ws-launch-state"
  mkdir -p "$launch_state/launches"
  export WORKER_STARTUP_STATE="$launch_state"
  setup_helper_dir
  setup_route_fixtures
}
