"""No-network vendor installer tests with a disposable home and repository."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import asdf_pin  # noqa: E402

asdf_pin.pin()  # before any test sets HOME


class AgentCliTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.repo = self.home / 'dotfiles'
        (self.repo / 'script').mkdir(parents=True)
        (self.repo / 'arch/bin').mkdir(parents=True)
        (self.repo / 'bin').mkdir()
        shutil.copyfile(ROOT / 'bin' / 'agy', self.repo / 'bin' / 'agy')
        (self.repo / 'bin' / 'agy').chmod(0o755)
        for name in ('install-agent-clis.sh', 'install_claude.sh'):
            shutil.copyfile(ROOT / 'script' / name, self.repo / 'script' / name)
        shutil.copyfile(ROOT / '.gitignore', self.repo / '.gitignore')
        self.rc = self.repo / '.zshrc'
        self.rc.write_bytes(b'# existing local change\nexport PATH="$HOME/.local/bin:$PATH"')
        (self.home / '.zshrc').symlink_to(self.rc)
        (self.home / '.profile').write_text('# outside repo\n')
        (self.home / '.local').mkdir()
        (self.home / '.local/bin').symlink_to(self.repo / 'arch/bin', target_is_directory=True)
        subprocess.run(['git', 'init', '-q', str(self.repo)], check=True)
        subprocess.run(['git', '-C', str(self.repo), 'add', '.zshrc', '.gitignore'], check=True)
        self.bin = self.home / 'stubs'
        self.bin.mkdir()
        (self.bin / 'python3').symlink_to(sys.executable)
        (self.bin / 'curl').write_text('''#!/bin/bash
case "$*" in
  *claude.ai*) tool=claude dir=.local/bin ;; *antigravity.google*) tool=agy dir=.local/bin ;;
  *x.ai*) tool=grok dir=.grok/bin ;; *) exit 99 ;;
esac
echo "$tool" >> "$HOME/vendor-log"
case " ${VENDOR_SKIP-} " in *" $tool "*) echo 'exit 0'; exit 0 ;; esac
cat <<EOS
mkdir -p "\\$HOME/$dir"
printf '#!/bin/sh\\\\nexit 0\\\\n' > "\\$HOME/$dir/$tool"
chmod +x "\\$HOME/$dir/$tool"
printf '\\\\n# vendor PATH\\\\n' >> "\\$HOME/.zshrc"
printf '# vendor PATH\\\\n' >> "\\$HOME/.profile"
exit "\\${VENDOR_EXIT:-0}"
EOS
''')
        (self.bin / 'curl').chmod(0o700)
        os.environ.pop('AGENT_STATE_DIR', None)
        self.env = dict(os.environ, HOME=str(self.home), DOTFILES=str(self.repo),
                        ASDF_DATA_DIR=str(self.home / '.asdf'), ZDOTDIR=str(self.home),
                        PATH=str(self.bin) + ':/usr/bin:/bin')

    def install(self):
        return subprocess.run(['/bin/bash', str(self.repo / 'script/install-agent-clis.sh')],
                              env=self.env, text=True, capture_output=True)

    def test_preserves_tracked_rc_and_reports_outside_rc(self):
        original = self.rc.read_bytes()
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rc.read_bytes(), original)
        self.assertIn(str(self.home / '.profile'), result.stdout)
        self.assertIn('# vendor PATH', (self.home / '.profile').read_text())

    def test_failed_vendor_still_cleans_tracked_rc(self):
        original = self.rc.read_bytes()
        self.env['VENDOR_EXIT'] = '19'
        result = self.install()
        # Each installer exits 19 but still left a runnable binary, so the run passes.
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('installer failed', result.stderr)
        self.assertEqual(self.rc.read_bytes(), original)

    def test_install_that_leaves_agy_or_grok_not_runnable_is_reported(self):
        self.env['VENDOR_SKIP'] = 'agy grok'
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('not runnable after install: agy grok', result.stderr)

    def test_installs_once_and_ignores_vendor_binaries_through_legacy_symlink(self):
        for _ in range(2):
            result = self.install()
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.home / 'vendor-log').read_text().splitlines(),
                         ['claude', 'agy', 'grok'])
        for cli in ('claude', 'agent', 'cursor-agent', 'agy', '.new.tar.gz'):
            result = subprocess.run(['git', '-C', str(self.repo), 'check-ignore', 'arch/bin/' + cli],
                                    capture_output=True)
            self.assertEqual(result.returncode, 0, cli)
        (self.repo / 'arch/bin/.new.tar.gz').write_bytes(b'partial')
        status = subprocess.run(['git', '-C', str(self.repo), 'status', '--porcelain', '--', 'arch/bin'],
                                capture_output=True, text=True, check=True)
        self.assertEqual(status.stdout.strip(), '')
        result = subprocess.run(['git', '-C', str(self.repo), 'check-ignore', 'arch/bin/custom-helper'],
                                capture_output=True)
        self.assertEqual(result.returncode, 1)

    def test_cursor_is_not_installed_and_grok_goes_to_grok_bin(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("agent", (self.home / "vendor-log").read_text().splitlines())
        self.assertTrue((self.home / ".grok/bin/grok").exists())

    def test_present_grok_is_not_reinstalled(self):
        (self.bin / "grok").write_text("#!/bin/sh\nexit 0\n")
        (self.bin / "grok").chmod(0o700)
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("grok", (self.home / "vendor-log").read_text().splitlines())


if __name__ == '__main__':
    unittest.main()
