"""#2525: a size:M pure backend PR in any repo ships on a Strong cross-family cold Review PASS with no qa verifier.

UI, money, auth, schema, protected and *.database.test.* paths, and a Review that is not Strong or not cross-family,
still need a qa-sdet Verdict. ship.sh and pr-review.sh call these same functions."""
import importlib.util
import os
import unittest
from pathlib import Path

FW_PATH = Path(os.environ.get('FLEET_WATCH_PATH') or Path(__file__).parent.parent / 'fleet-watch.py')
spec = importlib.util.spec_from_file_location('fleet_watch_2525', FW_PATH)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

APP = 'owner/app'
HEAD = 'a' * 40
BODY = 'Closes #7\nBuilder: agent=claude model=opus\n'
BACKEND = ['src/lib/parse.ts', 'src/lib/parse.test.ts']
# Shared with script/tests/ship.test.sh and pr-review.test.sh: each path alone keeps the qa verifier.
REFUSED_PATHS = [
    'src/app/page.ts', 'src/components/Button.ts', 'web/src/view.tsx', 'web/styles/site.css', 'ios/App/main.swift',
    'android/app/Main.java', 'src/locales/en.json', 'src/lib/payments/charge.ts', 'src/lib/auth/session.ts',
    'prisma/schema.prisma', 'prisma/migrations/1/migration.sql', '.claude/settings.json', '.agents/skills/x/run.sh',
    'script/ship.sh', 'script/lib/money-paths.sh', 'script/lib/protected-paths.sh', '.github/workflows/ci.yml',
    'src/lib/order.database.test.ts',
]


def issue(labels=('size:M',), body='## Task\nParse it.\n'):
    return list(labels), body


def pr(paths=BACKEND, body=BODY, review=None):
    comments = []
    if review:
        comments.append({'body': '%s head=%s model=%s' % (review[0], HEAD, review[1])})
    return {'number': 9, 'body': body, 'headRefOid': HEAD, 'files': [{'path': p} for p in paths],
            'comments': comments}


def lane(row, issues=None, labels=('size:M',)):
    issues = issues if issues is not None else {7: issue(labels)}
    return fw.small_lane_no_verifier(APP, row, labels_of=lambda _r, n: list(issues[n][0]) if n in issues else None,
                                     issue_of=lambda _r, n: issues.get(n))


class HappyPath(unittest.TestCase):
    def test_strong_cross_family_review_ships_with_no_verifier(self):
        for model in ('gemini-4-neon-high',):
            self.assertEqual(lane(pr(review=('Review: PASS', model))), 'size-m-backend', model)

    def test_claude_strong_reviewer_for_another_family_builder(self):
        body = 'Closes #7\nBuilder: agent=antigravity model=gemini-4-neon-high\n'
        for model in ('fable', 'opus', 'claude-opus-5-5'):
            self.assertEqual(lane(pr(body=body, review=('Review: PASS', model))), 'size-m-backend', model)

    def test_verifier_waits_for_the_cold_review(self):
        self.assertEqual(lane(pr()), 'size-m-backend')
        self.assertEqual(lane(pr(review=('Review: PASS', 'none'))), 'size-m-backend')

    def test_shared_helpers_agree(self):
        row = pr(review=('Review: PASS', 'gemini-4-neon-high'))
        self.assertTrue(fw.strong_cross_family_review('gemini-4-neon-high', row['body']))
        self.assertTrue(fw.size_m_backend_eligible([issue()], BACKEND))


class FailurePath(unittest.TestCase):
    def test_each_refused_path_keeps_the_verifier(self):
        for path in REFUSED_PATHS:
            self.assertFalse(fw.size_m_backend_path_ok(path), path)
            self.assertEqual(lane(pr(paths=BACKEND + [path], review=('Review: PASS', 'gemini-4-neon-high'))), '', path)

    def test_renamed_from_a_refused_path_keeps_the_verifier(self):
        row = pr(review=('Review: PASS', 'gemini-4-neon-high'))
        row['files'].append({'path': 'src/lib/charge.ts', 'previous_filename': 'src/lib/payments/charge.ts'})
        self.assertEqual(lane(row), '')

    def test_review_that_is_not_strong_keeps_the_verifier(self):
        for model in ('sonnet', 'grok-4.7', 'gpt-6-luna', 'gpt-5.6-luna', 'carried', 'gemini-4-neon'):
            self.assertEqual(lane(pr(review=('Review: PASS', model))), '', model)

    def test_same_family_strong_review_keeps_the_verifier(self):
        for model in ('fable', 'opus', 'claude-fable-5-2'):
            self.assertEqual(lane(pr(review=('Review: PASS', model))), '', model)

    def test_no_builder_line_keeps_the_verifier(self):
        self.assertEqual(lane(pr(body='Closes #7\n', review=('Review: PASS', 'gemini-4-neon-high'))), '')

    def test_issue_labels_and_lines_keep_the_verifier(self):
        row = pr(review=('Review: PASS', 'gemini-4-neon-high'))
        for labels in ((), ('size:M', 'design:review'), ('P2',)):
            self.assertEqual(lane(row, labels=labels), '', labels)
        sim = {7: issue(body='Simulator: yes\n')}
        self.assertEqual(lane(row, issues=sim), '')
        self.assertEqual(lane(row, issues={}), '')  # unreadable issue

    def test_no_closing_issue_or_large_file_list_keeps_the_verifier(self):
        self.assertEqual(lane(pr(body='Builder: agent=claude model=opus\n', review=('Review: PASS', 'gemini-4-neon-high'))), '')
        many = ['src/lib/f%d.ts' % i for i in range(100)]
        self.assertEqual(lane(pr(paths=many, review=('Review: PASS', 'gemini-4-neon-high'))), '')

    def test_size_s_and_dotfiles_lanes_unchanged(self):
        self.assertEqual(lane(pr(), labels=('size:S',)), 'size-s')
        self.assertEqual(fw.small_lane_no_verifier('owner/dotfiles', pr(paths=['script/x.sh']),
                                                   labels_of=lambda *_: ['size:M'], issue_of=lambda *_: None),
                         'size-m-dotfiles')


if __name__ == '__main__':
    unittest.main()
