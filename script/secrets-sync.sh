#!/usr/bin/env bash
# Push the credential folder and helpers/ from this host to every fleet host. Both are root owned, so the push runs
# inside the root owned gate (script/secrets-gate.sh, installed by script/secrets-gate-setup.sh), which
# prints the names of changed files and never their contents.
# The plain call uses the one passwordless sudoers entry (`sync`). Flags need Touch ID or the password.
# Usage: secrets-sync.sh [--dry-run | -h | --help]
# Flag: --dry-run (list the files, helpers, and hosts, needs Touch ID). There is no --delete flag: sync always mirrors,
# so a file or helper removed from the source host is removed on every receiver.
# A host without the gate installed, or a receiver host with empty HOSTS= in secrets-gate.conf, is skipped cleanly.
set -u
print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
gate=${SECRETS_GATE:-/opt/secrets-gate/secrets-gate}
gate_conf=${SECRETS_GATE_CONF:-${gate%/*}/secrets-gate.conf}
flags=()
for a in "$@"; do
  case "$a" in
    -h|--help) print_usage; exit 0 ;;
    --dry-run) flags+=("$a") ;;
    *) echo "unknown flag $a" >&2; exit 2 ;;
  esac
done
[ -x "$gate" ] || { echo "secrets-sync: no gate at $gate, skipped (owner runs script/secrets-gate-setup.sh)"; exit 0; }
if [ -r "$gate_conf" ]; then
  hosts_val=""
  while IFS='=' read -r k v; do
    [ "$k" = "HOSTS" ] && hosts_val=$v
  done <"$gate_conf"
  if [ -z "${hosts_val// /}" ]; then
    echo "secrets-sync: receiver host (no HOSTS in $gate_conf), skipped"
    exit 0
  fi
fi
if [ "${#flags[@]}" -eq 0 ]; then
  exec sudo -n "$gate" sync
fi
exec sudo "$gate" sync "${flags[@]}"
