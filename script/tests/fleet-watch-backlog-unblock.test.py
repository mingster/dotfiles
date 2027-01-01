#!/usr/bin/env python3
"""#3478: 15-minute HIGH grill-owner-needed escalation and first-pass HIGH brief_lint comment deferral."""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parents[2]
FW_SPEC = importlib.util.spec_from_file_location('fleet_watch_3478_unblock', ROOT / 'script/fleet-watch.py')
fw = importlib.util.module_from_spec(FW_SPEC)
FW_SPEC.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_1216 import row as base_row  # noqa: E402
from test_fleet_watch_park import scan_config  # noqa: E402
import test_fleet_watch_triage as triage  # noqa: E402

NOW = triage.NOW
REPO = 'acme/app'


def make_ready(number, body=None):
    out = base_row(number, labels=('ready-for-agent',))
    out['body'] = body if body is not None else (
        'Grill approved: owner 2027-01-01\n\n'
        '## Acceptance\n- [ ] ok\n\n'
        '## Out of scope\n- none\n\n'
        '## Verify\n- bash script/checks-local.sh\n\n'
        '## Allowed files\n- `src/file_%d.py`\n' % number
    )
    return out


def make_open(number, labels, body=''):
    return {
        'number': number,
        'title': 'Issue #%d' % number,
        'body': body,
        'labels': [{'name': name} for name in labels],
    }


def run_scan(
    ready_rows,
    open_rows,
    state,
    *,
    now=NOW,
    floor=12,
    body_lint_result=('clean', []),
    start_lint_missing=(),
):
    cfg = scan_config('/work/app')
    cfg['work_order'] = {'ready_floor': floor}
    cfg['host_caps'] = {'local': 4}
    cfg['issue_scan'].update({'repos': [REPO], 'pr_repos': [REPO], 'repo_roots': {REPO: '/work/app'}})
    starts = []
    acts = []
    with patch.object(fw, 'rpc', side_effect=fake_rpc), \
            patch.object(fw, 'lint_issue_body', return_value=body_lint_result), \
            patch.object(fw, 'brief_lint_missing', return_value=list(start_lint_missing)):
        fw.begin_pass_counts()
        notices, bits = fw.issue_scan_pass(
            cfg, state, now, [],
            pr_fetch=lambda _r: [],
            list_issues=lambda _r: list(ready_rows),
            list_open=(lambda _r: None) if open_rows is None else (lambda _r: list(open_rows)),
            gate_check=lambda _c: True,
            admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
            start_worker=lambda cmd: (starts.append(cmd), 0)[1],
            act=lambda cmd: (acts.append(cmd), 0)[1],
            pick_fn=triage.pick,
            list_backlog=lambda _r: 0,
        )
    return notices, bits, starts, acts


class OwnerGrillHighEscalationTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_owner_grill_cooldown_is_15_minutes(self):
        self.assertEqual(fw.OWNER_GRILL_COOLDOWN_SECONDS, 15 * 60)

    def test_emits_high_urgent_notice_with_autopilot_reminder_and_15m_cooldown(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        ready_rows = [make_ready(n) for n in range(1, 5)]
        owner_rows = [
            make_open(101, ('owner', 'P1'), 'Need owner decision on billing.'),
            make_open(102, ('owner', 'P0'), 'Need owner decision on pricing.'),
        ]

        # Pass 1: under floor with open owner issues -> HIGH Urgent notice immediately.
        n1, b1, _s1, _a1 = run_scan(ready_rows, owner_rows, state, now=NOW)
        grill1 = [n for n in n1 if 'grill-owner-needed:' in str(n)]
        self.assertEqual(len(grill1), 1, n1)
        self.assertIsInstance(grill1[0], fw.Urgent)
        self.assertTrue(str(grill1[0]).startswith('HIGH grill-owner-needed:'), grill1[0])
        self.assertIn('#102, #101', str(grill1[0]))
        self.assertIn('ready_supply=4 < floor=12', str(grill1[0]))
        self.assertIn('ask the owner now', str(grill1[0]).lower())
        self.assertIn('5-minute autopilot default', str(grill1[0]).lower())
        self.assertIn('grill_owner_needed=acme/app:2', b1)

        # Urgent delivery bypasses DIGEST_SECONDS wait even when a digest was just sent 60s ago.
        sent = []
        deliver_state = {'notice_sent_at': {'run:run_1': NOW - 60}}
        deliver_cfg = {'runs': [{'id': 'run_1', 'terminal': 'term_coord'}]}
        fw.deliver_notices(deliver_cfg, deliver_state, grill1, rpc_call=lambda *a: sent.append(a), now=NOW)
        self.assertEqual(len(sent), 1, sent)
        self.assertIn('HIGH grill-owner-needed:', sent[0][sent[0].index('--body') + 1])

        # Pass 2: 10 minutes later (< 15m cooldown) with unchanged issue set -> deduped.
        n2, b2, _s2, _a2 = run_scan(ready_rows, owner_rows, state, now=NOW + 10 * 60)
        self.assertEqual([n for n in n2 if 'grill-owner-needed:' in str(n)], [], n2)
        self.assertNotIn('grill_owner_needed=acme/app:2', b2)

        # Pass 3: 15 minutes later (>= 15m cooldown) -> re-emits HIGH Urgent notice.
        n3, b3, _s3, _a3 = run_scan(ready_rows, owner_rows, state, now=NOW + 15 * 60)
        grill3 = [n for n in n3 if 'grill-owner-needed:' in str(n)]
        self.assertEqual(len(grill3), 1, n3)
        self.assertIsInstance(grill3[0], fw.Urgent)
        self.assertIn('grill_owner_needed=acme/app:2', b3)

    def test_silent_when_ready_supply_at_or_above_floor_or_zero_owner_issues(self):
        # Negative path (a): ready_supply >= floor with open owner issues stays silent.
        state_full = {'issue_scan_backlog_sweep_at': NOW}
        ready_full = [make_ready(n) for n in range(1, 13)]
        owner_rows = [make_open(201, ('owner', 'P0'), 'Need owner decision.')]
        n_full, b_full, _s, _a = run_scan(ready_full, owner_rows, state_full, now=NOW, floor=12)
        self.assertEqual([n for n in n_full if 'grill-owner-needed:' in str(n)], [], n_full)
        self.assertFalse(any(b.startswith('grill_owner_needed=') for b in b_full), b_full)

        # Negative path (b): ready_supply < floor with zero owner issues stays silent.
        state_none = {'issue_scan_backlog_sweep_at': NOW}
        ready_low = [make_ready(1), make_ready(2)]
        non_owner = [make_open(202, ('needs-triage', 'P1'), 'No owner label.')]
        n_none, b_none, _s, _a = run_scan(ready_low, non_owner, state_none, now=NOW, floor=12)
        self.assertEqual([n for n in n_none if 'grill-owner-needed:' in str(n)], [], n_none)
        self.assertFalse(any(b.startswith('grill_owner_needed=') for b in b_none), b_none)


class CommentBriefLintHighEscalationTests(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_emits_high_urgent_notice_on_first_pass_for_comment_brief_lint_deferral(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        issue = make_ready(77)

        # Pass 1: clean body, start brief missing fields from a newer Acceptance comment -> HIGH Urgent on pass 1.
        n1, b1, s1, _a1 = run_scan(
            [issue], [], state, now=NOW, floor=0,
            body_lint_result=('clean', []),
            start_lint_missing=['Allowed files', 'Grill approved'],
        )
        self.assertEqual(s1, [])
        self.assertIn('issue_deferred=77:brief_lint: start brief missing Allowed files and Grill approved', b1)
        high1 = [n for n in n1 if str(n).startswith('HIGH ') and '#77' in str(n)]
        self.assertEqual(len(high1), 1, n1)
        self.assertIsInstance(high1[0], fw.Urgent)
        self.assertIn('acme/app #77', str(high1[0]))
        self.assertIn('Allowed files and Grill approved', str(high1[0]))
        self.assertEqual(state['issue_scan_deferred'][REPO]['77']['passes'], 1)
        self.assertTrue(state['issue_scan_deferred'][REPO]['77']['notified'])

        # Urgent delivery sends immediately without waiting DIGEST_SECONDS.
        sent = []
        deliver_state = {'notice_sent_at': {'run:run_1': NOW - 30}}
        deliver_cfg = {'runs': [{'id': 'run_1', 'terminal': 'term_coord'}]}
        fw.deliver_notices(deliver_cfg, deliver_state, high1, rpc_call=lambda *a: sent.append(a), now=NOW)
        self.assertEqual(len(sent), 1, sent)
        self.assertIn('acme/app #77', sent[0][sent[0].index('--body') + 1])

        # Pass 2: unchanged missing fields -> does not duplicate HIGH notice.
        n2, _b2, s2, _a2 = run_scan(
            [issue], [], state, now=NOW + 300, floor=0,
            body_lint_result=('clean', []),
            start_lint_missing=['Allowed files', 'Grill approved'],
        )
        self.assertEqual(s2, [])
        self.assertEqual([n for n in n2 if str(n).startswith('HIGH ') and '#77' in str(n)], [], n2)
        self.assertEqual(state['issue_scan_deferred'][REPO]['77']['passes'], 2)

        # Pass 3: different missing field -> escalates HIGH again immediately with updated fields.
        n3, _b3, s3, _a3 = run_scan(
            [issue], [], state, now=NOW + 600, floor=0,
            body_lint_result=('clean', []),
            start_lint_missing=['Verify'],
        )
        self.assertEqual(s3, [])
        high3 = [n for n in n3 if str(n).startswith('HIGH ') and '#77' in str(n)]
        self.assertEqual(len(high3), 1, n3)
        self.assertIn('Verify', str(high3[0]))

    def test_failing_body_demotes_to_needs_triage_instead_of_comment_high_deferral(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        issue = make_ready(78, body='## Acceptance\n- [ ] incomplete\n')
        n1, b1, s1, _a1 = run_scan(
            [issue], [], state, now=NOW, floor=0,
            body_lint_result=('fail', ['Out of scope']),
            start_lint_missing=['Out of scope'],
        )
        self.assertEqual(s1, [])
        self.assertIn('issue_needs_triage=78', b1)
        self.assertEqual([n for n in n1 if str(n).startswith('HIGH ') and '#78' in str(n)], [], n1)


if __name__ == '__main__':
    unittest.main()
