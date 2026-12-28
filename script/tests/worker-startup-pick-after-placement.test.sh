#!/usr/bin/env bash
# Tests for worker-startup.sh single-point builder pick after placement (#2374).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
set -e

order_log="$tmp/order-2374.log"
pick_args_log="$tmp/pick-args-2374.log"
remote_args_log="$tmp/remote-args-2374.log"
recent_file="$tmp/recent-2374.json"

# Remote start stub records full argv and captures the final brief.
cat >"$helper_dir/start-remote-worker.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$remote_args_log"
prev=
for a in "\$@"; do
  if [ "\$prev" = --spec ]; then
    printf '%s\n' "\$a" >"$tmp/remote-brief-2374.txt"
  fi
  prev=\$a
done
printf '%s\n' '{"ok":true,"result":{"dispatchId":"ctx_rem2374","taskId":"task_rem2374","runId":"run_2374","state":"ready","terminal":"term_rem2374"}}'
EOS
chmod +x "$helper_dir/start-remote-worker.sh"
cp "$here/../agy-signin.py" "$helper_dir/agy-signin.py"
cp "$here/../check-issue-overlap.sh" "$helper_dir/check-issue-overlap.sh"

# Placement config where host-primary is over ceiling and host-overflow (remote) wins placement.
cat >"$tmp/load-2374.sh" <<EOS
#!/usr/bin/env bash
printf 'placement\n' >>"$order_log"
if [ "\${LOAD_2374_MODE:-spill}" = local ]; then
  printf 'host-primary cores=8 load=0.5 0.5 0.5\n'
  printf 'host-overflow cores=8 load=4.0 4.0 4.0\n'
else
  printf 'host-primary cores=8 load=15.0 15.0 15.0\n'
  printf 'host-overflow cores=8 load=0.5 0.5 0.5\n'
fi
EOS
chmod +x "$tmp/load-2374.sh"

cat >"$tmp/fleet-watch-2374.json" <<EOF
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-overflow": 4},
  "host_load_ceilings": {"host-primary": 12, "host-overflow": 12},
  "worker_placement": {
    "order": ["host-primary", "host-overflow"],
    "load_sensor": "$tmp/load-2374.sh",
    "recent_file": "$recent_file",
    "repos": {
      "host-overflow": {"$clean": "id:remote-clean-2374"}
    }
  }
}
EOF

# Stub pick (--json contract, #2534) that records call order and exact CLI args.
cat >"$tmp/pick-order-2374.py" <<EOS
#!/usr/bin/env python3
import os, sys
with open("$order_log", "a") as fh:
    fh.write("pick\n")
with open("$pick_args_log", "a") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")
mode = os.environ.get("PICK_2374_MODE", "antigravity")
if mode == "antigravity":
    print('{"selected": {"provider": "antigravity", "model": "gemini-3.8-flash-medium", "cli_args": ["--model", "gemini-3.8-flash-medium"]}}')
    raise SystemExit(0)
if mode == "claude":
    print('{"selected": {"provider": "claude", "model": "sonnet", "cli_args": ["--model", "sonnet", "--effort", "medium"]}}')
    raise SystemExit(0)
if mode == "queue":
    print("queue: all blocked", file=sys.stderr)
    print('{"selected": null}')
    raise SystemExit(3)
raise SystemExit(4)
EOS
chmod +x "$tmp/pick-order-2374.py"

spec_2374="$tmp/spec-2374.md"
cat >"$spec_2374" <<'EOS'
Refs acme/app#42

Role: fullstack-dev
Grill approved: owner "go" 2026-12-06

## Acceptance
- [ ] Do the task.

## Out of scope
Unrelated files.

## Allowed files
- src/example.sh

## Verify
Run bash script/checks-local.sh.
EOS

jq 'del(.pauses)' "$here/../usage-gate.config.json" >"$tmp/usage-gate-nopause.config.json"

run_2374() { # <title> [extra args...]
  : >"$order_log"
  : >"$pick_args_log"
  : >"$remote_args_log"
  : >"$tmp/orca-2374.log"
  rm -f "$recent_file" "$tmp/remote-brief-2374.txt"
  local title=$1; shift
  set +e
  env -u BASH_ENV \
    PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/orca-2374.log" \
    FLEET_WATCH_CONFIG="$tmp/fleet-watch-2374.json" \
    FLEET_PULL_CONFIG="${PULL_2374:-$tmp/fleet-pull-2374.json}" \
    WORKER_PLACEMENT_RECENT_FILE="$recent_file" \
    PYTHON="$PYTHON" USAGE_GATE_CLI="${GATE_2374:-$USAGE_GATE_CLI}" \
    USAGE_GATE_PICK="${PICK_2374:-$tmp/pick-order-2374.py}" \
    USAGE_GATE_PRESETS="$root/.orca/presets.json" \
    USAGE_GATE_CONFIG="${GATE_CFG_2374:-$tmp/usage-gate-nopause.config.json}" \
    USAGE_GATE_STATE="$tmp/ug-state-2374" \
    AGY_UNAVAILABLE_STATE="${AGY_STATE_2374:-$tmp/agy-2374.json}" \
    WORKER_STARTUP_STATE="$tmp/ws-state-2374" \
    WORKER_STARTUP_AGY_WAIT=0 WORKER_STARTUP_AGY_SETTLE=0 \
    LOAD_2374_MODE="${LOAD_2374_MODE:-spill}" \
    PICK_2374_MODE="${PICK_2374_MODE:-antigravity}" \
    FLEET_WATCH="${FW_ENV_2374:-1}" \
    bash --noprofile --norc "$helper_dir/worker-startup.sh" \
    --run run_2374 --spec "$spec_2374" --title "$title" \
    --from term_coord --name n2374 --repo "path:$clean" "$@" \
    >"$tmp/run-2374.out" 2>"$tmp/run-2374.err"
  ec_2374=$?
  set -e
}

printf '{"grok_hosts":["host-primary"],"repos":["%s"]}\n' "$clean" >"$tmp/fleet-pull-2374.json"

# 1. Auto-pick builder spills to host-overflow: pick runs EXACTLY ONCE, AFTER placement, with --host host-overflow and task-fit flags.
run_2374 "#42|fullstack-dev-small" --bounded --no-ui --avoid-family claude
[ "$ec_2374" = 0 ] && ok || bad "2374: auto-pick remote builder exits 0 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
[ "$(wc -l <"$pick_args_log" | tr -d ' ')" = 1 ] && ok || bad "2374: pick called exactly once ($(cat "$pick_args_log"))"
[ "$(tr '\n' ',' <"$order_log")" = "placement,pick," ] && ok || bad "2374: placement runs before pick ($(cat "$order_log"))"
grep -Fq -- '--host host-overflow' "$pick_args_log" && ok || bad "2374: pick gets placed host host-overflow ($(cat "$pick_args_log"))"
grep -Fq -- '--bounded' "$pick_args_log" && grep -Fq -- '--no-ui' "$pick_args_log" && grep -Fq -- '--avoid-family claude' "$pick_args_log" && grep -Fq -- '--auto' "$pick_args_log" \
  && ok || bad "2374: pick receives forwarded task-fit flags and --auto ($(cat "$pick_args_log"))"
grep -Fq -- '--agent antigravity --model gemini-3.8-flash-medium' "$remote_args_log" && grep -Fq -- '--on host-overflow' "$remote_args_log" \
  && ok || bad "2374: worker starts on host-overflow with picked agent/model ($(cat "$remote_args_log"))"
grep -Fq 'Builder: agent=antigravity model=gemini-3.8-flash-medium' "$tmp/remote-brief-2374.txt" \
  && ok || bad "2374: brief carries picked Builder line"

# 2. Local placement also calls pick exactly once, after placement, with --host host-primary.
LOAD_2374_MODE=local PICK_2374_MODE=claude run_2374 "#43|fullstack-dev" --sensitive --tier strong
[ "$ec_2374" = 0 ] && ok || bad "2374: local auto-pick exits 0 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
[ "$(wc -l <"$pick_args_log" | tr -d ' ')" = 1 ] && ok || bad "2374: local pick called once ($(cat "$pick_args_log"))"
[ "$(tr '\n' ',' <"$order_log")" = "placement,pick," ] && ok || bad "2374: local placement runs before pick ($(cat "$order_log"))"
grep -Fq -- '--host host-primary' "$pick_args_log" && grep -Fq -- '--sensitive' "$pick_args_log" && grep -Fq -- '--tier strong' "$pick_args_log" \
  && ok || bad "2374: local pick gets --host host-primary, --sensitive, --tier strong ($(cat "$pick_args_log"))"
grep -Fq -- '--agent claude --model sonnet' "$tmp/orca-2374.log" && ok || bad "2374: local worker starts with picked claude/sonnet ($(cat "$tmp/orca-2374.log"))"

# 3. Queue / no provider available exits 3 and unrecords the placement claim.
PICK_2374_MODE=queue run_2374 "#44|fullstack-dev-small" --bounded
[ "$ec_2374" = 3 ] && ok || bad "2374: queued auto-pick exits 3 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
[ ! -s "$remote_args_log" ] && ok || bad "2374: queued auto-pick must not start a worker"
[ "$(jq '.starts | length' "$recent_file" 2>/dev/null || echo 0)" = 0 ] && ok || bad "2374: queued auto-pick unrecords placement claim ($(cat "$recent_file" 2>/dev/null))"

# 4. Explicit --agent with --route-override makes ZERO pick calls and starts with the override agent.
run_2374 "#45|fullstack-dev" --agent cursor --model grok-4.7-high --route-override "owner override"
[ "$ec_2374" = 0 ] && ok || bad "2374: --route-override still exits 0 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
[ ! -s "$pick_args_log" ] && ok || bad "2374: --route-override makes zero pick calls ($(cat "$pick_args_log"))"

# 5. End-to-end with REAL usage-gate.py: size:S (--bounded) spills to host-overflow NOT in grok_hosts -> gets antigravity (or claude when agy blocked), NEVER grok!
cat >"$tmp/real-ug-wrapper.py" <<EOS
#!/usr/bin/env python3
import importlib.util, os, sys, time
with open("$order_log", "a") as fh:
    fh.write("pick\n")
with open("$pick_args_log", "a") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")
spec = importlib.util.spec_from_file_location("ug_real", "$here/../usage-gate.py")
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)
now = time.time()
fresh = lambda pct=10: {"pct": pct, "resets_at": now + 86400, "observed_at": now}
agy_mode = os.environ.get("REAL_AGY_MODE", "allowed")
def read_agy():
    if agy_mode == "blocked":
        return {"gemini-flash": fresh(99), "gemini-pro": fresh(99), "claude": fresh(99)}
    return {"gemini-flash": fresh(10), "gemini-pro": fresh(10), "claude": fresh(10)}
ug.READERS.update({"claude": lambda: fresh(int(os.environ.get("REAL_CLAUDE_PCT", "10"))), "antigravity": read_agy})
ug.live_workers = lambda provider, host=None: []
ug.antigravity_models = lambda: None
ug.refresh_reading = lambda provider: None
os.environ["USAGE_GATE_SSH"] = ""
host_state = os.path.join(ug.STATE, "hosts", "host-overflow")
os.makedirs(host_state, exist_ok=True)
with open(os.path.join(host_state, "claude-rate-limits.json"), "w") as fh:
    import json
    json.dump({"_written_at": int(now), "seven_day": {"used_percentage": int(os.environ.get("REAL_CLAUDE_PCT", "10")), "resets_at": now + 86400}}, fh)
raise SystemExit(ug.main(sys.argv[1:]))
EOS
chmod +x "$tmp/real-ug-wrapper.py"

# 5a. host-overflow not in grok_hosts, Antigravity allowed -> Antigravity Gemini-first (#3106), never Grok.
REAL_AGY_MODE=allowed PICK_2374="$tmp/real-ug-wrapper.py" run_2374 "#46|fullstack-dev-small" --bounded
[ "$ec_2374" = 0 ] && ok || bad "2374 e2e: size:S spill to non-grok host exits 0 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
[ "$(wc -l <"$pick_args_log" | tr -d ' ')" = 1 ] && ok || bad "2374 e2e: real usage-gate pick called once ($(cat "$pick_args_log"))"
[ "$(tr '\n' ',' <"$order_log")" = "placement,pick," ] && ok || bad "2374 e2e: placement ran before real pick ($(cat "$order_log"))"
grep -Fq -- '--agent antigravity --model gemini-helium-high' "$remote_args_log" && ! grep -Fq -- '--agent grok' "$remote_args_log" \
  && ok || bad "2374 e2e: spill to non-grok host gets antigravity gemini-helium-high, never grok ($(cat "$remote_args_log"))"

# 5b. host-overflow not in grok_hosts, Antigravity blocked -> Claude, never Grok.
REAL_AGY_MODE=blocked PICK_2374="$tmp/real-ug-wrapper.py" run_2374 "#47|fullstack-dev-small" --bounded
[ "$ec_2374" = 0 ] && ok || bad "2374 e2e: size:S spill with agy blocked exits 0 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
grep -Fq -- '--agent claude' "$remote_args_log" && ! grep -Fq -- '--agent grok' "$remote_args_log" \
  && ok || bad "2374 e2e: spill to non-grok host with agy blocked gets claude, never grok ($(cat "$remote_args_log"))"

# 5c. fleet-pull.json omits grok_hosts on remote spill -> picks Antigravity Gemini-first (#3106), never hits require_grok_host exit 1!
printf '{"hosts":["host-primary","host-overflow"],"repos":["%s"]}\n' "$clean" >"$tmp/fleet-pull-no-key.json"
PULL_2374="$tmp/fleet-pull-no-key.json" REAL_AGY_MODE=allowed PICK_2374="$tmp/real-ug-wrapper.py" run_2374 "#48|fullstack-dev-small" --bounded
[ "$ec_2374" = 0 ] && ok || bad "2374 e2e: missing grok_hosts key on remote spill exits 0 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
grep -Fq -- '--agent antigravity --model gemini-helium-high' "$remote_args_log" && ! grep -Fq -- '--agent grok' "$remote_args_log" \
  && ok || bad "2374 e2e: missing grok_hosts key falls back off grok ($(cat "$remote_args_log"))"

# 5e. #2509: broad fullstack-dev work now ends on Grok. On a remote host with no grok_hosts key, with Claude and Antigravity
# blocked, the start queues (exit 3) instead of picking Grok and dying in require_grok_host.
PULL_2374="$tmp/fleet-pull-no-key.json" REAL_CLAUDE_PCT=100 REAL_AGY_MODE=blocked PICK_2374="$tmp/real-ug-wrapper.py" run_2374 "#55|fullstack-dev"
[ "$ec_2374" = 3 ] && ok || bad "2509: broad start with claude and agy blocked on a host with no grok_hosts key queues (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
[ ! -s "$remote_args_log" ] && ok || bad "2509: the queued broad start must not start a worker ($(cat "$remote_args_log"))"
grep -Fq -- '--avoid-provider grok' "$pick_args_log" && ok || bad "2509: the broad pick excludes grok on a host with no grok_hosts key ($(cat "$pick_args_log"))"

# 5f. #2509: the same on a local start when grok_hosts lists only other machines: the gate blocks Grok for the placed
# host, so the start queues (exit 3) and never reaches require_grok_host.
printf '{"grok_hosts":["host-overflow"],"repos":["%s"]}\n' "$clean" >"$tmp/fleet-pull-grok-elsewhere.json"
LOAD_2374_MODE=local PULL_2374="$tmp/fleet-pull-grok-elsewhere.json" REAL_CLAUDE_PCT=100 REAL_AGY_MODE=blocked PICK_2374="$tmp/real-ug-wrapper.py" run_2374 "#56|fullstack-dev"
[ "$ec_2374" = 3 ] && ! grep -Fq 'no grok CLI' "$tmp/run-2374.err" && ok || bad "2509: a local broad start on a host outside grok_hosts queues (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
grep -Fq -- '--host host-primary' "$pick_args_log" && ok || bad "2509: the pick is told the local placed host ($(cat "$pick_args_log"))"

# 5d. Placed host marked agy-unavailable -> auto-pick excludes antigravity in the single pick call and picks claude directly.
rm -f "$tmp/agy-2374-marked.json"
FLEET_WATCH_CONFIG="$tmp/fleet-watch-2374.json" AGY_UNAVAILABLE_STATE="$tmp/agy-2374-marked.json" \
  "$python3_real" "$here/../agy-signin.py" mark host-overflow >/dev/null
AGY_STATE_2374="$tmp/agy-2374-marked.json" REAL_AGY_MODE=allowed PICK_2374="$tmp/real-ug-wrapper.py" run_2374 "#49|fullstack-dev"
[ "$ec_2374" = 0 ] && ok || bad "2374 e2e: agy-unavailable host auto-pick exits 0 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
[ "$(wc -l <"$pick_args_log" | tr -d ' ')" = 1 ] && ok || bad "2374 e2e: agy-unavailable host still makes one pick call"
grep -Fq -- '--avoid-provider antigravity' "$pick_args_log" && ok || bad "2374 e2e: pick received --avoid-provider antigravity ($(cat "$pick_args_log"))"
grep -Fq -- '--agent claude' "$remote_args_log" && ok || bad "2374 e2e: agy-unavailable host starts on claude ($(cat "$remote_args_log"))"

# 6a. Explicit grok start with explicit empty grok_hosts: [] is refused by placement (matching usage-gate.py, #2374 review fix).
printf '{"grok_hosts":[],"repos":["%s"]}\n' "$clean" >"$tmp/fleet-pull-empty-grok.json"
PULL_2374="$tmp/fleet-pull-empty-grok.json" LOAD_2374_MODE=local run_2374 "#50|fullstack-dev" --agent grok --model grok-4.7 --route-override "test explicit grok"
[ "$ec_2374" = 4 ] && grep -Fq 'grok_hosts' "$tmp/run-2374.err" \
  && ok || bad "2374: placement with explicit empty grok_hosts refuses grok (ec=$ec_2374) $(cat "$tmp/run-2374.err")"

# 6b. Local grok start bypassing placement (--on this host) with explicit empty grok_hosts: [] is also refused by require_grok_host.
PULL_2374="$tmp/fleet-pull-empty-grok.json" LOAD_2374_MODE=local run_2374 "#50|fullstack-dev" --agent grok --model grok-4.7 --on "$(hostname -s)" --route-override "test local grok"
[ "$ec_2374" -ne 0 ] && grep -Fq 'no grok CLI' "$tmp/run-2374.err" \
  && ok || bad "2374: local require_grok_host with explicit empty grok_hosts refuses grok (ec=$ec_2374) $(cat "$tmp/run-2374.err")"

# 7. Usage gate refusal on auto-picked grok prints provider=grok on stderr so fleet-watch avoids grok next pass.
cat >"$tmp/gate-deny-2374.py" <<'EOS'
#!/usr/bin/env python3
import sys
if len(sys.argv) > 1 and sys.argv[1] == "check":
    print('{"provider":"grok","verdict":"blocked","reason":"one live grok worker per host"}')
    raise SystemExit(3)
print('{"selected": {"provider": "grok", "model": "grok-4.7", "cli_args": ["-m", "grok-4.7"]}}')
raise SystemExit(0)
EOS
chmod +x "$tmp/gate-deny-2374.py"
GATE_2374="$tmp/gate-deny-2374.py" PICK_2374="$tmp/gate-deny-2374.py" LOAD_2374_MODE=local PYTHON="$python3_real" run_2374 "#51|fullstack-dev-small" --bounded
[ "$ec_2374" = 3 ] && grep -Fq 'refused by the usage gate (provider=grok)' "$tmp/run-2374.err" \
  && ok || bad "2374: usage gate refusal names provider=grok (ec=$ec_2374) $(cat "$tmp/run-2374.err")"

# 8. #2499 Fix round 1, tests 9 and 10: no host is signed in to agy, so an antigravity start swaps to claude before
# placement. The swap takes the pick's Claude model for the issue size instead of being refused for the sonnet it wrote.
cat >"$tmp/pick-size-2499.py" <<EOS
#!/usr/bin/env python3
import json, sys
def selected(flags):
    """A flag line as the usage-gate pick --json contract (#2534) prints it."""
    w = flags.split()
    get = lambda n: w[w.index(n) + 1] if n in w else ""
    p, m, e = get("--agent"), get("--model"), get("--effort")
    args = (["-m", m] if p == "grok" else ["--model", m]) + (["--effort", e] if e else [])
    return json.dumps({"selected": {"provider": p, "model": m, "cli_args": args}})
with open("$pick_args_log", "a") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")
tier = sys.argv[sys.argv.index("--tier") + 1] if "--tier" in sys.argv else ""
print(selected({"medium": "--agent claude --model opus --effort medium",
       "strong": "--agent claude --model fable --effort high"}.get(tier, "--agent claude --model sonnet --effort medium")))
EOS
chmod +x "$tmp/pick-size-2499.py"
mkdir -p "$tmp/gh-2499"
cat >"$tmp/gh-2499/gh" <<'EOS'
#!/usr/bin/env bash
case "$1 $2" in
  "pr list") printf '[]\n' | jq -r "${@: -1}" ;;
  "issue view") printf '{"labels":[{"name":"P2"},{"name":"%s"}]}\n' "${GH_SIZE_2499:-size:S}" | jq -r "${@: -1}" ;;
esac
EOS
chmod +x "$tmp/gh-2499/gh"
rm -f "$tmp/agy-2499-none.json"
for marked in host-primary host-overflow; do
  FLEET_WATCH_CONFIG="$tmp/fleet-watch-2374.json" AGY_UNAVAILABLE_STATE="$tmp/agy-2499-none.json" \
    "$python3_real" "$here/../agy-signin.py" mark "$marked" >/dev/null
done
saved_run_path=$run_path
run_path="$tmp/gh-2499:$run_path"
swap_2499() { # <size label> <title> [extra args...]
  GH_SIZE_2499=$1 AGY_STATE_2374="$tmp/agy-2499-none.json" PICK_2374="$tmp/pick-size-2499.py" \
    run_2374 "$2" --agent antigravity --model gemini-4-neon-medium "${@:3}"
}
swap_2499 size:M "#52|fullstack-dev"
[ "$ec_2374" = 0 ] && ok || bad "2499 test 9: a size:M start swapped off agy exits 0 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
grep -Fq 'no eligible host is signed in to agy' "$tmp/run-2374.err" && ok || bad "2499 test 9: placement reports no agy host ($(cat "$tmp/run-2374.err"))"
grep -Fq -- '--tier medium' "$pick_args_log" && ok || bad "2499 test 9: the pick is asked for the medium tier ($(cat "$pick_args_log"))"
grep -Fq -- '--agent claude --model opus' "$remote_args_log" && ok || bad "2499 test 9: the swapped size:M start runs claude opus ($(cat "$remote_args_log"))"
grep -Fq 'Builder: agent=claude model=opus' "$tmp/remote-brief-2374.txt" && ok || bad "2499 test 9: the brief names the opus builder"
grep -Fq -- '--agent claude --model opus --effort medium --on' "$remote_args_log" && ok || bad "effort 4: the swapped size:M start forwards the pick's effort ($(cat "$remote_args_log"))"
swap_2499 size:L "#53|fullstack-dev" --allow-large "strong routing"
[ "$ec_2374" = 0 ] && ok || bad "2499 test 10: a size:L start swapped off agy exits 0 (ec=$ec_2374) $(cat "$tmp/run-2374.err")"
grep -Fq -- '--agent claude --model fable' "$remote_args_log" && ok || bad "2499 test 10: the swapped size:L start runs claude fable ($(cat "$remote_args_log"))"
grep -Fq 'Builder: agent=claude model=fable' "$tmp/remote-brief-2374.txt" && ok || bad "2499 test 10: the brief names the fable builder"
swap_2499 size:S "#54|fullstack-dev"
[ "$ec_2374" = 0 ] && grep -Fq -- '--agent claude --model sonnet' "$remote_args_log" \
  && ok || bad "2499: a swapped start with no size model takes the pick's claude model (ec=$ec_2374) $(cat "$remote_args_log")"
run_path=$saved_run_path

# #2509: the pick's effort on a remote placement, for Claude only.
cat >"$tmp/pick-raw.py" <<'EOS'
#!/usr/bin/env python3
import json, os
def selected(flags):
    """A flag line as the usage-gate pick --json contract (#2534) prints it."""
    w = flags.split()
    get = lambda n: w[w.index(n) + 1] if n in w else ""
    p, m, e = get("--agent"), get("--model"), get("--effort")
    args = (["-m", m] if p == "grok" else ["--model", m]) + (["--effort", e] if e else [])
    return json.dumps({"selected": {"provider": p, "model": m, "cli_args": args}})
print(selected(os.environ["PICK_RAW_FLAGS"]))
EOS
chmod +x "$tmp/pick-raw.py"
printf '{"grok_hosts":["host-primary","host-overflow"],"repos":["%s"]}\n' "$clean" >"$tmp/fleet-pull-grok-both.json"
raw_remote() { # <label> <pick flags> <text the start line must hold> [extra args...]
  PICK_RAW_FLAGS=$2 PICK_2374="$tmp/pick-raw.py" PULL_2374="$tmp/fleet-pull-grok-both.json" run_2374 "#60|fullstack-dev" "${@:4}"
  [ "$ec_2374" = 0 ] && grep -Fq -- "$3" "$remote_args_log" && ok || bad "$1 (ec=$ec_2374) $(cat "$remote_args_log") $(cat "$tmp/run-2374.err")"
}
raw_remote "effort 2: a sensitive remote auto-pick forwards the effort" '--agent claude --model opus --effort high' '--agent claude --model opus --effort high --on' --sensitive
raw_remote "effort 6: remote antigravity cli_args with no effort start with none" '--agent antigravity --model gemini-4-neon-high' '--agent antigravity --model gemini-4-neon-high --on'
raw_remote "effort 7: remote grok's -m model pair reaches Orca as --model only" '--agent grok --model grok-4.7' '--agent grok --model grok-4.7 --on'

# #2642: remote Claude start forwards --host <placed host> to usage-gate.py check.
gate_check_log="$tmp/gate-check-2642.log"
cat >"$tmp/gate-check-2642.py" <<EOS
#!/usr/bin/env python3
import sys
with open("$gate_check_log", "a") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")
raise SystemExit(0)
EOS
chmod +x "$tmp/gate-check-2642.py"
: >"$gate_check_log"
GATE_2374="$tmp/gate-check-2642.py" PICK_2374_MODE=claude PYTHON="$python3_real" run_2374 "#61|fullstack-dev"
[ "$ec_2374" = 0 ] && grep -Fq -- 'check --provider claude --model sonnet --host host-overflow' "$gate_check_log" \
  && ok || bad "2642: remote claude check forwards --host host-overflow (ec=$ec_2374) $(cat "$gate_check_log") $(cat "$tmp/run-2374.err")"

echo "worker-startup-pick-after-placement: $pass passed, $fail failed"
[ "$fail" = 0 ]
