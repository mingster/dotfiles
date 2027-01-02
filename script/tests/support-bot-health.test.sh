#!/usr/bin/env bash
# Deterministic unit tests for script/support-bot-health.sh (#3071).
# Uses injectable stubs for launchctl, orca, security, gh and alert command: zero live network calls.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
script="$root/script/support-bot-health.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

secret="PLANTED_SECRET_VALUE_987654"
export SUPPORT_BOT_HEALTH_OS=Darwin
export SUPPORT_BOT_HEALTH_UID=501
export SUPPORT_BOT_HEALTH_HOST=test-host
export SUPPORT_BOT_HEALTH_NOW=1766800000
export SUPPORT_BOT_HEALTH_LAUNCHCTL="$tmp/bin/launchctl"
export SUPPORT_BOT_HEALTH_ORCA="$tmp/bin/orca"
export SUPPORT_BOT_HEALTH_SECURITY="$tmp/bin/security"
export SUPPORT_BOT_HEALTH_GH="$tmp/bin/gh"
export SUPPORT_BOT_HEALTH_ALERT_CMD="$tmp/bin/alert"
export FAKE_STATE="$tmp/fake"

mkdir -p "$tmp/bin" "$FAKE_STATE/plists" "$FAKE_STATE/logs" "$FAKE_STATE/soul" "$tmp/state"

cat > "$tmp/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_STATE/launchctl.log"
echo "token=PLANTED_SECRET_VALUE_987654" >&2
case "$1" in
  list)
    cat "$FAKE_STATE/launchctl.list"
    ;;
  print)
    key="${2##*/}"
    [ -f "$FAKE_STATE/launchctl.print.$key" ] || exit 113
    cat "$FAKE_STATE/launchctl.print.$key"
    ;;
  bootstrap)
    [ ! -f "$FAKE_STATE/bootstrap.fail" ] || exit 1
    plist="$3"
    label=$(basename "$plist" .plist)
    printf '123 0 %s\n' "$label" >> "$FAKE_STATE/launchctl.list"
    printf 'state = running\nruns = 1\nlast exit code = 0\nproperties = keepalive | runatload\n' > "$FAKE_STATE/launchctl.print.$label"
    echo "secret=$PLANTED_SECRET_VALUE_987654"
    exit 0
    ;;
  kickstart)
    [ ! -f "$FAKE_STATE/kickstart.stay_stopped" ] || exit 0
    target="${@: -1}"
    key="${target##*/}"
    if ! grep -q " $key$" "$FAKE_STATE/launchctl.list" 2>/dev/null; then
      printf '456 0 %s\n' "$key" >> "$FAKE_STATE/launchctl.list"
    fi
    printf 'state = running\nruns = 2\nlast exit code = 0\nproperties = keepalive | runatload\n' > "$FAKE_STATE/launchctl.print.$key"
    exit 0
    ;;
  *)
    exit 9
    ;;
esac
EOF

cat > "$tmp/bin/orca" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_STATE/orca.log"
case "$1 $2" in
  "terminal list")
    cat "$FAKE_STATE/orca.terminals.json"
    ;;
  "terminal create")
    # Orca goes down: the create fails and so does every later terminal list.
    if [ -f "$FAKE_STATE/orca.create.fail" ]; then
      rm -f "$FAKE_STATE/orca.terminals.json"
      exit 1
    fi
    title=""
    shift 2
    while [ $# -gt 0 ]; do
      if [ "$1" = "--title" ]; then
        title="$2"; shift 2
      else
        shift
      fi
    done
    python3 -c '
import json, sys
p, title = sys.argv[1], sys.argv[2]
d = json.load(open(p))
d["result"]["terminals"].append({"handle": "term_recreated", "title": title, "connected": True})
json.dump(d, open(p, "w"))
' "$FAKE_STATE/orca.terminals.json" "$title"
    echo '{"ok":true,"result":{"terminal":{"handle":"term_recreated"}}}'
    ;;
  *)
    exit 9
    ;;
esac
EOF

cat > "$tmp/bin/security" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_STATE/security.log"
# Fail loudly if any caller ever asks security to print secret material.
for arg in "$@"; do
  if [ "$arg" = "-w" ] || [ "$arg" = "-g" ]; then
    printf 'FORBIDDEN_FLAG %s\n' "$arg" >> "$FAKE_STATE/security.forbidden"
    exit 99
  fi
done
svc=""
while [ $# -gt 0 ]; do
  if [ "$1" = "-s" ]; then svc="$2"; shift 2; else shift; fi
done
if [ -f "$FAKE_STATE/keychain.$svc" ]; then
  echo "password: PLANTED_SECRET_VALUE_987654"
  exit 0
fi
echo "keychain error PLANTED_SECRET_VALUE_987654" >&2
exit 44
EOF

cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_STATE/gh.log"
case "$1 $2" in
  "issue list")
    cat "$FAKE_STATE/gh.issues.json"
    ;;
  "issue create")
    [ ! -f "$FAKE_STATE/gh.create.fail" ] || exit 1
    if [ -f "$FAKE_STATE/gh.create.bad_output" ]; then
      echo "created ok without URL"
      exit 0
    fi
    body=""
    shift 2
    while [ $# -gt 0 ]; do
      if [ "$1" = "--body" ]; then body="$2"; shift 2; else shift; fi
    done
    python3 -c '
import json, sys
p, body = sys.argv[1], sys.argv[2]
rows = json.load(open(p))
num = len(rows) + 1
rows.append({"number": num, "body": body})
json.dump(rows, open(p, "w"))
print(f"https://github.com/example/ops/issues/{num}")
' "$FAKE_STATE/gh.issues.json" "$body"
    ;;
  "issue close")
    [ ! -f "$FAKE_STATE/gh.close.fail" ] || exit 1
    num="$3"
    python3 -c '
import json, sys
p, num = sys.argv[1], int(sys.argv[2])
rows = [r for r in json.load(open(p)) if r["number"] != num]
json.dump(rows, open(p, "w"))
' "$FAKE_STATE/gh.issues.json" "$num"
    ;;
  *)
    exit 9
    ;;
esac
EOF

cat > "$tmp/bin/alert" <<'EOF'
#!/usr/bin/env bash
if [ -f "$FAKE_STATE/alert.fail" ]; then
  echo "alert failed PLANTED_SECRET_VALUE_987654" >&2
  exit 1
fi
cat >> "$FAKE_STATE/alerts.jsonl"
echo "bearer PLANTED_SECRET_VALUE_987654" >&2
exit 0
EOF

chmod +x "$tmp/bin/"*

reset_fake() {
  rm -rf "$FAKE_STATE"
  mkdir -p "$FAKE_STATE/plists" "$FAKE_STATE/logs" "$FAKE_STATE/soul"
  printf 'PID Status Label\n' > "$FAKE_STATE/launchctl.list"
  echo '{"ok":true,"result":{"terminals":[],"truncated":false}}' > "$FAKE_STATE/orca.terminals.json"
  echo '[]' > "$FAKE_STATE/gh.issues.json"
  : > "$FAKE_STATE/launchctl.log"
  : > "$FAKE_STATE/orca.log"
  : > "$FAKE_STATE/security.log"
  : > "$FAKE_STATE/gh.log"
  : > "$FAKE_STATE/alerts.jsonl"
}

run_check() {
  rc=0
  bash "$script" --config "$tmp/config.json" --state "$tmp/state/state.json" "$@" > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
}

no_leak() {
  local label=$1
  if grep -rq "$secret" "$tmp/stdout" "$tmp/stderr" "$tmp/state" "$FAKE_STATE/alerts.jsonl" "$FAKE_STATE/gh.issues.json" 2>/dev/null; then
    fail "$label: secret leaked"
  fi
  if [ -e "$FAKE_STATE/security.forbidden" ]; then
    fail "$label: security called with forbidden flag (-w/-g)"
  fi
}

touch_epoch() {
  python3 -c 'import os, sys; os.utime(sys.argv[1], (float(sys.argv[2]), float(sys.argv[2])))' "$1" "$2"
}

# --- Missing config: --if-configured exits 0 silently; default exits 2.
rc=0
bash "$script" --config "$tmp/missing.json" --if-configured > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
[ "$rc" = 0 ] || fail "--if-configured missing exits $rc"
[ ! -s "$tmp/stdout" ] || fail "--if-configured printed on missing config"
rc=0
bash "$script" --config "$tmp/missing.json" > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
[ "$rc" = 2 ] || fail "missing config without --if-configured exits $rc"

# --- Healthy full check exits 0 with zero faults and zero alerts.
reset_fake
printf '100 0 com.example.project-a.mail-watch\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\nproperties = keepalive | runatload\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.mail-watch"
printf 'ok line\n' > "$FAKE_STATE/logs/mail.log"
touch_epoch "$FAKE_STATE/logs/mail.log" "$SUPPORT_BOT_HEALTH_NOW"
echo '{"ok":true,"result":{"terminals":[{"handle":"term_1","title":"project-a-sender","connected":true}],"truncated":false}}' > "$FAKE_STATE/orca.terminals.json"
: > "$FAKE_STATE/keychain.mailbox-send-project-a"
printf '# SOUL\n' > "$FAKE_STATE/soul/src.md"
printf '# SOUL\n' > "$FAKE_STATE/soul/dst.md"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.project-a.mail-watch", "plist": "$FAKE_STATE/plists/com.example.project-a.mail-watch.plist", "require_running": true}
  ],
  "logs": [
    {"name": "mail-watch", "path": "$FAKE_STATE/logs/mail.log", "max_age_seconds": 900, "tail_lines": 50}
  ],
  "terminals": [
    {"name": "project-a-sender", "launchagent": "com.example.project-a.mail-watch"}
  ],
  "keychain": [
    {"service": "mailbox-send-project-a"}
  ],
  "soul_files": [
    {"name": "project-a-soul", "installed": "$FAKE_STATE/soul/dst.md", "source": "$FAKE_STATE/soul/src.md"}
  ]
}
EOF
run_check --check --alert
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "healthy check exits $rc"; }
[ ! -s "$tmp/stdout" ] || fail "--check printed on healthy run"
[ ! -s "$FAKE_STATE/alerts.jsonl" ] || fail "healthy run sent alerts"
no_leak healthy

# --- (a) Unloaded required LaunchAgent triggers P1 and auto-heals once with bootstrap.
reset_fake
rm -f "$tmp/state/state.json"
: > "$FAKE_STATE/plists/com.example.project-a.mail-watch.plist"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.project-a.mail-watch", "plist": "$FAKE_STATE/plists/com.example.project-a.mail-watch.plist", "require_running": true}
  ]
}
EOF
run_check --json
[ "$rc" = 1 ] || fail "(a) unloaded plist without --auto-heal exits $rc"
grep -Fq '"code": "unloaded"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "(a) missing unloaded fault"; }
if grep -q '^bootstrap ' "$FAKE_STATE/launchctl.log"; then fail "(a) check mutated without --auto-heal"; fi
no_leak unloaded-check

: > "$FAKE_STATE/launchctl.log"
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "(a) --auto-heal unloaded plist exits $rc"; }
[ "$(grep -c '^bootstrap ' "$FAKE_STATE/launchctl.log")" = 1 ] || { cat "$FAKE_STATE/launchctl.log" >&2; fail "(a) bootstrap not called exactly once"; }
grep -Fq '"status": "healed"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "(a) heal not confirmed"; }
no_leak unloaded-heal

# --- (a2) Loaded but not running required LaunchAgent triggers P1 and auto-heals once with kickstart.
reset_fake
printf '%s 0 com.example.project-a.mail-watch\n' '-' > "$FAKE_STATE/launchctl.list"
printf 'state = not running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.mail-watch"
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "(a2) --auto-heal not_running exits $rc"; }
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || fail "(a2) kickstart not called exactly once"
no_leak not-running-heal

# --- (b) no_sender_terminal triggers P1 and recreates terminal + kickstarts LaunchAgent once.
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.project-a.relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"
printf 'fatal: no_sender_terminal password=%s\n' "$secret" > "$FAKE_STATE/logs/relay.log"
touch_epoch "$FAKE_STATE/logs/relay.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.project-a.relay", "require_running": true}
  ],
  "logs": [
    {"name": "relay", "path": "$FAKE_STATE/logs/relay.log", "max_age_seconds": 900, "tail_lines": 50, "sender_terminal": "project-a-sender", "launchagent": "com.example.project-a.relay"}
  ],
  "terminals": [
    {"name": "project-a-sender", "worktree": "path:/tmp/example", "launchagent": "com.example.project-a.relay"}
  ]
}
EOF
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "(b) verified no_sender_terminal heal should record offset and exit 0 (got $rc)"; }
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || { cat "$FAKE_STATE/orca.log" >&2; fail "(b) terminal create not called exactly once"; }
grep -Fq -- '--keep-open' "$FAKE_STATE/orca.log" || fail "(b) missing --keep-open on terminal create"
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || { cat "$FAKE_STATE/launchctl.log" >&2; fail "(b) kickstart not called exactly once"; }
python3 -c '
import json, sys
heals = json.load(open(sys.argv[1]))["heals"]
assert [h["code"] for h in heals] == ["no_sender_terminal", "terminal_missing"], heals
assert [h["status"] for h in heals] == ["healed", "healed"], heals
assert "already recreated in this pass" in heals[1]["detail"], heals
' "$tmp/stdout" || fail "(b) both faults on the recreated terminal should be healed"
python3 -c '
import json, sys
s = json.load(open(sys.argv[1]))
lo = s["log_offsets"]["relay"]
assert lo["offset"] > 0 and lo["recovered_at"], lo
' "$tmp/state/state.json" || fail "(b) log_offsets not recorded after verified heal"
# Second run reads from saved offset: stays healthy with zero duplicate terminal or extra kickstart.
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "(b) run 2 should stay healthy (got $rc)"; }
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || { cat "$FAKE_STATE/orca.log" >&2; fail "(b) duplicate terminal created on run 2"; }
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || { cat "$FAKE_STATE/launchctl.log" >&2; fail "(b) relay kickstarted again on run 2"; }
# Appending a brand-new no_sender_terminal line after recovery fires P1 immediately.
printf 'fatal: no_sender_terminal again\n' >> "$FAKE_STATE/logs/relay.log"
touch_epoch "$FAKE_STATE/logs/relay.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || fail "(b) brand-new no_sender_terminal after recovery must fire P1"
grep -Fq '"code": "no_sender_terminal"' "$tmp/stdout" || fail "(b) missing new no_sender_terminal fault"
no_leak no-sender-terminal

# Failed create: the second fault on that terminal is failed too, with no second create (#3538).
reset_fake
rm -f "$tmp/state/state.json"
: > "$FAKE_STATE/orca.create.fail"
printf '100 0 com.example.project-a.relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"
printf 'fatal: no_sender_terminal\n' > "$FAKE_STATE/logs/relay.log"
touch_epoch "$FAKE_STATE/logs/relay.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "(b-create-fail) failed create must keep P1 (got $rc)"
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || { cat "$FAKE_STATE/orca.log" >&2; fail "(b-create-fail) create must be tried exactly once"; }
python3 -c '
import json, sys
heals = json.load(open(sys.argv[1]))["heals"]
assert [h["code"] for h in heals] == ["no_sender_terminal", "terminal_missing"], heals
assert [h["status"] for h in heals] == ["failed", "failed"], heals
assert "create failed" in heals[1]["detail"], heals
assert "already recreated" not in heals[1]["detail"], heals
' "$tmp/stdout" || fail "(b-create-fail) second fault must be failed and say the create failed"

# Failing no_sender_terminal heal (relay stays stopped) must NOT advance offset and escalates on run 2.
reset_fake
rm -f "$tmp/state/state.json"
: > "$FAKE_STATE/kickstart.stay_stopped"
printf '%s 0 com.example.project-a.relay\n' '-' > "$FAKE_STATE/launchctl.list"
printf 'state = not running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"
printf 'fatal: no_sender_terminal password=%s\n' "$secret" > "$FAKE_STATE/logs/relay.log"
touch_epoch "$FAKE_STATE/logs/relay.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "(b-fail) failed heal must keep P1"
grep -Fq '"status": "failed"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "(b-fail) failed heal not marked failed"; }
python3 -c 'import json, sys; assert "relay" not in json.load(open(sys.argv[1])).get("log_offsets", {})' "$tmp/state/state.json" || fail "(b-fail) offset advanced on failed heal"
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "(b-fail) run 2 should still exit 1"
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || fail "(b-fail) duplicate terminal on run 2"
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || fail "(b-fail) repeated kickstart on run 2"
grep -Fq '"heal_class": "escalate"' "$tmp/stdout" || fail "(b-fail) run 2 should escalate after single attempt"
rm -f "$FAKE_STATE/kickstart.stay_stopped"
# Bring relay up and ensure clearing stale log line prunes heal_attempts.
printf '100 0 com.example.project-a.relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 2\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"

# Clearing the stale log line prunes heal_attempts so a future incident can heal again.
printf 'healthy relay ok\n' > "$FAKE_STATE/logs/relay.log"
touch_epoch "$FAKE_STATE/logs/relay.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --auto-heal --json
[ "$rc" = 0 ] || fail "(b2) healthy relay should exit 0"
python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["heal_attempts"] == {}' "$tmp/state/state.json" || fail "(b2) heal_attempts not cleared on recovery"

# Fresh state with terminal already present and LaunchAgent already running must skip kickstart too.
printf 'fatal: no_sender_terminal password=%s\n' "$secret" > "$FAKE_STATE/logs/relay.log"
touch_epoch "$FAKE_STATE/logs/relay.log" "$SUPPORT_BOT_HEALTH_NOW"
rm -f "$tmp/state/state.json"
: > "$FAKE_STATE/launchctl.log"
: > "$FAKE_STATE/orca.log"
run_check --auto-heal --json
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log" || true)" = 0 ] || fail "(b3) created duplicate terminal when already present"
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log" || true)" = 0 ] || fail "(b3) kickstarted running relay when terminal already present"
grep -Fq '"heal_class": "escalate"' "$tmp/stdout" || fail "(b3) expected escalate when terminal present and relay running"

# Repeatedly-stopping job and failing bootstrap are attempted AT MOST ONCE across consecutive runs.
reset_fake
rm -f "$tmp/state/state.json"
: > "$FAKE_STATE/plists/com.example.project-a.loop.plist"
: > "$FAKE_STATE/bootstrap.fail"
: > "$FAKE_STATE/kickstart.stay_stopped"
printf '%s 0 com.example.project-a.stopped\n' '-' > "$FAKE_STATE/launchctl.list"
printf 'state = not running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.stopped"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.project-a.loop", "plist": "$FAKE_STATE/plists/com.example.project-a.loop.plist", "require_running": true},
    {"label": "com.example.project-a.stopped", "require_running": true}
  ]
}
EOF
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "(b4) failing bootstrap/kickstart run 1 exits $rc"
[ "$(grep -c '^bootstrap ' "$FAKE_STATE/launchctl.log")" = 1 ] || fail "(b4) run 1 bootstrap count != 1"
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || fail "(b4) run 1 kickstart count != 1"
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "(b4) failing bootstrap/kickstart run 2 exits $rc"
[ "$(grep -c '^bootstrap ' "$FAKE_STATE/launchctl.log")" = 1 ] || fail "(b4) bootstrap retried on run 2"
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || fail "(b4) kickstart retried on run 2"
no_leak cross-run-heal-cap

# --- (c) 401 and missing Keychain send token are NEVER auto-healed, alert ONCE (deduped on run 2).
# --- (d) Recovery fires ONE recovery notice and clears state.
reset_fake
rm -f "$tmp/state/state.json"
printf 'upstream returned error: 401 bearer %s\n' "$secret" > "$FAKE_STATE/logs/prod.log"
touch_epoch "$FAKE_STATE/logs/prod.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "logs": [
    {"name": "prod-support", "path": "$FAKE_STATE/logs/prod.log", "max_age_seconds": 900, "tail_lines": 50}
  ],
  "keychain": [
    {"service": "mailbox-send-project-a"}
  ],
  "alert": {
    "github_repo": "example/ops",
    "github_labels": ["P1", "support-bot-health"]
  }
}
EOF
run_check --auto-heal --alert --json
[ "$rc" = 1 ] || fail "(c) auth/keychain faults should exit 1"
[ "$(grep -c '^bootstrap \|^kickstart ' "$FAKE_STATE/launchctl.log" || true)" = 0 ] || fail "(c) launchctl mutated for auth/keychain fault"
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log" || true)" = 0 ] || fail "(c) orca mutated for auth/keychain fault"
[ "$(wc -l < "$FAKE_STATE/alerts.jsonl" | tr -d ' ')" = 2 ] || { cat "$FAKE_STATE/alerts.jsonl" >&2; fail "(c) expected 2 alerts (401 + keychain)"; }
[ "$(grep -c '"event": "alert"' "$FAKE_STATE/alerts.jsonl")" = 2 ] || fail "(c) expected 2 alert events"
[ "$(grep -c '^issue create ' "$FAKE_STATE/gh.log")" = 2 ] || { cat "$FAKE_STATE/gh.log" >&2; fail "(c) expected 2 gh issues created"; }
grep -Fq '"heal_class": "escalate"' "$tmp/stdout" || fail "(c) missing escalate heal_class"
no_leak auth-run1

# Run 2 with the same faults: ZERO new alerts and ZERO new gh issues.
run_check --auto-heal --alert --json
[ "$rc" = 1 ] || fail "(c) run 2 should still exit 1"
[ "$(wc -l < "$FAKE_STATE/alerts.jsonl" | tr -d ' ')" = 2 ] || { cat "$FAKE_STATE/alerts.jsonl" >&2; fail "(c) run 2 repeated alerts"; }
[ "$(grep -c '^issue create ' "$FAKE_STATE/gh.log")" = 2 ] || fail "(c) run 2 created duplicate gh issues"
no_leak auth-run2

# (d) Clear both faults: fires ONE recovery notice per fault, closes issues, clears state.
printf 'healthy poll ok\n' > "$FAKE_STATE/logs/prod.log"
touch_epoch "$FAKE_STATE/logs/prod.log" "$SUPPORT_BOT_HEALTH_NOW"
: > "$FAKE_STATE/keychain.mailbox-send-project-a"
run_check --alert --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "(d) recovered run exits $rc"; }
[ "$(wc -l < "$FAKE_STATE/alerts.jsonl" | tr -d ' ')" = 4 ] || { cat "$FAKE_STATE/alerts.jsonl" >&2; fail "(d) expected 2 recovery notices"; }
[ "$(grep -c '"event": "recovery"' "$FAKE_STATE/alerts.jsonl")" = 2 ] || fail "(d) expected 2 recovery events"
[ "$(grep -c '^issue close ' "$FAKE_STATE/gh.log")" = 2 ] || { cat "$FAKE_STATE/gh.log" >&2; fail "(d) expected 2 gh issues closed"; }
python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["active"] == {}' "$tmp/state/state.json" || fail "(d) state not cleared after recovery"
no_leak recovery

# Run 4: still healthy, no repeat recovery notices.
run_check --alert --json
[ "$rc" = 0 ] || fail "(d) post-recovery healthy run exits $rc"
[ "$(wc -l < "$FAKE_STATE/alerts.jsonl" | tr -d ' ')" = 4 ] || fail "(d) recovery notice repeated"

# --- Alert reliability: failed gh create / unparseable output retries gh without repeating push;
#     failed recovery push + gh close keeps fingerprint in state and logs error until retried.
reset_fake
rm -f "$tmp/state/state.json"
: > "$FAKE_STATE/gh.create.bad_output"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "keychain": [
    {"service": "mailbox-send-token"}
  ],
  "alert": {
    "github_repo": "example/ops",
    "github_labels": ["P1", "support-bot-health"]
  }
}
EOF
run_check --alert --json
[ "$rc" = 1 ] || fail "reliability run 1 exits $rc"
# SECRET_RE must not redact a Keychain service name ending in -token before ': '.
grep -Fq 'mailbox-send-token: Keychain item missing' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "SECRET_RE redacted service name mailbox-send-token"; }
grep -Fq 'gh issue create returned no parseable issue number' "$tmp/stderr" || { cat "$tmp/stderr" >&2; fail "missing unparseable gh issue warning"; }
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
entry = next(iter(d["active"].values()))
assert entry["push_alerted"] is True, entry
assert entry["github_issue"] is None, entry
assert entry["alerted"] is False, entry
' "$tmp/state/state.json" || fail "unparseable gh issue must not be marked alerted or -1"
[ "$(wc -l < "$FAKE_STATE/alerts.jsonl" | tr -d ' ')" = 1 ] || fail "expected 1 push alert on run 1"

# Run 2: gh works now; push must NOT repeat, gh issue create MUST retry and record positive issue number.
rm -f "$FAKE_STATE/gh.create.bad_output"
run_check --alert --json
[ "$(wc -l < "$FAKE_STATE/alerts.jsonl" | tr -d ' ')" = 1 ] || fail "push alert repeated on gh retry"
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
entry = next(iter(d["active"].values()))
assert entry["github_issue"] == 1, entry
assert entry["alerted"] is True, entry
' "$tmp/state/state.json" || fail "gh issue number not recorded on retry"

# Clear fault while BOTH alert push and gh issue close fail: state must keep the fingerprint for retry.
: > "$FAKE_STATE/keychain.mailbox-send-token"
: > "$FAKE_STATE/alert.fail"
: > "$FAKE_STATE/gh.close.fail"
run_check --alert --json
[ "$rc" = 0 ] || fail "recovered run with failing alert channels exits $rc"
grep -Fq 'gh issue close failed' "$tmp/stderr" || { cat "$tmp/stderr" >&2; fail "missing gh issue close failure log"; }
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert len(d["active"]) == 1, d["active"]
' "$tmp/state/state.json" || fail "failed recovery was dropped from state"

# Restore both channels: recovery retries once, closes issue, and clears state.
rm -f "$FAKE_STATE/alert.fail" "$FAKE_STATE/gh.close.fail"
run_check --alert --json
[ "$(grep -c '"event": "recovery"' "$FAKE_STATE/alerts.jsonl")" = 1 ] || fail "expected 1 retried recovery push"
[ "$(grep -c '^issue close ' "$FAKE_STATE/gh.log")" = 2 ] || fail "expected retried gh issue close"
python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["active"] == {}' "$tmp/state/state.json" || fail "state not cleared after retried recovery"
no_leak alert-reliability

# --- Log tail limit (50 lines), staleness, SOUL.md SHA-256 drift, and all 7 canonical patterns.
reset_fake
rm -f "$tmp/state/state.json"
{
  echo "returned error: 401"
  for _ in $(seq 1 50); do echo "healthy line"; done
} > "$FAKE_STATE/logs/old-err.log"
touch_epoch "$FAKE_STATE/logs/old-err.log" "$SUPPORT_BOT_HEALTH_NOW"
printf 'stale ok\n' > "$FAKE_STATE/logs/stale.log"
touch_epoch "$FAKE_STATE/logs/stale.log" "$((SUPPORT_BOT_HEALTH_NOW - 1000))"
printf 'pass failed\npassword authentication failed\nalert mail failed\noperator_not_configured\nSend authorization required\n' > "$FAKE_STATE/logs/patterns.log"
touch_epoch "$FAKE_STATE/logs/patterns.log" "$SUPPORT_BOT_HEALTH_NOW"
printf 'source soul text\n' > "$FAKE_STATE/soul/src.md"
printf 'drifted soul text %s\n' "$secret" > "$FAKE_STATE/soul/dst.md"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "logs": [
    {"name": "old-err", "path": "$FAKE_STATE/logs/old-err.log", "max_age_seconds": 900, "tail_lines": 50},
    {"name": "stale", "path": "$FAKE_STATE/logs/stale.log", "max_age_seconds": 900, "tail_lines": 50},
    {"name": "patterns", "path": "$FAKE_STATE/logs/patterns.log", "max_age_seconds": 900, "tail_lines": 50}
  ],
  "soul_files": [
    {"name": "project-b-soul", "installed": "$FAKE_STATE/soul/dst.md", "source": "$FAKE_STATE/soul/src.md"}
  ]
}
EOF
run_check --json
[ "$rc" = 1 ] || fail "patterns/stale/soul run exits $rc"
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by = {(f["kind"], f["target"], f["code"]) for f in d["faults"]}
assert not any(t == "old-err" for _, t, _ in by), by
want = {
    ("log", "stale", "log_stale"),
    ("log", "patterns", "pass failed"),
    ("log", "patterns", "password authentication failed"),
    ("log", "patterns", "alert mail failed"),
    ("log", "patterns", "operator_not_configured"),
    ("log", "patterns", "Send authorization required"),
    ("soul", "project-b-soul", "soul_drift"),
}
missing = want - by
assert not missing, f"missing faults: {missing}"
' "$tmp/stdout" || fail "tail/stale/pattern/soul check failed"
no_leak patterns-and-soul

# --- SOUL.md drift stays off the owner push; a newer repo source is auto-synced (#3413).
soul_config() { # <alert json>
  cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "soul_files": [
    {"name": "project-b-soul", "installed": "$FAKE_STATE/soul/dst.md", "source": "$FAKE_STATE/soul/src.md"}
  ],
  "alert": $1
}
EOF
}
soul_drift_fixture() { # <source age> <installed age>
  reset_fake
  rm -f "$tmp/state/state.json"
  printf 'repo rules\n' > "$FAKE_STATE/soul/src.md"
  printf 'owner edited rules\n' > "$FAKE_STATE/soul/dst.md"
  chmod 640 "$FAKE_STATE/soul/dst.md"
  touch_epoch "$FAKE_STATE/soul/src.md" "$((SUPPORT_BOT_HEALTH_NOW - $1))"
  touch_epoch "$FAKE_STATE/soul/dst.md" "$((SUPPORT_BOT_HEALTH_NOW - $2))"
}
assert_soul_notice() { # <label> <expected detail>
  python3 - "$tmp/stdout" "$2" <<'PY' || { cat "$tmp/stdout" >&2; fail "$1: wrong soul_drift notice"; }
import json, re, sys
d = json.load(open(sys.argv[1]))
assert d["status"] == "healthy", d["status"]
assert [(f["level"], f["code"], f["detail"]) for f in d["faults"]] == [("P2", "soul_drift", sys.argv[2])], d["faults"]
assert not re.search(r"SHA-256|\b[0-9a-f]{12}\b", d["faults"][0]["detail"]), d["faults"]
PY
}
assert_one_p1_push() { # <code>
  [ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3413-$1: expected exit 1 (got $rc)"; }
  python3 - "$FAKE_STATE/alerts.jsonl" "$1" <<'PY' || { cat "$FAKE_STATE/alerts.jsonl" >&2; fail "3413-$1: expected exactly 1 P1 push"; }
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
assert [(r["event"], r["level"], r["code"]) for r in rows] == [("alert", "P1", sys.argv[2])], rows
PY
}

# 1. Source newer + --auto-heal: synced, mode kept, no temp file, healthy, no push and no issue.
soul_config '{"github_repo": "example/ops", "github_labels": ["P1", "support-bot-health"]}'
soul_drift_fixture 100 200
run_check --auto-heal --alert --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3413-sync: expected exit 0 (got $rc)"; }
cmp -s "$FAKE_STATE/soul/src.md" "$FAKE_STATE/soul/dst.md" || fail "3413-sync: source not copied to installed"
[ "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$FAKE_STATE/soul/dst.md")" = 0o640 ] || fail "3413-sync: installed file mode changed"
[ "$(find "$FAKE_STATE/soul" -type f | wc -l | tr -d ' ')" = 2 ] || fail "3413-sync: temp file left behind"
python3 - "$tmp/stdout" <<'PY' || { cat "$tmp/stdout" >&2; fail "3413-sync: expected one ok healed check"; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["faults"] == [], d["faults"]
assert [(c["level"], c["detail"]) for c in d["checks"]] == [("ok", "project-b-soul: healed: synced from newer repo source")], d["checks"]
PY
[ ! -s "$FAKE_STATE/alerts.jsonl" ] || fail "3413-sync: alert.command called"
if grep -q '^issue create ' "$FAKE_STATE/gh.log"; then fail "3413-sync: opened an issue"; fi

# 2. Source newer without --auto-heal: read only, P2 notice.
soul_drift_fixture 100 200
run_check --json
[ "$rc" = 0 ] || fail "3413-readonly: expected exit 0 (got $rc)"
grep -Fxq 'owner edited rules' "$FAKE_STATE/soul/dst.md" || fail "3413-readonly: installed changed without --auto-heal"
assert_soul_notice 3413-readonly "project-b-soul: repo bot rules are newer than the installed copy (auto-heal syncs them; no owner action needed)"

# 3. Installed newer, or the same age: never overwritten, P2 plain text, no push, one GitHub issue across runs.
for ages in "200 100" "100 100"; do
  soul_drift_fixture "${ages% *}" "${ages#* }"
  run_check --auto-heal --alert --json
  [ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3413-local ($ages): expected exit 0 (got $rc)"; }
  assert_soul_notice "3413-local ($ages)" "project-b-soul: local bot rules differ from repo source (sync via PR; no owner action needed)"
  run_check --auto-heal --alert --json
  grep -Fxq 'owner edited rules' "$FAKE_STATE/soul/dst.md" || fail "3413-local ($ages): installed rules overwritten"
  [ ! -s "$FAKE_STATE/alerts.jsonl" ] || { cat "$FAKE_STATE/alerts.jsonl" >&2; fail "3413-local ($ages): alert.command called"; }
  [ "$(grep -c '^issue create ' "$FAKE_STATE/gh.log")" = 1 ] || { cat "$FAKE_STATE/gh.log" >&2; fail "3413-local ($ages): expected 1 ops issue"; }
  grep -Fq -- '--label P2' "$FAKE_STATE/gh.log" || fail "3413-local ($ages): ops issue not labeled P2"
  if grep -Fq -- '--label P1' "$FAKE_STATE/gh.log"; then fail "3413-local ($ages): ops issue labeled P1"; fi
done
run_check --check
[ "$rc" = 0 ] || fail "3413-local: --check exits $rc on P2"
[ ! -s "$tmp/stdout" ] || fail "3413-local: --check printed a P2 notice"

# 4. Drift cleared by a PR: the ops issue closes, still no owner push.
cp "$FAKE_STATE/soul/dst.md" "$FAKE_STATE/soul/src.md"
run_check --auto-heal --alert --json
[ "$(grep -c '^issue close ' "$FAKE_STATE/gh.log")" = 1 ] || fail "3413-cleared: ops issue not closed"
[ ! -s "$FAKE_STATE/alerts.jsonl" ] || fail "3413-cleared: recovery pushed to alert.command"

# 5. State written before this change (drift already pushed as P1): no RECOVERED push while drifted or after.
soul_config '{}'
soul_drift_fixture 200 100
python3 - "$tmp/state/state.json" <<'PY'
import hashlib, json, sys
fp = hashlib.sha256(b"test-host:soul:project-b-soul:soul_drift").hexdigest()[:16]
entry = {"fingerprint": fp, "host": "test-host", "kind": "soul", "target": "project-b-soul", "code": "soul_drift",
         "level": "P1", "alerted": True, "push_alerted": True, "github_issue": None}
json.dump({"schema": 1, "heal_attempts": {}, "active": {fp: entry}}, open(sys.argv[1], "w"))
PY
run_check --auto-heal --alert --json
[ ! -s "$FAKE_STATE/alerts.jsonl" ] || { cat "$FAKE_STATE/alerts.jsonl" >&2; fail "3413-legacy: pushed a recovery for persisting drift"; }
cp "$FAKE_STATE/soul/dst.md" "$FAKE_STATE/soul/src.md"
run_check --auto-heal --alert --json
[ ! -s "$FAKE_STATE/alerts.jsonl" ] || fail "3413-legacy: pushed a recovery after drift cleared"
python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["active"] == {}' "$tmp/state/state.json" || fail "3413-legacy: state not cleared"

# 6. Negative paths: a missing or unreadable SOUL.md is still P1 and still pushed.
soul_drift_fixture 100 200
rm "$FAKE_STATE/soul/dst.md"
run_check --auto-heal --alert --json
assert_one_p1_push soul_missing_installed
[ ! -e "$FAKE_STATE/soul/dst.md" ] || fail "3413-soul_missing_installed: file created"
if [ "$(id -u)" != 0 ]; then
  soul_drift_fixture 100 200
  chmod 000 "$FAKE_STATE/soul/dst.md"
  run_check --auto-heal --alert --json
  assert_one_p1_push soul_unreadable

  # A sync that cannot write keeps the installed file and stays P2.
  soul_drift_fixture 100 200
  chmod 500 "$FAKE_STATE/soul"
  run_check --auto-heal --alert --json
  chmod 700 "$FAKE_STATE/soul"
  [ "$rc" = 0 ] || fail "3413-sync-fail: expected exit 0 (got $rc)"
  assert_soul_notice 3413-sync-fail "project-b-soul: repo bot rules are newer but syncing the installed copy failed (Permission denied)"
  grep -Fxq 'owner edited rules' "$FAKE_STATE/soul/dst.md" || fail "3413-sync-fail: installed changed"
  [ ! -s "$FAKE_STATE/alerts.jsonl" ] || fail "3413-sync-fail: alert.command called"
fi

# 7. A dead LaunchAgent whose heal fails pushes P1; the P2 drift in the same run is reported but not pushed.
soul_drift_fixture 200 100
: > "$FAKE_STATE/bootstrap.fail"
: > "$FAKE_STATE/plists/com.example.project-b.relay.plist"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.project-b.relay", "plist": "$FAKE_STATE/plists/com.example.project-b.relay.plist", "require_running": true}
  ],
  "soul_files": [
    {"name": "project-b-soul", "installed": "$FAKE_STATE/soul/dst.md", "source": "$FAKE_STATE/soul/src.md"}
  ]
}
EOF
run_check --auto-heal --alert --json
assert_one_p1_push unloaded
grep -Fq '"code": "soul_drift"' "$tmp/stdout" || fail "3413-mixed: P2 drift missing from report"
no_leak soul-drift

# --- AI quota checks, bounded auto-pause, expired pause cleanup, corrupt file fail-closed, and alert dedupe (#3074).
export SUPPORT_BOT_HEALTH_USAGE_GATE="$tmp/bin/usage-gate"
export USAGE_GATE_RUNTIME_PAUSES="$tmp/state/usage-gate-runtime-pauses.json"
cat > "$tmp/bin/usage-gate" <<'EOF'
#!/usr/bin/env bash
cat "$FAKE_STATE/usage-gate-show.json"
EOF
chmod +x "$tmp/bin/usage-gate"
future_reset=$((SUPPORT_BOT_HEALTH_NOW + 3600))
future_iso=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1]), datetime.timezone.utc).isoformat(timespec="seconds"))' "$future_reset")
past_iso=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1]), datetime.timezone.utc).isoformat(timespec="seconds"))' "$((SUPPORT_BOT_HEALTH_NOW - 60))")

# 1. Standalone --check-ai-quota with no config file: healthy pools ok, static grok pause ignored.
reset_fake
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"allowed","weekly_used":40.0,"ceiling":99.0,"headroom":59.0,"accounts":1},
  {"provider":"grok","verdict":"blocked","paused":true,"reason":"paused until 2099-12-31: owner decision #3055"},
  {"provider":"antigravity/claude","verdict":"allowed","weekly_used":20.0,"ceiling":90.0,"headroom":70.0},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":30.0,"ceiling":90.0,"headroom":60.0}
]
EOF
rc=0
bash "$script" --config "$tmp/no-config.json" --state "$tmp/state/state.json" --check-ai-quota --json > "$tmp/stdout" 2> "$tmp/stderr" || rc=$?
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "standalone --check-ai-quota healthy exits $rc"; }
grep -Fq '"kind": "ai_quota"' "$tmp/stdout" || fail "missing ai_quota check entry"
if grep -Fq '"target": "grok"' "$tmp/stdout"; then fail "static grok pause should be ignored by default"; fi
no_leak ai-quota-healthy

# 2. Low headroom triggers P1 escalate; never writes a runtime pause.
reset_fake
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$tmp/config.json" <<EOF
{"schema":1,"ai_quota":{"enabled":true,"low_headroom_pct":15}}
EOF
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"allowed","weekly_used":90.0,"ceiling":99.0,"headroom":9.0,"accounts":1},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":20.0,"ceiling":90.0,"headroom":70.0}
]
EOF
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "low_headroom should exit 1"
grep -Fq '"code": "low_headroom"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "missing low_headroom fault"; }
[ ! -e "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "low_headroom wrote runtime pause file"
no_leak ai-quota-low

# 3. Exhausted provider WITH reset timestamp -> auto_pause_provider writes runtime pause once, alerts once, recovers once.
reset_fake
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$tmp/bin/usage-gate" <<'EOF'
#!/usr/bin/env bash
python3 - "$FAKE_STATE/usage-gate-show.json" "$USAGE_GATE_RUNTIME_PAUSES" <<'PY'
import json, os, sys
rows = json.load(open(sys.argv[1]))
rp_path = sys.argv[2]
pauses = {}
if os.path.isfile(rp_path):
    try:
        doc = json.load(open(rp_path))
        for p in doc.get("pauses", []):
            pauses[p["provider"]] = p
    except Exception:
        for r in rows:
            r["verdict"] = "blocked"
            r["runtime_pause_error"] = True
        print(json.dumps(rows))
        raise SystemExit(0)
for r in rows:
    if r["provider"] in pauses:
        r["verdict"] = "blocked"
        r["paused"] = True
        r["runtime_pause"] = True
        r["source"] = rp_path
        r["reason"] = f"paused until {pauses[r['provider']]['until']}: {pauses[r['provider']].get('reason','')}"
print(json.dumps(rows))
PY
EOF
chmod +x "$tmp/bin/usage-gate"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":99.0,"ceiling":99.0,"resets_at":$future_reset,"resets_at_iso":"$future_iso"},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":25.0,"ceiling":90.0,"headroom":65.0}
]
EOF
run_check --auto-heal --alert --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "exhausted provider remains P1 while paused"; }
[ -f "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "auto-heal did not write runtime pause file"
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert len(d["pauses"]) == 1, d
assert d["pauses"][0]["provider"] == "claude", d
assert d["pauses"][0]["until"] == sys.argv[2], d
' "$USAGE_GATE_RUNTIME_PAUSES" "$future_iso" || fail "runtime pause file content mismatch"
grep -Fq '"status": "healed"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "auto_pause_provider not confirmed healed"; }
grep -Fq '"code": "provider_paused"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "re-check did not see provider_paused"; }
[ "$(grep -c '"event": "alert"' "$FAKE_STATE/alerts.jsonl")" = 1 ] || { cat "$FAKE_STATE/alerts.jsonl" >&2; fail "expected 1 push alert on auto-pause"; }

# Run 2: deduped (0 new alerts, no second auto_pause_provider heal).
run_check --auto-heal --alert --json
[ "$rc" = 1 ] || fail "paused run 2 exits $rc"
[ "$(grep -c '"event": "alert"' "$FAKE_STATE/alerts.jsonl")" = 1 ] || fail "paused run 2 repeated alert"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert not [h for h in d["heals"] if h["action"].startswith("auto_pause_provider")], d["heals"]' "$tmp/stdout" || fail "run 2 re-paused already paused provider"

# Expired pause cleanup + recovery push after reset.
python3 -c 'import json,sys; json.dump({"schema":1,"pauses":[{"provider":"old-pool","until":sys.argv[2],"reason":"old"}]}, open(sys.argv[1],"w"))' "$USAGE_GATE_RUNTIME_PAUSES" "$past_iso"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"allowed","weekly_used":5.0,"ceiling":99.0,"headroom":94.0,"accounts":1},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":25.0,"ceiling":90.0,"headroom":65.0}
]
EOF
run_check --auto-heal --alert --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "recovered ai_quota exits $rc"; }
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["pauses"] == []' "$USAGE_GATE_RUNTIME_PAUSES" || fail "expired runtime pause not pruned"
[ "$(grep -c '"event": "recovery"' "$FAKE_STATE/alerts.jsonl")" = 1 ] || { cat "$FAKE_STATE/alerts.jsonl" >&2; fail "expected 1 recovery push"; }
no_leak ai-quota-auto-pause

# 4. Negative path: exhausted provider with NO known reset timestamp escalates without writing an unbounded pause.
reset_fake
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":100.0,"ceiling":99.0},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":25.0,"ceiling":90.0,"headroom":65.0}
]
EOF
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "no-reset exhausted exits $rc"
grep -Fq '"code": "quota_exhausted_no_reset"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "missing quota_exhausted_no_reset"; }
grep -Fq '"heal_class": "escalate"' "$tmp/stdout" || fail "no-reset exhausted must escalate"
[ ! -e "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "no-reset exhausted wrote unbounded pause"

# 5. Zero usable pools reports P0 all_pools_exhausted.
reset_fake
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":100.0,"ceiling":99.0},
  {"provider":"antigravity/claude","verdict":"blocked","weekly_used":100.0,"ceiling":90.0},
  {"provider":"antigravity/gemini-pro","verdict":"blocked","weekly_used":100.0,"ceiling":90.0}
]
EOF
run_check --alert --json
[ "$rc" = 1 ] || fail "all pools exhausted exits $rc"
grep -Fq '"level": "P0"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "all pools exhausted must be P0"; }
grep -Fq '"code": "all_pools_exhausted"' "$tmp/stdout" || fail "missing all_pools_exhausted code"

# 6. Corrupt runtime pause JSON reports P1 escalate and is never overwritten by --auto-heal.
reset_fake
rm -f "$tmp/state/state.json"
printf '[{"provider":"claude","verdict":"allowed","weekly_used":10.0,"ceiling":99.0,"headroom":89.0}]\n' > "$FAKE_STATE/usage-gate-show.json"
printf '{corrupt' > "$USAGE_GATE_RUNTIME_PAUSES"
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "corrupt runtime pauses exits $rc"
grep -Fq '"code": "runtime_pauses_corrupt"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "missing runtime_pauses_corrupt"; }
[ "$(cat "$USAGE_GATE_RUNTIME_PAUSES")" = '{corrupt' ] || fail "auto-heal overwrote corrupt runtime pause file"
no_leak ai-quota-corrupt

# 7. PR #3090 review fixes:
#    - Verifies support-bot-health.sh passes --role elon --reserve 0 --json to usage-gate.
#    - Antigravity at 91% (above worker ceiling 90, below elon ceiling 95) does NOT trigger auto_pause_provider.
#    - Claude at 93% with running workers reserving 6 points (93+6=99) does NOT trigger auto_pause_provider.
#    - Multi-account Claude with another account having headroom does NOT trigger auto_pause_provider.
#    - Multi-account Claude with all accounts raw-exhausted pauses only until earliest_resets_at.
#    - Blind Antigravity pool prevents false P0 when Claude is exhausted.
#    - Unparseable resets_at_iso is rejected without writing a pause.
reset_fake
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES" "$FAKE_STATE/ug.args"
cat > "$tmp/bin/usage-gate" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$FAKE_STATE/ug.args"
cat "$FAKE_STATE/usage-gate-show.json"
EOF
chmod +x "$tmp/bin/usage-gate"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"antigravity/claude","verdict":"blocked","weekly_used":91.0,"ceiling":90.0,"reserve":0.0,"resets_at":$future_reset,"resets_at_iso":"$future_iso"},
  {"provider":"claude","verdict":"blocked","weekly_used":93.0,"ceiling":99.0,"reserve":6.0,"resets_at":$future_reset,"resets_at_iso":"$future_iso"},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":25.0,"ceiling":95.0,"headroom":70.0}
]
EOF
run_check --auto-heal --json
grep -Fq -- 'show --role elon --reserve 0 --json' "$FAKE_STATE/ug.args" || { cat "$FAKE_STATE/ug.args" >&2; fail "usage-gate not called with --role elon --reserve 0 --json"; }
if grep -Fq '"action": "auto_pause_provider' "$tmp/stdout"; then cat "$tmp/stdout" >&2; fail "91% antigravity or 93%+6 claude triggered auto_pause_provider"; fi
[ ! -e "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "91% antigravity or 93%+6 claude wrote runtime pause file"

# Multi-account Claude: one account exhausted (99%), another account has headroom -> must NOT pause.
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
later_reset=$((SUPPORT_BOT_HEALTH_NOW + 86400))
earlier_reset=$((SUPPORT_BOT_HEALTH_NOW + 1800))
earlier_iso=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1]), datetime.timezone.utc).isoformat(timespec="seconds"))' "$earlier_reset")
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":99.0,"ceiling":99.0,"accounts":2,"headroom":40.0,"all_accounts_exhausted":false,"resets_at":$later_reset,"earliest_resets_at":$earlier_reset},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":20.0,"ceiling":95.0,"headroom":75.0}
]
EOF
run_check --auto-heal --json
if grep -Fq '"action": "auto_pause_provider' "$tmp/stdout"; then cat "$tmp/stdout" >&2; fail "multi-account claude with headroom triggered auto_pause_provider"; fi
[ ! -e "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "multi-account claude with headroom wrote runtime pause"

# Multi-account Claude: all accounts raw-exhausted -> pauses until earliest_resets_at.
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":99.0,"ceiling":99.0,"accounts":2,"headroom":0.0,"all_accounts_exhausted":true,"resets_at":$later_reset,"earliest_resets_at":$earlier_reset},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":20.0,"ceiling":95.0,"headroom":75.0}
]
EOF
run_check --auto-heal --json
[ -f "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "all-exhausted multi-account claude did not write runtime pause"
python3 -c '
import datetime, json, sys
p = json.load(open(sys.argv[1]))["pauses"][0]
got = datetime.datetime.fromisoformat(p["until"].replace("Z", "+00:00")).timestamp()
assert abs(got - float(sys.argv[2])) < 2, (p["until"], sys.argv[2])
' "$USAGE_GATE_RUNTIME_PAUSES" "$earlier_reset" || fail "multi-account pause did not use earliest_resets_at"

# Issue #3449: automatic Antigravity runtime pauses carry account_key so pausing A never blocks B.
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"allowed","weekly_used":10.0,"ceiling":99.0,"headroom":89.0},
  {"provider":"antigravity/gemini-pro","verdict":"blocked","weekly_used":100.0,"ceiling":95.0,"resets_at":$future_reset,"resets_at_iso":"$future_iso","account_key":"sub-acct-a","accounts":1,"unread":["sub-acct-b"]}
]
EOF
run_check --auto-heal --json
[ -f "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "3449 exhausted antigravity account did not write runtime pause"
python3 - "$root/script/usage-gate.py" "$USAGE_GATE_RUNTIME_PAUSES" "$SUPPORT_BOT_HEALTH_NOW" <<'PY' || fail "3449 tagged antigravity pause failed usage-gate check"
import importlib.util, json, os, sys
from unittest import mock

ug_path, rp_path, now_s = sys.argv[1:4]
now_ts = float(now_s)
doc = json.load(open(rp_path))
assert len(doc["pauses"]) == 1, doc
p = doc["pauses"][0]
assert p["provider"] == "antigravity/gemini-pro", p
assert p.get("account_key") == "sub-acct-a", p

spec = importlib.util.spec_from_file_location("ug_3449_sbh", ug_path)
ug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ug)
with mock.patch.dict(os.environ, {
    "USAGE_GATE_RUNTIME_PAUSES": rp_path,
    "USAGE_GATE_FLEET_PAUSES": "",
}):
    hit_a = ug.active_pause("antigravity/gemini-pro", None, now_ts, account_key="sub-acct-a")
    hit_b = ug.active_pause("antigravity/gemini-pro", None, now_ts, account_key="sub-acct-b")
assert hit_a is not None and hit_a.get("account_key") == "sub-acct-a", hit_a
assert hit_b is None, f"sub-acct-a pause must never block sub-acct-b: {hit_b}"
PY

# Second account (null-subject email fallback) writes its own normalized account_key without erasing sub-acct-a
# and without leaking raw email into stdout/stderr/alerts.
rm -f "$tmp/state/state.json"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"allowed","weekly_used":10.0,"ceiling":99.0,"headroom":89.0},
  {"provider":"antigravity/gemini-pro","verdict":"blocked","weekly_used":100.0,"ceiling":95.0,"resets_at":$future_reset,"resets_at_iso":"$future_iso","account_key":"Worker.Two@Example.Test","accounts":1}
]
EOF
run_check --auto-heal --json
python3 - "$USAGE_GATE_RUNTIME_PAUSES" <<'PY' || fail "3449 second account pause did not preserve first account pause"
import json, sys
pauses = json.load(open(sys.argv[1]))["pauses"]
keys = sorted(p.get("account_key") for p in pauses)
assert keys == ["sub-acct-a", "worker.two@example.test"], pauses
PY
if grep -iq "worker\.two@example\.test" "$tmp/stdout" "$tmp/stderr"; then
  fail "3449 raw email account_key leaked into support-bot-health output"
fi

# Rollback failure reports explicit antigravity_rollback_failed (escalate, never auto-paused).
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"allowed","weekly_used":10.0,"ceiling":99.0,"headroom":89.0},
  {"provider":"antigravity/gemini-pro","verdict":"blocked","rollback_failed":true,"auth_broken":true,"reason":"antigravity rollback failed (rollback select exited 1); recover by running orca account select --agent antigravity --account acct-a and signing in"}
]
EOF
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "3449 rollback_failed should exit 1"
grep -Fq '"code": "antigravity_rollback_failed"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "3449 missing antigravity_rollback_failed code"; }
grep -Fq '"heal_class": "escalate"' "$tmp/stdout" || fail "3449 rollback_failed must escalate"
[ ! -e "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "3449 rollback_failed must not write runtime pause"

# Blind Antigravity pool prevents false P0 when Claude is exhausted.
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":99.0,"ceiling":99.0,"resets_at":$future_reset,"resets_at_iso":"$future_iso"},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","blind":true,"reason":"no fresh reading"}
]
EOF
run_check --json
if grep -Fq '"level": "P0"' "$tmp/stdout"; then cat "$tmp/stdout" >&2; fail "blind Antigravity pool caused false P0"; fi
if grep -Fq '"code": "all_pools_exhausted"' "$tmp/stdout"; then cat "$tmp/stdout" >&2; fail "blind Antigravity pool triggered all_pools_exhausted"; fi

# Unparseable resets_at_iso with no valid numeric resets_at escalates without writing a pause.
rm -f "$tmp/state/state.json" "$USAGE_GATE_RUNTIME_PAUSES"
cat > "$FAKE_STATE/usage-gate-show.json" <<EOF
[
  {"provider":"claude","verdict":"blocked","weekly_used":99.0,"ceiling":99.0,"resets_at_iso":"not-a-timestamp"},
  {"provider":"antigravity/gemini-pro","verdict":"allowed","weekly_used":20.0,"ceiling":95.0,"headroom":75.0}
]
EOF
run_check --auto-heal --json
grep -Fq '"code": "quota_exhausted_no_reset"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "unparseable resets_at_iso did not escalate as no_reset"; }
[ ! -e "$USAGE_GATE_RUNTIME_PAUSES" ] || fail "unparseable resets_at_iso wrote a runtime pause"
no_leak ai-quota-review-fixes

# --- Issue #3084: escalate-only patterns never cleared by generic success lines; --ack-log clears cleanly.
unset SUPPORT_BOT_HEALTH_USAGE_GATE USAGE_GATE_RUNTIME_PAUSES
reset_fake
rm -f "$tmp/state/state.json"
printf 'upstream returned error: 401 bearer %s\npoll ok\npass completed\nsync ok\nreply sent\ntoken valid\n' "$secret" > "$FAKE_STATE/logs/esc.log"
touch_epoch "$FAKE_STATE/logs/esc.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "logs": [
    {"name": "esc-bot", "path": "$FAKE_STATE/logs/esc.log", "max_age_seconds": 900, "tail_lines": 50}
  ],
  "alert": {
    "github_repo": "example/ops",
    "github_labels": ["P1", "support-bot-health"]
  }
}
EOF
# Read-only --json must fire P1 and NOT create/mutate state.json.
run_check --json
[ "$rc" = 1 ] || fail "3084-esc: 401 followed by poll ok must STILL fire P1"
grep -Fq '"code": "returned error: 401"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "3084-esc: missing 401 fault"; }
[ ! -e "$tmp/state/state.json" ] || fail "3084-esc: read-only --json created state.json"

# --auto-heal --alert also must NOT clear 401 on generic poll ok lines.
run_check --auto-heal --alert --json
[ "$rc" = 1 ] || fail "3084-esc: --auto-heal --alert must keep 401 P1 despite poll ok"
[ "$(grep -c '"event": "alert"' "$FAKE_STATE/alerts.jsonl")" = 1 ] || fail "3084-esc: expected 1 alert for 401"

# Explicit --ack-log clears latched 401 cleanly; next --alert fires recovery notice and closes issue.
run_check --ack-log esc-bot --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3084-esc: --ack-log exits $rc"; }
grep -Fq '"status": "acked"' "$tmp/stdout" || fail "3084-esc: missing acked status"
run_check --alert --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3084-esc: post-ack check exits $rc"; }
[ "$(grep -c '"event": "recovery"' "$FAKE_STATE/alerts.jsonl")" = 1 ] || fail "3084-esc: expected recovery alert after --ack-log"
[ "$(grep -c '^issue close ' "$FAKE_STATE/gh.log")" = 1 ] || fail "3084-esc: expected gh issue closed after --ack-log"

# Brand-new 401 appended after --ack-log immediately re-fires P1.
printf 'upstream returned error: 401 again\n' >> "$FAKE_STATE/logs/esc.log"
touch_epoch "$FAKE_STATE/logs/esc.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || fail "3084-esc: new 401 after --ack-log must re-fire P1"
grep -Fq '"code": "returned error: 401"' "$tmp/stdout" || fail "3084-esc: missing re-fired 401"

# --mark-recovered alias works, and unknown log exits 2.
run_check --mark-recovered esc-bot
[ "$rc" = 0 ] || fail "3084-esc: --mark-recovered alias exits $rc"
run_check --json
[ "$rc" = 0 ] || fail "3084-esc: post --mark-recovered check exits $rc"
run_check --ack-log nonexistent-bot
[ "$rc" = 2 ] || fail "3084-esc: unknown --ack-log should exit 2 (got $rc)"
no_leak 3084-esc

# --- Issue #3084: truncation reset, inode rotation reset, newline snapping, and 256 KiB cap from non-zero offset.
reset_fake
rm -f "$tmp/state/state.json"
printf 'line1 returned error: 401\nline2 healthy padding for longer file size\n' > "$FAKE_STATE/logs/rot.log"
touch_epoch "$FAKE_STATE/logs/rot.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "logs": [
    {"name": "rot-bot", "path": "$FAKE_STATE/logs/rot.log", "max_age_seconds": 900, "tail_lines": 50}
  ]
}
EOF
run_check --ack-log rot-bot --json
[ "$rc" = 0 ] || fail "3084-rot: ack failed"
# Truncate file smaller than saved offset with a fatal line -> must reset offset to 0 and fire P1.
printf 'returned error: 401\n' > "$FAKE_STATE/logs/rot.log"
touch_epoch "$FAKE_STATE/logs/rot.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || fail "3084-rot: truncated file smaller than saved offset must reset to 0 and fire P1"

# Inode rotation (rename + create new file larger than saved offset) -> must reset to 0 and fire P1.
run_check --ack-log rot-bot --json
[ "$rc" = 0 ] || fail "3084-rot: second ack failed"
mv "$FAKE_STATE/logs/rot.log" "$FAKE_STATE/logs/rot.log.1"
printf 'brand new rotated file with plenty of bytes\nreturned error: 401\n' > "$FAKE_STATE/logs/rot.log"
touch_epoch "$FAKE_STATE/logs/rot.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || fail "3084-rot: rotated file with new inode must reset to 0 and fire P1"

# Newline-snapped cursor: partial mid-write line is NOT skipped by --ack-log.
printf 'returned error: 401\nreturned error: ' > "$FAKE_STATE/logs/rot.log"
touch_epoch "$FAKE_STATE/logs/rot.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --ack-log rot-bot --json
[ "$rc" = 0 ] || fail "3084-snap: ack failed"
python3 -c '
import json, sys
o = json.load(open(sys.argv[1]))["log_offsets"]["rot-bot"]["offset"]
assert o == len(b"returned error: 401\n"), o
' "$tmp/state/state.json" || fail "3084-snap: offset did not snap to last newline"
printf '401\n' >> "$FAKE_STATE/logs/rot.log"
touch_epoch "$FAKE_STATE/logs/rot.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || fail "3084-snap: completed split fatal line must fire P1"

# 256 KiB cap when reading from non-zero saved offset: fatal line >300 KiB behind tail is capped out,
# while a fatal line at the tail after >300 KiB of healthy output is still caught.
printf 'seed line\n' > "$FAKE_STATE/logs/rot.log"
touch_epoch "$FAKE_STATE/logs/rot.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --ack-log rot-bot --json
[ "$rc" = 0 ] || fail "3084-cap: seed ack failed"
python3 - "$FAKE_STATE/logs/rot.log" <<'PY'
import sys
with open(sys.argv[1], "ab") as f:
    f.write(b"returned error: 401\n")
    chunk = (b"healthy padding line " + b"x" * 100 + b"\n") * 3000
    f.write(chunk)
PY
touch_epoch "$FAKE_STATE/logs/rot.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 0 ] || fail "3084-cap: 256 KiB read cap from non-zero offset should bound scan to tail"
printf 'returned error: 401\n' >> "$FAKE_STATE/logs/rot.log"
touch_epoch "$FAKE_STATE/logs/rot.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || fail "3084-cap: fatal line at tail after >256 KiB burst must fire P1"

# --- Issue #3084: co-occurring no_sender_terminal + 401 clears only no_sender_terminal on auto-heal.
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.project-a.relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"
printf 'fatal: no_sender_terminal\nupstream returned error: 401\n' > "$FAKE_STATE/logs/cooccur.log"
touch_epoch "$FAKE_STATE/logs/cooccur.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.project-a.relay", "require_running": true}
  ],
  "logs": [
    {"name": "cooccur", "path": "$FAKE_STATE/logs/cooccur.log", "max_age_seconds": 900, "tail_lines": 50, "sender_terminal": "project-a-sender", "launchagent": "com.example.project-a.relay"}
  ],
  "terminals": [
    {"name": "project-a-sender", "worktree": "path:/tmp/example", "launchagent": "com.example.project-a.relay"}
  ]
}
EOF
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "3084-cooccur: co-occurring 401 must keep exit 1"
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
codes = {f["code"] for f in d["faults"]}
assert "no_sender_terminal" not in codes, codes
assert "returned error: 401" in codes, codes
' "$tmp/stdout" || fail "3084-cooccur: expected no_sender_terminal cleared and 401 still P1"
run_check --ack-log cooccur --json
[ "$rc" = 0 ] || fail "3084-cooccur: ack failed"
run_check --json
[ "$rc" = 0 ] || fail "3084-cooccur: post-ack check should exit 0"

# --- Issue #3084: terminal_was_absent preserved across non-clearing runs (twa-a and twa-b).
# (twa-a) missing -> second no_sender_terminal logged -> terminal restored & relay running -> clears cleanly.
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.project-a.relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"
printf 'fatal: no_sender_terminal #1\n' > "$FAKE_STATE/logs/twa.log"
touch_epoch "$FAKE_STATE/logs/twa.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.project-a.relay", "require_running": true}
  ],
  "logs": [
    {"name": "twa-relay", "path": "$FAKE_STATE/logs/twa.log", "max_age_seconds": 900, "tail_lines": 50, "sender_terminal": "project-a-sender", "launchagent": "com.example.project-a.relay"}
  ],
  "terminals": [
    {"name": "project-a-sender", "worktree": "path:/tmp/example", "launchagent": "com.example.project-a.relay"}
  ]
}
EOF
run_check --alert --json
[ "$rc" = 1 ] || fail "twa-a: run 1 (missing terminal) should exit 1"
# Second error logged while terminal was absent, then terminal restored and relay running.
printf 'fatal: no_sender_terminal #2\n' >> "$FAKE_STATE/logs/twa.log"
touch_epoch "$FAKE_STATE/logs/twa.log" "$SUPPORT_BOT_HEALTH_NOW"
echo '{"ok":true,"result":{"terminals":[{"handle":"term_new","title":"project-a-sender","connected":true}],"truncated":false}}' > "$FAKE_STATE/orca.terminals.json"
run_check --alert --json
[ "$rc" = 1 ] || fail "twa-a: run 2 (newer error offset) should refuse to clear yet"
python3 -c '
import json, sys
ts = json.load(open(sys.argv[1]))["log_terminal_state"]["twa-relay"]
assert ts["was_absent"] is True, ts
' "$tmp/state/state.json" || fail "twa-a: run 2 overwrote was_absent"
# Run 3: no even-newer error -> must clear cleanly!
run_check --alert --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "twa-a: run 3 did not clear cleanly (got $rc)"; }

# (twa-b) terminal restored while relay stopped -> relay later started -> clears cleanly.
reset_fake
rm -f "$tmp/state/state.json"
printf '%s 0 com.example.project-a.relay\n' '-' > "$FAKE_STATE/launchctl.list"
printf 'state = not running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"
printf 'fatal: no_sender_terminal #1\n' > "$FAKE_STATE/logs/twa.log"
touch_epoch "$FAKE_STATE/logs/twa.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --alert --json
[ "$rc" = 1 ] || fail "twa-b: run 1 should exit 1"
# Terminal restored while relay is STILL stopped.
echo '{"ok":true,"result":{"terminals":[{"handle":"term_new","title":"project-a-sender","connected":true}],"truncated":false}}' > "$FAKE_STATE/orca.terminals.json"
run_check --alert --json
[ "$rc" = 1 ] || fail "twa-b: run 2 (relay stopped) should refuse to clear"
python3 -c '
import json, sys
ts = json.load(open(sys.argv[1]))["log_terminal_state"]["twa-relay"]
assert ts["was_absent"] is True, ts
' "$tmp/state/state.json" || fail "twa-b: run 2 overwrote was_absent while relay stopped"
# Relay starts running -> next run must clear cleanly!
printf '100 0 com.example.project-a.relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 2\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"
run_check --alert --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "twa-b: run 3 did not clear after relay started (got $rc)"; }

# --- Issue #3084: auto-detect periodic StartInterval / StartCalendarInterval plists.
reset_fake
rm -f "$tmp/state/state.json"
cat > "$FAKE_STATE/plists/com.example.periodic.interval.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- comment with -- double dash -->
<plist version="1.0"><dict>
  <key>Label</key><string>com.example.periodic.interval</string>
  <key>StartInterval</key><integer>300</integer>
</dict></plist>
EOF
cat > "$FAKE_STATE/plists/com.example.periodic.calendar.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.example.periodic.calendar</string>
  <key>StartCalendarInterval</key><dict><key>Hour</key><integer>4</integer><key>Minute</key><integer>0</integer></dict>
</dict></plist>
EOF
cat > "$FAKE_STATE/plists/com.example.daemon.continuous.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.example.daemon.continuous</string>
  <key>KeepAlive</key><true/>
</dict></plist>
EOF
for lbl in com.example.periodic.interval com.example.periodic.calendar com.example.daemon.continuous; do
  printf '%s 0 %s\n' '-' "$lbl" >> "$FAKE_STATE/launchctl.list"
  printf 'state = not running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.$lbl"
done
# 1. Periodic plists omit require_running -> default false -> ok when stopped with exit 0.
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.periodic.interval", "plist": "$FAKE_STATE/plists/com.example.periodic.interval.plist"},
    {"label": "com.example.periodic.calendar", "plist": "$FAKE_STATE/plists/com.example.periodic.calendar.plist"}
  ]
}
EOF
run_check --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3084-plist: periodic plists stopped with exit 0 should pass (got $rc)"; }
# 2. Periodic plist with non-zero exit still fires P1 exit_nonzero.
printf 'state = not running\nruns = 1\nlast exit code = 1\n' > "$FAKE_STATE/launchctl.print.com.example.periodic.interval"
run_check --json
[ "$rc" = 1 ] || fail "3084-plist: periodic plist with exit 1 must fire P1"
grep -Fq '"code": "exit_nonzero"' "$tmp/stdout" || fail "3084-plist: missing exit_nonzero fault"
# 3. Explicit require_running: true overrides periodic plist auto-detection; non-periodic still defaults true.
printf 'state = not running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.periodic.interval"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.periodic.interval", "plist": "$FAKE_STATE/plists/com.example.periodic.interval.plist", "require_running": true},
    {"label": "com.example.daemon.continuous", "plist": "$FAKE_STATE/plists/com.example.daemon.continuous.plist"}
  ]
}
EOF
run_check --json
[ "$rc" = 1 ] || fail "3084-plist: explicit override and continuous daemon should fire P1"
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by = {f["target"]: f["code"] for f in d["faults"]}
assert by.get("com.example.periodic.interval") == "not_running", by
assert by.get("com.example.daemon.continuous") == "not_running", by
' "$tmp/stdout" || fail "3084-plist: override/default assertions failed"

# --- Remote --host forwarding on Bash 3.2 (/bin/bash) with empty ack_logs / remote_args (#3084).
cat > "$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_STATE/ssh.log"
cat >/dev/null
exit 0
EOF
chmod +x "$tmp/bin/ssh"
bash_bin="$(command -v /bin/bash || command -v bash)"
: > "$FAKE_STATE/ssh.log"
SUPPORT_BOT_HEALTH_SSH="$tmp/bin/ssh" "$bash_bin" "$script" --host remote-box > "$tmp/stdout" 2> "$tmp/stderr" || fail "remote --host bare failed: $(cat "$tmp/stderr")"
SUPPORT_BOT_HEALTH_SSH="$tmp/bin/ssh" "$bash_bin" "$script" --host remote-box --json > "$tmp/stdout" 2> "$tmp/stderr" || fail "remote --host --json failed: $(cat "$tmp/stderr")"
SUPPORT_BOT_HEALTH_SSH="$tmp/bin/ssh" "$bash_bin" "$script" --host remote-box --ack-log "bot log" > "$tmp/stdout" 2> "$tmp/stderr" || fail "remote --host --ack-log failed: $(cat "$tmp/stderr")"
python3 - "$FAKE_STATE/ssh.log" <<'PY' || fail "remote --host ssh invocation assertions failed"
import sys
lines = [line.strip() for line in open(sys.argv[1]) if line.strip()]
assert len(lines) == 3, lines
assert lines[0].endswith("remote-box bash -s --"), lines[0]
assert lines[1].endswith("remote-box bash -s -- --json"), lines[1]
assert "remote-box bash -s -- --ack-log bot\\ log" in lines[2], lines[2]
PY

# --- Issue #3114: expand leading tilde (~) in worktree paths before calling orca terminal create.
expected_home="${HOME%/}"

# 1. path:~/example expands ~ and preserves path: prefix (both terminal_missing and no_sender_terminal paths).
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.project-a.relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"
printf 'fatal: no_sender_terminal\n' > "$FAKE_STATE/logs/tilde.log"
touch_epoch "$FAKE_STATE/logs/tilde.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.project-a.relay", "require_running": true}
  ],
  "logs": [
    {"name": "tilde-relay", "path": "$FAKE_STATE/logs/tilde.log", "max_age_seconds": 900, "tail_lines": 50, "sender_terminal": "tilde-sender", "launchagent": "com.example.project-a.relay"}
  ],
  "terminals": [
    {"name": "tilde-sender", "worktree": "path:~/example", "launchagent": "com.example.project-a.relay"}
  ]
}
EOF
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3114-path-tilde: auto-heal exits $rc"; }
grep -Fq -- "--worktree path:${expected_home}/example" "$FAKE_STATE/orca.log" || { cat "$FAKE_STATE/orca.log" >&2; fail "3114-path-tilde: expected expanded path:${expected_home}/example"; }
if grep -Fq '~' "$FAKE_STATE/orca.log"; then cat "$FAKE_STATE/orca.log" >&2; fail "3114-path-tilde: literal ~ passed to orca"; fi

# 2. Bare ~/example expands leading ~ without adding a bogus prefix.
reset_fake
rm -f "$tmp/state/state.json"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "terminals": [
    {"name": "bare-tilde-sender", "worktree": "~/example"}
  ]
}
EOF
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3114-bare-tilde: auto-heal exits $rc"; }
grep -Fq -- "--worktree ${expected_home}/example" "$FAKE_STATE/orca.log" || { cat "$FAKE_STATE/orca.log" >&2; fail "3114-bare-tilde: expected expanded ${expected_home}/example"; }
if grep -Fq -- "--worktree path:" "$FAKE_STATE/orca.log"; then cat "$FAKE_STATE/orca.log" >&2; fail "3114-bare-tilde: unexpected path: prefix"; fi
if grep -Fq '~' "$FAKE_STATE/orca.log"; then cat "$FAKE_STATE/orca.log" >&2; fail "3114-bare-tilde: literal ~ passed to orca"; fi

# 3. Absolute path:/Users/example/repo and repo/worktree selectors are preserved unchanged.
reset_fake
rm -f "$tmp/state/state.json"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "terminals": [
    {"name": "abs-sender", "worktree": "path:/Users/example/repo"},
    {"name": "sel-sender", "worktree": "branch:main"}
  ]
}
EOF
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3114-non-tilde: auto-heal exits $rc"; }
grep -Fq -- "--title abs-sender --json --worktree path:/Users/example/repo" "$FAKE_STATE/orca.log" || { cat "$FAKE_STATE/orca.log" >&2; fail "3114-non-tilde: absolute path altered"; }
grep -Fq -- "--title sel-sender --json --worktree branch:main" "$FAKE_STATE/orca.log" || { cat "$FAKE_STATE/orca.log" >&2; fail "3114-non-tilde: repo selector altered"; }

# 4. Empty worktree string: falls back to path:{cwd} (expanding ~ in cwd), or omits --worktree when cwd is empty.
reset_fake
rm -f "$tmp/state/state.json"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "terminals": [
    {"name": "empty-with-cwd", "worktree": "", "cwd": "~/fallback-dir"},
    {"name": "empty-no-cwd", "worktree": ""}
  ]
}
EOF
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3114-empty: auto-heal exits $rc"; }
grep -Fq -- "--title empty-with-cwd --json --worktree path:${expected_home}/fallback-dir" "$FAKE_STATE/orca.log" || { cat "$FAKE_STATE/orca.log" >&2; fail "3114-empty: empty worktree did not fall back to expanded path:{cwd}"; }
grep -Fxq -- "terminal create --keep-open --title empty-no-cwd --json" "$FAKE_STATE/orca.log" || { cat "$FAKE_STATE/orca.log" >&2; fail "3114-empty: empty worktree without cwd should omit --worktree"; }
if grep -Fq '~' "$FAKE_STATE/orca.log"; then cat "$FAKE_STATE/orca.log" >&2; fail "3114-empty: literal ~ passed to orca"; fi

# 5. Malformed path: entries: fall back to path:{cwd} when cwd is set, or fail cleanly without calling orca.
reset_fake
rm -f "$tmp/state/state.json"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "terminals": [
    {"name": "malformed-with-cwd", "worktree": "path:", "cwd": "~/fallback-dir"},
    {"name": "malformed-space-tilde-with-cwd", "worktree": "path: ~/example", "cwd": "/tmp/fallback-abs"}
  ]
}
EOF
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3114-malformed-cwd: auto-heal exits $rc"; }
grep -Fq -- "--title malformed-with-cwd --json --worktree path:${expected_home}/fallback-dir" "$FAKE_STATE/orca.log" || { cat "$FAKE_STATE/orca.log" >&2; fail "3114-malformed-cwd: path: did not fall back to path:{cwd}"; }
grep -Fq -- "--title malformed-space-tilde-with-cwd --json --worktree path:/tmp/fallback-abs" "$FAKE_STATE/orca.log" || { cat "$FAKE_STATE/orca.log" >&2; fail "3114-malformed-cwd: path: ~/... did not fall back to path:{cwd}"; }
if grep -Fq '~' "$FAKE_STATE/orca.log"; then cat "$FAKE_STATE/orca.log" >&2; fail "3114-malformed-cwd: literal ~ passed to orca"; fi

reset_fake
rm -f "$tmp/state/state.json"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "terminals": [
    {"name": "malformed-no-cwd", "worktree": "path:"},
    {"name": "malformed-spaces-no-cwd", "worktree": "path:   "},
    {"name": "bad-tilde-user", "worktree": "path:~no_such_user_3114_xyz/example"},
    {"name": "bad-bare-tilde-user", "worktree": "~no_such_user_3114_xyz/example"},
    {"name": "bad-cwd-tilde-user", "worktree": "", "cwd": "~no_such_user_3114_xyz/example"}
  ]
}
EOF
run_check --auto-heal --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3114-malformed-nocwd: expected exit 1 (got $rc)"; }
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log" || true)" = 0 ] || { cat "$FAKE_STATE/orca.log" >&2; fail "3114-malformed-nocwd: orca terminal create must not be called for malformed/unexpanded worktree"; }
if grep -Fq '~' "$FAKE_STATE/orca.log"; then cat "$FAKE_STATE/orca.log" >&2; fail "3114-malformed-nocwd: literal ~ passed to orca"; fi
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by = {h["target"]: h for h in d["heals"]}
for name in ("malformed-no-cwd", "malformed-spaces-no-cwd", "bad-tilde-user", "bad-bare-tilde-user", "bad-cwd-tilde-user"):
    assert name in by and by[name]["status"] == "failed", (name, by.get(name))
    assert by[name]["detail"], by[name]
' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "3114-malformed-nocwd: expected failed heal with clear detail"; }
no_leak 3114-tilde-worktree

# --- Issue #3379: advance log_offsets after verified auto-heal of linked terminal/launchagent faults.
seed_log_heal_attempt() {
  local target=$1
  python3 - "$tmp/state/state.json" "$target" <<'PY'
import hashlib, json, os, sys
path, target = sys.argv[1], sys.argv[2]
fp = hashlib.sha256(f"test-host:log:{target}:no_sender_terminal".encode("utf-8")).hexdigest()[:16]
doc = {"schema": 1, "active": {}, "heal_attempts": {fp: {"kind": "log", "target": target, "code": "no_sender_terminal", "status": "failed", "attempted_at": "2026-12-31T00:00:00Z"}}, "log_offsets": {}, "log_terminal_state": {}}
os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w", encoding="utf-8") as f:
    json.dump(doc, f)
PY
}

# 1. Terminal heal recovers a linked log whose own no_sender_terminal attempt was already capped.
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.support-ticket-relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.support-ticket-relay"
printf 'fatal: no_sender_terminal\n' > "$FAKE_STATE/logs/ticket-relay.log"
touch_epoch "$FAKE_STATE/logs/ticket-relay.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.support-ticket-relay", "require_running": true}
  ],
  "logs": [
    {"name": "support-ticket-relay", "path": "$FAKE_STATE/logs/ticket-relay.log", "max_age_seconds": 900, "tail_lines": 50, "sender_terminal": "app-support-relay", "launchagent": "com.example.support-ticket-relay"}
  ],
  "terminals": [
    {"name": "app-support-relay", "worktree": "path:/tmp/example", "launchagent": "com.example.support-ticket-relay"}
  ]
}
EOF
seed_log_heal_attempt "support-ticket-relay"
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3379-terminal: verified terminal heal should advance log offset and exit 0 (got $rc)"; }
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || fail "3379-terminal: expected 1 terminal create"
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || fail "3379-terminal: expected 1 kickstart"
python3 - "$tmp/state/state.json" "$FAKE_STATE/logs/ticket-relay.log" <<'PY' || fail "3379-terminal: log_offsets not advanced to current size/inode"
import json, os, sys
st = os.stat(sys.argv[2])
s = json.load(open(sys.argv[1]))
lo = s["log_offsets"]["support-ticket-relay"]
assert lo["offset"] == st.st_size, (lo, st.st_size)
assert lo["inode"] == st.st_ino, (lo, st.st_ino)
assert lo["recovered_at"] and lo["reason"] == "auto_heal", lo
PY
run_check --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3379-terminal: next pass should stay healthy (got $rc)"; }
grep -Fq '"status": "healthy"' "$tmp/stdout" || fail "3379-terminal: next pass status not healthy"

# 2. LaunchAgent kickstart heal recovers a linked log whose own no_sender_terminal attempt was already capped.
reset_fake
rm -f "$tmp/state/state.json"
printf '%s 0 com.example.support-ticket-relay\n' '-' > "$FAKE_STATE/launchctl.list"
printf 'state = not running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.support-ticket-relay"
echo '{"ok":true,"result":{"terminals":[{"handle":"term_existing","title":"app-support-relay","connected":true}],"truncated":false}}' > "$FAKE_STATE/orca.terminals.json"
printf 'fatal: no_sender_terminal\n' > "$FAKE_STATE/logs/ticket-relay.log"
touch_epoch "$FAKE_STATE/logs/ticket-relay.log" "$SUPPORT_BOT_HEALTH_NOW"
seed_log_heal_attempt "support-ticket-relay"
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3379-launchagent: verified kickstart heal should advance log offset and exit 0 (got $rc)"; }
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || fail "3379-launchagent: expected 1 kickstart"
python3 - "$tmp/state/state.json" "$FAKE_STATE/logs/ticket-relay.log" <<'PY' || fail "3379-launchagent: log_offsets not advanced to current size/inode"
import json, os, sys
st = os.stat(sys.argv[2])
lo = json.load(open(sys.argv[1]))["log_offsets"]["support-ticket-relay"]
assert lo["offset"] == st.st_size and lo["inode"] == st.st_ino, (lo, st.st_size, st.st_ino)
PY
run_check --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3379-launchagent: next pass should stay healthy (got $rc)"; }

# 3. pass failed on the same line as no_sender_terminal clears after verified heal; a later standalone pass failed still fires P1.
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.support-ticket-relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.support-ticket-relay"
printf 'pass failed: no_sender_terminal\n' > "$FAKE_STATE/logs/ticket-relay.log"
touch_epoch "$FAKE_STATE/logs/ticket-relay.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3379-same-line: verified heal should clear pass failed on no_sender_terminal line (got $rc)"; }
python3 - "$tmp/state/state.json" "$FAKE_STATE/logs/ticket-relay.log" <<'PY' || fail "3379-same-line: expected log-wide offset advance"
import json, os, sys
st = os.stat(sys.argv[2])
lo = json.load(open(sys.argv[1]))["log_offsets"]["support-ticket-relay"]
assert lo["offset"] == st.st_size and lo["inode"] == st.st_ino, (lo, st.st_size)
assert "patterns" not in lo, lo
PY
run_check --json
[ "$rc" = 0 ] || fail "3379-same-line: next pass should stay healthy"
printf 'pass failed: upstream timeout\n' >> "$FAKE_STATE/logs/ticket-relay.log"
touch_epoch "$FAKE_STATE/logs/ticket-relay.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || fail "3379-same-line: new standalone pass failed after heal must fire P1"
grep -Fq '"code": "pass failed"' "$tmp/stdout" || fail "3379-same-line: missing new pass failed fault"

# 4. Log linked only via launchagent advances when a terminal configured for that launchagent heals.
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.support-ticket-relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.support-ticket-relay"
printf 'fatal: no_sender_terminal\n' > "$FAKE_STATE/logs/ticket-relay.log"
touch_epoch "$FAKE_STATE/logs/ticket-relay.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.support-ticket-relay", "require_running": true}
  ],
  "logs": [
    {"name": "support-ticket-relay", "path": "$FAKE_STATE/logs/ticket-relay.log", "max_age_seconds": 900, "tail_lines": 50, "launchagent": "com.example.support-ticket-relay"}
  ],
  "terminals": [
    {"name": "app-support-relay", "worktree": "path:/tmp/example", "launchagent": "com.example.support-ticket-relay"}
  ]
}
EOF
seed_log_heal_attempt "support-ticket-relay"
run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3379-la-only: expected exit 0 after linked terminal heal (got $rc)"; }
python3 - "$tmp/state/state.json" "$FAKE_STATE/logs/ticket-relay.log" <<'PY' || fail "3379-la-only: log_offsets not advanced"
import json, os, sys
st = os.stat(sys.argv[2])
lo = json.load(open(sys.argv[1]))["log_offsets"]["support-ticket-relay"]
assert lo["offset"] == st.st_size and lo["inode"] == st.st_ino, (lo, st.st_size)
PY

# 5. Negative path: new no_sender_terminal appended during heal keeps P1 and does NOT advance offset.
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.support-ticket-relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.support-ticket-relay"
printf 'fatal: no_sender_terminal before heal\n' > "$FAKE_STATE/logs/ticket-relay.log"
touch_epoch "$FAKE_STATE/logs/ticket-relay.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.support-ticket-relay", "require_running": true}
  ],
  "logs": [
    {"name": "support-ticket-relay", "path": "$FAKE_STATE/logs/ticket-relay.log", "max_age_seconds": 900, "tail_lines": 50, "sender_terminal": "app-support-relay", "launchagent": "com.example.support-ticket-relay"}
  ],
  "terminals": [
    {"name": "app-support-relay", "worktree": "path:/tmp/example", "launchagent": "com.example.support-ticket-relay"}
  ]
}
EOF
cat > "$tmp/bin/orca-append" <<'EOF'
#!/usr/bin/env bash
rc=0
"$FAKE_ORIG_ORCA" "$@" || rc=$?
if [ "$1 $2" = "terminal create" ] && [ "$rc" = 0 ]; then
  printf 'fatal: no_sender_terminal after heal\n' >> "$FAKE_APPEND_LOG"
fi
exit "$rc"
EOF
chmod +x "$tmp/bin/orca-append"
seed_log_heal_attempt "support-ticket-relay"
FAKE_ORIG_ORCA="$tmp/bin/orca" FAKE_APPEND_LOG="$FAKE_STATE/logs/ticket-relay.log" SUPPORT_BOT_HEALTH_ORCA="$tmp/bin/orca-append" run_check --auto-heal --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3379-neg-new-nst: new fatal after heal must keep exit 1 (got $rc)"; }
python3 - "$tmp/state/state.json" <<'PY' || fail "3379-neg-new-nst: offset advanced despite new fatal line after heal"
import json, sys
assert "support-ticket-relay" not in json.load(open(sys.argv[1])).get("log_offsets", {})
PY
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "3379-neg-new-nst: next pass must remain P1"
grep -Fq '"heal_class": "escalate"' "$tmp/stdout" || fail "3379-neg-new-nst: next pass must escalate"
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || fail "3379-neg-new-nst: duplicate terminal created"

# 6. Negative path: new standalone pass failed appended during heal keeps pass failed P1 and offset at 0.
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.support-ticket-relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.support-ticket-relay"
printf 'pass failed: no_sender_terminal\n' > "$FAKE_STATE/logs/ticket-relay.log"
touch_epoch "$FAKE_STATE/logs/ticket-relay.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/bin/orca-append-pf" <<'EOF'
#!/usr/bin/env bash
rc=0
"$FAKE_ORIG_ORCA" "$@" || rc=$?
if [ "$1 $2" = "terminal create" ] && [ "$rc" = 0 ]; then
  printf 'pass failed: db unreachable\n' >> "$FAKE_APPEND_LOG"
fi
exit "$rc"
EOF
chmod +x "$tmp/bin/orca-append-pf"
FAKE_ORIG_ORCA="$tmp/bin/orca" FAKE_APPEND_LOG="$FAKE_STATE/logs/ticket-relay.log" SUPPORT_BOT_HEALTH_ORCA="$tmp/bin/orca-append-pf" run_check --auto-heal --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3379-neg-new-pf: new pass failed during heal must keep exit 1 (got $rc)"; }
grep -Fq '"code": "pass failed"' "$tmp/stdout" || { cat "$tmp/stdout" >&2; fail "3379-neg-new-pf: missing pass failed P1"; }
python3 - "$tmp/state/state.json" <<'PY' || fail "3379-neg-new-pf: log-wide offset should stay 0 when pass failed remains"
import json, sys
lo = json.load(open(sys.argv[1])).get("log_offsets", {}).get("support-ticket-relay", {})
assert lo.get("offset", 0) == 0, lo
PY
no_leak 3379-offset-on-heal

# --- Issue #3555: pass failed streak filter (< 3 in a row ignored for pass failed only).
# 1. Three door_unreachable lines ending in "1 in a row" (and "2 in a row") report ok with no P1.
reset_fake
rm -f "$tmp/state/state.json"
printf 'support-ticket: pass failed, door_unreachable, 1 in a row\nsupport-ticket: pass failed, door_unreachable, 1 in a row\nsupport-ticket: pass failed, door_unreachable, 1 in a row\n' > "$FAKE_STATE/logs/relay-streak.log"
touch_epoch "$FAKE_STATE/logs/relay-streak.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "logs": [
    {"name": "relay-streak", "path": "$FAKE_STATE/logs/relay-streak.log", "max_age_seconds": 900, "tail_lines": 50}
  ]
}
EOF
run_check --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3555-below3: three 1-in-a-row lines should exit 0 (got $rc)"; }
python3 - "$tmp/stdout" <<'PY' || fail "3555-below3: expected healthy log check with zero faults"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["status"] == "healthy", d
assert d["faults"] == [], d["faults"]
assert [(c["kind"], c["target"], c["level"]) for c in d["checks"]] == [("log", "relay-streak", "ok")], d["checks"]
PY

printf 'support-ticket: pass failed, door_unreachable, 2 in a row\n' >> "$FAKE_STATE/logs/relay-streak.log"
touch_epoch "$FAKE_STATE/logs/relay-streak.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3555-2inrow: 2 in a row should exit 0 (got $rc)"; }

# 2. A line ending in "3 in a row" raises P1 pass failed.
printf 'support-ticket: pass failed, door_unreachable, 3 in a row\n' >> "$FAKE_STATE/logs/relay-streak.log"
touch_epoch "$FAKE_STATE/logs/relay-streak.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3555-3inrow: 3 in a row should exit 1 (got $rc)"; }
python3 - "$tmp/stdout" <<'PY' || fail "3555-3inrow: expected exactly one P1 pass failed fault"
import json, sys
d = json.load(open(sys.argv[1]))
assert [(f["level"], f["code"]) for f in d["faults"]] == [("P1", "pass failed")], d["faults"]
assert "(1x in last 50 lines)" in d["faults"][0]["detail"], d["faults"]
PY

# 3. A pass failed line with no count (or invalid 0/-1 count) still raises P1 on the first line.
for line in "support-ticket: pass failed, door_unreachable" "support-ticket: pass failed, door_unreachable, 0 in a row" "support-ticket: pass failed, door_unreachable, -1 in a row"; do
  printf '%s\n' "$line" > "$FAKE_STATE/logs/relay-streak.log"
  touch_epoch "$FAKE_STATE/logs/relay-streak.log" "$SUPPORT_BOT_HEALTH_NOW"
  run_check --json
  [ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3555-nocount ($line): should exit 1 (got $rc)"; }
  grep -Fq '"code": "pass failed"' "$tmp/stdout" || fail "3555-nocount ($line): missing pass failed fault"
done

# 4. Negative path: "pass failed, no_sender_terminal, 1 in a row" still raises no_sender_terminal (not pass failed).
printf 'support-ticket: pass failed, no_sender_terminal, 1 in a row\n' > "$FAKE_STATE/logs/relay-streak.log"
touch_epoch "$FAKE_STATE/logs/relay-streak.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3555-nst-1inrow: should exit 1 (got $rc)"; }
python3 - "$tmp/stdout" <<'PY' || fail "3555-nst-1inrow: expected only no_sender_terminal fault"
import json, sys
d = json.load(open(sys.argv[1]))
assert [(f["level"], f["code"]) for f in d["faults"]] == [("P1", "no_sender_terminal")], d["faults"]
PY

# 5. Negative path: another fatal pattern beside a 1-in-a-row line still raises P1.
printf 'support-ticket: pass failed, door_unreachable, 1 in a row\npassword authentication failed\n' > "$FAKE_STATE/logs/relay-streak.log"
touch_epoch "$FAKE_STATE/logs/relay-streak.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3555-cooccur: should exit 1 (got $rc)"; }
python3 - "$tmp/stdout" <<'PY' || fail "3555-cooccur: expected only password authentication failed fault"
import json, sys
d = json.load(open(sys.argv[1]))
assert [(f["level"], f["code"]) for f in d["faults"]] == [("P1", "password authentication failed")], d["faults"]
PY

# 6. Post-heal recovery check applies the same filter: a 1-in-a-row line appended during heal does not block recovery,
#    while a 3-in-a-row line appended during heal keeps pass failed P1 and holds log-wide offset at 0.
reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.support-ticket-relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.support-ticket-relay"
printf 'support-ticket: pass failed, no_sender_terminal, 1 in a row\n' > "$FAKE_STATE/logs/ticket-relay.log"
touch_epoch "$FAKE_STATE/logs/ticket-relay.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.support-ticket-relay", "require_running": true}
  ],
  "logs": [
    {"name": "support-ticket-relay", "path": "$FAKE_STATE/logs/ticket-relay.log", "max_age_seconds": 900, "tail_lines": 50, "sender_terminal": "app-support-relay", "launchagent": "com.example.support-ticket-relay"}
  ],
  "terminals": [
    {"name": "app-support-relay", "worktree": "path:/tmp/example", "launchagent": "com.example.support-ticket-relay"}
  ]
}
EOF
cat > "$tmp/bin/orca-append-1inrow" <<'EOF'
#!/usr/bin/env bash
rc=0
"$FAKE_ORIG_ORCA" "$@" || rc=$?
if [ "$1 $2" = "terminal create" ] && [ "$rc" = 0 ]; then
  printf 'support-ticket: pass failed, door_unreachable, 1 in a row\n' >> "$FAKE_APPEND_LOG"
fi
exit "$rc"
EOF
chmod +x "$tmp/bin/orca-append-1inrow"
FAKE_ORIG_ORCA="$tmp/bin/orca" FAKE_APPEND_LOG="$FAKE_STATE/logs/ticket-relay.log" SUPPORT_BOT_HEALTH_ORCA="$tmp/bin/orca-append-1inrow" run_check --auto-heal --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3555-heal-1inrow: transient 1 in a row during heal should not block recovery (got $rc)"; }

reset_fake
rm -f "$tmp/state/state.json"
printf '100 0 com.example.support-ticket-relay\n' > "$FAKE_STATE/launchctl.list"
printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.support-ticket-relay"
printf 'support-ticket: pass failed, no_sender_terminal, 1 in a row\n' > "$FAKE_STATE/logs/ticket-relay.log"
touch_epoch "$FAKE_STATE/logs/ticket-relay.log" "$SUPPORT_BOT_HEALTH_NOW"
cat > "$tmp/bin/orca-append-3inrow" <<'EOF'
#!/usr/bin/env bash
rc=0
"$FAKE_ORIG_ORCA" "$@" || rc=$?
if [ "$1 $2" = "terminal create" ] && [ "$rc" = 0 ]; then
  printf 'support-ticket: pass failed, door_unreachable, 3 in a row\n' >> "$FAKE_APPEND_LOG"
fi
exit "$rc"
EOF
chmod +x "$tmp/bin/orca-append-3inrow"
FAKE_ORIG_ORCA="$tmp/bin/orca" FAKE_APPEND_LOG="$FAKE_STATE/logs/ticket-relay.log" SUPPORT_BOT_HEALTH_ORCA="$tmp/bin/orca-append-3inrow" run_check --auto-heal --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3555-heal-3inrow: 3 in a row during heal must keep pass failed P1 (got $rc)"; }
grep -Fq '"code": "pass failed"' "$tmp/stdout" || fail "3555-heal-3inrow: missing pass failed P1"
python3 - "$tmp/state/state.json" <<'PY' || fail "3555-heal-3inrow: log-wide offset must stay 0"
import json, sys
lo = json.load(open(sys.argv[1])).get("log_offsets", {}).get("support-ticket-relay", {})
assert lo.get("offset", 0) == 0, lo
PY
no_leak 3555-pass-failed-streak

# --- Issue #3605: later terminal recovery clears same-line pass failed alongside no_sender_terminal.
later_recovery_setup() {
  local log_content=$1
  reset_fake
  rm -f "$tmp/state/state.json"
  printf '100 0 com.example.project-a.relay\n' > "$FAKE_STATE/launchctl.list"
  printf 'state = running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.project-a.relay"
  printf '%s' "$log_content" > "$FAKE_STATE/logs/later-rec.log"
  touch_epoch "$FAKE_STATE/logs/later-rec.log" "$SUPPORT_BOT_HEALTH_NOW"
  cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.project-a.relay", "require_running": true}
  ],
  "logs": [
    {"name": "later-rec", "path": "$FAKE_STATE/logs/later-rec.log", "max_age_seconds": 900, "tail_lines": 50, "sender_terminal": "project-a-sender", "launchagent": "com.example.project-a.relay"}
  ],
  "terminals": [
    {"name": "project-a-sender", "worktree": "path:/tmp/example", "launchagent": "com.example.project-a.relay"}
  ]
}
EOF
}

# 1. Terminal absent -> comes back with healthy LaunchAgent and no newer error: same-line pass failed clears too.
later_recovery_setup $'pass failed: no_sender_terminal\n'
run_check --alert --json
[ "$rc" = 1 ] || fail "3605-same-line: run 1 (terminal absent) should exit 1 (got $rc)"
python3 - "$tmp/stdout" "$tmp/state/state.json" <<'PY' || fail "3605-same-line: run 1 expected both faults and was_absent"
import json, sys
codes = {f["code"] for f in json.load(open(sys.argv[1]))["faults"]}
assert {"no_sender_terminal", "pass failed", "terminal_missing"} <= codes, codes
ts = json.load(open(sys.argv[2]))["log_terminal_state"]["later-rec"]
assert ts["was_absent"] is True, ts
PY
echo '{"ok":true,"result":{"terminals":[{"handle":"term_restored","title":"project-a-sender","connected":true}],"truncated":false}}' > "$FAKE_STATE/orca.terminals.json"
run_check --alert --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3605-same-line: later recovery should clear same-line pass failed and exit 0 (got $rc)"; }
python3 - "$tmp/stdout" "$tmp/state/state.json" "$FAKE_STATE/logs/later-rec.log" <<'PY' || fail "3605-same-line: expected healthy status and log-wide offset"
import json, os, sys
d = json.load(open(sys.argv[1]))
assert d["status"] == "healthy" and d["faults"] == [], d
assert any(c["kind"] == "log" and c["target"] == "later-rec" and c["level"] == "ok" for c in d["checks"]), d["checks"]
st = os.stat(sys.argv[3])
lo = json.load(open(sys.argv[2]))["log_offsets"]["later-rec"]
assert lo["offset"] == st.st_size and lo["inode"] == st.st_ino and lo["reason"] == "terminal_recovered", lo
assert "patterns" not in lo, lo
PY
run_check --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3605-same-line: next run should stay healthy (got $rc)"; }

# 2. Negative path: a new error line after the recovery raises P1 again.
printf 'pass failed: upstream timeout\n' >> "$FAKE_STATE/logs/later-rec.log"
touch_epoch "$FAKE_STATE/logs/later-rec.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3605-new-error: new error after recovery must exit 1 (got $rc)"; }
python3 - "$tmp/stdout" <<'PY' || fail "3605-new-error: expected P1 pass failed"
import json, sys
assert [(f["level"], f["code"]) for f in json.load(open(sys.argv[1]))["faults"]] == [("P1", "pass failed")]
PY

# 3. Negative path: a pass failed line with another cause stays P1.
later_recovery_setup $'pass failed: no_sender_terminal\npass failed: upstream timeout\n'
run_check --alert --json
[ "$rc" = 1 ] || fail "3605-other-cause: run 1 should exit 1 (got $rc)"
echo '{"ok":true,"result":{"terminals":[{"handle":"term_restored","title":"project-a-sender","connected":true}],"truncated":false}}' > "$FAKE_STATE/orca.terminals.json"
run_check --alert --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3605-other-cause: other pass failed must keep exit 1 (got $rc)"; }
python3 - "$tmp/stdout" "$tmp/state/state.json" <<'PY' || fail "3605-other-cause: expected pass failed P1 and only no_sender_terminal cleared"
import json, sys
codes = {f["code"] for f in json.load(open(sys.argv[1]))["faults"]}
assert codes == {"pass failed"}, codes
lo = json.load(open(sys.argv[2]))["log_offsets"]["later-rec"]
assert lo["offset"] == 0 and sorted(lo["patterns"]) == ["no_sender_terminal"], lo
PY
run_check --json
[ "$rc" = 1 ] || fail "3605-other-cause: next run must keep pass failed P1"
grep -Fq '"code": "pass failed"' "$tmp/stdout" || fail "3605-other-cause: missing pass failed on next run"

# 4. Negative path: a 401 in the same log stays P1, and only no_sender_terminal is cleared.
later_recovery_setup $'pass failed: no_sender_terminal\nupstream returned error: 401\n'
run_check --alert --json
[ "$rc" = 1 ] || fail "3605-401: run 1 should exit 1 (got $rc)"
echo '{"ok":true,"result":{"terminals":[{"handle":"term_restored","title":"project-a-sender","connected":true}],"truncated":false}}' > "$FAKE_STATE/orca.terminals.json"
run_check --alert --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "3605-401: co-occurring 401 must keep exit 1 (got $rc)"; }
python3 - "$tmp/stdout" "$tmp/state/state.json" <<'PY' || fail "3605-401: expected 401 P1 and only no_sender_terminal cleared"
import json, sys
codes = {f["code"] for f in json.load(open(sys.argv[1]))["faults"]}
assert "no_sender_terminal" not in codes, codes
assert {"returned error: 401", "pass failed"} == codes, codes
lo = json.load(open(sys.argv[2]))["log_offsets"]["later-rec"]
assert lo["offset"] == 0 and sorted(lo["patterns"]) == ["no_sender_terminal"], lo
PY
run_check --json
[ "$rc" = 1 ] || fail "3605-401: next run must keep 401 P1"
python3 - "$tmp/stdout" <<'PY' || fail "3605-401: next run expected 401 and pass failed without no_sender_terminal"
import json, sys
codes = {f["code"] for f in json.load(open(sys.argv[1]))["faults"]}
assert "no_sender_terminal" not in codes and "returned error: 401" in codes, codes
PY
no_leak 3605-later-recovery

echo "PASS: support-bot-health"
