"""Prints the order atomic_write calls chown and chmod when the owner differs (#2339).

Usage: set-env-key-order.py <set-env-key.py> <scratch dir>
"""
import importlib.machinery
import importlib.util
import os
import sys

loader = importlib.machinery.SourceFileLoader("sek", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("sek", loader))
loader.exec_module(mod)

calls = []
real_chmod = os.chmod


def fake_chown(*_args):
    calls.append("chown")


def spy_chmod(*args):
    calls.append("chmod")
    real_chmod(*args)


os.chown = fake_chown
os.chmod = spy_chmod

target = os.path.join(sys.argv[2], "order.env")
with open(target, "w") as f:
    f.write("A=1\n")
st = os.stat(target)
other = type("S", (), {"st_uid": st.st_uid + 1, "st_gid": st.st_gid, "st_mode": st.st_mode})()
mod.atomic_write(target, other, [b"A=1"])
print(" ".join(calls))
