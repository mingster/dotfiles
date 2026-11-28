"""#2106: --branch <user>/issue-<N> requires Closes #N; other branches are not checked."""
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).parent.parent / 'check-pr-body.sh'
BODY = """%s

Builder: agent=claude model=sonnet

## Self-check
$ bash script/checks-local.sh
all checks passed
"""


def run(closes, branch):
    with tempfile.TemporaryDirectory() as tmp:
        f = Path(tmp) / 'body.md'
        f.write_text(BODY % closes)
        return subprocess.run(['bash', str(SCRIPT), '--branch', branch, str(f)],
                              cwd=tmp, capture_output=True, text=True)


class BranchClosesTests(unittest.TestCase):
    def test_match_passes(self):
        self.assertEqual(run('Closes #2106', 'mingster/issue-2106').returncode, 0)

    def test_qualified_match_passes(self):
        self.assertEqual(run('Closes mingster/dotfiles#2106', 'mingster/issue-2106').returncode, 0)

    def test_mismatch_fails_and_names_both(self):
        r = run('Closes #2104', 'mingster/issue-2106')
        self.assertEqual(r.returncode, 1)
        self.assertIn('#2106', r.stderr)
        self.assertIn('#2104', r.stderr)

    def test_no_closes_line_fails(self):
        r = run('Refs #2106', 'mingster/issue-2106')
        self.assertEqual(r.returncode, 1)
        self.assertIn('Closes #2106', r.stderr)

    def test_bundle_with_n_among_several_passes(self):
        self.assertEqual(run('Closes #2104\nCloses #2106\nCloses #2107', 'mingster/issue-2106').returncode, 0)

    def test_non_issue_branch_is_skipped(self):
        self.assertEqual(run('Closes #1', 'mingster/some-feature').returncode, 0)


if __name__ == '__main__':
    unittest.main()
