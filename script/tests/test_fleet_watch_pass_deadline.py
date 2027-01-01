"""#1838: a pass ends by PASS_HARD_END (250 s), before the automation's 280 s precheck timeout kills it.

The check is cooperative: at phase, babysit row and scan row boundaries. A worker start already begun is never cut."""
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SCRIPT = Path(__file__).parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_deadline', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1730 import BIG_CODE, PICK, pr as tier_pr, scan_config as tier_config  # noqa: E402
from test_fleet_watch_scan import pr as plain_pr  # noqa: E402
from test_fleet_watch_standing import FakeIO  # noqa: E402

T0 = 1_800_000_000.0


class Clock:
    """time.time() for the module under test; a step moves it forward."""

    def __init__(self, elapsed):
        self.now = T0 + elapsed

    def __call__(self):
        return self.now


class PassDeadline(unittest.TestCase):
    def setUp(self):
        fw.begin_pass_counts()

    def tearDown(self):
        fw.end_pass_clock()

    def test_no_clock_never_reaches_the_deadline(self):
        fw.end_pass_clock()
        self.assertFalse(fw.pass_deadline_reached())

    def test_deadline_is_250_seconds_into_the_pass(self):
        self.assertEqual(fw.PASS_HARD_END, 250.0)
        for elapsed, want in ((249.0, False), (250.0, True), (400.0, True)):
            with self.subTest(elapsed=elapsed), patch.object(fw.time, 'time', Clock(elapsed)):
                fw.begin_pass_clock(now=T0)
                self.assertEqual(fw.pass_deadline_reached(), want)

    def test_a_slow_babysit_step_ends_the_row_loop_and_the_start_it_began_finishes(self):
        # At 175s elapsed, one 45s cursor start fits (175+45+25=245<=250), but a 2nd wave item (175+45+15+25=260>250)
        # triggers a flush of PR #2 first; once that slow start finishes past PASS_HARD_END, PR #3 stops the loop.
        clock = Clock(175.0)
        starts = []

        def slow_start(command):
            starts.append(command)
            clock.now += 200.0  # this start takes 200 s; it is let finish, then the next row stops the loop
            return fw.BabysitStartResult(0, '', 'ctx_%d' % len(starts), 'term_x')

        state = {}
        with tempfile.TemporaryDirectory() as root, \
                patch.dict(os.environ, {'STANDING_VERIFIER_TRIAL_LOG': os.path.join(root, 't.tsv')}), \
                patch.object(fw.time, 'time', clock), patch.object(fw, 'start_allowed', return_value=True):
            fw.begin_pass_clock(now=T0)
            _n, lines, bits = fw.babysit_pass(
                tier_config(root), state, [], pr_fetch=lambda _r: [tier_pr(2, BIG_CODE), tier_pr(3, BIG_CODE), tier_pr(4, BIG_CODE)],
                start_worker=slow_start, pick=PICK, owner_check=lambda _pr, **_kw: None,
                release_worker=lambda *_a, **_k: None, notify_worker=lambda *_a: None,
                now=10_000.0, term_times={}, standing_io=FakeIO(),
            )
        self.assertEqual(len(starts), 1, bits)
        self.assertIn('babysit_deadline=4', bits)

    def babysit_at(self, elapsed):
        starts = []
        with tempfile.TemporaryDirectory() as root, \
                patch.dict(os.environ, {'STANDING_VERIFIER_TRIAL_LOG': os.path.join(root, 't.tsv')}), \
                patch.object(fw.time, 'time', Clock(elapsed)), patch.object(fw, 'start_allowed', return_value=True):
            fw.begin_pass_clock(now=T0)
            _n, _lines, bits = fw.babysit_pass(
                tier_config(root), {}, [], pr_fetch=lambda _r: [tier_pr(2, BIG_CODE)],
                start_worker=lambda c: starts.append(c) or fw.BabysitStartResult(0, '', 'ctx_1', 'term_x'),
                pick=PICK, owner_check=lambda _pr, **_kw: None,
                release_worker=lambda *_a, **_k: None, notify_worker=lambda *_a: None,
                now=10_000.0, term_times={}, standing_io=FakeIO(),
            )
        return starts, bits

    def test_a_babysit_start_that_would_end_past_the_deadline_is_held(self):
        # #1820: a verifier or fixer start is held when elapsed plus its cost passes PASS_HARD_END, so the 280 s
        # timeout never kills a start. The next pass starts it.
        cost = fw.agent_start_cost('cursor')  # PICK picks cursor
        starts, bits = self.babysit_at(fw.PASS_HARD_END - fw.START_TAIL - cost + 1)
        self.assertEqual(starts, [], bits)
        self.assertIn('start_deadline=2', bits)
        starts, bits = self.babysit_at(fw.PASS_HARD_END - fw.START_TAIL - fw.START_COST_AGY - 1)
        self.assertEqual(len(starts), 1, bits)

    def test_slow_starts_never_carry_the_pass_past_the_hard_end(self):
        # #1820, #3279: antigravity verifiers run in parallel waves capped by start_fits_pass so the pass stays within
        # PASS_HARD_END. Model parallel wave duration: a single wave advances wall clock by 100s (max of its threads).
        clock = Clock(30.0)
        starts = []
        wave_end = [clock.now]

        def slow_start(command):
            starts.append(command)
            wave_end[0] = max(wave_end[0], clock.now + 100.0)
            return fw.BabysitStartResult(0, '', 'ctx_%d' % len(starts), 'term_x')

        orig_wave = fw.run_start_wave

        def timed_wave(fn, cmds):
            res = orig_wave(fn, cmds)
            clock.now = wave_end[0]
            return res

        with tempfile.TemporaryDirectory() as root, \
                patch.dict(os.environ, {'STANDING_VERIFIER_TRIAL_LOG': os.path.join(root, 't.tsv')}), \
                patch.object(fw.time, 'time', clock), patch.object(fw, 'start_allowed', return_value=True), \
                patch.object(fw, 'run_start_wave', side_effect=timed_wave):
            fw.begin_pass_clock(now=T0)
            fw.babysit_pass(
                tier_config(root), {}, [], pr_fetch=lambda _r: [tier_pr(n, BIG_CODE) for n in (2, 3, 4)],
                start_worker=slow_start, pick=lambda *_a, **_k: {'selected': {'provider': 'antigravity', 'model': 'm'}},
                owner_check=lambda _pr, **_kw: None, release_worker=lambda *_a, **_k: None,
                notify_worker=lambda *_a: None, now=10_000.0, term_times={}, standing_io=FakeIO(),
            )
            clock.now += 22.0  # audit, issue scan, deliver, save
            self.assertLessEqual(clock.now - T0, fw.PASS_HARD_END)
        self.assertEqual(len(starts), 2)

    def test_detached_babysit_uses_detached_cost_fits_five_verifiers_and_skips_probe_fence(self):
        # #3458: at 180s elapsed, a synchronous 105s Antigravity start would hit start_deadline (180+105+25=310>250),
        # while detached mode uses START_COST_DETACHED (5s) + START_COST_DETACHED_SHARED (1s) and drops probe_fence,
        # launching all 5 verifiers in one wave with zero start_deadline.
        wave_sizes = []
        starts = []
        orig_wave = fw.run_start_wave

        def spy_wave(fn, cmds):
            wave_sizes.append(len(cmds))
            return orig_wave(fn, cmds)

        with tempfile.TemporaryDirectory() as root, \
                patch.dict(os.environ, {'STANDING_VERIFIER_TRIAL_LOG': os.path.join(root, 't.tsv')}), \
                patch.object(fw.time, 'time', Clock(180.0)), \
                patch.object(fw, 'run_start_wave', side_effect=spy_wave):
            fw.begin_pass_clock(now=T0)
            cfg = tier_config(root)
            cfg['babysit'].pop('per_pass_cap', None)
            _n, _lines, bits = fw.babysit_pass(
                cfg, {}, [],
                pr_fetch=lambda _r: [tier_pr(n, BIG_CODE) for n in (2, 3, 4, 5, 6)],
                start_worker=lambda c: starts.append(c) or fw.BabysitStartResult(0, '', 'ctx_%d' % len(starts), 'term_x'),
                pick=lambda *_a, **_k: {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'eligible': True}},
                owner_check=lambda _pr, **_kw: None,
                release_worker=lambda *_a, **_k: None,
                notify_worker=lambda *_a: None,
                now=10_000.0, term_times={}, standing_io=FakeIO(),
                detached_starts=True,
            )
        self.assertEqual(len(starts), 5, bits)
        self.assertEqual(wave_sizes, [5], 'detached mode must drop the serial probe_fence split')
        self.assertFalse([b for b in bits if b.startswith('start_deadline=')], bits)

    def test_issue_scan_stops_at_the_deadline_before_any_pr_row(self):
        starts = []
        head = 'a' * 40
        prs = [plain_pr(1, head=head, comments=[{'body': 'Checks: FAIL head=%s' % head}])]
        with patch.object(fw.time, 'time', Clock(260.0)):
            fw.begin_pass_clock(now=T0)
            _n, bits = fw.issue_scan_pass(
                tier_config('/tmp/app'), {'issue_scan_backlog_sweep_at': T0}, T0, [], list_issues=lambda _r: [],
                pr_fetch=lambda _r: prs, gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1], act=lambda _c: 0,
            )
        self.assertEqual(starts, [])
        self.assertIn('issue_scan_deadline', bits)

    def test_run_phase_skips_and_records_a_phase_past_the_deadline(self):
        calls = []
        with patch.object(fw.time, 'time', Clock(100.0)):
            fw.begin_pass_clock(now=T0)
            self.assertEqual(fw.run_phase('audit', lambda: calls.append('audit') or 'ran', 'skipped'), 'ran')
        with patch.object(fw.time, 'time', Clock(251.0)):
            self.assertEqual(fw.run_phase('stall', lambda: calls.append('stall') or 'ran', 'skipped'), 'skipped')
        self.assertEqual(calls, ['audit'])
        self.assertEqual(fw.pass_deadline_line(), 'pass deadline 250s: skipped stall')

    def test_issue_scan_breaks_without_calling_place_on_remote_when_budget_exhausted(self):
        # #3272: when even the cheapest start cannot fit the pass, break immediately and never
        # call remote admission, repo lookup, or brief-lint for remaining candidates.
        cfg = tier_config('/tmp/app')
        cfg['host_caps'] = {'local': 1, 'host-a': 8}
        cfg['work_order'] = {'min_active': 12, 'target_workers': 18, 'max_workers': 18}
        repo = cfg['issue_scan']['repos'][0]
        issues = [
            {
                'number': n,
                'title': 'feat: item %d' % n,
                'body': '## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/f%d.py\n' % n,
                'comments': [],
                'labels': [{'name': 'ready-for-agent'}, {'name': 'P1'}],
                'createdAt': '2026-01-01T00:00:00Z',
                'updatedAt': '2026-01-01T00:00:00Z',
            }
            for n in range(1, 16)
        ]
        for label, elapsed, workers in (
            ('floor_wave_exhausted', 211.0, []),  # 211 + 45 + 25 = 281 > PASS_KILL_LIMIT (280)
            ('normal_exhausted', 181.0, [         # 181 + 45 + 25 = 251 > PASS_HARD_END (250)
                {'dispatchId': 'd%d' % i, 'dispatchStatus': 'ready', 'terminalState': 'active',
                 '_task_title': '#%d|fullstack-dev' % (900 + i),
                 'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'host-a'}}}
                for i in range(12)
            ]),
        ):
            with self.subTest(case=label):
                remote_admits, lookups, lints, starts = [], [], [], []

                def admit(host, _c, _w):
                    if host == 'local':
                        return {'admitted': False, 'occupied': 1, 'cap': 1, 'reason': 'host_cap'}
                    remote_admits.append(host)
                    return {'admitted': True, 'occupied': 0, 'cap': 8}

                with patch.object(fw.time, 'time', Clock(elapsed)), \
                        patch.object(fw, 'run_gh', return_value=0), \
                        patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                        patch.object(fw, 'brief_lint_missing', side_effect=lambda p: (lints.append(p), [])[1]), \
                        patch.object(fw, '_host_maps_repo', return_value=True):
                    fw.begin_pass_clock(now=T0)
                    _n, bits = fw.issue_scan_pass(
                        cfg, {'issue_scan_backlog_sweep_at': T0}, T0, workers,
                        list_issues=lambda _r: issues,
                        pr_fetch=lambda _r: [],
                        list_claimed=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=admit,
                        repo_id_lookup=lambda h, r: (lookups.append((h, r)), 'rem-1')[1],
                        start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                        act=lambda _c: 0,
                    )
                self.assertEqual(starts, [], bits)
                self.assertEqual(remote_admits, [], bits)
                self.assertEqual(lookups, [], bits)
                self.assertEqual(lints, [], bits)
                for n in range(1, 16):
                    self.assertIn('issue_start_budget=%d' % n, bits)

    def test_issue_scan_skips_placement_for_doomed_floor_wave_builders_but_starts_cheaper_claude(self):
        # #3272: at 180s under floor_wave, builder cost (105s) does not fit (180+105+25=310>280),
        # so builders must skip remote placement, while a role:qa Claude issue (45s, 180+45+25=250<=280) starts.
        cfg = tier_config('/tmp/app')
        cfg['host_caps'] = {'local': 1, 'host-a': 8}
        cfg['work_order'] = {'min_active': 12, 'target_workers': 18, 'max_workers': 18}
        issues = [
            {
                'number': n,
                'title': 'feat: builder %d' % n,
                'body': '## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/b%d.py\n' % n,
                'comments': [],
                'labels': [{'name': 'ready-for-agent'}, {'name': 'P1'}],
                'createdAt': '2026-01-01T00:00:00Z',
                'updatedAt': '2026-01-01T00:00:00Z',
            }
            for n in range(1, 11)
        ] + [{
            'number': 99,
            'title': 'test: qa check',
            'body': '## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/qa.py\n',
            'comments': [],
            'labels': [{'name': 'ready-for-agent'}, {'name': 'P2'}, {'name': 'role:qa'}],
            'createdAt': '2026-01-01T00:00:00Z',
            'updatedAt': '2026-01-01T00:00:00Z',
        }]
        remote_admits, lookups, starts = [], [], []

        def admit(host, _c, _w):
            if host == 'local':
                return {'admitted': False, 'occupied': 1, 'cap': 1, 'reason': 'host_cap'}
            remote_admits.append(host)
            return {'admitted': True, 'occupied': 0, 'cap': 8}

        with patch.object(fw.time, 'time', Clock(180.0)), \
                patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, '_host_maps_repo', return_value=True):
            fw.begin_pass_clock(now=T0)
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': T0}, T0, [],
                list_issues=lambda _r: issues,
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=admit,
                repo_id_lookup=lambda h, r: (lookups.append((h, r)), 'rem-1')[1],
                pick_fn=lambda _role, **_kw: {'selected': {'provider': 'claude', 'model': 'opus'}},
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                act=lambda _c: 0,
            )
        self.assertEqual(len(starts), 1, bits)
        self.assertIn('issue_start=99', bits)
        self.assertEqual(len(remote_admits), 1, 'remote admit should run only for the one fitting issue')
        self.assertEqual(len(lookups), 1, 'repo lookup should run only for the one fitting issue')
        for n in range(1, 11):
            self.assertIn('issue_start_budget=%d' % n, bits)

    def test_issue_scan_caches_remote_placement_and_starts_full_floor_wave_with_large_backlog(self):
        # #3272: when active < min_active and 16 issues are ready-for-agent at 130s elapsed,
        # each uncached remote admit/lookup would cost ~4s and starve the pass to 0 starts.
        # Per-pass caching keeps pre-start overhead bounded so a full first wave starts.
        clock = Clock(130.0)
        cfg = tier_config('/tmp/app')
        cfg['host_caps'] = {'local': 1, 'host-a': 10, 'host-b': 10}
        cfg['work_order'] = {'min_active': 12, 'target_workers': 18, 'max_workers': 18}
        issues = [
            {
                'number': n,
                'title': 'feat: item %d' % n,
                'body': '## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/f%d.py\n' % n,
                'comments': [],
                'labels': [{'name': 'ready-for-agent'}, {'name': 'P1'}],
                'createdAt': '2026-01-01T00:00:00Z',
                'updatedAt': '2026-01-01T00:00:00Z',
            }
            for n in range(1, 17)
        ]
        remote_admits, lookups, local_selectors, starts = [], [], [], []

        def admit(host, _c, _w):
            if host == 'local':
                return {'admitted': False, 'occupied': 1, 'cap': 1, 'reason': 'host_cap'}
            clock.now += 4.0  # simulate real remote placement latency per uncached call
            remote_admits.append(host)
            return {'admitted': True, 'occupied': 0, 'cap': 10}

        def lookup(host, repo):
            clock.now += 4.0  # simulate remote `orca repo list --environment <host>` latency
            lookups.append((host, repo))
            return 'rem-' + host

        def start_worker(cmd):
            starts.append(cmd)
            clock.now += 5.0
            return 0

        with patch.object(fw.time, 'time', clock), \
                patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'lint_issue_body', return_value=('clean', [])), \
                patch.object(fw, 'brief_lint_missing', return_value=[]), \
                patch.object(fw, 'local_repo_selector', side_effect=lambda r: (local_selectors.append(r), 'id:loc')[1]), \
                patch.object(fw, '_host_maps_repo', return_value=True):
            fw.begin_pass_clock(now=T0)
            _n, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': T0}, T0, [],
                list_issues=lambda _r: issues,
                pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=admit,
                repo_id_lookup=lookup,
                start_worker=start_worker,
                act=lambda _c: 0,
            )
        started = [b for b in bits if b.startswith('issue_start=')]
        self.assertGreaterEqual(len(started), fw.ISSUE_START_WAVE, bits)
        # Freest-host placement balances across host-a and host-b; each host admit and (host, repo) lookup stays cached once (#3341).
        self.assertEqual(len(remote_admits), 2, 'each remote host admit should be cached once across the pass')
        self.assertEqual(len(lookups), 2, 'each (host, repo) lookup should be cached once across the pass')
        self.assertEqual(local_selectors, [], 'remote starts should not call local_repo_selector')


if __name__ == '__main__':
    unittest.main()
