#!/usr/bin/env bash
# Daily macOS Xcode DerivedData, bloated Shutdown simulator, and superseded runtime cleanup (#3302).
# Called from wrap-up.sh --daily. No-op on non-Darwin or when xcrun simctl is absent.
# Usage: prune-xcode-daily.sh [--dry-run|--apply]
set -euo pipefail

dry=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1 ;;
    --apply) dry=0 ;;
    -h|--help) sed -n '2,4p' "$0"; exit 0 ;;
    *) echo "prune-xcode-daily: unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

os_name=${XCODE_PRUNE_OS:-$(uname -s)}
if [ "$os_name" != Darwin ]; then
  echo "prune-xcode-daily: skipped, non-Darwin host ($os_name)"
  exit 0
fi

ps_bin=${XCODE_PRUNE_PS:-ps}
xcrun_bin=${XCODE_PRUNE_XCRUN:-xcrun}
du_bin=${XCODE_PRUNE_DU:-du}
jq_bin=${XCODE_PRUNE_JQ:-jq}

if ! command -v "$xcrun_bin" >/dev/null 2>&1 || ! "$xcrun_bin" --find simctl >/dev/null 2>&1; then
  echo 'prune-xcode-daily: skipped, xcrun simctl is not available'
  exit 0
fi

nonneg_int() { # <value> <default>
  case "${1:-}" in
    ''|*[!0-9]*) printf '%s\n' "$2" ;;
    *) printf '%s\n' "$((10#$1))" ;;
  esac
}

derived_data=${XCODE_DERIVED_DATA_DIR:-$HOME/Library/Developer/Xcode/DerivedData}
derived_data=${derived_data%/}
dd_idle_hours=$(nonneg_int "${XCODE_DERIVED_DATA_IDLE_HOURS:-24}" 24)
dd_quiet_hours=$(nonneg_int "${XCODE_DERIVED_DATA_QUIET_HOURS:-2}" 2)
dd_cap_gb=$(nonneg_int "${XCODE_DERIVED_DATA_CAP_GB:-10}" 10)
if [ -n "${XCODE_DERIVED_DATA_CAP_KB:-}" ]; then
  dd_cap_kb=$(nonneg_int "$XCODE_DERIVED_DATA_CAP_KB" $((dd_cap_gb * 1048576)))
  dd_cap_label="${dd_cap_kb} KB"
else
  dd_cap_kb=$((dd_cap_gb * 1048576))
  dd_cap_label="${dd_cap_gb} GB"
fi

sim_devices_dir=${CORE_SIM_DEVICES_DIR:-$HOME/Library/Developer/CoreSimulator/Devices}
sim_devices_dir=${sim_devices_dir%/}
sim_cap_gb=$(nonneg_int "${SIM_DEVICE_CAP_GB:-5}" 5)
if [ -n "${SIM_DEVICE_CAP_KB:-}" ]; then
  sim_cap_kb=$(nonneg_int "$SIM_DEVICE_CAP_KB" $((sim_cap_gb * 1048576)))
  sim_cap_label="${sim_cap_kb} KB"
else
  sim_cap_kb=$((sim_cap_gb * 1048576))
  sim_cap_label="${sim_cap_gb} GB"
fi

# Prints the first process running xcodebuild, simctl, or xctest (reuses weekly-cache-clean.sh pattern).
xcode_busy_proc() {
  local procs cmds
  procs=$("$ps_bin" -axww -o etime=,command= 2>/dev/null) || return 2
  cmds=$(sed -E 's/^ *[0-9:-]+ +//' <<< "$procs")
  awk '
    function base(w) { sub(/.*\//, "", w); return w }
    /^\/Applications\/[^\/]*\.app\/Contents\/Developer\/([^ ]*\/)?(xcodebuild|simctl|xctest)( |$)/ {
      print substr($0, 1, 120); found = 1; exit }
    { wrapped = 0; flag = 0
      for (i = 1; i <= NF; i++) {
        t = base($i)
        if (t == "xcodebuild" || t == "simctl" || t == "xctest") {
          print substr($0, 1, 120); found = 1; exit }
        if (t == "env" || t == "sudo" || t == "xcrun") { wrapped = 1; flag = 0 }
        else if ($i ~ /^[A-Za-z_][A-Za-z0-9_]*=/) flag = 0
        else if (wrapped && $i ~ /^-/) flag = 1
        else if (flag) flag = 0
        else break
      } }
    END { exit !found }' <<< "$cmds"
}

# Returns 0 when idle; returns 1 and prints reason when busy or ps is unreadable.
require_xcode_idle() {
  local who rc=0
  who=$(xcode_busy_proc) || rc=$?
  if [ "$rc" -eq 2 ]; then
    echo 'prune-xcode-daily: skipped, cannot list processes'
    return 1
  fi
  if [ "$rc" -eq 0 ] && [ -n "$who" ]; then
    echo "prune-xcode-daily: skipped, Xcode process is running: $who"
    return 1
  fi
  return 0
}

# Checks $HOME down to <path> for symlinks when <path> is under $HOME; otherwise checks <path> itself.
path_link_under_home() {
  local p=${1%/} home=${HOME%/}
  case "$p/" in
    "$home/"*)
      local cur=$home rel=${p#"$home"}
      rel=${rel#/}
      while :; do
        [ ! -L "$cur" ] || { printf '%s\n' "$cur"; return 0; }
        [ -n "$rel" ] || return 1
        cur=$cur/${rel%%/*}
        case "$rel" in */*) rel=${rel#*/} ;; *) rel='' ;; esac
      done ;;
    *)
      [ ! -L "$p" ] || { printf '%s\n' "$p"; return 0; }
      return 1 ;;
  esac
}

du_kb() {
  local out kb
  out=$("$du_bin" -sk "$1" 2>/dev/null) || return 1
  IFS=$' \t' read -r kb _ <<< "$out" || true
  case "$kb" in ''|*[!0-9]*) return 1 ;; *) echo "$((10#$kb))" ;; esac
}

# True when nothing in <dir> changed within the last <mins> minutes (never follows symlinks; unreadable = active).
dir_quiet_for_mins() {
  local dir=$1 mins=$2 recent
  if [ "$mins" -le 0 ]; then
    find "$dir" -maxdepth 0 >/dev/null 2>&1
    return $?
  fi
  recent=$(find "$dir" -mmin "-$mins" -print -quit 2>/dev/null) && [ -z "$recent" ]
}

# Prints newest mtime epoch in <dir> without following symlinks (portable across macOS BSD and GNU Linux).
dir_newest_mtime() {
  perl -MFile::Find -e '
    my $max = 0;
    find({ no_chdir => 1, wanted => sub {
      my @st = lstat($_);
      $max = $st[9] if @st && $st[9] > $max;
    }}, $ARGV[0]);
    print "$max\n";
  ' "$1" 2>/dev/null
}

guarded_dd_rm() { # <entry> <root>
  local target=${1%/} root=${2%/}
  [ -n "$root" ] && [ "$root" != / ] && [ ! -L "$root" ] || return 1
  [ -n "$target" ] && [ ! -L "$target" ] && [ -d "$target" ] || return 1
  case "$target/" in
    */../*|*/./*|*//*) return 1 ;;
    "$root"/?*) ;;
    *) return 1 ;;
  esac
  [ "${target%/*}" = "$root" ] || return 1
  rm -rf -- "$target"
}

# Sort TSV lines whose field 2 is a dotted numeric version without using sort -V.
sort_runtimes_by_version() {
  awk -F'\t' '
    {
      n = split($2, v, ".")
      printf "%d\t%d\t%d\t%d\t%s\n",
        (n >= 1 ? v[1] + 0 : 0),
        (n >= 2 ? v[2] + 0 : 0),
        (n >= 3 ? v[3] + 0 : 0),
        (n >= 4 ? v[4] + 0 : 0),
        $0
    }
  ' | sort -t $'\t' -k1,1n -k2,2n -k3,3n -k4,4n | cut -f5-
}

dd_count=0
sim_count=0
rt_count=0
freed_kb=0
failed=0
devices_ok=0
booted_runtimes=''

prune_derived_data() {
  local link entry kb total_kb=0 idle_mins quiet_mins mtime
  local remaining_dirs=() remaining_kbs=() cand_lines='' i
  [ -n "$derived_data" ] && [ "$derived_data" != / ] || return 0
  case "$derived_data/" in */../*|*/./*) echo "skip DerivedData: invalid path $derived_data"; return 0 ;; esac
  [ -e "$derived_data" ] || [ -L "$derived_data" ] || return 0
  if link=$(path_link_under_home "$derived_data"); then
    echo "skip DerivedData: $link is a symlink"
    return 0
  fi
  [ -d "$derived_data" ] || return 0

  idle_mins=$((dd_idle_hours * 60))
  quiet_mins=$((dd_quiet_hours * 60))

  for entry in "$derived_data"/* "$derived_data"/.[!.]*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    if [ -L "$entry" ]; then
      echo "skip DerivedData $entry (symlink)"
      continue
    fi
    [ -d "$entry" ] || continue
    if ! kb=$(du_kb "$entry"); then
      echo "skip DerivedData $entry: could not measure size"
      continue
    fi
    if dir_quiet_for_mins "$entry" "$idle_mins"; then
      if [ "$dry" = 1 ]; then
        echo "[dry-run] would remove stale DerivedData $entry (${kb} KB, idle >=${dd_idle_hours}h)"
        dd_count=$((dd_count + 1))
      elif guarded_dd_rm "$entry" "$derived_data"; then
        echo "removed stale DerivedData $entry (${kb} KB, idle >=${dd_idle_hours}h)"
        dd_count=$((dd_count + 1))
        freed_kb=$((freed_kb + kb))
      else
        echo "failed to remove stale DerivedData $entry"
        failed=1
      fi
    else
      remaining_dirs+=("$entry")
      remaining_kbs+=("$kb")
      total_kb=$((total_kb + kb))
    fi
  done

  if [ "$total_kb" -le "$dd_cap_kb" ] || [ "${#remaining_dirs[@]}" -eq 0 ]; then
    return 0
  fi

  for i in "${!remaining_dirs[@]}"; do
    entry=${remaining_dirs[$i]}
    kb=${remaining_kbs[$i]}
    dir_quiet_for_mins "$entry" "$quiet_mins" || continue
    mtime=$(dir_newest_mtime "$entry") || mtime=''
    case "$mtime" in ''|*[!0-9]*) continue ;; esac
    cand_lines="${cand_lines}${mtime}"$'\t'"${kb}"$'\t'"${entry}"$'\n'
  done

  [ -n "$cand_lines" ] || return 0

  while IFS=$'\t' read -r mtime kb entry; do
    [ -n "$entry" ] || continue
    [ "$total_kb" -gt "$dd_cap_kb" ] || break
    if [ "$dry" = 1 ]; then
      echo "[dry-run] would remove oversized DerivedData $entry (${kb} KB, cap ${dd_cap_label})"
      dd_count=$((dd_count + 1))
      total_kb=$((total_kb - kb))
    elif guarded_dd_rm "$entry" "$derived_data"; then
      echo "removed oversized DerivedData $entry (${kb} KB, cap ${dd_cap_label})"
      dd_count=$((dd_count + 1))
      freed_kb=$((freed_kb + kb))
      total_kb=$((total_kb - kb))
    else
      echo "failed to remove oversized DerivedData $entry"
      failed=1
    fi
  done < <(printf '%s' "$cand_lines" | sort -t $'\t' -k1,1n)
}

has_sim_env() {
  [ -d "$sim_devices_dir" ] || [ -L "$sim_devices_dir" ] \
    || [ -d "${sim_devices_dir%/*}" ] || [ -L "${sim_devices_dir%/*}" ] \
    || [ -d "$HOME/Library/Developer" ] || [ -L "$HOME/Library/Developer" ] \
    || [ -n "${CORE_SIM_DEVICES_DIR:-}" ] || [ -n "${XCODE_PRUNE_XCRUN:-}" ]
}

prune_simulators() {
  local link devices_json shutdown_rows udid name dev_dir kb sim_dir_safe=1
  if ! command -v "$jq_bin" >/dev/null 2>&1; then
    echo 'prune-xcode-daily: jq is not installed; skipping simulators and runtimes'
    failed=1
    return 0
  fi

  if [ -n "$sim_devices_dir" ] && [ "$sim_devices_dir" != / ]; then
    if [ -e "$sim_devices_dir" ] || [ -L "$sim_devices_dir" ]; then
      if link=$(path_link_under_home "$sim_devices_dir"); then
        echo "skip simulators: $link is a symlink"
        sim_dir_safe=0
      elif [ ! -d "$sim_devices_dir" ]; then
        sim_dir_safe=0
      fi
    else
      sim_dir_safe=0
    fi
  else
    sim_dir_safe=0
  fi

  if [ "$sim_dir_safe" = 1 ]; then
    if [ "$dry" = 1 ]; then
      echo '[dry-run] would run: xcrun simctl delete unavailable'
    elif ! "$xcrun_bin" simctl delete unavailable >/dev/null 2>&1; then
      echo 'prune-xcode-daily: simctl delete unavailable failed'
      failed=1
    fi
  fi

  if ! devices_json=$("$xcrun_bin" simctl list devices -j 2>/dev/null) \
    || ! printf '%s' "$devices_json" | "$jq_bin" -e 'type == "object" and (.devices | type == "object")' >/dev/null 2>&1; then
    echo 'prune-xcode-daily: cannot list simulators (invalid simctl devices JSON)'
    failed=1
    devices_ok=0
    return 0
  fi

  # shellcheck disable=SC2016 # $rt is a jq binding, not a shell variable
  booted_runtimes=$(printf '%s' "$devices_json" | "$jq_bin" -r '
    .devices | to_entries[] | .key as $rt | .value[]?
    | select(type == "object" and .state == "Booted")
    | $rt
  ' 2>/dev/null | sort -u) || {
    echo 'prune-xcode-daily: failed to read booted simulators'
    failed=1
    devices_ok=0
    return 0
  }
  devices_ok=1

  [ "$sim_dir_safe" = 1 ] || return 0

  shutdown_rows=$(printf '%s' "$devices_json" | "$jq_bin" -r '
    .devices | to_entries[] | .value[]?
    | select(type == "object" and .state == "Shutdown" and (.udid | type == "string") and (.udid | length > 0))
    | [.udid, ((.name // "unknown") | gsub("[\t\r\n]+"; " "))] | @tsv
  ' 2>/dev/null) || {
    echo 'prune-xcode-daily: failed to parse shutdown simulators'
    failed=1
    return 0
  }

  while IFS=$'\t' read -r udid name; do
    [ -n "$udid" ] || continue
    case "$udid" in */*|..|.) continue ;; esac
    dev_dir="$sim_devices_dir/$udid"
    if [ -L "$dev_dir" ]; then
      echo "skip simulator $name ($udid): $dev_dir is a symlink"
      continue
    fi
    [ -d "$dev_dir" ] || continue
    if ! kb=$(du_kb "$dev_dir"); then
      echo "skip simulator $name ($udid): could not measure size"
      continue
    fi
    [ "$kb" -gt "$sim_cap_kb" ] || continue
    if [ "$dry" = 1 ]; then
      echo "[dry-run] would erase simulator $name ($udid) (${kb} KB > ${sim_cap_label})"
      sim_count=$((sim_count + 1))
    elif "$xcrun_bin" simctl erase "$udid" >/dev/null 2>&1; then
      echo "erased simulator $name ($udid) (${kb} KB > ${sim_cap_label})"
      sim_count=$((sim_count + 1))
      freed_kb=$((freed_kb + kb))
    else
      echo "failed to erase simulator $name ($udid)"
      failed=1
    fi
  done <<< "$shutdown_rows"
}

runtime_used_by_booted() { # <runtimeIdentifier> <identifier>
  [ -n "$booted_runtimes" ] || return 1
  if [ -n "$1" ] && [ "$1" != - ] && grep -qxF -- "$1" <<< "$booted_runtimes"; then
    return 0
  fi
  if [ -n "$2" ] && [ "$2" != - ] && grep -qxF -- "$2" <<< "$booted_runtimes"; then
    return 0
  fi
  return 1
}

prune_runtimes() {
  local runtimes_json runtime_rows platforms platform plat_rows sorted_rows
  local count bad_row highest_ver id ver rt_id deletable size_bytes rt_kb
  if [ "$devices_ok" != 1 ]; then
    echo 'skip runtimes: simulator device list unavailable'
    return 0
  fi

  if ! runtimes_json=$("$xcrun_bin" simctl runtime list -j 2>/dev/null) \
    || ! printf '%s' "$runtimes_json" | "$jq_bin" -e 'type == "object" and (to_entries | all(.value | type == "object"))' >/dev/null 2>&1; then
    echo 'prune-xcode-daily: cannot parse simctl runtime list JSON; leaving runtimes untouched'
    failed=1
    return 0
  fi

  # Emit "-" for empty optional fields so bash IFS=$'\t' read never collapses consecutive tabs.
  runtime_rows=$(printf '%s' "$runtimes_json" | "$jq_bin" -r '
    def clean: tostring | gsub("[\t\r\n]+"; " ");
    def nonempty: if length > 0 then . else "-" end;
    to_entries[]
    | select(.value.state == "Ready")
    | [
        ((.value.platformIdentifier // .value.platform // "") | clean | nonempty),
        ((.value.identifier // .key // "") | clean | nonempty),
        ((.value.version // "") | clean | nonempty),
        ((.value.runtimeIdentifier // "") | clean | nonempty),
        (if (.value | has("deletable")) and (.value.deletable == false) then "false" else "true" end),
        ((.value.sizeBytes // 0) | tostring | nonempty)
      ]
    | @tsv
  ' 2>/dev/null) || {
    echo 'prune-xcode-daily: failed to extract runtimes; leaving runtimes untouched'
    failed=1
    return 0
  }

  [ -n "$runtime_rows" ] || return 0

  platforms=$(printf '%s\n' "$runtime_rows" | awk -F'\t' '$1 != "" && $1 != "-" { print $1 }' | sort -u)
  while IFS= read -r platform; do
    [ -n "$platform" ] || continue
    plat_rows=$(printf '%s\n' "$runtime_rows" | awk -F'\t' -v p="$platform" '$1 == p { print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 }')
    count=$(printf '%s\n' "$plat_rows" | awk 'NF > 0 { c++ } END { print c + 0 }')
    [ "$count" -ge 2 ] || continue

    bad_row=0
    while IFS=$'\t' read -r id ver rt_id deletable size_bytes; do
      [ -n "$id" ] && [ "$id" != - ] || { bad_row=1; break; }
      if ! grep -Eq '^[0-9]+(\.[0-9]+)*$' <<< "$ver"; then
        bad_row=1
        break
      fi
    done <<< "$plat_rows"
    if [ "$bad_row" = 1 ]; then
      echo "skip runtimes for $platform: malformed version or identifier"
      failed=1
      continue
    fi

    sorted_rows=$(printf '%s\n' "$plat_rows" | sort_runtimes_by_version) || { failed=1; continue; }
    highest_ver=$(printf '%s\n' "$sorted_rows" | tail -n 1 | cut -f2)

    while IFS=$'\t' read -r id ver rt_id deletable size_bytes; do
      [ -n "$id" ] || continue
      if [ "$ver" = "$highest_ver" ]; then
        echo "keep runtime $platform $ver ($id) (newest)"
        continue
      fi
      if runtime_used_by_booted "$rt_id" "$id"; then
        echo "keep runtime $platform $ver ($id) (used by Booted simulator)"
        continue
      fi
      if [ "$deletable" = false ]; then
        echo "keep runtime $platform $ver ($id) (not deletable)"
        continue
      fi
      case "$size_bytes" in ''|*[!0-9]*) rt_kb=0 ;; *) rt_kb=$((10#$size_bytes / 1024)) ;; esac
      if [ "$dry" = 1 ]; then
        echo "[dry-run] would delete superseded runtime $platform $ver ($id) (${rt_kb} KB)"
        rt_count=$((rt_count + 1))
      elif "$xcrun_bin" simctl runtime delete "$id" >/dev/null 2>&1; then
        echo "deleted superseded runtime $platform $ver ($id) (${rt_kb} KB)"
        rt_count=$((rt_count + 1))
        freed_kb=$((freed_kb + rt_kb))
      else
        echo "failed to delete superseded runtime $platform $ver ($id)"
        failed=1
      fi
    done <<< "$sorted_rows"
  done <<< "$platforms"
}

require_xcode_idle || exit 0
prune_derived_data

if has_sim_env; then
  require_xcode_idle || exit "$failed"
  prune_simulators
  require_xcode_idle || exit "$failed"
  prune_runtimes
fi

if [ "$dry" = 1 ]; then
  echo "prune-xcode-daily: dry-run (derived_data=$dd_count, simulators=$sim_count, runtimes=$rt_count)"
  [ "$failed" = 0 ] || exit 1
  exit 0
fi

freed_gb=$(awk -v k="$freed_kb" 'BEGIN { printf "%.1fG", k / 1048576 }')
if [ "$failed" = 1 ]; then
  echo "prune-xcode-daily: failed (derived_data=$dd_count, simulators=$sim_count, runtimes=$rt_count, freed=$freed_gb)"
  exit 1
fi
echo "prune-xcode-daily: done (derived_data=$dd_count, simulators=$sim_count, runtimes=$rt_count, freed=$freed_gb)"
