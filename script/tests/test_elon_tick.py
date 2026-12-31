"""elon-tick.py cleanup check (#3004): which finished workers and muggle folders it names, and which it never does.
The rest of the tick is tested in elon-tick.test.sh."""
import contextlib
import importlib.util
import io
import os
import re
import shlex
import subprocess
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


def _issue(number, *labels):
    return {'number': number, 'title': f'issue {number}', 'labels': [{'name': lbl} for lbl in labels]}


def _bash_blocks(path):
    return re.findall(r'```bash\n(.*?)```', path.read_text(encoding='utf-8'), re.DOTALL)


class OwnerQueueReaders(unittest.TestCase):
    def test_owner_only_issue_shows_in_w4_output(self):
        snap = {'repos': {'o/proj': {'issues': [_issue(10, 'owner')]}}}
        self.assertEqual(
            tick.check_queues(snap),
            ['[W4] o/proj has 1 owner issue(s); batch them to the owner'],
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
                '[W4] o/proj has 3 owner issue(s); batch them to the owner',
            ],
        )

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
                '[W4] o/good has 1 owner issue(s); batch them to the owner',
            ],
        )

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


if __name__ == '__main__':
    unittest.main()
