#!/usr/bin/env python3
"""Edit one key in an env file, in place, printing no value (#2083, #2339).

  set-env-key.py <file> <KEY> --replace-host <old> <new>
  set-env-key.py <file> <KEY> --replace-db <old> <new>
  set-env-key.py <file> <KEY> --quote

The key must appear exactly once as `KEY=<scheme>://...` (an `export ` prefix and quotes are kept), and the URL's
host must equal <old>. Only the host changes; user, password, port, path and every other line stay byte for byte.
--replace-db swaps the database name (the first path segment, before any `?`) the same way; <old> must be the
current name. Names match [A-Za-z0-9_]{1,63}.

--quote wraps an unquoted multi-word value in POSIX single quotes in place (export prefix, trailing spaces/tabs
and CRLF line endings stay byte for byte). After stripping trailing spaces and tabs from the bytes after KEY=,
rules R1 to R6 apply in order (first match wins):
  R1: starts with a single or double quoted token (escaped bytes allowed in double quotes), followed only by
      nothing or spaces/tabs and a # comment. No-op ("already quoted KEY", exit 0).
  R2: contains ' or " anywhere else. Refuse ("has mixed quoting", exit 1).
  R3: empty, or the part before any space/tab + # comment (with trailing spaces/tabs removed) holds no space or
      tab. No-op ("nothing to quote KEY", exit 0).
  R4: starts with a space or tab. Refuse ("starts with a space", exit 1).
  R5: several words and a space/tab + # comment. Refuse ("has a comment after an unquoted value", exit 1).
  R6: several words, no quote, no comment. Wrap raw bytes in single quotes ("quoted KEY", exit 0).

The file keeps its mode and owner. Output and errors name the file and the key, never a value.
The guard asks the owner before an agent runs this on a file in the credential folder.
"""
import contextlib
import os
import re
import sys
import tempfile

HOST = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?")
DB = re.compile(r"[A-Za-z0-9_]{1,63}")
KEY = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
QUOTED_TOKEN = re.compile(rb"^(?:'[^']*'|\"(?:[^\"\\]|\\.)*\")", re.DOTALL)
TRAILING_COMMENT = re.compile(rb"^[ \t]+#.*$", re.DOTALL)
INLINE_COMMENT = re.compile(rb"[ \t]#.*$", re.DOTALL)
USAGE = "usage: set-env-key.py <file> <KEY> (--replace-host|--replace-db <old> <new> | --quote)"


def fail(msg, code=1):
    print(f"set-env-key: {msg}", file=sys.stderr)
    sys.exit(code)


def atomic_write(path, st, lines):
    folder = os.path.dirname(os.path.abspath(path))
    fd = None
    tmp = None
    try:
        fd, tmp = tempfile.mkstemp(dir=folder, prefix=".set-env-key.")
        f = os.fdopen(fd, "wb")
        fd = None
        with f:
            f.write(b"\n".join(lines))
        tmp_st = os.stat(tmp)
        if tmp_st.st_uid != st.st_uid or tmp_st.st_gid != st.st_gid:
            os.chown(tmp, st.st_uid, st.st_gid)
        os.chmod(tmp, st.st_mode & 0o7777)
        os.replace(tmp, path)
    except OSError as exc:
        if fd is not None:
            with contextlib.suppress(OSError):
                os.close(fd)
        if tmp is not None:
            with contextlib.suppress(OSError):
                os.unlink(tmp)
        fail(f"cannot write {path}: {exc.strerror or exc}")


def quote_line(key, path, line):
    cr = b"\r" if line.endswith(b"\r") else b""
    body = line[:-1] if cr else line
    m = re.match(rb"^(\s*(?:export\s+)?" + key.encode() + rb"=)(.*)$", body, re.DOTALL)
    prefix, tail = m.group(1), m.group(2)
    value = tail.rstrip(b" \t")
    trailing = tail[len(value):]

    qm = QUOTED_TOKEN.match(value)
    if qm:
        rest = value[qm.end():]
        if rest == b"" or TRAILING_COMMENT.fullmatch(rest):
            return None, f"already quoted {key}"

    if b"'" in value or b'"' in value:
        fail(f"{key} in {path} has mixed quoting; nothing changed")

    cm = INLINE_COMMENT.search(value)
    before_comment = value[:cm.start()].rstrip(b" \t") if cm else value
    if not before_comment or (b" " not in before_comment and b"\t" not in before_comment):
        return None, f"nothing to quote {key}"

    if value.startswith((b" ", b"\t")):
        fail(f"{key} in {path} starts with a space; nothing changed")

    if cm is not None:
        fail(f"{key} in {path} has a comment after an unquoted value; nothing changed")

    return prefix + b"'" + value + b"'" + trailing + cr, f"quoted {key}"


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
        fail(f"cannot read {path}: {exc.strerror or exc}")

    named = re.compile(rb"^\s*(?:export\s+)?" + key.encode() + rb"=")
    hits = [i for i, line in enumerate(lines) if named.match(line)]
    if not hits:
        fail(f"{key} is not set in {path}")
    if len(hits) > 1:
        fail(f"{key} is set more than once in {path}")

    if mode == "--quote":
        updated, msg = quote_line(key, path, lines[hits[0]])
        if updated is not None:
            lines[hits[0]] = updated
            atomic_write(path, st, lines)
        print(msg)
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
