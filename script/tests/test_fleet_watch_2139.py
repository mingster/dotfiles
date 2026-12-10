"""#2139, #2310: a verifier brief for a PR with any changed file under ios/ or android/ carries `Simulator: yes`,
so worker-placement holds it for an ios_hosts host and never a light-only one. Any other PR does not."""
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


def pr(paths):
    return {'number': 7, 'headRefOid': HEAD, 'headRefName': 'x', 'files': [{'path': p} for p in paths]}


def brief(paths, kind='verifier'):
    path = fw.build_babysit_spec('owner/app', pr(paths), kind, ('claude', 'sonnet'), '/nonexistent')
    return Path(path).read_text(encoding='utf-8')


class SimulatorMarker(unittest.TestCase):
    def test_ios_only_diff_marks_the_verifier_brief(self):
        self.assertIn('\nSimulator: yes\n', brief(['ios/App/Foo.swift', 'ios/App.xcodeproj/project.pbxproj']))

    def test_any_native_file_marks_the_verifier_brief(self):
        self.assertIn('\nSimulator: yes\n', brief(['ios/App/Foo.swift', 'web/a.ts']))
        self.assertIn('\nSimulator: yes\n', brief(['android/app/build.gradle', 'web/a.ts']))

    def test_other_diff_does_not(self):
        self.assertNotIn('Simulator: yes', brief(['web/a.ts', 'docs/ios/notes.md']))
        self.assertNotIn('Simulator: yes', brief([]))

    def test_native_verifier_never_lands_on_a_light_only_host(self):
        spec_path = fw.build_babysit_spec('owner/app', pr(['ios/App/Foo.swift', 'web/a.ts']), 'verifier',
                                          ('claude', 'sonnet'), '/nonexistent')
        with tempfile.TemporaryDirectory() as tmp:
            load = Path(tmp) / 'load.sh'
            load.write_text('#!/usr/bin/env bash\n'
                            "printf 'lighthost cores=8 load=0.1 0.1 0.1\\nsimhost cores=8 load=1.0 1.0 1.0\\n'\n")
            load.chmod(0o755)
            config = Path(tmp) / 'fleet.json'
            config.write_text(json.dumps({
                'light_only_hosts': ['lighthost'], 'ios_hosts': ['simhost'],
                'host_caps': {'lighthost': 8, 'simhost': 4},
                'host_load_ceilings': {'lighthost': 12, 'simhost': 12},
                'worker_placement': {'order': ['lighthost', 'simhost'], 'repos': {}},
            }))
            env = dict(os.environ, FLEET_LOAD_SCRIPT=str(load), FLEET_WATCH_CONFIG=str(config),
                       WORKER_PLACEMENT_COUNT_WORKERS='0')  # never read the real Orca on this host
            placement = str(Path(__file__).parent.parent / 'worker-placement.py')
            pick = subprocess.run(['python3', placement, 'pick', '--spec', spec_path, '--json'],
                                  capture_output=True, text=True, env=env, timeout=60)
            self.assertEqual(json.loads(pick.stdout)['host'], 'simhost', pick.stdout + pick.stderr)
            check = subprocess.run(['python3', placement, 'check-host', '--host', 'lighthost', '--spec', spec_path],
                                   capture_output=True, text=True, env=env, timeout=60)
            self.assertEqual(check.returncode, 1, check.stdout + check.stderr)
            self.assertIn('not an ios_hosts host', check.stdout)

    def test_rework_brief_is_not_marked(self):
        self.assertNotIn('Simulator: yes', brief(['ios/App/Foo.swift'], kind='fix'))


if __name__ == '__main__':
    unittest.main()
