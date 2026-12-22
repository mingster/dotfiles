#!/usr/bin/env python3
"""Automated fleet claude and agy health probe (#2843).

Checks every host_caps host for claude usage-gate health and agy sign-in status.
Throttled: each host is checked at most once every 30 minutes via a state file.
Writes alert records when a host needs human re-login (account_mismatch, agy unavailable).
Auto-publishes fresh same-org readings to stale peers by calling usage-gate.py publish.

Usage:
  check-fleet-agents.py [--fleet-config PATH] [--state PATH] [--json] [--force]
  check-fleet-agents.py --host HOST [other options]   check one host immediately

Exits 0 all healthy, 1 alert(s) found, 2 config error.

Designed to be called from fleet-watch as a sibling script (a new phase every pass).
"""
import json
import os
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

PROBE_EVERY = 30 * 60  # seconds between per-host probes
DEFAULT_STATE = os.environ.get("USAGE_GATE_STATE",
                               os.path.expanduser("~/.claude/state/usage-gate"))
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
USAGE_GATE = os.path.join(SCRIPT_DIR, "usage-gate.py")
AGY_SIGNIN = os.path.join(SCRIPT_DIR, "agy-signin.py")


def _fleet_config_path(override=None):
    if override:
        return override
    env = os.environ.get("FLEET_WATCH_CONFIG")
    if env and os.path.isfile(env):
        return env
    agent_state = os.environ.get("AGENT_STATE_DIR") or os.path.expanduser("~/agent-state")
    for name in ("fleet-config.json", "fleet-pull.json"):
        p = os.path.join(agent_state, name)
        if os.path.isfile(p):
            return p
    cfg = os.path.expanduser("~/.config/fleet-watch/config.json")
    if os.path.isfile(cfg):
        return cfg
    return None


def _host_caps(config_path):
    """Host names from host_caps in the fleet config, or empty dict."""
    if not config_path:
        return {}
    try:
        with open(config_path) as f:
            data = json.load(f)
        caps = data.get("host_caps") or {}
        return {h: c for h, c in caps.items() if isinstance(h, str) and h}
    except (OSError, ValueError, TypeError, AttributeError):
        return {}


def _read_state(state_dir):
    path = os.path.join(state_dir, "fleet-agents-probe.json")
    try:
        with open(path) as f:
            data = json.load(f)
        if isinstance(data, dict):
            return data
    except (OSError, ValueError):
        pass
    return {}


def _write_state(state_dir, state):
    path = os.path.join(state_dir, "fleet-agents-probe.json")
    try:
        os.makedirs(state_dir, exist_ok=True)
        with open(path, "w") as f:
            json.dump(state, f)
    except OSError:
        pass


def _run(cmd, timeout=20, env=None):
    """Run a command, return (stdout, returncode). Never raises."""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
        return r.stdout, r.returncode
    except (OSError, subprocess.SubprocessError):
        return "", -1


def check_claude(host, now):
    """Run usage-gate.py check --provider claude --host <host> --json.
    Returns the parsed payload dict or None."""
    stdout, rc = _run(
        [sys.executable, USAGE_GATE, "check", "--provider", "claude",
         "--host", host, "--json"],
        timeout=25,
    )
    if rc not in (0, 3, 4):
        return None
    try:
        return json.loads(stdout)
    except ValueError:
        return None


def check_agy(host, config_path):
    """Run agy-signin.py usable --agent antigravity --host <host>.
    Returns True (usable), False (unavailable), or None (error)."""
    cmd = [sys.executable, AGY_SIGNIN, "usable", "--agent", "antigravity", "--host", host]
    if config_path:
        cmd += ["--config", config_path]
    _, rc = _run(cmd, timeout=15)
    if rc == 0:
        return True
    if rc == 1:
        return False
    return None  # error/unavailable info


def probe_host(host, config_path, now):
    """Check one host. Runs claude and agy checks in parallel. Returns a result dict."""
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_claude = pool.submit(check_claude, host, now)
        f_agy = pool.submit(check_agy, host, config_path)
        claude = f_claude.result()
        agy = f_agy.result()
    alerts = []
    if claude is None:
        alerts.append("claude_check_failed")
    elif claude.get("account_mismatch"):
        alerts.append("account_mismatch")
    elif claude.get("verdict") == "unknown":
        alerts.append("claude_unknown")
    if agy is False:
        alerts.append("agy_unavailable")
    elif agy is None:
        alerts.append("agy_check_failed")
    return {
        "host": host,
        "at": now,
        "claude": claude,
        "agy_usable": agy,
        "alerts": alerts,
    }


def _claude_json_org():
    """Org UUID of the signed-in Claude account from ~/.claude.json, or None."""
    try:
        with open(os.path.expanduser("~/.claude.json")) as f:
            return json.load(f)["oauthAccount"]["organizationUuid"]
    except (OSError, ValueError, TypeError, KeyError):
        return None


def _read_cache(path):
    """A claude-rate-limits.json cache as a dict, or {} when missing, unreadable or not an object."""
    try:
        with open(path) as f:
            raw = json.load(f)
    except (OSError, ValueError):
        return {}
    return raw if isinstance(raw, dict) else {}


def _is_recent(raw, now):
    """True when the cache was written under 15 minutes ago (up to 5 minutes ahead counts as clock skew)."""
    try:
        return -300 <= now - float(raw.get("_written_at")) < 15 * 60
    except (TypeError, ValueError):
        return False


def publish_to_stale(state_dir, now, target_hosts=None):
    """Publish this host's reading to same-org peers that are stale, only those in target_hosts when given.
    Calls usage-gate.py publish --host <stale-host> for each."""
    local_raw = _read_cache(os.path.join(state_dir, "claude-rate-limits.json"))
    local_org = local_raw.get("org_uuid") or _claude_json_org()  # statusline.sh writes no org_uuid
    if not local_org or not _is_recent(local_raw, now):
        return []
    hosts_dir = os.path.join(state_dir, "hosts")
    try:
        peers = sorted(os.listdir(hosts_dir))
    except OSError:
        return []
    if target_hosts is not None:  # cache folders are lower case; keep the name the caller gave
        peers = [host for host in target_hosts if host.lower() in peers]
    published = []
    for peer in peers:
        peer_raw = _read_cache(os.path.join(hosts_dir, peer.lower(), "claude-rate-limits.json"))
        if peer_raw.get("org_uuid") != local_org or peer_raw.get("account_mismatch") or _is_recent(peer_raw, now):
            continue
        _, rc = _run([sys.executable, USAGE_GATE, "publish", "--host", peer], timeout=35,
                     env={**os.environ, "USAGE_GATE_STATE": state_dir})
        if rc == 0:
            published.append(peer)
    return published


def run_probes(hosts, config_path, state_dir, state, now, force=False):
    """Run probes for hosts that are due; return (results, updated_state, alerts)."""
    results = []
    alerts = []
    for host in sorted(hosts):
        cached = state.get(host) if isinstance(state.get(host), dict) else {}
        last_at = cached.get("at")
        if not force and last_at is not None and now - float(last_at) < PROBE_EVERY:
            continue
        result = probe_host(host, config_path, now)
        state[host] = {"at": now, "alerts": result["alerts"]}
        results.append(result)
        if result["alerts"]:
            alerts.append(result)
    return results, state, alerts


def main(argv=None):
    import argparse
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--fleet-config", help="Fleet config JSON path")
    ap.add_argument("--state", default=DEFAULT_STATE, help="State directory")
    ap.add_argument("--json", action="store_true", help="Print JSON output")
    ap.add_argument("--force", action="store_true", help="Ignore throttle, probe all hosts")
    ap.add_argument("--host", help="Probe only this host (implies --force for it)")
    a = ap.parse_args(argv)

    config_path = _fleet_config_path(a.fleet_config)
    hosts_map = _host_caps(config_path)
    if a.host:
        # single-host mode: probe immediately regardless of throttle
        hosts_map = {a.host: hosts_map.get(a.host, 4)}
        force = True
    else:
        force = a.force
    if not hosts_map:
        if a.json:
            print(json.dumps({"error": "no hosts in fleet config", "probed": []}))
        else:
            print("check-fleet-agents: no hosts found in fleet config", file=sys.stderr)
        return 2

    now = time.time()
    state_dir = a.state
    state = _read_state(state_dir)
    results, state, alert_results = run_probes(
        hosts_map, config_path, state_dir, state, now, force=force)
    _write_state(state_dir, state)

    # single-host mode publishes to that host only: the probe (25s) and one publish (35s)
    # stay inside the 90s fleet-watch gives a host
    published = publish_to_stale(state_dir, now, target_hosts=[a.host] if a.host else None)

    if a.json:
        print(json.dumps({
            "probed": results,
            "alerts": [r["alerts"] for r in alert_results],
            "published_to": published,
        }))
    else:
        for result in results:
            cverdict = (result["claude"] or {}).get("verdict", "error")
            agy_str = "usable" if result["agy_usable"] else "unavailable"
            line = f"{result['host']}: claude={cverdict} agy={agy_str}"
            if result["alerts"]:
                line += f" ALERT: {', '.join(result['alerts'])}"
            print(line)
        if published:
            print(f"published same-org reading to: {', '.join(published)}")

    return 1 if alert_results else 0


if __name__ == "__main__":
    sys.exit(main())
