#!/usr/bin/env bash
# Orca daemon hygiene in fleet-toolchain-check.sh, lib/orca-daemon.sh and lib/toolchain-probe.sh (#2430).
# Split from fleet-toolchain-check.test.sh so the parts run on different CI shards (#2900).
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/fleet-toolchain-fixture.sh disable=SC1091
. "$here/tests/lib/fleet-toolchain-fixture.sh"

fleet_apply_host
fleet_orca_stub_home

# 2430: Orca daemon hygiene. Each case builds a fixture host under $FX; ps, launchctl and kill are stubs
# that read and change files there, so a delete, bootout or signal shows in the next reading.
export FX="$tmp/fx"
fleet_hygiene_tools
cat > "$hy/ps" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *pid=,ppid=,args=*)
    [ -e "$FX/ps-exit1" ] && exit 1
    case "$*" in *-ww*) cat "$FX/ps" ;; *) cut -c1-60 "$FX/ps" ;; esac ;;
  *ppid=*) echo 1 ;;
  *) echo bash ;;
esac
EOS
cat > "$hy/launchctl" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$FX/launchctl.log"
drop() { awk -v l="$1" '$3 != l' "$FX/lc" > "$FX/lc.new" && mv "$FX/lc.new" "$FX/lc"; }
case "$1" in
  list) [ -e "$FX/lc-exit1" ] && exit 1; cat "$FX/lc" ;;
  bootout) [ -e "$FX/bootout-fails" ] && exit 1; [ -e "$FX/bootout-noop" ] || drop "${2##*/}" ;;
  remove) [ -e "$FX/bootout-fails" ] && exit 1; [ -e "$FX/bootout-noop" ] || drop "$2" ;;
esac
exit 0
EOS
cat > "$hy/kill" <<'EOS'
#!/usr/bin/env bash
echo "kill $*" >> "$FX/events"
pid=${*: -1}
grep -qx "$pid" "$FX/survivors" 2>/dev/null || { awk -v p="$pid" '$1 != p' "$FX/ps" > "$FX/ps.new" && mv "$FX/ps.new" "$FX/ps"; }
[ ! -e "$FX/respawn" ] || { rm "$FX/respawn"; printf '  900     1 %s/daemon-host/macos/terminal-host-new/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents\n' "$FLEET_ORCA_SUPPORT_DIR" >> "$FX/ps"; }
[ ! -e "$FX/ps-dies-on-kill" ] || touch "$FX/ps-exit1"
exit 0
EOS
cat > "$hy/pkill" <<'EOS'
#!/usr/bin/env bash
echo pkill >> "$FX/events"
[ -e "$FX/app-survives" ] || { grep -v '/Orca.app/Contents/MacOS/' "$FX/ps" > "$FX/ps.new"; mv "$FX/ps.new" "$FX/ps"; }
exit 0
EOS
cat > "$hy/open" <<'EOS'
#!/usr/bin/env bash
echo "open $(cat "$FX/apps/Orca.app/Contents/version")" >> "$FX/events"
EOS
cat > "$hy/curl" <<'EOS'
#!/usr/bin/env bash
echo curl >> "$FX/events"
[ ! -e "$FX/busy-on-download" ] || echo "  300   202 vim notes.txt" >> "$FX/ps"
while [ $# -gt 0 ]; do [ "$1" = -o ] && { echo zip > "$2"; shift; }; shift; done
EOS
cat > "$hy/ditto" <<'EOS'
#!/usr/bin/env bash
mkdir -p "${*: -1}/Orca.app/Contents" && echo new > "${*: -1}/Orca.app/Contents/version"
EOS
cat > "$hy/uname" <<'EOS'
#!/usr/bin/env bash
case "${1:-}" in -m) echo arm64 ;; *) echo "${FLEET_PROBE_OS:-Darwin}" ;; esac
EOS
cat > "$hy/rm" <<'EOS'
#!/usr/bin/env bash
if [ -n "${RM_FAIL:-}" ]; then case "${*: -1}" in *"$RM_FAIL") exit 1 ;; esac; fi
exec /bin/rm "$@"
EOS
printf '#!/usr/bin/env bash\nexit 0\n' > "$hy/sleep"
chmod +x "$hy"/*

S="$FX/support"
D="$S/daemon-host/macos"
agents_cmd() { echo "$D/$1/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents --max-semi-space-size=4 $D/$1/entry.js --socket $S/daemon/daemon-v74.sock"; }
host_cmd() { echo "$D/$1/app.noindex/Orca Agents.app/Contents/Resources/daemon/bin/orca-terminal-host --listen $S/daemon/pty-host-v1.sock"; }
row() { printf '%5s %5s %s\n' "$1" "$2" "$3" >> "$FX/ps"; }
login_cmd='/usr/bin/login -flpq me /bin/bash --noprofile --norc -p -c export SHELL="$1"; shift; exec -l -- "$@" orca-tcc-login /bin/zsh /bin/zsh -l'
# A live v74 daemon pair with one idle terminal, plus a stale v73 job, v73 files and an old unused folder
mac_fixture() {
  /bin/rm -rf "$FX"; mkdir -p "$S/daemon" "$D/terminal-host-live" "$D/terminal-host-old" "$FX/apps/Orca.app/Contents"
  echo old > "$FX/apps/Orca.app/Contents/version"
  local f
  for f in daemon-v74.sock daemon-v74.pid daemon-v73.pid daemon-v73.sock pty-host-v1.sock pty-host-v1.pid; do : > "$S/daemon/$f"; done
  touch -t 202001010000 "$D/terminal-host-live" "$D/terminal-host-old"
  : > "$FX/ps"; : > "$FX/events"
  row 1 0 /sbin/launchd
  row 100 1 "$(agents_cmd terminal-host-live)"
  row 101 100 "$(host_cmd terminal-host-live)"
  row 201 101 "$login_cmd"
  row 202 201 "-/bin/zsh -l"
  printf '%s\n' 'PID Status Label' '100 0 com.stablyai.orca.terminal.abc.v74' '- 0 com.stablyai.orca.terminal.abc.v73' \
    '- 0 com.stablyai.orca.ShipIt' '- 0 application.com.stablyai.orca.1.2' > "$FX/lc"
}
linux_fixture() { # releases 0.0 (dead), 0.1 (previous) and 0.2 (active), Orca stopped
  /bin/rm -rf "$FX"; mkdir -p "$FX/remote/orcad-0.0" "$FX/remote/orcad-0.1" "$FX/remote/orcad-0.2"
  printf '{"active":"0.2","previous":"0.1"}\n' > "$FX/remote/orcad-active.json"
  : > "$FX/ps"; : > "$FX/events"
  row 1 0 /sbin/init
}
files() { (cd "$FX" && find support remote apps -print 2>/dev/null | sort); }

printf '%s\n' '{"hosts":[],"repos":[]}' > "$tmp/fleet-hy.json"
hy_run() { # <os> <coordinator orca version> [flags...]: run the check on the local fixture host
  local os=$1 ver=$2 versions=''; shift 2
  [ "$ver" = probe ] || versions="{\"coord-a\": {$base_tools, \"orca\": \"$ver\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}"
  PATH="$hy:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$hy:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$hy" FLEET_ORCA_APP="$FX/apps/Orca.app" \
    FLEET_PROBE_OS="$os" FLEET_ORCA_SUPPORT_DIR="$S" FLEET_ORCA_REMOTE_DIR="$FX/remote" \
    FLEET_PROBE_PS_CMD="${HY_PS:-$hy/ps}" FLEET_PROBE_LAUNCHCTL_CMD="${HY_LC:-$hy/launchctl}" FLEET_PROBE_KILL_CMD="$hy/kill" \
    DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-hy.json" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 \
    FLEET_TOOLCHAIN_VERSIONS="$versions" FLEET_TOOLCHAIN_VERSIONS_AFTER="${versions/1.4.250/1.4.253}" \
    "$fake_dotfiles/script/fleet-toolchain-check.sh" "$@" 2>&1
}
cp "$here/fleet-toolchain-check.sh" "$fake_dotfiles/script/"
cp "$here/lib/toolchain-probe.sh" "$fake_dotfiles/script/lib/"
entry() { # <report|prune|apply|orca_mac> [os]
  case "$1" in
    report) hy_run "${2:-Darwin}" probe ;;
    prune) hy_run "${2:-Darwin}" 1.4.253 --prune-orca-stale ;;
    apply) hy_run "${2:-Darwin}" 1.4.253 --apply ;;
    orca_mac) hy_run Darwin 1.4.250 --apply ;;
  esac
}

# Baseline: on a healthy fixture every entry point exits 0, so a non-zero exit below comes from the failure
for e in report prune apply orca_mac; do
  mac_fixture
  out=$(entry "$e"); rc=$?
  want=0; [ "$e" != orca_mac ] || want=1 # the upgrade stops the daemons, so its prune is skipped and left for the owner
  check "2430 baseline $e exits $want (rc=$rc)" "$([ "$rc" = "$want" ]; echo $?)"
done

fail_case() { # <name> <expected message> <entry...>: non-zero, the message, and every fixture file still there
  local name=$1 want=$2 before out rc e=$3 os=${4:-Darwin}
  before=$(files)
  out=$(entry "$e" "$os"); rc=$?
  check "$name $e: exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
  check "$name $e: names the failure" "$(grep -qF "$want" <<<"$out"; echo $?)"
  check "$name $e: deletes nothing" "$([ "$(files)" = "$before" ] && ! grep -q 'orca pruned' <<<"$out"; echo $?)"
  [ "$e" != orca_mac ] || check "$name $e: never upgrades" "$(! grep -q 'orca upgraded' <<<"$out" && grep -qx old "$FX/apps/Orca.app/Contents/version"; echo $?)"
}
for e in report prune apply orca_mac; do
  mac_fixture; HY_PS="$FX/no-ps" fail_case F1 'ps not found' "$e"
  mac_fixture; touch "$FX/ps-exit1"; fail_case F2 'ps failed' "$e"
  mac_fixture; : > "$FX/ps"; fail_case F3 'ps printed nothing' "$e"
  mac_fixture; echo '  999     7 /usr/sbin/sshd' > "$FX/ps"; fail_case F4 'no PID 1 row' "$e"
  mac_fixture; HY_LC="$FX/no-launchctl" fail_case F5 'launchctl not found' "$e"
  mac_fixture; touch "$FX/lc-exit1"; fail_case F6 'launchctl list failed' "$e"
done

mac_fixture; touch "$FX/bootout-fails"; fail_case F7 'could not remove launchd job com.stablyai.orca.terminal.abc.v73' prune
mac_fixture; touch "$FX/bootout-noop"; fail_case F8 'could not remove launchd job com.stablyai.orca.terminal.abc.v73' prune
no_stale_job() { grep -v 'v73' "$FX/lc" > "$FX/lc.new"; mv "$FX/lc.new" "$FX/lc"; } # the job is pruned first, so drop it here
mac_fixture; no_stale_job; RM_FAIL=daemon-v73.pid; export RM_FAIL
fail_case 'F9 file' 'could not remove daemon file daemon-v73.pid' prune
mac_fixture; no_stale_job; /bin/rm "$S/daemon/daemon-v73.pid" "$S/daemon/daemon-v73.sock"; RM_FAIL=terminal-host-old
fail_case 'F9 folder' 'could not remove folder terminal-host-old' prune
unset RM_FAIL
for e in report prune; do
  linux_fixture; /bin/rm "$FX/remote/orcad-active.json"; fail_case 'F10 missing' 'orcad-active.json is missing' "$e" Linux
  linux_fixture; echo '{broken' > "$FX/remote/orcad-active.json"; fail_case 'F10 broken' 'orcad-active.json is broken' "$e" Linux
done

# F11 to F14: the upgrade never replaces Orca.app while an Orca process is alive or unreadable
upgrade_fails() { # <name> <expected message>
  local out rc
  row 90 1 "$FX/apps/Orca.app/Contents/MacOS/Orca"
  out=$(entry orca_mac); rc=$?
  check "$1: exits non-zero" "$([ "$rc" != 0 ]; echo $?)"
  check "$1: names it" "$(grep -qF "orca upgrade 1.4.253 failed: $2" <<<"$out"; echo $?)"
  check "$1: keeps the old Orca.app" "$(grep -qx old "$FX/apps/Orca.app/Contents/version" && ! grep -q 'orca upgraded' <<<"$out"; echo $?)"
  check "$1: reopens the old Orca" "$(grep -qx 'open old' "$FX/events"; echo $?)"
  check "$1: runs no prune" "$([ -e "$S/daemon/daemon-v73.sock" ] && ! grep -qE 'orca (pruned|prune)' <<<"$out"; echo $?)"
}
mac_fixture; echo 100 > "$FX/survivors"; upgrade_fails 'F11 Orca Agents survives' 'Orca daemons still alive, PIDs: 100'
mac_fixture; echo 101 > "$FX/survivors"; upgrade_fails 'F11 pty host survives' 'Orca daemons still alive, PIDs: 101'
mac_fixture; touch "$FX/respawn"; upgrade_fails 'F12 new daemon PID' 'Orca daemons still alive, PIDs: 900'
mac_fixture; touch "$FX/ps-dies-on-kill"; upgrade_fails 'F13 reading fails after the wait' 'cannot read Orca daemons after stopping them: ps failed'
mac_fixture; touch "$FX/app-survives"; upgrade_fails 'F14 Orca.app survives' 'Orca is still running after 30 seconds, PIDs: 90'
check "F14: no daemon is signalled while Orca runs" "$(! grep -q '^kill' "$FX/events"; echo $?)"

mac_fixture; row 400 1 "/usr/bin/node --a-very-long-option-that-pushes-the-name-past-the-cut $D/terminal-host-old/x.js"
out=$(entry prune)
check "K1 a folder only a -ww reading shows in use is kept" "$([ -d "$D/terminal-host-old" ]; echo $?)"

linux_fixture; out=$(entry prune Linux); rc=$?
check "K2 stopped Linux keeps active and previous and deletes the older release" \
  "$([ "$rc" = 0 ] && [ -d "$FX/remote/orcad-0.2" ] && [ -d "$FX/remote/orcad-0.1" ] && [ ! -e "$FX/remote/orcad-0.0" ]; echo $?)"
linux_fixture; row 50 1 "/x/node $FX/remote/orcad-0.0/daemon-entry.js"; entry prune Linux >/dev/null
check "K2 a release a process runs from is kept" "$([ -d "$FX/remote/orcad-0.0" ]; echo $?)"

# 2473: a folder named orcad-* that is not a release (Orca's rollback snapshots) is never reported as unused or deleted,
# and prune says why it kept it; real unused releases are still pruned
linux_fixture; mkdir -p "$FX/remote/orcad-state-snapshots/pre-0.2"
out=$(entry report Linux)
check "2473 T15 report names the unused release and not the non-release folder" \
  "$(grep -q 'orca_unused_orcad orcad-0.0' <<<"$out" && ! grep -q 'orca_unused_orcad orcad-state-snapshots' <<<"$out"; echo $?)"
out=$(entry prune Linux); rc=$?
check "2473 T15 prune keeps the non-release folder, says why, and removes the unused release" \
  "$(is_clean "$out" "$rc" && [ -d "$FX/remote/orcad-state-snapshots/pre-0.2" ] && [ ! -e "$FX/remote/orcad-0.0" ] && grep -q 'orca kept folder orcad-state-snapshots, it is not an Orca release' <<<"$out"; echo $?)"

mac_fixture; grep -v 'Contents/MacOS/Orca Agents --' "$FX/ps" > "$FX/ps.new"; mv "$FX/ps.new" "$FX/ps"
before=$(files); out=$(entry prune); rc=$?
check "K3 no live Orca Agents: skip line, exit 1" \
  "$([ "$rc" = 1 ] && grep -q 'coord-a prune: orca prune skipped, no live Orca Agents daemon' <<<"$out"; echo $?)"
check "K3 no live Orca Agents: nothing deleted" "$([ "$(files)" = "$before" ] && ! grep -qE '^(bootout|remove)' "$FX/launchctl.log"; echo $?)"
check "2473 T13 row 16: a skipped prune is in the closing line" \
  "$(left_has "$out" "$rc" 'coord-a orca prune skipped, no live Orca Agents daemon'; echo $?)"
mac_fixture; touch "$FX/ps-exit1"; out=$(entry prune); rc=$?
check "2473 row 14: a failed Orca probe during prune is in the closing line" \
  "$(left_has "$out" "$rc" 'coord-a prune: orca prune: nothing deleted, orca_probe_error ps failed'; echo $?)"
mac_fixture; touch "$FX/bootout-fails"; out=$(entry prune); rc=$?
check "2473 row 15: an item prune cannot remove is in the closing line" \
  "$(left_has "$out" "$rc" 'coord-a prune: orca prune: could not remove launchd job'; echo $?)"

mac_fixture; mkdir "$D/terminal-host-fresh"; entry prune >/dev/null
check "K4 an unused folder changed in the last hour is kept, an older one deleted" \
  "$([ -d "$D/terminal-host-fresh" ] && [ ! -e "$D/terminal-host-old" ]; echo $?)"

mac_fixture; out=$(entry prune); rc=$?
check "K5 live v74 files and pty-host-v1 files stay" \
  "$([ -e "$S/daemon/daemon-v74.sock" ] && [ -e "$S/daemon/daemon-v74.pid" ] && [ -e "$S/daemon/pty-host-v1.sock" ] && [ -e "$S/daemon/pty-host-v1.pid" ] && [ -d "$D/terminal-host-live" ]; echo $?)"
check "K5 the live job and ShipIt are never touched" \
  "$(grep -q 'terminal.abc.v74' "$FX/lc" && grep -q ShipIt "$FX/lc" && grep -q application.com "$FX/lc" && ! grep -E '^(bootout|remove)' "$FX/launchctl.log" | grep -qE 'v74|ShipIt|application'; echo $?)"
check "K11 stale job, files and folder are pruned and printed" \
  "$([ "$rc" = 0 ] && grep -q 'orca pruned launchd job com.stablyai.orca.terminal.abc.v73' <<<"$out" && grep -q 'orca pruned daemon file daemon-v73.sock' <<<"$out" && grep -q 'orca pruned folder terminal-host-old' <<<"$out" && ! grep -q v73 "$FX/lc" && [ ! -e "$S/daemon/daemon-v73.sock" ] && [ ! -e "$D/terminal-host-old" ]; echo $?)"
out=$(entry prune); rc=$?
check "K11 a second run finds nothing and exits 0" "$([ "$rc" = 0 ] && [ "$out" = 'fleet-toolchain-check: clean' ]; echo $?)"

mac_fixture; row 500 1 "$(host_cmd terminal-host-other)"
out=$(entry report)
check "K6 a second, mismatched pty host is reported with its PID" \
  "$(grep -q 'coord-a orca_daemon_mismatch terminal-host-other terminal-host-live 500\. Quitting and reopening Orca does not clear it.*kill 500' <<<"$out"; echo $?)"
check "K6 the matched pty host is not reported" "$(! grep -q 'mismatch terminal-host-live' <<<"$out"; echo $?)"

mac_fixture; row 300 202 "vim notes.txt"; out=$(entry orca_mac); rc=$?
check "K7 a busy terminal skips the upgrade, listed as deferred, exit 0 (2586)" \
  "$([ "$rc" = 0 ] && [[ $(tail -1 <<<"$out") == *'deferred='*'coord-a orca upgrade skipped, live terminals: vim'* ]] && grep -q 'coord-a apply: orca upgrade skipped, live terminals: vim$' <<<"$out" && ! grep -q 'orca upgraded' <<<"$out"; echo $?)"
check "K7 a busy terminal downloads nothing" "$(! grep -qE '^(curl|pkill|kill)' "$FX/events"; echo $?)"
mac_fixture; row 300 101 "/bin/bash -c ./long-job.sh"; out=$(entry orca_mac)
check "K7 a shell running a script is busy" "$(grep -q 'live terminals: bash' <<<"$out"; echo $?)"

mac_fixture; row 90 1 "$FX/apps/Orca.app/Contents/MacOS/Orca"; out=$(entry orca_mac); rc=$?
check "K8 a bare login and shell still upgrades, and the skipped prune is left for the owner" \
  "$([ "$rc" = 1 ] && left_has "$out" "$rc" 'coord-a orca prune skipped' && grep -q 'coord-a apply: orca upgraded to 1.4.253' <<<"$out"; echo $?)"
check "K10 quit, stop both daemons, then replace and reopen" \
  "$([ "$(tr '\n' ';' < "$FX/events")" = 'curl;pkill;kill -TERM 100;kill -TERM 101;open new;' ]; echo $?)"

mac_fixture; touch "$FX/busy-on-download"; out=$(entry orca_mac); rc=$?
check "K9 work that starts during the download fails the upgrade" \
  "$([ "$rc" != 0 ] && grep -q 'orca upgrade 1.4.253 failed: live terminals: vim' <<<"$out" && ! grep -q 'orca upgraded' <<<"$out"; echo $?)"
check "K9 Orca is never quit" "$(! grep -qE '^(pkill|kill)' "$FX/events" && grep -qx old "$FX/apps/Orca.app/Contents/version"; echo $?)"

mac_fixture; row 500 1 "$(host_cmd terminal-host-other)"
cat > "$tmp/hy-ssh" <<EOS
#!/usr/bin/env bash
PATH="$hy:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$hy:/usr/bin:/bin" /bin/bash -c "\${*: -1}"
EOS
chmod +x "$tmp/hy-ssh"
hy_env() { env PATH="$hy:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$hy:/usr/bin:/bin" FLEET_PROBE_OS=Darwin FLEET_ORCA_SUPPORT_DIR="$S" \
  FLEET_PROBE_PS_CMD="$hy/ps" FLEET_PROBE_LAUNCHCTL_CMD="$hy/launchctl" "$@"; }
in_place=$(hy_env bash "$fake_dotfiles/script/lib/toolchain-probe.sh" 2>/dev/null | grep '^orca_')
over_ssh=$(hy_env "$tmp/hy-ssh" peer "$(cat "$here/lib/app-path.sh" "$here/lib/orca-daemon.sh" "$here/lib/toolchain-probe.sh")" 2>/dev/null | grep '^orca_')
check "K13 the probe prints the same hygiene lines in place and over ssh" \
  "$([ -n "$in_place" ] && [ "$in_place" = "$over_ssh" ]; echo $?)"
# A Mac peer's login shell is zsh, which reads the libs before the probe switches to sh emulation
if command -v zsh >/dev/null 2>&1; then
  under_zsh=$(hy_env "$(command -v zsh)" -f -c "$(cat "$here/lib/app-path.sh" "$here/lib/orca-daemon.sh" "$here/lib/toolchain-probe.sh")" 2>/dev/null | grep '^orca_')
  check "K13 the ssh payload prints the same lines under zsh" "$([ "$under_zsh" = "$in_place" ]; echo $?)"
fi

for k in orca_daemon_mismatch orca_stale_launchd orca_stale_daemon_file orca_unused_terminal_host; do
  check "K13 the lines include $k" "$(grep -q "^$k " <<<"$in_place"; echo $?)"
done
printf '%s\n' '{"hosts":["worker-a"],"repos":[]}' > "$tmp/fleet-hy-peer.json"
peer_report=$(hy_env FLEET_PULL_CONFIG="$tmp/fleet-hy-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/hy-ssh" FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools}}" \
  DOTFILES_DIR="$fake_dotfiles" "$fake_dotfiles/script/fleet-toolchain-check.sh" 2>&1)
check "K13 the check prints a peer's hygiene lines" "$(grep -q 'worker-a orca_stale_launchd com.stablyai.orca.terminal.abc.v73' <<<"$peer_report"; echo $?)"
linux_fixture
out=$(entry report Linux)
check "2430 Linux report names the unused release" "$(grep -q 'coord-a orca_unused_orcad orcad-0.0' <<<"$out"; echo $?)"

# The lib must also work under set -euo pipefail, and under zsh as a peer's login shell runs it
mac_fixture
want='orca_stale_launchd com.stablyai.orca.terminal.abc.v73
orca_stale_daemon_file daemon-v73.pid
orca_stale_daemon_file daemon-v73.sock
orca_unused_terminal_host terminal-host-old'
got=$(hy_env bash -euo pipefail -c '. "$1"; orca_report' _ "$here/lib/orca-daemon.sh")
check "2430 report under set -euo pipefail" "$([ "$got" = "$want" ]; echo $?)"
if command -v zsh >/dev/null 2>&1; then
  got=$(hy_env "$(command -v zsh)" -f -c 'emulate -L sh; . "$1"; orca_report; orca_busy_commands; orca_prune' _ "$here/lib/orca-daemon.sh")
  check "2430 report and prune under zsh" "$(grep -q 'orca_unused_terminal_host terminal-host-old' <<<"$got" && grep -q 'pruned folder terminal-host-old' <<<"$got" && [ -d "$D/terminal-host-live" ]; echo $?)"
fi
echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
