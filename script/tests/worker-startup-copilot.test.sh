#!/usr/bin/env bash
# #2237: --agent copilot starts a reviewer or verifier, and a builder role on copilot is refused.
# Home and state files stay under $tmp.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=tests/lib/asdf-pin.sh
. "$here/tests/lib/asdf-pin.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1 (got '$2', want '$3')"; fail=1; fi; }

# The real python3 may be a shim that needs the real HOME, so pin it behind a wrapper first.
real_python=$(python3 -c "import sys; print(sys.executable)")
mkdir -p "$tmp/bin"
printf '#!/bin/sh\nexec %s "$@"\n' "$real_python" >"$tmp/bin/python3"
chmod +x "$tmp/bin/python3"
export PATH="$tmp/bin:$PATH"
mkdir -p "$tmp/home" "$tmp/state"
export HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" WORKER_STARTUP_STATE="$tmp/state/worker-startup" \
  FLEET_WATCH_CONFIG="$tmp/no-watch.json" FLEET_PLACEMENT_CONFIG="$tmp/no-placement.json" FLEET_PULL_CONFIG="$tmp/cfg.json" \
  TEAM_AUDIT_DISPATCHES="$tmp/dispatches.tsv" WORKER_PLACEMENT_RECENT_FILE="$tmp/recent.tsv" \
  AGENT_STATE_DIR="$tmp/agent-state"

cat >"$tmp/orca" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$ORCA_LOG"
case "$*" in
  "orchestration worker-list"*) printf '{"result":{"workers":[]}}'; exit 0 ;;
  "orchestration task-list"*) printf '{"ok":true,"result":{"tasks":[]}}'; exit 0 ;; # #1839: an unreadable list refuses the start
  "worktree create"*) printf '{"result":{"worktree":{"path":"%s"}}}' "$WT_PATH"; exit 0 ;;
  "worktree list"*) printf '{"result":{"worktrees":[{"path":"%s","isMainWorktree":true}]}}' "$WT_PATH"; exit 0 ;;
  "terminal create"*--git-only*) printf '{"result":{"terminal":{"handle":"term_git"}}}'; exit 0 ;;
  "terminal create"*) printf '{"result":{"terminal":{"handle":"term_stub"}}}'; exit 0 ;;
  # Real shapes from a paired remote host (#1262): the terminal is an interactive shell that never exits, so
  # `wait --for exit` times out, and the command's own result line shows in the read tail.
  "terminal wait"*term_git*) printf '{"id":"x","ok":false,"error":{"code":"timeout","message":"timeout"}}'; exit 1 ;;
  "terminal wait"*) printf '{"result":{"wait":{"satisfied":true,"status":"exited","exitCode":0}}}'; exit 0 ;;
  "terminal read"*) printf '{"ok":true,"result":{"terminal":{"handle":"term_git","status":"running","tail":["","❯  cd /p && bash worktree-setup.sh --git-only; echo GIT_ONLY_RC=$?","GIT_ONLY_RC=%s","","❯ "]}}}' "${GIT_ONLY_RC:-0}"; exit 0 ;;
  "terminal close"*) printf '{"result":{}}'; exit 0 ;;
  "orchestration worker-start"*) printf '{"result":{"dispatchId":"ctx_w","terminal":{"handle":"term_w"}}}'; exit 0 ;;
esac
exit 0
EOS
chmod +x "$tmp/orca"
printf 'import sys\nsys.exit(0)\n' >"$tmp/gate.py"
printf '{"hosts":["remote-host"],"repos":["%s"],"host_caps":{"remote-host":4}}' "$tmp/wt" >"$tmp/cfg.json"

# A real worktree whose origin is local, so the local git-only step runs for real.
git init -q -b main "$tmp/origin"
git -C "$tmp/origin" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git clone -q "$tmp/origin" "$tmp/wt"

run_start() { # <title> <agent> <model>
  printf 'Refs #1\n\n## Acceptance\n- done\n\n## Out of scope\n- none\n\n## Verify\n`bash script/checks-local.sh`\n' >"$tmp/brief.md"
  : >"$tmp/orca.log"
  ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" WT_PATH="$tmp/wt" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/worker-startup.sh" --run run_x --spec "$tmp/brief.md" --title "$1" \
    --agent "$2" --model "$3" --from term_x --name n --repo path:"$tmp/wt" >"$tmp/out.log" 2>&1
}
run_start '#1|fullstack-dev' copilot gpt-6-luna && started=started || started=refused
check "a builder start on copilot is refused" "$started" refused
check "the refusal names the rule" "$(grep -c 'never a builder' "$tmp/out.log")" 1
check "a refused builder start makes no worker" "$(grep -c '^orchestration worker-start' "$tmp/orca.log")" 0
run_start '#7|qa-sdet' copilot gpt-6-luna && started=started || { cat "$tmp/out.log"; started=refused; }
check "a verifier start on copilot goes through" "$started" started
check "the worker is started on copilot with the picked model" "$(tr '\n' ' ' <"$tmp/orca.log" | grep -c 'orchestration worker-start .*--agent copilot --model gpt-6-luna')" 1
bash "$here/start-remote-worker.sh" --on remote-host --agent copilot --model gpt-6-luna --task-title '#1|fullstack-dev' >"$tmp/rw.out" 2>&1 && rw=started || rw=$?
check "a remote builder start on copilot is refused with exit 2" "$rw" 2
check "the remote refusal names the rule" "$(grep -c 'never a builder' "$tmp/rw.out")" 1
bash "$here/start-remote-worker.sh" --on remote-host --agent copilot --model gpt-6-luna --title '#1|fullstack-dev' >"$tmp/rw.out" 2>&1 && rw=started || rw=$?
check "--title is read like --task-title: a builder title is refused" "$rw" 2
run_rw() { ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" USAGE_GATE_CLI="$tmp/gate.py" bash "$here/start-remote-worker.sh" --on remote-host --agent copilot --model gpt-6-luna "$@" >"$tmp/rw.out" 2>&1; }
run_rw --title '#7|qa-sdet' || true
check "a verifier --title is not refused as a builder" "$(grep -c 'never a builder' "$tmp/rw.out")" 0
# Fail closed (#2237): copilot runs only under a qa-sdet or reviewer title. No role, another non builder role, no title,
# or any second title naming a builder is refused.
run_start 'no role here' copilot gpt-6-luna && started=started || started=refused
check "a copilot start whose title names no role is refused" "$started" refused
run_start '#3|architect-pm' copilot gpt-6-luna && started=started || started=refused
check "a copilot start for a non verifier role is refused" "$started" refused
check "the non verifier refusal names the rule" "$(grep -c 'reviewer and verifier' "$tmp/out.log")" 1
run_rw && rw=started || rw=$?
check "a remote copilot start with no title is refused with exit 2" "$rw" 2
run_rw --title '#7|qa-sdet' --task-title '#1|fullstack-dev' && rw=started || rw=$?
check "a remote copilot start refuses when any title names a builder" "$rw" 2
run_rw --task-title '#1|fullstack-dev' --title '#7|qa-sdet' && rw=started || rw=$?
check "the title order does not matter" "$rw" 2
# start-remote-worker reads the role with the shared role_from_title, so it agrees with worker-startup.sh.
run_rw --task-title '#1|fullstack-dev|qa-sdet' && rw=started || rw=$?
check "a title whose role is a builder is refused even when it ends in qa-sdet" "$rw" 2
run_rw --task-title 'junk|qa-sdet' && rw=started || rw=$?
check "a title with no parseable role is refused" "$rw" 2
run_rw --task-title 'qa-sdet - verify PR 9' || true
check "the old '<role> - <job>' title for qa-sdet is not refused" "$(grep -c 'refused' "$tmp/rw.out")" 0
exit "$fail"
