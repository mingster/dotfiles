#!/usr/bin/env bash
# Run a heavy job (Playwright or production build) for the current commit on a remote host.
# Usage:
#   remote-heavy.sh --host <ssh host> --repo-dir <remote checkout> --dir <remote worktree> [--dir <another> ...]
#                   [--sub <subdir>] [--weight N] [--memory-mb MIB] [--gate <remote heavy-gate.sh>] [--max-wait SECONDS]
#                   [--fetch <worktree-relative path/glob> ... --into <local dir>] -- <command>
#   -h and --help print this text.
#
# Sends HEAD (as a git bundle over ssh) to the remote checkout as refs/heavy/<sha> (never to origin), checks it out
# detached in the remote worktree, links node_modules to the remote host's shared store entry for the lockfile and
# prisma/schema.prisma (under --sub) with script/lib/node-modules-store.sh, sent along with the script, and runs
# the command under the remote heavy-gate. Exit status is the command's. A missing
# --dir is created as a detached worktree of --repo-dir.
# The caller declares the job's memory with --memory-mb or HEAVY_GATE_MEMORY_MB (the flag wins);
# it is forwarded to the remote heavy-gate, which counts it while the job runs. No default here.
# --max-wait caps the remote heavy-gate wait: past it the exit status is 75 and the command never ran.
# One job at a time uses --dir, whichever host sent it: the remote shell holds <dir>.lock from the checkout to the end
# of the command (#2881). The wait for it is capped by --max-wait too (1800 seconds without one), with the same exit 75.
# With more than one --dir the job takes the first free one in that order, and waits only while all are held (#3039).
# --fetch takes one --dir, since the caller does not learn which one was used.
# The command can be hundreds of KiB, past the 128 KiB Linux allows one argument (sshd hands the whole ssh command
# to the login shell as one), so it travels as the first stdin line, ahead of the bundle (#2841).
# Every ssh call runs a base64 transported script and frames its stdout between tagged
# markers, so lines a login shell prints around the command never reach the caller.
# Fetches use remote Python 3 globbing and OpenSSH scp (SFTP); files land by basename
# in --into, so select unique artifact names when fetching from multiple directories.
# The remote command does not inherit the caller's stdin: the remote shell's stdin is the command and bundle stream.
set -euo pipefail
print_usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
for a in ${1+"$@"}; do case "$a" in -h|--help) print_usage; exit 0 ;; --) break ;; esac; done
# A usage error (exit 64) means the gate did not run the command: head-checks files `red gate: remote-heavy` (#1746).
trap '[ "$?" -ne 64 ] || echo "infra: remote-heavy: usage error (exit 64), the gate did not run the command" >&2' EXIT

# shellcheck disable=SC2016 # expanded on the remote host
host="" repo_dir="" dir="" dir_count=0 sub=. weight=1 memory="${HEAVY_GATE_MEMORY_MB:-}" gate='${DOTFILES_DIR:-$HOME/dotfiles}/script/heavy-gate.sh' max_wait=""
fetches=()
into=""
nl=$'\n' # joins the --dir values, one per line
while [ $# -gt 0 ]; do
  case "$1" in
    --fetch|--into|--host|--repo-dir|--dir|--sub|--weight|--memory-mb|--gate|--max-wait)
      [ $# -ge 2 ] || { echo "remote-heavy: $1 needs a value" >&2; exit 64; } ;;
  esac
  case "$1" in
    --fetch) fetches+=("$2"); shift 2 ;;
    --into) into="$2"; shift 2 ;;
    --host) host="$2"; shift 2 ;;
    --repo-dir) repo_dir="$2"; shift 2 ;;
    --dir) dir="$dir${dir:+$nl}$2"; dir_count=$((dir_count + 1)); shift 2 ;;
    --sub) sub="$2"; shift 2 ;;
    --weight) weight="$2"; shift 2 ;;
    --memory-mb) memory="$2"; shift 2 ;;
    --gate) gate="$2"; shift 2 ;;
    --max-wait) max_wait="$2"; shift 2 ;;
    --) shift; break ;;
    *) echo "remote-heavy: unknown argument $1" >&2; exit 64 ;;
  esac
done
[ -n "$host" ] && [ -n "$repo_dir" ] && [ -n "$dir" ] && [ $# -gt 0 ] \
  || { echo "usage: remote-heavy.sh --host H --repo-dir R --dir D [--sub S] [--weight N] [--memory-mb MIB] -- cmd" >&2; exit 64; }
[ -z "$memory" ] || [[ "$memory" =~ ^[1-9][0-9]*$ ]] || { echo 'remote-heavy: memory must be a positive whole number of MiB' >&2; exit 64; }
[ -z "$max_wait" ] || [[ "$max_wait" =~ ^[0-9]+$ ]] || { echo 'remote-heavy: max wait must be a whole number of seconds' >&2; exit 64; }
case "$host" in -*|*[!A-Za-z0-9._-]*) echo "remote-heavy: bad host $host" >&2; exit 64 ;; esac

if [ "${#fetches[@]}" -gt 0 ] || [ -n "$into" ]; then
  [ "${#fetches[@]}" -gt 0 ] && [ -n "$into" ] \
    || { echo 'remote-heavy: --fetch and --into are required together' >&2; exit 64; }
  [ "$dir_count" -eq 1 ] || { echo 'remote-heavy: --fetch takes one --dir' >&2; exit 64; }
  for pattern in "${fetches[@]}"; do
    case "/$pattern/" in
      //*|*/../*) echo 'remote-heavy: fetch paths must be relative without ..' >&2; exit 64 ;;
    esac
  done
fi

sha=$(git rev-parse HEAD)
# Send only the commits past main (a full history is hundreds of MiB for a large repo).
# Excluding the merge base's parent keeps the bundle non-empty when HEAD is on main.
bundle_range=(HEAD)
base=$(git merge-base HEAD origin/main 2>/dev/null || true)
if [ -n "$base" ] && git rev-parse -q --verify "$base^" > /dev/null; then bundle_range=(HEAD "^$base^"); fi

cmd=$(printf '%q ' "$@")
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# head-checks.sh owns the lock function; send that one copy.
lock_fn=$(sed -n '/^lock_acquire() {/,/^}/p' "$script_dir/head-checks.sh")
[ -n "$lock_fn" ] || { echo "remote-heavy: lock_acquire not found in $script_dir/head-checks.sh" >&2; exit 1; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
tag="remote-heavy-$$-$RANDOM"
# The remote login shell may not be bash (fish eats a heredoc on stdin), so the script
# and every argument but the command travel as base64 inside one plain word list.
remote=$(cat "$script_dir/lib/node-modules-store.sh"; printf '%s\n' "$lock_fn"; cat <<'REMOTE'
set -euo pipefail
d() { printf '%s' "$1" | base64 -d; }
dirs=$(d "$1") sha=$(d "$2") sub=$(d "$3") weight=$(d "$4") gate=$(d "$5") repo_dir=$(d "$6") tag=$(d "$7") memory=$(d "$8") max_wait=$(d "$9") caller=$(d "${10}")
max_wait=${max_wait#m}
memory=${memory#m} # the leading m keeps an empty value from vanishing in the ssh word list
# Stdin is one base64 line with the command, then the base64 bundle. read takes no byte past its line.
IFS= read -r cmd64
cmd=$(d "$cmd64")
# The bundle carries HEAD, so no git transport shares stdout with the login shell.
bundle=$(mktemp)
cmd_file="" checkout_lock=""
cleanup() {
  rm -f "$bundle" ${cmd_file:+"$cmd_file"}
  [ -z "$checkout_lock" ] || rm -rf "$checkout_lock"
}
trap cleanup EXIT
# With a trap set, bash handles a signal only after the running command ends, so the lock outlives the job.
trap 'exit 143' TERM HUP; trap 'exit 130' INT
base64 -d > "$bundle"
# The lock lives on this host because every calling host shares this checkout. The pid is this shell's, so a lock left
# by a killed shell is taken over.
lock_limit=${max_wait:-1800} lock_said=""
while :; do
  held=""
  while IFS= read -r dir; do
    lock_path="${dir%/}.lock"
    mkdir -p "$(dirname "$lock_path")"
    if lock_acquire "$lock_path"; then checkout_lock=$lock_path; break 2; fi
    held="${held:+$held; }checkout $dir is held by caller $(cat "$lock_path/caller" 2>/dev/null || echo unknown), pid ${lock_holder:-unknown} on $(uname -n)"
  done <<< "$dirs"
  if [ "$SECONDS" -ge "$lock_limit" ]; then
    echo "remote-heavy: wait cap of ${lock_limit}s reached, not admitted: $held" >&2
    printf '%s\n\n%s\n' "@@begin-$tag@@" "@@end-$tag-75@@"
    exit 0
  fi
  [ -n "$lock_said" ] || { lock_said=1; echo "remote-heavy: waiting for ${held// is held by/, held by}" >&2; }
  sleep 0.5
done
printf '%s\n' "$caller" > "$checkout_lock/caller"
printf '%s\n' "$$" > "$checkout_lock/pid"
# The bundle holds only commits past main, so the remote needs main first; a full bundle does not.
git -C "$repo_dir" fetch -q origin main 2>/dev/null || true
# Jobs in other checkouts fetch into this repo too, and git fails when two want one ref lock, so try once more (#3039).
git -C "$repo_dir" fetch -q "$bundle" "+HEAD:refs/heavy/$sha" 2>/dev/null \
  || { sleep 1; git -C "$repo_dir" fetch -q "$bundle" "+HEAD:refs/heavy/$sha"; } \
  || { echo "remote-heavy: the remote checkout lacks the base commit of the bundle (its origin/main is behind this one); update origin/main there and retry" >&2; exit 1; }
# Keep the PATH part the same as in head-checks.sh.
export PATH="$HOME/.bun/bin:$HOME/.asdf/shims:$PATH" LANG="${LANG:-en_US.UTF-8}"
[ ! -d "$HOME/dotfiles-main" ] || export DOTFILES_DIR="$HOME/dotfiles-main"
[ ! -d /usr/bin/core_perl ] || export PATH="$PATH:/usr/bin/core_perl"
[ ! -d /opt/homebrew/bin ] || export PATH="$PATH:/opt/homebrew/bin"
gate="${gate//\$\{DOTFILES_DIR:-\$HOME\/dotfiles\}/${DOTFILES_DIR:-$HOME/dotfiles}}"
gate="${gate/#\$HOME/$HOME}"
# A new lane's directory is created once as a worktree of the remote checkout.
[ -d "$dir" ] || git -C "$repo_dir" worktree add -q --detach "$dir" "$sha"
cd "$dir"
git checkout -q --detach "$sha"
cd "./$sub"
# The install is the shared store helper (lib/node-modules-store.sh, sent ahead of this script): node_modules is a
# clone of the host's entry for the lockfile and Prisma schema, and the project's postinstall runs after a new clone
# (#2217). A real node_modules folder from before the store stays while its stamp (lockfile hash plus schema hash) still
# matches.
stamp=.remote-heavy-lock-sha
if nm_store_lockfile . >/dev/null; then
  schema_sum=none
  [ ! -f prisma/schema.prisma ] || schema_sum=$(nm_store_sum prisma/schema.prisma)
  want="$(nm_store_sum "$(nm_store_lockfile .)"):$schema_sum"
  if [ ! -d node_modules ] || [ -L node_modules ] || [ -f node_modules/.node-modules-store-key ] \
    || [ "$(cat "$stamp" 2>/dev/null)" != "$want" ]; then
    rm -f "$stamp"
    nm_store_link --relink-real . || exit 1
  fi
fi
[ -f next-env.d.ts ] || [ ! -f next.config.ts ] || bunx next typegen >/dev/null 2>&1 || true
# A large command cannot be one argument of bash -c, so it runs from a file. A small one stays text, which the
# gate reads (for example to spot playwright).
job=(-c "$cmd")
if [ "$(printf '%s' "$cmd" | wc -c)" -ge 100000 ]; then
  cmd_file=$(mktemp)
  printf '%s\n' "$cmd" > "$cmd_file"
  job=("$cmd_file")
fi
printf '%s\n' "@@begin-$tag@@"
status=0
"$gate" --weight "$weight" ${memory:+--memory-mb "$memory"} ${max_wait:+--max-wait "$max_wait"} -- bash "${job[@]}" || status=$?
printf '\n%s\n' "@@end-$tag-$status@@"
REMOTE
)
# Lines between the markers are the command's output. Each line is held back until the
# next one arrives so the newline before the end marker is not part of the output.
framed=$(cat <<'AWK'
$0 == "@@begin-" tag "@@" { on = 1; next }
on && index($0, "@@end-" tag "-") == 1 {
  s = substr($0, length("@@end-" tag "-") + 1); sub(/@@$/, "", s)
  if (have) printf "%s", prev
  print s > sf; close(sf); on = 0; next
}
on { if (have) print prev; prev = $0; have = 1 }
AWK
)
status_file=$(mktemp)
trap 'rm -f "$status_file"' EXIT
# shellcheck disable=SC2029
{ b64 "$cmd"; echo; git bundle create - "${bundle_range[@]}" 2>/dev/null | base64 | tr -d '\n'; } \
  | ssh "$host" bash -c "\"\$(echo $(b64 "$remote") | base64 -d)\"" remote-heavy \
    "$(b64 "$dir")" "$(b64 "$sha")" "$(b64 "$sub")" "$(b64 "$weight")" "$(b64 "$gate")" "$(b64 "$repo_dir")" "$(b64 "$tag")" "$(b64 "m$memory")" "$(b64 "m$max_wait")" "$(b64 "$(uname -n)")" \
  | awk -v tag="$tag" -v sf="$status_file" "$framed" || true
# No end marker means the remote setup failed before the command ran.
status=$(cat "$status_file")
[ -n "$status" ] || { echo 'remote-heavy: remote setup failed' >&2; status=255; }

if [ "${#fetches[@]}" -gt 0 ]; then
  # Use the same shell-independent transport for remote glob expansion. NUL records
  # keep whitespace and newlines in filenames intact, separate from command output.
  listing=$(cat <<'REMOTE'
set -euo pipefail
d() { printf '%s' "$1" | base64 -d; }
dir=$(d "$1") tag=$(d "$2")
shift 2
patterns=()
for encoded in "$@"; do patterns+=("$(d "$encoded")"); done
# Python is also required by heavy-gate; glob supports ** on older remote Bash.
found=$(python3 - "$dir" "${patterns[@]}" <<'PYTHON' | base64 | tr -d '\n'
import glob, os, sys
os.chdir(sys.argv[1])
for pattern in sys.argv[2:]:
    for path in glob.iglob(pattern, recursive=True):
        if os.path.isfile(path):
            sys.stdout.buffer.write(os.fsencode(path) + b'\0')
PYTHON
)
printf '%s\n' "$tag$found"
REMOTE
)
  encoded_fetches=()
  for pattern in "${fetches[@]}"; do encoded_fetches+=("$(b64 "$pattern")"); done
  if ! manifest=$(mktemp); then
    echo 'remote-heavy: cannot create artifact manifest' >&2
    exit "$status"
  fi
  trap 'rm -f "$manifest" "$status_file"' EXIT
  # shellcheck disable=SC2029
  listing_tag="@@listing-$tag@@"
  if ssh "$host" bash -c "\"\$(echo $(b64 "$listing") | base64 -d)\"" remote-heavy-fetch \
      "$(b64 "$dir")" "$(b64 "$listing_tag")" "${encoded_fetches[@]}" </dev/null \
      | sed -n "s/^$listing_tag//p" | head -n 1 | base64 -d > "$manifest"; then
    if mkdir -p "$into"; then
      while IFS= read -r -d '' file; do
        target="$into/$(basename "$file")"
        if mkdir -p "$(dirname "$target")" && scp -- "$host:$dir/$file" "$target"; then
          printf '%s\n' "$target"
        else
          echo 'remote-heavy: artifact copy failed' >&2
        fi
      done < "$manifest"
    else
      echo 'remote-heavy: cannot create artifact directory' >&2
    fi
  else
    echo 'remote-heavy: artifact listing failed' >&2
  fi
fi
exit "$status"
