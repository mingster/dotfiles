#!/usr/bin/env bash
# Health check of every configured fleet host, run twice a day (#2901, #2991). Read only on the hosts: it repairs nothing
# unless --auto-heal is given.
# Writes fleet-health-daily.json and fleet-health-daily.md, then prints one summary.
#
# Usage: fleet-health-check.sh [--tier fast|medium|deep] [--json | --md | --check] [--auto-heal] [--alert] [--out-dir <dir>] [--state <path>]
#   (no flag)        print one line per host and one per alert
#   --tier <t>       check tier: fast (5m), medium (60m), or deep (daily full, default)
#   --check          print only the P0 and P1 alerts, nothing when all is healthy
#   --json, --md     print that report
#   --auto-heal      one recovery pass per host with a recoverable finding, then a new check of that host
#   --alert          send deduplicated direct alerts / GitHub issues and recovery notices via script/lib/health-alert.py
#   --out-dir <dir>  where the two reports go (default ${XDG_STATE_HOME:-~/.local/state}/agent-team)
#   --state <path>   persistent alert, ssh-strike and heal-attempt state JSON (default <out-dir>/fleet-health-state.json)
# Exit 0 healthy (P2 notes allowed), 1 at least one P0 or P1 alert, 2 usage, config or write error.
#
# Levels: P0 host unreachable, or root disk under 50 GB free (per-host disk_p0_gb override supported). P1 root disk under
# 100 GB (per-host disk_p1_gb override supported, e.g. {"host_disk_thresholds": {"miniu": {"disk_p1_gb": 60}}} in
# fleet-config.json or FLEET_HEALTH_CONFIG), a failed, missing or older than
# 16 hours wrap-up-daily, a broken claude, agy, gh or codex login, a FAIL from check-fleet-host.sh (it covers
# orca_daemon_mismatch), a dead GitHub runner, an unreachable database, a reading that is missing, or a LaunchAgent in
# a crash loop. P2 high load, low free RAM, dead worktrees, dirty/detached/behind main checkouts or stale locks,
# orphan headless browsers, stale or corrupt host-telemetry.json (>15 min), unread secondary managed Claude accounts,
# a LaunchAgent that is not running whose last exit is not zero, a plist program that is not on disk, a plist with no
# Label, or a leftover disabled or bak file.
#
# --auto-heal runs script/fleet-health-heal.sh once on each host with a recoverable finding: a Claude account of another
# organization, at 99 percent or with no reading, a Node that is missing or not the pinned one, dead worktrees, LOW_DISK,
# a bad wrap-up-daily, orca_daemon_mismatch on an idle host, a dead runner. Each such host is then checked again, so the
# reports show the state after it. The JSON gets heals [{host, check, action, status, detail}] with status healed, failed
# or deferred, and the Markdown gets "## Auto-recovery".
#
# Hosts and repos: the first of FLEET_HEALTH_CONFIG, FLEET_PULL_CONFIG, ~/.claude/state/fleet-pull.config.json,
# ${AGENT_STATE_DIR:-~/agent-state}/fleet-pull.json and script/fleet-pull.config.json. This host is always added.
# Env:
#   FLEET_HEALTH_HOSTS       host names (space or comma separated) in place of the config's; nothing is added
#   FLEET_HEALTH_DB_PROBE    host:port targets every host must reach over TCP. Never a URL, never a password
#   FLEET_HEALTH_TIMEOUT     seconds allowed for one host (default 90)
#   FLEET_HEALTH_HEAL_TIMEOUT  seconds allowed for the recovery pass of one host (default 280). Two checks, the pass and
#                            the copy of the usage reading stay inside the 600 seconds Orca gives the automation
# Test seams: FLEET_HEALTH_SSH (ssh), FLEET_HEALTH_AGENTS_CMD (check-fleet-agents.py), FLEET_HEALTH_LOCAL_HOST (this
# host's name), FLEET_HEALTH_PATH (PATH of the probe), FLEET_HEALTH_USAGE_GATE (usage-gate.py),
# FLEET_HEALTH_AGY_SIGNIN (agy-signin.py), FLEET_HEALTH_LAUNCHCTL (launchctl),
# FLEET_HEALTH_ALERT_CMD (direct push alert command), FLEET_HEALTH_ALERT_CONFIG (alert config JSON),
# FLEET_HEALTH_GH (gh binary), FLEET_HEALTH_STATE (state JSON path),
# FLEET_HEALTH_TELEMETRY_PATH (host-telemetry.json path), FLEET_HEALTH_NOW (unix timestamp override).
#
# The same file is the probe: it is sent over ssh on stdin and run as `bash -s -- --probe <db targets> <repo>...`.
# The probe prints "<key> <value>" lines and never prints what a login command said, so no token leaves a host.
set -uo pipefail

# Runs a command with a time limit (macOS has no timeout command). Exit 142 is the time limit.
bounded() { perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }

probe_login() { # <name> <command>...: prints "login_<name> in|out|timeout|missing"
  local name=$1 state=out rc=0
  shift
  if ! command -v "$1" >/dev/null 2>&1; then
    state=missing
  else
    bounded 25 "$@" >/dev/null 2>&1 || rc=$?
    case "$rc" in 0) state="in" ;; 142) state="timeout" ;; esac
  fi
  echo "login_$name $state"
}

# Runs `claude auth status` once; emits login_claude (for existing check_claude) and sanitized claude_auth_* fields.
# Raw stdout/stderr never leave this function, so no token, cookie, email, or org identifier is printed.
probe_claude_auth() {
  local out errfile rc=0 state=out
  if ! command -v claude >/dev/null 2>&1; then
    printf '%s\n' "login_claude missing" "claude_auth_state missing"
    return 0
  fi
  errfile=$(mktemp 2>/dev/null || printf '/dev/null')
  out=$(bounded 25 claude auth status 2>"$errfile") || rc=$?
  case "$rc" in 0) state="in" ;; 142) state="timeout" ;; esac
  echo "login_claude $state"
  if [ "$rc" = 142 ]; then
    [ "$errfile" = /dev/null ] || rm -f "$errfile"
    echo "claude_auth_state timeout"
    return 0
  fi
  CLAUDE_AUTH_OUT="$out" CLAUDE_AUTH_RC="$rc" CLAUDE_AUTH_ERRFILE="$errfile" python3 -c '
import json, os, re

out = os.environ.get("CLAUDE_AUTH_OUT", "")
rc = os.environ.get("CLAUDE_AUTH_RC", "1")
errfile = os.environ.get("CLAUDE_AUTH_ERRFILE", "/dev/null")
err = ""
if errfile and errfile != "/dev/null":
    try:
        with open(errfile, errors="replace") as f:
            err = f.read(4096)
    except OSError:
        pass

KEYCHAIN_MISSING_RE = re.compile(
    r"item not found|could not be found|errsecitemnotfound|seckeychainsearchcopynext", re.I)
KEYCHAIN_LOCKED_RE = re.compile(
    r"user interaction is not allowed|errsecinteractionnotallowed"
    r"|keychain.{0,20}(?:locked|cannot be unlocked|not accessible)"
    r"|(?:cannot|could not|unable to|failed to)\s+(?:open|unlock|access)\s+(?:the\s+)?keychain"
    r"|ssh locked keychain", re.I)
METHOD_RE = re.compile(r"^[A-Za-z0-9._-]{1,40}$")
ISO_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$")

def is_keychain_locked(text):
    return bool(text) and not KEYCHAIN_MISSING_RE.search(text) and bool(KEYCHAIN_LOCKED_RE.search(text))

print(f"claude_auth_rc {rc}")
stripped = out.strip()
if not stripped:
    if rc == "0":
        print("claude_auth_state invalid_json")
    elif KEYCHAIN_MISSING_RE.search(err):
        print("claude_auth_state keychain_missing")
    elif is_keychain_locked(err):
        print("claude_auth_state keychain_locked")
    else:
        print("claude_auth_state error")
    raise SystemExit(0)

try:
    doc = json.loads(stripped)
except ValueError:
    if rc != "0" and (KEYCHAIN_MISSING_RE.search(stripped) or KEYCHAIN_MISSING_RE.search(err)):
        print("claude_auth_state keychain_missing")
    elif rc != "0" and (is_keychain_locked(stripped) or is_keychain_locked(err)):
        print("claude_auth_state keychain_locked")
    else:
        print("claude_auth_state invalid_json")
    raise SystemExit(0)

if not isinstance(doc, dict) or not isinstance(doc.get("loggedIn"), bool):
    print("claude_auth_state invalid_json")
    raise SystemExit(0)

logged_in = doc["loggedIn"]
method = doc.get("authMethod")
expires = doc.get("loginExpiresAt")
if logged_in and rc == "0":
    print("claude_auth_state in")
elif not logged_in:
    if KEYCHAIN_MISSING_RE.search(err):
        print("claude_auth_state keychain_missing")
    elif rc != "0" and is_keychain_locked(err):
        print("claude_auth_state keychain_locked")
    else:
        print("claude_auth_state out")
else:
    print("claude_auth_state error")

if isinstance(method, str) and METHOD_RE.fullmatch(method.strip()):
    print(f"claude_auth_method {method.strip()}")
if isinstance(expires, str) and ISO_RE.fullmatch(expires.strip()):
    print(f"claude_auth_expires {expires.strip()}")
' 2>/dev/null || printf '%s\n' "claude_auth_rc $rc" "claude_auth_state error"
  [ "$errfile" = /dev/null ] || rm -f "$errfile"
}

# Runs `agy login --status` and `agy usage`; emits sanitized agy_login_* and agy_pool lines.
# Raw stdout/stderr never leave this function, so no token, cookie, or email address is printed.
probe_agy_auth() {
  local login_out usage_out errfile login_rc=0 usage_rc=0
  if ! command -v agy >/dev/null 2>&1; then
    printf '%s\n' "agy_login_state missing" "agy_usage_state missing"
    return 0
  fi
  errfile=$(mktemp 2>/dev/null || printf '/dev/null')
  login_out=$(bounded 25 agy login --status 2>"$errfile") || login_rc=$?
  if [ "$login_rc" = 142 ]; then
    echo "agy_login_state timeout"
  else
    AGY_LOGIN_OUT="$login_out" AGY_LOGIN_RC="$login_rc" AGY_ERRFILE="$errfile" python3 -c '
import os, re

out = os.environ.get("AGY_LOGIN_OUT", "")
rc = os.environ.get("AGY_LOGIN_RC", "1")
errfile = os.environ.get("AGY_ERRFILE", "/dev/null")
err = ""
if errfile and errfile != "/dev/null":
    try:
        with open(errfile, errors="replace") as f:
            err = f.read(4096)
    except OSError:
        pass

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
combined = ANSI_RE.sub("", (out + "\n" + err)).replace("\r", "\n")
text = " ".join(combined.split())
low = text.lower()
SIGNED_OUT_RE = re.compile(
    r"not signed in|signed out|please sign in|select login method"
    r"|authentication (?:failed|required|error)|login required|no active session"
    r"|keychain|user interaction is not allowed|seckeychain", re.I)
METHOD_RE = re.compile(r"\(([A-Za-z0-9 ._/-]{1,40})\)\.?\s*$")

print(f"agy_login_rc {rc}")
if rc == "0" and re.match(r"^signed in\b", ANSI_RE.sub("", out).strip(), re.I):
    print("agy_login_state in")
    m = METHOD_RE.search(ANSI_RE.sub("", out).strip())
    if m:
        print(f"agy_login_method {m.group(1).strip()}")
elif SIGNED_OUT_RE.search(low):
    print("agy_login_state out")
    hint = "keychain" if re.search(r"keychain|user interaction is not allowed|seckeychain", low) else "not_signed_in"
    print(f"agy_login_hint {hint}")
elif rc != "0":
    print("agy_login_state error")
else:
    print("agy_login_state unknown")
' 2>/dev/null || printf '%s\n' "agy_login_rc $login_rc" "agy_login_state error"
  fi
  usage_out=$(bounded 25 agy usage 2>"$errfile") || usage_rc=$?
  if [ "$usage_rc" = 142 ]; then
    echo "agy_usage_state timeout"
  else
    AGY_USAGE_OUT="$usage_out" AGY_USAGE_RC="$usage_rc" AGY_ERRFILE="$errfile" python3 -c '
import os, re

out = os.environ.get("AGY_USAGE_OUT", "")
rc = os.environ.get("AGY_USAGE_RC", "1")
errfile = os.environ.get("AGY_ERRFILE", "/dev/null")
err = ""
if errfile and errfile != "/dev/null":
    try:
        with open(errfile, errors="replace") as f:
            err = f.read(4096)
    except OSError:
        pass

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
ROW_TAB_RE = re.compile(r"^([^\t]+?)\t+([^\t]+?)\t+(\d+(?:\.\d+)?)%(?:\t+(.+))?$")
ROW_SPC_RE = re.compile(r"^(.+?)\s{2,}(.+?)\s{2,}(\d+(?:\.\d+)?)%(?:\s{2,}(.+))?$")
SIGNED_OUT_RE = re.compile(
    r"not signed in|signed out|please sign in|select login method"
    r"|authentication (?:failed|required|error)|login required|no active session"
    r"|keychain|user interaction is not allowed|seckeychain", re.I)
RESET_RE = re.compile(r"^[A-Za-z0-9:T+\-\s]{1,32}$")

def slug_pool(name):
    s = re.sub(r"\bmodels\b", "", name.lower()).strip()
    s = re.sub(r"\band\b", " ", s)
    s = re.sub(r"[^a-z0-9]+", "-", s).strip("-")
    return s[:24] or "pool"

def slug_win(name):
    low = name.lower()
    if "five hour" in low or "5 hour" in low or "5h" in low:
        return "5h"
    if "week" in low:
        return "wk"
    s = re.sub(r"\blimit\b|\bremaining\b", "", low).strip()
    s = re.sub(r"[^a-z0-9]+", "-", s).strip("-")
    return s[:16] or "quota"

pools = []
for raw_line in out.splitlines():
    seg = ANSI_RE.sub("", raw_line.split("\r")[-1]).strip()
    if not seg or seg.lower() == "quota:":
        continue
    m = ROW_TAB_RE.match(seg) or ROW_SPC_RE.match(seg)
    if not m:
        continue
    pool, win, pct, reset = m.group(1).strip(), m.group(2).strip(), m.group(3), (m.group(4) or "").strip()
    if reset and not RESET_RE.fullmatch(reset):
        reset = ""
    pools.append((slug_pool(pool), slug_win(win), pct, reset))

print(f"agy_usage_rc {rc}")
if pools:
    print("agy_usage_state ok")
    for p, w, pct, reset in pools:
        print(f"agy_pool {p}|{w}|{pct}|{reset}")
else:
    low = ANSI_RE.sub("", out + "\n" + err).lower()
    if SIGNED_OUT_RE.search(low):
        hint = "keychain" if re.search(r"keychain|user interaction is not allowed|seckeychain", low) else "not_signed_in"
        print("agy_usage_state out")
        print(f"agy_usage_hint {hint}")
    elif rc != "0":
        print("agy_usage_state error")
    else:
        print("agy_usage_state empty")
' 2>/dev/null || printf '%s\n' "agy_usage_rc $usage_rc" "agy_usage_state error"
  fi
  [ "$errfile" = /dev/null ] || rm -f "$errfile"
}

probe_resources() {
  local ram
  echo "load1 $(uptime | sed -E 's/.*load averages?: *//; s/[, ].*//')"
  echo "cores $(getconf _NPROCESSORS_ONLN)"
  if [ "$1" = Darwin ]; then
    ram=$(vm_stat | awk '/page size of/ { size = $8 } /^Pages (free|inactive|speculative):/ { n += $NF } END { if (size) printf "%d", n * size / 1048576 }')
  else
    ram=$(awk '$1 == "MemAvailable:" { printf "%d", $2 / 1024 }' /proc/meminfo)
  fi
  echo "ram_free_mb $ram"
  echo "disk_free_kb $(df -Pk / | awk 'NR == 2 { print $4 }')"
}

probe_memory() { # <uname -s>
  bounded 20 env \
    "MEM_OS=$1" \
    "MEM_SYSCTL=${FLEET_HEALTH_SYSCTL:-sysctl}" \
    "MEM_MP=${FLEET_HEALTH_MEMORY_PRESSURE:-memory_pressure}" \
    "MEM_VM=${FLEET_HEALTH_VM_STAT:-vm_stat}" \
    "MEM_MEMINFO=${FLEET_HEALTH_MEMINFO:-/proc/meminfo}" \
    "MEM_PS=${FLEET_HEALTH_PS:-${FLEET_PROBE_PS_CMD:-ps}}" \
    "MEM_XCRUN=${FLEET_HEALTH_XCRUN:-xcrun}" \
    "MEM_HG_DIR=${FLEET_HEALTH_HEAVY_GATE_DIR:-${HEAVY_GATE_STATE_DIR:-$HOME/.cache/heavy-gate}}" \
    python3 - <<'PY' 2>/dev/null
import json, os, re, shutil, subprocess

os_name = os.environ.get("MEM_OS", "")

def find_cmd(raw):
    if not raw:
        return None
    if os.path.sep in raw:
        return raw if (os.path.isfile(raw) and os.access(raw, os.X_OK)) else None
    return shutil.which(raw)

def run_cmd(cmd, timeout=5):
    try:
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace", timeout=timeout)
        return proc.returncode, proc.stdout or ""
    except (OSError, subprocess.TimeoutExpired):
        return 127, ""

def parse_swap_gb(text):
    m = re.search(r"\bused\s*=\s*([0-9]+(?:\.[0-9]+)?)\s*([KMGTP]?)", text or "", re.I)
    if not m:
        return None
    val = float(m.group(1))
    unit = (m.group(2) or "M").upper()
    scale = {"K": 1 / (1024 * 1024), "M": 1 / 1024, "G": 1.0, "T": 1024.0, "P": 1024.0 * 1024.0}
    return round(val * scale.get(unit, 1 / 1024), 1)

def pid_alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except ProcessLookupError:
        return False
    except OSError:
        return False

memfree_gb = memtotal_gb = mempct = swapused_gb = None
if os_name == "Darwin":
    sysctl_bin = find_cmd(os.environ.get("MEM_SYSCTL"))
    if sysctl_bin:
        rc, out = run_cmd([sysctl_bin, "-n", "hw.memsize"])
        if rc == 0 and out.strip().isdigit():
            memtotal_gb = round(int(out.strip()) / (1024 ** 3), 1)
        rc, out = run_cmd([sysctl_bin, "vm.swapusage"])
        if rc == 0:
            swapused_gb = parse_swap_gb(out)
    vm_bin = find_cmd(os.environ.get("MEM_VM"))
    if vm_bin:
        rc, out = run_cmd([vm_bin])
        if rc == 0:
            pm = re.search(r"page size of (\d+) bytes", out)
            if pm:
                page_size = int(pm.group(1))
                pages = sum(int(m.group(1)) for lbl in ("Pages free", "Pages inactive", "Pages speculative") if (m := re.search(r"^" + lbl + r":\s+(\d+)", out, re.M)))
                memfree_gb = round((pages * page_size) / (1024 ** 3), 1)
    mp_bin = find_cmd(os.environ.get("MEM_MP"))
    if mp_bin:
        rc, out = run_cmd([mp_bin, "-Q"])
        if rc == 0:
            m = re.search(r"free percentage:\s*([0-9]+(?:\.[0-9]+)?)%", out, re.I)
            if m:
                val = float(m.group(1))
                mempct = int(val) if val.is_integer() else round(val, 1)
else:
    try:
        with open(os.environ.get("MEM_MEMINFO") or "/proc/meminfo", encoding="utf-8") as fh:
            kv = {m.group(1): int(m.group(2)) for m in re.finditer(r"^([A-Za-z_]+):\s+(\d+)", fh.read(), re.M)}
        if kv.get("MemTotal", 0) > 0:
            memtotal_gb = round(kv["MemTotal"] / 1048576, 1)
            if "MemAvailable" in kv:
                memfree_gb = round(kv["MemAvailable"] / 1048576, 1)
                val = round((kv["MemAvailable"] * 100.0) / kv["MemTotal"], 1)
                mempct = int(val) if val.is_integer() else val
        if "SwapTotal" in kv and "SwapFree" in kv:
            swapused_gb = round(max(0, kv["SwapTotal"] - kv["SwapFree"]) / 1048576, 1)
    except OSError:
        pass

fseventsd_kb = 0
jvm_daemons = 0
gradle_active = False
xcode_active = False
ps_bin = find_cmd(os.environ.get("MEM_PS"))
if ps_bin:
    rc, out = run_cmd([ps_bin, "-awwxo", "pid=,rss=,args="])
    if rc == 0:
        self_pid = os.getpid()
        inspectors = {"grep", "egrep", "fgrep", "rg", "awk", "sed", "vim", "less", "cat"}
        non_jvm = inspectors | {"sh", "bash", "zsh", "python", "python3"}
        for ln in out.splitlines():
            parts = ln.split(None, 2)
            if len(parts) < 3 or not parts[0].isdigit() or int(parts[0]) == self_pid:
                continue
            rss_kb = int(parts[1]) if parts[1].isdigit() else 0
            args = parts[2].strip()
            if not args:
                continue
            exe_base = os.path.basename(args.split()[0])
            if exe_base in inspectors:
                continue
            if exe_base == "fseventsd":
                fseventsd_kb += rss_kb
            if re.search(r"(?:^|[\s/.])GradleWrapperMain(?:\s|$)", args):
                gradle_active = True
            if exe_base not in non_jvm and re.search(r"(?:^|[\s/.])(?:GradleDaemon|KotlinCompileDaemon)(?:\s|$)", args):
                jvm_daemons += 1
            if (
                exe_base in {"xcodebuild", "xctest", "build-and-test.sh"}
                or re.search(r"(?:^|[\s/])build-and-test\.sh(?:\s|$)", args)
                or re.search(r"(?:^|[\s/])xcodebuild(?:\s|$)", args)
                or re.search(r"(?:^|[\s/])simctl\s+(?:boot|install|launch|spawn|io|erase)\b", args)
            ):
                xcode_active = True

fseventsd_mb = fseventsd_kb // 1024
idle_jvm = 0 if gradle_active else jvm_daemons

booted_sims = 0
if os_name == "Darwin":
    xcrun_bin = find_cmd(os.environ.get("MEM_XCRUN"))
    if xcrun_bin:
        rc, out = run_cmd([xcrun_bin, "simctl", "list", "devices", "booted", "-j"])
        if rc == 0 and out.strip():
            try:
                devices = json.loads(out).get("devices") or {}
                for grp in devices.values():
                    if isinstance(grp, list):
                        booted_sims += sum(1 for d in grp if isinstance(d, dict) and str(d.get("state") or "").lower() == "booted")
            except (ValueError, AttributeError):
                pass
idle_sims = 0 if xcode_active else booted_sims

dead_slots = 0
hg_dir = os.environ.get("MEM_HG_DIR") or ""
if hg_dir and os.path.isdir(hg_dir):
    try:
        for entry in os.scandir(hg_dir):
            if not entry.name.startswith("slot-") or entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                continue
            pid_file = os.path.join(entry.path, "pid")
            if not os.path.isfile(pid_file):
                continue
            try:
                raw = open(pid_file, encoding="utf-8").read(32).strip()
            except OSError:
                continue
            if raw.isdigit() and int(raw) > 0 and not pid_alive(int(raw)):
                dead_slots += 1
    except OSError:
        pass

if memfree_gb is not None:
    print(f"memfree_gb {memfree_gb:g}")
if memtotal_gb is not None:
    print(f"memtotal_gb {memtotal_gb:g}")
if mempct is not None:
    print(f"mempct {mempct:g}")
if swapused_gb is not None:
    print(f"swapused_gb {swapused_gb:g}")
print(f"fseventsd_mb {fseventsd_mb}")
print(f"idle_jvm_daemons {idle_jvm}")
print(f"gradle_wrapper_active {1 if gradle_active else 0}")
print(f"booted_simulators {booted_sims}")
print(f"idle_simulators {idle_sims}")
print(f"xcode_build_active {1 if xcode_active else 0}")
print(f"dead_heavy_gate_slots {dead_slots}")
print("memory_read 1")
PY
}

probe_wrap_up() {
  local log="$HOME/.orca/logs/wrap-up-daily.log"
  # The log moves to .1 when it grows, so the last round may be there. A Mac's scheduled run closes with a phase=end line;
  # a Linux timer run has only the round line of wrap-up.sh. The last one of either kind counts.
  cat "$log.1" "$log" 2>/dev/null | awk '
    / automation=wrap-up-daily / && / phase=end / {
      at = $1; code = ""
      for (i = 2; i <= NF; i++) if ($i ~ /^exit=[0-9]+$/) { code = substr($i, 6); break }
    }
    $2 == "wrap-up-daily" && $4 == "round" && ($5 == "ok:" || $5 == "failed:") { at = $1; code = ($5 == "ok:") ? 0 : 1 }
    END { if (at != "") print "wrap_end", at, code; else print "wrap_end none" }'
}

probe_worktrees() { # <dotfiles> <repo>...
  local dotfiles=$1 raw dir out rc
  shift
  for raw in "$@"; do
    dir=${raw/#\~\//$HOME/}
    [ -e "$dir/.git" ] || continue
    rc=0
    out=$(bounded 45 bash "$dotfiles/script/check-stale-worktrees.sh" "$dir" 2>/dev/null) || rc=$?
    case "$rc" in
      0 | 1) echo "worktrees $(printf '%s' "$out" | grep -c .)" ;;
      *) echo "worktrees unreadable" ;;
    esac
  done
}

# Read-only repo and state-lock hygiene check (#3084). Never runs git reset, git clean, git stash, or any write.
probe_repo_hygiene() { # <repo>...
  bounded 35 python3 - "${FLEET_HEALTH_NOW:-}" "$@" <<'PY' 2>/dev/null
import fcntl, os, re, shutil, stat, subprocess, sys, time

STALE_LOCK_S = 30 * 60
PID_RE = re.compile(r"^\s*(?:pid\s*=\s*)?(\d+)\s*$")
PERMANENT_FLOCK_NAMES = frozenset({"antigravity-switch.lock"})

now_raw = sys.argv[1]
try:
    now_ts = float(now_raw) if now_raw else time.time()
except ValueError:
    now_ts = time.time()

git_bin = shutil.which("git")
repos_checked = 0
git_missing_emitted = False
seen_repos = set()


def run_git(repo_dir, args, timeout=8):
    try:
        res = subprocess.run(
            [git_bin, "--no-optional-locks", "-C", repo_dir, *args],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            errors="replace",
            timeout=timeout,
        )
        return res.stdout, res.returncode
    except (OSError, subprocess.TimeoutExpired):
        return "", 124


def resolve_git_dir(repo_dir, git_entry):
    if os.path.isdir(git_entry):
        return git_entry
    if os.path.isfile(git_entry):
        try:
            with open(git_entry, encoding="utf-8", errors="replace") as fh:
                first = fh.readline(1024).strip()
            if first.lower().startswith("gitdir:"):
                raw_gd = first.split(":", 1)[1].strip()
                if raw_gd:
                    return raw_gd if os.path.isabs(raw_gd) else os.path.normpath(os.path.join(repo_dir, raw_gd))
        except OSError:
            return None
    return None


def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except ProcessLookupError:
        return False
    except OSError:
        return False


def is_flock_held(path):
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
    except OSError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except BlockingIOError:
        return True
    except OSError:
        return False
    finally:
        os.close(fd)


def read_pid_file(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read(64)
    except OSError:
        return None
    m = PID_RE.match(text)
    if not m:
        return None
    val = int(m.group(1))
    return val if val > 0 else None


for raw in sys.argv[2:]:
    repo_dir = os.path.expanduser(raw)
    git_entry = os.path.join(repo_dir, ".git")
    if not os.path.exists(git_entry):
        continue
    real = os.path.realpath(repo_dir)
    if real in seen_repos:
        continue
    seen_repos.add(real)
    repo_name = os.path.basename(repo_dir.rstrip("/")) or raw

    git_dir = resolve_git_dir(repo_dir, git_entry)
    if git_dir:
        idx_lock = os.path.join(git_dir, "index.lock")
        try:
            st = os.lstat(idx_lock)
            age = now_ts - st.st_mtime
            if age > STALE_LOCK_S:
                print(f"repo_hygiene {repo_name}: stale .git/index.lock ({int(age // 60)}m old)")
        except OSError:
            pass

    has_head = os.path.exists(os.path.join(git_entry, "HEAD")) or os.path.isfile(git_entry)
    if not has_head:
        continue

    repos_checked += 1
    if not git_bin:
        if not git_missing_emitted:
            print("repo_hygiene git is not installed")
            git_missing_emitted = True
        continue

    inside, rc = run_git(repo_dir, ["rev-parse", "--is-inside-work-tree"])
    if rc != 0 or inside.strip() != "true":
        print(f"repo_hygiene {repo_name}: git repo unreadable")
        continue

    issues = []
    porcelain, rc = run_git(repo_dir, ["status", "--porcelain"])
    if rc != 0:
        issues.append("git status unreadable")
    elif porcelain.strip():
        issues.append("dirty")

    _, head_rc = run_git(repo_dir, ["symbolic-ref", "-q", "--short", "HEAD"], timeout=5)
    if head_rc != 0:
        issues.append("detached HEAD")

    target_ref = None
    target_label = None
    _, main_rc = run_git(repo_dir, ["rev-parse", "--verify", "-q", "origin/main"], timeout=5)
    if main_rc == 0:
        target_ref, target_label = "origin/main", "origin/main"
    else:
        _, up_rc = run_git(repo_dir, ["rev-parse", "--verify", "-q", "@{u}"], timeout=5)
        if up_rc == 0:
            target_ref, target_label = "@{u}", "upstream"
    if target_ref:
        behind_out, behind_rc = run_git(repo_dir, ["rev-list", "--count", f"HEAD..{target_ref}"], timeout=5)
        if behind_rc == 0 and behind_out.strip().isdigit():
            n = int(behind_out.strip())
            if n > 0:
                issues.append(f"behind {target_label} by {n}")

    if issues:
        print(f"repo_hygiene {repo_name}: {', '.join(issues)}")

lock_dirs_env = os.environ.get("FLEET_HEALTH_LOCK_DIRS", "")
if lock_dirs_env:
    raw_lock_dirs = [os.path.expanduser(d) for d in lock_dirs_env.split(":") if d]
else:
    xdg_state = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
    raw_lock_dirs = [
        os.path.join(xdg_state, "agent-team"),
        os.path.join(os.path.expanduser("~"), ".claude", "state"),
    ]

seen_lock_dirs = set()
for ldir in raw_lock_dirs:
    if not os.path.isdir(ldir):
        continue
    real_ldir = os.path.realpath(ldir)
    if real_ldir in seen_lock_dirs:
        continue
    seen_lock_dirs.add(real_ldir)
    scan_dirs = [ldir]
    try:
        for entry in os.scandir(ldir):
            if entry.is_dir(follow_symlinks=False) and not entry.name.endswith(".lock"):
                scan_dirs.append(entry.path)
    except OSError:
        continue
    for sdir in scan_dirs:
        try:
            entries = sorted(os.scandir(sdir), key=lambda e: e.name)
        except OSError:
            continue
        for entry in entries:
            name = entry.name
            if not name.endswith(".lock"):
                continue
            # Permanent flock sidecar files (*.json.lock) stay on disk across runs;
            # never flag them when unheld or merely because their creation mtime is old.
            if name.endswith(".json.lock"):
                continue
            path = entry.path
            try:
                st = os.lstat(path)
            except OSError:
                continue
            age = now_ts - st.st_mtime
            age_m = max(0, int(age // 60))
            if stat.S_ISDIR(st.st_mode):
                pid = read_pid_file(os.path.join(path, "pid"))
                if pid is not None:
                    if not pid_alive(pid):
                        detail = f"dead pid {pid}, {age_m}m old" if age_m >= 1 else f"dead pid {pid}"
                        print(f"repo_hygiene {name}: stale lock dir ({detail})")
                elif age > STALE_LOCK_S:
                    print(f"repo_hygiene {name}: stale lock dir ({age_m}m old)")
            elif stat.S_ISREG(st.st_mode):
                if is_flock_held(path):
                    continue
                if name in PERMANENT_FLOCK_NAMES and st.st_size == 0:
                    continue
                pid = read_pid_file(path)
                if pid is not None:
                    if not pid_alive(pid):
                        detail = f"dead pid {pid}, {age_m}m old" if age_m >= 1 else f"dead pid {pid}"
                        print(f"repo_hygiene {name}: stale lock ({detail})")
                elif age > STALE_LOCK_S:
                    print(f"repo_hygiene {name}: stale lock ({age_m}m old)")

print(f"repo_hygiene_repos {repos_checked}")
print("repo_hygiene_read 1")
PY
}

# A browser whose starter is gone: a headless or Playwright main process whose parent is PID 1 or the user's systemd.
probe_browsers() {
  ps -A -ww -o pid=,ppid=,args= | awk '
    { pid = $1; parent = $2; $1 = $2 = ""; args[pid] = $0; ppid[pid] = parent; seen = 1 }
    END {
      if (!seen) exit
      for (p in args) {
        if (args[p] !~ /--headless|ms-playwright/ || args[p] ~ /--type=/) continue
        if (ppid[p] == 1 || args[ppid[p]] ~ /systemd --user/) n++
      }
      print "orphan_browsers", n + 0
    }'
}

probe_runners() {
  local f dir procs
  procs=$(ps -A -ww -o args=)
  for f in "$HOME"/actions-runner*/.runner; do
    [ -f "$f" ] || continue
    dir=${f%/.runner}
    case "$procs" in
      *"$dir/bin"*/Runner.Listener*) echo "runner alive ${dir##*/}" ;;
      *) echo "runner dead ${dir##*/}" ;;
    esac
  done
  echo "runners_read 1"
}

probe_versions() {
  local tool version
  for tool in node bun git orca agy; do
    if command -v "$tool" >/dev/null 2>&1; then
      version=$(bounded 15 "$tool" --version 2>/dev/null | grep -Eo '[0-9]+(\.[0-9]+)+' | sed -n 1p)
      echo "version $tool ${version:-unreadable}"
    else
      echo "version $tool missing"
    fi
  done
}

# "node_pin agree|differ": the node of the home folder against the nodejs line of ~/.tool-versions. Only --auto-heal reads it.
probe_node_pin() {
  local pin
  pin=$(awk '$1 == "nodejs" { print $2; exit }' "$HOME/.tool-versions" 2>/dev/null)
  case "$pin" in '' | *[!0-9.]*) return 0 ;; esac
  case "$(cd "$HOME" && bounded 15 node --version 2>/dev/null)" in "v$pin") echo "node_pin agree" ;; *) echo "node_pin differ" ;; esac
}

# One field of `launchctl print` ("state", "runs", "last exit code", "properties").
launchagent_field() {
  printf '%s\n' "$1" | awk -F ' = ' -v k="$2" '$1 ~ "^[[:space:]]*" k "$" { print $2; exit }'
}

launchagent_program_exists() {
  case "$1" in
    */*) [ -e "$1" ] ;;
    *) command -v "$1" >/dev/null 2>&1 ;;
  esac
}

launchagent_is_fleet_health() {
  case "$1" in
    com.dotfiles.fleet-health-*) return 0 ;;
    *) return 1 ;;
  esac
}

# P1 is a crash loop. P2 is a failed job that is not running. A running job keeps an old non zero exit.
# com.dotfiles.fleet-health-* exits 1 whenever fleet health is degraded (not a crash); non-1 exits and signals still alert.
launchagent_classify() { # <label> <list status> <print text>
  local label=$1 status=$2 text=$3 state runs exitc sig props nruns nexit fail_desc=""
  state=$(launchagent_field "$text" state)
  runs=$(launchagent_field "$text" runs)
  exitc=$(launchagent_field "$text" "last exit code")
  exitc=${exitc%%:*} # launchctl names some codes: "78: EX_CONFIG"
  sig=$(launchagent_field "$text" "last terminating signal")
  case $sig in '' | 0 | none | "(none)") sig="" ;; esac
  props=$(launchagent_field "$text" properties | tr '|' ' ')
  case $runs in '' | *[!0-9]*) nruns=0 ;; *) nruns=$runs ;; esac
  nexit=0
  case $exitc in
    -[0-9]*)
      case ${exitc#-} in *[!0-9]*) ;; *) nexit=$exitc ;; esac ;;
    [0-9]*)
      case $exitc in *[!0-9]*) ;; *) nexit=$exitc ;; esac ;;
  esac
  if [ -z "$text" ]; then
    case $status in
      '' | 0 | -) return 0 ;;
      1)
        launchagent_is_fleet_health "$label" && return 0
        echo "launchagent P2 $label: exit 1"
        return 0 ;;
      -[0-9]*)
        case ${status#-} in *[!0-9]*) return 0 ;; esac
        echo "launchagent P2 $label: signal ${status#-}"
        return 0 ;;
      *[!0-9]*) return 0 ;;
    esac
    echo "launchagent P2 $label: exit $status"
    return 0
  fi
  if [ "$state" = "spawn scheduled" ]; then
    echo "launchagent P1 $label: crash loop, state spawn scheduled"
    return 0
  fi
  if [ "$state" != "running" ] && [ -n "$sig" ]; then
    fail_desc="signal $sig"
  elif [ "$state" != "running" ] && [ "$nexit" -lt 0 ]; then
    fail_desc="signal ${nexit#-}"
  elif [ "$nexit" -gt 0 ]; then
    if [ "$nexit" -ne 1 ] || ! launchagent_is_fleet_health "$label"; then
      fail_desc="exit $nexit"
    fi
  elif [ "$state" != "running" ] && [ -z "$exitc" ]; then
    case $status in
      -[0-9]*)
        case ${status#-} in *[!0-9]*) ;; *) fail_desc="signal ${status#-}" ;; esac ;;
    esac
  fi
  if [ -n "$fail_desc" ] && [ "$nruns" -ge 20 ]; then
    echo "launchagent P1 $label: crash loop, $fail_desc after $nruns runs"
    return 0
  fi
  case " $props " in
    *" keepalive "*)
      if [ "$state" != "running" ] && [ "$nruns" -ge 2 ]; then
        echo "launchagent P1 $label: crash loop, KeepAlive exited after $nruns runs"
        return 0
      fi
      ;;
  esac
  if [ -n "$fail_desc" ] && [ "$state" != "running" ]; then
    echo "launchagent P2 $label: $fail_desc"
  fi
}

launchagent_jobs() { # <launchctl> <uid>
  local cmd=$1 uid=$2 list pid status label print
  list=$(bounded 8 "$cmd" list 2>/dev/null) || { echo "launchagent P2 launchctl: list failed"; return 0; }
  [ -n "$list" ] || { echo "launchagent P2 launchctl: list failed"; return 0; }
  while read -r pid status label; do
    [ "$pid" = PID ] && continue
    [ -n "${label:-}" ] || continue
    case "$label" in com.apple.*) continue ;; esac
    print=$(bounded 5 "$cmd" print "gui/$uid/$label" 2>/dev/null) || print=""
    [ -n "$print" ] || print=$(bounded 5 "$cmd" print "user/$uid/$label" 2>/dev/null) || print=""
    launchagent_classify "$label" "$status" "$print"
  done <<< "$list"
}

# Prints "<label><tab><program>" for one plist, both empty when it cannot be read. plutil is only on a Mac.
# launchd accepts "--" inside an XML comment and the Python parser does not, so comments go first.
launchagent_plist() { # <file>
  bounded 8 python3 -c '
import plistlib, re, sys
try:
    with open(sys.argv[1], "rb") as f:
        data = f.read()
    if not data.startswith(b"bplist"):
        data = re.sub(rb"<!--.*?-->", b"", data, flags=re.S)
    job = plistlib.loads(data)
    program = job.get("Program") or (job.get("ProgramArguments") or [""])[0]
    fields = [v if isinstance(v, str) else "" for v in (job.get("Label"), program)]
except Exception:
    fields = ["", ""]
sys.stdout.buffer.write("\t".join(fields).encode() + b"\n")
' "$1" 2>/dev/null
}

launchagent_files() { # <LaunchAgents dir>
  local dir=$1 file base label program fields
  for file in "$dir"/*; do
    [ -e "$file" ] || continue
    base=${file##*/}
    case "$base" in
      com.apple.*) continue ;;
      *.disabled | *.bak | *.bak[!a-zA-Z]*) echo "launchagent P2 $base: leftover file" ;;
    esac
  done
  for file in "$dir"/*.plist; do
    [ -f "$file" ] || continue
    base=${file##*/}
    case "$base" in
      com.apple.* | *.disabled | *.bak | *.bak[!a-zA-Z]*) continue ;;
    esac
    fields=$(launchagent_plist "$file") || { echo "launchagent P2 python3: cannot read plist files"; return 0; }
    label=${fields%%$'\t'*} program=${fields#*$'\t'}
    if [ -z "$label" ]; then
      echo "launchagent P2 $base: no Label"
      continue
    fi
    case "$label" in com.apple.*) continue ;; esac
    [ -n "$program" ] || continue
    launchagent_program_exists "$program" || echo "launchagent P2 $label: program missing $program"
  done
}

# Read only. Never bootout, bootstrap, kickstart, or delete. com.apple.* is skipped. No osascript, no sfltool.
probe_launchagents() { # <uname -s>
  local dir=$HOME/Library/LaunchAgents cmd=${FLEET_HEALTH_LAUNCHCTL:-launchctl} found uid
  if [ "$1" != Darwin ] || [ ! -d "$dir" ] || ! command -v "$cmd" >/dev/null 2>&1; then
    printf '%s\n' "launchagents ok" "launchagents_read 1"
    return 0
  fi
  uid=$(id -u)
  found=$({ launchagent_jobs "$cmd" "$uid"; launchagent_files "$dir"; } | sort -u)
  if [ -z "$found" ]; then
    echo "launchagents ok"
  else
    printf '%s\n' "$found"
  fi
  echo "launchagents_read 1"
}

probe_support_bots() { # <dotfiles> <uname -s>
  local dotfiles=$1 os=$2 cfg=${SUPPORT_BOT_HEALTH_CONFIG:-$HOME/.config/agent-team/support-bot-health.json} out rc=0
  if [ ! -f "$cfg" ]; then
    printf '%s\n' "support_bots skip" "support_bots_read 1"
    return 0
  fi
  if [ ! -f "$dotfiles/script/support-bot-health.sh" ]; then
    printf '%s\n' "support_bot P2 support-bot-health.sh missing" "support_bots_read 1"
    return 0
  fi
  out=$(bounded 30 env SUPPORT_BOT_HEALTH_OS="$os" bash "$dotfiles/script/support-bot-health.sh" --if-configured --config "$cfg" --json 2>/dev/null) || rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 1 ]; then
    printf '%s\n' "support_bot P1 support-bot-health.sh failed (exit $rc) [heal_class=escalate]" "support_bots_read 1"
    return 0
  fi
  printf '%s\n' "$out" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    faults = [f for f in (data.get("faults") or []) if isinstance(f, dict) and f.get("kind") != "ai_quota"]
    if data.get("status") == "skipped":
        print("support_bots skip")
    elif not faults:
        print("support_bots ok")
    else:
        for f in faults:
            lvl = f.get("level") or "P1"
            kind = f.get("kind") or "check"
            target = f.get("target") or "unknown"
            detail = f.get("detail") or f.get("code") or "fault"
            hc = f.get("heal_class") or "escalate"
            print(f"support_bot {lvl} {kind}/{target}: {detail} [heal_class={hc}]")
except (ValueError, TypeError, AttributeError):
    print("support_bot P1 support-bot-health.sh returned invalid JSON [heal_class=escalate]")
' 2>/dev/null || echo "support_bot P1 support-bot-health.sh output unreadable [heal_class=escalate]"
  echo "support_bots_read 1"
}

probe_ai_quota() { # <dotfiles> <uname -s>
  local dotfiles=$1 os=$2 cfg=${SUPPORT_BOT_HEALTH_CONFIG:-$HOME/.config/agent-team/support-bot-health.json} out rc=0 args=(--check-ai-quota --json)
  if [ ! -f "$dotfiles/script/support-bot-health.sh" ]; then
    printf '%s\n' "ai_quota_skip no support-bot-health.sh on host" "ai_quota_read 1"
    return 0
  fi
  if [ -z "${SUPPORT_BOT_HEALTH_USAGE_GATE:-}" ] && [ ! -f "$dotfiles/script/usage-gate.py" ]; then
    printf '%s\n' "ai_quota_skip no usage-gate.py on host" "ai_quota_read 1"
    return 0
  fi
  [ ! -f "$cfg" ] || args+=(--config "$cfg")
  out=$(bounded 30 env SUPPORT_BOT_HEALTH_OS="$os" bash "$dotfiles/script/support-bot-health.sh" "${args[@]}" 2>/dev/null) || rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 1 ]; then
    printf '%s\n' "ai_quota_item P1|usage-gate|ai_quota_failed|escalate|support-bot-health.sh failed (exit $rc)" "ai_quota_read 1"
    return 0
  fi
  printf '%s\n' "$out" | python3 -c '
import json, sys
def san(v):
    return str(v).replace("|", "/").replace("\n", " ").replace("\r", " ").strip()
try:
    data = json.load(sys.stdin)
    items = [c for c in (data.get("checks") or []) if isinstance(c, dict) and c.get("kind") == "ai_quota"]
    if not items:
        print("ai_quota_skip no ai_quota checks returned")
    else:
        for c in items:
            lvl = san(c.get("level") or "P1")
            tgt = san(c.get("target") or "unknown")
            code = san(c.get("code") or "ok")
            hc = san(c.get("heal_class") or "none")
            detail = san(c.get("detail") or code)
            print(f"ai_quota_item {lvl}|{tgt}|{code}|{hc}|{detail}")
except (ValueError, TypeError, AttributeError):
    print("ai_quota_item P1|usage-gate|ai_quota_invalid_json|escalate|support-bot-health.sh returned invalid JSON")
' 2>/dev/null || echo "ai_quota_item P1|usage-gate|ai_quota_unreadable|escalate|support-bot-health.sh output unreadable"
  echo "ai_quota_read 1"
}

probe_telemetry() {
  local path=${FLEET_HEALTH_TELEMETRY_PATH:-${HOST_TELEMETRY_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team/host-telemetry.json}}
  if [ ! -e "$path" ]; then
    printf '%s\n' "telemetry_status missing" "telemetry_read 1"
    return 0
  fi
  bounded 8 python3 - "$path" "${FLEET_HEALTH_NOW:-}" <<'PY' 2>/dev/null || printf '%s\n' "telemetry_status corrupt"
import json, math, re, sys, time
from datetime import datetime

MAX_AGE = 15 * 60
FUTURE_SKEW = 60
SAFE_METHOD_RE = re.compile(r"^[A-Za-z0-9._-]{1,40}$")
SAFE_EMAIL_RE = re.compile(r"^[^\s@<>()]+@[^\s@<>()]+$")
SAFE_SUBJECT_RE = re.compile(r"^[A-Za-z0-9._:@|/+-]{1,128}$")
SECRET_LIKE_RE = re.compile(r"^(?:gh[a-z]_|github_pat_|sk-|xox[a-z]-|AKIA|AIza|ya29\.|1//|eyJ|bearer\s+)", re.I)
ISO_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$")

def parse_epoch(raw):
    if isinstance(raw, bool) or raw is None:
        return None
    if isinstance(raw, (int, float)):
        return float(raw) if math.isfinite(float(raw)) else None
    try:
        return datetime.fromisoformat(str(raw).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None

def tri(val, yes="in", no="out"):
    return yes if val is True else no if val is False else "unknown"

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict) or data.get("schema") != 1:
        raise ValueError("bad schema")
    ts = parse_epoch(data.get("generated_at_epoch"))
    if ts is None:
        ts = parse_epoch(data.get("generated_at"))
    if ts is None:
        raise ValueError("bad timestamp")
    now_ts = float(sys.argv[2]) if sys.argv[2] else time.time()
    age = int(now_ts - ts)
    status = "ok" if -FUTURE_SKEW <= age <= MAX_AGE else "stale"
    claude = data.get("claude") if isinstance(data.get("claude"), dict) else {}
    agy = data.get("agy") if isinstance(data.get("agy"), dict) else {}
    orca = data.get("orca") if isinstance(data.get("orca"), dict) else {}
    print(f"telemetry_status {status}")
    print(f"telemetry_age {age}")
    print(f"telemetry_epoch {int(ts)}")
    claude_state = "missing" if claude.get("installed") is False else tri(claude.get("logged_in"))
    print(f"telemetry_claude {claude_state}")
    used = claude.get("weekly_used_pct")
    if not isinstance(used, bool) and isinstance(used, (int, float)) and math.isfinite(float(used)):
        print(f"telemetry_claude_weekly_used {float(used):g}")
    method = claude.get("auth_method")
    if isinstance(method, str) and SAFE_METHOD_RE.match(method.strip()):
        print(f"telemetry_claude_method {method.strip()}")
    expires = claude.get("expires_at")
    if isinstance(expires, str) and ISO_RE.match(expires.strip()):
        print(f"telemetry_claude_expires {expires.strip()}")
    print(f"telemetry_agy {tri(agy.get('signed_in'))}")
    raw_email = agy.get("account_email")
    if isinstance(raw_email, str):
        em = raw_email.strip().lower()
        if em and len(em) <= 254 and not SECRET_LIKE_RE.search(em) and SAFE_EMAIL_RE.fullmatch(em):
            print(f"telemetry_agy_account_email {em}")
    raw_subject = agy.get("account_subject")
    if isinstance(raw_subject, str):
        sub = raw_subject.strip()
        if sub and not SECRET_LIKE_RE.search(sub) and SAFE_SUBJECT_RE.fullmatch(sub):
            print(f"telemetry_agy_account_subject {sub}")
    raw_key = agy.get("account_key")
    if isinstance(raw_key, str):
        tok = raw_key.strip()
        if tok and len(tok) <= 254 and not SECRET_LIKE_RE.search(tok):
            if "@" in tok:
                if SAFE_EMAIL_RE.fullmatch(tok.lower()):
                    print(f"telemetry_agy_account_key {tok.lower()}")
            elif SAFE_SUBJECT_RE.fullmatch(tok):
                print(f"telemetry_agy_account_key {tok}")
    raw_saved = agy.get("saved_account_keys")
    if isinstance(raw_saved, list):
        print("telemetry_agy_saved_accounts_known 1")
        seen_saved = set()
        for item in raw_saved:
            if not isinstance(item, str):
                continue
            tok = item.strip()
            if not tok or len(tok) > 254 or SECRET_LIKE_RE.search(tok):
                continue
            if "@" in tok:
                tok = tok.lower()
                if not SAFE_EMAIL_RE.fullmatch(tok):
                    continue
            elif not SAFE_SUBJECT_RE.fullmatch(tok):
                continue
            if tok not in seen_saved:
                seen_saved.add(tok)
                print(f"telemetry_agy_saved_account {tok}")
    pools = agy.get("pools") if isinstance(agy.get("pools"), dict) else {}
    for pname, entry in sorted(pools.items()):
        if not isinstance(entry, dict):
            continue
        safe_name = re.sub(r"[^a-z0-9-]+", "-", str(pname).lower()).strip("-")
        if not safe_name:
            continue
        for win_label, pct_key, reset_key in (
            ("wk", "weekly_remaining_pct", "weekly_resets_at"),
            ("5h", "five_hour_remaining_pct", "five_hour_resets_at"),
        ):
            pct = entry.get(pct_key)
            if isinstance(pct, bool) or not isinstance(pct, (int, float)) or not math.isfinite(float(pct)):
                continue
            reset = entry.get(reset_key)
            reset_txt = reset.strip() if isinstance(reset, str) and ISO_RE.match(reset.strip()) else ""
            print(f"agy_pool {safe_name}|{win_label}|{float(pct):g}|{reset_txt}")
    print(f"telemetry_orca {tri(orca.get('alive'), 'alive', 'down')}")
    pg = data.get("postgres")
    if isinstance(pg, dict) and pg.get("enabled") is True:
        print("telemetry_pg_enabled 1")
        print(f"telemetry_pg_ready {tri(pg.get('ready'), '1', '0')}")
        pct = pg.get("conn_used_pct")
        if not isinstance(pct, bool) and isinstance(pct, (int, float)) and math.isfinite(float(pct)):
            print(f"telemetry_pg_conn_pct {float(pct):g}")
        nb = pg.get("numbackends")
        if not isinstance(nb, bool) and isinstance(nb, int) and nb >= 0:
            print(f"telemetry_pg_numbackends {nb}")
        mc = pg.get("max_connections")
        if not isinstance(mc, bool) and isinstance(mc, int) and mc > 0:
            print(f"telemetry_pg_max_connections {mc}")
        print(f"telemetry_pg_conn_ok {'1' if pg.get('conn_ok') is True else '0'}")
        dkb = pg.get("disk_free_kb")
        if not isinstance(dkb, bool) and isinstance(dkb, (int, float)) and math.isfinite(float(dkb)) and dkb >= 0:
            print(f"telemetry_pg_disk_free_kb {int(dkb)}")
        dgb = pg.get("disk_free_gb")
        if not isinstance(dgb, bool) and isinstance(dgb, (int, float)) and math.isfinite(float(dgb)) and dgb >= 0:
            print(f"telemetry_pg_disk_free_gb {float(dgb):g}")
    sd = data.get("systemd")
    if isinstance(sd, dict) and isinstance(sd.get("units"), list) and sd["units"]:
        safe_unit_re = re.compile(r"^[A-Za-z0-9@._:-]{1,128}$")
        safe_state_re = re.compile(r"^[a-z0-9_-]{1,32}$")
        count = 0
        bad = []
        for entry in sd["units"]:
            if not isinstance(entry, dict):
                continue
            unit = str(entry.get("unit") or "").strip()
            if not safe_unit_re.match(unit):
                continue
            count += 1
            if entry.get("ok") is not True:
                raw_st = str(entry.get("active") or "unknown").strip().lower()
                st = raw_st if safe_state_re.match(raw_st) else "unknown"
                bad.append(f"{unit}:{st}")
        if count:
            print(f"telemetry_systemd_count {count}")
            print(f"telemetry_systemd_ok {'0' if bad else '1'}")
            for item in bad:
                print(f"telemetry_systemd_bad {item}")
    mem = data.get("memory")
    if isinstance(mem, dict):
        for k in ("memfree_gb", "memtotal_gb", "mempct", "swapused_gb"):
            v = mem.get(k)
            if not isinstance(v, bool) and isinstance(v, (int, float)) and math.isfinite(float(v)):
                print(f"telemetry_{k} {float(v):g}")
        for k in ("fseventsd_mb", "idle_jvm_daemons", "booted_simulators", "idle_simulators", "dead_heavy_gate_slots"):
            v = mem.get(k)
            if not isinstance(v, bool) and isinstance(v, int) and v >= 0:
                print(f"telemetry_{k} {v}")
        for k in ("gradle_wrapper_active", "xcode_build_active"):
            v = mem.get(k)
            if isinstance(v, bool):
                print(f"telemetry_{k} {1 if v else 0}")
        print("telemetry_memory_read 1")
except (OSError, ValueError, TypeError, AttributeError):
    print("telemetry_status corrupt")
PY
  echo "telemetry_read 1"
}

probe_host_check() { # <dotfiles> <db targets>
  local dotfiles=$1 target args=()
  for target in $2; do args+=(--probe-tcp "$target"); done
  bounded 45 bash "$dotfiles/script/check-fleet-host.sh" ${args[@]+"${args[@]}"} 2>/dev/null |
    grep -E '^(FAIL |PASS tcp |fleet-host-check: )' | sed 's/^/hostcheck /'
}

probe_orca_liveness() { # <dotfiles> <uname -s>
  local dotfiles=${1:-$HOME/dotfiles} os=${2:-$(uname -s)} lib out rc=0 orca_bin=${FLEET_ORCA_CMD:-orca}
  local cli_state=missing
  if command -v "$orca_bin" >/dev/null 2>&1; then
    if bounded 10 "$orca_bin" --version >/dev/null 2>&1; then
      cli_state=alive
    else
      cli_state=dead
    fi
  fi
  echo "orca_cli $cli_state"

  lib="$dotfiles/script/lib/orca-daemon.sh"
  if [ ! -f "$lib" ]; then
    echo "orca_probe_error missing orca-daemon.sh"
    return 0
  fi

  out=$(bounded 15 env \
    "FLEET_PROBE_OS=$os" \
    "FLEET_PROBE_PS_CMD=${FLEET_PROBE_PS_CMD:-ps}" \
    "FLEET_PROBE_LAUNCHCTL_CMD=${FLEET_PROBE_LAUNCHCTL_CMD:-launchctl}" \
    "FLEET_ORCA_SUPPORT_DIR=${FLEET_ORCA_SUPPORT_DIR:-$HOME/Library/Application Support/orca}" \
    "FLEET_ORCA_REMOTE_DIR=${FLEET_ORCA_REMOTE_DIR:-$HOME/.orca-remote}" \
    "FLEET_ORCA_SERVER_RELEASES_DIR=${FLEET_ORCA_SERVER_RELEASES_DIR:-$HOME/.orca/server/releases}" \
    "FLEET_ORCA_APP_PATH=${FLEET_ORCA_APP_PATH:-/Applications/Orca.app}" \
    bash -c '. "$1" && orca_liveness_report' _ "$lib" 2>/dev/null) || rc=$?
  if [ -n "$out" ]; then
    printf '%s\n' "$out"
  elif [ "$rc" = 142 ]; then
    echo "orca_probe_error orca_liveness_timeout"
  elif [ "$rc" != 0 ]; then
    echo "orca_probe_error orca_liveness_exit_$rc"
  fi

  if [ "$cli_state" = alive ]; then
    local peer_timeout="${FLEET_ORCA_PEER_TIMEOUT:-5}" peers_outer=15 peer_int=5
    case "$peer_timeout" in
      [0-9]*) peer_int=${peer_timeout%%.*} ;;
    esac
    if [ "$peer_int" -gt 5 ] 2>/dev/null; then
      peers_outer=$((peer_int + 10))
    fi
    out='' rc=0
    out=$(bounded "$peers_outer" env \
      "FLEET_ORCA_CMD=$orca_bin" \
      "FLEET_ORCA_PEER_TIMEOUT=$peer_timeout" \
      "FLEET_ORCA_EXPECTED_PEERS=${FLEET_ORCA_EXPECTED_PEERS:-}" \
      bash -c '. "$1" && orca_peers_report' _ "$lib" 2>/dev/null) || rc=$?
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
    elif [ "$rc" = 142 ]; then
      echo "orca_peers_error timeout"
    elif [ "$rc" != 0 ]; then
      echo "orca_peers_error exit_$rc"
    fi
  elif [ "$cli_state" = dead ]; then
    echo "orca_peers_error orca_cli_dead"
  fi
}

probe_fleet_watch() {
  local explicit="${FLEET_WATCH_LOG_PATH:-}"
  local log="${explicit:-$HOME/.orca/logs/fleet-watch.log}"
  local is_coord=0 conf want me
  if [ -n "$explicit" ]; then
    is_coord=1
  else
    conf="${AGENT_STATE_DIR:-$HOME/agent-state}/coordinator.conf"
    if [ -f "$conf" ]; then
      want=$(awk '$1 == "coordinator" { print tolower($2); exit }' "$conf" 2>/dev/null || true)
      me=${FLEET_HEALTH_LOCAL_HOST:-$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)}
      me=$(printf '%s' "${me%%.*}" | tr '[:upper:]' '[:lower:]')
      if [ -n "$want" ]; then
        [ "$want" = "$me" ] && is_coord=1
      elif [ -e "$log" ] || [ -e "$log.1" ]; then
        is_coord=1
      fi
    elif [ -e "$log" ] || [ -e "$log.1" ]; then
      is_coord=1
    fi
  fi
  if [ "$is_coord" != 1 ]; then
    printf '%s\n' "fleet_watch_status skip" "fleet_watch_read 1"
    return 0
  fi
  if [ ! -e "$log" ] && [ ! -e "$log.1" ]; then
    printf '%s\n' "fleet_watch_status missing" "fleet_watch_read 1"
    return 0
  fi
  bounded 8 python3 - "$log" "${FLEET_HEALTH_NOW:-}" <<'PY' 2>/dev/null || printf '%s\n' "fleet_watch_status unreadable"
import datetime as dt, sys, time

log_path, now_raw = sys.argv[1:3]
MAX_AGE_S = 15 * 60
FUTURE_SKEW_S = 60

def parse_ts(text):
    parsed = dt.datetime.fromisoformat(text.replace("Z", "+00:00"))
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)

newest = None
read_any = False
read_err = False
active_err = False
for path in (log_path + ".1", log_path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            read_any = True
            for line in fh:
                stamp, _, message = line.partition(" ")
                if message.startswith("pass ok "):
                    try:
                        ts = parse_ts(stamp)
                    except ValueError:
                        continue
                    if newest is None or ts > newest:
                        newest = ts
    except FileNotFoundError:
        continue
    except OSError:
        read_err = True
        if path == log_path:
            active_err = True

if active_err:
    print("fleet_watch_status unreadable")
    raise SystemExit(0)

if newest is None:
    print("fleet_watch_status unreadable" if (read_err or not read_any) else "fleet_watch_status no_pass_ok")
    raise SystemExit(0)

now_ts = float(now_raw) if now_raw else time.time()
age_s = int(now_ts - newest.timestamp())
if age_s < -FUTURE_SKEW_S:
    print("fleet_watch_status future_ts")
    print(f"fleet_watch_age {age_s}")
elif age_s >= MAX_AGE_S:
    print("fleet_watch_status stale")
    print(f"fleet_watch_age {age_s}")
else:
    print("fleet_watch_status ok")
    print(f"fleet_watch_age {age_s}")
PY
  echo "fleet_watch_read 1"
}

probe_main() { # [--tier fast|medium|deep] <db targets> <repo>...
  local tier=deep
  if [ "${1:-}" = --tier ]; then
    tier=${2:-deep}
    shift 2
  fi
  local db=$1 dotfiles=${FLEET_HEALTH_DOTFILES:-$HOME/dotfiles} os orca_dir part work shims
  shift
  export LC_ALL=C
  export PATH="${FLEET_HEALTH_PATH:-$HOME/.local/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH}"
  if [ -f "$dotfiles/script/lib/find-orca-dir.sh" ]; then
    # shellcheck source=script/lib/find-orca-dir.sh disable=SC1091
    . "$dotfiles/script/lib/find-orca-dir.sh"
    orca_dir=$(find_orca_dir)
    [ -z "$orca_dir" ] || PATH="$orca_dir:$PATH" # ahead of an old copy in ~/.local/bin
  fi
  # node comes from asdf on fleet hosts, and a scheduled run or plain ssh may start without the shims.
  shims="${ASDF_DATA_DIR:-$HOME/.asdf}/shims"
  [ -n "${FLEET_HEALTH_PATH:-}" ] || [ ! -d "$shims" ] || PATH="$shims:$PATH"
  os=$(uname -s)
  echo "os $os"
  local telemetry_file=${FLEET_HEALTH_TELEMETRY_PATH:-${HOST_TELEMETRY_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-team/host-telemetry.json}}
  local login_parts=("probe_login gh gh auth status" "probe_login codex codex login status")
  # Avoid probing the macOS login keychain over SSH when local host-telemetry.json is present.
  if [ ! -e "$telemetry_file" ]; then
    login_parts=(probe_claude_auth probe_agy_auth "${login_parts[@]}")
  fi
  # All parts run at once. Each prints in one write when it ends, so a slow part never costs the host the others.
  if [ "$tier" = fast ]; then
    for part in "probe_resources $os" probe_telemetry probe_fleet_watch; do
      # shellcheck disable=SC2086 # the parts above are fixed words
      { work=$($part 2>/dev/null); [ -z "$work" ] || printf '%s\n' "$work"; } &
    done
    { work=$(probe_orca_liveness "$dotfiles" "$os"); [ -z "$work" ] || printf '%s\n' "$work"; } &
    { work=$(probe_support_bots "$dotfiles" "$os"); [ -z "$work" ] || printf '%s\n' "$work"; } &
  elif [ "$tier" = medium ]; then
    for part in probe_runners probe_versions probe_node_pin; do
      # shellcheck disable=SC2086 # the parts above are fixed words
      { work=$($part 2>/dev/null); [ -z "$work" ] || printf '%s\n' "$work"; } &
    done
    { work=$(probe_worktrees "$dotfiles" "$@"); [ -z "$work" ] || printf '%s\n' "$work"; echo "worktrees_read 1"; } &
    { work=$(probe_repo_hygiene "$@"); [ -z "$work" ] || printf '%s\n' "$work"; } &
    { work=$(probe_host_check "$dotfiles" "$db"); [ -z "$work" ] || printf '%s\n' "$work"; } &
  else
    for part in "probe_resources $os" "probe_memory $os" probe_wrap_up probe_browsers probe_runners probe_versions probe_node_pin \
      "probe_launchagents $os" probe_telemetry \
      "${login_parts[@]}"; do
      # shellcheck disable=SC2086 # the parts above are fixed words
      { work=$($part 2>/dev/null); [ -z "$work" ] || printf '%s\n' "$work"; } &
    done
    { work=$(probe_orca_liveness "$dotfiles" "$os"); [ -z "$work" ] || printf '%s\n' "$work"; } &
    { work=$(probe_worktrees "$dotfiles" "$@"); [ -z "$work" ] || printf '%s\n' "$work"; echo "worktrees_read 1"; } &
    { work=$(probe_repo_hygiene "$@"); [ -z "$work" ] || printf '%s\n' "$work"; } &
    { work=$(probe_support_bots "$dotfiles" "$os"); [ -z "$work" ] || printf '%s\n' "$work"; } &
    { work=$(probe_ai_quota "$dotfiles" "$os"); [ -z "$work" ] || printf '%s\n' "$work"; } &
    { work=$(probe_host_check "$dotfiles" "$db"); [ -z "$work" ] || printf '%s\n' "$work"; } &
  fi
  wait
}

if [ "${1:-}" = --probe ]; then
  shift
  probe_main "$@" </dev/null
  exit 0
fi

usage() { sed -n '/^# Usage:/,/^# Exit /s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
die() { echo "fleet-health-check: $*" >&2; exit 2; }

view=summary
auto_heal=0
do_alert=0
tier=deep
out_dir=${XDG_STATE_HOME:-$HOME/.local/state}/agent-team
state_path=${FLEET_HEALTH_STATE:-}
while [ $# -gt 0 ]; do
  case "$1" in
    --json | --md | --check)
      [ "$view" = summary ] || die "use only one of --json, --md and --check"
      view=${1#--}; shift ;;
    --tier)
      [ -n "${2:-}" ] || die "--tier needs fast, medium or deep"
      case "$2" in fast | medium | deep) tier=$2 ;; *) die "--tier must be fast, medium or deep" ;; esac
      shift 2 ;;
    --auto-heal) auto_heal=1; shift ;;
    --alert) do_alert=1; shift ;;
    --out-dir)
      [ -n "${2:-}" ] || die "--out-dir needs a folder"
      out_dir=$2; shift 2 ;;
    --state)
      [ -n "${2:-}" ] || die "--state needs a path"
      state_path=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "fleet-health-check: unknown argument" >&2; usage >&2; exit 2 ;;
  esac
done
[ -n "$state_path" ] || state_path="$out_dir/fleet-health-state.json"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3 - "$here" "$view" "$out_dir" "$auto_heal" "$tier" "$do_alert" "$state_path" <<'PY'
import hashlib, importlib.util, json, math, os, re, shlex, socket, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime

HERE, VIEW, OUT_DIR = sys.argv[1:4]
AUTO_HEAL = sys.argv[4] == "1"
TIER = sys.argv[5]
DO_ALERT = sys.argv[6] == "1"
STATE_PATH = os.path.expanduser(sys.argv[7])
ENV = os.environ
DISK_P0_GB, DISK_P1_GB, WRAP_UP_MAX_HOURS = 50, 100, 16
CLAUDE_CEILING, PUBLISH_TIMEOUT = 99, 35
CLAUDE_AUTH_EXPIRY_WARN_DAYS, LOW_HEADROOM_PCT = 7, 10
LOAD_PER_CORE, RAM_MIN_GB = 2, 1
MEM_FREE_PCT_MIN, MEM_PRESSURE_PCT_MAX = 25, 35
MEM_PRESSURE_SWAP_GB, MEM_PRESSURE_FREE_GB = 6, 4
SWAP_USED_GB_HARD_MAX, SWAP_USED_GB_MAX, SWAP_ACTIVE_MEMPCT_MAX = 12, 8, 50
FSEVENTSD_MB_MAX = 4096
TELEMETRY_MAX_AGE_S = 900
SSH_DEBOUNCE_TICKS = 3
HISTORY_WINDOW_S = 7 * 86400
HISTORY_MAX_ENTRIES = 50
HOST_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._@-]*")
RUNNER_RE = re.compile(r"actions-runner[A-Za-z0-9._-]*")
TARGET_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]{1,5}")
EMAIL_RE = re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b")

_ha_path = os.path.join(HERE, "lib", "health-alert.py")
if not os.path.isfile(_ha_path):
    _ha_path = os.path.join(ENV.get("FLEET_HEALTH_DOTFILES") or os.path.expanduser("~/dotfiles"), "script", "lib", "health-alert.py")
if not os.path.isfile(_ha_path):
    print("fleet-health-check: missing script/lib/health-alert.py", file=sys.stderr)
    sys.exit(2)
_ha_spec = importlib.util.spec_from_file_location("health_alert", _ha_path)
ha = importlib.util.module_from_spec(_ha_spec)
_ha_spec.loader.exec_module(ha)


def die(text):
    print(f"fleet-health-check: {text}", file=sys.stderr)
    sys.exit(2)


def clean(text):
    """Report text: no secret, no control character, no dash as punctuation."""
    return ha.clean(text)


def now_epoch():
    raw = ENV.get("FLEET_HEALTH_NOW")
    if raw:
        try:
            return float(raw)
        except ValueError:
            die("FLEET_HEALTH_NOW must be a unix timestamp")
    return datetime.now().timestamp()


def now_iso():
    return ha.now_iso(now_epoch())


CONFIG_PATH = None


def load_config():
    """The fleet-pull config (hosts, repos), or {} when no file exists."""
    global CONFIG_PATH
    state = ENV.get("AGENT_STATE_DIR") or os.path.expanduser("~/agent-state")
    named = os.path.expanduser(ENV.get("FLEET_HEALTH_CONFIG") or ENV.get("FLEET_PULL_CONFIG") or "")
    paths = [named] if named else [
        os.path.expanduser("~/.claude/state/fleet-pull.config.json"),
        os.path.join(state, "fleet-pull.json"),
        os.path.join(HERE, "fleet-pull.config.json")]
    path = next((p for p in paths if os.path.isfile(p)), None)
    CONFIG_PATH = path
    if path is None:
        if named:
            die(f"no config file at {named}")
        return {}
    try:
        with open(path) as f:
            config = json.load(f)
    except (OSError, ValueError):
        die(f"cannot read {path} as JSON")
    if not isinstance(config, dict):
        die(f"{path} is not a JSON object")
    for key in ("hosts", "repos"):
        value = config.get(key, [])
        if not isinstance(value, list) or not all(isinstance(v, str) and v for v in value):
            die(f"{key} in {path} must be a list of names")
    return config


def positive_gb(value, default):
    """Positive finite GB threshold, else default."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return default
    fval = float(value)
    if not math.isfinite(fval) or fval <= 0:
        return default
    return int(fval) if fval.is_integer() else fval


def load_disk_thresholds(config):
    """Per-host (disk_p0_gb, disk_p1_gb) overrides keyed by lowercase host name."""
    sources = []
    named = ENV.get("FLEET_HEALTH_CONFIG") or ENV.get("FLEET_PULL_CONFIG")
    if not named:
        state = ENV.get("AGENT_STATE_DIR") or os.path.expanduser("~/agent-state")
        fc_path = os.path.join(state, "fleet-config.json")
        if os.path.isfile(fc_path):
            try:
                with open(fc_path, encoding="utf-8") as f:
                    fc = json.load(f)
                if isinstance(fc, dict):
                    sources.append(fc)
            except (OSError, ValueError) as exc:
                print(f"fleet-health-check: ignoring unreadable {fc_path}: {exc}", file=sys.stderr)
    sources.append(config)
    overrides = {}
    for src in sources:
        raw = src.get("host_disk_thresholds")
        if not isinstance(raw, dict):
            continue
        for host_name, entry in raw.items():
            if not isinstance(host_name, str) or not host_name or not isinstance(entry, dict):
                continue
            key = host_name.lower()
            cur_p0, cur_p1 = overrides.get(key, (DISK_P0_GB, DISK_P1_GB))
            if "disk_p0_gb" in entry:
                cur_p0 = positive_gb(entry.get("disk_p0_gb"), cur_p0)
            if "disk_p1_gb" in entry:
                cur_p1 = positive_gb(entry.get("disk_p1_gb"), cur_p1)
            overrides[key] = (cur_p0, cur_p1)
    return overrides


def disk_thresholds_for(host):
    """Return (disk_p0_gb, disk_p1_gb) for host, falling back to module defaults."""
    if not host:
        return DISK_P0_GB, DISK_P1_GB
    return HOST_DISK_THRESHOLDS.get(host.lower(), (DISK_P0_GB, DISK_P1_GB))


def words(value):
    return [w for w in re.split(r"[\s,]+", value or "") if w]


def run(cmd, timeout, stdin=None, env=None):
    """(stdout, exit code). The code is None at the time limit; stdout then holds what arrived."""
    out, rc = ha.run_cmd(cmd, timeout=timeout, stdin_text=stdin, env=env)
    return out, (None if rc == 124 else rc)


def is_local(host):
    return host.lower() == LOCAL.lower()


def run_on(host, name, args, timeout):
    """Run a script of this folder on the host, sent on stdin. Returns what run() returns."""
    with open(os.path.join(HERE, name)) as f:
        script = f.read()
    cmd = ["bash", "-s", "--", *args]
    if is_local(host):
        return run(cmd, timeout, script, {**ENV, "FLEET_HEALTH_DOTFILES": os.path.dirname(HERE)})
    remote = " ".join(shlex.quote(a) for a in cmd)
    return run([ENV.get("FLEET_HEALTH_SSH") or "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", host, remote],
               timeout, script)


def probe(host):
    """Run this script's --probe on the host. Returns (lines by key, problem or None)."""
    probe_args = ["--probe", *(["--tier", TIER] if TIER != "deep" else []), " ".join(DB_TARGETS), *REPOS]
    out, rc = run_on(host, "fleet-health-check.sh", probe_args, TIMEOUT)
    got = {}
    for line in out.splitlines():
        key, _, value = line.partition(" ")
        got.setdefault(key, []).append(value.strip())
    if "os" in got:
        return got, None
    if rc is None:
        return got, f"no answer over ssh within {TIMEOUT:g} seconds"
    if rc == 255:
        return got, "ssh could not connect"
    return got, f"ssh connected but the probe did not run (exit {rc})"


def run_helper(cmd_path, args, timeout):
    cmd = [sys.executable, cmd_path, *args] if cmd_path.endswith(".py") else [cmd_path, *args]
    return run(cmd, timeout)


def read_agents(host):
    """The claude and agy result of check-fleet-agents.py for one host, or None."""
    cmd = ENV.get("FLEET_HEALTH_AGENTS_CMD") or os.path.join(HERE, "check-fleet-agents.py")
    # Its own empty state folder keeps this run away from the throttle file fleet-watch uses, and it then publishes nothing.
    with tempfile.TemporaryDirectory() as state:
        out, _ = run([cmd, "--host", host, "--json", "--state", state], TIMEOUT)
    try:
        row = json.loads(out)["probed"][0]
        return row if isinstance(row["alerts"], list) else None
    except (ValueError, KeyError, IndexError, TypeError):
        return None


def read_usage_gate(host):
    """Sanitized Claude row from `usage-gate.py show --provider claude --json`, or None."""
    gate = ENV.get("FLEET_HEALTH_USAGE_GATE") or os.path.join(HERE, "usage-gate.py")
    out, rc = run_helper(gate, ["show", "--host", host, "--provider", "claude", "--json"], min(TIMEOUT, 30))
    if rc != 0 or not out.strip():
        return None
    try:
        data = json.loads(out)
    except ValueError:
        return None
    row = None
    if isinstance(data, list):
        row = next((r for r in data if isinstance(r, dict) and r.get("provider") == "claude"), None)
    elif isinstance(data, dict) and (data.get("provider") == "claude" or "verdict" in data):
        row = data
    if not isinstance(row, dict):
        return None
    verdict = row.get("verdict")
    if verdict not in ("allowed", "blocked", "unknown"):
        return None
    num = lambda k: float(row[k]) if isinstance(row.get(k), (int, float)) and not isinstance(row.get(k), bool) else None
    raw_reason = str(row.get("reason") or "")
    reason = clean(EMAIL_RE.sub("[redacted]", raw_reason))[:80] if raw_reason else ""
    paused = bool(row.get("paused")) or (verdict == "blocked" and "paused" in raw_reason.lower())
    raw_unread = row.get("unread")
    unread = []
    if isinstance(raw_unread, list):
        for acct in raw_unread:
            if isinstance(acct, str) and acct.strip():
                raw_tok = acct.strip()
                if EMAIL_RE.search(raw_tok):
                    unread.append("[redacted]")
                else:
                    tok = clean(raw_tok)
                    if tok:
                        unread.append("[redacted]" if tok == "[redacted]" else tok[:8])
    return {
        "verdict": verdict,
        "headroom": num("headroom"),
        "weekly_used": num("weekly_used"),
        "ceiling": num("ceiling"),
        "paused": paused,
        "reason": reason,
        "source": str(row.get("source") or ""),
        "carried": bool(row.get("carried")),
        "unread_accounts": unread,
    }


def own_fresh_usage(host, row):
    """True when a usage-gate row is this host's own fresh, non-carried, non-peer reading."""
    if not isinstance(row, dict) or row.get("verdict") not in ("allowed", "blocked"):
        return False
    if row.get("carried"):
        return False
    source = str(row.get("source") or "")
    if source.startswith("same-org-peer:"):
        return False
    return source.startswith("ssh:") or source.lower().endswith(f"/hosts/{host.lower()}/claude-rate-limits.json")


def usage_source_kind(host, row):
    """Classify a usage-gate row's provenance for messages without exposing raw source."""
    if not isinstance(row, dict):
        return "none"
    if row.get("carried"):
        return "carried"
    source = str(row.get("source") or "")
    if source.startswith("same-org-peer:"):
        return "peer"
    if own_fresh_usage(host, row):
        return "own"
    return "other"


def read_agy_unavailable(host):
    """True if agy-signin.py marks host unavailable, False if not, None on error."""
    cmd = ENV.get("FLEET_HEALTH_AGY_SIGNIN") or os.path.join(HERE, "agy-signin.py")
    _, rc = run_helper(cmd, ["unavailable", host], 15)
    if rc == 0:
        return True
    if rc == 1:
        return False
    return None


def publish_agy_quota(host, got):
    """Publish fresh per-host agy pool headroom from host-telemetry into usage-gate cache."""
    if got.get("telemetry_status") != ["ok"]:
        return False
    if not re.fullmatch(r"[A-Za-z0-9._-]+", host) or host in (".", ".."):
        return False
    ts_raw = (got.get("telemetry_epoch") or [""])[0]
    try:
        ts = int(float(ts_raw))
    except (TypeError, ValueError):
        return False
    t_agy = (got.get("telemetry_agy") or ["unknown"])[0]
    signed_in = True if t_agy == "in" else False if t_agy == "out" else None
    pools = {}
    for raw in got.get("agy_pool", []):
        pieces = raw.split("|", 3)
        if len(pieces) != 4:
            continue
        pname, win, pct_str, reset = pieces
        try:
            pct = float(pct_str)
        except ValueError:
            continue
        if not (0.0 <= pct <= 100.0):
            continue
        pct_val = int(pct) if pct.is_integer() else round(pct, 2)
        entry = pools.setdefault(pname, {})
        if win == "wk":
            entry["weekly_remaining_pct"] = pct_val
            if reset:
                entry["weekly_resets_at"] = reset
        elif win == "5h":
            entry["five_hour_remaining_pct"] = pct_val
            if reset:
                entry["five_hour_resets_at"] = reset
    state = ENV.get("USAGE_GATE_STATE") or os.path.expanduser("~/.claude/state/usage-gate")
    dest_dir = os.path.join(state, "hosts", host.lower())
    dest = os.path.join(dest_dir, "antigravity-quota.json")
    iso = datetime.fromtimestamp(ts).astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")
    if len(iso) >= 5 and iso[-5] in ("+", "-") and ":" not in iso[-5:]:
        iso = f"{iso[:-2]}:{iso[-2:]}"
    agy_email = (got.get("telemetry_agy_account_email") or [None])[0]
    if isinstance(agy_email, str) and agy_email.strip():
        agy_email = agy_email.strip().lower()
    else:
        agy_email = None
    agy_subject = (got.get("telemetry_agy_account_subject") or [None])[0]
    if isinstance(agy_subject, str) and agy_subject.strip():
        agy_subject = agy_subject.strip()
    else:
        agy_subject = None
    agy_key = agy_subject or agy_email or ((got.get("telemetry_agy_account_key") or [None])[0] or None)
    agy_block = {"signed_in": signed_in, "pools": pools}
    if agy_email is not None or agy_subject is not None or agy_key is not None:
        agy_block["account_email"] = agy_email
        agy_block["account_subject"] = agy_subject
        agy_block["account_key"] = agy_key
    payload = {
        "schema": 1,
        "host": host,
        "generated_at": iso,
        "generated_at_epoch": ts,
        "agy": agy_block,
    }
    try:
        os.makedirs(dest_dir, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=dest_dir, prefix=".antigravity-quota.")
        fd_owned = False
        try:
            os.chmod(tmp, 0o600)
            f = os.fdopen(fd, "w", encoding="utf-8")
            fd_owned = True
            with f:
                json.dump(payload, f, indent=2)
                f.write("\n")
            os.replace(tmp, dest)
        except OSError:
            if not fd_owned:
                try:
                    os.close(fd)
                except OSError:
                    pass
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        return True
    except OSError as exc:
        print(f"fleet-health-check: cannot write {dest}: {exc.strerror}", file=sys.stderr)
        return False


def sync_agy_unavailable(host, t_status, t_agy):
    """Auto-sync agy-unavailable.json from fresh host-telemetry signed_in status."""
    if t_status != "ok" or t_agy not in ("in", "out"):
        return
    cmd = ENV.get("FLEET_HEALTH_AGY_SIGNIN") or os.path.join(HERE, "agy-signin.py")
    action = "mark" if t_agy == "out" else "clear"
    _, rc = run_helper(cmd, [action, host], 15)
    if rc not in (0, 1):
        print(f"fleet-health-check: agy-signin {action} {host} failed (exit {rc})", file=sys.stderr)


def number(got, key):
    try:
        val = float(got[key][0])
        return val if math.isfinite(val) else None
    except (KeyError, ValueError, TypeError):
        return None


def check_resources(got, facts, host=None):
    load, cores, ram, disk = (number(got, k) for k in ("load1", "cores", "ram_free_mb", "disk_free_kb"))
    if load is None or not cores:
        yield "load", "P2", "load unreadable"
    else:
        facts.update(load1=load, cores=int(cores))
        yield "load", "P2" if load >= LOAD_PER_CORE * cores else "ok", f"load {load:g} on {cores:g} cores"
    if ram is None:
        yield "ram", "P2", "free RAM unreadable"
    else:
        facts["ram_free_gb"] = round(ram / 1024, 1)
        yield "ram", "P2" if ram < RAM_MIN_GB * 1024 else "ok", f"{ram / 1024:.1f} GB RAM free"
    if disk is None:
        yield "disk", "P1", "root disk free space unreadable"
        return
    free = disk / 1048576
    facts["disk_free_gb"] = round(free, 1)
    p0_gb, p1_gb = disk_thresholds_for(host)
    level = "P0" if free < p0_gb else "P1" if free < p1_gb else "ok"
    limit = p0_gb if level == "P0" else p1_gb
    yield "disk", level, f"{free:.1f} GB free" + ("" if level == "ok" else f", LOW_DISK under {limit} GB")


def check_memory(got, facts, host=None):
    """Evaluate per-host memory, swap, fseventsd, idle daemons/simulators, and dead heavy-gate slots."""
    prefix = "" if "memory_read" in got else "telemetry_"
    if f"{prefix}memory_read" not in got:
        return "skip", "memory probe did not finish"
    memfree_gb = number(got, f"{prefix}memfree_gb")
    memtotal_gb = number(got, f"{prefix}memtotal_gb")
    mempct = number(got, f"{prefix}mempct")
    swapused_gb = number(got, f"{prefix}swapused_gb")
    fseventsd_mb = int(number(got, f"{prefix}fseventsd_mb") or 0)
    idle_jvm = int(number(got, f"{prefix}idle_jvm_daemons") or 0)
    gradle_active = got.get(f"{prefix}gradle_wrapper_active", ["0"])[0] == "1"
    booted_sims = int(number(got, f"{prefix}booted_simulators") or 0)
    idle_sims = int(number(got, f"{prefix}idle_simulators") or 0)
    xcode_active = got.get(f"{prefix}xcode_build_active", ["0"])[0] == "1"
    dead_slots = int(number(got, f"{prefix}dead_heavy_gate_slots") or 0)

    facts["memory"] = {
        "memfree_gb": memfree_gb,
        "memtotal_gb": memtotal_gb,
        "mempct": mempct,
        "swapused_gb": swapused_gb,
        "fseventsd_mb": fseventsd_mb,
        "idle_jvm_daemons": idle_jvm,
        "gradle_wrapper_active": gradle_active,
        "booted_simulators": booted_sims,
        "idle_simulators": idle_sims,
        "xcode_build_active": xcode_active,
        "dead_heavy_gate_slots": dead_slots,
    }
    issues = []
    if mempct is not None and mempct < MEM_FREE_PCT_MIN:
        issues.append(f"mempct {mempct:g}% < {MEM_FREE_PCT_MIN}%")
    elif mempct is not None and mempct < MEM_PRESSURE_PCT_MAX:
        pressure_parts = []
        if swapused_gb is not None and swapused_gb >= MEM_PRESSURE_SWAP_GB:
            pressure_parts.append(f"swapused_gb {swapused_gb:g} >= {MEM_PRESSURE_SWAP_GB}")
        if memfree_gb is not None and memfree_gb < MEM_PRESSURE_FREE_GB:
            pressure_parts.append(f"memfree_gb {memfree_gb:g} < {MEM_PRESSURE_FREE_GB}")
        if pressure_parts:
            issues.append(f"mempct {mempct:g}% < {MEM_PRESSURE_PCT_MAX}% with {', '.join(pressure_parts)}")
    if swapused_gb is not None:
        if swapused_gb >= SWAP_USED_GB_HARD_MAX:
            issues.append(f"swapused_gb {swapused_gb:g} >= {SWAP_USED_GB_HARD_MAX}")
        elif swapused_gb >= SWAP_USED_GB_MAX and mempct is not None and mempct < SWAP_ACTIVE_MEMPCT_MAX:
            issues.append(
                f"swapused_gb {swapused_gb:g} >= {SWAP_USED_GB_MAX} with mempct {mempct:g}% < {SWAP_ACTIVE_MEMPCT_MAX}%"
            )
    if fseventsd_mb > FSEVENTSD_MB_MAX:
        target = host or "localhost"
        issues.append(f"fseventsd_mb {fseventsd_mb} > {FSEVENTSD_MB_MAX} (run: ssh -t {target} 'sudo killall fseventsd')")
    summary = (
        f"memfree_gb={memfree_gb if memfree_gb is not None else 'na'} "
        f"memtotal_gb={memtotal_gb if memtotal_gb is not None else 'na'} "
        f"mempct={f'{mempct:g}%' if mempct is not None else 'na'} "
        f"swapused_gb={swapused_gb if swapused_gb is not None else 'na'} "
        f"fseventsd_mb={fseventsd_mb} "
        f"idle_jvm_daemons={idle_jvm} "
        f"idle_simulators={idle_sims} "
        f"dead_heavy_gate_slots={dead_slots}"
    )
    if issues:
        return "P1", f"{'; '.join(issues)} ({summary})"
    return "ok", summary


def check_wrap_up(got, facts):
    if "wrap_end" not in got:
        return "P1", "the wrap-up-daily log could not be read"
    at, _, code = got["wrap_end"][0].partition(" ")
    if at == "none":
        return "P1", "no finished wrap-up-daily round in the log"
    try:
        hours = (datetime.now().astimezone() - datetime.strptime(at, "%Y-%m-%dT%H:%M:%S%z")).total_seconds() / 3600
    except ValueError:
        return "P1", "the time of the last wrap-up-daily round is unreadable"
    facts["wrap_up"] = {"exit": code, "ended_at": at, "age_hours": round(hours, 1)}
    detail = f"last wrap-up-daily exit={code}, {hours:.1f} hours ago"
    if hours > WRAP_UP_MAX_HOURS:
        return "P1", f"{detail}, stale over {WRAP_UP_MAX_HOURS} hours"
    return ("ok" if code == "0" else "P1"), detail


def check_worktrees(got, facts):
    if "worktrees_read" not in got:
        return "P2", "dead worktree check did not finish"
    counts = got.get("worktrees", [])
    dead = sum(int(c) for c in counts if c.isdigit())
    facts["dead_worktrees"] = dead
    detail = f"{dead} dead worktrees in {len(counts)} repos"
    if "unreadable" in counts:
        return "P2", f"{detail}, {counts.count('unreadable')} repos unreadable"
    return ("P2" if dead else "ok"), detail


def check_repo_hygiene(got, facts):
    """Medium/deep-tier check for dirty/detached/behind main checkouts and stale locks (P2)."""
    if "repo_hygiene_read" not in got:
        return "P2", "repo hygiene check did not finish"
    issues = [v for v in got.get("repo_hygiene", []) if v]
    repos_n = number(got, "repo_hygiene_repos")
    repos_count = int(repos_n) if repos_n is not None else 0
    facts["repo_hygiene"] = {"repos_checked": repos_count, "issues": issues}
    if issues:
        return "P2", "; ".join(issues)
    return "ok", f"clean ({repos_count} repos checked)" if repos_count else "clean"


def check_launchagents(got):
    """One launchagents row. Findings are 'P1 <label>: <reason>' lines from the probe."""
    if "launchagents_read" not in got:
        return "P2", "LaunchAgents check did not finish"
    rows = [v for v in got.get("launchagent", []) if v.startswith(("P1 ", "P2 "))]
    if not rows:
        return "ok", "OK"
    level = "P1" if any(v.startswith("P1 ") for v in rows) else "P2"
    return level, "; ".join(v.split(" ", 1)[1] for v in rows)


def check_support_bots(got):
    """One support_bots row; gracefully skipped when host has no config file."""
    if "support_bots_read" not in got:
        return "P2", "support-bot health check did not finish"
    if got.get("support_bots") == ["skip"]:
        return "skip", "no support-bot-health config on host"
    rows = [v for v in got.get("support_bot", []) if v.startswith(("P0 ", "P1 ", "P2 "))]
    if not rows:
        return "ok", "all configured support-bot checks pass"
    level = "P0" if any(v.startswith("P0 ") for v in rows) else "P1" if any(v.startswith("P1 ") for v in rows) else "P2"
    details = [re.sub(r"\s*\[heal_class=[^\]]+\]$", "", v.split(" ", 1)[1]) for v in rows]
    return level, "; ".join(details)


def check_ai_quota(got):
    """One ai_quota row summarizing AI provider headroom and blocks."""
    if "ai_quota_read" not in got:
        return "P2", "ai_quota check did not finish"
    if "ai_quota_skip" in got:
        return "skip", got["ai_quota_skip"][0]
    raw_items = got.get("ai_quota_item", [])
    if not raw_items:
        return "skip", "no ai_quota results"
    items = [p for raw in raw_items if len(p := raw.split("|", 4)) == 5]
    if not items:
        return "P2", "ai_quota output unreadable"
    level = (
        "P0" if any(lvl == "P0" for lvl, *_ in items)
        else "P1" if any(lvl == "P1" and code != "provider_paused" for lvl, _tgt, code, _hc, _d in items)
        else "ok"
    )
    details = [
        (f"{detail} (paused_handled)" if lvl == "P1" and code == "provider_paused" else detail)
        for lvl, _tgt, code, _hc, detail in items
    ]
    return level, "; ".join(details)


def check_browsers(got, facts):
    count = number(got, "orphan_browsers")
    if count is None:
        return "P2", "process list unreadable"
    facts["orphan_browsers"] = int(count)
    return ("P2" if count else "ok"), f"{count:g} orphan headless browsers"


def login(got, tool, command):
    """(level, detail) of a login the host itself reported."""
    state = got.get(f"login_{tool}", [""])[0]
    return {
        "in": ("ok", "logged in"),
        "out": ("P1", f"logged out: `{command}` failed on the host"),
        "timeout": ("P1", f"`{command}` hit its time limit"),
        "missing": ("P1", f"{tool} is not installed"),
    }.get(state, ("P1", f"no reading from `{command}`"))


TELEMETRY_MAX_AGE_SEC = 15 * 60


def parse_agy_pools(got):
    pools = []
    for raw in got.get("agy_pool", []):
        pieces = raw.split("|", 3)
        if len(pieces) != 4:
            continue
        pname, win, pct_str, reset = pieces
        try:
            pct = float(pct_str)
        except ValueError:
            continue
        if not math.isfinite(pct):
            continue
        pools.append({"pool": pname, "window": win, "remaining_pct": pct, "resets_at": reset or None})
    return pools


def agy_canonical_pool(pname):
    low = (pname or "").strip().lower()
    if not low:
        return ""
    if "claude" in low or "gpt" in low:
        return "claude"
    if "gemini" in low:
        tokens = set(re.split(r"[\s_-]+", low))
        if "flash" in tokens:
            return "gemini-flash"
        if tokens & {"pro", "neon", "helium"}:
            return "gemini-pro"
        return "gemini"
    return low


def pause_entry_active(entry, now_ts):
    raw = entry.get("until")
    if raw is None or isinstance(raw, bool):
        return False
    if isinstance(raw, (int, float)):
        val = float(raw)
        return math.isfinite(val) and val > now_ts
    if not isinstance(raw, str):
        return False
    text = raw.strip()
    if not text:
        return False
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", text):
        try:
            until_date = datetime.strptime(text, "%Y-%m-%d").date()
        except (ValueError, OverflowError, OSError):
            return False
        return datetime.fromtimestamp(now_ts).date() < until_date
    try:
        until_ts = datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
        return math.isfinite(until_ts) and until_ts > now_ts
    except (ValueError, OverflowError, OSError):
        pass
    try:
        val = float(text)
        return math.isfinite(val) and val > now_ts
    except ValueError:
        return False


def fleet_pauses_path():
    if "USAGE_GATE_FLEET_PAUSES" in ENV:
        raw = ENV["USAGE_GATE_FLEET_PAUSES"]
        return os.path.expanduser(raw) if raw else ""
    state_dir = ENV.get("AGENT_STATE_DIR") or os.path.expanduser("~/agent-state")
    return os.path.join(state_dir, "usage-gate-pauses.json")


def runtime_pauses_path():
    if "USAGE_GATE_RUNTIME_PAUSES" in ENV:
        raw = ENV["USAGE_GATE_RUNTIME_PAUSES"]
        return os.path.expanduser(raw) if raw else ""
    xdg = ENV.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(xdg, "agent-team", "usage-gate-runtime-pauses.json")


def read_active_agy_pauses_file(path, now_ts, include_local, account_keys=None):
    """Return (active_antigravity_targets, ok). Missing file -> (set(), True); corrupt -> (set(), False)."""
    if not path or not os.path.isfile(path):
        return set(), True
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return set(), False
    if isinstance(data, dict):
        entries = data.get("pauses", [])
    elif isinstance(data, list):
        entries = data
    else:
        return set(), False
    if not isinstance(entries, list):
        return set(), False
    out = set()
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        scope = entry.get("scope")
        is_fleet = isinstance(scope, str) and scope.strip().lower() == "fleet"
        if not include_local and not is_fleet:
            continue
        if not pause_entry_active(entry, now_ts):
            continue
        raw_akey = entry.get("account_key") or entry.get("account_subject") or entry.get("account_email")
        if isinstance(raw_akey, str) and raw_akey.strip():
            norm_akey = raw_akey.strip().lower() if "@" in raw_akey else raw_akey.strip()
            if not account_keys or norm_akey not in account_keys:
                continue
        provider = str(entry.get("provider") or "").strip().lower()
        if provider == "antigravity":
            pool = entry.get("pool")
            if isinstance(pool, str) and pool.strip():
                out.add(f"antigravity/{pool.strip().lower()}")
            else:
                out.add("antigravity")
        elif provider.startswith("antigravity/"):
            out.add(provider)
    return out, True


def paused_agy_pools(got, host=None):
    """Active paused Antigravity targets from this host's ai_quota probe and active pause files."""
    paused = set()
    for raw in got.get("ai_quota_item", []):
        parts = raw.split("|", 4)
        if len(parts) != 5:
            continue
        _lvl, tgt, code, _hc, _detail = parts
        if code == "runtime_pauses_corrupt":
            return set()
        if code == "provider_paused":
            t = tgt.strip().lower()
            if t == "antigravity" or t.startswith("antigravity/"):
                paused.add(t)
    now_ts = now_epoch()
    host_akeys = set()
    for kname in ("telemetry_agy_account_subject", "telemetry_agy_account_email", "telemetry_agy_account_key"):
        val = (got.get(kname) or [""])[0].strip()
        if val:
            host_akeys.add(val.lower() if "@" in val else val)
    fleet_set, fleet_ok = read_active_agy_pauses_file(fleet_pauses_path(), now_ts, include_local=True, account_keys=host_akeys or None)
    if not fleet_ok:
        return set()
    local_host = bool(host) and is_local(host)
    rt_set, rt_ok = read_active_agy_pauses_file(runtime_pauses_path(), now_ts, include_local=local_host, account_keys=host_akeys or None)
    if not rt_ok and local_host:
        return set()
    paused |= fleet_set | rt_set
    return paused


def agy_pool_is_paused(cpool, paused_targets):
    if not cpool or not paused_targets:
        return False
    if "antigravity" in paused_targets or f"antigravity/{cpool}" in paused_targets:
        return True
    if cpool in ("gemini-pro", "gemini-flash") and "antigravity/gemini" in paused_targets:
        return True
    if cpool == "gemini" and {"antigravity/gemini-pro", "antigravity/gemini-flash"} <= paused_targets:
        return True
    return False


def classify_agy_pools(pools, paused_targets):
    """Partition Antigravity pools into (unhandled_depleted, paused_handled_depleted, low_pools).
    A depleted pool is paused_handled only when covered by an active pause AND another pool is healthy."""
    by_cpool = {}
    for p in pools:
        by_cpool.setdefault(agy_canonical_pool(p["pool"]), []).append(p)
    healthy_cpools = {
        cpool for cpool, entries in by_cpool.items()
        if cpool and not agy_pool_is_paused(cpool, paused_targets)
        and all(e["remaining_pct"] > 0 for e in entries)
    }
    unhandled_depleted = []
    paused_depleted = []
    low = []
    for p in pools:
        cpool = agy_canonical_pool(p["pool"])
        label = f"{p['pool']} {p['window']}"
        pct = p["remaining_pct"]
        other_healthy = bool(healthy_cpools - {cpool})
        is_paused = agy_pool_is_paused(cpool, paused_targets)
        if pct <= 0:
            if is_paused and other_healthy:
                paused_depleted.append(label)
            else:
                unhandled_depleted.append(label)
        elif pct < LOW_HEADROOM_PCT:
            if not (is_paused and other_healthy):
                low.append(f"{label} ({pct:g}%)")
    return unhandled_depleted, paused_depleted, low


def check_telemetry(got, facts, host=None):
    """One telemetry row from ~/.local/state/agent-team/host-telemetry.json. Never raises on missing or corrupt data."""
    if "telemetry_read" not in got:
        return "P2", "telemetry_corrupt: telemetry probe did not finish"
    status = got.get("telemetry_status", ["missing"])[0]
    if status == "missing":
        return "skip", "telemetry_missing: host-telemetry.json not configured"
    if status == "corrupt":
        return "P2", "telemetry_corrupt: host-telemetry.json is invalid or unreadable"
    age = number(got, "telemetry_age")
    age_s = int(age) if age is not None else None
    age_min = round(age_s / 60, 1) if age_s is not None else None
    t_claude = got.get("telemetry_claude", ["unknown"])[0]
    t_agy = got.get("telemetry_agy", ["unknown"])[0]
    t_orca = got.get("telemetry_orca", ["unknown"])[0]
    facts["telemetry"] = {"status": status, "age_seconds": age_s, "claude": t_claude, "agy": t_agy, "orca": t_orca}
    if age_s is not None:
        facts["telemetry_age_s"] = age_s
    issues = []
    level = "ok"
    if status == "stale" or (age_s is not None and (age_s > TELEMETRY_MAX_AGE_SEC or age_s < -60)):
        age_text = f"{age_min:g}m old" if age_min is not None else "age unknown"
        if TIER != "fast":
            return "P2", f"telemetry_stale: host-telemetry.json is {age_text} (limit 15m)"
        level = "P2"
        issues.append(f"telemetry_stale: host-telemetry.json is {age_text} (limit 15m)")
    paused_dep = []
    if TIER == "fast":
        if t_agy == "out":
            level = "P1"
            issues.append("agy signed out")
        agy_pools = parse_agy_pools(got)
        paused_targets = paused_agy_pools(got, host) if t_agy == "in" else set()
        unhandled_dep, paused_dep, _ = classify_agy_pools(agy_pools, paused_targets)
        for dep in unhandled_dep:
            pname, _, win = dep.partition(" ")
            level = "P1"
            issues.append(f"agy pool {pname} ({win}) exhausted")
        if t_claude == "missing":
            level = "P1"
            issues.append("claude is not installed")
        elif t_claude == "out":
            level = "P1"
            issues.append("claude logged out")
        used_raw = (got.get("telemetry_claude_weekly_used") or [""])[0]
        try:
            if used_raw and float(used_raw) >= 100:
                level = "P1"
                issues.append("claude weekly quota exhausted")
        except ValueError:
            pass
        if issues:
            return level, "; ".join(issues)
    age_text = f"{age_min:g}m old" if age_min is not None else "fresh"
    paused_note = f", paused_handled: {', '.join(paused_dep)}" if paused_dep else ""
    return "ok", f"telemetry {age_text}, claude={t_claude}, agy={t_agy}, orca={t_orca}{paused_note}"


def check_claude(got, host, agents):
    t_status = got.get("telemetry_status", ["missing"])[0]
    t_claude = got.get("telemetry_claude", ["unknown"])[0]
    if t_status in ("ok", "stale"):
        if t_status == "ok" and t_claude == "missing":
            return "P1", "claude is not installed"
        if agents and "account_mismatch" in agents["alerts"]:
            return "P1", "account_mismatch: the usage reading belongs to another account than the other hosts, sign in again"
        if t_status == "stale":
            if t_claude == "in":
                return "ok", "last host-telemetry reports logged_in (telemetry_stale)"
            return "P2", f"telemetry_stale: last host-telemetry reported claude {t_claude}"
        if t_claude == "out":
            return "P1", "logged out: host-telemetry reports claude logged_in=false"
        if t_claude == "in":
            if agents is None:
                return "P1", "logged in via host-telemetry, usage gate check failed"
            gate = agents.get("claude") if isinstance(agents.get("claude"), dict) else {}
            verdict = gate.get("verdict")
            if verdict not in ("allowed", "blocked"):
                return "P1", "logged in via host-telemetry, usage gate has no reading (login expired or usage unreadable)"
            return "ok", f"logged in via host-telemetry, usage gate {verdict}"
        return "P2", "host-telemetry reports claude status unknown"
    if t_status == "corrupt":
        if agents and "account_mismatch" in agents["alerts"]:
            return "P1", "account_mismatch: the usage reading belongs to another account than the other hosts, sign in again"
        gate = agents.get("claude") if isinstance((agents or {}).get("claude"), dict) else {}
        if own_fresh_usage(host, gate):
            return "ok", f"telemetry_corrupt, fresh own usage gate {gate['verdict']}"
        return "P2", "telemetry_corrupt: claude login check skipped to avoid locked SSH keychain"
    level, detail = login(got, "claude", "claude auth status")
    if got.get("login_claude") == ["missing"]:
        return level, detail
    if agents is None:
        return "P1", f"{detail}, usage gate check failed"
    alerts, gate = agents["alerts"], agents.get("claude")
    gate = gate if isinstance(gate, dict) else {}
    if "account_mismatch" in alerts:
        return "P1", "account_mismatch: the usage reading belongs to another account than the other hosts, sign in again"
    verdict = gate.get("verdict")
    if verdict not in ("allowed", "blocked"):
        return "P1", f"{detail}, usage gate has no reading (login expired or usage unreadable)"
    # usage-gate.py names a reading from the host itself "ssh:<host> ...", and its cached copy by the host's own file. One
    # borrowed from another host is "same-org-peer:<other>" and proves nothing about this login.
    if got.get("login_claude") == ["out"] and got["os"] == ["Darwin"] and not is_local(host) \
            and own_fresh_usage(host, gate):
        # ssh cannot open a Mac's login keychain, so "logged out" proves nothing there. The host's own fresh reading does.
        return "ok", f"fresh usage reading from the host, usage gate {verdict} (ssh cannot read the Mac keychain)"
    return level, f"{detail}, usage gate {verdict}"


def check_claude_auth(got, host, usage_row, facts):
    """Detailed Claude CLI auth and usage-gate status without exposing tokens, cookies, emails, or org IDs."""
    t_status = got.get("telemetry_status", ["missing"])[0]
    if t_status in ("ok", "stale", "corrupt"):
        t_claude = got.get("telemetry_claude", ["unknown"])[0]
        method = got.get("telemetry_claude_method", [None])[0]
        expires = got.get("telemetry_claude_expires", [None])[0]
        state = t_claude if t_status in ("ok", "stale") else "unknown"
    else:
        state = got.get("claude_auth_state", [""])[0]
        method = got.get("claude_auth_method", [None])[0]
        expires = got.get("claude_auth_expires", [None])[0]
    rc = got.get("claude_auth_rc", ["?"])[0]
    remote_mac = got.get("os") == ["Darwin"] and not is_local(host)

    unread_accounts = list(usage_row.get("unread_accounts") or []) if usage_row else []
    unread_note = ""
    if unread_accounts:
        noun = "account" if len(unread_accounts) == 1 else "accounts"
        unread_note = f"{len(unread_accounts)} unread secondary {noun} ({', '.join(unread_accounts)})"

    info = {
        "state": state or "unknown",
        "logged_in": state == "in",
        "ssh_keychain_locked": False,
        "auth_method": method,
        "login_expires_at": expires,
        "expires_in_days": None,
        "usage_verdict": usage_row["verdict"] if usage_row else None,
        "headroom": usage_row["headroom"] if usage_row else None,
        "weekly_used": usage_row["weekly_used"] if usage_row else None,
        "paused": usage_row["paused"] if usage_row else False,
        "unread_accounts": unread_accounts,
    }
    facts["claude_auth"] = info

    def usage_note():
        if usage_row is None:
            return "warn", "usage gate unreadable"
        verdict = usage_row["verdict"]
        hr, used, ceiling = usage_row["headroom"], usage_row["weekly_used"], usage_row["ceiling"]
        used_txt = (f"{used:g}%/{ceiling:g}% used" if used is not None and ceiling is not None
                    else f"{used:g}% used" if used is not None else "")
        suffix = f", {unread_note}" if unread_note else ""
        if verdict == "blocked":
            if usage_row["paused"]:
                return "warn", f"paused ({usage_row['reason'] or 'usage gate blocked'}){suffix}"
            extra = f", {used_txt}" if used_txt else ""
            return "warn", f"usage gate blocked{extra}{suffix}"
        if verdict == "unknown":
            return "warn", f"usage gate unknown{suffix}"
        if hr is not None and hr < LOW_HEADROOM_PCT:
            extra = f" ({used_txt})" if used_txt else ""
            return "warn", f"low headroom {hr:g}%{extra}{suffix}"
        bits = []
        if hr is not None:
            bits.append(f"headroom {hr:g}%")
        if used_txt:
            bits.append(used_txt)
        if unread_note:
            return "warn", ", ".join([unread_note] + bits)
        return "ok", (", ".join(bits) if bits else "usage gate allowed")

    if t_status == "stale":
        if state == "in":
            if unread_note:
                return "P2", f"warn: {unread_note}, last host-telemetry reports logged_in (telemetry_stale)"
            return "ok", "last host-telemetry reports logged_in (telemetry_stale)"
        return "P2", f"telemetry_stale: last host-telemetry reported claude {state}"
    if t_status == "corrupt":
        if own_fresh_usage(host, usage_row):
            ulevel, unote = usage_note()
            lvl = "P2" if ulevel == "warn" else "ok"
            prefix = "warn: " if lvl == "P2" else ""
            return lvl, f"{prefix}telemetry_corrupt, fresh own usage reading, {unote}"
        return "P2", "telemetry_corrupt: claude_auth skipped to avoid locked SSH keychain"
    if t_status == "ok":
        if state == "missing":
            return "P1", "claude is not installed"
        if state == "out":
            return "P1", "logged out (host-telemetry reports logged_in=false)"
        if state != "in":
            return "P2", "host-telemetry reports claude status unknown"

    if state == "missing":
        return "P1", "claude is not installed"
    if state == "timeout":
        return "P1", "claude auth status hit its time limit"
    if state == "invalid_json":
        return "P1", "malformed claude auth status JSON"
    if state == "keychain_missing":
        return "P1", "claude credential not found in keychain"
    if state in ("out", "keychain_locked"):
        ulevel, unote = usage_note()
        if remote_mac and own_fresh_usage(host, usage_row):
            info["ssh_keychain_locked"] = True
            lvl = "P2" if ulevel == "warn" else "ok"
            prefix = "warn: " if lvl == "P2" else ""
            return lvl, f"{prefix}ssh locked keychain, {unote}"
        kind = usage_source_kind(host, usage_row)
        prov = {"peer": "same-org-peer reading", "carried": "carried reading"}.get(kind)
        if state == "keychain_locked":
            if remote_mac:
                detail = f"keychain locked, no own fresh reading ({prov}, {unote})" if prov else f"keychain locked, {unote}"
                return "P1", detail
            return "P1", "claude auth status failed (keychain error)"
        if prov:
            return "P1", f"logged out (loggedIn=false), {prov}, {unote}"
        return "P1", f"logged out (loggedIn=false), {unote}"
    if state != "in":
        return "P1", f"claude auth status failed (exit {rc})"

    label = f"logged in ({method})" if method else "logged in"
    parts, warns, fails = [label], [], []
    if expires:
        try:
            exp_dt = datetime.fromisoformat(expires[:-1] + "+00:00" if expires.endswith("Z") else expires)
            days_left = (exp_dt - datetime.now().astimezone()).total_seconds() / 86400
            info["expires_in_days"] = round(days_left, 1)
            if days_left <= 0:
                fails.append("login expired")
            elif days_left <= CLAUDE_AUTH_EXPIRY_WARN_DAYS:
                span = "under 1d" if days_left < 1 else f"{int(days_left)}d"
                warns.append(f"login expires in {span}")
            else:
                parts.append(f"expires in {int(days_left)}d")
        except ValueError:
            warns.append("login expiry unreadable")

    ulevel, unote = usage_note()
    if ulevel == "warn":
        warns.append(unote)
    else:
        parts.append(unote)

    if fails:
        return "P1", ", ".join(fails + warns + parts)
    if warns:
        return "P2", "warn: " + ", ".join(warns + parts)
    return "ok", ", ".join(parts)


def check_agy(got, agents):
    if "agy missing" in got.get("version", []):
        return "P1", "agy is not installed"
    t_status = got.get("telemetry_status", ["missing"])[0]
    t_agy = got.get("telemetry_agy", ["unknown"])[0]
    if t_status == "ok":
        if t_agy == "out":
            return "P1", "agy unusable: host-telemetry reports agy signed_in=false, run script/agy-signin-host.sh for it"
        if t_agy == "in":
            if agents is not None and agents.get("agy_usable") is False:
                return "P1", "agy unusable: the host is marked signed out, run script/agy-signin-host.sh for it"
            return "ok", "signed in via host-telemetry"
        return "P2", "host-telemetry reports agy status unknown"
    if t_status == "stale":
        if t_agy == "in":
            if agents is not None and agents.get("agy_usable") is False:
                return "P1", "agy unusable: the host is marked signed out, run script/agy-signin-host.sh for it"
            return "ok", "last host-telemetry reports signed_in (telemetry_stale)"
        return "P2", f"telemetry_stale: last host-telemetry reported agy {t_agy}"
    if t_status == "corrupt":
        if agents is not None and agents.get("agy_usable") is True:
            return "ok", "telemetry_corrupt, usable, no signed out mark"
        if agents is not None and agents.get("agy_usable") is False:
            return "P1", "agy unusable: the host is marked signed out, run script/agy-signin-host.sh for it"
        return "P2", "telemetry_corrupt: agy status unreadable"
    if agents is None or agents.get("agy_usable") is None:
        return "P1", "agy sign in check failed"
    if agents["agy_usable"] is not True:
        return "P1", "agy unusable: the host is marked signed out, run script/agy-signin-host.sh for it"
    return "ok", "usable, no signed out mark"


def check_agy_auth(got, host, marked_unavailable, facts):
    """Detailed Antigravity login and quota status; distinguishes SSH locked keychain from actual sign-out."""
    t_status = got.get("telemetry_status", ["missing"])[0]
    if t_status in ("ok", "stale", "corrupt"):
        login_state = got.get("telemetry_agy", ["unknown"])[0] if t_status in ("ok", "stale") else "unknown"
        method = "host-telemetry" if t_status in ("ok", "stale") else None
        usage_state = "ok" if got.get("agy_pool") else "unknown"
    else:
        login_state = got.get("agy_login_state", [""])[0]
        method = got.get("agy_login_method", [None])[0]
        usage_state = got.get("agy_usage_state", [""])[0]
    login_rc = got.get("agy_login_rc", ["?"])[0]
    usage_rc = got.get("agy_usage_rc", ["?"])[0]
    remote_mac = got.get("os") == ["Darwin"] and not is_local(host)

    pools = parse_agy_pools(got)
    summary = ", ".join(f"{p['pool']} {p['window']}={p['remaining_pct']:g}%" for p in pools)
    paused_targets = paused_agy_pools(got, host)
    depleted, paused_depleted, low = classify_agy_pools(pools, paused_targets)
    paused_note = f", paused_handled: {', '.join(paused_depleted)}" if paused_depleted else ""

    info = {
        "login_state": login_state or "unknown",
        "auth_method": method,
        "marked_unavailable": marked_unavailable,
        "ssh_keychain_locked": False,
        "usage_state": usage_state or "unknown",
        "pools": pools,
    }
    if paused_depleted:
        info["paused_handled"] = paused_depleted
    facts["agy_auth"] = info

    if t_status in ("ok", "stale", "corrupt"):
        if "agy missing" in got.get("version", []):
            return "P1", "agy is not installed"
        if marked_unavailable is True:
            extra = f", {summary}" if summary else ""
            return "P1", f"signed out (agy-signin marked unavailable){extra}"
        if t_status == "stale":
            if login_state == "in":
                return "ok", "last host-telemetry reports signed_in (telemetry_stale)"
            return "P2", f"telemetry_stale: last host-telemetry reported agy {login_state}"
        if t_status == "corrupt":
            return "P2", "telemetry_corrupt: agy_auth skipped to avoid locked SSH keychain"
        if login_state == "out":
            return "P1", "signed out (host-telemetry reports signed_in=false)"
        if login_state != "in":
            return "P2", "host-telemetry reports agy status unknown"
        if depleted:
            return "P1", f"signed in via host-telemetry, pool depleted: {', '.join(depleted)}, {summary}"
        if low:
            return "P2", f"warn: signed in via host-telemetry, low pool: {', '.join(low)}, {summary}{paused_note}"
        return "ok", (f"signed in via host-telemetry, {summary}{paused_note}" if summary else "signed in via host-telemetry")

    if login_state == "missing":
        return "P1", "agy is not installed"
    if login_state == "timeout":
        return "P1", "agy login --status hit its time limit"
    if marked_unavailable is True:
        extra = f", {summary}" if summary else ""
        return "P1", f"signed out (agy-signin marked unavailable){extra}"
    if login_state == "out":
        if remote_mac and marked_unavailable is False:
            info["ssh_keychain_locked"] = True
            note = "ssh locked keychain (not signed in over ssh, agy-signin not unavailable)"
            if depleted:
                return "P1", f"pool depleted: {', '.join(depleted)}, {note}"
            if low:
                return "P2", f"warn: low pool: {', '.join(low)}, {note}{paused_note}"
            return "ok", (f"{note}, {summary}{paused_note}" if summary else note)
        suffix = " (agy-signin check failed)" if marked_unavailable is None else ""
        extra = f", {summary}" if summary else ""
        return "P1", f"signed out{suffix}{extra}"
    if login_state != "in":
        return "P1", (f"agy login --status failed (exit {login_rc})" if login_state == "error"
                      else "agy login --status output unreadable")

    signed = f"signed in ({method})" if method else "signed in"
    if depleted:
        return "P1", f"{signed}, pool depleted: {', '.join(depleted)}, {summary}"
    if low:
        return "P2", f"warn: {signed}, low pool: {', '.join(low)}, {summary}{paused_note}"
    if usage_state == "ok" and summary:
        return "ok", f"{signed}, {summary}{paused_note}"
    if usage_state == "timeout":
        return "P2", f"warn: {signed}, agy usage hit its time limit"
    if usage_state == "out":
        if remote_mac and marked_unavailable is False:
            info["ssh_keychain_locked"] = True
            return "ok", f"{signed}, agy usage blocked by ssh locked keychain"
        return "P1", f"{signed}, agy usage reports signed out"
    if usage_state == "error":
        return "P2", f"warn: {signed}, agy usage failed (exit {usage_rc})"
    return "P2", f"warn: {signed}, agy usage unreadable"


def check_codex(got):
    if got.get("login_codex") == ["missing"]:
        return "skip", "codex is not installed"
    return login(got, "codex", "codex login status")


def check_host(got):
    """host_readiness, orca_daemon and db, all from check-fleet-host.sh."""
    lines = got.get("hostcheck", [])
    if not any(line.startswith("fleet-host-check: ") for line in lines):
        for name in ("host_readiness", "orca_daemon"):
            yield name, "P1", "check-fleet-host.sh gave no result"
    else:
        fails = [line[5:] for line in lines if line.startswith("FAIL ") and not line.startswith("FAIL tcp ")]
        daemon = [f.partition(": ")[2] for f in fails if f.startswith("orca-daemon: ")]
        other = [f for f in fails if not f.startswith("orca-daemon: ")]
        yield "host_readiness", "P1" if other else "ok", "; ".join(other) or "power, CLIs and slots.conf pass"
        yield "orca_daemon", "P1" if daemon else "ok", "; ".join(daemon) or "no mismatch or stale job"
    if not DB_TARGETS:
        yield "db", "skip", "FLEET_HEALTH_DB_PROBE is not set"
        return
    bad = [t for t in DB_TARGETS if f"PASS tcp {t}: reachable" not in lines]
    yield "db", "P1" if bad else "ok", (f"unreachable: {', '.join(bad)}" if bad else f"reachable: {', '.join(DB_TARGETS)}")


def check_toolchain(got, facts):
    versions = dict(v.partition(" ")[::2] for v in got.get("version", []))
    facts["versions"] = versions
    broken = [t for t in ("node", "bun", "git", "orca") if versions.get(t, "unreadable") in ("missing", "unreadable")]
    if broken:
        return "P1", "; ".join(f"{t} is not installed" if versions.get(t) == "missing"
                               else f"{t} does not run: `{t} --version` gives no version" for t in broken)
    return "ok", ", ".join(f"{t} {v}" for t, v in versions.items())


def check_runners(got, facts):
    if "runners_read" not in got:
        return "P1", "GitHub runner check did not finish"
    runners = dict(reversed(r.split(" ", 1)) for r in got.get("runner", []))
    facts["runners"] = runners
    if not runners:
        return "skip", "no GitHub runner configured"
    dead = [name for name, state in runners.items() if state == "dead"]
    if dead:
        return "P1", f"GitHub runner not running: {', '.join(dead)}"
    return "ok", f"{len(runners)} GitHub runners running"


PG_CONN_P1_PCT = 90.0
FLEET_WATCH_MAX_AGE_S = 15 * 60


def check_postgres(got, facts, host=None):
    """Evaluate Linux Postgres telemetry from host-telemetry.json without printing credentials."""
    if got.get("telemetry_pg_enabled") != ["1"]:
        return "skip", "postgres telemetry not configured"
    t_status = got.get("telemetry_status", ["missing"])[0]
    ready_raw = got.get("telemetry_pg_ready", ["unknown"])[0]
    conn_pct = number(got, "telemetry_pg_conn_pct")
    conn_ok = got.get("telemetry_pg_conn_ok", ["0"])[0] == "1"
    disk_gb = number(got, "telemetry_pg_disk_free_gb")
    if disk_gb is None:
        disk_kb = number(got, "telemetry_pg_disk_free_kb")
        if disk_kb is not None:
            disk_gb = round(disk_kb / 1048576, 1)
    nb = number(got, "telemetry_pg_numbackends")
    mc = number(got, "telemetry_pg_max_connections")
    facts["postgres"] = {
        "ready": True if ready_raw == "1" else False if ready_raw == "0" else None,
        "conn_used_pct": conn_pct,
        "numbackends": int(nb) if nb is not None else None,
        "max_connections": int(mc) if mc is not None else None,
        "disk_free_gb": disk_gb,
    }
    level = "ok"
    issues = []
    if ready_raw != "1":
        level = "P1"
        issues.append("pg_isready failed")
    elif not conn_ok or conn_pct is None:
        level = "P1"
        issues.append("connection slot utilization unreadable")
    elif conn_pct > PG_CONN_P1_PCT:
        level = "P1"
        issues.append(f"connection slots {conn_pct:g}% used (over {PG_CONN_P1_PCT:g}%)")
    if disk_gb is not None:
        p0_gb, p1_gb = disk_thresholds_for(host)
        if disk_gb < p0_gb:
            level = "P0"
            issues.append(f"PG data disk {disk_gb:.1f} GB free, LOW_DISK under {p0_gb} GB")
        elif disk_gb < p1_gb:
            if level != "P0":
                level = "P1"
            issues.append(f"PG data disk {disk_gb:.1f} GB free, LOW_DISK under {p1_gb} GB")
    if issues:
        return level, "; ".join(issues)
    if t_status == "stale":
        return "P2", "last postgres reading ok (telemetry_stale)"
    parts = ["pg_isready ok"]
    if conn_pct is not None:
        parts.append(f"slots {conn_pct:g}%")
    if disk_gb is not None:
        parts.append(f"data disk {disk_gb:.1f} GB free")
    return "ok", ", ".join(parts)


def check_systemd(got, facts):
    """Evaluate configured systemd timer/service health from host-telemetry.json."""
    count = number(got, "telemetry_systemd_count")
    if not count:
        return "skip", "no systemd units configured"
    t_status = got.get("telemetry_status", ["missing"])[0]
    bad = got.get("telemetry_systemd_bad", [])
    facts["systemd"] = {"units": int(count), "unhealthy": bad}
    if bad:
        return "P1", "systemd units unhealthy: " + ", ".join(bad)
    if t_status == "stale":
        return "P2", f"last reading ok for {int(count)} systemd unit(s) (telemetry_stale)"
    return "ok", f"{int(count)} systemd unit(s) healthy"


def check_fleet_watch(got, facts):
    """Tier 1 heartbeat check for coordinator fleet-watch.log (last pass ok under 15 minutes)."""
    if "fleet_watch_read" not in got:
        return "P1", "fleet-watch heartbeat probe did not finish"
    status = got.get("fleet_watch_status", ["missing"])[0]
    if status == "skip":
        return "skip", "not coordinator or no fleet-watch.log"
    age = number(got, "fleet_watch_age")
    age_s = int(age) if age is not None else None
    age_min = round(age_s / 60, 1) if age_s is not None else None
    facts["fleet_watch"] = {"status": status, "age_seconds": age_s}
    if status == "ok" and age_s is not None and age_s < FLEET_WATCH_MAX_AGE_S:
        return "ok", f"last pass ok {age_min:g}m ago"
    if status == "missing":
        return "P1", "fleet-watch.log is missing on coordinator"
    if status == "no_pass_ok":
        return "P1", "no pass ok line in fleet-watch.log"
    if status == "future_ts":
        return "P1", "fleet-watch.log newest pass ok timestamp is in the future"
    if status == "stale":
        age_text = f"{age_min:g}m old" if age_min is not None else "age unknown"
        return "P1", f"fleet-watch.log last pass ok is {age_text} (limit 15m)"
    if status == "unreadable":
        return "P1", "fleet-watch.log is unreadable"
    return "P1", f"fleet-watch.log unreadable ({status})"


def check_orca_liveness(got):
    """Orca CLI, app/daemon process, and paired peer liveness. Never reports ok on dead app or disconnected peer."""
    tel_orca = (got.get("telemetry_orca") or [""])[0]
    cli = (got.get("orca_cli") or [""])[0]
    issues = []
    if tel_orca == "down":
        issues.append("orca reported dead in host-telemetry.json")
    if cli == "dead":
        issues.append("orca --version failed")
    elif cli == "missing":
        issues.append("orca is not installed")
    for line in got.get("orca_app_dead", []):
        issues.append(f"Orca dead: {line}")
    for line in got.get("orca_probe_error", []):
        issues.append(f"Orca liveness probe error: {line}")
    for line in got.get("orca_peer_disconnected", []):
        peer, _, reason = line.partition(" ")
        issues.append(f"paired peer disconnected: {peer} ({reason or 'unknown'})")
    for line in got.get("orca_peers_error", []):
        issues.append(f"Orca peer check error: {line}")
    if issues:
        return "P1", "; ".join(issues)
    return "ok", "orca alive"


def check_all(host):
    """One host's report row."""
    if TIER == "deep":
        with ThreadPoolExecutor(max_workers=4) as pool:
            probing = pool.submit(probe, host)
            asking = pool.submit(read_agents, host)
            gating = pool.submit(read_usage_gate, host)
            agy_mark = pool.submit(read_agy_unavailable, host)
            (got, problem) = probing.result()
            agents = asking.result()
            usage_row = gating.result()
            agy_unavailable = agy_mark.result()
    else:
        got, problem = probe(host)
        agents = None
        usage_row = None
        agy_unavailable = None
    facts, rows = {}, []
    AGY_SAVED_ACCOUNTS.pop(host, None)
    if problem:
        rows.append(("ssh", "P0", f"unreachable: {problem}"))
    elif TIER == "fast":
        publish_agy_quota(host, got)
        if got.get("telemetry_status") in (["ok"], ["stale"]) and got.get("telemetry_agy_saved_accounts_known") == ["1"]:
            AGY_SAVED_ACCOUNTS[host] = set(got.get("telemetry_agy_saved_account", []))
        AGY_SYNC[host] = ((got.get("telemetry_status") or ["missing"])[0], (got.get("telemetry_agy") or ["unknown"])[0])
        rows.append(("ssh", "ok", "reachable"))
        rows += [r for r in check_resources(got, facts, host) if r[0] == "disk"]
        if "telemetry_memory_read" in got:
            rows.append(("memory", *check_memory(got, facts, host)))
        rows.append(("orca_liveness", *check_orca_liveness(got)))
        rows.append(("telemetry", *check_telemetry(got, facts, host)))
        rows.append(("postgres", *check_postgres(got, facts, host)))
        rows.append(("systemd", *check_systemd(got, facts)))
        rows.append(("fleet_watch", *check_fleet_watch(got, facts)))
        rows.append(("support_bots", *check_support_bots(got)))
    elif TIER == "medium":
        rows.append(("ssh", "ok", "reachable"))
        rows.append(("runners", *check_runners(got, facts)))
        rows.append(("toolchain", *check_toolchain(got, facts)))
        rows += check_host(got)
        rows.append(("worktrees", *check_worktrees(got, facts)))
        rows.append(("repo_hygiene", *check_repo_hygiene(got, facts)))
    else:
        publish_agy_quota(host, got)
        if got.get("telemetry_status") in (["ok"], ["stale"]) and got.get("telemetry_agy_saved_accounts_known") == ["1"]:
            AGY_SAVED_ACCOUNTS[host] = set(got.get("telemetry_agy_saved_account", []))
        rows.append(("ssh", "ok", "reachable"))
        rows += check_resources(got, facts, host)
        rows.append(("memory", *check_memory(got, facts, host)))
        rows.append(("wrap_up", *check_wrap_up(got, facts)))
        rows.append(("worktrees", *check_worktrees(got, facts)))
        rows.append(("repo_hygiene", *check_repo_hygiene(got, facts)))
        rows.append(("browsers", *check_browsers(got, facts)))
        rows.append(("launchagents", *check_launchagents(got)))
        rows.append(("support_bots", *check_support_bots(got)))
        rows.append(("ai_quota", *check_ai_quota(got)))
        rows.append(("telemetry", *check_telemetry(got, facts, host)))
        rows.append(("postgres", *check_postgres(got, facts, host)))
        rows.append(("systemd", *check_systemd(got, facts)))
        rows.append(("orca_liveness", *check_orca_liveness(got)))
        rows.append(("claude", *check_claude(got, host, agents)))
        rows.append(("claude_auth", *check_claude_auth(got, host, usage_row, facts)))
        rows.append(("agy", *check_agy(got, agents)))
        rows.append(("agy_auth", *check_agy_auth(got, host, agy_unavailable, facts)))
        rows.append(("gh", *login(got, "gh", "gh auth status")))
        rows.append(("codex", *check_codex(got)))
        rows += check_host(got)
        rows.append(("toolchain", *check_toolchain(got, facts)))
        rows.append(("runners", *check_runners(got, facts)))
    checks = [{"name": n, "level": level, "detail": clean(detail)} for n, level, detail in rows]
    RECOVERABLE[host] = {} if problem else recoverable(got, agents, facts, checks)
    return {"host": host, "status": status_of(checks), "reachable": problem is None, "facts": facts, "checks": checks}


def claude_reason(got, agents, level):
    """Why another Claude account may help this host, or None."""
    if (
        agents is None
        or got.get("login_claude") in (["missing"], ["timeout"])
        or (got.get("telemetry_status") == ["ok"] and got.get("telemetry_claude") == ["missing"])
    ):
        return None
    gate = agents.get("claude")
    gate = gate if isinstance(gate, dict) else {}
    if "account_mismatch" in agents["alerts"]:
        return "mismatch"
    if level == "P1":
        return "no-reading"
    used = gate.get("weekly_used")
    return "exhausted" if isinstance(used, (int, float)) and used >= CLAUDE_CEILING else None


def is_dirty_main_issue(issue):
    """True when a repo_hygiene finding reports a dirty main checkout (not a lock or detached-only issue)."""
    if not isinstance(issue, str) or ": " not in issue:
        return False
    _, _, rest = issue.partition(": ")
    return "dirty" in [part.strip() for part in rest.split(",")]


def has_dirty_main(facts):
    issues = (facts.get("repo_hygiene") or {}).get("issues") if isinstance(facts, dict) else None
    return isinstance(issues, list) and any(is_dirty_main_issue(i) for i in issues)


def recoverable(got, agents, facts, checks):
    """{check: arguments for fleet-health-heal.sh} for the findings it can work on."""
    row = {c["name"]: c for c in checks}
    alert = lambda name: name in row and row[name]["level"] in ("P0", "P1")
    found = {}
    if "claude" in row:
        reason = claude_reason(got, agents, row["claude"]["level"])
        if reason:
            found["claude"] = ["--claude-reason", reason]
    if "toolchain" in row and (facts.get("versions", {}).get("node") in ("missing", "unreadable") or got.get("node_pin") == ["differ"]):
        found["toolchain"] = []
    if alert("disk") and "disk_free_gb" in facts:
        found["disk"] = []
    if alert("memory"):
        found["memory"] = []
    if facts.get("dead_worktrees"):
        found["worktrees"] = []
    if "repo_hygiene" in row and has_dirty_main(facts):
        found["repo_hygiene"] = []
    if alert("wrap_up"):
        found["wrap_up"] = []
    if "orca_daemon" in row:
        pid = re.search(r"orca_daemon_mismatch \S+ \S+ (\d+)\.", row["orca_daemon"]["detail"])
        if pid:
            found["orca_daemon"] = ["--daemon-pid", pid[1]]
    dead = [name for name, state in facts.get("runners", {}).items() if state == "dead" and RUNNER_RE.fullmatch(name)]
    if dead:
        found["runners"] = [arg for name in dead for arg in ("--runner", name)]
    if "support_bots" in row and any(re.search(r"\[heal_class=(bootstrap|kickstart|recreate_terminal)\]$", v) for v in got.get("support_bot", [])):
        found["support_bots"] = []
    if any(len(p) == 5 and p[3] == "auto_pause_provider" for p in (raw.split("|", 4) for raw in got.get("ai_quota_item", []))):
        found["ai_quota"] = []
    return found


def heal_fingerprints_for(host, check, extra):
    """Return [(target, code, fp)] matching fleet-health-heal.sh for one recoverable check."""
    if check in ("support_bots", "ai_quota"):
        return []
    if check == "claude":
        reason = extra[1] if len(extra) >= 2 and extra[0] == "--claude-reason" else "no-reading"
        return [(check, reason, ha.fingerprint(host, "fleet", check, reason))]
    if check == "toolchain":
        return [(check, "node_pin", ha.fingerprint(host, "fleet", check, "node_pin"))]
    if check == "disk":
        return [(check, "low_disk", ha.fingerprint(host, "fleet", check, "low_disk"))]
    if check == "memory":
        return [(check, "memory_pressure", ha.fingerprint(host, "fleet", check, "memory_pressure"))]
    if check == "worktrees":
        return [(check, "dead_worktrees", ha.fingerprint(host, "fleet", check, "dead_worktrees"))]
    if check == "repo_hygiene":
        return [(check, "dirty_main", ha.fingerprint(host, "fleet", check, "dirty_main"))]
    if check == "wrap_up":
        return [(check, "wrap_up", ha.fingerprint(host, "fleet", check, "wrap_up"))]
    if check == "orca_daemon":
        pid = extra[1] if len(extra) >= 2 and extra[0] == "--daemon-pid" else "unknown"
        return [(check, f"pid_{pid}", ha.fingerprint(host, "fleet", check, f"pid_{pid}"))]
    if check == "runners":
        runners = [extra[i + 1] for i in range(len(extra) - 1) if extra[i] == "--runner"]
        return [(name, "runner_dead", ha.fingerprint(host, "fleet", name, "runner_dead")) for name in runners]
    return [(check, check, ha.fingerprint(host, "fleet", check, check))]


def heal_dirty_main(host):
    """Run fleet-pull.sh --host <local|host> once to rescue-then-reset a dirty main checkout (#3156)."""
    action = "rescue and reset dirty main checkout via fleet-pull.sh"
    pull_cmd = ENV.get("FLEET_HEALTH_PULL_CMD") or os.path.join(HERE, "fleet-pull.sh")
    if not os.path.isfile(pull_cmd):
        return {"host": host, "check": "repo_hygiene", "action": action, "status": "failed",
                "detail": "fleet-pull.sh is missing"}
    target = "local" if is_local(host) else host
    cmd = ["bash", pull_cmd, "--host", target] if pull_cmd.endswith(".sh") else [pull_cmd, "--host", target]
    pull_env = dict(ENV)
    if CONFIG_PATH:
        pull_env["FLEET_PULL_CONFIG"] = CONFIG_PATH
    out, rc = run(cmd, min(HEAL_TIMEOUT, 180), env=pull_env)
    if rc == 0:
        return {"host": host, "check": "repo_hygiene", "action": action, "status": "healed",
                "detail": "fleet-pull.sh completed"}
    if rc is None:
        return {"host": host, "check": "repo_hygiene", "action": action, "status": "failed",
                "detail": "fleet-pull.sh hit its time limit"}
    fail_lines = [ln.strip() for ln in out.splitlines() if ln.strip().startswith("fail ")]
    detail = clean(fail_lines[-1])[:120] if fail_lines else f"fleet-pull.sh exited {rc}"
    return {"host": host, "check": "repo_hygiene", "action": action, "status": "failed", "detail": detail}


def escalate_dirty_main_after_repair(hosts, heals):
    """Escalate repo_hygiene to P1 when a main checkout remains dirty after an auto-heal round (#3156)."""
    by_host = {}
    for h in heals:
        if h.get("check") == "repo_hygiene":
            by_host.setdefault(h["host"], []).append(h)
    for host_row in hosts:
        hname = host_row["host"]
        if not has_dirty_main(host_row.get("facts")):
            continue
        rh_heals = by_host.get(hname)
        if not rh_heals:
            continue
        ran_repair = any(item.get("status") != "escalate" for item in rh_heals)
        suffix = "still dirty after repair" if ran_repair else "repair skipped (already attempted or ledger unavailable)"
        for chk in host_row["checks"]:
            if chk["name"] == "repo_hygiene":
                chk["level"] = "P1"
                if suffix not in chk["detail"]:
                    chk["detail"] = clean(f"{chk['detail']}; {suffix}")
        host_row["status"] = status_of(host_row["checks"])


def share_reading(host, reason):
    """After an account switch: drop this host's cached reading of the other one and send it the coordinator's."""
    state = ENV.get("USAGE_GATE_STATE") or os.path.expanduser("~/.claude/state/usage-gate")
    try:
        os.unlink(os.path.join(state, "hosts", host.lower(), "claude-rate-limits.json"))
    except OSError:
        pass  # no cached reading
    if is_local(host):
        return ""
    if reason == "no-reading":
        # A sent reading looks like the host's own, so it would hide a login that is really gone.
        return ", no shared reading sent"
    gate = ENV.get("FLEET_HEALTH_USAGE_GATE") or os.path.join(HERE, "usage-gate.py")
    _, rc = run([gate, "publish", "--host", host], PUBLISH_TIMEOUT)
    return ", shared reading sent" if rc == 0 else ", the shared reading could not be sent"


def heal(host):
    """One bounded recovery pass on the host, atomically claiming each fp under flock before executing."""
    found = RECOVERABLE[host]
    to_heal = {}
    escalated = []
    claimed_fps = []
    ts = now_iso()
    for check, extra in found.items():
        if check in ("support_bots", "ai_quota"):
            to_heal[check] = extra
            continue
        fps = heal_fingerprints_for(host, check, extra)
        if check == "runners":
            pending = []
            for name, code, fp in fps:
                action = f"restart GitHub runner {name}"
                try:
                    claimed, prev = ha.claim_heal_attempt(
                        STATE_PATH,
                        fp,
                        {"kind": check, "target": name, "code": code, "action": action, "status": "in_progress", "detail": "claimed by active heal pass"},
                        attempted_at=ts,
                        host=host,
                        label="fleet-health-check",
                        prefix=".fleet-health-state.",
                    )
                except OSError as exc:
                    print(f"fleet-health-check: cannot lock/write heal ledger {STATE_PATH}: {exc.strerror}", file=sys.stderr)
                    escalated.append({"host": host, "check": check, "action": action,
                                      "status": "escalate", "detail": "heal ledger unavailable; cannot safely verify prior attempts"})
                    continue
                if claimed:
                    pending.append((name, code, fp))
                    claimed_fps.append(fp)
                else:
                    when = (prev or {}).get("attempted_at") or "earlier run"
                    escalated.append({"host": host, "check": check, "action": action,
                                      "status": "escalate", "detail": f"heal already attempted once at {when}; escalate"})
            if pending:
                to_heal[check] = [arg for name, _, _ in pending for arg in ("--runner", name)]
        elif fps:
            target, code, fp = fps[0]
            try:
                claimed, prev = ha.claim_heal_attempt(
                    STATE_PATH,
                    fp,
                    {"kind": check, "target": target, "code": code, "action": check, "status": "in_progress", "detail": "claimed by active heal pass"},
                    attempted_at=ts,
                    host=host,
                    label="fleet-health-check",
                    prefix=".fleet-health-state.",
                )
            except OSError as exc:
                print(f"fleet-health-check: cannot lock/write heal ledger {STATE_PATH}: {exc.strerror}", file=sys.stderr)
                escalated.append({"host": host, "check": check, "action": "escalate",
                                  "status": "escalate", "detail": "heal ledger unavailable; cannot safely verify prior attempts"})
                continue
            if claimed:
                claimed_fps.append(fp)
                to_heal[check] = extra
            else:
                when = (prev or {}).get("attempted_at") or "earlier run"
                escalated.append({"host": host, "check": check, "action": "escalate",
                                  "status": "escalate", "detail": f"heal already attempted once at {when}; escalate"})
        else:
            to_heal[check] = extra
    if not to_heal:
        return escalated, claimed_fps

    heals = list(escalated)
    if "repo_hygiene" in to_heal:
        del to_heal["repo_hygiene"]
        heals.append(heal_dirty_main(host))
    if not to_heal:
        return heals, claimed_fps

    args = ["--budget", str(HEAL_TIMEOUT), "--host", host, "--org", ORG]
    if is_local(host):
        args += ["--coordinator", "--state", STATE_PATH]
        args += [arg for fp in claimed_fps for arg in ("--claimed-fp", fp)]
    if set(to_heal) & {"disk", "worktrees", "wrap_up"}:
        args += [arg for repo in REPOS for arg in ("--repo", repo)]
    out, _ = run_on(host, "fleet-health-heal.sh", args + [arg for extra in to_heal.values() for arg in extra] + list(to_heal),
                    HEAL_TIMEOUT + 15)
    for line in out.splitlines():
        part = line.split("\t")
        if len(part) != 5 or part[0] != "heal" or part[1] not in to_heal or part[2] not in ("healed", "failed", "deferred", "escalate"):
            continue
        _, check, status, action, detail = part
        if check == "claude" and status == "healed":
            detail += share_reading(host, to_heal["claude"][1])
        heals.append({"host": host, "check": check, "action": clean(action), "status": status, "detail": clean(detail)})
    for check in to_heal:
        if not any(h["check"] == check for h in heals):
            heals.append({"host": host, "check": check, "action": "recovery pass", "status": "failed",
                          "detail": "the pass gave no result for this check"})
    return heals, claimed_fps


def record_fleet_heals(heals, heal_attempts, pre_recoverable, claimed_set):
    """Persist healed/failed attempts and release deferred claims that this run acquired."""
    changed = False
    ts = now_iso()
    finalized = set()
    for h in heals:
        host, check = h["host"], h["check"]
        if check in ("support_bots", "ai_quota"):
            continue
        extra = pre_recoverable.get(host, {}).get(check, [])
        fps = heal_fingerprints_for(host, check, extra)
        if check == "runners":
            runner_name = h["action"].split()[-1] if h["action"] else ""
            fps = [item for item in fps if item[0] == runner_name]
        if h["status"] in ("healed", "failed"):
            for target, code, fp in fps:
                ha.record_heal_attempt(
                    heal_attempts,
                    fp,
                    {"kind": check, "target": target, "code": code, "action": h["action"], "status": h["status"], "detail": h["detail"]},
                    attempted_at=ts,
                    host=host,
                )
                finalized.add(fp)
                changed = True
        elif h["status"] == "deferred":
            for _, _, fp in fps:
                if fp in claimed_set and fp not in finalized and fp in heal_attempts:
                    del heal_attempts[fp]
                    changed = True
    # Any claimed fp with no matching heal line (unexpected) is left as failed/recorded or released cleanly.
    for fp in claimed_set:
        if fp not in finalized and fp in heal_attempts:
            entry = heal_attempts[fp]
            if isinstance(entry, dict) and entry.get("status") == "in_progress":
                del heal_attempts[fp]
                changed = True
    return changed


def load_alert_config():
    named = ENV.get("FLEET_HEALTH_ALERT_CONFIG") or ""
    paths = [os.path.expanduser(named)] if named else [
        os.path.expanduser("~/.config/agent-team/fleet-health.json"),
        os.path.expanduser("~/.config/agent-team/support-bot-health.json"),
    ]
    for path in paths:
        if not os.path.isfile(path):
            continue
        try:
            with open(path, encoding="utf-8") as f:
                cfg = json.load(f)
            if isinstance(cfg, dict):
                alert = cfg.get("alert")
                return alert if isinstance(alert, dict) else {}
        except (OSError, ValueError):
            continue
    return {}


def update_ssh_strikes(hosts, state):
    """Track consecutive unreachable SSH ticks per host per tier. Returns (changed, debounced_hosts)."""
    if TIER == "fast":
        strikes = state.setdefault("ssh_strikes", {})
        if not isinstance(strikes, dict):
            strikes = {}
            state["ssh_strikes"] = strikes
    else:
        by_tier = state.setdefault("ssh_strikes_by_tier", {})
        if not isinstance(by_tier, dict):
            by_tier = {}
            state["ssh_strikes_by_tier"] = by_tier
        strikes = by_tier.setdefault(TIER, {})
        if not isinstance(strikes, dict):
            strikes = {}
            by_tier[TIER] = strikes
    all_strike_maps = [state.get("ssh_strikes")] + list((state.get("ssh_strikes_by_tier") or {}).values()) \
        if isinstance(state.get("ssh_strikes_by_tier"), dict) else [state.get("ssh_strikes")]
    changed = False
    debounced = set()
    for h in hosts:
        host = h["host"]
        if h["reachable"]:
            for sm in all_strike_maps:
                if isinstance(sm, dict) and host in sm:
                    del sm[host]
                    changed = True
            continue
        count = int(strikes.get(host, 0)) + 1
        strikes[host] = count
        changed = True
        if count < SSH_DEBOUNCE_TICKS:
            debounced.add(host)
            for c in h["checks"]:
                if c["name"] == "ssh":
                    c["detail"] = clean(f"strike {count}/{SSH_DEBOUNCE_TICKS} awaiting confirmation, {c['detail']}")
                    if TIER == "fast":
                        c["level"] = "P2"
            h["status"] = status_of(h["checks"])
    return changed, debounced


def build_alert_faults(hosts, debounced_ssh, active_state, heals):
    """Convert P0/P1 checks to shared health-alert fault dicts, preserving active SSH alerts across tiers."""
    escalated_keys = {(h["host"], h["check"]) for h in heals if h.get("status") == "escalate"}
    faults = []
    for h in hosts:
        host = h["host"]
        for c in h["checks"]:
            if c["level"] not in ("P0", "P1"):
                continue
            code = "unreachable" if c["name"] == "ssh" else c["name"]
            fp = ha.fingerprint(host, c["name"], host, code)
            if c["name"] == "ssh" and host in debounced_ssh and fp not in active_state:
                continue
            is_auto = AUTO_HEAL and c["name"] in RECOVERABLE.get(host, {}) and (host, c["name"]) not in escalated_keys \
                and not (c["name"] == "repo_hygiene" and c["level"] == "P1")
            faults.append({
                "host": host,
                "kind": c["name"],
                "target": host,
                "level": c["level"],
                "code": code,
                "heal_class": "auto_heal" if is_auto else "escalate",
                "detail": c["detail"],
                "fingerprint": fp,
            })
    return faults


def clear_remote_attempts(cleared_by_host):
    """Tell each remote host whose faults cleared to remove those fps; return fps cleared with exit 0."""
    succeeded = set()
    for host, fps in cleared_by_host.items():
        if not fps:
            continue
        args = [arg for fp in fps for arg in ("--clear-fp", fp)]
        _, rc = run_on(host, "fleet-health-heal.sh", args, 20)
        if rc == 0:
            succeeded.update(fps)
        else:
            print(f"fleet-health-check: failed to clear remote heal ledger on {host} (exit {rc}); will retry", file=sys.stderr)
    return succeeded


def confirm(heals, again):
    """A heal counts only when the new check agrees."""
    for h in heals:
        if h["status"] != "healed":
            continue
        if not again[h["host"]]["reachable"]:
            h["status"], h["detail"] = "failed", h["detail"] + ", but the host could not be checked again"
        elif h["check"] not in RECOVERABLE[h["host"]]:
            continue
        elif h["check"] == "runners" and h["action"].split()[-1] not in RECOVERABLE[h["host"]]["runners"]:
            continue  # this runner is back, another one is still dead
        elif h["check"] in ("disk", "worktrees", "wrap_up"):
            h["status"], h["detail"] = "deferred", h["detail"] + ", the check still finds work, the next run goes on"
        else:
            h["status"], h["detail"] = "failed", h["detail"] + ", but the check still fails"


def status_of(items):
    return "degraded" if any(i["level"] in ("P0", "P1") for i in items) else "healthy"


def summary_lines(report):
    for h in report["hosts"]:
        f = h["facts"]
        numbers = "".join(f" {label}={f[key]}" for label, key in
                          (("disk_gb", "disk_free_gb"), ("ram_gb", "ram_free_gb"), ("load", "load1")) if key in f)
        yield f"{h['host']}: {h['status']}{numbers}"
    yield from alert_lines(report["alerts"])
    for h in report.get("heals", []):
        yield f"{h['status']} {h['host']} {h['check']}: {h['action']}, {h['detail']}"


def alert_lines(alerts):
    return [f"{a['level']} {a['host']} {a['check']}: {a['detail']}" for a in alerts]


def finite_num(val):
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return None
    fval = float(val)
    return fval if math.isfinite(fval) else None


def attempted_heal_count(heals):
    return sum(1 for h in heals if h.get("status") in ("healed", "failed"))


def build_history_snapshot(hosts, heals, ts, at_iso):
    """Compact sanitized snapshot for rolling 7-day trends (no emails, tokens, or org IDs)."""
    snap_hosts = {}
    for h in hosts:
        facts = h.get("facts") if isinstance(h.get("facts"), dict) else {}
        entry = {}
        disk = finite_num(facts.get("disk_free_gb"))
        if disk is not None:
            entry["disk_free_gb"] = round(disk, 1)
        claude_auth = facts.get("claude_auth") if isinstance(facts.get("claude_auth"), dict) else {}
        c_used = finite_num(claude_auth.get("weekly_used"))
        if c_used is not None:
            entry["claude_weekly_used"] = round(c_used, 1)
        agy_auth = facts.get("agy_auth") if isinstance(facts.get("agy_auth"), dict) else {}
        pools = {}
        for p in agy_auth.get("pools") or []:
            if not isinstance(p, dict):
                continue
            pname, win = str(p.get("pool") or ""), str(p.get("window") or "")
            pct = finite_num(p.get("remaining_pct"))
            if pname and win and pct is not None:
                pools[f"{pname}:{win}"] = round(pct, 1)
        if pools:
            entry["agy_pools"] = pools
        if entry:
            snap_hosts[h["host"]] = entry
    return {
        "ts": round(float(ts), 1),
        "at": at_iso,
        "heal_count": attempted_heal_count(heals),
        "healed_count": sum(1 for h in heals if h.get("status") == "healed"),
        "hosts": snap_hosts,
    }


def valid_history(raw, cur_ts):
    """Filter rolling history to valid entries within the last 7 days, oldest first."""
    if not isinstance(raw, list):
        return []
    cutoff = cur_ts - HISTORY_WINDOW_S
    kept = []
    for item in raw:
        if not isinstance(item, dict):
            continue
        ts = finite_num(item.get("ts"))
        if ts is None or ts < cutoff or ts > cur_ts + 60:
            continue
        hosts = item.get("hosts")
        if not isinstance(hosts, dict):
            hosts = {}
        kept.append({**item, "ts": ts, "hosts": hosts})
    kept.sort(key=lambda e: e["ts"])
    return kept[-HISTORY_MAX_ENTRIES:]


def load_history_readonly(state_path, cur_ts):
    """Read rolling 7-day history without creating or warning on a missing or empty file."""
    path = os.path.expanduser(state_path)
    if not os.path.isfile(path):
        return []
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return []
    if not isinstance(data, dict):
        return []
    return valid_history(data.get("history"), cur_ts)


def trend_lines(prior_entries, hosts, heals, cur_ts):
    """Concise 7-day trend summary lines for Tier 3 Markdown. Never raises on partial data."""
    if not prior_entries:
        return ["No prior history."]
    span_days = max(0.0, (cur_ts - prior_entries[0]["ts"]) / 86400.0)
    cur_attempted = attempted_heal_count(heals) if AUTO_HEAL else 0
    cur_healed = sum(1 for h in heals if h.get("status") == "healed") if AUTO_HEAL else 0
    prior_attempted = sum(int(finite_num(e.get("heal_count")) or 0) for e in prior_entries)
    prior_healed = sum(int(finite_num(e.get("healed_count")) or 0) for e in prior_entries)
    total_attempted = prior_attempted + cur_attempted
    total_healed = prior_healed + cur_healed
    snap_count = len(prior_entries) + 1
    lines = [
        clean(f"{snap_count} snapshots over {span_days:.1f}d. Recovery actions: {total_attempted} attempted, {total_healed} succeeded."),
        "",
    ]
    for h in hosts:
        hname = h["host"]
        facts = h.get("facts") if isinstance(h.get("facts"), dict) else {}
        parts = []
        cur_disk = finite_num(facts.get("disk_free_gb"))
        disk_pts = []
        for e in prior_entries:
            he = e["hosts"].get(hname)
            if isinstance(he, dict):
                dv = finite_num(he.get("disk_free_gb"))
                if dv is not None:
                    disk_pts.append((e["ts"], dv))
        if cur_disk is not None and disk_pts:
            oldest_ts, oldest_disk = disk_pts[0]
            delta = round(cur_disk - oldest_disk, 1)
            sign = "+" if delta >= 0 else ""
            elapsed_d = (cur_ts - oldest_ts) / 86400.0
            if delta < 0 and elapsed_d >= 0.5:
                burn = abs(delta) / elapsed_d
                parts.append(f"disk free {sign}{delta:.1f} GB ({burn:.1f} GB/d burn)")
            else:
                parts.append(f"disk free {sign}{delta:.1f} GB")
        claude_auth = facts.get("claude_auth") if isinstance(facts.get("claude_auth"), dict) else {}
        cur_cused = finite_num(claude_auth.get("weekly_used"))
        if cur_cused is not None:
            c_vals = [
                finite_num(e["hosts"][hname].get("claude_weekly_used"))
                for e in prior_entries
                if isinstance(e["hosts"].get(hname), dict)
            ]
            c_vals = [v for v in c_vals if v is not None]
            if c_vals:
                peak = max(c_vals + [cur_cused])
                delta_c = round(cur_cused - c_vals[0], 1)
                csign = "+" if delta_c >= 0 else ""
                parts.append(f"claude {cur_cused:g}% used (peak {peak:g}%, {csign}{delta_c:g}%)")
            else:
                parts.append(f"claude {cur_cused:g}% used")
        agy_auth = facts.get("agy_auth") if isinstance(facts.get("agy_auth"), dict) else {}
        agy_notes = []
        for p in agy_auth.get("pools") or []:
            if not isinstance(p, dict):
                continue
            pname, win = str(p.get("pool") or ""), str(p.get("window") or "")
            cur_pct = finite_num(p.get("remaining_pct"))
            if not pname or not win or cur_pct is None:
                continue
            pkey = f"{pname}:{win}"
            p_vals = []
            for e in prior_entries:
                he = e["hosts"].get(hname)
                ap = he.get("agy_pools") if isinstance(he, dict) else None
                if isinstance(ap, dict):
                    pv = finite_num(ap.get(pkey))
                    if pv is not None:
                        p_vals.append(pv)
            if p_vals:
                low_pct = min(p_vals + [cur_pct])
                agy_notes.append(f"{pname} {win} {cur_pct:g}% left (min {low_pct:g}%)")
            else:
                agy_notes.append(f"{pname} {win} {cur_pct:g}% left")
        if agy_notes:
            parts.append("agy " + ", ".join(agy_notes))
        lines.append(f"* {hname}: " + (clean(", ".join(parts)) if parts else "no prior host metrics."))
    return lines


def markdown(report, trends=None):
    cell = lambda text: text.replace("|", "\\|")
    lines = ["# Fleet health", "", f"{report['generated_at']}: **{report['status']}**", "", "## Alerts", ""]
    lines += [f"* {line}" for line in alert_lines(report["alerts"])] or ["No alerts."]
    if "heals" in report:
        lines += ["", "## Auto-recovery", ""]
        lines += [f"* {h['status']}: {h['host']} {h['check']}, {h['action']}. Result: {h['detail']}." for h in report["heals"]] or \
            ["Nothing to recover."]
    for h in report["hosts"]:
        lines += ["", f"## {h['host']}: {h['status']}", "", "| Check | Level | Detail |", "| :-- | :-- | :-- |"]
        lines += [f"| {c['name']} | {c['level']} | {cell(c['detail'])} |" for c in h["checks"]]
    if trends is not None:
        lines += ["", "## 7-day trends", ""]
        lines += trends
    return "\n".join(lines) + "\n"


def write_atomic(name, text):
    fd, tmp = tempfile.mkstemp(dir=OUT_DIR, prefix=f".{name}.")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, os.path.join(OUT_DIR, name))
    except OSError:
        os.unlink(tmp)
        raise


CONFIG = load_config()
HOST_DISK_THRESHOLDS = load_disk_thresholds(CONFIG)
LOCAL = ENV.get("FLEET_HEALTH_LOCAL_HOST") or socket.gethostname().split(".")[0]
REPOS = CONFIG.get("repos", [])
HOSTS = words(ENV.get("FLEET_HEALTH_HOSTS"))
if not HOSTS:
    HOSTS = CONFIG.get("hosts", [])
    if not HOSTS:
        die("no hosts: set FLEET_HEALTH_HOSTS or add hosts to the fleet-pull config")
    if LOCAL.lower() not in [h.lower() for h in HOSTS]:
        HOSTS = HOSTS + [LOCAL]
if not all(HOST_RE.fullmatch(h) for h in HOSTS):
    die("a host name holds a character that is not allowed")
DB_TARGETS = words(ENV.get("FLEET_HEALTH_DB_PROBE"))
if not all(TARGET_RE.fullmatch(t) for t in DB_TARGETS):
    die("FLEET_HEALTH_DB_PROBE must be host:port only")  # the value may hold a password, so it is never printed


def seconds(name, default):
    try:
        value = float(ENV.get(name) or default)
        if not 0 < value <= 3600:
            raise ValueError
    except ValueError:
        die(f"{name} must be a number of seconds from 1 to 3600")
    return value


TIMEOUT = seconds("FLEET_HEALTH_TIMEOUT", 90)
HEAL_TIMEOUT = max(int(seconds("FLEET_HEALTH_HEAL_TIMEOUT", 280)), 1)
RECOVERABLE = {}  # host: what recoverable() found in its last check
AGY_SYNC = {}  # host: (telemetry_status, telemetry_agy) from Tier 1 fast checks
AGY_SAVED_ACCOUNTS = {}  # host: set of saved Antigravity account keys from host-telemetry
REPORT_BASE = "fleet-health-daily" if TIER == "deep" else f"fleet-health-{TIER}"


def warn_missing_saved_agy_accounts(hosts):
    """Emit a low-noise P2 warning on hosts missing a saved Antigravity account present on peer hosts."""
    if len(AGY_SAVED_ACCOUNTS) < 2:
        return
    fleet_union = set().union(*AGY_SAVED_ACCOUNTS.values())
    if not fleet_union:
        return
    for host_row in hosts:
        hname = host_row["host"]
        if not host_row.get("reachable") or hname not in AGY_SAVED_ACCOUNTS:
            continue
        have = AGY_SAVED_ACCOUNTS[hname]
        missing = sorted(fleet_union - have)
        host_row["facts"]["agy_accounts"] = {
            "saved": len(have),
            "fleet_total": len(fleet_union),
            "missing": len(missing),
        }
        if not missing:
            continue
        labels = [f"acct:{hashlib.sha256(k.encode('utf-8')).hexdigest()[:8]}" for k in missing]
        noun = "account" if len(missing) == 1 else "accounts"
        detail = clean(
            f"missing {len(missing)} saved Antigravity {noun} present on peer hosts "
            f"({', '.join(labels)}); sign in via Orca Settings"
        )
        host_row["checks"].append({"name": "agy_accounts", "level": "P2", "detail": detail})


def _fresh_agy_account_keys(state_dir, now_ts, max_age_sec):
    """Return set of Antigravity account keys with a reading <= max_age_sec old in state_dir."""
    fresh_keys = set()
    hosts_dir = os.path.join(state_dir, "hosts")
    if os.path.isdir(hosts_dir):
        for name in os.listdir(hosts_dir):
            qpath = os.path.join(hosts_dir, name, "antigravity-quota.json")
            if not os.path.isfile(qpath):
                continue
            try:
                with open(qpath, encoding="utf-8") as fh:
                    doc = json.load(fh)
            except (OSError, ValueError):
                continue
            if not isinstance(doc, dict) or doc.get("schema") != 1:
                continue
            agy = doc.get("agy")
            if not isinstance(agy, dict) or agy.get("signed_in") is not True or not agy.get("pools"):
                continue
            ts = agy.get("updated_at_epoch") or doc.get("generated_at_epoch")
            try:
                ts_val = float(ts)
            except (TypeError, ValueError):
                continue
            if not (-5 <= now_ts - ts_val <= max_age_sec):
                continue
            for field in ("account_key", "account_subject", "account_email"):
                val = agy.get(field)
                if isinstance(val, str) and val.strip():
                    tok = val.strip()
                    fresh_keys.add(tok.lower() if "@" in tok else tok)
    lg_path = os.path.join(state_dir, "antigravity-accounts.last-good.json")
    if os.path.isfile(lg_path):
        try:
            with open(lg_path, encoding="utf-8") as fh:
                saved = json.load(fh)
        except (OSError, ValueError):
            saved = {}
        if isinstance(saved, dict):
            for key, pools in saved.items():
                if not isinstance(key, str) or not key.strip() or not isinstance(pools, dict):
                    continue
                for entry in pools.values():
                    if not isinstance(entry, dict):
                        continue
                    try:
                        obs = float(entry.get("observed_at"))
                    except (TypeError, ValueError):
                        continue
                    resets = entry.get("resets_at")
                    if resets is not None:
                        try:
                            if float(resets) <= now_ts:
                                continue
                        except (TypeError, ValueError):
                            continue
                    if 0 <= now_ts - obs <= max_age_sec:
                        tok = key.strip()
                        fresh_keys.add(tok.lower() if "@" in tok else tok)
                        break
    return fresh_keys


AGY_PROBE_UNRESTORED_DETAIL = (
    "the original Antigravity account was not restored after a quota probe; "
    "Antigravity starts are blocked until it is selected again"
)
AGY_PROBE_UNVERIFIED_DETAIL = (
    "the Antigravity quota probe was cut off before restore was verified; "
    "the host will be rechecked on the next run"
)
AGY_PROBE_CUTOFF_SKIPS = ("ssh failed", "invalid json", "invalid reply")
AGY_PROBE_UNVERIFIED_SKIPS = AGY_PROBE_CUTOFF_SKIPS + (
    "ssh disabled", "invalid host name", "switch in progress",
)


def _host_str_set(raw):
    return {h for h in raw if isinstance(h, str) and h} if isinstance(raw, list) else set()


def load_agy_probe_pending(path):
    """Read-only load of (unrestored, unverified) host sets from previous Antigravity quota probes."""
    if not os.path.isfile(path):
        return set(), set()
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return set(), set()
    if not isinstance(data, dict):
        return set(), set()
    unrestored = _host_str_set(data.get("agy_probe_unrestored"))
    unverified = _host_str_set(data.get("agy_probe_unverified")) - unrestored
    return unrestored, unverified


def probe_stale_secondary_agy_accounts(hosts, max_age_min=60):
    """Non-disruptively refresh saved Antigravity accounts whose cached reading is missing or
    older than max_age_min via an idle remote host (delegating lock/worker/restore guardrails to
    usage-gate.py probe-agy). Never leaks emails or fails fleet-health-check. The host running this
    check is the coordinator, where an account switch ends its session, so it is probed only with
    FLEET_HEALTH_PROBE_AGY_LOCAL=1. Also rechecks any host whose previous probe returned
    restored=false or was cut off before restore was verified, even when every account reading is
    fresh, until that host answers restored=true."""
    if TIER not in ("fast", "deep") or ENV.get("FLEET_HEALTH_PROBE_AGY", "1") == "0":
        return set(), set(), set(), False
    prior_unrestored, prior_unverified = load_agy_probe_pending(STATE_PATH)
    prior_pending = prior_unrestored | prior_unverified
    reachable = {h["host"] for h in hosts if h.get("reachable")}
    probe_local = ENV.get("FLEET_HEALTH_PROBE_AGY_LOCAL") == "1"

    def priority(h):
        return (0 if h.lower() == "miniu" else (2 if is_local(h) else 1), h.lower())

    pending_hosts = sorted(
        (h for h in prior_pending if h in reachable and (probe_local or not is_local(h))),
        key=priority,
    )

    fleet_union = set().union(*AGY_SAVED_ACCOUNTS.values()) if AGY_SAVED_ACCOUNTS else set()
    missing = set()
    if len(fleet_union) >= 2:
        state_dir = ENV.get("USAGE_GATE_STATE") or os.path.expanduser("~/.claude/state/usage-gate")
        now_ts = now_epoch()
        fresh_keys = _fresh_agy_account_keys(state_dir, now_ts, float(max_age_min) * 60.0)
        missing = {k for k in fleet_union if k not in fresh_keys and k.lower() not in fresh_keys}

    stale_candidates = sorted(
        (
            h for h in reachable
            if h not in prior_pending
            and (probe_local or not is_local(h))
            and len(AGY_SAVED_ACCOUNTS.get(h, ())) >= 2
            and (AGY_SAVED_ACCOUNTS[h] & missing)
        ),
        key=priority,
    ) if missing else []

    if not pending_hosts and not stale_candidates:
        return set(), set(), set(), False

    gate = ENV.get("FLEET_HEALTH_USAGE_GATE") or os.path.join(HERE, "usage-gate.py")
    by_host = {r["host"]: r for r in hosts}
    mark_unrestored, mark_unverified, clear_hosts = set(), set(), set()
    stop_stale_probes = False

    def run_probe(host):
        args = ["probe-agy", "--max-age-min", str(max_age_min), "--json"]
        if not is_local(host):
            args += ["--host", host]
        out, rc = run_helper(gate, args, 25)
        try:
            reply = json.loads(out or "")
        except ValueError:
            return None, rc
        return (reply if isinstance(reply, dict) else None), rc

    def record_ok(reply, rc):
        if rc != 0 or not isinstance(reply, dict):
            return
        for item in reply.get("probed") or []:
            if isinstance(item, dict) and item.get("status") == "ok" and isinstance(item.get("account_key"), str):
                akey = item["account_key"].strip()
                missing.discard(akey)
                missing.discard(akey.lower())

    for h in pending_hosts:
        reply, rc = run_probe(h)
        skipped = str((reply or {}).get("skipped") or "").lower()
        verified_restored = (
            rc == 0
            and isinstance(reply, dict)
            and reply.get("restored") is True
            and not any(skipped.startswith(p) for p in AGY_PROBE_UNVERIFIED_SKIPS)
        )
        if verified_restored:
            clear_hosts.add(h)
            record_ok(reply, rc)
        else:
            explicit_unrestored = isinstance(reply, dict) and reply.get("restored") is False
            if explicit_unrestored or h in prior_unrestored:
                mark_unrestored.add(h)
                detail = AGY_PROBE_UNRESTORED_DETAIL
            else:
                mark_unverified.add(h)
                detail = AGY_PROBE_UNVERIFIED_DETAIL
            by_host[h]["checks"].append({
                "name": "agy_probe", "level": "P2", "detail": detail,
            })
            if explicit_unrestored:
                stop_stale_probes = True

    if not stop_stale_probes:
        for h in stale_candidates:
            if not missing:
                break
            reply, rc = run_probe(h)
            if isinstance(reply, dict) and reply.get("restored") is False:
                # Stop here: a shared account error would block the next host too.
                mark_unrestored.add(h)
                by_host[h]["checks"].append({
                    "name": "agy_probe", "level": "P2",
                    "detail": AGY_PROBE_UNRESTORED_DETAIL,
                })
                break
            skipped = str((reply or {}).get("skipped") or "").lower()
            probe_cut_off = (
                rc != 0
                or (
                    isinstance(reply, dict)
                    and (
                        reply.get("restored") is not True
                        or any(skipped.startswith(p) for p in AGY_PROBE_CUTOFF_SKIPS)
                    )
                )
            )
            if probe_cut_off:
                mark_unverified.add(h)
                by_host[h]["checks"].append({
                    "name": "agy_probe", "level": "P2",
                    "detail": AGY_PROBE_UNVERIFIED_DETAIL,
                })
                continue
            record_ok(reply, rc)

    state_changed = bool(
        (mark_unrestored - prior_unrestored)
        or (mark_unverified - prior_unverified)
        or (clear_hosts & prior_pending)
    )
    return mark_unrestored, mark_unverified, clear_hosts, state_changed

with ThreadPoolExecutor(max_workers=len(HOSTS)) as pool:
    hosts = list(pool.map(check_all, HOSTS))
    if TIER == "fast":
        for host in HOSTS:
            if host in AGY_SYNC:
                sync_agy_unavailable(host, *AGY_SYNC[host])
    pre_recoverable = {k: dict(v) for k, v in RECOVERABLE.items()}
    heals = []
    claimed_all = set()
    sick = [host for host in HOSTS if RECOVERABLE[host]] if AUTO_HEAL else []
    if sick:
        # The organization every host should use is the one of the Claude account active on this host.
        ORG = run_on(LOCAL, "fleet-health-heal.sh", ["--active-org"], 25)[0].strip() \
            if any("claude" in RECOVERABLE[host] for host in sick) else ""
        heal_results = list(pool.map(heal, sick))
        heals = [h for rows, _ in heal_results for h in rows]
        claimed_all = {fp for _, fps in heal_results for fp in fps}
        ran_hosts = [host for host in sick if any(h["status"] != "escalate" for h in heals if h["host"] == host)]
        if ran_hosts:
            again = dict(zip(ran_hosts, pool.map(check_all, ran_hosts)))
            hosts = [again.get(h["host"], h) for h in hosts]
            confirm(heals, again)
        escalate_dirty_main_after_repair(hosts, heals)

warn_missing_saved_agy_accounts(hosts)
agy_mark_unrestored, agy_mark_unverified, agy_clear_hosts, agy_pending_changed = probe_stale_secondary_agy_accounts(hosts)

cur_ts = now_epoch()
cur_iso = ha.now_iso(cur_ts)
prior_history = []
debounced_ssh = set()
alerts_sent = 0
recoveries_sent = 0
remote_cleared_by_host = {}
evaluated_checks = {h["host"]: {c["name"] for c in h["checks"]} for h in hosts}
active_heal_fps = set()
need_state = AUTO_HEAL or DO_ALERT or TIER == "fast" or agy_pending_changed
if need_state:
    try:
        with ha.state_lock(STATE_PATH):
            state = ha.load_state(STATE_PATH, label="fleet-health-check")
            heal_attempts = state.setdefault("heal_attempts", {})
            state_dirty = False
            if agy_mark_unrestored or agy_mark_unverified or agy_clear_hosts:
                cur_unrestored = _host_str_set(state.get("agy_probe_unrestored"))
                cur_unverified = _host_str_set(state.get("agy_probe_unverified"))
                new_unrestored = (cur_unrestored | agy_mark_unrestored) - agy_clear_hosts
                new_unverified = (cur_unverified | agy_mark_unverified) - agy_clear_hosts - new_unrestored
                for key, cur_set, new_set in (
                    ("agy_probe_unrestored", cur_unrestored, new_unrestored),
                    ("agy_probe_unverified", cur_unverified, new_unverified),
                ):
                    if new_set != cur_set:
                        if new_set:
                            state[key] = sorted(new_set)
                        else:
                            state.pop(key, None)
                        state_dirty = True
            if TIER == "deep":
                prior_history = valid_history(state.get("history"), cur_ts)
                state["history"] = (prior_history + [build_history_snapshot(hosts, heals, cur_ts, cur_iso)])[-HISTORY_MAX_ENTRIES:]
                state_dirty = True
            if AUTO_HEAL and (heals or claimed_all):
                if record_fleet_heals(heals, heal_attempts, pre_recoverable, claimed_all):
                    state_dirty = True
            strikes_changed, debounced_ssh = update_ssh_strikes(hosts, state)
            if strikes_changed:
                state_dirty = True
            # Never treat a host whose ssh failed and is debounced on this tier as recovered.
            alert_scope_checks = {
                h_name: (names - {"ssh"} if h_name in debounced_ssh else names)
                for h_name, names in evaluated_checks.items()
            }
            if AUTO_HEAL or DO_ALERT:
                for h in hosts:
                    host = h["host"]
                    for check, extra in RECOVERABLE.get(host, {}).items():
                        for _, _, fp in heal_fingerprints_for(host, check, extra):
                            active_heal_fps.add(fp)
                for fp, entry in heal_attempts.items():
                    if fp in active_heal_fps or not isinstance(entry, dict):
                        continue
                    ehost, ekind = entry.get("host"), entry.get("kind")
                    if ehost and ekind in evaluated_checks.get(ehost, set()) and not is_local(ehost):
                        remote_cleared_by_host.setdefault(ehost, []).append(fp)
                # Prune local fps immediately; remote fps wait until clear_remote_attempts succeeds.
                pruned = ha.prune_cleared_attempts(
                    heal_attempts,
                    active_heal_fps,
                    scope_filter=lambda e: is_local(e.get("host") or "") and e.get("kind") in evaluated_checks.get(e.get("host"), set()),
                )
                if pruned:
                    state_dirty = True
            if DO_ALERT:
                # Test state writeability before sending alerts so a full disk cannot spam duplicate pushes.
                ha.save_state(STATE_PATH, state, prefix=".fleet-health-state.")
                state_dirty = False
                alert_faults = build_alert_faults(hosts, debounced_ssh, state.get("active") or {}, heals)
                alerts_sent, recoveries_sent = ha.process_alerts(
                    LOCAL,
                    alert_faults,
                    state,
                    load_alert_config(),
                    alert_cmd_env=ENV.get("FLEET_HEALTH_ALERT_CMD") or "",
                    gh_bin=ENV.get("FLEET_HEALTH_GH") or "gh",
                    env_prefix="FLEET_HEALTH",
                    marker_prefix="fleet-health-fp",
                    default_labels=["P1", "fleet-health"],
                    default_prefix="[fleet-health]",
                    label="fleet-health-check",
                    timestamp=now_iso(),
                    env=ENV,
                    scope_filter=lambda prev: prev.get("kind") in alert_scope_checks.get(prev.get("host"), set()),
                )
                state_dirty = True
            if state_dirty:
                ha.save_state(STATE_PATH, state, prefix=".fleet-health-state.")
    except OSError as e:
        print(f"fleet-health-check: cannot lock/write state file {STATE_PATH}: {e.strerror}", file=sys.stderr)
        if DO_ALERT:
            print("fleet-health-check: skipped alerts because state could not be persisted", file=sys.stderr)
elif TIER == "deep":
    prior_history = load_history_readonly(STATE_PATH, cur_ts)

if remote_cleared_by_host:
    remote_ok_fps = clear_remote_attempts(remote_cleared_by_host)
    if remote_ok_fps:
        try:
            with ha.state_lock(STATE_PATH):
                state = ha.load_state(STATE_PATH, label="fleet-health-check")
                heal_attempts = state.setdefault("heal_attempts", {})
                removed = False
                for fp in remote_ok_fps:
                    if fp not in active_heal_fps and fp in heal_attempts:
                        del heal_attempts[fp]
                        removed = True
                if removed:
                    ha.save_state(STATE_PATH, state, prefix=".fleet-health-state.")
        except OSError as e:
            print(f"fleet-health-check: cannot update state after remote clear: {e.strerror}", file=sys.stderr)

alerts = sorted(({"level": c["level"], "host": h["host"], "check": c["name"], "detail": c["detail"]}
                 for h in hosts for c in h["checks"] if c["level"].startswith("P")), key=lambda a: a["level"])
report = {"schema": 1, "generated_at": cur_iso,
          "status": status_of(alerts), "hosts": hosts, "alerts": alerts}
if TIER != "deep":
    report["tier"] = TIER
if AUTO_HEAL:
    report["heals"] = heals
if DO_ALERT:
    report["alerts_sent"] = alerts_sent
    report["recoveries_sent"] = recoveries_sent
trends = trend_lines(prior_history, hosts, heals, cur_ts) if TIER == "deep" else None
as_json, as_md = json.dumps(report, indent=2) + "\n", markdown(report, trends=trends)
report_write_err = None
try:
    os.makedirs(OUT_DIR, exist_ok=True)
    write_atomic(f"{REPORT_BASE}.json", as_json)
    write_atomic(f"{REPORT_BASE}.md", as_md)
except OSError as e:
    report_write_err = e

if VIEW == "json":
    print(as_json, end="")
elif VIEW == "md":
    print(as_md, end="")
elif VIEW == "check":
    for line in alert_lines([a for a in alerts if a["level"] != "P2"]):
        print(line)
else:
    print("\n".join(summary_lines(report)))
    print(f"fleet health: {report['status']}, {len(hosts)} hosts, {len(alerts)} alerts")
if report_write_err is not None:
    die(f"cannot write the reports to {OUT_DIR}: {report_write_err.strerror}")
sys.exit(1 if report["status"] == "degraded" else 0)
PY
