#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
# shellcheck disable=SC1091
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# head-checks gives bun a longer per-test timeout in a database step (#2897): 15000 ms, or HEAD_CHECKS_DB_TIMEOUT_MS.
# Scratch HOME only; remote-heavy is a stub. The last cases run the real bun and are skipped on a host without it.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
runner=$(cd "$here/.." && pwd)/head-checks.sh
real_bun=$(bun -e 'console.log(process.execPath)' 2>/dev/null) || real_bun=""
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
mkdir -p "$HOME/.bun/bin"
[ -z "$real_bun" ] || ln -s "$real_bun" "$HOME/.bun/bin/bun"

pass=0
fail=0
check() {
  if [ "$2" -eq 0 ]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     /' "$tmp/out"; fi
}

repo="$tmp/repo"
mkdir -p "$repo/.agents" "$repo/bin"
git -C "$repo" init -q
printf 'x\n' > "$repo/code.txt"
# The project script starts bun itself, one process down, like a real database step.
cat > "$repo/bin/db.sh" <<'EOS'
#!/usr/bin/env bash
exec bun bin/run.ts "$@"
EOS
cat > "$repo/bin/run.ts" <<'EOS'
const r = Bun.spawnSync(["bun", "test", ...process.argv.slice(2)], { stdio: ["ignore", "inherit", "inherit"] });
process.exit(r.exitCode ?? 1);
EOS
cat > "$repo/slow.db.test.ts" <<'EOS'
import { expect, test } from "bun:test";
test("slow query", async () => { await Bun.sleep(1000); expect(1).toBe(1); });
EOS
cat > "$repo/broken.db.test.ts" <<'EOS'
import { expect, test } from "bun:test";
test("wrong row", () => { expect(1).toBe(2); });
EOS
git -C "$repo" add -A >/dev/null
git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -qm base
base=$(git -C "$repo" rev-parse HEAD)

# conf <line>: commit a checks file with this one step.
conf() {
  printf '%s\n' "$1" > "$repo/.agents/head-checks.conf"
  git -C "$repo" add -A >/dev/null
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -qm conf
}
# run_hc [VAR=value ...]: a run on a host whose Postgres answers, unless HEAD_CHECKS_DB_PROBE says otherwise.
run_hc() {
  env -u LEAD_MERGE_REMOTE_HOST -u HEAD_CHECKS_DB_TIMEOUT_MS -u BUN_OPTIONS HEAD_CHECKS_DB_PROBE=true HEAD_CHECKS_WAIT_SECONDS=0 \
    "$@" bash "$runner" --repo "$repo" --ref HEAD --base "$base" >"$tmp/out" 2>&1
}

# shellcheck disable=SC2016 # expanded by the step
show='echo "step ran, options=${BUN_OPTIONS-unset}"'
conf "$show # db"
run_hc && grep -qx 'step ran, options=--timeout=15000' "$tmp/out"; check "a database step here gets --timeout 15000 by default" $?
run_hc HEAD_CHECKS_DB_TIMEOUT_MS=20000 && grep -qx 'step ran, options=--timeout=20000' "$tmp/out"; check "HEAD_CHECKS_DB_TIMEOUT_MS=20000 is respected" $?

for bad in abc 0 -5 1.5 15000ms '1 --bail'; do
  run_hc HEAD_CHECKS_DB_TIMEOUT_MS="$bad"; rc=$?
  [ "$rc" -ne 0 ] && grep -q 'HEAD_CHECKS_DB_TIMEOUT_MS must be a positive whole number' "$tmp/out" && ! grep -q '^step ran' "$tmp/out"
  check "HEAD_CHECKS_DB_TIMEOUT_MS='$bad' is refused before any step runs" $?
done

conf "$show"
run_hc && grep -qx 'step ran, options=unset' "$tmp/out"; check "a step that is not a database step keeps bun's own timeout" $?

cat > "$tmp/remote-heavy.sh" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$tmp/remote.argv"
EOF2
remote=(HEAD_CHECKS_DB_PROBE=false HEAD_CHECKS_REMOTE_HEAVY="$tmp/remote-heavy.sh" LEAD_MERGE_REMOTE_HOST=db-host-2897
  LEAD_MERGE_REMOTE_REPO_DIR=/srv/repo LEAD_MERGE_REMOTE_DIR=/srv/checks)
conf 'bash bin/db.sh # db'
run_hc "${remote[@]}" && grep -qx -- 'BUN_OPTIONS=--timeout=15000' "$tmp/remote.argv"; check "a step sent to the database host gets --timeout 15000 by default" $?
run_hc "${remote[@]}" HEAD_CHECKS_DB_TIMEOUT_MS=20000 && grep -qx -- 'BUN_OPTIONS=--timeout=20000' "$tmp/remote.argv"; check "a step sent to the database host gets the custom timeout" $?

# A failing test stays a FAIL with the timeout set. The step prints what bun prints, so this runs without bun too.
conf "printf 'bun test v1.5.0\\n(fail) wrong row [1.00ms]\\n 3 pass\\n 1 fail\\n'; exit 1 # db"
run_hc; rc=$?
[ "$rc" -ne 0 ] && grep -q '^Checks: FAIL' "$tmp/out" && grep -q '^Result: exit 1' "$tmp/out"; check "a failing database step still exits non-zero" $?

if [ -n "$real_bun" ]; then
  # Real bun, started by the project's script.
  conf 'bash bin/db.sh ./slow.db.test.ts # db'
  run_hc HEAD_CHECKS_DB_TIMEOUT_MS=100; rc=$?
  [ "$rc" -ne 0 ] && grep -q 'timed out after 100ms' "$tmp/out" && grep -q '^Checks: FAIL' "$tmp/out"; check "bun applies the timeout, and a test over it still fails" $?
  run_hc && grep -q '^Checks: PASS' "$tmp/out"; check "the same slow test passes under the default" $?
  conf 'bash bin/db.sh ./broken.db.test.ts # db'
  run_hc; rc=$?
  [ "$rc" -ne 0 ] && grep -q '^Checks: FAIL' "$tmp/out" && grep -q 'wrong row' "$tmp/out"; check "a failing test in the real bun still exits non-zero" $?
else
  echo "skip the 3 real bun cases (no bun on this host)"
fi

echo "head-checks-db-timeout: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
