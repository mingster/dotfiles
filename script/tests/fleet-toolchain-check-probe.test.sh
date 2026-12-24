#!/usr/bin/env bash
# fleet-toolchain-check.sh readings: latest Node, the version floor, E2E_SHARD, Playwright browsers, the real probe,
# install drift, Intel brew bottles and the idle .next prune.
# Split from fleet-toolchain-check.test.sh so the parts run on different CI shards (#2900).
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/fleet-toolchain-fixture.sh disable=SC1091
. "$here/tests/lib/fleet-toolchain-fixture.sh"

fleet_apply_host
fleet_peer_host
rm "$fake_bin/uname" # the real uname from here on

# Latest Node is the newest LTS on the pinned major, never a newer LTS major.
pin_home="$tmp/pin-home"; mkdir -p "$pin_home"
printf 'nodejs 24.0.0\n' > "$pin_home/.tool-versions"
printf '%s\n' '[{"version":"v26.13.0","lts":"Wolf"},{"version":"v25.9.0","lts":false},{"version":"v24.22.2","lts":"Krypton"},{"version":"v24.22.1","lts":"Krypton"}]' > "$tmp/node-index.json"
node_vers() { # <coord node> <worker node>
  printf '{"coord-a": {%s, "orca": "1.4.253", "bun": "1.4.4", "node": "%s"}, "worker-a": {%s, "orca": "1.4.253", "bun": "1.4.4", "node": "%s"}}' \
    "$base_tools" "$1" "$base_tools" "$2"
}
node_out=$(FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 FLEET_TOOLCHAIN_LATEST_NODE='' FLEET_TOOLCHAIN_NODE_INDEX="$tmp/node-index.json" \
  FLEET_TOOLCHAIN_VERSIONS="$(node_vers 24.22.1 24.22.1)" DOTFILES_DIR="$pin_home" "$here/fleet-toolchain-check.sh" 2>&1)
check "latest node stays on the pinned major" \
  "$(echo "$node_out" | grep -q 'coord-a node 24.22.1 is below latest 24.22.2'; echo $?)"
check "a newer LTS major does not flag the pinned major" \
  "$(echo "$node_out" | grep -q '26.13.0' && echo 1 || echo 0)"

fleet_orca_stub_home
local_ver=$(orca_version_local | sed -E 's/.*([0-9]+\.[0-9]+\.[0-9]+).*/\1/')
check "677 orca prefers app CLI over stale ~/.orca/cli/bin" "$([ "$local_ver" = 1.4.253 ] && echo 0 || echo 1)"

# 842: run on the coordinator, the check writes its tool versions to the state dir as the fleet floor
me_host=$(hostname -s)
mkdir -p "$tmp/floor-state"
printf 'coordinator %s\n' "$me_host" >"$tmp/floor-state/coordinator.conf"
printf '{"hosts":["%s","worker-a"],"repos":[]}\n' "$me_host" >"$tmp/floor-fleet.json"
floor_versions="{
  \"$me_host\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.251\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
}"
AGENT_STATE_DIR="$tmp/floor-state" FLEET_PULL_CONFIG="$tmp/floor-fleet.json" FLEET_TOOLCHAIN_VERSIONS="$floor_versions" \
  "$here/fleet-toolchain-check.sh" >/dev/null 2>&1
check "842 coordinator writes fleet-floor.json with its own versions" \
  "$(jq -e --arg h "$me_host" '.host == $h and .tools.claude == "2.1.319" and .tools.orca == "1.4.253" and (.tools | has("git"))' \
    "$tmp/floor-state/fleet-floor.json" >/dev/null 2>&1; echo $?)"
mkdir -p "$tmp/peer-state"
printf 'coordinator worker-a\n' >"$tmp/peer-state/coordinator.conf"
AGENT_STATE_DIR="$tmp/peer-state" FLEET_PULL_CONFIG="$tmp/floor-fleet.json" FLEET_TOOLCHAIN_VERSIONS="$floor_versions" \
  "$here/fleet-toolchain-check.sh" >/dev/null 2>&1
check "842 a peer run leaves the state dir without a floor file" \
  "$([ ! -e "$tmp/peer-state/fleet-floor.json" ] && echo 0 || echo 1)"

# 1075: a host whose runtime.conf lacks E2E_SHARD fails the check and is named; a host with it or with no runtime.conf passes
shard_out=$(FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"e2e_shard\": \"ok\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"e2e_shard\": \"missing\"}
}" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" 2>&1); shard_rc=$?
check "1075 missing E2E_SHARD names the host" "$(echo "$shard_out" | grep -q 'worker-a runtime.conf has no E2E_SHARD'; echo $?)"
check "1075 missing E2E_SHARD fails the check" "$([ "$shard_rc" != 0 ] && echo 0 || echo 1)"
check "1075 host with E2E_SHARD is not named" "$(echo "$shard_out" | grep -q 'coord-a runtime.conf' && echo 1 || echo 0)"
FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}
}" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" >/dev/null 2>&1
check "1075 hosts with no runtime.conf pass" "$?"

# 2431: host_caps 0 (a DB only host) does not fail a missing E2E_SHARD. Any other cap still does.
printf '%s\n' '{"host_caps":{"Worker-A":0,"coord-a":2}}' >"$tmp/state/fleet-config.json"
cap_out=$(FLEET_TOOLCHAIN_VERSIONS="{
  \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"e2e_shard\": \"missing\"},
  \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"e2e_shard\": \"missing\"}
}" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" 2>&1); cap_rc=$?
rm -f "$tmp/state/fleet-config.json"
check "2431 host_caps 0 does not name a missing E2E_SHARD" "$(echo "$cap_out" | grep -q 'worker-a runtime.conf has no E2E_SHARD' && echo 1 || echo 0)"
check "2431 a non zero host_caps still fails a missing E2E_SHARD" \
  "$([ "$cap_rc" != 0 ] && echo "$cap_out" | grep -q 'coord-a runtime.conf has no E2E_SHARD'; echo $?)"

# 2866: a head checks host without the browser its project pins fails the check, unless browser_hosts leaves it out
browser_run() { # <worker-a browser lines, JSON> [fleet-config JSON]
  [ -z "${2:-}" ] || printf '%s\n' "$2" >"$tmp/state/fleet-config.json"
  br_out=$(FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"browser_lines\": [\"playwright_browser ok chromium-1260 /w/app/_checks/web\"]},
    \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"browser_lines\": $1}
  }" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" 2>&1); br_rc=$?
  rm -f "$tmp/state/fleet-config.json"
}
br_missing='["playwright_browser ok chromium-1260 /w/one/_checks", "playwright_browser missing chromium-1260 /w/two/_checks/web"]'
browser_run "$br_missing"
check "2866 a missing browser names host, revision, folder and fix" \
  "$(grep -qF 'worker-a has no Playwright chromium-1260 for /w/two/_checks/web; on that host run: cd /w/two/_checks/web && bunx playwright install chromium' <<<"$br_out"; echo $?)"
check "2866 a missing browser fails the check" "$([ "$br_rc" = 1 ]; echo $?)"
check "2866 an installed browser is quiet" "$([ "$(grep -c Playwright <<<"$br_out")" = 1 ]; echo $?)"
browser_run '["playwright_browser unreadable - /w/two/_checks/web"]'
check "2866 an unreadable browser fails the check" "$([ "$br_rc" = 1 ] && grep -q 'worker-a Playwright browser unreadable for /w/two/_checks/web' <<<"$br_out"; echo $?)"
browser_run "$br_missing" '{"browser_hosts":["coord-a"]}'
check "2866 a host left out of browser_hosts does not fail" "$([ "$br_rc" = 0 ] && ! grep -q 'worker-a has no Playwright' <<<"$br_out"; echo $?)"
browser_run "$br_missing" '{"browser_hosts":["Worker-A"]}'
check "2866 a host listed in browser_hosts fails" "$([ "$br_rc" = 1 ]; echo $?)"

# 2866: the real probe, over the ssh path, on checkouts with and without the browser
br_ws="$tmp/br-ws"; br_bin="$tmp/br-bin"
mkdir -p "$br_bin" "$br_ws/no-playwright/_checks/web"
for d in has/_checks/web lacks/_checks broken/_checks not-checks/other; do
  mkdir -p "$br_ws/$d/node_modules/playwright"; echo '{}' >"$br_ws/$d/node_modules/playwright/package.json"
done
cat >"$br_bin/bun" <<'EOS'
#!/bin/sh
[ "$1" = -e ] || { echo 1.4.4; exit 0; }
# A head checks step runs without this variable, so the probe must too
[ -z "${PLAYWRIGHT_BROWSERS_PATH:-}" ] || { echo "ok chromium-999"; exit 0; }
case "$PWD" in */has/*) echo "ok chromium-1260" ;; */lacks/*) echo "missing chromium-1260" ;; *) exit 1 ;; esac
EOS
printf '#!/usr/bin/env bash\nshift 5\nbash -c "$1"\n' >"$tmp/br-ssh"
chmod +x "$br_bin/bun" "$tmp/br-ssh"
br_real() { # <ssh stub>
  PLAYWRIGHT_BROWSERS_PATH=/elsewhere FLEET_DRIFT_WORKSPACES="$br_ws" FLEET_TOOLCHAIN_PATH="$br_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_RUN="$1" \
    FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
    "$here/fleet-toolchain-check.sh" 2>&1 | grep -E "Playwright|unreachable"
}
br_want="fleet-toolchain-check: worker-a Playwright browser unreadable for $br_ws/broken/_checks
fleet-toolchain-check: worker-a has no Playwright chromium-1260 for $br_ws/lacks/_checks; on that host run: cd $br_ws/lacks/_checks && bunx playwright install chromium"
check "2866 the probe reads each head checks checkout with Playwright" "$([ "$(br_real "$tmp/br-ssh")" = "$br_want" ]; echo $?)"
if command -v zsh >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nshift 5\n%s -f -c "$1"\n' "$(command -v zsh)" >"$tmp/br-zsh"; chmod +x "$tmp/br-zsh"
  check "2866 the probe reads the same under zsh" "$([ "$(br_real "$tmp/br-zsh")" = "$br_want" ]; echo $?)"
  rm -rf "$br_ws"; mkdir -p "$br_ws"
  check "2866 a host with no head checks checkout is quiet under zsh" "$([ -z "$(br_real "$tmp/br-zsh")" ]; echo $?)"
fi

# 1075: the real probe reports the shard line without printing any value
rt_home="$tmp/rt"; mkdir -p "$rt_home"
printf 'SECRET_KEY=hunter2\nE2E_SHARD=s2\n' >"$rt_home/runtime.conf"
probe_ok=$(FLEET_REGRESSION_HOME="$rt_home" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
printf 'SECRET_KEY=hunter2\n' >"$rt_home/runtime.conf"
probe_miss=$(FLEET_REGRESSION_HOME="$rt_home" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
probe_none=$(FLEET_REGRESSION_HOME="$tmp/none" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "1075 probe prints e2e_shard ok" "$(echo "$probe_ok" | grep -qx 'e2e_shard ok'; echo $?)"
check "1075 probe prints e2e_shard missing" "$(echo "$probe_miss" | grep -qx 'e2e_shard missing'; echo $?)"
check "1075 probe prints nothing without runtime.conf" "$(echo "$probe_none" | grep -q e2e_shard && echo 1 || echo 0)"
check "1075 probe never prints values" "$(echo "$probe_ok$probe_miss" | grep -q hunter2 && echo 1 || echo 0)"

# 1142: --apply installs the coordinator's node on a peer below it, even when the peer's dotfiles pin is stale
: > "$apply_log"
node_bin=$peer_bin; node_home="$tmp/node-home"; mkdir -p "$node_home"
printf '#!/usr/bin/env bash\necho "asdf $*" >> %q\nif [ "${1:-}" = list ]; then echo "  24.22.2"; cat %q 2>/dev/null; elif [ "${1:-}" = install ]; then echo "  $3" >> %q; fi\nexit 0\n' \
  "$apply_log" "$node_home/installed" "$node_home/installed" > "$node_bin/asdf"
chmod +x "$node_bin/asdf"
printf 'python 3.15.2\nnodejs 24.22.2\n' > "$node_home/.tool-versions"
node_peer_apply() { # <worker node> <coordinator node> -> runs --apply against fake-dotfiles; asdf calls land in $apply_log
  HOME="$node_home" PATH="$fake_bin:/usr/bin:/bin" FLEET_TOOLCHAIN_PATH="$node_bin:$fake_bin:/usr/bin:/bin" FLEET_ORCA_APP_BIN="$fake_bin" \
    DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/peer-ssh" \
    FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"$2\"},
      \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"$1\"}}" \
    "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply >/dev/null 2>&1
}
node_peer_apply 24.22.2 24.22.3
check "1142 peer below the coordinator installs the coordinator's node" \
  "$(grep -q '^asdf install nodejs 24.22.3' "$apply_log"; echo $?)"
check "1142 peer below the coordinator gets its ~/.tool-versions node moved" \
  "$(grep -qx 'nodejs 24.22.3' "$node_home/.tool-versions"; echo $?)"
check "1142 other ~/.tool-versions lines are kept" "$(grep -qx 'python 3.15.2' "$node_home/.tool-versions"; echo $?)"
: > "$apply_log"; printf 'nodejs 24.22.3\n' > "$node_home/.tool-versions"
node_peer_apply 24.22.3 24.22.3
check "1142 peer level with the coordinator installs no node" \
  "$(grep -q '^asdf install' "$apply_log" && echo 1 || echo 0)"
check "1142 peer level with the coordinator keeps its node line" "$(grep -qx 'nodejs 24.22.3' "$node_home/.tool-versions"; echo $?)"

# 1142: the probe reads node from $HOME, so a repo checkout pinning a node the host lacks cannot make it unreadable
probe_bin="$tmp/probe-bin"; mkdir -p "$probe_bin" "$tmp/probe-cwd"
printf '#!/usr/bin/env bash\n[ -f .tool-versions ] && { echo "No version is set for command node" >&2; exit 1; }\necho v24.22.3\n' > "$probe_bin/node"
chmod +x "$probe_bin/node"
printf 'nodejs 24.99.9\n' > "$tmp/probe-cwd/.tool-versions"
probe_node=$(cd "$tmp/probe-cwd" && FLEET_TOOLCHAIN_PATH="$probe_bin:/usr/bin:/bin" HOME="$tmp/orca-home" bash "$here/lib/toolchain-probe.sh" 2>/dev/null | grep '^node ')
check "1142 probe reports node from a directory pinning a missing version" "$([ "$probe_node" = 'node ok 24.22.3' ]; echo $?)"


# 2221: install drift report and alerts. Stub drift lines stand in for a host's probe output.
gh_bin="$tmp/gh-bin"; gh_log="$tmp/gh.log"; mkdir -p "$gh_bin"
cat > "$gh_bin/gh" <<EOG
#!/usr/bin/env bash
echo "gh \$*" >> "$gh_log"
case "\$1 \$2" in
  "issue list") echo "\${GH_OPEN_JSON:-[]}" ;;
  "repo view") echo "\${GH_PRIVATE:-true}" ;;
esac
EOG
chmod +x "$gh_bin/gh"
drift_run() { # <worker-a drift lines as a json array>: prints the report, logs gh calls
  : > "$gh_log"
  PATH="$gh_bin:$PATH" FLEET_ISSUE_REPO="${DRIFT_REPO-owner/private}" FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
    \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"drift\": $1}}" \
    FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" --drift 2>&1
}
creates() { grep -c '^gh issue create' "$gh_log"; }
g_out=$(drift_run '["drift_nm_kb 47185920", "drift_store_kb 1048576", "drift_store_unused 2", "drift_free_kb 209715200"]')
check "G1 45 GB of node_modules opens one issue in the private repo" \
  "$([ "$(creates)" = 1 ] && grep -q '^gh issue create --repo owner/private --title toolchain: node_modules over 40 GB on worker-a' "$gh_log"; echo $?)"
check "report line names node_modules, store, unused entries and free disk" \
  "$(echo "$g_out" | grep -q 'worker-a node_modules 45.0G (store 1.0G, 2 entries no worktree uses), free disk 200.0G'; echo $?)"
g_out=$(drift_run '["drift_nm_kb 1048576", "drift_free_kb 50331648"]')
check "G2 48 GB free opens one issue" \
  "$([ "$(creates)" = 1 ] && grep -q 'title toolchain: free disk under 50 GB on worker-a' "$gh_log"; echo $?)"
drift_run '["drift_nm_kb 47185920", "drift_free_kb 50331648"]' >/dev/null
check "G1+G2 two conditions open two issues" "$([ "$(creates)" = 2 ]; echo $?)"
drift_run '["drift_nm_kb 41943040", "drift_free_kb 209715200"]' >/dev/null
check "exactly 40 GB opens no issue" "$([ "$(creates)" = 0 ]; echo $?)"
GH_OPEN_JSON='[{"title":"toolchain: node_modules over 40 GB on worker-a"}]' drift_run '["drift_nm_kb 47185920", "drift_free_kb 209715200"]' >/dev/null
check "G3 the same condition with an open issue opens none" "$([ "$(creates)" = 0 ]; echo $?)"
g_out=$(DRIFT_REPO='' drift_run '["drift_nm_kb 47185920", "drift_free_kb 209715200"]')
check "G4 issue repo unset: no issue, one log line" \
  "$([ "$(creates)" = 0 ] && [ "$(echo "$g_out" | grep -c 'no issue repo is set')" = 1 ]; echo $?)"
g_out=$(GH_PRIVATE=false drift_run '["drift_nm_kb 47185920", "drift_free_kb 209715200"]')
check "G4 issue repo not private: no issue, one log line" \
  "$([ "$(creates)" = 0 ] && [ "$(echo "$g_out" | grep -c 'is not private')" = 1 ]; echo $?)"
g_out=$(drift_run '["drift_node_extra 18.0.0", "drift_node_extra 20.1.0", "drift_node_path /opt/homebrew/bin/node", "drift_brew_bun", "drift_nm_kb 1048576", "drift_free_kb 209715200"]')
check "G5 report lists extra node versions" "$(echo "$g_out" | grep -q 'worker-a node versions outside the keep set: 18.0.0 20.1.0'; echo $?)"
check "G5 report lists a non asdf node first on PATH" "$(echo "$g_out" | grep -q 'worker-a first node on PATH is not from asdf: /opt/homebrew/bin/node'; echo $?)"
check "G5 report lists a brew bun" "$(echo "$g_out" | grep -q 'worker-a bun is installed by brew'; echo $?)"
g_out=$(drift_run '[]')
check "a host with no drift lines adds no report lines" "$(echo "$g_out" | grep -q 'node_modules' && echo 1 || echo 0)"

# 2221: the real probe on a fixture host: detection, one count for a clone, link and entry, and nothing removed
gx="$tmp/gx"; mkdir -p "$gx/home" "$gx/dot/script" "$gx/sys" "$gx/asdfbin" "$gx/ws/proj/wt1/web" "$gx/ws/proj/wt2/web" "$gx/ws/proj/wt3/web" "$gx/ws/proj/wt4/web" "$gx/store/proj-web/keyA" "$gx/store/proj-web/keyB" "$gx/store/proj-web/keyC"
cp "$here/prune-node-versions.sh" "$gx/dot/script/"
printf 'nodejs 22.5.0\n' > "$gx/dot/.tool-versions"
cat > "$gx/asdfbin/asdf" <<'EOA'
#!/usr/bin/env bash
[ "$1 $2" = "list nodejs" ] && printf '  18.0.0\n  20.1.0\n *22.5.0\n'
exit 0
EOA
printf '#!/usr/bin/env bash\n[ "$1 $2 $3" = "list --formula bun" ] && exit 0\nexit 1\n' > "$gx/asdfbin/brew"
printf '#!/usr/bin/env bash\necho v22.5.0\n' > "$gx/sys/node"
chmod +x "$gx/asdfbin"/* "$gx/sys/node"
dd if=/dev/zero of="$gx/store/proj-web/keyA/blob" bs=1024 count=1024 2>/dev/null; mkdir -p "$gx/store/proj-web/keyA/node_modules"
mv "$gx/store/proj-web/keyA/blob" "$gx/store/proj-web/keyA/node_modules/blob"
mkdir -p "$gx/store/proj-web/keyB/node_modules" "$gx/store/proj-web/keyC/node_modules"
ln -s "$gx/store/proj-web/keyA/node_modules" "$gx/ws/proj/wt1/web/node_modules"
mkdir -p "$gx/ws/proj/wt2/web/node_modules"; printf 'proj-web/keyA' > "$gx/ws/proj/wt2/web/node_modules/.node-modules-store-key"
dd if=/dev/zero of="$gx/ws/proj/wt2/web/node_modules/blob" bs=1024 count=1024 2>/dev/null
mkdir -p "$gx/ws/proj/wt3/web/node_modules"; dd if=/dev/zero of="$gx/ws/proj/wt3/web/node_modules/blob" bs=1024 count=2048 2>/dev/null
mkdir -p "$gx/ws/proj/wt4/web/node_modules"; printf 'proj-web/keyB' > "$gx/ws/proj/wt4/web/node_modules/.node-modules-store-key"
# Not $gx/home: the version tools the probe runs (gh writes ~/.local/state/gh/device-id) keep their own state there on a host that has them, such as the Linux runner. The drift scan reads the workspaces, the store and the asdf folder, so those are what it must leave untouched.
snap() { (cd "$gx" && find . -path ./home -prune -o -print | sort && find . -path ./home -prune -o -type f -exec cksum {} + | sort) | cksum; }
before=$(snap)
probe_real=$(cd "$gx/home" && FLEET_DRIFT=1 HOME="$gx/home" DOTFILES_DIR="$gx/dot" ASDF_DATA_DIR="$gx/asdf" NODE_MODULES_STORE="$gx/store" \
  FLEET_DRIFT_WORKSPACES="$gx/ws" FLEET_TOOLCHAIN_PATH="$gx/asdfbin:/usr/bin:/bin" PATH="$gx/sys:/usr/bin:/bin" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "G5 probe lists the node version outside the keep set" \
  "$([ "$(echo "$probe_real" | grep '^drift_node_extra')" = 'drift_node_extra 18.0.0' ]; echo $?)"
check "G5 probe flags a non asdf node first on PATH" "$(echo "$probe_real" | grep -qx "drift_node_path $gx/sys/node"; echo $?)"
check "G5 probe flags a brew bun" "$(echo "$probe_real" | grep -qx drift_brew_bun; echo $?)"
check "G5 probe counts the one store entry no worktree uses" "$(echo "$probe_real" | grep -qx 'drift_store_unused 1'; echo $?)"
nm=$(echo "$probe_real" | awk '$1 == "drift_nm_kb" { print $2 }')
check "G6 a link, a clone and their store entry count once: entry 1 MB plus real folder 2 MB" \
  "$([ "${nm:-0}" -ge 3072 ] && [ "${nm:-0}" -lt 3300 ]; echo $?)"
check "G5 probe removes no file" "$([ "$(snap)" = "$before" ]; echo $?)"
probe_off=$(cd "$gx/home" && HOME="$gx/home" DOTFILES_DIR="$gx/dot" FLEET_TOOLCHAIN_PATH="$gx/asdfbin:/usr/bin:/bin" PATH="$gx/sys:/usr/bin:/bin" bash "$here/lib/toolchain-probe.sh" 2>/dev/null)
check "probe prints no drift lines unless FLEET_DRIFT=1 (session-sync stays fast)" "$(echo "$probe_off" | grep -q '^drift_' && echo 1 || echo 0)"

# elon-startup treats any output as a problem: the startup call (no --drift) prints nothing on a clean fleet, and --drift is what adds the size line.
drift_off=$(PATH="$gh_bin:$PATH" FLEET_TOOLCHAIN_VERSIONS="{
    \"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"},
    \"worker-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\", \"drift\": [\"drift_nm_kb 1048576\", \"drift_free_kb 209715200\"]}}" \
  FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 "$here/fleet-toolchain-check.sh" 2>&1)
check "startup call (no --drift) prints nothing on a clean fleet" "$([ -z "$drift_off" ]; echo $?)"
drift_on=$(drift_run '["drift_nm_kb 1048576", "drift_free_kb 209715200"]')
check "--drift adds the per host size line" "$(echo "$drift_on" | grep -q 'worker-a node_modules 1.0G'; echo $?)"

# The ssh payload starts with FLEET_DRIFT=1 only with --drift (the probe text itself mentions it in comments).
cat > "$tmp/capture-ssh" <<'EOC'
#!/usr/bin/env bash
printf '%s\n' "${*: -1}" > "$PAYLOAD_OUT"
exit 0
EOC
chmod +x "$tmp/capture-ssh"
payload_run() { # [--drift]: the command string the sender passes to ssh for worker-a
  rm -f "$tmp/payload.out"
  env -u FLEET_TOOLCHAIN_VERSIONS PAYLOAD_OUT="$tmp/payload.out" DOTFILES_DIR="$fake_dotfiles" FLEET_PULL_CONFIG="$tmp/fleet-peer.json" FLEET_TOOLCHAIN_RUN="$tmp/capture-ssh" FLEET_TOOLCHAIN_LATEST_ORCA=1.4.253 \
    "$here/fleet-toolchain-check.sh" "$@" >/dev/null 2>&1
  cat "$tmp/payload.out" 2>/dev/null
}
payload_off=$(payload_run); payload_on=$(payload_run --drift)
check "ssh payload without --drift is the probe and has no FLEET_DRIFT=1" \
  "$([ -n "$payload_off" ] && ! echo "$payload_off" | head -1 | grep -qx FLEET_DRIFT=1; echo $?)"
check "ssh payload with --drift carries FLEET_DRIFT=1" "$(echo "$payload_on" | head -1 | grep -qx FLEET_DRIFT=1; echo $?)"


cp "$here/lib/toolchain-probe.sh" "$fake_dotfiles/script/lib/"
# Intel brew: only a bottle for this exact macOS (or "all") counts, for the formula and every dependency brew would
# install or upgrade. Anything else compiles from source, so it is skipped.
intel_bin="$tmp/intel-bin"; intel_log="$tmp/intel-brew.log"; mkdir -p "$intel_bin"
cat > "$intel_bin/uname" <<'EOS'
#!/usr/bin/env bash
case "${1:-}" in -m) echo x86_64 ;; *) echo Darwin ;; esac
EOS
printf '#!/usr/bin/env bash\necho "${FAKE_MACOS:-13.7.8}"\n' > "$intel_bin/sw_vers"
ln -s "$(PATH=/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin command -v jq)" "$intel_bin/jq"
# git: ventura bottle, deps current or bottled. gh: sonoma only (newer than the host). jq: ventura bottle, but its
# outdated dependency has none. shellcheck: "all".
cat > "$intel_bin/brew" <<EOS
#!/usr/bin/env bash
echo "brew \$*" >> "$intel_log"
f() { # <name> <bottle tag> <outdated> <installed count>
  inst='[]'; [ "\$4" = 0 ] || inst='[{}]'
  old=\$3
  [ -z "\${FAKE_CURRENT:-}" ] || { old=false; inst='[{}]'; }
  printf '{"name":"%s","outdated":%s,"installed":%s,"bottle":{"stable":{"files":{"%s":{}}}}}' "\$1" "\$old" "\$inst" "\$2"
}
case "\${1:-}" in
  deps) case "\$2" in git) printf 'okdep\ncurrentdep\n' ;; jq) echo sourcedep ;; esac ;;
  info)
    shift; sep=; printf '{"formulae":['
    for name in "\$@"; do
      case "\$name" in
        --*) continue ;;
        git|jq) row=\$(f "\$name" ventura true 1) ;;
        gh) row=\$(f gh sonoma true 1) ;;
        shellcheck) row=\$(f shellcheck all true 1) ;;
        okdep) row=\$(f okdep ventura false 0) ;;
        currentdep) row=\$(f currentdep sonoma false 1) ;;
        sourcedep) row=\$(f sourcedep sonoma true 1) ;;
      esac
      printf '%s%s' "\$sep" "\$row"; sep=,
    done
    printf ']}\n' ;;
  upgrade) echo "env dependents=\${HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK:-unset} auto=\${HOMEBREW_NO_AUTO_UPDATE:-unset} fallback_off=\${HOMEBREW_NO_BOTTLE_SOURCE_FALLBACK:-unset}" >> "$intel_log" ;;
esac
exit 0
EOS
chmod +x "$intel_bin/uname" "$intel_bin/sw_vers" "$intel_bin/brew"
cp "$here/fleet-toolchain-check.sh" "$fake_dotfiles/script/"
intel_apply() { # <macOS version>
  : > "$intel_log"
  FAKE_MACOS=$1 \
  PATH="$intel_bin:$fake_bin:/usr/bin:/bin" \
  FLEET_TOOLCHAIN_PATH="$intel_bin:$fake_bin:/usr/bin:/bin" \
  FLEET_ORCA_APP_BIN="$fake_bin" \
  DOTFILES_DIR="$fake_dotfiles" \
  FLEET_PULL_CONFIG="$tmp/fleet-local-only.json" \
  FLEET_TOOLCHAIN_VERSIONS="{\"coord-a\": {$base_tools, \"orca\": \"1.4.253\", \"bun\": \"1.4.4\", \"node\": \"24.22.1\"}}" \
    "$fake_dotfiles/script/fleet-toolchain-check.sh" --apply 2>&1
}
intel_out=$(intel_apply 13.7.8)
check "x86_64 upgrades a formula bottled for this macOS, dependencies included" "$(grep -qx 'brew upgrade git' "$intel_log"; echo $?)"
check "x86_64 upgrades a formula with an all bottle" "$(grep -qx 'brew upgrade shellcheck' "$intel_log"; echo $?)"
check "x86_64 skips a bottle for a newer macOS only" "$(grep -qx 'brew upgrade gh' "$intel_log" && echo 1 || echo 0)"
check "x86_64 says which bottle is missing" "$(grep -q 'gh: no ventura bottle for gh, not building from source' <<<"$intel_out"; echo $?)"
intel_out=$(intel_apply 13.7.8); intel_rc=$?
check "2473 row 11: a brew skip is in the closing line" \
  "$(left_has "$intel_out" "$intel_rc" 'coord-a gh not upgraded: no ventura bottle for gh'; echo $?)"
check "x86_64 skips a formula whose outdated dependency has no bottle" "$(grep -qx 'brew upgrade jq' "$intel_log" && echo 1 || echo 0)"
check "x86_64 names the unbottled dependency" "$(grep -q 'jq: no ventura bottle for sourcedep' <<<"$intel_out"; echo $?)"
check "x86_64 upgrade leaves installed dependents alone, does not refresh formulae mid check, and forbids a source fallback" \
  "$(grep -qx 'env dependents=1 auto=1 fallback_off=1' "$intel_log"; echo $?)"
check "x86_64 refreshes formula data before it checks bottles" "$([ "$(grep -m1 -E '^brew (update|info)' "$intel_log")" = 'brew update' ]; echo $?)"
intel_out=$(FAKE_CURRENT=1 intel_apply 13.7.8)
check "x86_64 with nothing outdated upgrades nothing and prints no skip line" \
  "$(! grep -q '^brew upgrade' "$intel_log" && ! grep -q 'not building from source' <<<"$intel_out"; echo $?)"
intel_out=$(intel_apply 99.0)
check "x86_64 on an unknown macOS upgrades nothing and says so" \
  "$(! grep -q '^brew upgrade' "$intel_log" && grep -q 'unknown macOS version' <<<"$intel_out"; echo $?)"

# Idle web/.next and marketing/.next go when no next process is running, and stay when one is.
next_root="$tmp/next-root/orca/workspaces/app/web"
market_root="$tmp/next-root/orca/workspaces/app/marketing"
mkdir -p "$next_root/.next/cache" "$market_root/.next" "$tmp/next-root/orca/workspaces/app/other/.next"
echo stale > "$next_root/.next/cache/x"; chmod 500 "$next_root/.next" "$next_root/.next/cache"
echo stale > "$market_root/.next/page"
echo keep > "$tmp/next-root/orca/workspaces/app/other/.next/keep"
# The fake replaces ps itself, so the real matcher runs on its output.
next_ps() { # <ps output line>
  printf '#!/usr/bin/env bash\ncat <<"LINES"\n%s\nLINES\n' "$1" > "$tmp/next-ps"; chmod +x "$tmp/next-ps"
}
# /bin/bash is 3.2 on macOS, the oldest shell the prune has to run under.
next_prune() { WRAP_UP_NEXT_PS="$tmp/next-ps" /bin/bash "$here/wrap-up-fleet.sh" "$1" "$tmp/next-root/orca/workspaces"; }
for line in 'next-server (v15.1.0)' 'node /x/web/node_modules/.bin/next dev' '/usr/local/bin/node --max-old-space-size=4096 /x/node_modules/next/dist/bin/next build' \
  'next start -p 3000' 'bun --bun run next dev' 'node /x/node_modules/.bin/next' 'node -r ./trace.js /x/node_modules/.bin/next dev' \
  'node /x/node_modules/next/dist/server/lib/start-server.js' \
  'node /Users/foo bar/app/node_modules/.bin/next dev' 'bun /Users/foo bar/app/node_modules/.bin/next dev' \
  '/Users/foo bar/app/node_modules/.bin/next dev' 'node /Users/foo bar/app/node_modules/.bin/next' \
  '/Users/foo bar/.tools/bin/node /Users/foo bar/app/node_modules/next/dist/bin/next build' \
  '/usr/local/bin/node /Users/foo bar/app/node_modules/next/dist/server/lib/start-server.js' \
  'node /x/agent.js -p run node_modules/.bin/next dev' \
  'node /x/web/.next/standalone/server.js' 'node /Users/foo bar/web/.next/standalone/web/server.js' \
  'next dev' 'node .next/standalone/server.js'; do
  next_ps "$line"
  next_prune --apply > "$tmp/next-live.out"
  check "a live next process skips .next prune: $line" "$([ -f "$next_root/.next/cache/x" ] && grep -q 'skip .next prune: a next process is running' "$tmp/next-live.out"; echo $?)"
done
for line in 'git commit -m fix the next build' 'claude -p then run next dev and report' 'ugrep -G -i next' 'vim /x/docs/next' 'node /x/server.js --name next start' \
  'git commit -m "fix next thing"' 'git commit -m "bump node_modules/.bin/next"' 'node /Users/foo bar/server.js next' \
  'vim /Users/foo bar/app/node_modules/.bin/next.md'; do
  next_ps "$line"
  next_prune --dry-run > "$tmp/next-prose.out"
  check "an unrelated command with the word next does not block: $line" "$(grep -q 'Remove next cache' "$tmp/next-prose.out"; echo $?)"
done
printf '#!/usr/bin/env bash\necho "node /x/other.js"\nexit 1\n' > "$tmp/next-ps"
next_prune --apply > "$tmp/next-psfail.out"; psfail_rc=$?
check "a failing ps skips the prune" "$([ "$psfail_rc" = 0 ] && [ -f "$next_root/.next/cache/x" ] && grep -q 'skip .next prune: could not list processes' "$tmp/next-psfail.out"; echo $?)"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/next-ps"
next_prune --apply > "$tmp/next-psempty.out"
check "an empty ps list skips the prune" "$([ -f "$next_root/.next/cache/x" ] && grep -q 'could not list processes' "$tmp/next-psempty.out"; echo $?)"
next_ps '/sbin/launchd'
chmod 500 "$market_root"
next_prune --apply > "$tmp/next-rmfail.out"; rmfail_rc=$?
chmod 700 "$market_root"
check "one failed delete is logged and the rest still go" "$([ "$rmfail_rc" = 0 ] && [ -d "$market_root/.next" ] && [ ! -e "$next_root/.next" ] && grep -q 'Could not remove next cache' "$tmp/next-rmfail.out"; echo $?)"
next_prune --apply > "$tmp/next-idle.out"; idle_rc=$?
check "idle host exits 0" "$([ "$idle_rc" = 0 ]; echo $?)"
check "idle host removes web/.next and marketing/.next" "$([ ! -e "$next_root/.next" ] && [ ! -e "$market_root/.next" ]; echo $?)"
check "idle host leaves a .next that is not web or marketing" "$([ -f "$tmp/next-root/orca/workspaces/app/other/.next/keep" ]; echo $?)"
mkdir -p "$next_root/.next"; echo again > "$next_root/.next/x"
next_prune --dry-run > "$tmp/next-dry.out"
check "dry run lists the cache and deletes nothing" "$([ -f "$next_root/.next/x" ] && grep -q 'Remove next cache' "$tmp/next-dry.out"; echo $?)"

# ps shows a standalone server as plain "node server.js", so only its open directory gives it away.
mkdir -p "$next_root/.next/standalone" "$market_root/.next"
next_ps 'node server.js'
(cd "$next_root/.next/standalone" && exec sleep 60) & standalone_pid=$!
sleep 1
next_prune --apply > "$tmp/next-cwd.out"; cwd_rc=$?
kill "$standalone_pid"; wait "$standalone_pid" 2>/dev/null
check "node server.js running inside .next/standalone keeps that cache" "$([ "$cwd_rc" = 0 ] && [ -f "$next_root/.next/x" ] && grep -q "skip next cache .*/web/.next: a process is using it" "$tmp/next-cwd.out"; echo $?)"
check "and an unused cache beside it still goes" "$([ ! -e "$market_root/.next" ]; echo $?)"
WRAP_UP_NEXT_LSOF="$tmp/no-such-lsof" next_prune --apply > "$tmp/next-nolsof.out"; nolsof_rc=$?
check "a missing lsof skips the prune" "$([ "$nolsof_rc" = 0 ] && [ -f "$next_root/.next/x" ] && grep -q 'skip .next prune: lsof is not available' "$tmp/next-nolsof.out"; echo $?)"
for body in 'echo "lsof: boom" >&2; exit 1' 'exit 2'; do
  printf '#!/usr/bin/env bash\n%s\n' "$body" > "$tmp/bad-lsof"; chmod +x "$tmp/bad-lsof"
  WRAP_UP_NEXT_LSOF="$tmp/bad-lsof" next_prune --apply > "$tmp/next-badlsof.out"; badlsof_rc=$?
  check "a failing lsof keeps the cache: $body" "$([ "$badlsof_rc" = 0 ] && [ -f "$next_root/.next/x" ] && grep -q 'lsof failed' "$tmp/next-badlsof.out"; echo $?)"
done

echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
