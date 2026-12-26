"""#1216: the label migration script. Dry run changes nothing; --apply runs the planned edits."""
import importlib.util
import io
import json
import unittest
from contextlib import redirect_stdout
from pathlib import Path

spec = importlib.util.spec_from_file_location('mig', Path(__file__).parent.parent / 'issue-labels-migrate.py')
mig = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mig)

ISSUES = [
    {'number': 1, 'labels': [{'name': 'ready-for-agent'}, {'name': 'P2'}, {'name': 'enhancement'}]},
    {'number': 2, 'labels': [{'name': 'bug'}, {'name': 'P2'}, {'name': 'ready-for-agent'}]},
    {'number': 3, 'labels': [{'name': 'P1'}, {'name': 'P2'}, {'name': 'after-go-live'}, {'name': 'phase-2'}]},
    {'number': 4, 'labels': []},
    {'number': 5, 'labels': [{'name': 'needs-triage'}, {'name': 'P3'}]},
    {'number': 6, 'labels': [{'name': 'ready-for-agent'}, {'name': 'ready-for-human'}]},
]


class Plan(unittest.TestCase):
    def test_rows(self):
        rows = {n: (a, r) for n, a, r in mig.plan(ISSUES)}
        self.assertEqual(rows[1], ([], ['enhancement']))
        self.assertEqual(rows[2], (['P0'], ['P2', 'bug']))
        self.assertEqual(rows[3], (['deferred'], ['P2', 'after-go-live', 'phase-2']))
        self.assertEqual(rows[4], (['needs-triage'], []))
        self.assertNotIn(5, rows)
        self.assertEqual(rows[6], (['owner'], ['ready-for-agent', 'ready-for-human']))

    def test_bug_replaces_every_other_p_label(self):
        self.assertEqual(mig.new_labels_for({'bug', 'P1', 'P3'}) & set(mig.PRIORITY), {'P0'})


class Fake:
    def __init__(self, existing_labels=None):
        self.calls = []
        self.existing_labels = existing_labels if existing_labels is not None else [{'name': 'P0'}, {'name': 'bug'}]

    def __call__(self, command, **_kw):
        self.calls.append(command[1:])

        class Proc:
            returncode = 0
            stderr = ''
            stdout = ''
        proc = Proc()
        if command[1:3] == ['label', 'list']:
            proc.stdout = json.dumps(self.existing_labels)
        elif command[1:3] == ['issue', 'list']:
            proc.stdout = json.dumps(ISSUES)
        return proc


def run_main(argv, existing_labels=None):
    fake, out = Fake(existing_labels=existing_labels), io.StringIO()
    with redirect_stdout(out):
        code = mig.main(argv, run=fake)
    return code, out.getvalue(), fake.calls


class Main(unittest.TestCase):
    def test_print_labels_includes_status_ideas(self):
        code, out, calls = run_main(['--print-labels'])
        self.assertEqual(code, 0)
        self.assertEqual(calls, [])
        self.assertIn(
            'status:ideas|BFD4F2|Ideas and deferred concepts waiting for real demand',
            out.splitlines(),
        )

    def test_print_labels_includes_role_muggle_and_role_ux(self):
        _code, out, _calls = run_main(['--print-labels'])
        self.assertIn('role:muggle|1d76db|Routes to code-blind muggle (coordinator scratch-folder dispatch)', out.splitlines())
        self.assertIn('role:ux|1d76db|Routes to ux-uat', out.splitlines())
        self.assertEqual(len(mig.NEW_LABELS), 22)

    def test_dry_run_only_reads_and_prints_counts(self):
        code, out, calls = run_main(['o/r'])
        self.assertEqual(code, 0)
        self.assertTrue(all(c[1] == 'list' for c in calls))
        self.assertIn('dry run: 6 open issues, 25 labels to create, 5 issues to relabel', out)
        self.assertNotIn('#', out)

    def test_apply_creates_labels_and_edits_issues(self):
        code, out, calls = run_main(['o/r', '--apply'])
        self.assertEqual(code, 0)
        created = [c for c in calls if c[:2] == ['label', 'create']]
        self.assertEqual(len(created), 25)
        self.assertIn(
            [
                'label', 'create', 'status:ideas', '--repo', 'o/r',
                '--description', 'Ideas and deferred concepts waiting for real demand',
                '--color', 'BFD4F2',
            ],
            created,
        )
        self.assertEqual(sum(1 for c in calls if c[:2] == ['issue', 'edit']), 5)
        self.assertFalse(any(c[:2] == ['label', 'delete'] for c in calls))
        self.assertIn('done: 25 created, 5 relabeled, 0 deleted', out)

    def test_delete_old_removes_retired_labels_that_exist(self):
        _c, out, calls = run_main(['o/r', '--apply', '--delete-old'])
        self.assertEqual([c[2] for c in calls if c[:2] == ['label', 'delete']], ['bug'])

    def test_delete_old_never_deletes_status_ideas(self):
        self.assertNotIn('status:ideas', mig.RETIRED)
        code, _out, calls = run_main(
            ['o/r', '--apply', '--delete-old'],
            existing_labels=[{'name': 'P0'}, {'name': 'bug'}, {'name': 'status:ideas'}],
        )
        self.assertEqual(code, 0)
        deleted = [c[2] for c in calls if c[:2] == ['label', 'delete']]
        created = [c[2] for c in calls if c[:2] == ['label', 'create']]
        self.assertEqual(deleted, ['bug'])
        self.assertNotIn('status:ideas', deleted)
        self.assertNotIn('status:ideas', created)

    def test_delete_old_needs_apply(self):
        with self.assertRaises(SystemExit):
            run_main(['o/r', '--delete-old'])


if __name__ == '__main__':
    unittest.main()
