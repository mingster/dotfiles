# shellcheck shell=bash disable=SC2154
# Finished worktree sweep (#2220, #2215 decision 4B). Sourced by wrap-up.sh, never run on its own: it reuses wrap-up's
# in_use check, Orca inventory ($tmp/terminals, $tmp/worker-pages, $tmp/active), bounded calls and fail_item.
# A non main Orca worktree is removed only when every check below passes. Each kept worktree is printed with its reason; a dry
# run prints "Remove" for the rest and changes nothing. Rules and log: docs/agents/fleet-install.md.
# Merged (#3053): HEAD is the head commit of a merged PR (a squash merge leaves it on no remote ref), or HEAD is in origin/main
# or origin/master. A merged worktree needs no pushed branch, and its local branch goes with it. Without a merged or closed PR
# or an ended dispatch it still waits 72 hours, so a new worktree with no commit yet stays. main, master, staging and
# production never go.
# Settled (#2296): a merged or closed PR, or an ended dispatch (failed, stopped, settled) with no open PR, skips the 72 hour
# idle wait (terminal output and file age). Every other check stays: live dispatch, coordinator terminal, running agent,
# uncommitted edits, commits not on a remote, and in use.
# Leftovers and Orca trash (#2363): an unregistered leftover inside <workspaces root>/<repo>/ holding only a .git file,
# node_modules links and .node_modules.store-tmp.* folders, and a .orca-trash-* folder older than 1 hour, are made
# writable with chmod -R u+w and removed.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then echo 'sweep-finished-worktrees.sh: sourced by wrap-up.sh; run wrap-up.sh instead' >&2; exit 2; fi
sweep_idle_minutes=$((72 * 60))
sweep_trash_minutes=60
sweep_stale_days=${WRAP_UP_STALE_ENDED_DAYS:-7}
case "$sweep_stale_days" in ''|*[!0-9]*|0) sweep_stale_days=7 ;; esac
sweep_log=${WRAP_UP_STATE_DIR-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team}/worktree-removals.log
# real() fails on a folder that cannot be entered (chmod 000 or 400); keep the given spelling instead of ending the run.
sweep_real() { real "$1" 2>/dev/null || printf '%s\n' "$1"; }
# True only when <raw path> is a real directory strictly inside <workspaces root>/<repo>/ with no symlink from the
# workspaces root down to it, and is neither a main checkout nor inside or above one.
sweep_safe_workspace_dir() { # <raw path>
  local p=$1 rp cur cur_real mp
  [ -n "$p" ] && [ -n "${sweep_ws_real:-}" ] && [ "$sweep_ws_real" != "/" ] || return 1
  # "link/" passes [ ! -L ], so test the name without trailing slashes.
  while [ "$p" != "/" ] && [ "${p%/}" != "$p" ]; do p=${p%/}; done
  case "$p" in *'/..'|*'/../'*|'../'*|'..') return 1 ;; esac
  [ -d "$p" ] && [ ! -L "$p" ] || return 1
  rp=$(cd -P "$p" 2>/dev/null && pwd -P) || return 1
  case "$rp" in "$sweep_ws_real"/*/*) ;; *) return 1 ;; esac
  cur=$p
  while [ "$cur" != "/" ] && [ "$cur" != "." ]; do
    [ ! -L "$cur" ] || return 1
    cur_real=$(cd -P "$cur" 2>/dev/null && pwd -P) || return 1
    [ "$cur_real" != "$sweep_ws_real" ] || break
    cur=$(dirname "$cur")
  done
  while IFS= read -r mp; do
    [ -n "$mp" ] || continue
    [ "$rp" != "$mp" ] || return 1
    case "$rp" in "$mp"/*) return 1 ;; esac
    case "$mp" in "$rp"/*) return 1 ;; esac
  done < "$tmp/sweep-mains"
  return 0
}
# True when <canonical path> is registered with git (or registration cannot be verified). Returns 1 only when proven
# unregistered against every known main checkout.
sweep_is_registered_worktree() { # <canonical path>
  local wt=$1 gd main_dir out p
  [ "${sweep_reg_ok:-0}" -eq 1 ] || return 0
  ! grep -Fxq -- "$wt" "$tmp/sweep-registered-wts" || return 0
  if [ -f "$wt/.git" ] && [ ! -L "$wt/.git" ]; then
    gd=$(sed -n '1s/^gitdir:[[:space:]]*//p' "$wt/.git" 2>/dev/null)
    case "$gd" in
      */.git/worktrees/*)
        main_dir=${gd%/.git/worktrees/*}
        if [ -d "$main_dir" ] && ! grep -Fxq -- "$(sweep_real "$main_dir")" "$tmp/sweep-mains"; then
          out=$(git -C "$main_dir" worktree list --porcelain 2>/dev/null) || return 0
          while IFS= read -r p; do
            [ -n "$p" ] && [ "$(sweep_real "$p")" = "$wt" ] && return 0
          done < <(printf '%s\n' "$out" | sed -n 's/^worktree //p')
        fi
        ;;
    esac
  fi
  return 1
}
# True only when <canonical dir> holds nothing outside a top level .git regular file, node_modules symlinks,
# .node_modules.store-tmp.* real folders, and plain container directories. Fails closed on any read error.
sweep_leftover_only_allowed() { # <canonical dir>
  local dir=$1 out line
  out=$(find "$dir" -mindepth 1 \
    \( -type d -name '.node_modules.store-tmp.*' -prune \) -o \
    \( -type l -name node_modules \) -o \
    \( -type d -name .git -print -prune \) -o \
    \( -type d \) -o \
    -print 2>/dev/null) || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ "$line" = "$dir/.git" ] && [ -f "$line" ] && [ ! -L "$line" ]; then
      continue
    fi
    return 1
  done <<< "$out"
  return 0
}
sweep_log_removal() { # <path> <branch> <head> <pr_num> <pr_state>
  mkdir -p "$(dirname "$sweep_log")" 2>/dev/null \
    && printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$1" "$2" "$3" "$4" "$5" \
      | perl -MIO::Handle -e 'open(my $fh, ">>", $ARGV[0]) or exit 1; while (my $l = <STDIN>) { print {$fh} $l or exit 1 }
          $fh->flush or exit 1; $fh->sync or exit 1; close($fh) or exit 1;' "$sweep_log" 2>/dev/null
}
# Sets sweep_reason to why the worktree stays and returns 0, or sets sweep_pr ("<number> <state>") and returns 1 when it
# may go. Idle terminals in it are listed in $tmp/sweep-close. <path> is canonical, <alt> the spelling Orca reported.
finished_keep_reason() { # <path> <alt> <orca id>
  local wt=$1 alt=$2 oid=${3:-} why='' gd branch head status_out prs n pr_found ended=0 settled='' ref dirty=0
  sweep_pr=''; sweep_reason=''; sweep_note=''; sweep_leftover=0; sweep_archive=0; sweep_rescue=0; sweep_stale_reason=''; sweep_merged=''; sweep_head=''; : > "$tmp/sweep-close"
  if ! GIT_CEILING_DIRECTORIES=$(dirname "$wt") git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
    if ! sweep_safe_workspace_dir "$alt" || sweep_is_registered_worktree "$wt"; then
      sweep_reason='unreadable'; return 0
    fi
    if ! sweep_leftover_only_allowed "$wt"; then
      sweep_reason='unregistered, has files'; return 0
    fi
    if awk -v w="$wt" '$0 == w || index($0, w "/") == 1 { f = 1 } END { exit !f }' "$tmp/sweep-dispatch-paths" \
      || { [ -n "$oid" ] && grep -Fxq -- "$oid" "$tmp/sweep-dispatch-ids"; }; then
      sweep_reason='unsettled dispatch'; return 0
    fi
    if ! jq -r --arg wt "$wt" --arg alt "$alt" --arg own "${ORCA_TERMINAL_HANDLE:-}" \
        --arg coordinators "$(cat "$tmp/h-coordinators" 2>/dev/null)" '
        .result.terminals[] | (.cwd // .worktreePath // "") as $p
        | select([$wt, $alt] | any(. as $w | $p == $w or ($p | startswith($w + "/"))))
        | (.handle // "") as $h | if $h != "" and (($h == $own) or ($coordinators | split("\n") | index([$h]) != null)) then "keep\tcoordinator or own terminal"
          elif .agentIdentity != null then "keep\tagent process"
          elif (.lastOutputAt | type) != "number" then "keep\tterminal output age unknown"
          else "close\t" + (.handle // "") end' "$tmp/sweep-terminals" > "$tmp/sweep-terms" 2>/dev/null; then
      sweep_reason='terminal list unreadable'; return 0
    fi
    sweep_reason=$(awk -F '\t' '$1 == "keep" { print $2; exit }' "$tmp/sweep-terms")
    [ -z "$sweep_reason" ] || return 0
    awk -F '\t' '$1 == "close" { print $2 }' "$tmp/sweep-terms" | sort -u > "$tmp/sweep-close"
    if grep -qx '' "$tmp/sweep-close"; then sweep_reason='terminal with no handle'; return 0; fi
    if [ ! -s "$tmp/sweep-close" ] && in_use "$wt"; then sweep_reason=$busy; return 0; fi
    sweep_leftover=1
    sweep_pr='none UNREGISTERED'
    sweep_note='unregistered leftover'
    return 1
  fi
  head=$(git -C "$wt" rev-parse -q --verify HEAD 2>/dev/null) || { sweep_reason='unreadable'; return 0; }
  sweep_head=$head
  branch=$(git -C "$wt" symbolic-ref --short -q HEAD 2>/dev/null) || branch=''
  if sweep_protected_branch "$branch"; then sweep_reason='protected branch'; return 0; fi
  # Orca also lists the worktrees remote-heavy.sh made, lead-train included; wrap-up's own rule for them holds here (#2898).
  if orca_rh_kept "$wt" "$head"; then sweep_reason=$why; return 0; fi
  # A live worker: an unsettled dispatch names it or a folder inside it, or an agent runs in one of its terminals.
  if awk -v w="$wt" '$0 == w || index($0, w "/") == 1 { f = 1 } END { exit !f }' "$tmp/sweep-dispatch-paths" \
    || { [ -n "$oid" ] && grep -Fxq -- "$oid" "$tmp/sweep-dispatch-ids"; }; then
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
  # Dirty worktrees with an ended dispatch older than WRAP_UP_STALE_ENDED_DAYS (default 7d) and no open PR are rescued first (#3156).
  status_out=$(git -C "$wt" --no-optional-locks status --porcelain 2>/dev/null) || { sweep_reason='status unreadable'; return 0; }
  if awk -v w="$wt" '$0 == w || index($0, w "/") == 1 { f = 1 } END { exit !f }' "$tmp/sweep-ended-paths"; then ended=1; fi
  if [ -n "$oid" ] && grep -Fxq -- "$oid" "$tmp/sweep-ended-ids"; then ended=1; fi
  if [ -n "$status_out" ]; then
    dirty=1
    if [ "$ended" -ne 1 ] || ! sweep_ended_older_than_hours "$wt" "$((sweep_stale_days * 24))"; then
      sweep_reason='uncommitted or untracked files'; return 0
    fi
  fi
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
  if [ "$dirty" -eq 1 ]; then
    case "$pr_found" in
      open|unavailable) sweep_reason='uncommitted or untracked files'; return 0 ;;
    esac
    sweep_rescue=1
    sweep_stale_reason='uncommitted or untracked files'
  fi
  case "$pr_found" in
    open|unavailable) ;;
    none) [ "$ended" -ne 1 ] || settled='dispatch settled' ;;
    *) settled="PR $pr_found"; [ "$ended" -ne 1 ] || settled="$settled, dispatch settled" ;;
  esac
  if printf '%s' "$prs" | jq -e --arg h "$head" 'type == "array" and any(.[]; .state == "MERGED" and .headRefOid == $h)' >/dev/null 2>&1; then
    sweep_merged='merged PR head'
  else
    for ref in origin/main origin/master; do
      ! git -C "$wt" merge-base --is-ancestor "$head" "refs/remotes/$ref" 2>/dev/null || { sweep_merged="in $ref"; break; }
    done
  fi
  # Unpushed work is named before any idle wait, so it keeps the worktree with its own reason. Merged work is not unpushed.
  n=$(git -C "$wt" rev-list -n 1 HEAD --not --remotes 2>/dev/null) || { sweep_reason='unpushed check failed'; return 0; }
  if [ -n "$n" ] && [ -z "$sweep_merged" ] && [ "$sweep_rescue" -eq 0 ]; then
    if sweep_verifier_archivable "$wt" "$branch" "$pr_found"; then
      sweep_archive=1
    elif [ "$ended" -eq 1 ] && [ "$pr_found" != open ] && [ "$pr_found" != unavailable ] \
      && sweep_ended_older_than_hours "$wt" "$((sweep_stale_days * 24))"; then
      sweep_rescue=1
      sweep_stale_reason='commits not on the remote'
    else
      sweep_reason='commits not on the remote'; return 0
    fi
  fi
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
    none) [ -n "$settled$sweep_merged" ] || { sweep_reason='no PR'; return 0; } ;;
  esac
  sweep_pr=$pr_found
  if [ "$pr_found" = none ]; then sweep_pr='none ENDED'; [ -n "$settled" ] || sweep_pr='none IN_MAIN'; fi
  sweep_note=${settled:-$sweep_merged}
  [ "$sweep_archive" -eq 0 ] || sweep_note="$settled; archives local commits first"
  [ "$sweep_rescue" -eq 0 ] || sweep_note="$settled; stale >${sweep_stale_days}d ($sweep_stale_reason), rescues work first"
  # A process with its cwd, an open file or its command line here. With idle terminals still to close, their shells would
  # count, so the check waits for apply, after the close.
  if [ ! -s "$tmp/sweep-close" ] && in_use "$wt"; then sweep_reason=$busy; return 0; fi
  return 1
}
# True only when every ended dispatch for <path> completed at least <hours> ago. Fails closed on missing/unreadable time.
sweep_ended_older_than_hours() { # <path> <hours>
  local wt=$1 hours=$2 ids id ts epoch newest=0 now
  ids=$(awk -F '\t' -v w="$wt" '$2 == w { print $1 }' "$tmp/sweep-ended-dispatch-paths" | sort -u)
  [ -n "$ids" ] || return 1
  for id in $ids; do
    ts=$(orca_call orchestration worker-show --dispatch "$id" --json --full 2>/dev/null | jq -r '.result.dispatch.completedAt // empty') || return 1
    epoch=$(printf '%s' "$ts" | perl -MTime::Piece -ne 'chomp; s/\.[0-9]+Z$//; s/Z$//; print Time::Piece->strptime($_, "%Y-%m-%dT%H:%M:%S")->epoch' 2>/dev/null) || return 1
    [ -n "$epoch" ] || return 1
    [ "$epoch" -le "$newest" ] || newest=$epoch
  done
  now=$(date +%s)
  [ $((now - newest)) -ge $((hours * 3600)) ]
}
# Archive before removal (#2590): a verify, rebuild or publish worktree whose local-only commits are its last copy, once its
# dispatch ended over 72 hours ago. True only when every ended dispatch of <path> ended that long ago, its branch or folder
# names the verifier role, and no PR is open or unknown. Fails closed on any unreadable time.
sweep_verifier_archivable() { # <path> <branch> <pr result>
  local wt=$1 branch=$2 pr=$3
  case "$pr" in open|unavailable) return 1 ;; esac
  printf '%s\n%s\n' "$branch" "${wt##*/}" | grep -Eq '(^|[-_./])(verify|rebuild|publish)([-_./]|$)' || return 1
  sweep_ended_older_than_hours "$wt" 72
}
# Rescue diffs, untracked files, and unpushed commit patches of a stale >7d ended worktree into <archive root> (#3156).
# Fails closed (returns 1, cleans up staging, keeps the worktree) on any error or untracked nested git repo (.git).
sweep_rescue_worktree() { # <path> <archive root>
  local wt=$1 root_dir=$2 out
  sweep_rescue_dest=''
  command -v python3 >/dev/null 2>&1 || return 1
  out=$(python3 - "$wt" "$root_dir" <<'PY' 2>/dev/null
import datetime
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

wt = Path(sys.argv[1]).resolve()
root_dir = Path(sys.argv[2])


def git(*args, text=False, check=True):
    return subprocess.run(
        ["git", "-C", str(wt), "--no-optional-locks", *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=text,
        check=check,
    )


def has_nested_git(path: Path) -> bool:
    cur = path
    while cur != wt and cur != cur.parent:
        if not cur.is_symlink() and cur.is_dir() and os.path.lexists(cur / ".git"):
            return True
        cur = cur.parent
    return False


try:
    common_raw = git("rev-parse", "--git-common-dir", text=True).stdout.strip()
    common = (wt / common_raw).resolve()
    repo_name = common.parent.name
    head_sha = git("rev-parse", "HEAD", text=True).stdout.strip()
    br_res = git("symbolic-ref", "--short", "-q", "HEAD", text=True, check=False)
    branch = br_res.stdout.strip() if br_res.returncode == 0 else "(detached)"
    status_txt = git("status", "--porcelain", text=True).stdout

    # Fail closed before writing any archive if an untracked nested git repository exists.
    # git ls-files --others --exclude-standard expands normal directories to files and emits a trailing "/"
    # only for untracked nested git repositories (embedded clones/worktrees containing .git).
    ls_raw = git("-c", "core.quotepath=false", "ls-files", "--others", "--exclude-standard", "-z").stdout
    untracked = []
    for raw in ls_raw.split(b"\0"):
        if not raw:
            continue
        rel = os.fsdecode(raw)
        if rel.endswith("/"):
            sys.exit(1)
        p = wt / rel
        if has_nested_git(p):
            sys.exit(1)
        untracked.append(rel)

    if os.path.lexists(root_dir) and not root_dir.is_dir():
        sys.exit(1)
    root_dir.mkdir(parents=True, exist_ok=True)

    staging = Path(tempfile.mkdtemp(prefix=".rescue-tmp-", dir=str(root_dir)))
    try:
        meta = (
            f"worktree: {wt}\n"
            f"branch: {branch}\n"
            f"head: {head_sha}\n"
            f"rescued_at: {datetime.datetime.now().isoformat()}\n"
        )
        (staging / "metadata.txt").write_text(meta, encoding="utf-8")
        (staging / "status.txt").write_text(status_txt, encoding="utf-8")
        (staging / "head.txt").write_text(head_sha + "\n", encoding="utf-8")

        tracked_diff = git("diff", "--binary", "HEAD").stdout
        if tracked_diff:
            (staging / "tracked.patch").write_bytes(tracked_diff)
        staged_diff = git("diff", "--binary", "--cached", "HEAD").stdout
        if staged_diff:
            (staging / "staged.patch").write_bytes(staged_diff)

        unpushed_count_raw = git("rev-list", "--count", "HEAD", "--not", "--remotes", text=True).stdout.strip()
        unpushed_count = int(unpushed_count_raw) if unpushed_count_raw.isdigit() else 0
        if unpushed_count > 0:
            patches_dir = staging / "patches"
            patches_dir.mkdir(parents=True, exist_ok=True)
            git("format-patch", "-q", "-o", str(patches_dir), "HEAD", "--not", "--remotes")
            got = sum(1 for _ in patches_dir.glob("*.patch"))
            if got != unpushed_count:
                raise RuntimeError("format-patch count mismatch")

        for rel in untracked:
            src = wt / rel
            dst = staging / "untracked" / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            if os.path.islink(src):
                os.symlink(os.readlink(src), dst)
            else:
                shutil.copy2(src, dst)
            if not os.path.lexists(dst):
                raise RuntimeError(f"missing rescued file {rel}")

        base = root_dir / f"{repo_name}_{wt.name}"
        dest = base
        if os.path.lexists(dest):
            stamp = datetime.datetime.now().strftime("%Y%m%d%H%M%S")
            pid = os.getpid()
            for seq in range(1, 1000):
                cand = root_dir / f"{repo_name}_{wt.name}-{stamp}-{pid}-{seq}"
                if not os.path.lexists(cand):
                    dest = cand
                    break
            else:
                raise RuntimeError("could not allocate rescue dest")
        os.rename(staging, dest)
        print(dest)
    except Exception:
        shutil.rmtree(staging, ignore_errors=True)
        sys.exit(1)
except Exception:
    sys.exit(1)
PY
  ) || return 1
  [ -n "$out" ] && [ -d "$out" ] || return 1
  sweep_rescue_dest=$out
}
# Writes the local-only commits of <path> as patches, plus its status and HEAD, into <archive root>/<repo>_<folder>, then
# checks that every commit made it. Sets sweep_archive_dest. Returns 1 on any failure, so the caller keeps the worktree.
sweep_archive_commits() { # <path> <archive root>
  local wt=$1 root_dir=$2 want got repo_dir common
  common=$(cd "$wt" && cd "$(git rev-parse --git-common-dir 2>/dev/null)" && pwd -P) || return 1
  repo_dir=$(basename "$(dirname "$common")")
  sweep_archive_dest=$root_dir/${repo_dir}_${wt##*/}
  [ ! -e "$sweep_archive_dest" ] || sweep_archive_dest="$sweep_archive_dest-$(date +%Y%m%d%H%M%S)"
  want=$(git -C "$wt" rev-list --count HEAD --not --remotes 2>/dev/null) || return 1
  [ "$want" -gt 0 ] 2>/dev/null || return 1
  mkdir -p "$sweep_archive_dest/patches" || return 1
  git -C "$wt" format-patch -q -o "$sweep_archive_dest/patches" HEAD --not --remotes >/dev/null 2>&1 || return 1
  got=$(find "$sweep_archive_dest/patches" -name '*.patch' | wc -l | tr -d ' ')
  [ "$got" = "$want" ] || return 1
  git -C "$wt" --no-optional-locks status --porcelain > "$sweep_archive_dest/status.txt" 2>/dev/null || return 1
  git -C "$wt" rev-parse HEAD > "$sweep_archive_dest/head.txt" 2>/dev/null || return 1
}
sweep_protected_branch() { case "$1" in main|master|staging|production) return 0 ;; esac; return 1; }
# The local branch of a merged worktree goes with it (#3053): the sweep and wrap-up's per repo walk both end here, after the
# worktree is gone and its commit is in the removal log. A preview prints the plan. The branch stays when it is protected,
# under archive/, has moved since the check, or is checked out in another worktree.
merged_branch_step() { # <git common dir> <branch> <head> <removed worktree>
  if [ -z "$1" ] || [ -z "$2" ] || sweep_protected_branch "$2" || archive_branch "$2"; then return 0; fi
  [ "$(git --git-dir="$1" rev-parse -q --verify "refs/heads/$2" 2>/dev/null)" = "$3" ] || return 0
  if git --git-dir="$1" worktree list --porcelain 2>/dev/null | awk -v b="branch refs/heads/$2" -v gone="$4" '
      /^worktree /{ p = substr($0, 10) } $0 == b && p != gone { f = 1 } END { exit !f }'; then
    printf 'Kept local branch %s (checked out in another worktree)\n' "$2"
  elif [ "$apply" -eq 0 ]; then
    printf 'Delete local branch %s (merged, with worktree %s)\n' "$2" "$4"; local_deleted=$((local_deleted+1))
  elif guarded_merged_branch_rm "$1" "$2"; then
    printf 'Deleted local branch %s (merged, was %s)\n' "$2" "$3"; local_deleted=$((local_deleted+1))
  else
    printf 'Kept local branch %s (delete failed)\n' "$2"; fail_item "local branch $2" 'merged, but the delete failed'
  fi
}
# git itself refuses a branch that a worktree has checked out. The wait is for a git gc that holds the packed refs.
guarded_merged_branch_rm() { # <git common dir> <branch>
  ! sweep_protected_branch "$2" || return 1
  git --git-dir="$1" -c core.packedRefsTimeout=10000 branch -D -- "$2" >/dev/null 2>&1
}
# Last step before the delete: re-check the tree, write and sync the log line, drop a node_modules link (never what it
# points to), then remove the worktree, and its branch when it is merged. A failed check or log write keeps it.
guarded_finished_worktree_rm() { # <orca id> <path>
  local id=$1 wt=$2 branch head link common
  if [ "${sweep_rescue:-0}" -ne 1 ] && [ -n "$(git -C "$wt" --no-optional-locks status --porcelain 2>/dev/null || echo unreadable)" ]; then
    printf 'Kept finished worktree %s (changed before removal)\n' "$wt"; return 1
  fi
  if in_use "$wt"; then printf 'Kept finished worktree %s (%s)\n' "$wt" "$busy"; return 1; fi
  head=$(git -C "$wt" rev-parse -q --verify HEAD 2>/dev/null) || head=''
  if [ "$head" != "$sweep_head" ]; then printf 'Kept finished worktree %s (changed before removal)\n' "$wt"; return 1; fi
  if [ "${sweep_rescue:-0}" -eq 1 ]; then
    if ! sweep_rescue_worktree "$wt" "${WRAP_UP_WT_ARCHIVE_ROOT:-$HOME/.claude/state/wt-archive}"; then
      printf 'Kept finished worktree %s (rescue failed)\n' "$wt"; return 1
    fi
    printf 'Rescued stale worktree %s to %s\n' "$wt" "$sweep_rescue_dest"
  elif [ "${sweep_archive:-0}" -eq 1 ]; then
    if ! sweep_archive_commits "$wt" "${WRAP_UP_WT_ARCHIVE_ROOT:-$HOME/.claude/state/wt-archive}"; then
      printf 'Kept finished worktree %s (archive failed)\n' "$wt"; return 1
    fi
    printf 'Archived local commits of %s to %s\n' "$wt" "$sweep_archive_dest"
  fi
  common=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=''
  branch=$(git -C "$wt" symbolic-ref --short -q HEAD 2>/dev/null) || branch=''
  if sweep_protected_branch "$branch"; then printf 'Kept finished worktree %s (protected branch)\n' "$wt"; return 1; fi
  if ! sweep_log_removal "$wt" "${branch:-(detached)}" "$head" "${sweep_pr% *}" "${sweep_pr#* }"; then
    fail_item "finished worktree $wt" "could not write $sweep_log; kept"
    printf 'Kept finished worktree %s (removal log write failed)\n' "$wt"; return 1
  fi
  while IFS= read -r link; do rm -f -- "$link"; done < <(find "$wt" -maxdepth 3 -name node_modules -type l 2>/dev/null)
  # A store clone, finished or interrupted, has read only folders that rm cannot delete (#2281, #2898).
  if ! guarded_clear_modules "$wt"; then
    defer_item "finished worktree $wt" 'removal ran out of time'
    printf 'Kept finished worktree %s (removal ran out of time, next round)\n' "$wt"; return 1
  fi
  if orca_call worktree rm --worktree "id:$id" --force >/dev/null 2>&1; then
    printf 'Removed finished worktree %s\n' "$wt"; printf '%s\n' "$wt" >> "$tmp/removed-paths"
    [ -z "$sweep_merged" ] || merged_branch_step "$common" "$branch" "$head" "$wt"
    return 0
  fi
  echo "Warning: could not remove finished worktree $wt." >&2; fail_item "finished worktree $wt" 'orca worktree rm failed'; return 1
}
# Unregistered leftover inside <workspaces root>/<repo>/ holding only .git file, node_modules links and store-tmp folders (#2363).
guarded_leftover_worktree_rm() { # <orca id or empty> <raw path> <canonical path>
  local id=$1 raw=$2 wt=$3 link
  if ! sweep_safe_workspace_dir "$raw" || sweep_is_registered_worktree "$wt" \
    || GIT_CEILING_DIRECTORIES=$(dirname "$wt") git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
    printf 'Kept finished worktree %s (changed before removal)\n' "$raw"; return 1
  fi
  if ! sweep_leftover_only_allowed "$wt"; then
    printf 'Kept finished worktree %s (unregistered, has files)\n' "$raw"; return 1
  fi
  if in_use "$wt"; then printf 'Kept finished worktree %s (%s)\n' "$raw" "$busy"; return 1; fi
  if ! sweep_log_removal "$wt" '(unregistered)' '-' 'none' 'UNREGISTERED'; then
    fail_item "finished worktree $wt" "could not write $sweep_log; kept"
    printf 'Kept finished worktree %s (removal log write failed)\n' "$raw"; return 1
  fi
  while IFS= read -r link; do rm -f -- "$link" 2>/dev/null || true; done < <(find "$wt" -type l -name node_modules 2>/dev/null)
  chmod -R u+w -- "$wt" 2>/dev/null || true
  rm -rf -- "$wt" 2>/dev/null || true
  if [ -e "$wt" ]; then
    echo "Warning: could not remove leftover worktree $wt." >&2
    return 1
  fi
  if [ -n "$id" ]; then
    orca_call worktree rm --worktree "id:$id" --force >/dev/null 2>&1 \
      || echo "Warning: could not drop Orca record for $wt." >&2
  fi
  printf 'Removed finished worktree %s\n' "$wt"
  printf '%s\n' "$wt" >> "$tmp/removed-paths"
  return 0
}
guarded_orca_trash_rm() { # <raw path>
  local trash=$1 recent
  if ! sweep_safe_workspace_dir "$trash"; then
    printf 'Kept Orca trash %s (unsafe path)\n' "$trash"; return 1
  fi
  if ! recent=$(find "$trash" -mmin "-$sweep_trash_minutes" -print -quit 2>/dev/null) || [ -n "$recent" ]; then
    printf 'Kept Orca trash %s (newer than 1 hour)\n' "$trash"; return 1
  fi
  if in_use "$trash"; then
    printf 'Kept Orca trash %s (%s)\n' "$trash" "$busy"; return 1
  fi
  chmod -R u+w -- "$trash" 2>/dev/null || true
  rm -rf -- "$trash" 2>/dev/null || true
  if [ -e "$trash" ]; then
    echo "Warning: could not remove Orca trash $trash." >&2
    return 1
  fi
  printf 'Removed Orca trash %s\n' "$trash"
  return 0
}
sweep_collect_git_state() { # <wt_json>
  local wt_json=$1 mp out p checked=0
  : > "$tmp/sweep-mains-raw"
  : > "$tmp/sweep-registered-wts"
  jq -r '.result.worktrees[]? | select(.isMainWorktree == true or .git.isMainWorktree == true) | (.path // .workspacePath // empty)' "$wt_json" >> "$tmp/sweep-mains-raw" 2>/dev/null || true
  [ -z "${main_path:-}" ] || printf '%s\n' "$main_path" >> "$tmp/sweep-mains-raw"
  [ -z "${repo:-}" ] || printf '%s\n' "$repo" >> "$tmp/sweep-mains-raw"
  while IFS= read -r mp; do
    [ -n "$mp" ] || continue
    sweep_real "$mp"
  done < "$tmp/sweep-mains-raw" | sort -u > "$tmp/sweep-mains"
  sweep_reg_ok=1
  while IFS= read -r mp; do
    [ -n "$mp" ] || continue
    if [ ! -d "$mp" ]; then
      [ "$mp" != "${main_path:-}" ] || sweep_reg_ok=0
      continue
    fi
    if ! out=$(git -C "$mp" worktree list --porcelain 2>/dev/null); then
      sweep_reg_ok=0
      continue
    fi
    checked=$((checked+1))
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      sweep_real "$p" >> "$tmp/sweep-registered-wts"
    done < <(printf '%s\n' "$out" | sed -n 's/^worktree //p')
  done < "$tmp/sweep-mains"
  [ "$checked" -gt 0 ] || sweep_reg_ok=0
}
sweep_handle_worktree() { # <orca id or empty> <path>
  local id=$1 path=$2 wt='' reason handle why branch _
  if [ "$SECONDS" -ge "$deadline" ]; then reason='time limit reached, next round' # each check costs time the repo no longer has (#2898)
  elif [ ! -d "$path" ]; then reason='missing'
  else
    if ! wt=$(real "$path" 2>/dev/null); then reason='unreadable'
    else
      [ -L "$path" ] || printf '%s\n' "$wt" >> "$tmp/sweep-seen-paths"
      if finished_keep_reason "$wt" "$path" "$id"; then reason=$sweep_reason; else reason=''; fi
    fi
  fi
  if [ -n "$reason" ]; then
    printf 'Kept finished worktree %s (%s)\n' "$path" "$reason"; printf '%s\n' "$reason" >> "$counts"; return 0
  fi
  if [ "${sweep_rescue:-0}" -eq 1 ]; then
    printf 'Stale ended worktree (>%sd): %s (%s)\n' "$sweep_stale_days" "$path" "$sweep_stale_reason"
  fi
  if [ "$apply" -eq 0 ]; then
    if [ -s "$tmp/sweep-close" ]; then printf 'Remove finished worktree %s (%s; closes %s idle terminals first)\n' "$path" "${sweep_note:-PR $sweep_pr}" "$(wc -l < "$tmp/sweep-close" | tr -d ' ')"
    else printf 'Remove finished worktree %s (%s)\n' "$path" "${sweep_note:-PR $sweep_pr}"; fi
    if [ -n "$sweep_merged" ] && branch=$(git -C "$wt" symbolic-ref --short -q HEAD 2>/dev/null); then
      merged_branch_step "$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" "$branch" "$sweep_head" "$wt"
    fi
    echo remove >> "$counts"; return 0
  fi
  why=''
  while IFS= read -r handle; do ! grep -Fxq -- "$handle" "$tmp/closing" || continue; close_terminal --terminal "$handle" || { why=$close_terminal_err; break; }; done < "$tmp/sweep-close"
  if [ -n "$why" ]; then printf 'Kept finished worktree %s (%s)\n' "$path" "$why"; echo "$why" >> "$counts"; return 0; fi
  # A closed shell can take a moment to let go of its directory.
  if [ -s "$tmp/sweep-close" ]; then for _ in 1 2 3 4 5; do in_use "$wt" || break; sleep 1; done; fi
  if [ "${sweep_leftover:-0}" -eq 1 ]; then
    if guarded_leftover_worktree_rm "$id" "$path" "$wt"; then echo remove >> "$counts"; else echo 'kept at removal' >> "$counts"; fi
  elif guarded_finished_worktree_rm "$id" "$wt"; then echo remove >> "$counts"
  else echo 'kept at removal' >> "$counts"
  fi
}
sweep_workspace_leftovers_and_trash() {
  local repo_dir entry base wt recent trash_rm=0 trash_kept=0
  [ -n "${sweep_ws_real:-}" ] || return 0
  for repo_dir in "$sweep_ws_real"/*; do
    [ -d "$repo_dir" ] && [ ! -L "$repo_dir" ] || continue
    for entry in "$repo_dir"/* "$repo_dir"/.[!.]* "$repo_dir"/..?*; do
      [ -d "$entry" ] || continue
      base=${entry##*/}
      case "$base" in
        .orca-trash-*)
          sweep_safe_workspace_dir "$entry" || continue
          if ! recent=$(find "$entry" -mmin "-$sweep_trash_minutes" -print -quit 2>/dev/null) || [ -n "$recent" ]; then
            printf 'Kept Orca trash %s (newer than 1 hour)\n' "$entry"
            trash_kept=$((trash_kept+1))
            continue
          fi
          if in_use "$entry"; then
            printf 'Kept Orca trash %s (%s)\n' "$entry" "$busy"
            trash_kept=$((trash_kept+1))
            continue
          fi
          if [ "$apply" -eq 0 ]; then
            printf 'Remove Orca trash %s (older than 1 hour)\n' "$entry"
            trash_rm=$((trash_rm+1))
            continue
          fi
          if guarded_orca_trash_rm "$entry"; then trash_rm=$((trash_rm+1))
          else trash_kept=$((trash_kept+1))
          fi
          ;;
        *)
          [ ! -L "$entry" ] || continue
          sweep_safe_workspace_dir "$entry" || continue
          wt=$(real "$entry" 2>/dev/null) || continue
          ! grep -Fxq -- "$wt" "$tmp/sweep-seen-paths" || continue
          ! GIT_CEILING_DIRECTORIES=$(dirname "$wt") git -C "$wt" rev-parse --git-dir >/dev/null 2>&1 || continue
          ! sweep_is_registered_worktree "$wt" || continue
          if [ ! -f "$wt/.git" ] || [ -L "$wt/.git" ]; then
            [ -n "$(find "$wt" -maxdepth 3 -type d -name '.node_modules.store-tmp.*' -print 2>/dev/null | head -1)" ] || continue
          fi
          sweep_handle_worktree '' "$entry"
          ;;
      esac
    done
  done
  [ "$((trash_rm + trash_kept))" -eq 0 ] || printf 'orca trash: remove=%s kept=%s\n' "$trash_rm" "$trash_kept"
}
sweep_finished_worktrees() {
  local wt_json="$tmp/sweep-worktrees" counts="$tmp/sweep-counts" id path ws_root
  : > "$counts"
  : > "$tmp/sweep-seen-paths"
  ws_root=${WRAP_UP_WORKSPACES_ROOT:-$HOME/orca/workspaces}
  sweep_ws_real=''
  if [ -d "$ws_root" ] && [ ! -L "$ws_root" ]; then
    sweep_ws_real=$(cd -P "$ws_root" 2>/dev/null && pwd -P) || sweep_ws_real=''
  fi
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
  sweep_collect_git_state "$wt_json"
  # Worktrees an unsettled dispatch names, by its workspace, its worktree id or its terminal's location.
  # A dispatch of an unpaired peer seen that way for 7 days is ended, so it pins nothing (#2590, wrap-up's unpaired_expired).
  : >> "$tmp/unpaired-expired"
  if ! jq -r --slurpfile t "$tmp/sweep-terminals" --rawfile expired "$tmp/unpaired-expired" "$(jq_dispatch_ended_def)"'
      def expired_unpaired: (.dispatchId // "") as $d | ($expired | split("\n") | any(. == $d));
      ([$t[0].result.terminals[] | select((.handle // "") != "") | {key: (.handle // ""), value: (.cwd // .worktreePath // "")}] | from_entries) as $cwd
      | .result.workers[]? | select(ended | not) | select(expired_unpaired | not)
      | ('"$(jq_worker_row_path_finish_expr)"'), ($cwd[(.terminal | strings) // ""] // "") | select(. != "")' "$tmp/worker-pages" > "$tmp/sweep-dispatch-raw" 2>/dev/null \
    || ! jq -r --rawfile expired "$tmp/unpaired-expired" "$(jq_dispatch_ended_def)"'def expired_unpaired: (.dispatchId // "") as $d | ($expired | split("\n") | any(. == $d));
      .result.workers[]? | select(ended | not) | select(expired_unpaired | not) | (.worktreeId // .projection.worktreeId // empty)' \
      "$tmp/worker-pages" > "$tmp/sweep-dispatch-ids" 2>/dev/null; then
    echo 'Finished worktree sweep skipped: cannot read the dispatch list'; fail_item 'finished worktrees' 'dispatch list unreadable; all kept'; return 0
  fi
  while IFS= read -r path; do sweep_real "$path"; done < "$tmp/sweep-dispatch-raw" > "$tmp/sweep-dispatch-paths"
  # Worktrees an ended dispatch (wrap-up's one ended test) names, by workspace, worktreeId or terminal: with a merged or
  # closed PR or none, they are settled.
  if ! jq -r --slurpfile t "$tmp/sweep-terminals" "$(jq_dispatch_ended_def)"'
      ([$t[0].result.terminals[] | select((.handle // "") != "") | {key: (.handle // ""), value: (.cwd // .worktreePath // "")}] | from_entries) as $cwd
      | .result.workers[]? | select(ended)
      | ('"$(jq_worker_row_path_finish_expr)"'), ($cwd[(.terminal | strings) // ""] // "") | select(. != "")' "$tmp/worker-pages" > "$tmp/sweep-ended-raw" 2>/dev/null; then
    echo 'Finished worktree sweep skipped: cannot read the dispatch list'; fail_item 'finished worktrees' 'dispatch list unreadable; all kept'; return 0
  fi
  while IFS= read -r path; do sweep_real "$path"; done < "$tmp/sweep-ended-raw" > "$tmp/sweep-ended-paths"
  # The same rows as dispatch id and path, so a verifier worktree can be checked against the end time of its own dispatch (#2590).
  jq -r --slurpfile t "$tmp/sweep-terminals" "$(jq_dispatch_ended_def)"'
      ([$t[0].result.terminals[] | select((.handle // "") != "") | {key: (.handle // ""), value: (.cwd // .worktreePath // "")}] | from_entries) as $cwd
      | .result.workers[]? | select(ended) | (.dispatchId // "") as $id
      | (('"$(jq_worker_row_path_finish_expr)"'), ($cwd[(.terminal | strings) // ""] // "")) | select(. != "") | [$id, .] | @tsv' "$tmp/worker-pages" > "$tmp/sweep-ended-dispatch-raw" 2>/dev/null \
    || : > "$tmp/sweep-ended-dispatch-raw"
  # A row that names only its worktree id gets its path from the worktree list (#2590).
  jq -r --slurpfile w "$wt_json" "$(jq_dispatch_ended_def)"'
      ([$w[0].result.worktrees[]? | {key: (.id // ""), value: (.path // .workspacePath // "")}] | from_entries) as $byid
      | .result.workers[]? | select(ended) | (.dispatchId // "") as $id
      | (.worktreeId // .projection.worktreeId // "") as $wid
      | select($wid != "" and (($byid[$wid] // "") != "")) | [$id, $byid[$wid]] | @tsv' "$tmp/worker-pages" >> "$tmp/sweep-ended-dispatch-raw" 2>/dev/null || true
  while IFS=$'\t' read -r id path; do printf '%s\t%s\n' "$id" "$(sweep_real "$path")"; done < "$tmp/sweep-ended-dispatch-raw" > "$tmp/sweep-ended-dispatch-paths"
  # A row that names its worktree by Orca id only.
  jq -r "$(jq_dispatch_ended_def)"'.result.workers[]? | select(ended) | (.worktreeId // .projection.worktreeId // empty)' \
    "$tmp/worker-pages" > "$tmp/sweep-ended-ids" 2>/dev/null || : > "$tmp/sweep-ended-ids"
  while IFS=$'\t' read -r id path; do
    [ -n "$id" ] && [ -n "$path" ] || continue
    sweep_handle_worktree "$id" "$path"
  done < <(jq -r '.result.worktrees[]? | select((.isMainWorktree == true or .git.isMainWorktree == true) | not) | [.id // "", (.path // .workspacePath // "")] | @tsv' "$wt_json")
  sweep_workspace_leftovers_and_trash
  if [ "$apply" -eq 1 ] && [ -s "$tmp/sweep-mains" ]; then
    local mp
    while IFS= read -r mp; do
      [ -n "$mp" ] && [ -d "$mp" ] && [ -e "$mp/.git" ] || continue
      git -C "$mp" worktree prune 2>/dev/null || true
    done < "$tmp/sweep-mains"
  fi
  printf 'finished worktrees: %s\n' "$(sort "$counts" | uniq -c | awk '{ c = $1; $1 = ""; printf "%s%s=%s", (NR > 1 ? ", " : ""), substr($0, 2), c }')"
}
