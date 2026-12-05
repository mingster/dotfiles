"""Fail a hook test module that leaves a file or directory in TMPDIR.

setUpModule points TMPDIR at a private empty directory. tearDownModule
fails when that directory is not empty, then removes it.
"""
import os
import shutil
import tempfile

_UNSET = object()
_sandbox = None
_saved_tmpdir = _UNSET
_saved_tempdir = None
_armed = False


def setUpModule():
    global _sandbox, _saved_tmpdir, _saved_tempdir, _armed
    if _armed:
        raise RuntimeError("tmpdir leak check is already active")
    saved_tmpdir = os.environ["TMPDIR"] if "TMPDIR" in os.environ else _UNSET
    saved_tempdir = tempfile.tempdir
    sandbox = tempfile.mkdtemp(prefix="hook-tmpdir-leak-")
    _sandbox = sandbox
    _saved_tmpdir = saved_tmpdir
    _saved_tempdir = saved_tempdir
    _armed = True
    os.environ["TMPDIR"] = sandbox
    tempfile.tempdir = None


def tearDownModule():
    global _sandbox, _saved_tmpdir, _saved_tempdir, _armed
    if not _armed:
        return
    sandbox = _sandbox
    saved_tmpdir = _saved_tmpdir
    saved_tempdir = _saved_tempdir
    _sandbox = None
    _saved_tmpdir = _UNSET
    _saved_tempdir = None
    _armed = False
    leftover = sorted(os.listdir(sandbox)) if sandbox and os.path.isdir(sandbox) else []
    if saved_tmpdir is _UNSET:
        os.environ.pop("TMPDIR", None)
    else:
        os.environ["TMPDIR"] = saved_tmpdir
    if sandbox and os.path.isdir(sandbox):
        shutil.rmtree(sandbox)
    tempfile.tempdir = saved_tempdir
    if leftover:
        shown = " ".join(leftover[:3])
        extra = "" if len(leftover) <= 3 else " ..."
        raise AssertionError("TMPDIR leak: %s%s" % (shown, extra))
