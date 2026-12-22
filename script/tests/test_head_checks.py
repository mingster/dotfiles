#!/usr/bin/env python3
"""head-checks.sh picks a step's heavy-gate weight from its checks line, not from the changed file names (#2812)."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent / 'lib'))
import asdf_pin  # noqa: E402

asdf_pin.pin()  # before any test sets HOME

SCRIPT = Path(__file__).resolve().parents[1]
# heavy-gate reads its sensors through this stub, so a log line means the step went through the gate.
READER = '''#!/usr/bin/env bash
printf '%s\\n' "$1" >> "$GATE_CALLS"
case "$1" in
  hardware) printf '12 8 1073741824\\n' ;;
  model) printf 'fixture\\n' ;;
  *) printf '0 90\\n' ;;
esac
'''


class GateWeightFromTemplate(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.repo = self.root / 'fixture'
        self.repo.mkdir()
        self.git('init', '-q')
        self.git('config', 'user.name', 'Fixture')
        self.git('config', 'user.email', 'fixture@example.invalid')
        (self.repo / 'base').write_text('base\n')
        self.git('add', '.')
        self.git('commit', '-qm', 'base')
        self.base = self.git('rev-parse', 'HEAD')
        self.git('update-ref', 'refs/remotes/origin/main', self.base)
        reader = self.root / 'reader'
        reader.write_text(READER)
        reader.chmod(0o755)
        self.calls = self.root / 'gate-calls'

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args], text=True,
                                       stderr=subprocess.DEVNULL).strip()

    def run_checks(self, line):
        (self.repo / 'web').mkdir()
        (self.repo / 'web/playwright.config.ts').write_text('export default {};\n')
        (self.repo / '.agents').mkdir()
        (self.repo / '.agents/head-checks.conf').write_text(line + '\n')
        self.git('add', '.')
        self.git('commit', '-qm', 'head')
        env = {k: v for k, v in os.environ.items()
               if k not in ('ORCA_DISPATCH_ID', 'ORCA_TERMINAL_HANDLE', 'HEAVY_GATE_DISPATCH_ID',
                            'HEAVY_GATE_TOKEN', 'HEAVY_GATE_CLASS', 'HEAVY_GATE_STATE_DIR')}
        env.update(HOME=str(self.root / 'home'), HEAVY_GATE_READER=str(self.root / 'reader'),
                   GATE_CALLS=str(self.calls), HEAVY_GATE_POLL_SECONDS='0.05', HEAD_CHECKS_SLOTS='1')
        return subprocess.run(['bash', str(SCRIPT / 'head-checks.sh'), '--repo', str(self.repo),
                               '--ref', 'HEAD', '--base', self.base],
                              env=env, text=True, capture_output=True, timeout=300)

    def test_changed_playwright_config_does_not_gate_a_light_step(self):
        result = self.run_checks("printf '%s\\n' {files}")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.calls.exists(), 'a light step went through heavy-gate')

    def test_playwright_step_is_still_gated(self):
        result = self.run_checks("printf 'playwright %s\\n' {files}")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.calls.exists(), 'a playwright step skipped heavy-gate')


if __name__ == '__main__':
    unittest.main()
