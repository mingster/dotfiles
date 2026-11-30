# shellcheck shell=bash
# Shared node_modules store (#2217, docs/agents/fleet-install.md). Source it, then call:
#   nm_store_link [--relink-real] <package dir>
# It makes <package dir>/node_modules a symbolic link to the host's store entry for the dependency key (the lockfile
# hash plus the Prisma schema hash), building the entry once under a per key lock. A missing node_modules or a link to
# another key is (re)linked; a real folder stays unless --relink-real, which moves it (never deletes it) into
# <store>/retired/. After a new link the project's own postinstall runs in the package dir.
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

nm_store_link() { # [--relink-real] <package dir>
  local relink_real=0 dir key project root projdir entry target nm lock rc retired
  if [ "${1:-}" = --relink-real ]; then relink_real=1; shift; fi
  dir=$(cd "$1" && pwd -P) || return 1
  nm="$dir/node_modules"
  if ! nm_store_lockfile "$dir" >/dev/null; then
    echo "node-modules-store: no bun.lock in $dir, nothing linked" >&2
    return 0
  fi
  # An existing real folder stays until the caller saw its lockfile change.
  if [ -d "$nm" ] && [ ! -L "$nm" ] && [ "$relink_real" = 0 ]; then return 0; fi
  key=$(nm_store_key "$dir") || return 1
  project=$(nm_store_project "$dir")
  root=$(nm_store_root)
  projdir="$root/$project"
  entry="$projdir/$key"
  target="$entry/node_modules"
  if [ -L "$nm" ] && [ "$(readlink "$nm")" = "$target" ] && [ -d "$target" ]; then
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
  if [ -d "$nm" ] && [ ! -L "$nm" ]; then
    retired="$root/retired/$project-$(date +%Y%m%d%H%M%S)-$$"
    mkdir -p "$root/retired" && mv "$nm" "$retired" || return 1
    echo "node-modules-store: moved the old node_modules of $dir to $retired" >&2
  fi
  ln -sfn "$target" "$nm" || return 1
  echo "node-modules-store: linked $nm -> $target" >&2
  nm_store_exclude "$dir" || return 1
  # A failed postinstall drops the new link (only the link, never the entry), so the next run links and tries again.
  nm_store_postinstall "$dir" || { rm -f "$nm"; return 1; }
}
