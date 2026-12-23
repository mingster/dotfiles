#!/usr/bin/env bash
# #2878: a muggle starts in a plain scratch folder outside any repo. worker-startup.sh registers the folder with Orca,
# writes the folder's own hook entry (so guard-bash.py also sees Glob, Grep and every other tool), and sends a brief
# that names no code: no Finish block, no pstack preamble, only the role file. A scratch folder inside a repo, a
# missing folder, a start without --worktree-path and a start on another host are refused. Two muggles on one issue
# start side by side (the Audit's pair, one Walk per platform), and a brief with a large pasted diff is still refused.
# Home and state files stay under $tmp.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=tests/lib/asdf-pin.sh
. "$here/tests/lib/asdf-pin.sh"
tmp=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1 (got '$2', want '$3')"; fail=1; fi; }

real_python=$(python3 -c "import sys; print(sys.executable)")
mkdir -p "$tmp/bin"
printf '#!/bin/sh\nexec %s "$@"\n' "$real_python" >"$tmp/bin/python3"
chmod +x "$tmp/bin/python3"
# shellcheck source=lib/worker-startup-stubs.sh
STUBS_ONLY=1 . "$here/tests/lib/worker-startup-stubs.sh"
write_gh_stub "$tmp/bin"
export PATH="$tmp/bin:$PATH"
mkdir -p "$tmp/home/.claude/agents" "$tmp/home/.claude/hooks" "$tmp/state" "$tmp/scratch"
export HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" WORKER_STARTUP_STATE="$tmp/state/worker-startup" \
  FLEET_WATCH_CONFIG="$tmp/no-watch.json" FLEET_PLACEMENT_CONFIG="$tmp/no-placement.json" FLEET_PULL_CONFIG="$tmp/cfg.json" \
  TEAM_AUDIT_DISPATCHES="$tmp/dispatches.tsv" WORKER_PLACEMENT_RECENT_FILE="$tmp/recent.tsv" \
  AGENT_STATE_DIR="$tmp/agent-state" USAGE_GATE_PRESETS="$here/../.orca/presets.json"
guard="$here/../templates/agent-team/.claude/hooks/guard-bash.py"
cp "$here/../templates/agent-team/.claude/agents/muggle.md" "$HOME/.claude/agents/muggle.md"
ln -s "$guard" "$HOME/.claude/hooks/guard-bash.py"

cat >"$tmp/orca" <<'EOS'
#!/usr/bin/env bash
line=() prev=''
for a in "$@"; do
  if [ "$prev" = --spec ]; then printf '%s\n' "$a" >"$SENT_BRIEF"; a='<brief>'; fi
  line+=("$a"); prev=$a
done
printf '%s\n' "${line[*]}" >>"$ORCA_LOG"
case "$*" in
  "orchestration worker-list"*)
    [ -z "${LIVE_MUGGLE:-}" ] || { printf '{"ok":true,"result":{"workers":[{"dispatchId":"ctx_first","taskId":"task_first","state":"ready","liveness":"live","terminalState":"active","workspace":"folder_1::%s"}]}}' "$LIVE_MUGGLE"; exit 0; }
    printf '{"result":{"workers":[]}}'; exit 0 ;;
  "orchestration task-list"*)
    [ -z "${LIVE_MUGGLE:-}" ] || { printf '{"ok":true,"result":{"tasks":[{"id":"task_first","status":"dispatched","task_title":"#1|muggle","spec":"Walk the booking screen."}]}}'; exit 0; }
    printf '{"ok":true,"result":{"tasks":[]}}'; exit 0 ;;
  "repo add"*) printf '{"ok":true,"result":{"repo":{"id":"folder_1","kind":"folder"}}}'; exit "${REPO_ADD_RC:-0}" ;;
  "worktree list"*) printf '{"result":{"worktrees":[]}}'; exit 0 ;;
  "orchestration worker-start"*)
    printf '{"result":{"dispatchId":"ctx_m","terminal":{"handle":"term_m"}}}'; exit 0 ;;
esac
exit 0
EOS
chmod +x "$tmp/orca"
printf 'import sys\nsys.exit(0)\n' >"$tmp/gate.py"
printf '{"hosts":["remote-host"],"repos":["%s"],"host_caps":{"remote-host":4}}' "$tmp/repo" >"$tmp/cfg.json"
git init -q -b main "$tmp/origin"
git -C "$tmp/origin" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git clone -q "$tmp/origin" "$tmp/repo"
mkdir -p "$tmp/repo/inside"

cat >"$tmp/brief.md" <<'EOF'
Persona: 陳阿姨, 58, runs a breakfast shop, iPhone, Traditional Chinese only.
Build sha: abc1234. Device: iPhone 16 simulator, signed out.

Jobs:
1. Book a table for two on Friday evening.
2. Change the booking to Saturday.
EOF

start() { # [worker-startup args...]: a muggle start; leaves $tmp/orca.log, $tmp/out.log and $tmp/sent.md
  : >"$tmp/orca.log"
  rm -f "$tmp/sent.md"
  ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" SENT_BRIEF="$tmp/sent.md" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/worker-startup.sh" --run run_x --spec "$tmp/brief.md" --title '#1|muggle' \
    --model opus --from term_x "$@" >"$tmp/out.log" 2>&1
}
started() { grep -c '^orchestration worker-start' "$tmp/orca.log" || true; }
refused() { # <label> <words the refusal must carry>
  check "$1 does not start a worker" "$(started)" 0
  check "$1 says why" "$(grep -c -- "$2" "$tmp/out.log")" 1
}

start --agent claude --worktree-path "$tmp/scratch"
check "a muggle start in a scratch folder exits 0 ($(tail -3 "$tmp/out.log" | tr '\n' ' '))" "$?" 0
check "the worker starts in the scratch folder" "$(grep -c "^orchestration worker-start .*--worktree path:$tmp/scratch" "$tmp/orca.log")" 1
check "Orca gets the folder as a folder workspace first" \
  "$(grep -n -E '^(repo add --path .*/scratch --kind folder|orchestration worker-start)' "$tmp/orca.log" | cut -d: -f2 | cut -d' ' -f1 | tr '\n' ' ')" "repo orchestration "
check "no git worktree is made" "$(grep -c '^worktree create' "$tmp/orca.log")" 0
check "the brief is stamped for the hook" "$(head -1 "$tmp/sent.md")" "Worker role: muggle"
check "the brief names the role file" "$(grep -c "$HOME/.claude/agents/muggle.md" "$tmp/sent.md")" 1
check "the brief keeps the jobs" "$(grep -c 'Book a table for two on Friday evening' "$tmp/sent.md")" 1
check "the brief names no code, PR or pstack file" \
  "$(grep -c -i -E '## Finish|poteto-mode|ORCA-ADAPTER|pull request|gh pr|pr-review|self-review|Refs ' "$tmp/sent.md")" 0

settings="$tmp/scratch/.claude/settings.json"
check "the scratch folder gets a hook entry for every tool" "$(jq -r '.hooks.PreToolUse[0].matcher' "$settings" 2>/dev/null)" "*"
hook_cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$settings" 2>/dev/null)
ask() { # <tool> <tool_input json> -> deny|allow, from the scratch folder's own hook command with no brief at all
  local out
  out=$(printf '{"tool_name":"%s","tool_input":%s,"cwd":"%s"}' "$1" "$2" "$tmp/scratch" | bash -c "$hook_cmd" 2>/dev/null)
  if grep -q '"permissionDecision": "deny"' <<<"$out"; then echo deny; else echo allow; fi
}
check "that hook entry denies a read of repo source" "$(ask Read "{\"file_path\":\"$here/worker-startup.sh\"}")" deny
check "that hook entry denies a search of the repo" "$(ask Grep "{\"pattern\":\"x\",\"path\":\"$here\"}")" deny
check "that hook entry denies git" "$(ask Bash '{"command":"git log -1"}')" deny
check "that hook entry denies gh, curl and ssh" \
  "$(ask Bash '{"command":"gh pr list"}') $(ask Bash '{"command":"curl https://example.com"}') $(ask Bash '{"command":"ssh host ls"}')" "deny deny deny"
check "that hook entry allows a file in the scratch folder" "$(ask Write "{\"file_path\":\"$tmp/scratch/report.md\"}")" allow
check "that hook entry allows a device tap" "$(ask Bash '{"command":"orca emulator tap 0.5 0.5 --json"}')" allow

start --agent claude --worktree-path "$tmp/scratch"
check "a second start in the same folder still works" "$(started)" 1

# The Audit runs two muggles on one issue, a Walk one per platform: a live '#1|muggle' must not refuse the next one.
mkdir -p "$tmp/scratch2"
LIVE_MUGGLE="$tmp/scratch" start --agent claude --worktree-path "$tmp/scratch2"
check "a second muggle on the same issue starts beside a live one ($(tail -2 "$tmp/out.log" | tr '\n' ' '))" "$(started)" 1
check "it starts in its own folder" "$(grep -c "^orchestration worker-start .*--worktree path:$tmp/scratch2" "$tmp/orca.log")" 1
ln -s "$tmp/scratch2" "$tmp/link"
start --agent claude --worktree-path "$tmp/link"
check "a linked scratch path is started by its real path" "$(grep -c "^orchestration worker-start .*--worktree path:$tmp/scratch2" "$tmp/orca.log")" 1

WORKER_STARTUP_AGY_WAIT=0 start --agent antigravity --worktree-path "$tmp/scratch"
check "another agent still starts" "$(started)" 1
check "another agent is warned as not held by the hook" "$(grep -c 'not held by the read hook' "$tmp/out.log")" 1

start --agent claude --worktree-path "$tmp/repo/inside"
refused "a scratch folder inside a git repo" 'inside a git repo'
check "nothing is written into the repo" "$([ -e "$tmp/repo/inside/.claude" ] && echo written || echo clean)" clean
start --agent claude --worktree-path "$tmp/nowhere"
refused "a missing scratch folder" 'does not exist'
start --agent claude --name n --repo "path:$tmp/repo"
refused "a muggle start without --worktree-path" 'scratch folder'
start --agent claude --worktree-path "$tmp/scratch" --on remote-host
refused "a muggle start on another host" 'this host only'
rm "$HOME/.claude/agents/muggle.md"
start --agent claude --worktree-path "$tmp/scratch"
refused "a host without the muggle role file" 'agent-team.sh machine'
cp "$here/../templates/agent-team/.claude/agents/muggle.md" "$HOME/.claude/agents/muggle.md"
printf 'Walk the booking screen.\nSee https://github.com/acme/shop/pull/12 for what changed.\n' >"$tmp/leaky.md"
cp "$tmp/brief.md" "$tmp/blind.md"
cp "$tmp/leaky.md" "$tmp/brief.md"
start --agent claude --worktree-path "$tmp/scratch"
refused "a brief that links a PR" 'not blind'
# Enough matching lines to fill the pipe: the old `grep | head -5` died on the closed pipe and let the brief through.
awk 'BEGIN { print "Walk the booking screen."; for (i = 1; i <= 20000; i++) printf "@@ -%d,7 +%d,7 @@ function line\n", i, i }' >"$tmp/brief.md"
start --agent claude --worktree-path "$tmp/scratch"
refused "a brief with a large pasted diff" 'not blind'
cp "$tmp/blind.md" "$tmp/brief.md"
REPO_ADD_RC=1 start --agent claude --worktree-path "$tmp/scratch"
refused "a folder Orca will not take" 'Orca did not take'

exit "$fail"
