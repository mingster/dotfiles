#!/usr/bin/env bash
# Pre-trust worker worktrees for Copilot CLI so a new worktree does not stop at "Do you trust the files in this folder?".
# Copilot keeps the answer in the trustedFolders list of ~/.copilot/config.json (COPILOT_HOME overrides ~/.copilot).
# Usage: copilot-trust.sh <worktree path>...   Idempotent: a path already listed is left alone, other keys stay.
# The file starts with // comment lines (kept on write). It is written under the file's own lock
# (config.json.trusted-folders.lock) and replaced in one rename. Token and auth values are never read out or printed.
# -h and --help print this text.
set -euo pipefail
print_usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
for a in ${1+"$@"}; do case "$a" in -h|--help) print_usage; exit 0 ;; --) break ;; esac; done

[ $# -ge 1 ] || { echo "usage: copilot-trust.sh <worktree path>..." >&2; exit 2; }
home=${COPILOT_HOME:-$HOME/.copilot}
paths=()
for dir in "$@"; do
  [ -d "$dir" ] || { echo "copilot-trust: not a directory: $dir" >&2; exit 1; }
  paths+=("$(cd "$dir" && pwd -P)")
done
mkdir -p "$home"
program=$(mktemp "${TMPDIR:-/tmp}/copilot-trust.XXXXXX")
trap 'rm -f "$program"' EXIT
cat >"$program" <<'PY'
import fcntl, json, os, re, sys, tempfile

home, paths = sys.argv[1], sys.argv[2:]
config = os.path.join(home, "config.json")
with open(config + ".trusted-folders.lock", "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    header, data, mode = "", {}, 0o600
    if os.path.exists(config):
        mode = os.stat(config).st_mode & 0o777
        text = open(config).read()
        header = re.match(r"(?:[ \t]*//[^\n]*\n|[ \t]*\n)*", text).group(0)
        rest = text[len(header):]
        if rest.strip():
            try:
                data = json.loads(rest)
            except ValueError:
                sys.exit("copilot-trust: config.json is not JSON after its comment lines; left unchanged")
            if not isinstance(data, dict):
                sys.exit("copilot-trust: config.json is not an object; left unchanged")
    folders = data.get("trustedFolders", [])
    if not isinstance(folders, list):
        sys.exit("copilot-trust: trustedFolders is not a list; left unchanged")
    added = [p for p in dict.fromkeys(paths) if p not in folders]
    for p in paths:
        print(("copilot-trust: trusted " if p in added else "copilot-trust: already trusted ") + p)
    if added:
        data["trustedFolders"] = folders + added
        fd, tmp = tempfile.mkstemp(dir=home, prefix=".config.json.")
        with os.fdopen(fd, "w") as f:
            f.write(header + json.dumps(data, indent=2) + "\n")
        os.chmod(tmp, mode)
        os.replace(tmp, config)
PY
python3 -I "$program" "$home" "${paths[@]}"
