"""#2139, #2310: a verifier brief for a PR with any file under ios/ or android/ carries `Simulator: yes`; any other PR does not."""
import importlib.util
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401,E402  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_2139', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

HEAD = 'b' * 40


def pr(paths):
    return {'number': 7, 'headRefOid': HEAD, 'headRefName': 'x', 'files': [{'path': p} for p in paths]}


def brief(paths, kind='verifier'):
    path = fw.build_babysit_spec('owner/app', pr(paths), kind, ('claude', 'sonnet'), '/nonexistent')
    return Path(path).read_text(encoding='utf-8')


class SimulatorMarker(unittest.TestCase):
    def test_native_only_diff_marks_the_verifier_brief(self):
        self.assertIn('\nSimulator: yes\n', brief(['ios/App/Foo.swift', 'ios/App.xcodeproj/project.pbxproj']))

    def test_mixed_or_android_diff_marks_it_too(self):
        self.assertIn('\nSimulator: yes\n', brief(['ios/App/Foo.swift', 'web/a.ts']))
        self.assertIn('\nSimulator: yes\n', brief(['web/a.ts', 'android/app/build.gradle']))

    def test_other_diff_does_not(self):
        self.assertNotIn('Simulator: yes', brief(['web/ios/a.ts', 'web/a.ts']))
        self.assertNotIn('Simulator: yes', brief(['web/a.ts']))
        self.assertNotIn('Simulator: yes', brief([]))

    def test_rework_brief_is_not_marked(self):
        self.assertNotIn('Simulator: yes', brief(['ios/App/Foo.swift'], kind='fix'))


if __name__ == '__main__':
    unittest.main()
