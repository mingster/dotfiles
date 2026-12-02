"""A brief built from an issue keeps the issue's `Heavy: yes` line (#2292)."""
import importlib.util
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_heavy_line', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

BRIEF = '## Agent Brief\n\n## Acceptance\n- done\n'


class HeavyLineCopied(unittest.TestCase):
    def test_body_heavy_line_is_added_to_the_chosen_comment(self):
        text = fw.issue_scan_brief_text({'body': 'Heavy: yes\n\nProblem.', 'comments': [{'body': BRIEF}]})
        self.assertRegex(text, r'(?m)^Heavy: yes$')

    def test_no_heavy_line_in_body_adds_none(self):
        text = fw.issue_scan_brief_text({'body': 'Problem.', 'comments': [{'body': BRIEF}]})
        self.assertNotIn('Heavy:', text)

    def test_comment_that_has_the_line_is_not_doubled(self):
        text = fw.issue_scan_brief_text({'body': 'Heavy: yes', 'comments': [{'body': BRIEF + '\nHeavy: yes\n'}]})
        self.assertEqual(text.count('Heavy: yes'), 1)

    def test_setup_none_is_still_kept(self):
        text = fw.issue_scan_brief_text({'body': 'Setup: none', 'comments': [{'body': BRIEF}]})
        self.assertRegex(text, r'(?m)^Setup: none$')


if __name__ == '__main__':
    unittest.main()
