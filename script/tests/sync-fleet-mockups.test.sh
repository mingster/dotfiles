#!/usr/bin/env bash
# Tests for script/sync-fleet-mockups.sh and its hook in fleet-pull.sh (#2902).
# ssh and rsync are stubs, so no host is contacted. A peer is a folder under $t/peers. The rsync stub runs the real
# rsync into that folder, so the filters are tested by what arrives, not by how the command is spelled.
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
script="$here/sync-fleet-mockups.sh"
t=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$t"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; [ ! -f "$t/out" ] || sed 's/^/  /' "$t/out"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
real_rsync=$(command -v rsync) || { echo "FAIL: this test needs rsync"; exit 1; }

mkdir -p "$t/bin" "$t/home" "$t/state"
cat >"$t/bin/ssh" <<'STUB'
#!/usr/bin/env bash
echo "ssh $*" >>"$STUB_LOG"
while [ $# -gt 0 ]; do case "$1" in -o) shift 2 ;; -*) shift ;; *) break ;; esac; done
host=$1; shift
[ -d "$STUB_PEERS/$host" ] || { echo "ssh: connect to host $host: timed out" >&2; exit 255; }
[ "$1" != bash ] || exit 0 # the repo pull of fleet-pull.sh
cd "$STUB_PEERS/$host" && bash -c "$*"
STUB
cat >"$t/bin/rsync" <<'STUB'
#!/usr/bin/env bash
echo "rsync $*" >>"$STUB_LOG"
args=("$@")
last=$((${#args[@]} - 1))
host=${args[last]%%:*}
[ "$host" != "${STUB_RSYNC_FAIL:-}" ] || exit 23
args[last]="$STUB_PEERS/$host/${args[last]#*:}"
# The macOS rsync starts a second rsync from PATH for a local copy, so take this stub off PATH first.
PATH=${PATH#*:} exec "$REAL_RSYNC" "${args[@]}"
STUB
chmod +x "$t/bin/ssh" "$t/bin/rsync"
export HOME="$t/home" PATH="$t/bin:$PATH" STUB_LOG="$t/log" STUB_PEERS="$t/peers" REAL_RSYNC="$real_rsync"
export AGENT_STATE_DIR="$t/state"
unset FLEET_PULL_CONFIG NON_GIT_MANIFEST STUB_RSYNC_FAIL

repo="$HOME/projects/app"
sales="$repo/fileServer/sales"
got="projects/app/fileServer/sales"
mkdir -p "$sales/new-mockup/img" "$sales/old-mockup" "$sales/client-secrets" "$HOME/empty"
for f in index.html img/a.PNG b.jpg c.webp d.svg notes.md data.json; do echo x >"$sales/new-mockup/$f"; done
for f in .env .env.local.json my-secret.md API-Credentials.json auth_Token.json site.key cert.pem run.sh clip.zip; do
  echo private >"$sales/new-mockup/$f"
done
echo private >"$sales/client-secrets/page.html"
ln -s "$sales/new-mockup/site.key" "$sales/new-mockup/link.png"
dd if=/dev/zero of="$sales/new-mockup/huge.png" bs=1048576 count=26 2>/dev/null
echo x >"$sales/old-mockup/index.html"
touch -t 202001010000 "$sales/old-mockup/index.html"
printf '{"hosts":["host-a","host-down","host-b"],"repos":["~/empty","~/projects/app"]}\n' >"$t/state/fleet-pull.json"

reset() { rm -rf "$t/peers"; : >"$t/log"; mkdir -p "$t/peers/host-a/projects/app" "$t/peers/host-b/projects/app"; }
run() { rc=0; bash "$script" "$@" >"$t/out" 2>&1 || rc=$?; }
files() { (cd "$t/peers/$1/$got" 2>/dev/null && find . ! -type d | LC_ALL=C sort | tr '\n' ' '); }
want='./new-mockup/b.jpg ./new-mockup/c.webp ./new-mockup/d.svg ./new-mockup/data.json ./new-mockup/img/a.PNG ./new-mockup/index.html ./new-mockup/notes.md '
out_has() { grep -qF -- "$1" "$t/out"; }

# 1. Hosts and repos from the config. The peer between two healthy ones is down.
reset; run
check "a down peer does not change the exit code" [ "$rc" -eq 0 ]
check "first peer gets only the mockup files (no secret, link, other type, oversized or old file)" [ "$(files host-a)" = "$want" ]
check "the peer after the down one gets the same files" [ "$(files host-b)" = "$want" ]
check "the down peer is named in a warning" out_has "warning: host-down unreachable"
check "the summary counts each result" out_has "ok=2 skipped=0 failed=1"

# 2. Strict turns a failed peer into exit 1, after the healthy peers are done.
reset; run --strict
check "--strict exits 1 on a down peer" [ "$rc" -eq 1 ]
check "--strict still copies to the later peer" [ "$(files host-b)" = "$want" ]

# 3. A failed copy is reported and the next peer still gets its files.
reset; export STUB_RSYNC_FAIL=host-a; run; unset STUB_RSYNC_FAIL
check "a failed rsync is a warning" out_has "warning: copy to host-a failed (rsync exit 23)"
check "a failed rsync does not stop the next peer" [ "$(files host-b)" = "$want" ]

# 4. Dry run contacts nothing.
reset; run --dry-run
check "dry run exits 0" [ "$rc" -eq 0 ]
check "dry run runs no ssh and no rsync" [ ! -s "$t/log" ]
check "dry run prints the plan per peer" [ "$(grep -c '^dry-run: rsync .*new-mockup.*/fileServer/sales/$' "$t/out")" -eq 3 ]

# 5. A repo with no fileServer/sales is a clean no-op.
reset; run --repo "$HOME/empty" --strict
check "missing fileServer/sales exits 0" [ "$rc" -eq 0 ]
check "missing fileServer/sales contacts no host" [ ! -s "$t/log" ]
check "missing fileServer/sales is named" out_has "no fileServer/sales"

# 6. A peer with no checkout is skipped, and no folder is made that would block a later clone.
reset; rm -rf "$t/peers/host-a/projects"; run --hosts host-a,host-b --strict
check "a peer with no checkout is a skip, not a failure" [ "$rc" -eq 0 ]
check "no folder is created on a peer with no checkout" [ ! -e "$t/peers/host-a/projects" ]
check "the skip is counted" out_has "ok=1 skipped=1 failed=0"

# 7. Directory choice: by age, and by name whatever the age.
reset; run --repo "$repo" --hosts host-a --max-age-days 99999
check "--max-age-days widens the range" [ -f "$t/peers/host-a/$got/old-mockup/index.html" ]
reset; run --repo "$repo" --hosts host-a --dir old-mockup
check "--dir copies only the named directory, whatever its age" [ "$(files host-a)" = "./old-mockup/index.html " ]

# 8. Files on the peer are kept: extra ones, and ones newer than ours.
reset; mkdir -p "$t/peers/host-a/$got/new-mockup"
echo extra >"$t/peers/host-a/$got/new-mockup/extra.md"
echo newer >"$t/peers/host-a/$got/new-mockup/notes.md"
touch -t 203001010000 "$t/peers/host-a/$got/new-mockup/notes.md"
run --hosts host-a
check "an extra file on the peer is not deleted" [ -f "$t/peers/host-a/$got/new-mockup/extra.md" ]
check "a newer file on the peer is not overwritten" [ "$(cat "$t/peers/host-a/$got/new-mockup/notes.md")" = newer ]

# 9. Bad usage exits 2 and contacts nothing.
usage_case() { local name=$1; shift; reset; run "$@"; check "$name" [ "$rc:$(wc -c <"$t/log" | tr -d ' ')" = 2:0 ]; }
usage_case "unknown option" --nope
usage_case "missing value" --repo
usage_case "bad age" --max-age-days 0
usage_case "missing repo" --repo "$t/nowhere"
usage_case "host that looks like an option" --hosts -oProxyCommand=x
usage_case "--dir with a path" --dir ../sales
usage_case "--dir naming a blocked directory" --dir client-secrets
usage_case "--dir that matches nothing" --dir typo
mkdir -p "$t/linked/fileServer" "$t/private/x"; echo x >"$t/private/x/a.html"; ln -s "$t/private" "$t/linked/fileServer/sales"
usage_case "sales folder that links elsewhere" --repo "$t/linked"
export FLEET_PULL_CONFIG="$t/none.json"; usage_case "missing config"; unset FLEET_PULL_CONFIG

# 10. fleet-pull.sh runs the sync on the coordinator only.
printf '{"hosts":["host-a","host-b"],"repos":["~/projects/app"]}\n' >"$t/state/fleet-pull.json"
printf 'coordinator %s\n' "$(hostname -s)" >"$t/state/coordinator.conf"
reset; SECRETS_GATE=/nonexistent bash "$here/fleet-pull.sh" >"$t/out" 2>&1
check "fleet-pull.sh on the coordinator copies the mockups" [ "$(files host-b)" = "$want" ]
echo 'coordinator another-host' >"$t/state/coordinator.conf"
reset; SECRETS_GATE=/nonexistent bash "$here/fleet-pull.sh" >"$t/out" 2>&1
check "fleet-pull.sh on another host copies nothing" [ -z "$(files host-a)" ]

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
