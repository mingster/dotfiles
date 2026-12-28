"""Remote launch boundary: execute preflight in a disposable target environment."""
import fcntl
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import asdf_pin  # noqa: E402

asdf_pin.pin()  # before any test sets HOME


class RemoteWorkerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.bin = self.home / 'bin'
        self.bin.mkdir()
        self.log = self.home / 'calls'
        stub = self.home / 'orca'
        stub.write_text(f'#!{sys.executable}\n' + '''
import json, os, subprocess, sys
from pathlib import Path
a = sys.argv[1:]
home = Path(os.environ['REMOTE_FIXTURE'])
with (home / 'calls').open('a') as f: f.write(json.dumps(a) + '\\n')
def value(k): return a[a.index(k) + 1]
def reply(r): print(json.dumps({'result': r}))
if a[:2] == ['worktree', 'list']:
    reply({'worktrees': [
        {'path': '/srv/other', 'isMainWorktree': False},
        {'path': '/srv/main', 'isMainWorktree': True}]})
elif a[:2] == ['terminal', 'create']:
    assert value('--environment') == 'fixture-environment'
    if '--worktree' not in a:
        print('Remote terminal create requires --worktree because the client cwd cannot identify a server worktree.', file=sys.stderr)
        sys.exit(1)
    if os.environ.get('CREATE_MODE') == 'fail':
        print('Orca server unreachable', file=sys.stderr)
        sys.exit(1)
    # The remote user's shell is unknown (bash, zsh or dash as /bin/sh), so the preflight must be POSIX: run it under dash.
    proc = subprocess.run([os.environ['REMOTE_SHELL'], '-c', value('--command')],
                          env=dict(os.environ, HOME=str(home), PATH=str(home / 'bin')),
                          capture_output=True, text=True)
    if proc.stderr:
        sys.stderr.write(proc.stderr)
    (home / 'term-tail').write_text((proc.stdout or '') + (proc.stderr or ''))
    (home / 'exit').write_text(str(proc.returncode))
    reply({'terminal': {'handle': 'term_fixture'}})
elif a[:2] == ['terminal', 'wait']:
    w = {'satisfied': True, 'status': 'exited', 'exitCode': int((home / 'exit').read_text())}
    if os.environ.get('WAIT_MODE') == 'unknown': w.pop('exitCode')
    if os.environ.get('WAIT_MODE') == 'timeout': w.update(satisfied=False, status='running')
    reply({'wait': w})
elif a[:2] == ['terminal', 'read']:
    tail = (home / 'term-tail').read_text().splitlines() if (home / 'term-tail').exists() else []
    reply({'terminal': {'tail': tail}})
elif a[:2] == ['terminal', 'close']: reply({})
elif a[:2] == ['orchestration', 'worker-start']:
    assert value('--on') == 'fixture-environment'
    reply({'state': 'ready'})
else: sys.exit(99)
''')
        stub.chmod(0o700)
        self.gate = self.home / 'gate.py'
        self.gate.write_text('import sys\nsys.exit(0)\n')
        (self.home / 'dotfiles/.git').mkdir(parents=True)
        self.write_git_stub()
        self.env = dict(os.environ, ORCA_CLI_COMMAND=str(stub), REMOTE_FIXTURE=str(self.home),
                        USAGE_GATE_CLI=str(self.gate), REMOTE_SHELL=shutil.which('dash') or '/bin/sh',
                        AGY_UNAVAILABLE_STATE=str(self.home / 'agy-unavailable.json'),
                        FLEET_WATCH_CONFIG=str(self.home / 'no-fleet.json'))

    def write_git_stub(self, extra=''):
        git = self.bin / 'git'
        git.write_text(
            '#!/bin/sh\n'
            'echo "$@" >> "$HOME/git-calls"\n'
            f'{extra}\n'
            'case "$*" in\n'
            '  *"branch --show-current"*) echo main ;;\n'
            '  *"status --porcelain"*) ;;\n'
            '  *"rev-list --count"*) echo 0 ;;\n'
            '  *"--git-common-dir"*) exit 1 ;;\n'
            'esac\n'
            'exit 0\n'
        )
        git.chmod(0o700)

    def launch(self, agent='antigravity', worktree='path:/srv/fixture'):
        return subprocess.run(['bash', str(ROOT / 'script/start-remote-worker.sh'),
                               '--on', 'fixture-environment', '--agent', agent,
                               '--worktree', worktree, '--spec', 'Fixture task',
                               '--task-title', '#123|fullstack-dev'],
                              env=self.env, capture_output=True, text=True)

    def run_args(self, *argv):
        return subprocess.run(['bash', str(ROOT / 'script/start-remote-worker.sh'), *argv],
                              env=self.env, capture_output=True, text=True)

    def test_malformed_command_lines_print_a_reason_and_exit_2(self):
        cases = [
            (['--on'], 'start-remote-worker: --on needs a value'),
            (['--agent'], 'start-remote-worker: --agent needs a value'),
            (['--bogus'], 'start-remote-worker: --bogus needs a value'),
            (['--on', 'x', '--on', 'y'], 'start-remote-worker: --on given twice'),
            (['--agent', 'claude', '--agent', 'grok', '--on', 'x'], 'start-remote-worker: --agent given twice'),
            (['--worktree', 'a', '--worktree', 'b'], 'start-remote-worker: --worktree given twice'),
        ]
        for argv, text in cases:
            with self.subTest(argv=argv):
                result = self.run_args(*argv)
                self.assertEqual(result.returncode, 2)
                self.assertIn(text, result.stderr)

    def test_help_flags_print_usage_naming_every_flag_and_exit_0(self):
        for flag in ('-h', '--help'):
            with self.subTest(flag=flag):
                result = self.run_args(flag)
                self.assertEqual(result.returncode, 0, result.stderr)
                for name in ('--on', '--agent', '--task-title', '--worktree', '--model', '--json',
                             '--terminal', '--environment', '--pairing-code'):
                    self.assertIn(name, result.stdout)
                self.assertFalse(self.log.exists())

    def test_unknown_flag_with_a_value_still_passes_through(self):
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        result = self.run_args('--on', 'fixture-environment', '--agent', 'antigravity',
                               '--worktree', 'path:/srv/fixture', '--spec', 'x',
                               '--task-title', '#123|fullstack-dev')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_antigravity_on_a_host_signed_out_of_agy_exits_4_before_any_orca_call(self):
        # 1966: --agent antigravity on a marked host is refused; claude on the same host is not.
        subprocess.run([sys.executable, str(ROOT / 'script/agy-signin.py'), 'mark', 'fixture-environment'],
                       env=self.env, capture_output=True, check=True)
        result = self.launch()
        self.assertEqual(result.returncode, 4)
        self.assertIn('start-remote-worker: refused: fixture-environment is not signed in to agy', result.stderr)
        self.assertFalse(self.log.exists())
        (self.bin / 'claude').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'claude').chmod(0o700)
        self.assertEqual(self.launch(agent='claude').returncode, 0)

    def test_usage_gate_refusal_stops_before_any_orca_call(self):
        self.gate.write_text('import sys\nsys.exit(3)\n')
        result = self.launch()
        self.assertEqual(result.returncode, 3)
        self.assertIn('usage gate', result.stderr)
        self.assertFalse(self.log.exists())

    def test_missing_cli_refuses_and_names_it_without_dispatch(self):
        for agent, cli in [('antigravity', 'agy'), ('cursor', 'agent'),
                           ('claude', 'claude'), ('grok', 'grok')]:
            with self.subTest(agent=agent):
                self.log.unlink(missing_ok=True)
                result = self.launch(agent)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(cli, result.stdout + result.stderr)
                self.assertNotIn('worker-start', self.log.read_text())

    def test_present_cli_dispatches_after_successful_target_preflight(self):
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        self.assertEqual([a[:2] for a in calls], [['terminal', 'create'], ['terminal', 'wait'],
                                                ['terminal', 'close'], ['orchestration', 'worker-start']])

    def test_target_host_updates_dotfiles_and_links_the_preset_before_dispatch(self):
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        setup = self.home / 'dotfiles/script/setup-orca.sh'
        setup.parent.mkdir(parents=True, exist_ok=True)
        setup.write_text(': > "$HOME/preset-linked"\n')
        (self.bin / 'bash').symlink_to('/bin/bash')
        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        git_calls = (self.home / 'git-calls').read_text()
        self.assertIn('fetch -q origin', git_calls)
        self.assertIn('merge --ff-only -q origin/main', git_calls)
        self.assertIn('rev-list --count HEAD..origin/main', git_calls)
        self.assertTrue((self.home / 'preset-linked').exists())

    def grok_fixture(self, trust_rc=0):
        for name in ('grok', 'agy'):
            (self.bin / name).write_text('#!/bin/sh\nexit 0\n')
            (self.bin / name).chmod(0o700)
        (self.bin / 'bash').symlink_to('/bin/bash')
        (self.home / 'dotfiles/.git').mkdir(parents=True, exist_ok=True)
        # grok-trust.sh appears only when the dotfiles pull runs, as on a host that has not pulled this change yet.
        (self.home / 'trust-body').write_text(f'echo "$@" >> "$HOME/order"\nexit {trust_rc}\n')
        (self.bin / 'git').write_text(
            '#!/bin/sh\necho "git $@" >> "$HOME/order"\n'
            'case "$*" in\n'
            '  *"branch --show-current"*) echo main ;;\n'
            '  *"status --porcelain"*) ;;\n'
            '  *"rev-list --count"*) echo 0 ;;\n'
            '  *"merge --ff-only"*) mkdir -p "$HOME/dotfiles/script"; cp "$HOME/trust-body" "$HOME/dotfiles/script/grok-trust.sh" ;;\n'
            '  *"--git-common-dir"*) exit 1 ;;\n'
            'esac\n'
            'exit 0\n')
        (self.bin / 'git').chmod(0o700)
        (self.bin / 'cp').symlink_to('/bin/cp')
        (self.bin / 'mkdir').symlink_to('/bin/mkdir')

    def test_grok_start_trusts_the_worktree_after_the_dotfiles_pull(self):
        self.grok_fixture()
        result = self.launch(agent='grok', worktree='path:/srv/fixture dir')
        self.assertEqual(result.returncode, 0, result.stderr)
        order = (self.home / 'order').read_text().splitlines()
        trust_idx = order.index('/srv/fixture dir')
        pull_idx = next(i for i, line in enumerate(order) if line.startswith('git ') and 'merge --ff-only' in line)
        self.assertLess(pull_idx, trust_idx)

    def test_failed_grok_trust_refuses_dispatch(self):
        self.grok_fixture(trust_rc=1)
        result = self.launch(agent='grok')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('worker-start', self.log.read_text())

    def test_other_agents_never_run_grok_trust(self):
        self.grok_fixture()
        result = self.launch(agent='antigravity')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(not l.startswith('git ') for l in (self.home / 'order').read_text().splitlines()))

    def locked_dotfiles(self):
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        self.write_git_stub()
        (self.bin / 'python3').symlink_to(sys.executable)
        (self.home / 'dotfiles/.git').mkdir(parents=True, exist_ok=True)
        return self.home / 'dotfiles/.git/fleet-pull.lock'

    def test_a_busy_pull_lock_exits_4_without_a_pull_or_dispatch(self):
        # 2702: another start is pulling this checkout. Exit 4 makes fleet-watch try again instead of parking the issue.
        lock = self.locked_dotfiles()
        (self.bin / 'date').write_text('#!/bin/sh\necho 0\n')  # the shared wait is already over
        (self.bin / 'date').chmod(0o700)
        with open(lock, 'w') as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            result = self.launch()
        self.assertEqual(result.returncode, 4, result.stderr)
        self.assertIn('pull lock busy', result.stderr)
        git_calls = (self.home / 'git-calls').read_text()
        self.assertNotIn('fetch -q origin', git_calls)
        self.assertNotIn('merge --ff-only', git_calls)
        calls = [json.loads(line)[:2] for line in self.log.read_text().splitlines()]
        self.assertEqual(calls[-1], ['terminal', 'close'])

    def test_a_free_pull_lock_pulls_and_dispatches(self):
        self.locked_dotfiles()
        (self.bin / 'date').symlink_to('/bin/date')
        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        git_calls = (self.home / 'git-calls').read_text()
        self.assertIn('fetch -q origin', git_calls)
        self.assertIn('merge --ff-only -q origin/main', git_calls)

    def test_tilde_remote_repo_expands_to_the_remote_home(self):
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        (self.home / 'app/.git').mkdir(parents=True)
        # fleet-pull.json lists repos as typed, tilde included.
        (self.bin / 'jq').write_text('#!/bin/sh\necho "~/app"\n')
        (self.bin / 'jq').chmod(0o700)
        (self.home / 'agent-state').mkdir()
        (self.home / 'agent-state/fleet-pull.json').write_text('{}')
        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'-C {self.home}/app fetch -q origin', (self.home / 'git-calls').read_text())

    def test_missing_secondary_repo_in_fleet_pull_json_does_not_block_dispatch(self):
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        (self.bin / 'jq').write_text('#!/bin/sh\necho "~/absent-secondary"\n')
        (self.bin / 'jq').chmod(0o700)
        (self.home / 'agent-state').mkdir()
        (self.home / 'agent-state/fleet-pull.json').write_text('{}')
        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('worker-start', self.log.read_text())
        self.assertNotIn('absent-secondary', (self.home / 'git-calls').read_text())

    def test_failed_dotfiles_pull_refuses_dispatch(self):
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        (self.bin / 'git').write_text('#!/bin/sh\ncase "$*" in *"branch --show-current"*) echo main ;; *"fetch"*) exit 1 ;; esac\nexit 0\n')
        (self.bin / 'git').chmod(0o700)
        (self.home / 'dotfiles/.git').mkdir(parents=True, exist_ok=True)
        result = self.launch()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('dotfiles', result.stderr)
        self.assertIn('fetch failed', result.stderr)
        self.assertNotIn('install-agent-clis.sh', result.stderr)
        self.assertNotIn('worker-start', self.log.read_text())

    def test_missing_dotfiles_refuses_dispatch_with_reason(self):
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        shutil.rmtree(self.home / 'dotfiles')
        result = self.launch()
        self.assertEqual(result.returncode, 1)
        self.assertIn(str(self.home / 'dotfiles'), result.stderr)
        self.assertIn('missing', result.stderr)
        self.assertNotIn('install-agent-clis.sh', result.stderr)
        self.assertNotIn('worker-start', self.log.read_text())

    def test_new_top_level_preflights_in_the_main_remote_worktree(self):
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        result = self.launch(worktree='new-top-level')
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        create = next(a for a in calls if a[:2] == ['terminal', 'create'])
        self.assertEqual(create[create.index('--worktree') + 1], 'path:/srv/main')
        start = next(a for a in calls if a[:2] == ['orchestration', 'worker-start'])
        self.assertEqual(start[start.index('--worktree') + 1], 'new-top-level')

    def test_failed_preflight_prints_host_and_orca_error(self):
        self.env['CREATE_MODE'] = 'fail'
        result = self.launch(worktree='new-top-level')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('fixture-environment', result.stderr)
        self.assertIn('Orca server unreachable', result.stderr)
        self.assertNotIn('worker-start', self.log.read_text())

    def test_uncertain_completion_never_dispatches(self):
        (self.bin / 'agy').touch(mode=0o700)
        for mode in ('unknown', 'timeout'):
            self.log.unlink(missing_ok=True)
            self.env['WAIT_MODE'] = mode
            result = self.launch()
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn('worker-start', self.log.read_text())

    def test_dirty_dotfiles_rescues_resets_and_preserves_ignored_under_posix_shell(self):
        # 3153: clean_pull runs in the remote user's POSIX shell (dash / /bin/sh), rescuing tracked diffs + untracked
        # files into ~/.local/state/agent-team/agent-state-untracked-<date>/<repo>/ and keeping gitignored files intact.
        for tool in ('git', 'awk', 'basename', 'sed', 'date', 'lsof'):
            found = shutil.which(tool) or (f'/usr/sbin/{tool}' if os.path.exists(f'/usr/sbin/{tool}') else None)
            if not found:
                self.skipTest(f'missing {tool}')
            dst = self.bin / tool
            dst.unlink(missing_ok=True)
            dst.symlink_to(found)
        (self.bin / 'python3').symlink_to(sys.executable)
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        shutil.rmtree(self.home / 'dotfiles')
        bare = self.home / 'dotfiles.git'
        repo = self.home / 'dotfiles'
        git_env = dict(os.environ, GIT_AUTHOR_NAME='Test', GIT_AUTHOR_EMAIL='t@example.com',
                       GIT_COMMITTER_NAME='Test', GIT_COMMITTER_EMAIL='t@example.com')
        subprocess.run(['git', 'init', '-q', '--bare', '-b', 'main', str(bare)], check=True, env=git_env)
        subprocess.run(['git', 'init', '-q', '-b', 'main', str(repo)], check=True, env=git_env)
        subprocess.run(['git', '-C', str(repo), 'remote', 'add', 'origin', str(bare)], check=True, env=git_env)
        (repo / '.gitignore').write_text('fileServer/\n')
        (repo / 'README').write_text('init\n')
        subprocess.run(['git', '-C', str(repo), 'add', '.gitignore', 'README'], check=True, env=git_env)
        subprocess.run(['git', '-C', str(repo), 'commit', '-qm', 'init'], check=True, env=git_env)
        subprocess.run(['git', '-C', str(repo), 'push', '-q', '-u', 'origin', 'main'], check=True, env=git_env)

        (repo / 'fileServer').mkdir()
        (repo / 'fileServer/asset.png').write_text('keep-me\n')
        (repo / 'README').write_text('dirty-change\n')
        (repo / 'scratch.tmp').write_text('untracked-content\n')

        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('worker-start', self.log.read_text())
        self.assertEqual((repo / 'README').read_text(), 'init\n')
        self.assertFalse((repo / 'scratch.tmp').exists())
        self.assertEqual((repo / 'fileServer/asset.png').read_text(), 'keep-me\n')
        rescue_base = self.home / '.local/state/agent-team'
        rescued = list(rescue_base.glob('agent-state-untracked-*/dotfiles/tracked.patch'))
        self.assertEqual(len(rescued), 1)
        self.assertIn('dirty-change', rescued[0].read_text())
        self.assertTrue((rescued[0].parent / 'untracked/scratch.tmp').exists())

    def _setup_real_tools_for_shell(self, shell_name):
        shell_path = shutil.which(shell_name)
        if not shell_path:
            self.skipTest(f'missing {shell_name}')
        self.env['REMOTE_SHELL'] = shell_path
        for tool in ('git', 'awk', 'basename', 'sed', 'date', 'lsof'):
            found = shutil.which(tool) or (f'/usr/sbin/{tool}' if os.path.exists(f'/usr/sbin/{tool}') else None)
            if not found:
                self.skipTest(f'missing {tool}')
            dst = self.bin / tool
            dst.unlink(missing_ok=True)
            dst.symlink_to(found)
        p3 = self.bin / 'python3'
        p3.unlink(missing_ok=True)
        p3.symlink_to(sys.executable)
        (self.bin / 'agy').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'agy').chmod(0o700)
        return dict(os.environ, GIT_AUTHOR_NAME='Test', GIT_AUTHOR_EMAIL='t@example.com',
                    GIT_COMMITTER_NAME='Test', GIT_COMMITTER_EMAIL='t@example.com')

    def _make_git_repo_with_origin(self, repo, bare, git_env, advance_text=None):
        if repo.exists():
            shutil.rmtree(repo)
        subprocess.run(['git', 'init', '-q', '--bare', '-b', 'main', str(bare)], check=True, env=git_env)
        subprocess.run(['git', 'init', '-q', '-b', 'main', str(repo)], check=True, env=git_env)
        subprocess.run(['git', '-C', str(repo), 'remote', 'add', 'origin', str(bare)], check=True, env=git_env)
        (repo / '.gitignore').write_text('fileServer/\n')
        (repo / 'README').write_text('init\n')
        subprocess.run(['git', '-C', str(repo), 'add', '.gitignore', 'README'], check=True, env=git_env)
        subprocess.run(['git', '-C', str(repo), 'commit', '-qm', 'init'], check=True, env=git_env)
        subprocess.run(['git', '-C', str(repo), 'push', '-q', '-u', 'origin', 'main'], check=True, env=git_env)
        if advance_text is not None:
            w = self.home / f'adv-{repo.name}'
            subprocess.run(['git', 'clone', '-q', str(bare), str(w)], check=True, env=git_env)
            (w / 'README').write_text(advance_text)
            subprocess.run(['git', '-C', str(w), 'commit', '-qam', 'advance'], check=True, env=git_env)
            subprocess.run(['git', '-C', str(w), 'push', '-q', 'origin', 'main'], check=True, env=git_env)
            tip = subprocess.run(['git', '-C', str(w), 'rev-parse', 'HEAD'], check=True,
                                 capture_output=True, text=True, env=git_env).stdout.strip()
            shutil.rmtree(w)
            return tip
        return subprocess.run(['git', '-C', str(repo), 'rev-parse', 'HEAD'], check=True,
                              capture_output=True, text=True, env=git_env).stdout.strip()

    def test_zsh_untracked_file_rescues_resets_and_continues_to_target_repo(self):
        # Regression: in zsh, the last command of a pipeline runs in the current shell, so `exit 0` inside
        # a piped brace group would silently skip rescue/reset and leave the checkout stale and dirty.
        git_env = self._setup_real_tools_for_shell('zsh')
        df_tip = self._make_git_repo_with_origin(self.home / 'dotfiles', self.home / 'dotfiles.git',
                                                 git_env, advance_text='upstream-df\n')
        tgt_tip = self._make_git_repo_with_origin(self.home / 'target', self.home / 'target.git',
                                                  git_env, advance_text='upstream-tgt\n')
        (self.home / 'dotfiles/fileServer').mkdir()
        (self.home / 'dotfiles/fileServer/asset.png').write_text('keep-zsh\n')
        (self.home / 'dotfiles/only-untracked.tmp').write_text('untracked-in-zsh\n')
        self.env['REMOTE_REPO'] = str(self.home / 'target')

        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('worker-start', self.log.read_text())
        df_head = subprocess.run(['git', '-C', str(self.home / 'dotfiles'), 'rev-parse', 'HEAD'],
                                 check=True, capture_output=True, text=True).stdout.strip()
        tgt_head = subprocess.run(['git', '-C', str(self.home / 'target'), 'rev-parse', 'HEAD'],
                                  check=True, capture_output=True, text=True).stdout.strip()
        self.assertEqual(df_head, df_tip)
        self.assertEqual(tgt_head, tgt_tip)
        self.assertFalse((self.home / 'dotfiles/only-untracked.tmp').exists())
        self.assertEqual((self.home / 'dotfiles/fileServer/asset.png').read_text(), 'keep-zsh\n')
        rescued = list((self.home / '.local/state/agent-team').glob('agent-state-untracked-*/dotfiles/untracked/only-untracked.tmp'))
        self.assertEqual(len(rescued), 1)
        self.assertEqual(rescued[0].read_text(), 'untracked-in-zsh\n')

    def test_zsh_agent_state_with_only_pause_file_fast_forwards_and_dispatches(self):
        # Regression: in zsh, `exit 1` from a piped brace group when agent-state holds only protected runtime
        # files (usage-gate-pauses.json) would abort preflight and block remote worker starts while paused.
        git_env = self._setup_real_tools_for_shell('zsh')
        df_tip = self._make_git_repo_with_origin(self.home / 'dotfiles', self.home / 'dotfiles.git',
                                                 git_env, advance_text='upstream-df\n')
        st_tip = self._make_git_repo_with_origin(self.home / 'agent-state', self.home / 'agent-state.git',
                                                 git_env, advance_text='upstream-state\n')
        tgt_tip = self._make_git_repo_with_origin(self.home / 'target', self.home / 'target.git',
                                                  git_env, advance_text='upstream-tgt\n')
        pause_file = self.home / 'agent-state/usage-gate-pauses.json'
        pause_file.write_text('{"pauses":[{"provider":"grok","until":"2099-01-01","reason":"owner"}]}\n')
        self.env['REMOTE_REPO'] = str(self.home / 'target')

        result = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('worker-start', self.log.read_text())
        for repo_path, want in ((self.home / 'dotfiles', df_tip),
                                (self.home / 'agent-state', st_tip),
                                (self.home / 'target', tgt_tip)):
            got = subprocess.run(['git', '-C', str(repo_path), 'rev-parse', 'HEAD'],
                                 check=True, capture_output=True, text=True).stdout.strip()
            self.assertEqual(got, want, f'{repo_path} did not fast-forward')
        self.assertTrue(pause_file.exists())
        self.assertIn('"provider":"grok"', pause_file.read_text())
        self.assertFalse(list((self.home / '.local/state/agent-team').glob('agent-state-untracked-*/agent-state*')))


if __name__ == '__main__':
    unittest.main()
