#!/usr/bin/env bash
# Fast-forward the main checkout of the state dir and each configured repo on this host and every fleet host.
# Dirty main checkouts (when no process holds them open and no ignored file collides with origin/main) are rescued
# into ~/.local/state/agent-team/agent-state-untracked-<date>/<repo>/ and reset cleanly to origin/main using
# pre/post-reset untracked intersection so gitignored paths remain untouched.
# Reads config from $AGENT_STATE_DIR/{fleet-pull.json,fleet-config.json} (default ~/agent-state),
# falling back to script/fleet-pull.config.json only if that is missing.
# Exits non-zero and names the host and repo for a held-open, rescue-failed, ignored-collision, off-main, diverged, behind-after-pull, or unreachable checkout.
set -u
usage() {
  cat <<'USAGE'
Usage: fleet-pull.sh [--host <name>] [--fix-display] [--help]
Pulls the state dir and each configured repo on this host and every fleet host.
Dirty main checkouts are rescued to ~/.local/state/agent-team/agent-state-untracked-<date>/<repo>/
and reset cleanly to origin/main when no process holds them open (gitignored files are preserved).
An agent host also resets off-main or ahead checkouts to origin/main after rescuing any dirty state.
There is no dry run mode.
--host <name>  Pull only that host: a name in the config's hosts list, or local for this host. Skips the secrets push.
               A name not in the config exits 2 and pulls nothing.
--fix-display  Before the display check, set the four Claude display keys to the fleet value in
               ~/.claude/settings.json and every Orca profile settings.json (python3, atomic, symlinks skipped).
USAGE
}
fix_display=0
only_host=
while [ $# -gt 0 ]; do
  case "$1" in
    --fix-display) fix_display=1; shift ;;
    --host)
      [ -n "${2:-}" ] || { echo 'fleet-pull: --host needs a host name' >&2; usage >&2; exit 2; }
      [ -z "$only_host" ] || { echo 'fleet-pull: --host given twice' >&2; usage >&2; exit 2; }
      only_host=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "fleet-pull: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done
pulls_local() { [ -z "$only_host" ] || [ "$only_host" = local ]; }
here=$(cd "$(dirname "$0")" && pwd)
state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
command -v jq >/dev/null || { echo 'fleet-pull requires jq' >&2; exit 1; }

# shellcheck disable=SC2016
IFS= read -r -d '' remote <<'__FLEET_PULL_REMOTE__' || true
# A non-login ssh has a bare PATH, so add Homebrew prefixes (Apple silicon, Intel) and /usr/sbin for jq and lsof (#1648, #3153)
PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/sbin"
host_label=$1
agent_host=$2
fix_display=$3
state_dir_arg=$4
parent_pid=$5
shift 5
state_dir_exp=${state_dir_arg/#\~/$HOME}
state_dir_exp=${state_dir_exp%/}
cd / 2>/dev/null || true
rc=0

is_state_repo() {
  local d=${1%/}
  [ "$d" = "$state_dir_exp" ] || [ "$d" = "$HOME/agent-state" ] || { [ -n "${AGENT_STATE_DIR:-}" ] && [ "$d" = "${AGENT_STATE_DIR%/}" ]; }
}

is_protected_state_file() {
  case "$1" in
    usage-gate-pauses.json|fleet-pull.json|fleet-config.json|.sync-ok|.last-push-stamp) return 0 ;;
    *) return 1 ;;
  esac
}

# Check whether any untracked non-ignored file (excluding nested git repos and protected agent-state runtime files) exists.
has_cleanable_untracked() {
  local d=$1 is_state=$2 raw line
  raw=$(git -C "$d" -c core.quotepath=false ls-files --others --exclude-standard 2>/dev/null || true)
  [ -n "$raw" ] || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in */) continue ;; esac
    if [ "$is_state" = 1 ] && is_protected_state_file "$line"; then
      continue
    fi
    return 0
  done <<<"$raw"
  return 1
}

proc_error_skippable() {
  local err_file=$1 mode=$2 line seen=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *': No such file or directory'|*': No such process') seen=1 ;;
      *': Permission denied') [ "$mode" = own-uid ] || return 1; seen=1 ;;
      *) return 1 ;;
    esac
  done < "$err_file"
  [ "$seen" -eq 1 ]
}

# Linux /proc fallback for checkout_held_open: 0 = held open, 1 = free, 2 = scan failed (fail closed).
scan_proc_open_files() {
  local real_d=$1 lock_path=$2 proc_root=$3 err_file=$4 links_file=$5
  local current_uid owner_uid pid pid_num link dest seen_pid=0
  local readlink_flags=(--) stat_flags=() pids=()
  [ -n "$proc_root" ] || return 2
  case "$proc_root" in /) ;; *) proc_root=${proc_root%/} ;; esac
  [ -d "$proc_root" ] && [ -r "$proc_root" ] && [ -x "$proc_root" ] || return 2
  current_uid=$(id -u 2> "$err_file") || return 2
  case "$current_uid" in ''|*[!0-9]*) return 2 ;; esac
  [ ! -s "$err_file" ] || return 2
  if readlink --help >/dev/null 2>&1; then readlink_flags=(-v --); fi
  if LC_ALL=C stat -c %u -- "$proc_root" >/dev/null 2>&1; then
    stat_flags=(-c %u --)
  elif LC_ALL=C stat -f %u "$proc_root" >/dev/null 2>&1; then
    stat_flags=(-f %u)
  else
    return 2
  fi
  pids=("$proc_root"/[0-9]*)
  [ "${#pids[@]}" -gt 0 ] && [ "${pids[0]}" != "$proc_root/[0-9]*" ] || return 2
  for pid in "${pids[@]}"; do
    pid_num=${pid##*/}
    case "$pid_num" in ''|*[!0-9]*) continue ;; esac
    seen_pid=1
    if [ "$pid_num" = "$$" ] || { [ -n "$parent_pid" ] && [ "$parent_pid" != 0 ] && [ "$pid_num" = "$parent_pid" ]; }; then
      continue
    fi
    if ! owner_uid=$(LC_ALL=C stat "${stat_flags[@]}" "$pid" 2> "$err_file"); then
      proc_error_skippable "$err_file" vanished && continue
      return 2
    fi
    case "$owner_uid" in ''|*[!0-9]*) return 2 ;; esac
    [ ! -s "$err_file" ] || return 2
    [ "$owner_uid" = "$current_uid" ] || continue
    printf '%s\0' "$pid/cwd" "$pid/root" > "$links_file"
    if ! LC_ALL=C find "$pid/fd" -mindepth 1 -maxdepth 1 -print0 >> "$links_file" 2> "$err_file" \
      || [ -s "$err_file" ]; then
      if proc_error_skippable "$err_file" own-uid; then
        [ -d "$pid" ] || continue
      else
        return 2
      fi
    fi
    while IFS= read -r -d '' link; do
      if ! dest=$(LC_ALL=C readlink "${readlink_flags[@]}" "$link" 2> "$err_file") \
        || [ -s "$err_file" ]; then
        if proc_error_skippable "$err_file" own-uid; then
          [ -d "$pid" ] || continue 2
          continue
        fi
        return 2
      fi
      [ -n "$dest" ] || return 2
      if [ "$dest" = "$lock_path" ]; then
        continue
      fi
      case "$dest" in
        "$real_d"|"$real_d (deleted)"|"${real_d%/}"/*) return 0 ;;
      esac
    done < "$links_file"
  done
  [ "$seen_pid" -gt 0 ] || return 2
  return 1
}

checkout_held_err=""
# Fresh open-file check per dirty checkout: 0 = held open, 1 = free, 2 = check unavailable or failed (fail closed).
# Tries lsof first; falls back to /proc on Linux (or when FLEET_PULL_PROC_ROOT is set).
checkout_held_open() {
  local d=$1 real_d lsof_cmd lsof_path out lock_path proc_root proc_tmp proc_rc
  checkout_held_err=""
  real_d=$(cd "$d" 2>/dev/null && pwd -P) || { checkout_held_err="cannot resolve checkout path"; return 2; }
  lock_path="$real_d/.git/fleet-pull.lock"
  lsof_cmd=${FLEET_PULL_LSOF:-lsof}
  lsof_path=$(command -v "$lsof_cmd" 2>/dev/null || true)
  if [ -n "$lsof_path" ] && out=$(cd / && "$lsof_path" -w -nP -Fn 2>/dev/null) && [ -n "$out" ]; then
    printf '%s\n' "$out" | awk -v dir="$real_d" -v lock="$lock_path" -v self="$$" -v parent="$parent_pid" '
      BEGIN { found = 0; pid = ""; dslash = (dir == "/" ? "/" : dir "/") }
      /^p/ { pid = substr($0, 2); next }
      /^n/ {
        if (pid == "" || pid == self || (parent != "" && parent != "0" && pid == parent)) next
        path = substr($0, 2)
        if (path == lock) next
        if (path == dir || index(path, dslash) == 1) { found = 1; exit 0 }
      }
      END { exit(found ? 0 : 1) }
    '
    return $?
  fi
  if [ -n "${FLEET_PULL_PROC_ROOT+x}" ]; then
    proc_root=$FLEET_PULL_PROC_ROOT
  else
    case "${OSTYPE:-}" in
      linux*) proc_root=/proc ;;
      *)
        checkout_held_err="lsof unavailable or failed"
        return 2
        ;;
    esac
  fi
  proc_tmp=$(mktemp -d 2>/dev/null) || { checkout_held_err="lsof unavailable or failed; /proc scan failed"; return 2; }
  proc_rc=0
  scan_proc_open_files "$real_d" "$lock_path" "$proc_root" "$proc_tmp/err" "$proc_tmp/links" || proc_rc=$?
  rm -rf "$proc_tmp"
  if [ "$proc_rc" -eq 0 ] || [ "$proc_rc" -eq 1 ]; then
    return "$proc_rc"
  fi
  checkout_held_err="lsof unavailable or failed; /proc scan failed"
  return 2
}

# Rescue tracked diffs (HEAD and cached) + pre-reset untracked non-ignored files (set A),
# reset to origin/main, then remove ONLY (A intersect B) so gitignored paths under either pre- or post-reset rules stay untouched.
rescue_and_reset_checkout() {
  local d=$1 raw=$2 is_state=$3 allow_branch_reset=$4 rescue_root repo_name out rrc=0 rescued_path=""
  rescue_root=${FLEET_PULL_RESCUE_DIR:-$HOME/.local/state/agent-team}
  repo_name=$(basename "${d%/}")
  if ! command -v python3 >/dev/null 2>&1; then
    echo "fail $host_label $raw (rescue failed: python3 unavailable)"
    return 1
  fi
  out=$(python3 - "$d" "$is_state" "$rescue_root" "$repo_name" "$allow_branch_reset" <<'__PY_RESCUE__' 2>&1
import datetime
import os
import shutil
import subprocess
import sys
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
is_state = sys.argv[2] == "1"
rescue_root = Path(sys.argv[3])
repo_name = sys.argv[4]
allow_branch_reset = sys.argv[5] == "1"
target_ref = "origin/main"

PROTECTED_STATE_FILES = {
    "usage-gate-pauses.json",
    "fleet-pull.json",
    "fleet-config.json",
    ".sync-ok",
    ".last-push-stamp",
}


def git(*args, text=False, check=True):
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=text,
        check=check,
    )


def is_ignored(rel: str) -> bool:
    r = git("check-ignore", "-q", "--", rel, check=False)
    return r.returncode == 0


def ls_untracked_set():
    r = git("ls-files", "--others", "--exclude-standard", "-z", check=True)
    out = []
    for raw in r.stdout.split(b"\0"):
        if not raw:
            continue
        rel = os.fsdecode(raw)
        if rel.endswith("/"):
            continue
        if is_state and rel in PROTECTED_STATE_FILES:
            continue
        p = repo / rel
        if not p.is_symlink() and p.is_dir() and (p / ".git").exists():
            continue
        out.append(rel)
    return out


def check_ignored_collision():
    r = git(
        "diff",
        "--no-renames",
        "--diff-filter=A",
        "--name-only",
        "-z",
        "HEAD",
        target_ref,
        check=True,
    )
    for raw in r.stdout.split(b"\0"):
        if not raw:
            continue
        rel = os.fsdecode(raw)
        p = repo / rel
        if os.path.lexists(p):
            if is_ignored(rel) or (is_state and rel in PROTECTED_STATE_FILES):
                return rel
            if not p.is_symlink() and p.is_dir():
                if (p / ".git").exists():
                    return rel
                ig = git(
                    "ls-files",
                    "--others",
                    "--ignored",
                    "--exclude-standard",
                    "-z",
                    "--",
                    rel,
                    check=False,
                )
                if ig.returncode == 0 and any(ig.stdout.split(b"\0")):
                    return rel
        parts = rel.split("/")
        for i in range(1, len(parts)):
            anc = "/".join(parts[:i])
            ap = repo / anc
            if os.path.lexists(ap):
                if not ap.is_symlink() and ap.is_dir() and (ap / ".git").exists():
                    return anc
                if (ap.is_symlink() or not ap.is_dir()) and (is_ignored(anc) or (is_state and anc in PROTECTED_STATE_FILES)):
                    return anc
    return None


def make_rescue_dir() -> Path:
    date_str = datetime.datetime.now().strftime("%Y-%m-%d")
    day_dir = rescue_root / f"agent-state-untracked-{date_str}"
    day_dir.mkdir(parents=True, exist_ok=True)
    base = day_dir / repo_name
    if os.path.lexists(base) and not base.is_dir():
        raise RuntimeError(f"rescue path blocked by non-directory: {base}")
    try:
        base.mkdir(exist_ok=False)
        return base
    except FileExistsError:
        pass
    stamp = datetime.datetime.now().strftime("%H%M%S")
    pid = os.getpid()
    for seq in range(1, 1000):
        cand = day_dir / f"{repo_name}-{stamp}-{pid}-{seq}"
        try:
            cand.mkdir(exist_ok=False)
            return cand
        except FileExistsError:
            continue
    raise RuntimeError("could not allocate unique rescue directory")


try:
    target_sha = git("rev-parse", target_ref, text=True, check=True).stdout.strip()
    head_sha = git("rev-parse", "HEAD", text=True, check=True).stdout.strip()
    branch = git("branch", "--show-current", text=True, check=True).stdout.strip()

    collision = check_ignored_collision()
    if collision is not None:
        print(f"ERR:ignored file collides with {target_ref}: {collision}")
        sys.exit(1)

    set_a = ls_untracked_set()
    tracked_status = git("status", "--porcelain", "--untracked-files=no", text=True, check=True).stdout
    tracked_diff = git("diff", "--binary", "HEAD", check=True).stdout
    staged_diff = git("diff", "--binary", "--cached", "HEAD", check=True).stdout

    rescue_dir = None
    if tracked_status or tracked_diff or staged_diff or set_a:
        rescue_dir = make_rescue_dir()
        meta = (
            f"repo: {repo}\n"
            f"branch: {branch or 'detached'}\n"
            f"head: {head_sha}\n"
            f"target: {target_sha}\n"
            f"rescued_at: {datetime.datetime.now().isoformat()}\n"
        )
        (rescue_dir / "metadata.txt").write_text(meta, encoding="utf-8")
        if tracked_status:
            (rescue_dir / "status.txt").write_text(tracked_status, encoding="utf-8")
        if tracked_diff:
            (rescue_dir / "tracked.patch").write_bytes(tracked_diff)
        if staged_diff:
            (rescue_dir / "staged.patch").write_bytes(staged_diff)
        for rel in set_a:
            src = repo / rel
            dst = rescue_dir / "untracked" / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            if os.path.islink(src):
                os.symlink(os.readlink(src), dst)
            else:
                shutil.copy2(src, dst)
            if not os.path.lexists(dst):
                raise RuntimeError(f"rescue verification failed for {rel}")

    if allow_branch_reset and branch != "main":
        git("checkout", "-f", "-q", "-B", "main", target_ref, check=True)
    else:
        r = git("checkout", "-f", "-q", "main", check=False)
        if r.returncode != 0:
            git("checkout", "-f", "-q", "-b", "main", target_ref, check=True)
    git("reset", "-q", "--hard", target_ref, check=True)

    set_b = set(ls_untracked_set())
    to_remove = sorted(set(set_a) & set_b)
    removed_parents = set()
    for rel in to_remove:
        if is_state and rel in PROTECTED_STATE_FILES:
            continue
        if rel.endswith("/"):
            continue
        target = repo / rel
        try:
            target.parent.resolve().relative_to(repo)
        except ValueError:
            continue
        if os.path.lexists(target) and (os.path.islink(target) or not target.is_dir()):
            os.unlink(target)
            if target.parent != repo:
                removed_parents.add(target.parent)

    for parent in sorted(removed_parents, key=lambda p: len(p.parts), reverse=True):
        cur = parent
        while cur != repo:
            if os.path.islink(cur) or not cur.is_dir():
                break
            if os.path.lexists(cur / ".git"):
                break
            rel_dir = cur.relative_to(repo).as_posix()
            if is_ignored(rel_dir) or is_ignored(rel_dir + "/"):
                break
            try:
                os.rmdir(cur)
            except OSError:
                break
            cur = cur.parent

    behind = git("rev-list", "--count", f"HEAD..{target_ref}", text=True, check=True).stdout.strip()
    if behind != "0":
        print(f"ERR:behind after pull: {behind} commits behind {target_ref}")
        sys.exit(1)

    if rescue_dir is not None:
        print(f"RESCUED={rescue_dir}")
except subprocess.CalledProcessError as exc:
    detail = (exc.stderr or b"").decode("utf-8", errors="replace").strip().splitlines()
    msg = detail[-1] if detail else f"git exited {exc.returncode}"
    print(f"ERR:rescue/reset failed: {msg}")
    sys.exit(1)
except Exception as exc:
    print(f"ERR:rescue failed: {exc}")
    sys.exit(1)
__PY_RESCUE__
  ) || rrc=$?
  if [ "$rrc" -ne 0 ]; then
    local err_line
    err_line=$(printf '%s\n' "$out" | sed -n 's/^ERR://p' | tail -n 1)
    [ -n "$err_line" ] || err_line=$(printf '%s\n' "$out" | tail -n 1)
    echo "fail $host_label $raw (${err_line:-reset to origin/main failed})"
    return 1
  fi
  rescued_path=$(printf '%s\n' "$out" | sed -n 's/^RESCUED=//p' | tail -n 1)
  if [ -n "$rescued_path" ]; then
    echo "fix  $host_label $raw (rescued to $rescued_path)"
  fi
  return 0
}

# Role files and session-start.md are rendered copies, so only agent-team.sh machine refreshes them
render_team() {
  local out
  [ -f "$1/script/agent-team.sh" ] || return 0
  out=$(DOTFILES="$1" bash "$1/script/agent-team.sh" machine 2>&1) && return 0
  echo "fail $host_label $2 (agent-team.sh machine failed: $(printf "%s\n" "$out" | tail -n 1))"
  rc=1
}
# A hook left in ~/.claude/settings.json that points at a removed dotfiles script prints an error every session (#1416)
check_hooks() {
  local out
  [ -f "$1/script/check-hook-paths.sh" ] && [ -f "$HOME/.claude/settings.json" ] || return 0
  out=$(bash "$1/script/check-hook-paths.sh" "$HOME/.claude/settings.json" 2>&1) && return 0
  printf "%s\n" "$out" | while IFS= read -r line; do echo "fail $host_label $2 ($line)"; done
  rc=1
}
# The four Claude display keys must match on every host and Orca profile, or the subagent list differs per machine (#1409)
check_display() {
  local f out
  [ -f "$1/script/check-display-settings.sh" ] || return 0
  for f in "$HOME/.claude/settings.json" "$HOME"/Library/Application\ Support/orca/claude-profiles/*/home/settings.json; do
    [ -f "$f" ] || continue
    # With --fix-display, fix first. A symlink is skipped and invalid JSON is left alone, so the check below still reports them (#1682)
    if [ "$fix_display" = 1 ] && [ -f "$1/script/fix-display-settings.sh" ]; then
      out=$(bash "$1/script/fix-display-settings.sh" "$f" 2>&1) || true
      case "$out" in "fixed "*) echo "fix  $host_label $2 (display keys set in ${f#"$HOME"/})" ;; esac
    fi
    out=$(bash "$1/script/check-display-settings.sh" "$f" 2>&1) && continue
    printf "%s\n" "$out" | while IFS= read -r line; do echo "fail $host_label $2 ($line in ${f#"$HOME"/})"; done
    rc=1
  done
}
# Refresh user-level dotfiles links, rendered roles, hooks, and display settings when pulling dotfiles.
post_pull_dotfiles() {
  local d=$1 raw=$2
  if [ -f "$d/script/setup-claude-code.sh" ] && [ -f "$d/script/setup-agent-skills.sh" ]; then
    DOTFILES="$d"
    export DOTFILES
    if ! bash "$DOTFILES/script/setup-claude-code.sh" --keep-settings >/dev/null 2>&1 ||
       ! bash "$DOTFILES/script/setup-agent-skills.sh" >/dev/null 2>&1; then
      echo "fail $host_label $raw (user-level link refresh failed)"
      rc=1
      return 1
    fi
    render_team "$d" "$raw"
    check_hooks "$d" "$raw"
    check_display "$d" "$raw"
  fi
}

for raw in "$@"; do
  d=${raw/#\~/$HOME}
  if [ ! -e "$d/.git" ]; then
    echo "fail $host_label $raw (unreachable checkout: missing $d)"
    rc=1
    continue
  fi
  is_state=0
  is_state_repo "$d" && is_state=1

  if [ "$agent_host" = 1 ] && [ "$is_state" = 0 ]; then
    if ! git -C "$d" fetch -q origin 2>/dev/null; then
      echo "fail $host_label $raw (unreachable origin on fetch)"
      rc=1
      continue
    fi
    b=$(git -C "$d" branch --show-current 2>/dev/null || true)
    tracked_dirty=$(git -C "$d" status --porcelain --untracked-files=no 2>/dev/null || true)
    untracked_dirty=0
    has_cleanable_untracked "$d" 0 && untracked_dirty=1
    ahead=$(git -C "$d" rev-list --count origin/main..HEAD 2>/dev/null || echo 0)
    if [ "$b" = main ] && [ -z "$tracked_dirty" ] && [ "$untracked_dirty" = 0 ] && [ "${ahead:-0}" = 0 ]; then
      if ! git -C "$d" merge --ff-only -q origin/main >/dev/null 2>&1; then
        echo "fail $host_label $raw (diverged: not fast-forward)"
        rc=1
        continue
      fi
      behind=$(git -C "$d" rev-list --count HEAD..origin/main 2>/dev/null || echo 1)
      if [ "${behind:-1}" != 0 ]; then
        echo "fail $host_label $raw (behind after pull: $behind commits behind origin/main)"
        rc=1
        continue
      fi
      echo "ok   $host_label $d $(git -C "$d" rev-parse --short HEAD)"
    else
      held_rc=0
      checkout_held_open "$d" || held_rc=$?
      if [ "$held_rc" -eq 0 ]; then
        echo "fail $host_label $raw (held open)"
        rc=1
        continue
      elif [ "$held_rc" -ne 1 ]; then
        echo "fail $host_label $raw (open-file check failed: ${checkout_held_err:-lsof unavailable or failed})"
        rc=1
        continue
      fi
      if ! rescue_and_reset_checkout "$d" "$raw" 0 1; then
        rc=1
        continue
      fi
      echo "ok   $host_label $d $(git -C "$d" rev-parse --short HEAD) (reset)"
    fi
    render_team "$d" "$raw"
    check_hooks "$d" "$raw"
    check_display "$d" "$raw"
    continue
  fi

  b=$(git -C "$d" branch --show-current 2>/dev/null || true)
  if [ -z "$b" ]; then
    # A detached HEAD on origin/main history with a clean tree goes back to main. Local commits or a dirty detached tree stay a fail (#1683)
    if ! git -C "$d" fetch -q origin 2>/dev/null; then
      echo "fail $host_label $raw (unreachable origin on fetch)"
      rc=1
      continue
    fi
    if [ -n "$(git -C "$d" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
      echo "fail $host_label $raw (not on main: detached and dirty)"
      rc=1
      continue
    fi
    if ! git -C "$d" merge-base --is-ancestor HEAD origin/main 2>/dev/null; then
      echo "fail $host_label $raw (not on main: detached, HEAD is not on origin/main)"
      rc=1
      continue
    fi
    if git -C "$d" rev-parse -q --verify refs/heads/main >/dev/null \
      && ! git -C "$d" merge-base --is-ancestor main origin/main 2>/dev/null; then
      echo "fail $host_label $raw (not on main: detached, local main has commits not on origin/main)"
      rc=1
      continue
    fi
    if ! git -C "$d" checkout -q -B main HEAD >/dev/null 2>&1; then
      echo "fail $host_label $raw (not on main: detached, switch to main failed)"
      rc=1
      continue
    fi
    echo "fix  $host_label $raw (detached HEAD on origin/main history, switched to main)"
    b=main
  fi
  if [ "$b" != main ]; then
    echo "fail $host_label $raw (not on main: $b)"
    rc=1
    continue
  fi
  if ! git -C "$d" fetch -q origin 2>/dev/null; then
    echo "fail $host_label $raw (unreachable origin on fetch)"
    rc=1
    continue
  fi
  if ! git -C "$d" merge-base --is-ancestor HEAD origin/main 2>/dev/null; then
    echo "fail $host_label $raw (diverged: not fast-forward)"
    rc=1
    continue
  fi

  tracked_dirty=$(git -C "$d" status --porcelain --untracked-files=no 2>/dev/null || true)
  untracked_dirty=0
  has_cleanable_untracked "$d" "$is_state" && untracked_dirty=1

  if [ -n "$tracked_dirty" ] || [ "$untracked_dirty" = 1 ]; then
    held_rc=0
    checkout_held_open "$d" || held_rc=$?
    if [ "$held_rc" -eq 0 ]; then
      echo "fail $host_label $raw (held open)"
      rc=1
      continue
    elif [ "$held_rc" -ne 1 ]; then
      echo "fail $host_label $raw (open-file check failed: ${checkout_held_err:-lsof unavailable or failed})"
      rc=1
      continue
    fi
    if ! rescue_and_reset_checkout "$d" "$raw" "$is_state" 0; then
      rc=1
      continue
    fi
    echo "ok   $host_label $d $(git -C "$d" rev-parse --short HEAD) (reset)"
    post_pull_dotfiles "$d" "$raw" || true
    continue
  fi

  if ! git -C "$d" merge --ff-only -q origin/main >/dev/null 2>&1; then
    echo "fail $host_label $raw (diverged: not fast-forward)"
    rc=1
    continue
  fi
  behind=$(git -C "$d" rev-list --count HEAD..origin/main 2>/dev/null || echo 1)
  if [ "${behind:-1}" != 0 ]; then
    echo "fail $host_label $raw (behind after pull: $behind commits behind origin/main)"
    rc=1
    continue
  fi
  echo "ok   $host_label $d $(git -C "$d" rev-parse --short HEAD)"
  post_pull_dotfiles "$d" "$raw" || true
done
exit "$rc"
__FLEET_PULL_REMOTE__

status=0
! pulls_local || echo "local"
if pulls_local && [ -e "$state_dir/.git" ]; then
  bash -c "$remote" _ local 0 "$fix_display" "$state_dir" "$$" "$state_dir" || status=1
fi

resolve_fleet_pull_config() {
  if [ -n "${FLEET_PULL_CONFIG:-}" ]; then
    printf '%s\n' "$FLEET_PULL_CONFIG"
    return
  fi
  if [ -f "$state_dir/fleet-pull.json" ]; then
    printf '%s\n' "$state_dir/fleet-pull.json"
    return
  fi
  if [ -f "$state_dir/fleet-config.json" ] && jq -e 'has("repos") or has("hosts") or has("agent_hosts")' "$state_dir/fleet-config.json" >/dev/null 2>&1; then
    printf '%s\n' "$state_dir/fleet-config.json"
    return
  fi
  if [ -f "$here/fleet-pull.config.json" ]; then
    printf '%s\n' "$here/fleet-pull.config.json"
    return
  fi
  if [ -f "$state_dir/fleet-config.json" ]; then
    printf '%s\n' "$state_dir/fleet-config.json"
    return
  fi
  printf '%s\n' "$here/fleet-pull.config.json"
}

cfg=$(resolve_fleet_pull_config)
[ -f "$cfg" ] || { echo "missing $cfg (copy fleet-pull.config.example.json)" >&2; exit 1; }
if ! pulls_local && ! jq -e --arg h "$only_host" '(.hosts // []) | index([$h])' "$cfg" >/dev/null; then
  echo "fleet-pull: unknown host: $only_host (not in the hosts list of $cfg)" >&2
  exit 2
fi

repos=()
while IFS= read -r r; do
  [ -n "$r" ] && repos+=("$r")
done < <(jq -r '(.repos // [])[]' "$cfg")

agent_hosts=()
while IFS= read -r ah; do
  [ -n "$ah" ] && agent_hosts+=("$ah")
done < <(jq -r '(.agent_hosts // [])[]' "$cfg")

is_agent_host() {
  local target=$1 ah
  for ah in ${agent_hosts[@]+"${agent_hosts[@]}"}; do
    [ "$ah" = "$target" ] && return 0
  done
  return 1
}

local_agent=0
is_agent_host local && local_agent=1
if pulls_local && [ "${#repos[@]}" -gt 0 ]; then
  bash -c "$remote" _ local "$local_agent" "$fix_display" "$state_dir" "$$" "${repos[@]}" || status=1
fi

# The remote shell expands ~, so each host pulls its own state dir.
# shellcheck disable=SC2088
remote_state='~/agent-state'
for h in $(jq -r '(.hosts // [])[]' "$cfg"); do
  [ -n "$h" ] || continue
  [ -z "$only_host" ] || [ "$h" = "$only_host" ] || continue
  echo "$h"
  agent_flag=0
  is_agent_host "$h" && agent_flag=1
  rc=0
  out=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" bash -s -- "$h" "$agent_flag" "$fix_display" "$remote_state" 0 "$remote_state" ${repos[@]+"${repos[@]}"} <<<"$remote" 2>&1) || rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  [ "$rc" -eq 0 ] || status=1
  # ssh exits 255 when it cannot reach the host; any other failure already named its repo.
  if [ "$rc" -eq 255 ]; then
    for r in "$remote_state" ${repos[@]+"${repos[@]}"}; do echo "fail $h $r (unreachable host)"; done
  fi
done

[ -z "$only_host" ] || exit "$status"

non_git_cfg=""
if [ -n "${NON_GIT_MANIFEST:-}" ] && [ -f "$NON_GIT_MANIFEST" ]; then
  non_git_cfg=$NON_GIT_MANIFEST
elif [ -f "$state_dir/non-git-manifest.json" ]; then
  non_git_cfg="$state_dir/non-git-manifest.json"
elif [ -f "$here/non-git-manifest.local.json" ]; then
  non_git_cfg="$here/non-git-manifest.local.json"
elif [ -f "$here/non-git-manifest.json" ]; then
  non_git_cfg="$here/non-git-manifest.json"
fi

valid_fleet_host() {
  local h=$1
  [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$h" != -* ]]
}

host_is_local() {
  local want short_h full_h
  want=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$want" in ''|local|localhost) return 0 ;; esac
  short_h=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "")
  full_h=$(hostname 2>/dev/null || echo "")
  [ "$want" = "$(printf '%s' "$short_h" | tr '[:upper:]' '[:lower:]')" ] \
    || [ "$want" = "$(printf '%s' "$full_h" | tr '[:upper:]' '[:lower:]')" ]
}

is_coordinator_host() {
  local coord_host
  [ -f "$state_dir/coordinator.conf" ] || return 1
  coord_host=$(awk '$1 == "coordinator" { print $2; exit }' "$state_dir/coordinator.conf" 2>/dev/null || true)
  [ -n "$coord_host" ] && host_is_local "$coord_host"
}

is_secrets_source_host() {
  local gate conf k v hosts_val=""
  gate=${SECRETS_GATE:-/opt/secrets-gate/secrets-gate}
  [ -x "$gate" ] || return 1
  conf=${SECRETS_GATE_CONF:-${gate%/*}/secrets-gate.conf}
  # When no config sits beside a test fake gate, treat this host as the source host so SECRETS_GATE tests run.
  [ -r "$conf" ] || return 0
  while IFS='=' read -r k v; do
    [ "$k" = "HOSTS" ] && hosts_val=$v
  done <"$conf"
  [ -n "${hosts_val// /}" ]
}

# Push the credential folder and helpers from the secrets-gate source host.
# On a non-source host (gate absent or HOSTS= empty in secrets-gate.conf), trigger secrets-sync.sh
# on the manifest's Tier 1 source_host over SSH (non-blocking), skipping cleanly if offline or unconfigured.
if is_secrets_source_host; then
  if [ -x "$here/secrets-sync.sh" ]; then
    "$here/secrets-sync.sh" || status=1
  fi
else
  t1_triggered=0
  if [ -n "$non_git_cfg" ]; then
    while IFS= read -r t1_host; do
      [ -n "$t1_host" ] || continue
      host_is_local "$t1_host" && continue
      if ! valid_fleet_host "$t1_host"; then
        echo "warn: fleet-pull: invalid Tier 1 source_host '$t1_host', skipping remote secrets-sync"
        continue
      fi
      t1_triggered=1
      t1_rc=0
      # shellcheck disable=SC2016
      t1_out=$(ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$t1_host" \
        'PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"; if [ -x "$HOME/dotfiles/script/secrets-sync.sh" ]; then bash "$HOME/dotfiles/script/secrets-sync.sh"; else echo "secrets-sync: missing on remote host, skipped"; fi' 2>&1) || t1_rc=$?
      if [ "$t1_rc" -eq 0 ]; then
        [ -n "$t1_out" ] && printf '%s\n' "$t1_out"
      elif [ "$t1_rc" -eq 255 ]; then
        echo "warn: fleet-pull: Tier 1 source_host $t1_host unreachable, skipping remote secrets-sync"
      else
        echo "warn: fleet-pull: remote secrets-sync on $t1_host failed (exit $t1_rc): $(printf '%s\n' "$t1_out" | tail -n 1)"
      fi
    done < <(jq -r '[.entries[] | select(.tier == 1 and (.source_host // "") != "") | .source_host] | unique[]' "$non_git_cfg" 2>/dev/null || true)
  fi
  if [ "$t1_triggered" -eq 0 ] && [ -x "$here/secrets-sync.sh" ]; then
    "$here/secrets-sync.sh" || status=1
  fi
fi

# Sync Tier 3 non-git fileServer assets (including fileServer/sales/ and fileServer/marketing/) non-blockingly.
if [ -f "$here/sync-fileserver.sh" ]; then
  if [ -n "$non_git_cfg" ]; then
    bash "$here/sync-fileserver.sh" --non-blocking --config "$non_git_cfg" || status=1
    if is_coordinator_host; then
      while IFS= read -r t3_host; do
        [ -n "$t3_host" ] || continue
        host_is_local "$t3_host" && continue
        if ! valid_fleet_host "$t3_host"; then
          echo "warn: fleet-pull: invalid Tier 3 source_host '$t3_host', skipping remote sync-fileserver"
          continue
        fi
        t3_rc=0
        # shellcheck disable=SC2016
        t3_out=$(ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$t3_host" \
          'PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"; if [ -f "$HOME/dotfiles/script/sync-fileserver.sh" ]; then bash "$HOME/dotfiles/script/sync-fileserver.sh" --non-blocking; else echo "warn: sync-fileserver.sh missing on remote host, skipped"; fi' 2>&1) || t3_rc=$?
        if [ "$t3_rc" -eq 0 ]; then
          [ -n "$t3_out" ] && printf '%s\n' "$t3_out"
        elif [ "$t3_rc" -eq 255 ]; then
          echo "warn: fleet-pull: Tier 3 source_host $t3_host unreachable, skipping remote sync-fileserver"
        else
          echo "warn: fleet-pull: remote sync-fileserver on $t3_host failed (exit $t3_rc): $(printf '%s\n' "$t3_out" | tail -n 1)"
        fi
      done < <(jq -r '[.entries[] | select(.tier == 3 and (.sync_mode // "") == "rsync" and (.source_host // "") != "") | .source_host] | unique[]' "$non_git_cfg" 2>/dev/null || true)
    fi
  elif is_coordinator_host; then
    targets_json=$(jq -c '.hosts // []' "$cfg")
    if [ "$targets_json" != "[]" ]; then
      for r in ${repos[@]+"${repos[@]}"}; do
        r_exp=${r/#\~/$HOME}
        case "${r_exp%/}" in
          */fileServer)
            for sub in sales marketing; do
              if [ -d "${r_exp%/}/$sub" ]; then
                sub_manifest=$(mktemp)
                jq -n \
                  --arg label "fileserver-$sub" \
                  --arg path "${r%/}/$sub" \
                  --argjson targets "$targets_json" \
                  '{version:1,entries:[{tier:3,label:$label,path:$path,source_host:"local",targets:$targets,mode:"0755",exclude:[".DS_Store","secrets/"],sync_mode:"rsync"}]}' \
                  >"$sub_manifest"
                bash "$here/sync-fileserver.sh" --non-blocking --config "$sub_manifest" || status=1
                rm -f "$sub_manifest"
              fi
            done
            ;;
        esac
      done
      # A project repo keeps signed UI mockups in its own gitignored fileServer/sales/ (#2902). An offline peer is only a warning.
      FLEET_PULL_CONFIG="$cfg" bash "$here/sync-fleet-mockups.sh" || echo "warning: mockup sync did not run"
    fi
  fi
fi

# A host with no live_check_server entry cannot run the phone check; warn only, the exit code does not change.
if ! jq -e '(.live_check_server // {}) | length > 0' "$here/ship.local.json" >/dev/null 2>&1; then
  echo "warning: $here/ship.local.json has no live_check_server entry, so the phone check cannot run on this host (host setup, see script/live-check-server.sh)"
fi
exit "$status"
