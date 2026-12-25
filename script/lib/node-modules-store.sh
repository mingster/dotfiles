# shellcheck shell=bash
# Shared node_modules store (#2217, docs/agents/fleet-install.md). Source it, then call:
#   nm_store_link [--relink-real] <package dir>
# It makes <package dir>/node_modules a copy on write clone of the host's store entry for the dependency key (the
# lockfile hash plus the Prisma schema hash), building the entry once under a per key lock. The clone carries a
# .node-modules-store-key stamp. A missing node_modules, a symbolic link, or a clone of another key is (re)cloned, the
# old clone moving into <store>/retired/; a real folder with no stamp stays unless --relink-real, which also moves it
# there. A retired/ entry is kept for NODE_MODULES_STORE_RETIRED_MINUTES (default 15), and longer while a process has it
# open. After a new clone the project's own postinstall runs in the package dir.
# nm_store_prune [--dry-run|--apply] (default dry run) is that cleanup (#2386, #2972), called by wrap-up.sh --daily and
# weekly-cache-clean.sh. Per project it keeps the newest key and every key a checkout on this host references.
# Store root: NODE_MODULES_STORE, default ~/.node-modules-store. An entry is <store>/<project>/<key>/, a copy of the
# project's files with node_modules beside them, so links the postinstall writes inside node_modules resolve there.
# Plain bash 3.2: the remote heavy check sends this file's text to the remote host ahead of its own script.

nm_store_root() { printf '%s\n' "${NODE_MODULES_STORE:-$HOME/.node-modules-store}"; }

nm_store_sum() { # [file]: sha256 of the file or stdin
  if [ $# -gt 0 ]; then nm_store_sum < "$1"; return; fi
  { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1
}

nm_store_lockfile() { # <dir>: the bun lockfile path, or nothing
  local f
  for f in "$1/bun.lock" "$1/bun.lockb"; do
    [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

nm_store_key() { # <dir>
  local lock key
  lock=$(nm_store_lockfile "$1") || return 1
  key="lock:$(nm_store_sum "$lock")"
  [ ! -f "$1/prisma/schema.prisma" ] || key="$key schema:$(nm_store_sum "$1/prisma/schema.prisma")"
  printf '%s' "$key" | nm_store_sum | cut -c1-24
}

nm_store_project() { # <dir>: repo name, plus the folder inside it (web), as one safe name
  local common repo prefix
  if common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    case "$common" in
      */.git) repo=$(basename "$(dirname "$common")") ;;
      *) repo=$(basename "$common" .git) ;;
    esac
    prefix=$(git -C "$1" rev-parse --show-prefix 2>/dev/null) || prefix=
    prefix=${prefix%/}
  else
    repo=$(basename "$(cd "$1" && pwd -P)") prefix=
  fi
  printf '%s' "$repo${prefix:+-$prefix}" | tr -c 'A-Za-z0-9._-' '_'
}

nm_store_wait_lock() { # <lock dir> <entry>: 0 = lock held, 2 = the entry appeared meanwhile, 1 = timed out
  local pid waited=0 cap=${NODE_MODULES_STORE_WAIT_SECONDS:-1800}
  while ! mkdir "$1" 2>/dev/null; do
    [ ! -d "$2/node_modules" ] || return 2
    pid=$(cat "$1/pid" 2>/dev/null) || pid=
    # A lock whose builder died is stale. An empty pid is a builder that has not written it yet.
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then rm -rf "$1"; continue; fi
    [ "$waited" -lt "$cap" ] || return 1
    sleep 1; waited=$((waited + 1))
  done
  printf '%s\n' "$$" > "$1/pid"
}

nm_store_files() { # <dir>: NUL separated project files git knows (tracked or untracked, not ignored) that exist
  local f
  git -C "$1" ls-files -z --cached --others --exclude-standard . | while IFS= read -r -d '' f; do
    if [ -f "$1/$f" ] || [ -L "$1/$f" ]; then printf '%s\0' "$f"; fi
  done
}

nm_store_build() { # <dir> <project store dir> <key>: build into a temp folder, protect it, rename into place
  local tmp log
  tmp=$(mktemp -d "$2/.tmp-$3.XXXXXX") || return 1
  log="$tmp.log"
  if ! { nm_store_files "$1" | (cd "$1" && tar --null -T - -cf -) | (cd "$tmp" && tar -xf -); } 2>"$log"; then
    echo "node-modules-store: could not copy the project files of $1" >&2
    tail -20 "$log" >&2; rm -rf "$tmp" "$log"; return 1
  fi
  if ! (cd "$tmp" && DATABASE_URL="${DATABASE_URL:-postgresql://placeholder:x@127.0.0.1:5432/placeholder}" \
      bun install --frozen-lockfile) >"$log" 2>&1; then
    echo "node-modules-store: bun install --frozen-lockfile failed for $1" >&2
    tail -20 "$log" >&2; rm -rf "$tmp" "$log"; return 1
  fi
  rm -f "$log"
  mkdir -p "$tmp/node_modules"
  # Package folders are read only, so an install through a link cannot add, remove or replace a file in a sibling's
  # entry. Files keep their mode: tools such as prisma generate copy files out and must be able to overwrite the copies.
  # Top level dot folders other than .bin (.prisma, .cache) hold generated code and caches, so they stay writable.
  find "$tmp/node_modules" -type d -exec chmod a-w {} +
  chmod u+w "$tmp/node_modules"
  local d
  for d in "$tmp"/node_modules/.[!.]*; do
    [ -d "$d" ] && [ ! -L "$d" ] && [ "${d##*/}" != .bin ] && chmod -R u+w "$d"
  done
  chmod u-w "$tmp/node_modules"
  # Two waiters that both took over a dead builder's lock can both build: the later one keeps the first entry.
  if [ -e "$2/$3" ]; then chmod -R u+w "$tmp"; rm -rf "$tmp"; return 0; fi
  mv "$tmp" "$2/$3"
}

nm_store_exclude() { # <dir>: hide the link from git with a host local exclude when the project rule does not
  local prefix pat ex
  git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  [ -n "$(git -C "$1" status --porcelain --untracked-files=all -- node_modules 2>/dev/null)" ] || return 0
  prefix=$(git -C "$1" rev-parse --show-prefix)
  pat="/${prefix}node_modules"
  ex=$(git -C "$1" rev-parse --path-format=absolute --git-path info/exclude) || return 1
  mkdir -p "$(dirname "$ex")"
  grep -qxF "$pat" "$ex" 2>/dev/null || printf '%s\n' "$pat" >> "$ex"
}

nm_store_postinstall() { # <dir>: the project's own postinstall (generated code beside the sources), when it has one
  local log rc=0
  grep -q '"postinstall"[[:space:]]*:' "$1/package.json" 2>/dev/null || return 0
  log=$(mktemp) || return 1
  (cd "$1" && DATABASE_URL="${DATABASE_URL:-postgresql://placeholder:x@127.0.0.1:5432/placeholder}" \
    bun run postinstall) >"$log" 2>&1 || rc=$?
  [ "$rc" = 0 ] || { echo "node-modules-store: postinstall failed in $1" >&2; tail -20 "$log" >&2; }
  rm -f "$log"
  return "$rc"
}

nm_store_clone() { # <entry node_modules> <dest>: a copy on write clone, or a full copy where the filesystem has none
  local flag
  case "$(uname -s)" in Darwin) flag=-c ;; *) flag=--reflink=always ;; esac
  if ! cp -R "$flag" "$1" "$2" 2>/dev/null; then
    if [ -e "$2" ]; then chmod -R u+w "$2"; rm -rf "$2"; fi
    echo "node-modules-store: this filesystem cannot clone, making a full copy of $1" >&2
    cp -R "$1" "$2" || return 1
  fi
  # The entry's folders are read only; the worktree's own copy is the worker's to change.
  find "$2" -type d ! -perm -u+w -exec chmod u+w {} +
}

nm_store_rm_tmp() { # <tmp folder>: a clone temp folder copies the store's read only folders, so make it writable first (#2281)
  [ -e "$1" ] || [ -L "$1" ] || return 0
  chmod -R u+w "$1" 2>/dev/null
  rm -rf "$1"
}

nm_store_untrap() { # <saved trap -p output>: put back the caller's INT and TERM traps, or the default when it had none
  trap - INT TERM
  [ -z "$1" ] || eval "$1"
}

nm_store_place() { # <entry node_modules> <tmp> <node_modules> <stamp> <store root> <project>: clone, stamp, move into place
  local retired
  nm_store_clone "$1" "$2" || return 1
  # An unstamped clone in place would pass for the worker's own folder and never be refreshed, so a failed write stops here.
  if ! printf '%s\n' "$4" > "$2/.node-modules-store-key"; then
    echo "node-modules-store: could not write the stamp in $2" >&2; return 1
  fi
  if [ -L "$3" ]; then
    rm -f "$3" || return 1
  elif [ -d "$3" ]; then
    mkdir -p "$5/retired" || return 1
    retired=$(mktemp -d "$5/retired/$6-$(date +%Y%m%d%H%M%S).XXXXXX") || return 1
    retired="$retired/node_modules"
    mv "$3" "$retired" || return 1
    echo "node-modules-store: moved the old node_modules of $(dirname "$3") to $retired" >&2
  fi
  mv "$2" "$3"
}

nm_store_link() { # [--relink-real] <package dir>
  local relink_real=0 dir key project root projdir entry target nm stamp lock rc tmpnm prev_traps
  if [ "${1:-}" = --relink-real ]; then relink_real=1; shift; fi
  dir=$(cd "$1" && pwd -P) || return 1
  nm="$dir/node_modules"
  stamp="$nm/.node-modules-store-key"
  if ! nm_store_lockfile "$dir" >/dev/null; then
    echo "node-modules-store: no bun.lock in $dir, nothing linked" >&2
    return 0
  fi
  # A real folder the store did not make stays until the caller saw its lockfile change.
  if [ -d "$nm" ] && [ ! -L "$nm" ] && [ ! -f "$stamp" ] && [ "$relink_real" = 0 ]; then return 0; fi
  key=$(nm_store_key "$dir") || return 1
  project=$(nm_store_project "$dir")
  root=$(nm_store_root)
  projdir="$root/$project"
  entry="$projdir/$key"
  target="$entry/node_modules"
  if [ -d "$nm" ] && [ ! -L "$nm" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$project/$key" ]; then
    nm_store_exclude "$dir"
    return 0
  fi
  mkdir -p "$projdir" || return 1
  if [ ! -d "$target" ]; then
    lock="$projdir/.lock-$key"
    rc=0; nm_store_wait_lock "$lock" "$entry" || rc=$?
    case "$rc" in
      0)
        if [ ! -d "$target" ]; then
          echo "node-modules-store: building $project/$key" >&2
          nm_store_build "$dir" "$projdir" "$key" || { rm -rf "$lock"; return 1; }
        fi
        rm -rf "$lock" ;;
      2) ;;
      *) echo "node-modules-store: timed out waiting for the build of $project/$key" >&2; return 1 ;;
    esac
  fi
  # node_modules is a clone of the entry, not a link: Turbopack's next build cannot resolve packages through a link
  # that points outside the project. A clone shares the entry's disk blocks until a file changes.
  tmpnm="$dir/.node_modules.store-tmp.$$"
  # A failure or an interrupt before the move must not leave the read only temp tree behind (#2281). The caller's own
  # INT and TERM traps come back on every way out.
  prev_traps=$(trap -p INT TERM)
  trap 'nm_store_rm_tmp "$tmpnm"; nm_store_untrap "$prev_traps"; exit 130' INT
  trap 'nm_store_rm_tmp "$tmpnm"; nm_store_untrap "$prev_traps"; exit 143' TERM
  rc=0; nm_store_place "$target" "$tmpnm" "$nm" "$project/$key" "$root" "$project" || rc=$?
  [ "$rc" = 0 ] || nm_store_rm_tmp "$tmpnm"
  nm_store_untrap "$prev_traps"
  [ "$rc" = 0 ] || return 1
  echo "node-modules-store: cloned $target into $nm" >&2
  nm_store_exclude "$dir" || return 1
  # A failed postinstall removes the clone it just made (never the entry), so the next run clones and tries again.
  nm_store_postinstall "$dir" || { rm -rf "$nm"; return 1; }
}

# Pruning (#2386). The store must sit strictly under $HOME with no link from $HOME down to it.

nm_store_prune_link() { # <path under $HOME>: prints the first link among $HOME, each folder on the way down and the path
  local cur=$HOME rel=${1#"$HOME"/}
  while :; do
    [ ! -L "$cur" ] || { printf '%s\n' "$cur"; return 0; }
    [ -n "$rel" ] || return 1
    cur=$cur/${rel%%/*}
    case "$rel" in */*) rel=${rel#*/} ;; *) rel= ;; esac
  done
}

nm_store_older() { # <path> <minutes>: its own mtime is more than that many minutes ago
  [ -n "$(find "$1" -maxdepth 0 -mmin "+$2" 2>/dev/null)" ]
}

# A lock is stale only when it is over 60 minutes old and its recorded pid is missing or dead. Any other lock, a link
# included, protects its key.
nm_store_lock_active() { # <lock dir>
  local pid
  [ -e "$1" ] || [ -L "$1" ] || return 1
  if [ -L "$1" ] || ! nm_store_older "$1" 60; then return 0; fi
  pid=$(cat "$1/pid" 2>/dev/null) || pid=
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null
}

nm_store_prune_refuse() { # <path>: 0 and a message when it is a link
  [ -L "$1" ] || return 1
  echo "Skip node-modules-store: $1 is a link"
}

# <dry: 0|1> <path> [aside path]: removes one checked entry. With an aside path the entry is first renamed there, so an
# interrupted delete never leaves a partial entry under a key name; a leftover is an old .tmp- folder for the next run.
nm_store_prune_rm() {
  local target=$2
  if [ "$1" = 1 ]; then echo "would remove $2 ($(du -sk "$2" 2>/dev/null | cut -f1) KB)"; return 0; fi
  echo "remove $2"
  if [ -n "${3:-}" ]; then mv "$2" "$3" || { echo "could not remove $2"; return 1; }; target=$3; fi
  [ ! -d "$target" ] || chmod -R u+w "$target" 2>/dev/null
  rm -rf -- "$target"
  [ ! -e "$target" ] || { echo "could not remove $target"; return 1; }
}

# Checkouts on this host whose packages may come from the store: every worktree under the workspaces root and ~/orca-rh,
# every repo under the projects root, and whatever else git lists as a worktree of one of those.
nm_store_checkouts() {
  local ws=${WRAP_UP_WORKSPACES_ROOT:-$HOME/orca/workspaces} projects=${WRAP_UP_PROJECTS_ROOT:-$HOME/projects}
  local rh=${WRAP_UP_ORCA_RH_ROOT:-$HOME/orca-rh} dir
  for dir in "$ws" "$projects" "$rh"; do
    [ ! -d "$dir" ] || [ -r "$dir" ] && continue
    echo "node-modules-store: cannot read $dir" >&2; return 1
  done
  for dir in "$ws"/*/ "$ws"/*/*/ "$projects"/*/ "$rh"/*/ "$rh"/*/*/; do
    [ -d "$dir" ] || continue
    printf '%s\n' "${dir%/}"
    [ ! -e "$dir/.git" ] || git -C "$dir" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p'
  done | sort -u
}

# Prints each key a checkout references: the stamp of its clone, its legacy link into the store, and the key its lockfile
# gives now. The package folder is the checkout itself or one folder down, as in nm_store_link. Fails when a root is unreadable.
nm_store_refs() {
  local list dir pkg nm to
  list=$(nm_store_checkouts) || return 1
  while IFS= read -r dir; do
    for pkg in "$dir" "$dir"/*/; do
      pkg=${pkg%/}; nm=$pkg/node_modules
      if [ -L "$nm" ]; then to=$(readlink "$nm"); to=${to%/node_modules}; printf '%s\n' "${to##*/}"
      elif [ -f "$nm/.node-modules-store-key" ]; then to=$(cat "$nm/.node-modules-store-key"); printf '%s\n' "${to##*/}"
      fi
      if nm_store_lockfile "$pkg" >/dev/null; then nm_store_key "$pkg"; fi
    done
  done <<< "$list"
  return 0
}

# <dry: 0|1> <project store dir>: 0 done, 1 a removal failed, 2 something was refused. Reads minutes, refs and refs_ok of
# nm_store_prune. A key younger than minutes stays too: a checkout may still be cloning it, so none carries its stamp yet.
nm_store_prune_project() {
  local dry=$1 dir=$2 path name key kept=0 failed=0 refused=0 rc
  for path in "$dir"/.tmp-*; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    if nm_store_prune_refuse "$path"; then refused=1; continue; fi
    name=${path##*/}; key=${name#.tmp-}; key=${key%%.*}
    case "$name" in *.log) [ -f "$path" ] || [ -d "$path" ] || continue ;; *) [ -d "$path" ] || continue ;; esac
    nm_store_older "$path" 60 || continue
    nm_store_lock_active "$dir/.lock-$key" && continue
    nm_store_prune_rm "$dry" "$path" || failed=1
  done
  # Keys, newest first. Only a real folder named like a key (nm_store_key) counts or is ever removed.
  while IFS= read -r name; do
    [[ $name =~ ^[0-9a-f]{24}$ ]] || continue
    path=$dir/$name
    if nm_store_prune_refuse "$path"; then refused=1; continue; fi
    [ -d "$path" ] || continue
    if [ "$kept" = 0 ]; then kept=1; continue; fi
    nm_store_older "$path" "$minutes" || continue
    nm_store_lock_active "$dir/.lock-$name" && continue
    if [ "$refs_ok" = 0 ]; then echo "Skip node-modules-store: cannot list checkouts, kept $path"; refused=1; continue; fi
    if grep -qxF -- "$name" <<< "$refs"; then continue; fi
    rc=0; nm_store_held "$path" || rc=$?
    case "$rc" in 0) continue ;; 2) refused=1; continue ;; esac
    nm_store_prune_rm "$dry" "$path" "$dir/.tmp-$name.prune$$" || failed=1
  done < <(ls -t "$dir" 2>/dev/null)
  for path in "$dir"/.lock-*; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    if nm_store_prune_refuse "$path"; then refused=1; continue; fi
    [ -d "$path" ] || continue
    nm_store_lock_active "$path" && continue
    nm_store_prune_rm "$dry" "$path" || failed=1
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}

# <entry> <lsof -Fn output>: 0 when an open file or a working directory lies in the entry. lsof reports resolved paths.
nm_store_in_use() {
  local real
  real=$(cd -P "$1" 2>/dev/null && pwd -P) || real=$1
  awk -v d="$real" 'substr($0, 1, 1) == "n" { p = substr($0, 2); if (p == d || index(p, d "/") == 1) { f = 1; exit } } END { exit !f }' <<< "$2"
}

# <entry>: 0 a process uses it, 1 it is free, 2 lsof could not tell. Uses the locals of nm_store_prune: open files are listed
# once, at the first entry asked about. A list lsof could not make proves nothing, so that entry stays. No lsof at all: free.
nm_store_held() {
  command -v "$lsof" >/dev/null 2>&1 || return 1
  if [ -z "$listed" ]; then
    if open=$("$lsof" -nP -Fn 2>/dev/null) && [ -n "$open" ]; then listed=1; else listed=0; fi
  fi
  if [ "$listed" = 0 ]; then echo "Skip node-modules-store: cannot list open files, kept $1"; return 2; fi
  nm_store_in_use "$1" "$open" || return 1
  echo "keep $1 (in use)"
}

nm_store_prune() { # [--dry-run|--apply]: 0 done, 1 a removal failed, 2 something was refused, 64 bad argument
  local dry=1 root link path entry rc failed=0 refused=0 open='' listed='' refs='' refs_ok=1
  local minutes=${NODE_MODULES_STORE_RETIRED_MINUTES:-15} lsof=${NM_STORE_LSOF:-lsof}
  case "$minutes" in ''|*[!0-9]*) minutes=15 ;; esac
  case "${1:-}" in
    ''|--dry-run) ;;
    --apply) dry=0 ;;
    *) echo 'Usage: nm_store_prune [--dry-run|--apply]' >&2; return 64 ;;
  esac
  root=$(nm_store_root); root=${root%/}
  [ -e "$root" ] || [ -L "$root" ] || return 0
  case "$root/" in
    */../*|*/./*|*//*) echo "Skip node-modules-store: $root is not a plain path"; return 2 ;;
    "${HOME%/}"/?*) ;;
    *) echo "Skip node-modules-store: $root is not under $HOME"; return 2 ;;
  esac
  if link=$(nm_store_prune_link "$root"); then echo "Skip node-modules-store: $link is a link"; return 2; fi
  [ -d "$root" ] || return 0
  refs=$(nm_store_refs) || refs_ok=0
  for path in "$root"/* "$root"/.[!.]*; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    if nm_store_prune_refuse "$path"; then refused=1; continue; fi
    [ -d "$path" ] || continue
    if [ "$path" = "$root/retired" ]; then
      for entry in "$path"/* "$path"/.[!.]*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        if nm_store_prune_refuse "$entry"; then refused=1; continue; fi
        nm_store_older "$entry" "$minutes" || continue
        rc=0; nm_store_held "$entry" || rc=$?
        case "$rc" in 0) continue ;; 2) refused=1; continue ;; esac
        nm_store_prune_rm "$dry" "$entry" || failed=1
      done
    else
      rc=0; nm_store_prune_project "$dry" "$path" || rc=$?
      case "$rc" in 0) ;; 2) refused=1 ;; *) failed=1 ;; esac
    fi
  done
  [ "$failed" = 0 ] || return 1
  [ "$refused" = 0 ] || return 2
}
