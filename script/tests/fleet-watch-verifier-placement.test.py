"""#3440: a verifier picked on the coordinator's own Antigravity headroom is always started with a host it can use.
Unpinned, placement could put it on a remote host with no Antigravity left, and the usage gate refused it every pass.

Run: python3 script/tests/fleet-watch-verifier-placement.test.py"""
import importlib.util
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SCRIPT = Path(__file__).resolve().parent.parent / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_verifier_placement', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

HEAD = 'a' * 40
GEMINI = 'gemini-4-neon-high'


def agy(headroom):
    return {'provider': 'antigravity', 'model': GEMINI, 'headroom': headroom,
            'verdict': 'allowed' if headroom else 'blocked', 'eligible': bool(headroom)}


def pick_with(headroom):
    """What usage-gate.py pick answers for a Claude Opus builder on a host with this much Antigravity left."""
    if headroom:
        return {'selected': agy(headroom), 'candidates': [agy(headroom)]}
    fable = {'provider': 'claude', 'model': 'fable', 'verdict': 'allowed', 'headroom': 60.0,
             'eligible': False, 'excluded_family': True, 'same_family_fallback': True}
    return {'selected': fable, 'candidates': [agy(0.0), fable]}


class VerifierPlacementTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='fw-verifier-placement-')
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        env = mock.patch.dict(os.environ, {'AGY_UNAVAILABLE_STATE': str(self.tmp / 'agy-unavailable.json')})
        env.start()
        self.addCleanup(env.stop)

    def run_pass(self, headroom, files=('script/a.py',), **config):
        """One babysit pass over one Claude-built PR. Returns (start commands, report lines, log bits)."""
        root = self.tmp / 'repo'
        root.mkdir(exist_ok=True)
        cfg = {
            'local_host': 'coord',
            'host_caps': {'coord': 2, 'hosta': 2, 'hostb': 2},
            'worker_placement': {'order': ['coord', 'hosta', 'hostb']},
            'babysit': {
                'enabled': True, 'repos': ['o/r'], 'startup': str(self.tmp / 'worker-startup.sh'),
                'run': 'run_1', 'from_terminal': 'term_1', 'repo_roots': {'o/r': str(root)},
            },
            **config,
        }
        row = {
            'number': 42, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'headRefName': 'feat-42',
            'title': 'feat', 'body': 'Builder: agent=claude model=opus', 'labels': [],
            'files': [{'path': path} for path in files], 'comments': [],
        }
        started = []

        def pick(role, avoid_family=None, avoid_provider=None, no_ui=False, host=None):
            return pick_with(headroom.get(host or 'coord', 0.0))

        def start(cmd):
            started.append(cmd)
            self.brief = Path(cmd[cmd.index('--spec') + 1]).read_text()  # removed once the start returns
            return fw.BabysitStartResult(0, '', 'dsp_1')

        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_open_now', return_value='OPEN'), \
                mock.patch.object(fw, 'pr_needs_browser', return_value=False), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False), \
                mock.patch.object(fw, 'live_verifier_for_pr', return_value=False):
            _notices, lines, bits = fw.babysit_pass(
                cfg, {}, [], dry_run=False, now=time.time(), pr_fetch=lambda _repo: [row], pick=pick,
                start_worker=start, owner_check=lambda *_a, **_kw: '', sibling_fetch=lambda _cfg: [],
            )
        return started, lines, bits

    def assert_start(self, result, agent, model, host):
        """One verifier started with this agent and model, pinned to `host` (None: --local-only)."""
        started, lines, bits = result
        self.assertEqual(len(started), 1, (lines, bits))
        cmd = started[0]
        self.assertEqual((cmd[cmd.index('--agent') + 1], cmd[cmd.index('--model') + 1]), (agent, model))
        self.assertEqual('--local-only' in cmd, host is None, cmd)
        self.assertEqual(cmd[cmd.index('--on') + 1] if '--on' in cmd else None, host, cmd)

    def test_only_the_coordinator_has_headroom_starts_there(self):
        self.assert_start(self.run_pass({'coord': 41.0}), 'antigravity', GEMINI, None)

    def test_a_remote_host_with_headroom_is_pinned(self):
        self.assert_start(self.run_pass({'coord': 41.0, 'hostb': 70.0}), 'antigravity', GEMINI, 'hostb')

    def test_simulator_pr_takes_the_remote_hosts_own_model(self):
        self.assert_start(
            self.run_pass({'coord': 41.0}, files=('ios/App.swift',), ios_hosts=['hosta']), 'claude', 'fable', 'hosta')
        self.assertIn('Tag the Verdict same-family-different-model', self.brief)

    def test_simulator_pr_stays_on_a_coordinator_that_has_simulators(self):
        self.assert_start(
            self.run_pass({'coord': 41.0}, files=('ios/App.swift',), ios_hosts=['coord', 'hosta']),
            'antigravity', GEMINI, None)

    def test_a_host_that_cannot_run_the_pr_is_never_pinned(self):
        self.assert_start(
            self.run_pass({'coord': 41.0, 'hostb': 70.0}, files=('android/A.kt',), android_hosts=['hosta']),
            'claude', 'fable', 'hosta')
        self.assert_start(
            self.run_pass({'coord': 41.0, 'hostb': 70.0}, host_caps={'coord': 2, 'hosta': 2, 'hostb': 0}),
            'antigravity', GEMINI, None)

    def test_a_standing_verifier_still_goes_first(self):
        routed = []
        with mock.patch.object(fw, 'standing_settings', return_value={**fw.STANDING_DEFAULTS, 'enabled': True}), \
                mock.patch.object(fw, 'standing_route', side_effect=lambda *a, **_kw: routed.append(a) or 'assigned'):
            started, lines, _bits = self.run_pass({'coord': 41.0, 'hostb': 70.0})
        self.assertEqual((len(routed), started), (1, []), lines)

    def test_no_host_can_take_the_pr_starts_nothing(self):
        started, lines, bits = self.run_pass({'coord': 41.0}, files=('ios/App.swift',), ios_hosts=[])
        self.assertEqual(started, [])
        self.assertTrue(any('no-verifier-host' in line for line in lines), lines)
        self.assertIn('verifier_host_fail=42', bits)

    def test_a_fleet_without_remote_hosts_is_left_to_placement(self):
        started, _lines, _bits = self.run_pass(
            {'coord': 41.0}, host_caps={'coord': 2}, worker_placement={'order': ['coord']})
        self.assertEqual(len(started), 1)
        self.assertFalse({'--on', '--local-only'} & set(started[0]))


class GeminiSameFamilyFallbackTest(unittest.TestCase):
    """#3604: verifier and reviewer-retry picks pass --avoid-model so Gemini authors fall back when Claude is blocked."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='fw-gemini-fallback-')
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        env = mock.patch.dict(os.environ, {'AGY_UNAVAILABLE_STATE': str(self.tmp / 'agy-unavailable.json')})
        env.start()
        self.addCleanup(env.stop)
        fw.USAGE_GATE_REFUSALS.clear()
        fw.USAGE_GATE_CALLS[0] = 0
        fw._PASS = None
        fw.end_pass_clock()
        self.addCleanup(self._cleanup_pass)

    def _cleanup_pass(self):
        fw._PASS = None
        fw.end_pass_clock()

    def _cfg(self, remotes=()):
        root = self.tmp / 'repo'
        root.mkdir(exist_ok=True)
        host_caps = {'coord': 4}
        order = ['coord']
        for host in remotes:
            host_caps[host] = 4
            order.append(host)
        return {
            'local_host': 'coord',
            'host_caps': host_caps,
            'worker_placement': {'order': order},
            'babysit': {
                'enabled': True, 'repos': ['o/r'], 'startup': str(self.tmp / 'worker-startup.sh'),
                'run': 'run_1', 'from_terminal': 'term_1', 'repo_roots': {'o/r': str(root)},
            },
        }

    def _pr(self, number, model, review_passed=True):
        comments = [{'body': f'Review: PASS head={HEAD} model=claude-opus-5-5-high'}] if review_passed else []
        return {
            'number': number, 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD,
            'headRefName': f'feat-{number}', 'title': f'feat {number}',
            'body': f'Builder: agent=antigravity model={model}', 'labels': [],
            'files': [{'path': 'script/a.py'}], 'comments': comments,
            'statusCheckRollup': [{'name': 'head-checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
        }

    def _fake_gate_run(self, calls, claude_allowed=False, force_same_model=False):
        import json
        import subprocess

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            role = cmd[cmd.index('--role') + 1]
            avoid_family = cmd[cmd.index('--avoid-family') + 1] if '--avoid-family' in cmd else None
            avoid_model = cmd[cmd.index('--avoid-model') + 1] if '--avoid-model' in cmd else None
            if claude_allowed:
                payload = {
                    'role': role,
                    'selected': {'provider': 'claude', 'model': 'opus', 'verdict': 'allowed', 'headroom': 55.0, 'eligible': True},
                    'candidates': [
                        {'provider': 'claude', 'model': 'opus', 'verdict': 'allowed', 'headroom': 55.0, 'eligible': True},
                        {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'verdict': 'allowed', 'headroom': 80.0,
                         'excluded_family': True, 'eligible': False},
                    ],
                }
                return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(payload), stderr='')
            blocked_claude = {'provider': 'claude', 'model': 'opus', 'verdict': 'blocked', 'reason': 'weekly cap', 'eligible': False}
            if avoid_family == 'gemini' and avoid_model:
                if force_same_model:
                    other = avoid_model
                elif 'neon' in avoid_model.lower():
                    other = 'gemini-helium-high'
                else:
                    other = 'gemini-4-neon-high'
                fallback = {
                    'provider': 'antigravity', 'model': other, 'verdict': 'allowed', 'headroom': 80.0,
                    'excluded_family': True, 'eligible': False, 'same_family_fallback': True,
                }
                payload = {'role': role, 'selected': fallback, 'candidates': [blocked_claude, fallback]}
                return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(payload), stderr='')
            payload = {'role': role, 'selected': None, 'candidates': [blocked_claude]}
            return subprocess.CompletedProcess(cmd, 3, stdout=json.dumps(payload), stderr='')

        return fake_run

    def test_neon_pr_with_claude_blocked_passes_avoid_model_and_starts_helium_tagged(self):
        calls, started, briefs = [], [], []
        fake_run = self._fake_gate_run(calls, claude_allowed=False)

        def start(cmd):
            started.append(cmd)
            briefs.append(Path(cmd[cmd.index('--spec') + 1]).read_text())
            return fw.BabysitStartResult(0, '', 'dsp_1')

        fw.begin_pass_counts()
        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_open_now', return_value='OPEN'), \
                mock.patch.object(fw, 'pr_needs_browser', return_value=False), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False), \
                mock.patch.object(fw, 'live_verifier_for_pr', return_value=False):
            _notices, lines, bits = fw.babysit_pass(
                self._cfg(), {}, [], dry_run=False, now=time.time(),
                pr_fetch=lambda _repo: [self._pr(42, 'gemini-4-neon-high')],
                pick=lambda role, **kw: fw.pick_role(role, run=fake_run, **kw),
                start_worker=start,
                owner_check=lambda *_a, **_kw: '',
                sibling_fetch=lambda _cfg: [],
            )
        self.assertEqual(len(calls), 1, calls)
        self.assertIn('--avoid-family', calls[0])
        self.assertIn('--avoid-model', calls[0])
        self.assertEqual(calls[0][calls[0].index('--avoid-model') + 1], 'gemini-4-neon-high')
        self.assertEqual(len(started), 1, (lines, bits))
        cmd = started[0]
        self.assertEqual((cmd[cmd.index('--agent') + 1], cmd[cmd.index('--model') + 1]),
                         ('antigravity', 'gemini-helium-high'))
        self.assertIn('Tag the Verdict same-family-different-model', briefs[0])

    def test_reviewer_retry_pick_passes_avoid_model_and_reruns_with_helium(self):
        calls, reruns = [], []
        fake_run = self._fake_gate_run(calls, claude_allowed=False)
        failed_run = {
            'databaseId': 9901, 'status': 'completed', 'conclusion': 'failure',
            'headSha': HEAD, 'headBranch': 'feat-42', 'result': 'no_reviewer',
        }
        fw.begin_pass_counts()
        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=False), \
                mock.patch.object(fw, 'pr_needs_browser', return_value=False), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False), \
                mock.patch.object(fw, 'live_verifier_for_pr', return_value=False):
            _notices, lines, bits = fw.babysit_pass(
                self._cfg(), {}, [], dry_run=False, now=time.time(),
                pr_fetch=lambda _repo: [self._pr(42, 'gemini-4-neon-high', review_passed=False)],
                runner_fetch=lambda _repo: {'runners': [{'status': 'online', 'labels': [{'name': 'review'}]}]},
                review_runs_fetch=lambda _repo: [failed_run],
                run_rerun=lambda cmd: reruns.append(cmd) or 0,
                pick=lambda role, **kw: fw.pick_role(role, run=fake_run, **kw),
                start_worker=lambda _cmd: fw.BabysitStartResult(0, '', 'dsp_1'),
                owner_check=lambda *_a, **_kw: '',
                sibling_fetch=lambda _cfg: [],
            )
        self.assertEqual(len(calls), 1, (calls, lines, bits))
        self.assertEqual(calls[0][calls[0].index('--role') + 1], 'reviewer')
        self.assertEqual(calls[0][calls[0].index('--avoid-family') + 1], 'gemini')
        self.assertIn('--avoid-model', calls[0])
        self.assertEqual(calls[0][calls[0].index('--avoid-model') + 1], 'gemini-4-neon-high')
        self.assertEqual(len(reruns), 1, (lines, bits))
        self.assertTrue(any('reviewer=antigravity/gemini-helium-high' in line for line in lines), lines)

    def test_two_prs_by_different_gemini_models_do_not_share_one_saved_pick(self):
        calls, started, briefs = [], [], []
        fake_run = self._fake_gate_run(calls, claude_allowed=False)

        def start(cmd):
            started.append(cmd)
            briefs.append(Path(cmd[cmd.index('--spec') + 1]).read_text())
            return fw.BabysitStartResult(0, '', f'dsp_{len(started)}')

        fw.begin_pass_counts()
        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_open_now', return_value='OPEN'), \
                mock.patch.object(fw, 'pr_needs_browser', return_value=False), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False), \
                mock.patch.object(fw, 'live_verifier_for_pr', return_value=False):
            _notices, lines, bits = fw.babysit_pass(
                self._cfg(), {}, [], dry_run=False, now=time.time(),
                pr_fetch=lambda _repo: [
                    self._pr(42, 'gemini-4-neon-high'),
                    self._pr(43, 'gemini-helium-high'),
                ],
                pick=lambda role, **kw: fw.pick_role(role, run=fake_run, **kw),
                start_worker=start,
                owner_check=lambda *_a, **_kw: '',
                sibling_fetch=lambda _cfg: [],
            )
        self.assertEqual(len(calls), 2, calls)
        seen_avoid_models = [c[c.index('--avoid-model') + 1] for c in calls if '--avoid-model' in c]
        self.assertEqual(seen_avoid_models, ['gemini-4-neon-high', 'gemini-helium-high'])
        self.assertEqual(len(started), 2, (lines, bits))
        by_name = {cmd[cmd.index('--name') + 1]: cmd[cmd.index('--model') + 1] for cmd in started}
        self.assertEqual(by_name, {'verify-42': 'gemini-helium-high', 'verify-43': 'gemini-4-neon-high'})
        for brief in briefs:
            self.assertIn('Tag the Verdict same-family-different-model', brief)

    def test_negative_model_never_verifies_own_pr_and_claude_still_wins(self):
        # 1. A fallback naming the builder's own Gemini model (exact or variant) is refused.
        calls, started = [], []
        same_run = self._fake_gate_run(calls, claude_allowed=False, force_same_model=True)
        fw.begin_pass_counts()
        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_open_now', return_value='OPEN'), \
                mock.patch.object(fw, 'pr_needs_browser', return_value=False), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False), \
                mock.patch.object(fw, 'live_verifier_for_pr', return_value=False):
            _notices, lines, bits = fw.babysit_pass(
                self._cfg(), {}, [], dry_run=False, now=time.time(),
                pr_fetch=lambda _repo: [self._pr(42, 'gemini-4-neon-high')],
                pick=lambda role, **kw: fw.pick_role(role, run=same_run, **kw),
                start_worker=lambda cmd: started.append(cmd) or fw.BabysitStartResult(0, '', 'dsp_1'),
                owner_check=lambda *_a, **_kw: '',
                sibling_fetch=lambda _cfg: [],
            )
        self.assertEqual(started, [], (lines, bits))
        self.assertTrue(any('no-pick' in line for line in lines), lines)
        self.assertIsNone(fw.choose_pick(
            {'selected': {'provider': 'antigravity', 'model': 'gemini-4-neon-low', 'verdict': 'allowed',
                          'same_family_fallback': True, 'eligible': False}},
            avoid=('antigravity', 'gemini-4-neon-high'),
        ))

        # 2. When Claude has room, Claude still wins with no same-family-different-model tag.
        calls_cl, started_cl, briefs_cl = [], [], []
        claude_run = self._fake_gate_run(calls_cl, claude_allowed=True)

        def start_cl(cmd):
            started_cl.append(cmd)
            briefs_cl.append(Path(cmd[cmd.index('--spec') + 1]).read_text())
            return fw.BabysitStartResult(0, '', 'dsp_cl')

        fw.begin_pass_counts()
        with mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_open_now', return_value='OPEN'), \
                mock.patch.object(fw, 'pr_needs_browser', return_value=False), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False), \
                mock.patch.object(fw, 'live_verifier_for_pr', return_value=False):
            _notices, lines, bits = fw.babysit_pass(
                self._cfg(), {}, [], dry_run=False, now=time.time(),
                pr_fetch=lambda _repo: [self._pr(42, 'gemini-4-neon-high')],
                pick=lambda role, **kw: fw.pick_role(role, run=claude_run, **kw),
                start_worker=start_cl,
                owner_check=lambda *_a, **_kw: '',
                sibling_fetch=lambda _cfg: [],
            )
        self.assertEqual(len(started_cl), 1, (lines, bits))
        self.assertEqual((started_cl[0][started_cl[0].index('--agent') + 1],
                          started_cl[0][started_cl[0].index('--model') + 1]),
                         ('claude', 'opus'))
        self.assertNotIn('same-family-different-model', briefs_cl[0])

        # 3. Standing verifier (gemini-4-neon-high) is skipped when falling back to gemini-helium-high.
        calls_st, started_st, routed_st = [], [], []
        st_run = self._fake_gate_run(calls_st, claude_allowed=False)
        fw.begin_pass_counts()
        with mock.patch.object(fw, 'standing_settings', return_value={**fw.STANDING_DEFAULTS, 'enabled': True, 'hosts': ['hostb']}), \
                mock.patch.object(fw, 'standing_route', side_effect=lambda *a, **_kw: routed_st.append(a) or 'assigned'), \
                mock.patch.object(fw, 'head_checks_status', return_value='SUCCESS'), \
                mock.patch.object(fw, 'rework_needed_at_head', return_value=False), \
                mock.patch.object(fw, 'review_passed_at_head', return_value=True), \
                mock.patch.object(fw, 'pr_open_now', return_value='OPEN'), \
                mock.patch.object(fw, 'pr_needs_browser', return_value=False), \
                mock.patch.object(fw, 'body_gate_blocks_verifier', return_value=False), \
                mock.patch.object(fw, 'live_verifier_for_pr', return_value=False):
            fw.babysit_pass(
                self._cfg(), {}, [], dry_run=False, now=time.time(),
                pr_fetch=lambda _repo: [self._pr(42, 'gemini-4-neon-high')],
                pick=lambda role, **kw: fw.pick_role(role, run=st_run, **kw),
                start_worker=lambda cmd: started_st.append(cmd) or fw.BabysitStartResult(0, '', 'dsp_st'),
                owner_check=lambda *_a, **_kw: '',
                sibling_fetch=lambda _cfg: [],
            )
        self.assertEqual(routed_st, [])
        self.assertEqual(len(started_st), 1)
        self.assertEqual(started_st[0][started_st[0].index('--model') + 1], 'gemini-helium-high')


if __name__ == '__main__':
    unittest.main()
