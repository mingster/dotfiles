"""#3280: startable ready_supply against open PRs & claimed issues, shared path exemptions, fair refill repo
selection, non-refill PM alarm behavior, partial list-failure diagnostics, unlabeled_issues guard, and
heavy-job-alone host placement in issue_scan."""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parents[2]
FW_SPEC = importlib.util.spec_from_file_location('fleet_watch_3280', ROOT / 'script/fleet-watch.py')
fw = importlib.util.module_from_spec(FW_SPEC)
FW_SPEC.loader.exec_module(fw)

SLA_SPEC = importlib.util.spec_from_file_location('pipeline_sla_3280', ROOT / 'script/check-pipeline-sla.py')
sla = importlib.util.module_from_spec(SLA_SPEC)
sys.modules[SLA_SPEC.name] = sla
SLA_SPEC.loader.exec_module(sla)

from test_fleet_watch_1204 import fake_rpc, live_worker  # noqa: E402
from test_fleet_watch_1216 import row as base_row  # noqa: E402
from test_fleet_watch_park import scan_config  # noqa: E402
import test_fleet_watch_triage as triage  # noqa: E402

NOW = triage.NOW
DOTFILES = 'acme/dotfiles'
APP = 'acme/app'


def make_issue(number, files=None, labels=('ready-for-agent',), extra_body=''):
    out = base_row(number, labels=labels)
    paths = [f'src/f_{number}.py'] if files is None else list(files)
    allowed = '\n'.join(f'- `{p}`' for p in paths)
    body = f'## Acceptance\n- [ ] ok\n\n## Allowed files\n{allowed}\n'
    if extra_body:
        body = extra_body + '\n\n' + body
    out['body'] = body
    return out


def make_pr(number, files=(), body='', head_ref=None, state='OPEN'):
    return {
        'number': number,
        'title': f'PR #{number}',
        'state': state,
        'isDraft': False,
        'headRefOid': f'{number:040x}',
        'headRefName': head_ref or f'dev/pr-{number}',
        'body': body,
        'files': [{'path': p} for p in files],
        'labels': [],
        'comments': [],
        'statusCheckRollup': [],
    }


def flag(command, name):
    return command[command.index(name) + 1]


class StartableReadySupplyAndSharedPaths(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_ready_supply_subtracts_open_pr_and_claimed_overlaps(self):
        # 16 disjoint ready issues: 3 overlap open PRs, 3 overlap claimed status:進行中 issues -> 10 startable.
        issues = [(APP, make_issue(n, [f'src/mod_{n}.py'])) for n in range(1, 17)]
        open_prs = {
            APP: [
                make_pr(201, files=['src/mod_1.py', 'src/mod_2.py']),
                make_pr(202, files=['src/mod_3.py']),
            ],
        }
        claimed = {
            APP: [
                make_issue(301, ['src/mod_4.py', 'src/mod_5.py'], labels=(fw.ISSUE_CLAIM_LABEL,)),
                make_issue(302, ['src/mod_6.py'], labels=(fw.ISSUE_CLAIM_LABEL,)),
            ],
        }
        self.assertEqual(fw.ready_supply(issues, lambda _r, _i: False), 16)
        self.assertEqual(
            fw.ready_supply(issues, lambda _r, _i: False, claimed_by_repo=claimed, prs_by_repo=open_prs),
            10,
        )

    def test_ready_supply_excludes_issue_already_covered_by_open_pr(self):
        issues = [(APP, make_issue(1, ['src/a.py'])), (APP, make_issue(2, ['src/b.py']))]
        open_prs = {APP: [make_pr(50, files=['src/unrelated.py'], body='Closes #1\n')]}
        self.assertEqual(fw.ready_supply(issues, lambda _r, _i: False, prs_by_repo=open_prs), 1)

    def test_changelog_d_and_translation_json_never_collapse_supply_or_waves(self):
        # 40 issues all listing changelog.d/ alongside unique files must count as 40, not 1.
        forty = [(APP, make_issue(n, [f'src/unit_{n}.py', 'changelog.d/'])) for n in range(1, 41)]
        self.assertEqual(fw.ready_supply(forty, lambda _r, _i: False), 40)
        self.assertFalse(fw.issue_starts_conflict(APP, forty[0][1], APP, forty[1][1]))

        # Even 40 issues listing only changelog.d/ or specific fragments under changelog.d/ do not collapse.
        only_changelog = [(APP, make_issue(n, ['changelog.d/'])) for n in range(1, 41)]
        self.assertEqual(fw.ready_supply(only_changelog, lambda _r, _i: False), 40)

        # Open PR touching changelog.d/other.md does not block ready issues listing changelog.d/.
        pr_changelog = {APP: [make_pr(90, files=['changelog.d/existing.md', 'locales/en/translation.json'])]}
        trans = [(APP, make_issue(n, [f'src/u_{n}.py', 'locales/en/translation.json', 'changelog.d/'])) for n in range(1, 6)]
        self.assertEqual(fw.ready_supply(trans, lambda _r, _i: False, prs_by_repo=pr_changelog), 5)

        # Configured overlap_shared_paths entries are honored in both ready_supply and issue_starts_conflict.
        cfg = {'overlap_shared_paths': ['docs/registry.md']}
        reg = [(APP, make_issue(n, [f'src/x_{n}.py', 'docs/registry.md'])) for n in range(1, 5)]
        self.assertEqual(fw.ready_supply(reg, lambda _r, _i: False), 1)
        self.assertEqual(fw.ready_supply(reg, lambda _r, _i: False, config=cfg), 4)
        self.assertTrue(fw.issue_starts_conflict(APP, reg[0][1], APP, reg[1][1]))
        self.assertFalse(fw.issue_starts_conflict(APP, reg[0][1], APP, reg[1][1], config=cfg))

        # Negative path: locales/en/common.json is NOT exempted by default.
        common_locale = [(APP, make_issue(1, ['locales/en/common.json'])), (APP, make_issue(2, ['locales/en/common.json']))]
        self.assertEqual(fw.ready_supply(common_locale, lambda _r, _i: False), 1)
        self.assertTrue(fw.issue_starts_conflict(APP, common_locale[0][1], APP, common_locale[1][1]))

    def test_issue_scan_pass_computes_startable_supply_against_open_prs_and_claimed(self):
        cfg = scan_config('/work/app')
        cfg['work_order'] = {'ready_floor': 15}
        cfg['host_caps'] = {'local': 4}
        cfg['issue_scan'].update({'repos': [APP], 'pr_repos': [APP], 'repo_roots': {APP: '/work/app'}})
        issues = [make_issue(n, [f'src/m_{n}.py']) for n in range(1, 17)]
        open_prs = [make_pr(500, files=['src/m_1.py', 'src/m_2.py', 'src/m_3.py'])]
        claimed = [make_issue(600, ['src/m_4.py', 'src/m_5.py', 'src/m_6.py'], labels=(fw.ISSUE_CLAIM_LABEL,))]
        live_600 = [{
            'dispatchId': 'd_600', 'dispatchStatus': 'running', 'terminalState': 'active',
            '_task_title': '#600|fullstack-dev', '_repo': APP,
            'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
        }]
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            fw.begin_pass_counts()
            notices, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, live_600,
                pr_fetch=lambda _r: open_prs,
                list_issues=lambda _r: issues,
                list_claimed=lambda _r: claimed,
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=lambda _c: 0,
                act=lambda _c: 0,
                pick_fn=triage.pick,
                list_backlog=lambda _r: 0,
            )
        self.assertIn('backlog_floor_low=10', bits, bits)
        self.assertTrue(any('ready_supply=10 floor=15' in str(n) for n in notices), notices)


class FairRefillRepoSelection(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_picks_repo_with_lowest_startable_supply_over_dotfiles_first(self):
        ordered = fw.order_refill_repos([DOTFILES, APP], state={}, supply_by_repo={DOTFILES: 8, APP: 2})
        self.assertEqual(ordered, [APP, DOTFILES])

    def test_rotates_to_secondary_repo_when_dotfiles_rearms_at_equal_supply(self):
        with tempfile.TemporaryDirectory() as td:
            root_d = Path(td) / 'dotfiles'
            root_a = Path(td) / 'app'
            root_d.mkdir()
            root_a.mkdir()
            cfg = scan_config(str(root_d))
            cfg['work_order'] = {'backlog_floor': 15}
            cfg['host_caps'] = {'local': 4}
            cfg['issue_scan'].update({
                'repos': [DOTFILES, APP],
                'pr_repos': [DOTFILES, APP],
                'repo_roots': {DOTFILES: str(root_d), APP: str(root_a)},
            })
            triage_map = {
                DOTFILES: {'1': {'updated_at': '2026-12-30T00:00:00Z', 'labels': ['needs-triage']}},
                APP: {'2': {'updated_at': '2026-12-30T00:00:00Z', 'labels': ['needs-triage']}},
            }
            st = {}

            def run_once(now, dispatch_id, messages=()):
                starts = []
                with patch.object(fw, 'rpc', side_effect=fake_rpc), \
                        patch.object(fw, 'local_repo_selector', side_effect=lambda root: 'id:' + Path(root).name):
                    fw.begin_pass_counts()
                    _n, bits = fw.issue_scan_pass(
                        cfg, st, now, [],
                        pr_fetch=lambda _r: [],
                        list_issues=lambda _r: [],
                        gate_check=lambda _c: True,
                        admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                        start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0, '', dispatch_id))[1],
                        act=lambda _c: 0,
                        pick_fn=triage.pick,
                        list_needs_triage=lambda r: dict(triage_map[r]),
                        messages=list(messages),
                    )
                return starts, bits

            # Pass 1: equal 0 supply, never refilled -> dotfiles runs first.
            s1, b1 = run_once(NOW, 'ctx_d1')
            self.assertIn('backlog_sweep_start=architect-pm', b1)
            self.assertEqual(st['issue_scan_backlog_sweep_run']['repo'], DOTFILES)
            self.assertEqual(flag(s1[0], '--repo'), 'id:dotfiles')

            # Dotfiles finishes with nothing left, then an issue is edited in dotfiles (re-arming dotfiles!).
            done_d = {'id': 'm1', 'type': 'worker_done', 'body': 'Refill: nothing left',
                      'payload': {'dispatchId': 'ctx_d1', 'outcome': 'succeeded'}}
            triage_map[DOTFILES]['1'] = {'updated_at': '2026-12-30T01:00:00Z', 'labels': ['needs-triage']}

            # Pass 2 (30m later): both dotfiles and app are unexhausted with 0 supply, but dotfiles ran more recently -> app MUST run!
            s2, b2 = run_once(NOW + 1800, 'ctx_a1', messages=[done_d])
            self.assertIn('backlog_sweep_start=architect-pm', b2)
            self.assertEqual(st['issue_scan_backlog_sweep_run']['repo'], APP)
            self.assertEqual(flag(s2[0], '--repo'), 'id:app')


class StarvationAlarmAndListFailureDiagnostics(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def _run_starved(self, workers, state, now):
        cfg = scan_config('/work/app')
        cfg['work_order'] = {'min_active': 1, 'target_workers': 8, 'backlog_floor': 15}
        cfg['host_caps'] = {'local': 4}
        cfg['issue_scan'].update({'repos': [APP], 'pr_repos': [APP], 'repo_roots': {APP: '/work/app'}})
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            fw.begin_pass_counts()
            return fw.issue_scan_pass(
                cfg, state, now, list(workers),
                pr_fetch=lambda _r: [],
                list_issues=lambda _r: [],
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=lambda _c: 0,
                act=lambda _c: 0,
                pick_fn=triage.pick,
                list_backlog=lambda _r: 0,
            )

    def test_unrelated_audit_pm_does_not_silence_low_supply_urgent_alarm(self):
        audit_pm = live_worker('#3273|architect-pm')
        audit_pm['name'] = 'audit-pm'
        st = {'issue_scan_backlog_sweep_at': NOW}
        n1, _b1 = self._run_starved([audit_pm], st, NOW)
        self.assertFalse([n for n in n1 if isinstance(n, fw.Urgent) and 'fleet starved' in n])
        n2, _b2 = self._run_starved([audit_pm], st, NOW + 300)
        urgents = [n for n in n2 if isinstance(n, fw.Urgent) and 'fleet starved' in n]
        self.assertEqual(len(urgents), 1, n2)
        self.assertIn('backlog_sweep_skip_recent', urgents[0])

    def test_live_backlog_refill_pm_suppresses_alarm_and_duplicate_refill(self):
        refill_pm = live_worker('#0|architect-pm')
        st = {}
        n1, b1 = self._run_starved([refill_pm], st, NOW)
        self.assertIn('backlog_sweep_skip_live', b1)
        n2, b2 = self._run_starved([refill_pm], st, NOW + 300)
        self.assertIn('backlog_sweep_skip_live', b2)
        self.assertFalse([n for n in n1 + n2 if isinstance(n, fw.Urgent) and 'fleet starved' in n])

    def test_one_failed_repo_list_still_emits_supply_and_refill_diagnostics(self):
        cfg = scan_config('/work/app')
        cfg['work_order'] = {'backlog_floor': 15}
        cfg['host_caps'] = {'local': 4}
        cfg['issue_scan'].update({
            'repos': [DOTFILES, APP],
            'pr_repos': [DOTFILES, APP],
            'repo_roots': {DOTFILES: '/work/d', APP: '/work/a'},
        })
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            fw.begin_pass_counts()
            notices, bits = fw.issue_scan_pass(
                cfg, {}, NOW, [],
                pr_fetch=lambda _r: [],
                list_issues=lambda r: [make_issue(1), make_issue(2)] if r == DOTFILES else None,
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=lambda _c: 0,
                act=lambda _c: 0,
                pick_fn=triage.pick,
                list_backlog=lambda _r: 0,
            )
        self.assertIn('issue_scan_list_failed', bits)
        self.assertIn(f'issue_scan_list_failed_repo={APP}', bits)
        self.assertIn('ready_supply_partial=2', bits)
        self.assertIn('backlog_sweep_list_failed', bits)
        self.assertTrue(any('supply_degraded' in str(n) and APP in str(n) and 'readable ready_supply=2' in str(n) for n in notices), notices)
        self.assertFalse(any(str(n).startswith('backlog_floor_low') for n in notices), notices)

    def test_failed_pr_or_claimed_list_degrades_supply_instead_of_overcounting(self):
        cfg = scan_config('/work/app')
        cfg['work_order'] = {'backlog_floor': 15}
        cfg['host_caps'] = {'local': 4}
        cfg['issue_scan'].update({'repos': [APP], 'pr_repos': [APP], 'repo_roots': {APP: '/work/app'}})
        issues = [make_issue(n, [f'src/m_{n}.py']) for n in range(1, 17)]
        for label, prs_val, claimed_val, expected_bit in (
            ('pr_failed', None, [], f'issue_scan_pr_list_failed={APP}'),
            ('claimed_failed', [], None, f'issue_scan_claimed_list_failed={APP}'),
        ):
            with self.subTest(case=label), patch.object(fw, 'rpc', side_effect=fake_rpc):
                fw.begin_pass_counts()
                notices, bits = fw.issue_scan_pass(
                    cfg, {}, NOW, [],
                    pr_fetch=lambda _r: prs_val,
                    list_issues=lambda _r: issues,
                    list_claimed=lambda _r: claimed_val,
                    gate_check=lambda _c: True,
                    admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                    start_worker=lambda _c: 0,
                    act=lambda _c: 0,
                    pick_fn=triage.pick,
                    list_backlog=lambda _r: 0,
                )
                self.assertIn(expected_bit, bits)
                self.assertIn('ready_supply_partial=16', bits)
                self.assertIn('backlog_sweep_list_failed', bits)
                self.assertTrue(any('supply_degraded' in str(n) for n in notices), notices)


class UnlabeledIssuesGuard(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_flags_open_issues_without_workflow_state_labels_and_ignores_labeled_ones(self):
        open_rows = [
            {'number': 18079, 'title': 'P0 bug missing state', 'labels': [{'name': 'P0'}, {'name': 'bug'}]},
            {'number': 18092, 'title': 'Completely unlabeled', 'labels': []},
            {'number': 18100, 'title': 'P2 only', 'labels': [{'name': 'P2'}, {'name': 'size:S'}]},
            # Negative paths: every workflow state label must NOT be flagged.
            {'number': 201, 'title': 'Tracking epic', 'labels': [{'name': 'tracking'}]},
            {'number': 202, 'title': 'Blocked issue', 'labels': [{'name': 'blocked'}]},
            {'number': 203, 'title': 'Triage issue', 'labels': [{'name': 'needs-triage'}]},
            {'number': 204, 'title': 'Human issue', 'labels': [{'name': 'ready-for-human'}]},
            {'number': 205, 'title': 'Ready issue', 'labels': [{'name': 'ready-for-agent'}]},
            {'number': 206, 'title': 'Claimed issue', 'labels': [{'name': fw.ISSUE_CLAIM_LABEL}]},
            {'number': 207, 'title': 'Owner issue', 'labels': [{'name': 'owner'}]},
            {'number': 208, 'title': 'Deferred issue', 'labels': [{'name': 'deferred'}]},
        ]
        flagged = fw.unlabeled_open_issues(open_rows)
        self.assertEqual([r['number'] for r in flagged], [18079, 18100, 18092])

        cfg = scan_config('/work/app')
        cfg['issue_scan'].update({'repos': [APP], 'pr_repos': [APP], 'repo_roots': {APP: '/work/app'}})
        with patch.object(fw, 'rpc', side_effect=fake_rpc):
            fw.begin_pass_counts()
            notices, bits = fw.issue_scan_pass(
                cfg, {'issue_scan_backlog_sweep_at': NOW}, NOW, [],
                pr_fetch=lambda _r: [],
                list_issues=lambda _r: [],
                list_open=lambda _r: open_rows,
                gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
                start_worker=lambda _c: 0,
                act=lambda _c: 0,
                pick_fn=triage.pick,
                list_backlog=lambda _r: 0,
            )
        self.assertIn(f'unlabeled_issues={APP}:3', bits)
        unlabeled_notices = [str(n) for n in notices if str(n).startswith('unlabeled_issues:')]
        self.assertEqual(len(unlabeled_notices), 1, notices)
        self.assertIn('#18079', unlabeled_notices[0])
        self.assertIn('#18092', unlabeled_notices[0])
        for safe_num in (201, 202, 203, 204, 205, 206, 207, 208):
            self.assertNotIn(f'#{safe_num}', unlabeled_notices[0])


class HeavyJobAlonePlacement(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def _run_placement(self, issues, state, caps=None, occupied=None, refused_hosts=()):
        cfg = scan_config('/work/app')
        cfg['local_host'] = 'coord'
        cfg['host_caps'] = caps or {'coord': 2, 'host-a': 4, 'host-b': 4}
        cfg['work_order'] = {'min_active': 4, 'target_workers': 8, 'max_workers': 8}
        cfg['issue_scan'].update({'repos': [APP], 'pr_repos': [APP], 'repo_roots': {APP: '/work/app'}})
        starts = []
        with patch.object(fw, 'rpc', side_effect=fake_rpc), \
                patch.object(fw, '_host_maps_repo', return_value=True), \
                patch.object(fw, 'brief_lint_missing', return_value=[]):
            fw.begin_pass_counts()
            _n, bits = fw.issue_scan_pass(
                cfg, state, NOW, [],
                pr_fetch=lambda _r: [],
                list_issues=lambda _r: list(issues),
                gate_check=lambda _c: True,
                admit_fn=lambda h, *_a: {
                    'admitted': h not in refused_hosts,
                    'reason': 'load' if h in refused_hosts else '',
                    'occupied': (occupied or {}).get(h, 0),
                    'cap': cfg['host_caps'].get(h, 2),
                },
                start_worker=lambda cmd: (starts.append(cmd), 0)[1],
                act=lambda _c: 0,
                repo_id_lookup=lambda h, _r: f'id-{h}',
                pick_fn=triage.pick,
                list_backlog=lambda _r: 0,
            )
        return starts, bits

    def test_heavy_issue_skips_remote_host_busy_with_heavy_job_and_coordinator_running_head_checks(self):
        state = {
            'issue_scan_backlog_sweep_at': NOW,
            'heavy_jobs': {
                'at': NOW - 60,
                'hosts': {
                    'coord': {'env': '', 'jobs': [{'worker': 'head-checks', 'kind': 'tests', 'minutes': 2}], 'orphans': []},
                    'host-a': {'env': 'host-a', 'jobs': [{'worker': 'ctx_1', 'kind': 'xcodebuild', 'minutes': 5}], 'orphans': []},
                    'host-b': {'env': 'host-b', 'jobs': [], 'orphans': [{'type': 'sim', 'name': 'orphan', 'minutes': 10}]},
                },
                'unread': [],
            },
        }
        heavy_issue = make_issue(1, extra_body='Heavy: yes')
        starts, bits = self._run_placement([heavy_issue], state)
        self.assertEqual(len(starts), 1, bits)
        self.assertEqual(flag(starts[0], '--on'), 'host-b')
        self.assertIn('issue_scan_refused_host-a=heavy_job:xcodebuild', bits)

    def test_plain_unit_tests_and_unowned_processes_never_block_light_or_heavy_starts(self):
        state = {
            'issue_scan_backlog_sweep_at': NOW,
            'heavy_jobs': {
                'at': NOW - 30,
                'hosts': {
                    'coord': {'env': '', 'jobs': [
                        {'worker': 'ctx_t', 'kind': 'tests', 'minutes': 1},
                        {'worker': 'no live worker', 'kind': 'xcodebuild', 'minutes': 5},
                    ], 'orphans': []},
                    'host-a': {'env': 'host-a', 'jobs': [
                        {'worker': 'ctx_t2', 'kind': 'tests', 'minutes': 2},
                        {'worker': 'ctx_tsc', 'kind': 'tsc', 'minutes': 1},
                    ], 'orphans': []},
                },
                'unread': [],
            },
        }
        starts, bits = self._run_placement([make_issue(1)], state)
        self.assertEqual(len(starts), 1, bits)
        self.assertNotIn('--on', starts[0], 'plain tests/unowned process must not block coordinator')

    def test_light_start_still_uses_remote_host_with_heavy_job_while_coordinator_heavy_spills(self):
        state = {
            'issue_scan_backlog_sweep_at': NOW,
            'heavy_jobs': {
                'at': NOW - 30,
                'hosts': {
                    'coord': {'env': '', 'jobs': [{'worker': 'ctx_c', 'kind': 'xcodebuild', 'minutes': 2}], 'orphans': []},
                    'host-a': {'env': 'host-a', 'jobs': [{'worker': 'ctx_r', 'kind': 'xcodebuild', 'minutes': 5}], 'orphans': []},
                },
                'unread': [],
            },
        }
        # Coordinator is busy with xcodebuild -> spills to remote; remote host-a allows light start!
        starts, bits = self._run_placement([make_issue(1)], state)
        self.assertEqual(len(starts), 1, bits)
        self.assertEqual(flag(starts[0], '--on'), 'host-a')

    def test_heavy_issue_spills_off_coordinator_when_light_worker_is_occupied(self):
        heavy_issue = make_issue(1, extra_body='Heavy: yes')
        starts, bits = self._run_placement([heavy_issue], {'issue_scan_backlog_sweep_at': NOW}, occupied={'local': 1, 'coord': 1})
        self.assertEqual(len(starts), 1, bits)
        self.assertEqual(flag(starts[0], '--on'), 'host-a')

    def test_unplaceable_heavy_issue_defers_alone_and_allows_light_issues_on_coordinator_or_remote(self):
        heavy_issue = make_issue(1, extra_body='Heavy: yes')
        light_issue = make_issue(2)
        # Case 1: coordinator has 1 light worker + 1 free seat; all remote hosts are full -> heavy defers, light starts locally.
        starts1, bits1 = self._run_placement(
            [heavy_issue, light_issue],
            {'issue_scan_backlog_sweep_at': NOW},
            caps={'coord': 2, 'host-a': 4, 'host-b': 4},
            occupied={'local': 1, 'coord': 1, 'host-a': 4, 'host-b': 4},
        )
        self.assertEqual(len(starts1), 1, bits1)
        self.assertIn('#2|', flag(starts1[0], '--title'))
        self.assertNotIn('--on', starts1[0])
        self.assertIn('issue_deferred=1:heavy_job', bits1)

        # Case 2: coordinator refused for load, host-a runs xcodebuild (free light seats), host-b is full ->
        # mixed refusals (heavy_job + host_cap) defer heavy alone and light starts on host-a.
        mixed_state = {
            'issue_scan_backlog_sweep_at': NOW,
            'heavy_jobs': {'at': NOW - 30, 'hosts': {
                'host-a': {'env': 'host-a', 'jobs': [{'worker': 'ctx_h', 'kind': 'xcodebuild', 'minutes': 4}], 'orphans': []},
            }},
        }
        starts2, bits2 = self._run_placement(
            [heavy_issue, light_issue],
            mixed_state,
            caps={'coord': 2, 'host-a': 4, 'host-b': 4},
            occupied={'host-a': 1, 'host-b': 4},
            refused_hosts=('local', 'coord'),
        )
        self.assertEqual(len(starts2), 1, bits2)
        self.assertIn('#2|', flag(starts2[0], '--title'))
        self.assertEqual(flag(starts2[0], '--on'), 'host-a')
        self.assertIn('issue_deferred=1:heavy_job', bits2)

    def test_heavy_start_in_wave_one_blocks_second_start_on_coordinator_in_wave_two(self):
        # Two issues sharing src/shared.py force two waves in one pass: wave 1 starts heavy on coordinator,
        # wave 2 must see pass_heavy_hosts and spill to host-a rather than sharing coordinator.
        heavy_1 = make_issue(1, ['src/shared.py'], extra_body='Heavy: yes')
        light_2 = make_issue(2, ['src/shared.py'])
        starts, bits = self._run_placement([heavy_1, light_2], {'issue_scan_backlog_sweep_at': NOW})
        self.assertEqual(len(starts), 2, bits)
        self.assertNotIn('--on', starts[0])
        self.assertEqual(flag(starts[1], '--on'), 'host-a')

    def test_stale_heavy_jobs_report_does_not_block_placement(self):
        cfg = scan_config('/work/app')
        cfg['local_host'] = 'coord'
        cfg['host_caps'] = {'coord': 2}
        state = {
            'heavy_jobs': {
                'at': NOW - fw.HEAVY_JOBS_FRESH_SECONDS - 60,
                'hosts': {'coord': {'env': '', 'jobs': [{'worker': 'ctx_old', 'kind': 'xcodebuild', 'minutes': 20}], 'orphans': []}},
            },
        }
        self.assertIsNone(fw._host_heavy_job_reason('local', cfg, state, NOW))


class PipelineSlaDisjointSupply(unittest.TestCase):
    def test_collect_snapshot_counts_disjoint_startable_supply(self):
        now = dt.datetime(2026, 12, 30, 10, 0, 0, tzinfo=dt.timezone.utc)
        ready_rows = [
            {'number': 1, 'title': 'Overlap PR', 'body': '## Allowed files\n- src/pr.py\n', 'labels': [{'name': 'ready-for-agent'}], 'assignees': []},
            {'number': 2, 'title': 'Overlap Claimed', 'body': '## Allowed files\n- src/claimed.py\n', 'labels': [{'name': 'ready-for-agent'}], 'assignees': []},
            {'number': 3, 'title': 'Shared A', 'body': '## Allowed files\n- src/same.py\n', 'labels': [{'name': 'ready-for-agent'}], 'assignees': []},
            {'number': 4, 'title': 'Shared B', 'body': '## Allowed files\n- src/same.py\n', 'labels': [{'name': 'ready-for-agent'}], 'assignees': []},
            {'number': 5, 'title': 'Disjoint changelog 1', 'body': '## Allowed files\n- src/u1.py\n- changelog.d/\n', 'labels': [{'name': 'ready-for-agent'}], 'assignees': []},
            {'number': 6, 'title': 'Disjoint changelog 2', 'body': '## Allowed files\n- src/u2.py\n- changelog.d/\n', 'labels': [{'name': 'ready-for-agent'}], 'assignees': []},
        ]
        claimed_rows = [
            {'number': 50, 'title': 'Claimed', 'body': '## Allowed files\n- src/claimed.py\n', 'labels': [{'name': fw.ISSUE_CLAIM_LABEL}]},
        ]
        open_prs = [
            {
                'number': 99, 'title': 'Open PR', 'state': 'OPEN', 'isDraft': False,
                'headRefOid': 'a' * 40, 'headRefName': 'dev/99', 'labels': [], 'body': '',
                'createdAt': '2026-12-30T09:50:00Z', 'updatedAt': '2026-12-30T09:55:00Z',
                'mergedAt': None, 'comments': [], 'files': [{'path': 'src/pr.py'}],
            }
        ]

        def fake_run(cmd, **_kwargs):
            if cmd[:3] == ['gh', 'pr', 'list'] and 'open' in cmd:
                return subprocess.CompletedProcess(cmd, 0, json.dumps(open_prs), '')
            if cmd[:3] == ['gh', 'pr', 'list'] and 'merged' in cmd:
                return subprocess.CompletedProcess(cmd, 0, '[]', '')
            if cmd[:3] == ['gh', 'issue', 'list'] and 'ready-for-agent' in cmd:
                return subprocess.CompletedProcess(cmd, 0, json.dumps(ready_rows), '')
            if cmd[:3] == ['gh', 'issue', 'list'] and fw.ISSUE_CLAIM_LABEL in cmd:
                return subprocess.CompletedProcess(cmd, 0, json.dumps(claimed_rows), '')
            return subprocess.CompletedProcess(cmd, 1, '', 'ignored')

        snap = sla.collect_snapshot([APP], {}, now=now, run=fake_run)
        # #1 blocked by PR, #2 blocked by claimed, #3+#4 collapse to 1, #5+#6 disjoint despite changelog.d/ -> 3 total!
        self.assertEqual(snap['backlog']['supply'], 3)


if __name__ == '__main__':
    unittest.main()
