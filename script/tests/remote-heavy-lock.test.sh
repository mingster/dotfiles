#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# remote-heavy.sh runs one job at a time in a shared remote checkout, whichever host sent it (#2881), and with more than
# one --dir takes the first free one (#3039).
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
    def hold(self, pid, caller='host-a', lock=None):
        lock = lock or self.lock
        lock.mkdir(); (lock/'caller').write_text(caller+'\n'); (lock/'pid').write_text('%s\n' % pid)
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
    def test_two_callers_with_the_same_first_choice_run_in_parallel(self):
        a, b = self.caller('host-a'), self.caller('host-b')
        started, go = self.root/'started', self.root/'go'
        slot2 = self.root/'lane-2'
        first = self.start(a, 'touch %s; while [ ! -e %s ]; do sleep 0.1; done; pwd -P; ls *.txt' % (started, go), '--dir', str(slot2))
        self.wait_for(started)
        second = self.start(b, 'pwd -P; ls *.txt', '--dir', str(slot2), '--max-wait', '0')
        out, err = second.communicate(timeout=60)
        self.assertEqual((second.returncode, out), (0, '%s\nhost-b.txt\n' % slot2.resolve()), err)
        self.assertNotIn('waiting for checkout', err)
        self.assertIsNone(first.poll())
        go.touch()
        out, err = first.communicate(timeout=60)
        self.assertEqual((first.returncode, out), (0, '%s\nhost-a.txt\n' % self.lane.resolve()), err)
        self.assertEqual(list(self.root.glob('*.lock')), [])
    def test_third_caller_waits_for_the_slot_that_frees(self):
        slot2, lock2 = self.root/'lane-2', self.root/'lane-2.lock'
        self.hold(os.getpid()); self.hold(os.getpid(), 'host-c', lock2)
        p = self.start(self.caller('host-b'), 'pwd -P', '--dir', str(slot2))
        line = p.stderr.readline()
        self.assertRegex(line, r'waiting for checkout .*lane, held by caller host-a, .*lane-2, held by caller host-c, ')
        self.assertIsNone(p.poll())
        (lock2/'pid').unlink(); (lock2/'caller').unlink(); lock2.rmdir()
        out, err = p.communicate(timeout=60)
        self.assertEqual((p.returncode, out), (0, '%s\n' % slot2.resolve()), err)
        self.assertEqual((self.lock/'pid').read_text(), '%d\n' % os.getpid())
    def test_every_slot_held_past_the_cap_names_each_holder_and_leaves_them_alone(self):
        lock2 = self.root/'lane-2.lock'
        self.hold(os.getpid()); self.hold(os.getpid(), 'host-c', lock2)
        p = self.start(self.caller('host-b'), 'touch %s' % (self.root/'ran'), '--dir', str(self.root/'lane-2'), '--max-wait', '1')
        _, err = p.communicate(timeout=60)
        self.assertEqual(p.returncode, 75, err)
        self.assertRegex(err, r'wait cap of 1s reached, not admitted: checkout .*lane is held by caller host-a, .*lane-2 is held by caller host-c, ')
        self.assertFalse((self.root/'ran').exists())
        for lock in (self.lock, lock2):
            self.assertEqual((lock/'pid').read_text(), '%d\n' % os.getpid())
    def test_fetch_with_more_than_one_dir_is_refused(self):
        p = self.start(self.caller('host-a'), 'true', '--dir', str(self.root/'lane-2'), '--fetch', '*.txt', '--into', str(self.root/'into'))
        _, err = p.communicate(timeout=60)
        self.assertEqual(p.returncode, 64, err)
        self.assertIn('--fetch takes one --dir', err)
    def test_slots_fetch_the_same_commit_at_once(self):
        repo = self.caller('host-a'); procs = []
        for i in range(6):
            extra = [a for j in range(1, 6) for a in ('--dir', str(self.root/('lane-%d' % j)))]
            procs.append(self.start(repo, 'cat host-a.txt', *extra))
        for p in procs:
            out, err = p.communicate(timeout=60)
            self.assertEqual((p.returncode, out), (0, 'host-a\n'), err)
    def failing_git(self, times):
        """git that fails the first bundle fetches the way a second job holding the ref lock makes it fail."""
        real = subprocess.run(['sh', '-c', 'command -v git'], capture_output=True, text=True, check=True).stdout.strip()
        log = self.root/'fetches'
        self.stub('git', 'case "$*" in *refs/heavy/*) echo x >> %s; if [ "$(wc -l < %s)" -le %d ]; then echo "cannot lock ref" >&2; exit 1; fi ;; esac\nexec %s "$@"\n'
                  % (log, log, times, real))
        return log
    def test_bundle_fetch_that_lost_a_ref_lock_is_retried_once(self):
        repo = self.caller('host-a'); log = self.failing_git(1)
        p = self.start(repo, 'cat host-a.txt'); out, err = p.communicate(timeout=60)
        self.assertEqual((p.returncode, out), (0, 'host-a\n'), err)
        self.assertEqual(log.read_text(), 'x\nx\n')
    def test_bundle_fetch_that_keeps_failing_stops_after_one_retry(self):
        repo = self.caller('host-a'); log = self.failing_git(9)
        p = self.start(repo, 'true'); _, err = p.communicate(timeout=60)
        self.assertEqual(p.returncode, 255, err)
        self.assertIn('lacks the base commit', err)
        self.assertEqual(log.read_text(), 'x\nx\n')
        self.assertFalse(self.lock.exists())
if __name__ == '__main__':
    unittest.main(argv=['x'], verbosity=1)
PY
