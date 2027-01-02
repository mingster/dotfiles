"""Behavior tests for TTY stdin guard in script/tune-worker-budgets.py (#3593)."""
import json
import os
from pathlib import Path
import pty
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
SCRIPT = REPO_ROOT / 'script' / 'tune-worker-budgets.py'
CHECK_STDIN = REPO_ROOT / 'script' / 'lib' / 'check-stdin-scripts.py'


class TuneWorkerBudgetsStdinGuard(unittest.TestCase):
    def test_input_dash_on_tty_exits_nonzero_without_hanging(self):
        master_fd, slave_fd = pty.openpty()
        try:
            proc = subprocess.run(
                [sys.executable, str(SCRIPT), '--input', '-'],
                stdin=slave_fd,
                capture_output=True,
                text=True,
                timeout=5,
                check=False,
            )
        finally:
            os.close(slave_fd)
            os.close(master_fd)

        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(proc.stdout, '')
        self.assertIn('tune-worker-budgets:', proc.stderr)
        self.assertIn('terminal', proc.stderr.lower())

    def test_input_dash_with_piped_json_parses_samples(self):
        payload = {'stage_budgets': {'S': {'Build': [9.0] * 20}}}
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), '--input', '-', '--json'],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)
        self.assertEqual(data['report']['stage_budgets']['S']['Build']['n'], 20)

    def test_input_file_path_succeeds_even_with_tty_stdin(self):
        payload = {'stage_budgets': {'S': {'Build': [9.0] * 20}}}
        with tempfile.TemporaryDirectory() as tmp:
            input_path = Path(tmp) / 'samples.json'
            input_path.write_text(json.dumps(payload), encoding='utf-8')
            master_fd, slave_fd = pty.openpty()
            try:
                proc = subprocess.run(
                    [sys.executable, str(SCRIPT), '--input', str(input_path), '--json'],
                    stdin=slave_fd,
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=False,
                )
            finally:
                os.close(slave_fd)
                os.close(master_fd)

        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)
        self.assertEqual(data['report']['stage_budgets']['S']['Build']['n'], 20)

    def test_check_stdin_scripts_reports_no_finding_for_tune_worker_budgets(self):
        proc = subprocess.run(
            [sys.executable, str(CHECK_STDIN), str(REPO_ROOT)],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        findings = [
            line for line in proc.stdout.splitlines()
            if 'script/tune-worker-budgets.py' in line
        ]
        self.assertEqual(findings, [], '\n'.join(findings))


if __name__ == '__main__':
    unittest.main()
