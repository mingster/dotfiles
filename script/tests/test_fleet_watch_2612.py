"""#2612: `xcrun simctl list` runs only when `xcodebuild -checkFirstLaunchStatus` exits 0. Any other exit, a timeout or a
missing xcodebuild reports no simulators, and the process (emulator, dev server, heavy job) list is still read."""
import importlib.util
import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('fleet_watch_2612', Path(__file__).parent.parent / 'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

SIM_JSON = json.dumps({'devices': {'iOS 26': [{'udid': 'AAAA', 'name': 'verify-se', 'state': 'Booted'}]}})
PS_OUT = '  4321 01:00 xcodebuild -scheme App test\n'


def completed(rc=0, stdout=''):
    return subprocess.CompletedProcess(args=[], returncode=rc, stdout=stdout, stderr='')


def fake_run(first_launch):
    """A run stand-in. `first_launch` is a return code, or an exception to raise from the xcodebuild check."""
    calls = []

    def run(argv, **kwargs):
        calls.append((argv[0], list(argv[1:]), kwargs))
        if argv[0] == 'xcodebuild':
            if isinstance(first_launch, BaseException):
                raise first_launch
            return completed(first_launch)
        if argv[0] == 'xcrun':
            return completed(0, SIM_JSON)
        if argv[0] == 'ps':
            return completed(0, PS_OUT)
        raise AssertionError('unexpected command %r' % (argv,))
    return run, calls


def programs(calls):
    return [name for name, _args, _kwargs in calls]


class FirstLaunchGatesSimctl(unittest.TestCase):
    def test_exit_zero_lists_the_booted_simulators_as_before(self):
        run, calls = fake_run(0)
        found = fw.heavy_resources_local(run)
        self.assertEqual(programs(calls), ['xcodebuild', 'xcrun', 'ps'])
        self.assertEqual(calls[0][1], ['-checkFirstLaunchStatus'])
        self.assertEqual([r['id'] for r in found if r['type'] == 'sim'], ['AAAA'])

    def test_the_check_is_bounded_to_ten_seconds(self):
        run, calls = fake_run(0)
        fw.heavy_resources_local(run)
        self.assertEqual(calls[0][2]['timeout'], 10)

    def test_exit_69_never_starts_simctl_and_still_reports_processes(self):
        run, calls = fake_run(69)
        found = fw.heavy_resources_local(run)
        self.assertNotIn('xcrun', programs(calls))
        self.assertEqual([r['type'] for r in found], ['job'])
        self.assertEqual(found[0]['kind'], 'xcodebuild')

    def test_a_timed_out_check_never_starts_simctl_and_still_reports_processes(self):
        run, calls = fake_run(subprocess.TimeoutExpired(cmd='xcodebuild', timeout=10))
        found = fw.heavy_resources_local(run)
        self.assertNotIn('xcrun', programs(calls))
        self.assertEqual([r['type'] for r in found], ['job'])

    def test_a_missing_xcodebuild_never_starts_simctl_and_still_reports_processes(self):
        run, calls = fake_run(FileNotFoundError('xcodebuild'))
        found = fw.heavy_resources_local(run)
        self.assertNotIn('xcrun', programs(calls))
        self.assertEqual([r['type'] for r in found], ['job'])

    def test_any_nonzero_exit_counts_as_not_done(self):
        for rc in (1, 2, 69, 255):
            with self.subTest(rc=rc):
                self.assertFalse(fw.xcode_first_launch_done(fake_run(rc)[0]))


class DefaultRunnerFollowsTheSameRule(unittest.TestCase):
    """teardown_heavy_resources and `--heavy-resources list` call heavy_resources_local() with the real subprocess.run."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.bin = Path(tmp.name) / 'bin'
        self.bin.mkdir()
        self.marker = Path(tmp.name) / 'xcrun-ran'
        self.write('xcodebuild', 'exit %s' % '${FAKE_FIRST_LAUNCH_RC}')
        self.write('xcrun', 'echo ran >> "%s"\necho \'%s\'' % (self.marker, SIM_JSON))
        env = patch.dict(os.environ, {'PATH': '%s%s%s' % (self.bin, os.pathsep, os.environ['PATH'])})
        env.start()
        self.addCleanup(env.stop)

    def write(self, name, body):
        path = self.bin / name
        path.write_text('#!/bin/sh\n%s\n' % body)
        path.chmod(path.stat().st_mode | stat.S_IEXEC)

    def test_first_launch_done_lists_the_simulator(self):
        with patch.dict(os.environ, {'FAKE_FIRST_LAUNCH_RC': '0'}):
            found = fw.heavy_resources_local()
        self.assertTrue(self.marker.exists())
        self.assertIn('AAAA', [r['id'] for r in found if r['type'] == 'sim'])

    def test_first_launch_not_done_reports_no_simulator_and_never_runs_xcrun(self):
        with patch.dict(os.environ, {'FAKE_FIRST_LAUNCH_RC': '69'}):
            found = fw.heavy_resources_local()
        self.assertFalse(self.marker.exists())
        self.assertNotIn('sim', [r['type'] for r in found])

    def test_missing_xcodebuild_reports_no_simulator_and_never_runs_xcrun(self):
        (self.bin / 'xcodebuild').unlink()
        with patch.dict(os.environ, {'FAKE_FIRST_LAUNCH_RC': '0', 'PATH': str(self.bin)}):
            found = fw.heavy_resources_local()
        self.assertFalse(self.marker.exists())
        self.assertNotIn('sim', [r['type'] for r in found])


if __name__ == '__main__':
    unittest.main()
