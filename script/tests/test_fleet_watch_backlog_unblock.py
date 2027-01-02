#!/usr/bin/env python3
"""#3425, #3426: grill-owner-needed, unblock-ux-sales and idle-capacity-unblock notices when ready_supply < ready_floor."""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

ROOT = Path(__file__).resolve().parents[2]
FW_SPEC = importlib.util.spec_from_file_location('fleet_watch_3425', ROOT / 'script/fleet-watch.py')
fw = importlib.util.module_from_spec(FW_SPEC)
FW_SPEC.loader.exec_module(fw)

from test_fleet_watch_1204 import fake_rpc  # noqa: E402
from test_fleet_watch_1216 import row as base_row  # noqa: E402
from test_fleet_watch_park import scan_config  # noqa: E402
import test_fleet_watch_triage as triage  # noqa: E402

NOW = triage.NOW
REPO = 'acme/app'


def make_ready(number):
    out = base_row(number, labels=('ready-for-agent',))
    out['body'] = (
        '## Acceptance\n- [ ] ok\n\n## Allowed files\n- `src/file_%d.py`\n' % number
    )
    return out


def make_open(number, labels, body='', comments=None):
    out = {
        'number': number,
        'title': 'Issue #%d' % number,
        'body': body,
        'labels': [{'name': name} for name in labels],
    }
    if comments is not None:
        out['comments'] = [{'body': c} if isinstance(c, str) else c for c in comments]
    return out


def run_scan(ready_rows, open_rows, state, now=NOW, floor=12, fetch_comments=None):
    cfg = scan_config('/work/app')
    cfg['work_order'] = {'ready_floor': floor}
    cfg['host_caps'] = {'local': 4}
    cfg['issue_scan'].update({'repos': [REPO], 'pr_repos': [REPO], 'repo_roots': {REPO: '/work/app'}})
    kwargs = {}
    if fetch_comments is not None:
        kwargs['fetch_comments'] = fetch_comments
    with patch.object(fw, 'rpc', side_effect=fake_rpc), \
            patch.object(fw, 'brief_lint_missing', return_value=[]):
        fw.begin_pass_counts()
        return fw.issue_scan_pass(
            cfg, state, now, [],
            pr_fetch=lambda _r: [],
            list_issues=lambda _r: list(ready_rows),
            list_open=(lambda _r: None) if open_rows is None else (lambda _r: list(open_rows)),
            gate_check=lambda _c: True,
            admit_fn=lambda *_a: {'admitted': True, 'occupied': 0, 'cap': 4},
            start_worker=lambda _c: 0,
            act=lambda _c: 0,
            pick_fn=triage.pick,
            list_backlog=lambda _r: 0,
            **kwargs,
        )


def notices_with_prefix(notices, prefix):
    return [str(n) for n in notices if str(n).startswith(prefix)]


class OwnerGrillTrigger(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_emits_once_dedupes_unchanged_and_refires_on_new_issue_or_cooldown(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        ready_rows = [make_ready(n) for n in range(1, 5)]
        owner_101 = make_open(101, ('owner', 'P1'), 'Need owner decision on billing.')
        owner_102 = make_open(102, ('owner', 'P0'), 'Need owner decision on pricing.')

        # Pass 1: ready_supply=4 < floor=12 -> emits HIGH Urgent grill-owner-needed with P0 first.
        n1, b1 = run_scan(ready_rows, [owner_101, owner_102], state, now=NOW)
        grill1 = notices_with_prefix(n1, 'HIGH grill-owner-needed:')
        self.assertEqual(len(grill1), 1, n1)
        self.assertEqual(
            grill1[0],
            'HIGH grill-owner-needed: acme/app has 2 open owner issue(s) (#102, #101) '
            'while ready_supply=4 < floor=12; ask the owner now and apply the '
            '5-minute Autopilot default if unanswered',
        )
        self.assertIn('grill_owner_needed=acme/app:2', b1)
        self.assertEqual(state['owner_grill_reminded'][REPO]['issues'], [101, 102])

        # Pass 2: 10 min later (< 15m cooldown), same owner issue set -> deduped.
        n2, b2 = run_scan(ready_rows, [owner_101, owner_102], state, now=NOW + 600)
        self.assertEqual(notices_with_prefix(n2, 'HIGH grill-owner-needed:'), [], n2)
        self.assertNotIn('grill_owner_needed=acme/app:2', b2)

        # Pass 3: 12 min later, a new owner issue #103 appears -> re-triggers immediately.
        owner_103 = make_open(103, ('owner', 'P2'), 'Need owner scope decision.')
        n3, b3 = run_scan(ready_rows, [owner_101, owner_102, owner_103], state, now=NOW + 720)
        grill3 = notices_with_prefix(n3, 'HIGH grill-owner-needed:')
        self.assertEqual(len(grill3), 1, n3)
        self.assertIn('3 open owner issue(s) (#102, #101, #103)', grill3[0])
        self.assertEqual(state['owner_grill_reminded'][REPO]['issues'], [101, 102, 103])

        # Pass 4: 15 minutes after Pass 3 with unchanged set -> cooldown expired, re-triggers.
        n4, _b4 = run_scan(
            ready_rows, [owner_101, owner_102, owner_103], state,
            now=NOW + 720 + fw.OWNER_GRILL_COOLDOWN_SECONDS,
        )
        self.assertEqual(len(notices_with_prefix(n4, 'HIGH grill-owner-needed:')), 1, n4)

        # Pass 5: owner issues cleared -> reminder state cleaned up.
        n5, _b5 = run_scan(ready_rows, [], state, now=NOW + 720 + fw.OWNER_GRILL_COOLDOWN_SECONDS + 300)
        self.assertEqual(notices_with_prefix(n5, 'HIGH grill-owner-needed:'), [], n5)
        self.assertNotIn(REPO, state.get('owner_grill_reminded') or {})

    def test_waiting_on_outside_party_owner_issues_excluded_and_silent_when_only_waits(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        ready_rows = [make_ready(1), make_ready(2)]
        outside_1 = make_open(111, ('owner', 'P0'), 'Waiting on: Apple App Review since 2026-12-01')
        outside_2 = make_open(112, ('owner', 'P1'), '## Notes\n- **Waiting on:** vendor@example.com\n')
        answerable = make_open(113, ('owner', 'P1'), 'Pick pricing tier.\n```\nWaiting on: example inside fence\n```')

        # Only outside-wait owner issues -> completely silent.
        n1, b1 = run_scan(ready_rows, [outside_1, outside_2], state, now=NOW)
        self.assertEqual(notices_with_prefix(n1, 'HIGH grill-owner-needed:'), [], n1)
        self.assertFalse(any(b.startswith('grill_owner_needed=') for b in b1), b1)
        self.assertNotIn('owner_grill_reminded', state)

        # Mix of outside-wait and answerable owner issue (even with fenced Waiting on:) -> alerts only the answerable one.
        n2, b2 = run_scan(ready_rows, [outside_1, outside_2, answerable], state, now=NOW + 300)
        grill2 = notices_with_prefix(n2, 'HIGH grill-owner-needed:')
        self.assertEqual(len(grill2), 1, n2)
        self.assertIn('1 open owner issue(s) (#113)', grill2[0])
        self.assertNotIn('#111', grill2[0])
        self.assertNotIn('#112', grill2[0])
        self.assertIn('grill_owner_needed=acme/app:1', b2)

        # Answerable issue resolved, only outside waits remain -> silent and clears reminder state.
        n3, _b3 = run_scan(ready_rows, [outside_1, outside_2], state, now=NOW + 600)
        self.assertEqual(notices_with_prefix(n3, 'HIGH grill-owner-needed:'), [], n3)
        self.assertNotIn(REPO, state.get('owner_grill_reminded') or {})

    def test_waiting_on_bold_before_colon_counts_and_empty_value_does_not(self):
        for body in (
            '**Waiting on**: Acme',
            '- **Waiting on**: Acme',
            '**Waiting on:** Acme',
            '- **Waiting on:** Acme',
        ):
            with self.subTest(waiting=body):
                self.assertTrue(fw._issue_waiting_on_outside(make_open(120, ('owner', 'P1'), body)))

        for body in (
            'Waiting on:',
            'Waiting on:   ',
            '**Waiting on:**',
            '**Waiting on**:',
            '- **Waiting on**:   ',
        ):
            with self.subTest(not_waiting=body):
                self.assertFalse(fw._issue_waiting_on_outside(make_open(121, ('owner', 'P1'), body)))

        state = {'issue_scan_backlog_sweep_at': NOW}
        ready_rows = [make_ready(1)]
        outside = make_open(122, ('owner', 'P1'), '- **Waiting on**: Acme')
        empty_wait = make_open(123, ('owner', 'P1'), '**Waiting on**:   ')
        notices, _bits = run_scan(ready_rows, [outside, empty_wait], state, now=NOW)
        grill = notices_with_prefix(notices, 'HIGH grill-owner-needed:')
        self.assertEqual(len(grill), 1, notices)
        self.assertIn('#123', grill[0])
        self.assertNotIn('#122', grill[0])


class UxSalesUnblockTrigger(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_emits_for_pending_ux_sales_and_role_ux_without_pass_and_dedupes(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        ready_rows = [make_ready(n) for n in range(1, 4)]
        open_rows = [
            # Waiting on ux-uat via role:ux without UI-MOCKUP: PASS
            make_open(201, ('needs-triage', 'role:ux', 'P1'), '## Problem\nRedesign modal layout.'),
            # Waiting on bot:sales-agent via comment
            make_open(
                202, ('needs-triage', 'P0'),
                '## Problem\nUpdate onboarding copy.',
                comments=['brief-lint: wording/locale brief must be reviewed by bot:sales-agent by default'],
            ),
            # Waiting on ux-uat via pending body header
            make_open(203, ('needs-triage', 'P2'), 'UX reviewed: pending\nSales reviewed: exempt (no copy change)'),
            # Waiting on bot:sales-agent via self-stamped Sales reviewed header
            make_open(204, ('needs-triage', 'P2'), 'UX reviewed: exempt (copy only)\nSales reviewed: owner 2026-12-30'),
            # Negative: already passed both UX and Sales reviews (mentions ux-uat and bot:sales-agent in satisfied lines)
            make_open(
                205, ('needs-triage', 'P1'),
                'UX reviewed: Yes (ux-uat 2026-12-30)\nSales reviewed: Yes (bot:sales-agent 2026-12-30)',
            ),
            # Negative: role:ux with UI-MOCKUP: PASS in comments
            make_open(206, ('needs-triage', 'role:ux', 'P1'), '## Problem\nNew card.', comments=['UI-MOCKUP: PASS']),
            # Negative: plain backend needs-triage issue (and mentions ux-uat only in code fence)
            make_open(207, ('needs-triage', 'P2'), '## Problem\nRefactor DB index.\n```\nux-uat pending\n```'),
            # Negative: ready-for-agent with role:ux is NOT needs-triage
            make_open(208, ('ready-for-agent', 'role:ux', 'P1'), '## Problem\nAlready ready.'),
        ]

        # Pass 1: flags #202 (P0), #201 (P1), #203 (P2), #204 (P2), and ignores #205-#208.
        n1, b1 = run_scan(ready_rows, open_rows, state, now=NOW)
        ux1 = notices_with_prefix(n1, 'unblock-ux-sales:')
        self.assertEqual(len(ux1), 1, n1)
        self.assertEqual(
            ux1[0],
            'unblock-ux-sales: acme/app has 4 needs-triage issue(s) waiting on ux-uat/bot:sales-agent '
            '(#202, #201, #203, #204); dispatch specialist review batch now',
        )
        self.assertIn('unblock_ux_sales=acme/app:4', b1)
        self.assertEqual(state['ux_sales_unblock_reminded'][REPO]['issues'], [201, 202, 203, 204])

        # Pass 2: unchanged set within cooldown -> deduped.
        n2, _b2 = run_scan(ready_rows, open_rows, state, now=NOW + 1800)
        self.assertEqual(notices_with_prefix(n2, 'unblock-ux-sales:'), [], n2)

        # Pass 3: new UX-gated issue appears -> re-triggers immediately.
        open_rows_more = list(open_rows) + [
            make_open(209, ('needs-triage', 'P1'), '## Notes\nWaiting on ux-uat mockup sign-off.'),
        ]
        n3, _b3 = run_scan(ready_rows, open_rows_more, state, now=NOW + 3600)
        ux3 = notices_with_prefix(n3, 'unblock-ux-sales:')
        self.assertEqual(len(ux3), 1, n3)
        self.assertIn('#209', ux3[0])

        # Pass 4: cooldown expires -> re-triggers.
        n4, _b4 = run_scan(
            ready_rows, open_rows_more, state,
            now=NOW + 3600 + fw.UX_SALES_UNBLOCK_COOLDOWN_SECONDS,
        )
        self.assertEqual(len(notices_with_prefix(n4, 'unblock-ux-sales:')), 1, n4)

    def test_fetches_comments_when_missing_and_respects_latest_revise_and_pass(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        ready_rows = [make_ready(1)]
        open_rows = [
            # Comment fetched via callback says waiting on bot:sales-agent -> flagged
            make_open(301, ('needs-triage', 'P1'), '## Problem\nUpdate banner text.'),
            # Comment 1 passed, comment 2 revised -> flagged
            make_open(302, ('needs-triage', 'role:ux', 'P1'), '## Problem\nSettings drawer.'),
            # Comment fetched via callback has UI-MOCKUP: PASS -> NOT flagged
            make_open(303, ('needs-triage', 'role:ux', 'P1'), '## Problem\nProfile card.'),
            # Already exempt in body -> should NOT even need comment fetch
            make_open(
                304, ('needs-triage', 'P2'),
                'UX reviewed: exempt (script only)\nSales reviewed: exempt (internal workflow)',
            ),
        ]
        fetched_for = []

        def fake_fetch_comments(repo, number):
            fetched_for.append((repo, number))
            if number == 301:
                return [{'body': 'architect-pm: waiting on bot:sales-agent wording review before promoting'}]
            if number == 302:
                return [{'body': 'UI-MOCKUP: PASS'}, {'body': 'UI-MOCKUP: REVISE'}]
            if number == 303:
                return [{'body': '- `UI-MOCKUP: PASS` (ux-uat)'}]
            return []

        n1, _b1 = run_scan(ready_rows, open_rows, state, now=NOW, fetch_comments=fake_fetch_comments)
        ux1 = notices_with_prefix(n1, 'unblock-ux-sales:')
        self.assertEqual(len(ux1), 1, n1)
        self.assertIn('#301, #302', ux1[0])
        self.assertNotIn('#303', ux1[0])
        self.assertNotIn('#304', ux1[0])
        self.assertNotIn((REPO, 304), fetched_for)

    def test_unread_comments_from_failed_fetch_or_limit_are_left_out_of_unblock_notice(self):
        ready_rows = [make_ready(1)]

        # 1) Failed comment read (fetch_comments returns None) leaves role:ux issue out of unblock-ux-sales.
        state_fail = {'issue_scan_backlog_sweep_at': NOW}
        open_fail = [
            make_open(310, ('needs-triage', 'role:ux', 'P1'), '## Problem\nModal whose UI-MOCKUP: PASS is in comments.'),
            make_open(311, ('needs-triage', 'role:ux', 'P1'), '## Problem\nDrawer really waiting on mockup.'),
        ]

        def flaky_fetch(_repo, number):
            if number == 310:
                return None
            return []

        n_fail, _b_fail = run_scan(ready_rows, open_fail, state_fail, now=NOW, fetch_comments=flaky_fetch)
        ux_fail = notices_with_prefix(n_fail, 'unblock-ux-sales:')
        self.assertEqual(len(ux_fail), 1, n_fail)
        self.assertIn('#311', ux_fail[0])
        self.assertNotIn('#310', ux_fail[0])

        # Only unreadable row -> no unblock-ux-sales notice emitted at all.
        state_only_fail = {'issue_scan_backlog_sweep_at': NOW}
        n_only, _b_only = run_scan(
            ready_rows, [open_fail[0]], state_only_fail, now=NOW, fetch_comments=lambda _r, _n: None,
        )
        self.assertEqual(notices_with_prefix(n_only, 'unblock-ux-sales:'), [], n_only)

        # 2) Rows past UX_SALES_COMMENT_FETCH_LIMIT have unread comments and are left out of unblock-ux-sales.
        limit = fw.UX_SALES_COMMENT_FETCH_LIMIT
        state_cap = {'issue_scan_backlog_sweep_at': NOW}
        open_many = [
            make_open(400 + i, ('needs-triage', 'P1'), '## Problem\nPlain triage #%d.' % i)
            for i in range(limit)
        ] + [
            make_open(500, ('needs-triage', 'role:ux', 'P2'), '## Problem\nCard past fetch limit with PASS in comments.'),
        ]
        fetched = []

        def capped_fetch(_repo, number):
            fetched.append(number)
            return [{'body': 'UI-MOCKUP: PASS'}] if number == 500 else []

        n_cap, _b_cap = run_scan(ready_rows, open_many, state_cap, now=NOW, fetch_comments=capped_fetch)
        self.assertEqual(len(fetched), limit)
        self.assertNotIn(500, fetched)
        self.assertEqual(notices_with_prefix(n_cap, 'unblock-ux-sales:'), [], n_cap)

    def test_sales_reviewed_trailing_note_passes_and_pending_inside_parens_fails(self):
        self.assertTrue(fw._sales_reviewed_value_ok('Yes (bot:sales-agent 2026-12-30), tw ok'))
        for bad in (
            'Yes (bot:sales-agent pending)',
            'Yes (bot:sales-agent TBD)',
            'Yes (sales-marketing todo)',
            'Yes (bot:sales-agent needed)',
        ):
            with self.subTest(bad=bad):
                self.assertFalse(fw._sales_reviewed_value_ok(bad))

        ok_issue = make_open(
            510, ('needs-triage', 'P1'),
            'UX reviewed: exempt (copy only)\nSales reviewed: Yes (bot:sales-agent 2026-12-30), tw ok',
        )
        pending_issue = make_open(
            511, ('needs-triage', 'P1'),
            'UX reviewed: exempt (copy only)\nSales reviewed: Yes (bot:sales-agent pending)',
        )
        self.assertFalse(fw.issue_waiting_on_ux_or_sales(ok_issue))
        self.assertTrue(fw.issue_waiting_on_ux_or_sales(pending_issue))


class NegativePaths(unittest.TestCase):
    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()

    def test_ready_supply_at_or_above_floor_emits_neither_notice(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        ready_rows = [make_ready(n) for n in range(1, 13)]
        open_rows = [
            make_open(401, ('owner', 'P0'), 'Need owner call.'),
            make_open(402, ('needs-triage', 'role:ux', 'P1'), 'UX reviewed: pending'),
        ]
        notices, bits = run_scan(ready_rows, open_rows, state, now=NOW, floor=12)
        self.assertEqual([n for n in notices if 'grill-owner-needed:' in str(n)], [], notices)
        self.assertEqual(notices_with_prefix(notices, 'unblock-ux-sales:'), [], notices)
        self.assertNotIn('owner_grill_reminded', state)
        self.assertNotIn('ux_sales_unblock_reminded', state)
        self.assertFalse(any(b.startswith(('grill_owner_needed=', 'unblock_ux_sales=')) for b in bits), bits)

    def test_zero_matching_issues_under_floor_emits_neither_notice(self):
        state = {'issue_scan_backlog_sweep_at': NOW}
        ready_rows = [make_ready(1), make_ready(2)]
        open_rows = [
            make_open(501, ('needs-triage', 'P2'), 'UX reviewed: exempt (pure logic)\nSales reviewed: exempt (internal)'),
            make_open(502, ('blocked', 'P1'), 'Blocked by: #999'),
        ]
        notices, _bits = run_scan(ready_rows, open_rows, state, now=NOW, floor=12)
        self.assertEqual([n for n in notices if 'grill-owner-needed:' in str(n)], [], notices)
        self.assertEqual(notices_with_prefix(notices, 'unblock-ux-sales:'), [], notices)

    def test_finished_review_notes_and_qa_table_rows_emit_no_unblock_notice(self):
        finished = [
            'Backlog review 2026-10-21 (architect-pm, sales-marketing, Elon ruling). KEEP.',
            'Elon 2026-10-23, blocked backlog grill (architect-pm and sales-marketing, two rounds).',
            'Owner decision (A): wait for 6 weeks of #301 data; then sales-marketing reports.',
            '| E 3 second glance | HOLD | Design review by ux-uat is separate. iPad not walked |',
            '| T1 Status honesty | PASS | Unpaid on both screens; ux-uat review pending from manifest.tsv |',
            'This is no longer waiting on ux-uat.',
            'It does not need bot:sales-agent wording.',
            'This needs no ux-uat review.',
            'No ux-uat review needed.',
            'A bot:sales-agent review is not required.',
        ]
        open_rows = [
            make_open(700 + i, ('needs-triage', 'P2'), '## Problem\nSlow query.', comments=[line])
            for i, line in enumerate(finished)
        ]
        state = {'issue_scan_backlog_sweep_at': NOW}
        notices, _bits = run_scan([make_ready(1)], open_rows, state, now=NOW)
        self.assertEqual(notices_with_prefix(notices, 'unblock-ux-sales:'), [], notices)
        self.assertNotIn('ux_sales_unblock_reminded', state)

    def test_explicit_pending_review_lines_are_still_flagged(self):
        for line in (
            'Backlog review 2026-10-21 (architect-pm). Needs a sales-marketing review.',
            'It is a new screen element, so it needs a mockup and UI-MOCKUP: PASS from ux-uat.',
            'The court words need bot:sales-agent wording for tw, en and jp.',
            'Final strings wait for bot:sales-agent approval on this ticket.',
            'Blocked on UX review.',
            'Not yet reviewed by ux-uat.',
            'ux-uat sign-off is still pending.',
            'Sales review required before build.',
            'UI-MOCKUP: REVISE',
        ):
            with self.subTest(line=line):
                row = make_open(801, ('needs-triage', 'P2'), '## Problem\nNew card.', comments=[line])
                self.assertTrue(fw.issue_waiting_on_ux_or_sales(row))

    def test_floor_disabled_or_unreadable_open_list_emits_neither_notice(self):
        owner_row = make_open(601, ('owner', 'P0'), 'Need owner.')
        ux_row = make_open(602, ('needs-triage', 'role:ux', 'P1'), 'Pending mockup.')
        n_off, _ = run_scan([make_ready(1)], [owner_row, ux_row], {'issue_scan_backlog_sweep_at': NOW}, floor=0)
        self.assertEqual([n for n in n_off if 'grill-owner-needed:' in str(n)], [])
        self.assertEqual(notices_with_prefix(n_off, 'unblock-ux-sales:'), [])

        n_none, _ = run_scan([make_ready(1)], None, {'issue_scan_backlog_sweep_at': NOW}, floor=12)
        self.assertEqual([n for n in n_none if 'grill-owner-needed:' in str(n)], [])
        self.assertEqual(notices_with_prefix(n_none, 'unblock-ux-sales:'), [])


class IdleCapacityUnblock(unittest.TestCase):
    CAPS = {'local': 4, 'host-b': 3}

    def setUp(self):
        fleet_watch_test_env.guard_gh_writes(self)
        fw.end_pass_clock()
        self.state = {}

    def idle(self, free, ready=0, now=NOW, workers=(), floor=12, readable=True, prs_readable=True):
        """The idle-capacity-unblock lines of one issue scan pass with `free` seats left on a 7 seat fleet."""
        self.state['issue_scan_backlog_sweep_at'] = now  # no refill start, so seats change only by `free`
        cfg = scan_config('/work/app')
        cfg['work_order'] = {'ready_floor': floor, 'max_starts_per_pass': 1}
        cfg['host_caps'] = self.CAPS
        cfg['issue_scan'].update({'repos': [REPO], 'pr_repos': [REPO], 'repo_roots': {REPO: '/work/app'}})
        busy = sum(self.CAPS.values()) - free
        occupied = {'local': min(busy, 4), 'host-b': max(busy - 4, 0)}
        rows = [make_ready(n) for n in range(1, ready + 1)]

        def admit(host, *_a):
            return {'admitted': occupied[host] < self.CAPS[host], 'occupied': occupied[host]}

        with patch.object(fw, 'rpc', side_effect=fake_rpc), \
                patch.object(fw, 'admit', side_effect=admit), \
                patch.object(fw, 'brief_lint_missing', return_value=[]):
            fw.begin_pass_counts()
            notices, _bits = fw.issue_scan_pass(
                cfg, self.state, now, list(workers),
                pr_fetch=lambda _r: [] if prs_readable else None,
                list_issues=lambda _r: rows if readable else None,
                list_open=lambda _r: [],
                gate_check=lambda _c: True,
                start_worker=lambda _c: 1,  # a refused start takes no seat
                act=lambda _c: 0,
                repo_id_lookup=lambda _h, _r: 'repo-id',
                pick_fn=triage.pick,
                list_backlog=lambda _r: 0,
            )
        return notices_with_prefix(notices, 'idle-capacity-unblock:')

    def test_names_the_free_seats_and_tells_the_coordinator_to_dispatch_now(self):
        self.assertEqual(self.idle(free=5, ready=2), [
            'idle-capacity-unblock: 5 free slots (at pass start: local 2, host-b 3; started since: 0) while '
            'ready_supply=2 < floor=12; dispatch parallel specialist reviews (ux-uat/bot:sales-agent), triage and '
            'Area Gate work this wake, do not wait for any active release candidate'])

    def test_live_deploy_and_regression_workers_do_not_hold_it_back(self):
        for title in ('deploy-staging|release-manager', 'dev/regression|qa-sdet', 'ux-ui-walk|muggle'):
            with self.subTest(title=title):
                self.state = {}
                live = triage.TriageWorker.live(None, 1, title=title)
                self.assertEqual(len(self.idle(free=4, workers=live)), 1)

    def test_three_free_seats_are_quiet_and_four_are_not(self):
        self.assertEqual(self.idle(free=3), [])
        self.assertEqual(len(self.idle(free=4)), 1)

    def test_supply_at_the_floor_or_a_floor_of_zero_is_quiet(self):
        self.assertEqual(self.idle(free=7, ready=12), [])
        self.assertEqual(self.idle(free=7, floor=0), [])
        self.assertEqual(len(self.idle(free=7, ready=11)), 1)

    def test_repeats_only_after_the_cooldown_even_when_the_counts_move(self):
        self.assertEqual(len(self.idle(free=5)), 1)
        self.assertEqual(self.idle(free=5, now=NOW + 300), [])
        self.assertEqual(self.idle(free=6, ready=2, now=NOW + 600), [])
        self.assertEqual(self.idle(free=5, now=NOW + fw.IDLE_CAPACITY_COOLDOWN_SECONDS - 1), [])
        self.assertEqual(len(self.idle(free=5, now=NOW + fw.IDLE_CAPACITY_COOLDOWN_SECONDS)), 1)

    def test_fires_again_at_once_after_the_seats_filled(self):
        self.assertEqual(len(self.idle(free=5)), 1)
        self.assertEqual(self.idle(free=2, now=NOW + 300), [])
        self.assertEqual(len(self.idle(free=5, now=NOW + 600)), 1)

    def test_an_unreadable_queue_is_quiet_and_keeps_the_cooldown(self):
        self.assertEqual(self.idle(free=5, readable=False), [])
        self.assertEqual(self.idle(free=5, prs_readable=False), [])
        self.assertEqual(len(self.idle(free=5)), 1)
        self.assertEqual(self.idle(free=5, readable=False, now=NOW + 300), [])
        self.assertEqual(self.idle(free=5, prs_readable=False, now=NOW + 600), [])
        self.assertEqual(self.idle(free=5, now=NOW + 900), [])


if __name__ == '__main__':
    unittest.main()
