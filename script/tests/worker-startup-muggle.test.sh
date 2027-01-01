#!/usr/bin/env bash
# #2878: a muggle starts in a plain scratch folder outside any repo. worker-startup.sh registers the folder with Orca,
# writes the folder's own hook entry (so guard-bash.py also sees Glob, Grep and every other tool), and sends a brief
# that names no code: no Finish block, no pstack preamble, only the role file. A scratch folder inside a repo, a
# missing folder and a start without --worktree-path are refused. With --on the same checks and the hook entry run on that
# host over ssh, here a stub with its own home (#2953). Two muggles on one issue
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
mkdir -p "$tmp/home/.claude/agents" "$tmp/home/.claude/hooks" "$tmp/state"
walks_root="$tmp/home/.cache/agent-team/walks"
slot_scratch="$walks_root/slot-scratch"
slot_scratch2="$walks_root/slot-scratch2"
mkdir -p "$slot_scratch"
git init -q -b main "$tmp/dotfiles-origin"
git -C "$tmp/dotfiles-origin" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git clone -q "$tmp/dotfiles-origin" "$tmp/home/dotfiles"
export DOTFILES_DIR="$tmp/home/dotfiles"
export HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" WORKER_STARTUP_STATE="$tmp/state/worker-startup" \
  FLEET_WATCH_CONFIG="$tmp/no-watch.json" FLEET_PLACEMENT_CONFIG="$tmp/no-placement.json" FLEET_PULL_CONFIG="$tmp/cfg.json" \
  TEAM_AUDIT_DISPATCHES="$tmp/dispatches.tsv" WORKER_PLACEMENT_RECENT_FILE="$tmp/recent.tsv" \
  AGENT_STATE_DIR="$tmp/agent-state" USAGE_GATE_PRESETS="$here/../.orca/presets.json"
unset AGENT_SCRATCH_ROOT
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
  "repo hide"*)
    printf '%s' "${REPO_HIDE_JSON:-{\"ok\":true,\"result\":{\"repo\":{\"id\":\"folder_1\",\"hiddenAt\":\"2027-01-01T00:00:00Z\"}}}}"
    exit "${REPO_HIDE_RC:-0}" ;;
  "terminal create"*disk_preflight_probe*) printf '{"ok":true,"result":{"terminal":{"handle":"term_disk"}}}'; exit 0 ;;
  "terminal read"*term_disk*) printf '{"ok":true,"result":{"terminal":{"handle":"term_disk","status":"running","tail":["DISK_PREFLIGHT_RC=0"]}}}'; exit 0 ;;
  "terminal close"*term_disk*) printf '{"ok":true,"result":{}}'; exit 0 ;;
  "terminal create"*) printf '{"result":{"terminal":{"handle":"term_pre"}}}'; exit 0 ;;
  "terminal wait"*) printf '{"result":{"wait":{"satisfied":true,"status":"exited","exitCode":0}}}'; exit 0 ;;
  "worktree list"*) printf '{"result":{"worktrees":[]}}'; exit 0 ;;
  "orchestration worker-start"*)
    printf '{"result":{"dispatchId":"ctx_m","terminal":{"handle":"term_m"}}}'; exit 0 ;;
esac
exit 0
EOS
chmod +x "$tmp/orca"
# The other host: the same disk, but its own home and PATH. SSH_MODE breaks it in one way per case.
remote_home="$tmp/remote-home"
remote_walks_root="$remote_home/.cache/agent-team/walks"
remote_slot_far="$remote_walks_root/slot-far"
mkdir -p "$remote_home/.claude/agents" "$remote_home/.claude/hooks" "$tmp/remote-bin" "$remote_slot_far"
cp "$HOME/.claude/agents/muggle.md" "$remote_home/.claude/agents/muggle.md"
ln -s "$guard" "$remote_home/.claude/hooks/guard-bash.py"
printf '#!/bin/sh\necho "git: broken" >&2\nexit 1\n' >"$tmp/remote-bin/git"
chmod +x "$tmp/remote-bin/git"
cat >"$tmp/bin/ssh" <<EOS
#!/usr/bin/env bash
printf 'ssh %s\n' "\$*" >>"\$ORCA_LOG"
case "\${SSH_MODE:-}" in
  down) echo 'ssh: connect to host: timed out' >&2; exit 255 ;;
  mute) cat >/dev/null; exit 0 ;;
  no-git) PATH="$tmp/remote-bin:\$PATH" ;;
esac
while [ "\$1" != -- ]; do shift; done
shift 2
echo 'a login banner'
HOME="$remote_home" exec "\$@"
EOS
chmod +x "$tmp/bin/ssh"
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
  local has_model=0 a
  local -a default_model=()
  for a in "$@"; do [ "$a" != --model ] || has_model=1; done
  [ "$has_model" = 1 ] || default_model=(--model opus)
  : >"$tmp/orca.log"
  rm -f "$tmp/sent.md"
  ORCA_CLI_COMMAND="$tmp/orca" ORCA_LOG="$tmp/orca.log" SENT_BRIEF="$tmp/sent.md" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/worker-startup.sh" --run run_x --spec "$tmp/brief.md" --title '#1|muggle' \
    ${default_model[@]+"${default_model[@]}"} --from term_x "$@" >"$tmp/out.log" 2>&1
}
started() { grep -c '^orchestration worker-start' "$tmp/orca.log" || true; }
refused() { # <label> <words the refusal must carry>
  check "$1 does not start a worker" "$(started)" 0
  check "$1 says why" "$(grep -c -- "$2" "$tmp/out.log")" 1
}

start --agent claude --worktree-path "$slot_scratch"
check "a muggle start in a scratch folder exits 0 ($(tail -3 "$tmp/out.log" | tr '\n' ' '))" "$?" 0
check "the worker starts in the scratch folder" "$(grep -c "^orchestration worker-start .*--worktree path:$slot_scratch" "$tmp/orca.log")" 1
check "a Claude muggle passes --effort medium from presets" \
  "$(grep -c '^orchestration worker-start .*--agent claude --model opus --effort medium ' "$tmp/orca.log")" 1
check "Orca gets the folder as a folder workspace first" \
  "$(grep -n -E '^(repo add --path .*/slot-scratch --kind folder|orchestration worker-start)' "$tmp/orca.log" | cut -d: -f2 | cut -d' ' -f1 | tr '\n' ' ')" "repo orchestration "
check "3506: local muggle start hides the folder workspace right after repo add" \
  "$(grep -o -E '^(repo add|repo hide|orchestration worker-start)' "$tmp/orca.log" | tr '\n' ',')" "repo add,repo hide,orchestration worker-start,"
check "3506: local repo hide targets path:<scratch> with --json" \
  "$(grep -cxF "repo hide --repo path:$slot_scratch --json" "$tmp/orca.log")" 1
check "3506: successful repo hide emits no warning" \
  "$(grep -c 'could not hide muggle folder workspace' "$tmp/out.log" || true)" 0
check "no git worktree is made" "$(grep -c '^worktree create' "$tmp/orca.log")" 0
check "the brief is stamped for the hook" "$(head -1 "$tmp/sent.md")" "Worker role: muggle"
check "the brief names the role file" "$(grep -c "$HOME/.claude/agents/muggle.md" "$tmp/sent.md")" 1
check "the brief keeps the jobs" "$(grep -c 'Book a table for two on Friday evening' "$tmp/sent.md")" 1
check "the brief names no code, PR or pstack file" \
  "$(grep -c -i -E '## Finish|poteto-mode|ORCA-ADAPTER|pull request|gh pr|pr-review|self-review|Refs ' "$tmp/sent.md")" 0

settings="$slot_scratch/.claude/settings.json"
check "the scratch folder gets a hook entry for every tool" "$(jq -r '.hooks.PreToolUse[0].matcher' "$settings" 2>/dev/null)" "*"
hook_cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$settings" 2>/dev/null)
ask() { # <tool> <tool_input json> [folder] -> deny|allow, from the scratch folder's own hook command with no brief at all
  local out
  out=$(printf '{"tool_name":"%s","tool_input":%s,"cwd":"%s"}' "$1" "$2" "${3:-$slot_scratch}" | bash -c "$hook_cmd" 2>/dev/null)
  if grep -q '"permissionDecision": "deny"' <<<"$out"; then echo deny; else echo allow; fi
}
check "that hook entry denies a read of repo source" "$(ask Read "{\"file_path\":\"$here/worker-startup.sh\"}")" deny
check "that hook entry denies a search of the repo" "$(ask Grep "{\"pattern\":\"x\",\"path\":\"$here\"}")" deny
check "that hook entry denies git" "$(ask Bash '{"command":"git log -1"}')" deny
check "that hook entry denies gh, curl and ssh" \
  "$(ask Bash '{"command":"gh pr list"}') $(ask Bash '{"command":"curl https://example.com"}') $(ask Bash '{"command":"ssh host ls"}')" "deny deny deny"
check "that hook entry allows a file in the scratch folder" "$(ask Write "{\"file_path\":\"$slot_scratch/report.md\"}")" allow
check "that hook entry allows a device tap" "$(ask Bash '{"command":"orca emulator tap 0.5 0.5 --json"}')" allow

start --agent claude --worktree-path "$slot_scratch"
check "a second start in the same folder still works" "$(started)" 1
check "3506: already-hidden second start still runs repo hide cleanly" \
  "$(grep -cxF "repo hide --repo path:$slot_scratch --json" "$tmp/orca.log")" 1
check "3506: already-hidden second start emits no warning" \
  "$(grep -c 'could not hide muggle folder workspace' "$tmp/out.log" || true)" 0

REPO_HIDE_RC=1 REPO_HIDE_JSON='{"ok":false,"error":{"code":"unknown_command","message":"unknown command"}}' \
  start --agent claude --worktree-path "$slot_scratch"
check "3506: failing repo hide does not block muggle start" "$?" 0
check "3506: failing repo hide still starts the worker" "$(started)" 1
check "3506: failing repo hide logs warning to stderr" \
  "$(grep -c "worker-startup: WARNING: could not hide muggle folder workspace $slot_scratch (orca repo hide exit 1)" "$tmp/out.log")" 1

# The Audit runs two muggles on one issue, a Walk one per platform: a live '#1|muggle' must not refuse the next one.
mkdir -p "$slot_scratch2"
LIVE_MUGGLE="$slot_scratch" start --agent claude --worktree-path "$slot_scratch2"
check "a second muggle on the same issue starts beside a live one ($(tail -2 "$tmp/out.log" | tr '\n' ' '))" "$(started)" 1
check "it starts in its own folder" "$(grep -c "^orchestration worker-start .*--worktree path:$slot_scratch2" "$tmp/orca.log")" 1
ln -s "$slot_scratch2" "$tmp/link"
start --agent claude --worktree-path "$tmp/link"
check "a linked scratch path is started by its real path" "$(grep -c "^orchestration worker-start .*--worktree path:$slot_scratch2" "$tmp/orca.log")" 1

WORKER_STARTUP_AGY_WAIT=0 start --agent antigravity --model gemini-4-neon-high --worktree-path "$slot_scratch"
check "an allowed antigravity muggle starts" "$(started)" 1
check "an antigravity muggle passes no --effort flag" "$(grep -c -- '--effort' "$tmp/orca.log")" 0
check "another agent is warned as not held by the hook" "$(grep -c 'not held by the read hook' "$tmp/out.log")" 1

# Effort is read from roles.muggle.chain in .orca/presets.json, not hardcoded (#3149).
jq '.roles.muggle.chain |= map(if .provider == "claude" then .effort = "low" else . end)' \
  "$here/../.orca/presets.json" >"$tmp/presets-low.json"
USAGE_GATE_PRESETS="$tmp/presets-low.json" start --agent claude --model opus --worktree-path "$slot_scratch"
check "Claude muggle reads effort dynamically from roles.muggle.chain" \
  "$(grep -c '^orchestration worker-start .*--agent claude --model opus --effort low ' "$tmp/orca.log")" 1

# Negative path: any (agent, model) outside roles.muggle.chain is refused with a clear non-zero exit (#3149).
for bad_pair in "claude:sonnet" "claude:haiku" "grok:grok-4.7" "antigravity:gemini-3.8-flash" "antigravity:opus"; do
  bad_a=${bad_pair%%:*}
  bad_m=${bad_pair#*:}
  bad_ec=0
  start --agent "$bad_a" --model "$bad_m" --worktree-path "$slot_scratch" || bad_ec=$?
  check "disallowed muggle $bad_pair exits non-zero" "$([ "$bad_ec" -ne 0 ] && echo nonzero || echo 0)" nonzero
  refused "disallowed muggle $bad_pair" 'does not allow'
  check "disallowed muggle $bad_pair names roles.muggle.chain" "$(grep -c 'roles.muggle.chain' "$tmp/out.log")" 1
done

# Disallowed remote muggle fails before any ssh call.
bad_remote_ec=0
start --agent claude --model sonnet --worktree-path "$remote_slot_far" --on remote-host || bad_remote_ec=$?
check "disallowed remote muggle exits non-zero" "$([ "$bad_remote_ec" -ne 0 ] && echo nonzero || echo 0)" nonzero
refused "disallowed remote muggle" 'does not allow'
check "disallowed remote muggle never reaches ssh" "$(grep -c '^ssh' "$tmp/orca.log")" 0

# Antigravity muggle falling back on an agy-unavailable host uses Claude Opus medium from presets, never Sonnet.
AGY_UNAVAILABLE_STATE="$tmp/agy-unavail.json" python3 "$here/agy-signin.py" mark "$(hostname -s)" >/dev/null
AGY_UNAVAILABLE_STATE="$tmp/agy-unavail.json" start --agent antigravity --model gemini-4-neon-high --worktree-path "$slot_scratch"
check "agy-unavailable muggle falls back to Claude Opus medium" \
  "$(grep -c '^orchestration worker-start .*--agent claude --model opus --effort medium ' "$tmp/orca.log")" 1

start --agent claude --worktree-path "$tmp/repo/inside"
refused "a scratch folder inside a git repo" 'inside a git repo'
check "nothing is written into the repo" "$([ -e "$tmp/repo/inside/.claude" ] && echo written || echo clean)" clean
start --agent claude --worktree-path "$tmp/nowhere"
refused "a missing scratch folder" 'does not exist'
start --agent claude --name n --repo "path:$tmp/repo"
refused "a muggle start without --worktree-path" 'scratch folder'

# --on: the folder, the role file and the hook are the other host's (#2953).
ln -s "$remote_slot_far" "$tmp/far-link"
start --agent claude --worktree-path "$tmp/far-link" --on remote-host
check "a muggle start on another host exits 0 ($(tail -3 "$tmp/out.log" | tr '\n' ' '))" "$?" 0
check "it starts there in the folder's real path" \
  "$(grep -c "^orchestration worker-start .*--on remote-host --worktree path:$remote_slot_far " "$tmp/orca.log")" 1
check "start-remote-worker.sh forwards --effort medium for a remote Claude muggle" \
  "$(grep -c "^orchestration worker-start .*--agent claude --model opus --effort medium --on remote-host --worktree path:$remote_slot_far " "$tmp/orca.log")" 1
check "that host's Orca gets the folder" "$(grep -c "^repo add --path $remote_slot_far --kind folder --environment remote-host" "$tmp/orca.log")" 1
check "3506: remote muggle start hides the folder workspace with --environment" \
  "$(grep -cxF "repo hide --repo path:$remote_slot_far --environment remote-host --json" "$tmp/orca.log")" 1
check "3506: remote order is ssh, repo add, repo hide, worker-start" \
  "$(grep -o -E '^(ssh|repo add|repo hide|orchestration worker-start)' "$tmp/orca.log" | tr '\n' ',')" "ssh,ssh,repo add,repo hide,orchestration worker-start,"
check "ssh, then the folder, then the start" \
  "$(grep -o -E '^(ssh|repo add|orchestration worker-start)' "$tmp/orca.log" | tr '\n' ',')" "ssh,ssh,repo add,orchestration worker-start,"
check "ssh never asks and names the host" "$(grep -c '^ssh -o BatchMode=yes .* -- remote-host bash -s$' "$tmp/orca.log")" 2
check "the remote brief names that host's role file" "$(grep -c "$remote_home/.claude/agents/muggle.md" "$tmp/sent.md")" 1
hook_cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$remote_slot_far/.claude/settings.json" 2>/dev/null)
check "the remote hook entry covers every tool" "$(jq -r '.hooks.PreToolUse[0].matcher' "$remote_slot_far/.claude/settings.json")" "*"
check "the remote hook entry is that host's guard on that folder" "$hook_cmd" \
  "MUGGLE_SCRATCH='$remote_slot_far' python3 '$remote_home/.claude/hooks/guard-bash.py'"
check "the remote hook entry denies source, git and ssh, and allows the folder" \
  "$(ask Read "{\"file_path\":\"$here/worker-startup.sh\"}" "$remote_slot_far") $(ask Bash '{"command":"git log -1"}' "$remote_slot_far") $(ask Bash '{"command":"ssh host ls"}' "$remote_slot_far") $(ask Write "{\"file_path\":\"$remote_slot_far/report.md\"}" "$remote_slot_far")" \
  "deny deny deny allow"

# macOS bash 3.2 splits a Chinese character when it quotes it under a UTF-8 locale, so the entry is run, not only read.
for where in "" remote-host; do
  if [ -n "$where" ]; then
    odd="$remote_walks_root/slot-it's far 店"
  else
    odd="$walks_root/slot-it's far 店"
  fi
  mkdir -p "$odd"
  rm -rf "$odd/.claude"
  LC_ALL=en_US.UTF-8 start --agent claude --worktree-path "$odd" ${where:+--on "$where"}
  check "a folder with a quote, a space and Chinese in its name starts (${where:-this host})" "$(started)" 1
  hook_cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$odd/.claude/settings.json" 2>/dev/null)
  check "its hook entry allows that folder and denies the repo (${where:-this host})" \
    "$(ask Write "{\"file_path\":\"$odd/report.md\"}" "$odd") $(ask Read "{\"file_path\":\"$here/worker-startup.sh\"}" "$odd")" "allow deny"
done

start --agent claude --worktree-path "$tmp/repo/inside" --on remote-host
refused "a remote scratch folder inside a git repo" 'inside a git repo'
check "nothing is written into the remote repo" "$([ -e "$tmp/repo/inside/.claude" ] && echo written || echo clean)" clean
start --agent claude --worktree-path "$tmp/nowhere" --on remote-host
refused "a missing remote scratch folder" 'does not exist'
start --agent claude --worktree-path far --on remote-host
refused "a relative remote scratch folder" 'must be absolute'
check "a relative folder never reaches ssh" "$(grep -c '^ssh' "$tmp/orca.log")" 0
SSH_MODE=down start --agent claude --worktree-path "$remote_slot_far" --on remote-host
refused "a host ssh cannot reach" 'check failed on remote-host'
SSH_MODE=mute start --agent claude --worktree-path "$remote_slot_far" --on remote-host
refused "a host that answers nothing" 'no clear answer'
SSH_MODE=no-git start --agent claude --worktree-path "$remote_slot_far" --on remote-host
refused "a host whose git does not run" 'git could not tell'
REPO_ADD_RC=1 start --agent claude --worktree-path "$remote_slot_far" --on remote-host
refused "a remote folder Orca will not take" 'Orca did not take'
rm "$remote_home/.claude/hooks/guard-bash.py"
start --agent claude --worktree-path "$remote_slot_far" --on remote-host
refused "a remote host without the guard" 'agent-team.sh machine'
printf 'import sys\nsys.exit(0)\n' >"$remote_home/.claude/hooks/guard-bash.py"
start --agent claude --worktree-path "$remote_slot_far" --on remote-host
refused "a remote host whose guard is too old for a muggle" 'does not hold a muggle'
ln -sf "$guard" "$remote_home/.claude/hooks/guard-bash.py"
rm "$remote_home/.claude/agents/muggle.md"
start --agent claude --worktree-path "$remote_slot_far" --on remote-host
refused "a remote host without the muggle role file" 'agent-team.sh machine'
hook_cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$settings")

rm "$HOME/.claude/agents/muggle.md"
start --agent claude --worktree-path "$slot_scratch"
refused "a host without the muggle role file" 'agent-team.sh machine'
cp "$here/../templates/agent-team/.claude/agents/muggle.md" "$HOME/.claude/agents/muggle.md"
printf 'Walk the booking screen.\nSee https://github.com/acme/shop/pull/12 for what changed.\n' >"$tmp/leaky.md"
cp "$tmp/brief.md" "$tmp/blind.md"
cp "$tmp/leaky.md" "$tmp/brief.md"
start --agent claude --worktree-path "$slot_scratch"
refused "a brief that links a PR" 'not blind'
# Enough matching lines to fill the pipe: the old `grep | head -5` died on the closed pipe and let the brief through.
awk 'BEGIN { print "Walk the booking screen."; for (i = 1; i <= 20000; i++) printf "@@ -%d,7 +%d,7 @@ function line\n", i, i }' >"$tmp/brief.md"
start --agent claude --worktree-path "$slot_scratch"
refused "a brief with a large pasted diff" 'not blind'
cp "$tmp/blind.md" "$tmp/brief.md"
REPO_ADD_RC=1 start --agent claude --worktree-path "$slot_scratch"
refused "a folder Orca will not take" 'Orca did not take'
check "3506: failed repo add does not call repo hide" \
  "$(grep -c '^repo hide' "$tmp/orca.log" || true)" 0

# #3154: pre-walk slot clean, brief.md inside walk folder, pre-staged shared-screenshots, and fail-closed stray refusal.
slot1="$walks_root/slot-1"
slot2="$walks_root/slot-2"
mkdir -p "$slot1/2026-12-20-99/screenshots" "$slot2"
echo 'old loose report' >"$slot1/report.md"
echo 'old loose brief' >"$slot1/brief.md"
echo 'old walk report' >"$slot1/2026-12-20-99/report.md"

start --agent claude --worktree-path "$slot1" --walk-id 2026-12-28-3154
check "start in dirty slot-1 exits 0 ($(tail -3 "$tmp/out.log" | tr '\n' ' '))" "$?" 0
check "old loose report.md removed from slot-1" "$([ -e "$slot1/report.md" ] && echo present || echo gone)" gone
check "old loose brief.md removed from slot-1" "$([ -e "$slot1/brief.md" ] && echo present || echo gone)" gone
check "earlier walk folder moved out of slot-1" "$([ -e "$slot1/2026-12-20-99" ] && echo present || echo gone)" gone
check "earlier walk folder archived under walks/archive" "$([ -f "$walks_root/archive/2026-12-20-99/report.md" ] && echo archived || echo missing)" archived
check "old loose report.md archived under walks/archive" \
  "$(find "$walks_root/archive" -path '*/slot-1-prewalk-*/report.md' 2>/dev/null | wc -l | tr -d ' ')" 1
check "brief.md written inside new walk folder" "$([ -f "$slot1/2026-12-28-3154/brief.md" ] && echo written || echo missing)" written
check "new walk brief.md holds the jobs" "$(grep -c 'Book a table for two on Friday evening' "$slot1/2026-12-28-3154/brief.md")" 1
check "screenshots dir created inside new walk folder" "$([ -d "$slot1/2026-12-28-3154/screenshots" ] && echo ok || echo missing)" ok
check "only .claude and new walk folder remain in slot-1" \
  "$(ls -A "$slot1" | sort | tr '\n' ',')" ".claude,2026-12-28-3154,"

# Pre-staged Muggle #2 shared-screenshots folder is preserved when walk-id matches,
# including across a retry after a failed first start (e.g. orca repo add failure after brief.md was written).
mkdir -p "$slot2/2026-12-28-3154/shared-screenshots" "$slot2/2026-12-19-88"
echo 'png-data' >"$slot2/2026-12-28-3154/shared-screenshots/01-home.png"
echo 'old-m2' >"$slot2/2026-12-19-88/report.md"
REPO_ADD_RC=1 start --agent claude --worktree-path "$slot2" --walk-id 2026-12-28-3154
refused "failed first start in pre-staged slot-2" 'Orca did not take'
check "brief.md was written before repo add failed" "$([ -f "$slot2/2026-12-28-3154/brief.md" ] && echo written || echo missing)" written
start --agent claude --worktree-path "$slot2" --walk-id 2026-12-28-3154
check "retried start in pre-staged slot-2 exits 0" "$?" 0
check "pre-staged shared-screenshots preserved across retry" "$([ -f "$slot2/2026-12-28-3154/shared-screenshots/01-home.png" ] && echo kept || echo gone)" kept
check "brief.md written alongside shared-screenshots" "$([ -f "$slot2/2026-12-28-3154/brief.md" ] && echo written || echo missing)" written
check "earlier slot-2 walk archived" "$([ -f "$walks_root/archive/2026-12-19-88/report.md" ] && echo archived || echo missing)" archived
check "retried shared-screenshots were not archived" "$([ -e "$walks_root/archive/2026-12-28-3154" ] && echo archived || echo clean)" clean

# Once a walk writes report.md, a subsequent start with the same walk-id archives the completed walk cleanly.
echo 'done' >"$slot2/2026-12-28-3154/report.md"
start --agent claude --worktree-path "$slot2" --walk-id 2026-12-28-3154
check "completed walk with same walk-id is archived on next start" "$([ -f "$walks_root/archive/2026-12-28-3154/report.md" ] && echo archived || echo missing)" archived
check "fresh walk folder after completed walk has no stale report.md" "$([ -e "$slot2/2026-12-28-3154/report.md" ] && echo present || echo gone)" gone

# Negative path: unrecognized stray file in slot refuses start.
echo 'stray' >"$slot1/stray.txt"
start --agent claude --worktree-path "$slot1" --walk-id 2026-12-28-stray
refused "slot with stray file" 'stray file in muggle slot'
check "stray.txt left untouched on refusal" "$([ -f "$slot1/stray.txt" ] && echo kept || echo gone)" kept
rm -f "$slot1/stray.txt"

# Negative path: stray symlink in slot refuses start.
ln -s "$tmp/brief.md" "$slot1/leak-link"
start --agent claude --worktree-path "$slot1" --walk-id 2026-12-28-sym
refused "slot with stray symlink" 'stray symlink in muggle slot'
rm -f "$slot1/leak-link"

# Negative path: unmovable file (read-only slot holding old report.md) refuses start.
if [ "$(id -u)" -ne 0 ]; then
  ro_slot="$walks_root/slot-ro"
  mkdir -p "$ro_slot"
  echo 'stuck report' >"$ro_slot/report.md"
  chmod 555 "$ro_slot"
  start --agent claude --worktree-path "$ro_slot" --walk-id 2026-12-28-ro
  chmod 755 "$ro_slot"
  refused "slot with unmovable report.md" 'cannot archive earlier file'
  check "unmovable report.md still present after refusal" "$([ -f "$ro_slot/report.md" ] && echo kept || echo gone)" kept
fi

# Negative path: invalid --walk-id is refused.
start --agent claude --worktree-path "$slot1" --walk-id '../bad'
refused "traversal --walk-id" 'invalid --walk-id'

# Remote slot: old report.md is archived on remote host and stray file is refused.
cp "$here/../templates/agent-team/.claude/agents/muggle.md" "$remote_home/.claude/agents/muggle.md"
remote_slot="$remote_home/.cache/agent-team/walks/slot-1"
mkdir -p "$remote_slot"
echo 'remote old report' >"$remote_slot/report.md"
start --agent claude --worktree-path "$remote_slot" --walk-id 2026-12-28-rem --on remote-host
check "remote slot with old report.md cleans and starts" "$(started)" 1
check "remote old report.md removed from slot" "$([ -e "$remote_slot/report.md" ] && echo present || echo gone)" gone
check "remote brief.md written inside walk folder" "$([ -f "$remote_slot/2026-12-28-rem/brief.md" ] && echo written || echo missing)" written
check "remote old report.md archived on remote host" \
  "$(find "$remote_home/.cache/agent-team/walks/archive" -path '*/slot-1-prewalk-*/report.md' 2>/dev/null | wc -l | tr -d ' ')" 1
echo 'stray' >"$remote_slot/stray.txt"
start --agent claude --worktree-path "$remote_slot" --walk-id 2026-12-28-rem2 --on remote-host
refused "remote slot with stray file" 'stray file in muggle slot'
rm -f "$remote_slot/stray.txt"

# #3154 Fix round item 1: non-slot folders are refused before any mkdir or mv (local and remote).
mkdir -p "$tmp/work/repoA/.git" "$tmp/work/repoB/src"
echo 'keep-b' >"$tmp/work/repoB/src/f.txt"
start --agent claude --worktree-path "$tmp/work" --walk-id 2026-12-28-nonslot
refused "arbitrary work folder outside walks/" 'not a walk slot'
check "work/repoA/.git stays in place" "$([ -d "$tmp/work/repoA/.git" ] && echo kept || echo gone)" kept
check "work/repoB/src/f.txt stays in place" "$([ -f "$tmp/work/repoB/src/f.txt" ] && echo kept || echo gone)" kept
check "work/.claude is not created" "$([ -e "$tmp/work/.claude" ] && echo created || echo clean)" clean
check "walks/archive holds neither repoA nor repoB" \
  "$([ ! -e "$walks_root/archive/repoA" ] && [ ! -e "$walks_root/archive/repoB" ] && echo clean || echo moved)" clean

mkdir -p "$walks_root/archive/archived-keep"
echo 'keep-arch' >"$walks_root/archive/archived-keep/report.md"
start --agent claude --worktree-path "$walks_root/archive" --walk-id 2026-12-28-arch
refused "walks/archive itself as slot" 'not a walk slot'
check "walks/archive/.claude is not created" "$([ -e "$walks_root/archive/.claude" ] && echo created || echo clean)" clean
check "walks/archive/archived-keep stays untouched" "$([ -f "$walks_root/archive/archived-keep/report.md" ] && echo kept || echo gone)" kept

mkdir -p "$walks_root/notes/sub-notes"
echo 'keep-notes' >"$walks_root/notes/sub-notes/f.txt"
start --agent claude --worktree-path "$walks_root/notes" --walk-id 2026-12-28-notes
refused "walks/notes non-slot folder" 'not a walk slot'
check "walks/notes/sub-notes stays in place" "$([ -f "$walks_root/notes/sub-notes/f.txt" ] && echo kept || echo gone)" kept
check "walks/notes/.claude is not created" "$([ -e "$walks_root/notes/.claude" ] && echo created || echo clean)" clean
check "walks/archive does not receive sub-notes" "$([ -e "$walks_root/archive/sub-notes" ] && echo moved || echo clean)" clean

mkdir -p "$tmp/elsewhere/walks/slot-1/sub-else"
echo 'keep-else' >"$tmp/elsewhere/walks/slot-1/sub-else/f.txt"
start --agent claude --worktree-path "$tmp/elsewhere/walks/slot-1" --walk-id 2026-12-28-else
refused "slot-1 under wrong walks root" 'not a walk slot'
check "elsewhere/walks/slot-1/sub-else stays in place" "$([ -f "$tmp/elsewhere/walks/slot-1/sub-else/f.txt" ] && echo kept || echo gone)" kept
check "elsewhere/walks/slot-1/.claude is not created" "$([ -e "$tmp/elsewhere/walks/slot-1/.claude" ] && echo created || echo clean)" clean
check "elsewhere/walks/archive is not created" "$([ -e "$tmp/elsewhere/walks/archive" ] && echo created || echo clean)" clean
check "walks/archive does not receive sub-else" "$([ -e "$walks_root/archive/sub-else" ] && echo moved || echo clean)" clean

mkdir -p "$tmp/remote-work/repoR/src"
echo 'keep-remote' >"$tmp/remote-work/repoR/src/f.txt"
start --agent claude --worktree-path "$tmp/remote-work" --walk-id 2026-12-28-rem-nonslot --on remote-host
refused "remote folder outside remote walks/" 'not a walk slot'
check "remote-work/repoR/src/f.txt stays in place" "$([ -f "$tmp/remote-work/repoR/src/f.txt" ] && echo kept || echo gone)" kept
check "remote-work/.claude is not created" "$([ -e "$tmp/remote-work/.claude" ] && echo created || echo clean)" clean
check "remote walks/archive does not receive repoR" "$([ -e "$remote_walks_root/archive/repoR" ] && echo moved || echo clean)" clean

# #3154 Fix round item 3: plain .DS_Store is removed without blocking start or spoiling staged screenshots; symlinked .DS_Store is still refused.
slot_ds1="$walks_root/slot-ds1"
mkdir -p "$slot_ds1"
printf 'finder' >"$slot_ds1/.DS_Store"
start --agent claude --worktree-path "$slot_ds1" --walk-id 2026-12-28-dsa
check "slot holding only .DS_Store starts cleanly ($(tail -3 "$tmp/out.log" | tr '\n' ' '))" "$(started)" 1
check "plain .DS_Store at slot top is removed" "$([ -e "$slot_ds1/.DS_Store" ] && echo present || echo gone)" gone

slot_ds2="$walks_root/slot-ds2"
mkdir -p "$slot_ds2/2026-12-28-dsb/shared-screenshots" "$slot_ds2/2026-12-28-dsb/screenshots"
echo 'png-01' >"$slot_ds2/2026-12-28-dsb/shared-screenshots/01.png"
printf 'finder' >"$slot_ds2/2026-12-28-dsb/.DS_Store"
printf 'finder' >"$slot_ds2/2026-12-28-dsb/screenshots/.DS_Store"
start --agent claude --worktree-path "$slot_ds2" --walk-id 2026-12-28-dsb
check "staged walk with .DS_Store files starts cleanly ($(tail -3 "$tmp/out.log" | tr '\n' ' '))" "$(started)" 1
check "staged shared-screenshots/01.png survives .DS_Store cleanup" \
  "$([ -f "$slot_ds2/2026-12-28-dsb/shared-screenshots/01.png" ] && echo kept || echo gone)" kept
check "plain .DS_Store inside walk folder is removed" "$([ -e "$slot_ds2/2026-12-28-dsb/.DS_Store" ] && echo present || echo gone)" gone
check "plain .DS_Store inside screenshots/ is removed" "$([ -e "$slot_ds2/2026-12-28-dsb/screenshots/.DS_Store" ] && echo present || echo gone)" gone
check "archive has no folder for staged walk id 2026-12-28-dsb" \
  "$(find "$walks_root/archive" -maxdepth 1 -name '2026-12-28-dsb*' 2>/dev/null | wc -l | tr -d ' ')" 0

slot_ds3="$walks_root/slot-ds3"
mkdir -p "$slot_ds3"
ln -s "$tmp/brief.md" "$slot_ds3/.DS_Store"
start --agent claude --worktree-path "$slot_ds3" --walk-id 2026-12-28-dsc
refused "slot with symlinked .DS_Store" 'stray symlink in muggle slot'
check "symlinked .DS_Store is left untouched on refusal" "$([ -L "$slot_ds3/.DS_Store" ] && echo kept || echo gone)" kept
check "symlinked .DS_Store target is untouched" "$([ -f "$tmp/brief.md" ] && echo kept || echo gone)" kept

# #3220: muggle role and walk skills default to locale-matched first-time <country> shop owner, not hardcoded Taiwan.
muggle_tpl="$here/../templates/agent-team/.claude/agents/muggle.md"
walk_skill="$here/../.agents/skills/ux-ui-walk/SKILL.md"
audit_skill="$here/../templates/agent-team/.agents/skills/muggle-audit/SKILL.md"
check "muggle.md defines first-time <country> shop owner default" \
  "$(grep -cF 'first-time `<country>` shop owner' "$muggle_tpl")" 1
check "muggle.md requires reading only the locale under test" \
  "$(grep -cF 'reads only the locale under test' "$muggle_tpl")" 1
for mapping in \
  '`tw` -> Taiwan / Traditional Chinese' \
  '`en` -> United States / English' \
  '`jp` -> Japan / Japanese' \
  '`id` -> Indonesia / Indonesian' \
  '`vi` -> Vietnam / Vietnamese' \
  '`th` -> Thailand / Thai'; do
  check "muggle.md maps $mapping" "$(grep -cF -- "$mapping" "$muggle_tpl")" 1
done
check "muggle.md removes hardcoded first-time Taiwan shop owner" \
  "$(grep -cF 'first-time Taiwan shop owner' "$muggle_tpl")" 0
check "muggle.md removes hardcoded Traditional Chinese only" \
  "$(grep -cF 'Traditional Chinese only' "$muggle_tpl")" 0
check "muggle.md does not assume Taiwan for non-tw locales when persona is omitted" \
  "$(grep -cF 'instead of assuming Taiwan for non-`tw` locales' "$muggle_tpl")" 1
check "ux-ui-walk removes hardcoded Taiwan shop owner" \
  "$(grep -cF 'Taiwan shop owner' "$walk_skill")" 0
check "ux-ui-walk uses first-time <country> shop owner wording" \
  "$(grep -cF 'first-time `<country>` shop owner' "$walk_skill")" 3
check "muggle-audit uses first-time <country> shop owner fallback" \
  "$(grep -cF 'first-time `<country>` shop owner' "$audit_skill")" 2
check "muggle-audit has no hardcoded Taiwan shop owner" \
  "$(grep -cF 'Taiwan shop owner' "$audit_skill")" 0

# Negative path: a persona-less non-tw brief starts cleanly and falls back via muggle.md without injecting Taiwan.
cat >"$tmp/brief.md" <<'EOF'
Locale: jp.
Build sha: abc1234. Device: iPhone 16 simulator, signed out.

Jobs:
1. Book a table for two on Friday evening.
EOF
slot_locale="$walks_root/slot-locale"
mkdir -p "$slot_locale"
start --agent claude --worktree-path "$slot_locale" --walk-id 2026-12-29-jp
check "persona-less non-tw brief starts cleanly ($(tail -3 "$tmp/out.log" | tr '\n' ' '))" "$(started)" 1
check "persona-less non-tw brief points to muggle.md" "$(grep -c "$HOME/.claude/agents/muggle.md" "$tmp/sent.md")" 1
check "persona-less non-tw brief does not inject Taiwan" "$(grep -ci 'Taiwan' "$tmp/sent.md")" 0

# #3334: muggle claims a ready-for-agent issue via issue_state.py, and leaves an already in-progress issue alone.
muggle_gh="$tmp/muggle-gh"
mkdir -p "$muggle_gh"
muggle_gh_log="$tmp/muggle-gh.log"
muggle_labels="$tmp/muggle-labels.txt"
cat >"$muggle_gh/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$MUGGLE_GH_LOG"
if [ "${1:-} ${2:-}" = "issue edit" ] && [ -f "$MUGGLE_LABELS" ]; then
  shift 2
  add_csv='' rm_csv=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --add-label) add_csv=$2; shift 2 ;;
      --remove-label) rm_csv=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  python3 - "$MUGGLE_LABELS" "$add_csv" "$rm_csv" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
cur = [l for l in p.read_text(encoding='utf-8').splitlines() if l]
for lbl in [x for x in sys.argv[3].split(',') if x]:
    if lbl in cur:
        cur.remove(lbl)
for lbl in [x for x in sys.argv[2].split(',') if x]:
    if lbl not in cur:
        cur.append(lbl)
p.write_text('\n'.join(cur) + ('\n' if cur else ''), encoding='utf-8')
PY
fi
exit 0
EOS
chmod +x "$muggle_gh/gh"
cat >"$muggle_gh/gh-rest" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  get-issue)
    jq -Rsc 'split("\n") | map(select(length > 0) | {name: .}) | {number: 1, state: "OPEN", labels: ., title: ""}' "$MUGGLE_LABELS" ;;
  *) printf '[]\n' ;;
esac
EOS
chmod +x "$muggle_gh/gh-rest"
slot_claim="$walks_root/slot-claim"
mkdir -p "$slot_claim"
muggle_claim_repo="$tmp/muggle-claim-repo"
git clone -q "$tmp/origin" "$muggle_claim_repo"
git -C "$muggle_claim_repo" remote set-url origin git@github.com:acme/app.git
git -C "$muggle_claim_repo" config url."$tmp/origin".insteadOf git@github.com:acme/app.git
printf 'ready-for-agent\nrole:muggle\nP2\n' >"$muggle_labels"
: >"$muggle_gh_log"
PATH="$muggle_gh:$PATH" GH_REST_CLI="$muggle_gh/gh-rest" MUGGLE_GH_LOG="$muggle_gh_log" MUGGLE_LABELS="$muggle_labels" \
  start --agent claude --worktree-path "$slot_claim" --repo "path:$muggle_claim_repo" --walk-id 2026-12-30-claim
check "3334: muggle start on ready-for-agent issue exits 0 ($(tail -3 "$tmp/out.log" | tr '\n' ' '))" "$(started)" 1
check "3334: muggle start on ready-for-agent issue claims status:進行中" \
  "$(grep -cxF 'issue edit 1 --repo acme/app --add-label status:進行中 --remove-label ready-for-agent' "$muggle_gh_log")" 1
check "3334: muggle start leaves only status:進行中 state" \
  "$(sort "$muggle_labels" | tr '\n' ',')" "P2,role:muggle,status:進行中,"
: >"$muggle_gh_log"
PATH="$muggle_gh:$PATH" GH_REST_CLI="$muggle_gh/gh-rest" MUGGLE_GH_LOG="$muggle_gh_log" MUGGLE_LABELS="$muggle_labels" \
  start --agent claude --worktree-path "$slot_claim" --repo "path:$muggle_claim_repo" --walk-id 2026-12-30-claim2
check "3334: second muggle start on in-progress issue makes no label call" \
  "$(grep -c '^issue edit' "$muggle_gh_log" || true)" 0

exit "$fail"
