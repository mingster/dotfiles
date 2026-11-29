"""Three short supply passes in a row force the supply worker, clear stale blocked labels and hand it stale claims (#1876)."""
import importlib.util
import unittest
from pathlib import Path
from unittest.mock import patch
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules load from any cwd
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_1876', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_park import scan_config  # noqa: E402
from test_fleet_watch_1216 import row  # noqa: E402
import test_fleet_watch_triage as triage  # noqa: E402  (a module import keeps its TestCases out of this file)
NOW, pick = triage.NOW, triage.pick

REPO = scan_config('/work/app')['issue_scan']['repos'][0]
ORDER = {'min_active': 3, 'target_workers': 10}
BRIEF = Path(__file__).parent.parent.parent / 'docs/agents/supply-worker-brief.md'


def live(n, title='#99|fullstack-dev'):
    return triage.TriageWorker.live(None, n, title=title)


def run_pass(state, issues=(), workers=(), open_count=5, blocked=(), ref_states=None, claimed=(), acts=None, now=NOW, prs=()):
    config = scan_config('/work/app')
    config['work_order'] = dict(ORDER)
    starts = []
    acts = [] if acts is None else acts

    def start(command):
        starts.append(command)
        return 0

    def act(command):
        acts.append(command)
        return 0

    with patch.object(fw, 'rpc', side_effect=fake_rpc):
        _n, bits = fw.issue_scan_pass(
            config, state, now, list(workers), pr_fetch=lambda _r: None if prs is None else list(prs),
            list_issues=lambda _r: list(issues),
            gate_check=lambda _c: True, admit_fn=lambda *_a: {'admitted': True, 'occupied': 0},
            start_worker=start, act=act, repo_id_lookup=lambda _h, _r: 'repo-id',
            pick_fn=pick, list_backlog=lambda _r: 3,
            count_open=lambda _r: open_count, list_blocked=lambda _r: list(blocked),
            ref_state=lambda r, n: (ref_states or {}).get((r, n)), list_claimed=lambda _r: list(claimed),
        )
    supply = [c for c in starts if 'supply-architect-pm' in c]
    return supply, bits


def recent_state():
    # A supply worker started 10 minutes ago, so the interval still holds.
    return {'issue_scan_backlog_sweep_at': NOW, 'work_order_supply_at': NOW - 600}


class ShortPassCount(unittest.TestCase):
    def test_count_increments_on_short_passes_and_resets_when_supply_fills_the_seats(self):
        state = recent_state()
        for expected in (1, 2):
            supply, bits = run_pass(state)
            self.assertEqual(supply, [], bits)
            self.assertIn('supply_skip_recent', bits)
            self.assertEqual(state['work_order_short_passes'], expected)
        _s, bits = run_pass(state, issues=[row(n) for n in range(1, 4)], workers=live(7))
        self.assertIn('supply_enough=3:3', bits)
        self.assertEqual(state['work_order_short_passes'], 0)

    def test_third_short_pass_forces_supply_despite_the_interval(self):
        state = recent_state()
        run_pass(state)
        run_pass(state)
        supply, bits = run_pass(state)
        self.assertEqual(supply, [], bits)
        self.assertIn('supply_force=3', bits)
        self.assertIn('supply_skip_recent', bits)
        self.assertEqual(state['work_order_short_passes'], 3)
        state['work_order_supply_at'] = NOW - 7201
        supply, bits = run_pass(state)
        self.assertEqual(len(supply), 1, bits)
        self.assertIn('supply_force=4', bits)
        self.assertEqual(state['work_order_supply_at'], NOW)
        self.assertEqual(state['work_order_short_passes'], 0)

    def test_forced_pass_still_respects_a_live_supply_worker(self):
        state = {'issue_scan_backlog_sweep_at': NOW, 'work_order_supply_at': NOW - 7201, 'work_order_short_passes': 2}
        supply, bits = run_pass(state, workers=live(1, title='#0|architect-pm|supply'))
        self.assertEqual(supply, [])
        self.assertEqual(bits.count('supply_skip_live'), 1)
        self.assertFalse([b for b in bits if b.startswith(('supply_force', 'unblock'))], bits)
        self.assertEqual(state['work_order_short_passes'], 3)  # the first pass after it ends is forced
        supply, bits = run_pass(state)
        self.assertEqual(len(supply), 1, bits)
        self.assertIn('supply_force=4', bits)

    def test_zero_open_issues_means_no_trigger(self):
        state = dict(recent_state(), work_order_short_passes=2)
        acts = []
        blocked = [{'number': 7, 'body': 'Blocked by #6'}]
        supply, bits = run_pass(state, open_count=0, blocked=blocked, ref_states={(REPO, 6): 'CLOSED'}, acts=acts)
        self.assertEqual(supply, [])
        self.assertIn('supply_force_no_issues', bits)
        self.assertIn('supply_skip_recent', bits)
        self.assertEqual(acts, [])

    def test_unreadable_open_count_is_not_zero_and_not_a_trigger(self):
        state = dict(recent_state(), work_order_short_passes=2)
        supply, bits = run_pass(state, open_count=None)
        self.assertEqual(supply, [])
        self.assertIn('supply_force_unknown', bits)


class StaleBlocked(unittest.TestCase):
    def clear(self, rows, states, edit_rc=0):
        acts = []

        def act(command):
            acts.append(command)
            return edit_rc if 'edit' in command else 0

        bits = fw.clear_stale_blocked([REPO], lambda _r: rows, lambda r, n: states.get((r, n)), act)
        return bits, acts

    def test_cleared_only_when_every_blocker_is_closed(self):
        rows = [
            {'number': 10, 'body': 'Blocked by #8\nBlocked by other/repo#3'},
            {'number': 11, 'body': '## Blocked by\n- #8\n- #9'},
        ]
        states = {(REPO, 8): 'CLOSED', ('other/repo', 3): 'CLOSED', (REPO, 9): 'OPEN'}
        bits, acts = self.clear(rows, states)
        self.assertEqual(bits, ['unblock=10'])
        self.assertEqual(acts[0], ['gh', 'issue', 'edit', '10', '--repo', REPO, '--remove-label', 'blocked',
                                   '--add-label', 'needs-triage'])
        self.assertEqual(acts[1][:4], ['gh', 'issue', 'comment', '10'])
        self.assertIn('#8, other/repo#3', acts[1][-1])
        self.assertEqual(len(acts), 2)

    def test_left_alone_when_unparseable_unknown_or_without_refs(self):
        rows = [
            {'number': 20, 'body': 'Blocked by the owner decision'},
            {'number': 21, 'body': 'Blocked by #8\nBlocked by the staging deploy'},
            {'number': 22, 'body': 'Blocked by #5'},
            {'number': 23, 'body': 'waiting on something'},
            {'number': 24, 'body': 'Blocked by #8', 'blockedBy': {'nodes': [{'state': 'OPEN'}]}},
        ]
        bits, acts = self.clear(rows, {(REPO, 8): 'CLOSED'})  # #5 unreadable
        self.assertEqual((bits, acts), ([], []))

    def edit_for(self, row, states=None):
        _bits, acts = self.clear([dict({'number': 40, 'body': 'Blocked by #8'}, **row)], dict({(REPO, 8): 'CLOSED'}, **(states or {})))
        return acts[0][acts[0].index('--remove-label'):]

    def test_unblocked_issue_with_acceptance_gets_ready_for_agent(self):
        self.assertEqual(self.edit_for({'body': 'Blocked by #8\n\n## Acceptance criteria\n- works'}),
                         ['--remove-label', 'blocked', '--add-label', 'ready-for-agent'])

    def test_acceptance_in_a_comment_counts_too(self):
        row = {'comments': [{'body': 'ping'}, {'body': '**Acceptance:** it works'}]}
        self.assertEqual(self.edit_for(row), ['--remove-label', 'blocked', '--add-label', 'ready-for-agent'])

    def test_unblocked_issue_without_acceptance_gets_needs_triage(self):
        self.assertEqual(self.edit_for({'labels': [{'name': 'blocked'}, {'name': 'bug'}]}),
                         ['--remove-label', 'blocked', '--add-label', 'needs-triage'])

    def test_another_hold_state_or_claim_label_means_only_remove_blocked(self):
        for keep in ('deferred', 'owner', 'tracking', 'ready-for-human', 'ready-for-agent', 'needs-triage', 'status:進行中'):
            row = {'body': 'Blocked by #8\n\n## Acceptance\n- x', 'labels': [{'name': 'blocked'}, {'name': keep}]}
            self.assertEqual(self.edit_for(row), ['--remove-label', 'blocked'], keep)

    def test_fetch_blocked_issues_requests_labels_and_comments(self):
        seen = []

        class Proc:
            stdout = '[]'

        def run(command, **_k):
            seen.append(command)
            return Proc()

        fw.fetch_blocked_issues(REPO, run=run)
        self.assertEqual(seen[0][seen[0].index('--json') + 1], 'number,body,blockedBy,labels,comments')

    def test_failed_edit_does_not_comment(self):
        bits, acts = self.clear([{'number': 30, 'body': 'Blocked by #8'}], {(REPO, 8): 'CLOSED'}, edit_rc=1)
        self.assertEqual(bits, ['unblock_fail=30'])
        self.assertEqual(len(acts), 1)

    def test_merged_pr_reads_closed(self):
        class Proc:
            returncode = 0
            stdout = 'closed\n'
        self.assertEqual(fw.fetch_ref_state(REPO, 5, run=lambda *_a, **_k: Proc()), 'CLOSED')

    def test_forced_pass_clears_stale_blocked(self):
        state = dict(recent_state(), work_order_short_passes=2)
        acts = []
        _s, bits = run_pass(state, blocked=[{'number': 7, 'body': 'Blocked by #6'}], ref_states={(REPO, 6): 'CLOSED'}, acts=acts)
        self.assertIn('unblock=7', bits)
        self.assertIn(['gh', 'issue', 'edit', '7', '--repo', REPO, '--remove-label', 'blocked',
                       '--add-label', 'needs-triage'], acts)


class SupplyBrief(unittest.TestCase):
    def test_brief_grills_the_coordinator_not_the_owner(self):
        text = BRIEF.read_text(encoding='utf-8')
        for needle in ('orca orchestration ask', 'ready-for-human', 'needs-triage', 'owner-decisions.sh',
                       'Never ask the owner directly', 'cost of B', 'status:進行中'):
            self.assertIn(needle, text)

    def test_stale_claims_are_listed_in_the_supply_brief(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        supply, bits = run_pass(state, claimed=[{'number': 41}, {'number': 42}],
                                workers=[dict(live(1)[0], _task_title='#42|fullstack-dev')])
        self.assertEqual(len(supply), 1, bits)
        text = Path(supply[0][supply[0].index('--spec') + 1]).read_text(encoding='utf-8')
        self.assertIn('## Claimed with no live worker\n\n- %s#41\n' % REPO, text)
        self.assertNotIn('#42\n', text.split('## Claimed with no live worker')[1])


def spec_text(supply):
    return Path(supply[0][supply[0].index('--spec') + 1]).read_text(encoding='utf-8')


def open_pr(number, body=None):
    return {'number': 900 + number, 'state': 'OPEN', 'body': body or 'Closes #%d' % number, 'headRefName': 'mingster/x'}


class StaleClaimHolds(unittest.TestCase):
    def stale(self, claimed, prs=None, pr_fetch=None):
        return fw.stale_claimed_issues(
            {}, NOW, [], lambda _r: list(claimed), [REPO],
            pr_fetch if pr_fetch is not None else (None if prs is None else (lambda _r: prs)),
        )

    def test_fetch_claimed_issues_requests_labels(self):
        seen = []

        class Proc:
            stdout = '[]'

        def run(command, **_k):
            seen.append(command)
            return Proc()

        fw.fetch_claimed_issues(REPO, run=run)
        self.assertEqual(seen[0][seen[0].index('--json') + 1], 'number,labels')

    def test_hold_labels_skip_the_claim_in_dict_and_string_form(self):
        for hold in ('blocked', 'deferred', 'tracking', 'owner'):
            claimed = [{'number': 51, 'labels': [{'name': 'status:進行中'}, {'name': hold}]},
                       {'number': 52, 'labels': [hold]}]
            self.assertEqual(self.stale(claimed), [], hold)

    def test_rows_without_labels_or_other_labels_are_still_stale(self):
        claimed = [{'number': 53}, {'number': 54, 'labels': [{'name': 'status:進行中'}]}]
        self.assertEqual(self.stale(claimed), [(REPO, 53), (REPO, 54)])

    def test_open_pr_for_the_issue_skips_the_claim(self):
        self.assertEqual(self.stale([{'number': 61}], prs=[open_pr(61)]), [])

    def test_unrelated_or_closed_pr_does_not_skip_the_claim(self):
        closed = dict(open_pr(62), state='CLOSED')
        self.assertEqual(self.stale([{'number': 62}], prs=[open_pr(63), closed]), [(REPO, 62)])

    def test_unreadable_pr_list_leaves_the_claim_out(self):
        self.assertEqual(self.stale([{'number': 64}], pr_fetch=lambda _r: None), [])

    def test_issue_scan_pass_does_not_hand_over_a_claim_with_an_open_pr(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        supply, bits = run_pass(state, claimed=[{'number': 41}, {'number': 42}],
                                workers=[dict(live(1)[0], _task_title='#42|fullstack-dev')], prs=[open_pr(41)])
        self.assertEqual(len(supply), 1, bits)
        self.assertNotIn('## Claimed with no live worker', spec_text(supply))

    def test_issue_scan_pass_leaves_claim_out_when_pr_list_is_unreadable(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        supply, bits = run_pass(state, claimed=[{'number': 41}], prs=None,
                                workers=[dict(live(1)[0], _task_title='#40|fullstack-dev')])
        self.assertEqual(len(supply), 1, bits)
        self.assertNotIn('## Claimed with no live worker', spec_text(supply))

    def test_supply_first_passes_the_pr_list_to_the_stale_claim_check(self):
        state = dict(recent_state(), work_order_short_passes=2)
        captured = []

        def capture(*args, **_k):
            captured.append(args[-1])
            return ([], 0)

        config = scan_config('/work/app')
        config['work_order'] = dict(ORDER)
        with patch.object(fw, 'work_order_try_supply', side_effect=capture):
            fw.issue_scan_supply_first(
                config, state, NOW, [], gate_check=lambda _c: True,
                admit_fn=lambda *_a: {'admitted': True, 'occupied': 0}, start_worker=lambda _c: 0,
                act=lambda _c: 0, pick_fn=pick, count_open=lambda _r: 5,
                list_blocked=lambda _r: [], ref_state=lambda r, n: None,
                list_claimed=lambda _r: [{'number': 71}, {'number': 72}],
                pr_fetch=lambda _r: [open_pr(71)],
            )
        self.assertEqual(len(captured), 1)
        self.assertEqual(captured[0]([REPO]), [(REPO, 72)])


if __name__ == '__main__':
    unittest.main()
