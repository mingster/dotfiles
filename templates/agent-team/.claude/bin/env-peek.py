#!/usr/bin/env python3
"""Look at a .env or secret file without printing a secret.

Usage:
  python3 "$HOME/.claude/bin/env-peek.py" <file> [KEY ...]   keys of a dotenv file, values masked
  python3 "$HOME/.claude/bin/env-peek.py" <file>             a non dotenv file (a key, a secrets/ file): its fingerprint

For each key it prints one of:
  KEY = <plain value>                 only for short values whose key name is not secret like
  KEY = <set, 64 chars, fp 1a2b3c4d>  a secret; equal fingerprints mean equal values
  KEY = postgres://***  (fp 1a2b3c4d) a value holding any of @ : ; ? # = &: only a known scheme shows
  KEY = ***  (fp 1a2b3c4d)            the same with no known scheme
  KEY = http://localhost:3000         only a local host URL from the allowlist in this script
  KEY = <empty> / <missing>

A file in the root owned credential folder cannot be opened, so the root owned gate prints its whole file
fingerprint instead (sudo asks Touch ID or the password): no per key lines there.

The fingerprint is the first 8 hex digits of a SHA-256 of the value: enough to tell
whether two copies match, useless for recovering the value.
"""
import hashlib
import os
import re
import subprocess
import sys

GATE = os.environ.get("SECRETS_GATE", "/opt/secrets-gate/secrets-gate")

SECRET_NAME = re.compile(
    r"(?i:SECRET|PASSW|TOKEN|KEY|PRIVATE|CRED|AUTH|SALT|SIGNING|WEBHOOK_ID|DSN)"
    r"|(?i:INIT(?:IAL(?:I[SZ]ATION)?)?[_.]*VEC)"
)
# An IV may be joined to any other letters (MERCHANTIV, AESIVHEX), so every "iv" counts as one unless a vowel of
# the same word follows it, as in LIVE, DRIVER or IVORY. Before a vowel it still counts when it starts the word
# (IVOUTPUT), follows a crypto word (AESIVUTF8) or precedes a technical word (MERCHANTIVUTF8).
# ORDINARY_IV lists the words these rules get wrong.
IV_NAME = re.compile(
    r"[Ii]v(?![aeiouy])|IV(?![AEIOUY](?![a-z]))"
    r"|(?i:(?<![A-Z])IV(?!Y|ORY|AN(?:TI)?(?![A-Z])))"
    r"|(?i:(?:HASH|AES|DES|CIPHER|CRYPTO|ENC(?:RYPT)?|CBC|GCM|CTR)IV)"
    r"|(?i:IV(?=ENC|ASCII|UTF|INPUT|INIT(?!Y)|OUT|OFFSET|ARRAY|UR[IL]|OLD|ALT))"
)
ORDINARY_IV_WORDS = ("DIV", "SUBDIV", "INDIV", "UNIV", "EQUIV", "XIV", "KYIV", "AVIV", "IVR", "IVF", "IVFFLAT", "IVFPQ",
                     "APIV[0-9]", "OPENAPIV[0-9]", "CLIV[0-9]", "UIV[0-9]", "GUIV[0-9]")
_UPPER = "|".join(ORDINARY_IV_WORDS)
_TITLE = "|".join(word.capitalize() for word in ORDINARY_IV_WORDS)
# Whole words only: PADDEDIV and paddedIV are not DIV, while headerDiv and divColor are.
ORDINARY_IV = re.compile(
    rf"(?<![A-Za-z])(?:{_UPPER})S?(?![A-Za-z])|(?:(?<![A-Za-z])(?:{_UPPER.lower()})|(?:{_TITLE}))s?(?![a-z])"
)
# A value with none of these characters is plain text; one with any of them may hold credentials.
PLAIN = re.compile(r"[^@:;?#=&]*")
SCHEMES = ("http", "https", "postgres", "postgresql", "mysql", "mariadb", "redis", "rediss",
           "mongodb", "mongodb+srv", "amqp", "amqps", "sqlserver")
# The only structured values shown in the clear: a local host with an optional port, nothing else.
SAFE_VALUE = re.compile(r"(?:%s)://(?:localhost|127\.0\.0\.1)(?::\d{1,5})?/?" % "|".join(map(re.escape, SCHEMES)))


def fp(value):
    return hashlib.sha256(value.encode()).hexdigest()[:8]


def is_secret_name(key):
    return bool(SECRET_NAME.search(key) or IV_NAME.search(ORDINARY_IV.sub("_", key)))


def show(key, value):
    if value is None:
        return "<missing>"
    if value == "":
        return "<empty>"
    if not PLAIN.fullmatch(value):
        if SAFE_VALUE.fullmatch(value):
            return value
        scheme = value.split("://", 1)[0] if "://" in value else ""
        return f"{scheme}://***  (fp {fp(value)})" if scheme in SCHEMES else f"***  (fp {fp(value)})"
    if is_secret_name(key) or len(value) > 60:
        return f"<set, {len(value)} chars, fp {fp(value)}>"
    return value


def parse(text):
    env = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^(?:export\s+)?([A-Za-z_][A-Za-z0-9_.]*)\s*=\s*(.*)$", line)
        if not m:
            continue
        key, value = m.group(1), m.group(2).strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        else:
            value = re.sub(r"\s+#.*$", "", value)
        env[key] = value
    return env


def via_gate(path):
    """The credential folder is root owned: ask the root owned gate for the fingerprint (Touch ID or password)."""
    if not os.access(GATE, os.X_OK):
        print(f"{path}: Permission denied")
        return 1
    return subprocess.run(["sudo", GATE, "fingerprint", path]).returncode


def main():
    if len(sys.argv) < 2 or sys.argv[1] in ("-h", "--help"):
        print(__doc__.strip())
        return 0
    path, keys = sys.argv[1], sys.argv[2:]
    try:
        raw = open(path, "rb").read()
    except PermissionError:
        return via_gate(path)
    except OSError as e:
        print(f"{path}: {e.strerror}")
        return 1
    try:
        text = raw.decode()
    except UnicodeDecodeError:
        text = None
    env = parse(text) if text is not None else {}
    if not env:
        print(f"{path}: not a dotenv file; {len(raw)} bytes, fp {hashlib.sha256(raw).hexdigest()[:8]}")
        return 0
    for key in keys or sorted(env):
        print(f"{key} = {show(key, env.get(key))}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
