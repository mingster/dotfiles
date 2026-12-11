#!/usr/bin/env python3
"""Un-roled Verdict scans. A role= PASS is not the qa Verdict. A role= FAIL still counts."""
import importlib.util
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location('receipt_state', HERE.parent / 'receipt-state.py')
rs = importlib.util.module_from_spec(_spec)
assert _spec and _spec.loader
_spec.loader.exec_module(rs)

HEAD = 'a' * 40


def comment(body, at='2026-12-11T00:00:00Z'):
    return {'body': body, 'createdAt': at}


def verdict(status, role='', at='2026-12-11T00:00:00Z'):
    line = 'Verdict: %s head=%s verifier=ctx_v author=ctx_a agent=grok model=grok-4' % (status, HEAD)
    if role:
        line += ' role=%s' % role
    return comment(line, at)


class UnroledVerdict(unittest.TestCase):
    def test_role_pass_alone_is_not_a_qa_pass(self):
        comments = [verdict('PASS+NOTES', 'secops-finops')]
        self.assertIsNone(rs.newest_receipt_kind(comments, 'Verdict', HEAD))
        self.assertIsNone(rs.newest_comment_receipt(comments, 'Verdict', HEAD))

    def test_unroled_pass_counts(self):
        self.assertEqual('PASS', rs.newest_receipt_kind([verdict('PASS')], 'Verdict', HEAD))
        self.assertEqual('PASS', rs.newest_receipt_kind([verdict('PASS+NOTES')], 'Verdict', HEAD))

    def test_role_fail_still_surfaces_as_fail(self):
        comments = [verdict('FAIL', 'secops-finops')]
        self.assertEqual('FAIL', rs.newest_receipt_kind(comments, 'Verdict', HEAD))
        pr = {'headRefOid': HEAD, 'comments': comments, 'statusCheckRollup': []}
        self.assertTrue(rs.review_failed_at_head(pr))

    def test_a_later_role_pass_does_not_clear_an_unroled_fail(self):
        comments = [
            verdict('FAIL', at='2026-12-11T00:00:00Z'),
            verdict('PASS', 'secops-finops', at='2026-12-11T01:00:00Z'),
        ]
        self.assertEqual('FAIL', rs.newest_receipt_kind(comments, 'Verdict', HEAD))

    def test_a_later_role_fail_still_surfaces(self):
        comments = [
            verdict('PASS', at='2026-12-11T00:00:00Z'),
            verdict('FAIL', 'secops-finops', at='2026-12-11T01:00:00Z'),
        ]
        self.assertEqual('FAIL', rs.newest_receipt_kind(comments, 'Verdict', HEAD))

    def test_a_later_unroled_pass_is_the_qa_result(self):
        comments = [
            verdict('FAIL', 'secops-finops', at='2026-12-11T00:00:00Z'),
            verdict('PASS', at='2026-12-11T01:00:00Z'),
        ]
        self.assertEqual('PASS', rs.newest_receipt_kind(comments, 'Verdict', HEAD))

    def test_a_named_role_is_readable_when_asked(self):
        self.assertEqual(
            'PASS', rs.newest_receipt_kind([verdict('PASS', 'secops-finops')], 'Verdict', HEAD, role='secops-finops'))
        self.assertEqual(
            'FAIL', rs.newest_receipt_kind([verdict('FAIL', 'secops-finops')], 'Verdict', HEAD, role='secops-finops'))
        self.assertIsNone(rs.newest_receipt_kind([verdict('PASS')], 'Verdict', HEAD, role='secops-finops'))


if __name__ == '__main__':
    unittest.main()
