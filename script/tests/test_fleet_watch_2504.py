"""#2504: locale only src/app/ changes need no browser, and a browser verifier with no live check server is refused."""
import importlib.util
import json
import os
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


fw = load('fleet_watch_2504', 'fleet-watch.py')
wp = load('worker_placement_2504', 'worker-placement.py')

from test_fleet_watch_1730 import PICK, REPO, pr, scan_config  # noqa: E402

# A project PR (13381): server code plus new copy in the locale files, no screen changed.
PR_13381 = [
    'changelog.d/12991-mi3c-material-ai-paste.md',
    'web/src/actions/storeAdmin/inventory/__tests__/parse-material-paste.test.ts',
    'web/src/actions/storeAdmin/inventory/parse-material-paste.ts',
    'web/src/actions/storeAdmin/inventory/parse-material-paste.validation.ts',
    'web/src/app/i18n/locales/en/translation.json',
    'web/src/app/i18n/locales/jp/translation.json',
    'web/src/app/i18n/locales/tw/translation.json',
    'web/src/lib/inventory/material-paste-prompt.ts',
]
UI_PAGE = 'web/src/app/storeAdmin/inventory/page.tsx'


def files(paths):
    return [{'path': path, 'additions': 300, 'deletions': 1} for path in paths]


def needs_browser(paths):
    row = pr(1, files(paths))
    row['body'] += '\nCloses #9'
    with patch.object(fw, 'fetch_lint_issue', return_value={'body': 'server work', 'comments': []}):
        return fw.pr_needs_browser(REPO, row)


class PrNeedsBrowser(unittest.TestCase):
    def test_locale_files_under_src_app_i18n_need_no_browser(self):
        self.assertFalse(needs_browser(PR_13381))

    def test_a_tsx_under_src_app_still_needs_a_browser(self):
        self.assertTrue(needs_browser(PR_13381 + [UI_PAGE]))

    def test_other_src_app_files_still_need_a_browser(self):
        self.assertTrue(needs_browser(['web/src/app/storeAdmin/actions.ts']))


def stamped(spec):
    """The brief copy worker-startup.sh hands to placement: its `Worker role: qa-sdet` stamp."""
    lib = Path(__file__).parent.parent / 'lib' / 'worker-role.sh'
    done = subprocess.run(['bash', '-c', '. "$1"; stamp_worker_role "$2" "#1|qa-sdet"', 'stamp', str(lib), str(spec)],
                          capture_output=True, text=True, check=True)
    return Path(done.stdout.strip())


class PassRefusal(unittest.TestCase):
    """One babysit pass with real placement on the brief fleet-watch wrote, and no live_check_server entry."""

    def run_pass(self, paths):
        placed = []
        with tempfile.TemporaryDirectory() as tmp:
            ship_local = Path(tmp) / 'ship.local.json'
            ship_local.write_text(json.dumps({'live_check_server': {}}))
            cfg = {'local_host': 'local', 'host_caps': {'local': 4}, 'host_load_ceilings': {'local': 12},
                   'worker_placement': {'order': ['local']}}

            def start(command):
                spec = stamped(Path(command[command.index('--spec') + 1]))
                result = wp.pick_host(cfg, spec)
                if not result.get('ok'):
                    return fw.BabysitStartResult(4, wp.format_line(result))
                placed.append(spec)
                return fw.BabysitStartResult(0)

            row = pr(1, files(paths))
            row['body'] += '\nCloses #9'
            with tempfile.TemporaryDirectory() as root, \
                    patch.dict(os.environ, {'LIVE_CHECK_CONFIG': str(ship_local)}), \
                    patch.object(wp, 'read_loads', return_value={'local': (0.5, 8, 0.5, None)}), \
                    patch.object(wp, 'heavy_busy_hosts', return_value={}), \
                    patch.object(wp, 'live_worker_counts', return_value=({'local': 0}, set(), set())), \
                    patch.object(fw, 'fetch_lint_issue', return_value={'body': 'server work', 'comments': []}):
                _notices, _lines, log = fw.babysit_pass(scan_config(root), {}, [], pr_fetch=lambda _r: [row],
                                                        start_worker=start, pick=PICK,
                                                        owner_check=lambda _pr, **_kw: None)
        return log, placed

    def test_a_ui_verifier_is_refused_once_and_no_worker_starts(self):
        log, placed = self.run_pass(PR_13381 + [UI_PAGE])
        line = ('start_deferred=1:worker-placement: refused (no live_check_server config for %s in '
                'script/ship.local.json)' % REPO)
        self.assertEqual([bit for bit in log if bit.startswith('start_deferred=')], [line])
        self.assertEqual(placed, [])

    def test_the_pr_13381_verifier_is_marked_browser_no_and_placed(self):
        log, placed = self.run_pass(PR_13381)
        self.assertFalse([bit for bit in log if bit.startswith('start_deferred=')], log)
        self.assertEqual(len(placed), 1)
        self.assertIn('\nBrowser: no\n', placed[0].read_text() + '\n')


if __name__ == '__main__':
    unittest.main()
