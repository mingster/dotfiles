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
receipt() { [ -n "${FAKE_NO_ID:-}" ] && echo '{"ok":true}' || echo "{\"ok\":true,\"result\":{\"messageId\":\"$1\"}}"; }
case "$1 $2" in
  "orchestration reply")
    [ -z "${FAKE_REPLY_CONFLICT:-}" ] || { echo '{"ok":false,"error":{"code":"answer_conflict","message":"already answered"}}'; exit 1; }
    [ -z "${FAKE_REPLY_FAIL:-}" ] || exit 1
    receipt msg_new; exit 0 ;;
  "orchestration send")
    [ -z "${FAKE_RESEND_FAIL:-}" ] || exit 1
    case "$*" in *--thread-id*) sleep "${FAKE_RESEND_SLEEP:-0}" ;; esac
    case "$*" in *--thread-id*) receipt msg_resend ;; *) receipt msg_new ;; esac; exit 0 ;;
  "terminal send") sleep "${FAKE_NUDGE_SLEEP:-0}"; [ -z "${FAKE_SEND_FAIL:-}" ] || exit 1 ;;
  "orchestration worker-list")
    case "$*" in
      *"--on peer1"*--terminal-state*) echo "${FAKE_WORKERS_PEER_ACTIVE:-}"; exit 0 ;;
      *"--on peer1"*) echo "${FAKE_WORKERS_PEER:-}"; exit 0 ;;
      *--cursor*) echo "${FAKE_WORKERS_CURSOR:-}"; exit 0 ;;
      *--terminal-state*) echo "${FAKE_WORKERS_ACTIVE:-}"; exit 0 ;;
    esac
    [ -z "${FAKE_WORKERS:-}" ] || { echo "$FAKE_WORKERS"; exit 0; } ;;
  "orchestration inbox")
    # the ask fetch of the conflict path asks for 5000 rows
    case "$*" in *"--limit 5000"*) [ -z "${FAKE_INBOX:-}" ] || echo "$FAKE_INBOX"; exit 0 ;; esac
    # without --terminal the sent row sits behind 250 newer rows, past the limit
    case "$*" in *"--terminal "*) ;; *) jq -nc '{ok:true,result:{messages:[range(250)|{id:"msg_noise_\(.)",read:0}]}}'; exit 0 ;; esac
    row=${FAKE_ROW-'"delivered_at":"2026-12-13T00:00:00Z","read":1'}
    if [ -n "${FAKE_ROW_LATE:-}" ] && [ "$(grep -c 'orchestration inbox' "$ORCA_LOG")" -gt 1 ]; then row=$FAKE_ROW_LATE; fi
    sent=msg_new; grep -q -- '--thread-id' "$ORCA_LOG" && sent=msg_resend
    printf '{"ok":true,"result":{"messages":[{"id":"%s",%s}]}}\n' "${FAKE_ROW_ID:-$sent}" "$row"; exit 0 ;;
esac
echo '{"ok":true}'
EOS
chmod +x "$tmp/bin/orca"
export ORCA_LOG="$tmp/orca.log" PATH="$tmp/bin:$PATH" ORCA_REPLY_ANSWERED_FILE="$tmp/state/answered-asks.txt"
export ORCA_CLI_COMMAND="$tmp/bin/orca" ORCA_REPLY_DELIVERY_SECONDS=5 ORCA_REPLY_POLL_SECONDS=1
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

# 13. delivery is looked up in the recipient's own mailbox (#2502)
line() { grep -qxF -- "$1" "$ORCA_LOG"; }
rc_is() { [ "$(cat "$tmp/rc")" = "$1" ]; }
# as Orca lists them: a remote row has no terminal here; the paired server's own list has it, with host "local"
rows='{"ok":true,"result":{"workers":[{"state":"ready","dispatchId":"ctx_m","taskId":"task_m","host":"peer1"},{"state":"ready","terminal":"term_l","dispatchId":"ctx_l","host":"local"}]}}'
export FAKE_WORKERS_PEER='{"ok":true,"result":{"workers":[{"state":"ready","terminal":"term_m","dispatchId":"ctx_m","host":"local","terminalState":"active"}]}}'
FAKE_WORKERS=$rows run --to term_l --id msg_1 --body hi
rc_is 0 && ok || bad "delivered row behind 250 newer rows exits 0"
line "orchestration inbox --terminal dispatch:ctx_l --limit 500 --full --json" && ok || bad "local lookup is scoped to the dispatch"
line "orchestration reply --id msg_1 --body hi --json" && ok || bad "local reply has no --on"
line "terminal send --terminal term_l --text check your inbox --enter --json" && ok || bad "local nudge has no --environment"
! grep -qE -- "--on |--environment" "$ORCA_LOG" && ok || bad "local row uses no host flag"
run --to term_a --id msg_1 --body hi
line "orchestration inbox --terminal term_a --limit 500 --full --json" && ok || bad "no dispatch id falls back to the handle"

# 14. a recipient on a paired server
for target in term_m dispatch:ctx_m ctx_m; do
  FAKE_WORKERS=$rows run --to "$target" --id msg_1 --body hi
  rc_is 0 && ok || bad "remote $target exit 0"
  line "orchestration reply --id msg_1 --body hi --json --on peer1" && ok || bad "remote $target reply arguments"
  line "terminal send --terminal $target --text check your inbox --enter --json --environment peer1" && ok || bad "remote $target nudge arguments"
  line "orchestration inbox --terminal dispatch:ctx_m --limit 500 --full --json --environment peer1" && ok || bad "remote $target lookup arguments"
done
FAKE_WORKERS=$rows run --to term_m --subject go --body hi --from term_me
line "orchestration send --to term_m --subject go --body hi --json --from term_me --on peer1" && ok || bad "remote send arguments"
FAKE_WORKERS=$rows FAKE_WORKERS_PEER='{"ok":true,"result":{"workers":[{"state":"succeeded","terminal":"term_m","dispatchId":"ctx_m","host":"local","terminalState":"released"}]}}' run --to term_m --id msg_1 --body hi
rc_is 2 && ok || bad "settled remote terminal is refused"
first='{"ok":true,"result":{"nextCursor":"c0","workers":[{"state":"ready","terminal":"term_x","dispatchId":"ctx_x","host":"local"}]}}'
empty='{"ok":true,"result":{"nextCursor":"c1","workers":[]}}'
match='{"ok":true,"result":{"workers":[{"state":"ready","terminal":"term_p","dispatchId":"ctx_p","host":"local"}]}}'
FAKE_WORKERS=$first FAKE_WORKERS_ACTIVE=$empty FAKE_WORKERS_CURSOR=$match run --to term_p --id msg_1 --body hi
line "orchestration worker-list --json --limit 100 --terminal-state active --cursor c1" && ok || bad "follows nextCursor"
line "orchestration inbox --terminal dispatch:ctx_p --limit 500 --full --json" && ok || bad "row found behind the cursor"
FAKE_WORKERS=$first FAKE_WORKERS_ACTIVE=$empty FAKE_WORKERS_CURSOR=$empty run --to term_p --id msg_1 --body hi
rc_is 0 && [ "$(grep -c worker-list "$ORCA_LOG")" = 3 ] && ok || bad "a repeated cursor ends the paging"

FAKE_WORKERS=$rows FAKE_REPLY_CONFLICT=1 run --to term_m --id msg_7 --body hi
line "orchestration send --to term_m --thread-id msg_7 --subject Re: Question --body hi --json --on peer1" && ok || bad "remote conflict resend arguments"
remote_reply() { line "orchestration reply --id msg_1 --body hi --json --on peer1"; }
other='{"ok":true,"result":{"nextCursor":"c0","workers":[{"state":"ready","terminal":"term_x","dispatchId":"ctx_x","host":"local"}]}}'
FAKE_WORKERS=$other FAKE_WORKERS_ACTIVE=$rows run --to term_m --id msg_1 --body hi
remote_reply && ok || bad "a server first seen past page 1 is asked"
FAKE_WORKERS=$rows FAKE_WORKERS_PEER=$other FAKE_WORKERS_PEER_ACTIVE='{"ok":true,"result":{"workers":[{"state":"ready","terminal":"term_m","dispatchId":"ctx_m","host":"local"}]}}' run --to term_m --id msg_1 --body hi
remote_reply && ok || bad "the server's own list is paged"
for target in dispatch:ctx_m ctx_m; do
  FAKE_WORKERS='{"ok":true,"result":{"workers":[{"state":"ready","dispatchId":"ctx_y","host":"peer1"}]}}' run --to "$target" --id msg_1 --body hi
  remote_reply && ok || bad "older remote $target is found on its server"
done
FAKE_WORKERS='{"ok":true,"result":{"workers":[{"state":"succeeded","terminal":"term_a","dispatchId":"ctx_old","host":"local","terminalState":"released"},{"state":"ready","terminal":"term_a","dispatchId":"ctx_new","host":"local","terminalState":"active"}]}}' run --to term_a --id msg_1 --body hi
line "orchestration inbox --terminal dispatch:ctx_new --limit 500 --full --json" && ok || bad "the unsettled row wins over a settled one"

# 15. only delivery seen before the deadline counts
FAKE_ROW='"delivered_at":null,"read":0' ORCA_REPLY_DELIVERY_SECONDS=1 run --to term_a --id msg_1 --body hi
rc_is 3 && ok || bad "queued mail exit 3"
grep -qxF "orca-reply: msg_new to term_a still queued after 1s" "$tmp/err" && ok || bad "queued mail message"
FAKE_ROW='"delivered_at":"2026-12-13T00:00:00Z","read":0' run --to term_a --id msg_1 --body hi
rc_is 0 && ok || bad "delivered mail exit 0"
FAKE_ROW='"delivered_at":null,"read":1' run --to term_a --id msg_1 --body hi
rc_is 0 && ok || bad "read mail exit 0"
FAKE_NUDGE_SLEEP=2 ORCA_REPLY_DELIVERY_SECONDS=1 run --to term_a --id msg_1 --body hi
rc_is 3 && ok || bad "slow nudge eats the deadline"
FAKE_ROW='"delivered_at":null,"read":0' FAKE_ROW_LATE='"delivered_at":"2026-12-13T00:00:00Z","read":1' \
  ORCA_REPLY_DELIVERY_SECONDS=2 ORCA_REPLY_POLL_SECONDS=5 run --to term_a --id msg_1 --body hi
rc_is 3 && ok || bad "delivery first seen after the deadline exit 3"
[ "$(grep -c 'orchestration inbox' "$ORCA_LOG")" = 2 ] && ok || bad "polled once more at the deadline"
FAKE_ROW_ID=msg_other ORCA_REPLY_DELIVERY_SECONDS=1 run --to term_a --id msg_1 --body hi
rc_is 4 && ok || bad "absent id exit 4"
grep -qxF "orca-reply: msg_new to term_a not found in term_a after 1s, delivery not verified" "$tmp/err" && ok || bad "absent id message"
FAKE_NO_ID=1 run --to term_a --id msg_1 --body hi
rc_is 3 && ok || bad "receipt without an id exit 3"
grep -qxF "orca-reply: no message id in the Orca receipt, delivery to term_a not verified" "$tmp/err" && ok || bad "receipt without an id message"

# 16. the conflict resend restarts the clock and is looked up by its own id
FAKE_RESEND_SLEEP=3 FAKE_REPLY_CONFLICT=1 ORCA_REPLY_DELIVERY_SECONDS=2 run --to term_a --id msg_9 --body hi
rc_is 0 && ok || bad "resend uses its own id and clock"
line "orchestration inbox --terminal term_a --limit 500 --full --json" && ok || bad "resend delivery is checked"

echo "orca-reply: $pass passed, $fail failed"
[ "$fail" = 0 ]
