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
import importlib.util, io, os, pathlib, subprocess, sys, tempfile, time, unittest, contextlib
from unittest import mock

tests = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(tests))
import fleet_watch_test_env  # noqa: F401  keeps log lines off ~/.orca/logs
spec = importlib.util.spec_from_file_location('fleet_watch_heavy_release', tests.parent/'fleet-watch.py')
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
gate = tests.parent/'heavy-gate.sh'


class Remote:
    """Fake Orca for a remote host: records the probe command and answers with what the host's heavy-gate printed."""
    def __init__(self, output):
        self.output, self.calls = output, []

    def __call__(self, *args):
        self.calls.append(args)
        if args[:2] == ('worktree', 'list'):
            return {'worktrees': [{'path': '/remote/checkout', 'isMainWorktree': True}]}
        if args[:2] == ('terminal', 'create'):
            return {'terminal': {'handle': 'probe_term'}}
        if args[:2] == ('terminal', 'read'):
            return {'terminal': {'tail': self.output + [fw.PROBE_END_LINE]}}
        return {}


class ReleaseWorkerTests(unittest.TestCase):
    def setUp(self):
        self.procs = []
        self.addCleanup(self.stop)
        reader = pathlib.Path(os.environ['HOME'])/'reader'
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

    def stop(self):
        for p in self.procs:
            if p.poll() is None:
                p.kill()
            p.wait()

    def job(self, dispatch, label):
        pidfile = pathlib.Path(os.environ['HOME'])/f'pid-{self.id().split(".")[-1]}-{label}'
        p = subprocess.Popen(['bash', str(gate), '--', 'bash', '-c', f'echo $$ > {pidfile}; exec sleep 300'],
                             env=dict(self.env, HEAVY_GATE_DISPATCH_ID=dispatch), stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL)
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

    def test_a_local_release_stops_that_dispatch_and_leaves_another(self):
        _x, pid_x = self.job('dispatch-x', 'x')
        _y, pid_y = self.job('dispatch-y', 'y')
        time.sleep(0.3)
        out = io.StringIO()
        with mock.patch.dict(os.environ, self.env), contextlib.redirect_stdout(out):
            lines = fw.release_heavy_gate_jobs(Remote([]), {'dispatchId': 'dispatch-x', '_host': ''})
        self.assertEqual(len(lines), 1, lines)
        self.assertTrue(lines[0].startswith('stopped heavy-gate job'), lines)
        self.assertIn('stopped heavy-gate job', out.getvalue())  # release prints what it stopped
        deadline = time.time() + 10
        while time.time() < deadline and self.alive(pid_x):
            self.procs[0].poll()
            time.sleep(0.05)
        self.assertFalse(self.alive(pid_x))
        self.assertTrue(self.alive(pid_y))

    def test_release_worker_calls_it_with_the_dispatch_before_the_release(self):
        calls = []
        rpc = Remote([])
        with mock.patch.object(fw, 'release_heavy_gate_jobs', side_effect=lambda r, row: calls.append(row['dispatchId']) or []), \
                mock.patch.object(fw, 'resolve_worker_terminal', return_value=''), \
                mock.patch.object(fw, 'close_worker_terminal', return_value='closed'), \
                mock.patch.object(fw, '_mark_worker_released'):
            fw.release_worker(rpc, {'dispatchId': 'dispatch-x', '_host': ''})
        self.assertEqual(calls, ['dispatch-x'])
        stop = next(i for i, c in enumerate(rpc.calls) if c[:2] == ('orchestration', 'worker-stop'))
        release = next(i for i, c in enumerate(rpc.calls) if c[:2] == ('orchestration', 'worker-release'))
        self.assertLess(stop, release)

    def test_a_remote_release_runs_heavy_gate_on_that_host_not_here(self):
        _local, pid_local = self.job('dispatch-x', 'x')  # same dispatch id, but on this host: must stay up
        time.sleep(0.3)
        rpc = Remote(['stopped heavy-gate job abc12345 (bash build-and-test.sh)', 'shut down simulator AAAAAAAA-1111-2222-3333-444444444444', 'noise'])
        out = io.StringIO()
        with mock.patch.dict(os.environ, self.env), contextlib.redirect_stdout(out):
            lines = fw.release_heavy_gate_jobs(rpc, {'dispatchId': 'dispatch-x', '_host': 'host-b', 'terminal': 'term_9'})
        create = next(c for c in rpc.calls if c[:2] == ('terminal', 'create'))
        self.assertEqual(create[create.index('--environment') + 1], 'host-b')
        command = create[create.index('--command') + 1]
        self.assertIn('heavy-gate.py" release --dispatch dispatch-x --terminal term_9', command)
        self.assertEqual(lines, ['stopped heavy-gate job abc12345 (bash build-and-test.sh)',
                                 'shut down simulator AAAAAAAA-1111-2222-3333-444444444444'])
        self.assertIn('shut down simulator', out.getvalue())
        self.assertTrue(self.alive(pid_local))

    def test_a_host_that_cannot_be_reached_does_not_stop_the_release(self):
        def broken(*args):
            raise OSError('ssh down')
        self.assertEqual(fw.release_heavy_gate_jobs(broken, {'dispatchId': 'dispatch-x', '_host': 'host-b'}), [])


result = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(ReleaseWorkerTests))
sys.exit(not result.wasSuccessful())
PY
