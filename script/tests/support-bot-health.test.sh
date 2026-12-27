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
[ "$rc" = 1 ] || fail "(b) run 1 should report deferred until next scan"
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || { cat "$FAKE_STATE/orca.log" >&2; fail "(b) terminal create not called exactly once"; }
grep -Fq -- '--keep-open' "$FAKE_STATE/orca.log" || fail "(b) missing --keep-open on terminal create"
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || { cat "$FAKE_STATE/launchctl.log" >&2; fail "(b) kickstart not called exactly once"; }
# Second run with a new fatal line appended sees terminal already live AND fingerprint in heal_attempts; must not duplicate tab OR kickstart again.
printf 'fatal: no_sender_terminal password=%s\n' "$secret" >> "$FAKE_STATE/logs/relay.log"
touch_epoch "$FAKE_STATE/logs/relay.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --auto-heal --json
[ "$rc" = 1 ] || fail "(b) run 2 with new fatal line should still exit 1"
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || { cat "$FAKE_STATE/orca.log" >&2; fail "(b) duplicate terminal created on run 2"; }
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || { cat "$FAKE_STATE/launchctl.log" >&2; fail "(b) relay kickstarted again on run 2"; }
grep -Fq '"heal_class": "escalate"' "$tmp/stdout" || fail "(b) run 2 should report escalate after single attempt"
no_leak no-sender-terminal

# No new fatal lines (quiet fixed relay) clears the fault and prunes heal_attempts so a future incident can heal again.
run_check --auto-heal --json
[ "$rc" = 0 ] || fail "(b2) quiet healthy relay should exit 0"
python3 -c 'import json, sys; d=json.load(open(sys.argv[1])); assert d["heal_attempts"] == {}, d["heal_attempts"]; assert any("recovered_at" in v for v in d["log_cursors"].values()), d["log_cursors"]' "$tmp/state/state.json" || fail "(b2) heal_attempts not cleared or recovered_at missing on recovery"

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

# Run 2 with the bot still emitting 401 and keychain still missing: ZERO new alerts and ZERO new gh issues.
printf 'upstream returned error: 401 bearer %s\n' "$secret" >> "$FAKE_STATE/logs/prod.log"
touch_epoch "$FAKE_STATE/logs/prod.log" "$SUPPORT_BOT_HEALTH_NOW"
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

# --- Log-tail latch (#3084): real stateful logtail cursor (no hand-editing state.json).
#     Run 1 detects fatal error and saves offset=EOF; run 2 with no new lines clears cleanly;
#     run 3 healthy line advances offset; run 4 new fatal line fires P1 immediately;
#     truncation/rotation and inode replacement reset offset to 0 and clear recovered_at.
reset_fake
rm -f "$tmp/state/state.json"
printf 'returned error: 401 bearer %s\n' "$secret" > "$FAKE_STATE/logs/quiet.log"
touch_epoch "$FAKE_STATE/logs/quiet.log" "$SUPPORT_BOT_HEALTH_NOW"
quiet_size=$(wc -c < "$FAKE_STATE/logs/quiet.log" | tr -d ' ')
quiet_abs=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$FAKE_STATE/logs/quiet.log")
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "logs": [
    {"name": "quiet-bot", "path": "$FAKE_STATE/logs/quiet.log", "max_age_seconds": 900, "tail_lines": 50}
  ]
}
EOF
# Run 1 (no cursor yet): old 401 triggers P1, fires 1 alert, and automatically saves offset=EOF (no recovered_at).
run_check --alert --json
[ "$rc" = 1 ] || fail "latch run 1 should exit 1"
grep -Fq '"code": "returned error: 401"' "$tmp/stdout" || fail "latch run 1 missing 401 fault"
[ "$(grep -c '"event": "alert"' "$FAKE_STATE/alerts.jsonl")" = 1 ] || fail "latch run 1 should send 1 alert"
python3 -c '
import json, sys
c = json.load(open(sys.argv[1]))["log_cursors"][sys.argv[2]]
assert c["offset"] == int(sys.argv[3]), c
assert "updated_at" in c and "inode" in c, c
assert "recovered_at" not in c, c
' "$tmp/state/state.json" "$quiet_abs" "$quiet_size" || fail "latch run 1 did not save cursor offset=EOF automatically"

# Run 2: quiet-when-healthy bot wrote NOTHING since run 1 -> clears cleanly with NO hand-editing of state.json!
run_check --alert --json
[ "$rc" = 0 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "latch run 2 (quiet after fix) exits $rc"; }
[ "$(grep -c '"event": "recovery"' "$FAKE_STATE/alerts.jsonl")" = 1 ] || fail "latch run 2 did not emit recovery notice"
python3 -c '
import json, sys
c = json.load(open(sys.argv[1]))["log_cursors"][sys.argv[2]]
assert c["offset"] == int(sys.argv[3]), c
assert c.get("recovered_at"), c
' "$tmp/state/state.json" "$quiet_abs" "$quiet_size" || fail "latch run 2 did not record recovered_at on clean transition"
no_leak latch-quiet

# Run 3: healthy line appended after recovery -> still ok, offset advances, recovered_at preserved.
printf 'healthy poll ok\n' >> "$FAKE_STATE/logs/quiet.log"
touch_epoch "$FAKE_STATE/logs/quiet.log" "$SUPPORT_BOT_HEALTH_NOW"
new_size=$(wc -c < "$FAKE_STATE/logs/quiet.log" | tr -d ' ')
run_check --alert --json
[ "$rc" = 0 ] || fail "latch run 3 (healthy line after recovery) exits $rc"
python3 -c '
import json, sys
c = json.load(open(sys.argv[1]))["log_cursors"][sys.argv[2]]
assert c["offset"] == int(sys.argv[3]), c
assert c.get("recovered_at"), c
' "$tmp/state/state.json" "$quiet_abs" "$new_size" || fail "latch cursor did not advance on healthy write"

# Negative path 1: brand-new fatal line appended after recovery fires P1 immediately and clears recovered_at.
printf 'returned error: 401\n' >> "$FAKE_STATE/logs/quiet.log"
touch_epoch "$FAKE_STATE/logs/quiet.log" "$SUPPORT_BOT_HEALTH_NOW"
after_fatal_size=$(wc -c < "$FAKE_STATE/logs/quiet.log" | tr -d ' ')
run_check --alert --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "latch run 4 (new 401 after recovery) exits $rc"; }
grep -Fq '"code": "returned error: 401"' "$tmp/stdout" || fail "latch run 4 did not fire P1 for new 401"
[ "$(grep -c '"event": "alert"' "$FAKE_STATE/alerts.jsonl")" = 2 ] || fail "latch run 4 did not emit new alert"
python3 -c '
import json, sys
c = json.load(open(sys.argv[1]))["log_cursors"][sys.argv[2]]
assert c["offset"] == int(sys.argv[3]), c
assert "recovered_at" not in c, c
' "$tmp/state/state.json" "$quiet_abs" "$after_fatal_size" || fail "latch run 4 did not advance offset or clear recovered_at"
no_leak latch-new-fatal

# Run 4b: quiet again after run 4 -> recovers cleanly again (2 recovery notices total).
run_check --alert --json
[ "$rc" = 0 ] || fail "latch run 4b (quiet after second fix) exits $rc"
[ "$(grep -c '"event": "recovery"' "$FAKE_STATE/alerts.jsonl")" = 2 ] || fail "latch run 4b did not emit second recovery notice"
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["log_cursors"][sys.argv[2]].get("recovered_at")' \
  "$tmp/state/state.json" "$quiet_abs" || fail "latch run 4b missing recovered_at"

# Negative path 2: read-only scan after log truncation resets offset to 0 and clears recovered_at.
printf 'pass failed\n' > "$FAKE_STATE/logs/quiet.log"
touch_epoch "$FAKE_STATE/logs/quiet.log" "$SUPPORT_BOT_HEALTH_NOW"
trunc_size=$(wc -c < "$FAKE_STATE/logs/quiet.log" | tr -d ' ')
[ "$trunc_size" -lt "$after_fatal_size" ] || fail "test setup: truncated file must be smaller than saved offset"
run_check --json
[ "$rc" = 1 ] || { cat "$tmp/stdout" "$tmp/stderr" >&2; fail "latch truncation fatal line exits $rc"; }
grep -Fq '"code": "pass failed"' "$tmp/stdout" || fail "latch truncation did not reset offset to 0 and detect fatal line"
python3 -c '
import json, sys
c = json.load(open(sys.argv[1]))["log_cursors"][sys.argv[2]]
assert c["offset"] == 0, c
assert "recovered_at" not in c, c
' "$tmp/state/state.json" "$quiet_abs" || fail "latch truncation did not persist reset offset 0 and clear recovered_at"

# Stateful run after truncation advances offset to new small file size and clears on next quiet scan.
run_check --alert --json
[ "$rc" = 1 ] || fail "latch truncation stateful run exits $rc"
grep -Fq '"code": "pass failed"' "$tmp/stdout" || fail "latch truncation stateful run missed fatal line"
run_check --alert --json
[ "$rc" = 0 ] || fail "latch truncation quiet follow-up did not clear"
python3 -c '
import json, sys
c = json.load(open(sys.argv[1]))["log_cursors"][sys.argv[2]]
assert c["offset"] == int(sys.argv[3]), c
assert c.get("recovered_at"), c
' "$tmp/state/state.json" "$quiet_abs" "$trunc_size" || fail "latch truncation follow-up cursor mismatch"

# Negative path 3: inode replacement (logrotate rename) with equal/larger size resets offset to 0 and clears recovered_at.
printf 'pass failed\n' > "$FAKE_STATE/logs/quiet.log.new"
mv "$FAKE_STATE/logs/quiet.log.new" "$FAKE_STATE/logs/quiet.log"
touch_epoch "$FAKE_STATE/logs/quiet.log" "$SUPPORT_BOT_HEALTH_NOW"
run_check --alert --json
[ "$rc" = 1 ] || fail "latch inode replacement did not reset offset to 0 and detect fatal line"
grep -Fq '"code": "pass failed"' "$tmp/stdout" || fail "latch inode replacement missed pass failed"
python3 -c 'import json,sys; assert "recovered_at" not in json.load(open(sys.argv[1]))["log_cursors"][sys.argv[2]]' \
  "$tmp/state/state.json" "$quiet_abs" || fail "latch inode replacement kept stale recovered_at"

# recovered_at timestamp fallback (when offset is absent) skips pre-recovery mtime and catches newer fatal lines.
printf 'returned error: 401\n' > "$FAKE_STATE/logs/tsonly.log"
touch_epoch "$FAKE_STATE/logs/tsonly.log" "$((SUPPORT_BOT_HEALTH_NOW - 60))"
tsonly_abs=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$FAKE_STATE/logs/tsonly.log")
rec_iso=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(float(sys.argv[1])).astimezone().isoformat(timespec="seconds"))' "$SUPPORT_BOT_HEALTH_NOW")
python3 -c '
import json, sys
json.dump({"schema": 1, "active": {}, "heal_attempts": {}, "log_cursors": {sys.argv[2]: {"recovered_at": sys.argv[3]}}}, open(sys.argv[1], "w"))
' "$tmp/state/state.json" "$tsonly_abs" "$rec_iso"
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "logs": [
    {"name": "tsonly", "path": "$FAKE_STATE/logs/tsonly.log", "max_age_seconds": 900, "tail_lines": 50}
  ]
}
EOF
run_check --json
[ "$rc" = 0 ] || fail "recovered_at fallback re-flagged pre-recovery error"
touch_epoch "$FAKE_STATE/logs/tsonly.log" "$((SUPPORT_BOT_HEALTH_NOW + 10))"
run_check --json
[ "$rc" = 1 ] || fail "recovered_at fallback did not flag post-recovery error"

# --- Periodic LaunchAgent plist auto-detection (#3084): StartInterval / StartCalendarInterval default require_running to false.
reset_fake
rm -f "$tmp/state/state.json"
cat > "$FAKE_STATE/plists/com.example.interval.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><!-- periodic --job -->
  <key>Label</key><string>com.example.interval</string>
  <key>StartInterval</key><integer>300</integer>
</dict></plist>
EOF
python3 -c 'import plistlib, sys; plistlib.dump({"Label": "com.example.calendar", "StartCalendarInterval": {"Hour": 4, "Minute": 0}}, open(sys.argv[1], "wb"), fmt=plistlib.FMT_BINARY)' \
  "$FAKE_STATE/plists/com.example.calendar.plist"
cat > "$FAKE_STATE/plists/com.example.interval-fail.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>Label</key><string>com.example.interval-fail</string>
  <key>StartInterval</key><integer>300</integer>
</dict></plist>
EOF
cat > "$FAKE_STATE/plists/com.example.daemon.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>Label</key><string>com.example.daemon</string>
  <key>KeepAlive</key><true/>
</dict></plist>
EOF
printf '%s\n' \
  '- 0 com.example.interval' \
  '- 0 com.example.calendar' \
  '- 2 com.example.interval-fail' \
  '- 0 com.example.daemon' >> "$FAKE_STATE/launchctl.list"
printf 'state = not running\nruns = 5\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.interval"
printf 'state = not running\nruns = 2\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.calendar"
printf 'state = not running\nruns = 3\nlast exit code = 2\n' > "$FAKE_STATE/launchctl.print.com.example.interval-fail"
printf 'state = not running\nruns = 1\nlast exit code = 0\n' > "$FAKE_STATE/launchctl.print.com.example.daemon"

# Without explicit require_running: interval & calendar are ok when idle/exit 0; interval-fail is P1 exit_nonzero; daemon is P1 not_running.
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.interval", "plist": "$FAKE_STATE/plists/com.example.interval.plist"},
    {"label": "com.example.calendar", "plist": "$FAKE_STATE/plists/com.example.calendar.plist"},
    {"label": "com.example.interval-fail", "plist": "$FAKE_STATE/plists/com.example.interval-fail.plist"},
    {"label": "com.example.daemon", "plist": "$FAKE_STATE/plists/com.example.daemon.plist"}
  ]
}
EOF
run_check --json
[ "$rc" = 1 ] || fail "periodic plist auto-detect run exits $rc"
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by = {c["target"]: (c["level"], c["code"]) for c in d["checks"]}
assert by["com.example.interval"] == ("ok", "ok"), by
assert by["com.example.calendar"] == ("ok", "ok"), by
assert by["com.example.interval-fail"] == ("P1", "exit_nonzero"), by
assert by["com.example.daemon"] == ("P1", "not_running"), by
' "$tmp/stdout" || fail "periodic plist auto-detection mismatch"

# Explicit require_running: true overrides StartInterval auto-detection.
cat > "$tmp/config.json" <<EOF
{
  "schema": 1,
  "launchagents": [
    {"label": "com.example.interval", "plist": "$FAKE_STATE/plists/com.example.interval.plist", "require_running": true}
  ]
}
EOF
run_check --json
[ "$rc" = 1 ] || fail "explicit require_running override exits $rc"
grep -Fq '"code": "not_running"' "$tmp/stdout" || fail "explicit require_running: true did not override StartInterval"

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

echo "PASS: support-bot-health"
