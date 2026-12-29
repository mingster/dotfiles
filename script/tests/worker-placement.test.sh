#!/usr/bin/env bash
# Repo-mapping refusals from worker-placement.py. A remote host with no mapping must not
# be reported as a missing load sample.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# Placement tests use fake hosts; only the worker count tests below read an orca fake.
export WORKER_PLACEMENT_COUNT_WORKERS=0
py=$here/../worker-placement.py
tmp=$(mktemp -d)
# Pin HOME: light picks on the local host read ~/orca/workspaces/*/_checks.lock, which is live on a busy host (#2229).
export HOME="$tmp/pinned-home"; mkdir -p "$HOME"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL $*" >&2; exit 1; }

cat >"$tmp/load-primary-missing.sh" <<'EOF'
#!/usr/bin/env bash
printf 'host-remote cores=8 load=1.0 1.0 1.0\n'
printf 'host-remote-2 cores=8 load=1.0 1.0 1.0\n'
EOF
cat >"$tmp/load-local-hot.sh" <<'EOF'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=20.0 1.0 1.0\n'
printf 'host-remote cores=8 load=1.0 1.0 1.0\n'
EOF
cat >"$tmp/load-all-hot.sh" <<'EOF'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=20.0 1.0 1.0\n'
printf 'host-remote cores=8 load=20.0 1.0 1.0\n'
EOF
chmod +x "$tmp/load-primary-missing.sh" "$tmp/load-local-hot.sh" "$tmp/load-all-hot.sh"

cat >"$tmp/unmapped.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4, "host-remote-2": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12, "host-remote-2": 12},
  "worker_placement": {"order": ["host-primary", "host-remote", "host-remote-2"], "repos": {}}
}
EOF
cat >"$tmp/mapped.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12},
  "worker_placement": {
    "order": ["host-primary", "host-remote"],
    "repos": {"host-remote": {"local-app-id": "id:remote-app-id"}}
  }
}
EOF

pick() { # <config> <load script>
  FLEET_LOAD_SCRIPT="$2" FLEET_WATCH_CONFIG="$1" python3 "$py" pick --repo 'id:local-app-id'
}

out=$(pick "$tmp/unmapped.json" "$tmp/load-primary-missing.sh" 2>"$tmp/missing.err" || true)
grep -Fq 'no host has a repo mapping' <<<"$out" || fail "missing local load must name the repo mapping: $out"
grep -Fq 'no readable load' <<<"$out" && fail "missing local load must not say no readable load: $out" || true
grep -Fq 'no repo mapping' "$tmp/missing.err" || fail "stderr should name the skipped hosts: $(cat "$tmp/missing.err")"

out=$(pick "$tmp/unmapped.json" "$tmp/load-local-hot.sh" 2>/dev/null || true)
grep -Fq 'no host has a repo mapping' <<<"$out" || fail "busy local host must still name the repo mapping: $out"
grep -Fq 'host-primary=' <<<"$out" || fail "busy local host should keep its load in the refusal: $out"

out=$(pick "$tmp/mapped.json" "$tmp/load-all-hot.sh" 2>/dev/null || true)
grep -Fq 'refused (all eligible hosts over load ceiling or worker cap) host-primary=load(20.0/12.0) host-remote=load(20.0/12.0)' <<<"$out" || fail "over ceiling names each host's load reason (#2671): $out"
grep -Fq 'repo mapping' <<<"$out" && fail "over ceiling must not say repo mapping: $out" || true

# Least loaded host wins, not the first one under its ceiling.
cat >"$tmp/load-spread.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=4.5 4.5 4.5\n'
printf 'host-remote cores=8 load=1.0 1.0 1.0\n'
printf 'host-remote-2 cores=8 load=1.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-spread.sh"
cat >"$tmp/spread.json" <<'EOS'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-remote": 4, "host-remote-2": 4},
  "host_load_ceilings": {"host-primary": 8, "host-remote": 8, "host-remote-2": 8},
  "worker_placement": {"order": ["host-primary", "host-remote", "host-remote-2"]}
}
EOS
out=$(FLEET_LOAD_SCRIPT="$tmp/load-spread.sh" FLEET_WATCH_CONFIG="$tmp/spread.json" python3 "$py" pick --json)
grep -Fq '"host":"host-remote"' <<<"$out" || fail "less loaded later host must win, ties keep order: $out"

# --- worker counts (#1231): a fake orca inventory feeds the same count fleet-watch admit uses ---
cat >"$tmp/fake-orca.sh" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *run-list*) printf '%s\n' '{"ok":true,"result":{"runs":[{"id":"run_t"}]}}' ;;
  *task-list*) printf '%s\n' '{"ok":true,"result":{"tasks":[]}}' ;;
  *worker-list*) printf '{"ok":true,"result":{"workers":%s}}\n' "$(cat "$FAKE_WORKERS")" ;;
  *) exit 1 ;;
esac
EOS
chmod +x "$tmp/fake-orca.sh"
# workers_for host=count ... writes the fake inventory: count live workers on each host.
workers_for() {
  python3 -c '
import json, sys
rows = []
for arg in sys.argv[1:]:
    host, n = arg.split("=")
    for i in range(int(n)):
        rows.append({"dispatchId": "d_%s_%d" % (host, i), "dispatchStatus": "running", "terminalState": "active",
                     "projection": {"host": {"id": host}, "liveness": {"verdict": "live"}, "outcome": "in_progress"},
                     "resource": {"ownershipState": "owned", "releaseState": "not_requested"}})
print(json.dumps(rows))
' "$@" >"$tmp/workers.json"
}
cat >"$tmp/counted.json" <<'EOF'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 2, "host-remote": 2, "host-remote-2": 2, "host-extra": 2},
  "host_load_ceilings": {"host-primary": 12, "host-remote": 12, "host-remote-2": 12, "host-extra": 12},
  "worker_placement": {"order": ["host-primary", "host-remote", "host-remote-2"], "recent_start_seconds": 300}
}
EOF
# host-extra is in host_caps only; leave it out of the first tests by giving it no load sample.
cat >"$tmp/load-counted.sh" <<'EOF'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=0.5 0.5 0.5\n'
printf 'host-remote cores=8 load=0.5 0.5 0.5\n'
printf 'host-remote-2 cores=8 load=6.0 6.0 6.0\n'
EOF
chmod +x "$tmp/load-counted.sh"
counted_pick() { # <load script> [extra pick args...]
  local load=$1; shift
  WORKER_PLACEMENT_COUNT_WORKERS=1 ORCA_CLI_COMMAND="$tmp/fake-orca.sh" FAKE_WORKERS="$tmp/workers.json" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent.json" FLEET_LOAD_SCRIPT="$load" FLEET_WATCH_CONFIG="$tmp/counted.json" \
    python3 "$py" pick "$@"
}

# 1. A host at its host_caps count is skipped even when it has the lowest load.
workers_for host-primary=2 host-remote=2
out=$(counted_pick "$tmp/load-counted.sh" 2>"$tmp/counted.err") || fail "cap skip pick failed: $out $(cat "$tmp/counted.err")"
grep -Fq 'worker-placement: host=host-remote-2 load_1m=6.0 workers=0/2' <<<"$out" || fail "full host must be skipped: $out"
workers_for host-primary=2 host-remote=2 host-remote-2=2
set +e
out=$(counted_pick "$tmp/load-counted.sh" 2>/dev/null); ec=$?
set -e
[ "$ec" = 1 ] || fail "every host at cap must refuse (ec=$ec): $out"
grep -Fq 'refused (all eligible hosts at worker cap) host-extra=no_load host-primary=full(2/2,load=0.5) host-remote=full(2/2,load=0.5) host-remote-2=full(2/2,load=6.0)' <<<"$out" \
  || fail "cap refusal names each host count and reason (#2671): $out"

# 2. Rank key is (workers/cap, load_5m per core): at equal worker share a 1 minute dip does not hide a high 5 minute load.
cat >"$tmp/load-5m.sh" <<'EOF'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=9.0 9.0 9.0\n'
printf 'host-remote cores=8 load=1.0 9.0 9.0\n'
printf 'host-remote-2 cores=8 load=3.0 3.0 3.0\n'
EOF
chmod +x "$tmp/load-5m.sh"
workers_for
out=$(counted_pick "$tmp/load-5m.sh" 2>/dev/null) || fail "5m pick failed: $out"
grep -Fq 'host=host-remote-2' <<<"$out" || fail "5 minute load must count in the score: $out"
# Workers raise the score too: one of two slots used outranks a 3 of 12 load.
workers_for host-remote-2=1
cat >"$tmp/load-flat.sh" <<'EOF'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=4.0 4.0 4.0\n'
printf 'host-remote cores=8 load=3.0 3.0 3.0\n'
printf 'host-remote-2 cores=8 load=1.0 1.0 1.0\n'
EOF
chmod +x "$tmp/load-flat.sh"
out=$(counted_pick "$tmp/load-flat.sh" 2>/dev/null) || fail "worker score pick failed: $out"
grep -Fq 'host=host-remote load_1m=3.0 workers=0/2' <<<"$out" || fail "worker ratio must raise the score: $out"

# 2b. A burst of recorded starts spreads: each start counts as a worker before its load shows.
rm -f "$tmp/recent.json"
workers_for
seq_hosts=
for _ in 1 2 3 4 5; do
  out=$(counted_pick "$tmp/load-flat.sh" --record --json 2>/dev/null) || fail "burst pick failed: $out"
  seq_hosts="$seq_hosts $(python3 -c 'import json,sys; print(json.load(sys.stdin)["host"])' <<<"$out")"
done
counts=$(tr ' ' '\n' <<<"$seq_hosts" | sed '/^$/d' | sort | uniq -c | tr -s ' ')
[ "$counts" = " 1 host-primary
 2 host-remote
 2 host-remote-2" ] \
  || fail "burst must spread the five starts by worker share across all hosts:$seq_hosts"
grep -c '"host"' "$tmp/recent.json" >/dev/null || fail "recent starts file not written"
# A pick without --record leaves the recent file alone.
before=$(cat "$tmp/recent.json")
counted_pick "$tmp/load-flat.sh" >/dev/null 2>&1 || true
[ "$(cat "$tmp/recent.json")" = "$before" ] || fail "pick without --record must not record"
# A start older than recent_start_seconds no longer counts.
old=$(( $(date +%s) - 900 ))
printf '{"starts":[{"host":"host-remote-2","at":%s,"workers":2}]}\n' "$old" >"$tmp/recent.json"
out=$(counted_pick "$tmp/load-flat.sh" --record 2>/dev/null) || fail "expired recent pick failed: $out"
grep -Fq 'host=host-remote-2 load_1m=1.0 workers=0/2' <<<"$out" || fail "expired start must not count: $out"

# 3. Every host_caps host is eligible (order only breaks ties); the busier coordinator host loses on load.
cat >"$tmp/load-extra.sh" <<'EOF'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=4.0 4.0 4.0\n'
printf 'host-remote cores=8 load=4.0 4.0 4.0\n'
printf 'host-remote-2 cores=8 load=4.0 4.0 4.0\n'
printf 'host-extra cores=8 load=1.0 1.0 1.0\n'
EOF
chmod +x "$tmp/load-extra.sh"
rm -f "$tmp/recent.json"
workers_for
out=$(counted_pick "$tmp/load-extra.sh" 2>/dev/null) || fail "extra host pick failed: $out"
grep -Fq 'host=host-extra' <<<"$out" || fail "a host_caps host missing from order must be eligible: $out"
grep -Fq 'host=host-primary' <<<"$out" && fail "a busier coordinator host must not win while a less loaded host has room: $out"
workers_for host-remote=2 host-remote-2=2 host-extra=2
out=$(counted_pick "$tmp/load-extra.sh" 2>/dev/null) || fail "coordinator fallback pick failed: $out"
grep -Fq 'host=host-primary load_1m=4.0 workers=0/2' <<<"$out" || fail "coordinator host takes the start when the rest are full: $out"

# 4. An unreadable inventory warns and places on load alone.
out=$(WORKER_PLACEMENT_COUNT_WORKERS=1 ORCA_CLI_COMMAND=false WORKER_PLACEMENT_RECENT_FILE="$tmp/recent.json" \
  FLEET_LOAD_SCRIPT="$tmp/load-counted.sh" FLEET_WATCH_CONFIG="$tmp/counted.json" \
  python3 "$py" pick 2>"$tmp/noinv.err") || fail "no inventory pick failed: $out"
grep -Fq 'worker count unavailable' "$tmp/noinv.err" || fail "no inventory must warn: $(cat "$tmp/noinv.err")"
grep -Eq 'host=host-(primary|remote) load_1m=0.5' <<<"$out" || fail "no inventory places on load: $out"

# 5. Spread under load ratio (trial #1232): a quiet host must not take every back to back start
# while other hosts with free slots sit at a high load ratio.
cat >"$tmp/spread-trial.json" <<'EOF2'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-small": 4, "host-a": 4, "host-b": 4},
  "host_load_ceilings": {"host-primary": 12, "host-small": 4, "host-a": 8, "host-b": 8},
  "worker_placement": {"order": ["host-primary", "host-small", "host-a", "host-b"], "recent_start_seconds": 300}
}
EOF2
cat >"$tmp/load-trial.sh" <<'EOF2'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0\n'
printf 'host-small cores=4 load=0.5 0.5 0.5\n'
printf 'host-a cores=8 load=6.0 6.0 6.0\n'
printf 'host-b cores=8 load=6.0 6.0 6.0\n'
EOF2
chmod +x "$tmp/load-trial.sh"
trial_picks() { # [ORCA_CLI_COMMAND override]: four recorded picks, prints the hosts
  local cli=${1:-$tmp/fake-orca.sh} hosts= out h
  rm -f "$tmp/recent.json"
  for _ in 1 2 3 4; do
    out=$(WORKER_PLACEMENT_COUNT_WORKERS=1 ORCA_CLI_COMMAND="$cli" FAKE_WORKERS="$tmp/workers.json" \
      WORKER_PLACEMENT_RECENT_FILE="$tmp/recent.json" FLEET_LOAD_SCRIPT="$tmp/load-trial.sh" \
      FLEET_WATCH_CONFIG="$tmp/spread-trial.json" python3 "$py" pick --record --json 2>>"$tmp/trial.err") \
      || fail "trial pick failed: $out"
    h=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["host"])' <<<"$out")
    hosts="$hosts $h"
  done
  echo "$hosts"
}
distinct() { tr ' ' '\n' <<<"$1" | sed '/^$/d' | sort -u | wc -l | tr -d ' '; }
workers_for
: >"$tmp/trial.err"
picked=$(trial_picks)
[ "$(distinct "$picked")" -ge 3 ] || fail "four starts must reach at least 3 hosts (inventory ok):$picked"
picked=$(trial_picks false)
[ "$(distinct "$picked")" -ge 3 ] || fail "four starts must reach at least 3 hosts (inventory failed):$picked"
grep -Fq 'worker count unavailable' "$tmp/trial.err" || fail "failed inventory must warn: $(cat "$tmp/trial.err")"

# 6. Burst guard (#1235): back to back starts at equal load must not pile builders on a small host.
# A 4 core host takes at most cores / cores_per_worker (2) = 2 workers even though host_caps says 4,
# and free memory minus the memory the recent starts will take gates it too.
cat >"$tmp/burst.json" <<'EOF2'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-small": 4, "host-big": 4},
  "host_load_ceilings": {"host-primary": 12, "host-small": 12, "host-big": 12},
  "worker_placement": {"order": ["host-primary", "host-small", "host-big"], "recent_start_seconds": 300}
}
EOF2
cat >"$tmp/load-burst.sh" <<'EOF2'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0 memfree=24\n'
printf 'host-small cores=4 load=1.0 1.0 1.0 memfree=12\n'
printf 'host-big cores=8 load=1.0 1.0 1.0 memfree=24\n'
EOF2
chmod +x "$tmp/load-burst.sh"
burst_picks() { # <load script> <count>: recorded picks, prints each host on its own line
  local load=$1 n=$2 out
  rm -f "$tmp/recent.json"
  workers_for
  for _ in $(seq "$n"); do
    out=$(WORKER_PLACEMENT_COUNT_WORKERS=1 ORCA_CLI_COMMAND="$tmp/fake-orca.sh" FAKE_WORKERS="$tmp/workers.json" \
      WORKER_PLACEMENT_RECENT_FILE="$tmp/recent.json" FLEET_LOAD_SCRIPT="$load" \
      FLEET_WATCH_CONFIG="$tmp/burst.json" python3 "$py" pick --record --json 2>/dev/null) || break
    python3 -c 'import json,sys; print(json.load(sys.stdin)["host"])' <<<"$out"
  done
}
small=$(burst_picks "$tmp/load-burst.sh" 8 | grep -c '^host-small$' || true)
[ "$small" -le 2 ] || fail "8 burst picks put $small workers on the 4 core host (scaled cap 2)"
# Memory gate: 5 GB free with 4 GB per worker leaves room for one start, not two.
cat >"$tmp/load-lowmem.sh" <<'EOF2'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=1.0 1.0 1.0 memfree=24\n'
printf 'host-small cores=16 load=1.0 1.0 1.0 memfree=5\n'
printf 'host-big cores=8 load=1.0 1.0 1.0 memfree=24\n'
EOF2
chmod +x "$tmp/load-lowmem.sh"
small=$(burst_picks "$tmp/load-lowmem.sh" 8 | grep -c '^host-small$' || true)
[ "$small" -le 1 ] || fail "8 burst picks put $small workers on a host with 5 GB free (budget 4 GB each)"

# 1273: a stub config with no runs reads only the active Run, seats name retained workers, a failed start unrecords.
mkdir -p "$tmp/home/.config/fleet-watch"
cp "$tmp/counted.json" "$tmp/home/.config/fleet-watch/config.json"
printf '{"runs":[{"id":"run_active","terminal":"term_a"}]}\n' >"$tmp/coordinator.json"
cat >"$tmp/fake-orca-runs.sh" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *run-list*) printf '%s\n' '{"ok":true,"result":{"runs":[{"id":"run_old"},{"id":"run_active"}]}}' ;;
  *task-list*) printf '%s\n' '{"ok":true,"result":{"tasks":[]}}' ;;
  *"worker-list --run run_old"*) printf '{"ok":true,"result":{"workers":%s}}\n' "$(cat "$FAKE_WORKERS")" ;;
  *"worker-list --run run_active"*) cat "$FAKE_ACTIVE" ;;
  *) exit 1 ;;
esac
EOS
chmod +x "$tmp/fake-orca-runs.sh"
workers_for host-primary=2
printf '%s\n' '{"ok":true,"result":{"workers":[{"dispatchId":"d_kept","dispatchStatus":"completed","workerState":"succeeded","terminalState":"retained","projection":{"host":{"id":"host-remote"}},"resource":{"ownershipState":"owned","releaseState":"retained"}}]}}' >"$tmp/active.json"
py3=$(asdf which python3 2>/dev/null || command -v python3)
seat_env() {
  HOME="$tmp/home" FLEET_WATCH_COORDINATOR_CONFIG="$tmp/coordinator.json" WORKER_PLACEMENT_COUNT_WORKERS=1 \
    ORCA_CLI_COMMAND="$tmp/fake-orca-runs.sh" FAKE_WORKERS="$tmp/workers.json" FAKE_ACTIVE="$tmp/active.json" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-1273.json" FLEET_LOAD_SCRIPT="$tmp/load-counted.sh" \
    FLEET_WATCH_CONFIG="$tmp/home/.config/fleet-watch/config.json" "$@"
}
out=$(seat_env "$py3" "$py" pick 2>"$tmp/sp.err") || fail "scoped pick failed: $out $(cat "$tmp/sp.err")"
grep -Fq "host=host-primary load_1m=0.5 workers=0/2" <<<"$out" || fail "scoped pick should still place on the least used host: $out"
out=$(seat_env "$py3" "$py" seats 2>"$tmp/seats.err") || fail "seats failed: $(cat "$tmp/seats.err")"
grep -Fq 'host-primary: 0/2 live=0 retained=0 retained_workers=none' <<<"$out" || fail "seats must count the active Run only: $out"
grep -Fq 'host-remote: 1/2 live=0 retained=1 retained_workers=d_kept(' <<<"$out" || fail "seats must name the retained worker: $out"
out=$(seat_env "$py3" "$py" seats --json 2>/dev/null) || fail "seats --json failed"
[ "$(jq -r '.["host-remote"].retained_workers[0].dispatchId' <<<"$out")" = d_kept ] || fail "seats --json names the retained worker: $out"
rm -f "$tmp/recent-1273.json"
seat_env "$py3" "$py" pick --record >/dev/null 2>&1 || fail "recorded pick failed"
[ "$(jq -r '.starts | length' "$tmp/recent-1273.json")" = 1 ] || fail "pick --record should record a start"
seat_env "$py3" "$py" unrecord --host "$(jq -r ".starts[0].host" "$tmp/recent-1273.json")"
[ "$(jq -r '.starts | length' "$tmp/recent-1273.json")" = 0 ] || fail "unrecord should drop the failed start's claim"

# 1337: host_caps 0 means no seats. A cap 0 host with a repo mapping and the lowest load is never
# picked, never accepted by check-host, and absent from seats.
cat >"$tmp/load-nocap.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-primary cores=8 load=2.0 2.0 2.0\n'
printf 'host-nocap cores=8 load=0.1 0.1 0.1\n'
EOS
chmod +x "$tmp/load-nocap.sh"
cat >"$tmp/nocap.json" <<'EOS'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 4, "host-nocap": 0},
  "host_load_ceilings": {"host-primary": 12, "host-nocap": 12},
  "worker_placement": {
    "order": ["host-primary", "host-nocap"],
    "repos": {"host-nocap": {"local-app-id": "id:nocap-app-id"}}
  }
}
EOS
out=$(pick "$tmp/nocap.json" "$tmp/load-nocap.sh" 2>/dev/null) || fail "cap 0 pick should fall back to the capped host: $out"
grep -Fq 'host=host-primary' <<<"$out" || fail "cap 0 host must not be picked: $out"
grep -Fq 'host-nocap' <<<"$out" && fail "cap 0 host must not appear in the pick: $out" || true
cat >"$tmp/nocap-only.json" <<'EOS'
{
  "local_host": "host-nocap",
  "host_caps": {"host-nocap": 0},
  "host_load_ceilings": {"host-nocap": 12},
  "worker_placement": {"order": ["host-nocap"], "repos": {}}
}
EOS
out=$(pick "$tmp/nocap-only.json" "$tmp/load-nocap.sh" 2>/dev/null || true)
grep -Fq 'host=host-nocap' <<<"$out" && fail "cap 0 only fleet must not pick the host: $out"
out=$(FLEET_LOAD_SCRIPT="$tmp/load-nocap.sh" FLEET_WATCH_CONFIG="$tmp/nocap.json" python3 "$py" check-host --host host-nocap 2>/dev/null || true)
[ "$(jq -r '.ok' <<<"$out" 2>/dev/null)" = false ] || fail "check-host must refuse a cap 0 host: $out"
out=$(FLEET_LOAD_SCRIPT="$tmp/load-nocap.sh" FLEET_WATCH_CONFIG="$tmp/nocap.json" python3 "$py" check-host --host host-primary 2>/dev/null) || fail "check-host must accept a capped host: $out"
[ "$(jq -r '.ok' <<<"$out")" = true ] || fail "check-host must accept a capped host: $out"

# 1411: a recent start is one pending seat, and it stops counting once its dispatch is in the inventory.
cat >"$tmp/claims.json" <<'EOS'
{
  "local_host": "host-primary",
  "host_caps": {"host-primary": 5, "host-a": 5},
  "host_load_ceilings": {"host-primary": 12, "host-a": 12},
  "worker_placement": {"order": ["host-primary", "host-a"], "recent_start_seconds": 300}
}
EOS
claims_load() { # <memfree GB>: only host-a has a load sample
  printf '#!/usr/bin/env bash\nprintf "host-a cores=16 load=1.0 1.0 1.0 memfree=%s\\n"\n' "$1" >"$tmp/load-claims.sh"
  chmod +x "$tmp/load-claims.sh"
}
# One live worker and one settled, exited, unreleased worker on host-a.
cat >"$tmp/workers.json" <<'EOS'
[{"dispatchId": "d_live", "dispatchStatus": "running", "terminalState": "active",
  "projection": {"host": {"id": "host-a"}, "liveness": {"verdict": "live"}, "outcome": "in_progress"},
  "resource": {"ownershipState": "owned", "releaseState": "not_requested"}},
 {"dispatchId": "d_done", "dispatchStatus": "completed", "outcome": "succeeded", "terminalState": "retained",
  "projection": {"host": {"id": "host-a"}, "liveness": {"verdict": "exited"}},
  "resource": {"id": "wtr_done", "ownershipState": "owned", "releaseState": "retained",
               "retainedReason": "user_requested", "worktreeId": "wt::/nonexistent/done"},
  "workspace": "repo::/nonexistent/done"}]
EOS
claims_pick() { # <recent file JSON> [pick args...]: a recorded pick, the kind a real start makes
  printf '%s\n' "$1" >"$tmp/recent-1411.json"; shift
  WORKER_PLACEMENT_COUNT_WORKERS=1 ORCA_CLI_COMMAND="$tmp/fake-orca.sh" FAKE_WORKERS="$tmp/workers.json" \
    WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-1411.json" FLEET_LOAD_SCRIPT="$tmp/load-claims.sh" \
    FLEET_WATCH_CONFIG="$tmp/claims.json" python3 "$py" pick --record "$@" 2>&1
}
now=$(date +%s)
claims_load 64
out=$(claims_pick '{"starts":[]}') || fail "1411 baseline pick failed: $out"
grep -Fq 'host=host-a load_1m=1.0 workers=1/5' <<<"$out" || fail "a settled exited worker must hold no seat: $out"
# The rows seen on 2026-11-22: two starts that recorded the host total (4, then 5) filled a 5 seat host with 1 live worker.
out=$(claims_pick '{"starts":[{"host":"host-a","at":'"$now"',"workers":4},{"host":"host-a","at":'"$now"',"workers":5}]}') \
  || fail "a recent start must count as one pending start, not the host total: $out"
grep -Fq 'workers=3/5' <<<"$out" || fail "two pending starts plus one live worker is 3/5: $out"
out=$(claims_pick '{"starts":[{"host":"host-a","at":'"$now"',"workers":5,"dispatch":"d_live"}]}') \
  || fail "a start whose dispatch is live must not count twice: $out"
grep -Fq 'workers=1/5' <<<"$out" || fail "a live dispatch is counted once, by the inventory: $out"
out=$(claims_pick '{"starts":[{"host":"host-a","at":'"$now"',"workers":5,"dispatch":"d_done"}]}') \
  || fail "a start whose dispatch settled must not count: $out"
grep -Fq 'workers=1/5' <<<"$out" || fail "a settled dispatch frees its recent start: $out"
out=$(claims_pick '{"starts":[{"host":"host-a","at":'"$now"',"id":"c1"}]}') || fail "pending start pick failed: $out"
grep -Fq 'workers=2/5' <<<"$out" || fail "a start with no dispatch yet is one pending seat: $out"
out=$(claims_pick '{"starts":[{"host":"host-a","at":'"$now"',"id":"c1","dispatch":"d_not_listed"}]}') || fail "unlisted dispatch pick failed: $out"
grep -Fq 'workers=2/5' <<<"$out" || fail "a start whose dispatch is not in the inventory yet stays pending: $out"
# Memory: 5 GB free at 4 GB per worker has room for one more start. memfree already includes a started worker.
claims_load 5
out=$(claims_pick '{"starts":[{"host":"host-a","at":'"$now"',"workers":2,"dispatch":"d_live"}]}') \
  || fail "a started worker must not take its 4 GB off memfree again: $out"
out=$(claims_pick '{"starts":[{"host":"host-a","at":'"$now"',"workers":2,"dispatch":"d_done"}]}') \
  || fail "an exited worker must not take 4 GB off memfree: $out"
set +e
out=$(claims_pick '{"starts":[{"host":"host-a","at":'"$now"',"id":"c1"}]}'); ec=$?
set -e
[ "$ec" = 1 ] && grep -Fq 'host-a=memory' <<<"$out" || fail "a pending start still reserves its memory (ec=$ec): $out"
# pick --record returns the claim id; bind ties it to the dispatch the start created.
claims_load 64
out=$(claims_pick '{"starts":[]}' --json) || fail "1411 recorded pick failed: $out"
claim=$(jq -r '.claim // empty' <<<"$out")
[ -n "$claim" ] && [ "$(jq -r '.starts[0].id' "$tmp/recent-1411.json")" = "$claim" ] || fail "pick --record must return the claim id it stored: $out"
[ "$(jq -r '.starts[0] | has("workers")' "$tmp/recent-1411.json")" = false ] || fail "a claim must not store the host total"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-1411.json" FLEET_WATCH_CONFIG="$tmp/claims.json" \
  python3 "$py" bind --claim "$claim" --dispatch d_live || fail "bind failed"
[ "$(jq -r '.starts[0].dispatch' "$tmp/recent-1411.json")" = d_live ] || fail "bind must store the dispatch on the claim"
out=$(claims_pick "$(cat "$tmp/recent-1411.json")") || fail "pick after bind failed: $out"
grep -Fq 'workers=1/5' <<<"$out" || fail "a bound claim whose dispatch is live stops counting: $out"
# A failed start drops its own claim, not a newer start's on the same host.
printf '{"starts":[{"host":"host-a","at":%s,"id":"c_failed"},{"host":"host-a","at":%s,"id":"c_other"}]}\n' "$now" "$now" >"$tmp/recent-1411.json"
WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-1411.json" FLEET_WATCH_CONFIG="$tmp/claims.json" \
  python3 "$py" unrecord --host host-a --claim c_failed 2>/dev/null || fail "unrecord --claim failed"
[ "$(jq -r '[.starts[].id] | join(",")' "$tmp/recent-1411.json")" = c_other ] \
  || fail "unrecord --claim must drop that claim only: $(cat "$tmp/recent-1411.json")"

# #1756: a release-manager or qa-sdet start never lands outside browser_hosts. No key means no rule.
cat >"$tmp/load-bh.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-plain cores=8 load=0.1 1.0 1.0\n'
printf 'host-browser cores=8 load=3.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-bh.sh"
bh_cfg() { # <extra json key or empty> <file>
  cat >"$2" <<EOS
{
  $1
  "host_caps": {"host-plain": 4, "host-browser": 4},
  "host_load_ceilings": {"host-plain": 12, "host-browser": 12},
  "worker_placement": {"order": ["host-plain", "host-browser"], "repos": {}}
}
EOS
}
bh_cfg '"browser_hosts": ["Host-Browser"],' "$tmp/bh.json"
bh_cfg '' "$tmp/bh-none.json"
bh_cfg '"browser_hosts": ["host-gone"],' "$tmp/bh-nomatch.json"
for role in release-manager qa-sdet fullstack-dev; do printf 'Worker role: %s\n\nbrief\n' "$role" >"$tmp/spec-$role.md"; done
bh_pick() { # <config> <role>
  FLEET_LOAD_SCRIPT="$tmp/load-bh.sh" FLEET_WATCH_CONFIG="$1" python3 "$py" pick --json --spec "$tmp/spec-$2.md" 2>/dev/null
}
for role in release-manager qa-sdet; do
  out=$(bh_pick "$tmp/bh.json" "$role") || fail "$role pick with browser_hosts failed: $out"
  [ "$(jq -r '.host' <<<"$out")" = host-browser ] || fail "$role must skip the host outside browser_hosts: $out"
done
out=$(bh_pick "$tmp/bh.json" fullstack-dev) || fail "fullstack-dev pick failed: $out"
[ "$(jq -r '.host' <<<"$out")" = host-plain ] || fail "a role with no browser gate keeps normal placement: $out"
out=$(bh_pick "$tmp/bh-nomatch.json" release-manager || true)
grep -Fq 'browser_hosts' <<<"$out" || fail "no browser host must name browser_hosts: $out"
out=$(bh_pick "$tmp/bh-none.json" release-manager) || fail "no browser_hosts key must change nothing: $out"
[ "$(jq -r '.host' <<<"$out")" = host-plain ] || fail "no browser_hosts key must keep normal placement: $out"
# check-host (--on): a non-browser host is refused naming browser_hosts; absent key accepts.
bh_check() { # <config> <host> <role>
  FLEET_LOAD_SCRIPT="$tmp/load-bh.sh" FLEET_WATCH_CONFIG="$1" python3 "$py" check-host --host "$2" --spec "$tmp/spec-$3.md" 2>/dev/null
}
for role in release-manager qa-sdet; do
  ec=0; out=$(bh_check "$tmp/bh.json" host-plain "$role") || ec=$?
  [ "$ec" = 1 ] && grep -Fq 'browser_hosts' <<<"$out" || fail "$role --on a non-browser host must be refused naming browser_hosts (ec=$ec): $out"
  bh_check "$tmp/bh.json" host-browser "$role" >/dev/null || fail "$role --on a browser host must pass"
done
bh_check "$tmp/bh.json" host-plain fullstack-dev >/dev/null || fail "fullstack-dev --on any host must pass"
bh_check "$tmp/bh-none.json" host-plain release-manager >/dev/null || fail "no browser_hosts key must accept any host"

# #1844: a host whose heavy gate a live head checks run holds (_db-<host>_<dir>.lock) takes no new worker.
hold_home=$tmp/hold-home
mkdir -p "$hold_home/orca/workspaces/app/_db-host_remote__home_u_lead_train.lock"
echo $$ >"$hold_home/orca/workspaces/app/_db-host_remote__home_u_lead_train.lock/pid"
held_pick() { HOME="$hold_home" FLEET_LOAD_SCRIPT="$tmp/load-spread.sh" FLEET_WATCH_CONFIG="$1" python3 "$py" pick --json 2>"$tmp/held.err"; }
out=$(held_pick "$tmp/spread.json") || fail "a held host must not block the other hosts: $out"
[ "$(jq -r '.host' <<<"$out")" = host-remote-2 ] || fail "the start must move off the held host: $out"
grep -Fq 'skip host-remote (head checks hold the heavy gate' "$tmp/held.err" || fail "stderr must name the held host:"
cat >"$tmp/held-only.json" <<'EOS'
{
  "host_caps": {"host-remote": 4},
  "host_load_ceilings": {"host-remote": 8},
  "worker_placement": {"order": ["host-remote"]}
}
EOS
ec=0; out=$(held_pick "$tmp/held-only.json") || ec=$?
[ "$ec" = 1 ] && grep -Fq 'head checks hold the heavy gate on every eligible host' <<<"$out" || fail "with only the held host the start is held (ec=$ec): $out"
sleep 0 & dead=$!; wait "$dead"
echo "$dead" >"$hold_home/orca/workspaces/app/_db-host_remote__home_u_lead_train.lock/pid"
out=$(held_pick "$tmp/held-only.json") || fail "a lock whose run exited must not hold the host: $out"
[ "$(jq -r '.host' <<<"$out")" = host-remote ] || fail "a dead lock frees the host: $out"

# #1965: a heavy start never lands on a light_only_hosts host; a light one still does. No key means no rule.
cat >"$tmp/load-light.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-light cores=8 load=0.5 1.0 1.0\n'
printf 'host-big cores=8 load=20.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-light.sh"
lo_cfg() { # <extra json key or empty> <file>
  cat >"$2" <<EOS
{
  $1
  "host_caps": {"host-light": 5, "host-big": 4},
  "host_load_ceilings": {"host-light": 12, "host-big": 12},
  "worker_placement": {"order": ["host-light", "host-big"], "repos": {}}
}
EOS
}
lo_cfg '"light_only_hosts": ["Host-Light"],' "$tmp/lo.json"
lo_cfg '' "$tmp/lo-none.json"
printf 'Worker role: fullstack-dev\nHeavy: yes\n\nRun bunx playwright test before you push.\n' >"$tmp/heavy-brief.md"
printf 'Worker role: fullstack-dev\nHeavy: yes\n\nFix a typo.\n' >"$tmp/heavy-flag-brief.md"
printf 'Worker role: release-manager\n\nDeploy staging.\n' >"$tmp/release-brief.md"
printf 'Worker role: fullstack-dev\n\nFix a typo in the README.\n' >"$tmp/light-brief.md"
lo_pick() { # <config> <brief>
  FLEET_LOAD_SCRIPT="$tmp/load-light.sh" FLEET_WATCH_CONFIG="$1" python3 "$py" pick --spec "$2" --json
}
printf 'Worker role: fullstack-dev\nHeavy: yes\n\nVerify: bunx tsc --noEmit\n' >"$tmp/tsc-brief.md"
printf 'Worker role: fullstack-dev\nHeavy: yes\n\nVerify: psql -c "select 1"\n' >"$tmp/db-brief.md"
for brief in heavy-brief heavy-flag-brief tsc-brief db-brief; do
  ec=0; out=$(lo_pick "$tmp/lo.json" "$tmp/$brief.md" 2>"$tmp/lo.err") || ec=$?
  [ "$ec" = 1 ] || fail "$brief with room only on a light-only host must be held (ec=$ec): $out"
  grep -Fq 'worker-placement: heavy start held (light-only hosts: host-light)' "$tmp/lo.err" \
    || fail "$brief hold must print the held line: $(cat "$tmp/lo.err")"
done
out=$(lo_pick "$tmp/lo.json" "$tmp/light-brief.md" 2>/dev/null) || fail "a light brief must place on the light-only host: $out"
[ "$(jq -r '.host' <<<"$out")" = host-light ] || fail "a light brief places on the light-only host: $out"
out=$(lo_pick "$tmp/lo-none.json" "$tmp/heavy-brief.md" 2>/dev/null) || fail "no light_only_hosts key must change nothing: $out"
[ "$(jq -r '.host' <<<"$out")" = host-light ] || fail "no light_only_hosts key keeps normal placement: $out"
# #2292: a job is heavy only by a `Heavy: yes` line. Role and heavy words never make it heavy.
printf 'Worker role: fullstack-dev\n\n## Acceptance\n- The page renders.\n\n## Verify\nbunx playwright test\n' >"$tmp/verify-words-brief.md"
printf 'Worker role: fullstack-dev\nRun the Playwright regression before you push.\n\n## Verify\nbash script/checks-local.sh\n' >"$tmp/preamble-words-brief.md"
printf 'Worker role: qa-sdet\nSimulator: yes\n\nBoot the iOS simulator: xcrun simctl boot ABCD.\n' >"$tmp/sim-line-brief.md"
printf 'Worker role: fullstack-dev\nHeavy: yes\n\n## Acceptance\n- The page renders.\n' >"$tmp/flag-any-role-brief.md"
for brief in release-brief verify-words-brief preamble-words-brief; do
  out=$(lo_pick "$tmp/lo.json" "$tmp/$brief.md" 2>/dev/null) || fail "$brief has no Heavy: yes line and must place on the light-only host: $out"
  [ "$(jq -r '.host' <<<"$out")" = host-light ] || fail "$brief without Heavy: yes is a small job: $out"
done
[ "$(python3 -c "import importlib.util as u;sp=u.spec_from_file_location('wp','$py');m=u.module_from_spec(sp);sp.loader.exec_module(m);from pathlib import Path;print(m.heavy_start(Path('$tmp/sim-line-brief.md')))")" = False ] \
  || fail "a Simulator: yes line without Heavy: yes is not a heavy start"
ec=0; out=$(lo_pick "$tmp/lo.json" "$tmp/flag-any-role-brief.md" 2>"$tmp/lo.err") || ec=$?
[ "$ec" = 1 ] || fail "a Heavy: yes brief is heavy whatever its role (ec=$ec): $out"
printf 'Worker role: release-manager\nHeavy: yes\n\nDeploy staging.\n' >"$tmp/release-heavy-brief.md"
ec=0; out=$(lo_pick "$tmp/lo.json" "$tmp/release-heavy-brief.md" 2>"$tmp/lo.err") || ec=$?
[ "$ec" = 1 ] || fail "a release-manager brief with Heavy: yes is heavy (ec=$ec): $out"

# #2139: a simulator brief (`Simulator: yes`) lands only on an ios_hosts host. Busy means no dispatch, never another host.
cat >"$tmp/load-ios-free.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-light cores=8 load=0.5 1.0 1.0\n'
printf 'host-ios cores=8 load=1.0 1.0 1.0\n'
printf 'host-other cores=8 load=0.5 1.0 1.0\n'
EOS
cat >"$tmp/load-ios-busy.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-light cores=8 load=0.5 1.0 1.0\n'
printf 'host-ios cores=8 load=20.0 1.0 1.0\n'
printf 'host-other cores=8 load=0.5 1.0 1.0\n'
EOS
chmod +x "$tmp/load-ios-free.sh" "$tmp/load-ios-busy.sh"
ios_cfg() { # <extra json keys or empty> <file>
  cat >"$2" <<EOS
{
  $1
  "host_caps": {"host-light": 5, "host-ios": 4, "host-other": 4},
  "host_load_ceilings": {"host-light": 12, "host-ios": 12, "host-other": 12},
  "worker_placement": {"order": ["host-light", "host-ios", "host-other"], "repos": {}}
}
EOS
}
ios_cfg '"light_only_hosts": ["host-light"], "ios_hosts": ["Host-Ios"],' "$tmp/ios.json"
ios_cfg '"light_only_hosts": ["host-light"],' "$tmp/ios-nokey.json"
printf 'Worker role: qa-sdet\nSimulator: yes\n\nVerify an iOS only PR.\n' >"$tmp/ios-brief.md"
ios_pick() { # <load script> <config> <brief>
  FLEET_LOAD_SCRIPT="$1" FLEET_WATCH_CONFIG="$2" python3 "$py" pick --spec "$3" --json
}
out=$(ios_pick "$tmp/load-ios-free.sh" "$tmp/ios.json" "$tmp/ios-brief.md" 2>/dev/null) || fail "a simulator brief must place on the free ios host: $out"
[ "$(jq -r '.host' <<<"$out")" = host-ios ] || fail "a simulator brief places only on the ios host: $out"
ec=0; out=$(ios_pick "$tmp/load-ios-busy.sh" "$tmp/ios.json" "$tmp/ios-brief.md" 2>"$tmp/ios.err") || ec=$?
[ "$ec" = 1 ] || fail "a simulator brief with the ios host busy must place nothing (ec=$ec): $out"
ec=0; out=$(ios_pick "$tmp/load-ios-free.sh" "$tmp/ios-nokey.json" "$tmp/ios-brief.md" 2>/dev/null) || ec=$?
[ "$ec" = 1 ] && [ "$(jq -r '.ok' <<<"$out")" = false ] && grep -Fq 'no ios_hosts key' <<<"$out" \
  || fail "a simulator brief with no ios_hosts key is held with a reason (ec=$ec): $out"
ios_check() { # <config> <host>
  FLEET_LOAD_SCRIPT="$tmp/load-ios-free.sh" FLEET_WATCH_CONFIG="$1" python3 "$py" check-host --host "$2" --spec "$tmp/ios-brief.md" 2>/dev/null
}
ec=0; out=$(ios_check "$tmp/ios-nokey.json" host-other) || ec=$?
[ "$ec" = 1 ] && grep -Fq 'no ios_hosts key' <<<"$out" || fail "check-host --on with no ios_hosts key must refuse (ec=$ec): $out"
ec=0; out=$(ios_check "$tmp/ios.json" host-light) || ec=$?
[ "$ec" = 1 ] && grep -Fq 'not an ios_hosts host' <<<"$out" || fail "check-host --on a light-only host must refuse (ec=$ec): $out"
ios_check "$tmp/ios.json" host-ios >/dev/null || fail "check-host --on the ios host must pass"

# #2512: an Android brief (`Android: yes`) lands only on an android_hosts host, never on ios_hosts. No key holds it.
ios_cfg '"light_only_hosts": ["host-light"], "ios_hosts": ["Host-Ios"], "android_hosts": ["Host-Other"],' "$tmp/android.json"
ios_cfg '"light_only_hosts": ["host-light"], "ios_hosts": ["Host-Ios"],' "$tmp/android-nokey.json"
ios_cfg '"light_only_hosts": ["host-light"], "ios_hosts": ["Host-Ios"], "android_hosts": [],' "$tmp/android-empty.json"
printf 'Worker role: fullstack-dev\nRefs o/r#1\nAndroid: yes\n\nVerify an Android only PR.\n' >"$tmp/android-brief.md"
android_pick() { # <config>
  FLEET_LOAD_SCRIPT="$tmp/load-ios-free.sh" FLEET_WATCH_CONFIG="$1" python3 "$py" pick --spec "$tmp/android-brief.md" --json
}
out=$(android_pick "$tmp/android.json" 2>/dev/null) || fail "an Android brief must place on the android host: $out"
[ "$(jq -r '.host' <<<"$out")" = host-other ] || fail "an Android brief places only on the android host, not ios: $out"
ec=0; out=$(android_pick "$tmp/android-nokey.json" 2>/dev/null) || ec=$?
[ "$ec" = 1 ] && grep -Fq 'no android_hosts key' <<<"$out" && ! grep -Fq 'ios_hosts' <<<"$out" \
  || fail "an Android brief with no android_hosts key is held naming android_hosts, never ios_hosts (ec=$ec): $out"
ec=0; out=$(android_pick "$tmp/android-empty.json" 2>/dev/null) || ec=$?
[ "$ec" = 1 ] && grep -Fq 'android_hosts' <<<"$out" || fail "an Android brief with an empty android_hosts is held (ec=$ec): $out"
android_check() { # <config> <host>
  FLEET_LOAD_SCRIPT="$tmp/load-ios-free.sh" FLEET_WATCH_CONFIG="$1" python3 "$py" check-host --host "$2" --spec "$tmp/android-brief.md" 2>/dev/null
}
ec=0; out=$(android_check "$tmp/android.json" host-ios) || ec=$?
[ "$ec" = 1 ] && grep -Fq 'not an android_hosts host' <<<"$out" || fail "check-host --on an ios host for an Android brief must refuse (ec=$ec): $out"
android_check "$tmp/android.json" host-other >/dev/null || fail "check-host --on the android host must pass"
ec=0; android_check "$tmp/android-nokey.json" host-other >/dev/null 2>&1 || ec=$?
[ "$ec" = 1 ] || fail "check-host --on with no android_hosts key must refuse (ec=$ec)"
# An iOS brief keeps its own host even when android_hosts is set.
out=$(ios_pick "$tmp/load-ios-free.sh" "$tmp/android.json" "$tmp/ios-brief.md" 2>/dev/null) || fail "an iOS brief must place on the ios host with android_hosts set: $out"
[ "$(jq -r '.host' <<<"$out")" = host-ios ] || fail "an iOS brief must stay on the ios host: $out"

# The local host competes on the same keys as a remote host: an idle local host beats a busy remote one.
cat >"$tmp/load-local-idle.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-local cores=12 load=2.6 2.6 2.6\n'
printf 'host-remote cores=8 load=7.8 7.8 7.8\n'
EOS
chmod +x "$tmp/load-local-idle.sh"
cat >"$tmp/local-idle.json" <<'EOS'
{
  "local_host": "host-local",
  "host_caps": {"host-local": 5, "host-remote": 8},
  "host_load_ceilings": {"host-local": 12, "host-remote": 8},
  "worker_placement": {"order": ["host-local", "host-remote"], "repos": {}}
}
EOS
out=$(FLEET_LOAD_SCRIPT="$tmp/load-local-idle.sh" FLEET_WATCH_CONFIG="$tmp/local-idle.json" \
  python3 "$py" pick --spec "$tmp/light-brief.md" --json 2>/dev/null) || fail "light start with an idle local host must place: $out"
[ "$(jq -r '.host' <<<"$out")" = host-local ] || fail "an idle local host gets the light start over a busy remote: $out"

# A heavy start skips a light-only local host even when it is idle, and takes the remote host.
cat >"$tmp/local-idle-light.json" <<'EOS'
{
  "local_host": "host-local",
  "light_only_hosts": ["host-local"],
  "host_caps": {"host-local": 5, "host-remote": 8},
  "host_load_ceilings": {"host-local": 12, "host-remote": 8},
  "worker_placement": {"order": ["host-local", "host-remote"], "repos": {}}
}
EOS
cat >"$tmp/load-local-idle-remote-calm.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-local cores=12 load=2.6 2.6 2.6\n'
printf 'host-remote cores=8 load=4.0 4.0 4.0\n'
EOS
chmod +x "$tmp/load-local-idle-remote-calm.sh"
out=$(FLEET_LOAD_SCRIPT="$tmp/load-local-idle-remote-calm.sh" FLEET_WATCH_CONFIG="$tmp/local-idle-light.json" \
  python3 "$py" pick --spec "$tmp/heavy-brief.md" --json 2>/dev/null) || fail "heavy start must take the remote host: $out"
[ "$(jq -r '.host' <<<"$out")" = host-remote ] || fail "a heavy start skips a light-only local host: $out"
# #2671: at load 7.8 on 8 cores (0.98 per core) the remote host refuses a heavy job, and the line says why.
ec=0; out=$(FLEET_LOAD_SCRIPT="$tmp/load-local-idle.sh" FLEET_WATCH_CONFIG="$tmp/local-idle-light.json" \
  python3 "$py" pick --spec "$tmp/heavy-brief.md" 2>/dev/null) || ec=$?
[ "$ec" = 1 ] && grep -Fq 'host-remote=heavy_load(7.8/8 cores)' <<<"$out" && grep -Fq 'host-local=light_only' <<<"$out" \
  || fail "a heavy start over 0.75 load per core is refused with its reason (ec=$ec): $out"


# #1966: pick --agent antigravity skips a host signed out of agy, even when it would win on load.
cat >"$tmp/load-agy.sh" <<'EOS'
#!/usr/bin/env bash
printf 'hostb cores=8 load=0.5 1.0 1.0\n'
printf 'hostc cores=8 load=4.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-agy.sh"
cat >"$tmp/agy.json" <<'EOS'
{
  "host_caps": {"hostb": 4, "hostc": 4},
  "host_load_ceilings": {"hostb": 12, "hostc": 12},
  "worker_placement": {"order": ["hostb", "hostc"], "repos": {}}
}
EOS
agy_state="$tmp/agy-unavailable.json"
rm -f "$agy_state"
AGY_UNAVAILABLE_STATE="$agy_state" FLEET_WATCH_CONFIG="$tmp/agy.json" python3 "$(dirname "$py")/agy-signin.py" mark hostb >/dev/null
agy_pick() { # <agent>
  USAGE_GATE_CLI="$tmp/gate-allow.py" AGY_UNAVAILABLE_STATE="$agy_state" FLEET_LOAD_SCRIPT="$tmp/load-agy.sh" FLEET_WATCH_CONFIG="$tmp/agy.json" \
    python3 "$py" pick --spec "$tmp/light-brief.md" --json --agent "$1"
}
printf 'import sys\nsys.exit(0)\n' >"$tmp/gate-allow.py"
out=$(agy_pick antigravity 2>"$tmp/agy.err") || fail "antigravity must place on the signed in host: $out"
[ "$(jq -r '.host' <<<"$out")" = hostc ] || fail "antigravity skips the marked host: $out"
grep -Fq 'worker-placement: skip hostb (not signed in to agy)' "$tmp/agy.err" || fail "skip line missing: $(cat "$tmp/agy.err")"
out=$(agy_pick claude 2>/dev/null) || fail "claude must place: $out"
[ "$(jq -r '.host' <<<"$out")" = hostb ] || fail "claude keeps the marked host that wins on load: $out"
AGY_UNAVAILABLE_STATE="$agy_state" FLEET_WATCH_CONFIG="$tmp/agy.json" python3 "$(dirname "$py")/agy-signin.py" mark hostc >/dev/null
ec=0; out=$(agy_pick antigravity 2>/dev/null) || ec=$?
[ "$ec" = 1 ] || fail "both hosts marked must refuse (ec=$ec): $out"
[ "$(jq -r '.ok' <<<"$out")" = false ] && [ "$(jq -r '.reason' <<<"$out")" = 'no eligible host is signed in to agy' ] \
  || fail "both marked gives the agy reason: $out"

# ADR 0003 / #2374: pick --agent grok reads grok_hosts from the fleet pull config; explicit [] fails closed like usage-gate.py, absent key stays on local_host.
printf '{"grok_hosts": ["HostC"]}\n' >"$tmp/pull-listed.json"
printf '{"grok_hosts": []}\n' >"$tmp/pull-empty.json"
printf '{}\n' >"$tmp/pull-absent.json"
jq '. + {local_host: "hostc"}' "$tmp/agy.json" >"$tmp/grok-local.json"
grok_pick() { # <pull config> <fleet config>
  FLEET_PULL_CONFIG="$1" FLEET_LOAD_SCRIPT="$tmp/load-agy.sh" FLEET_WATCH_CONFIG="$2" \
    python3 "$py" pick --spec "$tmp/light-brief.md" --json --agent grok
}
out=$(grok_pick "$tmp/pull-listed.json" "$tmp/agy.json" 2>/dev/null) || fail "grok must place on a grok host: $out"
[ "$(jq -r '.host' <<<"$out")" = hostc ] || fail "grok places only on grok_hosts: $out"
ec=0; out=$(grok_pick "$tmp/pull-empty.json" "$tmp/grok-local.json" 2>/dev/null) || ec=$?
[ "$ec" = 1 ] && [ "$(jq -r '.ok' <<<"$out")" = false ] && [[ "$(jq -r '.reason' <<<"$out")" == *grok_hosts* ]] \
  || fail "explicit empty grok_hosts must refuse even with local_host (ec=$ec): $out"
out=$(grok_pick "$tmp/pull-absent.json" "$tmp/grok-local.json" 2>/dev/null) || fail "grok with grok_hosts absent must place here: $out"
[ "$(jq -r '.host' <<<"$out")" = hostc ] || fail "with grok_hosts absent grok stays on this host: $out"

# #2068: one heavy job per host. A live head checks run, a held heavy-gate slot or a heavy worker's claim makes a
# host busy: a heavy start goes elsewhere (or is held), a light start still lands. Simulators and emulators are heavy.
cat >"$tmp/load-two.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-a cores=8 load=0.5 1.0 1.0\n'
printf 'host-b cores=8 load=2.0 1.0 1.0\n'
EOS
chmod +x "$tmp/load-two.sh"
cat >"$tmp/two.json" <<'EOS'
{
  "local_host": "host-a",
  "host_caps": {"host-a": 4, "host-b": 4},
  "host_load_ceilings": {"host-a": 12, "host-b": 12},
  "worker_placement": {"order": ["host-a", "host-b"], "repos": {}}
}
EOS
heavy_home=$tmp/heavy-home
mkdir -p "$heavy_home/orca/workspaces/app/_checks.lock"
echo $$ >"$heavy_home/orca/workspaces/app/_checks.lock/pid"
two_pick() { # <brief> [extra args]
  HOME="$heavy_home" WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2068.json" FLEET_LOAD_SCRIPT="$tmp/load-two.sh" \
    FLEET_WATCH_CONFIG="$tmp/two.json" python3 "$py" pick --spec "$1" --json "${@:2}" 2>"$tmp/two.err"
}
printf 'Worker role: qa-sdet\nHeavy: yes\n\nBoot the iOS simulator: xcrun simctl boot ABCD, then verify.\n' >"$tmp/sim-brief.md"
printf 'Worker role: qa-sdet\nHeavy: yes\n\nStart the Android emulator with an avd and verify.\n' >"$tmp/emu-brief.md"
printf 'Worker role: fullstack-dev\nHeavy: yes\n\nRun next build before you push.\n' >"$tmp/nextbuild-brief.md"
for brief in heavy-brief sim-brief emu-brief nextbuild-brief tsc-brief; do
  out=$(two_pick "$tmp/$brief.md") || fail "$brief must move off the host a head checks run holds: $out"
  [ "$(jq -r '.host' <<<"$out")" = host-b ] || fail "$brief must not share host-a with head checks: $out"
  grep -Fq 'skip host-a (a heavy job already runs: head checks run there' "$tmp/two.err" || fail "$brief stderr: $(cat "$tmp/two.err")"
done
# #2229: the coordinator host (host-a) never takes a light start beside a heavy job; a light start lands elsewhere.
out=$(two_pick "$tmp/light-brief.md") || fail "a light start still lands: $out"
[ "$(jq -r '.host' <<<"$out")" = host-b ] || fail "a light start leaves the coordinator host while a heavy job runs: $out"
grep -Fq 'skip host-a (a heavy job already runs: head checks run there' "$tmp/two.err" || fail "light stderr: $(cat "$tmp/two.err")"
# A heavy slot held by the heavy gate counts the same.
sleep 60 & slot_pid=$!
rm -rf "$heavy_home/orca/workspaces/app/_checks.lock"
mkdir -p "$heavy_home/.cache/heavy-gate/slot-1"
echo "$slot_pid" >"$heavy_home/.cache/heavy-gate/slot-1/pid"
out=$(two_pick "$tmp/heavy-brief.md") || fail "heavy must avoid a held slot: $out"
[ "$(jq -r '.host' <<<"$out")" = host-b ] || fail "a held heavy-gate slot makes host-a busy: $out"
kill "$slot_pid"; wait "$slot_pid" 2>/dev/null || true
# A recorded heavy start holds its host: the second heavy start goes to the other host, and a third is held.
rm -rf "$heavy_home/.cache"; rm -f "$tmp/recent-2068.json"
out=$(two_pick "$tmp/sim-brief.md" --record) || fail "first heavy start places: $out"
first=$(jq -r '.host' <<<"$out")
out=$(two_pick "$tmp/emu-brief.md" --record) || fail "second heavy start places: $out"
[ "$(jq -r '.host' <<<"$out")" != "$first" ] || fail "second heavy start must not share $first: $out"
ec=0; out=$(two_pick "$tmp/heavy-brief.md" --record) || ec=$?
[ "$ec" = 1 ] && grep -Fq 'a heavy job already runs on every eligible host' <<<"$out" || fail "third heavy start is held (ec=$ec): $out"
out=$(two_pick "$tmp/light-brief.md") || fail "a light start still lands next to heavy jobs: $out"
# --on: a forced host with a heavy job is refused; so is a light start on the coordinator host (#2229).
chk() { HOME="$heavy_home" WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2068.json" FLEET_LOAD_SCRIPT="$tmp/load-two.sh" \
  FLEET_WATCH_CONFIG="$tmp/two.json" python3 "$py" check-host --host host-a --spec "$1"; }
ec=0; out=$(chk "$tmp/sim-brief.md") || ec=$?
[ "$ec" != 0 ] && grep -Fq 'a heavy job already runs there' <<<"$out" || fail "forced host with a heavy worker is refused (ec=$ec): $out"
ec=0; out=$(chk "$tmp/light-brief.md") || ec=$?
[ "$ec" != 0 ] && grep -Fq 'a heavy job already runs there' <<<"$out" || fail "coordinator host takes no light start beside a heavy job (ec=$ec): $out"

# #2229: the coordinator host runs up to 5 small jobs or exactly 1 heavy job, never both.
cat >"$tmp/load-solo.sh" <<'EOS'
#!/usr/bin/env bash
printf 'host-a cores=16 load=0.5 1.0 1.0\n'
EOS
chmod +x "$tmp/load-solo.sh"
cat >"$tmp/solo.json" <<'EOS'
{
  "local_host": "host-a",
  "host_caps": {"host-a": 8},
  "host_load_ceilings": {"host-a": 24},
  "worker_placement": {"order": ["host-a"], "repos": {}}
}
EOS
solo_home=$tmp/solo-home; mkdir -p "$solo_home"
solo() { # <brief> [extra args]
  HOME="$solo_home" WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" FLEET_LOAD_SCRIPT="$tmp/load-solo.sh" \
    FLEET_WATCH_CONFIG="$tmp/solo.json" python3 "$py" pick --spec "$1" --json "${@:2}" 2>"$tmp/solo.err"
}
solo_chk() { HOME="$solo_home" WORKER_PLACEMENT_RECENT_FILE="$tmp/recent-2229.json" FLEET_LOAD_SCRIPT="$tmp/load-solo.sh" \
  FLEET_WATCH_CONFIG="$tmp/solo.json" python3 "$py" check-host --host host-a --spec "$1"; }
rm -f "$tmp/recent-2229.json"
for n in 1 2 3 4 5; do
  out=$(solo "$tmp/light-brief.md" --record) || fail "small job $n of 5 places on the coordinator host: $out"
done
ec=0; out=$(solo "$tmp/light-brief.md" --record) || ec=$?
[ "$ec" = 1 ] || fail "a sixth small job is held (ec=$ec): $out"
ec=0; out=$(solo_chk "$tmp/light-brief.md") || ec=$?
[ "$ec" != 0 ] && grep -Fq '5 small jobs' <<<"$out" || fail "check-host refuses a sixth small job (ec=$ec): $out"
ec=0; out=$(solo "$tmp/heavy-brief.md" --record) || ec=$?
[ "$ec" = 1 ] || fail "a heavy job waits while small jobs run (ec=$ec): $out"
rm -f "$tmp/recent-2229.json"
out=$(solo "$tmp/light-brief.md" --record) || fail "one small job places: $out"
ec=0; out=$(solo "$tmp/heavy-brief.md" --record) || ec=$?
[ "$ec" = 1 ] || fail "a heavy job waits while even one small job runs (ec=$ec): $out"
ec=0; out=$(solo_chk "$tmp/heavy-brief.md") || ec=$?
[ "$ec" != 0 ] && grep -Fq 'needs the coordinator host idle' <<<"$out" || fail "check-host refuses a heavy job beside a small one (ec=$ec): $out"
rm -f "$tmp/recent-2229.json"
out=$(solo "$tmp/heavy-brief.md" --record) || fail "one heavy job places on an idle coordinator host: $out"
ec=0; out=$(solo "$tmp/heavy-brief.md" --record) || ec=$?
[ "$ec" = 1 ] || fail "a second heavy job is held (ec=$ec): $out"
ec=0; out=$(solo "$tmp/light-brief.md" --record) || ec=$?
[ "$ec" = 1 ] || fail "a small job is held beside a heavy job (ec=$ec): $out"

# #2851: worker-startup.sh refuses an iOS release on a host outside ios_release_hosts before any worktree or agent, whatever
# flag chose the host. The subshell keeps the shared startup stubs (their own tmp, HOME and trap) out of this file.
(
  real_python=$(python3 -c 'import sys; print(sys.executable)')
  # shellcheck source=lib/worker-startup-stubs.sh
  . "$here/lib/worker-startup-stubs.sh"
  setup_shard_fixtures
  # The fixtures stub asdf, so an asdf python3 shim behind the python3 stub would print nothing. Use the real binary.
  python_stub=$(sed "s#^exec .*#exec \"$real_python\" \"\$@\"#" "$bin/python3")
  printf '%s\n' "$python_stub" >"$bin/python3"
  printf '#!/bin/sh\necho "${FAKE_HOST:-plainhost}"\n' >"$bin/hostname"
  chmod +x "$bin/hostname"
  jq '.local_host = "plainhost" | .host_caps = {"plainhost": 4, "signhost": 4}
    | .host_load_ceilings = {"plainhost": 12, "signhost": 12} | .worker_placement = {} | .ios_release_hosts = ["signhost"]' \
    "$tmp/fleet-placement.json" >"$tmp/release.json"
  jq 'del(.ios_release_hosts)' "$tmp/release.json" >"$tmp/release-unset.json"
  printf '#!/bin/sh\necho "plainhost cores=8 load=1.0 1.0 1.0"\necho "signhost cores=8 load=1.0 1.0 1.0"\n' >"$tmp/release-load.sh"
  cp "$spec_file" "$tmp/release-brief.txt"
  printf '\nRun `bun bin/ios-publish.ts --apply`.\n' >>"$tmp/release-brief.txt"
  release_start() { # <config> <spec> <args...>; sets rel_ec, logs in $tmp/release.log and $tmp/release.err
    local cfg=$1 brief=$2; shift 2
    : >"$tmp/release.log"
    rel_ec=0
    env -u BASH_ENV PATH="$run_path" ORCA_CLI_COMMAND="$orca_stub" ORCA_STUB_LOG="$tmp/release.log" \
      FLEET_PULL_CONFIG="$tmp/fleet.json" FLEET_WATCH_CONFIG="$cfg" FLEET_LOAD_SCRIPT="$tmp/release-load.sh" \
      bash --noprofile --norc "$script" --run run_rel --spec "$brief" --title "#1|release-manager" --agent claude \
      --model claude-sonnet-5-5-medium --from term_coord "$@" >/dev/null 2>"$tmp/release.err" || rel_ec=$?
  }
  started() { grep -Eq 'worktree create|worker-start ' "$tmp/release.log"; }
  new=(--name n_rel --repo "path:$clean")
  for args in "--local-only" "--on plainhost" "--on otherhost" "--local-only --force-host because" "--force-host host-file"; do
    # shellcheck disable=SC2086
    release_start "$tmp/release.json" "$tmp/release-brief.txt" "${new[@]}" $args
    [ "$rel_ec" = 4 ] && grep -Fq 'ios_release_hosts: signhost' "$tmp/release.err" && ! started \
      || fail "an iOS release with $args is refused before any start (ec=$rel_ec): $(cat "$tmp/release.err" "$tmp/release.log")"
  done
  rel_wt="$tmp/release-wt"
  git -C "$clean" worktree add -q -b feat/ios-rel "$rel_wt" main
  release_start "$tmp/release.json" "$tmp/release-brief.txt" --worktree-path "$rel_wt" --local-only
  [ "$rel_ec" = 4 ] && grep -Fq 'ios_release_hosts: signhost' "$tmp/release.err" && ! started \
    || fail "an iOS release in an existing worktree is refused (ec=$rel_ec): $(cat "$tmp/release.err")"
  FAKE_HOST=signhost release_start "$tmp/release.json" "$tmp/release-brief.txt" "${new[@]}" --local-only
  [ "$rel_ec" = 0 ] && started || fail "an iOS release on the signing host starts (ec=$rel_ec): $(cat "$tmp/release.err")"
  release_start "$tmp/release-unset.json" "$tmp/release-brief.txt" "${new[@]}" --local-only
  [ "$rel_ec" = 0 ] && started || fail "no ios_release_hosts key keeps --local-only working (ec=$rel_ec): $(cat "$tmp/release.err")"
  release_start "$tmp/release.json" "$spec_file" "${new[@]}" --local-only
  [ "$rel_ec" = 0 ] && started || fail "a release-manager brief with no iOS release starts (ec=$rel_ec): $(cat "$tmp/release.err")"
) || exit 1

echo "worker-placement.test.sh passed"
