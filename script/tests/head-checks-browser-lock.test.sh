#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# Two check runs on one host never run a browser step together, since both serve the same fixed port (#2881).
set -euo pipefail
python3 - "$(cd "$(dirname "$0")/.." && pwd)/head-checks.sh" <<'PY'
import json, os, pathlib, socket, subprocess, sys, tempfile, time, unittest
runner = sys.argv[1]
# Binds the port the way a project's server does, so an overlap fails with EADDRINUSE.
SERVER = '''import pathlib, socket, sys, time
port, started, go = int(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", port)); s.listen()
with started.open("a") as f: f.write("run\\n")
while not go.exists(): time.sleep(0.05)
'''
class Browser(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = pathlib.Path(self.tmp.name)
        self.repo = self.root/'fixture'; (self.repo/'.agents').mkdir(parents=True)
        self.home = self.root/'home'; self.home.mkdir()
        with socket.socket() as s:
            s.bind(('127.0.0.1', 0)); self.port = s.getsockname()[1]
        self.started, self.go = self.root/'started', self.root/'go'
        server = self.root/'select-affected-specs.py'; server.write_text(SERVER)
        self.step = 'python3 %s %d %s %s' % (server, self.port, self.started, self.go)
        self.lock = self.home/('.cache/head-checks/browser-port-%d.lock' % self.port)
        self.git('init', '-q'); self.commit('true')
        self.base = self.git('rev-parse', 'HEAD')
        self.commit(self.step)
        # An idle host for heavy-gate, as in head-checks.test.sh: real load on a busy machine would hold every step back.
        reader = self.root/'reader'
        reader.write_text('#!/usr/bin/env bash\ncase "$1" in hardware) echo "12 8 1000000000";; model) echo fixture;; *) echo "0 90";; esac\n'); reader.chmod(0o755)
        self.env = dict(os.environ, HOME=str(self.home), HEAVY_GATE_READER=str(reader), HEAVY_GATE_POLL_SECONDS='0.02', HEAD_CHECKS_WAIT_SECONDS='0', HEAD_CHECKS_BROWSER_PORT=str(self.port))
    def git(self, *args):
        return subprocess.check_output(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', *args], cwd=self.repo, text=True, stderr=subprocess.DEVNULL).strip()
    def commit(self, line):
        (self.repo/'.agents/head-checks.conf').write_text(line+'\n'); self.git('add', '.'); self.git('commit', '-qm', line)
    def start(self, wait='60'):
        return subprocess.Popen(['bash', runner, '--repo', str(self.repo), '--ref', 'HEAD', '--base', self.base],
                                env=dict(self.env, HEAD_CHECKS_BROWSER_WAIT_SECONDS=wait), text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    def wait_for(self, path):
        deadline = time.time() + 30
        while not path.exists():
            self.assertLess(time.time(), deadline, '%s never appeared' % path); time.sleep(0.05)
    def runs(self):
        return self.started.read_text().count('run') if self.started.exists() else 0
    def hold(self, pid):
        self.lock.mkdir(parents=True); (self.lock/'pid').write_text('%s\n' % pid)
    def test_two_runs_take_turns_on_the_port(self):
        first = self.start(); self.wait_for(self.started)
        second = self.start(); deadline = time.time() + 30
        while not list((self.home/'orca/workspaces/fixture').glob('_checks-run-%d-*/.agents' % second.pid)):
            self.assertLess(time.time(), deadline, 'the second run made no worktree'); time.sleep(0.05)
        time.sleep(2)  # room for the second run to reach its browser step
        self.assertIsNone(second.poll()); self.assertEqual(self.runs(), 1)
        self.go.touch()
        for proc in (first, second):
            out, _ = proc.communicate(timeout=60)
            self.assertEqual(proc.returncode, 0, out); self.assertIn('Checks: PASS', out)
        self.assertEqual(self.runs(), 2)
        self.assertRegex(out, r'Browser port wait: [1-9]\d*s')
        self.assertFalse(self.lock.exists())
    def test_dead_holder_is_taken_over(self):
        dead = subprocess.Popen(['true']); dead.wait(); self.hold(dead.pid); self.go.touch()
        proc = self.start('0'); out, _ = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 0, out)
        self.assertFalse(self.lock.exists())
    def test_live_holder_past_the_cap_is_infra_and_named(self):
        self.hold(os.getpid())
        proc = self.start('1'); out, _ = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 1, out); self.assertIn('Checks: INFRA', out)
        self.assertRegex(out, r'Result: host busy; another head-checks run on \S+ \(pid %d\) holds browser port %d' % (os.getpid(), self.port))
        self.assertEqual(self.runs(), 0); self.assertTrue(self.lock.exists())
    def test_a_server_outside_head_checks_is_waited_for(self):
        with socket.socket() as s:
            s.bind(('127.0.0.1', self.port)); s.listen()
            proc = self.start('1'); out, _ = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 1, out); self.assertIn('Checks: INFRA', out)
        self.assertIn('outside head-checks listens on browser port %d' % self.port, out)
        self.assertFalse(self.lock.exists())
    def test_a_failing_browser_step_releases_the_lock(self):
        self.commit('false # playwright')
        proc = self.start(); out, _ = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 1, out); self.assertIn('Checks: FAIL', out)
        self.assertFalse(self.lock.exists())
    def test_the_step_gets_the_locked_port(self):
        self.commit('echo "$PLAYWRIGHT_BASE_URL $PORT" > %s # playwright' % self.started)
        proc = self.start(); out, _ = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 0, out)
        self.assertEqual(self.started.read_text(), 'http://127.0.0.1:%d %d\n' % (self.port, self.port))
    def step_env(self, marker, **caller):
        # The port variables one browser step sees, with only `caller` set by whoever starts head-checks.
        self.commit('''python3 -c 'import json, os; print(json.dumps({k: os.environ[k] for k in ("HEAD_CHECKS_BROWSER_PORT", "PLAYWRIGHT_BASE_URL", "PORT") if k in os.environ}))' > %s # playwright%s''' % (self.started, marker))
        for key in ('HEAD_CHECKS_BROWSER_PORT', 'PLAYWRIGHT_BASE_URL', 'PORT'): self.env.pop(key, None)
        self.env.update(caller)
        proc = self.start(); out, _ = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 0, out)
        return json.loads(self.started.read_text())
    def test_a_self_port_step_ignores_a_listener_and_a_held_lock(self):
        for marker in ('# self-port', '# self-port # db'):
            with self.subTest(marker), socket.socket() as s:
                s.bind(('127.0.0.1', self.port)); s.listen()
                self.lock.mkdir(parents=True, exist_ok=True); (self.lock/'pid').write_text('%d\n' % os.getpid())
                self.started.unlink(missing_ok=True)
                self.commit('echo run >> %s # playwright %s' % (self.started, marker))
                self.env['HEAD_CHECKS_DB_PROBE'] = 'true'
                proc = self.start('0'); out, _ = proc.communicate(timeout=60)
                self.assertEqual(proc.returncode, 0, out); self.assertEqual(self.runs(), 1)
                self.assertNotIn('Browser port wait', out)
                self.assertEqual((self.lock/'pid').read_text(), '%d\n' % os.getpid())
    def test_a_self_port_step_gets_only_a_port_the_caller_set(self):
        self.assertEqual(self.step_env(' # self-port'), {})
    def test_a_self_port_step_gets_the_callers_port(self):
        self.assertEqual(self.step_env(' # self-port', HEAD_CHECKS_BROWSER_PORT='3001'),
                         {'HEAD_CHECKS_BROWSER_PORT': '3001', 'PLAYWRIGHT_BASE_URL': 'http://127.0.0.1:3001', 'PORT': '3001'})
    def test_an_undeclared_step_gets_the_callers_port(self):
        port = str(self.port)
        self.assertEqual(self.step_env('', HEAD_CHECKS_BROWSER_PORT=port),
                         {'HEAD_CHECKS_BROWSER_PORT': port, 'PLAYWRIGHT_BASE_URL': 'http://127.0.0.1:' + port, 'PORT': port})
    def test_an_undeclared_step_without_a_caller_port_keeps_the_default(self):
        with socket.socket() as s:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try: s.bind(('127.0.0.1', 3001))
            except OSError: self.skipTest('port 3001 is in use on this host')
        self.assertEqual(self.step_env(''), {'PLAYWRIGHT_BASE_URL': 'http://127.0.0.1:3001', 'PORT': '3001'})
    def test_other_steps_do_not_wait(self):
        self.commit('true # other'); self.hold(os.getpid())
        proc = self.start('0'); out, _ = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 0, out)
    def test_an_unmatched_when_filter_takes_no_port_lock(self):
        # Every commit() changes only .agents/head-checks.conf.
        self.hold(os.getpid())
        for marker in ('# when: web/*', '# self-port # when: web/*', '# when: web/* # self-port'):
            with self.subTest(marker):
                self.commit('echo run >> %s # playwright %s' % (self.started, marker))
                proc = self.start('0'); out, _ = proc.communicate(timeout=60)
                self.assertEqual(proc.returncode, 0, out); self.assertEqual(self.runs(), 0)
                self.assertIn('Skipped: no matching files changed\nResult: exit 0\nDuration: 0s\n', out)
                self.assertNotIn('Browser port wait', out)
                self.assertEqual((self.lock/'pid').read_text(), '%d\n' % os.getpid())
    def test_a_matched_when_filter_still_waits_for_the_port(self):
        self.commit('echo run >> %s # playwright # when: .agents/*' % self.started); self.hold(os.getpid())
        proc = self.start('0'); out, _ = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 1, out); self.assertIn('holds browser port %d' % self.port, out)
        self.assertEqual(self.runs(), 0)
    def test_a_matched_when_filter_keeps_self_port(self):
        self.hold(os.getpid())
        for marker in ('# self-port # when: .agents/*', '# when: .agents/* # self-port'):
            with self.subTest(marker):
                self.started.unlink(missing_ok=True)
                self.commit('echo run >> %s # playwright %s' % (self.started, marker))
                proc = self.start('0'); out, _ = proc.communicate(timeout=60)
                self.assertEqual(proc.returncode, 0, out); self.assertEqual(self.runs(), 1)
if __name__ == '__main__':
    unittest.main(argv=['x'], verbosity=1)
PY
