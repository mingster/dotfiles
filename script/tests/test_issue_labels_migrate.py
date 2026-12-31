"""#1216, #3390: board label migration script tests."""
import importlib.util
import io
import json
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

spec = importlib.util.spec_from_file_location('mig', Path(__file__).parent.parent / 'issue-labels-migrate.py')
mig = importlib.util.module_from_spec(spec)
sys.modules['mig'] = mig
spec.loader.exec_module(mig)


def _issue(number, *labels):
    return {'number': number, 'labels': [{'name': name} for name in labels]}


class FakeGh:
    """Stateful fake gh runner covering label list/create/delete, issue list/edit, and pr list."""

    def __init__(
        self,
        *,
        existing_labels=None,
        issues=None,
        prs=None,
        fail_on=None,
        bad_json_on=None,
        fail_issue_edit_numbers=None,
        fail_issue_edit_calls=None,
    ):
        self.calls = []
        self.existing_labels = (
            [{'name': n} if isinstance(n, str) else dict(n) for n in existing_labels]
            if existing_labels is not None
            else [{'name': 'P0'}, {'name': 'bug'}]
        )
        self.issues = [
            {'number': row['number'], 'labels': [dict(lbl) for lbl in row.get('labels') or []]}
            for row in (issues if issues is not None else [])
        ]
        self.prs = [
            {'number': row['number'], 'labels': [dict(lbl) for lbl in row.get('labels') or []]}
            for row in (prs if prs is not None else [])
        ]
        self.fail_on = dict(fail_on or {})
        self.bad_json_on = dict(bad_json_on or {})
        self.fail_issue_edit_numbers = set(fail_issue_edit_numbers or ())
        self.fail_issue_edit_calls = set(fail_issue_edit_calls or ())
        self._counts = {}
        self._issue_edit_counts = {}

    def labels_for_issue(self, number):
        for row in self.issues:
            if row['number'] == number:
                return {lbl['name'] for lbl in row['labels']}
        raise KeyError(number)

    def __call__(self, command, **_kw):
        args = list(command[1:])
        self.calls.append(args)
        key = tuple(args[:2])
        self._counts[key] = self._counts.get(key, 0) + 1
        call_num = self._counts[key]

        class Proc:
            returncode = 0
            stderr = ''
            stdout = ''

        proc = Proc()

        if key in self.fail_on:
            when = self.fail_on[key]
            if when is True or when == call_num:
                proc.returncode = 1
                proc.stderr = 'simulated %s failure' % ' '.join(key)
                return proc

        if key in self.bad_json_on:
            when = self.bad_json_on[key]
            if when is True or when == call_num:
                proc.stdout = '{not-valid-json'
                return proc

        if key == ('label', 'list'):
            proc.stdout = json.dumps(self.existing_labels)
        elif key == ('label', 'create'):
            name = args[2]
            if not any(entry['name'] == name for entry in self.existing_labels):
                self.existing_labels.append({'name': name})
        elif key == ('label', 'delete'):
            name = args[2]
            self.existing_labels = [e for e in self.existing_labels if e['name'] != name]
        elif key == ('issue', 'list'):
            proc.stdout = json.dumps(self.issues)
        elif key == ('pr', 'list'):
            proc.stdout = json.dumps(self.prs)
        elif key == ('issue', 'edit'):
            num = int(args[2])
            edit_idx = self._issue_edit_counts.get(num, 0) + 1
            self._issue_edit_counts[num] = edit_idx
            if num in self.fail_issue_edit_numbers or (num, edit_idx) in self.fail_issue_edit_calls:
                proc.returncode = 1
                proc.stderr = 'simulated edit failure on #%d (call %d)' % (num, edit_idx)
                return proc
            add = []
            remove = []
            i = 3
            while i < len(args):
                if args[i] == '--add-label' and i + 1 < len(args):
                    add.extend(x for x in args[i + 1].split(',') if x)
                    i += 2
                elif args[i] == '--remove-label' and i + 1 < len(args):
                    remove.extend(x for x in args[i + 1].split(',') if x)
                    i += 2
                else:
                    i += 1
            for row in self.issues:
                if row['number'] == num:
                    names = {lbl['name'] for lbl in row['labels']}
                    names.update(add)
                    names.difference_update(remove)
                    row['labels'] = [{'name': n} for n in sorted(names)]
                    break
        return proc


def run_main(argv, fake=None, **fake_kwargs):
    if fake is None:
        fake = FakeGh(**fake_kwargs)
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        code = mig.main(argv, run=fake)
    return code, out.getvalue(), err.getvalue(), fake


class LabelCatalog(unittest.TestCase):
    def test_print_labels_drops_four_retired_and_keeps_active(self):
        code, out, err, fake = run_main(['--print-labels'])
        self.assertEqual(code, 0)
        self.assertEqual(err, '')
        self.assertEqual(fake.calls, [])
        lines = out.splitlines()
        names = [line.split('|', 1)[0] for line in lines]

        self.assertEqual(len(mig.NEW_LABELS), 20)
        self.assertEqual(len(mig.STATUS_LABELS), 2)
        self.assertEqual(len(mig.ALL_LABELS), 22)
        self.assertEqual(len(names), 22)

        for kept in ('status:進行中', 'status:ideas', 'needs-redesign', 'role:muggle', 'role:ux'):
            self.assertIn(kept, names)
        for retired in ('needs-elon', 'deferred', 'status:接下來', 'status:等你決定', 'role:dev'):
            self.assertNotIn(retired, names)
            self.assertIn(retired, mig.RETIRED)

        self.assertIn(
            'status:ideas|BFD4F2|Ideas and deferred concepts waiting for real demand',
            lines,
        )
        self.assertIn(
            'role:muggle|1d76db|Routes to code-blind muggle (coordinator scratch-folder dispatch)',
            lines,
        )
        self.assertTrue(set(mig.ALL_LABELS).isdisjoint(mig.RETIRED))
        for kept in ('status:進行中', 'status:ideas', 'needs-redesign'):
            self.assertNotIn(kept, mig.RETIRED)


class Step3AndStep4Rules(unittest.TestCase):
    def test_step3_every_row(self):
        issues = [
            _issue(101, 'tracking', 'status:進行中', 'P2'),
            _issue(102, 'tracking', 'blocked', 'P2'),
            _issue(103, 'tracking', 'deferred', 'P2'),
            _issue(104, 'tracking', 'after-go-live', 'P2'),
            _issue(105, 'status:接下來', 'status:進行中', 'P2'),
            _issue(106, 'status:接下來', 'P2'),
            _issue(107, 'status:等你決定', 'P2'),
            _issue(108, 'blocked', 'owner', 'status:等你決定', 'P2'),
            _issue(109, 'blocked', 'ready-for-human', 'P2'),
            _issue(110, 'needs-elon', 'P2'),
            _issue(111, 'needs-redesign', 'P2'),
            _issue(112, 'status:進行中'),
            _issue(113, 'status:進行中', 'P1'),
            _issue(114, 'needs-triage', 'role:dev', 'P2'),
            _issue(115),
            _issue(116, 'status:進行中', 'owner', 'P2'),
            _issue(117, 'tracking', 'owner', 'status:進行中', 'P2'),
        ]
        fake = FakeGh(existing_labels=list(mig.ALL_LABELS), issues=issues)
        code, out, err, fake = run_main(['o/r', '--apply'], fake=fake)
        self.assertEqual(code, 0, err)
        self.assertEqual(err, '')

        # Step 3 results
        self.assertEqual(fake.labels_for_issue(101), {'tracking', 'P2'})
        self.assertEqual(fake.labels_for_issue(102), {'tracking', 'P2'})
        self.assertEqual(fake.labels_for_issue(103), {'tracking', 'P2'})
        self.assertEqual(fake.labels_for_issue(104), {'tracking', 'P2'})
        self.assertEqual(fake.labels_for_issue(105), {'status:進行中', 'P2'})
        self.assertEqual(fake.labels_for_issue(106), {'needs-triage', 'P2'})
        self.assertEqual(fake.labels_for_issue(107), {'owner', 'P2'})
        self.assertEqual(fake.labels_for_issue(108), {'owner', 'P2'})
        self.assertEqual(fake.labels_for_issue(109), {'owner', 'P2'})
        self.assertEqual(fake.labels_for_issue(110), {'needs-triage', 'P2'})
        self.assertEqual(fake.labels_for_issue(111), {'needs-triage', 'P2'})
        # Acceptance: an issue with only status:進行中 is not changed.
        self.assertEqual(fake.labels_for_issue(112), {'status:進行中'})
        self.assertEqual(fake.labels_for_issue(113), {'status:進行中', 'P1'})
        edited_nums = [int(c[2]) for c in fake.calls if c[:2] == ['issue', 'edit']]
        self.assertNotIn(112, edited_nums)
        self.assertNotIn(113, edited_nums)
        # Step 2: role:dev dropped
        self.assertEqual(fake.labels_for_issue(114), {'needs-triage', 'P2'})
        # Unlabeled issue gets needs-triage
        self.assertEqual(fake.labels_for_issue(115), {'needs-triage'})
        # Without live-worker proof, owner beats status:進行中 (and tracking + status:進行中) so holds are never dropped
        self.assertEqual(fake.labels_for_issue(116), {'owner', 'P2'})
        self.assertEqual(fake.labels_for_issue(117), {'owner', 'P2'})
        # Temporary 2-step marker label is cleaned up after a successful run
        self.assertNotIn('migrate:pending-owner', {e['name'] for e in fake.existing_labels})

        # Step 5: tracking replacing blocked is printed so blocker line moves to a child
        self.assertIn('#102: tracking replaces blocked', out)
        self.assertNotIn('#101: tracking replaces blocked', out)

        # Every migrated open issue now passes issue_state.check_issues (exactly one state).
        check_res = mig.issue_state.check_issues('o/r', list_issues_fn=lambda _r: fake.issues)
        self.assertEqual(check_res.exit_code, 0, check_res.problems)

    def test_step4_ambiguous_issues_are_printed_and_unchanged(self):
        issues = [
            _issue(201, 'deferred', 'P2'),
            _issue(202, 'after-go-live', 'P1', 'P2'),
            _issue(203, 'phase-2'),
            _issue(204, 'backlog', 'P3'),
            _issue(205, 'needs-triage', 'ready-for-human', 'P2'),
            _issue(206, 'ready-for-human', 'P2'),
            _issue(207, 'needs-info', 'P2'),
            _issue(208, 'needs-info', 'needs-triage', 'P2'),
            _issue(209, 'bug', 'ready-for-agent'),
            _issue(210, 'hotfix', 'needs-triage'),
            _issue(211, 'incident'),
            _issue(215, 'deferred', 'ready-for-agent', 'P2'),
            # Non-ambiguous bug/hotfix/incident with P label: keep P, drop old label
            _issue(212, 'bug', 'P2', 'ready-for-agent'),
            _issue(213, 'hotfix', 'P1', 'P3', 'needs-triage'),
            _issue(214, 'incident', 'P0', 'blocked'),
        ]
        before = {row['number']: {l['name'] for l in row['labels']} for row in issues}
        fake = FakeGh(existing_labels=list(mig.ALL_LABELS), issues=issues)
        code, out, err, fake = run_main(['o/r', '--apply'], fake=fake)
        self.assertEqual(code, 0, err)
        self.assertEqual(err, '')

        # Issues 201..211 and 215 are printed with their issue numbers and choices, and untouched
        edited_nums = {int(c[2]) for c in fake.calls if c[:2] == ['issue', 'edit']}
        for num in list(range(201, 212)) + [215]:
            self.assertIn('#%d:' % num, out)
            self.assertNotIn(num, edited_nums)
            self.assertEqual(fake.labels_for_issue(num), before[num])
        self.assertIn('#215: deferred with ready-for-agent:', out)

        # Specific choice text present
        self.assertIn('blocked with a date, or closed with status:ideas', out)
        self.assertIn('owner if a question is posted, else needs-triage', out)
        self.assertIn('owner, or needs-triage if the PM can find out', out)
        self.assertIn('PM picks P0/P1/P2/P3', out)

        # Issues 212..214 keep their P label (NOT forced to P0) and drop bug/hotfix/incident
        self.assertEqual(fake.labels_for_issue(212), {'P2', 'ready-for-agent'})
        self.assertEqual(fake.labels_for_issue(213), {'P1', 'needs-triage'})
        self.assertEqual(fake.labels_for_issue(214), {'P0', 'blocked'})


class IssueStateRoutingAndIdempotence(unittest.TestCase):
    def test_all_state_writes_go_through_issue_state_move_issue(self):
        issues = [
            _issue(301, 'status:等你決定', 'P2'),
            _issue(302, 'status:接下來', 'P2'),
            _issue(303, 'tracking', 'status:進行中', 'P2'),
            _issue(304, 'blocked', 'ready-for-human', 'P2'),
            _issue(305, 'needs-elon', 'P2'),
            _issue(306, 'needs-redesign', 'P2'),
            _issue(307, 'ready-for-agent', 'P2', 'enhancement'),
        ]
        fake = FakeGh(existing_labels=list(mig.ALL_LABELS), issues=issues)

        move_calls = []
        edit_calls_from_move = []
        real_move = mig.issue_state.move_issue

        def spy_move(*args, **kwargs):
            before_count = sum(1 for c in fake.calls if c[:2] == ['issue', 'edit'])
            move_calls.append((args[1], args[2], args[3]))  # (issue, to_state, actor)
            res = real_move(*args, **kwargs)
            after_count = sum(1 for c in fake.calls if c[:2] == ['issue', 'edit'])
            edit_calls_from_move.extend(
                [c for c in fake.calls if c[:2] == ['issue', 'edit']][before_count:after_count]
            )
            return res

        with mock.patch.object(mig.issue_state, 'move_issue', side_effect=spy_move):
            code, _out, err, fake = run_main(['o/r', '--apply'], fake=fake)

        self.assertEqual(code, 0, err)
        all_edit_calls = [c for c in fake.calls if c[:2] == ['issue', 'edit']]
        self.assertGreater(len(all_edit_calls), 0)
        # Every single gh issue edit came strictly from issue_state.move_issue
        self.assertEqual(all_edit_calls, edit_calls_from_move)

        # status:等你決定 alone (#301) takes two moves: cron -> needs-triage, then pm -> owner
        moves_301 = [(to_s, actor) for (num, to_s, actor) in move_calls if num == 301]
        self.assertEqual(moves_301, [('needs-triage', 'cron'), ('owner', 'pm')])

        # Never uses owner actor to bypass the transition table
        self.assertTrue(all(actor in ('cron', 'pm') for (_n, _to, actor) in move_calls))

    def test_second_apply_run_changes_no_issue(self):
        issues = [
            _issue(401, 'tracking', 'status:進行中', 'P2'),
            _issue(402, 'tracking', 'blocked', 'P2'),
            _issue(403, 'tracking', 'deferred', 'P2'),
            _issue(404, 'status:接下來', 'status:進行中', 'P2'),
            _issue(405, 'status:接下來', 'P2'),
            _issue(406, 'status:等你決定', 'P2'),
            _issue(407, 'blocked', 'ready-for-human', 'P2'),
            _issue(408, 'needs-elon', 'P2'),
            _issue(409, 'needs-redesign', 'P2'),
            _issue(410, 'status:進行中'),
            _issue(411, 'deferred', 'P2'),
            _issue(412, 'needs-triage', 'ready-for-human', 'P2'),
            _issue(413, 'needs-info', 'P2'),
            _issue(414, 'bug', 'ready-for-agent'),
            _issue(415, 'bug', 'P2', 'ready-for-agent'),
        ]
        fake = FakeGh(existing_labels=['P0', 'bug'], issues=issues)
        code1, _out1, err1, fake = run_main(['o/r', '--apply'], fake=fake)
        self.assertEqual(code1, 0, err1)
        self.assertGreater(sum(1 for c in fake.calls if c[:2] == ['issue', 'edit']), 0)

        # Second --apply run on the resulting state changes nothing
        fake.calls.clear()
        code2, out2, err2, fake = run_main(['o/r', '--apply'], fake=fake)
        self.assertEqual(code2, 0, err2)
        self.assertEqual(err2, '')
        self.assertEqual([c for c in fake.calls if c[:2] == ['issue', 'edit']], [])
        self.assertEqual([c for c in fake.calls if c[:2] == ['label', 'create']], [])
        self.assertIn('0 labels to create, 0 issues to relabel, 4 manual', out2)
        self.assertIn('done: 0 created, 0 relabeled, 0 deleted', out2)

    def test_dry_run_only_reads_and_prints_summary(self):
        issues = [
            _issue(501, 'ready-for-agent', 'P2', 'enhancement'),
            _issue(502, 'status:進行中'),
            _issue(503, 'deferred', 'P2'),
            _issue(504, 'tracking', 'blocked', 'P2'),
        ]
        code, out, err, fake = run_main(
            ['o/r'],
            existing_labels=['P0', 'bug'],
            issues=issues,
        )
        self.assertEqual(code, 0, err)
        self.assertTrue(all(c[1] == 'list' for c in fake.calls))
        self.assertIn('dry run: 4 open issues, 21 labels to create, 2 issues to relabel, 1 manual', out)
        self.assertIn('#503:', out)
        self.assertIn('#504: tracking replaces blocked', out)


class DeleteOldAndFailurePaths(unittest.TestCase):
    def test_delete_old_removes_unused_retired_and_never_deletes_status_ideas_or_needs_redesign(self):
        issues = [_issue(601, 'ready-for-agent', 'P2', 'bug', 'role:dev')]
        existing = list(mig.ALL_LABELS) + ['bug', 'role:dev', 'needs-elon', 'deferred', 'status:接下來', 'status:等你決定']
        fake = FakeGh(existing_labels=existing, issues=issues, prs=[])
        code, out, err, fake = run_main(['o/r', '--apply', '--delete-old'], fake=fake)
        self.assertEqual(code, 0, err)
        self.assertEqual(err, '')
        deleted = {c[2] for c in fake.calls if c[:2] == ['label', 'delete']}
        self.assertEqual(deleted, {'bug', 'role:dev', 'needs-elon', 'deferred', 'status:接下來', 'status:等你決定'})
        self.assertNotIn('status:ideas', deleted)
        self.assertNotIn('status:進行中', deleted)
        self.assertNotIn('needs-redesign', deleted)
        self.assertIn('done: 0 created, 1 relabeled, 6 deleted', out)

    def test_refused_move_prints_issue_exits_1_and_deletes_nothing(self):
        issues = [_issue(701, 'status:接下來', 'P2')]
        existing = list(mig.ALL_LABELS) + ['status:接下來', 'role:dev']
        fake = FakeGh(existing_labels=existing, issues=issues, prs=[])

        refused_result = mig.issue_state.MoveResult(
            exit_code=1,
            repo='o/r',
            issue=701,
            to_state='needs-triage',
            actor='cron',
            reason=mig.MIGRATE_REASON,
            refused=True,
            message='actor cron may not move test refusal',
        )
        with mock.patch.object(mig.issue_state, 'move_issue', return_value=refused_result):
            code, _out, err, fake = run_main(['o/r', '--apply', '--delete-old'], fake=fake)

        self.assertEqual(code, 1)
        self.assertIn('#701', err)
        self.assertIn('refused', err)
        self.assertEqual([c for c in fake.calls if c[:2] == ['label', 'delete']], [])

    def test_failed_gh_issue_edit_prints_issue_exits_1_and_deletes_nothing(self):
        issues = [_issue(702, 'status:接下來', 'P2')]
        existing = list(mig.ALL_LABELS) + ['status:接下來', 'role:dev']
        fake = FakeGh(
            existing_labels=existing,
            issues=issues,
            prs=[],
            fail_issue_edit_numbers={702},
        )
        code, _out, err, fake = run_main(['o/r', '--apply', '--delete-old'], fake=fake)
        self.assertEqual(code, 1)
        self.assertIn('#702', err)
        self.assertEqual([c for c in fake.calls if c[:2] == ['label', 'delete']], [])

    def test_two_step_move_second_edit_fails_then_rerun_recovers(self):
        issues = [_issue(703, 'status:等你決定', 'P2')]
        existing = list(mig.ALL_LABELS) + ['status:等你決定', 'role:dev']
        # Step 1 (cron -> needs-triage + migrate:pending-owner) succeeds; step 2 (pm -> owner) fails.
        fake = FakeGh(
            existing_labels=existing,
            issues=issues,
            prs=[],
            fail_issue_edit_calls={(703, 2)},
        )
        code1, _out1, err1, fake = run_main(['o/r', '--apply', '--delete-old'], fake=fake)
        self.assertEqual(code1, 1)
        self.assertIn('#703', err1)
        self.assertIn('migrate:pending-owner', err1)
        self.assertIn('rerun --apply', err1)
        # No label deleted on failure, and marker stays on #703 so owner-wait status is not lost.
        self.assertEqual([c for c in fake.calls if c[:2] == ['label', 'delete']], [])
        self.assertEqual(fake.labels_for_issue(703), {'needs-triage', 'migrate:pending-owner', 'P2'})

        # Rerun recovers #703 -> owner, cleans up the marker, and deletes unused retired labels.
        fake.calls.clear()
        code2, out2, err2, fake = run_main(['o/r', '--apply', '--delete-old'], fake=fake)
        self.assertEqual(code2, 0, err2)
        self.assertEqual(err2, '')
        self.assertEqual(fake.labels_for_issue(703), {'owner', 'P2'})
        deleted = {c[2] for c in fake.calls if c[:2] == ['label', 'delete']}
        self.assertEqual(deleted, {'migrate:pending-owner', 'status:等你決定', 'role:dev'})
        self.assertIn('done: 0 created, 1 relabeled, 2 deleted', out2)

        # Third run is a complete no-op.
        fake.calls.clear()
        code3, _out3, err3, fake = run_main(['o/r', '--apply'], fake=fake)
        self.assertEqual(code3, 0, err3)
        self.assertEqual([c for c in fake.calls if c[:2] in (['issue', 'edit'], ['label', 'create'], ['label', 'delete'])], [])

    def test_delete_old_keeps_label_still_on_open_issue_and_exits_1(self):
        # Issue #801 has deferred alone (Step 4 -> unchanged), so deferred stays on open issue #801.
        issues = [_issue(801, 'deferred', 'P2')]
        existing = list(mig.ALL_LABELS) + ['deferred', 'role:dev']
        fake = FakeGh(existing_labels=existing, issues=issues, prs=[])
        code, _out, err, fake = run_main(['o/r', '--apply', '--delete-old'], fake=fake)
        self.assertEqual(code, 1)
        deleted = [c[2] for c in fake.calls if c[:2] == ['label', 'delete']]
        self.assertEqual(deleted, ['role:dev'])
        self.assertNotIn('deferred', deleted)
        self.assertIn('deferred', err)
        self.assertIn('#801', err)

    def test_delete_old_keeps_label_still_on_open_pr_and_exits_1(self):
        # PR #901 still carries needs-elon; fleet-watch skips PRs with needs-elon, so it must stay.
        issues = [_issue(900, 'needs-triage', 'P2')]
        prs = [_issue(901, 'needs-elon')]
        existing = list(mig.ALL_LABELS) + ['needs-elon', 'role:dev']
        fake = FakeGh(existing_labels=existing, issues=issues, prs=prs)
        code, _out, err, fake = run_main(['o/r', '--apply', '--delete-old'], fake=fake)
        self.assertEqual(code, 1)
        deleted = [c[2] for c in fake.calls if c[:2] == ['label', 'delete']]
        self.assertEqual(deleted, ['role:dev'])
        self.assertNotIn('needs-elon', deleted)
        self.assertIn('needs-elon', err)
        self.assertIn('#901', err)

    def test_unreadable_pr_list_deletes_nothing_and_exits_1(self):
        issues = [_issue(910, 'needs-triage', 'P2')]
        existing = list(mig.ALL_LABELS) + ['role:dev', 'needs-elon']
        for mode in ('fail', 'bad_json'):
            kwargs = {'fail_on': {('pr', 'list'): True}} if mode == 'fail' else {'bad_json_on': {('pr', 'list'): True}}
            fake = FakeGh(existing_labels=existing, issues=issues, **kwargs)
            code, _out, err, fake = run_main(['o/r', '--apply', '--delete-old'], fake=fake)
            self.assertEqual(code, 1, mode)
            self.assertTrue(err, mode)
            self.assertEqual([c for c in fake.calls if c[:2] == ['label', 'delete']], [], mode)

    def test_unreadable_issue_list_deletes_nothing_and_exits_1(self):
        existing = list(mig.ALL_LABELS) + ['role:dev']
        # Initial issue list fails
        fake1 = FakeGh(existing_labels=existing, fail_on={('issue', 'list'): 1})
        code1, _out1, err1, fake1 = run_main(['o/r', '--apply', '--delete-old'], fake=fake1)
        self.assertEqual(code1, 1)
        self.assertTrue(err1)
        self.assertEqual([c for c in fake1.calls if c[:2] == ['label', 'delete']], [])

        # Post-apply live issue re-read before --delete-old fails
        fake2 = FakeGh(
            existing_labels=existing,
            issues=[_issue(920, 'needs-triage', 'P2')],
            fail_on={('issue', 'list'): 2},
        )
        code2, _out2, err2, fake2 = run_main(['o/r', '--apply', '--delete-old'], fake=fake2)
        self.assertEqual(code2, 1)
        self.assertTrue(err2)
        self.assertEqual([c for c in fake2.calls if c[:2] == ['label', 'delete']], [])

    def test_delete_old_needs_apply(self):
        with self.assertRaises(SystemExit):
            run_main(['o/r', '--delete-old'])


if __name__ == '__main__':
    unittest.main()
