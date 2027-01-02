"""Per-pass usage-gate pick cache, no_ui normalization, remote verifier short-circuit, and babysit probe soft budget (#3365)."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

NOW = 1_800_000_000.0
HEAD = 'a' * 40


def _proc(code, payload):
    return subprocess.CompletedProcess(['usage-gate'], code, stdout=json.dumps(payload), stderr='')


def _pr(number, builder_agent='antigravity', builder_model='gemini-4-neon-high', ui=False, secops=False):
    path = 'src/components/Button.tsx' if ui else 'script/foo.py'
    if secops:
        path = 'src/billing/checkout.ts'
    return {
        'number': number,
        'state': 'OPEN',
        'isDraft': False,
        'headRefOid': HEAD,
        'headRefName': f'feat-{number}',
        'title': f'feat {number}',
        'body': f'Builder: agent={builder_agent} model={builder_model}',
        'labels': [],
        'files': [{'path': path}],
        'statusCheckRollup': [{'__typename': 'CheckRun', 'name': 'ci', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
        'comments': [{'body': f'Review: PASS head={HEAD} model=claude-opus-5-5-high'}],
    }


def _cfg(root, remotes=()):
    host_caps = {'coord': 4}
    order = ['coord']
    for rhost in remotes:
        host_caps[rhost] = 4
        order.append(rhost)
    return {
        'local_host': 'coord',
        'host_caps': host_caps,
        'worker_placement': {'order': order},
        'babysit': {
            'enabled': True,
            'repos': ['o/r'],
            'startup': str(Path(root) / 'worker-startup.sh'),
            'run': 'run_1',
            'from_terminal': 'term_1',
            'repo_roots': {'o/r': str(root)},
        },
    }


class BabysitUsageCacheTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.log = Path(self.tmp.name) / 'fleet-watch.log'
        patcher = mock.patch.dict(os.environ, {'FLEET_WATCH_LOG_PATH': str(self.log)})
        patcher.start()
        self.addCleanup(patcher.stop)
        fw.USAGE_GATE_REFUSALS.clear()
        fw.USAGE_GATE_CALLS[0] = 0
        fw._PASS = None
        fw.end_pass_clock()
        self.addCleanup(self._cleanup_pass)

    def _cleanup_pass(self):
        fw._PASS = None
        fw.end_pass_clock()

    def test_pick_role_pass_cache_deduplicates_across_phases_and_ignores_no_ui(self):
        """5 calls in one pass hitting the same blocked tuple (mixed no_ui) invoke usage-gate.py only ONCE."""
        calls = []
        blocked = {
            'role': 'qa-sdet',
            'selected': None,
            'candidates': [
                {'provider': 'claude', 'model': 'opus', 'verdict': 'blocked', 'reason': 'weekly cap', 'eligible': False},
            ],
        }

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            return _proc(3, blocked)

        fw.begin_pass_counts()
        results = [
            fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', no_ui=False),
            fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', no_ui=True),
            fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', no_ui=False),
            fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', no_ui=True),
            fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', no_ui=False),
        ]
        self.assertEqual(len(calls), 1, calls)
        # Returned dicts are isolated copies: mutating one never corrupts the cached copy.
        results[0]['candidates'].clear()
        again = fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', no_ui=True)
        self.assertEqual(len(calls), 1)
        self.assertEqual(len(again['candidates']), 1)

    def test_mixed_no_ui_prs_with_blocked_verifier_and_remote_hosts_share_cache(self):
        """5 open PRs mixing UI and non-UI with the same blocked avoid_family probe local+remotes only once total."""
        prs = [_pr(100 + i, ui=(i % 2 == 0)) for i in range(5)]
        calls = []
        blocked = {
            'role': 'qa-sdet',
            'selected': None,
            'candidates': [
                {'provider': 'claude', 'model': 'opus', 'verdict': 'blocked', 'reason': 'weekly cap', 'eligible': False},
                {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'verdict': 'allowed', 'excluded_family': True, 'eligible': False},
            ],
        }

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            return _proc(3, blocked)

        def pick_with_run(role, **kw):
            return fw.pick_role(role, run=fake_run, **kw)

        fw.begin_pass_counts()
        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_needs_browser', side_effect=lambda _r, pr: pr['files'][0]['path'].endswith('.tsx')), \
                mock.patch.object(fw, 'secops_required_reason', return_value=''), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False):
            _n, lines, log_bits = fw.babysit_pass(
                _cfg(self.tmp.name, remotes=('mini1', 'mini2', 'mini3')),
                {}, workers=[], now=NOW,
                pr_fetch=lambda _r: prs,
                pick=pick_with_run,
                owner_check=lambda *_a, **_kw: None,
                sibling_fetch=lambda _c: [],
            )

        # 1 local + 3 remotes = 4 total (NOT 8 across no_ui=False/True, NOT 20 across 5 PRs).
        self.assertEqual(len(calls), 4, calls)
        for pr in prs:
            self.assertIn(f"pick_fail={pr['number']}:weekly cap", log_bits)
        self.assertEqual(len(lines), 5)

    def test_fleet_paused_local_pick_skips_all_remote_host_probes(self):
        """5 open PRs with mixed no_ui hit usage-gate.py ONCE total when local pick shows a fleet-wide pause."""
        prs = [_pr(200 + i, ui=(i % 2 == 0)) for i in range(5)]
        calls = []
        fleet_paused = {
            'role': 'qa-sdet',
            'selected': None,
            'candidates': [
                {
                    'provider': 'claude', 'model': 'opus', 'verdict': 'blocked',
                    'reason': 'paused until 2027-01-05: quota', 'fleet_pause': True, 'eligible': False,
                },
                {
                    'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'verdict': 'allowed',
                    'excluded_family': True, 'eligible': False,
                },
            ],
        }

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            return _proc(3, fleet_paused)

        def pick_with_run(role, **kw):
            return fw.pick_role(role, run=fake_run, **kw)

        fw.begin_pass_counts()
        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_needs_browser', side_effect=lambda _r, pr: pr['files'][0]['path'].endswith('.tsx')), \
                mock.patch.object(fw, 'secops_required_reason', return_value=''), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False):
            _n, _lines, log_bits = fw.babysit_pass(
                _cfg(self.tmp.name, remotes=('mini1', 'mini2', 'mini3')),
                {}, workers=[], now=NOW,
                pr_fetch=lambda _r: prs,
                pick=pick_with_run,
                owner_check=lambda *_a, **_kw: None,
                sibling_fetch=lambda _c: [],
            )

        self.assertEqual(len(calls), 1, calls)
        self.assertNotIn('--host', calls[0])
        for pr in prs:
            self.assertTrue(
                any(bit.startswith(f"pick_fail={pr['number']}:") and 'paused until' in bit for bit in log_bits),
                log_bits,
            )

    def test_distinct_tuples_remain_independent_and_succeed(self):
        """A cached no-pick for one (role, avoid_family) never blocks a distinct avoid_family or role."""
        calls = []

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            role = cmd[cmd.index('--role') + 1]
            avoid = cmd[cmd.index('--avoid-family') + 1] if '--avoid-family' in cmd else None
            if role == 'qa-sdet' and avoid == 'gemini':
                return _proc(3, {
                    'role': role, 'selected': None,
                    'candidates': [
                        {'provider': 'claude', 'model': 'opus', 'verdict': 'blocked',
                         'reason': 'paused until 2027-01-05', 'fleet_pause': True, 'eligible': False},
                    ],
                })
            return _proc(0, {
                'role': role,
                'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'verdict': 'allowed', 'eligible': True},
                'candidates': [
                    {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'verdict': 'allowed', 'eligible': True},
                ],
            })

        fw.begin_pass_counts()
        blocked_res = fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', avoid_model='gemini-4-neon-high', risk='low')
        self.assertIsNone(blocked_res.get('selected'))
        # Distinct avoid_family -> succeeds independently
        claude_builder_verifier = fw.pick_role('qa-sdet', run=fake_run, avoid_family='claude', avoid_model='opus')
        self.assertEqual(claude_builder_verifier['selected']['provider'], 'antigravity')
        # Distinct role -> succeeds independently
        builder_pick = fw.pick_role('fullstack-dev', run=fake_run)
        self.assertEqual(builder_pick['selected']['provider'], 'antigravity')
        self.assertEqual(len(calls), 3)

        # Now verify inside babysit_pass: blocked Gemini-built PRs never block a Claude-built PR in the same pass.
        prs = [
            _pr(301, builder_agent='antigravity', builder_model='gemini-4-neon-high', ui=True),
            _pr(302, builder_agent='antigravity', builder_model='gemini-4-neon-high', ui=False),
            _pr(303, builder_agent='claude', builder_model='opus', ui=False),
        ]
        started = []
        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_needs_browser', side_effect=lambda _r, pr: pr['files'][0]['path'].endswith('.tsx')), \
                mock.patch.object(fw, 'secops_required_reason', return_value=''), \
                mock.patch.object(fw, 'pr_open_now', return_value='OPEN'), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False):
            _n, _lines, log_bits = fw.babysit_pass(
                _cfg(self.tmp.name, remotes=('mini1',)),
                {}, workers=[], now=NOW,
                pr_fetch=lambda _r: prs,
                pick=lambda role, **kw: fw.pick_role(role, run=fake_run, **kw),
                start_worker=lambda cmd: started.append(cmd) or fw.BabysitStartResult(0, '', 'ctx_ok'),
                owner_check=lambda *_a, **_kw: None,
                sibling_fetch=lambda _c: [],
            )
        # Reused the _PASS cache entries from above; only the remote host for the Claude-built PR is a new probe (#3440).
        self.assertEqual(len(calls), 4, calls)
        self.assertEqual(calls[3][-2:], ['--host', 'mini1'])
        self.assertEqual(len(started), 1, log_bits)
        self.assertIn('verifier=303', log_bits)
        self.assertTrue(any(b.startswith('pick_fail=301:') for b in log_bits), log_bits)
        self.assertTrue(any(b.startswith('pick_fail=302:') for b in log_bits), log_bits)

    def test_cache_resets_cleanly_on_next_pass(self):
        """Starting a new pass via begin_pass_counts() clears cached no-pick entries."""
        calls = []
        state_allowed = [False]

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            if not state_allowed[0]:
                return _proc(3, {
                    'role': 'qa-sdet', 'selected': None,
                    'candidates': [{'provider': 'claude', 'model': 'opus', 'verdict': 'blocked', 'reason': 'weekly cap', 'eligible': False}],
                })
            return _proc(0, {
                'role': 'qa-sdet',
                'selected': {'provider': 'claude', 'model': 'opus', 'verdict': 'allowed', 'eligible': True},
                'candidates': [{'provider': 'claude', 'model': 'opus', 'verdict': 'allowed', 'eligible': True}],
            })

        # Pass 1: blocked, cached after 1st call
        fw.begin_pass_counts()
        self.assertIsNone(fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini').get('selected'))
        self.assertIsNone(fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', no_ui=True).get('selected'))
        self.assertEqual(len(calls), 1)

        # Pass 2: provider recovered -> cache is cleared so fresh probe succeeds
        state_allowed[0] = True
        fw.begin_pass_counts()
        res2 = fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini')
        self.assertEqual(res2['selected']['provider'], 'claude')
        self.assertEqual(len(calls), 2)

    def test_babysit_probe_soft_guard_prevents_starving_issue_scan(self):
        """Slow blocked verifier probes hit babysit soft probe budget and leave time for issue_scan builders."""
        t0 = NOW
        clock = [t0 + 26.0]  # simulate reconcile taking 26s before babysit

        def fake_time():
            return clock[0]

        prs = [
            _pr(401, builder_agent='antigravity', builder_model='gemini-4-neon-high', ui=True, secops=True),
            _pr(402, builder_agent='claude', builder_model='opus', ui=False, secops=True),
            _pr(403, builder_agent='gpt', builder_model='gpt-5', ui=False, secops=True),
        ]
        calls = []

        def slow_run(cmd, **_kw):
            calls.append(cmd)
            clock[0] += 12.0  # each slow blocked subprocess burns 12s
            return _proc(3, {
                'role': 'qa-sdet', 'selected': None,
                'candidates': [{'provider': 'claude', 'model': 'opus', 'verdict': 'blocked', 'reason': 'weekly cap', 'eligible': False}],
            })

        with mock.patch.object(fw.time, 'time', side_effect=fake_time), \
                mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_needs_browser', return_value=False), \
                mock.patch.object(fw, 'secops_required_reason', return_value='money path'), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False):
            fw.begin_pass_counts()
            fw.begin_pass_clock(now=t0)
            _n, _lines, log_bits = fw.babysit_pass(
                _cfg(self.tmp.name, remotes=('mini1', 'mini2', 'mini3')),
                {}, workers=[], now=clock[0],
                pr_fetch=lambda _r: prs,
                pick=lambda role, **kw: fw.pick_role(role, run=slow_run, **kw),
                owner_check=lambda *_a, **_kw: None,
                sibling_fetch=lambda _c: [],
            )
            # Soft probe budget stopped babysit after a handful of slow probes instead of burning 100s+
            self.assertLessEqual(len(calls), 4, (len(calls), log_bits))
            self.assertTrue(
                any('probe_budget=' in bit for bit in log_bits),
                log_bits,
            )
            # issue_scan still has plenty of budget to start ready builders (both floor-wave AGY and normal)!
            self.assertTrue(fw.start_fits_pass(fw.START_COST_AGY, floor_wave=True), clock[0] - t0)
            self.assertTrue(fw.start_fits_pass(fw.START_COST_OTHER), clock[0] - t0)

    def test_runtime_pause_write_invalidates_pass_pick_cache(self):
        """Writing a new mid-pass runtime pause clears _PASS.pick_cache so stale allowed picks are never reused."""
        calls = []

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            return _proc(0, {
                'role': 'qa-sdet',
                'selected': {'provider': 'claude', 'model': 'fable', 'verdict': 'allowed', 'eligible': True},
                'candidates': [{'provider': 'claude', 'model': 'fable', 'verdict': 'allowed', 'eligible': True}],
            })

        fw.begin_pass_counts()
        fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini')
        fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini')
        self.assertEqual(len(calls), 1)

        pauses_path = Path(self.tmp.name) / 'runtime-pauses.json'
        res = fw.write_claude_model_runtime_pause(
            'fable', '2027-01-20T00:00:00Z', 'limit hit', now=NOW, path=str(pauses_path),
        )
        self.assertTrue(res['ok'] and res['written'], res)

        fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini')
        self.assertEqual(len(calls), 2)

    def test_distinct_avoid_models_do_not_share_pick_cache(self):
        """Two picks in one pass with different avoid_model values never share one cached entry (#3604)."""
        calls = []

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            avoid_model = cmd[cmd.index('--avoid-model') + 1] if '--avoid-model' in cmd else ''
            other = 'gemini-helium-high' if 'neon' in avoid_model else 'gemini-4-neon-high'
            cand = {
                'provider': 'antigravity', 'model': other, 'verdict': 'allowed',
                'excluded_family': True, 'eligible': False, 'same_family_fallback': True,
            }
            return _proc(0, {'role': 'qa-sdet', 'selected': cand, 'candidates': [cand]})

        fw.begin_pass_counts()
        r1 = fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', avoid_model='gemini-4-neon-high')
        r2 = fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', avoid_model='gemini-helium-high')
        r3 = fw.pick_role('qa-sdet', run=fake_run, avoid_family='gemini', avoid_model='gemini-4-neon-high')
        self.assertEqual(len(calls), 2, calls)
        self.assertEqual(r1['selected']['model'], 'gemini-helium-high')
        self.assertEqual(r2['selected']['model'], 'gemini-4-neon-high')
        self.assertEqual(r3['selected']['model'], 'gemini-helium-high')


if __name__ == '__main__':
    unittest.main()
