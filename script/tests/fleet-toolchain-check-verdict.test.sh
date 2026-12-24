#!/usr/bin/env bash
# The closing verdict line of fleet-toolchain-check.sh and the node pin on two hosts (#2473, #2586).
# Split from fleet-toolchain-check.test.sh so the parts run on different CI shards (#2900).
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/fleet-toolchain-fixture.sh disable=SC1091
. "$here/tests/lib/fleet-toolchain-fixture.sh"

fleet_apply_host
fleet_peer_host
rm "$fake_bin/uname" # the real uname from here on
fleet_orca_stub_home
fleet_hygiene_tools
cp "$here/lib/toolchain-probe.sh" "$fake_dotfiles/script/lib/"

# 2473 T1
check "2473 T1 only fail() sets rc=1" \
  "$([ "$(grep -c 'rc=1' "$here/fleet-toolchain-check.sh")" = 1 ] && grep -q '^fail() {.*rc=1; }' "$here/fleet-toolchain-check.sh"; echo $?)"

# The verdict reads the fleet again: the reading before the action is level, the one after is what each case changes
level="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}"
verdict_run() { # <jq filter for the reading after> [jq filter for the reading before]
  local before after
  before=$(jq -c "${2:-.}" <<<"$level"); after=$(jq -c "$1" <<<"$level")
  out=$(PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" DOTFILES_DIR="$fake_dotfiles" \
    FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/ssh" FLEET_TOOLCHAIN_VERSIONS="$before" \
    FLEET_TOOLCHAIN_VERSIONS_AFTER="$after" "$fake_dotfiles/script/fleet-toolchain-check.sh" --prune-orca-stale 2>&1); rc=$?
}
verdict_left() { # <name> <jq filter> <entry>
  verdict_run "$2"
  check "2473 $1" "$(left_has "$out" "$rc" "$3"; echo $?)"
}
verdict_run . '.["worker-a"].node = "24.22.0"'
check "2473 T9 a level reading after the run is clean, whatever the one before said" "$(is_clean "$out" "$rc"; echo $?)"
verdict_run '.["worker-a"].node = "24.22.0" | .["worker-a"].agy = "1.0.0"' '.["worker-a"].claude = "2.1.300"'
check "2473 T10 the closing line names the lag left, and nothing the run cleared" \
  "$(deferred_has "$out" "$rc" 'worker-a node 24.22.0 below coord-a 24.22.1' && deferred_has "$out" "$rc" 'worker-a agy 1.0.0 below coord-a 1.5.3' && ! tail -1 <<<"$out" | grep -q claude; echo $?)"
verdict_left 'row 1: a host that cannot be reached' 'del(.["worker-a"])' 'worker-a unreachable'
cp "$fake_dotfiles/script/lib/toolchain-probe.sh" "$tmp/probe.ok"; echo 'exit 3' > "$fake_dotfiles/script/lib/toolchain-probe.sh"
verdict_left 'row 1: a local probe that fails' 'del(.["coord-a"])' 'coord-a unreachable'
cp "$tmp/probe.ok" "$fake_dotfiles/script/lib/toolchain-probe.sh"
verdict_left 'row 2: no E2E_SHARD' '.["worker-a"].e2e_shard = "missing"' 'worker-a E2E_SHARD missing'
verdict_left 'row 3: a missing tool' 'del(.["worker-a"].gh)' 'worker-a gh missing'
verdict_left 'row 4: an unreadable version' '.["worker-a"].gh = "unreadable"' 'worker-a gh unreadable'
verdict_left 'row 5: the coordinator below latest' '.["coord-a"].orca = "1.4.250"' 'coord-a orca 1.4.250 below latest 1.4.253'
verdict_run '.["worker-a"].bun = "1.4.3"'
check "2586 row 6: a peer below the coordinator is deferred, exit 0" "$(deferred_has "$out" "$rc" 'worker-a bun 1.4.3 below coord-a 1.4.4'; echo $?)"
verdict_run '.["worker-a"].bun = "1.4.3" | del(.["worker-a"].gh)'
check "2586 a real failure beside a lagging peer still exits 1" \
  "$(left_has "$out" "$rc" 'worker-a gh missing' && left_has "$out" "$rc" 'deferred=1 (worker-a bun 1.4.3'; echo $?)"
verdict_left 'row 7: a peer above the coordinator' '.["worker-a"].claude = "2.1.320"' 'worker-a claude 2.1.320 above coord-a 2.1.319'
verdict_left 'T12 row 17: an Orca probe error after the run' '.["coord-a"].orca_lines = ["orca_probe_error ps failed"]' 'coord-a orca_probe_error ps failed'
verdict_left 'row 18: a stale Orca item still there' '.["coord-a"].orca_lines = ["orca_unused_orcad orcad-9"]' 'coord-a orca_unused_orcad orcad-9'
verdict_left 'row 19: an Orca daemon mismatch' '.["coord-a"].orca_lines = ["orca_daemon_mismatch a b 500"]' 'coord-a orca_daemon_mismatch 500'

# row 8: every latest source fails, with no network
mkdir -p "$tmp/offline-bin" "$tmp/offline-home"
printf '#!/usr/bin/env bash\nexit 7\n' > "$tmp/offline-bin/curl"; chmod +x "$tmp/offline-bin/curl"
out=$(HOME="$tmp/offline-home" https_proxy=http://127.0.0.1:9 PATH="$tmp/offline-bin:$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$fake_bin:/usr/bin:/bin" DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_TOOLCHAIN_LATEST_ORCA='' FLEET_TOOLCHAIN_LATEST_BUN='' FLEET_TOOLCHAIN_LATEST_NODE='' \
  FLEET_TOOLCHAIN_NODE_INDEX="$tmp/no-index.json" FLEET_TOOLCHAIN_VERSIONS="$level" \
  "$fake_dotfiles/script/fleet-toolchain-check.sh" --prune-orca-stale 2>/dev/null); rc=$?
check "2473 row 8: an unknown latest orca, bun and node are in the closing line" \
  "$(left_has "$out" "$rc" 'latest orca unknown' && left_has "$out" "$rc" 'latest bun unknown' && left_has "$out" "$rc" 'latest node unknown'; echo $?)"

# T2 to T8: two hosts read by the real probe, so each reading follows what the apply wrote. node reports the
# host's ~/.tool-versions, asdf keeps its own list, and bootstrap writes the repo pin there like the real one.
p2="$tmp/pin2"
pin_fixture() { # <coordinator node> <worker node>
  /bin/rm -rf "$p2"
  local h v t
  for h in coord worker; do
    mkdir -p "$p2/$h/bin"
    for t in git gh jq python3 shellcheck bun orca claude agent agy grok hostname; do cp "$hy/$t" "$p2/$h/bin/$t"; done
    printf '#!/usr/bin/env bash\nawk '\''$1 == "nodejs" { print "v" $2 }'\'' "$HOME/.tool-versions"\n' > "$p2/$h/bin/node"
    v=$1; [ "$h" = coord ] || v=$2
    printf 'nodejs %s\n' "$v" > "$p2/$h/.tool-versions"; printf '  %s\n' "$v" > "$p2/$h/installed"
    printf '#!/usr/bin/env bash\nf=%q\ncase "${1:-}" in list) cat "$f" ;; install) [ ! -e "$f.fail" ] || exit 1; [ -e "$f.noop" ] || echo "  $3" >> "$f" ;; esac\nexit 0\n' \
      "$p2/$h/installed" > "$p2/$h/bin/asdf"
    chmod +x "$p2/$h/bin/node" "$p2/$h/bin/asdf"
  done
  printf '#!/usr/bin/env bash\nprintf "nodejs 24.22.0\\n" > "$HOME/.tool-versions"\n' > "$fake_dotfiles/script/bootstrap-asdf-tools.sh"
  printf '#!/usr/bin/env bash\nexport HOME=%q PATH=%q\nFLEET_TOOLCHAIN_PATH=$PATH FLEET_ORCA_APP_BIN=%q /bin/bash -c "${*: -1}"\n' \
    "$p2/worker" "$p2/worker/bin:/usr/bin:/bin" "$p2/worker/bin" > "$p2/ssh"
  chmod +x "$p2/ssh"
}
pin_of() { awk '$1 == "nodejs" { print $2 }' "$p2/$1/.tool-versions"; }
pin_run() { # --apply
  env -u ASDF_DIR HOME="$p2/coord" PATH="$p2/coord/bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$p2/coord/bin:/usr/bin:/bin" \
    FLEET_ORCA_APP_BIN="$p2/coord/bin" DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" \
    FLEET_TOOLCHAIN_RUN="$p2/ssh" FLEET_TOOLCHAIN_VERSIONS='' "$fake_dotfiles/script/fleet-toolchain-check.sh" "$@" 2>&1
}
cp "$fake_dotfiles/script/bootstrap-asdf-tools.sh" "$tmp/bootstrap.log-only"
pin_fixture 24.22.0 24.22.0
pin_run --apply >/dev/null
out=$(pin_run --apply); rc=$?
check "2473 T2 the coordinator's node pin sticks across two applies" \
  "$(is_clean "$out" "$rc" && [ "$(pin_of coord)" = 24.22.1 ]; echo $?)"
pin_fixture 24.22.0 24.22.0
out=$(pin_run --apply); rc=$?
check "2473 T3 a peer follows the node the coordinator ended on, in the same run" \
  "$(is_clean "$out" "$rc" && [ "$(pin_of worker)" = 24.22.1 ] && grep -q 'worker-a apply: node 24.22.1 installed' <<<"$out"; echo $?)"
pin_run --apply >/dev/null
check "2473 T3 the peer's pin sticks across a second apply" "$([ "$(pin_of worker)" = 24.22.1 ]; echo $?)"
pin_fixture 24.22.1 24.22.2
out=$(pin_run --apply); rc=$?
check "2473 a peer above the coordinator is never moved down and is left for the owner" \
  "$(left_has "$out" "$rc" 'worker-a node 24.22.2 above coord-a 24.22.1' && [ "$(pin_of worker)" = 24.22.2 ]; echo $?)"

pin_fixture 24.22.0 24.22.0
: > "$p2/coord/.tool-versions"; : > "$p2/coord/installed" # the coordinator has no node to read
out=$(pin_run --apply); rc=$?
check "2473 a coordinator with no node gets the latest one, and its peer follows" \
  "$(is_clean "$out" "$rc" && [ "$(pin_of coord)" = 24.22.1 ] && [ "$(pin_of worker)" = 24.22.1 ]; echo $?)"

not_set() { # <name> <marker file, or sed>
  pin_fixture 24.22.0 24.22.0
  cp "$tmp/bootstrap.log-only" "$fake_dotfiles/script/bootstrap-asdf-tools.sh" # leaves the pin, so only the node block can move it
  printf 'nodejs 24.21.0\n' > "$p2/coord/.tool-versions"; printf '  24.21.0\n' > "$p2/coord/installed"
  if [ "$2" = sed ]; then
    printf '#!/usr/bin/env bash\ncase "$*" in *.tool-versions) exit 1 ;; esac\nexec /usr/bin/sed "$@"\n' > "$p2/coord/bin/sed"; chmod +x "$p2/coord/bin/sed"
  else : > "$p2/coord/installed.$2"; fi
  out=$(pin_run --apply); rc=$?
  check "2473 $1: exits 1, names the node, keeps the old line, reports no install" \
    "$(left_has "$out" "$rc" 'coord-a apply: node 24.22.1 not set' && [ "$(pin_of coord)" = 24.21.0 ] && ! grep -q 'coord-a apply: node 24.22.1 installed' <<<"$out"; echo $?)"
}
not_set 'T4 row 10: an asdf install that adds nothing' noop
not_set 'T5 row 10: a failing pin write' sed
not_set 'T6 row 10: a failing asdf install' fail

pin_fixture 24.22.0 24.22.0
for h in coord worker; do # asdf is only a function, defined by a sourced asdf.sh
  mkdir -p "$p2/$h/.asdf"
  { echo 'asdf() {'; sed 1d "$p2/$h/bin/asdf" | sed 's/exit 1/return 1/; s/^exit 0$/return 0/'; echo '}'; } > "$p2/$h/.asdf/asdf.sh"
  /bin/rm "$p2/$h/bin/asdf"
done
out=$(pin_run --apply); rc=$?
check "2473 T7 asdf as a shell function still sets the node" \
  "$(is_clean "$out" "$rc" && [ "$(pin_of coord)" = 24.22.1 ] && [ "$(pin_of worker)" = 24.22.1 ]; echo $?)"
pin_fixture 24.22.0 24.22.0
/bin/rm "$p2/coord/bin/asdf" "$p2/worker/bin/asdf"
out=$(pin_run --apply); rc=$?
check "2473 T8 row 10: no asdf at all is named" "$(left_has "$out" "$rc" 'coord-a apply: node 24.22.1 not set: asdf not found'; echo $?)"
cp "$tmp/bootstrap.log-only" "$fake_dotfiles/script/bootstrap-asdf-tools.sh"

echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
