"""Unit tests for /no-prose rules R10 (part A), R13, and dead orchestrate.md fix (#3180).

Covers both happy paths and failure paths across:
- script/fleet-watch.py (R10 role:growth -> bot:sales-agent handoff, R13 GitHub core rate_limit < 500 read-only)
- script/elon-tick.py (R13 GitHub core rate_limit < 500 read-only, W2 current pstack playbook reference)
- script/issue-label-gate.sh (R13 terminal-state needs-triage removal, fail-closed overlap + brief-lint gate)
"""
import contextlib
import importlib.util
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

TESTS_DIR = Path(__file__).resolve().parent
SCRIPT_DIR = TESTS_DIR.parent
sys.path.insert(0, str(TESTS_DIR))
import fleet_watch_test_env  # noqa: E402, F401


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


fw = _load('fleet_watch_no_prose_fw', SCRIPT_DIR / 'fleet-watch.py')
tick = _load('fleet_watch_no_prose_tick', SCRIPT_DIR / 'elon-tick.py')
GATE_SCRIPT = SCRIPT_DIR / 'issue-label-gate.sh'

REPO = 'acme/dots'
NOW = 1_700_000_000.0
VALID_BODY = (
    'Grill approved: owner 2026-12-29\n'
    'Cause: owner-request\n'
    'Evidence: owner approved fixture 2026-12-29\n'
    '\n'
    '## Allowed files\n'
    '- src/feature.py\n'
    '\n'
    '## Out of scope\n'
    '- Do not edit other files.\n'
    '\n'
    '## Acceptance\n'
    '- [ ] Works on happy path.\n'
    '- [ ] Fails closed on invalid input.\n'
    '\n'
    '## Verify\n'
    '- `bash script/checks-local.sh`\n'
)


def _issue(number, labels, body=VALID_BODY):
    return {
        'number': number,
        'title': 'issue %d' % number,
        'body': body,
        'comments': [],
        'createdAt': '2026-12-29T00:00:00Z',
        'updatedAt': '2026-12-29T00:00:00Z',
        'labels': [{'name': name} for name in labels],
    }


def _scan_config():
    return {
        'issue_scan': {
            'enabled': True,
            'repos': [REPO],
            'run': 'run_r10',
            'from_terminal': 'term_coord',
            'host': 'local',
            'agent': 'cursor',
            'model': 'm1',
            'repo_roots': {REPO: '/tmp/app'},
        },
        'host_caps': {'local': 4},
    }


class FleetWatchR10SalesAgentTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def test_role_growth_removed_from_one_shot_routes_and_never_uses_sales_marketing(self):
        self.assertFalse(any(label == 'role:growth' for label, _, _ in fw.ISSUE_ROLE_ROUTES))
        self.assertFalse(any('sales-marketing' in row for row in fw.ISSUE_ROLE_ROUTES))
        growth_issue = _issue(11, ['ready-for-agent', 'role:growth'])
        self.assertEqual(fw.issue_scan_route(growth_issue), ('bot:sales-agent', 'bot:sales-agent', None))
        self.assertEqual(fw.issue_bot_handoff_target(growth_issue), 'bot:sales-agent')
        self.assertFalse(fw.issue_scan_eligible(growth_issue))
        # role:dev beside role:growth remains a code build, not a bot handoff.
        dev_growth = _issue(12, ['ready-for-agent', 'role:growth', 'role:dev'])
        self.assertIsNone(fw.issue_bot_handoff_target(dev_growth))
        self.assertIsNone(fw.issue_scan_route(dev_growth))

    def test_issue_scan_pass_skips_one_shot_dispatch_for_role_growth_and_emits_bot_handoff(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        starts = []
        picked = []

        def fake_pick(role, tier=None, **_kw):
            picked.append((role, tier))
            return {'selected': {'provider': 'claude', 'model': 'm-' + role}, 'candidates': []}

        notices, log_bits = fw.issue_scan_pass(
            _scan_config(),
            state,
            NOW,
            [],
            list_issues=lambda _r: [_issue(101, ['ready-for-agent', 'role:growth'])],
            pr_fetch=lambda _r: [],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda cmd: (starts.append(cmd), 0)[1],
            pick_fn=fake_pick,
            act=lambda _cmd: 0,
        )
        self.assertEqual(starts, [])
        self.assertEqual(picked, [])
        self.assertIn('issue_bot_handoff=101:bot:sales-agent', log_bits)
        self.assertNotIn('sales-marketing', ','.join(log_bits))
        notice_text = '\n'.join(str(n) for n in notices)
        self.assertIn('bot:sales-agent', notice_text)
        self.assertIn('orca orchestration send --to bot:sales-agent --type handoff', notice_text)
        self.assertEqual(
            state['issue_scan_skips'][REPO]['101']['reason'],
            fw.BOT_HANDOFF_SKIP,
        )


class FleetWatchR13BudgetTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.begin_pass_counts()

    def test_github_rate_limit_parser_happy_and_failure_paths(self):
        ok_proc = subprocess.CompletedProcess([], 0, stdout='{"resources":{"core":{"remaining":499}}}', stderr='')
        self.assertEqual(fw.github_rate_limit_remaining(run=lambda *a, **k: ok_proc), 499)
        self.assertTrue(fw.github_budget_read_only(499))
        self.assertFalse(fw.github_budget_read_only(500))
        self.assertFalse(fw.github_budget_read_only(None))

        fail_proc = subprocess.CompletedProcess([], 1, stdout='', stderr='boom')
        self.assertIsNone(fw.github_rate_limit_remaining(run=lambda *a, **k: fail_proc))
        bad_json = subprocess.CompletedProcess([], 0, stdout='not-json', stderr='')
        self.assertIsNone(fw.github_rate_limit_remaining(run=lambda *a, **k: bad_json))

    def test_issue_scan_enters_read_only_when_rate_limit_below_500(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        called = {'list_issues': 0, 'pr_fetch': 0, 'act': 0, 'start': 0}
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            notices, log_bits = fw.issue_scan_pass(
                _scan_config(),
                state,
                NOW,
                [],
                list_issues=lambda _r: (called.__setitem__('list_issues', called['list_issues'] + 1), [])[1],
                pr_fetch=lambda _r: (called.__setitem__('pr_fetch', called['pr_fetch'] + 1), [])[1],
                gate_check=lambda _c: True,
                admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
                start_worker=lambda _cmd: (called.__setitem__('start', called['start'] + 1), 0)[1],
                act=lambda _cmd: (called.__setitem__('act', called['act'] + 1), 0)[1],
                rate_limit_check=lambda: 499,
            )
        self.assertEqual(called, {'list_issues': 0, 'pr_fetch': 0, 'act': 0, 'start': 0})
        self.assertIn('github_budget_read_only=1', log_bits)
        self.assertIn(fw.GITHUB_BUDGET_LOG, [str(n) for n in notices])
        self.assertIn(fw.GITHUB_BUDGET_LOG, err.getvalue())
        self.assertTrue(state['github_rate_limit']['read_only'])
        self.assertEqual(state['github_rate_limit']['remaining'], 499)

    def test_issue_scan_runs_normally_when_rate_limit_is_500(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        listed = []
        notices, log_bits = fw.issue_scan_pass(
            _scan_config(),
            state,
            NOW,
            [],
            list_issues=lambda r: (listed.append(r), [])[1],
            pr_fetch=lambda _r: [],
            gate_check=lambda _c: True,
            admit_fn=lambda _h, _c, _w: {'admitted': True, 'occupied': 0},
            start_worker=lambda _cmd: 0,
            act=lambda _cmd: 0,
            rate_limit_check=lambda: 500,
        )
        self.assertEqual(listed, [REPO])
        self.assertNotIn('github_budget_read_only=1', log_bits)
        self.assertNotIn(fw.GITHUB_BUDGET_LOG, [str(n) for n in notices])
        self.assertFalse(state['github_rate_limit']['read_only'])

    def test_main_pauses_non_essential_gh_scans_when_core_rate_limit_below_500(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_path = home / 'state.json'
            cfg_path = home / 'config.json'
            cfg_path.write_text(json.dumps({
                'runs': [{'id': 'r1', 'terminal': 't1', 'waiter_pattern': 'w1'}],
                'pr_watch': {'repos': [REPO]},
                'issue_scan': {'enabled': True, 'repos': [REPO]},
            }))

            def fake_rpc(*args):
                if args[1] == 'inbox':
                    return {'messages': []}
                if args[1] == 'worker-list':
                    return {'workers': [], 'page': {'hasMore': False}}
                if args[:2] == ('terminal', 'list'):
                    return {'terminals': []}
                return {}

            err = io.StringIO()
            with fleet_watch_test_env.redirect_main_log_under(str(home)), \
                 patch.dict(os.environ, {
                     'SHIP_FLEET_PULL_LOG': str(home / 'fleet-pull.log'),
                     'TEMPLATE_SYNC_STATE': str(home / 'template-sync.json'),
                 }), \
                 patch('sys.argv', ['fleet-watch', '--config', str(cfg_path), '--state', str(state_path)]), \
                 patch.object(fw, 'rpc', side_effect=fake_rpc), \
                 patch.object(fw, 'github_rate_limit_remaining', return_value=420), \
                 patch.object(fw, 'fetch_prs', side_effect=AssertionError('fetch_prs must not run in read-only mode')), \
                 patch.object(fw, 'issue_scan_pass', side_effect=AssertionError('issue_scan_pass must not run in read-only mode')), \
                 patch.object(fw, 'babysit_pass', side_effect=AssertionError('babysit_pass must not run in read-only mode')), \
                 patch.object(fw.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)), \
                 contextlib.redirect_stderr(err), \
                 contextlib.redirect_stdout(io.StringIO()):
                rc = fw.main()
            self.assertEqual(rc, 0)
            self.assertIn(fw.GITHUB_BUDGET_LOG, err.getvalue())
            saved = json.loads(state_path.read_text())
            self.assertTrue(saved['github_rate_limit']['read_only'])
            self.assertEqual(saved['github_rate_limit']['remaining'], 420)


class ElonTickR13AndPlaybookTests(unittest.TestCase):
    def test_w2_replaces_dead_orchestrate_reference_with_current_pstack_playbook(self):
        out = tick.check_watch({'watch': [('ctx_a', 'host_a', 'IDLE > ')]})
        self.assertEqual(len(out), 1)
        self.assertIn('[W2] worker ctx_a is IDLE', out[0])
        self.assertIn('poteto-mode/playbooks/autopilot-full.md', out[0])
        self.assertNotIn('pstack Orchestrate', out[0])
        self.assertNotIn('orchestrate.md', out[0])

    def test_fetch_github_rate_limit_parses_json_and_fails_open(self):
        ok_proc = subprocess.CompletedProcess([], 0, stdout='{"resources":{"core":{"remaining":321}}}', stderr='')
        self.assertEqual(tick.fetch_github_rate_limit(run=lambda *a, **k: ok_proc), 321)
        bad_proc = subprocess.CompletedProcess([], 1, stdout='', stderr='err')
        self.assertIsNone(tick.fetch_github_rate_limit(run=lambda *a, **k: bad_proc))

    def test_gather_pauses_gh_scans_when_rate_limit_below_500(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / 'state.json'
            state_path.write_text(json.dumps({'open_asks': {}}))
            args = types.SimpleNamespace(run='run_t', state=str(state_path))
            config = {'pr_watch': {'repos': [REPO]}, 'repo_roots': {}}
            gh_calls = []
            err = io.StringIO()
            with patch.object(tick, 'gh_list', side_effect=lambda *a: gh_calls.append(a)), \
                 patch.object(tick, 'tasks', return_value={}), \
                 patch.object(tick, 'workers', return_value=[]), \
                 patch.object(tick, 'cleanup_plan', return_value=[]), \
                 patch.object(tick, 'fleet_watch_status', return_value=None), \
                 patch.object(tick, 'waiter_alive', return_value=True), \
                 patch.object(tick, 'real_live_count', return_value=0), \
                 patch.object(tick, 'worker_watch', return_value=[]), \
                 contextlib.redirect_stderr(err):
                snap = tick.gather(args, config, rate_limit_fn=lambda: 499)
            self.assertEqual(gh_calls, [])
            self.assertTrue(snap['github_budget_paused'])
            self.assertIn(REPO, snap['repos'])
            self.assertIsInstance(snap['repos'][REPO]['prs'], tick.Unreadable)
            self.assertIsInstance(snap['repos'][REPO]['issues'], tick.Unreadable)
            self.assertIn('budget paused', str(snap['repos'][REPO]['prs']))
            self.assertIn('budget paused', str(snap['repos'][REPO]['issues']))
            self.assertIn(tick.GITHUB_BUDGET_LOG, err.getvalue())
            self.assertEqual(tick.check_github_budget(snap), [tick.GITHUB_BUDGET_LOG])

    def test_gather_reads_fleet_watch_state_rate_limit_and_pauses_gh_scans(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / 'state.json'
            state_path.write_text(json.dumps({
                'open_asks': {},
                'github_rate_limit': {'remaining': 450, 'at': 10**12, 'read_only': True},
            }))
            args = types.SimpleNamespace(run='run_t', state=str(state_path))
            config = {'pr_watch': {'repos': [REPO]}, 'repo_roots': {}}
            gh_calls = []
            err = io.StringIO()
            with patch.object(tick, 'gh_list', side_effect=lambda *a: gh_calls.append(a)), \
                 patch.object(tick, 'tasks', return_value={}), \
                 patch.object(tick, 'workers', return_value=[]), \
                 patch.object(tick, 'cleanup_plan', return_value=[]), \
                 patch.object(tick, 'fleet_watch_status', return_value=None), \
                 patch.object(tick, 'waiter_alive', return_value=True), \
                 patch.object(tick, 'real_live_count', return_value=0), \
                 patch.object(tick, 'worker_watch', return_value=[]), \
                 contextlib.redirect_stderr(err):
                snap = tick.gather(args, config)
            self.assertEqual(gh_calls, [])
            self.assertTrue(snap['github_budget_paused'])
            self.assertIn(REPO, snap['repos'])
            self.assertIsInstance(snap['repos'][REPO]['prs'], tick.Unreadable)
            self.assertIsInstance(snap['repos'][REPO]['issues'], tick.Unreadable)
            self.assertIn('budget paused', str(snap['repos'][REPO]['prs']))
            self.assertIn('budget paused', str(snap['repos'][REPO]['issues']))
            self.assertIn(tick.GITHUB_BUDGET_LOG, err.getvalue())

    def test_paused_gather_marks_every_repo_unreadable_and_checks_report_not_checked(self):
        repos = [REPO, 'acme/other']
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / 'state.json'
            state_path.write_text(json.dumps({'open_asks': {}}))
            args = types.SimpleNamespace(run='run_t', state=str(state_path))
            config = {
                'pr_watch': {'repos': repos},
                'repo_roots': {},
                'work_order': {'target_workers': 4, 'backlog_floor': 3},
            }
            gh_calls = []
            err = io.StringIO()
            with patch.object(tick, 'gh_list', side_effect=lambda *a: gh_calls.append(a)), \
                 patch.object(tick, 'tasks', return_value={}), \
                 patch.object(tick, 'workers', return_value=[]), \
                 patch.object(tick, 'cleanup_plan', return_value=[]), \
                 patch.object(tick, 'fleet_watch_status', return_value=None), \
                 patch.object(tick, 'waiter_alive', return_value=True), \
                 patch.object(tick, 'real_live_count', return_value=0), \
                 patch.object(tick, 'worker_watch', return_value=[]), \
                 contextlib.redirect_stderr(err):
                snap = tick.gather(args, config, rate_limit_fn=lambda: 499)
            self.assertEqual(gh_calls, [])
            self.assertEqual(set(snap['repos']), set(repos))
            for repo in repos:
                for key in ('prs', 'issues'):
                    entry = snap['repos'][repo][key]
                    self.assertIsInstance(entry, tick.Unreadable)
                    self.assertIn('budget paused', str(entry))
            lines = [line for check in tick.CHECKS for line in check(snap)]
            joined = '\n'.join(lines)
            self.assertIn('[W3] NOT CHECKED', joined)
            self.assertNotIn('no ready-for-agent issue', joined)
            self.assertNotIn('idle_seats_mean_grill', joined)
            self.assertNotIn('backlog_floor_low', joined)
            self.assertTrue(
                '[M1] NOT CHECKED' in joined or '[M4] NOT CHECKED' in joined,
                msg='expected [M1] NOT CHECKED or [M4] NOT CHECKED in:\n' + joined,
            )

    def test_gather_runs_gh_scans_when_rate_limit_at_500(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_path = Path(tmp) / 'state.json'
            state_path.write_text(json.dumps({'open_asks': {}}))
            args = types.SimpleNamespace(run='run_t', state=str(state_path))
            config = {'pr_watch': {'repos': [REPO]}, 'repo_roots': {}}
            gh_calls = []
            with patch.object(tick, 'gh_list', side_effect=lambda kind, repo, *_a: (gh_calls.append((kind, repo)), [])[1]), \
                 patch.object(tick, 'tasks', return_value={}), \
                 patch.object(tick, 'workers', return_value=[]), \
                 patch.object(tick, 'cleanup_plan', return_value=[]), \
                 patch.object(tick, 'fleet_watch_status', return_value=None), \
                 patch.object(tick, 'waiter_alive', return_value=True), \
                 patch.object(tick, 'real_live_count', return_value=0), \
                 patch.object(tick, 'worker_watch', return_value=[]):
                snap = tick.gather(args, config, rate_limit_fn=lambda: 500)
            self.assertFalse(snap['github_budget_paused'])
            self.assertEqual(gh_calls, [('pr', REPO), ('issue', REPO)])
            self.assertEqual(tick.check_github_budget(snap), [])


class IssueLabelGateR13Tests(unittest.TestCase):
    def _setup_fake_gh(self, tmp_dir, *, list_json='[]', view_json=None, inflight_json='[]', prs_json='[]', view_fail=False):
        bin_dir = tmp_dir / 'bin'
        bin_dir.mkdir(exist_ok=True)
        (tmp_dir / 'list.json').write_text(list_json)
        (tmp_dir / 'inflight.json').write_text(inflight_json)
        (tmp_dir / 'prs.json').write_text(prs_json)
        if view_json is not None:
            (tmp_dir / 'view.json').write_text(view_json)
        log_file = tmp_dir / 'gh.log'
        log_file.write_text('')
        fake_gh = bin_dir / 'gh'
        fake_gh.write_text(
            '#!/usr/bin/env bash\n'
            'printf "%s\\n" "$*" >> "$FAKE_GH_LOG"\n'
            'if [ "$1 $2" = "issue view" ]; then\n'
            '  [ "${FAKE_VIEW_FAIL:-0}" = 1 ] && exit 1\n'
            '  if [[ " $* " == *" -q .body "* ]]; then\n'
            '    jq -r .body "$FAKE_GH_DIR/view.json"\n'
            '  else\n'
            '    cat "$FAKE_GH_DIR/view.json"\n'
            '  fi\n'
            '  exit 0\n'
            'fi\n'
            'if [ "$1 $2" = "issue list" ]; then\n'
            '  if [[ " $* " == *"--label status:進行中"* ]]; then\n'
            '    cat "$FAKE_GH_DIR/inflight.json"\n'
            '  else\n'
            '    cat "$FAKE_GH_DIR/list.json"\n'
            '  fi\n'
            '  exit 0\n'
            'fi\n'
            'if [ "$1 $2" = "pr list" ]; then\n'
            '  cat "$FAKE_GH_DIR/prs.json"\n'
            '  exit 0\n'
            'fi\n'
            'exit 0\n'
        )
        fake_gh.chmod(fake_gh.stat().st_mode | stat.S_IXUSR)
        env = os.environ.copy()
        env['PATH'] = str(bin_dir) + ':' + env.get('PATH', '')
        env['FAKE_GH_DIR'] = str(tmp_dir)
        env['FAKE_GH_LOG'] = str(log_file)
        env['FAKE_VIEW_FAIL'] = '1' if view_fail else '0'
        return env, log_file

    def _run_gate(self, env, *args):
        return subprocess.run(
            ['bash', str(GATE_SCRIPT), '--repo', REPO, *args],
            env=env, capture_output=True, text=True, check=False,
        )

    def test_sweep_removes_needs_triage_for_every_terminal_state_label(self):
        issues = [
            {'number': 1, 'labels': [{'name': 'needs-triage'}, {'name': 'ready-for-agent'}, {'name': 'status:接下來'}, {'name': 'P1'}]},
            {'number': 2, 'labels': [{'name': 'needs-triage'}, {'name': 'blocked'}, {'name': 'P2'}]},
            {'number': 3, 'labels': [{'name': 'needs-triage'}, {'name': 'owner'}, {'name': 'status:等你決定'}, {'name': 'P2'}]},
            {'number': 4, 'labels': [{'name': 'needs-triage'}, {'name': 'deferred'}, {'name': 'P3'}]},
            {'number': 5, 'labels': [{'name': 'needs-triage'}, {'name': 'tracking'}, {'name': 'P2'}]},
        ]
        with tempfile.TemporaryDirectory() as tmp:
            env, log_file = self._setup_fake_gh(Path(tmp), list_json=json.dumps(issues))
            res = self._run_gate(env, '--apply')
            self.assertEqual(res.returncode, 0, res.stderr)
            log_text = log_file.read_text()
            # Healing precedence (design 2.3): needs-triage beats ready-for-agent so cron never starts work by mistake.
            self.assertIn('#1 -ready-for-agent -status:接下來', res.stdout)
            self.assertIn('issue edit 1 --repo %s --remove-label ready-for-agent,status:接下來' % REPO, log_text)
            for num in (2, 3, 5):
                self.assertIn('#%d -needs-triage' % num, res.stdout)
                self.assertIn('issue edit %d --repo %s --remove-label needs-triage' % (num, REPO), log_text)
            # Old hold (deferred) is left for pm or owner to move, never edited by cron sweep.
            self.assertNotIn('issue edit 4 ', log_text)

    def test_adding_terminal_label_automatically_removes_needs_triage(self):
        view = {'number': 42, 'state': 'OPEN', 'labels': [{'name': 'needs-triage'}, {'name': 'P2'}]}
        with tempfile.TemporaryDirectory() as tmp:
            env, log_file = self._setup_fake_gh(Path(tmp), view_json=json.dumps(view))
            res = self._run_gate(env, '--apply', '--issue', '42', '--add-label', 'blocked')
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn('#42 +blocked -needs-triage', res.stdout)
            self.assertIn('issue edit 42 --repo %s --add-label blocked --remove-label needs-triage' % REPO, log_file.read_text())

    def test_adding_ready_for_agent_succeeds_when_overlap_and_brief_lint_pass(self):
        view = {'body': VALID_BODY, 'labels': [{'name': 'needs-triage'}, {'name': 'P1'}, {'name': 'size:S'}]}
        with tempfile.TemporaryDirectory() as tmp:
            env, log_file = self._setup_fake_gh(Path(tmp), view_json=json.dumps(view))
            res = self._run_gate(env, '--apply', '--issue', '42', '--add-label', 'ready-for-agent')
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn('#42 +ready-for-agent -needs-triage', res.stdout)
            self.assertIn(
                'issue edit 42 --repo %s --add-label ready-for-agent --remove-label needs-triage' % REPO,
                log_file.read_text(),
            )

    def test_adding_ready_for_agent_fails_closed_on_overlap(self):
        view = {'body': VALID_BODY, 'labels': [{'name': 'needs-triage'}, {'name': 'P1'}]}
        inflight = [{'number': 99, 'body': '## Allowed files\n- src/feature.py\n', 'labels': [{'name': 'status:進行中'}]}]
        with tempfile.TemporaryDirectory() as tmp:
            env, log_file = self._setup_fake_gh(Path(tmp), view_json=json.dumps(view), inflight_json=json.dumps(inflight))
            res = self._run_gate(env, '--apply', '--issue', '42', '--add-label', 'ready-for-agent')
            self.assertNotEqual(res.returncode, 0)
            self.assertIn('check-issue-overlap.sh failed', res.stderr)
            self.assertNotIn('issue edit', log_file.read_text())

    def test_adding_ready_for_agent_fails_closed_on_brief_lint_failure(self):
        bad_body = 'Cause: owner-request\nEvidence: owner approved fixture 2026-12-29\n\nShort issue with no Acceptance, Out of scope, Allowed files, or Verify.'
        view = {'body': bad_body, 'labels': [{'name': 'needs-triage'}, {'name': 'P1'}]}
        with tempfile.TemporaryDirectory() as tmp:
            env, log_file = self._setup_fake_gh(Path(tmp), view_json=json.dumps(view))
            res = self._run_gate(env, '--apply', '--issue', '42', '--add-label', 'ready-for-agent')
            self.assertNotEqual(res.returncode, 0)
            self.assertIn('brief-lint.sh failed', res.stderr)
            self.assertNotIn('issue edit', log_file.read_text())

    def test_adding_ready_for_agent_fails_closed_when_issue_view_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            env, log_file = self._setup_fake_gh(Path(tmp), view_fail=True)
            res = self._run_gate(env, '--apply', '--issue', '42', '--add-label', 'ready-for-agent')
            self.assertNotEqual(res.returncode, 0)
            self.assertIn('could not read issue body', res.stderr)
            self.assertNotIn('issue edit', log_file.read_text())


if __name__ == '__main__':
    unittest.main()
