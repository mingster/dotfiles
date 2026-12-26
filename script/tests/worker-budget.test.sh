#!/usr/bin/env bash
# Behavioral tests for templates/agent-team/.claude/hooks/worker-budget.py (#732).
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="$ROOT/templates/agent-team/.claude/hooks/worker-budget.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

WORKTREE="$TMP/orca/workspaces/proj/fullstack-dev-1"
LEAD_WT="$TMP/orca/workspaces/proj/lead-elon"
mkdir -p "$WORKTREE" "$LEAD_WT"

run_hook() {
  local cwd="$1" session="$2" transcript="$3" event="$4" tool="$5" cmd="${6:-}" resp="${7:-}"
  python3 -c 'import json,sys
payload = {
  "cwd": sys.argv[1],
  "session_id": sys.argv[2],
  "transcript_path": sys.argv[3],
  "hook_event_name": sys.argv[4],
  "tool_name": sys.argv[5],
  "tool_input": {"command": sys.argv[6]} if sys.argv[6] else {}
}
if sys.argv[7]:
  payload["tool_response"] = {"stdout": sys.argv[7]}
print(json.dumps(payload))' "$cwd" "$session" "$transcript" "$event" "$tool" "$cmd" "$resp" | HOME="$TMP" python3 "$HOOK"
}

decision() {
  python3 -c 'import json,sys
d=sys.stdin.read().strip()
print(json.loads(d)["hookSpecificOutput"].get("permissionDecision","allow") if d else "allow")' <<<"$1"
}

# 1. Turn budget warn at 120, deny at 200
T1="$TMP/t1.jsonl"
python3 -I -c 'import json,sys
with open(sys.argv[1],"w") as f:
    f.write(json.dumps({"type":"user","message":{"role":"user","content":"You are a dispatched worker.\norca orchestration send --type worker_done --task-id task_1 --dispatch-id ctx_turn1"}})+"\n")
    for i in range(int(sys.argv[2])):
        f.write(json.dumps({"type":"assistant","message":{"id":f"msg_{i}"}})+"\n")
' "$T1" 120

warn_out="$(run_hook "$WORKTREE" "s-turn1" "$T1" "PostToolUse" "Edit")"
if grep -qF "Worker budget: 120 turns" <<<"$warn_out"; then
  ok "warns at 120 turns"
else
  bad "failed to warn at 120 turns ($warn_out)"
fi

python3 -I -c 'import json,sys
with open(sys.argv[1],"a") as f:
    for i in range(120, 200):
        f.write(json.dumps({"type":"assistant","message":{"id":f"msg_{i}"}})+"\n")
' "$T1"

stop_out="$(run_hook "$WORKTREE" "s-turn1" "$T1" "PreToolUse" "Edit")"
if [ "$(decision "$stop_out")" = "deny" ]; then
  ok "denies Edit at 200 turns"
else
  bad "failed to deny Edit at 200 turns ($stop_out)"
fi

lead_out="$(run_hook "$LEAD_WT" "s-lead" "$T1" "PreToolUse" "Edit")"
if [ "$(decision "$lead_out")" = "allow" ]; then
  ok "lead-* worktree is never capped"
else
  bad "lead-* worktree was capped ($lead_out)"
fi

# 2. Post-worker_done lock for current --dispatch-id ctx_<id>, lifted by new --dispatch-id ctx_<id2>
T2="$TMP/t2.jsonl"
python3 -I -c 'import json,sys
with open(sys.argv[1],"w") as f:
    f.write(json.dumps({"type":"user","message":{"role":"user","content":"You are a dispatched worker.\nSend: orca orchestration send --from term_1 --type worker_done --task-id task_1 --dispatch-id ctx_first --outcome succeeded"}})+"\n")
    f.write(json.dumps({"type":"assistant","message":{"id":"msg_1","content":[{"type":"tool_use","name":"Edit","input":{}}]}})+"\n")
' "$T2"

# Before worker_done is sent, non-read PreToolUse calls are allowed
before_edit="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Edit")"
before_bash="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Bash" "git status")"
if [ "$(decision "$before_edit")" = "allow" ] && [ "$(decision "$before_bash")" = "allow" ]; then
  ok "allows non-read PreToolUse before worker_done is sent"
else
  bad "denied PreToolUse before worker_done ($before_edit / $before_bash)"
fi

# Record worker_done in the transcript for ctx_first
python3 -I -c 'import json,sys
with open(sys.argv[1],"a") as f:
    f.write(json.dumps({"type":"assistant","message":{"id":"msg_2","content":[{"type":"tool_use","id":"tu_1","name":"Bash","input":{"command":"orca orchestration send --from term_1 --type worker_done --subject done --body ok --task-id task_1 --dispatch-id ctx_first --outcome succeeded"}}]}})+"\n")
    f.write(json.dumps({"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_1","content":"{\"ok\":true}"}]}})+"\n")
' "$T2"

after_edit="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Edit")"
after_write="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Write")"
after_bash="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Bash" "git status")"
after_read="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Read")"
after_grep="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Grep")"

if [ "$(decision "$after_edit")" = "deny" ] \
  && [ "$(decision "$after_write")" = "deny" ] \
  && [ "$(decision "$after_bash")" = "deny" ]; then
  ok "denies non-read PreToolUse calls (Edit, Write, Bash) after worker_done for ctx_first"
else
  bad "failed to deny non-read PreToolUse after worker_done (edit=$after_edit write=$after_write bash=$after_bash)"
fi

if [ "$(decision "$after_read")" = "allow" ] && [ "$(decision "$after_grep")" = "allow" ]; then
  ok "allows read PreToolUse calls (Read, Grep) after worker_done"
else
  bad "denied read PreToolUse after worker_done (read=$after_read grep=$after_grep)"
fi

# Newer user message introduces a new --dispatch-id ctx_second -> lifts the block
python3 -I -c 'import json,sys
with open(sys.argv[1],"a") as f:
    f.write(json.dumps({"type":"user","message":{"role":"user","content":"You are a dispatched worker.\nSend: orca orchestration send --from term_1 --type worker_done --task-id task_2 --dispatch-id ctx_second --outcome succeeded"}})+"\n")
    f.write(json.dumps({"type":"assistant","message":{"id":"msg_3"}})+"\n")
' "$T2"

re_edit="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Edit")"
re_bash="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Bash" "git status")"
if [ "$(decision "$re_edit")" = "allow" ] && [ "$(decision "$re_bash")" = "allow" ]; then
  ok "lifts block when newer user message introduces --dispatch-id ctx_second"
else
  bad "failed to lift block on new dispatch-id (edit=$re_edit bash=$re_bash)"
fi

# Sending worker_done for ctx_second re-engages the block for ctx_second
run_hook "$WORKTREE" "s-done" "$T2" "PostToolUse" "Bash" \
  "orca orchestration send --from term_1 --type worker_done --subject done --body ok --task-id task_2 --dispatch-id ctx_second --outcome succeeded" \
  '{"ok":true}' >/dev/null

second_done_bash="$(run_hook "$WORKTREE" "s-done" "$T2" "PreToolUse" "Bash" "echo more work")"
if [ "$(decision "$second_done_bash")" = "deny" ]; then
  ok "PostToolUse worker_done for ctx_second denies subsequent Bash PreToolUse"
else
  bad "PostToolUse worker_done for ctx_second did not deny subsequent Bash ($second_done_bash)"
fi

# 3. Prose, failed worker_done, worker_done send/retry allowed, and tool_result ctx_ does not unlock
T3="$TMP/t3.jsonl"
WD_CMD="orca orchestration send --from term_1 --type worker_done --subject done --body ok --task-id task_3 --dispatch-id ctx_p1 --outcome succeeded"
python3 -I -c 'import json,sys
with open(sys.argv[1],"w") as f:
    f.write(json.dumps({"type":"user","message":{"role":"user","content":"You are a dispatched worker.\nSend: "+sys.argv[2]}})+"\n")
    f.write(json.dumps({"type":"assistant","message":{"id":"msg_p1","content":[{"type":"text","text":"I will run: "+sys.argv[2]}]}})+"\n")
' "$T3" "$WD_CMD"

prose_edit="$(run_hook "$WORKTREE" "s-p1" "$T3" "PreToolUse" "Edit")"
if [ "$(decision "$prose_edit")" = "allow" ]; then
  ok "assistant prose quoting worker_done does not lock session"
else
  bad "assistant prose quoting worker_done locked session ($prose_edit)"
fi

# Flush Bash tool_use for worker_done (before tool_result) and verify the send itself is allowed, then fail with worker_identity_changed
python3 -I -c 'import json,sys
with open(sys.argv[1],"a") as f:
    f.write(json.dumps({"type":"assistant","message":{"id":"msg_p2","content":[{"type":"tool_use","id":"tu_fail","name":"Bash","input":{"command":sys.argv[2]}}]}})+"\n")
' "$T3" "$WD_CMD"

self_send="$(run_hook "$WORKTREE" "s-p1" "$T3" "PreToolUse" "Bash" "$WD_CMD")"
if [ "$(decision "$self_send")" = "allow" ]; then
  ok "PreToolUse never denies the worker_done send itself"
else
  bad "PreToolUse denied the worker_done send itself ($self_send)"
fi

python3 -I -c 'import json,sys
with open(sys.argv[1],"a") as f:
    f.write(json.dumps({"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_fail","content":"{\"ok\":false,\"error\":\"worker_identity_changed\"}"}]}})+"\n")
' "$T3"
run_hook "$WORKTREE" "s-p1" "$T3" "PostToolUse" "Bash" "$WD_CMD" '{"ok":false,"error":"worker_identity_changed"}' >/dev/null

after_fail_bash="$(run_hook "$WORKTREE" "s-p1" "$T3" "PreToolUse" "Bash" "orca orchestration send --from term_1 --type status --subject s --body b")"
if [ "$(decision "$after_fail_bash")" = "allow" ]; then
  ok "failed worker_done (worker_identity_changed) does not lock session"
else
  bad "failed worker_done locked session ($after_fail_bash)"
fi

# Successful worker_done locks non-read tools, allows worker_done retry, and is not unlocked by a tool_result mentioning another --dispatch-id
python3 -I -c 'import json,sys
with open(sys.argv[1],"a") as f:
    f.write(json.dumps({"type":"assistant","message":{"id":"msg_p3","content":[{"type":"tool_use","id":"tu_ok","name":"Bash","input":{"command":sys.argv[2]}}]}})+"\n")
    f.write(json.dumps({"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_ok","content":"{\"ok\":true}"}]}})+"\n")
    f.write(json.dumps({"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_other","content":"printed --dispatch-id ctx_from_tool_result"}]}})+"\n")
' "$T3" "$WD_CMD"

retry_send="$(run_hook "$WORKTREE" "s-p1" "$T3" "PreToolUse" "Bash" "$WD_CMD")"
tr_unlock_edit="$(run_hook "$WORKTREE" "s-p1" "$T3" "PreToolUse" "Edit")"
if [ "$(decision "$retry_send")" = "allow" ] && [ "$(decision "$tr_unlock_edit")" = "deny" ]; then
  ok "allows worker_done retry and tool_result with --dispatch-id ctx_ does not unlock"
else
  bad "retry_send=$(decision "$retry_send") tr_unlock_edit=$(decision "$tr_unlock_edit")"
fi

# 4. Default non-JSON output of orca orchestration send locks on success, not on error/worker_identity_changed
T4="$TMP/t4.jsonl"
WD_CMD4="orca orchestration send --from term_1 --type worker_done --subject done --body ok --task-id task_4 --dispatch-id ctx_nonjson --outcome succeeded"
NONJSON_OK=$'messageId=msg_abc123 lifecycle=completed autoReleaseAt=2026-11-09T01:00:00Z\nNext: Recorded. End your turn.'
NONJSON_ERR="Error: worker_identity_changed (expected term_1)"
python3 -I -c 'import json,sys
with open(sys.argv[1],"w") as f:
    f.write(json.dumps({"type":"user","message":{"role":"user","content":"You are a dispatched worker.\nSend: "+sys.argv[2]}})+"\n")
    f.write(json.dumps({"type":"assistant","message":{"id":"msg_nj1","content":[{"type":"tool_use","id":"tu_nj_err","name":"Bash","input":{"command":sys.argv[2]}}]}})+"\n")
    f.write(json.dumps({"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_nj_err","content":sys.argv[3]}]}})+"\n")
' "$T4" "$WD_CMD4" "$NONJSON_ERR"
run_hook "$WORKTREE" "s-nj" "$T4" "PostToolUse" "Bash" "$WD_CMD4" "$NONJSON_ERR" >/dev/null
nj_after_err="$(run_hook "$WORKTREE" "s-nj" "$T4" "PreToolUse" "Edit")"

python3 -I -c 'import json,sys
with open(sys.argv[1],"a") as f:
    f.write(json.dumps({"type":"assistant","message":{"id":"msg_nj2","content":[{"type":"tool_use","id":"tu_nj_ok","name":"Bash","input":{"command":sys.argv[2]}}]}})+"\n")
    f.write(json.dumps({"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_nj_ok","content":sys.argv[3]}]}})+"\n")
' "$T4" "$WD_CMD4" "$NONJSON_OK"
nj_after_transcript="$(run_hook "$WORKTREE" "s-nj" "$T4" "PreToolUse" "Edit")"

T4B="$TMP/t4b.jsonl"
python3 -I -c 'import json,sys
with open(sys.argv[1],"w") as f:
    f.write(json.dumps({"type":"user","message":{"role":"user","content":"You are a dispatched worker.\nSend: "+sys.argv[2]}})+"\n")
' "$T4B" "$WD_CMD4"
run_hook "$WORKTREE" "s-nj-post" "$T4B" "PostToolUse" "Bash" "$WD_CMD4" "$NONJSON_OK" >/dev/null
nj_after_post="$(run_hook "$WORKTREE" "s-nj-post" "$T4B" "PreToolUse" "Edit")"

if [ "$(decision "$nj_after_err")" = "allow" ] \
  && [ "$(decision "$nj_after_transcript")" = "deny" ] \
  && [ "$(decision "$nj_after_post")" = "deny" ]; then
  ok "accepts default non-JSON worker_done output while rejecting non-JSON error/worker_identity_changed"
else
  bad "non-JSON handling failed (err=$(decision "$nj_after_err") transcript=$(decision "$nj_after_transcript") post=$(decision "$nj_after_post"))"
fi

# 5. WORKER_DONE_RE matches after newline, &&, ||, or ;
T5="$TMP/t5.jsonl"
WD_CMD5="orca orchestration send --from term_1 --type worker_done --subject done --body ok --task-id task_5 --dispatch-id ctx_chain --outcome succeeded"
python3 -I -c 'import json,sys
with open(sys.argv[1],"w") as f:
    f.write(json.dumps({"type":"user","message":{"role":"user","content":"You are a dispatched worker.\nSend: "+sys.argv[2]}})+"\n")
' "$T5" "$WD_CMD5"

chain_ok=1
idx=0
for chained in \
  "cd /tmp && $WD_CMD5" \
  "true || $WD_CMD5" \
  "echo hi; $WD_CMD5" \
  $'cd /tmp\n'"$WD_CMD5"; do
  idx=$((idx + 1))
  s_id="s-chain-$idx"
  pre_self="$(run_hook "$WORKTREE" "$s_id" "$T5" "PreToolUse" "Bash" "$chained")"
  run_hook "$WORKTREE" "$s_id" "$T5" "PostToolUse" "Bash" "$chained" '{"ok":true}' >/dev/null
  post_edit="$(run_hook "$WORKTREE" "$s_id" "$T5" "PreToolUse" "Edit")"
  pre_retry="$(run_hook "$WORKTREE" "$s_id" "$T5" "PreToolUse" "Bash" "$chained")"
  if [ "$(decision "$pre_self")" != "allow" ] || [ "$(decision "$post_edit")" != "deny" ] || [ "$(decision "$pre_retry")" != "allow" ]; then
    chain_ok=0
  fi
done

if [ "$chain_ok" -eq 1 ]; then
  ok "matches worker_done after &&, ||, ;, and newline"
else
  bad "failed to match worker_done after command separators or newline"
fi

# 6. A fullstack-dev worker_done needs a Review: PASS at the PR head (#1675)
mkdir -p "$TMP/fakebin"
cat >"$TMP/fakebin/gh" <<'GH'
#!/usr/bin/env bash
[ -f "$FAKE_PR_JSON" ] || exit 1
cat "$FAKE_PR_JSON"
GH
chmod +x "$TMP/fakebin/gh"
export FAKE_PR_JSON="$TMP/pr6.json"
HEAD6=3333333333333333333333333333333333333333
T6="$TMP/t6.jsonl"
python3 -I -c 'import json,sys
with open(sys.argv[1],"w") as f:
    f.write(json.dumps({"type":"user","message":{"role":"user","content":"You are a dispatched worker.\nWorker role: fullstack-dev\nSend: orca orchestration send --type worker_done --task-id task_6 --dispatch-id ctx_six"}})+"\n")
' "$T6"
WD6="orca orchestration send --from term_1 --type worker_done --subject done --body ok --task-id task_6 --dispatch-id ctx_six --outcome succeeded"
printf '{"number":9,"headRefOid":"%s","comments":[{"body":"no review here"}]}' "$HEAD6" >"$FAKE_PR_JSON"
deny6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "$WD6")"
if [ "$(decision "$deny6")" = "deny" ] && grep -qF "pr-review.sh 9 $HEAD6" <<<"$deny6"; then
  ok "fullstack-dev worker_done without Review: PASS is denied with the pr-review.sh command"
else
  bad "fullstack-dev worker_done without a Review was not denied ($deny6)"
fi
failed6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "${WD6/succeeded/failed}")"
[ "$(decision "$failed6")" = "allow" ] && ok "--outcome failed needs no Review" || bad "failed outcome was denied ($failed6)"
blocked6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "${WD6/succeeded/blocked}")"
[ "$(decision "$blocked6")" = "allow" ] && ok "--outcome blocked needs no Review (outcome reaches check-builder-review)" || bad "blocked outcome was denied ($blocked6)"
blocked6b="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "${WD6/--outcome succeeded/--outcome=blocked}")"
[ "$(decision "$blocked6b")" = "allow" ] && ok "--outcome=blocked needs no Review" || bad "--outcome=blocked was denied ($blocked6b)"
WDQ="orca orchestration send --from term_1 --type worker_done --outcome failed --body \"\$(cat <<'EOF'
gh said \"can't connect\"
EOF
)\" --task-id task_6 --dispatch-id ctx_six"
oddq6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "$WDQ")"
[ "$(decision "$oddq6")" = "allow" ] && ok "--outcome failed with an unsplittable quoted body is still allowed" || bad "unsplittable failed report was denied ($oddq6)"
WDQB="orca orchestration send --from term_1 --type worker_done --body \"\$(cat <<'EOF'
gh said \"can't --outcome blocked\"
EOF
)\" --outcome succeeded --task-id task_6 --dispatch-id ctx_six"
oddb6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "$WDQB")"
[ "$(decision "$oddb6")" = "deny" ] && ok "succeeded worker_done with an unsplittable body mentioning --outcome blocked is denied" || bad "unsplittable body skipped the review gate ($oddb6)"
chain6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "echo --outcome blocked && $WD6")"
[ "$(decision "$chain6")" = "deny" ] && ok "an --outcome blocked in an earlier chained command does not exempt worker_done" || bad "chained echo skipped the review gate ($chain6)"
dup6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "${WD6/--outcome succeeded/--outcome blocked --outcome succeeded}")"
[ "$(decision "$dup6")" = "deny" ] && ok "duplicate --outcome blocked --outcome succeeded is denied" || bad "duplicate outcome skipped the review gate ($dup6)"
dupf6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "${WD6/--outcome succeeded/--outcome failed --outcome=failed}")"
[ "$(decision "$dupf6")" = "allow" ] && ok "every --outcome failed still needs no Review" || bad "all-failed duplicate was denied ($dupf6)"
for word in blocked failed; do
  body6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "${WD6/--body ok/--body \"see --outcome $word notes\"}")"
  [ "$(decision "$body6")" = "deny" ] && ok "succeeded worker_done mentioning --outcome $word in --body is still denied" || bad "--body text skipped the review gate for $word ($body6)"
done
printf '{"number":9,"headRefOid":"%s","comments":[{"body":"Review: PASS head=%s model=sonnet"}]}' "$HEAD6" "$HEAD6" >"$FAKE_PR_JSON"
pass6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six" "$T6" "PreToolUse" "Bash" "$WD6")"
[ "$(decision "$pass6")" = "allow" ] && ok "worker_done with Review: PASS at the head is allowed" || bad "worker_done with a Review was denied ($pass6)"
T6B="$TMP/t6b.jsonl"
sed 's/Worker role: fullstack-dev/Worker role: qa-sdet/' "$T6" >"$T6B"
printf '{"number":9,"headRefOid":"%s","comments":[]}' "$HEAD6" >"$FAKE_PR_JSON"
other6="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "s-six-b" "$T6B" "PreToolUse" "Bash" "$WD6")"
[ "$(decision "$other6")" = "allow" ] && ok "another role is not gated" || bad "qa-sdet was gated ($other6)"

# 7. A reopened follow-up lifts the post-worker_done lock without --dispatch-id, and the next worker_done locks again (#3029)
WD7="orca orchestration send --from term_1 --type worker_done --subject done --body ok --task-id task_7 --dispatch-id ctx_seven --outcome succeeded"
NUDGE7=$'\nYou have 1 orchestration message. Run `orca orchestration check --terminal term_1`.\n'
# start7 <name> [role]: a brief for ctx_seven in $T7, session s7-<name>
start7() {
  S7="s7-$1"; T7="$TMP/$S7.jsonl"
  python3 -I -c 'import json,sys
print(json.dumps({"type":"user","message":{"role":"user","content":"You are a dispatched worker.\nWorker role: "+sys.argv[2]+"\nSend: "+sys.argv[1]}}))' "$WD7" "${2:-qa-sdet}" >"$T7"
}
# say7 <text> [kind]: append a message; kind is user (default), queued, notification or summary
say7() {
  python3 -I -c 'import json,sys
text, kind = sys.argv[1], sys.argv[2]
o = {"type":"user","message":{"role":"user","content":text}}
if kind == "queued":
    o = {"type":"attachment","attachment":{"type":"queued_command","prompt":text,"commandMode":"prompt","origin":{"kind":"human"}}}
elif kind == "notification":
    o["origin"] = {"kind":"task-notification"}
elif kind == "summary":
    o["isCompactSummary"] = True
print(json.dumps(o))' "$1" "${2:-user}" >>"$T7"
}
# done7 <command>: a successful worker_done, reported by PostToolUse and written to the transcript
done7() {
  run_hook "$WORKTREE" "$S7" "$T7" "PostToolUse" "Bash" "$1" '{"ok":true}' >/dev/null
  python3 -I -c 'import json,sys
print(json.dumps({"type":"assistant","message":{"id":"msg_d","content":[{"type":"tool_use","id":"tu_d","name":"Bash","input":{"command":sys.argv[1]}}]}}))
print(json.dumps({"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_d","content":"{\"ok\":true}"}]}}))' "$1" >>"$T7"
}
# expect7 <deny|allow> <label>: the decision for both Edit and Bash
expect7() {
  local e b
  e="$(decision "$(run_hook "$WORKTREE" "$S7" "$T7" "PreToolUse" "Edit")")"
  b="$(decision "$(run_hook "$WORKTREE" "$S7" "$T7" "PreToolUse" "Bash" "echo work")")"
  if [ "$e" = "$1" ] && [ "$b" = "$1" ]; then ok "$2"; else bad "$2 (want $1, edit=$e bash=$b)"; fi
}

start7 plain; done7 "$WD7"
expect7 deny "locked right after worker_done"
say7 "Thanks, looks good."
say7 "The report for dispatch:ctx_seven is fine."
say7 $'From: the docs page\nnothing to do'
expect7 deny "plain messages and the finished dispatch's own id keep the lock"
say7 "<task-notification><summary>orca orchestration check --terminal term_1</summary></task-notification>" notification
say7 $'Summary:\nDispatch: ctx_other\nYou have 1 orchestration message. Run `orca orchestration check`.' summary
expect7 deny "a task notification or compaction summary quoting Orca text keeps the lock"

n7=0
for msg7 in "Dispatch: ctx_new" "Rework needed on dispatch:ctx_new" "$NUDGE7" \
  $'New messages\nYou have new orchestration messages. Read them with the `check` command above, then continue.' \
  $'From: dispatch:ctx_boss\nSubject: rework' "GO on PR 9. Run orca orchestration check --terminal term_1"; do
  n7=$((n7 + 1)); start7 "open$n7"; done7 "$WD7"; say7 "$msg7"
  expect7 allow "unlocked by follow-up: $(tr '\n' ' ' <<<"$msg7" | cut -c1-50)"
done
start7 queued; done7 "$WD7"; say7 "$NUDGE7" queued
expect7 allow "unlocked by a follow-up queued while the worker was still ending its turn"

# Orca gives a follow-up its own dispatch id, which the nudge does not name.
for id7 in ctx_seven ctx_followup; do
  start7 "again-$id7"; done7 "$WD7"; say7 "$NUDGE7"
  done7 "${WD7/ctx_seven/$id7}"
  expect7 deny "locked again after the second worker_done ($id7)"
  say7 "ok thanks"
  expect7 deny "still locked after a plain message ($id7)"
  say7 "$NUDGE7"
  expect7 allow "a third turn unlocks too ($id7)"
done

start7 mail; done7 "$WD7"
mail7=1
for cmd7 in "orca orchestration check" "orca orchestration check --terminal term_1 --json"; do
  [ "$(decision "$(run_hook "$WORKTREE" "$S7" "$T7" "PreToolUse" "Bash" "$cmd7")")" = "allow" ] || mail7=0
done
[ "$mail7" -eq 1 ] && ok "a locked worker can read its mail" || bad "a locked worker cannot read its mail"
chain7=1
for cmd7 in "orca orchestration check && echo work" "orca orchestration check; echo work" "orca orchestration check | sh" \
  $'orca orchestration check\necho work' "orca orchestration check > file" 'orca orchestration check $(echo work)' "orca orchestration send --type status"; do
  [ "$(decision "$(run_hook "$WORKTREE" "$S7" "$T7" "PreToolUse" "Bash" "$cmd7")")" = "deny" ] || { chain7=0; echo "allowed: $cmd7"; }
done
[ "$chain7" -eq 1 ] && ok "the mail check carries no other command past the lock" || bad "a command chained to the mail check got past the lock"

# check7 <output> [command]: the worker reads its mail
check7() {
  python3 -I -c 'import json,sys
print(json.dumps({"type":"assistant","message":{"id":"msg_c","content":[{"type":"tool_use","id":"tu_c","name":"Bash","input":{"command":sys.argv[2]}}]}}))
print(json.dumps({"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_c","content":sys.argv[1]}]}}))' "$1" "${2:-orca orchestration check --terminal term_1}" >>"$T7"
}
MAIL7=$'msg_0123456789ab status from peer:boss\n  rework\n  Please fix the test.'
start7 read; check7 "$MAIL7" "git status; orca orchestration check"; done7 "$WD7"
check7 '{"ok":true,"result":{"messages":[],"count":0}}'
check7 "$MAIL7" "orca orchestration check --all"
expect7 deny "an empty mail check, or one that shows old mail again, keeps the lock"
check7 "$MAIL7"$'\n'"${MAIL7/0123456789ab/ba9876543210}"
expect7 allow "unlocked by new mail read with orca orchestration check"
done7 "$WD7"
expect7 deny "locked again after the worker_done that follows the mail"
check7 '{"ok":true,"result":{"messages":[{"id":"msg_aaaaaaaaaaaa","subject":"rework"}],"count":1}}' "orca orchestration check --json"
expect7 allow "unlocked by new mail read as JSON"

start7 mention; say7 "The verifier on dispatch:ctx_verifier found a typo."; done7 "$WD7"
expect7 deny "another dispatch named mid-task does not stop the lock"

start7 gate fullstack-dev; done7 "$WD7"; say7 "$NUDGE7"
gate7="$(PATH="$TMP/fakebin:$PATH" run_hook "$WORKTREE" "$S7" "$T7" "PreToolUse" "Bash" "${WD7/ctx_seven/ctx_followup}")"
[ "$(decision "$gate7")" = "deny" ] && ok "a reopened builder still needs Review: PASS" || bad "reopened builder skipped the review gate ($gate7)"

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
