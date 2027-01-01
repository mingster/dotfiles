"""elon-tick.py cleanup check (#3004): which finished workers and muggle folders it names, and which it never does.
The rest of the tick is tested in elon-tick.test.sh."""
import argparse
import contextlib
import importlib.util
import io
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent.parent
spec = importlib.util.spec_from_file_location('elon_tick', ROOT / 'script' / 'elon-tick.py')
tick = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tick)

state_spec = importlib.util.spec_from_file_location('issue_state', ROOT / 'script' / 'issue_state.py')
issue_state = importlib.util.module_from_spec(state_spec)
state_spec.loader.exec_module(issue_state)

RELEASE = 'bash ~/.claude/skills/orca-team/worker-pane-close.sh --release '


class FakeOrca:
    """Answers the reads the cleanup check makes. Any other verb fails the test, so a write cannot slip in."""

    def __init__(self):
        self.envs, self.runs, self.host_runs = [], {'run_t': 'term_coord'}, {}  # host_runs: Runs only a paired host lists
        self.rows, self.repos, self.spaces, self.terminals = {}, {}, {}, {}
        self.down, self.truncated, self.keyless = set(), set(), set()

    def worker(self, did, state='succeeded', terminal_state='retained', host='coordinator', run='run_t', **over):
        row = {'dispatchId': did, 'taskId': 't_' + did, 'state': state, 'outcome': state, 'liveness': 'exited',
               'terminal': 'term_' + did, 'terminalState': terminal_state, 'workspace': 'repo::/w/' + did}
        extra = {'reason': 'user_requested', 'owned': 'owned', 'activity': 'unknown'}
        extra.update({k: over.pop(k) for k in list(over) if k in extra})
        row.update(over)
        self.rows.setdefault((run, host), []).append((row, extra))
        if run not in self.host_runs.get(host, {}):
            self.runs.setdefault(run, 'term_coord_' + run)

    def folder(self, rid, path, host='coordinator', kind='folder', space=(), **over):
        self.repos.setdefault(host, []).append(dict({'id': rid, 'path': path, 'kind': kind}, **over))
        if space is not None:
            row = {'repoId': rid, 'path': path, 'status': 'inactive', 'liveTerminalCount': 0,
                   'unverifiableTerminalCount': 0, 'hasAttachedPty': False}
            self.spaces.setdefault(host, []).append(dict(row, **dict(space)))

    def __call__(self, *args):
        flag = {a: args[i + 1] for i, a in enumerate(args[:-1]) if a.startswith('--')}
        host = flag.get('--on') or flag.get('--environment') or 'coordinator'
        verb = ' '.join(args[:2])
        if (verb, host) in self.down or (verb, host, flag.get('--run')) in self.down:
            raise tick.Unreadable('orca %s: down' % verb)
        if (verb, host) in self.keyless:
            return {}
        if verb == 'environment list':
            return {'environments': [{'name': e} for e in self.envs]}
        if verb == 'orchestration run-list':
            return {'runs': [{'id': r, 'coordinator_handle': c} for r, c in
                             (self.runs if host == 'coordinator' else self.host_runs.get(host, {})).items()]}
        if verb == 'orchestration worker-list':
            rows = self.rows.get((flag['--run'], host), [])
            rows = [(r, x) for r, x in rows if flag.get('--terminal-state') in (None, r['terminalState'])]
            if '--full' not in args:
                return {'workers': [r for r, _ in rows]}
            return {'workers': [{
                'dispatchId': r['dispatchId'], 'workerState': r['state'], 'dispatchStatus': r['state'],
                'resource': {'ownershipState': x['owned'], 'retainedReason': x['reason'], 'terminalHandle': r['terminal']},
                'projection': {'stage': {'activity': x['activity']}}} for r, x in rows]}
        if verb == 'repo list':
            return {'repos': self.repos.get(host, [])}
        if verb == 'worktree ps':
            return {'worktrees': self.spaces.get(host, []), 'truncated': host in self.truncated}
        if verb == 'terminal list':
            return {'terminals': [{'handle': h} for h in self.terminals.get(host, [])], 'truncated': False}
        raise AssertionError('elon-tick called orca ' + ' '.join(args))


class CleanupCheck(unittest.TestCase):
    def setUp(self):
        self.orca = FakeOrca()
        for p in (patch.object(tick, 'orca', self.orca),
                  patch.dict('os.environ', {'ORCA_TERMINAL_HANDLE': 'term_me'})):
            p.start()
            self.addCleanup(p.stop)

    def lines(self, prs=(), tasks=None):
        try:
            rows = tick.workers('run_t')
            plan = tick.cleanup_plan('run_t', rows)
        except tick.Unreadable as e:
            rows, plan = [], e
        return tick.check_cleanup({'cleanup': plan, 'workers': rows, 'tasks': tasks or {},
                                   'repos': {'o/proj': {'prs': prs, 'issues': []}}})

    def test_every_settled_state_on_the_coordinator_gets_a_release_line(self):
        for state in ('succeeded', 'failed', 'cancelled', 'completed'):
            self.orca.worker('ctx_' + state, state)
        out = self.lines()
        self.assertEqual(len(out), 4)
        for state in ('succeeded', 'failed', 'cancelled', 'completed'):
            self.assertTrue(any(line.endswith(RELEASE + 'ctx_' + state) for line in out), out)

    def test_paired_host_lines_name_the_host(self):
        self.orca.envs = ['blue']
        self.orca.worker('ctx_far', host='blue')
        self.orca.folder('f1', '/tmp/muggle-1', host='blue')
        out = self.lines()
        self.assertEqual(len(out), 2)
        self.assertTrue(out[0].endswith(RELEASE + 'ctx_far --environment blue'), out)
        self.assertTrue(out[1].endswith('orca repo hide --repo f1 --environment blue'), out)

    def test_unsettled_or_released_workers_are_never_named(self):
        for state in ('ready', 'running', 'starting', 'working', 'stop_unknown'):
            self.orca.worker('ctx_' + state, state)
        self.orca.worker('ctx_active', terminal_state='active')
        self.orca.worker('ctx_reclaimable', terminal_state='reclaimable')
        self.assertEqual(self.lines(), [])

    def test_a_terminal_someone_else_uses_is_never_named(self):
        self.orca.worker('ctx_reused', terminal='term_shared')
        self.orca.worker('ctx_live', 'ready', 'active', run='run_other', terminal='term_shared')
        self.orca.worker('ctx_caller', terminal='term_me')
        self.orca.worker('ctx_coord', terminal='term_coord_run_other')
        self.assertEqual(self.lines(), [])

    def test_a_paired_host_terminal_another_run_uses_is_never_named(self):
        self.orca.envs = ['blue']
        self.orca.host_runs['blue'] = {'run_blue': 'term_coord_blue'}
        for run in ('run_blue', 'run_other'):  # one only the paired host lists, one only the coordinator lists
            self.orca.worker('ctx_old_' + run, host='blue', terminal='term_shared_' + run)
            self.orca.worker('ctx_live_' + run, 'ready', 'active', host='blue', run=run, terminal='term_shared_' + run)
        self.orca.worker('ctx_coord', host='blue', terminal='term_coord_blue')
        self.assertEqual(self.lines(), [])

    def test_every_terminal_handle_of_a_finished_worker_is_checked(self):
        self.orca.worker('ctx_old', agentTerminalHandle='term_shared')
        self.orca.worker('ctx_live', 'ready', 'active', run='run_other', terminal='term_shared')
        self.assertEqual(self.lines(), [])

    def test_a_worker_back_at_work_or_not_owned_is_never_named(self):
        self.orca.worker('ctx_fixing', activity='working')
        self.orca.worker('ctx_external', owned='external')
        self.assertEqual(self.lines(), [])

    def test_a_kept_open_desk_is_held_only_while_its_terminal_is_open(self):
        self.orca.worker('ctx_desk')
        self.orca.worker('ctx_gone')
        self.orca.terminals['coordinator'] = ['term_ctx_desk']
        out = self.lines()
        self.assertEqual(len(out), 1)
        self.assertIn('ctx_gone', out[0])

    def test_a_worker_that_owns_an_open_pr_is_left_to_m2(self):
        self.orca.worker('ctx_owner', workspace='repo::/w/workspaces/proj/issue-40')
        tasks = {'t_ctx_owner': {'id': 't_ctx_owner', 'task_title': '#40|fullstack-dev', 'spec': 'Refs o/proj#40'}}
        pr = {'number': 50, 'title': 'fix 40', 'body': 'Closes #40', 'headRefName': 'mingster/issue-40'}
        self.assertEqual(self.lines([pr], tasks), [])
        self.assertEqual(len(self.lines([], tasks)), 1)
        self.assertEqual(self.lines(tick.Unreadable('gh down'), tasks), [])

    def test_only_inactive_shown_muggle_folders_get_a_hide_line(self):
        self.orca.folder('done', '/tmp/muggle-done')
        self.orca.folder('hidden', '/tmp/muggle-hidden', hiddenAt=1)
        self.orca.folder('active', '/tmp/muggle-active', space={'status': 'active'})
        self.orca.folder('working', '/tmp/muggle-working', space={'status': 'working'})
        self.orca.folder('shell', '/tmp/muggle-shell', space={'liveTerminalCount': 1})
        self.orca.folder('unproven', '/tmp/muggle-unproven', space={'unverifiableTerminalCount': 1})
        self.orca.folder('unlisted', '/tmp/muggle-unlisted', space=None)
        self.orca.folder('home', '/Users/someone')
        self.orca.folder('git', '/src/muggle-app', kind='git')
        out = self.lines()
        self.assertEqual(len(out), 1)
        self.assertTrue(out[0].endswith('orca repo hide --repo done'), out)

    def test_a_folder_a_live_worker_was_started_in_is_never_hidden(self):
        self.orca.folder('f1', '/tmp/muggle-1')
        self.orca.worker('ctx_live', 'starting', 'active', workspace='f1::/tmp/muggle-1')
        self.assertEqual(self.lines(), [])

    def test_a_paired_host_folder_a_live_worker_was_started_in_is_never_hidden(self):
        self.orca.envs = ['blue']
        self.orca.host_runs['blue'] = {'run_blue': 'term_coord_blue'}
        self.orca.folder('f1', '/tmp/muggle-1', host='blue')
        self.orca.folder('f2', '/tmp/muggle-2', host='blue')
        self.orca.worker('ctx_other', 'starting', 'active', host='blue', run='run_blue', workspace='f1::/tmp/muggle-1')
        self.orca.worker('ctx_early', 'starting', 'pending', host='blue', workspace='f2::/tmp/muggle-2')
        self.assertEqual(self.lines(), [])

    def test_a_cut_off_workspace_list_hides_nothing_and_says_so(self):
        self.orca.folder('f1', '/tmp/muggle-1')
        self.orca.truncated.add('coordinator')
        out = self.lines()
        self.assertEqual(len(out), 1)
        self.assertIn('NOT CHECKED', out[0])

    def test_an_unreadable_paired_host_is_reported_and_the_rest_still_checked(self):
        self.orca.envs = ['blue']
        self.orca.down.add(('orchestration worker-list', 'blue'))
        self.orca.worker('ctx_here')
        out = self.lines()
        self.assertEqual(len(out), 2)
        self.assertIn('NOT CHECKED: host blue', out[0])
        self.assertIn('ctx_here', out[1])

    def test_a_paired_host_whose_live_workers_cannot_be_read_gets_no_command(self):
        self.orca.envs = ['blue']
        self.orca.host_runs['blue'] = {'run_blue': 'term_coord_blue'}
        self.orca.worker('ctx_far', host='blue')
        self.orca.folder('f_far', '/tmp/muggle-far', host='blue')
        self.orca.worker('ctx_here')
        self.orca.folder('f_here', '/tmp/muggle-here')
        for down, keyless in (({('orchestration run-list', 'blue')}, set()),
                              ({('orchestration worker-list', 'blue', 'run_blue')}, set()),
                              (set(), {('orchestration run-list', 'blue')})):
            with self.subTest(down=down, keyless=keyless):
                self.orca.down, self.orca.keyless = down, keyless
                out = '\n'.join(self.lines())
                self.assertIn('NOT CHECKED: host blue', out)
                self.assertNotIn('ctx_far', out)
                self.assertNotIn('f_far', out)
                self.assertIn('ctx_here', out)
                self.assertIn('--repo f_here', out)

    def test_an_unreadable_run_list_names_no_worker(self):
        self.orca.worker('ctx_here')
        self.orca.down.add(('orchestration run-list', 'coordinator'))
        out = self.lines()
        self.assertEqual(len(out), 1)
        self.assertIn('NOT CHECKED', out[0])

    def test_sweep_plan_prints_tab_separated_rows(self):
        self.orca.worker('ctx_done')
        self.orca.folder('f1', '/tmp/muggle-1')
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(tick.main(['--run', 'run_t', '--sweep-plan']), 0)
        self.assertEqual(out.getvalue(), 'release\tcoordinator\tctx_done\nhide\tcoordinator\tf1\t/tmp/muggle-1\n')

    def test_sweep_plan_fails_when_the_coordinator_cannot_be_read(self):
        self.orca.down.add(('orchestration worker-list', 'coordinator'))
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(tick.main(['--run', 'run_t', '--sweep-plan']), 1)


FAKE_CLI_SCRIPT = r"""#!/usr/bin/env python3
import json
import os
import sys

args = sys.argv[1:]
cfg = json.loads(open(os.environ['FAKE_ORCA_CFG'], encoding='utf-8').read())
flags = {args[i]: args[i + 1] for i in range(len(args) - 1) if args[i].startswith('--')}
host = flags.get('--on') or flags.get('--environment') or 'coordinator'
verb = ' '.join(args[:2])


def emit_err(spec):
    if spec.get('stdout'):
        sys.stdout.write(spec['stdout'])
    if spec.get('stderr'):
        sys.stderr.write(spec['stderr'])
    sys.exit(spec.get('rc', 1))


for key in (f'{verb}|{host}|{flags.get("--run", "")}', f'{verb}|{host}'):
    if key in cfg.get('errors', {}):
        emit_err(cfg['errors'][key])

if verb == 'environment list':
    out = {'environments': [{'name': e} for e in cfg.get('envs', [])]}
elif verb == 'orchestration run-list':
    runs = cfg.get('runs', {}).get(host, {})
    out = {'runs': [{'id': r, 'coordinator_handle': c} for r, c in runs.items()]}
elif verb == 'orchestration worker-list':
    rows = cfg.get('workers', {}).get(f'{flags.get("--run", "")}|{host}', [])
    want_state = flags.get('--terminal-state')
    rows = [r for r in rows if want_state in (None, r['terminalState'])]
    if '--full' in args:
        out = {'workers': [{
            'dispatchId': r['dispatchId'],
            'workerState': r['state'],
            'dispatchStatus': r['state'],
            'resource': {'ownershipState': 'owned', 'retainedReason': 'default', 'terminalHandle': r['terminal']},
            'projection': {'stage': {'activity': 'unknown'}},
        } for r in rows]}
    else:
        out = {'workers': rows}
elif verb == 'repo list':
    out = {'repos': cfg.get('repos', {}).get(host, [])}
elif verb == 'worktree ps':
    out = {'worktrees': cfg.get('spaces', {}).get(host, []), 'truncated': False}
elif verb == 'terminal list':
    out = {'terminals': [], 'truncated': False}
else:
    sys.stderr.write(f'unexpected verb: {verb}\n')
    sys.exit(9)

print(json.dumps({'ok': True, 'result': out}))
"""


class PairedHostRunNotFound(unittest.TestCase):
    """End-to-end subprocess checks for paired-host run_not_found handling (#3461)."""

    def _run(self, errors):
        cfg = {
            'envs': ['blue'],
            'runs': {
                'coordinator': {'run_t': 'term_coord', 'run_old_coord': 'term_coord_old'},
                'blue': {'run_blue': 'term_coord_blue'},
            },
            'workers': {
                'run_t|coordinator': [{
                    'dispatchId': 'ctx_here', 'taskId': 't_here', 'state': 'succeeded', 'outcome': 'succeeded',
                    'liveness': 'exited', 'terminal': 'term_here', 'terminalState': 'retained',
                    'workspace': 'repo::/w/here',
                }],
                'run_t|blue': [{
                    'dispatchId': 'ctx_far', 'taskId': 't_far', 'state': 'succeeded', 'outcome': 'succeeded',
                    'liveness': 'exited', 'terminal': 'term_far', 'terminalState': 'retained',
                    'workspace': 'repo::/w/far',
                }],
                'run_old_coord|coordinator': [],
                'run_blue|blue': [],
            },
            'repos': {
                'coordinator': [],
                'blue': [{'id': 'f_far', 'path': '/tmp/muggle-far', 'kind': 'folder'}],
            },
            'spaces': {
                'coordinator': [],
                'blue': [{
                    'repoId': 'f_far', 'path': '/tmp/muggle-far', 'status': 'inactive',
                    'liveTerminalCount': 0, 'unverifiableTerminalCount': 0, 'hasAttachedPty': False,
                }],
            },
            'errors': errors,
        }
        with tempfile.TemporaryDirectory() as tmp:
            cli = Path(tmp) / 'fake-orca.py'
            cli.write_text(FAKE_CLI_SCRIPT, encoding='utf-8')
            cli.chmod(0o755)
            cfg_path = Path(tmp) / 'cfg.json'
            cfg_path.write_text(json.dumps(cfg), encoding='utf-8')
            env = {
                'ORCA_CLI_COMMAND': f'{shlex.quote(sys.executable)} {shlex.quote(str(cli))}',
                'FAKE_ORCA_CFG': str(cfg_path),
                'ORCA_TERMINAL_HANDLE': 'term_me',
            }
            with patch.dict('os.environ', env):
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    rc = tick.main(['--run', 'run_t', '--sweep-plan'])
                rows = tick.workers('run_t')
                plan = tick.cleanup_plan('run_t', rows)
                lines = tick.check_cleanup({
                    'cleanup': plan, 'workers': rows, 'tasks': {},
                    'repos': {'o/proj': {'prs': (), 'issues': []}},
                })
        return rc, buf.getvalue().splitlines(), lines

    def test_inherited_coordinator_run_not_found_still_sweeps_paired_host(self):
        not_found = {
            'rc': 1,
            'stdout': json.dumps({'ok': False, 'error': {'code': 'run_not_found', 'message': 'Run run_old_coord was not found.'}}) + '\n',
            'stderr': 'error: run_not_found: Run run_old_coord was not found.\n',
        }
        rc, plan_lines, check_lines = self._run({'orchestration worker-list|blue|run_old_coord': not_found})
        self.assertEqual(rc, 0)
        self.assertIn('release\tblue\tctx_far', plan_lines)
        self.assertIn('hide\tblue\tf_far\t/tmp/muggle-far', plan_lines)
        self.assertFalse(any(line.startswith('unread\tblue\t') for line in plan_lines), plan_lines)
        joined = '\n'.join(check_lines)
        self.assertNotIn('NOT CHECKED', joined)
        self.assertIn(RELEASE + 'ctx_far --environment blue', joined)
        self.assertIn('orca repo hide --repo f_far --environment blue', joined)

    def test_inherited_run_not_found_stderr_only_and_ok_false_exit_zero(self):
        cases = (
            ('stderr_only', {'rc': 1, 'stdout': '', 'stderr': 'error: run_not_found: Run run_old_coord was not found.\n'}),
            ('ok_false_exit_0', {
                'rc': 0,
                'stdout': json.dumps({'ok': False, 'error': {'code': 'run_not_found', 'message': 'Run run_old_coord was not found.'}}) + '\n',
                'stderr': '',
            }),
        )
        for label, err in cases:
            with self.subTest(label=label):
                rc, plan_lines, check_lines = self._run({'orchestration worker-list|blue|run_old_coord': err})
                self.assertEqual(rc, 0)
                self.assertIn('release\tblue\tctx_far', plan_lines)
                self.assertFalse(any(line.startswith('unread\tblue\t') for line in plan_lines), plan_lines)
                self.assertFalse(any('NOT CHECKED' in line for line in check_lines), check_lines)

    def test_local_run_not_found_on_paired_host_fails_closed(self):
        not_found = {
            'rc': 1,
            'stdout': json.dumps({'ok': False, 'error': {'code': 'run_not_found', 'message': 'Run run_blue was not found.'}}) + '\n',
            'stderr': 'error: run_not_found: Run run_blue was not found.\n',
        }
        rc, plan_lines, check_lines = self._run({'orchestration worker-list|blue|run_blue': not_found})
        self.assertEqual(rc, 0)
        self.assertTrue(any(line.startswith('unread\tblue\t') for line in plan_lines), plan_lines)
        self.assertNotIn('release\tblue\tctx_far', plan_lines)
        self.assertNotIn('hide\tblue\tf_far\t/tmp/muggle-far', plan_lines)
        self.assertIn('release\tcoordinator\tctx_here', plan_lines)
        joined = '\n'.join(check_lines)
        self.assertIn('NOT CHECKED: host blue', joined)
        self.assertNotIn('ctx_far', joined)
        self.assertNotIn('f_far', joined)
        self.assertIn('ctx_here', joined)

    def test_real_rpc_errors_on_paired_host_fail_closed(self):
        cases = (
            ('rpc_error_mentioning_run_not_found', 'orchestration worker-list|blue|run_old_coord', {
                'rc': 1,
                'stdout': json.dumps({'ok': False, 'error': {'code': 'environment_unreachable', 'message': 'run_not_found'}}) + '\n',
                'stderr': 'error: environment_unreachable: run_not_found\n',
            }),
            ('permission_denied_stderr', 'orchestration worker-list|blue|run_old_coord', {
                'rc': 1, 'stdout': '', 'stderr': 'error: permission_denied: access refused\n',
            }),
            ('timeout_plain_stderr', 'orchestration worker-list|blue|run_old_coord', {
                'rc': 1, 'stdout': '', 'stderr': 'RPC timeout waiting for host blue\n',
            }),
            ('run_list_failed', 'orchestration run-list|blue', {
                'rc': 1, 'stdout': '', 'stderr': 'error: environment_unreachable: host offline\n',
            }),
        )
        for label, key, err in cases:
            with self.subTest(label=label):
                rc, plan_lines, check_lines = self._run({key: err})
                self.assertEqual(rc, 0)
                self.assertTrue(any(line.startswith('unread\tblue\t') for line in plan_lines), plan_lines)
                self.assertNotIn('release\tblue\tctx_far', plan_lines)
                self.assertNotIn('hide\tblue\tf_far\t/tmp/muggle-far', plan_lines)
                self.assertIn('release\tcoordinator\tctx_here', plan_lines)
                joined = '\n'.join(check_lines)
                self.assertIn('NOT CHECKED: host blue', joined)
                self.assertNotIn('ctx_far', joined)
                self.assertNotIn('f_far', joined)
                self.assertIn('ctx_here', joined)


def _issue(number, *labels, body=''):
    return {'number': number, 'title': f'issue {number}', 'body': body, 'labels': [{'name': lbl} for lbl in labels]}


def _bash_blocks(path):
    return re.findall(r'```bash\n(.*?)```', path.read_text(encoding='utf-8'), re.DOTALL)


class OwnerQueueReaders(unittest.TestCase):
    def test_owner_only_issue_shows_in_w4_output(self):
        snap = {'repos': {'o/proj': {'issues': [_issue(10, 'owner')]}}}
        self.assertEqual(
            tick.check_queues(snap),
            [
                '[W4] o/proj has 1 owner issue(s) ready to ask (#10); ask now with a recommended option and arm the '
                '5 minute Autopilot timer in the same turn (reversible questions only)',
            ],
        )

    def test_owner_and_ready_for_human_counts_once_on_one_owner_line(self):
        snap = {'repos': {'o/proj': {'issues': [
            _issue(10, 'owner', 'ready-for-human'),
            _issue(11, 'ready-for-human'),
            _issue(12, 'owner'),
            _issue(13, 'needs-triage'),
        ]}}}
        self.assertEqual(
            tick.check_queues(snap),
            [
                '[W4] o/proj has 1 needs-triage issue(s); triage them (architect-pm)',
                '[W4] o/proj has 3 owner issue(s) ready to ask (#10, #11, #12); ask now with a recommended option '
                'and arm the 5 minute Autopilot timer in the same turn (reversible questions only)',
            ],
        )

    def test_owner_split_between_ready_to_ask_and_outside_party(self):
        snap = {'repos': {'o/proj': {'issues': [
            _issue(10, 'owner', body='Choose option A or B'),
            _issue(11, 'owner', body='Waiting on: vendor@example.com since 2026-12-01'),
            _issue(12, 'ready-for-human', body='Waiting on: Apple Review'),
        ]}}}
        out = tick.check_queues(snap)
        self.assertEqual(
            out,
            [
                '[W4] o/proj has 1 owner issue(s) ready to ask (#10); ask now with a recommended option and arm the '
                '5 minute Autopilot timer in the same turn (reversible questions only)',
                '[W4] o/proj has 2 owner issue(s) waiting on an outside party (#11, #12); monitor the outside reply',
            ],
        )
        self.assertNotIn('ask', out[1].lower())
        self.assertNotIn('timer', out[1].lower())
        self.assertNotIn('autopilot', out[1].lower())

    def test_unreadable_issue_list_prints_w4_not_checked(self):
        snap = {'repos': {
            'o/bad': {'issues': tick.Unreadable('gh issue list failed')},
            'o/good': {'issues': [_issue(20, 'owner')]},
        }}
        out = tick.check_queues(snap)
        self.assertEqual(
            out,
            [
                '[W4] NOT CHECKED: gh issue list failed',
                '[W4] o/good has 1 owner issue(s) ready to ask (#20); ask now with a recommended option and arm the '
                '5 minute Autopilot timer in the same turn (reversible questions only)',
            ],
        )

    def test_backlog_floor_matches_fleet_watch_ready_supply(self):
        fw = tick.fleet_watch()
        issues = [
            _issue(100, 'ready-for-agent', body='## Allowed files\n- src/a.py\n'),
            _issue(101, 'ready-for-agent', body='## Allowed files\n- src/b.py\n'),
            _issue(102, 'ready-for-agent', body='## Allowed files\n- src/c.py\n'),
            _issue(40, 'status:進行中', body='## Allowed files\n- src/c.py\n'),
        ]
        prs = [
            {'number': 50, 'body': 'Closes #101', 'headRefName': 'mingster/issue-101', 'state': 'OPEN', 'files': []},
        ]
        config = {'work_order': {'ready_floor': 2}}
        workers = [{'dispatchId': 'ctx_a', 'taskId': 't1', 'state': 'ready', 'outcome': 'in_progress',
                    'liveness': 'live', 'terminalState': 'active', 'workspace': '/x/workspaces/proj/issue-40'}]
        tasks = {'t1': {'title': '#40|fullstack-dev', 'spec': 'Refs o/proj#40\nRole: fullstack-dev'}}
        snap = {'config': config, 'repos': {'o/proj': {'issues': issues, 'prs': prs}}, 'workers': workers, 'tasks': tasks}

        expected_supply = fw.ready_supply(
            [('o/proj', row) for row in issues],
            lambda _r, _i: False,
            claimed_by_repo={'o/proj': [issues[3]]},
            prs_by_repo={'o/proj': prs},
            config=config,
            workers=[dict(workers[0], _task_title='#40|fullstack-dev', _task_spec='Refs o/proj#40\nRole: fullstack-dev', _repo='o/proj')],
            inventory_ok=True,
        )
        self.assertEqual(expected_supply, 1)
        self.assertEqual(tick.check_backlog_floor(snap), ['[W3] ' + fw.backlog_floor_line(config, expected_supply)])

        # Unreadable workers must fail closed and never raise ready supply above 1.
        snap_unread = dict(snap, workers=tick.Unreadable('orca failed'))
        self.assertEqual(tick.check_backlog_floor(snap_unread), ['[W3] ' + fw.backlog_floor_line(config, 1)])

    def test_grill_backlog_command_lists_owner_and_deduplicates_dual_labels(self):
        skill = ROOT / 'templates' / 'agent-team' / '.agents' / 'skills' / 'grill-backlog' / 'SKILL.md'
        blocks = _bash_blocks(skill)
        self.assertEqual(len(blocks), 1, 'expected one bash block in grill-backlog SKILL.md')
        cmd = blocks[0].strip()

        fake_gh = (
            '#!/usr/bin/env python3\n'
            'import sys\n'
            'args = sys.argv[1:]\n'
            'lbl = args[args.index("--label") + 1]\n'
            'issues = [\n'
            '    (101, "owner only", {"owner"}),\n'
            '    (102, "both labels", {"owner", "ready-for-human"}),\n'
            '    (103, "retired only", {"ready-for-human"}),\n'
            '    (104, "triage only", {"needs-triage"}),\n'
            '    (105, "owner and triage", {"owner", "needs-triage"}),\n'
            ']\n'
            'for num, title, labels in issues:\n'
            '    if lbl in labels:\n'
            '        print(f"{num} {title}")\n'
        )
        with tempfile.TemporaryDirectory() as tmp:
            gh_bin = Path(tmp) / 'gh'
            gh_bin.write_text(fake_gh, encoding='utf-8')
            gh_bin.chmod(0o755)
            env = dict(os.environ, PATH=f'{tmp}:{os.environ.get("PATH", "")}')
            proc = subprocess.run(['bash', '-c', cmd], capture_output=True, text=True, env=env, check=True)

        lines = [line for line in proc.stdout.splitlines() if line.strip()]
        self.assertEqual(
            lines,
            [
                '101 owner only',
                '102 both labels',
                '105 owner and triage',
                '103 retired only',
                '104 triage only',
            ],
        )

    def test_grilling_skill_moves_are_allowed_for_pm_and_match_patch(self):
        skill_path = ROOT / '.agents' / 'skills' / 'grilling' / 'SKILL.md'
        text = skill_path.read_text(encoding='utf-8')
        self.assertNotIn('gh issue edit', text)

        moves = []
        for block in _bash_blocks(skill_path):
            for raw_line in block.splitlines():
                line = raw_line.strip()
                if 'issue-label-gate.sh' not in line:
                    continue
                tokens = shlex.split(line)
                add_labels, rm_labels = [], []
                i = 0
                while i < len(tokens):
                    if tokens[i] == '--add-label' and i + 1 < len(tokens):
                        add_labels.extend(p.strip() for p in tokens[i + 1].split(',') if p.strip())
                        i += 2
                    elif tokens[i] == '--remove-label' and i + 1 < len(tokens):
                        rm_labels.extend(p.strip() for p in tokens[i + 1].split(',') if p.strip())
                        i += 2
                    else:
                        i += 1
                self.assertEqual(len(add_labels), 1, f'expected one target state in {line!r}')
                moves.append((add_labels[0], rm_labels))

        self.assertEqual([to for to, _ in moves], ['needs-triage', 'ready-for-agent'])

        # Direct owner -> ready-for-agent must stay refused for pm.
        direct_ok, _ = issue_state.check_transition(['owner'], 'ready-for-agent', 'pm')
        self.assertFalse(direct_ok)

        for start in (['owner'], ['owner', 'ready-for-human'], ['ready-for-human'], ['needs-triage']):
            with self.subTest(start=start):
                cur = list(start)
                for to_state, rm_labels in moves:
                    ok, note = issue_state.check_transition(cur, to_state, 'pm')
                    self.assertTrue(ok, f'pm move {cur} -> {to_state} refused: {note}')
                    to_add, to_remove = issue_state.plan_edit(cur, to_state, remove_labels=rm_labels)
                    cur = [lbl for lbl in cur if lbl not in to_remove] + [lbl for lbl in to_add if lbl not in cur]
                self.assertEqual(cur, ['ready-for-agent'])

        # Park/defer move mentioned in prose is also allowed for pm after needs-triage.
        self.assertTrue(issue_state.check_transition(['needs-triage'], 'blocked', 'pm')[0])
        self.assertTrue(issue_state.check_transition(['needs-triage'], 'closed', 'pm')[0])

        # Local patch stays aligned with grilling/SKILL.md so sync-mattpocock-skills.sh preserves it.
        patch_text = (ROOT / '.agents' / 'skills' / '.mattpocock-local.patch').read_text(encoding='utf-8')
        m = re.search(r'(?ms)^--- a/grilling/SKILL\.md\n.*?(?=^--- a/|\Z)', patch_text)
        self.assertIsNotNone(m, 'grilling/SKILL.md hunk missing from .mattpocock-local.patch')
        base_text = text.split('\n\n## Grilling on tracker issues\n', 1)[0] + '\n'
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp) / 'grilling'
            stage.mkdir()
            target = stage / 'SKILL.md'
            target.write_text(base_text, encoding='utf-8')
            proc = subprocess.run(
                ['patch', '-s', '-p1', '-f'],
                input=m.group(0),
                text=True,
                cwd=tmp,
                capture_output=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            self.assertEqual(target.read_text(encoding='utf-8'), text)


class GatherRepoRoots(unittest.TestCase):
    """Regression tests for list top-level repo_roots in gather() (#3509)."""

    def _gather(self, config, issues_by_repo):
        args = argparse.Namespace(run='run_t', state='/nonexistent/state.json')
        calls = []

        def fake_gh(kind, repo, _fields, _limit):
            return [] if kind == 'pr' else list(issues_by_repo.get(repo, []))

        def fake_mailbox(root, sender, since):
            calls.append((root, sender, since))
            return []

        with (patch.object(tick, 'read_json', return_value={}),
              patch.object(tick, 'gh_list', side_effect=fake_gh),
              patch.object(tick, 'tasks', return_value={}),
              patch.object(tick, 'workers', return_value=[]),
              patch.object(tick, 'cleanup_plan', return_value=[]),
              patch.object(tick, 'fleet_watch_status', return_value=None),
              patch.object(tick, 'waiter_alive', return_value=True),
              patch.object(tick, 'real_live_count', return_value=0),
              patch.object(tick, 'worker_watch', return_value=[]),
              patch.object(tick, 'mailbox', side_effect=fake_mailbox)):
            snap = tick.gather(args, config, rate_limit_fn=lambda: 5000)
        return snap, calls

    def test_list_repo_roots_falls_back_to_issue_scan_dict(self):
        config = {
            'pr_watch': {'repos': ['o/proj', 'o/other']},
            'repo_roots': ['/local/proj', '/local/other'],
            'issue_scan': {'repo_roots': {'o/proj': '/scan/proj'}},
        }
        issues = {
            'o/proj': [_issue(10, body='Waiting on: vendor@example.com since 2026-12-01')],
            'o/other': [_issue(11, body='Waiting on: other@example.com since 2026-12-02')],
        }
        snap, calls = self._gather(config, issues)
        self.assertEqual(calls, [
            ('/scan/proj', 'vendor@example.com', '2026-12-01'),
            (None, 'other@example.com', '2026-12-02'),
        ])
        self.assertEqual(snap['mail'], {('o/proj', 10): [], ('o/other', 11): []})

    def test_list_repo_roots_without_issue_scan_dict_passes_none(self):
        issues = {'o/proj': [_issue(10, body='Waiting on: vendor@example.com since 2026-12-01')]}
        for label, extra in (
            ('missing_issue_scan', {}),
            ('issue_scan_none', {'issue_scan': None}),
            ('issue_scan_missing_repo_roots', {'issue_scan': {}}),
            ('issue_scan_list_repo_roots', {'issue_scan': {'repo_roots': ['/scan/proj']}}),
        ):
            with self.subTest(label=label):
                config = dict({'pr_watch': {'repos': ['o/proj']}, 'repo_roots': ['/local/proj']}, **extra)
                snap, calls = self._gather(config, issues)
                self.assertEqual(calls, [(None, 'vendor@example.com', '2026-12-01')])
                self.assertEqual(snap['mail'], {('o/proj', 10): []})

    def test_dict_and_empty_dict_repo_roots(self):
        issues = {'o/proj': [_issue(10, body='Waiting on: vendor@example.com since 2026-12-01')]}
        _, calls = self._gather(
            {'pr_watch': {'repos': ['o/proj']}, 'repo_roots': {'o/proj': '/top/proj'}, 'issue_scan': {'repo_roots': {'o/proj': '/scan/proj'}}},
            issues,
        )
        self.assertEqual(calls, [('/top/proj', 'vendor@example.com', '2026-12-01')])
        _, calls = self._gather(
            {'pr_watch': {'repos': ['o/proj']}, 'repo_roots': {}, 'issue_scan': {'repo_roots': {'o/proj': '/scan/proj'}}},
            issues,
        )
        self.assertEqual(calls, [('/scan/proj', 'vendor@example.com', '2026-12-01')])


class BacklogFloorWorkersRepoRoots(unittest.TestCase):
    """Regression tests for list/non-dict repo_roots in backlog_floor_workers() and repo_numbers() (#3517)."""

    @staticmethod
    def _live_worker(workspace, dispatch_id='ctx_1', task_id='t1'):
        return {
            'dispatchId': dispatch_id,
            'taskId': task_id,
            'state': 'ready',
            'outcome': 'in_progress',
            'liveness': 'live',
            'terminalState': 'active',
            'workspace': workspace,
        }

    def test_list_repo_roots_falls_back_to_issue_scan_dict(self):
        fw = tick.fleet_watch()
        snap = {
            'config': {
                'repo_roots': ['/local/github/dotfiles-repo-path', '/local/other'],
                'issue_scan': {'repo_roots': {'o/proj': '/scan/custom-dir'}},
            },
            'repos': {'o/proj': {'issues': [], 'prs': []}},
            'workers': [self._live_worker('/scan/custom-dir/worktree')],
            'tasks': {'t1': {'title': '#40|fullstack-dev', 'spec': 'Role: fullstack-dev'}},
        }
        rows, ok = tick.backlog_floor_workers(snap, fw, ['o/proj'])
        self.assertTrue(ok)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0].get('_repo'), 'o/proj')

    def test_non_dict_repo_roots_without_valid_fallback_degrades_safely(self):
        fw = tick.fleet_watch()
        cases = (
            ('list_top_missing_scan', {'repo_roots': ['/local/github/dotfiles-repo-path']}),
            ('list_top_scan_none', {'repo_roots': ['/local/github/dotfiles-repo-path'], 'issue_scan': None}),
            ('list_top_scan_list', {'repo_roots': ['/local/github/dotfiles-repo-path'], 'issue_scan': {'repo_roots': ['/scan/proj']}}),
            ('list_top_babysit_list', {'repo_roots': ['/local/github/dotfiles-repo-path'], 'babysit': {'repo_roots': ['/baby/proj']}}),
            ('list_top_babysit_non_dict', {'repo_roots': ['/local/github/dotfiles-repo-path'], 'babysit': 'bad'}),
            ('none_top_missing_scan', {'repo_roots': None}),
            ('none_top_scan_non_dict', {'repo_roots': None, 'issue_scan': 'bad'}),
            ('none_top_scan_list', {'repo_roots': None, 'issue_scan': {'repo_roots': ['/scan/proj']}}),
            ('none_top_babysit_list', {'repo_roots': None, 'babysit': {'repo_roots': ['/baby/proj']}}),
            ('int_top_non_dict_scan', {'repo_roots': 42, 'issue_scan': 'bad'}),
            ('config_none', None),
        )
        for label, config in cases:
            with self.subTest(label=label):
                snap = {
                    'config': config,
                    'repos': {'o/proj': {'issues': [], 'prs': []}},
                    'workers': [
                        self._live_worker('/unmapped/checkout-a', dispatch_id='ctx_a', task_id='t1'),
                        self._live_worker('/unmapped/checkout-b', dispatch_id='ctx_b', task_id='t2'),
                    ],
                    'tasks': {
                        't1': {'title': '#40|fullstack-dev', 'spec': 'Role: fullstack-dev'},
                        't2': {'title': '#41|fullstack-dev', 'spec': 'Refs o/proj#41\nRole: fullstack-dev'},
                    },
                }
                rows, ok = tick.backlog_floor_workers(snap, fw, ['o/proj'])
                self.assertTrue(ok)
                self.assertEqual([r.get('_repo') for r in rows], [None, 'o/proj'])

    def test_dict_top_level_repo_roots_preferred_and_blocks_merged(self):
        fw = tick.fleet_watch()
        snap = {
            'config': {
                'repo_roots': {'o/proj': '/top/proj'},
                'issue_scan': {'repo_roots': {'o/proj': '/scan/proj', 'o/scan-only': '/scan/only'}},
                'babysit': {'repo_roots': {'o/baby-only': '/baby/only'}},
            },
            'repos': {'o/proj': {'issues': [], 'prs': []}},
            'workers': [
                self._live_worker('/top/proj/wt', dispatch_id='ctx_1', task_id='t1'),
                self._live_worker('/scan/proj/wt', dispatch_id='ctx_2', task_id='t2'),
                self._live_worker('/scan/only/wt', dispatch_id='ctx_3', task_id='t3'),
                self._live_worker('/baby/only/wt', dispatch_id='ctx_4', task_id='t4'),
            ],
            'tasks': {
                f't{i}': {'title': f'#{i}|fullstack-dev', 'spec': 'Role: fullstack-dev'}
                for i in range(1, 5)
            },
        }
        rows, ok = tick.backlog_floor_workers(snap, fw, ['o/proj'])
        self.assertTrue(ok)
        self.assertEqual([r.get('_repo') for r in rows], ['o/proj', None, 'o/scan-only', 'o/baby-only'])

    def test_repo_numbers_handles_list_repo_roots_and_fallback(self):
        fw = tick.fleet_watch()
        snap = {
            'config': {
                'repo_roots': ['/local/github/dotfiles-repo-path'],
                'issue_scan': {'repo_roots': {'other-org/proj': '/scan/custom-checkout'}},
            },
            'workers': [self._live_worker('/scan/custom-checkout')],
            'tasks': {'t1': {'title': '#77|fullstack-dev', 'spec': 'Refs #77'}},
        }
        self.assertEqual(tick.repo_numbers(snap, fw, 'other-org/proj'), {77})

        snap_empty = dict(snap, config={'repo_roots': ['/local/github/dotfiles-repo-path']})
        self.assertEqual(tick.repo_numbers(snap_empty, fw, 'other-org/proj'), set())


if __name__ == '__main__':
    unittest.main()
