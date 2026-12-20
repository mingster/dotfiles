#!/usr/bin/env bash
# Unit tests for script/sync-fileserver.sh and the fleet-pull.sh sales sync hook.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/sync-fileserver.sh"
pull_script="$here/fleet-pull.sh"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 1. --help exits 0; unknown flag exits 2
set +e
out_h=$(bash "$script" --help 2>&1); rc_h=$?
out_u=$(bash "$script" --bogus 2>&1); rc_u=$?
set -e
if [ "$rc_h" -eq 0 ] && grep -q '^Usage:' <<<"$out_h"; then
  ok "--help prints usage and exits 0"
else
  bad "--help failed (rc=$rc_h): $out_h"
fi
if [ "$rc_u" -eq 2 ] && grep -q '^Usage:' <<<"$out_u"; then
  ok "unknown flag exits 2"
else
  bad "unknown flag should exit 2 (rc=$rc_u): $out_u"
fi

# 2. Missing config fails cleanly
set +e
out_m=$(bash "$script" --config "$tmp/missing.json" 2>&1); rc_m=$?
set -e
if [ "$rc_m" -ne 0 ] && grep -qi 'missing manifest' <<<"$out_m"; then
  ok "missing config fails cleanly"
else
  bad "missing config should fail cleanly (rc=$rc_m): $out_m"
fi

# Trap rsync stub to prove refused entries never invoke rsync
rsync_trap="$tmp/rsync-trap"
mkdir -p "$rsync_trap"
cat >"$rsync_trap/rsync" <<EOS
#!/usr/bin/env bash
touch "$tmp/rsync-was-called"
exit 0
EOS
chmod +x "$rsync_trap/rsync"

# 3. Negative: refuses secrets/ path (even with --non-blocking and --dry-run)
cat >"$tmp/m-secrets.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "bad-secrets-dir",
      "path": "~/projects/example.app/fileServer/secrets/sub",
      "source_host": "local",
      "targets": ["fleet-a"],
      "mode": "0755",
      "exclude": [".DS_Store", "secrets/"],
      "sync_mode": "rsync"
    }
  ]
}
EOF
rm -f "$tmp/rsync-was-called"
set +e
out_s=$(PATH="$rsync_trap:$PATH" bash "$script" --non-blocking --config "$tmp/m-secrets.json" 2>&1); rc_s=$?
set -e
if [ "$rc_s" -ne 0 ] && grep -qi 'refused.*secrets' <<<"$out_s" && [ ! -e "$tmp/rsync-was-called" ]; then
  ok "refuses secrets/ path even with --non-blocking and never calls rsync"
else
  bad "should refuse secrets/ path (rc=$rc_s): $out_s"
fi

# 3b. Negative: refuses double-slash //secrets path
cat >"$tmp/m-secrets-slash.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "bad-double-slash-secrets",
      "path": "~/projects/example.app/fileServer//secrets//sub/",
      "source_host": "local",
      "targets": ["fleet-a"],
      "mode": "0755",
      "exclude": [],
      "sync_mode": "rsync"
    }
  ]
}
EOF
rm -f "$tmp/rsync-was-called"
set +e
out_ss=$(PATH="$rsync_trap:$PATH" bash "$script" --config "$tmp/m-secrets-slash.json" 2>&1); rc_ss=$?
set -e
if [ "$rc_ss" -ne 0 ] && grep -qi 'refused.*secrets' <<<"$out_ss" && [ ! -e "$tmp/rsync-was-called" ]; then
  ok "refuses double-slash //secrets path without calling rsync"
else
  bad "should refuse //secrets path (rc=$rc_ss): $out_ss"
fi

# 4. Negative: refuses /opt/secrets-gate/ path
cat >"$tmp/m-gate.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "bad-gate-dir",
      "path": "/opt/secrets-gate/folder",
      "source_host": "local",
      "targets": ["fleet-a"],
      "mode": "0700",
      "exclude": [],
      "sync_mode": "rsync"
    }
  ]
}
EOF
rm -f "$tmp/rsync-was-called"
set +e
out_g=$(PATH="$rsync_trap:$PATH" bash "$script" --dry-run --config "$tmp/m-gate.json" 2>&1); rc_g=$?
set -e
if [ "$rc_g" -ne 0 ] && grep -qi 'refused.*secrets-gate' <<<"$out_g" && [ ! -e "$tmp/rsync-was-called" ]; then
  ok "refuses /opt/secrets-gate/ path and never calls rsync"
else
  bad "should refuse /opt/secrets-gate/ path (rc=$rc_g): $out_g"
fi

# 5. Negative: refuses symlink resolving inside secrets/
real_secret_dir="$tmp/proj/fileServer/secrets"
link_dir="$tmp/safe-looking-link"
mkdir -p "$real_secret_dir"
ln -s "$real_secret_dir" "$link_dir"
cat >"$tmp/m-symlink.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "sneaky-link",
      "path": "$link_dir",
      "source_host": "local",
      "targets": ["fleet-a"],
      "mode": "0755",
      "exclude": [],
      "sync_mode": "rsync"
    }
  ]
}
EOF
rm -f "$tmp/rsync-was-called"
set +e
out_l=$(PATH="$rsync_trap:$PATH" bash "$script" --config "$tmp/m-symlink.json" 2>&1); rc_l=$?
set -e
if [ "$rc_l" -ne 0 ] && grep -qi 'refused.*resolved path' <<<"$out_l" && [ ! -e "$tmp/rsync-was-called" ]; then
  ok "refuses symlink pointing inside secrets/"
else
  bad "should refuse symlink into secrets/ (rc=$rc_l): $out_l"
fi

# 6. Negative: refuses .. traversal
cat >"$tmp/m-traversal.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "traversal",
      "path": "~/projects/example.app/fileServer/sales/../secrets",
      "source_host": "local",
      "targets": ["fleet-a"],
      "mode": "0755",
      "exclude": [],
      "sync_mode": "rsync"
    }
  ]
}
EOF
rm -f "$tmp/rsync-was-called"
set +e
out_tr=$(PATH="$rsync_trap:$PATH" bash "$script" --config "$tmp/m-traversal.json" 2>&1); rc_tr=$?
set -e
if [ "$rc_tr" -ne 0 ] && grep -qi 'refused.*traversal' <<<"$out_tr" && [ ! -e "$tmp/rsync-was-called" ]; then
  ok "refuses .. path traversal"
else
  bad "should refuse .. traversal (rc=$rc_tr): $out_tr"
fi

# 7. --dry-run prints planned rsync command with mandatory excludes and contacts no host
sales_src="$tmp/fileServer/sales"
mkdir -p "$sales_src/secrets"
printf 'gallery-image\n' >"$sales_src/gallery.png"
printf 'ds-junk\n' >"$sales_src/.DS_Store"
printf 'secret-data\n' >"$sales_src/secrets/key.txt"

ssh_trap="$tmp/ssh-trap"
mkdir -p "$ssh_trap"
cat >"$ssh_trap/ssh" <<EOS
#!/usr/bin/env bash
touch "$tmp/ssh-was-called"
exit 0
EOS
chmod +x "$ssh_trap/ssh"

cat >"$tmp/m-sales.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 1,
      "label": "skip-tier-1",
      "path": "/opt/secrets-gate/folder",
      "source_host": "local",
      "targets": ["fleet-a"],
      "mode": "0700",
      "exclude": [],
      "sync_mode": "secrets-gate"
    },
    {
      "tier": 2,
      "label": "skip-tier-2",
      "path": "~/.secrets/key.p8",
      "source_host": "local",
      "targets": ["fleet-a"],
      "mode": "0600",
      "exclude": [],
      "sync_mode": "manual"
    },
    {
      "tier": 3,
      "label": "sales-assets",
      "path": "$sales_src",
      "source_host": "local",
      "targets": ["host-up"],
      "mode": "0755",
      "exclude": [],
      "sync_mode": "rsync"
    },
    {
      "tier": 4,
      "label": "skip-tier-4",
      "path": "~/.cache/app",
      "source_host": "local",
      "targets": [],
      "mode": "",
      "exclude": [],
      "sync_mode": "none"
    }
  ]
}
EOF
rm -f "$tmp/ssh-was-called"
set +e
out_dry=$(PATH="$ssh_trap:$PATH" bash "$script" --dry-run --config "$tmp/m-sales.json" 2>&1); rc_dry=$?
set -e
if [ "$rc_dry" -eq 0 ] \
  && grep -q 'dry-run: rsync -a --dry-run' <<<"$out_dry" \
  && grep -q -- '--exclude=.DS_Store' <<<"$out_dry" \
  && grep -q -- '--exclude=secrets/' <<<"$out_dry" \
  && [ ! -e "$tmp/ssh-was-called" ]; then
  ok "--dry-run prints rsync with mandatory excludes, skips non-Tier-3, calls no ssh"
else
  bad "--dry-run failed (rc=$rc_dry): $out_dry"
fi

# 8. Real local rsync invocation (via fake ssh transport) excludes .DS_Store and secrets/
sales_dst="$tmp/dst-sales"
real_rsync=$(command -v rsync)
sim_bin="$tmp/sim-bin"
mkdir -p "$sim_bin"
cat >"$sim_bin/ssh" <<EOS
#!/usr/bin/env bash
host=""
for a in "\$@"; do
  case "\$a" in
    mkdir*) break ;;
  esac
  host="\$a"
done
if [ "\$host" = "host-down" ]; then
  exit 255
fi
mkdir -p "$sales_dst"
exit 0
EOS
cat >"$sim_bin/rsync" <<EOS
#!/usr/bin/env bash
# Capture args and perform local rsync into sales_dst for host-up
printf '%s\n' "\$*" >>"$tmp/rsync-args.log"
args=()
skip_next=0
for a in "\$@"; do
  if [ "\$skip_next" -eq 1 ]; then
    skip_next=0
    continue
  fi
  case "\$a" in
    -e) skip_next=1 ;;
    host-up:*) args+=("$sales_dst/") ;;
    host-down:*) exit 255 ;;
    *) args+=("\$a") ;;
  esac
done
exec "$real_rsync" "\${args[@]}"
EOS
chmod +x "$sim_bin/ssh" "$sim_bin/rsync"

rm -f "$tmp/rsync-args.log"
set +e
out_sync=$(PATH="$sim_bin:$PATH" bash "$script" --config "$tmp/m-sales.json" 2>&1); rc_sync=$?
set -e
if [ "$rc_sync" -eq 0 ] \
  && [ -f "$sales_dst/gallery.png" ] \
  && [ ! -e "$sales_dst/.DS_Store" ] \
  && [ ! -e "$sales_dst/secrets/key.txt" ] \
  && grep -q -- '--exclude=.DS_Store --exclude=secrets/' "$tmp/rsync-args.log"; then
  ok "rsync syncs sales assets and excludes .DS_Store and secrets/"
else
  bad "real rsync test failed (rc=$rc_sync): $out_sync"
fi

# 9. --non-blocking warns on offline host, still syncs reachable host, exits 0; blocking mode exits 1
cat >"$tmp/m-mixed.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "sales-assets",
      "path": "$sales_src",
      "source_host": "local",
      "targets": ["host-down", "host-up"],
      "mode": "0755",
      "exclude": [".DS_Store", "secrets/"],
      "sync_mode": "rsync"
    }
  ]
}
EOF
rm -rf "$sales_dst"
set +e
out_nb=$(PATH="$sim_bin:$PATH" bash "$script" --non-blocking --config "$tmp/m-mixed.json" 2>&1); rc_nb=$?
set -e
if [ "$rc_nb" -eq 0 ] && grep -q 'warn:.*host-down' <<<"$out_nb" && [ -f "$sales_dst/gallery.png" ]; then
  ok "--non-blocking warns on offline host, syncs online host, exits 0"
else
  bad "--non-blocking failed (rc=$rc_nb): $out_nb"
fi

set +e
out_bl=$(PATH="$sim_bin:$PATH" bash "$script" --config "$tmp/m-mixed.json" 2>&1); rc_bl=$?
set -e
if [ "$rc_bl" -ne 0 ] && grep -q 'fail:.*host-down' <<<"$out_bl"; then
  ok "blocking mode fails on offline host"
else
  bad "blocking mode should fail on offline host (rc=$rc_bl): $out_bl"
fi

# 10. source_host mismatch skips entry cleanly
cat >"$tmp/m-other-src.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "remote-owned-sales",
      "path": "$sales_src",
      "source_host": "some-other-coordinator-host",
      "targets": ["host-up"],
      "mode": "0755",
      "exclude": [".DS_Store", "secrets/"],
      "sync_mode": "rsync"
    }
  ]
}
EOF
rm -f "$tmp/rsync-was-called"
set +e
out_os=$(PATH="$rsync_trap:$PATH" bash "$script" --config "$tmp/m-other-src.json" 2>&1); rc_os=$?
set -e
if [ "$rc_os" -eq 0 ] && grep -q 'skip remote-owned-sales' <<<"$out_os" && [ ! -e "$tmp/rsync-was-called" ]; then
  ok "source_host mismatch skips entry without calling rsync"
else
  bad "source_host mismatch failed (rc=$rc_os): $out_os"
fi

# 11. fleet-pull.sh hook calls sync-fileserver.sh --non-blocking when manifest exists in AGENT_STATE_DIR
state_fp="$tmp/state-fp"
mkdir -p "$state_fp"
printf '{"hosts":[],"repos":[]}\n' >"$state_fp/fleet-pull.json"
cat >"$state_fp/non-git-manifest.json" <<EOF
{
  "version": 1,
  "entries": [
    {
      "tier": 3,
      "label": "sales-assets",
      "path": "$sales_src",
      "source_host": "local",
      "targets": ["host-down"],
      "mode": "0755",
      "exclude": [".DS_Store", "secrets/"],
      "sync_mode": "rsync"
    }
  ]
}
EOF
set +e
out_fp=$(env -u FLEET_PULL_CONFIG -u NON_GIT_MANIFEST PATH="$sim_bin:$PATH" \
  AGENT_STATE_DIR="$state_fp" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1); rc_fp=$?
set -e
if [ "$rc_fp" -eq 0 ] && grep -q 'warn: sync-fileserver: host host-down unreachable' <<<"$out_fp"; then
  ok "fleet-pull.sh invokes sync-fileserver.sh --non-blocking for manifest entries"
else
  bad "fleet-pull.sh manifest hook failed (rc=$rc_fp): $out_fp"
fi

# 12. fleet-pull.sh fallback auto-syncs fileServer/sales/ when coordinator.conf matches this host
state_fs="$tmp/state-fs"
fs_repo="$tmp/proj-repo/fileServer"
mkdir -p "$state_fs" "$fs_repo/sales" "$fs_repo/secrets"
printf 'coordinator %s\n' "$(hostname -s)" >"$state_fs/coordinator.conf"
printf 'preview-bytes\n' >"$fs_repo/sales/preview.png"
printf 'do-not-sync\n' >"$fs_repo/secrets/token"
printf '{"hosts":["host-up","host-down"],"repos":["%s"]}\n' "$fs_repo" >"$state_fs/fleet-pull.json"
# Make ssh return 0 for fleet-pull's own repo pull on host-up and 255 on host-down.
cat >"$sim_bin/ssh" <<EOS
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = "host-down" ]; then exit 255; fi
done
if printf '%s\n' "\$*" | grep -q "mkdir -p"; then
  mkdir -p "$sales_dst"
fi
exit 0
EOS
chmod +x "$sim_bin/ssh"
rm -rf "$sales_dst"
set +e
out_auto=$(env -u FLEET_PULL_CONFIG -u NON_GIT_MANIFEST PATH="$sim_bin:$PATH" \
  AGENT_STATE_DIR="$state_fs" SECRETS_GATE="$tmp/no-gate" bash "$pull_script" 2>&1); rc_auto=$?
set -e
# host-down causes fleet-pull's own repo ssh step to fail, which is expected; verify sync-fileserver ran non-blockingly for sales!
if grep -q 'ok   fileserver-sales -> host-up' <<<"$out_auto" \
  && grep -q 'warn: sync-fileserver: host host-down unreachable for fileserver-sales' <<<"$out_auto" \
  && [ -f "$sales_dst/preview.png" ] \
  && [ ! -e "$sales_dst/secrets/token" ]; then
  ok "fleet-pull.sh auto-syncs fileServer/sales/ on coordinator host non-blockingly"
else
  bad "fleet-pull.sh fileServer/sales auto-sync failed (rc=$rc_auto): $out_auto"
fi

echo "sync-fileserver: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
