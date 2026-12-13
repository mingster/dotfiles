#!/usr/bin/env bash
# Reply to an orchestration message (or send a new one), then nudge the recipient's terminal.
# A bare `orca orchestration reply` does not wake an idle agent session; it sees the reply only on its next input.
# Usage: orca-reply.sh --to <terminal handle> (--id <message id> | --subject <text>) --body <text> [--from <handle>]
#        -h and --help print this text.
# A recipient on a paired server is mailed with --on <host>, nudged and checked with --environment <host>.
# Then waits up to ORCA_REPLY_DELIVERY_SECONDS (60) from the send for delivery, polling every ORCA_REPLY_POLL_SECONDS (5).
# Exit 0: delivered or read in time. 1: nudge failed. 2: refused. 3: still queued, or the receipt has no message id.
# Exit 4: the message was not found in the recipient's mailbox, delivery not verified.
set -euo pipefail
print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }

orca_cli=${ORCA_CLI_COMMAND:-orca}
bound=${ORCA_REPLY_BOUND_SECONDS:-30}
bounded() {
  if command -v timeout > /dev/null 2>&1; then timeout "$bound" "$@"
  elif command -v gtimeout > /dev/null 2>&1; then gtimeout "$bound" "$@"
  else perl -e 'alarm shift; exec @ARGV or exit 127' "$bound" "$@"
  fi
}

to="" id="" subject="" body="" from=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) print_usage; exit 0 ;;
    --to) to=${2-}; shift 2 || break ;;
    --id) id=${2-}; shift 2 || break ;;
    --subject) subject=${2-}; shift 2 || break ;;
    --body) body=${2-}; shift 2 || break ;;
    --from) from=${2-}; shift 2 || break ;;
    *) echo "orca-reply: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$to" ] || { echo "orca-reply: refusing, empty recipient (--to <terminal handle>)" >&2; exit 2; }
if [ -n "$id" ] && [ -n "$subject" ] || [ -z "$id$subject" ]; then echo "orca-reply: pass exactly one of --id (reply) or --subject (new message)" >&2; exit 2; fi
[ -n "$body" ] || { echo "orca-reply: --body is required" >&2; exit 2; }

wait_s=${ORCA_REPLY_DELIVERY_SECONDS:-60}
poll_s=${ORCA_REPLY_POLL_SECONDS:-5}

# The recipient's rows from the newest page; when it has none, from the pages of active workers (all pages is ~40 calls).
# A row is settled when its dispatch ended or its terminal was released.
settled_row='def settled: .terminalState == "released" or ((.state // "") | IN("succeeded", "failed", "stopped", "abandoned", "rejected"));'

# Sets rows (the recipient's, unsettled first) and adds to hosts, from one server's list: this one, or --on <host>.
# Reads the newest page; when the recipient is not on it, the pages of active workers (all pages is ~40 calls).
rows='[]' hosts=""
find_rows() {
  local page next cursor="" filter=()
  while :; do
    page=$(bounded "$orca_cli" orchestration worker-list --json --limit 100 "$@" ${filter[@]+"${filter[@]}"} ${cursor:+--cursor "$cursor"} 2> /dev/null || true)
    hosts+=" $(jq -r '[.result.workers[]?.host // empty | select(. != "local")] | unique | join(" ")' <<<"$page" 2> /dev/null || true)"
    rows=$(jq -c --arg t "$to" "$settled_row"'($t | sub("^dispatch:"; "")) as $d
      | [.result.workers[]? | select(.terminal == $t or .dispatchId == $d)] | sort_by(settled)' <<<"$page" 2> /dev/null || true)
    rows=${rows:-[]}
    [ "$rows" = '[]' ] || return 0
    next=$(jq -r '.result.nextCursor // empty' <<<"$page" 2> /dev/null || true)
    [ -n "$next" ] && [ "$next" != "$cursor" ] || return 0
    if [ "${#filter[@]}" = 0 ]; then filter=(--terminal-state active) cursor=""
    else cursor=$next
    fi
  done
}

find_rows
# A paired server's workers are listed here without a terminal handle and only near the top,
# so ask each server seen for its own list.
on_host=""
if [ "$rows" = '[]' ]; then
  for h in $(tr ' ' '\n' <<<"$hosts" | sort -u); do
    find_rows --on "$h"
    [ "$rows" = '[]' ] || { on_host=$h; break; }
  done
fi

# Mail to a settled or released dispatch makes Orca open a "New messages" follow-up on a dead terminal (#1221).
# Fails open when the worker list cannot be read.
settled=$(jq -r "$settled_row"'if length > 0 and all(settled) then "settled" else "" end' <<<"$rows" 2> /dev/null || true)
if [ "$settled" = settled ]; then
  echo "orca-reply: refusing, $to belongs to a settled or released dispatch. Start a fresh dispatch instead of mailing it." >&2
  exit 2
fi

# A remote worker's handle belongs to its own server, so a local send can only queue (#2502). Unknown means local.
host=${on_host:-$(jq -r '.[0].host // empty' <<<"$rows" 2> /dev/null || true)}
on=() renv=()
if [ -n "$host" ] && [ "$host" != local ]; then on=(--on "$host") renv=(--environment "$host"); fi
# Mail to a worker is stored under its dispatch, not its terminal handle.
dispatch=$(jq -r '.[0].dispatchId // empty' <<<"$rows" 2> /dev/null || true)
mailbox=${dispatch:+dispatch:$dispatch}
mailbox=${mailbox:-$to}

if [ -n "$id" ]; then reply=("$orca_cli" orchestration reply --id "$id" --body "$body" --json)
else reply=("$orca_cli" orchestration send --to "$to" --subject "$subject" --body "$body" --json)
fi
[ -z "$from" ] || reply+=(--from "$from")
reply+=(${on[@]+"${on[@]}"})
errf=$(mktemp)
trap 'rm -f "$errf"' EXIT
rc=0
out=$(bounded "${reply[@]}" 2>"$errf") || rc=$?
start=$SECONDS
[ -z "$out" ] || printf '%s\n' "$out"
cat "$errf" >&2
# answer_conflict: the ask already has an answer. Record its id so the fleet-watch unanswered digest skips it (#1838).
if [ -n "$id" ] && grep -q answer_conflict <<<"$out$(cat "$errf")"; then
  answered=${ORCA_REPLY_ANSWERED_FILE:-$HOME/.local/state/agent-team/answered-asks.txt}
  mkdir -p "$(dirname "$answered")" && echo "$id" >>"$answered"
  echo "orca-reply: $id already has an answer (answer_conflict); recorded in $answered" >&2
  # The earlier answer is not this body, so this one was not delivered (#1843). Fetch the ask and resend in its thread.
  ask_subject=$(bounded "$orca_cli" orchestration inbox --limit 5000 --full --json 2> /dev/null \
    | jq -r --arg id "$id" 'first(.result.messages[]? | select(.id == $id) | .subject // empty) // empty' 2> /dev/null || true)
  resend=("$orca_cli" orchestration send --to "$to" --thread-id "$id" --subject "Re: ${ask_subject:-Question}" --body "$body" --json)
  [ -z "$from" ] || resend+=(--from "$from")
  resend+=(${on[@]+"${on[@]}"})
  rc=0
  out=$(bounded "${resend[@]}" 2>"$errf") || rc=$?
  start=$SECONDS
  [ -z "$out" ] || printf '%s\n' "$out"
  cat "$errf" >&2
  if [ "$rc" = 0 ]; then echo "orca-reply: resent the answer to $to in the thread of $id" >&2
  else echo "orca-reply: resend in the thread of $id failed; the answer did not reach $to" >&2
  fi
fi
[ "$rc" = 0 ] || exit "$rc"

sent=$(jq -r '.result.messageId // empty' <<<"$out" 2> /dev/null || true)
if ! bounded "$orca_cli" terminal send --terminal "$to" --text "check your inbox" --enter --json ${renv[@]+"${renv[@]}"} > /dev/null; then
  echo "orca-reply: reply sent but the nudge to $to failed" >&2
  exit 1
fi

# ok from Orca only means accepted. Wait for the recipient to get it (read covers mail taken with `check`).
if [ -z "$sent" ]; then
  echo "orca-reply: no message id in the Orca receipt, delivery to $to not verified" >&2
  exit 3
fi
deadline=$((start + wait_s))
found=""
while :; do
  state=$(bounded "$orca_cli" orchestration inbox --terminal "$mailbox" --limit 500 --full --json ${renv[@]+"${renv[@]}"} 2> /dev/null \
    | jq -r --arg id "$sent" 'first(.result.messages[]? | select(.id == $id)) | if .delivered_at != null or .read == 1 then "delivered" else "queued" end' 2> /dev/null || true)
  [ -z "$state" ] || found=1
  left=$((deadline - SECONDS))
  if [ "$state" = delivered ] && [ "$left" -gt 0 ]; then exit 0; fi
  [ "$left" -gt 0 ] || break
  sleep "$((poll_s < left ? poll_s : left))"
done
if [ -n "$found" ]; then
  echo "orca-reply: $sent to $to still queued after ${wait_s}s" >&2
  exit 3
fi
echo "orca-reply: $sent to $to not found in $mailbox after ${wait_s}s, delivery not verified" >&2
exit 4
