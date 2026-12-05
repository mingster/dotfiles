"""A hook test module fails when it leaves a directory in TMPDIR."""
import importlib
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import tmpdir_leak

HERE = os.path.dirname(os.path.abspath(__file__))

WIRED = (
    "test_guard_bash",
    "test_team_gates",
    "test_worker_budget",
    "test_owner_decisions_stop",
    "test_strikes",
)


class TmpdirLeakTest(unittest.TestCase):
    def tearDown(self):
        tmpdir_leak.tearDownModule()

    def test_a_leaked_directory_fails_and_is_removed(self):
        before = os.environ.get("TMPDIR")
        before_tempdir = tempfile.tempdir
        tmpdir_leak.setUpModule()
        leaked = tempfile.mkdtemp(prefix="leaked-")
        name = os.path.basename(leaked)
        sandbox = os.environ["TMPDIR"]
        self.assertEqual(os.path.dirname(leaked), sandbox)
        with self.assertRaises(AssertionError) as caught:
            tmpdir_leak.tearDownModule()
        self.assertIn(name, str(caught.exception))
        self.assertFalse(os.path.isdir(sandbox))
        self.assertEqual(os.environ.get("TMPDIR"), before)
        self.assertEqual(tempfile.tempdir, before_tempdir)

    def test_a_removed_directory_leaves_tmpdir_empty(self):
        before = os.environ.get("TMPDIR")
        before_tempdir = tempfile.tempdir
        tmpdir_leak.setUpModule()
        path = tempfile.mkdtemp(prefix="kept-")
        sandbox = os.environ["TMPDIR"]
        shutil.rmtree(path)
        tmpdir_leak.tearDownModule()
        self.assertFalse(os.path.isdir(sandbox))
        self.assertEqual(os.environ.get("TMPDIR"), before)
        self.assertEqual(tempfile.tempdir, before_tempdir)

    def test_hook_modules_use_the_shared_check(self):
        for name in WIRED:
            module = importlib.import_module(name)
            self.assertIs(module.setUpModule, tmpdir_leak.setUpModule, name)
            self.assertIs(module.tearDownModule, tmpdir_leak.tearDownModule, name)

    def test_synced_guard_bash_imports_without_the_helper(self):
        lone = tempfile.mkdtemp(prefix="synced-guard-")
        try:
            shutil.copy(os.path.join(HERE, "test_guard_bash.py"), os.path.join(lone, "test_guard_bash.py"))
            env = dict(os.environ)
            env["PYTHONPATH"] = lone
            out = subprocess.run(
                [sys.executable, "-c",
                 "import test_guard_bash; test_guard_bash.setUpModule(); test_guard_bash.tearDownModule()"],
                cwd=lone, env=env, capture_output=True, text=True,
            )
            self.assertEqual(out.returncode, 0, out.stderr)
        finally:
            shutil.rmtree(lone)

    def test_a_cleanup_error_still_restores_tmpdir(self):
        before = os.environ.get("TMPDIR")
        before_tempdir = tempfile.tempdir
        tmpdir_leak.setUpModule()
        sandbox = os.environ["TMPDIR"]
        tempfile.tempdir = sandbox
        try:
            with mock.patch.object(tmpdir_leak.shutil, "rmtree", side_effect=PermissionError("blocked")):
                with self.assertRaises(PermissionError):
                    tmpdir_leak.tearDownModule()
            self.assertEqual(os.environ.get("TMPDIR"), before)
            self.assertEqual(tempfile.tempdir, before_tempdir)
        finally:
            if os.path.isdir(sandbox):
                shutil.rmtree(sandbox)

    def test_a_list_error_still_restores_tmpdir(self):
        before = os.environ.get("TMPDIR")
        before_tempdir = tempfile.tempdir
        tmpdir_leak.setUpModule()
        sandbox = os.environ["TMPDIR"]
        tempfile.tempdir = sandbox
        try:
            with mock.patch.object(tmpdir_leak.os, "listdir", side_effect=OSError("blocked")):
                with self.assertRaises(OSError):
                    tmpdir_leak.tearDownModule()
            self.assertEqual(os.environ.get("TMPDIR"), before)
            self.assertEqual(tempfile.tempdir, before_tempdir)
        finally:
            if os.path.isdir(sandbox):
                shutil.rmtree(sandbox)


if __name__ == "__main__":
    unittest.main()
