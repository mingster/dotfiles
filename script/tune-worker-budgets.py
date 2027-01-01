#!/usr/bin/env python3
"""One-way downward ratchet tool for fleet-watch worker stall and PR stage budgets (#3491).

Reads historical timing samples from a JSON file or recent merged PRs via `gh pr list`
(skipping drafts and parked PRs over 240 minutes), computes p50/p75/p90, enforces a minimum
sample count (n >= 20), and proposes `max(floor, min(current, ceil(p75 * 1.15)))` without
ever loosening a threshold. Use `--apply <config.json>` to update a fleet-watch config file
atomically when one or more budgets tighten.
"""
import argparse
import copy
import datetime
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

MIN_SAMPLES = 20
HEADROOM = 1.15
MAX_PR_MINUTES = 240.0

DEFAULT_STALL_IDLE_MINUTES = 15
STALL_IDLE_FLOOR_MINUTES = 10

STALL_BUDGET_KEYS = ('nudge_minutes', 'urgent_minutes', 'runtime_minutes')
DEFAULT_STALL_BUDGETS = {
    'S': (6, 10, 18),
    'M': (10, 15, 28),
    'L': (15, 25, 45),
    'verifier': (8, 12, 20),
}
STALL_BUDGET_FLOORS = {
    'nudge_minutes': 5,
    'urgent_minutes': 8,
    'runtime_minutes': 15,
}

STAGE_NAMES = ('Build', 'Review', 'Verify', 'Merge', 'Total')
DEFAULT_STAGE_BUDGETS = {
    'S': {'Build': 10, 'Review': 3, 'Verify': 6, 'Merge': 2, 'Total': 20},
    'M': {'Build': 15, 'Review': 4, 'Verify': 8, 'Merge': 2, 'Total': 28},
    'L': {'Build': 25, 'Review': 5, 'Verify': 10, 'Merge': 3, 'Total': 42},
}
STAGE_BUDGET_FLOORS = {
    'Build': 8,
    'Review': 2,
    'Verify': 5,
    'Merge': 2,
    'Total': 17,
}

_RECEIPT_RE = re.compile(r'^(Checks|Review|Verdict):\s+PASS\b', re.M)
_CLOSING_REF_RE = re.compile(
    r'(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s+(?:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#(\d+)\b'
)
_BUILDER_TITLE_RE = re.compile(r'^#(\d+)\|([^|\s]+)')
_VERIFIER_ROLES = frozenset(('qa-sdet', 'secops-finops'))
_GH_PR_FIELDS = 'number,body,createdAt,mergedAt,isDraft,labels,closingIssuesReferences,comments,statusCheckRollup'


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
    out = []
    for item in samples or ():
        if _is_valid_number(item) and item >= 0:
            out.append(float(item))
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


def _label_names(raw_labels):
    """Extract label name strings from REST/CLI list or GraphQL {nodes: [...]} shape, else None."""
    if raw_labels is None:
        return None
    if isinstance(raw_labels, dict):
        raw_labels = raw_labels.get('nodes')
    if not isinstance(raw_labels, list):
        return None
    names = []
    for lbl in raw_labels:
        name = lbl.get('name') if isinstance(lbl, dict) else lbl
        if isinstance(name, str) and name.strip():
            names.append(name.strip())
    return names


def pr_closing_issue_numbers(pr):
    """Return sorted unique closing issue numbers from closingIssuesReferences and PR body."""
    found = set()
    for ref in pr.get('closingIssuesReferences') or ():
        if isinstance(ref, dict):
            num = ref.get('number')
            if isinstance(num, int) and not isinstance(num, bool) and num > 0:
                found.add(num)
    for match in _CLOSING_REF_RE.findall(str(pr.get('body') or '')):
        found.add(int(match))
    return sorted(found)


def _pr_size(pr, issue_labels=None):
    """Resolve S/M/L matching fleet-watch pr_budget_size: closing issue labels decide (largest wins).

    Returns '' when a closing issue's labels cannot be read so the caller skips sizing instead of
    misclassifying S or L PRs into M.
    """
    explicit = pr.get('size')
    if explicit in DEFAULT_STAGE_BUDGETS:
        return explicit

    inline_by_num = {}
    for ref in pr.get('closingIssuesReferences') or ():
        if not isinstance(ref, dict):
            continue
        num = ref.get('number')
        if isinstance(num, int) and not isinstance(num, bool) and num > 0 and 'labels' in ref:
            parsed = _label_names(ref.get('labels'))
            if parsed is not None:
                inline_by_num[num] = parsed

    issues = pr_closing_issue_numbers(pr)
    if issues:
        rank = {'S': 1, 'M': 2, 'L': 3}
        best = ''
        for num in issues:
            names = inline_by_num.get(num)
            if names is None and isinstance(issue_labels, dict):
                names = issue_labels.get(num)
                if names is None:
                    names = issue_labels.get(str(num))
            if names is None:
                return ''
            issue_size = next((s for s in ('L', 'M', 'S') if 'size:' + s in names), 'M')
            if not best or rank[issue_size] > rank[best]:
                best = issue_size
        return best or 'M'

    pr_names = _label_names(pr.get('labels')) or []
    return next((s for s in ('L', 'M', 'S') if 'size:' + s in pr_names), 'M')


def read_durations_log(path):
    """Read worker-durations.jsonl into {dispatch: {'started': epoch, 'title': str}}."""
    rows = {}
    try:
        lines = Path(path).read_text(encoding='utf-8').splitlines()
    except FileNotFoundError:
        return rows
    for line in lines:
        try:
            rec = json.loads(line)
            dispatch, event, at = rec['dispatch'], rec['event'], float(rec['at'])
        except (ValueError, KeyError, TypeError):
            continue
        if event != 'start':
            continue
        row = rows.setdefault(dispatch, {})
        row.setdefault('started', at)
        title = rec.get('title')
        if isinstance(title, str) and title.strip():
            row['title'] = title.strip()
    return rows


def builder_started_at(pr, started_rows=None):
    """Earliest builder dispatch start epoch for a PR (explicit startedAt or worker-durations.jsonl)."""
    explicit = _iso_epoch(pr.get('startedAt') or pr.get('builderStartedAt'))
    if explicit is not None:
        return explicit
    if not started_rows:
        return None
    issues = {str(n) for n in pr_closing_issue_numbers(pr)}
    if not issues:
        return None
    starts = []
    for row in started_rows.values():
        title = str(row.get('title') or '')
        match = _BUILDER_TITLE_RE.match(title)
        if not match:
            continue
        issue_str, role = match.group(1), match.group(2).lower()
        if issue_str in issues and role not in _VERIFIER_ROLES and _is_valid_number(row.get('started')):
            starts.append(float(row['started']))
    return min(starts) if starts else None


def _pr_receipt_epochs(pr):
    """Return latest PASS timestamps for Checks, Review, and Verdict from PR comments/rollup."""
    epochs = {}
    for comment in pr.get('comments') or ():
        if not isinstance(comment, dict):
            continue
        body = comment.get('body') or ''
        ts = _iso_epoch(comment.get('createdAt'))
        if ts is None:
            continue
        match = _RECEIPT_RE.search(body)
        if not match:
            continue
        kind = match.group(1)
        if kind not in epochs or ts > epochs[kind]:
            epochs[kind] = ts
    if 'Checks' not in epochs:
        completed = []
        for check in pr.get('statusCheckRollup') or ():
            if not isinstance(check, dict):
                continue
            if str(check.get('conclusion') or '').upper() != 'SUCCESS':
                continue
            ts = _iso_epoch(check.get('completedAt'))
            if ts is not None:
                completed.append(ts)
        if completed:
            epochs['Checks'] = max(completed)
    return epochs


def _extract_single_pr_timings(pr, max_pr_minutes, started_rows=None):
    """Extract (timings_dict, missing_dispatch_start) from one PR dict, or (None, False) if skipped.

    Build and Total require a real builder dispatch start time (`startedAt` or `worker-durations.jsonl`
    match) so PR coding time before PR creation is never dropped. Merge counts strictly from Verdict PASS
    to merged, matching `stage_budget_pass` in `fleet-watch.py`.
    """
    if not isinstance(pr, dict) or pr.get('isDraft') is True:
        return None, False
    timings = {}
    if any(stage in pr for stage in STAGE_NAMES):
        total = pr.get('Total')
        if _is_valid_number(total) and total > max_pr_minutes:
            return None, False
        for stage in STAGE_NAMES:
            val = pr.get(stage)
            if _is_valid_number(val) and 0 <= val <= max_pr_minutes:
                timings[stage] = float(val)
        return (timings, False) if timings else (None, False)

    created = _iso_epoch(pr.get('createdAt'))
    merged = _iso_epoch(pr.get('mergedAt'))
    if created is None or merged is None or merged < created:
        return None, False
    pr_open_min = (merged - created) / 60.0
    if pr_open_min > max_pr_minutes:
        return None, False

    dispatch_start = builder_started_at(pr, started_rows)
    missing_dispatch = dispatch_start is None
    if dispatch_start is not None:
        if merged < dispatch_start:
            return None, False
        total_min = (merged - dispatch_start) / 60.0
        if total_min > max_pr_minutes:
            return None, False
        timings['Total'] = total_min

    epochs = _pr_receipt_epochs(pr)
    checks_at = epochs.get('Checks')
    review_at = epochs.get('Review')
    verdict_at = epochs.get('Verdict')
    if dispatch_start is not None and checks_at is not None and checks_at >= dispatch_start:
        timings['Build'] = (checks_at - dispatch_start) / 60.0
    if checks_at is not None and review_at is not None and review_at >= checks_at:
        timings['Review'] = (review_at - checks_at) / 60.0
    if review_at is not None and verdict_at is not None and verdict_at >= review_at:
        timings['Verify'] = (verdict_at - review_at) / 60.0
    if verdict_at is not None and merged >= verdict_at:
        timings['Merge'] = (merged - verdict_at) / 60.0
    return (timings, missing_dispatch) if timings else (None, missing_dispatch)


def extract_pr_stage_samples(prs, *, max_pr_minutes=MAX_PR_MINUTES, started_rows=None, issue_labels=None):
    """Collect per-size stage timing arrays (minutes) from PR records, skipping drafts/parked/unsized PRs."""
    stages = {size: {stage: [] for stage in STAGE_NAMES} for size in DEFAULT_STAGE_BUDGETS}
    used = 0
    skipped = 0
    skipped_unknown_size = 0
    missing_dispatch = 0
    for pr in prs or ():
        size = _pr_size(pr, issue_labels=issue_labels)
        if not size:
            skipped += 1
            skipped_unknown_size += 1
            continue
        timings, no_dispatch = _extract_single_pr_timings(pr, max_pr_minutes, started_rows=started_rows)
        if no_dispatch:
            missing_dispatch += 1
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
        'build_total_skipped_no_dispatch': missing_dispatch,
    }
    return stages, meta


def extract_samples(payload, *, max_pr_minutes=MAX_PR_MINUTES, started_rows=None, issue_labels=None):
    """Normalize JSON input (PR list or structured sample dict) into stage, stall, and idle series."""
    stage_samples = {size: {stage: [] for stage in STAGE_NAMES} for size in DEFAULT_STAGE_BUDGETS}
    stall_samples = {cls: {k: [] for k in STALL_BUDGET_KEYS} for cls in DEFAULT_STALL_BUDGETS}
    idle_samples = []
    meta = {
        'prs_used': 0,
        'prs_skipped': 0,
        'prs_skipped_unknown_size': 0,
        'build_total_skipped_no_dispatch': 0,
    }

    if isinstance(payload, list):
        pr_stages, pr_meta = extract_pr_stage_samples(
            payload, max_pr_minutes=max_pr_minutes, started_rows=started_rows, issue_labels=issue_labels,
        )
        return {'stage_budgets': pr_stages, 'stall_budgets': stall_samples, 'stall_idle_minutes': idle_samples}, pr_meta

    if not isinstance(payload, dict):
        raise ValueError('input JSON must be an object or a list of PR records')

    labels_map = issue_labels if issue_labels is not None else payload.get('issue_labels')
    if isinstance(payload.get('prs'), list):
        pr_stages, meta = extract_pr_stage_samples(
            payload['prs'], max_pr_minutes=max_pr_minutes, started_rows=started_rows, issue_labels=labels_map,
        )
        for size in DEFAULT_STAGE_BUDGETS:
            for stage in STAGE_NAMES:
                stage_samples[size][stage].extend(pr_stages[size][stage])

    raw_stages = payload.get('stage_budgets')
    if isinstance(raw_stages, dict):
        for size in DEFAULT_STAGE_BUDGETS:
            row = raw_stages.get(size)
            if not isinstance(row, dict):
                continue
            for stage in STAGE_NAMES:
                vals = row.get(stage)
                if isinstance(vals, list):
                    stage_samples[size][stage].extend(vals)

    raw_stalls = payload.get('stall_budgets')
    if not isinstance(raw_stalls, dict) and isinstance(payload.get('worker_stall'), dict):
        raw_stalls = payload['worker_stall'].get('budgets')
    if isinstance(raw_stalls, dict):
        for cls in DEFAULT_STALL_BUDGETS:
            row = raw_stalls.get(cls)
            if not isinstance(row, dict):
                continue
            for key in STALL_BUDGET_KEYS:
                vals = row.get(key)
                if isinstance(vals, list):
                    stall_samples[cls][key].extend(vals)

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
        stage_current[size] = {}
        for stage, default in defaults.items():
            val = row.get(stage, default)
            if _is_valid_number(val) and val > 0:
                stage_current[size][stage] = int(min(default, val))
            else:
                stage_current[size][stage] = default

    ws = cfg.get('worker_stall') if isinstance(cfg.get('worker_stall'), dict) else {}
    raw_stalls = ws.get('budgets') if isinstance(ws.get('budgets'), dict) else {}
    stall_current = {}
    for cls, default_tuple in DEFAULT_STALL_BUDGETS.items():
        row = raw_stalls.get(cls) if isinstance(raw_stalls.get(cls), dict) else {}
        stall_current[cls] = {}
        for key, default in zip(STALL_BUDGET_KEYS, default_tuple):
            val = row.get(key, default)
            if _is_valid_number(val) and val > 0:
                stall_current[cls][key] = int(min(default, val))
            else:
                stall_current[cls][key] = default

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
            res = ratchet_threshold(
                cur, series, STAGE_BUDGET_FLOORS[stage], min_samples=min_samples, headroom=headroom,
            )
            report['stage_budgets'][size][stage] = res
            if res['changed']:
                changes.append({
                    'section': 'stage_budgets',
                    'group': size,
                    'key': stage,
                    'from': cur,
                    'to': res['proposed'],
                    'n': res['n'],
                    'p75': res['p75'],
                })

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
            if res['changed']:
                changes.append({
                    'section': 'worker_stall.budgets',
                    'group': cls,
                    'key': key,
                    'from': cur,
                    'to': res['proposed'],
                    'n': res['n'],
                    'p75': res['p75'],
                })

    idle_cur = current['stall_idle_minutes']
    idle_res = ratchet_threshold(
        idle_cur,
        samples.get('stall_idle_minutes') or [],
        STALL_IDLE_FLOOR_MINUTES,
        min_samples=min_samples,
        headroom=headroom,
    )
    report['stall_idle_minutes'] = idle_res
    if idle_res['changed']:
        changes.append({
            'section': 'worker_stall',
            'group': 'stall_idle_seconds',
            'key': 'stall_idle_minutes',
            'from': idle_cur,
            'to': idle_res['proposed'],
            'n': idle_res['n'],
            'p75': idle_res['p75'],
        })

    return {'report': report, 'changes': changes}


def load_json_file(path):
    text = Path(path).read_text(encoding='utf-8')
    return json.loads(text)


def write_json_atomic(path, data):
    """Write JSON atomically via temp file in same directory + fsync + os.replace.

    Follows symlinks so updating a symlinked config writes to its target without replacing the link.
    """
    raw_target = Path(path)
    target = raw_target.resolve() if raw_target.is_symlink() else raw_target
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
            bucket = updated.setdefault('stage_budgets', {})
            if not isinstance(bucket, dict):
                bucket = updated['stage_budgets'] = {}
            group = bucket.setdefault(change['group'], {})
            if not isinstance(group, dict):
                group = bucket[change['group']] = {}
            group[change['key']] = int(change['to'])
        elif section == 'worker_stall.budgets':
            ws = updated.setdefault('worker_stall', {})
            if not isinstance(ws, dict):
                ws = updated['worker_stall'] = {}
            budgets = ws.setdefault('budgets', {})
            if not isinstance(budgets, dict):
                budgets = ws['budgets'] = {}
            group = budgets.setdefault(change['group'], {})
            if not isinstance(group, dict):
                group = budgets[change['group']] = {}
            group[change['key']] = int(change['to'])
        elif section == 'worker_stall' and change['group'] == 'stall_idle_seconds':
            ws = updated.setdefault('worker_stall', {})
            if not isinstance(ws, dict):
                ws = updated['worker_stall'] = {}
            ws['stall_idle_seconds'] = int(change['to']) * 60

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
        raise RuntimeError('gh pr list failed: %s' % exc) from exc
    if proc.returncode != 0:
        msg = (proc.stderr or proc.stdout or 'gh pr list failed').strip()
        raise RuntimeError('gh pr list failed (%d): %s' % (proc.returncode, msg))
    data = json.loads(proc.stdout or '[]')
    if not isinstance(data, list):
        raise RuntimeError('gh pr list returned non-list JSON')
    return data


def fetch_issue_labels(repo, issue_numbers, run=None):
    """Batch-fetch closing issue label names via GraphQL. Missing or unreadable issues are omitted."""
    numbers = sorted({int(n) for n in issue_numbers if isinstance(n, int) and n > 0})
    if not numbers or '/' not in str(repo):
        return {}
    owner, name = str(repo).split('/', 1)
    runner = run or subprocess.run
    labels = {}
    batch_size = 50
    for start in range(0, len(numbers), batch_size):
        chunk = numbers[start:start + batch_size]
        fields = ' '.join('i%d: issue(number: %d) { labels(first: 20) { nodes { name } } }' % (n, n) for n in chunk)
        query = 'query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { %s } }' % fields
        cmd = ['gh', 'api', 'graphql', '-f', 'query=' + query, '-f', 'owner=' + owner, '-f', 'name=' + name]
        try:
            proc = runner(cmd, capture_output=True, text=True, timeout=60, check=False)
        except (OSError, subprocess.SubprocessError) as exc:
            raise RuntimeError('gh api graphql failed: %s' % exc) from exc
        if proc.returncode != 0:
            msg = (proc.stderr or proc.stdout or 'gh api graphql failed').strip()
            raise RuntimeError('gh api graphql failed (%d): %s' % (proc.returncode, msg))
        doc = json.loads(proc.stdout or '{}')
        repo_node = ((doc.get('data') or {}).get('repository') or {}) if isinstance(doc, dict) else {}
        for num in chunk:
            node = repo_node.get('i%d' % num)
            if isinstance(node, dict):
                parsed = _label_names(node.get('labels'))
                if parsed is not None:
                    labels[num] = parsed
    return labels


def format_summary(result, meta, *, applied=False, apply_path=None):
    """Render concise human-readable ratchet report."""
    lines = []
    if meta.get('prs_used') or meta.get('prs_skipped'):
        detail = 'PR samples: %d used, %d skipped (drafts, >240 min, or unreadable closing issue size)' % (
            meta['prs_used'], meta['prs_skipped'])
        if meta.get('prs_skipped_unknown_size'):
            detail += '; %d skipped for unknown closing issue size' % meta['prs_skipped_unknown_size']
        lines.append(detail)
    if meta.get('build_total_skipped_no_dispatch'):
        lines.append(
            'Note: Build and Total skipped for %d PR(s) with no builder dispatch start '
            '(pass --durations-log <worker-durations.jsonl> to tune Build and Total).'
            % meta['build_total_skipped_no_dispatch']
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
    parser.add_argument('--durations-log', help='Path to worker-durations.jsonl for Build/Total dispatch starts.')
    parser.add_argument('--config', help='Existing fleet-watch config JSON to read current budgets from (dry run).')
    parser.add_argument('--apply', help='Fleet-watch config JSON to read and atomically update downward.')
    parser.add_argument('--min-samples', type=int, default=MIN_SAMPLES, help='Minimum sample count (default 20).')
    parser.add_argument('--headroom', type=float, default=HEADROOM, help='Multiplier on p75 (default 1.15).')
    parser.add_argument('--max-pr-minutes', type=float, default=MAX_PR_MINUTES,
                        help='Skip PRs with total duration above this many minutes (default 240).')
    parser.add_argument('--json', action='store_true', dest='as_json', help='Print full JSON report.')
    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    if args.min_samples < 1:
        print('tune-worker-budgets: --min-samples must be >= 1', file=sys.stderr)
        return 2
    if not _is_valid_number(args.headroom) or args.headroom <= 0:
        print('tune-worker-budgets: --headroom must be positive', file=sys.stderr)
        return 2

    started_rows = None
    if args.durations_log:
        try:
            started_rows = read_durations_log(args.durations_log)
        except OSError as exc:
            print('tune-worker-budgets: failed to read durations log %s: %s' % (args.durations_log, exc), file=sys.stderr)
            return 1

    issue_labels = None
    try:
        if args.input is not None:
            if args.input == '-':
                payload = json.loads(sys.stdin.read())
            else:
                payload = load_json_file(args.input)
        else:
            payload = fetch_merged_prs(args.repo, limit=args.limit)
            needed = set()
            for pr in payload:
                if isinstance(pr, dict) and not pr.get('size'):
                    needed.update(pr_closing_issue_numbers(pr))
            if needed:
                issue_labels = fetch_issue_labels(args.repo, needed)
        samples, meta = extract_samples(
            payload, max_pr_minutes=args.max_pr_minutes, started_rows=started_rows, issue_labels=issue_labels,
        )
    except (OSError, ValueError, RuntimeError) as exc:
        print('tune-worker-budgets: %s' % exc, file=sys.stderr)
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
        out = {
            'meta': meta,
            'applied': applied,
            'changes': result['changes'],
            'report': result['report'],
        }
        print(json.dumps(out, indent=2))
    else:
        print(format_summary(result, meta, applied=applied, apply_path=args.apply))
    return 0


if __name__ == '__main__':
    sys.exit(main())
