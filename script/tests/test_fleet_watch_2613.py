"""#2613: the backlog sweep starts one architect-pm with a lint clean brief and the role's picked model."""
import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
from test_fleet_watch_scan import NOW, REPO, fw  # noqa: E402

LINT = Path(__file__).resolve().parent.parent / 'brief-lint.sh'
PICK = {'selected': {'provider': 'antigravity', 'model': 'gemini-m', 'eligible': True}}


def arg(command, flag):
    return command[command.index(flag) + 1]


def live(title):
    return {'dispatchId': 'd1', 'dispatchStatus': 'ready', 'terminalState': 'active', '_task_title': title,
            'projection': {'liveness': {'verdict': 'unverifiable'}, 'host': {'id': 'local'}}}


class BacklogSweep(unittest.TestCase):
    def setUp(self):
        fw.end_pass_clock()
        self.state = {}
        self.starts = []
        self.picks = []

    def run_pass(self, pick=PICK, workers=(), backlog=0, rc=0, now=NOW, host_cap=4):
        """One issue_scan_pass with no ready issue. `backlog` is the triage backlog, `rc` the sweep start's exit code."""
        self.starts.clear()
        self.picks.clear()
        fw.begin_pass_counts()

        def start(command):
            self.starts.append(command)
            return rc

        _, log = fw.issue_scan_pass(
            {'issue_scan': {'enabled': True, 'repos': [REPO], 'run': 'run_x', 'from_terminal': 'term_c', 'host': 'local',
                            'agent': 'claude', 'model': 'sonnet', 'repo_roots': {REPO: '/tmp/app'}},
             'host_caps': {'local': host_cap}},
            self.state, now, list(workers),
            list_issues=lambda _repo: [], pr_fetch=lambda _repo: [], gate_check=lambda _cfg: True,
            admit_fn=lambda *_a: {'admitted': True, 'occupied': 0}, start_worker=start, act=lambda _cmd: 0,
            inventory_ok=True, list_backlog=lambda _repo: backlog,
            pick_fn=lambda role, **_kw: self.picks.append(role) or pick,
        )
        return log

    def names(self):
        return [arg(command, '--name') for command in self.starts]

    def assert_refused(self, log, bit):
        self.assertIn(bit, log)
        self.assertNotIn('backlog-architect-pm', self.names())
        self.assertEqual(fw._PASS.failed, 0)
        self.assertNotIn('issue_scan_backlog_sweep_at', self.state)
        self.assertNotIn('issue_scan_backlog_sweep_pending', self.state)

    def test_empty_queue_starts_one_sweep_with_the_picked_pair(self):
        log = self.run_pass()
        self.assertIn('backlog_sweep_start=architect-pm', log)
        self.assertEqual(self.names(), ['backlog-architect-pm'])
        self.assertEqual(self.picks, ['architect-pm'])
        command = self.starts[0]
        self.assertEqual([arg(command, f) for f in ('--title', '--agent', '--model')],
                         ['#0|architect-pm', 'antigravity', 'gemini-m'])
        self.assertEqual(self.state['issue_scan_backlog_sweep_at'], NOW)

    def test_the_written_brief_passes_the_real_brief_lint(self):
        self.run_pass()
        spec = arg(self.starts[0], '--spec')
        with tempfile.TemporaryDirectory() as home:
            # No fleet config, so the result is the same on every host.
            env = {**os.environ, 'HOME': home, 'FLEET_WATCH_CONFIG': str(Path(home) / 'none.json')}
            for target in ([], [str(LINT.parent.parent)]):
                with self.subTest(target=target):
                    proc = subprocess.run(['bash', str(LINT), spec, *target], capture_output=True, text=True, env=env, check=False)
                    self.assertEqual((proc.returncode, proc.stdout, proc.stderr), (0, '', ''))

    def brief(self):
        return Path(arg(self.starts[0], '--spec')).read_text(encoding='utf-8')

    def test_the_brief_names_the_four_holds_and_pm_authority_limits(self):
        self.run_pass()
        text = self.brief()
        for part in ('`blocked`', '`deferred`', '`tracking`', '`owner`', 'Refs #0', 'Setup: none',
                     '## Allowed files\nNone', 'issue-label-gate.sh',
                     'Never answer an owner question', 'never mark an intent Accepted'):
            self.assertIn(part, text)

    def test_the_brief_has_the_pm_group_relabel_and_close_finished_parents(self):  # #3273, #3337
        self.run_pass()
        text = self.brief()
        for part in ('gh issue list --state open', 'issue-label-gate.sh --apply',
                     'unstarted `size:S` or copy only issues that share a file into one issue',
                     'Never add `Blocked by` or `blocked` for a file overlap alone',
                     'at least 12 `ready-for-agent` issues that can run side by side',
                     'Close a `tracking` parent epic when every child is closed'):
            self.assertIn(part, text)

    def test_the_brief_refills_from_three_sources_up_to_the_target_behind_both_checks(self):  # #2943, #3037, #3337
        self.run_pass()
        text = self.brief()
        for part in ('Ready supply is 0', '(floor 12)', 'The target is 24', 'at most 24 tickets',
                     '5 to 6 groups', 'share that one limit of 24'):
            self.assertIn(part, text)
        self.assertNotIn('{', text)
        promote, rest = text.split('## Job 1a:')[1].split('## Job 1b:')
        file_new, rest2 = rest.split('## Job 1c:')
        slice_parents = rest2.split('## Job 2:')[0]
        for job in (promote, file_new, slice_parents):
            for part in ('brief-lint.sh --issue-body', 'check-issue-overlap.sh', 'swap `needs-triage` for `ready-for-agent`'):
                self.assertIn(part, job)
        for part in ('labeled `needs-triage`', 'root cause is concrete', 'needs no owner product decision',
                     'Leave an ambiguous issue, or one that needs a product decision, as it is'):
            self.assertIn(part, promote)
        for part in ('`intent.md` is Accepted', 'says Shipped', '2026-12-31', 'file nothing', 'Never invent work'):
            self.assertIn(part, file_new)
        for part in ('git log origin/main', 'closed issues', 'tick the item', 'one `owner` child issue per parent'):
            self.assertIn(part, slice_parents)
        self.assertIn('Refill: nothing left', text)

    def test_the_brief_target_never_ends_under_a_raised_floor(self):  # #2943, #3340
        self.assertIn('at most 13 tickets', fw.backlog_sweep_brief({}, 11))
        self.assertIn('The target is 30, so make at most 28 tickets', fw.backlog_sweep_brief({'work_order': {'ready_floor': 20, 'min_active': 10}}, 2))

    def test_the_target_is_configurable_and_a_bad_one_keeps_the_default(self):  # #3037, #3340
        self.assertIn('The target is 36, so make at most 34 tickets', fw.backlog_sweep_brief({'work_order': {'ready_floor': 24, 'min_active': 12}}, 2))
        fw._WORK_ORDER_WARNED.clear()
        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertIn('The target is 24,', fw.backlog_sweep_brief({'work_order': {}, 'issue_scan': {'backlog_refill_target': 40}}, 2))
            self.assertIn('ready_floor', err.getvalue())

    def test_no_pick_starts_nothing_and_counts_no_failure(self):
        for pick in (None, {'selected': None, 'candidates': []}):
            with self.subTest(pick=pick):
                self.assert_refused(self.run_pass(pick=pick), 'backlog_sweep_pick_blocked')
                self.assertEqual(self.starts, [])

    def test_a_live_architect_pm_on_0_refuses_the_sweep(self):
        for title in ('#0|architect-pm', '#0|architect-pm|triage'):
            with self.subTest(title=title):
                self.assert_refused(self.run_pass(workers=[live(title)]), 'backlog_sweep_skip_live')
                self.assertEqual(self.picks, [])

    def test_another_live_worker_does_not_refuse_the_sweep(self):
        for title in ('#0|release-manager', '#10|architect-pm'):
            with self.subTest(title=title):
                self.state.clear()
                self.assertIn('backlog_sweep_start=architect-pm', self.run_pass(workers=[live(title)]))

    def test_a_triage_start_in_the_same_pass_refuses_the_sweep(self):
        for host_cap in (4, 1):  # with one seat the triage start also fills the host
            with self.subTest(host_cap=host_cap):
                self.state.clear()
                log = self.run_pass(backlog=3, host_cap=host_cap)
                self.assertIn('triage_start=3', log)
                self.assert_refused(log, 'backlog_sweep_skip_live')
                self.assertEqual(self.names(), ['triage-architect-pm'])

    def test_a_failed_start_is_logged_counted_and_tried_again(self):
        self.assertIn('backlog_sweep_fail=architect-pm', self.run_pass(rc=1))
        self.assertEqual(fw._PASS.failed, 1)
        self.assertIn('backlog_sweep_start=architect-pm', self.run_pass(now=NOW + 300))
        self.assertIn('backlog_sweep_skip_recent', self.run_pass(now=NOW + 600))

    def test_pending_builder_start_still_counts_as_a_seat_without_blocking_a_free_seat(self):
        self.state = {'issue_scan_pending': {REPO: [8]}}
        self.assertIn('backlog_sweep_start=architect-pm', self.run_pass(host_cap=2))
        self.state = {'issue_scan_pending': {REPO: [8]}}
        self.assert_refused(self.run_pass(host_cap=1), 'backlog_sweep_skip_load')


if __name__ == '__main__':
    unittest.main()
