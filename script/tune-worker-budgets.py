#!/usr/bin/env python3
"""One-way downward ratchet tool for fleet-watch worker stall and PR stage budgets (#3491).

Reads historical timing samples from a JSON file or recent merged PRs via `gh pr list`
(skipping drafts and parked PRs over 240 minutes), delegates PR size, builder dispatch start,
and head receipt clocks to sibling `fleet-watch.py` and `worker-durations.py`, computes
p50/p75/p90, enforces a minimum sample count (n >= 20), and proposes
`max(floor, min(current, ceil(p75 * 1.15)))` without ever loosening a threshold.
Use `--apply <config.json>` to update a fleet-watch config file atomically when one or more
budgets tighten.
"""
import argparse
import copy
import datetime
import importlib.util
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
_SIBLINGS = {}


def _load_sibling(name, filename):
    mod = _SIBLINGS.get(name)
    if mod is not None:
        return mod
    path = HERE / filename
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ImportError('%s missing beside tune-worker-budgets.py' % filename)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    _SIBLINGS[name] = mod
    return mod


def _fleet_watch():
    return _load_sibling('fleet_watch_for_tune', 'fleet-watch.py')


def _worker_durations():
    return _load_sibling('worker_durations_for_tune', 'worker-durations.py')


_FW = _fleet_watch()

MIN_SAMPLES = 20
HEADROOM = 1.15
MAX_PR_MINUTES = 240.0

DEFAULT_STALL_IDLE_MINUTES = _FW.STALL_IDLE_LIMIT_DEFAULT // 60
STALL_IDLE_FLOOR_MINUTES = 10

STALL_BUDGET_KEYS = _FW.STALL_BUDGET_KEYS
DEFAULT_STALL_BUDGETS = _FW.STALL_BUDGET_MINUTES
STALL_BUDGET_FLOORS = {
    'nudge_minutes': 5,
    'urgent_minutes': 8,
    'runtime_minutes': 15,
}

STAGE_NAMES = ('Build', 'Review', 'Verify', 'Merge', 'Total')
DEFAULT_STAGE_BUDGETS = _FW.STAGE_BUDGET_MINUTES
STAGE_BUDGET_FLOORS = {
    'Build': 8,
    'Review': 2,
    'Verify': 5,
    'Merge': 2,
    'Total': 17,
}

_GH_PR_FIELDS = 'number,body,headRefOid,createdAt,mergedAt,isDraft,comments,statusCheckRollup'


def _is_valid_number(value):
    return not isinstance(value, bool) and isinstance(value, (int, float)) and math.isfinite(value)


def _iso_epoch(raw):
    if _is_valid_number(raw):
        return float(raw)
    if not isinstance(raw, str) or not raw.strip():
        return None
    text = raw.strip()
    if text.endswith('Z'):
        text = text[:-1] + '+00:00'
    try:
        dt = datetime.datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt.timestamp()


def filter_valid_samples(samples):
    """Return sorted list of finite non-negative float samples."""
    out = [float(item) for item in (samples or ()) if _is_valid_number(item) and item >= 0]
    out.sort()
    return out


def percentile(sorted_values, pct):
    """Linear-interpolation percentile on a non-empty sorted sequence."""
    if not sorted_values:
        return None
    n = len(sorted_values)
    if n == 1:
        return float(sorted_values[0])
    pos = (n - 1) * (pct / 100.0)
    lo = math.floor(pos)
    hi = math.ceil(pos)
    if lo == hi:
        return float(sorted_values[lo])
    return float(sorted_values[lo] + (sorted_values[hi] - sorted_values[lo]) * (pos - lo))


def ratchet_threshold(current, samples, floor, *, min_samples=MIN_SAMPLES, headroom=HEADROOM):
    """Compute p50/p75/p90 and one-way downward ratcheted threshold.

    Enforces `n >= min_samples`, `max(floor, min(current, ceil(p75 * headroom)))`,
    and never increases `current`.
    """
    valid = filter_valid_samples(samples)
    n = len(valid)
    p50 = percentile(valid, 50) if n else None
    p75 = percentile(valid, 75) if n else None
    p90 = percentile(valid, 90) if n else None
    if n < min_samples or p75 is None:
        return {
            'n': n,
            'p50': round(p50, 2) if p50 is not None else None,
            'p75': round(p75, 2) if p75 is not None else None,
            'p90': round(p90, 2) if p90 is not None else None,
            'current': current,
            'floor': floor,
            'proposed': current,
            'changed': False,
            'reason': 'insufficient_samples',
        }
    raw = math.ceil(p75 * headroom)
    target = max(floor, min(current, raw))
    proposed = min(current, target)
    changed = proposed < current
    if changed:
        reason = 'ratcheted_to_floor' if proposed == floor and raw <= floor else 'ratcheted'
    elif raw <= floor and current <= floor:
        reason = 'at_floor'
    else:
        reason = 'unchanged_no_tightening'
    return {
        'n': n,
        'p50': round(p50, 2),
        'p75': round(p75, 2),
        'p90': round(p90, 2),
        'current': current,
        'floor': floor,
        'proposed': proposed,
        'changed': changed,
        'reason': reason,
    }


def _cached_labels_of(labels_of=None):
    reader = labels_of if labels_of is not None else _fleet_watch().issue_label_names_or_none
    cache = {}

    def lookup(repo_name, number):
        key = (repo_name, int(number))
        if key not in cache:
            cache[key] = reader(repo_name, int(number))
        return cache[key]

    return lookup


def _pr_size(pr, *, repo=None, labels_of=None):
    """Resolve S/M/L from explicit JSON size or fleet-watch pr_budget_size, else '' to skip."""
    explicit = pr.get('size')
    if explicit in DEFAULT_STAGE_BUDGETS:
        return explicit
    if not repo and labels_of is None:
        return ''
    return _fleet_watch().pr_budget_size(repo or '', pr, labels_of=labels_of)


def _is_rework_round(pr, head):
    """True when an earlier head already had a Checks: PASS, Review, or Verdict receipt."""
    if not head:
        return False
    rs = _fleet_watch().rs
    for comment in pr.get('comments') or ():
        if not isinstance(comment, dict):
            continue
        match = rs.HEAD_RECEIPT_RE.match(rs.receipt_first_line(comment.get('body')))
        if not match or match.group('head') == head:
            continue
        label, status = match.group('label'), match.group('status')
        if label in ('Review', 'Verdict') or (label == 'Checks' and status == 'PASS'):
            return True
    return False


def _extract_precomputed_timings(pr, max_pr_minutes):
    total = pr.get('Total')
    if _is_valid_number(total) and total > max_pr_minutes:
        return None
    timings = {}
    for stage in STAGE_NAMES:
        val = pr.get(stage)
        if _is_valid_number(val) and 0 <= val <= max_pr_minutes:
            timings[stage] = float(val)
    return timings or None


def _extract_single_pr_timings(pr, max_pr_minutes, started_rows=None):
    """Extract (timings_dict, missing_start) from one PR dict using fleet-watch clocks."""
    if not isinstance(pr, dict) or pr.get('isDraft') is True:
        return None, False
    if any(stage in pr for stage in STAGE_NAMES):
        return _extract_precomputed_timings(pr, max_pr_minutes), False

    created = _iso_epoch(pr.get('createdAt'))
    merged = _iso_epoch(pr.get('mergedAt'))
    if created is None or merged is None or merged < created:
        return None, False

    fw = _fleet_watch()
    start = fw.builder_started_at(pr, started_rows)
    usable_start = start if (start is not None and start <= created) else None
    missing_start = usable_start is None
    span_origin = usable_start if usable_start is not None else created
    span_min = (merged - span_origin) / 60.0
    if span_min > max_pr_minutes:
        return None, False

    head = pr.get('headRefOid') or ''
    rework = _is_rework_round(pr, head)
    checks_at = fw._checks_green_at(pr, head) if (head and fw.head_checks_status(pr) == 'SUCCESS') else None
    review_at = fw._receipt_at(pr, 'Review', head) if head else None
    verdict_at = fw._receipt_at(pr, 'Verdict', head) if head else None

    timings = {}
    if usable_start is not None:
        timings['Total'] = span_min
    if not rework:
        if usable_start is not None and checks_at is not None and checks_at >= usable_start:
            timings['Build'] = (checks_at - usable_start) / 60.0
        if checks_at is not None and review_at is not None and review_at >= checks_at:
            timings['Review'] = (review_at - checks_at) / 60.0
    if review_at is not None and verdict_at is not None and verdict_at >= review_at:
        timings['Verify'] = (verdict_at - review_at) / 60.0
    if verdict_at is not None and merged >= verdict_at:
        timings['Merge'] = (merged - verdict_at) / 60.0
    return (timings, missing_start) if timings else (None, missing_start)


def extract_pr_stage_samples(prs, *, max_pr_minutes=MAX_PR_MINUTES, started_rows=None, repo=None, labels_of=None):
    """Collect per-size stage timing arrays (minutes) from PR records, skipping drafts/parked/unsized PRs."""
    stages = {size: {stage: [] for stage in STAGE_NAMES} for size in DEFAULT_STAGE_BUDGETS}
    cached_labels = _cached_labels_of(labels_of) if (repo or labels_of is not None) else None
    used = 0
    skipped = 0
    skipped_unknown_size = 0
    no_usable_start = 0
    for pr in prs or ():
        if not isinstance(pr, dict) or pr.get('isDraft') is True:
            skipped += 1
            continue
        size = _pr_size(pr, repo=repo, labels_of=cached_labels)
        if not size:
            skipped += 1
            skipped_unknown_size += 1
            continue
        timings, missing_start = _extract_single_pr_timings(pr, max_pr_minutes, started_rows=started_rows)
        if missing_start:
            no_usable_start += 1
        if timings is None:
            skipped += 1
            continue
        for stage, minutes in timings.items():
            stages[size][stage].append(minutes)
        used += 1
    meta = {
        'prs_used': used,
        'prs_skipped': skipped,
        'prs_skipped_unknown_size': skipped_unknown_size,
        'prs_without_usable_start': no_usable_start,
    }
    return stages, meta


def _merge_nested_series(target, source, outer_keys, inner_keys):
    if not isinstance(source, dict):
        return
    for outer in outer_keys:
        row = source.get(outer)
        if not isinstance(row, dict):
            continue
        for inner in inner_keys:
            vals = row.get(inner)
            if isinstance(vals, list):
                target[outer][inner].extend(vals)


def extract_samples(payload, *, max_pr_minutes=MAX_PR_MINUTES, started_rows=None, repo=None, labels_of=None):
    """Normalize JSON input (PR list or structured sample dict) into stage, stall, and idle series."""
    stage_samples = {size: {stage: [] for stage in STAGE_NAMES} for size in DEFAULT_STAGE_BUDGETS}
    stall_samples = {cls: {k: [] for k in STALL_BUDGET_KEYS} for cls in DEFAULT_STALL_BUDGETS}
    idle_samples = []
    meta = {
        'prs_used': 0,
        'prs_skipped': 0,
        'prs_skipped_unknown_size': 0,
        'prs_without_usable_start': 0,
    }

    if isinstance(payload, list):
        pr_stages, pr_meta = extract_pr_stage_samples(
            payload, max_pr_minutes=max_pr_minutes, started_rows=started_rows, repo=repo, labels_of=labels_of,
        )
        return {'stage_budgets': pr_stages, 'stall_budgets': stall_samples, 'stall_idle_minutes': idle_samples}, pr_meta

    if not isinstance(payload, dict):
        raise ValueError('input JSON must be an object or a list of PR records')

    if isinstance(payload.get('prs'), list):
        pr_stages, meta = extract_pr_stage_samples(
            payload['prs'], max_pr_minutes=max_pr_minutes, started_rows=started_rows, repo=repo, labels_of=labels_of,
        )
        _merge_nested_series(stage_samples, pr_stages, DEFAULT_STAGE_BUDGETS, STAGE_NAMES)

    _merge_nested_series(stage_samples, payload.get('stage_budgets'), DEFAULT_STAGE_BUDGETS, STAGE_NAMES)
    raw_stalls = payload.get('stall_budgets')
    if not isinstance(raw_stalls, dict) and isinstance(payload.get('worker_stall'), dict):
        raw_stalls = payload['worker_stall'].get('budgets')
    _merge_nested_series(stall_samples, raw_stalls, DEFAULT_STALL_BUDGETS, STALL_BUDGET_KEYS)

    if isinstance(payload.get('stall_idle_minutes'), list):
        idle_samples.extend(payload['stall_idle_minutes'])
    elif isinstance(payload.get('stall_idle_seconds'), list):
        for val in payload['stall_idle_seconds']:
            if _is_valid_number(val) and val >= 0:
                idle_samples.append(val / 60.0)

    return {'stage_budgets': stage_samples, 'stall_budgets': stall_samples, 'stall_idle_minutes': idle_samples}, meta


def current_budgets_from_config(config):
    """Resolve current effective budgets from a fleet-watch config (never looser than tightened defaults).

    Preserves `stall_idle_seconds: 0` (disabled ladder) so the ratchet never turns it back on.
    """
    cfg = config if isinstance(config, dict) else {}
    stage_current = {}
    raw_stages = cfg.get('stage_budgets') if isinstance(cfg.get('stage_budgets'), dict) else {}
    for size, defaults in DEFAULT_STAGE_BUDGETS.items():
        row = raw_stages.get(size) if isinstance(raw_stages.get(size), dict) else {}
        stage_current[size] = {
            stage: int(min(default, row[stage])) if (_is_valid_number(row.get(stage)) and row[stage] > 0) else default
            for stage, default in defaults.items()
        }

    ws = cfg.get('worker_stall') if isinstance(cfg.get('worker_stall'), dict) else {}
    raw_stalls = ws.get('budgets') if isinstance(ws.get('budgets'), dict) else {}
    stall_current = {}
    for cls, default_tuple in DEFAULT_STALL_BUDGETS.items():
        row = raw_stalls.get(cls) if isinstance(raw_stalls.get(cls), dict) else {}
        stall_current[cls] = {
            key: int(min(default, row[key])) if (_is_valid_number(row.get(key)) and row[key] > 0) else default
            for key, default in zip(STALL_BUDGET_KEYS, default_tuple)
        }

    raw_idle = ws.get('stall_idle_seconds')
    if _is_valid_number(raw_idle) and raw_idle == 0:
        idle_current = 0
    elif _is_valid_number(raw_idle) and raw_idle > 0:
        idle_current = int(min(DEFAULT_STALL_IDLE_MINUTES, raw_idle // 60))
    else:
        idle_current = DEFAULT_STALL_IDLE_MINUTES

    return {
        'stage_budgets': stage_current,
        'stall_budgets': stall_current,
        'stall_idle_minutes': idle_current,
    }


def _record_change(changes, section, group, key, cur, res):
    if res['changed']:
        changes.append({
            'section': section,
            'group': group,
            'key': key,
            'from': cur,
            'to': res['proposed'],
            'n': res['n'],
            'p75': res['p75'],
        })


def _tune_idle(idle_cur, series, *, min_samples, headroom):
    if idle_cur == 0:
        valid = filter_valid_samples(series)
        n = len(valid)
        return {
            'n': n,
            'p50': round(percentile(valid, 50), 2) if n else None,
            'p75': round(percentile(valid, 75), 2) if n else None,
            'p90': round(percentile(valid, 90), 2) if n else None,
            'current': 0,
            'floor': STALL_IDLE_FLOOR_MINUTES,
            'proposed': 0,
            'changed': False,
            'reason': 'disabled',
        }
    return ratchet_threshold(idle_cur, series, STALL_IDLE_FLOOR_MINUTES, min_samples=min_samples, headroom=headroom)


def tune_budgets(samples, config=None, *, min_samples=MIN_SAMPLES, headroom=HEADROOM):
    """Run one-way downward ratchet across stage_budgets, stall_budgets, and stall_idle_minutes."""
    current = current_budgets_from_config(config)
    report = {'stage_budgets': {}, 'stall_budgets': {}, 'stall_idle_minutes': None}
    changes = []

    for size in DEFAULT_STAGE_BUDGETS:
        report['stage_budgets'][size] = {}
        for stage in STAGE_NAMES:
            series = ((samples.get('stage_budgets') or {}).get(size) or {}).get(stage) or []
            cur = current['stage_budgets'][size][stage]
            res = ratchet_threshold(cur, series, STAGE_BUDGET_FLOORS[stage], min_samples=min_samples, headroom=headroom)
            report['stage_budgets'][size][stage] = res
            _record_change(changes, 'stage_budgets', size, stage, cur, res)

    for cls in DEFAULT_STALL_BUDGETS:
        report['stall_budgets'][cls] = {}
        prev_proposed = 0
        for key in STALL_BUDGET_KEYS:
            series = ((samples.get('stall_budgets') or {}).get(cls) or {}).get(key) or []
            cur = current['stall_budgets'][cls][key]
            floor = max(STALL_BUDGET_FLOORS[key], prev_proposed)
            res = ratchet_threshold(cur, series, floor, min_samples=min_samples, headroom=headroom)
            report['stall_budgets'][cls][key] = res
            prev_proposed = res['proposed']
            _record_change(changes, 'worker_stall.budgets', cls, key, cur, res)

    idle_cur = current['stall_idle_minutes']
    idle_res = _tune_idle(idle_cur, samples.get('stall_idle_minutes') or [], min_samples=min_samples, headroom=headroom)
    report['stall_idle_minutes'] = idle_res
    _record_change(changes, 'worker_stall', 'stall_idle_seconds', 'stall_idle_minutes', idle_cur, idle_res)

    return {'report': report, 'changes': changes}


def load_json_file(path):
    return json.loads(Path(path).read_text(encoding='utf-8'))


def write_json_atomic(path, data):
    """Write JSON atomically via temp file in resolved target directory + fsync + os.replace."""
    target = Path(path).resolve()
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix='.' + target.name + '.', suffix='.tmp', dir=str(target.parent))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as handle:
            json.dump(data, handle, indent=2, sort_keys=False)
            handle.write('\n')
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, str(target))
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _ensure_dict(parent, key):
    val = parent.get(key)
    if not isinstance(val, dict):
        val = parent[key] = {}
    return val


def apply_budget_updates(config_path, result):
    """Apply downward budget changes atomically to config_path. Returns True when written."""
    changes = result.get('changes') or []
    if not changes:
        return False
    target = Path(config_path)
    if target.exists():
        raw = load_json_file(target)
        if not isinstance(raw, dict):
            raise ValueError('config file must contain a JSON object')
        updated = copy.deepcopy(raw)
    else:
        updated = {}

    for change in changes:
        section = change['section']
        if section == 'stage_budgets':
            _ensure_dict(_ensure_dict(updated, 'stage_budgets'), change['group'])[change['key']] = int(change['to'])
        elif section == 'worker_stall.budgets':
            ws = _ensure_dict(updated, 'worker_stall')
            _ensure_dict(_ensure_dict(ws, 'budgets'), change['group'])[change['key']] = int(change['to'])
        elif section == 'worker_stall' and change['group'] == 'stall_idle_seconds':
            _ensure_dict(updated, 'worker_stall')['stall_idle_seconds'] = int(change['to']) * 60

    write_json_atomic(target, updated)
    return True


def fetch_merged_prs(repo, limit=100, run=None):
    """Fetch recent merged PRs from GitHub via gh pr list."""
    runner = run or subprocess.run
    cmd = [
        'gh', 'pr', 'list',
        '--repo', str(repo),
        '--state', 'merged',
        '--limit', str(int(limit)),
        '--json', _GH_PR_FIELDS,
    ]
    try:
        proc = runner(cmd, capture_output=True, text=True, timeout=60, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        raise RuntimeError('gh pr list failed: %s' % ' '.join(str(exc).split())) from exc
    if proc.returncode != 0:
        msg = ' '.join((proc.stderr or proc.stdout or 'gh pr list failed').split())
        raise RuntimeError('gh pr list failed (%d): %s' % (proc.returncode, msg))
    data = json.loads(proc.stdout or '[]')
    if not isinstance(data, list):
        raise RuntimeError('gh pr list returned non-list JSON')
    return data


def format_summary(result, meta, *, applied=False, apply_path=None):
    """Render concise human-readable ratchet report."""
    lines = []
    if meta.get('prs_used') or meta.get('prs_skipped'):
        detail = 'PR samples: %d used, %d skipped (drafts, >240 min, or unreadable closing issue size)' % (
            meta['prs_used'], meta['prs_skipped'])
        if meta.get('prs_skipped_unknown_size'):
            detail += '; %d skipped for unknown size' % meta['prs_skipped_unknown_size']
        lines.append(detail)
        lines.append(
            'Build and Total count from builder dispatch (%d PR(s) had no usable start).'
            % meta.get('prs_without_usable_start', 0)
        )
    changes = result.get('changes') or []
    if not changes:
        lines.append('No budgets tightened (all thresholds unchanged).')
    else:
        lines.append('Proposed downward budget ratchets (%d):' % len(changes))
        for ch in changes:
            lines.append('  %s.%s.%s: %d -> %d min (n=%d, p75=%.2f)' % (
                ch['section'], ch['group'], ch['key'], ch['from'], ch['to'], ch['n'], ch['p75']))
    if apply_path:
        lines.append('Applied to %s' % apply_path if applied else 'No changes written to %s' % apply_path)
    return '\n'.join(lines)


def build_parser():
    parser = argparse.ArgumentParser(
        description='Compute one-way downward budget ratchets from historical worker and PR timings.',
    )
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--input', help='Path to JSON timing samples or merged PR list ("-" for stdin).')
    source.add_argument('--repo', help='GitHub owner/name to read recent merged PRs via gh pr list.')
    parser.add_argument('--limit', type=int, default=100, help='Max merged PRs to fetch with --repo (default 100).')
    parser.add_argument(
        '--starts-log',
        default=None,
        help='Path to worker-durations.jsonl for Build/Total dispatch starts (default: worker-durations.py log_path()).',
    )
    parser.add_argument('--config', help='Existing fleet-watch config JSON to read current budgets from (dry run).')
    parser.add_argument('--apply', help='Fleet-watch config JSON to read and atomically update downward.')
    parser.add_argument('--min-samples', type=int, default=MIN_SAMPLES, help='Minimum sample count (default 20).')
    parser.add_argument('--headroom', type=float, default=HEADROOM, help='Multiplier on p75 (default 1.15).')
    parser.add_argument('--max-pr-minutes', type=float, default=MAX_PR_MINUTES,
                        help='Skip PRs with total duration above this many minutes (default 240).')
    parser.add_argument('--json', action='store_true', dest='as_json', help='Print full JSON report.')
    return parser


def _load_payload_and_samples(args):
    starts_path = args.starts_log if args.starts_log is not None else _worker_durations().log_path()
    started_rows = _worker_durations().read(starts_path)
    if args.input is not None:
        if args.input == '-':
            if sys.stdin.isatty():
                raise ValueError('--input - requires piped stdin (stdin is a terminal); pass --input <path> or pipe JSON')
            payload = json.loads(sys.stdin.read())
        else:
            payload = load_json_file(args.input)
        repo = None
    else:
        payload = fetch_merged_prs(args.repo, limit=args.limit)
        repo = args.repo
    return extract_samples(
        payload,
        max_pr_minutes=args.max_pr_minutes,
        started_rows=started_rows,
        repo=repo,
    )


def main(argv=None):
    args = build_parser().parse_args(argv)
    if args.min_samples < 1:
        print('tune-worker-budgets: --min-samples must be >= 1', file=sys.stderr)
        return 2
    if not _is_valid_number(args.headroom) or args.headroom <= 0:
        print('tune-worker-budgets: --headroom must be positive', file=sys.stderr)
        return 2

    try:
        samples, meta = _load_payload_and_samples(args)
    except (OSError, ValueError, RuntimeError) as exc:
        print('tune-worker-budgets: %s' % ' '.join(str(exc).split()), file=sys.stderr)
        return 1

    config_path = args.apply or args.config
    config = None
    if config_path and Path(config_path).exists():
        try:
            config = load_json_file(config_path)
            if not isinstance(config, dict):
                raise ValueError('config file must contain a JSON object')
        except (OSError, ValueError) as exc:
            print('tune-worker-budgets: failed to read config %s: %s' % (config_path, exc), file=sys.stderr)
            return 1

    result = tune_budgets(samples, config=config, min_samples=args.min_samples, headroom=args.headroom)
    applied = False
    if args.apply:
        try:
            applied = apply_budget_updates(args.apply, result)
        except (OSError, ValueError) as exc:
            print('tune-worker-budgets: failed to update %s: %s' % (args.apply, exc), file=sys.stderr)
            return 1

    if args.as_json:
        print(json.dumps({
            'meta': meta,
            'applied': applied,
            'changes': result['changes'],
            'report': result['report'],
        }, indent=2))
    else:
        print(format_summary(result, meta, applied=applied, apply_path=args.apply))
    return 0


if __name__ == '__main__':
    sys.exit(main())
