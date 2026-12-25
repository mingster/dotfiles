#!/usr/bin/env bash
# Tests for worker-watch.sh using a fake `orca` on PATH.
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat > "$tmp/bin/orca" <<'FAKE'
#!/usr/bin/env bash
# FAKE_DIR holds workers.json, terminals.json (terminals-<environment>.json for another host), show-<dispatch>.json
# and <handle>.txt (one screen line per line).
case "$*" in
  "orchestration worker-list"*)
    if [[ "$*" == *"--cursor page2"* ]]; then
      cat "$FAKE_DIR/workers-page2.json"
    else
      cat "$FAKE_DIR/workers.json"
    fi ;;
  "orchestration worker-show"*)
    echo "$*" >> "$FAKE_DIR/worker-shows.log"
    d=$(echo "$*" | sed -E 's/.*--dispatch ([^ ]+).*/\1/')
    cat "$FAKE_DIR/show-$d.json" 2>/dev/null || exit 1 ;;
  "terminal list"*)
    e=$(echo "$*" | sed -nE 's/.*--environment ([^ ]+).*/\1/p')
    if [ -n "$e" ]; then cat "$FAKE_DIR/terminals-$e.json" 2>/dev/null || exit 1
    else cat "$FAKE_DIR/terminals.json"; fi ;;
  "terminal read"*)
    echo "$*" >> "$FAKE_DIR/terminal-reads.log"
    if [[ "$*" == *"--environment down"* ]]; then
      exit 1
    fi
    h=$(echo "$*" | sed -E 's/.*--terminal ([^ ]+).*/\1/')
    python3 -c '
import json, sys
print(json.dumps({"ok": True, "result": {"terminal": {"tail": open(sys.argv[1]).read().splitlines()}}}))
' "$FAKE_DIR/$h.txt" ;;
  *) exit 1 ;;
esac
FAKE
chmod +x "$tmp/bin/orca"
# Fake gh: prints prs.json (default no PRs), fails with FAKE_GH_FAIL, hangs with FAKE_GH_SLEEP.
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_DIR/gh.log"
[ -z "${FAKE_GH_FAIL:-}" ] || { echo "HTTP 401" >&2; exit 1; }
[ -z "${FAKE_GH_SLEEP:-}" ] || sleep "$FAKE_GH_SLEEP"
case "$*" in "issue view"*) cat "$FAKE_DIR/labels.txt" 2>/dev/null; exit 0 ;; esac
if [ -f "$FAKE_DIR/prs.json" ]; then cat "$FAKE_DIR/prs.json"; else echo '[]'; fi
FAKE
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp"

pass=0; fail=0
check() { # name expected_exit output_regex
  out=$("$here/worker-watch.sh" run_x 2>&1); code=$?
  if [ "$code" = "$2" ] && echo "$out" | grep -qE "$3"; then pass=$((pass+1)); echo "ok   $1"
  else fail=$((fail+1)); echo "FAIL $1 (exit $code)"; echo "$out"; fi
}
workers() { # id:handle:outcome ...
  python3 -c '
import json, sys
ws = []
for a in sys.argv[1:]:
    d, h, o = a.split(":")
    ws.append({"dispatchId": d, "agentTerminalHandle": h, "projection": {"outcome": o}})
print(json.dumps({"ok": True, "result": {"workers": ws}}))
' "$@" > "$tmp/workers.json"
}
cat > "$tmp/terminals.json" <<EOF
{"ok":true,"result":{"terminals":[{"handle":"term_a","worktreePath":"$tmp/lead-queue"}]}}
EOF
workers ctx_a:term_a:in_progress
export FAKE_CALLS=10
printf 'Working on spec\nrunning tests --limit 40\nconst limit = 5\n' > "$tmp/term_a.txt"
check "all OK, bare word limit not flagged" 0 'ctx_a term_a OK'
cat > "$tmp/term_a.txt" <<'SCREEN'
  assertions) and initiated the Playwright regression test suite. I am waiting for the test execution to complete.
────────────────────────────────────────
>

SCREEN
export FAKE_CALLS=10
check "antigravity ended turn at empty prompt" 4 'ctx_a term_a IDLE'

cat > "$tmp/term_a.txt" <<'SCREEN'
⚠ There was a network issue connecting to the server, please try again.
Error ID: 95836a72-example
────────────────────────────────────────
>
SCREEN
check "antigravity network error at empty prompt" 4 'ctx_a term_a STOPPED .*network issue'

for prompt in '>' '›' '❯'; do
  printf 'Completed the current turn.\n────────────────────\n%s\n' "$prompt" > "$tmp/term_a.txt"
  check "empty provider prompt $prompt" 4 'ctx_a term_a IDLE'
  for busy in '⠋ Executing tests' 'Running tests' 'Thinking' '• Working (esc to interrupt)'; do
    printf '%s\n────────────────────\n%s\n' "$busy" "$prompt" > "$tmp/term_a.txt"
    check "busy screen $busy with prompt $prompt" 0 'ctx_a term_a OK'
  done
done

printf '> Continue with the tests\n' > "$tmp/term_a.txt"
check "nonempty input is not idle" 0 'ctx_a term_a OK'

cat > "$tmp/term_a.txt" <<'SRC'
+⚠ There was a network issue connecting to the server, please try again.
  12 | ⚠ There was a network issue connecting to the server, please try again.
echo "⚠ There was a network issue connecting to the server, please try again."
SRC
check "network error in source and diff not flagged" 0 'ctx_a term_a OK'

printf 'Individual quota reached. Resets in 4h51m\n' > "$tmp/term_a.txt"
check "antigravity quota" 4 'ctx_a term_a STOPPED .*quota'

printf 'You have hit your weekly limit (1%% left)\n' > "$tmp/term_a.txt"
check "weekly limit" 4 'ctx_a term_a STOPPED .*weekly limit'

printf '• Working (3m 21s • esc to interrupt)\n   ⚠ weekly limit: 25%% left · resets at 1:03 PM on 20 Oct · /status\n' > "$tmp/term_a.txt"
check "weekly warning while working not flagged" 0 'ctx_a term_a OK'

printf '■ Selected model is at capacity. Please try a different model.\n' > "$tmp/term_a.txt"
check "model at capacity" 4 'ctx_a term_a STOPPED .*capacity'

printf 'Error: spendLimitHit: true\n' > "$tmp/term_a.txt"
check "cursor spendLimitHit" 4 'ctx_a term_a STOPPED .*spendLimitHit'

printf 'Switch to a different model or set a Spend Limit\n' > "$tmp/term_a.txt"
check "cursor Claude allowance spent" 4 'ctx_a term_a STOPPED .*Spend Limit'

printf "You've hit your usage limit\nSwitch to a cheaper model\n" > "$tmp/term_a.txt"
check "cursor usage limit" 4 'ctx_a term_a STOPPED .*usage limit'

printf 'Workspace Trust Required\nDo you trust the contents of this directory?\n[a] Trust this workspace\n[q] Quit\n' > "$tmp/term_a.txt"
check "cursor trust dialog" 4 'ctx_a term_a BLOCKED_DIALOG .*Trust Required'

printf 'Bash command\n  rm -rf /tmp/x\nDo you want to proceed?\n> 1. Yes\n  2. No\n' > "$tmp/term_a.txt"
check "pending tool approval" 4 'ctx_a term_a BLOCKED_APPROVAL .*Do you want to proceed'

printf 'grep "Do you want to proceed?" notes.md\nWorking\n' > "$tmp/term_a.txt"
check "approval text in a command is not a prompt" 0 'ctx_a term_a OK'

printf 'Working\nctx: 79%%\n' > "$tmp/term_a.txt"
check "ctx 79 is OK" 0 'ctx_a term_a OK'

printf 'Working\nopus | ctx: 80%%\n' > "$tmp/term_a.txt"
check "ctx 80 LOW_CONTEXT" 4 'ctx_a term_a LOW_CONTEXT .*80%'

printf 'Working\nContext limit reached. Run /compact to continue\n' > "$tmp/term_a.txt"
check "context limit STOPPED" 4 'ctx_a term_a STOPPED .*Context limit'

printf 'Claude usage limit reached. Your limit will reset at 5pm\n' > "$tmp/term_a.txt"
check "claude usage limit" 4 'ctx_a term_a STOPPED .*usage limit'

printf 'ok\n⚠ Individual quota reached\nmore\nlines\nbelow\nthis\nnotice\nhere\nand\nmore\nstuff\n' > "$tmp/term_a.txt"
check "notice marker above the tail" 4 'ctx_a term_a STOPPED .*quota'

# A diff of worker-watch.sh itself: every phrase sits inside a code line.
cat > "$tmp/term_a.txt" <<'SRC'
+    r"Individual quota reached|\bResets in \d|weekly limit.*% left"
+    r"|spendLimitHit: true|usage limit reached|limit will reset|Context limit reached"
  12 | grep -iE 'quota|usage limit|spendLimitHit' "$screen"
  13 | echo "Individual quota reached. Resets in 4h"
pattern='Context limit reached|weekly limit (1% left)'
printf 'Individual quota reached\n' > term.txt
Reading worker-watch.sh
SRC
check "own source on screen not flagged" 0 'ctx_a term_a OK'

workers ctx_a:term_a:succeeded ctx_b:term_b:in_progress
printf 'Working\n' > "$tmp/term_b.txt"
out=$("$here/worker-watch.sh" run_x); code=$?
if [ "$code" = 0 ] && ! echo "$out" | grep -q ctx_a && echo "$out" | grep -q 'ctx_b term_b OK'; then pass=$((pass+1)); echo "ok   settled skipped"; else fail=$((fail+1)); echo "FAIL settled skipped"; echo "$out"; fi

"$here/worker-watch.sh" >/dev/null 2>&1
if [ $? = 2 ]; then pass=$((pass+1)); echo "ok   usage exit 2"
else fail=$((fail+1)); echo "FAIL usage exit 2"; fi

# Pretty-printed CLI responses with 101 dispatches across two pages.
python3 - "$tmp" <<'PYFIXTURE'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
workers = [{"dispatchId": f"ctx_p{i}", "agentTerminalHandle": f"term_p{i}",
            "projection": {"outcome": "in_progress"}} for i in range(101)]
for name, rows, page in [("workers.json", workers[:100], {"hasMore": True, "nextCursor": "page2"}),
                         ("workers-page2.json", workers[100:], {"hasMore": False})]:
    (root / name).write_text(json.dumps({"ok": True, "result": {"workers": rows, "page": page}}, indent=2))
for i in range(101):
    (root / f"term_p{i}.txt").write_text("Working on dispatch\n")
PYFIXTURE
out=$("$here/worker-watch.sh" run_x 2>&1); code=$?
if [ "$code" = 0 ] && [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 101 ] &&
   [ "$(printf '%s\n' "$out" | sort -u | wc -l | tr -d ' ')" = 101 ] &&
   echo "$out" | grep -qx 'ctx_p0 term_p0 OK' && echo "$out" | grep -qx 'ctx_p100 term_p100 OK'; then
  pass=$((pass+1)); echo "ok   pretty-printed pages observe all 101 dispatches exactly once"
else
  fail=$((fail+1)); echo "FAIL pretty-printed pages (exit $code)"; echo "$out"
fi

# Current Orca worker-list: top level nextCursor, no page object.
python3 - "$tmp" <<'PYFIXTURE'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
workers = [{"dispatchId": f"ctx_p{i}", "agentTerminalHandle": f"term_p{i}",
            "projection": {"outcome": "in_progress"}} for i in range(101)]
(root / "workers.json").write_text(json.dumps({"ok": True, "result": {"workers": workers[:100], "scope": {"source": "flag"}, "nextCursor": "page2", "warnings": []}}))
(root / "workers-page2.json").write_text(json.dumps({"ok": True, "result": {"workers": workers[100:], "scope": {"source": "flag"}, "warnings": []}}))
PYFIXTURE
out=$("$here/worker-watch.sh" run_x 2>&1); code=$?
if [ "$code" = 0 ] && echo "$out" | grep -qx 'ctx_p100 term_p100 OK'; then
  pass=$((pass+1)); echo "ok   nextCursor pages observe the dispatch on page two"
else
  fail=$((fail+1)); echo "FAIL nextCursor pages (exit $code)"; echo "$out"
fi
# A cursor that repeats is a partial read: fail instead of judging the first page alone.
python3 - "$tmp" <<'PYFIXTURE'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
doc = json.loads((root / "workers-page2.json").read_text())
doc["result"]["nextCursor"] = "page2"
(root / "workers-page2.json").write_text(json.dumps(doc))
PYFIXTURE
"$here/worker-watch.sh" run_x >/dev/null 2>&1; code=$?
if [ "$code" = 2 ]; then pass=$((pass+1)); echo "ok   repeated cursor exits 2"
else fail=$((fail+1)); echo "FAIL repeated cursor exits $code"; fi

# Remote-only coverage preserving endpoint/environment
: > "$tmp/terminal-reads.log"
cat > "$tmp/workers.json" <<EOF
{"ok":true,"result":{"workers":[{"dispatchId":"ctx_rem","agentTerminalHandle":"term_rem","projection":{"outcome":"in_progress","host":{"kind":"remote","id":"remote-env","connected":true}}}],"page":{"hasMore":false}}}
EOF
printf 'Remote worker active\n' > "$tmp/term_rem.txt"
check "remote-only dispatches read terminal with environment" 0 'ctx_rem term_rem OK'
if grep -q -- '--environment remote-env.*--terminal term_rem' "$tmp/terminal-reads.log"; then
  pass=$((pass+1)); echo "ok   remote terminal read preserves issuing server environment"
else
  fail=$((fail+1)); echo "FAIL remote terminal read did not pass issuing server environment"
fi

# Disconnected host coverage
cat > "$tmp/workers.json" <<EOF
{"ok":true,"result":{"workers":[{"dispatchId":"ctx_disc","agentTerminalHandle":"term_disc","projection":{"outcome":"in_progress","host":{"kind":"remote","id":"remote-down","connected":false}}}],"page":{"hasMore":false}}}
EOF
check "disconnected host produces unknown coverage, never healthy" 4 'ctx_disc term_disc UNKNOWN_COVERAGE'

# Current Orca worker-list rows: state/liveness/terminal, no dispatchStatus, agentTerminalHandle or projection.
cat > "$tmp/workers.json" <<EOF
{"ok":true,"result":{"workers":[{"dispatchId":"ctx_flat","state":"ready","liveness":"live","terminal":"term_flat","workspace":"repo1::$tmp/x","host":"local"},
 {"dispatchId":"ctx_done","state":"succeeded","liveness":"exited","terminal":"term_done","host":"local"}]}}
EOF
printf 'Working on spec\n' > "$tmp/term_flat.txt"; printf '> \n' > "$tmp/term_done.txt"
check "flat rows: live worker is watched" 0 'ctx_flat term_flat OK'
out=$(cd "$tmp" && timeout 60 "$here/worker-watch.sh" run_x 2>&1)
if ! printf '%s' "$out" | grep -q ctx_done; then pass=$((pass+1)); echo "ok   flat rows: succeeded worker is skipped"
else fail=$((fail+1)); echo "FAIL flat rows: succeeded worker is skipped"; echo "$out"; fi

# CONFLICTING PR watch
workers ctx_a:term_a:in_progress
printf 'Working\n' > "$tmp/term_a.txt"
cat > "$tmp/prs.json" <<'EOF'
[{"number":41,"headRefName":"mingster/issue-41","mergeable":"CONFLICTING","url":"https://github.com/o/r/pull/41"},
 {"number":42,"headRefName":"mingster/issue-42","mergeable":"MERGEABLE","url":"https://github.com/o/r/pull/42"},
 {"number":43,"headRefName":"mingster/issue-43","mergeable":"UNKNOWN","url":"https://github.com/o/r/pull/43"}]
EOF
check "conflicting PR flagged with repo and branch" 4 'CONFLICTING_PR o/r#41 mingster/issue-41'
out=$("$here/worker-watch.sh" run_x 2>&1)
if echo "$out" | grep -q 'ctx_a term_a OK' && ! echo "$out" | grep -qE '#4[23]'; then
  pass=$((pass+1)); echo "ok   mergeable and unknown PRs not flagged, workers still listed"
else fail=$((fail+1)); echo "FAIL mergeable and unknown PRs"; echo "$out"; fi
: > "$tmp/gh.log"
WORKER_WATCH_PR_REPOS="o/r x/y" "$here/worker-watch.sh" run_x >/dev/null 2>&1
if grep -q -- '--repo o/r' "$tmp/gh.log" && grep -q -- '--repo x/y' "$tmp/gh.log"; then
  pass=$((pass+1)); echo "ok   configured repos each read"
else fail=$((fail+1)); echo "FAIL configured repos"; cat "$tmp/gh.log"; fi
: > "$tmp/gh.log"
WORKER_WATCH_SKIP_PR_CONFLICTS=1 check "skip flag: no gh call, workers OK" 0 'ctx_a term_a OK'
if [ ! -s "$tmp/gh.log" ]; then pass=$((pass+1)); echo "ok   skip flag never calls gh"
else fail=$((fail+1)); echo "FAIL skip flag called gh"; fi
FAKE_GH_FAIL=1 check "gh failure degrades to a note, exit 0" 0 'PR conflict check skipped'
FAKE_GH_SLEEP=5 WORKER_WATCH_GH_TIMEOUT=1 check "gh timeout degrades to a note, exit 0" 0 'PR conflict check skipped'
echo 'not json' > "$tmp/prs.json"
check "unreadable gh output degrades, exit 0" 0 'unreadable gh output'
rm -f "$tmp/prs.json"
printf 'Working\nopus | ctx: 85%%\n' > "$tmp/term_a.txt"
FAKE_GH_FAIL=1 check "gh failure keeps a real worker finding" 4 'ctx_a term_a LOW_CONTEXT'

# Empty environment field (#2996): a local row has no environment, and a tab split handed it the next field ("0").
workers ctx_a:term_a:in_progress
printf 'Working\n' > "$tmp/term_a.txt"
: > "$tmp/terminal-reads.log"
check "local row reads cleanly" 0 'ctx_a term_a OK'
if ! grep -q -- '--environment' "$tmp/terminal-reads.log"; then pass=$((pass+1)); echo "ok   local row is read with no --environment"
else fail=$((fail+1)); echo "FAIL local row was read with an environment"; cat "$tmp/terminal-reads.log"; fi

# A worker on another host (#2996). The row is what the coordinator's `worker-list --include-remote` returned for
# it (recorded 2026-12-26, ids and host name replaced): no terminal, no projection. Its handle comes from its host.
remote_row() { # dispatch host
  printf '{"ok":true,"result":{"workers":[{"dispatchId":"%s","taskId":"task_rh","state":"ready","host":"%s","asOf":"2026-12-25T17:49:45Z"}]}}\n' "$1" "$2" > "$tmp/workers.json"
}
remote_row ctx_rh hostb
cat > "$tmp/show-ctx_rh.json" <<'EOF'
{"ok":true,"result":{"dispatchId":"ctx_rh","taskId":"task_rh","state":"ready","stage":"input_accepted","liveness":"live","activity":"working","terminal":"term_rh","terminalState":"active","workspace":"repo1::/w/x","coordinatedFrom":"hosta"}}
EOF
printf 'Remote worker active\n' > "$tmp/term_rh.txt"
: > "$tmp/terminal-reads.log"; : > "$tmp/worker-shows.log"
check "remote row without a local handle is read on its host" 0 'ctx_rh term_rh OK'
if grep -q -- '--dispatch ctx_rh --environment hostb' "$tmp/worker-shows.log" \
    && grep -q -- '--environment hostb --terminal term_rh' "$tmp/terminal-reads.log"; then
  pass=$((pass+1)); echo "ok   remote handle is asked of and read on the worker's host"
else fail=$((fail+1)); echo "FAIL remote handle lookup"; cat "$tmp/worker-shows.log" "$tmp/terminal-reads.log"; fi
remote_row ctx_gone hostb
check "remote row with no handle on its host is unknown coverage, not dropped" 4 'ctx_gone - UNKNOWN_COVERAGE'
remote_row ctx_ended hostb
echo '{"ok":true,"result":{"dispatchId":"ctx_ended","state":"stopped","liveness":"exited","terminal":"term_e","terminalState":"released"}}' > "$tmp/show-ctx_ended.json"
out=$("$here/worker-watch.sh" run_x 2>&1); code=$?
if [ "$code" = 0 ] && ! printf '%s' "$out" | grep -q ctx_ended; then pass=$((pass+1)); echo "ok   remote row its host says has ended is skipped"
else fail=$((fail+1)); echo "FAIL ended remote row (exit $code)"; echo "$out"; fi
workers ctx_a:term_a:in_progress ctx_nofile:term_nofile:in_progress
check "unreadable local screen is unknown coverage and the rest is still read" 4 'ctx_nofile term_nofile UNKNOWN_COVERAGE'
check "readable row beside an unreadable one" 4 'ctx_a term_a OK'

# SILENT <minutes> (#2996): the screen reads OK but the terminal printed nothing for the worker's limit.
quiet_terminal() { # file handle minutes_ago title [worktreePath]
  python3 -c '
import json, sys, time
f, handle, minutes, title, path = sys.argv[1:6]
last = int((time.time() - float(minutes) * 60) * 1000) if minutes != "none" else 0
print(json.dumps({"ok": True, "result": {"terminals": [
    {"handle": handle, "title": title, "worktreePath": path, "lastOutputAt": last, "connected": True}]}}))
' "$1" "$2" "$3" "$4" "${5:-}" > "$tmp/$1"
}
workers ctx_a:term_a:in_progress
quiet_terminal terminals.json term_a 40 '#77|fullstack-dev'
check "silent past the default 30 minutes" 4 'ctx_a term_a SILENT 40$'
quiet_terminal terminals.json term_a 25 '#77|fullstack-dev'
check "quiet inside the default limit is OK" 0 'ctx_a term_a OK'
quiet_terminal terminals.json term_a 16 '#77|qa-sdet'
check "verifier limit is 15 minutes" 4 'ctx_a term_a SILENT 16$'
quiet_terminal terminals.json term_a 14 '#77|secops-finops'
check "verifier quiet inside 15 minutes is OK" 0 'ctx_a term_a OK'
quiet_terminal terminals.json term_a 6 '#77|fullstack-dev'
WORKER_WATCH_SILENT_MINUTES=5 check "WORKER_WATCH_SILENT_MINUTES sets the limit" 4 'ctx_a term_a SILENT 6$'
quiet_terminal terminals.json term_a none '#77|fullstack-dev'
check "no known output time is never silent" 0 'ctx_a term_a OK'
quiet_terminal terminals.json term_a 90 '#77|fullstack-dev'
printf 'Working\nopus | ctx: 85%%\n' > "$tmp/term_a.txt"
check "silence never replaces a more specific verdict" 4 'ctx_a term_a LOW_CONTEXT'
printf 'Working\n' > "$tmp/term_a.txt"
# Size label: read only for a checkout on this machine, from the repo of its origin remote.
mkdir "$tmp/checkout"
git -C "$tmp/checkout" init -q
git -C "$tmp/checkout" remote add origin git@github.com:o/r.git
quiet_terminal terminals.json term_a 12 '#77|fullstack-dev' "$tmp/checkout"
: > "$tmp/gh.log"; echo 'size:S' > "$tmp/labels.txt"
check "size:S limit is 10 minutes" 4 'ctx_a term_a SILENT 12$'
if grep -q -- 'issue view 77 --repo o/r' "$tmp/gh.log"; then pass=$((pass+1)); echo "ok   size label is read from the checkout's repo"
else fail=$((fail+1)); echo "FAIL size label lookup"; cat "$tmp/gh.log"; fi
printf 'P1\nsize:M\n' > "$tmp/labels.txt"
check "size:M quiet 12 minutes is OK" 0 'ctx_a term_a OK'
quiet_terminal terminals.json term_a 22 '#77|fullstack-dev' "$tmp/checkout"
check "size:M limit is 20 minutes" 4 'ctx_a term_a SILENT 22$'
echo 'size:L' > "$tmp/labels.txt"
check "size:L quiet 22 minutes is OK" 0 'ctx_a term_a OK'
rm -f "$tmp/labels.txt"
check "no size label quiet 22 minutes is OK" 0 'ctx_a term_a OK'
FAKE_GH_FAIL=1 check "unreadable labels keep the 30 minute limit" 0 'ctx_a term_a OK'
# A worker on another host: its own host's terminal list gives the clock.
remote_row ctx_rh hostb
quiet_terminal terminals-hostb.json term_rh 45 '#78|fullstack-dev' /w/x
check "silent worker on another host" 4 'ctx_rh term_rh SILENT 45$'
rm -f "$tmp/terminals-hostb.json"
check "host whose terminal list cannot be read is never silent" 0 'ctx_rh term_rh OK'

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
