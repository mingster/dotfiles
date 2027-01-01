#!/usr/bin/env python3
"""#3445: advance-staging lines, provider fallback after a usage gate refusal, and runnable needs-triage issues on idle seats."""
from __future__ import annotations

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
FW_SPEC = importlib.util.spec_from_file_location('fleet_watch_3445', ROOT / 'script/fleet-watch.py')
fw = importlib.util.module_from_spec(FW_SPEC)
FW_SPEC.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import scan_config  # noqa: E402
import test_fleet_watch_backlog_unblock as backlog  # noqa: E402
import test_fleet_watch_detached_start as detached  # noqa: E402
import test_fleet_watch_triage as triage  # noqa: E402

make_open, make_ready, notices_with_prefix = backlog.make_open, backlog.make_ready, backlog.notices_with_prefix
NOW = triage.NOW
REPO = 'acme/app'
OLD_SHA, NEW_SHA, HEAD_SHA = 'a' * 40, 'b' * 40, 'c' * 40
DEPLOY_WAIT = 'Blocked by deploy: %s@%s' % (REPO, NEW_SHA)


def gate_refusal(provider):
    return fw.BabysitStartResult(3, 'worker-startup: refused by the usage gate (provider=%s)' % provider)


class ScanCase(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()
        self.state = {}
        self.starts = []
        self.lag_reads = []

    def scan(self, open_rows=(), ready=(), now=NOW, workers=(), occupied=0, cap=7, lag=(12, HEAD_SHA),
             start=lambda _c: 1, floor=12, pick=triage.pick):
        """One issue scan pass on one host. lag is what GitHub answers for staging...main."""
        self.state['issue_scan_backlog_sweep_at'] = now  # no refill start
        cfg = scan_config('/work/app')
        cfg['work_order'] = {'ready_floor': floor}
        cfg['host_caps'] = {'local': cap}
        cfg['issue_scan'].update({
            'repos': [REPO], 'pr_repos': [REPO], 'repo_roots': {REPO: '/work/app'}, 'role': 'fullstack-dev'})

        def staging_lag(repo):
            self.lag_reads.append(repo)
            return lag

        def start_worker(command):
            self.starts.append(command)
            return start(command)

        with patch.object(fw, 'rpc', side_effect=fake_rpc), \
                patch.object(fw, 'admit', side_effect=lambda *_a: {'admitted': occupied < cap, 'occupied': occupied}), \
                patch.object(fw, 'deploy_sha_is_ancestor', side_effect=lambda _r, sha, _live, _c: sha == OLD_SHA), \
                patch.object(fw, 'brief_lint_missing', return_value=[]):
            fw.begin_pass_counts()
            return fw.issue_scan_pass(
                cfg, self.state, now, list(workers),
                pr_fetch=lambda _r: [], list_issues=lambda _r: list(ready),
                list_open=lambda _r: None if open_rows is None else list(open_rows),
                gate_check=lambda _c: True, start_worker=start_worker, act=lambda _c: 0,
                pick_fn=pick, list_backlog=lambda _r: 0, issue_state=lambda *_ref: 'CLOSED', staging_lag=staging_lag,
            )


class AdvanceStaging(ScanCase):
    def lines(self, *args, **kwargs):
        return notices_with_prefix(self.scan(*args, **kwargs)[0], 'advance-staging:')

    def test_names_the_lag_and_every_waiting_issue(self):
        rows = [
            make_open(12, ('blocked',), DEPLOY_WAIT),
            make_open(9, ('needs-triage',), 'Blocked by: #3 (also waits for the staging deploy)'),
            make_open(10, ('needs-triage',), '- **Staging deploy lag:** the fix is on main only'),
            make_open(11, ('needs-triage',), 'Staging deploy lag: none\nDo not wait for the staging deploy.'),
        ]
        self.assertEqual(self.lines(rows), [
            'advance-staging: acme/app staging is 12 commit(s) behind main, no deploy worker is live and 3 open issue(s) wait on '
            'a staging deploy (#9, #10, #12); dispatch release-manager to advance staging now, do not wait for in-flight PRs'])

    def test_active_deploy_suppresses_it_and_it_fires_when_the_deploy_ends(self):
        rows = [make_open(12, ('blocked',), DEPLOY_WAIT)]
        self.assertEqual(len(self.lines(rows)), 1)
        for title in ('deploy-staging|release-manager', 'deploy-prod|release-manager'):
            live = triage.TriageWorker.live(None, 1, title=title)
            self.assertEqual(self.lines(rows, now=NOW + 300, workers=live), [], title)
        self.assertEqual(len(self.lines(rows, now=NOW + 600)), 1)

    def test_quiet_without_lag_without_a_waiting_issue_or_when_staging_has_the_commit(self):
        waiting = [make_open(12, ('blocked',), DEPLOY_WAIT)]
        self.assertEqual(self.lines(waiting, lag=(0, HEAD_SHA)), [])
        self.assertEqual(self.lines(waiting, lag=None), [])  # no staging branch, or gh failed
        self.assertEqual(self.lines([make_open(12, ('blocked',), 'Blocked by deploy: %s@%s' % (REPO, OLD_SHA))]), [])
        self.lag_reads.clear()
        self.assertEqual(self.lines([make_open(12, ('blocked',), 'Blocked by: #3')]), [])
        self.assertEqual(self.lines(None), [])
        self.assertEqual(self.lag_reads, [])

    def test_repeats_after_the_cooldown_or_for_a_new_waiting_issue(self):
        rows = [make_open(12, ('blocked',), DEPLOY_WAIT)]
        self.assertEqual(len(self.lines(rows)), 1)
        self.assertEqual(self.lines(rows, now=NOW + 300), [])
        self.assertEqual(self.lines(None, now=NOW + 400), [])  # an unread list keeps the cooldown
        self.assertEqual(self.lines(rows, now=NOW + 500), [])
        rows.append(make_open(13, ('blocked',), DEPLOY_WAIT))
        self.assertEqual(len(self.lines(rows, now=NOW + 600)), 1)
        self.assertEqual(len(self.lines(rows, now=NOW + 600 + fw.ADVANCE_STAGING_COOLDOWN_SECONDS)), 1)

    def test_lag_reader_parses_the_compare_answer_and_fails_closed(self):
        def gh(stdout, code=0):
            def run(command, **_kw):
                if code:
                    raise subprocess.CalledProcessError(code, command)
                return subprocess.CompletedProcess(command, 0, stdout, '')
            return run
        answer = json.dumps({'ahead_by': 4, 'base_commit': {'sha': HEAD_SHA}})
        self.assertEqual(fw.fetch_staging_lag(REPO, run=gh(answer)), (4, HEAD_SHA))
        self.assertIsNone(fw.fetch_staging_lag(REPO, run=gh('', code=1)))
        self.assertIsNone(fw.fetch_staging_lag(REPO, run=gh('{}')))

    def test_a_failed_github_read_does_not_break_the_commit_check(self):
        class Down:
            def get_json(self, *_args):
                raise OSError('offline')
        with patch.object(fw, '_use_gh_rest', return_value=True), patch.object(fw, '_gh_rest_client', return_value=Down()):
            self.assertFalse(fw.deploy_sha_is_ancestor(REPO, NEW_SHA, HEAD_SHA, {}))
            self.assertIsNone(fw.fetch_staging_lag(REPO))


class ProviderFallback(ScanCase):
    def avoided(self):
        return [c[c.index('--avoid-provider') + 1] if '--avoid-provider' in c else None for c in self.starts]

    def test_refused_provider_is_avoided_by_the_next_start_and_the_issue_is_not_deferred(self):
        ready = [make_ready(1)]
        _n, bits = self.scan(ready=ready, start=lambda _c: gate_refusal('antigravity'))
        self.assertIn('issue_provider_fallback=1:antigravity', bits)
        self.assertFalse([b for b in bits if b.startswith('issue_deferred=')], bits)
        _n, bits = self.scan(ready=ready, now=NOW + 300, start=lambda _c: 0)
        self.assertIn('issue_start=1', bits)
        self.assertEqual(self.avoided(), [None, 'antigravity'])
        self.assertFalse(self.state['issue_scan_provider_refused'][REPO])

    def test_detached_start_settles_the_refusal_and_launches_the_other_provider_in_the_same_pass(self):
        """The live path (#3341): starts run detached, and the next pass reads how they ended."""
        with tempfile.TemporaryDirectory() as tmp:
            calls, records = Path(tmp) / 'calls.log', Path(tmp) / 'records'
            stub = detached.write_stub_script(
                tmp, 'startup.sh',
                'echo "$*" >> %s\n'
                'case " $* " in\n'
                '  *" --avoid-provider antigravity "*) echo \'{"dispatchId": "ctx_b", "terminalId": "term_b"}\'; exit 0 ;;\n'
                'esac\n'
                'echo "worker-startup: refused by the usage gate (provider=antigravity)" >&2; exit 3\n' % json.dumps(str(calls)))
            cfg = detached.scan_config(tmp, stub, host_caps={'local': 4})
            record = detached.rs.record_path(records, fw.start_record_key('issue', detached.REPO, 5))
            self.state['issue_scan_backlog_sweep_at'] = NOW

            def scan(now):
                fw.begin_pass_counts()
                return fw.issue_scan_pass(
                    cfg, self.state, now, [], list_issues=lambda _r: [detached.make_issue(5)], pr_fetch=lambda _r: [],
                    list_claimed=lambda _r: [], gate_check=lambda _c: True, act=lambda _c: 0, records_dir=records,
                    admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4})[1]

            def ended(code):
                return detached.wait_for(lambda: (detached.rs.read_record(record) or {}).get('exit_code') == code)
            self.assertIn('issue_launch=5', scan(NOW))
            self.assertTrue(ended(3))
            bits = scan(NOW + 60)
            self.assertIn('issue_provider_fallback=5:antigravity', bits)
            self.assertIn('issue_launch=5', bits)
            self.assertTrue(ended(0))
            self.assertEqual(
                ['--avoid-provider antigravity' in line for line in calls.read_text(encoding='utf-8').splitlines()],
                [False, True])

    def test_non_builder_start_is_picked_on_the_other_provider(self):
        issue = dict(make_ready(1), labels=[{'name': 'ready-for-agent'}, {'name': 'role:qa'}])

        def pick(role, tier=None, avoid_provider=None):
            rows = [{'provider': p, 'model': m, 'verdict': 'allowed', 'eligible': p != avoid_provider}
                    for p, m in (('antigravity', 'gemini-4-neon-high'), ('claude', 'opus'))]
            return {'role': role, 'selected': next(r for r in rows if r['eligible']), 'candidates': rows}
        self.scan(ready=[issue], start=lambda _c: gate_refusal('antigravity'), pick=pick)
        self.scan(ready=[issue], now=NOW + 300, start=lambda _c: 0, pick=pick)
        self.assertEqual([c[c.index('--agent') + 1] for c in self.starts], ['antigravity', 'claude'])

    def test_all_providers_exhausted_defers_without_an_override_and_asks_again_later(self):
        for second in (gate_refusal('claude'), gate_refusal('antigravity'),  # the same one twice: no other was usable
                       fw.BabysitStartResult(3, 'worker-startup: no builder provider available on local (pick exit 3)')):
            with self.subTest(second=str(second)):
                self.state, self.starts = {}, []
                ready = [make_ready(1)]
                self.scan(ready=ready, start=lambda _c: gate_refusal('antigravity'))
                _n, bits = self.scan(ready=ready, now=NOW + 300, start=lambda _c, result=second: result)
                self.assertTrue([b for b in bits if b.startswith('issue_deferred=1:')], bits)
                self.scan(ready=ready, now=NOW + 600, start=lambda _c: 0)
                self.assertEqual(self.avoided(), [None, 'antigravity', None])
                for command in self.starts:
                    self.assertFalse({'--route-override', '--force-over-cap', '--force-host'} & set(command), command)

    def test_a_role_with_no_other_provider_defers_instead_of_going_quiet(self):
        issue = dict(make_ready(1), labels=[{'name': 'ready-for-agent'}, {'name': 'role:qa'}])

        def pick(role, tier=None, avoid_provider=None):
            only = {'provider': 'claude', 'model': 'opus', 'verdict': 'allowed', 'eligible': avoid_provider != 'claude'}
            return {'role': role, 'selected': only if only['eligible'] else None, 'candidates': [only]}
        self.scan(ready=[issue], start=lambda _c: gate_refusal('claude'), pick=pick)
        _n, bits = self.scan(ready=[issue], now=NOW + 300, pick=pick)
        self.assertEqual(len(self.starts), 1)
        self.assertTrue([b for b in bits if b.startswith('issue_deferred=1:usage_gate')], bits)

    def test_an_earlier_avoided_provider_is_not_replaced_by_grok(self):
        kept = ['x', '--avoid-provider', 'antigravity']
        self.assertEqual(fw.add_avoid_grok(kept), kept)
        self.assertEqual(fw.add_avoid_grok(['x']), ['x', '--avoid-provider', 'grok'])


class RunnableTriage(ScanCase):
    def lines(self, rows, **kwargs):
        return notices_with_prefix(self.scan(rows, **kwargs)[0], 'idle-capacity-unblock:')

    def test_names_runnable_ops_and_walks_by_priority(self):
        rows = [
            make_open(21, ('needs-triage', 'role:ops', 'P2'), 'Monthly close setup.\nBlocked by: none'),
            make_open(22, ('needs-triage', 'role:qa', 'P1'), 'Blocked by: #3'),  # 3 is closed
            make_open(23, ('needs-triage', 'role:ux', 'P3'), 'Run the ux-ui-walk on staging.'),
        ]
        (line,) = self.lines(rows)
        self.assertIn('ready_supply=0 < floor=12', line)
        self.assertTrue(line.endswith(
            '; dispatch these coordinator-runnable needs-triage walks and ops now: acme/app#22, acme/app#21, acme/app#23'), line)

    def test_leaves_out_every_issue_that_waits_on_something(self):
        held = [
            make_open(31, ('needs-triage', 'role:ops'), 'Blocked by: owner approval'),
            make_open(32, ('needs-triage', 'role:qa'), DEPLOY_WAIT),
            make_open(33, ('needs-triage', 'role:qa'), 'Staging deploy lag: fix not live'),
            make_open(34, ('needs-triage', 'role:ops'), 'Blocked until: 2999-01-01'),
            make_open(35, ('needs-triage', 'role:ops'), 'Blocked by: the bank sends the contract'),
            make_open(36, ('needs-triage', 'role:ops'), 'Blocked by: #31'),
            make_open(37, ('needs-triage', 'role:ops'), 'Sales reviewed: pending'),
            make_open(38, ('needs-triage', 'role:ops', 'owner'), 'Setup.'),
            make_open(39, ('needs-triage',), 'Setup.'),
        ]
        found = fw.coordinator_runnable_triage({REPO: held}, NOW, lambda *_ref: 'CLOSED')
        self.assertEqual([row['number'] for _repo, row in found], [])
        unreadable = make_open(40, ('needs-triage', 'role:ops'), 'Blocked by: #3')
        self.assertEqual(fw.coordinator_runnable_triage({REPO: [unreadable]}, NOW, lambda *_ref: None), [])

    def test_blocker_states_are_read_only_when_the_line_can_print(self):
        rows = [make_open(22, ('needs-triage', 'role:qa'), 'Blocked by: #3')]
        with patch.object(fw, 'coordinator_runnable_triage', wraps=fw.coordinator_runnable_triage) as read:
            self.assertEqual(len(self.lines(rows)), 1)
            self.assertEqual(self.lines(rows, now=NOW + 300), [])
            self.assertEqual(self.lines(rows, now=NOW + 600, occupied=4), [])
            self.assertEqual(read.call_count, 1)

    def test_four_free_seats_are_enough_even_with_supply_at_the_floor(self):
        rows = [make_open(21, ('needs-triage', 'role:ops'), 'Monthly close setup.')]
        ready = [make_ready(n) for n in range(1, 13)]
        (line,) = self.lines(rows, ready=ready, occupied=3)
        self.assertIn('4 free slots', line)
        self.assertNotIn('ready_supply', line)
        self.assertEqual(self.lines(rows, ready=ready, occupied=3, now=NOW + 300), [])
        self.state = {}
        self.assertEqual(self.lines(rows, ready=ready, occupied=4), [])
        self.assertEqual(self.lines(rows, ready=ready, floor=0), [])


if __name__ == '__main__':
    unittest.main()
