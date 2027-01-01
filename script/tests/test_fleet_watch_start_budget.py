"""#1820: one start budget check, start_allowed(cost), owned by each start site; the start wrapper has none.

#1841: verifier starts (one shot and standing) have no budget hold; they start on Review PASS within the usage gate."""
import ast
import copy
import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SCRIPT = Path(__file__).parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_budget', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_1216 import row  # noqa: E402
from test_fleet_watch_1730 import BIG_CODE, PICK, TEST_FILES, pr as tier_pr, scan_config as tier_config  # noqa: E402
from test_fleet_watch_scan import pr as plain_pr  # noqa: E402
from test_fleet_watch_standing import HOST, FakeIO, pr as standing_pr  # noqa: E402
from test_fleet_watch_triage import NOW as TRIAGE_NOW, pick as triage_pick  # noqa: E402
from test_fleet_watch_park import REPO as PARK_REPO, scan_config as park_config  # noqa: E402

AGY = 'antigravity'


def spent():
    return patch.object(fw, 'start_allowed', return_value=False)


def norm(value):
    """State without its empty containers: a pass creates empty maps with setdefault, which is not a state change."""
    if isinstance(value, dict):
        # Status notice markers, the budget hold record (#2108), the recorded skip reasons (#2260) and the body lint cache (#2310) are not starts.
        out = {k: norm(v) for k, v in value.items() if k not in ('work_order_no_work_day', 'budget_skips', 'issue_scan_skips', 'issue_scan_body_lint', 'issue_scan_starved_passes', 'idle_capacity_reminded_at')}
        return {k: v for k, v in out.items() if v not in ({}, [], None)}
    if isinstance(value, list):
        return [norm(v) for v in value]
    return value


def triage_run(issues, backlog, state, order=None, starts_out=None):
    """The triage tests' run(), against this module's copy of fleet-watch so start_allowed patches reach it."""
    config = park_config('/work/app')
    if order is not None:
        config['work_order'] = order
    def start(command):
        starts_out.append(command)
        return 0

    with patch.object(fw, 'rpc', side_effect=fake_rpc):
        _n, bits = fw.issue_scan_pass(
            config, state, TRIAGE_NOW, [], pr_fetch=lambda _r: [], list_issues=lambda _r: list(issues),
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=start, act=lambda _c: 0, repo_id_lookup=lambda _h, _r: 'repo-id',
            pick_fn=triage_pick, list_backlog=lambda _r: backlog,
        )
    return None, bits, state


# Each scenario runs one start site with a start stub and returns (starts, log bits, state before, state after).
def issue_start(held):
    # The issue start holds on the pass end (#2009), not the start line.
    starts, state = [], {'issue_scan_backlog_sweep_at': TRIAGE_NOW}
    before = copy.deepcopy(state)
    with patch.object(fw, 'start_fits_pass', return_value=not held):
        _t, bits, state = triage_run([row(1)], backlog=0, state=state, starts_out=starts)
    return starts, bits, before, state


def auto_ship(held):
    # Ready-to-merge ships hold on PASS_HARD_END (start_fits_pass), not START_FINISH_BY (#3458).
    starts, state = [], {'issue_scan_backlog_sweep_at': 1_700_000_000.0}
    before = copy.deepcopy(state)
    with patch.object(fw, 'start_fits_pass', return_value=not held):
        _n, bits = fw.issue_scan_pass(
            tier_config('/tmp/app'), state, 1_700_000_000.0, [], list_issues=lambda _r: [],
            pr_fetch=lambda _r: [tier_pr(1, TEST_FILES)],
            gate_check=lambda _c: True, admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: (starts.append(cmd), 0)[1],
        )
    return starts, bits, before, state


def backlog_sweep(held):
    # The refill holds on the pass end like the issue start, not the start line (#2943).
    starts, state = [], {}
    before = copy.deepcopy(state)
    with patch.object(fw, 'start_fits_pass', return_value=not held):
        _t, bits, state = triage_run([], backlog=0, state=state, starts_out=starts)
    return starts, bits, before, state


def triage(held):
    starts, state = [], {'issue_scan_backlog_sweep_at': TRIAGE_NOW}
    before = copy.deepcopy(state)
    with spent() if held else patch.object(fw, 'start_allowed', return_value=True):
        _t, bits, state = triage_run([], backlog=3, state=state, starts_out=starts)
    return starts, bits, before, state


def rework(held):
    # Rework is exempt from START_FINISH_BY (#3279) and holds on the pass hard end (start_fits_pass) like issue starts.
    starts, state = [], {'issue_scan_backlog_sweep_at': 1_700_000_000.0}
    before = copy.deepcopy(state)
    head = 'a' * 40
    prs = [plain_pr(1, head=head, comments=[{'body': 'Checks: FAIL head=%s' % head}])]
    with patch.object(fw, 'start_fits_pass', return_value=not held):
        _n, bits = fw.issue_scan_pass(
            park_config('/tmp/app'), state, 1_700_000_000.0, [], list_issues=lambda _r: [],
            pr_fetch=lambda _r: prs, gate_check=lambda _c: True,
            admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: (starts.append(cmd), 0)[1], act=lambda _c: 0,
        )
    return starts, bits, before, state


def babysit(held, rows, standing=None, pick=PICK):
    starts, state = [], {}
    before = copy.deepcopy(state)
    with tempfile.TemporaryDirectory() as root, patch.dict(os.environ, {'STANDING_VERIFIER_TRIAL_LOG': os.path.join(root, 't.tsv')}):
        config = tier_config(root)
        if standing:
            config['babysit']['standing_verifier'] = standing
        io = FakeIO()
        with spent() if held else patch.object(fw, 'start_allowed', return_value=True):
            _n, lines, bits = fw.babysit_pass(
                config, state, [], pr_fetch=lambda _r: rows,
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0, '', 'ctx_x', 'term_x'))[1],
                pick=pick, owner_check=lambda _pr, **_kw: None, release_worker=lambda *_a, **_k: None,
                notify_worker=lambda *_a: None, now=10_000.0, term_times={}, standing_io=io,
            )
    return starts, bits, before, state, lines


def one_shot_verifier(held):
    starts, bits, before, state, _lines = babysit(held, [tier_pr(2, BIG_CODE)])
    return starts, bits, before, state


AGY_PICK = lambda _role, **_kw: {'selected': {'provider': AGY, 'model': 'm', 'eligible': True, 'headroom': 50}}  # noqa: E731


def standing_verifier(held):
    starts, bits, before, state, _lines = babysit(
        held, [standing_pr(7)], standing={'enabled': True, 'hosts': [HOST]}, pick=AGY_PICK)
    return starts, bits, before, state


def fail_pm(held):
    """A Review FAIL held by the pass budget leaves the digest line and starts no architect-pm (#2506)."""
    starts, state = [], {'issue_scan_backlog_sweep_at': 1_700_000_000.0}
    before = copy.deepcopy(state)
    head = 'c' * 40
    pr_row = {
        'number': 9, 'state': 'OPEN', 'isDraft': False, 'headRefOid': head, 'headRefName': 'me/issue-5',
        'body': 'Closes #5\n',
        'comments': [{'body': 'Review: FAIL head=%s\nmissing test' % head, 'url': 'https://github.com/o/r/pull/9#issuecomment-1'}],
        'labels': [],
    }
    pick = {'selected': {'provider': AGY, 'model': 'gemini-4-neon-high'}}

    def start(command):
        starts.append(command)
        return fw.BabysitStartResult(0, '', 'ctx_pm1')

    with patch.object(fw, 'rpc', side_effect=fake_rpc), \
            spent() if held else patch.object(fw, 'start_allowed', return_value=True):
        notices, _bits = fw.issue_scan_pass(
            park_config('/tmp/app'), state, 1_700_000_000.0, [],
            pr_fetch=lambda _r: [pr_row], list_issues=lambda _r: [],
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=start, act=lambda _c: 0, pick_fn=lambda _role, **_kw: pick,
        )
    return starts, [str(n) for n in notices], before, state


# Verifier starts that never wait on the start budget (owner 2026-11-25, #1838): scenario per site.
VERIFIER_SITES = {
    'standing verifier': standing_verifier,
    'one shot verifier': one_shot_verifier,
}

# site -> (scenario, log line the held start leaves)
BUDGET_TABLE = {
    'issue start': (issue_start, 'issue_start_budget=1'),
    'auto ship': (auto_ship, 'ship_budget=1'),
    'backlog sweep': (backlog_sweep, 'backlog_sweep_budget='),
    'triage': (triage, 'triage_budget='),
    'rework': (rework, 'rework_budget=1'),
    'fail pm': (fail_pm, 'FAIL: send to architect-pm:'),
}

# function (as `outer.inner`) -> number of start calls in it. A new start call site fails the test below until it has
# a row here and a row in BUDGET_TABLE.
START_CALLEES = {'start_worker', 'handed_start', 'real_start'}
START_SITES = {
    'issue_scan_try_backlog_sweep': 1,
    'issue_scan_try_triage': 1,
    'standing_route': 1,  # a verifier start: no budget check (#1841), see VERIFIER_SITES
    '_ship_ready_pr': 1,  # auto ship shared by ship_drain_pass and _issue_scan_pass (#3458)
    'babysit_pass.start_worker': 1,  # the wrapper, which calls with_coordinator_handle's result: no budget check here
    'babysit_pass': 2,  # parallel run_start_wave for one-shot/secops verifiers + its startup retry wave (#3279)
    '_issue_scan_pass': 2,  # parallel rework wave, parallel issue wave
    'start_fail_pm': 1,  # architect-pm for a Review or Verdict FAIL (#2506)
}


def start_call_sites():
    tree = ast.parse(SCRIPT.read_text(encoding='utf-8'))
    found = {}

    def walk(node, scope):
        for child in ast.iter_child_nodes(node):
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                walk(child, scope + [child.name])
                continue
            if isinstance(child, ast.Call) and isinstance(child.func, ast.Name) and child.func.id in START_CALLEES and scope:
                key = '.'.join(scope[:2]) if len(scope) > 1 and scope[1] == 'start_worker' else scope[0]
                found[key] = found.get(key, 0) + 1
            walk(child, scope)
    walk(tree, [])
    return found


class StartBudget(unittest.TestCase):
    def test_no_budget_set_always_allows(self):  # case 4
        fw.end_pass_clock()
        self.assertTrue(fw.start_allowed(10_000.0))

    def test_budget_is_elapsed_plus_cost_against_the_finish_line(self):
        with patch.object(fw, '_PASS_BEGAN', 1000.0), patch.object(fw.time, 'time', return_value=1000.0 + 35.0):
            self.assertTrue(fw.start_allowed(fw.START_COST_AGY))  # 35 + 105 = 140
            self.assertFalse(fw.start_allowed(fw.START_COST_AGY + 0.5))

    def test_an_agy_start_is_held_while_a_claude_start_is_allowed(self):  # case 12
        with patch.object(fw, '_PASS_BEGAN', 1000.0), patch.object(fw.time, 'time', return_value=1000.0 + 60.0):
            agy = ['bash', 'start.sh', '--agent', AGY]
            alias = ['bash', 'start.sh', '--agent', 'agy']
            claude = ['bash', 'start.sh', '--agent', 'claude']
            self.assertFalse(fw.start_allowed(fw.start_cost(agy)))
            self.assertFalse(fw.start_allowed(fw.start_cost(alias)))
            self.assertTrue(fw.start_allowed(fw.start_cost(claude)))
            self.assertTrue(fw.start_allowed(fw.start_cost(['bash', 'ship.sh'])))

    def test_main_sets_and_clears_the_clock(self):
        seen = []
        with patch.object(fw, '_main', lambda: seen.append(fw._PASS_BEGAN) or 0):
            fw.main()
        self.assertIsNotNone(seen[0])
        self.assertIsNone(fw._PASS_BEGAN)

    def test_every_site_holds_when_the_budget_is_spent(self):  # case 5
        for site, (scenario, bit) in BUDGET_TABLE.items():
            with self.subTest(site=site):
                fw.begin_pass_counts()
                starts, bits, before, after = scenario(True)[:4]
                self.assertEqual(starts, [], site)
                self.assertTrue(any(b.startswith(bit) for b in bits), (site, bits))
                self.assertEqual(norm(after), norm(before), site)
                if site == 'issue start':  # #2260: the hold is recorded for elon-tick, and never escalates
                    self.assertEqual(after['issue_scan_skips'][PARK_REPO]['1']['reason'], 'start_budget')
                self.assertEqual((fw._PASS.started, fw._PASS.failed, fw._PASS.parked), (0, 0, 0), site)
                self.assertFalse([b for b in bits if ('_fail' in b and 'list_failed' not in b) or 'deferred' in b or 'parked' in b], (site, bits))

    def test_every_site_starts_when_the_budget_allows(self):
        for site, (scenario, _bit) in BUDGET_TABLE.items():
            with self.subTest(site=site):
                fw.begin_pass_counts()
                starts, bits = scenario(False)[:2]
                self.assertTrue(starts, (site, bits))
                self.assertFalse([b for b in bits if '_budget=' in b and not b.startswith('triage')], (site, bits))

    def test_a_refill_110_seconds_into_the_pass_still_starts(self):  # #2943
        with patch.object(fw, '_PASS_BEGAN', 1000.0), patch.object(fw.time, 'time', return_value=1110.0):
            starts, state = [], {}
            _t, bits, _state = triage_run([], backlog=0, state=state, starts_out=starts)
        self.assertEqual(len(starts), 1, bits)

    def test_new_start_call_site_needs_a_row_in_the_table(self):  # case 6
        self.assertEqual(start_call_sites(), START_SITES)

    def test_with_coordinator_handle_never_refuses_for_time(self):
        calls = []
        with patch.object(fw, '_PASS_BEGAN', 1000.0), patch.object(fw.time, 'time', return_value=1000.0 + 500.0):
            start = fw.with_coordinator_handle({}, lambda command: calls.append(command) or 0)
            self.assertEqual(start(['x']), 0)
        self.assertEqual(calls, [['x']])

    def test_a_site_let_through_starts_even_after_the_clock_passes_the_line(self):  # cases 9 and 10
        for scenario in (issue_start, auto_ship, backlog_sweep, triage):
            with self.subTest(scenario=scenario.__name__):
                allowed = iter([True])
                with patch.object(fw, 'start_allowed', side_effect=lambda cost: next(allowed, True)), \
                        patch.object(fw, 'start_fits_pass', return_value=True), \
                        patch.object(fw, 'pass_deadline_reached', return_value=False), \
                        patch.object(fw, '_PASS_BEGAN', 1000.0), patch.object(fw.time, 'time', return_value=1000.0 + 900.0):
                    fw.begin_pass_counts()
                    # start_allowed is stubbed true; the wrapper sees the clock far past the line and must still run.
                    # The pass deadline (#1838) is held off: this case is about the wrapper, not the row loops.
                    starts, bits = scenario(False)[:2]
                self.assertTrue(starts, bits)
                self.assertFalse([b for b in bits if b.startswith(('ship_fail', 'issue_start_fail', 'issue_deferred', 'backlog_sweep_fail', 'triage_fail'))], bits)

    def test_a_held_auto_ship_leaves_the_head_unshipped_for_the_next_pass(self):  # case 10
        starts, bits, _before, state = auto_ship(True)
        self.assertEqual(starts, [])
        head = tier_pr(1, TEST_FILES)['headRefOid']
        self.assertFalse(((state.get('issue_scan_ship') or {}).get('o/r') or {}).get(head))
        starts, bits, _before, state = auto_ship(False)
        self.assertEqual(len(starts), 1, bits)

    def test_a_held_issue_start_does_not_count_toward_the_deferral_escalation(self):  # case 11
        state = {'issue_scan_backlog_sweep_at': TRIAGE_NOW}
        with patch.object(fw, 'start_fits_pass', return_value=False):
            for _ in range(4):
                fw.begin_pass_counts()
                _t, bits, state = triage_run([row(1)], backlog=0, state=state)
        self.assertEqual(state.get('issue_scan_deferred') or {}, {})
        self.assertIn('issue_start_budget=1', bits)

    def test_a_verifier_starts_on_the_same_pass_when_the_budget_is_spent(self):
        for site, scenario in VERIFIER_SITES.items():
            with self.subTest(site=site):
                fw.begin_pass_counts()
                starts, bits, _before, state = scenario(True)
                self.assertEqual(len(starts), 1, (site, bits))
                self.assertFalse([b for b in bits if '_budget=' in b], (site, bits))
                self.assertTrue(state.get('babysit'), site)

    def test_standing_route_starts_when_the_budget_is_spent(self):
        config = tier_config('/tmp')
        config['babysit']['standing_verifier'] = {'enabled': True, 'hosts': [HOST]}
        config['issue_scan']['repo_roots'] = {'o/r': '/tmp'}
        starts = []
        with spent(), tempfile.TemporaryDirectory() as root, \
                patch.dict(os.environ, {'STANDING_VERIFIER_TRIAL_LOG': os.path.join(root, 't.tsv')}):
            result = fw.standing_route(
                config, {}, [], 'o/r', standing_pr(7), ('claude', 'sonnet'), '', [], FakeIO(),
                lambda command: starts.append(command) or fw.BabysitStartResult(0, '', 'ctx_s', 'term_s'),
                lambda *_a, **_k: None, 10_000.0, {}, [])
        self.assertEqual(result, 'started')
        self.assertEqual(len(starts), 1)

    def test_rework_and_issue_start_still_hold_while_a_verifier_starts(self):  # case 8
        for scenario in (rework, issue_start):
            with self.subTest(scenario=scenario.__name__):
                self.assertEqual(scenario(True)[0], [])
        self.assertEqual(len(one_shot_verifier(True)[0]), 1)


def live_rows(n):
    return [{'dispatchId': 'd%d' % i, 'dispatchStatus': 'ready', 'terminalState': 'active', '_task_title': '#%d|fullstack-dev' % (i + 1),
             'projection': {'liveness': {'verdict': 'unverifiable'}, 'host': {'id': 'local'}}} for i in range(n)]


class BacklogSweepMaxWorkers(unittest.TestCase):
    """#2016: the sweep holds at the work_order.max_workers ceiling and stays due for a later pass."""
    CONFIG = {'issue_scan': {'run': 'run_x', 'agent': 'claude', 'model': 'm1', 'repo_roots': {'o/r': '/work/app'}}}

    def setUp(self):
        fw.end_pass_clock()
        self.addCleanup(setattr, fw, '_PASS', None)
        self.config = copy.deepcopy(self.CONFIG)
        self.config['work_order'] = {'max_workers': 3}

    def sweep(self, workers, state):
        starts = []
        fw.begin_pass_counts()
        with patch.object(fw, '_write_issue_scan_spec', return_value='/tmp/spec.md'), \
                patch.object(fw, '_issue_scan_startup_script', return_value='/work/startup.sh'):
            bits = fw.issue_scan_try_backlog_sweep(
                self.config, state, TRIAGE_NOW, ['o/r'], 0, 'local', {'occupied': 0}, 0, workers,
                lambda cmd: (starts.append(cmd), 0)[1], None,
                lambda _role, **_kw: {'selected': {'provider': AGY, 'model': 'gemini-m'}},
            )
        return starts, bits

    def test_one_seat_left_starts_the_sweep(self):
        starts, bits = self.sweep(live_rows(2), {})
        self.assertEqual([cmd[cmd.index('--title') + 1] for cmd in starts], ['#0|architect-pm'], bits)

    def test_at_max_workers_starts_nothing_and_a_later_pass_with_a_free_seat_does(self):
        state = {}
        starts, bits = self.sweep(live_rows(3), state)
        self.assertEqual((starts, bits, state), ([], ['backlog_sweep_max_workers'], {}))
        starts, bits = self.sweep(live_rows(2), state)
        self.assertEqual(len(starts), 1, bits)


class DetachedBudgetAndPermanentP0Exemption(unittest.TestCase):
    """#3341: detached launch cost replaces full start time, and P0 permanently bypasses issue_start_budget."""

    def setUp(self):
        fw.end_pass_clock()
        self.addCleanup(setattr, fw, '_PASS', None)

    def _p_issue(self, number, priority='P2', path=None):
        p = path or ('src/p%d.py' % number)
        return {
            'number': number,
            'title': 'feat: item %d' % number,
            'body': (
                'Refs #%d\nGrill approved: owner 2026-12-31\n'
                '## Allowed files\n- %s\n\n## Acceptance\n- [ ] done\n\n## Out of scope\n- none\n'
                % (number, p)
            ),
            'comments': [],
            'labels': [{'name': 'ready-for-agent'}, {'name': priority}],
            'createdAt': '2026-01-01T00:00:0%dZ' % (number % 10),
            'updatedAt': '2026-01-01T00:00:00Z',
        }

    def _run(self, issues, *, host_cap=10, max_starts_per_pass=10, claimed=(), workers=(), gate_ok=True, fits=True, detached_dir=None):
        cfg = park_config('/work/app')
        cfg['host_caps'] = {'local': host_cap}
        cfg['work_order'] = {'min_active': 12, 'target_workers': 18, 'max_workers': 18, 'max_starts_per_pass': max_starts_per_pass}
        starts = []
        state = {'issue_scan_backlog_sweep_at': TRIAGE_NOW}
        kwargs = {
            'list_issues': lambda _r: list(issues),
            'pr_fetch': lambda _r: [],
            'list_claimed': lambda _r: list(claimed),
            'gate_check': lambda _c: gate_ok,
            'admit_fn': lambda *_a: {'admitted': True, 'occupied': 0, 'cap': host_cap},
            'act': lambda _c: 0,
            'repo_id_lookup': lambda _h, _r: 'repo-id',
            'pick_fn': triage_pick,
        }
        if detached_dir is not None:
            kwargs['records_dir'] = detached_dir
            kwargs['detached_starts'] = True
        else:
            kwargs['start_worker'] = lambda cmd: (starts.append(cmd), 0)[1]
        with patch.object(fw, 'rpc', side_effect=fake_rpc), \
                patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'start_fits_pass', return_value=fits):
            fw.begin_pass_counts()
            _notices, bits = fw.issue_scan_pass(cfg, state, TRIAGE_NOW, list(workers), **kwargs)
        return starts, bits, state

    def test_p0_bypasses_exhausted_time_budget_while_p1_and_p2_wait(self):
        issues = [
            self._p_issue(1, 'P0', 'src/a.py'),
            self._p_issue(2, 'P0', 'src/b.py'),
            self._p_issue(3, 'P1', 'src/c.py'),
            self._p_issue(4, 'P2', 'src/d.py'),
        ]
        starts, bits, _state = self._run(issues, fits=False)
        started_nums = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        held_nums = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start_budget=')]
        self.assertEqual(started_nums, [1, 2], bits)
        self.assertEqual(held_nums, [3, 4], bits)
        self.assertEqual(len(starts), 2)

    def test_p0_bypasses_max_starts_per_pass_while_p1_and_p2_wait(self):
        issues = [
            self._p_issue(1, 'P0', 'src/a.py'),
            self._p_issue(2, 'P0', 'src/b.py'),
            self._p_issue(3, 'P0', 'src/c.py'),
            self._p_issue(4, 'P1', 'src/d.py'),
            self._p_issue(5, 'P2', 'src/e.py'),
        ]
        starts, bits, _state = self._run(issues, max_starts_per_pass=1, fits=True)
        started_nums = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start=')]
        held_nums = [int(b.split('=')[1]) for b in bits if b.startswith('issue_start_budget=')]
        self.assertEqual(started_nums, [1, 2, 3], bits)
        self.assertEqual(held_nums, [4, 5], bits)
        self.assertEqual(len(starts), 3)

    def test_p0_still_respects_host_caps_overlap_locks_and_provider_gate(self):
        # Host cap = 2 with 3 non-overlapping P0s -> only 2 start, 3rd defers with host_cap.
        issues = [self._p_issue(1, 'P0', 'src/a.py'), self._p_issue(2, 'P0', 'src/b.py'), self._p_issue(3, 'P0', 'src/c.py')]
        starts, bits, _state = self._run(issues, host_cap=2, fits=False)
        self.assertEqual(len(starts), 2, bits)
        self.assertIn('issue_deferred=3:host_cap', bits)

        # Overlap with a live claimed issue -> P0 defers with overlap_held.
        claimed = [self._p_issue(99, 'P2', 'src/shared.py')]
        live_99 = [{
            'dispatchId': 'd_99', 'dispatchStatus': 'running', 'terminalState': 'active',
            '_task_title': '#99|fullstack-dev',
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
        }]
        ov_issues = [self._p_issue(10, 'P0', 'src/shared.py'), self._p_issue(11, 'P0', 'src/other.py')]
        starts_ov, bits_ov, _state = self._run(ov_issues, claimed=claimed, workers=live_99, fits=False)
        self.assertEqual([int(b.split('=')[1]) for b in bits_ov if b.startswith('issue_start=')], [11], bits_ov)
        self.assertIn('issue_deferred=10:overlap_held', bits_ov)
        self.assertEqual(len(starts_ov), 1)

        # Provider gate closed -> P0 does not bypass provider gate.
        starts_gate, bits_gate, _state = self._run(issues, gate_ok=False, fits=False)
        self.assertEqual(starts_gate, [])
        self.assertTrue(any(b.startswith('issue_scan_gate=') for b in bits_gate), bits_gate)

    def test_detached_start_uses_launch_cost_not_full_start_time(self):
        self.assertEqual(fw.start_cost(['bash', 'start.sh', '--agent', AGY], detached=True), fw.START_COST_DETACHED)
        self.assertLess(fw.START_COST_DETACHED, fw.START_COST_OTHER)
        # At elapsed=200s (25s left before PASS_HARD_END - START_TAIL = 225s), full 45s/105s start is held
        # while a detached launch (5s) still fits.
        with patch.object(fw, '_PASS_BEGAN', 1000.0), patch.object(fw.time, 'time', return_value=1200.0):
            self.assertFalse(fw.start_fits_pass(fw.START_COST_OTHER))
            self.assertTrue(fw.start_fits_pass(fw.START_COST_DETACHED))


if __name__ == '__main__':
    unittest.main()
