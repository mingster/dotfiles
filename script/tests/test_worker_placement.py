"""worker-placement.py needs_browser_host (#2345): only a qa-sdet brief's header `Browser: no` lifts the browser rule."""
import importlib.util
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location('worker_placement', Path(__file__).parent.parent / 'worker-placement.py')
wp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wp)


class NeedsBrowserHost(unittest.TestCase):
    def needs(self, text):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'spec.md'
            path.write_text(text)
            return wp.needs_browser_host(path)

    def test_a_qa_verifier_needs_a_browser_by_default(self):
        self.assertTrue(self.needs('Worker role: qa-sdet\nRefs o/r#1\nSetup: none\n'))

    def test_browser_no_in_the_header_block_lifts_it(self):
        self.assertFalse(self.needs('Worker role: qa-sdet\nRefs o/r#1\nSetup: none\nBrowser: no\n\n## Acceptance\n'))

    def test_browser_no_after_the_header_block_does_not_count(self):
        self.assertTrue(self.needs('Worker role: qa-sdet\nRefs o/r#1\n\n> Browser: no\nBrowser: no\n'))

    def test_a_deploy_always_needs_a_browser(self):
        self.assertTrue(self.needs('Worker role: release-manager\nRefs o/r#1\nBrowser: no\n'))

    def test_other_roles_and_missing_briefs_need_none(self):
        self.assertFalse(self.needs('Worker role: fullstack-dev\nRefs o/r#1\n'))
        self.assertFalse(wp.needs_browser_host(None))


if __name__ == '__main__':
    unittest.main()
