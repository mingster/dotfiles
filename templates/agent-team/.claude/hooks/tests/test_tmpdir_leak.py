"""A hook test module fails when it leaves a directory in TMPDIR."""
import importlib
import os
import shutil
import tempfile
import unittest

import tmpdir_leak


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


if __name__ == "__main__":
    unittest.main()
