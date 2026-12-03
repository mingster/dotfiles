#!/usr/bin/env python3
"""Edit one key in an env file, in place, printing no value (#2083).

  set-env-key.py <file> <KEY> --replace-host <old> <new>
  set-env-key.py <file> <KEY> --replace-db <old> <new>
  set-env-key.py <file> <KEY> --quote

The key must appear exactly once as `KEY=<scheme>://...` (an `export ` prefix and quotes are kept), and the URL's
host must equal <old>. Only the host changes; user, password, port, path and every other line stay byte for byte.
--replace-db swaps the database name (the first path segment, before any `?`) the same way; <old> must be the
current name. Names match [A-Za-z0-9_]{1,63}.
--quote wraps the key's existing value in double quotes in place when it is unquoted and holds a space; already
quoted values are a no-op.
The file keeps its mode and owner. Output and errors name the file and the key, never a value.
The guard asks the owner before an agent runs this on a file in the credential folder.
"""
import os
import re
import sys
import tempfile

HOST = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?")
DB = re.compile(r"[A-Za-z0-9_]{1,63}")
KEY = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
USAGE = "usage: set-env-key.py <file> <KEY> (--replace-host|--replace-db <old> <new> | --quote)"


def fail(msg, code=1):
    print(f"set-env-key: {msg}", file=sys.stderr)
    sys.exit(code)


def atomic_write(path, st, lines):
    folder = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(dir=folder, prefix=".set-env-key.")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(b"\n".join(lines))
        if os.stat(tmp).st_uid != st.st_uid or os.stat(tmp).st_gid != st.st_gid:
            os.chown(tmp, st.st_uid, st.st_gid)
        os.chmod(tmp, st.st_mode & 0o7777)  # after chown, which clears setuid/setgid bits
        os.replace(tmp, path)
    except OSError as exc:
        os.unlink(tmp)
        fail(f"cannot write {path}: {exc.strerror}")


def main(argv):
    if len(argv) == 3 and argv[2] == "--quote":
        path, key, mode = argv
        old = new = None
    elif len(argv) == 5 and argv[2] in ("--replace-host", "--replace-db"):
        path, key, mode, old, new = argv
    else:
        fail(USAGE, 2)
    if not KEY.fullmatch(key):
        fail("the key must be a plain env name", 2)
    db = mode == "--replace-db"
    what = "database" if db else "host"
    if mode == "--replace-db":
        if not DB.fullmatch(old) or not DB.fullmatch(new):
            fail("each database name must match [A-Za-z0-9_]{1,63}", 2)
    elif mode == "--replace-host":
        if not HOST.fullmatch(old) or not HOST.fullmatch(new):
            fail("each host must be a plain host name or IPv4 address", 2)
    try:
        st = os.stat(path)
        with open(path, "rb") as f:
            lines = f.read().split(b"\n")
    except OSError as exc:
        fail(f"cannot read {path}: {exc.strerror}")

    named = re.compile(rb"^\s*(?:export\s+)?" + key.encode() + rb"=")
    hits = [i for i, line in enumerate(lines) if named.match(line)]
    if not hits:
        fail(f"{key} is not set in {path}")
    if len(hits) > 1:
        fail(f"{key} is set more than once in {path}")

    if mode == "--quote":
        line = lines[hits[0]]
        cr = b"\r" if line.endswith(b"\r") else b""
        body = line[:-1] if cr else line
        m = re.match(rb"^(\s*(?:export\s+)?" + key.encode() + rb"=)(.*)$", body, re.DOTALL)
        prefix, val = m.group(1), m.group(2)
        if len(val) >= 2 and ((val.startswith(b'"') and val.endswith(b'"')) or (val.startswith(b"'") and val.endswith(b"'"))):
            print(f"already quoted {key}")
            return
        if b" " not in val and b"\t" not in val:
            print(f"already quoted {key}")
            return
        escaped = val.replace(b"\\", b"\\\\").replace(b'"', b'\\"')
        lines[hits[0]] = prefix + b'"' + escaped + b'"' + cr
        atomic_write(path, st, lines)
        print(f"quoted {key}")
        return

    line_re = re.compile(rb"^(\s*(?:export\s+)?" + key.encode() + rb"=['\"]?[A-Za-z][A-Za-z0-9+.-]*://(?:[^/?#@'\"\s]*@)?)"
                         rb"([^:/?#'\"\s]*)(.*)$", re.DOTALL)
    m = line_re.match(lines[hits[0]])
    if not m:
        fail(f"{key} in {path} is not a URL")
    if db:
        d = re.match(rb"^(:[0-9]*)?(/)([^/?#'\"\s]*)(.*)$", m.group(3), re.DOTALL)
        if not d:
            fail(f"the {key} URL in {path} has no database name; nothing changed")
        if d.group(3).decode(errors="replace") != old:
            fail(f"the {key} database in {path} is not {old}; nothing changed")
        lines[hits[0]] = m.group(1) + m.group(2) + (d.group(1) or b"") + d.group(2) + new.encode() + d.group(4)
    else:
        if m.group(2).decode(errors="replace").lower() != old.lower():
            fail(f"the {key} host in {path} is not {old}; nothing changed")
        lines[hits[0]] = m.group(1) + new.encode() + m.group(3)

    atomic_write(path, st, lines)
    print(f"set-env-key: {key} {what} {old} -> {new} in {path}")


if __name__ == "__main__":
    main(sys.argv[1:])
