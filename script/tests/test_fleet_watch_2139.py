"""#2139, #2310: a verifier brief for a PR that touches ios/ or android/ carries `Simulator: yes`, so worker-placement.py
never puts that verifier on a light-only host; any other PR does not."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401,E402  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_2139', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

HEAD = 'b' * 40
PLACEMENT = Path(__file__).parent.parent / 'worker-placement.py'


def pr(paths):
    return {'number': 7, 'headRefOid': HEAD, 'headRefName': 'x', 'files': [{'path': p} for p in paths]}


def brief_path(paths, kind='verifier'):
    return fw.build_babysit_spec('owner/app', pr(paths), kind, ('claude', 'sonnet'), '/nonexistent')


def brief(paths, kind='verifier'):
    return Path(brief_path(paths, kind)).read_text(encoding='utf-8')


class SimulatorMarker(unittest.TestCase):
    def test_ios_only_diff_marks_the_verifier_brief(self):
        self.assertIn('\nSimulator: yes\n', brief(['ios/App/Foo.swift', 'ios/App.xcodeproj/project.pbxproj']))

    def test_any_native_file_marks_the_verifier_brief(self):
        self.assertIn('\nSimulator: yes\n', brief(['ios/App/Foo.swift', 'web/a.ts']))
        self.assertIn('\nSimulator: yes\n', brief(['android/app/src/Main.kt']))
        self.assertIn('\nSimulator: yes\n', brief(['web/a.ts', 'android/build.gradle']))

    def test_other_diff_does_not(self):
        self.assertNotIn('Simulator: yes', brief(['web/a.ts']))
        self.assertNotIn('Simulator: yes', brief(['docs/ios/notes.md']))
        self.assertNotIn('Simulator: yes', brief([]))

    def test_rework_brief_is_not_marked(self):
        self.assertNotIn('Simulator: yes', brief(['ios/App/Foo.swift'], kind='fix'))


class NativeVerifierPlacement(unittest.TestCase):
    """The real brief through the real worker-placement.py: a native verifier never lands on a light-only host."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        load = self.dir / 'load.sh'
        load.write_text('#!/usr/bin/env bash\n'
                        "printf 'host-light cores=8 load=0.5 1.0 1.0\\n'\n"
                        "printf 'host-ios cores=8 load=1.0 1.0 1.0\\n'\n"
                        "printf 'host-other cores=8 load=0.5 1.0 1.0\\n'\n")
        load.chmod(0o755)
        config = self.dir / 'config.json'
        config.write_text(json.dumps({
            'light_only_hosts': ['host-light'], 'ios_hosts': ['Host-Ios'],
            'host_caps': {'host-light': 5, 'host-ios': 4, 'host-other': 4},
            'host_load_ceilings': {'host-light': 12, 'host-ios': 12, 'host-other': 12},
            'worker_placement': {'order': ['host-light', 'host-ios', 'host-other'], 'repos': {}},
        }))
        self.env = dict(os.environ, FLEET_LOAD_SCRIPT=str(load), FLEET_WATCH_CONFIG=str(config))

    def placement(self, *args):
        return subprocess.run([sys.executable, str(PLACEMENT), *args], capture_output=True, text=True, env=self.env,
                              timeout=60)

    def test_android_verifier_picks_the_ios_host_and_never_the_light_host(self):
        spec_path = brief_path(['android/app/src/Main.kt', 'web/a.ts'])
        picked = self.placement('pick', '--spec', spec_path, '--json')
        self.assertEqual(picked.returncode, 0, picked.stdout + picked.stderr)
        self.assertEqual(json.loads(picked.stdout)['host'], 'host-ios')
        refused = self.placement('check-host', '--host', 'host-light', '--spec', spec_path)
        self.assertEqual(refused.returncode, 1, refused.stdout + refused.stderr)
        self.assertIn('not an ios_hosts host', refused.stdout)

    def test_web_verifier_may_use_the_light_host(self):
        spec_path = brief_path(['web/a.ts'])
        allowed = self.placement('check-host', '--host', 'host-light', '--spec', spec_path)
        self.assertEqual(allowed.returncode, 0, allowed.stdout + allowed.stderr)


if __name__ == '__main__':
    unittest.main()
