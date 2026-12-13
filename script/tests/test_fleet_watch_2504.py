"""#2504: files under src/app/i18n/ do not make a PR need a browser host.

A qa-sdet verifier that still needs a browser is refused once per pass when
script/ship.local.json has no live_check_server entry, and no worker starts.
"""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).parent.parent / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


fw = load('fleet_watch_2504', 'fleet-watch.py')
wp = load('worker_placement_2504', 'worker-placement.py')

from test_fleet_watch_1730 import PICK, REPO, pr, scan_config  # noqa: E402

I18N = 'web/src/app/i18n/locales/en/translation.json'
APP_TSX = 'web/src/app/page.tsx'
REASON = 'no live_check_server config for o/r in script/ship.local.json'


def stamp(spec):
    lib = Path(__file__).parent.parent / 'lib' / 'worker-role.sh'
    done = subprocess.run(
        ['bash', '-c', '. "$1"; stamp_worker_role "$2" "#1|qa-sdet"', 'stamp', str(lib), str(spec)],
        capture_output=True, text=True, check=True,
    )
    return Path(done.stdout.strip())


class I18nBrowser(unittest.TestCase):
    def test_i18n_files_alone_do_not_need_a_browser(self):
        row = pr(1, [
            {'path': I18N, 'additions': 4, 'deletions': 1},
            {'path': 'web/src/app/i18n/locales/zh/translation.json', 'additions': 2, 'deletions': 0},
            {'path': 'src/app/i18n/Widget.tsx', 'additions': 3, 'deletions': 0},
        ])
        self.assertFalse(fw.pr_needs_browser(REPO, row))

    def test_a_tsx_under_src_app_still_needs_a_browser(self):
        row = pr(1, [
            {'path': I18N, 'additions': 1, 'deletions': 0},
            {'path': APP_TSX, 'additions': 8, 'deletions': 1},
        ])
        self.assertTrue(fw.pr_needs_browser(REPO, row))

    def test_i18n_only_writes_browser_no_and_a_tsx_does_not(self):
        only = pr(1, [{'path': I18N, 'additions': 1, 'deletions': 0}])
        both = pr(2, [
            {'path': I18N, 'additions': 1, 'deletions': 0},
            {'path': APP_TSX, 'additions': 8, 'deletions': 0},
        ])
        only_text = Path(fw.build_babysit_spec(REPO, only, 'verifier', None, '/tmp')).read_text()
        both_text = Path(fw.build_babysit_spec(REPO, both, 'verifier', None, '/tmp')).read_text()
        self.assertIn('\nBrowser: no\n', only_text.split('## Acceptance', 1)[0])
        self.assertNotIn('Browser: no', both_text)

    def test_a_phone_check_on_an_i18n_pr_still_needs_a_browser(self):
        row = pr(1, [{'path': I18N, 'additions': 1, 'deletions': 0}])
        row['body'] += '\nCloses #9'
        with patch.object(fw, 'fetch_lint_issue', return_value={'body': 'check at 390x844', 'comments': []}):
            self.assertTrue(fw.pr_needs_browser(REPO, row))


class LiveCheckDefer(unittest.TestCase):
    def test_a_missing_entry_is_printed_once_and_starts_no_worker(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sensor = root / 'load.sh'
            sensor.write_text('#!/usr/bin/env bash\nprintf "host-a cores=8 load=0.2 0.2 0.2\\n"\n')
            ship = root / 'ship.local.json'
            ship.write_text(json.dumps({'live_check_server': {'other/app': {'dir': '/tmp/other'}}}))
            cfg = {
                'host_caps': {'host-a': 4},
                'host_load_ceilings': {'host-a': 8},
                'local_host': 'host-a',
                'worker_placement': {
                    'order': ['host-a'],
                    'load_sensor': str(sensor),
                    'recent_file': str(root / 'recent.json'),
                    'repos': {},
                },
            }
            row = pr(1, [{'path': APP_TSX, 'additions': 8, 'deletions': 0}])
            started = []

            def start(command):
                spec = stamp(command[command.index('--spec') + 1])
                result = wp.pick_host(cfg, spec)
                self.assertFalse(result.get('ok'), result)
                self.assertEqual(result.get('reason'), REASON)
                self.assertNotIn('heavy_rule', result)
                line = wp.format_line(result)
                self.assertEqual(line, 'worker-placement: refused (%s)' % REASON)
                started.append(line)
                return fw.BabysitStartResult(4, line)

            env = {'WORKER_PLACEMENT_SHIP_LOCAL': str(ship), 'WORKER_PLACEMENT_COUNT_WORKERS': '0'}
            with patch.dict(os.environ, env):
                _notices, lines, log = fw.babysit_pass(
                    scan_config(str(root)), {}, [], pr_fetch=lambda _r: [row], start_worker=start,
                    pick=PICK, owner_check=lambda _pr, **_kw: None,
                )
        self.assertEqual(started, ['worker-placement: refused (%s)' % REASON])
        self.assertEqual(log.count('start_deferred=1:worker-placement: refused (%s)' % REASON), 1)
        self.assertTrue(any('action=skip start-deferred' in line for line in lines), lines)
        self.assertFalse(any(bit.startswith('verifier=') for bit in log), log)


if __name__ == '__main__':
    unittest.main()
