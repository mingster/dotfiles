# shellcheck shell=bash
# find_orca_bin: locate the orca CLI binary, in priority order.
# Prints the full path to stdout and returns 0, or returns 1 if not found.
# Callers: setup-agent-skills.sh, check-skill-collisions.sh, setup-check.sh
find_orca_bin() {
  local _b
  _b=$(command -v orca 2>/dev/null) && [ -n "$_b" ] && { printf '%s\n' "$_b"; return 0; }
  [ -x "$HOME/.orca/cli/bin/orca" ] && { printf '%s\n' "$HOME/.orca/cli/bin/orca"; return 0; }
  [ -x "/Applications/Orca.app/Contents/Resources/bin/orca" ] && { printf '%s\n' "/Applications/Orca.app/Contents/Resources/bin/orca"; return 0; }
  [ -x "$HOME/Applications/Orca.app/Contents/Resources/bin/orca" ] && { printf '%s\n' "$HOME/Applications/Orca.app/Contents/Resources/bin/orca"; return 0; }
  return 1
}
