"""#2374: fleet-watch stops pre-picking builder providers, passes task-fit flags, survives a busy Grok slot,
and never loops on a refused Copilot or Grok start."""
import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401,E402
from test_fleet_watch_park import REPO, failing_review_pr, scan_config  # noqa: E402

spec = importlib.util.spec_from_file_location('fleet_watch_2374', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

NOW = 1_700_000_000.0
HEAD = 'a' * 40
VALID_BRIEF = (
    '## Acceptance\n- [ ] Works\n\n'
    '## Out of scope\nNothing else.\n\n'
    '## Allowed files\n- script/a.sh\n\n'
    '## Verify\nbash script/checks-local.sh\n\n'
    'Grill approved: owner 2026-12-06\n'
)


def ready_issue(number, labels=('ready-for-agent',), title='Fix something', body=VALID_BRIEF, created=None):
    return {
        'number': number,
        'title': title,
        'body': body,
        'labels': [{'name': name} for name in labels],
        'createdAt': created or ('2026-01-%02dT00:00:00Z' % number),
        'updatedAt': '2026-01-01T00:00:00Z',
    }


def make_usage_gate_stub(directory, log_path, check_results=None, pick_result=None):
    """Executable USAGE_GATE_CLI stub that logs every invocation (subcommand + argv)."""
    cli = Path(directory) / 'usage-gate-stub'
    state_json = Path(directory) / 'stub-cfg.json'
    state_json.write_text(json.dumps({
        'log': str(log_path),
        'check': check_results or {},
        'pick': pick_result or {'selected': {'provider': 'claude', 'model': 'opus', 'eligible': True}, 'candidates': []},
    }))
    cli.write_text(
        '#!/usr/bin/env python3\n'
        'import json, sys\n'
        f'cfg = json.load(open({str(state_json)!r}))\n'
        'with open(cfg["log"], "a") as fh:\n'
        '    fh.write(json.dumps(sys.argv[1:]) + "\\n")\n'
        'cmd = sys.argv[1] if len(sys.argv) > 1 else ""\n'
        'if cmd == "check":\n'
        '    prov = sys.argv[sys.argv.index("--provider") + 1] if "--provider" in sys.argv else ""\n'
        '    res = cfg["check"].get(prov, {"code": 0, "body": {"provider": prov, "verdict": "allowed"}})\n'
        '    print(json.dumps(res.get("body", {})))\n'
        '    raise SystemExit(res.get("code", 0))\n'
        'if cmd == "pick":\n'
        '    print(json.dumps(cfg["pick"]))\n'
        '    raise SystemExit(0 if cfg["pick"].get("selected") else 3)\n'
        'raise SystemExit(0)\n'
    )
    cli.chmod(cli.stat().st_mode | stat.S_IXUSR)
    return cli


class BuilderStartsMakeZeroPickCalls(unittest.TestCase):
    """Acceptance #1: builder starts from fleet-watch make ZERO usage-gate.py pick calls and pass task-fit flags."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / 'app'
        self.root.mkdir()
        self.log_path = Path(self.tmp.name) / 'ug.log'

    def logged_calls(self):
        if not self.log_path.exists():
            return []
        return [json.loads(line) for line in self.log_path.read_text().splitlines() if line.strip()]

    def test_builder_issues_and_rework_make_zero_pick_calls_and_forward_task_fit_flags(self):
        cli = make_usage_gate_stub(self.tmp.name, self.log_path)
        cfg = scan_config(str(self.root))
        cfg['issue_scan']['role'] = 'fullstack-dev'
        cfg['runs'] = [{'id': 'run_1', 'terminal': 'term_coord'}]
        cfg['host_caps'] = {'local': 8}
        issues = [
            ready_issue(1, ('ready-for-agent', 'size:S'), title='Small chore'),
            ready_issue(2, ('ready-for-agent', 'size:S'), title='Small payment webhook fix'),
            ready_issue(3, ('ready-for-agent', 'size:L'), title='Large refactor'),
            ready_issue(4, ('ready-for-agent',), title='Plain medium feature'),
            ready_issue(5, ('ready-for-agent',), title='Auth permissions update'),
        ]
        rework_pr = {
            **failing_review_pr(70, HEAD),
            'title': 'Wallet balance check',
            'body': 'Closes #70',
            'files': [{'path': 'script/a.sh'}],
            'labels': [{'name': 'size:L'}],
        }
        starts = []
        state = {'issue_scan_backlog_sweep_at': NOW}
        with patch.dict(os.environ, {'USAGE_GATE_CLI': str(cli)}), \
                patch.object(fw, 'rpc', return_value={'repos': []}), \
                patch.object(fw, 'run_gh', return_value=0), \
                patch.object(fw, 'pr_base_ref', return_value='main'), \
                patch.object(fw, 'issue_label_names', return_value=['size:L']):
            fw.apply_active_run(cfg, resolve_handle=lambda _run: 'term_coord')
            fw.issue_scan_pass(
                cfg, state, NOW, [],
                list_issues=lambda _r: issues,
                pr_fetch=lambda _r: [rework_pr],
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda cmd: starts.append(cmd) or 0,
                start_detached=lambda *_a, **_k: 0,
                checks_lock_live=lambda _root: False,
                act=lambda _c: 0,
            )

        calls = self.logged_calls()
        pick_calls = [c for c in calls if c and c[0] == 'pick']
        self.assertEqual(pick_calls, [], f'fleet-watch must make ZERO pick calls for builders, got: {pick_calls}')

        by_title = {cmd[cmd.index('--title') + 1]: cmd for cmd in starts}
        self.assertEqual(set(by_title), {
            '#70|fullstack-dev',
            '#1|fullstack-dev-small',
            '#2|fullstack-dev-small',
            '#3|fullstack-dev',
            '#4|fullstack-dev',
            '#5|fullstack-dev',
        })
        for title, cmd in by_title.items():
            self.assertNotIn('--agent', cmd, title)
            self.assertNotIn('--model', cmd, title)
        # #1: size:S non-sensitive -> --bounded only
        self.assertIn('--bounded', by_title['#1|fullstack-dev-small'])
        self.assertNotIn('--sensitive', by_title['#1|fullstack-dev-small'])
        # #2: size:S sensitive -> --sensitive, NOT --bounded
        self.assertIn('--sensitive', by_title['#2|fullstack-dev-small'])
        self.assertNotIn('--bounded', by_title['#2|fullstack-dev-small'])
        # #3: size:L -> --tier strong, NOT --bounded
        self.assertIn('--tier', by_title['#3|fullstack-dev'])
        self.assertEqual(by_title['#3|fullstack-dev'][by_title['#3|fullstack-dev'].index('--tier') + 1], 'strong')
        self.assertNotIn('--bounded', by_title['#3|fullstack-dev'])
        # #4: plain M -> no --bounded, no --sensitive, no --tier
        self.assertNotIn('--bounded', by_title['#4|fullstack-dev'])
        self.assertNotIn('--sensitive', by_title['#4|fullstack-dev'])
        self.assertNotIn('--tier', by_title['#4|fullstack-dev'])
        # #5: sensitive M -> --sensitive
        self.assertIn('--sensitive', by_title['#5|fullstack-dev'])
        # #70: strong + sensitive rework -> --tier strong and --sensitive, no --agent/--model
        self.assertIn('--tier', by_title['#70|fullstack-dev'])
        self.assertIn('--sensitive', by_title['#70|fullstack-dev'])

    def test_non_builder_role_still_calls_usage_gate_pick(self):
        """Sanity check that the USAGE_GATE_CLI stub really counts pick calls when non-builder roles pick."""
        cli = make_usage_gate_stub(self.tmp.name, self.log_path)
        cfg = scan_config(str(self.root))
        starts = []
        with patch.dict(os.environ, {'USAGE_GATE_CLI': str(cli)}), \
                patch.object(fw, 'rpc', return_value={'repos': []}), \
                patch.object(fw, 'run_gh', return_value=0):
            fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda _r: [ready_issue(9, ('ready-for-agent', 'role:qa'), title='QA check')],
                pr_fetch=lambda _r: [],
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda cmd: starts.append(cmd) or 0,
                act=lambda _c: 0,
            )
        pick_calls = [c for c in self.logged_calls() if c and c[0] == 'pick']
        self.assertEqual(len(pick_calls), 1, pick_calls)
        self.assertIn('--agent', starts[0])


class SpillAndBusyGrokSlot(unittest.TestCase):
    """Acceptances #3 and #4: size:S spill to non-grok host and busy Grok slot scan continuation."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / 'app'
        self.root.mkdir()

    def test_size_s_spill_to_non_grok_host_passes_bounded_and_on_without_prepicking_grok(self):
        pull = Path(self.tmp.name) / 'fleet-pull.json'
        pull.write_text(json.dumps({'grok_hosts': ['local']}))
        cfg = {
            'local_host': 'local',
            'issue_scan': {
                'enabled': True, 'repos': [REPO], 'run': 'run_x', 'from_terminal': 'term_coord',
                'host': 'local', 'role': 'fullstack-dev', 'repo_roots': {REPO: str(self.root)},
            },
            'host_caps': {'local': 1, 'host-nogrok': 4},
            'worker_placement': {'repos': {'host-nogrok': {REPO: 'id:rem-1'}}},
        }
        starts = []
        with patch.dict(os.environ, {'FLEET_PULL_CONFIG': str(pull)}), \
                patch.object(fw, 'rpc', return_value={'repos': []}), \
                patch.object(fw, 'run_gh', return_value=0):
            fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda _r: [ready_issue(11, ('ready-for-agent', 'size:S'), title='Small spill')],
                pr_fetch=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda host, _c, _w: (
                    {'admitted': False, 'occupied': 1, 'reason': 'host cap exceeded'}
                    if host == 'local' else {'admitted': True, 'occupied': 0}
                ),
                start_worker=lambda cmd: starts.append(cmd) or 0,
                repo_id_lookup=lambda _h, _r: 'rem-1',
                act=lambda _c: 0,
            )
        self.assertEqual(len(starts), 1)
        cmd = starts[0]
        self.assertEqual(cmd[cmd.index('--on') + 1], 'host-nogrok')
        self.assertIn('--bounded', cmd)
        self.assertNotIn('--agent', cmd)
        self.assertNotIn('--model', cmd)

    def test_busy_grok_slot_does_not_stop_scan_from_starting_next_ready_issue(self):
        """Acceptance #4: real default_issue_scan_gate falls back off a busy Grok slot so issue 2 starts in the same pass."""
        log_path = Path(self.tmp.name) / 'ug-grok.log'
        cli = make_usage_gate_stub(
            self.tmp.name,
            log_path,
            check_results={
                'grok': {'code': 3, 'body': {'provider': 'grok', 'verdict': 'blocked', 'reason': 'one live grok worker per host'}},
                'antigravity': {'code': 3, 'body': {'provider': 'antigravity', 'verdict': 'blocked', 'reason': 'daily cap'}},
                'claude': {'code': 0, 'body': {'provider': 'claude', 'verdict': 'allowed'}},
            },
        )
        cfg = scan_config(str(self.root))
        cfg['issue_scan']['role'] = 'fullstack-dev'
        cfg['issue_scan']['agent'] = 'grok'
        cfg['issue_scan']['model'] = 'grok-4.7'
        cfg['host_caps'] = {'local': 4}
        starts = []
        with patch.dict(os.environ, {'USAGE_GATE_CLI': str(cli)}), \
                patch.object(fw, 'rpc', return_value={'repos': []}), \
                patch.object(fw, 'run_gh', return_value=0):
            fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                list_issues=lambda _r: [
                    ready_issue(1, ('ready-for-agent', 'size:S'), title='First small'),
                    ready_issue(2, ('ready-for-agent',), title='Second medium'),
                ],
                pr_fetch=lambda _r: [],
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                start_worker=lambda cmd: starts.append(cmd) or 0,
                act=lambda _c: 0,
            )
        self.assertEqual(len(starts), 2, f'both issues must start despite busy Grok slot, got: {starts}')
        self.assertEqual([cmd[cmd.index('--title') + 1] for cmd in starts], ['#1|fullstack-dev-small', '#2|fullstack-dev'])


class RefusedCopilotAndGrokNeverLoop(unittest.TestCase):
    """Acceptance #5: a refused Copilot start never loops on Copilot or Grok on the next pass."""

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / 'app'
        self.root.mkdir()

    def _babysit_cfg(self):
        return {
            'babysit': {
                'enabled': True, 'repos': [REPO], 'run': 'run_x',
                'from_terminal': 'term_coord', 'repo_roots': {REPO: str(self.root)},
            },
        }

    def _non_ui_pr(self):
        return {
            'number': 55,
            'state': 'OPEN',
            'isDraft': False,
            'headRefOid': HEAD,
            'headRefName': 'feat-55',
            'title': 'Script change',
            'body': 'Builder: agent=claude model=sonnet',
            'files': [{'path': 'script/foo.sh'}],
            'labels': [],
            'comments': [{'body': f'Review: PASS head={HEAD} model=gemini-4-neon-high'}],
            'statusCheckRollup': [{'__typename': 'CheckRun', 'name': 'checks', 'status': 'COMPLETED', 'conclusion': 'SUCCESS'}],
        }

    def test_refused_copilot_verifier_never_loops_on_copilot_or_grok(self):
        state = {}
        pr = self._non_ui_pr()
        cfg = self._babysit_cfg()

        def pick_sim(role, avoid_family=None, avoid_provider=None, no_ui=False):
            # Antigravity blocked; Copilot, Grok, and Claude have quota.
            cands = [
                {'provider': 'copilot', 'model': 'gpt-6-luna', 'verdict': 'allowed',
                 'eligible': avoid_provider != 'copilot', 'excluded_provider': avoid_provider == 'copilot'},
                {'provider': 'antigravity', 'model': 'gemini-4-neon-high', 'verdict': 'blocked', 'eligible': False},
                {'provider': 'grok', 'model': 'grok-4.7', 'verdict': 'allowed',
                 'eligible': avoid_provider != 'grok', 'excluded_provider': avoid_provider == 'grok'},
                {'provider': 'claude', 'model': 'opus', 'verdict': 'allowed', 'eligible': False, 'excluded_family': True},
            ]
            if not no_ui:
                cands = [cands[1], cands[2], cands[0], cands[3]]
            selected = next((c for c in cands if c.get('eligible')), None)
            return {'role': role, 'selected': selected, 'candidates': cands}

        pass_agents = []

        def run_pass(exit_code):
            started = []
            with patch.object(fw, 'rpc', return_value={'repos': []}), \
                    patch.object(fw, 'pr_base_ref', return_value='main'):
                fw.babysit_pass(
                    cfg, state, workers=[], pr_fetch=lambda _r: [pr],
                    pr_state_fetch=lambda _r: [pr],
                    start_worker=lambda cmd: started.append(cmd) or fw.BabysitStartResult(exit_code, 'usage gate refused'),
                    pick=pick_sim,
                    owner_check=lambda _p, **_k: None,
                    file_issue=lambda *_a: None,
                )
            agent = started[0][started[0].index('--agent') + 1] if started else None
            pass_agents.append(agent)
            return started

        # Pass 1: non-UI PR starts Copilot, refused with exit 3.
        run_pass(3)
        self.assertEqual(pass_agents[-1], 'copilot')

        # Pass 2: Copilot is remembered as refused -> moves to Grok (NEVER Copilot again). Grok also refused.
        run_pass(3)
        self.assertEqual(pass_agents[-1], 'grok')

        # Pass 3: BOTH Copilot and Grok were refused -> falls back to same-family Claude fable, NEVER Copilot or Grok!
        started3 = run_pass(0)
        self.assertEqual(pass_agents[-1], 'claude')
        self.assertEqual(started3[0][started3[0].index('--model') + 1], 'fable')

    def test_refused_copilot_or_grok_issue_start_never_loops_on_same_provider(self):
        """Non-builder issue (role:qa) whose Copilot or Grok start is refused moves off that provider next pass."""
        state = {'issue_scan_backlog_sweep_at': NOW}
        cfg = scan_config(str(self.root))
        issue = ready_issue(88, ('ready-for-agent', 'role:qa'), title='Verify release')

        def pick_sim(role, tier=None, avoid_provider=None):
            cands = [
                {'provider': 'copilot', 'model': 'gpt-6-luna', 'verdict': 'allowed',
                 'eligible': avoid_provider != 'copilot'},
                {'provider': 'grok', 'model': 'grok-4.7', 'verdict': 'allowed',
                 'eligible': avoid_provider != 'grok'},
                {'provider': 'claude', 'model': 'opus', 'verdict': 'allowed', 'eligible': True},
            ]
            selected = next((c for c in cands if c.get('eligible')), None)
            return {'role': role, 'selected': selected, 'candidates': cands}

        def run_once(exit_code):
            starts = []
            with patch.object(fw, 'rpc', return_value={'repos': []}), \
                    patch.object(fw, 'run_gh', return_value=0):
                fw.issue_scan_pass(
                    cfg, state, NOW, [],
                    list_issues=lambda _r: [issue],
                    pr_fetch=lambda _r: [],
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                    start_worker=lambda cmd: starts.append(cmd) or fw.BabysitStartResult(exit_code, 'refused'),
                    pick_fn=pick_sim,
                    act=lambda _c: 0,
                )
            return starts[0][starts[0].index('--agent') + 1] if starts else None

        # Pass 1: Copilot refused -> exit 3.
        self.assertEqual(run_once(3), 'copilot')
        # Pass 2: moves off Copilot to Grok (never starts Copilot again); Grok also refused -> exit 3.
        self.assertEqual(run_once(3), 'grok')
        # Pass 3: moves off BOTH Copilot and Grok to Claude -> succeeds!
        self.assertEqual(run_once(0), 'claude')

    def test_refused_grok_builder_start_passes_avoid_provider_grok_on_next_pass(self):
        """A builder start whose worker-startup usage gate refused Grok passes --avoid-provider grok next pass."""
        state = {'issue_scan_backlog_sweep_at': NOW}
        cfg = scan_config(str(self.root))
        cfg['issue_scan']['role'] = 'fullstack-dev'
        issue = ready_issue(89, ('ready-for-agent', 'size:S'), title='Small builder fix')

        def run_once(exit_code, reason=''):
            starts = []
            with patch.object(fw, 'rpc', return_value={'repos': []}), \
                    patch.object(fw, 'run_gh', return_value=0):
                fw.issue_scan_pass(
                    cfg, state, NOW, [],
                    list_issues=lambda _r: [issue],
                    pr_fetch=lambda _r: [],
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
                    start_worker=lambda cmd: starts.append(cmd) or fw.BabysitStartResult(exit_code, reason),
                    act=lambda _c: 0,
                )
            self.assertEqual(len(starts), 1)
            return starts[0]

        cmd1 = run_once(3, 'worker-startup: refused by the usage gate (provider=grok)')
        self.assertNotIn('--avoid-provider', cmd1)
        cmd2 = run_once(0)
        self.assertIn('--avoid-provider', cmd2)
        self.assertEqual(cmd2[cmd2.index('--avoid-provider') + 1], 'grok')
        self.assertNotIn('89', (state.get('issue_scan_provider_refused') or {}).get(REPO, {}))


if __name__ == '__main__':
    unittest.main()
