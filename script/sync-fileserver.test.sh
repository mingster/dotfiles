#!/usr/bin/env bash
# Unit tests for script/sync-fileserver.sh and the fleet-pull.sh sales sync hook.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# The bidirectional tests change HOME, which breaks the asdf python3 shim without a pin.
# shellcheck source=tests/lib/asdf-pin.sh
. "$here/tests/lib/asdf-pin.sh"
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

# Bidirectional entries (#2936). Each fake host has its own home, the ssh stub runs the remote command there,
# and rsync is the real one, so these tests cover what lands on disk. FAKE_HOST is the host the script runs on.
bi="$tmp/bi"
bi_bin="$bi/bin"
bi_rel="projects/example.app/fileServer/support"
mkdir -p "$bi_bin"
cat >"$bi_bin/hostname" <<'EOS'
#!/usr/bin/env bash
if [ "${1:-}" = -s ]; then echo "$FAKE_HOST"; else echo "$FAKE_HOST.local"; fi
EOS
cat >"$bi_bin/ssh" <<EOS
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do
  case "\$1" in -o|-l) shift 2 ;; -*) shift ;; *) break ;; esac
done
host=\$1
shift
echo "\$host" >>"$bi/ssh.log"
[ -d "$bi/\$host" ] || exit 255
# A non-login ssh has a bare PATH, so on a Mac the far end is the system openrsync, not the Homebrew rsync.
cd "$bi/\$host" && HOME="$bi/\$host" PATH=/usr/bin:/bin:/usr/sbin:/sbin exec sh -c "\$*"
EOS
chmod +x "$bi_bin/hostname" "$bi_bin/ssh"

# bi_manifest <file> <path> <bidirectional: true|false|omit>
bi_manifest() {
  jq -n --arg path "$2" --arg bi "$3" '{version:1,entries:[{tier:3,label:"bot-support",path:$path,
    source_host:"bot-host",targets:["peer-a","peer-b"],mode:"0755",exclude:[],sync_mode:"rsync"}
    + (if $bi == "omit" then {} else {bidirectional:($bi == "true")} end)]}' >"$1"
}
# bi_run <host> <args...>: run the script as that host (FAKE_NAME overrides the reported name). Sets out and rc.
bi_run() {
  local h=$1
  shift
  rm -f "$bi/ssh.log"
  set +e
  out=$(FAKE_HOST="${FAKE_NAME:-$h}" HOME="$bi/$h" PATH="$bi_bin:$PATH" bash "$script" "$@" 2>&1)
  rc=$?
  set -e
}
bi_reset() {
  local h
  for h in bot-host peer-a peer-b; do
    rm -rf "${bi:?}/$h"
    mkdir -p "$bi/$h/$bi_rel"
  done
}
bi_manifest "$bi/m.json" "~/$bi_rel" true
bi_manifest "$bi/m-false.json" "~/$bi_rel" false
bi_manifest "$bi/m-omit.json" "~/$bi_rel" omit
secret_globs=('.[eE][nN][vV]*' '*[sS][eE][cC][rR][eE][tT]*' '*[cC][rR][eE][dD][eE][nN][tT][iI][aA][lL]*'
  '*[tT][oO][kK][eE][nN]*' '*.[kK][eE][yY]' '*.[pP][eE][mM]')
# The planned commands in $out. Newer bash versions print host:~/ as host:\~/, so drop that backslash.
plans() { sed -n 's/\\~/~/g; /^dry-run: rsync -rtum /p' <<<"$out"; }
# Every printed command leads with the mandatory excludes, carries all secret patterns and never deletes.
plans_are_safe() {
  local line glob
  while IFS= read -r line; do
    case "$line" in *"--exclude=.DS_Store --exclude=secrets/ "*) ;; *) return 1 ;; esac
    case "$line" in *--delete*) return 1 ;; esac
    for glob in "${secret_globs[@]}"; do
      grep -qF -- "$(printf '%q' "--exclude=$glob")" <<<"$line" || return 1
    done
  done <<<"$1"
}

# 11. --dry-run on source_host plans a pull and a push for every target and contacts no host
bi_reset
bi_run bot-host --dry-run --config "$bi/m.json"
plan=$(plans)
if [ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$plan")" -eq 4 ] && plans_are_safe "$plan" && [ ! -e "$bi/ssh.log" ] \
  && grep -qF -- "-- peer-a:~/$bi_rel/ $bi/bot-host/$bi_rel/" <<<"$plan" \
  && grep -qF -- "-- $bi/bot-host/$bi_rel/ peer-a:~/$bi_rel/" <<<"$plan" \
  && grep -qF -- "-- peer-b:~/$bi_rel/ $bi/bot-host/$bi_rel/" <<<"$plan" \
  && grep -qF -- "-- $bi/bot-host/$bi_rel/ peer-b:~/$bi_rel/" <<<"$plan"; then
  ok "bidirectional --dry-run on source_host plans pull and push with secret excludes"
else
  bad "bidirectional --dry-run on source_host failed (rc=$rc): $out"
fi

# 12. --dry-run on a target host (name in another case) plans only a push to and a pull from source_host
FAKE_NAME=Peer-A
bi_run peer-a --dry-run --config "$bi/m.json"
FAKE_NAME=""
plan=$(plans)
if [ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$plan")" -eq 2 ] && plans_are_safe "$plan" && [ ! -e "$bi/ssh.log" ] \
  && grep -qF -- "-- $bi/peer-a/$bi_rel/ bot-host:~/$bi_rel/" <<<"$(head -n 1 <<<"$plan")" \
  && grep -qF -- "-- bot-host:~/$bi_rel/ $bi/peer-a/$bi_rel/" <<<"$(tail -n 1 <<<"$plan")"; then
  ok "bidirectional --dry-run on a peer plans push then pull with source_host only"
else
  bad "bidirectional --dry-run on a peer failed (rc=$rc): $out"
fi

# 13. A host that is neither source_host nor a target skips, and so does a target of a one way entry
mkdir -p "$bi/stranger"
bi_run stranger --config "$bi/m.json"
if [ "$rc" -eq 0 ] && grep -q '^skip bot-support' <<<"$out" && [ ! -e "$bi/ssh.log" ]; then
  ok "bidirectional entry skips on a host that is not in the entry"
else
  bad "bidirectional entry should skip on an unlisted host (rc=$rc): $out"
fi
for m in m-false m-omit; do
  bi_run peer-a --config "$bi/$m.json"
  if [ "$rc" -eq 0 ] && grep -q '^skip bot-support' <<<"$out" && [ ! -e "$bi/ssh.log" ]; then
    ok "one way entry still skips on a target host ($m)"
  else
    bad "one way entry should skip on a target host ($m, rc=$rc): $out"
  fi
done

# 13b. A one way entry with a ~/ path copies to every target, also into a folder the target lacks, and pulls nothing back
bi_reset
rm -rf "$bi/peer-a/projects"
printf 'from bot\n' >"$bi/bot-host/$bi_rel/bot.txt"
printf 'from b\n' >"$bi/peer-b/$bi_rel/b.txt"
bi_run bot-host --config "$bi/m-omit.json"
if [ "$rc" -eq 0 ] && [ -f "$bi/peer-a/$bi_rel/bot.txt" ] && [ -f "$bi/peer-b/$bi_rel/bot.txt" ] \
  && [ ! -e "$bi/bot-host/$bi_rel/b.txt" ] && [ ! -e "$bi/peer-a/~" ]; then
  ok "one way entry with a ~/ path copies from source_host only"
else
  bad "one way ~/ entry failed (rc=$rc): $out"
fi

# 14. A run on source_host merges every host, keeps the newer copy, deletes nothing and moves no secret
bi_reset
printf 'from bot\n' >"$bi/bot-host/$bi_rel/bot.txt"
mkdir -p "$bi/peer-a/$bi_rel/case 1"
printf 'from a\n' >"$bi/peer-a/$bi_rel/case 1/a.txt"
printf 'old\n' >"$bi/bot-host/$bi_rel/both.txt"
printf 'newer on b\n' >"$bi/peer-b/$bi_rel/both.txt"
touch -t 202601010000 "$bi/bot-host/$bi_rel/both.txt"
for h in bot-host peer-a; do
  mkdir -p "$bi/$h/$bi_rel/secrets"
  for f in ".env.$h" "Api_Token-$h.txt" "my-Secret-$h.md" "Credentials-$h.json" "$h.KEY" "$h.pem" "secrets/$h.txt" .DS_Store; do
    printf 'private\n' >"$bi/$h/$bi_rel/$f"
  done
done
bi_run bot-host --config "$bi/m.json"
merged=1
for h in bot-host peer-a peer-b; do
  if [ ! -f "$bi/$h/$bi_rel/bot.txt" ] || [ ! -f "$bi/$h/$bi_rel/case 1/a.txt" ] \
    || [ "$(cat "$bi/$h/$bi_rel/both.txt")" != 'newer on b' ]; then merged=0; fi
done
if [ "$rc" -eq 0 ] && [ "$merged" -eq 1 ] && [ "$(grep -c '^ok ' <<<"$out")" -eq 2 ]; then
  ok "run on source_host merges every host in one run and the newer copy wins"
else
  bad "bidirectional merge on source_host failed (rc=$rc): $out"
fi
leaked=$(find "$bi/bot-host/$bi_rel" -name '*peer-a*'; find "$bi/peer-a/$bi_rel" -name '*bot-host*'
  find "$bi/peer-b/$bi_rel" -type f ! -name bot.txt ! -name a.txt ! -name both.txt)
if [ -z "$leaked" ] && [ -f "$bi/peer-a/$bi_rel/.env.peer-a" ]; then
  ok "bidirectional sync moves no .DS_Store, secrets/ or secret named file in either direction"
else
  bad "bidirectional sync leaked: $leaked"
fi

# 15. A run on a target host creates its missing folder, merges with source_host and leaves the other targets alone
bi_reset
rm -rf "$bi/peer-a/projects/example.app/fileServer"
printf 'from bot\n' >"$bi/bot-host/$bi_rel/bot.txt"
bi_run peer-a --config "$bi/m.json"
rc_first=$rc
printf 'from a\n' >"$bi/peer-a/$bi_rel/a.txt"
bi_run peer-a --config "$bi/m.json"
if [ "$rc_first" -eq 0 ] && [ "$rc" -eq 0 ] && [ -f "$bi/peer-a/$bi_rel/bot.txt" ] \
  && [ -f "$bi/bot-host/$bi_rel/a.txt" ] && [ -z "$(ls -A "$bi/peer-b/$bi_rel")" ] \
  && ! grep -qv '^bot-host$' "$bi/ssh.log"; then
  ok "run on a peer pushes to and pulls from source_host only"
else
  bad "bidirectional run on a peer failed (rc=$rc_first/$rc): $out"
fi

# 16. No checkout: skip the host and never create the folder, on the far side and on this host
bi_reset
rm -rf "$bi/peer-a/projects"
printf 'from bot\n' >"$bi/bot-host/$bi_rel/bot.txt"
bi_run bot-host --config "$bi/m.json"
rc_far=$rc out_far=$out
bi_run peer-a --config "$bi/m.json"
if [ "$rc_far" -eq 0 ] && grep -q '^skip bot-support on peer-a (no checkout' <<<"$out_far" \
  && [ -f "$bi/peer-b/$bi_rel/bot.txt" ] && [ "$rc" -eq 0 ] && grep -q '^skip bot-support (no checkout' <<<"$out" \
  && [ ! -e "$bi/peer-a/projects" ]; then
  ok "a host with no checkout is skipped and no folder is created there"
else
  bad "missing checkout should skip (rc=$rc_far/$rc): $out_far / $out"
fi

# 17. An unreachable peer warns with --non-blocking and fails without it; the other peer still syncs
rm -rf "$bi/peer-a"
rm -f "$bi/peer-b/$bi_rel/bot.txt"
bi_run bot-host --non-blocking --config "$bi/m.json"
rc_nb=$rc out_nb=$out
bi_run bot-host --config "$bi/m.json"
if [ "$rc_nb" -eq 0 ] && grep -q '^warn: .*peer-a unreachable' <<<"$out_nb" && [ -f "$bi/peer-b/$bi_rel/bot.txt" ] \
  && [ "$rc" -eq 1 ] && grep -q '^fail: .*peer-a unreachable' <<<"$out"; then
  ok "bidirectional unreachable peer warns with --non-blocking and fails without it"
else
  bad "bidirectional unreachable peer (rc=$rc_nb/$rc): $out_nb / $out"
fi

# 18. Negative: forbidden and unsafe paths stay refused with "bidirectional": true, on source_host and on a peer
bi_reset
for h in bot-host peer-a; do
  for p in "$bi/$h/fileServer/secrets/sub" "$bi/$h/fileServer/Secrets" /opt/secrets-gate/folder \
    "$bi/$h/fileServer/sales/../secrets" "$bi/$h/x (y)/fileServer/sales"; do
    bi_manifest "$bi/m-bad.json" "$p" true
    bi_run "$h" --non-blocking --config "$bi/m-bad.json"
    if [ "$rc" -ne 0 ] && grep -q 'refused bot-support' <<<"$out" && [ ! -e "$bi/ssh.log" ]; then
      ok "bidirectional refuses ${p#"$bi"/} on $h"
    else
      bad "bidirectional should refuse $p on $h (rc=$rc): $out"
    fi
  done
done

# 19. Negative: a folder that links into secrets/ on the far host or on this host is refused, and nothing is read
mkdir -p "$bi/peer-a/projects/example.app/secrets"
printf 'private\n' >"$bi/peer-a/projects/example.app/secrets/plain.txt"
rm -rf "${bi:?}/peer-a/$bi_rel"
ln -s ../secrets "$bi/peer-a/$bi_rel"
bi_run bot-host --non-blocking --config "$bi/m.json"
rc_far=$rc out_far=$out
bi_run peer-a --non-blocking --config "$bi/m.json"
if [ "$rc_far" -eq 1 ] && grep -q 'refused bot-support (path on peer-a resolves' <<<"$out_far" \
  && [ "$rc" -eq 1 ] && grep -q 'refused bot-support (resolved path' <<<"$out" \
  && [ ! -e "$bi/bot-host/$bi_rel/plain.txt" ]; then
  ok "bidirectional refuses a folder that links into secrets/ on either side"
else
  bad "link into secrets/ should be refused (rc=$rc_far/$rc): $out_far / $out"
fi

# 19b. Negative: a link written as "Secrets" is refused too, since macOS opens the same folder for either case
rm -rf "${bi:?}/peer-a/$bi_rel"
mkdir -p "$bi/peer-a/projects/example.app/Secrets"
ln -s ../Secrets "$bi/peer-a/$bi_rel"
for m in m m-local-one-way; do
  [ "$m" = m ] || jq '.entries[0] |= (.bidirectional = false | .source_host = "local" | .targets = ["bot-host"])' \
    "$bi/m.json" >"$bi/$m.json"
  bi_run peer-a --non-blocking --config "$bi/$m.json"
  if [ "$rc" -eq 1 ] && grep -q 'refused bot-support (resolved path' <<<"$out" && [ ! -e "$bi/ssh.log" ] \
    && [ ! -e "$bi/bot-host/$bi_rel/plain.txt" ]; then
    ok "refuses a local link into Secrets/ in another case ($m)"
  else
    bad "link into Secrets/ should be refused ($m, rc=$rc): $out"
  fi
done

# 19c. A local folder that cannot be created is reported, and the next entry still syncs
bi_reset
rm -rf "${bi:?}/peer-a/$bi_rel"
ln -s missing-folder/sub "$bi/peer-a/$bi_rel"
mkdir -p "$bi/peer-a/projects/example.app/fileServer/sales"
printf 'from a\n' >"$bi/peer-a/projects/example.app/fileServer/sales/s.txt"
jq '.entries += [.entries[0] | .label = "bot-sales" | .path |= sub("support$"; "sales")]' "$bi/m.json" >"$bi/m-two.json"
bi_run peer-a --non-blocking --config "$bi/m-two.json"
rc_nb=$rc out_nb=$out
bi_run peer-a --config "$bi/m-two.json"
if [ "$rc_nb" -eq 0 ] && grep -q '^warn: .*cannot create .* for bot-support' <<<"$out_nb" \
  && grep -q '^ok   bot-sales' <<<"$out_nb" && [ -f "$bi/bot-host/projects/example.app/fileServer/sales/s.txt" ] \
  && [ "$rc" -eq 1 ] && grep -q '^fail: .*cannot create .* for bot-support' <<<"$out"; then
  ok "a local folder that cannot be created is reported and later entries still sync"
else
  bad "local mkdir failure (rc=$rc_nb/$rc): $out_nb / $out"
fi

# 20. Negative: an unsafe source_host name is refused on a peer
jq '.entries[0].source_host = "-oProxyCommand=x"' "$bi/m.json" >"$bi/m-host.json"
bi_run peer-b --non-blocking --config "$bi/m-host.json"
if [ "$rc" -eq 1 ] && grep -q 'refused bot-support (invalid hostname' <<<"$out" && [ ! -e "$bi/ssh.log" ]; then
  ok "bidirectional refuses an unsafe source_host name on a peer"
else
  bad "unsafe source_host should be refused (rc=$rc): $out"
fi

# 21. The example manifest shows all three central bot folders as bidirectional
if jq -e '[.entries[] | select(.bidirectional == true and .tier == 3 and .sync_mode == "rsync" and .source_host == "bot-host")
  | .path | sub(".*/"; "")] | sort == ["marketing","sales","support"]' "$here/non-git-manifest.example.json" >/dev/null; then
  ok "example manifest has bidirectional marketing, sales, and support entries"
else
  bad "example manifest lacks the bidirectional marketing, sales, and support entries"
fi

# 22. fleet-pull.sh hook calls sync-fileserver.sh --non-blocking when manifest exists in AGENT_STATE_DIR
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

# 23. fleet-pull.sh fallback auto-syncs fileServer/sales/ when coordinator.conf matches this host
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
