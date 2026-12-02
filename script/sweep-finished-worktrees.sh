# shellcheck shell=bash disable=SC2154
# Finished worktree sweep (#2220, #2215 decision 4B). Sourced by wrap-up.sh, never run on its own: it reuses wrap-up's
# in_use check, Orca inventory ($tmp/terminals, $tmp/worker-pages, $tmp/active), bounded calls and fail_item.
# A non main Orca worktree is removed, its branch kept, only when every check below passes. Each kept worktree is printed
# with its reason; a dry run prints "Remove" for the rest and changes nothing. Rules and log: docs/agents/fleet-install.md.
# Settled (#2296): a merged or closed PR, or an ended dispatch (failed, stopped, settled) with no open PR, skips the 72 hour
# idle wait (terminal output and file age). Every other check stays: live dispatch, coordinator terminal, running agent,
# uncommitted edits, commits not on a remote, and in use.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then echo 'sweep-finished-worktrees.sh: sourced by wrap-up.sh; run wrap-up.sh instead' >&2; exit 2; fi
sweep_idle_minutes=$((72 * 60))
sweep_log=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}/worktree-removals.log
# Sets sweep_reason to why the worktree stays and returns 0, or sets sweep_pr ("<number> <state>") and returns 1 when it
# may go. Idle terminals in it are listed in $tmp/sweep-close. <path> is canonical, <alt> the spelling Orca reported.
finished_keep_reason() { # <path> <alt> <orca id>
  local wt=$1 alt=$2 oid=${3:-} gd branch head status_out prs n pr_found ended=0 settled=''
  sweep_pr=''; sweep_reason=''; sweep_note=''; : > "$tmp/sweep-close"
  head=$(git -C "$wt" rev-parse -q --verify HEAD 2>/dev/null) || { sweep_reason='unreadable'; return 0; }
  branch=$(git -C "$wt" symbolic-ref --short -q HEAD 2>/dev/null) || branch=''
  # A live worker: an unsettled dispatch names it or a folder inside it, or an agent runs in one of its terminals.
  if awk -v w="$wt" '$0 == w || index($0, w "/") == 1 { f = 1 } END { exit !f }' "$tmp/sweep-dispatch-paths"; then
    sweep_reason='unsettled dispatch'; return 0
  fi
  # Terminals in it: this run's own or a Run coordinator's, or an agent, keeps it, as does output of unknown age. Output within
  # 72 hours keeps it unless the worktree turns out settled below (a finished worker's shell just wrote its last lines); the
  # rest are closed before removal.
  if ! jq -r --arg wt "$wt" --arg alt "$alt" --argjson idle_ms "$((sweep_idle_minutes * 60000))" --arg own "${ORCA_TERMINAL_HANDLE:-}" \
      --arg coordinators "$(cat "$tmp/h-coordinators" 2>/dev/null)" '
      .result.terminals[] | (.cwd // .worktreePath // "") as $p
      | select([$wt, $alt] | any(. as $w | $p == $w or ($p | startswith($w + "/"))))
      | (.handle // "") as $h | if $h != "" and (($h == $own) or ($coordinators | split("\n") | index([$h]) != null)) then "keep\tcoordinator or own terminal"
        elif .agentIdentity != null then "keep\tagent process"
        elif (.lastOutputAt | type) != "number" then "keep\tterminal output age unknown"
        elif .lastOutputAt > (now * 1000 - $idle_ms) then "recent\t" + (.handle // "")
        else "close\t" + (.handle // "") end' "$tmp/sweep-terminals" > "$tmp/sweep-terms" 2>/dev/null; then
    sweep_reason='terminal list unreadable'; return 0
  fi
  sweep_reason=$(awk -F '\t' '$1 == "keep" { print $2; exit }' "$tmp/sweep-terms")
  [ -z "$sweep_reason" ] || return 0
  # Clean, untracked files included. No optional locks, so this read never rewrites the index and resets the clock.
  # It comes before the idle clock: a plain git status elsewhere rewrites a dirty tree's index, so this names the real reason.
  status_out=$(git -C "$wt" --no-optional-locks status --porcelain 2>/dev/null) || { sweep_reason='status unreadable'; return 0; }
  if [ -n "$status_out" ]; then sweep_reason='uncommitted or untracked files'; return 0; fi
  # The PR for its branch, or for its head when detached. An open PR wins over an older merged or closed one. Read here so a
  # settled worktree skips the idle wait; its keep reasons (open, none, unavailable) apply after the unpushed check, as before.
  if [ -n "$branch" ]; then
    prs=$(cd "$wt" && bounded gh pr list --state all --head "$branch" --limit 100 --json number,state,headRefName,headRefOid 2>/dev/null) || prs=''
  else
    prs=$(cd "$wt" && bounded gh pr list --state all --search "$head" --limit 100 --json number,state,headRefName,headRefOid 2>/dev/null) || prs=''
  fi
  if ! pr_found=$(printf '%s' "$prs" | jq -er --arg b "$branch" --arg h "$head" '
      if type != "array" then error("bad") else . end
      | map(select(($b != "" and .headRefName == $b) or .headRefOid == $h))
      | if any(.[]; .state == "OPEN") then "open"
        elif length == 0 then "none"
        else (map(select(.state == "MERGED")) + map(select(.state == "CLOSED")))[0] // error("no merged or closed PR") | "\(.number) \(.state)" end' 2>/dev/null); then
    pr_found='unavailable'
  fi
  if awk -v w="$wt" '$0 == w || index($0, w "/") == 1 { f = 1 } END { exit !f }' "$tmp/sweep-ended-paths"; then ended=1; fi
  if [ -n "$oid" ] && grep -Fxq -- "$oid" "$tmp/sweep-ended-ids"; then ended=1; fi
  case "$pr_found" in
    open|unavailable) ;;
    none) [ "$ended" -ne 1 ] || settled='dispatch settled' ;;
    *) settled="PR $pr_found"; [ "$ended" -ne 1 ] || settled="$settled, dispatch settled" ;;
  esac
  # Unpushed work is named before any idle wait, so it keeps the worktree with its own reason.
  n=$(git -C "$wt" rev-list -n 1 HEAD --not --remotes 2>/dev/null) || { sweep_reason='unpushed check failed'; return 0; }
  if [ -n "$n" ]; then sweep_reason='commits not on the remote'; return 0; fi
  if [ -z "$settled" ]; then
    sweep_reason=$(awk -F '\t' '$1 == "recent" { print "terminal output within 72 hours"; exit }' "$tmp/sweep-terms")
    [ -z "$sweep_reason" ] || return 0
  fi
  awk -F '\t' '$1 == "close" || $1 == "recent" { print $2 }' "$tmp/sweep-terms" | sort -u > "$tmp/sweep-close"
  if grep -qx '' "$tmp/sweep-close"; then sweep_reason='terminal with no handle'; return 0; fi
  # Idle 72 hours: HEAD (its reflog moves on every commit), the index, and every file outside node_modules, .next and .git.
  # A settled worktree has no wait.
  if [ -z "$settled" ]; then
    gd=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || { sweep_reason='unreadable'; return 0; }
    if [ -n "$(find "$gd/HEAD" "$gd/index" "$gd/logs/HEAD" -mmin "-$sweep_idle_minutes" 2>/dev/null)" ]; then
      sweep_reason='idle under 72 hours (git)'; return 0
    fi
    if [ -n "$(find "$wt" -mindepth 1 \( -name node_modules -o -name .next -o -name .git \) -prune -o -mmin "-$sweep_idle_minutes" -print 2>/dev/null | head -1)" ]; then
      sweep_reason='idle under 72 hours (files)'; return 0
    fi
  fi
  case "$pr_found" in
    open) sweep_reason='open PR'; return 0 ;;
    unavailable) sweep_reason='PR lookup unavailable'; return 0 ;;
    none) [ -n "$settled" ] || { sweep_reason='no PR'; return 0; } ;;
  esac
  sweep_pr=$pr_found; [ "$pr_found" != none ] || sweep_pr='none ENDED'
  sweep_note=$settled
  # A process with its cwd, an open file or its command line here. With idle terminals still to close, their shells would
  # count, so the check waits for apply, after the close.
  if [ ! -s "$tmp/sweep-close" ] && in_use "$wt"; then sweep_reason=$busy; return 0; fi
  return 1
}
# Last step before the delete: re-check the tree, write and sync the log line, drop a node_modules link (never what it
# points to), then remove the worktree with its branch kept. A failed check or log write keeps it.
guarded_finished_worktree_rm() { # <orca id> <path>
  local id=$1 wt=$2 branch head link
  if [ -n "$(git -C "$wt" --no-optional-locks status --porcelain 2>/dev/null || echo unreadable)" ]; then
    printf 'Kept finished worktree %s (changed before removal)\n' "$wt"; return 1
  fi
  if in_use "$wt"; then printf 'Kept finished worktree %s (%s)\n' "$wt" "$busy"; return 1; fi
  head=$(git -C "$wt" rev-parse -q --verify HEAD 2>/dev/null) || head=''
  branch=$(git -C "$wt" symbolic-ref --short -q HEAD 2>/dev/null) || branch=''
  if ! mkdir -p "$(dirname "$sweep_log")" 2>/dev/null \
    || ! printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$wt" "${branch:-(detached)}" "$head" "${sweep_pr% *}" "${sweep_pr#* }" \
      | perl -MIO::Handle -e 'open(my $fh, ">>", $ARGV[0]) or exit 1; while (my $l = <STDIN>) { print {$fh} $l or exit 1 }
          $fh->flush or exit 1; $fh->sync or exit 1; close($fh) or exit 1;' "$sweep_log" 2>/dev/null; then
    fail_item "finished worktree $wt" "could not write $sweep_log; kept"
    printf 'Kept finished worktree %s (removal log write failed)\n' "$wt"; return 1
  fi
  while IFS= read -r link; do rm -f -- "$link"; done < <(find "$wt" -maxdepth 3 -name node_modules -type l 2>/dev/null)
  # An interrupted store clone leaves a .node_modules.store-tmp.* folder with read only folders that rm cannot delete (#2281).
  while IFS= read -r link; do chmod -R u+w -- "$link" 2>/dev/null; rm -rf -- "$link"; done \
    < <(find "$wt" -maxdepth 3 -name '.node_modules.store-tmp.*' -prune 2>/dev/null)
  if orca_call worktree rm --worktree "id:$id" --force >/dev/null 2>&1; then
    printf 'Removed finished worktree %s\n' "$wt"; printf '%s\n' "$wt" >> "$tmp/removed-paths"; return 0
  fi
  echo "Warning: could not remove finished worktree $wt." >&2; fail_item "finished worktree $wt" 'orca worktree rm failed'; return 1
}
sweep_finished_worktrees() {
  local wt_json="$tmp/sweep-worktrees" counts="$tmp/sweep-counts" id path wt reason handle why _
  : > "$counts"
  [ -n "${orca_bin:-}" ] && command -v "$orca_bin" >/dev/null 2>&1 || { echo 'Finished worktree sweep skipped: Orca unavailable'; return 0; }
  # Both inventories must be whole: a terminal or dispatch this run could not see might be working in any worktree.
  if [ "${terminals_have:-0}" -ne 1 ] || [ "${inventory_read:-0}" -ne 1 ] || grep -Fxq '*' "$tmp/active"; then
    echo 'Finished worktree sweep skipped: Orca terminal or dispatch inventory incomplete; all kept'
    fail_item 'finished worktrees' 'Orca inventory incomplete; all kept'; return 0
  fi
  # The listing from before this run's terminal close step joins the current one: a shell it just closed still counts
  # for the 72 hour output rule, so a dry run and apply decide alike. Not deduplicated: a keep in either copy holds.
  if [ -s "$tmp/local-terminals" ] && jq -e '.ok != false and (.result.terminals | type == "array") and (.result.truncated != true)' "$tmp/local-terminals" >/dev/null 2>&1; then
    jq -s '{ok: true, result: {terminals: [.[].result.terminals[]]}}' "$tmp/terminals" "$tmp/local-terminals" > "$tmp/sweep-terminals"
  else cp "$tmp/terminals" "$tmp/sweep-terminals"; fi
  if [ "$orca_wt_full" -eq 1 ] && [ ! -s "$tmp/removed-paths" ]; then cp "$tmp/orca-worktrees" "$wt_json"
  elif ! orca_call worktree list --json > "$wt_json" 2>/dev/null \
    || ! jq -e '.ok != false and ((.result.worktrees // []) | type == "array") and (.result.truncated != true)' "$wt_json" >/dev/null 2>&1; then
    echo 'Finished worktree sweep skipped: cannot read the worktree list'; fail_item 'finished worktrees' 'worktree list unreadable; all kept'; return 0
  fi
  # Worktrees an unsettled dispatch names, by its workspace or by its terminal's location.
  if ! jq -r --slurpfile t "$tmp/sweep-terminals" '
      ([$t[0].result.terminals[] | select((.handle // "") != "") | {key: (.handle // ""), value: (.cwd // .worktreePath // "")}] | from_entries) as $cwd
      | .result.workers[]? | select(((.dispatchStatus // .state) as $s | ["succeeded","completed","failed","cancelled","released","stopped"] | index($s)) or .stage == "released" or .terminalState == "released" or .liveness == "exited" | not)
      | ('"$(jq_worker_row_path_expr)"'), ($cwd[(.terminal | strings) // ""] // "") | select(. != "")' "$tmp/worker-pages" > "$tmp/sweep-dispatch-raw" 2>/dev/null; then
    echo 'Finished worktree sweep skipped: cannot read the dispatch list'; fail_item 'finished worktrees' 'dispatch list unreadable; all kept'; return 0
  fi
  while IFS= read -r path; do real "$path"; done < "$tmp/sweep-dispatch-raw" > "$tmp/sweep-dispatch-paths"
  # Worktrees only an ended dispatch (failed, stopped, settled, released) names: with a merged or closed PR or none, they are settled.
  if ! jq -r --slurpfile t "$tmp/sweep-terminals" '
      ([$t[0].result.terminals[] | select((.handle // "") != "") | {key: (.handle // ""), value: (.cwd // .worktreePath // "")}] | from_entries) as $cwd
      | .result.workers[]? | select(((.dispatchStatus // .state) as $s | ["succeeded","completed","failed","cancelled","released","stopped"] | index($s)) or .stage == "released" or .terminalState == "released" or .liveness == "exited")
      | ('"$(jq_worker_row_path_expr)"'), ($cwd[(.terminal | strings) // ""] // "") | select(. != "")' "$tmp/worker-pages" > "$tmp/sweep-ended-raw" 2>/dev/null; then
    echo 'Finished worktree sweep skipped: cannot read the dispatch list'; fail_item 'finished worktrees' 'dispatch list unreadable; all kept'; return 0
  fi
  while IFS= read -r path; do real "$path"; done < "$tmp/sweep-ended-raw" > "$tmp/sweep-ended-paths"
  # A row that names its worktree by Orca id only.
  jq -r '.result.workers[]? | select(((.dispatchStatus // .state) as $s | ["succeeded","completed","failed","cancelled","released","stopped"] | index($s)) or .stage == "released" or .terminalState == "released" or .liveness == "exited")
    | (.worktreeId // .projection.worktreeId // empty)' "$tmp/worker-pages" > "$tmp/sweep-ended-ids" 2>/dev/null || : > "$tmp/sweep-ended-ids"
  while IFS=$'\t' read -r id path; do
    [ -n "$id" ] && [ -n "$path" ] || continue
    if [ ! -d "$path" ]; then reason='missing'
    else
      wt=$(real "$path")
      if finished_keep_reason "$wt" "$path" "$id"; then reason=$sweep_reason; else reason=''; fi
    fi
    if [ -n "$reason" ]; then
      printf 'Kept finished worktree %s (%s)\n' "$path" "$reason"; printf '%s\n' "$reason" >> "$counts"; continue
    fi
    if [ "$apply" -eq 0 ]; then
      if [ -s "$tmp/sweep-close" ]; then printf 'Remove finished worktree %s (%s; closes %s idle terminals first)\n' "$path" "${sweep_note:-PR $sweep_pr}" "$(wc -l < "$tmp/sweep-close" | tr -d ' ')"
      else printf 'Remove finished worktree %s (%s)\n' "$path" "${sweep_note:-PR $sweep_pr}"; fi
      echo remove >> "$counts"; continue
    fi
    why=''
    while IFS= read -r handle; do ! grep -Fxq -- "$handle" "$tmp/closing" || continue; close_terminal --terminal "$handle" || { why=$close_terminal_err; break; }; done < "$tmp/sweep-close"
    if [ -n "$why" ]; then printf 'Kept finished worktree %s (%s)\n' "$path" "$why"; echo "$why" >> "$counts"; continue; fi
    # A closed shell can take a moment to let go of its directory.
    if [ -s "$tmp/sweep-close" ]; then for _ in 1 2 3 4 5; do in_use "$wt" || break; sleep 1; done; fi
    if guarded_finished_worktree_rm "$id" "$wt"; then echo remove >> "$counts"; else echo 'kept at removal' >> "$counts"; fi
  done < <(jq -r '.result.worktrees[]? | select((.isMainWorktree == true or .git.isMainWorktree == true) | not) | [.id // "", (.path // .workspacePath // "")] | @tsv' "$wt_json")
  printf 'finished worktrees: %s\n' "$(sort "$counts" | uniq -c | awk '{ c = $1; $1 = ""; printf "%s%s=%s", (NR > 1 ? ", " : ""), substr($0, 2), c }')"
}
