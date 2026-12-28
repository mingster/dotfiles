#!/usr/bin/env bash
# Tests for worker-startup.sh: pinned Claude settings and interactive Claude prompts.
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
export FLEET_WATCH_LOG_PATH
# A claude start pins Claude settings (#2818): never the live Claude config of the shell running these tests.
export CLAUDE_CONFIG_DIR="$tmp/claude-config-unused"
setup_shard_fixtures
setup_remote_fixtures
set -e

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
  rm -f "$tmp/cc-reads" "$tmp/recent-2818.json" # each start is judged alone, not against the 5 small job budget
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
cc_retry_wt="$tmp/cc-retry-wt"
git -C "$clean" worktree add -q -b feat-cc-retry "$cc_retry_wt" main
printf '%s\n' "$cc_settings" >"$cc_dir/settings.json"
CC_SCREEN=$cc_modal cc_run "$run_path" --run run_cc_retry --task task_123 --retry-of disp_old \
  --worktree "path:$cc_retry_wt" --agent claude --from term_coord
[ "$cc_ec" = 11 ] && tail -1 "$tmp/cc.err" | grep -q '^claude-prompt: ' && ok \
  || bad "2818: a stall restart on a prompt exits 11 ($cc_ec) $(cat "$tmp/cc.err")"
jq -e "$cc_pinned and $cc_others" "$cc_dir/settings.json" >/dev/null && ok || bad "2818: a stall restart pins the settings"
grep -q 'orchestration worker-stop --dispatch ctx_rem' "$tmp/orca-cc.log" && ok || bad "2818: a stall restart on a prompt is stopped"

echo "worker-startup-claude-settings: $pass passed, $fail failed"
[ "$fail" = 0 ]
