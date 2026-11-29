"""Idle seats with no ready issue start one triage worker per repo, at most once per interval."""
import importlib.util
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_triage', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import scan_config  # noqa: E402
from test_fleet_watch_1216 import row  # noqa: E402

NOW = 100000.0


def pick(_role, avoid_family=None):
    return {'selected': {'provider': 'claude', 'model': 'opus'}}


def run(issues, backlog, state=None, interval_hours=None, occupied=0, order=None, workers=None, now=NOW, notices_out=None,
        go_live_date=None, supply_recent=True, starts_out=None):
    starts = [] if starts_out is None else starts_out
    config = scan_config('/work/app')
    if go_live_date is not None:
        config['go_live_date'] = go_live_date
    if order is not None:
        config['work_order'] = order
    if interval_hours is not None:
        config['issue_scan']['triage_interval_hours'] = interval_hours
    state = {'issue_scan_backlog_sweep_at': NOW} if state is None else state
    if supply_recent:
        state.setdefault('work_order_supply_at', now)  # the supply worker (#1689) waits its interval in triage tests

    def start(command):
        starts.append(command)
        return 0

    with patch.object(fw, 'rpc', side_effect=fake_rpc):
        _n, bits = fw.issue_scan_pass(
            config, state, now, workers or [], pr_fetch=lambda _r: [], list_issues=lambda _r: list(issues),
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': occupied},
            start_worker=start, act=lambda _c: 0, repo_id_lookup=lambda _h, _r: 'repo-id',
            pick_fn=pick, list_backlog=lambda _r: backlog,
        )
    triage = [c for c in starts if 'triage-architect-pm' in c]
    if notices_out is not None:
        notices_out.extend(_n)
    return triage, bits, state


class TriageWorker(unittest.TestCase):
    def test_starts_when_idle_with_backlog(self):
        triage, bits, state = run([], backlog=3)
        self.assertEqual(len(triage), 1, bits)
        self.assertIn('triage_start=3', bits)
        self.assertEqual(triage[0][triage[0].index('--agent') + 1], 'claude')
        self.assertEqual(list(state['issue_scan_triage_at'].values()), [NOW])

    def test_skips_with_no_backlog(self):
        triage, bits, _state = run([], backlog=0)
        self.assertEqual(triage, [])
        self.assertIn('triage_skip_no_backlog', bits)

    def test_skips_when_a_ready_issue_started(self):
        triage, bits, _state = run([row(1)], backlog=3)
        self.assertEqual(triage, [])
        self.assertIn('issue_start=1', bits)

    def test_respects_the_interval(self):
        state = {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_at': {scan_config('/w')['issue_scan']['repos'][0]: NOW - 3600}}
        triage, bits, _state = run([], backlog=3, state=state)
        self.assertEqual(triage, [])
        self.assertIn('triage_skip_recent', bits)
        state['issue_scan_triage_at'] = {k: NOW - 7300 for k in state['issue_scan_triage_at']}
        triage, _bits, _state = run([], backlog=3, state=state)
        self.assertEqual(len(triage), 1)

    def live(self, n, title='#1|fullstack-dev'):
        return [{'dispatchId': 'd%d' % i, 'dispatchStatus': 'running', 'terminalState': 'active', '_task_title': title,
                 'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}}} for i in range(n)]

    def test_under_min_active_triages_now_and_tells_the_coordinator(self):
        state = {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_at': {scan_config('/w')['issue_scan']['repos'][0]: NOW - 60}}
        notices = []
        triage, _bits, _state = run([], backlog=3, state=state, order={'min_active': 3, 'target_workers': 8},
                                    workers=self.live(2), notices_out=notices)
        self.assertEqual(len(triage), 1)
        self.assertIn('work order: 2 active, grill backlog', notices)

    def test_at_min_active_the_interval_still_holds(self):
        state = {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_at': {scan_config('/w')['issue_scan']['repos'][0]: NOW - 60}}
        notices = []
        triage, bits, _state = run([], backlog=3, state=state, order={'min_active': 3}, workers=self.live(3),
                                   notices_out=notices)
        self.assertEqual(triage, [])
        self.assertNotIn('work order: 3 active, grill backlog', notices)

    def test_no_work_before_19_00_sends_one_line_a_day(self):
        morning = 1_700_000_000.0  # 2023-11-14 22:13 UTC = 06:13 Asia/Taipei
        state, notices = {'issue_scan_backlog_sweep_at': morning}, []
        run([], backlog=0, state=state, order={}, now=morning, notices_out=notices)
        self.assertEqual(notices.count('work order: no work left, start the staging deploy and regression now'), 1)
        again = []
        run([], backlog=0, state=state, order={}, now=morning + 600, notices_out=again)
        self.assertNotIn('work order: no work left, start the staging deploy and regression now', again)

    def test_no_work_line_is_silent_after_19_00_or_while_building_or_unconfigured(self):
        line = 'work order: no work left, start the staging deploy and regression now'
        evening = 1_700_000_000.0 + 14 * 3600  # 20:13 Asia/Taipei
        for kwargs in ({'order': {}, 'now': evening}, {'order': {}, 'workers': self.live(1), 'now': 1_700_000_000.0},
                       {'order': None, 'now': 1_700_000_000.0}):
            notices = []
            run([], backlog=0, state={'issue_scan_backlog_sweep_at': kwargs['now']}, notices_out=notices, **kwargs)
            self.assertNotIn(line, notices, kwargs)

    def test_live_at_or_above_target_still_starts_when_a_host_admits(self):
        _triage, bits, _state = run([row(5), row(6)], backlog=0, order={'min_active': 3, 'target_workers': 2},
                                    workers=self.live(2), occupied=0)
        self.assertIn('issue_start=5', bits)
        self.assertIn('issue_start=6', bits)
        self.assertFalse([b for b in bits if b.startswith('work_order_target')])

    def test_host_over_cap_starts_nothing_even_under_target(self):
        _triage, bits, _state = run([row(1)], backlog=0, order={'min_active': 3, 'target_workers': 20},
                                    workers=self.live(1), occupied=4)
        self.assertNotIn('issue_start=1', bits)

    def test_generated_spec_passes_brief_lint(self):
        triage, _bits, _state = run([], backlog=3)
        spec = Path(triage[0][triage[0].index('--spec') + 1])
        repo = Path(__file__).resolve().parents[2]
        result = subprocess.run(['bash', str(repo / 'script/brief-lint.sh'), str(spec), str(repo)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('Setup: none', spec.read_text(encoding='utf-8'))


class KeepTargetUntilGoLive(unittest.TestCase):
    """work_order.keep_target_until_go_live holds the fleet at target_workers before go live (#1655)."""
    KEEP = {'min_active': 3, 'target_workers': 8, 'keep_target_until_go_live': True}

    def recent_state(self):
        return {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_at': {scan_config('/w')['issue_scan']['repos'][0]: NOW - 60}}

    def live(self, n):
        return TriageWorker.live(self, n)

    def test_switch_off_keeps_the_triage_interval(self):
        order = dict(self.KEEP, keep_target_until_go_live=False)
        triage, bits, _state = run([], backlog=3, state=self.recent_state(), order=order, workers=self.live(4),
                                   go_live_date='2099-01-01')
        self.assertEqual(triage, [])
        self.assertIn('triage_skip_recent', bits)

    def test_before_go_live_four_live_triages_without_waiting(self):
        notices = []
        triage, bits, _state = run([], backlog=3, state=self.recent_state(), order=self.KEEP, workers=self.live(4),
                                   go_live_date='2099-01-01', notices_out=notices)
        self.assertEqual(len(triage), 1, bits)
        self.assertNotIn('work order: 4 active, grill backlog', notices)

    def test_at_target_the_interval_holds(self):
        triage, bits, _state = run([], backlog=3, state=self.recent_state(), order=self.KEEP, workers=self.live(8),
                                   go_live_date='2099-01-01')
        self.assertEqual(triage, [])
        self.assertIn('triage_skip_recent', bits)

    def test_on_or_after_go_live_the_switch_does_nothing(self):
        for go_live in ('1970-01-02', '1970-01-01', 'soon', None):  # NOW is 1970-01-02 in Asia/Taipei
            triage, bits, _state = run([], backlog=3, state=self.recent_state(), order=self.KEEP, workers=self.live(4),
                                       go_live_date=go_live)
            self.assertEqual(triage, [], go_live)
            self.assertIn('triage_skip_recent', bits)

    def test_host_cap_still_holds(self):
        triage, bits, _state = run([], backlog=3, state=self.recent_state(), order=self.KEEP, workers=self.live(4),
                                   go_live_date='2099-01-01', occupied=4)
        self.assertEqual(triage, [])
        self.assertIn('triage_skip_no_seat', bits)

    def test_status_line_at_most_once_an_hour_and_only_after_a_start(self):
        config = {'work_order': self.KEEP, 'go_live_date': '2099-01-01'}
        state = {}
        self.assertIsNone(fw.work_order_status_notice(config, state, NOW, self.live(4), 0))
        self.assertEqual(fw.work_order_status_notice(config, state, NOW, self.live(4), 2),
                         'work order: 4 of 8 live, started 2')
        self.assertIsNone(fw.work_order_status_notice(config, state, NOW + 3599, self.live(5), 1))
        self.assertEqual(fw.work_order_status_notice(config, state, NOW + 3600, self.live(5), 1),
                         'work order: 5 of 8 live, started 1')
        self.assertIsNone(fw.work_order_status_notice(config, {}, NOW, self.live(8), 1))
        off = {'work_order': dict(self.KEEP, keep_target_until_go_live=False), 'go_live_date': '2099-01-01'}
        self.assertIsNone(fw.work_order_status_notice(off, {}, NOW, self.live(4), 2))


class SupplyWorker(unittest.TestCase):
    """Free seats under target_workers above the ready-for-agent supply start one architect-pm (#1689)."""
    ORDER = {'min_active': 3, 'target_workers': 10}

    def supply(self, issues, workers=(), state=None, occupied=0, backlog=3, order=ORDER, supply_recent=False):
        starts, notices = [], []
        _t, bits, state = run(issues, backlog=backlog, state=state, order=order, workers=list(workers),
                              occupied=occupied, supply_recent=supply_recent, starts_out=starts, notices_out=notices)
        supply = [c for c in starts if 'supply-architect-pm' in c]
        triage = [c for c in starts if 'triage-architect-pm' in c]
        return supply, triage, bits, state, notices

    def test_shortfall_starts_one_supply_worker_in_place_of_triage(self):
        supply, triage, bits, state, _n = self.supply([])
        self.assertEqual(len(supply), 1, bits)
        self.assertEqual(triage, [])
        self.assertIn('supply_start=10:0', bits)
        self.assertIn('triage_skip_supply', bits)
        self.assertEqual(state['work_order_supply_at'], NOW)
        command = supply[0]
        self.assertEqual(command[command.index('--title') + 1], '#0|architect-pm|supply')
        self.assertEqual(command[command.index('--agent') + 1], 'claude')
        text = Path(command[command.index('--spec') + 1]).read_text(encoding='utf-8')
        for needle in ('Role: architect-pm', 'needs-triage', 'merged', 'FAIL', 'Out of scope', 'P0',
                       '- ' + scan_config('/w')['issue_scan']['repos'][0]):
            self.assertIn(needle, text)

    def test_shortfall_with_some_ready_issues_starts_them_and_one_supply_worker(self):
        supply, _triage, bits, _state, _n = self.supply([row(1), row(2)], workers=TriageWorker.live(self, 5, title='#99|fullstack-dev'))
        self.assertEqual(len(supply), 1, bits)
        self.assertIn('issue_start=1', bits)
        self.assertIn('issue_start=2', bits)

    def test_a_live_supply_worker_blocks_a_second(self):
        live = TriageWorker.live(self, 1, title='#0|architect-pm|supply')
        supply, triage, bits, _state, _n = self.supply([], workers=live)
        self.assertEqual(supply, [])
        self.assertEqual(triage, [], bits)  # the #0| prefix also keeps triage and the sweep off
        self.assertIn('supply_skip_live', bits)
        state = {'issue_scan_backlog_sweep_at': NOW, 'work_order_supply_at': NOW - 600}
        supply, _triage, bits, _state, _n = self.supply([], state=state)
        self.assertEqual(supply, [])
        self.assertIn('supply_skip_recent', bits)

    def test_enough_supply_starts_none(self):
        issues = [row(n) for n in range(1, 4)]
        supply, _triage, bits, _state, _n = self.supply(issues, workers=TriageWorker.live(self, 7, title='#99|fullstack-dev'))
        self.assertEqual(supply, [])
        self.assertIn('supply_enough=3:3', bits)

    def test_host_cap_and_missing_work_order_start_none(self):
        supply, _triage, bits, _state, _n = self.supply([], occupied=4)
        self.assertEqual(supply, [])
        self.assertIn('supply_skip_no_seat', bits)
        supply, _triage, bits, _state, notices = self.supply([], order=None)
        self.assertEqual(supply, [])
        self.assertFalse([n for n in notices if 'supply' in n])

    def test_digest_line_each_pass(self):
        _s, _t, _bits, _state, notices = self.supply([row(1)], workers=TriageWorker.live(self, 4, title='#99|fullstack-dev'))
        self.assertRegex(' '.join(notices), r'work order: 4 live \(4 working, 0 waiting on coordinator\), supply 1, \S+ load \d+\.\d\d cap 4')
        _s, _t, _bits, _state, notices = self.supply([], workers=TriageWorker.live(self, 10))
        self.assertRegex(' '.join(notices), r'work order: 10 live \(10 working, 0 waiting on coordinator\), supply 0, \S+ load \d+\.\d\d cap 4')

    def test_supply_spec_passes_brief_lint(self):
        supply, _triage, _bits, _state, _n = self.supply([])
        spec = Path(supply[0][supply[0].index('--spec') + 1])
        repo = Path(__file__).resolve().parents[2]
        result = subprocess.run(['bash', str(repo / 'script/brief-lint.sh'), str(spec), str(repo)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def chain_passes(self, length, head_ready=False, head_live=False, head_pr=False, order=None):
        """Issues chained behind #11203, 1 live worker: the issue scan pass, then a due early forced supply."""
        def blocked(n):
            body = 'Blocked by #%d\n\n## Acceptance\n- [ ] x\n\n## Out of scope\nn\n\n## Verify\nv\n\n## Finish\nf\n'
            return dict(row(n), body=body % (n - 1))

        issues = ([row(11203)] if head_ready else []) + [blocked(11204 + i) for i in range(length)]
        title = '#11203|fullstack-dev' if head_live else '#99|fullstack-dev'
        workers = TriageWorker.live(self, 1, title=title)
        prs = [{'number': 11300, 'state': 'OPEN', 'isDraft': False, 'body': 'Closes #11203',
                'headRefName': 'b11203'}] if head_pr else []
        config = scan_config('/work/app')
        config['work_order'] = dict(order or {'min_active': 3, 'target_workers': 8})
        state = {'issue_scan_backlog_sweep_at': NOW}
        admit_fn = lambda *_a: {'admitted': True, 'occupied': 1}
        starts, early_starts = [], []
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            _n, bits = fw.issue_scan_pass(
                config, state, NOW, list(workers), pr_fetch=lambda _r: list(prs), list_issues=lambda _r: list(issues),
                gate_check=lambda _c: True, admit_fn=admit_fn,
                start_worker=lambda cmd: (starts.append(cmd), 0)[1], act=lambda _c: 0,
                repo_id_lookup=lambda _h, _r: 'repo-id', pick_fn=pick, list_backlog=lambda _r: 0,
                issue_state=lambda _r, _n: 'OPEN',
            )
            after_pass = dict(state)
            # The early step of the next pass, due and outside the interval, so only the chain can block it.
            state['work_order_short_passes'] = fw.SUPPLY_FORCE_PASSES
            state.pop('work_order_supply_at', None)
            early_bits = fw.issue_scan_supply_first(
                config, state, NOW + 60, list(workers), gate_check=lambda _c: True, admit_fn=admit_fn,
                start_worker=lambda cmd: (early_starts.append(cmd), 0)[1], act=lambda _c: 0,
                pick_fn=pick, count_open=lambda _r: 5, list_blocked=lambda _r: [],
                ref_state=lambda *_a: 'OPEN', list_claimed=lambda _r: [], pr_fetch=lambda _r: list(prs),
            )
        return {
            'starts': starts, 'bits': bits, 'early_starts': early_starts, 'early_bits': early_bits,
            'supply': [c for c in starts + early_starts if 'supply-architect-pm' in c],
            'after_pass': after_pass, 'state': state,
        }

    def assert_chain_skip(self, got, line):
        self.assertEqual(got['supply'], [], (got['bits'], got['early_bits']))
        self.assertIn(line, got['bits'])
        self.assertIn(line, got['early_bits'])
        self.assertEqual(got['state']['work_order_short_passes'], 0)

    def test_chain_behind_a_live_head_blocks_supply_with_seats_to_spare(self):
        got = self.chain_passes(6, head_live=True)
        self.assert_chain_skip(got, 'supply_skip_chain=7:0:6')

    def test_chain_behind_a_head_in_an_open_pr_blocks_supply(self):
        self.assert_chain_skip(self.chain_passes(6, head_pr=True), 'supply_skip_chain=7:0:6')

    def test_chain_behind_a_ready_head_starts_the_head_and_no_supply(self):
        got = self.chain_passes(6, head_ready=True)
        self.assertIn('issue_start=11203', got['bits'])
        self.assert_chain_skip(got, 'supply_skip_chain=7:1:6')

    def test_chain_of_one_blocks_supply(self):
        self.assert_chain_skip(self.chain_passes(1, head_live=True), 'supply_skip_chain=7:0:1')

    def test_chain_on_a_stuck_root_blocker_still_starts_supply(self):
        got = self.chain_passes(6)  # #11203 is open but not ready, live or in a PR
        self.assertEqual(len([c for c in got['starts'] if 'supply-architect-pm' in c]), 1, got['bits'])
        self.assertIn('supply_start=7:0', got['bits'])

    def test_chain_is_saved_when_the_pass_returns_before_supply(self):
        order = {'min_active': 1, 'target_workers': 8, 'max_workers': 1}
        got = self.chain_passes(6, head_ready=True, order=order)
        self.assertEqual(got['after_pass'].get('work_order_last_chain'), 6, got['bits'])

    def test_forced_supply_pass_still_respects_triage_interval_hours(self):
        state = {
            'issue_scan_backlog_sweep_at': NOW,
            'work_order_supply_at': NOW - 600,
            'work_order_short_passes': fw.SUPPLY_FORCE_PASSES - 1,
        }
        supply, _triage, bits, state, _n = self.supply([], state=state)
        self.assertEqual(supply, [], bits)
        self.assertIn('supply_skip_recent', bits)
        # Early forced supply pass also respects triage_interval_hours.
        config = scan_config('/work/app')
        config['work_order'] = dict(self.ORDER)
        early_starts = []
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            early_bits = fw.issue_scan_supply_first(
                config, state, NOW, [], gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda cmd: (early_starts.append(cmd), 0)[1], act=lambda _c: 0,
                pick_fn=pick, count_open=lambda _r: 5, list_blocked=lambda _r: [],
                ref_state=lambda *_a: None, list_claimed=lambda _r: [], pr_fetch=lambda _r: [],
            )
        self.assertEqual(early_starts, [], early_bits)
        self.assertIn('supply_skip_recent', early_bits)
        # Once triage_interval_hours (2h = 7200s) has elapsed, the forced pass starts one supply worker.
        state['work_order_supply_at'] = NOW - 7201
        state['work_order_short_passes'] = fw.SUPPLY_FORCE_PASSES - 1
        state.pop('work_order_supply_first_at', None)
        supply, _triage, bits, state, _n = self.supply([], state=state)
        self.assertEqual(len(supply), 1, bits)
        self.assertEqual(state['work_order_supply_at'], NOW)


class CoordinatorHandle(unittest.TestCase):
    """The scheduled run has no ORCA_TERMINAL_HANDLE; issue scan starts get it from issue_scan.from_terminal (#1655)."""

    def handles(self, issues, backlog):
        seen = []

        def start(command):
            seen.append((command[command.index('--name') + 1] if '--name' in command else command[-1],
                         fw.os.environ.get('ORCA_TERMINAL_HANDLE'), '--from' in command))
            return 0

        config = scan_config('/work/app')
        with patch.dict(fw.os.environ, {}, clear=False), patch.object(fw, 'rpc', side_effect=fake_rpc):
            fw.os.environ.pop('ORCA_TERMINAL_HANDLE', None)
            fw.issue_scan_pass(
                config, {'issue_scan_backlog_sweep_at': NOW}, NOW, [], pr_fetch=lambda _r: [],
                list_issues=lambda _r: list(issues), gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0}, start_worker=start, act=lambda _c: 0,
                repo_id_lookup=lambda _h, _r: 'repo-id', pick_fn=pick, list_backlog=lambda _r: backlog,
            )
            self.assertIsNone(fw.os.environ.get('ORCA_TERMINAL_HANDLE'))
        return seen

    def test_issue_start_gets_the_handle_without_from(self):
        seen = self.handles([row(1)], backlog=0)
        self.assertTrue(seen)
        self.assertEqual({(handle, has_from) for _name, handle, has_from in seen}, {('term_coord', False)})

    def test_triage_start_gets_the_handle(self):
        seen = self.handles([], backlog=3)
        self.assertIn(('triage-architect-pm', 'term_coord', False), seen)


if __name__ == '__main__':
    unittest.main()
