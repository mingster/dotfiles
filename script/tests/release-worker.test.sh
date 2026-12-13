#!/usr/bin/env bash
# Releasing a worker stops its heavy-gate jobs on its host, and only its own (#2476).
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
export ASDF_DATA_DIR="${ASDF_DATA_DIR:-$HOME/.asdf}"
HOME=$(mktemp -d)
export HOME
trap 'rm -rf "$HOME"' EXIT
python3 - "$here" <<'PY'
import contextlib, importlib.util, io, os, pathlib, subprocess, sys, tempfile, time, unittest
from unittest import mock

tests = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(tests))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs
spec = importlib.util.spec_from_file_location('fleet_watch_heavy_release', tests.parent/'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
gate = tests.parent/'heavy-gate.sh'
repo = tests.parent.parent

class Remote:
    """Fake Orca for a remote host. With `home` set, the probe command really runs, with that HOME, as the remote host's shell would."""
    def __init__(self, output=(), home=None):
        self.output, self.calls, self.home, self.printed = list(output), [], home, []

    def __call__(self, *args):
        self.calls.append(args)
        if args[:2] == ('worktree', 'list'):
            return {'worktrees': [{'path': '/remote/checkout', 'isMainWorktree': True}]}
        if args[:2] == ('terminal', 'create'):
            if self.home:
                ran = subprocess.run(['bash', '-c', args[args.index('--command') + 1]], capture_output=True, text=True,
                                     env=dict({k: v for k, v in os.environ.items() if k != "HEAVY_GATE_STATE_DIR"}, HOME=str(self.home)), timeout=120)
                self.printed = ran.stdout.splitlines()
            return {'terminal': {'handle': 'probe_term'}}
        if args[:2] == ('terminal', 'read'):
            return {'terminal': {'tail': (self.printed or self.output) + [fw.PROBE_END_LINE]}}
        return {}


class ReleaseWorkerTests(unittest.TestCase):
    def setUp(self):
        self.procs = []
        self.addCleanup(self.stop)
        self.home = pathlib.Path(os.environ['HOME'])
        reader = self.home/'reader'
        reader.write_text('''#!/usr/bin/env bash
case "$1" in
  hardware) echo "12 8 1000000000" ;;
  model) echo fixture ;;
  *) echo "0 90" ;;
esac
''')
        reader.chmod(0o755)
        self.env = dict(os.environ, HEAVY_GATE_RELEASE_GRACE_SECONDS='5', HEAVY_GATE_POLL_SECONDS='0.05',
                        HEAVY_GATE_READER=str(reader))
        for name in ('ORCA_DISPATCH_ID', 'ORCA_TERMINAL_HANDLE', 'HEAVY_GATE_DISPATCH_ID', 'HEAVY_GATE_STATE_DIR'):
            self.env.pop(name, None)  # these tests use real job records under their own HOME

    def stop(self):
        for p in self.procs:
            if p.poll() is None:
                p.kill()
            p.wait()

    def job(self, label, dispatch='', terminal='', home=None):
        """A gate (queued or running) whose command writes its pid to a file. Returns (gate process, pid of its command)."""
        pidfile = self.home/f'pid-{self.id().split(".")[-1]}-{label}'
        env = dict(self.env)
        if home:
            env['HOME'] = str(home)
        if dispatch:
            env['HEAVY_GATE_DISPATCH_ID'] = dispatch
        if terminal:
            env['ORCA_TERMINAL_HANDLE'] = terminal
        p = subprocess.Popen(['bash', str(gate), '--', 'bash', '-c', f'echo $$ > {pidfile}; exec sleep 300'],
                             env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.procs.append(p)
        deadline = time.time() + 10
        while time.time() < deadline and not (pidfile.exists() and pidfile.read_text().strip()):
            time.sleep(0.05)
        return p, int(pidfile.read_text())

    def alive(self, pid):
        try:
            os.kill(pid, 0)
        except OSError:
            return False
        return True

    def gone(self, pid):
        deadline = time.time() + 10
        while time.time() < deadline and self.alive(pid):
            for p in self.procs:
                p.poll()
            time.sleep(0.05)
        return not self.alive(pid)

    def release(self, row):
        out = io.StringIO()
        with mock.patch.dict(os.environ, self.env, clear=True), contextlib.redirect_stdout(out):
            lines = fw.release_heavy_gate_jobs(Remote(), row)
        return lines, out.getvalue()

    def test_a_local_release_stops_that_dispatch_and_leaves_another(self):
        _x, pid_x = self.job('x', dispatch='dispatch-x')
        _y, pid_y = self.job('y', dispatch='dispatch-y')
        lines, printed = self.release({'dispatchId': 'dispatch-x', '_host': ''})
        self.assertEqual(len(lines), 1, lines)
        self.assertTrue(lines[0].startswith('stopped heavy-gate job'), lines)
        self.assertIn('stopped heavy-gate job', printed)  # release prints what it stopped
        self.assertTrue(self.gone(pid_x))
        self.assertTrue(self.alive(pid_y))

    def test_a_gate_with_only_the_orca_terminal_handle_is_stopped_by_a_real_shaped_row(self):
        """Orca sets only ORCA_TERMINAL_HANDLE in a worker shell. Fleet-watch rows carry it as `terminal` or `_host_terminal`, with no dispatchId."""
        for label, row in (('terminal', {'terminal': 'term_c909', '_host': ''}),
                           ('host-terminal', {'_host_terminal': 'term_c909', '_host': '', 'terminal': {'handle': 'ignored'}})):
            with self.subTest(label):
                _g, pid = self.job(label, terminal='term_c909')
                _other, pid_other = self.job(label + '-other', terminal='term_other')
                lines, _printed = self.release(row)
                self.assertEqual(len(lines), 1, lines)
                self.assertTrue(self.gone(pid))
                self.assertTrue(self.alive(pid_other))
                os.kill(pid_other, 9)

    def test_a_gone_terminal_still_has_its_terminal_only_gate_stopped(self):
        """#2482: release-worker.sh on a worker whose terminal left the list. worker-show names the handle; the gate stops, nothing is closed."""
        _g, pid = self.job('gone', terminal='term_gone')
        _other, pid_other = self.job('gone-other', terminal='term_other')
        calls = []

        def rpc(*args):
            calls.append(args)
            if args[:2] == ('orchestration', 'worker-list'):
                return {'workers': [] if '--terminal-state' in args else [{'dispatchId': 'ctx_gone1234', 'state': 'ready'}]}
            if args[:2] == ('orchestration', 'worker-show'):
                return {'terminal': 'term_gone'}
            return {}

        with mock.patch.dict(os.environ, self.env, clear=True), contextlib.redirect_stdout(io.StringIO()):
            code, message = fw.release_worker_by_fragment('gone1234', {}, rpc, [''], allow_live=True)
        self.assertEqual(code, 0, message)
        self.assertTrue(self.gone(pid), 'the terminal-only gate of a gone terminal is still running')
        self.assertTrue(self.alive(pid_other))
        self.assertFalse([c for c in calls if c[:2] == ('terminal', 'close')])
        os.kill(pid_other, 9)

    def test_a_failing_release_is_reported_with_its_exit_code(self):
        failed = subprocess.CompletedProcess([], 3, stdout='', stderr='heavy-gate: boom\n')
        out = io.StringIO()
        with mock.patch.object(fw.subprocess, 'run', return_value=failed), contextlib.redirect_stdout(out):
            lines = fw.release_heavy_gate_jobs(Remote(), {'dispatchId': 'dispatch-x', '_host': ''})
        self.assertEqual(len(lines), 1, lines)
        self.assertIn('could not stop', lines[0])
        self.assertIn('exited 3', lines[0])
        self.assertIn('boom', lines[0])
        logged = pathlib.Path(os.environ['FLEET_WATCH_LOG_PATH']).read_text()
        self.assertIn('heavy-gate release dispatch-x: could not stop heavy-gate jobs: release exited 3', logged)

    def test_stderr_from_a_release_that_exits_zero_is_reported(self):
        warned = subprocess.CompletedProcess([], 0, stdout='', stderr='heavy-gate: odd\n')
        with mock.patch.object(fw.subprocess, 'run', return_value=warned), contextlib.redirect_stdout(io.StringIO()):
            lines = fw.release_heavy_gate_jobs(Remote(), {'dispatchId': 'dispatch-x', '_host': ''})
        self.assertEqual(len(lines), 1, lines)
        self.assertIn('odd', lines[0])
        self.assertFalse(lines[0].startswith('could not stop'), lines)

    def test_a_row_with_no_dispatch_and_no_terminal_releases_nothing(self):
        self.assertEqual(self.release({'_host': ''})[0], [])

    def test_teardown_runs_the_release_before_anything_else(self):
        calls = []
        rpc = Remote()
        with mock.patch.object(fw, 'release_heavy_gate_jobs', side_effect=lambda r, row: calls.append(row['dispatchId']) or []), \
                mock.patch.object(fw, 'resolve_worker_terminal', return_value=''), \
                mock.patch.object(fw, 'close_worker_terminal', return_value='closed'), \
                mock.patch.object(fw, '_mark_worker_released'):
            fw.release_worker(rpc, {'dispatchId': 'dispatch-x', '_host': ''})
        self.assertEqual(calls, ['dispatch-x'])
        stop = next(i for i, c in enumerate(rpc.calls) if c[:2] == ('orchestration', 'worker-stop'))
        release = next(i for i, c in enumerate(rpc.calls) if c[:2] == ('orchestration', 'worker-release'))
        self.assertLess(stop, release)

    def test_a_remote_release_runs_the_real_heavy_gate_on_that_host_and_leaves_the_local_job(self):
        remote_home = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(lambda: __import__('shutil').rmtree(remote_home, ignore_errors=True))
        (remote_home/'dotfiles').symlink_to(repo)
        _local, pid_local = self.job('local', dispatch='dispatch-x')  # same dispatch id, on this host: must stay up
        _remote, pid_remote = self.job('remote', dispatch='dispatch-x', home=remote_home)
        rpc = Remote(home=remote_home)
        out = io.StringIO()
        with mock.patch.dict(os.environ, self.env, clear=True), contextlib.redirect_stdout(out):
            lines = fw.release_heavy_gate_jobs(rpc, {'dispatchId': 'dispatch-x', '_host': 'host-b', 'terminal': 'term_9'})
        create = next(c for c in rpc.calls if c[:2] == ('terminal', 'create'))
        self.assertEqual(create[create.index('--environment') + 1], 'host-b')
        self.assertIn('release --dispatch dispatch-x --terminal term_9', create[create.index('--command') + 1])
        self.assertEqual(len(lines), 1, lines)
        self.assertTrue(lines[0].startswith('stopped heavy-gate job'), lines)
        self.assertTrue(self.gone(pid_remote), 'the job on the remote host is still running')
        self.assertTrue(self.alive(pid_local), 'the local job was stopped by a remote release')
        os.kill(pid_local, 9)

    def test_a_remote_release_that_fails_is_reported(self):
        rpc = Remote([fw.HEAVY_GATE_RELEASE_START, 'could not stop heavy-gate jobs: release exited 1', 'noise', fw.HEAVY_GATE_RELEASE_DONE])
        lines = fw.release_heavy_gate_jobs(rpc, {'dispatchId': 'dispatch-x', '_host': 'host-b'})
        self.assertEqual(lines, ['could not stop heavy-gate jobs: release exited 1', 'noise'])

    def test_a_remote_probe_that_never_ran_is_reported(self):
        """No worktree on the host, or no terminal handle: the release never ran there, so it is not a success."""
        class NoWorktree(Remote):
            def __call__(self, *args):
                return {'worktrees': []} if args[:2] == ('worktree', 'list') else super().__call__(*args)
        class NoHandle(Remote):
            def __call__(self, *args):
                return {} if args[:2] == ('terminal', 'create') else super().__call__(*args)
        for label, rpc in (('no worktree', NoWorktree()), ('no handle', NoHandle())):
            with self.subTest(label), contextlib.redirect_stdout(io.StringIO()):
                lines = fw.release_heavy_gate_jobs(rpc, {'dispatchId': 'dispatch-x', '_host': 'host-b'})
                self.assertEqual(len(lines), 1, lines)
                self.assertIn('could not stop heavy-gate jobs', lines[0])
                self.assertIn('host-b', lines[0])

    def test_a_host_that_cannot_be_reached_does_not_stop_the_release(self):
        def broken(*args):
            raise OSError('ssh down')
        with contextlib.redirect_stdout(io.StringIO()):
            lines = fw.release_heavy_gate_jobs(broken, {'dispatchId': 'dispatch-x', '_host': 'host-b'})
        self.assertEqual(len(lines), 1, lines)
        self.assertIn('could not stop', lines[0])
        self.assertIn('ssh down', lines[0])


result = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(ReleaseWorkerTests))
sys.exit(not result.wasSuccessful())
PY
