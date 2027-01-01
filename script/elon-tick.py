#!/usr/bin/env python3
"""One coordinator tick (#1790): run every Wake loop check and every check in docs/agents/elon-mistakes.md,
print one numbered ACTION list or `OK nothing to do`. Read only: it starts, releases, labels and edits nothing.

Usage: elon-tick.sh --run <run_id> [--config <fleet-watch json>] [--state <fleet-watch state json>]

Config is the private fleet-watch config (FLEET_WATCH_CONFIG, default ~/.claude/state/fleet-watch-elon.json):
repos from pr_watch.repos, checkouts from repo_roots, target_workers from work_order (fleet-watch.py default 18). State defaults to
FLEET_WATCH_STATE, else ~/.local/state/agent-team/fleet-watch.state.json (as install-fleet-automations.sh). GitHub: one `gh pr list` and one `gh issue list` per
repo, plus one `gh pr view` per PR with no live owner. A check whose input cannot be read prints a NOT CHECKED action, never OK.

`--run <run_id> --sweep-plan` prints only what `worker-pane-close.sh --sweep-settled` acts on (#3004), one tab separated line each:
release <host> <dispatch> | hide <host> <repo id> <path> | unread <host> <why>. It reads no config and no GitHub.
"""
import argparse
import importlib.util
import json
import os
import re
import shlex
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
PR_LIMIT = 200
ISSUE_LIMIT = 1000
ASK_SECONDS = 15 * 60
FW_PASS_SECONDS = 10 * 60  # the automation runs every 5 minutes, so two missed passes
REF_RE = re.compile(r'(?:([\w.-]+/[\w.-]+))?#(\d+)\b')
CLOSING_RE = re.compile(r'\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|refs?)\b:?\s+((?:[\w.-]+/[\w.-]+)?#\d+)', re.I)
BLOCKED_LINE_RE = re.compile(r'^\s*(?:[-*]\s+)?blocked by\b:?(?!\s+red gate\b)(.*)$', re.I)
BLOCKED_HEADING_RE = re.compile(r'^#{1,6}\s*blocked by\b:?(.*)$', re.I)
HEADING_RE = re.compile(r'^#{1,6}\s')
WAITING_RE = re.compile(r'^\s*waiting on:\s*(.+?)(?:\s+since\s+(\d{4}-\d{2}-\d{2}))?\s*$', re.I | re.M)
RECEIPT_RE = re.compile(r'^(Review|Verdict): (PASS\+NOTES|PASS|FAIL) head=([0-9a-f]{40})\b')
SETTLED = {'succeeded', 'failed', 'cancelled', 'completed'}  # the only states a retained worker is swept in (#3004)
BUSY_ACTIVITY = {'working', 'waiting', 'blocked'}
WORKSPACE_LIMIT = 1000
QA_ROLE_RE = re.compile(r'^\s*(?:Worker role|Role):\s*qa-sdet\b', re.I | re.M)
GITHUB_RATE_LIMIT_FLOOR = 500
GITHUB_BUDGET_LOG = '[budget] GitHub core rate_limit < 500: pausing non-essential gh scans.'


ORCA_ERR_RE = re.compile(r'^error:\s*([a-z0-9_-]+):', re.M)


class Unreadable(Exception):
    def __init__(self, message, code=None):
        super().__init__(message)
        self.code = code


def reply_error_code(data):
    if isinstance(data, dict) and data.get('ok') is False and isinstance(data.get('error'), dict):
        code = data['error'].get('code')
        return code if isinstance(code, str) and code else None
    return None


def error_code(stdout, stderr):
    """Structured error code from a failed CLI call: JSON error.code first, else a stderr `error: <code>:` line."""
    try:
        data = json.loads(stdout or '')
    except ValueError:
        data = None
    if isinstance(data, dict):
        return reply_error_code(data)
    m = ORCA_ERR_RE.search(stderr or '')
    return m.group(1) if m else None


def run_json(cmd):
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=60, check=False)
    except (OSError, subprocess.SubprocessError) as e:
        raise Unreadable('%s: %s' % (' '.join(cmd[:3]), e)) from e
    if out.returncode != 0:
        raise Unreadable('%s exit %d: %s' % (' '.join(cmd[:3]), out.returncode, out.stderr.strip()[:200]),
                         code=error_code(out.stdout, out.stderr))
    try:
        return json.loads(out.stdout)
    except ValueError as e:
        raise Unreadable('%s: not JSON' % ' '.join(cmd[:3])) from e


def orca(*args):
    reply = run_json(shlex.split(os.environ.get('ORCA_CLI_COMMAND', 'orca')) + list(args) + ['--json'])
    if not isinstance(reply, dict) or reply.get('ok') is False or not isinstance(reply.get('result'), dict):
        raise Unreadable('orca %s: refused' % ' '.join(args[:2]), code=reply_error_code(reply))
    return reply['result']


def gh_list(kind, repo, fields, limit):
    rows = run_json(['gh', kind, 'list', '-R', repo, '--state', 'open', '--limit', str(limit), '--json', fields])
    if not isinstance(rows, list):
        raise Unreadable('gh %s list %s: not a list' % (kind, repo))
    if len(rows) >= limit:
        raise Unreadable('gh %s list %s: %d rows, list may be cut off' % (kind, repo, limit))
    return rows


def fetch_github_rate_limit(run=subprocess.run):
    """GitHub REST core rate_limit remaining count, or None when gh fails or is unparseable (R13, #3180)."""
    try:
        proc = run(['gh', 'api', 'rate_limit'], capture_output=True, text=True, timeout=15, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    if getattr(proc, 'returncode', 1) != 0:
        return None
    raw = (getattr(proc, 'stdout', None) or '').strip()
    if not raw:
        return None
    if raw.isdigit():
        return int(raw)
    try:
        data = json.loads(raw)
    except ValueError:
        return None
    if isinstance(data, int) and not isinstance(data, bool):
        return data
    if not isinstance(data, dict):
        return None
    core = (data.get('resources') or {}).get('core') if isinstance(data.get('resources'), dict) else None
    remaining = core.get('remaining') if isinstance(core, dict) else None
    if remaining is None and isinstance(data.get('rate'), dict):
        remaining = data['rate'].get('remaining')
    return remaining if isinstance(remaining, int) and not isinstance(remaining, bool) else None


def is_github_budget_low(remaining):
    """True when core GitHub rate_limit remaining is strictly below GITHUB_RATE_LIMIT_FLOOR (R13, #3180)."""
    return isinstance(remaining, int) and not isinstance(remaining, bool) and remaining < GITHUB_RATE_LIMIT_FLOOR


def github_budget_remaining(state, now, rate_limit_fn=None):
    """Core GitHub rate_limit remaining from callback, env, or fresh fleet-watch state (R13, #3180)."""
    if rate_limit_fn is not None:
        return rate_limit_fn()
    if os.environ.get('ELON_TICK_CHECK_RATE_LIMIT') == '1':
        return fetch_github_rate_limit()
    env_val = (os.environ.get('GITHUB_RATE_LIMIT_REMAINING') or '').strip()
    if env_val.isdigit():
        return int(env_val)
    if isinstance(state, dict):
        entry = state.get('github_rate_limit')
        if isinstance(entry, dict):
            at = entry.get('at')
            if at is None or now - float(at) <= HEAVY_STATE_SECONDS:
                rem = entry.get('remaining')
                if isinstance(rem, int) and not isinstance(rem, bool):
                    return rem
    return None


# ---- gather ---------------------------------------------------------------------------------------------------

def config_repo_roots(config):
    """Repo -> checkout path dict from config: top-level dict, else issue_scan.repo_roots dict, else {}."""
    if not isinstance(config, dict):
        return {}
    roots = config.get('repo_roots')
    if isinstance(roots, dict) and roots:
        return dict(roots)
    scan = config.get('issue_scan')
    scan_roots = scan.get('repo_roots') if isinstance(scan, dict) else None
    return dict(scan_roots) if isinstance(scan_roots, dict) else {}


def gather(args, config, rate_limit_fn=None):
    """Every outside read in one place. Each key holds data, or an Unreadable for a source that failed."""
    snap = {'run': args.run, 'now': time.time(), 'config': config, 'repos': {}}

    def attempt(key, fn):
        try:
            snap[key] = fn()
        except Unreadable as e:
            snap[key] = e

    attempt('state', lambda: read_json(args.state))
    remaining = github_budget_remaining(snap['state'], snap['now'], rate_limit_fn=rate_limit_fn)
    snap['github_rate_limit_remaining'] = remaining
    snap['github_budget_paused'] = is_github_budget_low(remaining)
    repos = (config.get('pr_watch') or {}).get('repos') or (config.get('issue_scan') or {}).get('repos') or []
    if snap['github_budget_paused']:
        print(GITHUB_BUDGET_LOG, file=sys.stderr)
        for repo in repos:
            reason = '%s: GitHub core rate_limit < %d (budget paused)' % (repo, GITHUB_RATE_LIMIT_FLOOR)
            snap['repos'][repo] = {'prs': Unreadable(reason), 'issues': Unreadable(reason)}
    else:
        for repo in repos:
            entry = {}
            try:
                entry['prs'] = gh_list(
                    'pr', repo,
                    'number,title,body,headRefName,headRefOid,labels,comments,isDraft,createdAt,files,statusCheckRollup,mergeable,mergeStateStatus,state',
                    PR_LIMIT,
                )
            except Unreadable as e:
                entry['prs'] = e
            try:
                entry['issues'] = gh_list('issue', repo, 'number,title,body,labels,createdAt,blockedBy', ISSUE_LIMIT)
            except Unreadable as e:
                entry['issues'] = e
            snap['repos'][repo] = entry
    attempt('tasks', lambda: tasks(args.run))
    attempt('workers', lambda: workers(args.run))
    attempt('cleanup', lambda: cleanup_plan(args.run, snap['workers']))
    snap['fleet_watch'] = fleet_watch_status()
    snap['waiter'] = waiter_alive(args.run)
    snap['real_live'] = real_live_count()
    attempt('watch', lambda: worker_watch(args.run, repos))
    snap['mail'] = {}
    roots = config_repo_roots(config)
    for repo, entry in snap['repos'].items():
        if isinstance(entry['issues'], Unreadable):
            continue
        for issue in entry['issues']:
            wait = WAITING_RE.search(issue.get('body') or '')
            if wait:
                snap['mail'][(repo, issue['number'])] = mailbox(roots.get(repo), wait.group(1), wait.group(2))
    return snap


def read_json(path):
    try:
        return json.loads(Path(path).read_text(encoding='utf-8'))
    except (OSError, ValueError) as e:
        raise Unreadable('%s: %s' % (path, e)) from e


def tasks(run):
    """Task id -> {title, spec}. Specs only for dispatched tasks (the full list of every task is large)."""
    out = {t['id']: {'title': t.get('title') or '', 'spec': ''}
           for t in orca('orchestration', 'task-list', '--run', run).get('tasks') or [] if t.get('id')}
    for t in orca('orchestration', 'task-list', '--run', run, '--status', 'dispatched', '--full').get('tasks') or []:
        if t.get('id'):
            out.setdefault(t['id'], {'title': t.get('task_title') or '', 'spec': ''})['spec'] = t.get('spec') or ''
    return out


def workers(run):
    """Unreleased worker rows on the coordinator host and every paired host (active and retained terminals)."""
    hosts = [None] + [e.get('name') for e in orca('environment', 'list').get('environments') or [] if e.get('name')]
    rows = []
    for host in hosts:
        for state in ('active', 'retained'):
            cmd = ['orchestration', 'worker-list', '--run', run, '--terminal-state', state, '--limit', '100']
            if host:
                cmd += ['--on', host]
            try:
                page = list_pages(cmd)
            except Unreadable:
                if host is None:
                    raise
                rows.append({'_unreadable_host': host})
                break
            rows += [dict(w, _host=host or 'coordinator') for w in page]
    return rows


def list_pages(cmd, key='workers', row_id='dispatchId'):
    """Every row of a paged list (worker-list unless told otherwise), following nextCursor."""
    rows, cursor, seen = [], None, set()
    while True:
        result = orca(*(cmd + (['--cursor', cursor] if cursor else [])))
        if not isinstance(result.get(key), list):
            raise Unreadable('%s: no %s' % (cmd[1], key))
        rows += [w for w in result[key] if isinstance(w, dict) and w.get(row_id)]
        cursor = result.get('nextCursor')
        if not cursor:
            return rows
        if cursor in seen:
            raise Unreadable('%s cursor repeated' % cmd[1])
        seen.add(cursor)


def cleanup_plan(run, rows):
    """What is safe to clean up (#3004), for check_cleanup and `worker-pane-close.sh --sweep-settled`: rows of
    ('release', host, dispatch), ('hide', host, repo id, path) and ('unread', host, why). `rows` is workers(run)."""
    if isinstance(rows, Unreadable):
        raise rows
    plan = [('unread', w['_unreadable_host'], 'worker list unreadable') for w in rows if '_unreadable_host' in w]
    down = {host for _, host, _ in plan}
    hosts = ['coordinator'] + [e['name'] for e in orca('environment', 'list').get('environments') or [] if e.get('name')]
    folders = {}
    for host in hosts:
        if host in down:
            continue
        try:
            folders[host] = shown_muggle_folders(host)
        except Unreadable as e:
            plan.append(('unread', host, 'muggle folders: %s' % e))
    settled = [w for w in rows if '_unreadable_host' not in w and is_settled_retained(w)]
    if not settled and not any(folders.values()):
        return plan
    used, runs = in_use('coordinator', [w for w in rows if '_unreadable_host' not in w])
    for host in hosts[1:]:
        if host not in down and (folders.get(host) or any(w['_host'] == host for w in settled)):
            try:
                used |= in_use(host, runs=runs)[0]
            except Unreadable as e:
                plan.append(('unread', host, 'live workers: %s' % e))
                down.add(host)
    for host in hosts:
        if host in down:
            continue
        found = [w for w in settled if w['_host'] == host]
        try:
            plan += [('release', host, w['dispatchId']) for w in releasable(run, host, found, used)]
        except Unreadable as e:
            plan.append(('unread', host, 'finished workers: %s' % e))
        try:
            plan += [('hide', host, r['id'], r['path']) for r in inactive_folders(host, folders.get(host), used)]
        except Unreadable as e:
            plan.append(('unread', host, 'muggle folders: %s' % e))
    return plan


def on_host(host, flag='--environment'):
    return [] if host == 'coordinator' else [flag, host]


def row_states(w):
    return {w[k] for k in ('state', 'workerState', 'dispatchStatus') if w.get(k)}


def is_settled_retained(w):
    """Every state the row carries is settled, so a stop_unknown worker or a live one never counts."""
    return w.get('terminalState') == 'retained' and bool(row_states(w)) and row_states(w) <= SETTLED


def in_use(host, rows=(), runs=()):
    """(terminals and workspaces that belong to someone still at work on `host`, the Run ids read). That is every unsettled
    dispatch, every Run's coordinator and the caller. Reads each Run the host lists and each in `runs`, plus `rows`.
    A Run that cannot be read raises, because its live workers are then unknown; an inherited Run from `runs` not
    returned by `host`'s own `run-list` is skipped only on `run_not_found`."""
    listed = list_pages(['orchestration', 'run-list', '--full'] + on_host(host), 'runs', 'id')
    used = {os.environ.get('ORCA_TERMINAL_HANDLE')} | {r.get('coordinator_handle') for r in listed}
    local_ids = {r['id'] for r in listed}
    read_ids = set(local_ids)
    rows = list(rows)
    for run in sorted(local_ids | set(runs)):
        try:
            rows += list_pages(['orchestration', 'worker-list', '--run', run, '--limit', '100'] + on_host(host))
        except Unreadable as e:
            if run not in local_ids and e.code == 'run_not_found':
                continue
            raise
        read_ids.add(run)
    for w in rows:
        if not row_states(w) or row_states(w) - SETTLED - {'released', 'stopped'}:
            used |= handles(w) | {w.get('workspace'), (w.get('resource') or {}).get('worktreeId')}
    return used - {None, ''}, read_ids


def handles(w):
    return {w.get('terminal'), w.get('agentTerminalHandle'), (w.get('resource') or {}).get('terminalHandle')} - {None, ''}


def releasable(run, host, found, used):
    """The settled retained workers whose terminal is only theirs. Kept: a terminal someone else uses, one Orca does not
    own, a worker back at work on a fix, and a Keep open whose terminal is still there (an owner desk, team.md)."""
    if not found:
        return []
    full = {w['dispatchId']: w for w in list_pages(
        ['orchestration', 'worker-list', '--run', run, '--terminal-state', 'retained', '--limit', '100', '--full']
        + on_host(host, '--on'))}
    out, listed = [], None
    for w in found:
        row = full.get(w['dispatchId']) or {}
        held = row.get('resource') or {}
        stage = (row.get('projection') or {}).get('stage') or {}
        terminals = handles(w) | handles(row)
        if (terminals & used or held.get('ownershipState') != 'owned' or not row_states(row) <= SETTLED
                or stage.get('activity') in BUSY_ACTIVITY or stage.get('backgroundWait')):
            continue
        if held.get('retainedReason') == 'user_requested':
            if listed is None:
                listed = {t.get('handle') for t in whole_list('terminals', 'terminal', 'list', *on_host(host))}
            if terminals & listed:
                continue
        out.append(w)
    return out


def shown_muggle_folders(host):
    """Folder projects still in the sidebar whose path names a muggle. Never a git repo."""
    repos = orca('repo', 'list', *on_host(host)).get('repos')
    if not isinstance(repos, list):
        raise Unreadable('repo list: no repos')
    return [r for r in repos if r.get('id') and r.get('kind') == 'folder' and not r.get('hiddenAt')
            and 'muggle' in (r.get('path') or '')]


def inactive_folders(host, folders, used):
    """The folders with nobody in them. One that `worktree ps` does not list is not proven empty, so it stays."""
    if not folders:
        return []
    spaces = whole_list('worktrees', 'worktree', 'ps', '--limit', str(WORKSPACE_LIMIT), *on_host(host))
    busy = {ws.split('::', 1)[0] for ws in used if '::' in ws}
    out = []
    for r in folders:
        mine = [s for s in spaces if s.get('repoId') == r['id']]
        if mine and r['id'] not in busy and all(
                s.get('status') == 'inactive' and not s.get('liveTerminalCount') and not s.get('unverifiableTerminalCount')
                and not s.get('hasAttachedPty')
                for s in mine):
            out.append(r)
    return out


def whole_list(key, *cmd):
    """The rows of a list that Orca says is complete. A cut off list hides a live terminal, so it raises."""
    result = orca(*cmd)
    if not isinstance(result.get(key), list) or result.get('truncated') is not False:
        raise Unreadable('orca %s: list may be cut off' % ' '.join(cmd[:2]))
    return result[key]


def fleet_watch_status():
    """The Orca automation fleet-watch (#1838): None when it is enabled and logged `pass ok` in the last
    FW_PASS_SECONDS, else why not ('disabled', 'missing' or 'stale'). The wrapper's phase=end line proves nothing: a pass
    that found no coordinator Run ends too, and watches no worker (#2997)."""
    cmd = shlex.split(os.environ.get('ELON_TICK_FW_STATUS', '')) or [
        'bash', str(HERE / 'install-fleet-automations.sh'), '--status']
    out = subprocess.run(cmd, capture_output=True, text=True, check=False).stdout
    state = next((line.split(':', 1)[1].strip() for line in out.splitlines() if line.startswith('fleet-watch:')), 'missing')
    if state != 'enabled':
        return 'disabled' if state == 'disabled' else 'missing'
    log = Path(os.environ.get('ELON_TICK_FW_LOG') or Path.home() / '.orca/logs/fleet-watch.log')
    try:
        lines = log.read_text(errors='replace').splitlines()
    except OSError:
        return 'stale'
    for line in reversed(lines):
        stamp, _, message = line.partition(' ')
        if not message.startswith('pass ok '):
            continue
        try:
            at = datetime.strptime(stamp, '%Y-%m-%dT%H:%M:%S%z').timestamp()
        except ValueError:
            continue
        return None if time.time() - at <= FW_PASS_SECONDS else 'stale'
    return 'stale'


def waiter_alive(run):
    pattern = os.environ.get('ELON_TICK_WAITER_PATTERN') or ('orchestration check --run %s.*--wait' % re.escape(run))
    return subprocess.run(['pgrep', '-f', pattern], capture_output=True, check=False).returncode == 0


def real_live_count():
    """Workers really working (check-fleet-status.py --count), or None when it cannot be read (#2022).
    Orca's rows also count idle workers and gone agents, so W3 prints this number instead."""
    command = shlex.split(os.environ.get('ELON_TICK_REAL_COUNT') or '') or [
        sys.executable, str(HERE / 'check-fleet-status.py'), '--count']
    try:
        out = subprocess.run(command, capture_output=True, text=True, timeout=110, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    text = out.stdout.strip()
    return int(text) if out.returncode == 0 and text.isdigit() else None


def worker_watch(run, repos=()):
    script = os.environ.get('ELON_TICK_WORKER_WATCH') or str(HERE.parent / '.agents/skills/orca-team/worker-watch.sh')
    env = dict(os.environ)
    if repos:  # the configured repos, not the folder the tick runs in, are checked for CONFLICTING PRs (#2938)
        env['WORKER_WATCH_PR_REPOS'] = ' '.join(repos)
    out = subprocess.run(['bash', script, run], capture_output=True, text=True, check=False, env=env)
    if out.returncode not in (0, 4):
        raise Unreadable('worker-watch.sh exit %d: %s' % (out.returncode, out.stderr.strip()[:200]))
    return [line.split(None, 2) for line in out.stdout.splitlines() if len(line.split(None, 2)) == 3]


def mailbox(root, sender, since):
    script = Path(root or '/nonexistent') / '.claude/bin/support-mailbox.sh'
    if not script.is_file():
        return Unreadable('no mailbox script in the repo checkout')
    cmd = ['bash', str(script), 'search', '--from', sender, '--limit', '10'] + (['--since', since] if since else [])
    out = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if out.returncode != 0 or 'no credential' in out.stderr:
        return Unreadable((out.stderr.strip() or 'exit %d' % out.returncode)[:200])
    return [line for line in out.stdout.splitlines() if line.strip() and not line.startswith('support-mailbox:')]


# ---- model ----------------------------------------------------------------------------------------------------

def label_names(row):
    return {l.get('name') for l in row.get('labels') or [] if isinstance(l, dict)}


def worker_live(w):
    """As fleet-watch.py worker_row_is_live for concise rows, and the outcome is still in progress."""
    return (w.get('outcome') in (None, 'in_progress')
            and w.get('state') not in ('succeeded', 'completed', 'failed', 'cancelled', 'released', 'abandoned', 'stopped')
            and 'released' not in (w.get('stage'), w.get('terminalState'))
            and w.get('liveness') != 'exited')


def brief_refs(spec):
    """(repo or '', number) refs a brief is about: its first Refs line and the PRs on its Role line.
    Later Refs lines name parents (an epic, a spec issue) that many briefs share, so they are left out."""
    refs, seen_refs = [], False
    for line in (spec or '').splitlines():
        if re.match(r'^\s*Refs\b', line) and not seen_refs:
            seen_refs = True
            refs += REF_RE.findall(line)
        elif re.match(r'^\s*Role\b', line):
            refs += REF_RE.findall(line) + [('', n) for n in re.findall(r'\bPRs?\s+(\d+)\b', line)]
    return refs


def worker_numbers(w, task):
    """(repo name or '', numbers) a worker is on: its task title, brief_refs of its brief, its worktree."""
    nums = {int(n) for _, n in REF_RE.findall(task.get('title') or '')}
    nums |= {int(n) for _, n in brief_refs(task.get('spec'))}
    ws = str(w.get('workspace') or '')
    base = ws.rstrip('/').rsplit('/', 1)[-1]
    m = re.search(r'(\d+)$', base)
    if m:
        nums.add(int(m.group(1)))
    repo = re.search(r'/workspaces/([^/]+)/', ws)
    return (repo.group(1) if repo else ''), nums


def pr_keys(pr):
    keys = {pr['number']}
    keys |= {int(n) for n in re.findall(r'#(\d+)', ' '.join(CLOSING_RE.findall(pr.get('body') or '')))}
    m = re.search(r'issue-(\d+)', pr.get('headRefName') or '')
    if m:
        keys.add(int(m.group(1)))
    return keys


def is_verifier(w, task):
    """A qa-sdet worker: by its task title, a `Role: qa-sdet` brief line, or a verify-* worktree.
    A finished worker's task may have left the dispatched list, so its brief can be empty."""
    base = str(w.get('workspace') or '').rstrip('/').rsplit('/', 1)[-1]
    return ('qa-sdet' in (task.get('title') or '') or bool(QA_ROLE_RE.search(task.get('spec') or ''))
            or base.startswith('verify-'))


def owners(repo, pr, workers_rows, task_map, live):
    """Dispatch ids of workers that own this PR (verifiers do not own one)."""
    name = repo.split('/')[-1]
    found = []
    for w in workers_rows:
        if '_unreadable_host' in w or worker_live(w) != live:
            continue
        task = task_map.get(w.get('taskId')) or {}
        if is_verifier(w, task):
            continue
        wrepo, nums = worker_numbers(w, task)
        if wrepo and wrepo != name:
            continue
        if nums & pr_keys(pr):
            found.append(w['dispatchId'])
    return found


RANGE_RE = re.compile(r'#(\d+)\s+(?:through|to|-|\u2013)\s+#(\d+)\b', re.I)


def line_refs(line):
    """Refs on one line; "#a through #b" also covers every number between (up to 200)."""
    refs = REF_RE.findall(line)
    for a, b in RANGE_RE.findall(line):
        lo, hi = int(a), int(b)
        if 0 < hi - lo <= 200:
            refs += [('', str(n)) for n in range(lo + 1, hi)]
    return refs


def blockers(body):
    refs, under = [], False
    for line in (body or '').splitlines():
        heading = BLOCKED_HEADING_RE.match(line)
        if heading:
            under = True
            refs += line_refs(heading.group(1))
            continue
        if HEADING_RE.match(line):
            under = False
            continue
        m = BLOCKED_LINE_RE.match(line)
        if m:
            refs += line_refs(m.group(1))
        elif under:
            refs += line_refs(line)
    return refs


# ---- checks ---------------------------------------------------------------------------------------------------
# Each check takes the snapshot and returns action lines. Ids match docs/agents/elon-mistakes.md.

def not_checked(check, err):
    return ['[%s] NOT CHECKED: %s' % (check, err)]


def open_numbers(snap, repo):
    """Open issue and PR numbers of a repo, or None when either list failed."""
    entry = snap['repos'].get(repo)
    if not entry or isinstance(entry['prs'], Unreadable) or isinstance(entry['issues'], Unreadable):
        return None
    return {p['number'] for p in entry['prs']} | {i['number'] for i in entry['issues']}


def each_pr(snap, check):
    for repo, entry in snap['repos'].items():
        if isinstance(entry['prs'], Unreadable):
            yield repo, None, entry['prs']
            continue
        for pr in entry['prs']:
            yield repo, pr, None


def orca_inputs(snap, check):
    for key in ('workers', 'tasks'):
        if isinstance(snap[key], Unreadable):
            return not_checked(check, snap[key])
    return [('[%s] NOT CHECKED: host %s worker list unreadable' % (check, w['_unreadable_host']))
            for w in snap['workers'] if '_unreadable_host' in w]


def check_m1(snap):
    """M1: every open PR has a live owner worker."""
    out = orca_inputs(snap, 'M1')
    if isinstance(snap['workers'], Unreadable) or isinstance(snap['tasks'], Unreadable):
        return out
    for repo, pr, err in each_pr(snap, 'M1'):
        if err:
            out += not_checked('M1', err)
        elif not owners(repo, pr, snap['workers'], snap['tasks'], live=True):
            try:
                out.append(orphan_line(repo, pr))
            except Unreadable as e:
                out += not_checked('M1', 'PR detail %s#%d (%s): %s; do not dispatch a PR owner until it reads'
                                   % (repo, pr['number'], pr.get('title', '')[:60], e))
    return out


def orphan_line(repo, pr):
    """A PR with no live owner: the owner's sign-off when ship.sh would wait for the owner, else ORPHAN (#2314).

    Known limit: a non-draft PR whose only gated path is under docs/intent/ stays ORPHAN; ship.sh decides it from the diff."""
    title = pr.get('title', '')[:60]
    detail = pr_detail(repo, pr['number'])
    kinds = gate_kinds([f['path'] for f in detail['files']])
    if 'owner' in kinds or (detail['isDraft'] and 'protected' in kinds):
        return ("[W4] owner sign-off: %s#%d (%s) waits for the owner's signature since opened %s; ask the owner once, "
                'citing any recorded owner decision first (owner-decisions.sh)' % (repo, pr['number'], title, detail['createdAt']))
    if repo == 'mingster/dotfiles' and not detail['isDraft']:
        fw = fleet_watch()
        if fw.pr_verdict_valid_for_head(detail) and fw.pr_checks_all_success(detail) and not fw.review_failed_at_head(detail):
            return '[W4] owner merge: %s#%d ready to merge' % (repo, pr['number'])
    return '[M1] ORPHAN PR %s#%d (%s): no live owner worker; dispatch a fullstack-dev PR owner' % (repo, pr['number'], title)


def pr_detail(repo, n):
    """gh pr view files, isDraft, createdAt, headRefOid, comments and statusCheckRollup, or Unreadable for any answer
    short of all six (gh returns at most 100 files)."""
    where = 'gh pr view %s#%d' % (repo, n)
    d = run_json(['gh', 'pr', 'view', str(n), '-R', repo, '--json', 'files,isDraft,createdAt,headRefOid,comments,statusCheckRollup'])
    if not isinstance(d, dict) or not isinstance(d.get('files'), list):
        raise Unreadable('%s: no files list' % where)
    if len(d['files']) >= 100:
        raise Unreadable('%s: %d files, list may be cut off' % (where, len(d['files'])))
    if not all(isinstance(f, dict) and isinstance(f.get('path'), str) and f['path'] for f in d['files']):
        raise Unreadable('%s: a files entry has no path' % where)
    if not isinstance(d.get('isDraft'), bool):
        raise Unreadable('%s: no isDraft' % where)
    if not isinstance(d.get('createdAt'), str) or not d['createdAt']:
        raise Unreadable('%s: no createdAt' % where)
    if not isinstance(d.get('headRefOid'), str) or not re.fullmatch(r'[0-9a-f]{40}', d['headRefOid']):
        raise Unreadable('%s: no 40 hex headRefOid' % where)
    if not isinstance(d.get('comments'), list) or not all(isinstance(c, dict) and isinstance(c.get('body'), str) for c in d['comments']):
        raise Unreadable('%s: a comment has no body' % where)
    checks = d.get('statusCheckRollup')
    if not isinstance(checks, list) or not all(
            isinstance(c, dict) and (isinstance(c.get('conclusion'), str) or isinstance(c.get('state'), str)) for c in checks):
        raise Unreadable('%s: a statusCheckRollup entry has no conclusion or state' % where)
    return d


GATE_SCRIPT = ('. "$1" || exit 3; declare -F owner_only_path protected_path >/dev/null || exit 3; shift; for p in "$@"; do if owner_only_path "$p"; then echo owner; '
               'elif protected_path "$p"; then echo protected; fi; done')


def gate_kinds(paths):
    """The gate kinds (owner, protected) among paths, as script/lib/protected-paths.sh decides them."""
    cmd = ['bash', '-c', GATE_SCRIPT, 'gate', str(HERE / 'lib/protected-paths.sh')] + paths
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=30, check=False)
    except (OSError, subprocess.SubprocessError) as e:
        raise Unreadable('protected-paths.sh: %s' % e) from e
    if out.returncode != 0:
        raise Unreadable('protected-paths.sh exit %d: %s' % (out.returncode, out.stderr.strip()[:200]))
    kinds = set(out.stdout.splitlines())
    if not kinds <= {'owner', 'protected'}:
        raise Unreadable('protected-paths.sh: unexpected output %r' % out.stdout[:200])
    return kinds


def check_m2(snap):
    """M2: a finished, unreleased worker that owns an open PR is not released before the PR has a new owner."""
    if isinstance(snap['workers'], Unreadable) or isinstance(snap['tasks'], Unreadable):
        return not_checked('M2', snap['workers'] if isinstance(snap['workers'], Unreadable) else snap['tasks'])
    out = []
    for repo, pr, err in each_pr(snap, 'M2'):
        if err:
            out += not_checked('M2', err)
            continue
        if owners(repo, pr, snap['workers'], snap['tasks'], live=True):
            continue
        for dispatch in owners(repo, pr, snap['workers'], snap['tasks'], live=False):
            out.append('[M2] do not release %s yet: it owns open PR %s#%d; hand the PR to a live owner first'
                       % (dispatch, repo, pr['number']))
    return out


def check_m3(snap):
    """M3: an issue waiting on a vendor (`Waiting on: <sender> since <date>`) gets a mailbox search each tick."""
    out = []
    for (repo, number), mail in sorted(snap['mail'].items()):
        if isinstance(mail, Unreadable):
            out += not_checked('M3', '%s#%d mailbox: %s' % (repo, number, mail))
        elif mail:
            out.append('[M3] %s#%d waits on a vendor and the mailbox has %d match(es): %s; read them and update the issue'
                       % (repo, number, len(mail), ' | '.join(mail[:3])[:300]))
    return out


def check_m4(snap):
    """M4: ready-for-agent issues with an open blocker; blocked issues whose blockers all closed."""
    out = []
    for repo, entry in snap['repos'].items():
        opened = open_numbers(snap, repo)
        if opened is None:
            out += not_checked('M4', '%s issue or PR list unreadable' % repo)
            continue
        for issue in entry['issues']:
            refs = blockers(issue.get('body'))
            local = [int(n) for r, n in refs if not r or r == repo]
            if not local or len(local) != len(refs):
                continue
            labels = label_names(issue)
            still = sorted(n for n in local if n in opened)
            if 'ready-for-agent' in labels and still:
                out.append('[M4] %s#%d is ready-for-agent but waits on open #%s; do not start it until they close'
                           % (repo, issue['number'], ', #'.join(map(str, still))))
            elif 'blocked' in labels and not still:
                out.append('[M4] %s#%d is labeled blocked but every blocker closed; relabel it ready-for-agent'
                           % (repo, issue['number']))
    return out


def check_m5(snap):
    """M5: each live brief's Refs line and every PR number on its Role line exist and are open."""
    if isinstance(snap['workers'], Unreadable) or isinstance(snap['tasks'], Unreadable):
        return not_checked('M5', snap['workers'] if isinstance(snap['workers'], Unreadable) else snap['tasks'])
    out = []
    for w in snap['workers']:
        if '_unreadable_host' in w or not worker_live(w):
            continue
        for repo, num in brief_refs((snap['tasks'].get(w.get('taskId')) or {}).get('spec')):
            pool = [repo] if repo else list(snap['repos'])
            known = [open_numbers(snap, r) for r in pool if r in snap['repos']]
            if not known or any(k is None for k in known):
                continue
            if not any(int(num) in k for k in known):
                out.append('[M5] brief of %s names #%s, which is closed or missing%s; stop it and resend a fixed brief'
                           % (w['dispatchId'], num, ' in ' + repo if repo else ''))
    return out


def check_m6(snap):
    """M6: the inbox waiter (`orchestration check --run <run> --wait`) runs."""
    if snap['waiter']:
        return []
    return ['[M6] no inbox waiter for %s; arm one: orca orchestration check --run %s --wait --timeout-ms 3600000'
            % (snap['run'], snap['run'])]


def check_m7(snap):
    """M7: the newest Review and the newest Verdict at the PR's head; a FAIL in either names the owner to tell."""
    out = []
    workers_ok = not isinstance(snap['workers'], Unreadable) and not isinstance(snap['tasks'], Unreadable)
    for repo, pr, err in each_pr(snap, 'M7'):
        if err:
            out += not_checked('M7', err)
            continue
        latest = {}
        for c in pr.get('comments') or []:
            m = RECEIPT_RE.match((c.get('body') or '').split('\n', 1)[0].strip())
            if m and m.group(3) == pr.get('headRefOid'):
                latest[m.group(1)] = m
        for kind in ('Review', 'Verdict'):
            m = latest.get(kind)
            if not m or m.group(2) != 'FAIL':
                continue
            who = owners(repo, pr, snap['workers'], snap['tasks'], live=True) if workers_ok else []
            tell = 'send the defect to %s' % ', '.join(who) if who else 'no live owner: dispatch one with the defect'
            out.append('[M7] %s#%d latest receipt is "%s"; %s' % (repo, pr['number'], m.group(0), tell))
    return out


def fleet_watch():
    """fleet-watch.py as a module, so the queue key and eligibility are the ones it starts issues with (#1791)."""
    try:
        spec = importlib.util.spec_from_file_location('fleet_watch', HERE / 'fleet-watch.py')
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    except Exception as e:  # any import failure means the queue cannot be read
        raise Unreadable('fleet-watch.py: %s' % e) from e


def open_pr_keys(snap, repo):
    entry = snap['repos'].get(repo) or {}
    return set().union(*[pr_keys(pr) for pr in entry.get('prs') or []]) if not isinstance(entry.get('prs'), Unreadable) else set()


def live_numbers(snap):
    """(repo name, number) pairs live workers are on."""
    pairs = set()
    for w in snap['workers']:
        if '_unreadable_host' in w or not worker_live(w):
            continue
        wrepo, nums = worker_numbers(w, snap['tasks'].get(w.get('taskId')) or {})
        pairs |= {(wrepo, n) for n in nums}
    return pairs


def ready_queue(snap):
    """(repo, issue) fleet-watch would start, in its queue order: eligible, no open blocker, no open PR, no live
    worker. Raises Unreadable when a list or fleet-watch.py cannot be read."""
    fw = fleet_watch()
    busy = live_numbers(snap)
    rows = []
    for repo, entry in snap['repos'].items():
        opened = open_numbers(snap, repo)
        if opened is None:
            raise Unreadable('%s issue or PR list unreadable' % repo)
        name = repo.split('/')[-1]
        prs = open_pr_keys(snap, repo)
        for issue in entry['issues']:
            n = issue['number']
            if (not fw.issue_scan_eligible(issue) or n in prs or (name, n) in busy or ('', n) in busy
                    or any((not r or r == repo) and int(b) in opened for r, b in blockers(issue.get('body')))):
                continue
            rows.append((repo, issue))
    return sorted(rows, key=lambda pair: fw.issue_scan_queue_key(*pair, snap['config'], list(snap['repos'])))


def next_issue_text(snap, queue=None):
    try:
        queue = ready_queue(snap) if queue is None else queue
    except Unreadable as e:
        return 'next issue NOT CHECKED: %s' % e
    if not queue:
        return 'no ready issue in the queue'
    repo, issue = queue[0]
    return 'next by the fleet-watch queue key: %s#%d; fleet-watch starts it, never hand pick one' % (repo, issue['number'])


def worker_role(task):
    """The role a worker runs: the last `|` part of its task title, else the first word of its brief's role line."""
    title = task.get('title') or ''
    if '|' in title:
        return title.rsplit('|', 1)[-1].strip()
    m = re.search(r'^\s*(?:Worker role|Role):\s*([\w-]+)', task.get('spec') or '', re.M)
    return m.group(1) if m else ''


def check_m8(snap):
    """M8: a live worker on a ready issue that fleet-watch did not start (team.md: a ready issue is never hand dispatched).
    Both start paths take ready-for-agent off, so a ready issue is one labeled ready-for-agent or status:進行中 with no
    open PR, whose route role matches the worker's. Started by fleet-watch means its dispatch is in own_dispatches."""
    for key in ('workers', 'tasks', 'state'):
        if isinstance(snap[key], Unreadable):
            return not_checked('M8', snap[key])
    own = snap['state'].get('own_dispatches') or {}
    try:
        fw = fleet_watch()
    except Unreadable as e:
        return not_checked('M8', e)
    hits = []
    for repo, entry in snap['repos'].items():
        if isinstance(entry['issues'], Unreadable) or isinstance(entry['prs'], Unreadable):
            continue  # M1 and M4 already print NOT CHECKED for this repo
        name = repo.split('/')[-1]
        prs = open_pr_keys(snap, repo)
        ready = {i['number']: i for i in entry['issues']
                 if label_names(i) & {'ready-for-agent', 'status:進行中'} and i['number'] not in prs
                 and not label_names(i) & fw.MANUAL_DISPATCH_ROLE_LABELS}  # those are hand dispatched (#3045)
        for w in snap['workers']:
            if '_unreadable_host' in w or not worker_live(w) or w['dispatchId'] in own or w.get('follow_up_of_dispatch_id'):
                continue
            task = snap['tasks'].get(w.get('taskId')) or {}
            if is_verifier(w, task) or re.search(r'^\s*Type:\s*(?:rework|verify)\b', task.get('spec') or '', re.M):
                continue
            wrepo, nums = worker_numbers(w, task)
            if wrepo and wrepo != name:
                continue
            role = worker_role(task).removesuffix('-small')
            for n in sorted(nums & set(ready)):
                route = (fw.issue_scan_route(ready[n]) or ('fullstack-dev',))[0].removesuffix('-small')
                if not role or role == route:
                    hits.append('[M8] %s runs ready issue %s#%d, which fleet-watch did not start; a ready issue is '
                                'never hand dispatched (team.md); log it in elon-mistakes.md' % (w['dispatchId'], repo, n))
    if hits:
        hits.append('[M8] %s' % next_issue_text(snap))
    return hits


def check_fleet_watch(snap):
    """W1: the Orca automation fleet-watch is enabled and finished a real pass in the last 10 minutes."""
    why = snap['fleet_watch']
    if why is None:
        return []
    if why == 'stale':
        return ['[W1] Orca automation fleet-watch finished no real pass (pass ok) in the last 10 minutes; read '
                '~/.orca/logs/fleet-watch.log (coordinator-operations.md)']
    return ['[W1] Orca automation fleet-watch is %s; enable it in Orca Automations or run '
            'script/install-fleet-automations.sh --install (coordinator-operations.md)' % why]


def check_watch(snap):
    """W2: worker-watch.sh flags no stalled, idle or blocked worker."""
    if isinstance(snap['watch'], Unreadable):
        return not_checked('W2', snap['watch'])
    out = []
    for d, h, v in snap['watch']:
        if d == 'CONFLICTING_PR':  # worker-watch.sh: CONFLICTING_PR <repo>#<pr> <branch> (#2938)
            out.append('[W2] PR %s (%s) has merge conflicts; tell its builder to merge origin/main now' % (h, v[:120]))
        elif v.startswith('UNKNOWN_COVERAGE'):
            out += not_checked('W2', 'worker %s screen unreadable' % d)
        elif not v.startswith('OK'):
            out.append('[W2] worker %s is %s; act on it per pstack poteto-mode/playbooks/autopilot-full.md (or babysit.md)' % (d, v[:160]))
    return out


def check_supply(snap):
    """W3: live workers under work_order.target_workers. Say why, from what fleet-watch recorded (#2260).

    The tick works out no reason itself: fleet-watch writes issue_scan_skips and issue_scan_stop, this only reads them.
    A seat with no ready issue is not a start problem: it points to idle_seats_mean_grill (#2212)."""
    if isinstance(snap['workers'], Unreadable):
        return not_checked('W3', snap['workers'])
    try:
        fw = fleet_watch()
    except Unreadable as e:
        return not_checked('W3', e)
    order = fw.work_order_settings(snap['config'])  # the 12 / 18 defaults when the block is missing (#2695)
    target = order[1] if order else None
    listed = sum(1 for w in snap['workers'] if '_unreadable_host' not in w and worker_live(w))
    real = snap.get('real_live')
    live = listed if real is None else real
    if not isinstance(target, int) or live >= target:
        return []
    note = '' if real is None or real == listed else ' (Orca lists %d)' % listed
    if isinstance(snap['tasks'], Unreadable):
        return not_checked('W3', snap['tasks'])
    if isinstance(snap['state'], Unreadable):
        return not_checked('W3', snap['state'])
    for repo, entry in snap['repos'].items():
        if isinstance(entry['issues'], Unreadable):
            return not_checked('W3', entry['issues'])
    head = '[W3] underfill: %d live of %d target%s' % (live, target, note)
    if snap['fleet_watch'] is not None:
        return ['\n'.join([head] + not_checked('W3', 'fleet-watch finished no recent pass, so its recorded reasons are stale'))]
    now = snap['now']

    def fresh(row):
        return isinstance(row, dict) and now - float(row.get('at') or 0) <= fw.ISSUE_DEFER_GAP_SECONDS

    stop = snap['state'].get('issue_scan_stop')
    stopped = fresh(stop)
    book = snap['state'].get('issue_scan_skips')
    book = book if isinstance(book, dict) else {}
    busy = live_numbers(snap)
    lines, ready = [], 0
    if stopped:
        lines.append('fleet-watch stopped the issue scan: %s' % (stop.get('reason') or 'unknown'))
    for repo, entry in snap['repos'].items():
        recorded = book.get(repo) if isinstance(book.get(repo), dict) else {}
        for issue in entry['issues']:
            n = issue['number']
            if fw.issue_needs_hand_dispatch(issue):
                continue  # check_hand_dispatch prints it
            labels = label_names(issue)
            is_ready = 'ready-for-agent' in labels and not labels & fw.ISSUE_HOLD_LABELS
            ready += is_ready
            if (repo.split('/')[-1], n) in busy or ('', n) in busy:
                continue
            row = recorded.get(str(n))
            if fresh(row):
                lines.append('%s#%d: %s' % (repo, n, row.get('reason') or 'unknown'))
            elif is_ready and not stopped:
                lines.append('%s#%d: not examined by fleet-watch yet (no recorded reason)' % (repo, n))
    if not ready:
        lines.append('no ready-for-agent issue: run idle_seats_mean_grill (start architect-pm to brief or unblock issues)')
    if not lines:
        return [head + '; every ready-for-agent issue has a live worker']
    return ['\n'.join([head] + ['     ' + line for line in lines])]


def check_hand_dispatch(snap):
    """W4: a ready role:muggle issue nobody is walking yet. Only the coordinator starts it (#3045)."""
    if isinstance(snap['workers'], Unreadable):
        return not_checked('W4', snap['workers'])
    if isinstance(snap['tasks'], Unreadable):
        return not_checked('W4', snap['tasks'])
    try:
        fw = fleet_watch()
    except Unreadable as e:
        return not_checked('W4', e)
    busy = live_numbers(snap)
    out = []
    for repo, entry in snap['repos'].items():
        opened = open_numbers(snap, repo)
        if opened is None:
            continue  # M4 already prints NOT CHECKED for this repo
        for issue in entry['issues']:
            n = issue['number']
            if (not fw.issue_needs_hand_dispatch(issue) or fw.issue_scan_blocked(issue)
                    or (repo.split('/')[-1], n) in busy or ('', n) in busy
                    or any((not r or r == repo) and int(b) in opened for r, b in blockers(issue.get('body')))):
                continue
            out.append('[W4] ' + fw.hand_dispatch_line(repo, n))
    return out


def check_open_pr_pileup(snap):
    """W3: active non-draft, non-owner-only open PRs over work_order.open_pr_ceiling or open_pr_age_sla_min (#3459)."""
    try:
        fw = fleet_watch()
    except Unreadable as e:
        return not_checked('W3', e)
    ceiling = fw.open_pr_ceiling(snap['config'])
    sla_min = fw.open_pr_age_sla_min(snap['config'])
    if (ceiling is None or ceiling == 0) and (sla_min is None or sla_min == 0):
        return []
    pr_repos = (
        (snap['config'].get('issue_scan') or {}).get('pr_repos')
        or (snap['config'].get('pr_watch') or {}).get('repos')
        or (snap['config'].get('issue_scan') or {}).get('repos')
        or list(snap['repos'])
    )
    if not pr_repos:
        return []
    unread = [
        repo for repo in pr_repos
        if repo not in snap['repos'] or isinstance(snap['repos'][repo].get('prs'), Unreadable)
    ]
    if unread:
        return not_checked('W3', 'open PR ceiling: %s PR list unreadable' % ', '.join(unread))
    listed = {repo: snap['repos'][repo]['prs'] for repo in pr_repos}
    workers_rows = None
    if not isinstance(snap.get('workers'), Unreadable):
        task_map = {} if isinstance(snap.get('tasks'), Unreadable) else (snap.get('tasks') or {})
        workers_rows = []
        for w in snap['workers']:
            if '_unreadable_host' in w:
                continue
            row = dict(w)
            if not row.get('title') and row.get('taskId') in task_map:
                row['title'] = (task_map[row['taskId']] or {}).get('title') or ''
            workers_rows.append(row)
    issues_by_repo = {
        repo: snap['repos'][repo].get('issues')
        for repo in pr_repos
        if isinstance(snap['repos'][repo].get('issues'), list)
    }
    labels_of, issue_of, issue_fetch = fw.build_pileup_issue_lookups(issues_by_repo, allow_live_fetch=False)

    state = None if isinstance(snap.get('state'), Unreadable) else snap.get('state')
    pileup = fw.evaluate_open_pr_pileup(
        listed,
        snap['config'],
        snap['now'],
        workers=workers_rows,
        state=state,
        issue_fetch=issue_fetch,
        issue_of=issue_of,
        labels_of=labels_of,
    )
    if pileup is None:
        return not_checked('W3', 'open PR ceiling: PR owner-only gate unreadable')
    line = fw.format_open_pr_pileup_line(pileup)
    return ['[W3] ' + line] if line else []


def backlog_floor_workers(snap, fw, repos):
    """Live worker rows enriched for fw.ready_supply, or (None, False) when workers or tasks are unreadable (#3485).

    Failing closed with (None, False) keeps every status:進行中 claim active so an unreadable worker list never
    raises the ready count."""
    workers = snap.get('workers')
    tasks = snap.get('tasks')
    if (workers is None or isinstance(workers, Unreadable) or isinstance(tasks, Unreadable)
            or any('_unreadable_host' in w for w in workers)):
        return None, False
    by_name = {}
    for repo in set(repos) | set(snap.get('repos') or ()):
        short = repo.split('/')[-1]
        by_name[short] = None if short in by_name else repo
    cfg = snap.get('config')
    merged_roots = config_repo_roots(cfg)
    if isinstance(cfg, dict):
        for block_name in ('issue_scan', 'babysit'):
            block = cfg.get(block_name)
            block_roots = block.get('repo_roots') if isinstance(block, dict) else None
            if isinstance(block_roots, dict):
                for repo_key, root_path in block_roots.items():
                    merged_roots.setdefault(repo_key, root_path)
    roots_cfg = {'babysit': {'repo_roots': merged_roots}}
    task_map = tasks or {}
    out = []
    for w in workers:
        if not worker_live(w):
            continue
        task = task_map.get(w.get('taskId')) or {}
        row = dict(w)
        title = task.get('title') or row.get('title') or ''
        if title and not row.get('_task_title'):
            row['_task_title'] = title
        spec = task.get('spec') or ''
        if spec and not row.get('_task_spec'):
            row['_task_spec'] = spec
        if not row.get('_repo'):
            full = fw.repo_for_worker(row, roots_cfg)
            if not full:
                ref_repos = [r for r, _ in brief_refs(spec) if r]
                full = ref_repos[0] if ref_repos else None
            if not full:
                wrepo, _ = worker_numbers(row, task)
                if wrepo:
                    full = by_name[wrepo] if wrepo in by_name else wrepo
            if full:
                row['_repo'] = full
        out.append(row)
    return out, True


def check_backlog_floor(snap):
    """W3: fewer unblocked ready issues than work_order.backlog_floor, by fleet-watch's own count and line (#2920, #3485)."""
    try:
        fw = fleet_watch()
    except Unreadable as e:
        return not_checked('W3', e)
    if not fw.backlog_floor(snap['config']):
        return []
    repos = (snap['config'].get('issue_scan') or {}).get('repos') or list(snap['repos'])
    opened = {repo: open_numbers(snap, repo) for repo in repos}
    unread = [repo for repo in repos if opened[repo] is None]
    if unread:
        return not_checked('W3', 'backlog floor: %s issue or PR list unreadable' % ', '.join(unread))
    rows = [(repo, issue) for repo in repos for issue in snap['repos'][repo]['issues']]
    claimed_by_repo = {
        repo: [issue for issue in snap['repos'][repo]['issues'] if fw.ISSUE_CLAIM_LABEL in label_names(issue)]
        for repo in repos
    }
    prs_by_repo = {repo: snap['repos'][repo]['prs'] for repo in repos}
    workers_rows, inventory_ok = backlog_floor_workers(snap, fw, repos)
    # A blocker in a repo this tick does not read counts as closed, as in ready_queue.
    supply = fw.ready_supply(
        rows,
        lambda repo, issue: any(int(n) in opened.get(r or repo, ()) for r, n in blockers(issue.get('body'))),
        claimed_by_repo=claimed_by_repo,
        prs_by_repo=prs_by_repo,
        config=snap['config'],
        workers=workers_rows,
        inventory_ok=inventory_ok,
    )
    line = fw.backlog_floor_line(snap['config'], supply)
    return ['[W3] ' + line] if line else []


def format_issue_numbers(numbers, limit=10):
    ordered = sorted(int(n) for n in numbers)
    shown = ', '.join('#%d' % n for n in ordered[:limit])
    return '%s (+%d more)' % (shown, len(ordered) - limit) if len(ordered) > limit else shown


def check_queues(snap):
    """W4: needs-triage and owner (or retired ready-for-human) issues waiting, split into ready-to-ask vs outside-party (#3485)."""
    out = []
    for repo, entry in snap['repos'].items():
        if isinstance(entry['issues'], Unreadable):
            out += not_checked('W4', entry['issues'])
            continue
        triage = sum(1 for i in entry['issues'] if 'needs-triage' in label_names(i))
        if triage:
            out.append('[W4] %s has %d needs-triage issue(s); triage them (architect-pm)' % (repo, triage))
        owner_ask, owner_wait = [], []
        for i in entry['issues']:
            if not (label_names(i) & {'owner', 'ready-for-human'}):
                continue
            if WAITING_RE.search(i.get('body') or ''):
                owner_wait.append(i['number'])
            else:
                owner_ask.append(i['number'])
        if owner_ask:
            out.append(
                '[W4] %s has %d owner issue(s) ready to ask (%s); ask now with a recommended option and arm the '
                '5 minute Autopilot timer in the same turn (reversible questions only)'
                % (repo, len(owner_ask), format_issue_numbers(owner_ask))
            )
        if owner_wait:
            out.append(
                '[W4] %s has %d owner issue(s) waiting on an outside party (%s); monitor the outside reply'
                % (repo, len(owner_wait), format_issue_numbers(owner_wait))
            )
    return out


def repo_numbers(snap, fw, repo):
    """Issue numbers live workers of this repo are on. A worker in another repo's checkout does not count."""
    name = repo.split('/')[-1]
    roots = {'babysit': {'repo_roots': config_repo_roots(snap.get('config'))}}
    nums = set()
    for w in snap['workers']:
        if '_unreadable_host' in w or not worker_live(w):
            continue
        task = snap['tasks'].get(w.get('taskId')) or {}
        wrepo, found = worker_numbers(w, task)
        # Outside ~/orca/workspaces the checkout folder names the repo. No workspace at all stays unknown.
        wrepo = wrepo or str(w.get('workspace') or '').rstrip('/').rsplit('/', 1)[-1].split('::')[-1]
        full = fw.repo_for_worker(w, roots)  # owner/name tells apart a same-named repo of another owner
        if full.lower() != repo.lower() if full else wrepo not in ('', name):
            continue
        # A slice brief names its parent on a later Refs line, which brief_refs leaves out on purpose.
        nums |= found | {int(n) for line in (task.get('spec') or '').splitlines() if re.match(r'\s*Refs\b', line)
                         for r, n in REF_RE.findall(line) if r in ('', repo)}
    return nums


def check_tracking(snap):
    """W4: a tracking epic with no live worker and no open PR on it or its slices (#2434)."""
    for key in ('workers', 'tasks'):
        if isinstance(snap[key], Unreadable):
            return not_checked('W4', snap[key])
    try:
        fw = fleet_watch()
    except Unreadable as e:
        return not_checked('W4', e)
    out = []
    for repo, entry in snap['repos'].items():
        if isinstance(entry['issues'], Unreadable) or isinstance(entry['prs'], Unreadable):
            out += not_checked('W4', '%s issue or PR list unreadable' % repo)
            continue
        busy = repo_numbers(snap, fw, repo)
        out += ['[W4] %s' % fw.idle_tracking_epic_line(repo, n)
                for n in fw.idle_tracking_epics(repo, entry['issues'], entry['prs'], busy.__contains__)]
    return out


def check_asks(snap):
    """W5: worker questions and escalations nobody answered for 15 minutes (fleet-watch state, open_asks)."""
    if isinstance(snap['state'], Unreadable):
        return not_checked('W5', snap['state'])
    if snap['fleet_watch'] is not None:
        return not_checked('W5', 'fleet-watch finished no recent pass, so its ask book is stale')
    live = None
    if not isinstance(snap['workers'], Unreadable):
        live = {w['dispatchId'] for w in snap['workers'] if '_unreadable_host' not in w and worker_live(w)}
    out = []
    for mid, row in sorted((snap['state'].get('open_asks') or {}).items()):
        if row.get('answered') or snap['now'] - row.get('at', snap['now']) < ASK_SECONDS:
            continue
        if live is not None and row.get('dispatch') not in live:
            continue
        out.append('[W5] unanswered ask %s from %s for %d minutes; answer it with orca-reply.sh'
                   % (mid, row.get('dispatch'), (snap['now'] - row['at']) // 60))
    return out + brief_lint_asks(snap)


LINT_SKIPS = (  # recorded skip reason prefix -> the W5 line after "<repo>#<n> " (#2310)
    ('brief_lint_comment_failed: missing ',
     'issue body fails brief-lint: missing %s; the lint comment did not post, fleet-watch retries each pass'),
    ('brief_lint_tool_failed', 'brief-lint did not run on the issue body; fleet-watch retries each pass'),
    ('brief_lint: start brief missing ',
     'start brief from the newest Acceptance comment fails brief-lint: missing %s; start architect-pm to fix that comment'),
)


def brief_lint_asks(snap):
    """W5 lint lines (#2310): fleet-watch's settle_body_lint owns issue_scan_lint_fix, this only reads it and the
    recent brief-lint skip reasons. The caller already checked the state is readable and from a recent pass."""
    try:
        gap = fleet_watch().ISSUE_DEFER_GAP_SECONDS
    except Unreadable as e:
        return not_checked('W5', e)
    out = []
    fixes = snap['state'].get('issue_scan_lint_fix')
    for repo, entries in sorted((fixes if isinstance(fixes, dict) else {}).items()):
        for n, entry in sorted((entries if isinstance(entries, dict) else {}).items(), key=lambda kv: int(kv[0])):
            parts = ' and '.join((entry or {}).get('parts') or []) or 'unknown'
            out.append('[W5] %s#%s issue body fails brief-lint: missing %s; the lint comment is on the issue; '
                       'start architect-pm to fix the body' % (repo, n, parts))
    skips = snap['state'].get('issue_scan_skips')
    for repo, rows in sorted((skips if isinstance(skips, dict) else {}).items()):
        for n, row in sorted((rows if isinstance(rows, dict) else {}).items(), key=lambda kv: int(kv[0])):
            if not isinstance(row, dict) or snap['now'] - float(row.get('at') or 0) > gap:
                continue
            reason = row.get('reason') or ''
            for prefix, line in LINT_SKIPS:
                if reason.startswith(prefix):
                    rest = reason[len(prefix):]
                    out.append('[W5] %s#%s %s' % (repo, n, line % rest if '%s' in line else line))
                    break
    return out


HEAVY_STATE_SECONDS = 15 * 60  # the report is written each pass; three missed passes is stale
ORPHAN_CLEANUP = {
    'sim': 'xcrun simctl shutdown %s',
    'emu': 'kill %s',
    'dev': 'kill %s',
}


def check_heavy(snap):
    """H1: every running heavy job (host, worker, kind, minutes) and every orphan, with the command that cleans it up (#2068).

    A heavy job is a build, full tsc, Playwright or regression run, an iOS test run or an emulator. An orphan is a booted
    simulator or emulator, or a dev server, that no live worker owns. fleet-watch writes both lists into its state each pass."""
    if isinstance(snap['state'], Unreadable):
        return not_checked('H1', snap['state'])
    if snap['fleet_watch'] is not None:
        return not_checked('H1', 'fleet-watch finished no recent pass, so its heavy job report is stale')
    report = snap['state'].get('heavy_jobs')
    if not isinstance(report, dict) or snap['now'] - report.get('at', 0) > HEAVY_STATE_SECONDS:
        return not_checked('H1', 'fleet-watch wrote no heavy job report in the last %d minutes' % (HEAVY_STATE_SECONDS // 60))
    out = []
    for host in report.get('unread') or []:
        out += not_checked('H1', 'host %s heavy jobs unreadable' % host)
    for host, entry in sorted((report.get('hosts') or {}).items()):
        for job in entry.get('jobs') or []:
            out.append('[H1] heavy job on %s: %s runs %s for %d minutes; the coordinator watches it until it ends, '
                       'nothing to clean up unless it is stuck (stop it with worker-stop or kill its pid)'
                       % (host, job.get('worker'), job.get('kind'), job.get('minutes', 0)))
        for orphan in entry.get('orphans') or []:
            clean = ORPHAN_CLEANUP.get(orphan.get('type'), 'kill %s') % orphan.get('id')
            out.append('[H1] orphan %s %s on %s, up %d minutes, no live worker owns it; clean it up on that host with: %s'
                       % ({'sim': 'simulator', 'emu': 'emulator', 'dev': 'dev server'}.get(orphan.get('type'), 'process'),
                          orphan.get('name'), host, orphan.get('minutes', 0), clean))
    return out


PANE_CLOSE = 'bash ~/.claude/skills/orca-team/worker-pane-close.sh'


def check_cleanup(snap):
    """Finished workers still holding a terminal, and muggle folders nobody is in, on every host (#3004).
    A worker M2 says to keep gets no release line, and none is printed while M2 cannot be checked."""
    if isinstance(snap['cleanup'], Unreadable):
        return not_checked('cleanup', snap['cleanup'])
    m2 = check_m2(snap)
    keep = set(' '.join(m2).split())
    m2_unread = any('NOT CHECKED' in line for line in m2)
    out = []
    for kind, host, *what in snap['cleanup']:
        env = ''.join(' ' + shlex.quote(a) for a in on_host(host))
        if kind == 'unread':
            out += not_checked('cleanup', 'host %s %s' % (host, what[0]))
        elif kind == 'hide':
            out.append('[cleanup] muggle folder %s on %s has no worker and is still in the sidebar; hide it: '
                       'orca repo hide --repo %s%s' % (what[1], host, what[0], env))
        elif not m2_unread and what[0] not in keep:
            out.append('[cleanup] finished worker %s on %s still holds its terminal; release it: %s --release %s%s'
                       % (what[0], host, PANE_CLOSE, what[0], env))
    return out


def check_github_budget(snap):
    """R13 (#3180): report when core GitHub API rate_limit < 500 paused non-essential gh scans."""
    return [GITHUB_BUDGET_LOG] if snap.get('github_budget_paused') else []


CHECKS = (check_github_budget, check_fleet_watch, check_m6, check_watch, check_asks, check_m1, check_m2, check_cleanup, check_m7, check_m5,
          check_m4, check_m8, check_m3, check_heavy, check_supply, check_open_pr_pileup, check_backlog_floor, check_queues, check_tracking,
          check_hand_dispatch)


def main(argv):
    p = argparse.ArgumentParser(prog='elon-tick.sh', description='One read only coordinator tick (#1790).')
    p.add_argument('--run', required=True)
    p.add_argument('--config', default=os.environ.get('FLEET_WATCH_CONFIG')
                   or str(Path.home() / '.claude/state/fleet-watch-elon.json'))
    p.add_argument('--state', default=os.environ.get('FLEET_WATCH_STATE'))
    p.add_argument('--sweep-plan', action='store_true', help='print the worker-pane-close.sh --sweep-settled plan only')
    args = p.parse_args(argv)
    if args.sweep_plan:
        try:
            plan = cleanup_plan(args.run, workers(args.run))
        except Unreadable as e:
            print('elon-tick: %s' % e, file=sys.stderr)
            return 1
        for row in plan:
            print('\t'.join(' '.join(str(field).split()) for field in row))
        return 0
    if not args.state:
        args.state = str(Path.home() / '.local/state/agent-team/fleet-watch.state.json')
    try:
        config = read_json(args.config)
    except Unreadable as e:
        print('elon-tick: cannot read config: %s' % e, file=sys.stderr)
        return 2
    snap = gather(args, config)
    actions = [line for check in CHECKS for line in check(snap)]
    if not actions:
        print('OK nothing to do')
        return 0
    for i, line in enumerate(actions, 1):
        print('%d. ACTION %s' % (i, line))
    return 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
