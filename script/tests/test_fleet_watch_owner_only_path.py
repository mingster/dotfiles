"""The intent acceptance check reads only what the PR branch changed, not what main changed since it branched (#3428)."""
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

SCRIPT = Path(__file__).resolve().parents[1] / 'fleet-watch.py'
spec = importlib.util.spec_from_file_location('fleet_watch_owner_only_path', SCRIPT)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

SHIPPED = 'docs/intent/2026-12-30-sample/intent.md'
PROPOSED = 'docs/intent/2026-12-31-other/intent.md'


def git(root, *args):
    return subprocess.run(['git', '-C', root, *args], check=True, capture_output=True, text=True).stdout.strip()


def write(root, path, text):
    target = Path(root) / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(text, encoding='utf-8')


class IntentDiffAgainstMergeBase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = tmp.name
        subprocess.run(['git', 'init', '-q', '-b', 'main', self.root], check=True)
        git(self.root, 'config', 'user.email', 't@example.invalid')
        git(self.root, 'config', 'user.name', 'Test')
        write(self.root, SHIPPED, 'Status: Accepted\n')
        write(self.root, PROPOSED, 'Status: Proposed\n')
        write(self.root, 'src/foo.ts', 'export const foo = 1\n')
        git(self.root, 'add', '-A')
        git(self.root, 'commit', '-q', '-m', 'init')
        git(self.root, 'branch', 'feat')
        write(self.root, SHIPPED, 'Status: Accepted · Shipped 2026-12-31\n')
        git(self.root, 'commit', '-qam', 'mark the intent shipped')
        self.base = git(self.root, 'rev-parse', 'HEAD')
        git(self.root, 'checkout', '-q', 'feat')

    def pr(self, path):
        return {
            'number': 12,
            'baseRefOid': self.base,
            'headRefOid': git(self.root, 'rev-parse', 'HEAD'),
            'files': [{'path': path}],
        }

    def test_intent_edit_on_main_does_not_flag_an_unrelated_branch(self):
        write(self.root, 'src/foo.ts', 'export const foo = 2\n')
        git(self.root, 'commit', '-qam', 'change foo')
        self.assertIsNone(fw.pr_owner_only_reason(self.pr('src/foo.ts'), repo_root=self.root))

    def test_branch_that_accepts_an_intent_without_a_trailer_is_still_refused(self):
        write(self.root, PROPOSED, 'Status: Accepted 2026-12-31\n')
        git(self.root, 'commit', '-qam', 'accept intent')
        reason = fw.pr_owner_only_reason(self.pr(PROPOSED), repo_root=self.root)
        self.assertIsNotNone(reason)
        self.assertIn('without an Owner-approved: trailer', reason)


if __name__ == '__main__':
    unittest.main()
