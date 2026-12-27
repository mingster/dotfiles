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
    plist="$3"
    label=$(basename "$plist" .plist)
    printf '123 0 %s\n' "$label" >> "$FAKE_STATE/launchctl.list"
    printf 'state = running\nruns = 1\nlast exit code = 0\nproperties = keepalive | runatload\n' > "$FAKE_STATE/launchctl.print.$label"
    echo "secret=$PLANTED_SECRET_VALUE_987654"
    exit 0
    ;;
  kickstart)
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
[ "$rc" = 1 ] || fail "(b) old log line should stay reported until relay writes fresh line"
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || { cat "$FAKE_STATE/orca.log" >&2; fail "(b) terminal create not called exactly once"; }
grep -Fq -- '--keep-open' "$FAKE_STATE/orca.log" || fail "(b) missing --keep-open on terminal create"
[ "$(grep -c '^kickstart ' "$FAKE_STATE/launchctl.log")" = 1 ] || { cat "$FAKE_STATE/launchctl.log" >&2; fail "(b) kickstart not called exactly once"; }
# Second run sees terminal already live; must not create a duplicate tab.
run_check --auto-heal --json
[ "$(grep -c '^terminal create ' "$FAKE_STATE/orca.log")" = 1 ] || { cat "$FAKE_STATE/orca.log" >&2; fail "(b) duplicate terminal created on run 2"; }
no_leak no-sender-terminal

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

echo "PASS: support-bot-health"
