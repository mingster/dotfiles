"""Per-issue triage batching, cooldown, marker-based activity detection, and negative paths (#1723, #3217)."""
import datetime
import json
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
from test_fleet_watch_park import scan_config
from test_fleet_watch_triage import NOW, fw, run

ORDER = {'min_active': 3, 'target_workers': 8}
REPO = scan_config('/work/app')['issue_scan']['repos'][0]
MARKER = '<!-- fleet-triage -->'


def stamp(epoch):
    return datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc).isoformat().replace('+00:00', 'Z')


def spec_text(triage_cmd):
    return Path(triage_cmd[triage_cmd.index('--spec') + 1]).read_text(encoding='utf-8')


def live_worker(title='#0|architect-pm'):
    return {
        'dispatchId': 'd_live', 'dispatchStatus': 'running', 'terminalState': 'active',
        '_task_title': title,
        'projection': {'liveness': {'verdict': 'live'}, 'host': {'id': 'local'}},
    }


def finished_worker(title='#0|architect-pm'):
    return {
        'dispatchId': 'd_done', 'dispatchStatus': 'completed', 'terminalState': 'released',
        '_task_title': title,
        'projection': {'liveness': {'verdict': 'settled'}, 'host': {'id': 'local'}},
    }


class TriageUnchanged(unittest.TestCase):
    def test_urgent_same_backlog_twice_starts_one_and_records_attempts_not_seen(self):
        backlog = {7: stamp(NOW - 5000)}
        state = {'issue_scan_backlog_sweep_at': NOW}
        first, bits1, state = run([], backlog=backlog, state=state, order=ORDER)
        self.assertEqual(len(first), 1, bits1)
        self.assertNotIn('issue_scan_triage_seen', state)
        self.assertEqual(
            state['issue_scan_triage_attempts'][REPO],
            {'7': {'at': NOW, 'updated_at': stamp(NOW - 5000)}},
        )
        second, bits2, _state = run([], backlog=backlog, state=state, order=ORDER, now=NOW + 60)
        self.assertEqual(second, [])
        self.assertIn('triage_skip_unchanged', bits2)

    def test_workers_own_marked_comment_starts_nothing(self):
        t0 = stamp(NOW - 5000)
        t_comment = stamp(NOW + 30)
        state = {'issue_scan_backlog_sweep_at': NOW}
        first, _bits, state = run([], backlog={7: t0}, state=state, order=ORDER)
        self.assertEqual(len(first), 1)
        seen_calls = []

        def activity(_repo, nums):
            seen_calls.append(nums)
            return {
                7: {
                    'lastEditedAt': None,
                    'comments': [
                        {'createdAt': t_comment, 'lastEditedAt': None,
                         'body': 'Questions:\nA. Go\n\n' + MARKER + '\n'},
                    ],
                },
            }

        second, bits, state = run(
            [], backlog={7: t_comment}, state=state, order=ORDER, now=NOW + 60, triage_activity=activity,
        )
        self.assertEqual(second, [])
        self.assertIn('triage_skip_unchanged', bits)
        self.assertEqual(seen_calls, [[7]])
        # Baseline stays at the value read before the first start.
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7'], {'at': NOW, 'updated_at': t0})

    def test_reply_during_run_starts_triage(self):
        t0 = stamp(NOW - 5000)
        t_reply = stamp(NOW + 20)
        t_worker = stamp(NOW + 40)
        state = {'issue_scan_backlog_sweep_at': NOW}
        run([], backlog={7: t0}, state=state, order=ORDER)
        # While worker is live, no second triage starts and baseline does not change.
        while_live, live_bits, state = run(
            [], backlog={7: t_worker}, state=state, order=ORDER, now=NOW + 50,
            workers=[live_worker('#0|architect-pm')],
            triage_activity=lambda _r, _n: self.fail('should not query GraphQL while triage worker is live'),
        )
        self.assertEqual(while_live, [])
        self.assertIn('triage_skip_live', live_bits)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7']['updated_at'], t0)

        # After worker finishes, owner reply posted during the run triggers triage.
        activity = lambda _r, _n: {
            7: {
                'lastEditedAt': None,
                'comments': [
                    {'createdAt': t_reply, 'lastEditedAt': None, 'body': 'A'},
                    {'createdAt': t_worker, 'lastEditedAt': None, 'body': 'Questions\n' + MARKER},
                ],
            },
        }
        after, bits, state = run(
            [], backlog={7: t_worker}, state=state, order=ORDER, now=NOW + 120,
            workers=[finished_worker('#0|architect-pm')], triage_activity=activity,
        )
        self.assertEqual(len(after), 1, bits)
        self.assertIn('- #7', spec_text(after[0]))
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7'], {'at': NOW + 120, 'updated_at': t_worker})

    def test_reply_between_worker_exit_and_next_pass_starts_triage(self):
        t0 = stamp(NOW - 5000)
        t_worker = stamp(NOW + 40)
        t_reply = stamp(NOW + 90)
        state = {'issue_scan_backlog_sweep_at': NOW}
        run([], backlog={7: t0}, state=state, order=ORDER)
        activity = lambda _r, _n: {
            7: {
                'lastEditedAt': None,
                'comments': [
                    {'createdAt': t_worker, 'lastEditedAt': None, 'body': 'Questions\n' + MARKER},
                    {'createdAt': t_reply, 'lastEditedAt': None, 'body': 'Option B please'},
                ],
            },
        }
        triage, bits, state = run(
            [], backlog={7: t_reply}, state=state, order=ORDER, now=NOW + 120, triage_activity=activity,
        )
        self.assertEqual(len(triage), 1, bits)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7'], {'at': NOW + 120, 'updated_at': t_reply})

    def test_owner_edit_of_marked_comment_starts_triage(self):
        t0 = stamp(NOW - 5000)
        t_worker = stamp(NOW + 30)
        t_edit = stamp(NOW + 90)
        state = {'issue_scan_backlog_sweep_at': NOW}
        run([], backlog={7: t0}, state=state, order=ORDER)
        activity = lambda _r, _n: {
            7: {
                'lastEditedAt': None,
                'comments': [
                    {'createdAt': t_worker, 'lastEditedAt': t_edit,
                     'body': 'Questions (owner answered inline)\n' + MARKER},
                ],
            },
        }
        triage, bits, _state = run(
            [], backlog={7: t_edit}, state=state, order=ORDER, now=NOW + 120, triage_activity=activity,
        )
        self.assertEqual(len(triage), 1, bits)

    def test_body_edit_starts_triage_while_label_or_xref_only_does_not(self):
        t0 = stamp(NOW - 5000)
        t_bump = stamp(NOW + 30)
        state = {'issue_scan_backlog_sweep_at': NOW}
        run([], backlog={7: t0}, state=state, order=ORDER)
        # Label change or cross-reference bumps updatedAt without body edit, comment edit, or unmarked comment.
        no_change, bits1, state = run(
            [], backlog={7: t_bump}, state=state, order=ORDER, now=NOW + 60,
            triage_activity=lambda _r, _n: {7: {'lastEditedAt': t0, 'comments': []}},
        )
        self.assertEqual(no_change, [])
        self.assertIn('triage_skip_unchanged', bits1)
        # Body edit after baseline starts triage.
        t_body = stamp(NOW + 90)
        body_edit, bits2, _state = run(
            [], backlog={7: t_body}, state=state, order=ORDER, now=NOW + 120,
            triage_activity=lambda _r, _n: {7: {'lastEditedAt': t_body, 'comments': []}},
        )
        self.assertEqual(len(body_edit), 1, bits2)

    def test_unrelated_architect_pm_finishing_changes_no_entry(self):
        t0 = stamp(NOW - 5000)
        state = {'issue_scan_backlog_sweep_at': NOW}
        run([], backlog={7: t0}, state=state, order=ORDER)
        before = dict(state['issue_scan_triage_attempts'][REPO])
        # Unrelated #0|architect-pm (e.g. backlog sweep) finishing leaves attempt entries untouched.
        triage, bits, state = run(
            [], backlog={7: t0}, state=state, order=ORDER, now=NOW + 60,
            workers=[finished_worker('#0|architect-pm')],
        )
        self.assertEqual(triage, [])
        self.assertIn('triage_skip_unchanged', bits)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO], before)

    def test_changed_issue_waits_out_two_hours_when_not_urgent_then_starts(self):
        t0 = stamp(NOW - 5000)
        t_reply = stamp(NOW + 60)
        state = {'issue_scan_backlog_sweep_at': NOW}
        run([], backlog={7: t0}, state=state)
        activity = lambda _r, _n: {
            7: {'lastEditedAt': None, 'comments': [{'createdAt': t_reply, 'lastEditedAt': None, 'body': 'reply'}]},
        }
        # Not urgent and inside 2h interval: waits out the interval.
        waiting, bits1, state = run(
            [], backlog={7: t_reply}, state=state, now=NOW + 3600, triage_activity=activity,
        )
        self.assertEqual(waiting, [])
        self.assertIn('triage_skip_recent', bits1)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7']['updated_at'], t0)
        # After 2h interval: starts.
        started, bits2, state = run(
            [], backlog={7: t_reply}, state=state, now=NOW + 7200, triage_activity=activity,
        )
        self.assertEqual(len(started), 1, bits2)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7'], {'at': NOW + 7200, 'updated_at': t_reply})

    def test_batch_for_new_issue_leaves_cooling_issue_out_and_includes_past_cooldown_or_changed(self):
        t0 = stamp(NOW - 5000)
        state = {'issue_scan_backlog_sweep_at': NOW}
        run([], backlog={7: t0}, state=state, order=ORDER)
        # Inside 30m cooldown (1800s): new issue #8 starts a batch without cooling unchanged #7.
        triage1, bits1, state = run(
            [], backlog={7: t0, 8: stamp(NOW + 10)}, state=state, order=ORDER, now=NOW + 600,
        )
        self.assertEqual(len(triage1), 1, bits1)
        self.assertIn('triage_start=1', bits1)
        text1 = spec_text(triage1[0])
        self.assertIn('- #8', text1)
        self.assertNotIn('- #7', text1)
        # #7 was not in the batch, so its attempt entry is unchanged.
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7'], {'at': NOW, 'updated_at': t0})
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['8'], {'at': NOW + 600, 'updated_at': stamp(NOW + 10)})

        # At NOW + 1800: #7 is past 30m cooldown (1800 >= 1800), #8 is still cooling (1200 < 1800),
        # and new issue #9 triggers a batch -> #7 joins, #8 stays out.
        triage2, bits2, state = run(
            [], backlog={7: t0, 8: stamp(NOW + 10), 9: stamp(NOW + 1700)},
            state=state, order=ORDER, now=NOW + 1800,
        )
        self.assertEqual(len(triage2), 1, bits2)
        self.assertIn('triage_start=2', bits2)
        text2 = spec_text(triage2[0])
        self.assertIn('- #7', text2)
        self.assertIn('- #9', text2)
        self.assertNotIn('- #8', text2)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7']['at'], NOW + 1800)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['8']['at'], NOW + 600)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['9']['at'], NOW + 1800)

        # Even while #8 is cooling and NOT urgent, if #8 changes and #10 is new, #8 skips cooldown and joins #10.
        t_reply = stamp(NOW + 1850)
        triage3, bits3, _state = run(
            [], backlog={7: t0, 8: t_reply, 9: stamp(NOW + 1700), 10: stamp(NOW + 1860)},
            state=state, now=NOW + 1900,
            triage_activity=lambda _r, _n: {
                8: {'lastEditedAt': None, 'comments': [{'createdAt': t_reply, 'lastEditedAt': None, 'body': 'reply'}]},
            },
        )
        self.assertEqual(len(triage3), 1, bits3)
        text3 = spec_text(triage3[0])
        self.assertIn('- #8', text3)
        self.assertIn('- #10', text3)
        self.assertNotIn('- #7', text3)
        self.assertNotIn('- #9', text3)

    def test_issue_leaving_backlog_drops_its_attempt_entry(self):
        t0 = stamp(NOW - 5000)
        state = {'issue_scan_backlog_sweep_at': NOW}
        run([], backlog={7: t0, 8: t0}, state=state, order=ORDER)
        self.assertEqual(set(state['issue_scan_triage_attempts'][REPO]), {'7', '8'})
        # #7 leaves backlog; #8 stays unchanged -> #7 dropped.
        triage, bits, state = run([], backlog={8: t0}, state=state, order=ORDER, now=NOW + 60)
        self.assertEqual(triage, [])
        self.assertIn('triage_skip_unchanged', bits)
        self.assertEqual(set(state['issue_scan_triage_attempts'][REPO]), {'8'})
        # Backlog empties -> #8 dropped too.
        triage2, bits2, state = run([], backlog={}, state=state, order=ORDER, now=NOW + 120)
        self.assertEqual(triage2, [])
        self.assertIn('triage_skip_no_backlog', bits2)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO], {})

    def test_activity_read_failure_logs_leaves_out_and_keeps_baselines(self):
        t0 = stamp(NOW - 5000)
        t_bump = stamp(NOW + 30)
        state = {'issue_scan_backlog_sweep_at': NOW}
        run([], backlog={7: t0}, state=state, order=ORDER)
        # Full activity read failure with only #7 -> logs triage_activity_failed, starts nothing, keeps baseline.
        triage1, bits1, state = run(
            [], backlog={7: t_bump}, state=state, order=ORDER, now=NOW + 60,
            triage_activity=lambda _r, _n: None,
        )
        self.assertEqual(triage1, [])
        self.assertIn('triage_activity_failed', bits1)
        self.assertNotIn('triage_skip_unchanged', bits1)
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7'], {'at': NOW, 'updated_at': t0})

        # Partial failure while new issue #8 exists -> #8 starts alone, #7 left out with baseline kept.
        triage2, bits2, state = run(
            [], backlog={7: t_bump, 8: t_bump}, state=state, order=ORDER, now=NOW + 120,
            triage_activity=lambda _r, _n: {},
        )
        self.assertEqual(len(triage2), 1, bits2)
        self.assertIn('triage_activity_failed', bits2)
        self.assertIn('- #8', spec_text(triage2[0]))
        self.assertNotIn('- #7', spec_text(triage2[0]))
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['7'], {'at': NOW, 'updated_at': t0})
        self.assertEqual(state['issue_scan_triage_attempts'][REPO]['8'], {'at': NOW + 120, 'updated_at': t_bump})

    def test_failed_start_changes_no_entry(self):
        t0 = stamp(NOW - 5000)
        state = {'issue_scan_backlog_sweep_at': NOW}
        triage, bits, state = run([], backlog={7: t0}, state=state, order=ORDER, start_rc=1)
        self.assertEqual(len(triage), 1)
        self.assertIn('triage_fail', bits)
        self.assertNotIn(REPO, state.get('issue_scan_triage_at', {}))
        self.assertNotIn(REPO, state.get('issue_scan_triage_attempts', {}))

    def test_corrupt_or_missing_entry_counts_as_new_without_crashing(self):
        t0 = stamp(NOW - 5000)
        corrupt_states = [
            {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_attempts': 'not-a-dict'},
            {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_attempts': {REPO: ['bad']}},
            {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_attempts': {REPO: {'7': 'bad'}}},
            {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_attempts': {REPO: {'7': {'at': True, 'updated_at': t0}}}},
            {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_attempts': {REPO: {'7': {'at': NOW - 60, 'updated_at': 'not-a-date'}}}},
            {'issue_scan_backlog_sweep_at': NOW, 'issue_scan_triage_attempts': {REPO: {'7': {'at': NOW - 60}}}},
        ]
        for bad_state in corrupt_states:
            with self.subTest(bad_state=bad_state):
                triage, bits, out_state = run([], backlog={7: t0}, state=bad_state)
                self.assertEqual(len(triage), 1, bits)
                self.assertEqual(out_state['issue_scan_triage_attempts'][REPO]['7'], {'at': NOW, 'updated_at': t0})

    def test_fetch_returns_updated_at_by_number(self):
        class Out:
            stdout = '[{"number": 7, "updatedAt": "2026-01-01T00:00:00Z"}]'

        got = fw.fetch_triage_backlog('o/r', run=lambda *_a, **_k: Out())
        self.assertEqual(got, {7: '2026-01-01T00:00:00Z'})

    def test_fetch_triage_activity_graphql_parsing_and_errors(self):
        seen_cmds = []
        payload = {
            'data': {
                'repository': {
                    'i7': {
                        'lastEditedAt': '2026-01-01T01:00:00Z',
                        'comments': {'nodes': [{'createdAt': '2026-01-01T02:00:00Z', 'lastEditedAt': None, 'body': 'hi'}]},
                    },
                    'i9': None,
                },
            },
        }

        def fake_run(cmd, **_kwargs):
            seen_cmds.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, json.dumps(payload), '')

        got = fw.fetch_triage_activity('mingster/dotfiles', [9, 7], run=fake_run)
        self.assertEqual(len(seen_cmds), 1)
        self.assertIn('graphql', seen_cmds[0])
        self.assertIn(7, got)
        self.assertNotIn(9, got)
        self.assertEqual(got[7]['lastEditedAt'], '2026-01-01T01:00:00Z')
        self.assertEqual(len(got[7]['comments']), 1)

        # Subprocess error and malformed payload return None.
        def boom(*_a, **_k):
            raise subprocess.CalledProcessError(1, 'gh')

        self.assertIsNone(fw.fetch_triage_activity('mingster/dotfiles', [7], run=boom))
        self.assertIsNone(fw.fetch_triage_activity('bad-repo', [7], run=fake_run))
        self.assertIsNone(fw.fetch_triage_activity(
            'mingster/dotfiles', [7],
            run=lambda cmd, **_k: subprocess.CompletedProcess(cmd, 0, '{"errors":[{"message":"boom"}]}', ''),
        ))
        # Partial GraphQL field error (comments: null or path naming alias) omits that issue instead of treating it as unchanged.
        partial = {
            'data': {'repository': {'i7': {'lastEditedAt': None, 'comments': None}}},
            'errors': [{'path': ['repository', 'i7', 'comments'], 'message': 'field error'}],
        }
        self.assertEqual(
            fw.fetch_triage_activity(
                'mingster/dotfiles', [7],
                run=lambda cmd, **_k: subprocess.CompletedProcess(cmd, 0, json.dumps(partial), ''),
            ),
            {},
        )
        self.assertEqual(fw.fetch_triage_activity('mingster/dotfiles', [], run=boom), {})


if __name__ == '__main__':
    unittest.main()
