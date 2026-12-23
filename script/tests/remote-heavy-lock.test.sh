#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# remote-heavy.sh runs one job at a time in a shared remote checkout, whichever host sent it (#2881).
# No network: the ssh stub runs the transported script here. Real git, so a swapped checkout is visible.
set -euo pipefail
python3 - "$(cd "$(dirname "$0")/.." && pwd)" <<'PY'
import os, pathlib, signal, subprocess, sys, tempfile, time, unittest
scripts = pathlib.Path(sys.argv[1])
class Lock(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = pathlib.Path(self.tmp.name)
        self.bin = self.root/'bin'; self.bin.mkdir()
        home = self.root/'home'; home.mkdir()
        self.stub('ssh', 'shift\nexec /bin/sh -c "$*"\n')
        self.gate = self.stub('gate', 'while [ "$1" != -- ]; do shift; done\nshift\nexec "$@"\n')
        self.env = dict(os.environ, HOME=str(home), PATH=str(self.bin)+':'+os.environ['PATH'])
        self.env.pop('DOTFILES_DIR', None)
        self.remote = self.root/'remote'
        self.git(self.root, 'init', '-q', str(self.remote))
        self.lane = self.root/'lane'
        self.lock = self.root/'lane.lock'
    def stub(self, name, body):
        p = self.bin/name; p.write_text('#!/bin/sh\n'+body); p.chmod(0o755); return str(p)
    def git(self, cwd, *args):
        subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', *args], cwd=cwd, check=True, capture_output=True)
    def caller(self, name):
        """A calling host: its own checkout, whose commit adds one file the other caller lacks."""
        repo = self.root/name; self.git(self.root, 'init', '-q', str(repo))
        (repo/(name+'.txt')).write_text(name+'\n')
        self.git(repo, 'add', '.'); self.git(repo, 'commit', '-qm', name)
        bindir = self.root/(name+'-bin'); bindir.mkdir()
        fake = bindir/'uname'; fake.write_text('#!/bin/sh\necho %s\n' % name); fake.chmod(0o755)
        return repo
    def start(self, repo, command, *extra):
        env = dict(self.env, PATH=str(self.root/(repo.name+'-bin'))+':'+self.env['PATH'])
        return subprocess.Popen(['bash', str(scripts/'remote-heavy.sh'), '--host', 'fixture', '--repo-dir', str(self.remote), '--dir', str(self.lane),
                                 '--gate', self.gate, *extra, '--', 'sh', '-c', command], cwd=repo, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    def wait_for(self, path):
        deadline = time.time() + 30
        while not path.exists():
            self.assertLess(time.time(), deadline, '%s never appeared' % path); time.sleep(0.05)
    def hold(self, pid, caller='host-a'):
        self.lock.mkdir(); (self.lock/'caller').write_text(caller+'\n'); (self.lock/'pid').write_text('%s\n' % pid)
    def test_two_callers_take_turns_and_keep_their_own_checkout(self):
        a, b = self.caller('host-a'), self.caller('host-b')
        started, go = self.root/'started', self.root/'go'
        first = self.start(a, 'touch %s; while [ ! -e %s ]; do sleep 0.1; done; cat host-a.txt' % (started, go))
        self.wait_for(started)
        self.assertEqual((self.lock/'caller').read_text(), 'host-a\n')
        second = self.start(b, 'cat host-b.txt')
        # The second caller names the holder once it is really waiting; only then may the first go on.
        line = second.stderr.readline()
        self.assertRegex(line, r'waiting for checkout .*held by caller host-a, pid \d+')
        self.assertIsNone(second.poll())
        go.touch()
        out, err = first.communicate(timeout=60)
        self.assertEqual((first.returncode, out), (0, 'host-a\n'), err)
        out, err = second.communicate(timeout=60)
        self.assertEqual((second.returncode, out), (0, 'host-b\n'), err)
        self.assertFalse(self.lock.exists())
    def test_failed_command_keeps_its_status_and_releases(self):
        p = self.start(self.caller('host-a'), 'exit 7'); _, err = p.communicate(timeout=60)
        self.assertEqual(p.returncode, 7, err)
        self.assertFalse(self.lock.exists())
    def test_failed_setup_releases(self):
        repo = self.caller('host-a'); self.lane.mkdir()  # not a git checkout, so the checkout step fails
        p = self.start(repo, 'true'); _, err = p.communicate(timeout=60)
        self.assertEqual(p.returncode, 255, err)
        self.assertFalse(self.lock.exists())
    def test_dead_holder_is_taken_over(self):
        dead = subprocess.Popen(['true']); dead.wait()
        self.hold(dead.pid)
        p = self.start(self.caller('host-b'), 'cat host-b.txt', '--max-wait', '0'); out, err = p.communicate(timeout=60)
        self.assertEqual((p.returncode, out), (0, 'host-b\n'), err)
        self.assertFalse(self.lock.exists())
    def test_live_holder_past_the_cap_is_named_and_left_alone(self):
        self.hold(os.getpid())
        p = self.start(self.caller('host-b'), 'touch %s' % (self.root/'ran'), '--max-wait', '1'); _, err = p.communicate(timeout=60)
        self.assertEqual(p.returncode, 75, err)
        self.assertRegex(err, r'remote-heavy: wait cap of 1s reached, not admitted: checkout \S+ is held by caller host-a, pid %d on \S+' % os.getpid())
        self.assertFalse((self.root/'ran').exists())
        self.assertFalse(self.lane.exists())
        self.assertEqual((self.lock/'pid').read_text(), '%d\n' % os.getpid())
    def test_signalled_remote_shell_holds_the_lock_until_the_job_ends(self):
        started, go = self.root/'started', self.root/'go'
        p = self.start(self.caller('host-a'), 'touch %s; while [ ! -e %s ]; do sleep 0.1; done' % (started, go))
        self.wait_for(started)
        os.kill(int((self.lock/'pid').read_text()), signal.SIGTERM)
        time.sleep(0.5)
        self.assertTrue(self.lock.exists())
        go.touch(); p.communicate(timeout=60)
        self.assertFalse(self.lock.exists())
if __name__ == '__main__':
    unittest.main(argv=['x'], verbosity=1)
PY
