"""#2345: only a UI PR verifier needs a browser_hosts host; fleet-watch marks the others `Browser: no`."""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).parent.parent / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


fw = load('fleet_watch_2345', 'fleet-watch.py')
wp = load('worker_placement_2345', 'worker-placement.py')

from test_fleet_watch_1730 import BIG_CODE, PICK, REPO, UI_CODE, pr, scan_config  # noqa: E402

CONFIG = {'browser_hosts': ['shots'], 'host_caps': {'plain': 4, 'shots': 4}}


def started_spec(pr_row, issue='plain backend work', comments=()):
    """The brief of the verifier one babysit pass starts for this PR."""
    specs = []

    def start(command):
        specs.append(Path(command[command.index('--spec') + 1]))
        return fw.BabysitStartResult(0)

    found = None if issue is None else {'body': issue, 'comments': [{'body': c} for c in comments]}
    with tempfile.TemporaryDirectory() as root, patch.object(fw, 'fetch_lint_issue', return_value=found):
        fw.babysit_pass(scan_config(root), {}, [], pr_fetch=lambda _r: [pr_row], start_worker=start,
                        pick=PICK, owner_check=lambda _pr, **_kw: None)
    assert len(specs) == 1, specs
    return specs[0]


def stamped(spec):
    """The brief copy worker-startup.sh hands to placement: its real `Worker role:` stamp from the title."""
    lib = Path(__file__).parent.parent / 'lib' / 'worker-role.sh'
    done = subprocess.run(['bash', '-c', '. "$1"; stamp_worker_role "$2" "#1|qa-sdet"', 'stamp', str(lib), str(spec)],
                          capture_output=True, text=True, check=True)
    return Path(done.stdout.strip())


def allows(spec, host, stamp=True):
    spec = stamped(spec) if stamp else spec
    return wp.check_host(CONFIG, host, spec).get('reason', '').find('browser_hosts') < 0


class VerifierHost(unittest.TestCase):
    def closing(self, files):
        row = pr(1, files)
        row['body'] += '\nCloses #9'
        return row

    def test_a_ui_pr_verifier_is_kept_off_a_host_with_no_browser(self):
        for path in ('web/Button.tsx', 'a.jsx', 'styles/x.css', 'web/src/components/a.ts', 'web/src/app/page.ts',
                     'resources/a.blade.php', 'x.scss', 'a.vue', 'site/pages/a.ts'):
            spec = started_spec(pr(1, [{'path': path, 'additions': 300, 'deletions': 1}]))
            self.assertFalse(allows(spec, 'plain'), path)
            self.assertTrue(allows(spec, 'shots'), path)
        self.assertFalse(allows(started_spec(pr(1, UI_CODE, review=True)), 'plain'))

    def test_a_script_pr_verifier_may_use_a_host_with_no_browser(self):
        self.assertTrue(allows(started_spec(self.closing(BIG_CODE)), 'plain'))

    def test_a_phone_check_in_the_closing_issue_needs_a_browser(self):
        for text in ('## Verify\ncheck at 390x844', '## Acceptance\n- [ ] Phone check'):
            self.assertFalse(allows(started_spec(self.closing(BIG_CODE), issue=text), 'plain'), text)

    def test_a_phone_check_in_an_issue_comment_needs_a_browser(self):
        spec = started_spec(self.closing(BIG_CODE), comments=('## Acceptance\n- [ ] check at 390x844',))
        self.assertFalse(allows(spec, 'plain'))

    def test_any_closing_keyword_form_is_read_for_a_phone_check(self):
        row = pr(1, BIG_CODE)
        row['body'] += '\nClose: #9'
        self.assertFalse(allows(started_spec(row, issue='phone check'), 'plain'))

    def test_every_closing_reference_form_is_read_for_a_phone_check(self):
        for ref, where in (('Closes #9', (REPO, 9)), ('closes other/app#9', ('other/app', 9)),
                           ('Resolves https://github.com/other/app/issues/9', ('other/app', 9)),
                           ('FIXES: #9', (REPO, 9))):
            row = pr(1, BIG_CODE)
            row['body'] += '\n' + ref
            asked = []
            with patch.object(fw, 'fetch_lint_issue',
                              side_effect=lambda r, n: asked.append((r, n)) or {'body': 'check at 390x844'}):
                self.assertTrue(fw.pr_needs_browser(REPO, row), ref)
            self.assertEqual(asked, [where], ref)
            self.assertFalse(allows(started_spec(row, issue='## Verify\nphone check at 390x844'), 'plain'), ref)

    def test_a_reference_that_does_not_close_is_not_read(self):
        row = pr(1, BIG_CODE)
        row['body'] += '\nRefs #9 and see other/app#10'
        with patch.object(fw, 'fetch_lint_issue', side_effect=AssertionError('read')):
            self.assertFalse(fw.pr_needs_browser(REPO, row))

    def test_quoted_findings_below_the_header_block_never_count(self):
        row = pr(1, UI_CODE + [{'path': 'a.py', 'additions': 300, 'deletions': 1}])
        row['comments'].append({'body': 'Verdict: FAIL head=%s verifier=ctx_v author=ctx_a\nBrowser: no' % ('e' * 40)})
        self.assertFalse(allows(started_spec(row), 'plain'))

    def test_an_unreadable_issue_or_unknown_files_need_a_browser(self):
        self.assertFalse(allows(started_spec(self.closing(BIG_CODE), issue=None), 'plain'))
        self.assertFalse(allows(started_spec(pr(1, [])), 'plain'))

    def test_a_standing_verifier_brief_keeps_the_browser_rule(self):
        spec = fw.build_babysit_spec(REPO, pr(1, BIG_CODE), 'verifier', None, '/tmp', standing=True)
        self.assertFalse(allows(Path(spec), 'plain'))

    def test_browser_no_counts_only_for_a_verifier_and_only_above_the_sections(self):
        with tempfile.TemporaryDirectory() as tmp:
            spec = Path(tmp) / 'spec.md'
            spec.write_text('Worker role: release-manager\nRefs o/r#1\nBrowser: no\n')
            self.assertFalse(allows(spec, 'plain', stamp=False))
            spec.write_text('Worker role: qa-sdet\nRefs o/r#1\n\n## Notes\nBrowser: no\n')
            self.assertFalse(allows(spec, 'plain', stamp=False))


if __name__ == '__main__':
    unittest.main()
