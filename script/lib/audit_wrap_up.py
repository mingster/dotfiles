#!/usr/bin/env python3
"""Check the newest wrap-up-daily round and the free disk space of every fleet host (#2898).

Usage: audit_wrap_up.py [--config <fleet-watch config>] [--now <ISO>]

Hosts are the host_caps names in the config, or TEAM_AUDIT_WRAP_UP_HOSTS (space separated). This host is read
directly, any other over ssh. Prints one line per result for team-audit.sh: `F<TAB><detail>` for a finding (all P1),
`W<TAB><detail>` when a host could not be judged. Always exits 0 unless the arguments or the config are wrong.

A finding is: the round failed, the last finished round is over 16 hours old or missing, or the disk is under
TEAM_AUDIT_LOW_DISK_GB (default WRAP_UP_LOW_DISK_GB, else 100) now or in the round's own result line.

TEAM_AUDIT_WRAP_UP_PROBE names a command that replaces the read in tests. It gets the host name and prints
free_kb=<n>, then the log.
"""
import argparse
import datetime as dt
import json
import os
import re
import socket
import subprocess
import sys

STALE_HOURS = 16  # two rounds a day, 12 hours apart
PROBE = r"""p=/; [ ! -d /System/Volumes/Data ] || p=/System/Volumes/Data
printf 'free_kb=%s\n' "$(df -Pk "$p" 2>/dev/null | awk 'NR == 2 { print $4 }')"
log="$HOME/.orca/logs/wrap-up-daily.log" # a log that grew moves to .1, so the last round may be there
cat "$log.1" "$log" 2>/dev/null | tail -n 2000"""
STAMP = r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d{4}) "
# wrap-up.sh writes the round line on every host. Only an Orca automation adds the wrapper's end line with the exit code.
# "skip: Orca not ready" is left out on purpose: a host that never gets past it must turn stale.
ROUND = re.compile(STAMP + r"wrap-up-daily \[\d+\] (round ok|round failed|skip: LOAD_SKIP)\b[: ]*(.*)")
END = re.compile(STAMP + r"host=\S+ automation=wrap-up-daily run=\d+ phase=end exit=(\d+) duration=\S+ summary=(.*)")


def parse_now(text):
    parsed = dt.datetime.fromisoformat(text.strip().replace("Z", "+00:00"))
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)


def fleet_hosts(config_path):
    named = os.environ.get("TEAM_AUDIT_WRAP_UP_HOSTS")
    if named is not None:
        return named.split()
    if not config_path:
        return []
    with open(os.path.expanduser(config_path), encoding="utf-8") as fh:
        config = json.load(fh)
    caps = config.get("host_caps") if isinstance(config, dict) else None
    return list(caps) if isinstance(caps, dict) else []


def read_host(host):
    """(free KB as text, log text). Raises RuntimeError, OSError or SubprocessError when the host gives no answer."""
    probe = os.environ.get("TEAM_AUDIT_WRAP_UP_PROBE")
    if probe:
        cmd = [probe, host]
    elif host.lower() == socket.gethostname().split(".")[0].lower():
        cmd = ["bash", "-c", PROBE]
    else:
        cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "--", host, PROBE]
    proc = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=30,
                          stdin=subprocess.DEVNULL, check=False)
    if proc.returncode != 0:
        raise RuntimeError((proc.stderr.strip().splitlines() or [f"exit {proc.returncode}"])[-1])
    # A login shell can print its own lines first.
    _, found, rest = ("\n" + proc.stdout).partition("\nfree_kb=")
    if not found:
        raise RuntimeError("unexpected answer")
    free, _, log = rest.partition("\n")
    return free.strip(), log


def latest_round(log):
    """(end time, failure reason or "", result text) of the newest finished round, or None."""
    last = None
    for line in log.splitlines():
        hit = ROUND.match(line)
        if hit:
            stamp, kind, text = hit.groups()
            last = (stamp, (text or "no reason given") if kind == "round failed" else "", text)
            continue
        hit = END.match(line)
        if hit and hit.group(2) != "0":  # also a round killed before it wrote its own line
            stamp, code, text = hit.groups()
            last = (stamp, f"exit={code} {text}", text)
    if last is None:
        return None
    return dt.datetime.strptime(last[0], "%Y-%m-%dT%H:%M:%S%z"), last[1], last[2]


def low_disk_gb():
    for name in ("TEAM_AUDIT_LOW_DISK_GB", "WRAP_UP_LOW_DISK_GB"):
        if os.environ.get(name, "").isdigit():
            return int(os.environ[name])
    return 100


def judge(host, free_kb, log, now):
    """Yield ("F" or "W", detail) for one host. Nothing for a healthy one."""
    result = latest_round(log)
    if result is None:
        yield "F", f"{host} stale (P1): no finished wrap-up-daily round in its log"
    else:
        at, failed, _ = result
        if failed:
            yield "F", f"{host} failed (P1): wrap-up-daily at {at:%Y-%m-%d %H:%M %z}: {failed[:300]}"
        if now - at > dt.timedelta(hours=STALE_HOURS):
            hours = int((now - at).total_seconds() // 3600)
            yield "F", f"{host} stale (P1): last wrap-up-daily round ended {hours} hours ago (limit {STALE_HOURS})"
    limit = low_disk_gb()
    if not free_kb.isdigit():
        yield "W", f"{host} disk space unreadable"
    if free_kb.isdigit() and int(free_kb) < limit * 1048576:
        yield "F", f"{host} LOW_DISK (P1): {int(free_kb) // 1048576} GB free now (limit {limit})"
    elif result and "LOW_DISK" in result[2]:
        said = re.search(r"free_gb=\d+", result[2])
        yield "F", f"{host} LOW_DISK (P1): reported by its last round{' (' + said.group(0) + ')' if said else ''}"


def main(argv=None):
    parser = argparse.ArgumentParser(description="Check wrap-up-daily and free disk space on every fleet host.")
    parser.add_argument("--config", default="")
    parser.add_argument("--now", type=parse_now, default=dt.datetime.now(dt.timezone.utc))
    args = parser.parse_args(argv)
    try:
        hosts = fleet_hosts(args.config)
    except (OSError, ValueError) as exc:
        print(f"cannot read {args.config}: {exc}", file=sys.stderr)
        return 2
    if not hosts:
        print("W\tno fleet hosts configured (host_caps in the fleet-watch config); skipped")
    for host in hosts:
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", host):
            print(f"W\tbad host name {host!r}; skipped")
            continue
        try:
            free_kb, log = read_host(host)
        except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
            reason = "timed out" if isinstance(exc, subprocess.TimeoutExpired) else " ".join(str(exc).split())[:160]
            print(f"W\t{host} could not be read ({reason}); its wrap-up and disk are unknown")
            continue
        try:
            results = list(judge(host, free_kb, log, args.now))
        except ValueError as exc:  # a damaged log line must not stop the other hosts
            results = [("W", f"{host} has an unreadable time in its wrap-up log ({exc}); its wrap-up is unknown")]
        for kind, detail in results:
            print(f"{kind}\t{detail}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
