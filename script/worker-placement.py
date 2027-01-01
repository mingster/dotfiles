#!/usr/bin/env python3
"""Pick a fleet host for worker-startup when --on is omitted."""
from __future__ import annotations

import argparse
import fcntl
import importlib.util
import json
import math
import os
import re
import subprocess
import sys
import time
import uuid
from pathlib import Path
from typing import NamedTuple

NON_WORKER_ROLES = frozenset({'heavy', 'release'})
BROWSER_ROLE = 'browser'
CODE_ROLES = frozenset({'code', ''})
LOCAL_MAX_LOAD_PER_CORE = 0.7
DEFAULT_RECENT_START_SECONDS = 300
DEFAULT_CORES_PER_WORKER = 2.0
DEFAULT_MEM_GB_PER_WORKER = 4.0
DEFAULT_MIN_MEMPCT = 30.0
DEFAULT_PRESSURE_MEMPCT_BAND = 5.0
DEFAULT_MAX_SWAP_GB = 8.0
DEFAULT_HARD_SWAP_MULTIPLIER = 1.5
DEFAULT_PRESSURE_SWAP_RATIO = 0.75
DEFAULT_SWAP_ACTIVE_MEMPCT = 50.0
DEFAULT_MAX_FSEVENTSD_MB = 4096.0
MEMFREE = re.compile(r'\bmemfree=(?P<gb>[0-9]+(?:\.[0-9]+)?)')
MEMTOTAL = re.compile(r'\bmemtotal=(?P<gb>[0-9]+(?:\.[0-9]+)?)')
SWAPUSED = re.compile(r'\bswapused=(?P<gb>[0-9]+(?:\.[0-9]+)?)')
MEMPCT = re.compile(r'\bmempct=(?P<pct>[0-9]+(?:\.[0-9]+)?)%?')
FSEVENTSD_MB = re.compile(r'\bfseventsd_mb=(?P<mb>[0-9]+(?:\.[0-9]+)?)')
BROWSER_ROLE_LINE = re.compile(r'^Host role:\s*browser\s*$', re.IGNORECASE | re.MULTILINE)
LOAD_LINE = re.compile(
    r'^(?P<host>[A-Za-z0-9._-]+)\s+.*\bcores=(?P<cores>[0-9]+).*'
    r'\bload=(?P<load>[0-9]+(?:\.[0-9]+)?)(?:\s+(?P<load5>[0-9]+(?:\.[0-9]+)?))?',
)
ROLE_STAMP = re.compile(r'^Worker role:\s*([a-z0-9-]+)\s*$', re.MULTILINE)
BROWSER_NO_LINE = re.compile(r'^Browser:\s*no\s*$', re.IGNORECASE | re.MULTILINE)
# Roles whose gate runs Playwright browser tests: a deploy and a verifier (qa-sdet).
BROWSER_TEST_ROLES = frozenset({'release-manager', 'qa-sdet'})
UNREACHABLE = re.compile(r'\bunreachable\b', re.IGNORECASE)


def expand(path: str) -> str:
    return os.path.expanduser(path)


def config_path(explicit: str | None) -> Path:
    if explicit:
        return Path(expand(explicit))
    env = os.environ.get('FLEET_WATCH_CONFIG') or os.environ.get('FLEET_PLACEMENT_CONFIG')
    if env:
        return Path(expand(env))
    return Path(expand('~/.config/fleet-watch/config.json'))


class FleetConfigError(Exception):
    pass


class FleetConfigMissing(FleetConfigError):
    pass


class LoadSensorError(Exception):
    pass


def load_config(path: Path) -> dict:
    if not path.is_file():
        raise FleetConfigMissing(path)
    try:
        with path.open(encoding='utf-8') as fh:
            data = json.load(fh)
    except (OSError, json.JSONDecodeError) as exc:
        raise FleetConfigError(f'worker-placement: unreadable fleet config {path} ({exc})') from exc
    if not isinstance(data, dict):
        raise FleetConfigError(f'worker-placement: fleet config must be a JSON object ({path})')
    data['_config_path'] = str(path)
    return data


def load_sensor_path(config: dict) -> Path:
    placement = config.get('worker_placement') or {}
    if isinstance(placement, dict):
        for key in ('load_sensor', 'fleet_load'):
            raw = placement.get(key)
            if isinstance(raw, str) and raw.strip():
                return Path(expand(raw.strip()))
    env = os.environ.get('FLEET_LOAD_SCRIPT') or os.environ.get('WORKER_PLACEMENT_LOAD_SCRIPT')
    if env:
        return Path(expand(env))
    return Path(expand('~/.claude/state/fleet-load.sh'))


class LoadSample(tuple):
    """4-tuple (load, cores, load5, memfree) with optional memory telemetry attributes."""

    def __new__(
        cls,
        load: float,
        cores: int,
        load5: float,
        memfree: float | None,
        memtotal: float | None = None,
        swapused: float | None = None,
        mempct: float | None = None,
        fseventsd_mb: float | None = None,
    ) -> 'LoadSample':
        obj = super().__new__(cls, (load, cores, load5, memfree))
        obj.memtotal = memtotal
        obj.swapused = swapused
        obj.mempct = mempct
        obj.fseventsd_mb = fseventsd_mb
        return obj


class _Candidate(NamedTuple):
    small: bool
    share: float
    mem_warn: int
    load_ratio: float
    mem_rank: tuple[float, float, float]
    index: int
    host: str
    load: float
    ceiling: float
    workers: int
    cap: int
    cores: int


def _match_float(pattern: re.Pattern[str], line: str, group: str) -> float | None:
    match = pattern.search(line)
    if not match:
        return None
    val = float(match.group(group))
    return val if math.isfinite(val) else None


def sample_memory(sample: tuple) -> tuple[float | None, float | None, float | None, float | None]:
    """Extract (memfree, memtotal, swapused, mempct) from a LoadSample or legacy 4-tuple."""
    memfree = sample[3] if len(sample) >= 4 else None
    return (
        memfree,
        getattr(sample, 'memtotal', None),
        getattr(sample, 'swapused', None),
        getattr(sample, 'mempct', None),
    )


def read_loads(sensor: Path, timeout: float) -> dict[str, LoadSample | None]:
    if not sensor.is_file():
        raise LoadSensorError(f'missing load sensor {sensor}')
    try:
        proc = subprocess.run(
            ['bash', str(sensor)],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise LoadSensorError(f'load sensor failed ({exc})') from exc
    if proc.returncode != 0:
        raise LoadSensorError('load sensor failed')
    out: dict[str, LoadSample | None] = {}
    for line in proc.stdout.splitlines():
        if UNREACHABLE.search(line):
            host = line.split(None, 1)[0] if line.split() else ''
            if host:
                out[host] = None
            continue
        match = LOAD_LINE.match(line.strip())
        if not match:
            continue
        host = match.group('host')
        try:
            load = float(match.group('load'))
            load5 = float(match.group('load5')) if match.group('load5') else load
            cores = int(match.group('cores'))
            if cores < 1:
                cores = 1
            out[host] = LoadSample(
                load,
                cores,
                load5,
                _match_float(MEMFREE, line, 'gb'),
                memtotal=_match_float(MEMTOTAL, line, 'gb'),
                swapused=_match_float(SWAPUSED, line, 'gb'),
                mempct=_match_float(MEMPCT, line, 'pct'),
                fseventsd_mb=_match_float(FSEVENTSD_MB, line, 'mb'),
            )
        except ValueError:
            out[host] = None
    return out


def placement_order(config: dict) -> list[str]:
    """Every host_caps host. worker_placement.order only ranks them for ties."""
    host_caps = config.get('host_caps') or {}
    if not isinstance(host_caps, dict) or not host_caps:
        return []
    placement = config.get('worker_placement') or {}
    if isinstance(placement, dict):
        order = placement.get('order')
        if isinstance(order, list) and all(isinstance(h, str) and h for h in order):
            ranked = [h for h in order if h in host_caps]
            return ranked + [h for h in host_caps if h not in ranked]
    local_host = config.get('local_host')
    local = local_host if isinstance(local_host, str) and local_host in host_caps else None
    others = [h for h in host_caps if h != local]
    ceilings = config.get('host_load_ceilings') if isinstance(config.get('host_load_ceilings'), dict) else {}
    others.sort(key=lambda h: (float(ceilings.get(h, 9999)), h))
    if local:
        return [local] + others
    return others


def host_roles(config: dict) -> dict[str, str]:
    placement = config.get('worker_placement') or {}
    roles = placement.get('roles') if isinstance(placement, dict) else None
    if isinstance(roles, dict):
        return {str(k): str(v) for k, v in roles.items()}
    return {}


def task_kind(spec_path: Path | None) -> str:
    if spec_path is None or not spec_path.is_file():
        return 'code'
    try:
        text = spec_path.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return 'code'
    return 'browser' if BROWSER_ROLE_LINE.search(text) else 'code'


HEAVY_LINE = re.compile(r'^Heavy:\s*yes\b', re.IGNORECASE | re.MULTILINE)
SIMULATOR_LINE = re.compile(r'^Simulator:\s*yes\b', re.IGNORECASE | re.MULTILINE)
ANDROID_LINE = re.compile(r'^Android:\s*yes\b', re.IGNORECASE | re.MULTILINE)
HEAVY_HOLD_SECONDS = 6 * 3600  # a started heavy worker holds its host's one heavy slot this long, unless it settles


def heavy_start(spec_path: Path | None) -> bool:
    """True only when the brief carries a `Heavy: yes` line, copied from its issue (owner decision 2026-12-02, #2292).

    The role and the words in the brief never make a start heavy. Builds, deploys and simulator runs put
    `Heavy: yes` on the issue.
    """
    if spec_path is None or not spec_path.is_file():
        return False
    try:
        text = spec_path.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return False
    return bool(HEAVY_LINE.search(text))


# #2671: a second axis beside heavy_start. Job weight only steers which host a job prefers and the load per core it
# may start at. It never takes the heavy slot, the light_only_hosts hold or the coordinator budget: only `Heavy: yes`
# does that (#2292). A command counts only where a command starts (a line, a list item, `$ `, `&&`, `;`, `Verify:`),
# so a brief that names gradlew or Playwright in a sentence stays light.
SMALL_HOST_CORES = 8  # a host with this many cores or fewer is small: heavy jobs go to a big host when one has room
BIG_HOST_CORES = 10
SMALL_HOST_HEAVY_LOAD_PER_CORE = 0.6
HEAVY_LOAD_PER_CORE = 0.75
_CMD_START = r'(?:^[ \t]*(?:[-*][ \t]+)?(?:\$[ \t]+)?`?|&&[ \t]*|;[ \t]*|\bVerify:[ \t]*`?)'
HEAVY_COMMAND = re.compile(
    _CMD_START + r'(?:(?:\S*/)?gradlew\b|xcodebuild\b|(?:(?:bunx|npx|pnpm|yarn)[ \t]+(?:exec[ \t]+)?)?playwright[ \t]+test\b)',
    re.IGNORECASE | re.MULTILINE,
)
ANDROID_PATH_LINE = re.compile(r'^[ \t]*(?:[-*][ \t]+)?`?android/', re.MULTILINE)
SIZE_L = re.compile(r'^Size:[ \t]*L\b|\bsize:L\b', re.MULTILINE)
WEIGHT_LINES = (HEAVY_LINE, SIMULATOR_LINE, ANDROID_LINE)


def is_builder_role(role: str | None) -> bool:
    return bool(role) and (role.startswith('fullstack-dev') or role == 'builder')


def classify_job_weight(spec_text: str | None, role: str | None = None, tier: str | None = None) -> str:
    """'heavy' for an Android Gradle, Xcode or simulator, Playwright, or size:L / strong builder job; else 'light'."""
    text = spec_text or ''
    if role is None:
        stamp = ROLE_STAMP.search(text)
        role = stamp.group(1) if stamp else None
    if any(line.search(text) for line in WEIGHT_LINES) or HEAVY_COMMAND.search(text) or ANDROID_PATH_LINE.search(text):
        return 'heavy'
    if is_builder_role(role) and ((tier or '').lower() == 'strong' or SIZE_L.search(text)):
        return 'heavy'
    return 'light'


def spec_weight(spec_path: Path | None, tier: str | None = None) -> str:
    if spec_path is None or not spec_path.is_file():
        return 'light'
    try:
        text = spec_path.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return 'light'
    return classify_job_weight(text, None, tier)


def heavy_weight_refusal(load: float, cores: int, small_busy: bool) -> str | None:
    """Why a heavy weight job may not start on this host now, as a refusal token, or None."""
    per_core = load / cores if cores > 0 else math.inf
    if per_core >= HEAVY_LOAD_PER_CORE:
        return 'heavy_load(%s/%d cores)' % (load, cores)
    if cores <= SMALL_HOST_CORES:
        if small_busy:
            return 'heavy_lock'
        if per_core >= SMALL_HOST_HEAVY_LOAD_PER_CORE:
            return 'heavy_small_host(cores=%d,load=%s)' % (cores, load)
    return None


DEFAULT_HEAVY_SLOTS = 2  # what heavy-gate.py itself falls back to
HEAVY_SLOTS_TIMEOUT_SECONDS = 10  # the pick holds the recent starts lock meanwhile
# A plain ssh shell has no homebrew on its PATH, and the asdf python3 shim needs asdf from there.
REMOTE_SLOTS_COMMAND = 'PATH="$PATH:/opt/homebrew/bin:/usr/local/bin" python3 "$HOME/dotfiles/script/heavy-gate.py" slots'


def heavy_slots(host: str, is_local: bool) -> int:
    """How many heavy jobs the host's own heavy gate runs at once (its slots.conf, read by heavy-gate.py slots, #2941)."""
    if is_local:
        command = [sys.executable, str(Path(__file__).resolve().parent / 'heavy-gate.py'), 'slots']
    else:
        command = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5', host, REMOTE_SLOTS_COMMAND]
    try:
        proc = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors='replace',
                              timeout=HEAVY_SLOTS_TIMEOUT_SECONDS, check=False)
        value = proc.stdout.strip()
        if proc.returncode == 0 and re.fullmatch(r'[1-9][0-9]{0,3}', value):
            return int(value)
        problem = 'exit %d' % proc.returncode if proc.returncode else 'not a whole number of 1 or more'
    except subprocess.TimeoutExpired:
        problem = 'timed out'
    except OSError as exc:
        problem = str(exc)
    print('worker-placement: heavy slots of %s unreadable (%s); using %d' % (host, problem, DEFAULT_HEAVY_SLOTS),
          file=sys.stderr)
    return DEFAULT_HEAVY_SLOTS


def heavy_slots_refusal(host: str, claims: list[dict], is_local: bool) -> str | None:
    """Why a heavy weight job finds no free heavy slot on this host, or None. A host with no claim is never asked."""
    running = sum(1 for row in claims if row['host'] == host)
    if not running:
        return None
    slots = heavy_slots(host, is_local)
    return 'heavy_slots(%d/%d)' % (running, slots) if running >= slots else None


def needs_simulator(spec_path: Path | None) -> bool:
    """True when the brief says `Simulator: yes` (an iOS only PR verifier, #2139). It needs a booted simulator."""
    if spec_path is None or not spec_path.is_file():
        return False
    try:
        return bool(SIMULATOR_LINE.search(spec_path.read_text(encoding='utf-8', errors='replace')))
    except OSError:
        return False


def needs_android(spec_path: Path | None) -> bool:
    """True when the brief says `Android: yes` (an android/ PR verifier, #2512). It needs an Android device or emulator."""
    if spec_path is None or not spec_path.is_file():
        return False
    try:
        return bool(ANDROID_LINE.search(spec_path.read_text(encoding='utf-8', errors='replace')))
    except OSError:
        return True  # unreadable: hold for an android host rather than place it anywhere


def ios_hosts(config: dict) -> set[str] | None:
    """Lowercase ios_hosts of the fleet config, or None when the key is absent (#2139)."""
    hosts = config.get('ios_hosts')
    if not isinstance(hosts, list):
        return None
    return {str(h).lower() for h in hosts}


def android_hosts(config: dict) -> set[str] | None:
    """Lowercase android_hosts of the fleet config, or None when the key is absent (#2512)."""
    hosts = config.get('android_hosts')
    if not isinstance(hosts, list):
        return None
    return {str(h).lower() for h in hosts}


# #2851: only a host holding the distribution certificate can sign a TestFlight or App Store upload.
IOS_RELEASE_ROLE_LINE = re.compile(r'^Host role:\s*ios-release\s*$', re.IGNORECASE | re.MULTILINE)
IOS_RELEASE_COMMAND = re.compile(
    r'\bios-publish\.ts\b|\bios-testflight\.sh\b|\bios-consumer-testflight\.sh\b|\bxcodebuild\b[^\n]*archive', re.IGNORECASE)


def needs_ios_release(spec_path: Path | None) -> bool:
    """True for a `Host role: ios-release` line, or a release command in a brief stamped release-manager or not stamped.

    Another role that names a release script edits or reviews it, so its brief is not a release."""
    if spec_path is None or not spec_path.is_file():
        return False
    try:
        text = spec_path.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return False
    if IOS_RELEASE_ROLE_LINE.search(text):
        return True
    role = ROLE_STAMP.search(text)
    return (role is None or role.group(1) == 'release-manager') and bool(IOS_RELEASE_COMMAND.search(text))


def ios_release_hosts(config: dict) -> list[str]:
    """ios_release_hosts of the fleet config as written; empty when the key is absent or lists nothing (no rule)."""
    hosts = config.get('ios_release_hosts')
    return [str(h) for h in hosts] if isinstance(hosts, list) else []


def ios_release_refusal(config: dict, host: str, spec_path: Path | None) -> str | None:
    """Why an iOS release cannot start on a host the caller chose, or None. The ios_hosts fallback never refuses."""
    listed = ios_release_hosts(config)
    if not listed or host.lower() in {h.lower() for h in listed} or not needs_ios_release(spec_path):
        return None
    return 'not an ios_release_hosts host, an iOS release cannot be signed there; ios_release_hosts: %s' % ', '.join(listed)


def light_only_hosts(config: dict) -> set[str]:
    """Lowercase light_only_hosts of the fleet config; empty when the key is absent (#1965)."""
    hosts = config.get('light_only_hosts')
    return {str(h).lower() for h in hosts} if isinstance(hosts, list) else set()


def needs_browser_host(spec_path: Path | None) -> bool:
    """True when the brief's `Worker role:` stamp is a role whose gate runs browser tests.

    A qa-sdet brief with a `Browser: no` line in the block right under its `Refs` line needs none: fleet-watch writes
    it for a PR with no UI to check (#2345). Later lines quote other text and never count."""
    if spec_path is None or not spec_path.is_file():
        return False
    try:
        text = spec_path.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return False
    match = ROLE_STAMP.search(text)
    if not match or match.group(1) not in BROWSER_TEST_ROLES:
        return False
    if match.group(1) != 'qa-sdet':
        return True
    refs = re.search(r'^Refs \S+#\d+$', text, re.MULTILINE)
    return not (refs and BROWSER_NO_LINE.search(text[refs.start():].split('\n\n', 1)[0]))


def browser_hosts(config: dict) -> set[str] | None:
    """Lowercase browser_hosts of the fleet config, or None when the key is absent (no rule)."""
    hosts = config.get('browser_hosts')
    if not isinstance(hosts, list):
        return None
    return {str(h).lower() for h in hosts}


def ship_local_path() -> Path:
    """The coordinator's script/ship.local.json, or WORKER_PLACEMENT_SHIP_LOCAL when a test points elsewhere."""
    override = os.environ.get('WORKER_PLACEMENT_SHIP_LOCAL')
    if override and override.strip():
        return Path(expand(override.strip()))
    return Path(__file__).resolve().parent / 'ship.local.json'


def _read_ship_local(path: Path) -> dict | None:
    """Parsed overlay, {} when the file is present but unusable, None when the file is absent.

    The file is gitignored, so a checkout without the coordinator overlay has none. That is not a refusal.
    """
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, json.JSONDecodeError):
        return {}
    return data if isinstance(data, dict) else {}


def _live_check_configured(data: dict, repo: str) -> bool:
    """True when live_check_server has an object for owner/repo, the repo name, or default."""
    servers = data.get('live_check_server')
    if not isinstance(servers, dict):
        return False
    keys = [repo]
    if '/' in repo:
        keys.append(repo.rsplit('/', 1)[-1])
    keys.append('default')
    return any(isinstance(servers.get(key), dict) for key in keys)


def live_check_refusal(spec_path: Path | None) -> str | None:
    """Refuse a qa-sdet browser verifier when ship.local.json has no live_check_server entry (#2504).

    Same place as the browser_hosts rule: pick and --on both refuse, and the reason is not a heavy_rule,
    so worker-startup.sh lifts it only for an explicit --force-host. fleet-watch never passes that flag.
    A release-manager start is not this gate. A missing ship.local.json is not a refusal.
    """
    if not needs_browser_host(spec_path) or spec_path is None:
        return None
    try:
        text = spec_path.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return None
    role = ROLE_STAMP.search(text)
    if not role or role.group(1) != 'qa-sdet':
        return None
    refs = re.search(r'^Refs (\S+)#\d+$', text, re.MULTILINE)
    if not refs:
        return None
    repo = refs.group(1)
    data = _read_ship_local(ship_local_path())
    if data is None or _live_check_configured(data, repo):
        return None
    return 'no live_check_server config for %s in script/ship.local.json' % repo


def ceiling_for(host: str, config: dict) -> float | None:
    ceilings = config.get('host_load_ceilings')
    if isinstance(ceilings, dict) and host in ceilings:
        try:
            return float(ceilings[host])
        except (TypeError, ValueError):
            return None
    return None


def repo_map_key(repo_selector: str | None) -> str | None:
    if not repo_selector:
        return None
    sel = repo_selector.strip()
    if sel.startswith('id:'):
        return sel[3:].strip() or None
    if sel.startswith('path:'):
        return sel[5:].strip() or None
    return sel or None


def repos_for_env(config: dict) -> dict[str, dict[str, str]]:
    placement = config.get('worker_placement') or {}
    if not isinstance(placement, dict):
        return {}
    raw = placement.get('repos')
    if not isinstance(raw, dict):
        return {}
    out: dict[str, dict[str, str]] = {}
    for env, mapping in raw.items():
        if not isinstance(env, str) or not isinstance(mapping, dict):
            continue
        out[env] = {str(k): str(v) for k, v in mapping.items() if isinstance(v, str) and v.strip()}
    return out


def _norm_path(raw: str) -> str:
    expanded = os.path.expanduser(raw.strip())
    if not expanded:
        return ''
    if _is_path_like(expanded):
        expanded = os.path.abspath(expanded)
    return expanded.rstrip('/') or '/' if expanded.startswith('/') else expanded.rstrip('/')


def _is_path_like(value: str) -> bool:
    return value.startswith(('/', '~/', './', '../')) or value in ('~', '.', '..')


def _git_origin_slug(path: str) -> str | None:
    if not os.path.isdir(path):
        return None
    try:
        proc = subprocess.run(
            ['git', '-C', path, 'remote', 'get-url', 'origin'],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0:
        return None
    url = proc.stdout.strip()
    match = re.match(r'^(?:git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+?)(?:\.git)?$', url)
    return match.group(1) if match else None


def _repo_roots_maps(config: dict) -> tuple[dict[str, str], dict[str, str], dict[str, dict[str, str]]]:
    """Return (path_to_slug, slug_to_path, env_slug_paths) from fleet config repo_roots blocks."""
    local_host = config.get('local_host') if isinstance(config.get('local_host'), str) else None
    path_to_slug: dict[str, str] = {}
    slug_to_path: dict[str, str] = {}
    env_slug_paths: dict[str, dict[str, str]] = {}

    def record_slug_path(slug: str, raw_path: str, host: str | None = None) -> None:
        if not isinstance(raw_path, str) or not raw_path.strip():
            return
        norm = _norm_path(raw_path)
        if norm and norm not in path_to_slug:
            path_to_slug[norm] = slug
        if host is None or host == local_host or slug not in slug_to_path:
            slug_to_path[slug] = norm
        if host:
            env_slug_paths.setdefault(host, {})[slug] = raw_path.strip()

    for block in (
        config.get('repo_roots'),
        (config.get('issue_scan') or {}).get('repo_roots') if isinstance(config.get('issue_scan'), dict) else None,
        (config.get('babysit') or {}).get('repo_roots') if isinstance(config.get('babysit'), dict) else None,
    ):
        if isinstance(block, list):
            for raw_path in block:
                if not isinstance(raw_path, str) or not raw_path.strip():
                    continue
                norm = _norm_path(raw_path)
                slug = _git_origin_slug(norm)
                if slug:
                    record_slug_path(slug, norm)
            continue
        if not isinstance(block, dict):
            continue
        for slug, val in block.items():
            if not isinstance(slug, str) or not slug.strip():
                continue
            if isinstance(val, str):
                record_slug_path(slug.strip(), val)
            elif isinstance(val, dict):
                for host, host_path in val.items():
                    if isinstance(host, str) and host.strip() and isinstance(host_path, str):
                        record_slug_path(slug.strip(), host_path, host.strip())

    placement = config.get('worker_placement') or {}
    if isinstance(placement, dict) and isinstance(placement.get('repo_roots'), dict):
        for env, entries in placement['repo_roots'].items():
            if not isinstance(env, str) or not env.strip() or not isinstance(entries, dict):
                continue
            for slug, env_path in entries.items():
                if isinstance(slug, str) and slug.strip() and isinstance(env_path, str) and env_path.strip():
                    record_slug_path(slug.strip(), env_path, env.strip())

    return path_to_slug, slug_to_path, env_slug_paths


def translate_repo(
    config: dict,
    environment: str,
    repo_selector: str,
    repo_path: str | None = None,
) -> str | None:
    mapping = repos_for_env(config).get(environment) or {}
    norm_mapping: dict[str, str] = {}
    for k, v in mapping.items():
        norm_mapping[k] = v
        stripped = repo_map_key(k)
        if stripped and (_is_path_like(stripped) or k.startswith('path:')):
            norm_mapping.setdefault(_norm_path(stripped), v)

    path_to_slug, slug_to_path, env_slug_paths = _repo_roots_maps(config)
    selectors = [s for s in (repo_selector, repo_path) if isinstance(s, str) and s.strip()]
    candidates: list[str] = []
    slugs: list[str] = []

    def add_candidate(val: str | None) -> None:
        if val and val not in candidates:
            candidates.append(val)

    for sel in selectors:
        add_candidate(sel)
        key = repo_map_key(sel)
        if not key:
            continue
        add_candidate(key)
        if _is_path_like(key) or sel.startswith('path:'):
            norm = _norm_path(key)
            add_candidate(norm)
            add_candidate('path:' + norm)
            slug = path_to_slug.get(norm) or _git_origin_slug(norm)
            if slug:
                if slug not in slugs:
                    slugs.append(slug)
                add_candidate(slug)
                root_p = slug_to_path.get(slug)
                if root_p:
                    add_candidate(root_p)
                    add_candidate('path:' + root_p)
        else:
            if '/' in key and key not in slugs:
                slugs.append(key)
            root_p = slug_to_path.get(key)
            if root_p:
                add_candidate(root_p)
                add_candidate('path:' + root_p)

    for cand in candidates:
        mapped = norm_mapping.get(cand)
        if mapped:
            return mapped

    env_paths = env_slug_paths.get(environment) or {}
    for slug in slugs:
        remote_path = env_paths.get(slug)
        if remote_path:
            if remote_path.startswith(('id:', 'path:')):
                return remote_path
            return 'path:' + remote_path

    return None


def host_has_repo_mapping(
    config: dict,
    host: str,
    local_host: str | None,
    repo_selector: str | None,
    repo_path: str | None = None,
) -> bool:
    if not repo_selector or host == local_host:
        return True
    return translate_repo(config, host, repo_selector, repo_path=repo_path) is not None


def host_over_load(
    host: str,
    load: float,
    cores: int,
    ceiling: float,
    local_host: str | None,
) -> bool:
    if load >= ceiling:
        return True
    if host != local_host or cores < 1:
        return False
    return (load / cores) >= LOCAL_MAX_LOAD_PER_CORE


def eligible_hosts(order: list[str], config: dict, kind: str, roles: dict[str, str]) -> list[str]:
    host_caps = config.get('host_caps') or {}
    if not isinstance(host_caps, dict):
        host_caps = {}
    picked: list[str] = []
    for host in order:
        if host not in host_caps:
            continue
        role = roles.get(host, 'code')
        if kind == 'browser':
            if role != BROWSER_ROLE:
                continue
        else:
            if role in NON_WORKER_ROLES or role == BROWSER_ROLE:
                continue
        picked.append(host)
    return picked


def host_caps_of(config: dict) -> dict[str, int]:
    raw = config.get('host_caps') or {}
    out: dict[str, int] = {}
    if isinstance(raw, dict):
        for host, cap in raw.items():
            try:
                out[str(host)] = int(cap)
            except (TypeError, ValueError):
                continue
    return out


def load_fleet_watch():
    path = Path(__file__).resolve().parent / 'fleet-watch.py'
    spec = importlib.util.spec_from_file_location('fleet_watch_for_placement', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_usage_gate():
    path = Path(__file__).resolve().parent / 'usage-gate.py'
    spec = importlib.util.spec_from_file_location('usage_gate_for_placement', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


GATE_CHECK_TIMEOUT = 30


def claude_gate_status(environment: str | None) -> tuple[str | None, float | None, str | None, str | None]:
    """(verdict, headroom, org_uuid, reason) from usage-gate check for a Claude host.

    Returns (None, None, None, None) with a warning when the gate binary fails unexpectedly.
    """
    cli = os.environ.get('USAGE_GATE_CLI') or str(Path(__file__).resolve().parent / 'usage-gate.py')
    cmd = [sys.executable, cli, 'check', '--provider', 'claude'] + (['--host', environment] if environment else [])
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=GATE_CHECK_TIMEOUT, check=False)
    except (subprocess.TimeoutExpired, OSError):
        return 'unknown', None, None, 'usage gate timeout or error'
    verdict = {0: 'allowed', 3: 'blocked', 4: 'unknown'}.get(proc.returncode)
    if verdict is None:
        print('worker-placement: warning: usage gate check failed (exit %s); placing by load only' % proc.returncode, file=sys.stderr)
        return None, None, None, None
    headroom: float | None = None
    org_uuid: str | None = None
    reason: str | None = None
    raw = proc.stdout.strip() if isinstance(getattr(proc, 'stdout', None), str) else ''
    if raw:
        try:
            payload = json.loads(raw)
        except ValueError:
            payload = None
        if isinstance(payload, dict):
            if payload.get('verdict') in ('allowed', 'blocked', 'unknown'):
                verdict = payload['verdict']
            hr = payload.get('headroom')
            if not isinstance(hr, bool) and isinstance(hr, (int, float)) and math.isfinite(float(hr)):
                headroom = float(hr)
            raw_org = payload.get('org_uuid')
            if isinstance(raw_org, str) and raw_org.strip():
                org_uuid = raw_org.strip()
            raw_reason = payload.get('reason')
            if isinstance(raw_reason, str) and raw_reason.strip():
                reason = raw_reason.strip()
    return verdict, headroom, org_uuid, reason


def claude_gate_verdict(environment: str | None) -> str | None:
    """allowed, blocked or unknown from the same usage gate check the start runs; None, with a warning, when it broke."""
    return claude_gate_status(environment)[0]


def _antigravity_gate_check(
    environment: str | None,
    model: str | None = None,
    allow_switch: bool = False,
) -> tuple[str | None, float | None, bool, int | None]:
    """(verdict, headroom, blind, running) from usage-gate check for an Antigravity host and model pool.

    Defaults to --no-switch so worker-placement prefers hosts already on a healthy Antigravity
    account before considering an account switch on an idle host. Uses active_headroom when
    present so a multi-account host does not outrank a single-host peer with higher active
    headroom. Returns (None, None, False, None) with a warning when the gate binary fails unexpectedly.
    """
    cli = os.environ.get('USAGE_GATE_CLI') or str(Path(__file__).resolve().parent / 'usage-gate.py')
    cmd = [sys.executable, cli, 'check', '--provider', 'antigravity']
    if model:
        cmd += ['--model', model]
    if environment:
        cmd += ['--host', environment]
    if not allow_switch:
        cmd.append('--no-switch')
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=GATE_CHECK_TIMEOUT, check=False)
    except (subprocess.TimeoutExpired, OSError):
        return 'unknown', None, False, None
    verdict = {0: 'allowed', 3: 'blocked', 4: 'unknown'}.get(proc.returncode)
    if verdict is None:
        print('worker-placement: warning: antigravity usage gate check failed (exit %s); placing by load only' % proc.returncode, file=sys.stderr)
        return None, None, False, None
    headroom: float | None = None
    blind = False
    running: int | None = None
    raw = proc.stdout.strip() if isinstance(getattr(proc, 'stdout', None), str) else ''
    if raw:
        try:
            payload = json.loads(raw)
        except ValueError:
            payload = None
        if isinstance(payload, dict):
            if payload.get('verdict') in ('allowed', 'blocked', 'unknown'):
                verdict = payload['verdict']
            hr = payload.get('active_headroom') if payload.get('active_headroom') is not None else payload.get('headroom')
            if not isinstance(hr, bool) and isinstance(hr, (int, float)) and math.isfinite(float(hr)):
                headroom = float(hr)
            blind = bool(payload.get('blind'))
            raw_running = payload.get('running')
            if isinstance(raw_running, int) and not isinstance(raw_running, bool) and raw_running >= 0:
                running = raw_running
    return verdict, headroom, blind, running


def antigravity_gate_status(
    environment: str | None,
    model: str | None = None,
    allow_switch: bool = False,
) -> tuple[str | None, float | None, bool]:
    """(verdict, headroom, blind) from usage-gate check for an Antigravity host and model pool."""
    verdict, headroom, blind, _running = _antigravity_gate_check(environment, model=model, allow_switch=allow_switch)
    return verdict, headroom, blind


def load_agy_signin():
    path = Path(__file__).resolve().parent / 'agy-signin.py'
    spec = importlib.util.spec_from_file_location('agy_signin_for_placement', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def live_worker_counts(config: dict, hosts: list[str]) -> tuple[dict[str, int], set[str], set[str]] | None:
    """Occupied workers per host, counted the way fleet-watch admit counts them, every dispatch id the inventory knows,
    and the ids already released (a released heavy worker holds no heavy slot).

    None when the inventory cannot be read; the caller then counts 0 live workers (recent starts still count).
    WORKER_PLACEMENT_COUNT_WORKERS=0 skips the inventory (tests without an orca fake), the same as a failed read.
    """
    if os.environ.get('WORKER_PLACEMENT_COUNT_WORKERS') == '0':
        return None
    try:
        fw = load_fleet_watch()
        config, _adopted = fw.resolve_pass_config(dict(config), config.get('_config_path') or '')
        workers = fw.deduplicate_workers(fw.fetch_workers(config))
        env_names = fw._resolve_env_names(workers, config, None)
        released = fw.persisted_released_ids(os.environ.get('FLEET_WATCH_STATE'))
        # A settled worker (exited, finished or released in Orca) holds no heavy slot, whether or not fleet-watch released
        # it. Its seat is counted by admit as before; only the heavy slot is dropped.
        settled = set(released) | {w['dispatchId'] for w in workers if isinstance(w, dict) and isinstance(w.get('dispatchId'), str)
                                   and (fw.worker_terminal_released(w) or not fw.worker_row_is_live(w))}
        counts: dict[str, int] = {}
        for host in hosts:
            receipt = fw.admit(host, config, workers=workers, env_names=env_names, released_ids=released)
            counts[host] = int(receipt.get('occupied') or 0)
        known = {w['dispatchId'] for w in workers if isinstance(w, dict) and isinstance(w.get('dispatchId'), str)}
        return counts, known | set(released), settled
    except Exception as exc:  # inventory is advisory; never block placement on it
        print('worker-placement: worker count unavailable (%s); placing on load only' % exc, file=sys.stderr)
        return None


def recent_start_seconds(config: dict) -> float:
    placement = config.get('worker_placement') or {}
    raw = placement.get('recent_start_seconds') if isinstance(placement, dict) else None
    try:
        return float(raw) if raw is not None else float(DEFAULT_RECENT_START_SECONDS)
    except (TypeError, ValueError):
        return float(DEFAULT_RECENT_START_SECONDS)


def placement_float(config: dict, key: str, default: float) -> float:
    placement = config.get('worker_placement') or {}
    raw = placement.get(key) if isinstance(placement, dict) else None
    try:
        value = float(raw) if raw is not None else default
    except (TypeError, ValueError):
        return default
    return value if value > 0 else default


# #2229: the coordinator host holds a workload budget, not a fixed refusal: up to this many small jobs, or exactly one
# heavy job, never both. The coordinator session itself is not a worker and does not count.
COORDINATOR_SMALL_JOBS = 5


def coordinator_budget_refusal(heavy: bool, workers: int, heavy_running: bool) -> str | None:
    """Why the coordinator host takes no more work now, or None when the budget has room."""
    if heavy:
        if workers > 0 or heavy_running:
            return 'a heavy job needs the coordinator host idle (%d job(s) run there)' % workers
        return None
    if heavy_running:
        return 'a heavy job runs there, no other job starts beside it'
    if workers >= COORDINATOR_SMALL_JOBS:
        return '%d small jobs run there (the limit is %d)' % (workers, COORDINATOR_SMALL_JOBS)
    return None


def scaled_cap(cap: int, cores: int, cores_per_worker: float) -> int:
    """host_caps never goes up; a host with few cores takes fewer workers than its cap."""
    if cap <= 0:
        return cap
    return max(1, min(cap, int(cores // cores_per_worker)))


def memory_threshold(config: dict, key: str, default: float, allow_zero: bool = False) -> float:
    placement = config.get('worker_placement') or {}
    raw = placement.get(key) if isinstance(placement, dict) and placement.get(key) is not None else config.get(key)
    try:
        value = float(raw) if raw is not None else default
    except (TypeError, ValueError):
        return default
    if allow_zero:
        return value if value >= 0 else default
    return value if value > 0 else default


def memory_pressure_reason(
    mem_free: float | None,
    recent_starts: int,
    gb_per_worker: float,
    mempct: float | None = None,
    swapused: float | None = None,
    min_free_gb: float | None = None,
    min_mempct: float = DEFAULT_MIN_MEMPCT,
    max_swap_gb: float = DEFAULT_MAX_SWAP_GB,
    fseventsd_mb: float | None = None,
    max_fseventsd_mb: float = DEFAULT_MAX_FSEVENTSD_MB,
) -> str | None:
    """Return a refusal token when the host is memory-pressured, or None when healthy.

    Legacy sensors that omit mempct, swapused, or fseventsd_mb skip those checks cleanly.
    """
    floor_gb = gb_per_worker if min_free_gb is None else min_free_gb
    hard_swap_gb = max_swap_gb * DEFAULT_HARD_SWAP_MULTIPLIER
    pressure_mempct = min_mempct + DEFAULT_PRESSURE_MEMPCT_BAND
    pressure_swap_gb = max_swap_gb * DEFAULT_PRESSURE_SWAP_RATIO
    parts: list[str] = []
    if mem_free is not None and mem_free - recent_starts * gb_per_worker < floor_gb:
        parts.append('free=%sGB' % mem_free)
    combined_swap = False
    if min_mempct > 0 and mempct is not None:
        if mempct < min_mempct:
            parts.append('mempct=%g%%<%g%%' % (mempct, min_mempct))
        elif mempct < pressure_mempct and swapused is not None and swapused >= pressure_swap_gb:
            parts.append('mempct=%g%%<%g%%' % (mempct, pressure_mempct))
            combined_swap = True
    if swapused is not None:
        if swapused >= hard_swap_gb:
            parts.append('swapused=%sGB>=%gGB' % (swapused, hard_swap_gb))
        elif swapused >= max_swap_gb and mempct is not None and mempct < DEFAULT_SWAP_ACTIVE_MEMPCT:
            parts.append('swapused=%sGB>=%gGB' % (swapused, max_swap_gb))
        elif combined_swap:
            parts.append('swapused=%sGB>=%gGB' % (swapused, pressure_swap_gb))
    if fseventsd_mb is not None and fseventsd_mb > max_fseventsd_mb:
        parts.append('fseventsd_mb=%g>%g' % (fseventsd_mb, max_fseventsd_mb))
    if not parts:
        return None
    return 'memory(%s)' % ','.join(parts)


def memory_full(
    mem_free: float | None,
    recent_starts: int,
    gb_per_worker: float,
    mempct: float | None = None,
    swapused: float | None = None,
    min_free_gb: float | None = None,
    min_mempct: float = DEFAULT_MIN_MEMPCT,
    max_swap_gb: float = DEFAULT_MAX_SWAP_GB,
    fseventsd_mb: float | None = None,
    max_fseventsd_mb: float = DEFAULT_MAX_FSEVENTSD_MB,
) -> bool:
    """True when free RAM, free percent, swap usage, or fseventsd RSS puts the host under memory pressure."""
    return memory_pressure_reason(
        mem_free,
        recent_starts,
        gb_per_worker,
        mempct=mempct,
        swapused=swapused,
        min_free_gb=min_free_gb,
        min_mempct=min_mempct,
        max_swap_gb=max_swap_gb,
        fseventsd_mb=fseventsd_mb,
        max_fseventsd_mb=max_fseventsd_mb,
    ) is not None


def memory_rank(
    mem_free: float | None,
    mempct: float | None,
    swapused: float | None,
) -> tuple[float, float, float]:
    """Lower is healthier: prefer lower swap, higher free %, then higher free GB."""
    return (
        swapused if swapused is not None else 0.0,
        -mempct if mempct is not None else 0.0,
        -mem_free if mem_free is not None else 0.0,
    )


def recent_file_path(config: dict) -> Path:
    env = os.environ.get('WORKER_PLACEMENT_RECENT_FILE')
    if env:
        return Path(expand(env))
    placement = config.get('worker_placement') or {}
    raw = placement.get('recent_file') if isinstance(placement, dict) else None
    if isinstance(raw, str) and raw.strip():
        return Path(expand(raw.strip()))
    return Path(expand('~/.claude/state/worker-placement-recent.json'))


def read_recent(path: Path, window: float, now: float) -> list[dict]:
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return []
    rows = data.get('starts') if isinstance(data, dict) else None
    if not isinstance(rows, list):
        return []
    keep = []
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get('host'), str):
            continue
        try:
            at = float(row.get('at'))
        except (TypeError, ValueError):
            continue
        heavy = row.get('heavy') is True
        weight = row.get('weight') == 'heavy'
        # A heavy claim bound to a dispatch outlives the window: its worker holds the host's heavy slot (#2068).
        # #2671: so does a heavy weight claim, so a second heavy build never stacks on a small host.
        if now - at > (HEAVY_HOLD_SECONDS if (heavy or weight) and isinstance(row.get('dispatch'), str) else window):
            continue
        claim = {'host': row['host'], 'at': at}
        for key in ('id', 'dispatch'):
            if isinstance(row.get(key), str) and row[key]:
                claim[key] = row[key]
        if heavy:
            claim['heavy'] = True
        if weight:
            claim['weight'] = 'heavy'
        keep.append(claim)
    return keep


def edit_recent(config: dict, change) -> bool:
    """Change the recent starts under their lock. change(rows) returns False to leave the file as it is."""
    path = recent_file_path(config)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        lock = open(str(path) + '.lock', 'a', encoding='utf-8')
    except OSError:
        return False
    with lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        rows = read_recent(path, recent_start_seconds(config), time.time())
        if not change(rows):
            return False
        tmp = path.with_name(path.name + '.tmp')
        try:
            tmp.write_text(json.dumps({'starts': rows}), encoding='utf-8')
            os.replace(tmp, path)
        except OSError:
            return False
    return True


def unrecord_start(config: dict, host: str, claim_id: str | None = None) -> bool:
    """Drop the claim of a start that failed before launching, so it frees its seat (#1273).

    With a claim id only that claim goes; without one, the newest claim for the host.
    """
    def drop(rows: list[dict]) -> bool:
        for index in range(len(rows) - 1, -1, -1):
            row = rows[index]
            if (row.get('id') == claim_id) if claim_id else (row['host'] == host):
                del rows[index]
                return True
        return False
    return edit_recent(config, drop)


def claim_row(host: str, spec_path: Path | None, tier: str | None) -> dict:
    """The recent-start claim of one start: its host, and whether it holds a heavy slot."""
    row = {'host': host, 'at': time.time(), 'id': uuid.uuid4().hex}
    if heavy_start(spec_path):
        row['heavy'] = True
    elif spec_weight(spec_path, tier) == 'heavy':
        row['weight'] = 'heavy'
    return row


def configured_host(config: dict, host: str) -> str:
    """The host_caps spelling of a host named with --on: claims are matched by exact name."""
    return {h.lower(): h for h in (config.get('host_caps') or {})}.get(host.lower(), host)


def record_start(config: dict, host: str, spec_path: Path | None, tier: str | None = None) -> dict:
    """Claim a host without judging it: a --force-host start lifted the refusal and still takes the slot (#2945)."""
    row = claim_row(configured_host(config, host), spec_path, tier)

    def add(rows: list[dict]) -> bool:
        rows.append(row)
        return True
    if not edit_recent(config, add):
        print('worker-placement: could not record start', file=sys.stderr)
        return {'host': row['host']}
    return {'host': row['host'], 'claim': row['id']}


def check_and_record(config: dict, host: str, spec_path: Path | None, repo_selector: str | None = None,
                     coordinator: bool = False, repo_path: str | None = None, tier: str | None = None) -> dict:
    """check_host, and claim an accepted host under the lock pick uses, so two starts never share the last slot (#2945)."""
    result: dict = {}
    row: dict = {}

    def judge(rows: list[dict]) -> bool:
        result.update(check_host(config, host, spec_path, repo_selector, coordinator, repo_path, tier))
        if not result.get('ok'):
            return False
        row.update(claim_row(configured_host(config, host), spec_path, tier))
        rows.append(row)
        return True
    if edit_recent(config, judge):
        result['host'], result['claim'] = row['host'], row['id']
    elif not result:  # the lock cannot be opened: judge without recording, as pick does
        result = check_host(config, host, spec_path, repo_selector, coordinator, repo_path, tier)
    if result.get('ok') and 'claim' not in result:
        print('worker-placement: could not record start', file=sys.stderr)
    return result


def bind_start(config: dict, claim_id: str, dispatch_id: str) -> bool:
    """Tie a recent-start claim to the dispatch it created, so the claim stops counting once the inventory lists it (#1411)."""
    def bind(rows: list[dict]) -> bool:
        for row in rows:
            if row.get('id') == claim_id:
                row['dispatch'] = dispatch_id
                return True
        return False
    return edit_recent(config, bind)


def pending_starts(rows: list[dict], known_dispatches: set[str] | None, window: float | None = None,
                   now: float | None = None) -> dict[str, int]:
    """Recent starts per host that the inventory does not show yet. Each is one seat and one worker's memory.

    A claim stops counting once its dispatch is in the inventory: a live one is counted there, a settled one holds nothing.
    """
    out: dict[str, int] = {}
    for row in rows:
        if window is not None and (now or time.time()) - row['at'] > window:
            continue  # kept longer only as a heavy hold (#2068), not a seat
        if known_dispatches is not None and row.get('dispatch') in known_dispatches:
            continue
        out[row['host']] = out.get(row['host'], 0) + 1
    return out


def live_heavy_claims(config: dict, recent: list[dict], released: set[str] | None, known: set[str] | None,
                      now: float, weight: bool) -> list[dict]:
    """Heavy claims whose worker still runs or is not in the inventory yet. With weight, heavy weight claims too."""
    window = recent_start_seconds(config)
    claims = []
    for row in recent:
        if not (row.get('heavy') or (weight and row.get('weight') == 'heavy')):
            continue
        dispatch = row.get('dispatch')
        if dispatch and released is not None and dispatch in released:
            continue
        if dispatch and known is not None and dispatch not in known and now - row['at'] > window:
            continue  # the inventory no longer lists it
        claims.append(row)
    return claims


def heavy_busy_hosts(config: dict, hosts: list[str], recent: list[dict], released: set[str] | None,
                     known: set[str] | None, local_host: str | None, now: float | None = None,
                     weight: bool = False) -> dict[str, str]:
    """Hosts that already run a heavy job, with the reason (#2068). A heavy start never goes to one of them.

    Sources: a heavy claim of a start not yet in the inventory or of a live heavy worker; on this host also a live
    head-checks run (a held _checks.lock under ~/orca/workspaces) and a held heavy-gate slot. A remote host's own
    head-checks and slots are not visible from here; its heavy workers are, through their claims.
    With weight, a heavy weight claim counts too (#2671); only the small host guard asks for that."""
    now = time.time() if now is None else now
    busy: dict[str, str] = {}
    for row in live_heavy_claims(config, recent, released, known, now, weight):
        if row['host'] in hosts:
            busy.setdefault(row['host'], 'a heavy worker runs there')
    if local_host and local_host in hosts and local_host not in busy:
        try:
            fw = load_fleet_watch()
            checks = fw.head_checks_running()
            slots = fw.heavy_gate_slots_held()
        except Exception as exc:  # advisory like the worker count; never block placement on it
            print('worker-placement: local heavy jobs unavailable (%s); placing without them' % exc, file=sys.stderr)
            checks, slots = None, 0
        if checks:
            busy[local_host] = 'head checks run there (%s)' % checks
        elif slots:
            busy[local_host] = 'the heavy gate holds %d slot(s)' % slots
    return busy


def pick_host(
    config: dict,
    spec_path: Path | None,
    repo_selector: str | None = None,
    record: bool = False,
    agent: str | None = None,
    repo_path: str | None = None,
    tier: str | None = None,
    model: str | None = None,
) -> dict:
    """Pick a host. With record, hold a lock and remember the start for the recent window.
    With agent, a host that agent cannot start on (antigravity signed out or pool exhausted, outside grok_hosts,
    or failing the claude usage gate when another candidate passes) is skipped (#1966, #2374, #2981, #3082)."""
    if not record:
        return _pick_host(config, spec_path, repo_selector, [], agent, repo_path=repo_path, tier=tier, model=model)
    path = recent_file_path(config)
    window = recent_start_seconds(config)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        lock = open(str(path) + '.lock', 'a', encoding='utf-8')
    except OSError as exc:
        print('worker-placement: recent starts unavailable (%s)' % exc, file=sys.stderr)
        return _pick_host(config, spec_path, repo_selector, [], agent, repo_path=repo_path, tier=tier, model=model)
    with lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        rows = read_recent(path, window, time.time())
        result = _pick_host(config, spec_path, repo_selector, rows, agent, repo_path=repo_path, tier=tier, model=model)
        if result.get('ok'):
            row = claim_row(result['host'], spec_path, tier)
            result['claim'] = row['id']
            rows.append(row)
            tmp = path.with_name(path.name + '.tmp')
            try:
                tmp.write_text(json.dumps({'starts': rows}), encoding='utf-8')
                os.replace(tmp, path)
            except OSError as exc:
                print('worker-placement: could not record start (%s)' % exc, file=sys.stderr)
    return result


def _pick_host(
    config: dict,
    spec_path: Path | None,
    repo_selector: str | None,
    recent: list[dict],
    agent: str | None = None,
    repo_path: str | None = None,
    tier: str | None = None,
    model: str | None = None,
) -> dict:
    kind = task_kind(spec_path)
    roles = host_roles(config)
    order = placement_order(config)
    if not order:
        return {'ok': False, 'reason': 'no worker_placement order or host_caps in fleet config'}
    hosts = eligible_hosts(order, config, kind, roles)
    browser = browser_hosts(config) if needs_browser_host(spec_path) else None
    if browser is not None:
        hosts = [h for h in hosts if h.lower() in browser]
        if not hosts:
            return {'ok': False, 'reason': 'no eligible fleet host is listed under browser_hosts'}
    if needs_ios_release(spec_path):
        release = ios_release_hosts(config)
        listed = {h.lower() for h in release} or ios_hosts(config) or set()
        signing = [h for h in hosts if h.lower() in listed]
        if release and not signing:
            return {'ok': False, 'reason': 'no eligible fleet host is listed under %sios_release_hosts: %s' % (
                'browser_hosts and ' if browser is not None else '', ', '.join(release))}
        hosts = signing or hosts  # the ios_hosts fallback only prefers: with none eligible, placement is as before
    live = live_check_refusal(spec_path)
    if live:
        return {'ok': False, 'reason': live}
    if needs_simulator(spec_path):
        # #2139: a simulator start waits for its ios host. It never falls back to another host, nor to a light-only one.
        listed = ios_hosts(config)
        if listed is None:
            return {'ok': False, 'reason': 'no ios_hosts key in the fleet config, a simulator start is held'}
        light = light_only_hosts(config)
        hosts = [h for h in hosts if h.lower() not in light and h.lower() in listed]
        if not hosts:
            return {'ok': False, 'reason': 'no eligible fleet host is listed under ios_hosts (light-only hosts never take a simulator)'}
    if needs_android(spec_path):
        # #2512: an Android start waits for its android host. It never falls back to an ios_hosts host.
        listed = android_hosts(config)
        if listed is None:
            return {'ok': False, 'reason': 'no android_hosts key in the fleet config, an Android start is held'}
        light = light_only_hosts(config)
        hosts = [h for h in hosts if h.lower() not in light and h.lower() in listed]
        if not hosts:
            return {'ok': False, 'reason': 'no eligible fleet host is listed under android_hosts (light-only hosts never take an Android device)'}
    if not hosts:
        return {'ok': False, 'reason': 'no eligible fleet hosts for this task'}
    if (agent or '').lower().split('/', 1)[0] in ('antigravity', 'agy'):  # only antigravity has a per host sign-in (agy-signin.py usable)
        usable = load_agy_signin().usable
        signed_in = []
        for host in hosts:
            if usable(agent, host, config):
                signed_in.append(host)
            else:
                print('worker-placement: skip %s (not signed in to agy)' % host, file=sys.stderr)
        if not signed_in:
            return {'ok': False, 'reason': 'no eligible host is signed in to agy'}
        hosts = signed_in
    if (agent or '').lower() == 'grok':
        # Only grok_hosts have the Grok CLI. An explicit grok_hosts list (including []) matches usage-gate.py;
        # only when the key is absent (None) does local_host remain eligible (#2374).
        raw_grok = load_usage_gate().grok_hosts()
        listed = ({str(config.get('local_host') or '').lower()} - {''}) if raw_grok is None else raw_grok
        hosts = [h for h in hosts if h.lower() in listed]
        if not hosts:
            return {'ok': False, 'reason': 'no eligible fleet host is listed under grok_hosts'}
    try:
        loads = read_loads(load_sensor_path(config), float(os.environ.get('WORKER_PLACEMENT_TIMEOUT', '120')))
    except LoadSensorError as exc:
        return {'ok': False, 'reason': str(exc), 'loads': {}}
    local_host = config.get('local_host') if isinstance(config.get('local_host'), str) else None
    caps = host_caps_of(config)
    live, known_dispatches, released_ids = live_worker_counts(config, hosts) or (None, None, None)
    now = time.time()
    pending = pending_starts(recent, known_dispatches, recent_start_seconds(config), now)
    heavy = heavy_start(spec_path)
    weight_heavy = heavy or spec_weight(spec_path, tier) == 'heavy'
    recent_rows = recent or read_recent(recent_file_path(config), recent_start_seconds(config), now)
    heavy_busy = heavy_busy_hosts(
        config, hosts, recent_rows,
        released_ids, known_dispatches, config.get('local_host') if isinstance(config.get('local_host'), str) else None, now,
    ) if weight_heavy or local_host in hosts else {}
    # #2671: hosts running any heavy job, a heavy weight start included, for the small host guard.
    weight_busy = heavy_busy_hosts(config, hosts, recent_rows, released_ids, known_dispatches, local_host, now,
                                   weight=True) if weight_heavy else {}
    heavy_claims = live_heavy_claims(config, recent_rows, released_ids, known_dispatches, now, weight=True)
    cores_per_worker = placement_float(config, 'cores_per_worker', DEFAULT_CORES_PER_WORKER)
    mem_per_worker = placement_float(config, 'mem_gb_per_worker', DEFAULT_MEM_GB_PER_WORKER)
    min_free_gb = memory_threshold(config, 'min_free_gb', mem_per_worker)
    min_mempct = memory_threshold(config, 'min_mempct', DEFAULT_MIN_MEMPCT, allow_zero=True)
    max_swap_gb = memory_threshold(config, 'max_swap_gb', DEFAULT_MAX_SWAP_GB)
    try:
        gate_lock = load_fleet_watch().head_checks_gate_lock
    except Exception as exc:  # advisory like the worker count; never block placement on it
        print('worker-placement: heavy gate holds unavailable (%s); placing without them' % exc, file=sys.stderr)
        gate_lock = lambda _host: None  # noqa: E731
    considered: dict[str, float] = {}
    full: dict[str, str] = {}
    refusals: dict[str, str] = {}  # #2671: every skipped host with its reason token, for the refusal line
    candidates: list[_Candidate] = []
    unmapped = 0
    for index, host in enumerate(hosts):
        if not host_has_repo_mapping(config, host, local_host, repo_selector, repo_path=repo_path):
            unmapped += 1
            print(
                'worker-placement: skip %s (no repo mapping for %s)'
                % (host, repo_map_key(repo_selector) or repo_selector),
                file=sys.stderr,
            )
            refusals[host] = 'no_repo'
            continue
        if caps.get(host, 0) <= 0:
            refusals[host] = 'cap0'
            continue
        sample = loads.get(host)
        if sample is None:
            refusals[host] = 'no_load'
            continue
        load, cores, load5, mem_free = sample
        _, _mem_total, swapused, mempct = sample_memory(sample)
        ceiling = ceiling_for(host, config)
        if ceiling is None:
            refusals[host] = 'no_ceiling'
            continue
        considered[host] = load
        held = gate_lock(host)
        if held:
            # #1844: head checks on this host hold the database step on that host's heavy gate.
            print('worker-placement: skip %s (head checks hold the heavy gate: %s)' % (host, held), file=sys.stderr)
            full[host] = 'heavy-gate-held'
            refusals[host] = 'heavy_gate'
            continue
        if host in heavy_busy and (heavy or host == local_host):
            # #2068: one heavy job per host. A second would push the load past what the host holds.
            # #2229: on the coordinator host nothing starts beside a heavy job.
            print('worker-placement: skip %s (a heavy job already runs: %s)' % (host, heavy_busy[host]), file=sys.stderr)
            full[host] = 'heavy-busy'
            refusals[host] = 'heavy_lock'
            continue
        cap = scaled_cap(caps[host], cores, cores_per_worker)
        workers = (0 if live is None else live.get(host, 0)) + pending.get(host, 0)
        if host == local_host:
            refusal = coordinator_budget_refusal(heavy, workers, host in heavy_busy)
            if refusal:
                print('worker-placement: skip %s (%s)' % (host, refusal), file=sys.stderr)
                full[host] = '%d/%d' % (workers, 1 if heavy else COORDINATOR_SMALL_JOBS)
                refusals[host] = 'full(%s,load=%s)' % (full[host], load)
                continue
            cap = min(cap, COORDINATOR_SMALL_JOBS)
        if workers >= cap:
            full[host] = '%d/%d' % (workers, cap)
            refusals[host] = 'full(%d/%d,load=%s)' % (workers, cap, load)
            continue
        mem_reason = memory_pressure_reason(
            mem_free,
            pending.get(host, 0),
            mem_per_worker,
            mempct=mempct,
            swapused=swapused,
            min_free_gb=min_free_gb,
            min_mempct=min_mempct,
            max_swap_gb=max_swap_gb,
            fseventsd_mb=getattr(sample, 'fseventsd_mb', None),
        )
        if mem_reason:
            print('worker-placement: skip %s (%s)' % (host, mem_reason), file=sys.stderr)
            full[host] = 'memory'
            refusals[host] = mem_reason
            continue
        if host_over_load(host, load, cores, ceiling, local_host):
            refusals[host] = 'load(%s/%s)' % (load, ceiling)
            continue
        if weight_heavy:
            refusal = (heavy_weight_refusal(load, cores, host in weight_busy)
                       or heavy_slots_refusal(host, heavy_claims, host == local_host))
            if refusal:
                print('worker-placement: skip %s (%s)' % (host, refusal), file=sys.stderr)
                refusals[host] = refusal
                continue
        mem_warn = (
            (1 if (min_mempct > 0 and mempct is not None and mempct < max(min_mempct + 10.0, DEFAULT_SWAP_ACTIVE_MEMPCT)) else 0)
            + (1 if (swapused is not None and swapused >= max_swap_gb / 2.0) else 0)
        )
        share = workers / cap
        small = weight_heavy and cores <= SMALL_HOST_CORES
        candidates.append(_Candidate(
            small=small,
            share=share,
            mem_warn=mem_warn,
            load_ratio=load5 / cores if cores > 0 else 0.0,
            mem_rank=memory_rank(mem_free, mempct, swapused),
            index=index,
            host=host,
            load=load,
            ceiling=ceiling,
            workers=workers,
            cap=cap,
            cores=cores,
        ))
    light = light_only_hosts(config) if heavy_start(spec_path) else set()
    held_light = sorted(c.host for c in candidates if c.host.lower() in light)
    candidates = [c for c in candidates if c.host.lower() not in light]
    for name in held_light:
        refusals[name] = 'light_only'
    if held_light and not candidates:
        reason = 'heavy start held (light-only hosts: %s)' % ', '.join(held_light)
        print('worker-placement: ' + reason, file=sys.stderr)
        return {'ok': False, 'reason': reason, 'refusals': refusals}
    claude_choice_meta: dict[str, object] = {}
    if (agent or '').lower().split('/', 1)[0] == 'claude' and len(candidates) > 1:
        allowed_claude: list[tuple[_Candidate, float | None, str | None]] = []
        blocked_reasons: dict[str, str] = {}
        gate_broken = False
        for candidate in sorted(candidates):
            name = candidate.host
            verdict, headroom_val, org_uuid, gate_reason = claude_gate_status(None if name == local_host else name)
            if verdict is None:
                gate_broken = True
                break
            if verdict == 'allowed':
                allowed_claude.append((candidate, headroom_val, org_uuid))
            else:
                refusals[name] = 'claude_%s' % verdict
                blocked_reasons[name] = gate_reason or verdict
                print('worker-placement: skip %s (claude usage gate: %s)' % (name, verdict), file=sys.stderr)
        if not gate_broken:
            if allowed_claude:
                if weight_heavy and any(item[0].cores >= BIG_HOST_CORES for item in allowed_claude):
                    allowed_claude = [item for item in allowed_claude if not item[0].small]
                pool_headroom: dict[str, float] = {}
                for _cand, hr, org in allowed_claude:
                    if org and hr is not None:
                        pool_headroom[org] = max(pool_headroom[org], hr) if org in pool_headroom else hr
                best_cand, best_hr, best_org = min(
                    allowed_claude,
                    key=lambda item: (
                        0 if (item[1] is not None or (item[2] and item[2] in pool_headroom)) else 1,
                        -(item[1] if item[1] is not None else pool_headroom.get(item[2] or '', 0.0)),
                        item[0],
                    ),
                )
                candidates = [best_cand]
                if best_org:
                    claude_choice_meta['org_uuid'] = best_org
                if best_hr is not None:
                    claude_choice_meta['headroom'] = best_hr
            else:
                detail = '; '.join('%s: %s' % (h, r) for h, r in sorted(blocked_reasons.items()))
                reason = 'no eligible host passes the claude usage gate (all pools cooled down, exhausted, or unreadable)'
                if detail:
                    reason = '%s [%s]' % (reason, detail)
                print('worker-placement: ' + reason, file=sys.stderr)
                return {'ok': False, 'reason': reason, 'refusals': refusals, 'claude_blocked': True}
    agent_family, _, agent_model_part = (agent or '').strip().partition('/')
    effective_model = model or (agent_model_part.strip() or None)
    if agent_family.lower() in ('antigravity', 'agy') and effective_model and len(candidates) > 1:
        allowed_agy: list[tuple[_Candidate, float | None, bool]] = []
        idle_switch_cands: list[_Candidate] = []
        gate_broken = False
        for candidate in sorted(candidates):
            name = candidate.host
            verdict, headroom_val, is_blind, running_agy = _antigravity_gate_check(
                None if name == local_host else name, model=effective_model, allow_switch=False,
            )
            if verdict is None:
                gate_broken = True
                break
            if verdict == 'allowed':
                allowed_agy.append((candidate, headroom_val, is_blind))
            else:
                if name == local_host:
                    agy_idle = candidate.workers == 0
                else:
                    agy_idle = (
                        (running_agy == 0 and pending.get(name, 0) == 0)
                        if running_agy is not None
                        else candidate.workers == 0
                    )
                if agy_idle:
                    idle_switch_cands.append(candidate)
                print('worker-placement: skip %s (antigravity usage gate: %s)' % (name, verdict), file=sys.stderr)
        if not gate_broken and not allowed_agy:
            for idle_cand in idle_switch_cands:
                name = idle_cand.host
                verdict, headroom_val, is_blind, _running_agy = _antigravity_gate_check(
                    None if name == local_host else name, model=effective_model, allow_switch=True,
                )
                if verdict is None:
                    gate_broken = True
                    break
                if verdict == 'allowed':
                    allowed_agy.append((idle_cand, headroom_val, is_blind))
                    break
        if not gate_broken:
            if allowed_agy:
                if weight_heavy and any(item[0].cores >= BIG_HOST_CORES for item in allowed_agy):
                    allowed_agy = [item for item in allowed_agy if not item[0].small]
                best = min(
                    allowed_agy,
                    key=lambda item: (
                        0 if item[1] is not None else 1,
                        -(item[1] if item[1] is not None else 0.0),
                        item[0],
                    ),
                )[0]
                candidates = [best]
            else:
                print('worker-placement: no eligible host passes the antigravity usage gate; placing by load', file=sys.stderr)
    if weight_heavy and any(c.cores >= BIG_HOST_CORES for c in candidates):
        # #2671: a heavy job leaves small hosts to light work while a big host has room.
        candidates = [c for c in candidates if not c.small]
    if candidates:
        chosen = min(candidates)
        host, load, ceiling, workers, cap = chosen.host, chosen.load, chosen.ceiling, chosen.workers, chosen.cap
        is_local = host == local_host
        result: dict = {
            'ok': True,
            'host': host,
            'load_1m': load,
            'ceiling': ceiling,
            'workers': workers,
            'cap': cap,
            'local': is_local,
            'environment': None if is_local else host,
            'task_kind': kind,
            'weight': 'heavy' if weight_heavy else 'light',
        }
        if claude_choice_meta:
            result.update(claude_choice_meta)
        if repo_selector and not is_local:
            mapped = translate_repo(config, host, repo_selector, repo_path=repo_path)
            if mapped:
                result['repo'] = mapped
        return result
    remote_hosts = [h for h in hosts if h != local_host]
    every_remote_unmapped = bool(remote_hosts) and all(
        not host_has_repo_mapping(config, h, local_host, repo_selector, repo_path=repo_path) for h in remote_hosts
    )
    # A local host that is merely busy is not a mapping miss. When every remote host was
    # skipped for no repo mapping, say that, even if the local host also had no load.
    if every_remote_unmapped or unmapped == len(hosts):
        return {'ok': False, 'reason': 'no host has a repo mapping', 'loads': considered, 'refusals': refusals}
    if not considered:
        return {'ok': False, 'reason': 'no readable load for any eligible host', 'loads': {}, 'refusals': refusals}
    if full and len(full) == len(considered):
        if all(v == 'heavy-gate-held' for v in full.values()):
            return {'ok': False, 'reason': 'head checks hold the heavy gate on every eligible host', 'workers': full,
                    'refusals': refusals}
        if all(v in ('heavy-busy', 'heavy-gate-held') for v in full.values()):
            return {'ok': False, 'reason': 'a heavy job already runs on every eligible host', 'workers': full,
                    'refusals': refusals}
        if all(v == 'memory' for v in full.values()):
            causes: set[str] = set()
            for h in full:
                token = refusals.get(h, '')
                inner = token[7:-1] if token.startswith('memory(') and token.endswith(')') else ''
                for part in inner.split(','):
                    if '=' in part:
                        causes.add(part.split('=', 1)[0])
            detail = ','.join(sorted(causes))
            reason = 'all eligible hosts under memory pressure' + (' (%s)' % detail if detail else '')
            return {'ok': False, 'reason': reason, 'workers': full, 'refusals': refusals}
        return {'ok': False, 'reason': 'all eligible hosts at worker cap', 'workers': full, 'refusals': refusals}
    if all(refusals.get(h, '').startswith('heavy_slots(') for h in considered):
        return {'ok': False, 'reason': 'heavy_slots: every heavy slot is taken on every eligible host', 'loads': considered,
                'refusals': refusals}
    return {'ok': False, 'reason': 'all eligible hosts over load ceiling or worker cap', 'loads': considered,
            'workers': full, 'refusals': refusals}


def least_loaded_host(config: dict, loads: dict, skip: str) -> str | None:
    """Host with a worker cap and the lowest readable 1 minute load, other than skip."""
    caps = host_caps_of(config)
    readable = [(sample[0], h) for h, sample in loads.items()
                if sample is not None and h != skip and caps.get(h, 0) > 0]
    return min(readable)[1] if readable else None


def check_host(config: dict, host: str, spec_path: Path | None, repo_selector: str | None = None,
               coordinator: bool = False, repo_path: str | None = None, tier: str | None = None) -> dict:
    """Judge a host the caller already chose (--on). A refused host whose 1 minute load is over twice its limit
    carries over_double and least_loaded: --force-host alone cannot start there (#2505)."""
    result = judge_host(config, host, spec_path, repo_selector, coordinator, repo_path, tier)
    if result.get('ok') or result.get('heavy_rule') or result.get('ios_release_rule'):  # these name their own reason
        return result
    name = {h.lower(): h for h in (config.get('host_caps') or {})}.get(host.lower())
    ceiling = ceiling_for(name, config) if name else None
    if ceiling is None or result.get('load_1m', math.inf) <= 2 * ceiling:
        return result
    loads: dict = {}
    try:
        loads = read_loads(load_sensor_path(config), float(os.environ.get('WORKER_PLACEMENT_TIMEOUT', '120')))
    except LoadSensorError:
        if 'load_1m' not in result:
            return result
    load = result['load_1m'] if 'load_1m' in result else (loads.get(name) or (None,))[0]
    if load is not None and load > 2 * ceiling:
        result.update(over_double=True, load_1m=load, ceiling=ceiling,
                      least_loaded=least_loaded_host(config, loads, name))
    return result


def judge_host(config: dict, host: str, spec_path: Path | None, repo_selector: str | None,
               coordinator: bool, repo_path: str | None, tier: str | None = None) -> dict:
    """Same load rule as pick_host, without the twice the limit mark."""
    unsigned = ios_release_refusal(config, host, spec_path)
    if unsigned:
        return {'ok': False, 'host': host, 'reason': unsigned, 'ios_release_rule': True}
    browser = browser_hosts(config) if needs_browser_host(spec_path) else None
    if browser is not None and host.lower() not in browser:
        return {'ok': False, 'host': host, 'reason': 'not listed under browser_hosts, a browser test gate cannot run there'}
    live = live_check_refusal(spec_path)
    if live:
        return {'ok': False, 'host': host, 'reason': live}
    if needs_simulator(spec_path):
        listed = ios_hosts(config)
        if listed is None:
            return {'ok': False, 'host': host, 'reason': 'no ios_hosts key in the fleet config, a simulator start is held'}
        if host.lower() in light_only_hosts(config) or host.lower() not in listed:
            return {'ok': False, 'host': host, 'reason': 'not an ios_hosts host, a simulator run cannot start there'}
    if needs_android(spec_path):
        listed = android_hosts(config)
        if listed is None:
            return {'ok': False, 'host': host, 'reason': 'no android_hosts key in the fleet config, an Android start is held'}
        if host.lower() in light_only_hosts(config) or host.lower() not in listed:
            return {'ok': False, 'host': host, 'reason': 'not an android_hosts host, an Android device run cannot start there'}
    known = {h.lower(): h for h in (config.get('host_caps') or {})}
    name = known.get(host.lower())
    if name is not None and host_caps_of(config).get(name, 0) <= 0:
        return {'ok': False, 'host': name, 'reason': 'host_caps is 0, the host takes no workers'}
    local = config.get('local_host') if isinstance(config.get('local_host'), str) else None
    is_coordinator = coordinator or (name is not None and name == local)
    target = name or host
    is_heavy = heavy_start(spec_path)
    weight_heavy = is_heavy or spec_weight(spec_path, tier) == 'heavy'
    busy: dict[str, str] = {}
    weight_busy: dict[str, str] = {}
    heavy_claims: list[dict] = []
    if is_coordinator or (name is not None and weight_heavy):
        now = time.time()
        counts = live_worker_counts(config, [target])
        recent = read_recent(recent_file_path(config), recent_start_seconds(config), now)
        busy = heavy_busy_hosts(config, [target], recent, counts[2] if counts else None, counts[1] if counts else None,
                                target if is_coordinator else local)
        if weight_heavy:
            weight_busy = heavy_busy_hosts(config, [target], recent, counts[2] if counts else None,
                                           counts[1] if counts else None, target if is_coordinator else local, now,
                                           weight=True)
            heavy_claims = live_heavy_claims(config, recent, counts[2] if counts else None, counts[1] if counts else None,
                                             now, weight=True)
        if is_coordinator:
            # #2229: the coordinator host runs up to 5 small jobs or 1 heavy job, never both.
            pending = pending_starts(recent, counts[1] if counts else None, recent_start_seconds(config), now)
            workers = (counts[0].get(target, 0) if counts else 0) + pending.get(target, 0)
            refusal = coordinator_budget_refusal(is_heavy, workers, target in busy)
            if refusal:
                if target in busy:
                    refusal = 'a heavy job already runs there (%s), %s' % (busy[target], refusal)
                # The heavy rule (a heavy job alone) holds even under --force-host; only the 5 small job limit can be forced.
                return {'ok': False, 'host': target, 'reason': refusal, 'heavy_rule': is_heavy or target in busy}
        elif target in busy and is_heavy:
            return {'ok': False, 'host': name, 'reason': 'a heavy job already runs there (%s), a second would overload it' % busy[target]}

    def accept(**result) -> dict:
        # #2941: the last rule, as in pick, and also when the load is unknown. --force-host lifts it like a load limit.
        full = heavy_slots_refusal(target, heavy_claims, is_coordinator)
        return {'ok': False, 'host': target, 'reason': full} if full else {'ok': True, **result}

    ceiling = ceiling_for(name, config) if name else None
    if name is None or ceiling is None:
        return accept(host=host, reason='no load limit configured for this host')
    try:
        loads = read_loads(load_sensor_path(config), float(os.environ.get('WORKER_PLACEMENT_TIMEOUT', '120')))
    except LoadSensorError as exc:
        return accept(host=name, reason=str(exc))
    sample = loads.get(name)
    if sample is None:
        return accept(host=name, reason='no readable load')
    load, cores, _, _ = sample
    mem_free, _mem_total, swapused, mempct = sample_memory(sample)
    local_host = config.get('local_host') if isinstance(config.get('local_host'), str) else None
    if not host_over_load(name, load, cores, ceiling, local_host):
        mem_per_worker = placement_float(config, 'mem_gb_per_worker', DEFAULT_MEM_GB_PER_WORKER)
        mem_reason = memory_pressure_reason(
            mem_free,
            0,
            mem_per_worker,
            mempct=mempct,
            swapused=swapused,
            min_free_gb=memory_threshold(config, 'min_free_gb', mem_per_worker),
            min_mempct=memory_threshold(config, 'min_mempct', DEFAULT_MIN_MEMPCT, allow_zero=True),
            max_swap_gb=memory_threshold(config, 'max_swap_gb', DEFAULT_MAX_SWAP_GB),
            fseventsd_mb=getattr(sample, 'fseventsd_mb', None),
        )
        if mem_reason:
            return {'ok': False, 'host': name, 'reason': mem_reason}
        refusal = heavy_weight_refusal(load, cores, name in weight_busy) if weight_heavy else None
        if refusal:
            # #2671: the same heavy weight guard as pick. --force-host lifts it like a load limit.
            return {'ok': False, 'host': name, 'reason': refusal}
        return accept(host=name, load_1m=load, ceiling=ceiling)
    alt = pick_host(config, spec_path, repo_selector, repo_path=repo_path, tier=tier)
    return {
        'ok': False,
        'host': name,
        'load_1m': load,
        'ceiling': ceiling,
        'alternative': alt.get('host') if alt.get('ok') else None,
        'alternative_load_1m': alt.get('load_1m') if alt.get('ok') else None,
    }


def reason_host(config: dict, reason: str) -> str | None:
    """Host a --force-host reason names in worker_placement.reasons, or None."""
    placement = config.get('worker_placement') or {}
    reasons = placement.get('reasons') if isinstance(placement, dict) else None
    host = reasons.get(reason) if isinstance(reasons, dict) else None
    return host if isinstance(host, str) and host.strip() else None


def format_check_line(result: dict) -> str:
    if result.get('ok'):
        return 'worker-placement: forced host=%s within limit' % result['host']
    if result.get('over_double'):
        return 'worker-placement: refused forced host=%s load_1m=%s is over twice its limit %s; least loaded host: %s' % (
            result['host'], result['load_1m'], result['ceiling'], result.get('least_loaded') or 'none readable')
    if 'load_1m' not in result:
        return 'worker-placement: refused forced host=%s (%s)' % (result['host'], result['reason'])
    line = 'worker-placement: refused forced host=%s load_1m=%s limit=%s' % (
        result['host'], result['load_1m'], result['ceiling'])
    alt = result.get('alternative')
    if alt:
        line += '; least loaded host placement would pick: %s (load_1m=%s)' % (alt, result['alternative_load_1m'])
    else:
        line += '; no other host is under its limit'
    return line


def format_line(result: dict) -> str:
    if result.get('ok'):
        line = 'worker-placement: host=%s load_1m=%s' % (result['host'], result['load_1m'])
        line += ' workers=%s/%s' % (result['workers'], result['cap'])
        return line
    reason = result.get('reason') or 'unknown'
    refusals = result.get('refusals') or {}
    if refusals:
        # #2671: every skipped host names its reason, never a bare load.
        return 'worker-placement: refused (%s) %s' % (reason, ' '.join('%s=%s' % kv for kv in sorted(refusals.items())))
    if 'worker cap' in reason and not result.get('loads'):
        parts = ' '.join('%s=%s' % (h, v) for h, v in sorted((result.get('workers') or {}).items()))
        return 'worker-placement: refused (%s) %s' % (reason, parts)
    loads = result.get('loads') or {}
    if loads and 'repo mapping' not in reason:
        parts = ' '.join('%s=%s' % (h, loads[h]) for h in sorted(loads))
        return 'worker-placement: refused %s' % parts
    if loads:
        parts = ' '.join('%s=%s' % (h, loads[h]) for h in sorted(loads))
        return 'worker-placement: refused (%s) %s' % (reason, parts)
    return 'worker-placement: refused (%s)' % reason


def cmd_pick(args: argparse.Namespace) -> int:
    path = config_path(args.config)
    spec = Path(args.spec) if args.spec else None
    try:
        cfg = load_config(path)
    except FleetConfigMissing:
        print('worker-placement: skipped (no fleet config)', file=sys.stderr)
        print(json.dumps({'ok': False, 'skipped': True, 'reason': 'no fleet config'}))
        return 0
    except FleetConfigError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    result = pick_host(cfg, spec, args.repo, record=args.record, agent=args.agent, repo_path=args.repo_path,
                       tier=args.tier, model=args.model)
    if args.json:
        print(json.dumps(result, separators=(',', ':')))
    else:
        print(format_line(result))
    return 0 if result.get('ok') else 1


def cmd_unrecord(args: argparse.Namespace) -> int:
    try:
        cfg = load_config(config_path(args.config))
    except FleetConfigError:
        return 0
    unrecord_start(cfg, args.host, args.claim)
    return 0


def cmd_record(args: argparse.Namespace) -> int:
    try:
        cfg = load_config(config_path(args.config))
    except FleetConfigError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    spec = Path(args.spec) if args.spec else None
    print(json.dumps(record_start(cfg, args.host, spec, args.tier), separators=(',', ':')))
    return 0


def cmd_bind(args: argparse.Namespace) -> int:
    try:
        cfg = load_config(config_path(args.config))
    except FleetConfigError:
        return 0
    bind_start(cfg, args.claim, args.dispatch)
    return 0


def cmd_seats(args: argparse.Namespace) -> int:
    try:
        cfg = load_config(config_path(args.config))
    except FleetConfigError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    fw = load_fleet_watch()
    report = fw.fleet_seat_report(cfg, cfg.get('_config_path'), os.environ.get('FLEET_WATCH_STATE'))
    print(json.dumps(report, indent=2) if args.json else fw.format_seat_report(report))
    return 0


def cmd_check(args: argparse.Namespace) -> int:
    try:
        cfg = load_config(config_path(args.config))
    except FleetConfigMissing:
        print(json.dumps({'ok': True, 'skipped': True, 'host': args.host}))
        return 0
    except FleetConfigError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    spec = Path(args.spec) if args.spec else None
    if args.ios_release_only:
        reason = ios_release_refusal(cfg, args.host, spec)
        result = {'ok': reason is None, 'host': args.host, 'reason': reason}
    else:
        judge = check_and_record if args.record else check_host
        result = judge(cfg, args.host, spec, args.repo, args.coordinator, repo_path=args.repo_path, tier=args.tier)
    result['line'] = format_check_line(result)
    print(json.dumps(result, separators=(',', ':')))
    return 0 if result['ok'] else 1


def cmd_reason_host(args: argparse.Namespace) -> int:
    try:
        host = reason_host(load_config(config_path(args.config)), args.reason)
    except FleetConfigError:
        host = None
    if not host:
        return 1
    print(host)
    return 0


def cmd_translate_repo(args: argparse.Namespace) -> int:
    path = config_path(args.config)
    try:
        cfg = load_config(path)
    except FleetConfigError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    mapped = translate_repo(cfg, args.environment, args.repo, repo_path=args.repo_path)
    if not mapped:
        print(
            'worker-placement: no repo mapping for %s on %s'
            % (repo_map_key(args.repo) or args.repo, args.environment),
            file=sys.stderr,
        )
        return 1
    print(mapped)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='cmd', required=True)
    pick = sub.add_parser('pick', help='Choose a host under its load ceiling')
    pick.add_argument('--spec', default=None, help='Task brief file (browser routing)')
    pick.add_argument('--repo', default=None, help='Repo selector for remote placement (id: or path:)')
    pick.add_argument('--repo-path', default=None, help='Original local repo path fallback for repo_roots mapping')
    pick.add_argument('--config', default=None, help='Fleet-watch JSON config')
    pick.add_argument('--json', action='store_true', help='Emit JSON instead of one line')
    pick.add_argument('--record', action='store_true', help='Remember this start so the next pick counts it')
    pick.add_argument(
        '--agent', default=None,
        help='Skip hosts this agent cannot start on (antigravity signed out or pool exhausted, grok_hosts, or claude usage gate)',
    )
    pick.add_argument('--model', default=None, help='Model id used to rank Antigravity candidate hosts by pool headroom')
    pick.add_argument('--tier', default=None, help='Builder tier; strong makes a builder job heavy weight (#2671)')
    pick.set_defaults(func=cmd_pick)
    unrecord = sub.add_parser('unrecord', help='Forget the newest recorded start on a host (a start that failed early)')
    unrecord.add_argument('--host', required=True)
    unrecord.add_argument('--claim', default=None, help='Claim id of a recorded start; drops that claim only')
    unrecord.add_argument('--config', default=None)
    unrecord.set_defaults(func=cmd_unrecord)
    record = sub.add_parser('record', help='Record a start on a host the caller forced, without judging it (#2945)')
    record.add_argument('--host', required=True)
    record.add_argument('--spec', default=None)
    record.add_argument('--tier', default=None)
    record.add_argument('--config', default=None)
    record.set_defaults(func=cmd_record)
    bind = sub.add_parser('bind', help='Tie a recorded start to the dispatch it created')
    bind.add_argument('--claim', required=True)
    bind.add_argument('--dispatch', required=True)
    bind.add_argument('--config', default=None)
    bind.set_defaults(func=cmd_bind)
    seats = sub.add_parser('seats', help='Live and retained seats per host, naming each retained worker')
    seats.add_argument('--config', default=None)
    seats.add_argument('--json', action='store_true')
    seats.set_defaults(func=cmd_seats)
    check = sub.add_parser('check-host', help='Judge a host chosen with --on against its load limit')
    check.add_argument('--host', required=True)
    check.add_argument('--spec', default=None)
    check.add_argument('--repo', default=None)
    check.add_argument('--repo-path', default=None)
    check.add_argument('--config', default=None)
    check.add_argument('--coordinator', action='store_true', help='The host is the one this script runs on')
    check.add_argument('--tier', default=None, help='Builder tier; strong makes a builder job heavy weight (#2671)')
    check.add_argument('--record', action='store_true', help='Remember an accepted start, as pick --record does (#2945)')
    check.add_argument('--ios-release-only', action='store_true', help='Judge only the ios_release_hosts rule (#2851)')
    check.set_defaults(func=cmd_check)
    reason = sub.add_parser('reason-host', help='Host a --force-host reason maps to')
    reason.add_argument('--reason', required=True)
    reason.add_argument('--config', default=None)
    reason.set_defaults(func=cmd_reason_host)
    translate = sub.add_parser('translate-repo', help='Map a local repo selector to a remote environment')
    translate.add_argument('--environment', required=True)
    translate.add_argument('--repo', required=True)
    translate.add_argument('--repo-path', default=None)
    translate.add_argument('--config', default=None)
    translate.set_defaults(func=cmd_translate_repo)
    args = parser.parse_args()
    return args.func(args)


if __name__ == '__main__':
    sys.exit(main())
