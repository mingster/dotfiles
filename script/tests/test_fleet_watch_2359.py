"""#2359: role:dev issues build; mail-watch wake Runs never coordinate; one verifier per PR across the coordinator's Runs."""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))  # sibling test modules, for path invocation
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs (#1864)

spec = importlib.util.spec_from_file_location('fleet_watch_2359', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

from test_fleet_watch_1730 import BIG_CODE, PICK, REPO, pr, scan_config  # noqa: E402


def issue(*labels):
    return {'number': 5, 'title': 't', 'body': 'Secops: required', 'labels': [{'name': n} for n in labels]}


class DevRoute(unittest.TestCase):
    def test_role_dev_never_routes_to_secops(self):
        self.assertIsNone(fw.issue_scan_route(issue('role:dev', 'role:secops')))
        self.assertEqual(fw.issue_scan_route(issue('role:dev', 'role:secops', 'size:L')),
                         ('fullstack-dev', 'fullstack-dev', 'strong'))
        self.assertIsNone(fw.issue_scan_route(issue('role:dev')))

    def test_secops_label_alone_still_routes_to_secops(self):
        self.assertEqual(fw.issue_scan_route(issue('role:secops'))[0], 'secops-finops')


def run(rid, objective, updated, handle='term_c'):
    return {'id': rid, 'objective': objective, 'updated_at': updated, 'coordinator_handle': handle}


COORD = run('run_coord', 'Elon coordinator', '2026-12-03T08:00:00Z')
MAIL = run('run_mail', 'mail-watch bot wakes: support', '2026-12-03T20:00:00Z')


class CoordinatorRun(unittest.TestCase):
    def test_mail_watch_wake_run_is_never_the_coordinator(self):
        self.assertEqual(fw.select_coordinator_run([MAIL, COORD])['id'], 'run_coord')
        self.assertIsNone(fw.select_coordinator_run([MAIL]))


def live_row(did, task):
    return {'dispatchId': did, 'taskId': task, 'dispatchStatus': 'dispatched', 'terminalState': 'active',
            'workerState': 'ready', 'projection': {'outcome': 'in_progress'}}


class SiblingVerifiers(unittest.TestCase):
    CONFIG = {'runs': [{'id': 'run_coord', 'terminal': 'term_c'}]}

    def read(self, runs):
        listed = []

        def pages(*cmd):
            if cmd[1] == 'run-list':
                return [{'runs': runs}]
            listed.append(cmd[3])
            return [{'workers': [live_row('ctx_' + cmd[3], 'task_1')]}]

        with patch.object(fw, 'list_pages', pages), \
                patch.object(fw, 'task_rows', lambda _r: {'task_1': {'title': '#1|qa-sdet'}}):
            return fw.sibling_run_workers(self.CONFIG), listed

    def test_reads_only_other_runs_of_the_same_coordinator_with_titles(self):
        rows, listed = self.read([COORD, MAIL, run('run_old', 'old', '1', handle='term_dead')])
        self.assertEqual(listed, ['run_mail'])
        self.assertEqual(rows[0]['_task_title'], '#1|qa-sdet')
        self.assertTrue(fw.live_verifier_for_pr(pr(1, BIG_CODE), rows))

    def babysit(self, fetch):
        starts = []
        with tempfile.TemporaryDirectory() as root:
            _n, lines, bits = fw.babysit_pass(
                scan_config(root), {}, [], pr_fetch=lambda _r: [pr(1, BIG_CODE)],
                start_worker=lambda cmd: (starts.append(cmd), fw.BabysitStartResult(0))[1],
                pick=PICK, owner_check=lambda _pr, **_kw: None, sibling_fetch=fetch,
            )
        return starts, lines

    def test_no_second_verifier_when_a_sibling_run_has_one(self):
        row = dict(live_row('ctx_v', 't'), _task_title='#1|qa-sdet')
        starts, lines = self.babysit(lambda _c: [row])
        self.assertEqual(starts, [])
        self.assertTrue(any('verifier-live-other-run' in line for line in lines), lines)

    def test_unread_sibling_runs_defer_the_start(self):
        def broken(_config):
            raise fw.OrcaReadError('down')
        starts, lines = self.babysit(broken)
        self.assertEqual(starts, [])
        self.assertTrue(any('verifier-runs-unread' in line for line in lines), lines)

    def test_no_sibling_verifier_starts_one(self):
        starts, _lines = self.babysit(lambda _c: [])
        self.assertEqual(len(starts), 1)


if __name__ == '__main__':
    unittest.main()
