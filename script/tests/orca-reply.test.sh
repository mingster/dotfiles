#!/usr/bin/env bash
# Tests for orca-reply.sh: reply to an orchestration message, then nudge the recipient's terminal.
here=$(cd "$(dirname "$0")" && pwd)
script="$here/../orca-reply.sh"
pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat > "$tmp/bin/orca" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$ORCA_LOG"
case "$1 $2" in
  "orchestration reply")
    [ -z "${FAKE_NO_ID:-}" ] || { echo '{"ok":true}'; exit 0; }
    [ -z "${FAKE_REPLY_CONFLICT:-}${FAKE_REPLY_FAIL:-}" ] && { echo '{"ok":true,"result":{"messageId":"msg_new"}}'; exit 0; }
    [ -z "${FAKE_REPLY_CONFLICT:-}" ] || { echo '{"ok":false,"error":{"code":"answer_conflict","message":"already answered"}}'; exit 1; }
    [ -z "${FAKE_REPLY_FAIL:-}" ] || exit 1 ;;
  "terminal send") [ -z "${FAKE_SEND_FAIL:-}" ] || exit 1 ;;
  "orchestration worker-list") [ -z "${FAKE_WORKERS:-}" ] || { echo "$FAKE_WORKERS"; exit 0; } ;;
  "orchestration inbox")
    # the ask fetch of the conflict path asks for 5000 rows, the delivery check for 200
    case "$*" in *"--limit 5000"*) [ -z "${FAKE_INBOX:-}" ] || { echo "$FAKE_INBOX"; exit 0; } ;; esac
    row=${FAKE_ROW-'"delivered_at":"2026-12-13 00:00:00","read":1'}
    printf '{"ok":true,"result":{"messages":[{"id":"msg_new",%s}]}}\n' "$row"; exit 0 ;;
  "orchestration send")
    [ -z "${FAKE_RESEND_FAIL:-}" ] || exit 1
    echo '{"ok":true,"result":{"messageId":"msg_new"}}'; exit 0 ;;
esac
echo '{"ok":true}'
EOS
chmod +x "$tmp/bin/orca"
export ORCA_LOG="$tmp/orca.log" PATH="$tmp/bin:$PATH" ORCA_REPLY_ANSWERED_FILE="$tmp/state/answered-asks.txt"
export ORCA_REPLY_DELIVERY_SECONDS=1 ORCA_REPLY_POLL_SECONDS=1
run() { : > "$ORCA_LOG"; bash "$script" "$@" >"$tmp/out" 2>"$tmp/err"; echo $? >"$tmp/rc"; }

# 1. replies, then nudges the recipient terminal with Enter
run --to term_a --id msg_1 --body "approved"
[ "$(cat "$tmp/rc")" = 0 ] && ok || bad "success exit 0"
[ "$(grep -v worker-list "$ORCA_LOG" | sed -n 1p | cut -d' ' -f1-2)" = "orchestration reply" ] && ok || bad "reply runs first"
grep -q -- "orchestration reply.*--id msg_1.*--body approved" "$ORCA_LOG" && ok || bad "reply carries id and body"
grep -q -- "terminal send --terminal term_a --text .*inbox.* --enter" "$ORCA_LOG" && ok || bad "nudge to recipient with --enter"
[ "$(grep -vcE 'worker-list|orchestration inbox' "$ORCA_LOG")" = 2 ] && ok || bad "exactly one mail and one nudge"

# 2. --from is passed to the reply
run --to term_a --id msg_1 --body hi --from term_me
grep -q -- "orchestration reply.*--from term_me" "$ORCA_LOG" && ok || bad "--from forwarded"

# 3. empty or missing recipient refuses, calls nothing
run --to "" --id msg_1 --body hi
[ "$(cat "$tmp/rc")" = 2 ] && ok || bad "empty --to exit 2"
[ ! -s "$ORCA_LOG" ] && ok || bad "empty --to calls nothing"
grep -q "recipient" "$tmp/err" && ok || bad "empty --to message"
run --id msg_1 --body hi
[ "$(cat "$tmp/rc")" = 2 ] && [ ! -s "$ORCA_LOG" ] && ok || bad "missing --to refuses"

# 4. missing id or body refuses
run --to term_a --body hi
[ "$(cat "$tmp/rc")" = 2 ] && [ ! -s "$ORCA_LOG" ] && ok || bad "missing --id refuses"
run --to term_a --id msg_1
[ "$(cat "$tmp/rc")" = 2 ] && [ ! -s "$ORCA_LOG" ] && ok || bad "missing --body refuses"

# 5. failed reply: no nudge, nonzero
FAKE_REPLY_FAIL=1 run --to term_a --id msg_1 --body hi
[ "$(cat "$tmp/rc")" != 0 ] && ok || bad "reply failure exits nonzero"
! grep -q "terminal send" "$ORCA_LOG" && ok || bad "no nudge after failed reply"

# 6. failed nudge: nonzero, reply already sent
FAKE_SEND_FAIL=1 run --to term_a --id msg_1 --body hi
[ "$(cat "$tmp/rc")" = 1 ] && ok || bad "nudge failure exits 1"
grep -q "nudge" "$tmp/err" && ok || bad "nudge failure message"

# 7. --subject sends a new message to the recipient, then nudges
run --to term_b --subject "batch ready" --body hi --from term_me
[ "$(cat "$tmp/rc")" = 0 ] && ok || bad "send exit 0"
grep -q -- "orchestration send --to term_b --subject batch ready --body hi --json --from term_me" "$ORCA_LOG" && ok || bad "send carries to, subject, body, from"
grep -q -- "terminal send --terminal term_b" "$ORCA_LOG" && ok || bad "send nudges the recipient"

# 8. both --id and --subject refuse, call nothing
run --to term_b --id msg_1 --subject x --body hi
[ "$(cat "$tmp/rc")" = 2 ] && ok || bad "both id and subject exit 2"
[ ! -s "$ORCA_LOG" ] && ok || bad "both id and subject call nothing"


# 9. a settled or released recipient is refused in every form, nothing sent
settled_row() { printf '{"ok":true,"result":{"workers":[{"state":"succeeded","terminal":"term_a","dispatchId":"ctx_a","terminalState":"released"}]}}'; }
live_row() { printf '{"ok":true,"result":{"workers":[{"state":"ready","terminal":"term_a","dispatchId":"ctx_a","terminalState":"active"}]}}'; }
for target in term_a dispatch:ctx_a ctx_a; do
  FAKE_WORKERS=$(settled_row) run --to "$target" --id msg_1 --body hi
  [ "$(cat "$tmp/rc")" = 2 ] && ok || bad "settled recipient $target exit 2"
  ! grep -qE "orchestration reply|terminal send" "$ORCA_LOG" && ok || bad "settled recipient $target sends nothing"
  grep -q "settled" "$tmp/err" && ok || bad "settled recipient $target message"
  FAKE_WORKERS=$(live_row) run --to "$target" --id msg_1 --body hi
  [ "$(cat "$tmp/rc")" = 0 ] && ok || bad "live recipient $target served"
done

# 10. an unknown recipient is still served
FAKE_WORKERS='{"ok":true,"result":{"workers":[{"state":"succeeded","terminal":"term_b","dispatchId":"ctx_b","terminalState":"released"}]}}' run --to term_a --id msg_1 --body hi
[ "$(cat "$tmp/rc")" = 0 ] && ok || bad "unknown recipient served"

# 11. answer_conflict (#1838): the ask already has an answer; its id is recorded so the unanswered digest skips it
FAKE_REPLY_CONFLICT=1 run --to term_a --id msg_9 --body hi
grep -qx msg_9 "$tmp/state/answered-asks.txt" 2>/dev/null && ok || bad "answer_conflict records the ask id"
grep -q "already has an answer" "$tmp/err" && ok || bad "answer_conflict is named"
run --to term_a --id msg_10 --body hi
! grep -qx msg_10 "$tmp/state/answered-asks.txt" 2>/dev/null && ok || bad "a plain reply records nothing"

# 12. answer_conflict (#1843): fetch the ask, resend the body in its thread, then nudge
inbox='{"ok":true,"result":{"messages":[{"id":"msg_8","subject":"other"},{"id":"msg_9","subject":"Which port?","from_handle":"term_a"}]}}'
FAKE_INBOX=$inbox FAKE_REPLY_CONFLICT=1 run --to term_a --id msg_9 --body "use 9223" --from term_me
[ "$(cat "$tmp/rc")" = 0 ] && ok || bad "conflict resend exit 0"
grep -q -- "orchestration inbox .*--full" "$ORCA_LOG" && ok || bad "conflict fetches the ask with --full"
grep -qF -- "orchestration send --to term_a --thread-id msg_9 --subject Re: Which port? --body use 9223 --json --from term_me" "$ORCA_LOG" && ok || bad "conflict resends in the ask thread"
grep -q -- "terminal send --terminal term_a" "$ORCA_LOG" && ok || bad "conflict resend nudges"
FAKE_REPLY_CONFLICT=1 run --to term_a --id msg_7 --body hi
grep -qF -- "--thread-id msg_7 --subject Re: Question" "$ORCA_LOG" && ok || bad "ask not in inbox still resends"
FAKE_RESEND_FAIL=1 FAKE_REPLY_CONFLICT=1 run --to term_a --id msg_9 --body hi
[ "$(cat "$tmp/rc")" != 0 ] && ok || bad "failed resend exits nonzero"
grep -q "did not reach" "$tmp/err" && ok || bad "failed resend is named"
! grep -q "terminal send" "$ORCA_LOG" && ok || bad "no nudge after failed resend"

# 13. a remote recipient gets --on and a nudge through its environment; a local one gets neither (#2502)
rows='{"ok":true,"result":{"workers":[{"state":"ready","terminal":"term_m","dispatchId":"ctx_m","host":"peer1"},{"state":"ready","terminal":"term_l","dispatchId":"ctx_l","host":"local"}]}}'
line() { grep -qxF -- "$1" "$ORCA_LOG"; }
for target in term_m dispatch:ctx_m ctx_m; do
  FAKE_WORKERS=$rows run --to "$target" --id msg_1 --body hi
  line "orchestration reply --id msg_1 --body hi --json --on peer1" && ok || bad "remote $target reply arguments"
  line "terminal send --terminal $target --text check your inbox --enter --json --environment peer1" && ok || bad "remote $target nudge arguments"
done
FAKE_WORKERS=$rows run --to term_l --id msg_1 --body hi
line "orchestration reply --id msg_1 --body hi --json" && ok || bad "local reply arguments"
line "terminal send --terminal term_l --text check your inbox --enter --json" && ok || bad "local nudge arguments"
FAKE_WORKERS=$rows run --to term_m --subject go --body hi --from term_me
line "orchestration send --to term_m --subject go --body hi --json --from term_me --on peer1" && ok || bad "remote send arguments"
FAKE_WORKERS=$rows FAKE_REPLY_CONFLICT=1 run --to term_m --id msg_7 --body hi
line "orchestration send --to term_m --thread-id msg_7 --subject Re: Question --body hi --json --on peer1" && ok || bad "remote conflict resend arguments"

# 14. mail that never arrives fails loudly with exit 3; read or delivered mail does not
FAKE_ROW='"delivered_at":null,"read":0' run --to term_a --id msg_1 --body hi
[ "$(cat "$tmp/rc")" = 3 ] && ok || bad "queued mail exit 3"
grep -qxF "orca-reply: msg_new to term_a still queued after 1s" "$tmp/err" && ok || bad "queued mail message"
FAKE_ROW='"delivered_at":"2026-12-13 00:00:00","read":0' run --to term_a --id msg_1 --body hi
[ "$(cat "$tmp/rc")" = 0 ] && ok || bad "delivered mail exit 0"
FAKE_ROW='"delivered_at":null,"read":1' run --to term_a --id msg_1 --body hi
[ "$(cat "$tmp/rc")" = 0 ] && ok || bad "read mail exit 0"
FAKE_NO_ID=1 run --to term_a --id msg_1 --body hi
[ "$(cat "$tmp/rc")" = 3 ] && ok || bad "receipt without an id exit 3"
grep -q "not verified" "$tmp/err" && ok || bad "receipt without an id message"

echo "orca-reply: $pass passed, $fail failed"
[ "$fail" = 0 ]
