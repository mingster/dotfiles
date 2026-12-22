"""Same-org peer readings for usage-gate.py: reuse one, or spot one that disagrees (#2843).

Reads the claude-rate-limits.json caches: one per host under <state>/hosts/, and this host's own in <state>.
Loaded by usage-gate.py, which passes in its own `epoch` and `fresh` rules. A cache that is not a JSON object
or holds unreadable values is skipped, never an error.
"""
import json
import os

CACHE = "claude-rate-limits.json"
MAX_RESET_GAP = 3600  # seconds two readings of one account may differ on resets_at


def read_cache(path):
    """The cache file as a dict, or None when it is missing, unreadable or not an object."""
    try:
        with open(path) as f:
            raw = json.load(f)
    except (OSError, ValueError):
        return None
    return raw if isinstance(raw, dict) else None


def same_org_caches(state, org_uuid, local_org, local_name, exclude_host=None):
    """(name, cache) of every unflagged cache of this org. This host's own comes last, as local_name (None: left
    out), with local_org when the file names no org."""
    hosts_dir = os.path.join(state, "hosts")
    try:
        names = sorted(os.listdir(hosts_dir))
    except OSError:
        names = []  # no remote host cached yet
    found = [(name, read_cache(os.path.join(hosts_dir, name, CACHE))) for name in names
             if not (exclude_host and name.lower() == exclude_host.lower())]
    if local_name:
        local = read_cache(os.path.join(state, CACHE))
        found.append((local_name, {**local, "org_uuid": local.get("org_uuid") or local_org} if local else None))
    return [(name, raw) for name, raw in found
            if raw and raw.get("org_uuid") == org_uuid and not raw.get("account_mismatch")]


def _week(raw):
    week = raw.get("seven_day")
    return week if isinstance(week, dict) else {}


def freshest_reading(caches, now, epoch, fresh):
    """(reading, name) of the freshest usable cache, or (None, None) when there is none or they disagree on
    resets_at by more than MAX_RESET_GAP."""
    readings = []
    for name, raw in caches:
        reading = fresh({"pct": _week(raw).get("used_percentage"), "resets_at": _week(raw).get("resets_at"),
                         "observed_at": epoch(raw.get("_written_at"))}, now)
        if reading:
            readings.append((reading, name))
    resets = [reading["resets_at"] for reading, _ in readings if reading["resets_at"] is not None]
    if not readings or (resets and max(resets) - min(resets) > MAX_RESET_GAP):
        return None, None
    return max(readings, key=lambda item: item[0]["observed_at"])


def mismatch_hint(caches, resets_at, now, epoch):
    """A hint when a cache under 2 hours old disagrees on resets_at by more than MAX_RESET_GAP (both still
    ahead), else None."""
    target = epoch(resets_at)
    if not target or target <= now:
        return None
    for name, raw in caches:
        observed = epoch(raw.get("_written_at"))
        if observed is None or not (-300 <= now - observed <= 2 * 3600):
            continue
        resets = epoch(_week(raw).get("resets_at"))
        if resets and resets > now and abs(resets - target) > MAX_RESET_GAP:
            return (f"resets_at differs from same-org peer {name} by {abs(resets - target) / 3600:.1f}h; "
                    f"check ~/.claude/.credentials.json vs ~/.claude.json account")
    return None
