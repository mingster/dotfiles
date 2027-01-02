#!/usr/bin/env python3
"""PreToolUse guard for Bash and file edit tools, from the shared agent team template.

Blocks these kinds of accident:

1. Running a raw deploy script that only the pipeline wrapper may run. The check
   looks at the program a command segment executes, so `git add bin/deploy-win.sh`,
   `grep x bin/deploy-win.sh` or editing the script are allowed; `./bin/deploy-win.sh`,
   `bash bin/deploy-win.sh` or `FOO=1 sh -c "bin/deploy-win.sh"` are not.
2. Printing a secret into the session log: reading `.env` files, `secrets/`, key
   files, or echoing secret environment variables. Use `python3 "$HOME/.claude/bin/env-peek.py"`
   to check a value without printing it. One edit asks instead of denying (#2083): the whole command
   `~/dotfiles/script/set-env-key.py <file> <KEY> --replace-host|--replace-db <old> <new>`, or a command matching a
   `secrets_edit_ask` pattern in guard-config.json. It swaps one URL host or database name in place and prints no value.
   A `secrets_edit_ask` pattern found inside a larger command is denied.
3. A PayPal API call other than GET and the token request.
4. Risky production commands without the owner's go (`check_risky`): a push to a
   configured stage or production branch, any force push, promote/rollback/apply
   scripts, schema overrides, and ssh, scp, sftp or rsync to a configured
   production host beyond a read-only allowlist. release-manager may push the
   production branch with no owner go only after `git fetch origin main` in the
   project whose guard config loaded, when
   `refs/remotes/origin/main:docs/agents/deploy-facts.md` has exactly one
   unindented `Production data: production holds only test data` line outside a
   code fence or HTML comment, and no line says a real or live store exists. A
   failed fetch, a `cd`, `pushd`, `git -C`, `--git-dir`, `--work-tree`, `GIT_*`
   env, `-c`, or a URL remote aimed at another repo keeps the go. A force push
   stays gated. Project values are loaded from
   `<project>/.claude/hooks/guard-config.json` (defaulting to empty when absent).
5. Copying, linking, or writing `.env` / `.env.*` files in linked agent worktrees
   (`check_worktree_env`), unless listed in `worktree_env_allow`.
6. Editing template-managed agent team files directly inside an adopted project
   outside `dotfiles` when `AGENT_TEAM_SYNC` is not `1`.
7. Running Playwright or production builds outside the shared heavy job gate, or type checks outside measure mode.
   Gate wrappers execute their children outside PreToolUse, so no environment
   escape hatch is needed. A line inside a quoted heredoc that Python, Node, Perl, Ruby or PHP
   reads is data to the type check rule.
8. Feeding commands to a shell or interpreter where the guard cannot read them
   (`check_indirection`): a shell reading a pipe, here-string or heredoc, `bash -c "$(...)"`,
   or `python3 -c` / `perl -e` / `node -e` code that starts a process.
9. A glob, brace, variable or substitution that can build a path under an exact_only script
   directory or a credential directory, and `find -exec`, `find -execdir` or `xargs` that
   search one of those directories (`check_hidden_script_paths`). `$?`, `$#`, `$$`, `$!`,
   `$-` and `$0` are never path expansions. Another variable counts only in a path word.

Anything it cannot parse is let through: the deny rules in settings.json are the
backstop. Exit 0 always; a block is a JSON permissionDecision of "deny", and the credential edit above is "ask".
"""
from __future__ import annotations

import datetime
import fnmatch
import functools
import glob
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time

# Project configuration loaded at startup from <project>/.claude/hooks/guard-config.json.
BLOCKED_SCRIPTS: set[str] = set()
PRODUCTION_HOSTS: set[str] = set()
BACKSTOP_HOSTS: set[str] = set()
PRODUCTION_HOSTS_ERROR: str | None = None
STAGE_BRANCHES: list[str] = []
PRODUCTION_BRANCHES: list[str] = []
STAGE_BRANCH_COMPONENTS: dict[str, str] = {}
PROMOTE_RULES: dict[str, dict] = {
    "deploy-stage.sh": {"free_stages": {"local", "staging", "status"}, "component": 1, "sha": 2}
}
ROLLBACK_SCRIPTS: set[str] = {"rollback-production.sh"}
APPLY_SCRIPTS: set[str] = {"apply-production-sql.sh", "set-production-secret.sh", "run-production-data-step.sh"}
# The one apply script that skips the approval before the go-live date (UTC, ISO) in guard-config.json
# `pre_go_live_secrets.until`. The script itself refuses to overwrite an existing key.
PRE_GO_LIVE_SCRIPT = "set-production-secret.sh"
PRE_GO_LIVE_UNTIL: str | None = None
# `pre_go_live_host.until` (ISO date, compared with today in Asia/Taipei): the `host` approval is waived before
# it. Absent or malformed means no waiver. The same date also waives approval for the promote and rollback
# scripts and the SCHEMA_APPROVED schema check. Nothing else is waived: a hand push to a production branch,
# force push, deletion, the apply scripts and credential writes keep their gates.
PRE_GO_LIVE_HOST_UNTIL: str | None = None


def pre_go_live_command(script_args):
    """Only `<sha> --host prod-1 STORE_DOCUMENTS_<NAME>`, `<sha> --host prod-1 LINE_EGRESS_IP` or a `--copy-to-standby` run skips the approval."""
    rest = script_args[1:]
    if "--copy-to-standby" in rest:
        return True
    if rest[:2] != ["--host", "prod-1"]:
        return False
    return len(rest) == 3 and re.fullmatch(r"STORE_DOCUMENTS_[A-Z0-9_]+|LINE_EGRESS_IP", rest[2]) is not None
SCHEMA_OVERRIDE: str = "SCHEMA_APPROVED"
APPROVAL_NAMESPACE: str = ""
APPROVAL_FILE_OVERRIDE: str = ""
SIGN_IN_SCRIPT: str | None = None
SECRETS_DIR_EXCEPTIONS: list[str] = []
EXACT_ONLY_SCRIPTS: list[str] = []
SECRETS_DIR_RELPATHS: list[str] = []
FORCE_PUSH_BRANCHES: list[str] = ["main"]
SECRETS_STDIN_OK: list[re.Pattern] = []
SECRETS_EDIT_ASK: list[re.Pattern] = []
WORKTREE_ENV_ALLOW: list[str] = []
HOST_DEPLOY_PATTERNS: dict[str, list[re.Pattern]] = {}
PROMOTE_STEPS: dict | None = None
CONFIG_LOADED_FROM: str | None = None
GRILL_APPROVERS: set[str] = set()
ELON_CAN_APPROVE_PROMOTE: bool = False

DEFAULT_SECRETS_DIR_PATTERN = r"(?:^|[/\s='\"<(])secrets(?:/|$|[\s'\"\)])"
SECRETS_DIR = re.compile(DEFAULT_SECRETS_DIR_PATTERN, re.IGNORECASE)
SECRETS_WRITE_REDIRECT = re.compile(r">>?\s*\S*secrets/\S*", re.IGNORECASE)

SECRET_FILE = re.compile(
    r"(^|[/=])("
    r"\.env(\.(?!example$|sample$|template$|dist$)[A-Za-z0-9_.-]+)?"
    r"|(?<=/)[^/\s]+\.env"
    r"|[^/\s]*\.(p8|pem|p12|pfx|key|keystore|jks)"
    r"|secrets/[^\s]*"
    r"|secrets"
    r"|id_(rsa|ed25519|ecdsa)"
    r")$"
)
# The owner's approval signing secret sits beside the approval file (`~/.config/<namespace>/approval-secret`).
# Named distinctly from SECRET_FILE above, which matches env and key files.
APPROVAL_SECRET_PATH = re.compile(r"\.config/[^/\s'\"]+/approval-secret")
APPROVAL_SECRET_BARE = re.compile(r"(?:^|[/=])approval-secret$")
APPROVAL_SECRET_ENV = "AGENT_APPROVAL_SECRET"
SECRETS_NONREAD = {"ls", "stat", "test", "[", "[[", "mkdir", "chmod", "chown", "touch", "rm", "rmdir", "pwd"}
SECRETS_COPIERS = {"cp", "mv", "ln", "rsync", "scp", "install"}
SECRET_VAR = re.compile(r"SECRET|PASSW|TOKEN|KEY|PRIVATE|CRED|DATABASE_URL|_RO_URL|DSN|AUTH", re.I)

READERS = {
    "cat", "less", "more", "head", "tail", "bat", "batcat", "strings", "xxd", "od",
    "hexdump", "base64", "nl", "tac", "sort", "uniq", "jq", "yq", "awk", "gawk",
    "cut", "diff", "column", "pr", "fold", "paste", "openssl", "plutil",
}
GREPS = {"grep", "egrep", "fgrep", "rg", "ag", "ack"}
QUIET_GREP_FLAGS = re.compile(r"^-(-count|-quiet|-silent|-files-with(out)?-match(es)?|[A-Za-z]*[qclL][A-Za-z]*)$")
SHELLS = {"bash", "sh", "zsh", "fish", "dash", "ksh"}
WRAPPERS = {"sudo", "nohup", "time", "command", "exec", "nice", "caffeinate", "stdbuf"}
ENV_ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")

ENV_PEEK = 'python3 "$HOME/.claude/bin/env-peek.py" <file> [KEY ...]'

APPROVAL_TTL = 30 * 60
MERGE_TTL_MAX = 24 * 60 * 60  # `merge <hours>` opens an admin merge window of up to 24 hours
HOST_TTL_MAX = 336 * 60 * 60  # `host <hours>` opens a host access window of up to 14 days
SCOPE_TTL_MAX = {"merge": MERGE_TTL_MAX, "host": HOST_TTL_MAX}
APPROVE = "bin/owner-approve.sh"
EDIT_TOOLS = {"Write", "Edit", "MultiEdit", "NotebookEdit"}
VIEWERS = {"cat", "less", "more", "head", "tail", "bat", "nl", "wc", "ls", "stat", "file", "diff",
           "jq", "test", "[", "shellcheck", "shasum", "sha256sum"} | GREPS
SCRIPT_NAME = re.compile(r"owner-approve(?![A-Za-z0-9_-])")
GIT_RUNS_PROGRAMS = {"filter-branch", "rebase", "bisect", "submodule", "difftool", "mergetool", "config", "alias"}
GIT_READ_ONLY = {"log", "diff", "show", "blame", "status", "grep", "ls-files", "cat-file", "shortlog"}
GH_RUNS_PROGRAMS = {"alias", "extension", "ext"}
TEXT_FLAGS = {"-m", "--message", "-b", "--body", "-t", "--title", "--subject", "--spec", "--question",
              "--reason", "--comment", "--description", "-f", "-F", "--field", "--raw-field"}
SSH_OPTS_WITH_ARG = set("BbcDEeFIiJLlmOoPpQRSWw")
SCP_OPTS_WITH_ARG = set("cDFiJlLoPSX")
SFTP_OPTS_WITH_ARG = set("BbDcFiJlLoPRSXs")
RSYNC_OPTS_WITH_ARG = set("eBfMT@")
SSH_ALLOWED_OPTIONS = {"batchmode": r"yes|no", "connecttimeout": r"[0-9]+",
                       "serveraliveinterval": r"[0-9]+", "serveralivecountmax": r"[0-9]+"}
SSH_REFUSED_FLAGS = {"ssh": set("FJS"), "scp": set("FJSD"), "sftp": set("FJSD")}
GIT_SSH_ENV = re.compile(r"^(GIT_SSH|GIT_SSH_COMMAND|GIT_PROXY_COMMAND)=")

_P, _U, _N = r"/[A-Za-z0-9._/@+-]*", r"[A-Za-z0-9@._-]+", r"[0-9]+"
# guard-config.json `remote_read_only` replaces this list.
# `remote_read_only_commands` adds command names, with or without arguments, and never replaces it.
DEFAULT_REMOTE_READ_ONLY = REMOTE_READ_ONLY = [re.compile(p) for p in (
    "true", "uptime", "free( -[hm])?", "df( -h)?", "cat /etc/os-release", "pg_lsclusters",
    "pm2 (status|ls|list|jlist)", f"pm2 logs {_U} --nostream( --lines {_N})?",
    f"systemctl status {_U}", f"journalctl -u {_U} -n {_N} --no-pager",
    f"readlink {_P}", f"ls -la {_P}", f"tail -n {_N} {_P}", f"test -s {_P}",
    r'pgrep -fa "[A-Za-z0-9 ._/|\[\]-]+"',
    f"curl -fsS http://localhost(:{_N})?{_P}",
    f"tail -n {_N}", f"tail -{_N}", f"head -n {_N}", "grep (-[iv] )?[A-Za-z0-9._-]+", "wc -l",
)]

CANONICAL_ROLES = {
    "elon.md",
    "architect-pm.md",
    "fullstack-dev.md",
    "qa-sdet.md",
    "secops-finops.md",
    "release-manager.md",
    "sales-marketing.md",
    "ux-uat.md",
    "support-csm.md",
    "muggle.md",
}
TEMPLATE_HOOKS = {"guard-bash.py", "strikes.py", "worker-budget.py", "session-start.md"}
TEMPLATE_BINS = {"env-peek.py", "state-of-play.sh"}
TEMPLATE_DOCS = {
    "team.md",
    "elon-dispatch.md",
    "release-manager-work.md",
    "coordinator-operations.md",
    "engineering-integration.md",
    "architect-pm-work.md",
    "qa-sdet-execution.md",
    "persistent-memory-protocol.md",
    "pstack-attribution.md",
}
TIER2_SKILLS = {"ceo", "deploy", "elon", "poteto-mode", "team-audit"}

GATE_CWD = None
RAW_COMMAND = ""
CODE_COMMAND = ""  # RAW_COMMAND without the quoted text sink heredocs: what an interpreter on stdin could run
HOOK_INPUT: dict = {}
EDIT_ASK = ""  # set when the whole command is an approvable credential edit (#2083)


def deny(reason):
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": reason,
        }
    }))
    sys.exit(0)


def ask(reason):
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "ask",
            "permissionDecisionReason": reason,
        }
    }))
    sys.exit(0)


def find_guard_config(start_dir):
    env_cfg = os.environ.get("GUARD_CONFIG")
    if env_cfg and os.path.isfile(env_cfg):
        return env_cfg
    cur = os.path.abspath(start_dir or os.getcwd())
    while True:
        candidate = os.path.join(cur, ".claude", "hooks", "guard-config.json")
        if os.path.isfile(candidate):
            return candidate
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return None


def load_guard_config(start_dir):
    global BLOCKED_SCRIPTS, PRODUCTION_HOSTS, PRODUCTION_HOSTS_ERROR, BACKSTOP_HOSTS
    global STAGE_BRANCHES, PRODUCTION_BRANCHES, STAGE_BRANCH_COMPONENTS, PROMOTE_RULES, ROLLBACK_SCRIPTS
    global APPLY_SCRIPTS, SCHEMA_OVERRIDE, APPROVAL_NAMESPACE, APPROVAL_FILE_OVERRIDE
    global SIGN_IN_SCRIPT, SECRETS_STDIN_OK, SECRETS_EDIT_ASK, WORKTREE_ENV_ALLOW, SECRETS_DIR, SECRETS_WRITE_REDIRECT
    global CONFIG_LOADED_FROM, HOST_DEPLOY_PATTERNS, REMOTE_READ_ONLY, SECRETS_DIR_EXCEPTIONS, FORCE_PUSH_BRANCHES
    global EXACT_ONLY_SCRIPTS, SECRETS_DIR_RELPATHS, GRILL_APPROVERS, PROMOTE_STEPS, PRE_GO_LIVE_UNTIL, PRE_GO_LIVE_HOST_UNTIL
    global ELON_CAN_APPROVE_PROMOTE

    BLOCKED_SCRIPTS = set()
    GRILL_APPROVERS = set()
    ELON_CAN_APPROVE_PROMOTE = False
    PRODUCTION_HOSTS = set()
    BACKSTOP_HOSTS = set()
    PRODUCTION_HOSTS_ERROR = None
    STAGE_BRANCHES = []
    PRODUCTION_BRANCHES = []
    STAGE_BRANCH_COMPONENTS = {}
    PROMOTE_RULES = {
        "deploy-stage.sh": {"free_stages": {"local", "staging", "status"}, "component": 1, "sha": 2}
    }
    ROLLBACK_SCRIPTS = {"rollback-production.sh"}
    APPLY_SCRIPTS = {"apply-production-sql.sh", "set-production-secret.sh", "run-production-data-step.sh"}
    PRE_GO_LIVE_UNTIL = None
    PRE_GO_LIVE_HOST_UNTIL = None
    SCHEMA_OVERRIDE = "SCHEMA_APPROVED"
    APPROVAL_NAMESPACE = ""
    APPROVAL_FILE_OVERRIDE = os.environ.get("GUARD_APPROVAL_FILE") or ""
    SIGN_IN_SCRIPT = None
    SECRETS_DIR_EXCEPTIONS = []
    EXACT_ONLY_SCRIPTS = []
    SECRETS_DIR_RELPATHS = []
    FORCE_PUSH_BRANCHES = ["main"]
    SECRETS_STDIN_OK = []
    SECRETS_EDIT_ASK = []
    WORKTREE_ENV_ALLOW = []
    HOST_DEPLOY_PATTERNS = {}
    PROMOTE_STEPS = None
    REMOTE_READ_ONLY = DEFAULT_REMOTE_READ_ONLY
    SECRETS_DIR = re.compile(DEFAULT_SECRETS_DIR_PATTERN, re.IGNORECASE)
    SECRETS_WRITE_REDIRECT = re.compile(r">>?\s*\S*secrets/\S*", re.IGNORECASE)
    CONFIG_LOADED_FROM = None

    cfg_path = find_guard_config(start_dir)
    cfg = {}
    if cfg_path:
        CONFIG_LOADED_FROM = os.path.dirname(os.path.dirname(os.path.dirname(cfg_path)))
        try:
            with open(cfg_path, encoding="utf-8") as f:
                loaded = json.load(f)
            if isinstance(loaded, dict):
                cfg = loaded
            else:
                print(f"guard-bash.py: {cfg_path}: expected JSON object, got {type(loaded).__name__}; ignoring", file=sys.stderr)
        except Exception as e:
            PRODUCTION_HOSTS_ERROR = f"{cfg_path} is unreadable ({type(e).__name__})"
            print(f"guard-bash.py: {cfg_path}: {type(e).__name__}; ignoring", file=sys.stderr)

    def cfg_expect(key, expected_types, type_label):
        if key not in cfg or cfg[key] is None:
            return None
        val = cfg[key]
        if not isinstance(val, expected_types):
            print(f"guard-bash.py: {cfg_path}: ignoring '{key}' (expected {type_label}, got {type(val).__name__})", file=sys.stderr)
            return None
        return val

    hosts_env = os.environ.get("GUARD_PRODUCTION_HOSTS")
    if hosts_env:
        try:
            with open(hosts_env, encoding="utf-8") as f:
                for ln in f.read().splitlines():
                    h = ln.split("#", 1)[0].strip().lower()
                    if h:
                        PRODUCTION_HOSTS.add(h)
        except Exception as e:
            PRODUCTION_HOSTS_ERROR = f"{hosts_env} is missing or unreadable ({type(e).__name__})"

    for h in cfg_expect("production_hosts", list, "list") or []:
        if isinstance(h, str) and h.strip():
            PRODUCTION_HOSTS.add(h.strip().lower())

    # Hosts that are not ssh destinations the guard reads as production, but that a command naming them
    # (the backstop below) still needs `host` for, such as an artifact store the deploy pulls from.
    for h in cfg_expect("backstop_hosts", list, "list") or []:
        if isinstance(h, str) and h.strip():
            BACKSTOP_HOSTS.add(h.strip().lower())

    for key in ("stage_branches", "production_branches"):
        val = cfg_expect(key, (list, dict), "list or object")
        if isinstance(val, dict):
            for br, comp in val.items():
                if br not in STAGE_BRANCHES:
                    STAGE_BRANCHES.append(br)
                if isinstance(comp, str):
                    STAGE_BRANCH_COMPONENTS[br] = comp
                if key == "production_branches" and isinstance(br, str) and br.strip() and br.strip() not in PRODUCTION_BRANCHES:
                    PRODUCTION_BRANCHES.append(br.strip())
        elif isinstance(val, list):
            for br in val:
                if isinstance(br, str) and br.strip() and br.strip() not in STAGE_BRANCHES:
                    STAGE_BRANCHES.append(br.strip())
                if key == "production_branches" and isinstance(br, str) and br.strip() and br.strip() not in PRODUCTION_BRANCHES:
                    PRODUCTION_BRANCHES.append(br.strip())

    raw_promote = cfg_expect("promote_scripts", (list, dict), "list or object")
    if isinstance(raw_promote, dict):
        for name, rule in raw_promote.items():
            base = os.path.basename(name)
            if isinstance(rule, dict):
                raw_free = rule.get("free_stages")
                free_stages = {s for s in raw_free if isinstance(s, str)} if isinstance(raw_free, list) else set()
                PROMOTE_RULES[base] = {
                    "free_stages": free_stages,
                    "component": rule.get("component"),
                    "sha": rule.get("sha", 0),
                }
            else:
                PROMOTE_RULES[base] = {"free_stages": set(), "component": None, "sha": 0}
    elif isinstance(raw_promote, list):
        for item in raw_promote:
            if isinstance(item, str) and item.strip():
                base = os.path.basename(item.strip())
                if base not in PROMOTE_RULES:
                    PROMOTE_RULES[base] = {"free_stages": set(), "component": None, "sha": 0}

    for item in cfg_expect("rollback_scripts", list, "list") or []:
        if isinstance(item, str) and item.strip():
            ROLLBACK_SCRIPTS.add(os.path.basename(item.strip()))

    for item in cfg_expect("apply_scripts", list, "list") or []:
        if isinstance(item, str) and item.strip():
            APPLY_SCRIPTS.add(os.path.basename(item.strip()))

    raw_go_live = cfg_expect("pre_go_live_secrets", dict, "object")
    until = (raw_go_live or {}).get("until")
    if isinstance(until, str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}", until):
        PRE_GO_LIVE_UNTIL = until

    raw_host_go_live = cfg_expect("pre_go_live_host", dict, "object")
    host_until = (raw_host_go_live or {}).get("until")
    if isinstance(host_until, str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}", host_until):
        PRE_GO_LIVE_HOST_UNTIL = host_until

    raw_schema = cfg_expect("schema_override", str, "string")
    if raw_schema and raw_schema.strip():
        SCHEMA_OVERRIDE = raw_schema.strip()

    raw_ns = cfg_expect("approval_namespace", str, "string")
    if raw_ns and raw_ns.strip():
        APPROVAL_NAMESPACE = raw_ns.strip()

    raw_app_file = cfg_expect("approval_file", str, "string")
    if raw_app_file and raw_app_file.strip():
        APPROVAL_FILE_OVERRIDE = os.path.expanduser(raw_app_file.strip())

    for item in cfg_expect("blocked_scripts", list, "list") or []:
        if isinstance(item, str) and item.strip():
            BLOCKED_SCRIPTS.add(os.path.basename(item.strip()))

    raw_secrets_dir = cfg_expect("secrets_dir", (str, list), "string or list")
    extra_dirs = []
    if isinstance(raw_secrets_dir, str) and raw_secrets_dir.strip():
        extra_dirs.append(raw_secrets_dir.strip().strip("/"))
    elif isinstance(raw_secrets_dir, list):
        for d in raw_secrets_dir:
            if isinstance(d, str) and d.strip():
                extra_dirs.append(d.strip().strip("/"))
    SECRETS_DIR_RELPATHS = list(extra_dirs)
    if extra_dirs:
        escaped = [re.escape(d) for d in extra_dirs]
        dir_union = "|".join([DEFAULT_SECRETS_DIR_PATTERN] + [rf"(?:^|[/\s='\"<(])(?:{e})(?:/|$|[\s'\"\)])" for e in escaped])
        SECRETS_DIR = re.compile(dir_union, re.IGNORECASE)
        redir_union = "|".join(["secrets/"] + [rf"{e}/?" for e in escaped])
        SECRETS_WRITE_REDIRECT = re.compile(rf">>?\s*\S*(?:{redir_union})\S*", re.IGNORECASE)

    raw_sign_in = cfg_expect("sign_in_script", str, "string")
    if raw_sign_in and raw_sign_in.strip():
        SIGN_IN_SCRIPT = raw_sign_in.strip()

    # Sentences naming the scripts that may read the secrets dir, shown in its deny in place of the sign in one.
    for item in cfg_expect("secrets_dir_exceptions", list, "list") or []:
        if isinstance(item, str) and item.strip():
            SECRETS_DIR_EXCEPTIONS.append(item.strip())

    # Repo relative scripts that look in the secrets dir themselves and print no value. Each runs only as
    # the whole command (check_exact_only_scripts). Drop a NUL, or any entry whose path cannot be resolved.
    # Resolving that entry later raises, and main() then allows every Bash command.
    for item in cfg_expect("exact_only_scripts", list, "list") or []:
        if not isinstance(item, str):
            continue
        rel = item.strip()
        if not rel or "\0" in rel:
            continue
        try:
            rel = os.path.normpath(rel)
            if CONFIG_LOADED_FROM:
                os.path.realpath(rel if os.path.isabs(rel) else os.path.join(CONFIG_LOADED_FROM, rel))
        except Exception:
            continue
        EXACT_ONLY_SCRIPTS.append(rel)

    # Branch globs a force push needs the owner's `force-push <branch>` for; ["*"] guards every branch.
    # Config only adds: `main` stays guarded whatever the list says.
    for b in cfg_expect("force_push_branches", list, "list") or []:
        if isinstance(b, str) and b.strip() and b.strip() not in FORCE_PUSH_BRANCHES:
            FORCE_PUSH_BRANCHES.append(b.strip())

    for pat in cfg_expect("secrets_stdin_ok", list, "list") or []:
        if isinstance(pat, str) and pat.strip():
            try:
                SECRETS_STDIN_OK.append(re.compile(pat))
            except re.error:
                pass

    # Whole commands that edit a credential file through a fixed root action and print no value (#2083): ask.
    for pat in cfg_expect("secrets_edit_ask", list, "list") or []:
        if isinstance(pat, str) and pat.strip():
            try:
                SECRETS_EDIT_ASK.append(re.compile(pat))
            except re.error:
                pass

    for item in cfg_expect("worktree_env_allow", list, "list") or []:
        if isinstance(item, str) and item.strip():
            WORKTREE_ENV_ALLOW.append(item.strip())

    # ssh target -> the exact remote commands the promote and rollback scripts send. SHA40 stands for the
    # release sha: such a command needs `promote <sha>` or `rollback <sha>` for that sha.
    for target, cmds in (cfg_expect("host_deploy_commands", dict, "object") or {}).items():
        if isinstance(cmds, list):
            HOST_DEPLOY_PATTERNS[target.strip().lower()] = [
                re.compile(re.escape(c).replace("SHA40", "(?P<sha>[0-9a-f]{40})"))
                for c in cmds if isinstance(c, str) and c.strip()]

    # Read-only inspection and Prisma client regeneration a promote approval covers on the release host.
    # app_dir is the app checkout; read_hosts may be inspected, write_hosts may also regenerate the client.
    steps = cfg_expect("promote_host_steps", dict, "object")
    if steps and isinstance(steps.get("app_dir"), str) and re.fullmatch(r"/[A-Za-z0-9._/-]*[A-Za-z0-9_]", steps["app_dir"]) \
            and ".." not in steps["app_dir"].split("/"):
        names = lambda key: {h.strip().lower() for h in steps.get(key) or [] if isinstance(h, str) and h.strip()}
        write_hosts = names("write_hosts")
        PROMOTE_STEPS = {"app": steps["app_dir"], "read_hosts": names("read_hosts") | write_hosts,
                         "write_hosts": write_hosts}

    raw_read_only = cfg_expect("remote_read_only", list, "list")
    if raw_read_only is not None:
        REMOTE_READ_ONLY = []
        for pat in raw_read_only:
            if isinstance(pat, str) and pat.strip():
                try:
                    REMOTE_READ_ONLY.append(re.compile(pat))
                except re.error:
                    pass
    else:
        REMOTE_READ_ONLY = list(DEFAULT_REMOTE_READ_ONLY)
    for name in cfg_expect("remote_read_only_commands", list, "list") or []:
        if isinstance(name, str) and name.strip() and not any(ch.isspace() for ch in name):
            REMOTE_READ_ONLY.append(re.compile(re.escape(name.strip()) + r"(?: .*)?"))
    for login in cfg_expect("grill_approvers", list, "list") or []:
        if isinstance(login, str) and login.strip():
            GRILL_APPROVERS.add(login.strip().lower())
    ELON_CAN_APPROVE_PROMOTE = cfg_expect("elon_can_approve_promote", bool, "boolean") is True


KEYWORD_BREAK = re.compile(r"(?:do|then|else|elif|!|time(?:[ \t]+-p)?)(?=[\s;&|(){]|\Z)")
_COMMENT_BEFORE = " \t\n;&|()<>"
_CMD_START_WORDS = {"if", "then", "elif", "else", "do", "while", "until", "!"}
_SCAN_HEREDOC_OP = re.compile(r"<<(-?)[ \t]*")
_SCAN_WORD = re.compile(r"[A-Za-z0-9_./-]+")
GH_PLACEHOLDER = re.compile(r"\{(?:owner|repo|branch)\}")  # `gh api` fills these in; they are not shell groups


class _ShellFrame:
    __slots__ = ("kind", "quote", "comment", "paren_depth", "brace_depth",
                 "case_stack", "case_pat_started", "case_pat_paren", "cmd_pos", "pending_heredocs")

    def __init__(self, kind):
        self.kind = kind
        self.quote = ""
        self.comment = False
        self.paren_depth = 0
        self.brace_depth = 0
        self.case_stack = []
        self.case_pat_started = False
        self.case_pat_paren = 0
        self.cmd_pos = "cmd"  # "cmd" | "time" | "for" | "arg"
        self.pending_heredocs = []


def _read_heredoc_delim(text, j):
    delim, q = "", ""
    while j < len(text):
        c = text[j]
        if q:
            if c == q:
                q = ""
            else:
                delim += c
        elif c in "'\"":
            q = c
        elif c == "\\" and j + 1 < len(text):
            j += 1
            delim += text[j]
        elif c in " \t\n;&|<>()":
            break
        else:
            delim += c
        j += 1
    return (delim if delim and not q else None), j


def _consume_nested_heredocs(command, i, pending, emit):
    n = len(command)
    ambiguous = False
    unclosed = False
    for strip_tabs, delim in pending:
        while True:
            if i >= n:
                unclosed = True
                break
            nl = command.find("\n", i)
            end = nl + 1 if nl >= 0 else n
            raw = command[i:end]
            body = raw.rstrip("\r\n")
            check = body.lstrip("\t") if strip_tabs else body
            emit("heredoc", raw, i, False)
            i = end
            if check == delim:
                break
            if ")" in body:
                ambiguous = True
            if nl < 0:
                unclosed = True
                break
    pending.clear()
    return i, ambiguous, unclosed


def _scan_shell_structure(command, emit, *, split_top=False):
    """Walk `command` tracking quotes, `#` comments, `$(...)`/`<(...)`/`>(...)`, `$((...))`/`((...))`,
    `${...}`, backticks, nested `case` patterns, and nested heredoc bodies. Returns (clean, ambiguous)."""
    stack = [_ShellFrame("top")]
    i, n = 0, len(command)
    prev_ch = "\n"
    buf_has_nonspace = False
    ambiguous = False
    unclosed = False

    def put(kind, chunk, orig_i, at_top):
        nonlocal prev_ch, buf_has_nonspace
        emit(kind, chunk, orig_i, at_top)
        if kind == "break":
            prev_ch = chunk[-1] if chunk else "\n"
            buf_has_nonspace = False
        elif chunk:
            prev_ch = chunk[-1]
            if at_top and chunk.strip():
                buf_has_nonspace = True

    while i < n:
        frame = stack[-1]
        at_top = len(stack) == 1
        c = command[i]

        if frame.comment:
            if c == "\n":
                frame.comment = False
                frame.cmd_pos = "cmd"
                if at_top and split_top:
                    put("break", "\n", i, True)
                else:
                    put("text", "\n", i, at_top)
                i += 1
                if frame.kind == "$(" and frame.pending_heredocs:
                    i, amb, unc = _consume_nested_heredocs(command, i, frame.pending_heredocs, put)
                    ambiguous = ambiguous or amb
                    unclosed = unclosed or unc
                    frame.cmd_pos = "cmd"
                continue
            if frame.kind == "`" and c == "`":
                frame.comment = False
                stack.pop()
                put("text", "`", i, False)
                i += 1
                continue
            put("comment", c, i, at_top)
            i += 1
            continue

        if frame.kind == "`":
            if c == "\\" and i + 1 < n:
                if command[i + 1] == "\n":
                    i += 2
                else:
                    put("text", command[i:i + 2], i, False)
                    i += 2
                continue
            if c == "`":
                stack.pop()
                put("text", "`", i, False)
                i += 1
                continue

        if frame.quote == "'":
            put("text", c, i, at_top)
            if c == "'":
                frame.quote = ""
            i += 1
            continue

        if frame.quote == "$'":
            if c == "\\" and i + 1 < n:
                put("text", command[i:i + 2], i, at_top)
                i += 2
                continue
            put("text", c, i, at_top)
            if c == "'":
                frame.quote = ""
            i += 1
            continue

        if c == "\\" and i + 1 < n and command[i + 1] == "\n":
            i += 2
            continue

        if frame.quote == '"':
            if c == "\\" and i + 1 < n:
                put("text", command[i:i + 2], i, at_top)
                i += 2
                continue
            if command.startswith("$((", i):
                stack.append(_ShellFrame("$(("))
                put("text", "$((", i, at_top)
                i += 3
                continue
            if command.startswith("$(", i):
                stack.append(_ShellFrame("$("))
                put("text", "$(", i, at_top)
                i += 2
                continue
            if command.startswith("${", i):
                stack.append(_ShellFrame("${"))
                put("text", "${", i, at_top)
                i += 2
                continue
            if c == "`":
                stack.append(_ShellFrame("`"))
                put("text", "`", i, at_top)
                i += 1
                continue
            if c == '"':
                frame.quote = ""
            put("text", c, i, at_top)
            i += 1
            continue

        if frame.kind in ("$((", "(("):
            if c == "\\" and i + 1 < n:
                put("text", command[i:i + 2], i, False)
                i += 2
                continue
            if command.startswith("$'", i):
                frame.quote = "$'"
                put("text", "$'", i, False)
                i += 2
                continue
            if c in "'\"":
                frame.quote = c
                put("text", c, i, False)
                i += 1
                continue
            if command.startswith("$((", i):
                stack.append(_ShellFrame("$(("))
                put("text", "$((", i, False)
                i += 3
                continue
            if command.startswith("$(", i):
                stack.append(_ShellFrame("$("))
                put("text", "$(", i, False)
                i += 2
                continue
            if command.startswith("${", i):
                stack.append(_ShellFrame("${"))
                put("text", "${", i, False)
                i += 2
                continue
            if c == "`":
                stack.append(_ShellFrame("`"))
                put("text", "`", i, False)
                i += 1
                continue
            if c == "(":
                frame.paren_depth += 1
                put("text", "(", i, False)
                i += 1
                continue
            if c == ")":
                if frame.paren_depth > 0:
                    frame.paren_depth -= 1
                    put("text", ")", i, False)
                    i += 1
                elif command.startswith("))", i):
                    stack.pop()
                    put("text", "))", i, False)
                    i += 2
                elif frame.kind == "$((":
                    frame.kind = "$("
                    frame.cmd_pos = "arg"
                    put("text", ")", i, False)
                    i += 1
                else:
                    stack.pop()
                    stack[-1].paren_depth += 1
                    stack[-1].cmd_pos = "arg"
                    put("text", ")", i, False)
                    i += 1
                continue
            put("text", c, i, False)
            i += 1
            continue

        if frame.kind == "${":
            if c == "\\" and i + 1 < n:
                put("text", command[i:i + 2], i, False)
                i += 2
                continue
            if command.startswith("$'", i):
                frame.quote = "$'"
                put("text", "$'", i, False)
                i += 2
                continue
            if c in "'\"":
                frame.quote = c
                put("text", c, i, False)
                i += 1
                continue
            if command.startswith("$((", i):
                stack.append(_ShellFrame("$(("))
                put("text", "$((", i, False)
                i += 3
                continue
            if command.startswith("$(", i):
                stack.append(_ShellFrame("$("))
                put("text", "$(", i, False)
                i += 2
                continue
            if command.startswith("${", i):
                stack.append(_ShellFrame("${"))
                put("text", "${", i, False)
                i += 2
                continue
            if c == "`":
                stack.append(_ShellFrame("`"))
                put("text", "`", i, False)
                i += 1
                continue
            if c == "{":
                frame.brace_depth += 1
            elif c == "}":
                if frame.brace_depth > 0:
                    frame.brace_depth -= 1
                else:
                    stack.pop()
            put("text", c, i, False)
            i += 1
            continue

        if at_top and split_top and not buf_has_nonspace and not c.isspace():
            keyword = KEYWORD_BREAK.match(command, i)
            if keyword:
                put("break", "", i, True)
                i = keyword.end()
                continue

        in_case_pat = frame.kind == "$(" and bool(frame.case_stack) and frame.case_stack[-1] == "pattern"
        if c == "\\" and i + 1 < n:
            frame.cmd_pos = "arg"
            if in_case_pat:
                frame.case_pat_started = True
            put("text", command[i:i + 2], i, at_top)
            i += 2
            continue
        if command.startswith("$'", i):
            frame.quote = "$'"
            frame.cmd_pos = "arg"
            if in_case_pat:
                frame.case_pat_started = True
            put("text", "$'", i, at_top)
            i += 2
            continue
        if command.startswith('$"', i):
            frame.quote = '"'
            frame.cmd_pos = "arg"
            if in_case_pat:
                frame.case_pat_started = True
            put("text", '$"', i, at_top)
            i += 2
            continue
        if c in "'\"":
            frame.quote = c
            frame.cmd_pos = "arg"
            if in_case_pat:
                frame.case_pat_started = True
            put("text", c, i, at_top)
            i += 1
            continue
        if c == "#" and prev_ch in _COMMENT_BEFORE:
            frame.comment = True
            put("comment", "#", i, at_top)
            i += 1
            continue
        if command.startswith("$((", i):
            frame.cmd_pos = "arg"
            stack.append(_ShellFrame("$(("))
            put("text", "$((", i, at_top)
            i += 3
            continue
        if command.startswith(("$(", "<(", ">("), i):
            frame.cmd_pos = "arg"
            stack.append(_ShellFrame("$("))
            put("text", command[i:i + 2], i, at_top)
            i += 2
            continue
        if command.startswith("${", i):
            frame.cmd_pos = "arg"
            stack.append(_ShellFrame("${"))
            put("text", "${", i, at_top)
            i += 2
            continue
        if c == "`":
            frame.cmd_pos = "arg"
            stack.append(_ShellFrame("`"))
            put("text", "`", i, at_top)
            i += 1
            continue

        if frame.kind == "$(" and command.startswith(("<<<", "<<="), i):
            frame.cmd_pos = "arg"
            put("text", command[i:i + 3], i, False)
            i += 3
            continue
        if frame.kind == "$(" and command.startswith("<<", i):
            op = _SCAN_HEREDOC_OP.match(command, i)
            delim, end_j = _read_heredoc_delim(command, op.end())
            if delim is not None:
                frame.pending_heredocs.append((bool(op.group(1)), delim))
                put("text", command[i:end_j], i, False)
                i = end_j
                continue
            unclosed = True

        if frame.kind == "$(" and frame.case_stack and frame.case_stack[-1] == "pattern":
            if c in " \t\n":
                put("text", c, i, False)
                i += 1
                if c == "\n" and frame.pending_heredocs:
                    i, amb, unc = _consume_nested_heredocs(command, i, frame.pending_heredocs, put)
                    ambiguous = ambiguous or amb
                    unclosed = unclosed or unc
                continue
            if not frame.case_pat_started and command.startswith("esac", i) and (
                i + 4 == n or command[i + 4] in _COMMENT_BEFORE
            ):
                frame.case_stack.pop()
                frame.case_pat_paren = 0
                frame.cmd_pos = "arg"
                put("text", "esac", i, False)
                i += 4
                continue
            if c == "(":
                if frame.case_pat_started:
                    frame.case_pat_paren += 1
                else:
                    frame.case_pat_started = True
                put("text", c, i, False)
                i += 1
                continue
            if c == ")":
                if frame.case_pat_paren > 0:
                    frame.case_pat_paren -= 1
                else:
                    frame.case_pat_started = False
                    frame.case_stack[-1] = "body"
                    frame.cmd_pos = "cmd"
                put("text", c, i, False)
                i += 1
                continue
            frame.case_pat_started = True
            put("text", c, i, False)
            i += 1
            continue

        if frame.kind == "$(" and frame.case_stack and frame.case_stack[-1] == "body":
            if command.startswith((";;&", ";;", ";&"), i):
                tok = command[i:i + 3] if command.startswith(";;&", i) else command[i:i + 2]
                frame.case_stack[-1] = "pattern"
                frame.case_pat_started = False
                frame.case_pat_paren = 0
                frame.cmd_pos = "cmd"
                put("text", tok, i, False)
                i += len(tok)
                continue

        if (
            frame.kind == "$("
            and frame.cmd_pos == "time"
            and prev_ch in _COMMENT_BEFORE
            and command.startswith("-p", i)
            and (i + 2 == n or command[i + 2] in _COMMENT_BEFORE)
        ):
            frame.cmd_pos = "cmd"
            put("text", "-p", i, False)
            i += 2
            continue

        if frame.kind == "$(" and (c == "!" or (c.isascii() and (c.isalnum() or c == "_"))) and prev_ch in " \t\n;&|(){}<>":
            word = "!" if c == "!" else _SCAN_WORD.match(command, i).group(0)
            end = i + len(word)
            bare = end == n or command[end] in _COMMENT_BEFORE
            if bare:
                if word == "case" and frame.cmd_pos in ("cmd", "time"):
                    frame.case_stack.append("word")
                    frame.cmd_pos = "arg"
                elif word == "in" and frame.case_stack and frame.case_stack[-1] == "word":
                    frame.case_stack[-1] = "pattern"
                    frame.case_pat_started = False
                    frame.case_pat_paren = 0
                    frame.cmd_pos = "cmd"
                elif word == "esac" and frame.case_stack and frame.cmd_pos in ("cmd", "time"):
                    frame.case_stack.pop()
                    frame.cmd_pos = "arg"
                elif word == "time" and frame.cmd_pos == "cmd":
                    frame.cmd_pos = "time"
                elif word == "for" and frame.cmd_pos in ("cmd", "time"):
                    frame.cmd_pos = "for"
                elif frame.cmd_pos in ("cmd", "time") and word in _CMD_START_WORDS:
                    frame.cmd_pos = "cmd"
                else:
                    frame.cmd_pos = "arg"
            else:
                frame.cmd_pos = "arg"
            put("text", word, i, False)
            i = end
            continue

        if frame.kind == "$(":
            if command.startswith("((", i) and frame.cmd_pos in ("cmd", "time", "for"):
                frame.cmd_pos = "arg"
                stack.append(_ShellFrame("(("))
                put("text", "((", i, False)
                i += 2
                continue
            if c == "(":
                frame.paren_depth += 1
                frame.cmd_pos = "cmd"
            elif c == ")":
                if frame.paren_depth > 0:
                    frame.paren_depth -= 1
                    frame.cmd_pos = "arg"
                else:
                    if frame.pending_heredocs or frame.case_stack:
                        unclosed = True
                    stack.pop()
            elif c in ";|&\n":
                frame.cmd_pos = "cmd"
                put("text", c, i, False)
                i += 1
                if c == "\n" and frame.pending_heredocs:
                    i, amb, unc = _consume_nested_heredocs(command, i, frame.pending_heredocs, put)
                    ambiguous = ambiguous or amb
                    unclosed = unclosed or unc
                    frame.cmd_pos = "cmd"
                continue
            elif c in "{}":
                frame.cmd_pos = "cmd" if c == "{" else "arg"
            elif c not in " \t":
                frame.cmd_pos = "arg"
            put("text", c, i, False)
            i += 1
            continue

        if at_top and split_top:
            if c == "{" and GH_PLACEHOLDER.match(command, i):
                end = command.index("}", i)
                put("text", command[i:end + 1], i, True)
                i = end + 1
                continue
            if c in ";|&\n" or (c in "({" and not buf_has_nonspace) or c in ")}":
                put("break", c, i, True)
                i += 1
                continue

        put("text", c, i, at_top)
        i += 1

    clean = (len(stack) == 1 and not stack[0].quote and not stack[0].case_stack
             and not stack[0].pending_heredocs and not unclosed)
    return clean, ambiguous


def _flat_join_continuations(command):
    out, quote, comment, prev_ch, i = [], None, False, "\n", 0
    n = len(command)
    while i < n:
        c = command[i]
        if comment:
            out.append(c)
            prev_ch = c
            if c == "\n":
                comment = False
            i += 1
            continue
        if quote == "'":
            out.append(c)
            prev_ch = c
            if c == "'":
                quote = None
            i += 1
            continue
        if quote == "$'":
            if c == "\\" and i + 1 < n:
                out.append(command[i:i + 2])
                prev_ch = command[i + 1]
                i += 2
                continue
            out.append(c)
            prev_ch = c
            if c == "'":
                quote = None
            i += 1
            continue
        if c == "\\" and i + 1 < n:
            if command[i + 1] != "\n":
                out.append(command[i:i + 2])
                prev_ch = command[i + 1]
            i += 2
            continue
        if quote == '"':
            out.append(c)
            prev_ch = c
            if c == '"':
                quote = None
            i += 1
            continue
        if command.startswith("$'", i):
            quote = "$'"
            out.append("$'")
            prev_ch = "'"
            i += 2
            continue
        if c in "'\"":
            quote = c
            out.append(c)
            prev_ch = c
            i += 1
            continue
        if c == "#" and prev_ch in _COMMENT_BEFORE:
            comment = True
            out.append(c)
            prev_ch = c
            i += 1
            continue
        out.append(c)
        prev_ch = c
        i += 1
    return "".join(out)


def _flat_segments(command):
    """Fail-closed flat splitter used when the structured scan ends unclosed or hits an ambiguous nested heredoc.
    Skips unquoted `#` comments to end-of-line so a quote inside a comment never swallows the next line."""
    command = _flat_join_continuations(command)
    out, buf, quote, comment, prev_ch, i = [], [], None, False, "\n", 0
    n = len(command)
    while i < n:
        c = command[i]
        if comment:
            if c == "\n":
                out.append("".join(buf))
                buf = []
                comment = False
                prev_ch = "\n"
            else:
                buf.append(c)
                prev_ch = c
            i += 1
            continue
        if not quote and not "".join(buf).strip() and not c.isspace():
            keyword = KEYWORD_BREAK.match(command, i)
            if keyword:
                out.append("".join(buf))
                buf = []
                prev_ch = command[keyword.end() - 1]
                i = keyword.end()
                continue
        if quote == "'":
            buf.append(c)
            prev_ch = c
            if c == "'":
                quote = None
        elif quote == "$'":
            if c == "\\" and i + 1 < n:
                buf.append(command[i:i + 2])
                prev_ch = command[i + 1]
                i += 2
                continue
            buf.append(c)
            prev_ch = c
            if c == "'":
                quote = None
        elif quote == '"':
            buf.append(c)
            if c == "\\" and i + 1 < n:
                buf.append(command[i + 1])
                prev_ch = command[i + 1]
                i += 1
            else:
                prev_ch = c
                if c == '"':
                    quote = None
        elif command.startswith("$'", i):
            quote = "$'"
            buf.append("$'")
            prev_ch = "'"
            i += 2
            continue
        elif c in "'\"":
            quote = c
            buf.append(c)
            prev_ch = c
        elif c == "\\" and i + 1 < n:
            buf.append(command[i:i + 2])
            prev_ch = command[i + 1]
            i += 1
        elif c == "#" and prev_ch in _COMMENT_BEFORE:
            comment = True
            buf.append(c)
            prev_ch = c
        elif c == "{" and GH_PLACEHOLDER.match(command, i):
            end = command.index("}", i)
            buf.append(command[i:end + 1])
            prev_ch = "}"
            i = end
        elif c in ";|&\n" or (c in "({" and not "".join(buf).strip()):
            out.append("".join(buf))
            buf = []
            prev_ch = c
        elif c in ")}":
            out.append("".join(buf))
            buf = []
            prev_ch = c
        else:
            buf.append(c)
            prev_ch = c
        i += 1
    out.append("".join(buf))
    return [s.strip() for s in out if s.strip()]


def join_continuations(command):
    """Drop a backslash newline outside single quotes, ANSI-C quotes, `#` comments, and nested heredocs."""
    out = []
    _scan_shell_structure(command, lambda _k, chunk, _i, _top: out.append(chunk))
    return "".join(out)


def segments(command):
    """Split a command line on control operators, keeping quoted text and `#` comments to end-of-line intact.
    A keyword that starts a command (do, then, else, elif, !, time [-p]) is a break too (#1810).
    If structured scanning ends unclosed or hits an ambiguous nested heredoc, merge with the flat split to fail closed."""
    joined = join_continuations(command)
    out, buf = [], []

    def on_event(kind, chunk, _orig_i, _at_top):
        if kind == "break":
            out.append("".join(buf))
            buf.clear()
        else:
            buf.append(chunk)

    clean, ambiguous = _scan_shell_structure(joined, on_event, split_top=True)
    out.append("".join(buf))
    result = [s.strip() for s in out if s.strip()]
    if not clean or ambiguous:
        seen = set(result)
        for seg in _flat_segments(command):
            if seg not in seen:
                result.append(seg)
                seen.add(seg)
    return result


def strip_comment(segment):
    cut = None

    def on_event(kind, _chunk, orig_i, at_top):
        nonlocal cut
        if cut is None and kind == "comment" and at_top:
            cut = orig_i

    _scan_shell_structure(segment, on_event)
    return segment if cut is None else segment[:cut]


def words(segment):
    try:
        return shlex.split(strip_comment(segment))
    except ValueError:
        return segment.split()


def program_and_args(tokens):
    """Skip env assignments and wrappers; return (program, args)."""
    i = 0
    while i < len(tokens):
        t = tokens[i]
        if ENV_ASSIGN.match(t):
            i += 1
        elif os.path.basename(t) == "env":
            i += 1
            while i < len(tokens) and (tokens[i].startswith("-") or ENV_ASSIGN.match(tokens[i])):
                if tokens[i] in {"-C", "--chdir", "-u", "--unset"}:
                    i += 1
                i += 1
            if i == len(tokens):
                return "env", []
        elif os.path.basename(t) in WRAPPERS:
            i += 1
            while i < len(tokens) and tokens[i].startswith("-"):
                i += 1
        elif t == "timeout":
            i += 1
            while i < len(tokens) and tokens[i].startswith("-"):
                i += 1
            i += 1  # the duration
        elif t == "xargs":
            i += 1
            while i < len(tokens) and tokens[i].startswith("-"):
                i += 1
        else:
            return t, tokens[i + 1:]
    return None, []


def is_sign_in_invocation(prog, args):
    if not SIGN_IN_SCRIPT:
        return False
    target_base = os.path.basename(SIGN_IN_SCRIPT)
    base = os.path.basename(prog or "")
    if prog == SIGN_IN_SCRIPT or base == target_base:
        script_args = args
    elif base in SHELLS or base in {"source", "."}:
        idx = next((i for i, a in enumerate(args) if not a.startswith("-")), None)
        if idx is None:
            return False
        script = args[idx]
        if script != SIGN_IN_SCRIPT and os.path.basename(script) != target_base:
            return False
        script_args = args[idx + 1:]
    else:
        return False
    return not any(SECRETS_DIR.search(a) or SECRET_FILE.search(a) for a in script_args)


def is_refs_invocation(prog, args, cwd=None):
    """~/dotfiles/script/secrets-refs.sh <dir> <pattern>: prints file:line, never the matched text, so the pattern
    may name the secrets dir. Only that script (by real path), exactly two plain arguments, and a <dir> that
    neither names the secrets dir nor expands."""
    if len(args) != 2 or any(a.startswith("-") for a in args):
        return False
    if SECRETS_DIR.search(args[0]) or SECRET_FILE.search(args[0]) or any(ch in args[0] for ch in "*?[{$`"):
        return False
    try:
        canonical = os.path.realpath(os.path.expanduser("~/dotfiles/script/secrets-refs.sh"))
        joined = os.path.expanduser(prog or "")
        if not os.path.isabs(joined):
            joined = os.path.join(cwd or os.getcwd(), joined)
        return os.path.isfile(canonical) and os.path.realpath(joined) == canonical
    except (OSError, ValueError):
        return False


SET_ENV_KEY = "~/dotfiles/script/set-env-key.py"
ENV_KEY_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
HOST_NAME = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?")
DB_NAME = re.compile(r"[A-Za-z0-9_]{1,63}")
EDIT_ASK_REASON = ("This edits one key in a credential file: {what}. It prints no value. Approve only this exact "
                   "command; a worker relays it to Elon word for word first, and Elon asks the owner.")


def credential_edit_ask(command, cwd=None):
    """The reason to ask when the whole command is one approvable credential edit, else "" (#2083).
    Either `[python3] ~/dotfiles/script/set-env-key.py <file> <KEY> --replace-host|--replace-db <old> <new>` (the dotfiles
    script by real path, plain words only), or a full match of a `secrets_edit_ask` pattern from guard-config.json.
    Shell syntax (a second command, pipe, redirect, expansion, quote, glob or comment) is never this shape."""
    text = command.strip()
    if any(p.fullmatch(text) for p in SECRETS_EDIT_ASK) and "\n" not in text and "\r" not in text:
        return EDIT_ASK_REASON.format(what=f"`{text}`")
    if not text or re.search(r"[\s;&|<>()$`*?\[\]{}\\'\"#!]", text.replace(" ", "")):
        return ""
    tokens = text.split(" ")
    if tokens and os.path.basename(tokens[0]) in {"python3", "python"}:
        tokens = tokens[1:]
    if len(tokens) != 6 or tokens[3] not in ("--replace-host", "--replace-db") or tokens[1].startswith("-"):
        return ""
    prog, path, key, mode, old, new = tokens
    name = DB_NAME if mode == "--replace-db" else HOST_NAME
    what = "database" if mode == "--replace-db" else "host"
    if not ENV_KEY_NAME.fullmatch(key) or not name.fullmatch(old) or not name.fullmatch(new):
        return ""
    try:
        canonical = os.path.realpath(os.path.expanduser(SET_ENV_KEY))
        joined = os.path.expanduser(prog)
        if not os.path.isabs(joined):
            joined = os.path.join(cwd or os.getcwd(), joined)
        if not os.path.isfile(canonical) or os.path.realpath(joined) != canonical:
            return ""
    except (OSError, ValueError):
        return ""
    return EDIT_ASK_REASON.format(what=f"the {what} in {key} in {path} goes from {old} to {new}")


ORCA_MESSAGE_VERBS = {"send", "ask", "reply", "check"}
SCRATCH_PATH_META = set("*?[{$`~")
SED_SAFE_PIECE = re.compile(
    r"(?:(?:\d+|\$|/[^/\\]*/)(?:,(?:\d+|\$|/[^/\\]*/))?)?(?:[pdq=]|s/[^/\\]*/[^/\\]*/[gpIi0-9]*)")


def _has_unquoted_redirect(segment):
    quote = None
    i = 0
    while i < len(segment):
        c = segment[i]
        if quote:
            if c == "\\" and quote == '"':
                i += 1
            elif c == quote:
                quote = None
        elif c in "'\"":
            quote = c
        elif c == "\\":
            i += 1
        elif c in "<>":
            return True
        i += 1
    return False


def is_plain_orca_message(prog, args, segment):
    """`orca orchestration send|ask|reply|check` that reads no file: no *file flag, no @file value, no redirect.
    Its quoted text is a message, not a path. A `$(...)` or backtick inside is judged as its own segment."""
    if os.path.basename(prog or "") != "orca" or len(args) < 2 or args[0] != "orchestration":
        return False
    if args[1] not in ORCA_MESSAGE_VERBS:
        return False
    for a in args[2:]:
        name = a.split("=", 1)[0]
        if re.fullmatch(r"--?[A-Za-z-]*file[A-Za-z-]*", name) or name == "-F" or a.startswith("@"):
            return False
    return not _has_unquoted_redirect(segment)


def _under_scratchpad(path, cwd):
    """A literal path whose real location is inside a `scratchpad` folder under the system temp dir and outside
    every protected directory. `..` and symlinks are resolved first, so a way out of the scratchpad does not count."""
    if not path or any(ch in SCRATCH_PATH_META for ch in path):
        return False
    real = _resolve_fold(path, cwd)
    parts = [p for p in real.split(os.sep) if p]
    if parts[:2] not in (["private", "tmp"], ["private", "var"], ["var", "tmp"]) and parts[:1] != ["tmp"]:
        return False
    if "scratchpad" not in parts[2:]:
        return False
    absolute, relative = hidden_script_dirs()
    return not _directory_hit(real, cwd, absolute, relative)


def is_scratchpad_grep(base, args, segment, cwd):
    """grep (or rg, ag, ack) of literal files under a scratchpad folder. The pattern is a regex, not a path, so the
    word `secrets` in it names no directory. No `-e`/`-f` (pattern read from elsewhere) and no redirect."""
    if base not in GREPS or _has_unquoted_redirect(segment):
        return False
    operands = []
    for a in args:
        if a.startswith("--"):
            if a.split("=", 1)[0] in {"--file", "--regexp"}:
                return False
        elif a.startswith("-") and len(a) > 1:
            if re.search(r"[fe]", a[1:]):
                return False
        elif not a.isdigit():
            operands.append(a)
    return len(operands) >= 2 and all(_under_scratchpad(a, cwd) for a in operands[1:])


def is_scratchpad_awk_sed(base, args, segment, cwd):
    """awk or sed with a plain program over literal files under a scratchpad folder. The program cannot read, write
    or run anything: awk without getline, system, pipes or redirects, sed with only print, delete, quit and s///."""
    if base not in {"awk", "gawk", "sed", "gsed"} or _has_unquoted_redirect(segment):
        return False
    operands = []
    for a in args:
        if a.startswith("-") and len(a) > 1:
            if base in {"awk", "gawk"} and not re.fullmatch(r"-F\S*", a):
                return False
            if base in {"sed", "gsed"} and a not in {"-n", "-E", "-r"}:
                return False
        else:
            operands.append(a)
    if len(operands) < 2 or not all(_under_scratchpad(a, cwd) for a in operands[1:]):
        return False
    program = operands[0]
    if base in {"awk", "gawk"}:
        # ARGV/ARGC rewrite the input file list, `@` loads gawk code, so each lets the program read another file.
        return not re.search(r"getline|system|close|fflush|ARG[VC]|ENVIRON|@|[|<>]", program, re.IGNORECASE)
    return all(SED_SAFE_PIECE.fullmatch(piece.strip()) for piece in program.split(";") if piece.strip())


def is_scratchpad_inspection(base, args, segment, cwd):
    return is_scratchpad_grep(base, args, segment, cwd) or is_scratchpad_awk_sed(base, args, segment, cwd)


def check_secrets_dir(segment, base, args, prog=None, cwd=None):
    """Deny a segment that reads the secrets dir: readers, interpreters, redirects, copies out, cd."""
    if EDIT_ASK:
        return  # the whole command is the one credential edit, which asks at the end of main
    if is_plain_orca_message(prog or base, args, segment) or is_scratchpad_inspection(base, args, segment, cwd):
        return  # #2451: message text and a grep or awk pattern name no directory
    text = SECRETS_WRITE_REDIRECT.sub("", segment)
    if not SECRETS_DIR.search(text) or base in SECRETS_NONREAD:
        return
    if any(p.fullmatch(segment.strip()) for p in SECRETS_STDIN_OK):
        return
    if is_sign_in_invocation(prog or base, args) or is_refs_invocation(prog or base, args, cwd):
        return
    if base in SECRETS_COPIERS:
        operands, target_dir, i = [], False, 0
        while i < len(args):
            a = args[i]
            if a in {"-t", "--target-directory"}:
                target_dir, i = True, i + 1
            elif a.startswith("--target-directory=") or (a.startswith("-t") and not a.startswith("--")):
                target_dir = True
            elif not a.startswith("-"):
                operands.append(a)
            i += 1
        sources = operands if target_dir else operands[:-1]
        if not any(SECRETS_DIR.search(a) for a in sources):
            return
    if SECRETS_DIR_EXCEPTIONS:
        exception = " The exceptions: " + " ".join(SECRETS_DIR_EXCEPTIONS)
    else:
        exception = (f" The only exception is `{SIGN_IN_SCRIPT}`, which reads the file itself without printing it."
                     if SIGN_IN_SCRIPT else "")
    message = (" When the secrets dir is only named in a message, pass the message with `git commit -F -` or "
               "`gh ... --body-file -` and a quoted heredoc." if base in {"git", "gh"} else "")
    deny(f"{base} would read a file under the secrets dir into the session log. Agents never read the "
         f"secrets dir.{exception} To change one URL host or database name in a file there, run `{SET_ENV_KEY} <file> <KEY> "
         f"--replace-host|--replace-db <old> <new>` as the whole command: it asks for permission and prints no value. "
         f"Anything else, ask Elon.{message}")


KILL_FORMS = ("Stop a port owner with kill $(lsof -ti tcp:<port> -sTCP:LISTEN), or a job you started "
              "with kill on the pid you saved from $! in its own pidfile.")


def check_pattern_kill(segment, base, args):
    tokens = words(segment)
    while tokens and tokens[0] in {"if", "then", "else", "elif", "do", "while", "until", "!"}:
        tokens = tokens[1:]
    inner, _ = program_and_args(tokens)
    base = os.path.basename(inner) if inner else base
    if base in {"pkill", "killall"}:
        deny(f"{base} kills every process whose name or command line matches, Orca and other "
             f"sessions included. {KILL_FORMS}")
    if base == "kill" and re.search(r"pgrep|pidof|\bgrep\b", segment):
        deny(f"kill on a pgrep, pidof or grep result is a pattern kill. {KILL_FORMS}")
    if base == "kill" and "xargs" in (os.path.basename(w) for w in words(segment)):
        deny(f"xargs kill takes its pids from a pipe the guard cannot see. {KILL_FORMS}")


# ---------------------------------------------------------------- Worktree .env protection

def is_linked_worktree(path):
    folded = path.lower()
    if "/orca/workspaces/" in folded or "/.claude/worktrees/" in folded:
        return True
    cur = os.path.abspath(path)
    while True:
        git_marker = os.path.join(cur, ".git")
        if os.path.isfile(git_marker):
            return True
        if os.path.isdir(git_marker):
            return False
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return False


def is_protected_env_name(path_str):
    base = os.path.basename(path_str.rstrip("/"))
    low = base.lower()
    if low in {".env.example", ".env.sample", ".env.template", ".env.dist"}:
        return False
    if not (low == ".env" or low.startswith(".env.")):
        return False
    norm = re.sub(r"^(?:\./)+", "", path_str.replace("\\", "/"))
    for allowed in WORKTREE_ENV_ALLOW:
        al = re.sub(r"^(?:\./)+", "", allowed.lower())
        if low == al or norm.lower() == al or norm.lower().endswith("/" + al) or fnmatch.fnmatchcase(low, al):
            return False
    return True


def deny_worktree_env():
    deny("Copying, linking, or writing `.env` / `.env.local` in an agent worktree is blocked. "
         "Worktrees must use placeholder configuration or an entry in `.claude/hooks/guard-config.json` (`worktree_env_allow`).")


def extract_redirect_targets(segment):
    targets = []
    quote, i = None, 0
    while i < len(segment):
        c = segment[i]
        if quote:
            if c == "\\" and quote == '"' and i + 1 < len(segment):
                i += 1
            elif c == quote:
                quote = None
        elif c in "'\"":
            quote = c
        elif c == "\\" and i + 1 < len(segment):
            i += 1
        elif c == ">":
            i += 1
            if i < len(segment) and segment[i] in ">|":
                i += 1
            while i < len(segment) and segment[i] in " \t":
                i += 1
            if i < len(segment) and segment[i] != "&":
                start = i
                q2 = None
                while i < len(segment):
                    ch = segment[i]
                    if q2:
                        if ch == q2:
                            q2 = None
                    elif ch in "'\"":
                        q2 = ch
                    elif ch in " \t\n;&|()<>":
                        break
                    i += 1
                tok = segment[start:i].strip("'\"")
                if tok and tok != "/dev/null":
                    targets.append(tok)
                continue
        i += 1
    return targets


def check_worktree_env(segment, base, args, cwd=None):
    eff_cwd = cwd or GATE_CWD or os.getcwd()
    # Check shell redirects (> .env, >> .env.local) and tee in linked worktrees
    for redir in extract_redirect_targets(segment):
        if is_protected_env_name(redir):
            full = os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(redir)))
            if is_linked_worktree(full) or is_linked_worktree(eff_cwd) or re.search(r"[$`*?]", full):
                deny_worktree_env()
    if base == "tee":
        for a in args:
            if not a.startswith("-") and is_protected_env_name(a):
                full = os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(a)))
                if is_linked_worktree(full) or is_linked_worktree(eff_cwd):
                    deny_worktree_env()

    if base not in {"cp", "ln", "rsync", "mv", "install"}:
        return
    operands, target, i, options = [], None, 0, True
    valued = {"--suffix", "--chmod", "--chown", "--exclude", "--include",
              "--filter", "--exclude-from", "--include-from", "--files-from", "--rsh"}
    while i < len(args):
        arg = args[i]
        if options and arg == "--":
            options = False
        elif options and base in {"cp", "ln", "mv", "install"} and arg in {"-t", "--target-directory"}:
            i += 1
            target = args[i] if i < len(args) else None
        elif options and base in {"cp", "ln", "mv", "install"} and arg.startswith("--target-directory="):
            target = arg.split("=", 1)[1]
        elif options and base in {"cp", "ln", "mv", "install"} and re.fullmatch(r"-[A-Za-z]*t", arg):
            i += 1
            target = args[i] if i < len(args) else None
        elif options and base in {"cp", "ln", "mv", "install"} and arg.startswith("-t") and not arg.startswith("--"):
            target = arg[2:]
        elif options and (arg in valued or (base == "rsync" and arg in {"-e", "-f", "-B", "-T"})):
            i += 1
        elif options and arg.startswith("-"):
            pass
        else:
            operands.append(arg)
        i += 1
    if not operands:
        return
    if target is not None:
        sources, destination = operands, target
    elif len(operands) > 1:
        sources, destination = operands[:-1], operands[-1]
    elif base == "ln":
        sources, destination = operands, "."
    else:
        return
    if not any(is_protected_env_name(p) for p in sources) and not is_protected_env_name(destination):
        return
    if base == "rsync" and ":" in destination.split("/", 1)[0]:
        return
    path = os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(destination)))
    if is_linked_worktree(path) or re.search(r"[$`*?]", path):
        deny_worktree_env()


# ---------------------------------------------------------------- Template-managed path gate

def find_project_root(path):
    cur = os.path.abspath(path)
    if not os.path.isdir(cur):
        cur = os.path.dirname(cur)
    while True:
        if os.path.exists(os.path.join(cur, ".git")) or os.path.isdir(os.path.join(cur, ".claude")):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return os.path.abspath(GATE_CWD or os.getcwd())


def is_dotfiles_repo(root):
    if not root:
        return False
    norm = os.path.abspath(root).replace("\\", "/")
    if os.path.isdir(os.path.join(root, "templates", "agent-team")):
        return True
    if "/orca/workspaces/dotfiles/" in norm or norm.endswith("/dotfiles"):
        return True
    return False


def is_adopted_project(root):
    if not root or is_dotfiles_repo(root):
        return False
    for marker in (
        os.path.join(root, ".claude", "hooks", "guard-config.json"),
        os.path.join(root, ".claude", "settings.project.json"),
        os.path.join(root, ".claude", "settings.json"),
        os.path.join(root, ".claude", "hooks"),
        os.path.join(root, ".agents", "skills"),
    ):
        if os.path.exists(marker):
            return True
    return False


def relative_project_path(target_path, cwd=None):
    base_cwd = cwd or GATE_CWD or os.getcwd()
    expanded = os.path.expanduser(target_path.strip("'\""))
    full = os.path.normpath(os.path.join(base_cwd, expanded))
    root = find_project_root(full)
    if is_dotfiles_repo(root) or "/templates/agent-team/" in full.replace("\\", "/"):
        return None, root
    try:
        rel = os.path.relpath(full, root).replace("\\", "/")
    except ValueError:
        return None, root
    if rel.startswith("../"):
        return None, root
    return rel, root


def is_template_managed_rel(rel):
    if not rel:
        return False
    rel = re.sub(r"^(?:\./)+", "", rel)
    if rel in {".claude/settings.json", ".claude/model-routing.md"}:
        return True
    parts = rel.split("/")
    if len(parts) == 3 and parts[0] == ".claude" and parts[1] == "agents":
        return parts[2] in CANONICAL_ROLES
    if len(parts) == 3 and parts[0] == ".claude" and parts[1] == "hooks":
        return parts[2] in TEMPLATE_HOOKS
    if len(parts) == 3 and parts[0] == ".claude" and parts[1] == "bin":
        return parts[2] in TEMPLATE_BINS
    if len(parts) == 3 and parts[0] == "docs" and parts[1] == "agents":
        return parts[2] in TEMPLATE_DOCS
    if len(parts) == 2 and parts[0] == "bin" and re.fullmatch(r"changelog-compile[^/]*\.sh", parts[1]):
        return True
    if len(parts) >= 3 and parts[0] in {".agents", ".claude", ".cursor"} and parts[1] == "skills":
        return parts[2] in TIER2_SKILLS
    return False


def deny_template_managed(rel):
    deny(
        f"`{rel}` is a template managed path in an adopted project and cannot be edited directly. "
        "Edit the project extension file instead: `.claude/hooks/guard-config.json`, "
        "`.claude/settings.project.json`, `docs/agents/team-facts.md` (`## Role facts`), "
        "or update `dotfiles/templates/agent-team/` (with an `Owner-approved:` trailer when required) "
        "and sync with `AGENT_TEAM_SYNC=1`."
    )


def sync_enabled(_segment=""):
    return os.environ.get("AGENT_TEAM_SYNC") == "1"


def check_template_managed_bash(segment, base, args, cwd=None):
    if sync_enabled():
        return
    eff_cwd = cwd or GATE_CWD or os.getcwd()
    candidates = list(extract_redirect_targets(segment))
    if base in {"cp", "mv", "ln", "install", "rsync"}:
        opts_done = False
        operands = []
        target_dir = None
        i = 0
        while i < len(args):
            a = args[i]
            if not opts_done and a == "--":
                opts_done = True
            elif not opts_done and a in {"-t", "--target-directory"} and i + 1 < len(args):
                target_dir = args[i + 1]
                i += 1
            elif not opts_done and a.startswith("--target-directory="):
                target_dir = a.split("=", 1)[1]
            elif not opts_done and a.startswith("-"):
                pass
            else:
                operands.append(a)
            i += 1
        if target_dir:
            for op in operands:
                candidates.append(os.path.join(target_dir, os.path.basename(op)))
        elif len(operands) >= 2:
            candidates.append(operands[-1])
            if base == "mv":
                candidates.extend(operands[:-1])
    elif base in {"tee", "rm", "rmdir", "touch", "chmod", "chown", "truncate"}:
        candidates.extend(a for a in args if not a.startswith("-"))
    elif base in {"sed", "gsed"} and any(a == "-i" or a.startswith(("-i", "--in-place")) for a in args):
        candidates.extend(a for a in args if not a.startswith("-"))

    for cand in candidates:
        rel, _ = relative_project_path(cand, eff_cwd)
        if is_template_managed_rel(rel):
            deny_template_managed(rel)


# ---------------------------------------------------------------- 4. Owner approval gate

def approval_file_candidates():
    if APPROVAL_FILE_OVERRIDE:
        return [APPROVAL_FILE_OVERRIDE]
    home_cfg = os.path.join(os.path.expanduser("~"), ".config")
    out = []
    if APPROVAL_NAMESPACE:
        out.append(os.path.join(home_cfg, APPROVAL_NAMESPACE, "approval.json"))
    if CONFIG_LOADED_FROM:
        proj_name = os.path.basename(os.path.abspath(CONFIG_LOADED_FROM))
        p = os.path.join(home_cfg, proj_name, "approval.json")
        if p not in out:
            out.append(p)
    for found in sorted(glob.glob(os.path.join(home_cfg, "*", "approval.json"))):
        if found not in out:
            out.append(found)
    default_p = os.path.join(home_cfg, "agent-team", "approval.json")
    if default_p not in out:
        out.append(default_p)
    return out


def approval_root():
    return os.environ.get("GUARD_APPROVAL_ROOT") or "/usr/local/etc/agent-team"


def approval_read_paths():
    """Where load_approvals looks. When the root owned folder exists (script/approval-root-setup.sh ran), only
    files in it count, so a file a worker writes under ~/.config never grants anything."""
    cands = approval_file_candidates()
    root = approval_root()
    if APPROVAL_FILE_OVERRIDE or not os.path.isdir(root):
        return cands
    out = []
    for c in cands:
        p = os.path.join(root, os.path.basename(os.path.dirname(c)), "approval.json")
        if p not in out:
            out.append(p)
    for found in sorted(glob.glob(os.path.join(root, "*", "approval.json"))):
        if found not in out:
            out.append(found)
    return out


def primary_approval_file():
    cands = approval_file_candidates()
    return cands[0] if cands else os.path.join(os.path.expanduser("~"), ".config", "agent-team", "approval.json")


def owner_go(what, owner_command, why):
    app_file = primary_approval_file()
    deny(f"{what} needs the owner's go ({why}). Owner, run this in your own terminal: "
         f"`{owner_command}` (valid 30 minutes), then the agent reruns the same command. "
         f"Agents never run {APPROVE} or write {app_file}; report the request to Elon, who asks the owner.")


def approval_entry(a, path, now):
    """(live approval entry with typed fields, reason it is not one). Never raises: main() lets a command
    through when a check raises."""
    exp = a.get("expires_at") if isinstance(a, dict) else None
    if not isinstance(exp, (int, float)) or isinstance(exp, bool) or exp != exp:  # exp != exp: NaN
        return None, f"{path} has no expiry"
    if exp <= now:
        return None, "the last owner approval has expired"
    scope, target = a.get("scope"), a.get("target")
    if not isinstance(scope, str) or not isinstance(target, (str, type(None))):
        return None, f"{path} has an unreadable scope or target"
    if exp > now + SCOPE_TTL_MAX.get(scope, APPROVAL_TTL) + 60:
        return None, f"{path} claims a longer window than its scope allows, so it is ignored"
    return {"scope": scope, "target": target or "", "component": a.get("component"),
            "schema": a.get("schema") is True, "apply": a.get("apply") is True}, ""


def load_approvals():
    """(live approvals, reason there are none). A file holds one approval object or `{"approvals": [...]}`.
    The first file with a live approval is the only one that counts."""
    last_reason = "no owner approval is on file"
    now = time.time()
    for path in approval_read_paths():
        if not os.path.exists(path):
            continue
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f)
        except Exception:
            last_reason = f"{path} is unreadable"
            continue
        entries = data["approvals"] if isinstance(data, dict) and "approvals" in data else [data]
        if not isinstance(entries, list):
            last_reason = f"{path} has no approvals list"
            continue
        live = []
        for a in entries:
            entry, why = approval_entry(a, path, now)
            if entry:
                live.append(entry)
            else:
                last_reason = why
        if live:
            return live, ""
    return [], last_reason


def host_waived():
    """True before `pre_go_live_host.until`, compared with today in Asia/Taipei (UTC+8, no DST)."""
    if PRE_GO_LIVE_HOST_UNTIL is None:
        return False
    taipei = datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8)))
    return taipei.strftime("%Y-%m-%d") < PRE_GO_LIVE_HOST_UNTIL


def approval_miss(a, scopes, target_ok, component, flags):
    """None when the approval covers the request, else (how many checks it passed, why it does not)."""
    shown = " ".join(filter(None, [a["scope"], a["target"]]))
    if a["scope"] not in scopes:
        return 0, f"the approval on file is for `{shown}`"
    if target_ok and not target_ok(a["target"]):
        return 1, f"the approval on file is for `{shown}`, not this target"
    if component and a["component"] not in (None, component):
        return 2, f"the approval on file is for component `{a['component']}`, not `{component}`"
    missing = [f for f in flags if not a[f]]
    if missing:
        return 3, f"the approval on file does not cover the {' and '.join(missing)}"
    return None


def approval_for(scopes, target_ok=None, pre_go_live=False, component="", flags=()):
    """(covered, reason). One approval must cover the whole request; fields of two never combine.
    The reason comes from the approval that came nearest."""
    if ("host" in scopes or pre_go_live) and host_waived():
        return True, ""
    approvals, why = load_approvals()
    nearest = -1
    for a in approvals:
        miss = approval_miss(a, scopes, target_ok, component, flags)
        if miss is None:
            return True, ""
        if miss[0] > nearest:
            nearest, why = miss
    return False, why


def promote_target(component, sha):
    """`<component> <sha>` for a configured component, else `<sha>`: what the owner's promote command takes."""
    return f"{component} {sha}" if component in STAGE_BRANCH_COMPONENTS.values() else sha


def git_out(*args, cwd=None):
    try:
        out = subprocess.run(["git", *args], cwd=cwd or GATE_CWD, capture_output=True, text=True, timeout=5)
    except Exception:
        return None
    return out.stdout.strip() if out.returncode == 0 and out.stdout.strip() else None


def resolve(ref, cwd=None):
    if not ref or re.search(r"[$`]", ref):
        return None
    return git_out("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}", cwd=cwd)


def same_commit(ref, approved, cwd=None):
    approved = (approved or "").lower()
    if not ref or not re.fullmatch(r"[0-9a-f]{40}", approved):
        return False
    if re.fullmatch(r"[0-9a-fA-F]{7,40}", ref) and approved.startswith(ref.lower()):
        return True
    return resolve(ref, cwd) == approved


def git_subcommand(args):
    i, cdir = 0, None
    while i < len(args):
        a = args[i]
        if a in ("-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env") and i + 1 < len(args):
            if a == "-C":
                cdir = os.path.join(cdir, args[i + 1]) if cdir else args[i + 1]
            i += 2
        elif a.startswith("-C") and len(a) > 2:
            cdir = os.path.join(cdir, a[2:]) if cdir else a[2:]
            i += 1
        elif a.startswith(("--config-env=", "--exec-path=", "--git-dir=", "--work-tree=", "--namespace=")):
            i += 1
        elif a.startswith("-"):
            i += 1
        else:
            return a, args[i + 1:], cdir
    return None, [], cdir


def matches_branch_list(branch, patterns):
    for pat in patterns:
        if branch == pat or fnmatch.fnmatchcase(branch, pat):
            return True
    return False


def matches_stage_branch(branch):
    return matches_branch_list(branch, STAGE_BRANCHES)


def is_production_branch(branch):
    """A branch the test-data exemption can cover. `production_branches` wins when set.
    Otherwise a stage branch whose last segment is `production` (`production`, `web2/production`)."""
    if PRODUCTION_BRANCHES:
        return matches_branch_list(branch, PRODUCTION_BRANCHES)
    return branch.rsplit("/", 1)[-1] == "production"


PRODUCTION_DATA_LINE = re.compile(
    r"(?im)^\*[ \t]+Production data:[ \t]*(production holds only test data|a real store is live)[ \t]*\.?[ \t]*$"
)
# A conditional in the template ("once a real store is live, it needs the go") is the rule,
# not a claim that a store already exists. An assertion that one does keeps the owner's go.
POLICY_CONDITION = re.compile(
    r"(?i)\b(?:once|when|if|after)\s+a\s+real\s+store\s+is\s+live\b"
)
LIVE_CLAIM = re.compile(
    r"(?i)\b(?:"
    r"real\s+(?:store|(?:customer\s+)?data|customers?|users?|orders?|traffic|transactions?|payments?)"
    r"|live\s+(?:store|data|customers?|users?|orders?|traffic)"
    r"|(?:store|production|product|site|app)\s+is\s+(?:now\s+)?live"
    r"|paying\s+(?:customers?|users?)"
    r"|went\s+live|gone\s+live|launched"
    r")\b"
)


def guard_facts_root():
    """The project whose guard config loaded. `git -C` does not move it."""
    cfg = find_guard_config(GATE_CWD or os.getcwd())
    if not cfg:
        return None
    parent = os.path.dirname(os.path.abspath(cfg))
    if os.path.basename(parent) == "hooks" and os.path.basename(os.path.dirname(parent)) == ".claude":
        return os.path.dirname(os.path.dirname(parent))
    return find_project_root(parent)


def strip_hidden_markup(text):
    """Drop HTML comments and fenced blocks so a status line inside them does not count."""
    text = re.sub(r"(?s)<!--.*?-->", "", text)
    text = re.sub(r"(?s)<!--.*\Z", "", text)
    for fence in ("```", "~~~"):
        text = re.sub("(?s)" + re.escape(fence) + ".*?" + re.escape(fence), "", text)
        text = re.sub("(?s)" + re.escape(fence) + r".*\Z", "", text)
    return text


def states_real_store_is_live(text):
    """True when a line says a real or live store exists.

    The template's conditional ("once a real store is live") is not that claim.
    A sentence that only uses "when" to assert the store is already live still is.
    """
    for line in text.splitlines():
        if LIVE_CLAIM.search(POLICY_CONDITION.sub("", line)):
            return True
    return False


def fetch_origin_main(root):
    """Fetch origin's main and require the remote-tracking ref to follow it.

    A local update of refs/remotes/origin/main must not outvote the remote.
    A failed fetch keeps the owner's go.
    """
    env = dict(os.environ)
    env["GIT_TERMINAL_PROMPT"] = "0"
    try:
        fetched = subprocess.run(
            ["git", "-C", root, "fetch", "origin", "main"],
            capture_output=True, text=True, timeout=8, env=env,
        )
    except Exception:
        return False
    if fetched.returncode != 0:
        return False
    tip = git_out("rev-parse", "--verify", "FETCH_HEAD", cwd=root)
    tracked = git_out("rev-parse", "--verify", "refs/remotes/origin/main", cwd=root)
    return bool(tip and tracked and tip == tracked)


def production_holds_test_data():
    """True only after a fresh fetch, for one test-data status line on refs/remotes/origin/main.

    An indented, fenced, or HTML-commented status line does not count. Any line that
    says a real or live store exists keeps the owner's go. A missing blob or a failed
    fetch does too."""
    root = guard_facts_root()
    if not root or not fetch_origin_main(root):
        return False
    shown = gate_run(["git", "-C", root, "show", "refs/remotes/origin/main:docs/agents/deploy-facts.md"], None)
    if shown is None:
        return False
    if states_real_store_is_live(shown):
        return False
    found = [m.group(1).lower() for m in PRODUCTION_DATA_LINE.finditer(strip_hidden_markup(shown))]
    return found == ["production holds only test data"]


def first_brief(transcript_path):
    """The session's first real user message. Tool results and meta lines are not the brief."""
    if not isinstance(transcript_path, str) or not transcript_path:
        return ""
    try:
        with open(transcript_path, encoding="utf-8", errors="replace") as f:
            raw = f.read(65536)
    except OSError:
        return ""
    for line in raw.splitlines():
        try:
            obj = json.loads(line)
        except Exception:
            continue
        if not isinstance(obj, dict) or obj.get("type") != "user" or obj.get("isMeta") or obj.get("toolUseResult"):
            continue
        msg = obj.get("message")
        if not isinstance(msg, dict):
            continue
        content = msg.get("content")
        if isinstance(content, list):
            if any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
                continue
            parts = [b.get("text") for b in content if isinstance(b, dict) and b.get("type") == "text" and isinstance(b.get("text"), str)]
            if parts:
                return "\n".join(parts)
        elif isinstance(content, str):
            return content
    return ""


def agreed_session_role(text):
    """The brief's `Role:` line and title, when they name the same role.

    A path such as `agents/<role>.md` does not assign the role. A disagreement returns
    nothing, so a production exemption that needs one role does not fire."""
    if not text:
        return ""
    named = re.search(r"(?m)^Role:\s*([a-z0-9-]+)\b", text)
    title = re.search(r"(?m)^#\s*([a-z0-9-]+)\s+-\s+\S", text)
    if not named or not title or named.group(1) != title.group(1):
        return ""
    return named.group(1)


def session_role():
    """The role the worker brief assigns. `Role:` and the title must agree."""
    cached = getattr(session_role, "cached", None)
    if cached is not None:
        return cached[0]
    text = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
    role = agreed_session_role(text)
    session_role.cached = (role,)
    return role


def stamped_worker_role(text):
    """The role in the brief's first line, `Worker role: <role>`, which worker-startup.sh stamps (#1328).
    No stamp (a coordinator hand start) returns nothing, so nothing is refused."""
    first = (text or "").lstrip("\ufeff").split("\n", 1)[0].rstrip("\r")
    named = re.fullmatch(r"Worker role: ([a-z0-9-]+)", first)
    return named.group(1) if named else ""


def is_builder_stamp(role):
    return role in ("builder", "fullstack-dev") or role.startswith("fullstack-dev-")


def _strip_list_punctuation(token):
    """Drop a closing `)` only when the token does not open it, so `web/src/app/(dashboard)` stays whole."""
    while token and (token[-1] in ".;:" or (token[-1] == ")" and token.count(")") > token.count("("))):
        token = token[:-1]
    return token


def brief_allowed_files(text):
    """The paths the `Allowed files:` line or `## Allowed files` section of a brief or issue body names.
    CRLF is stripped, the list bullet is not a path, and `{a,b}` is expanded before the split on commas."""
    allowed, sec = set(), ""
    for line in (text or "").splitlines():
        line = line.rstrip("\r")
        body = ""
        for prefix in ("**Allowed files:**", "Allowed files:"):
            if line.startswith(prefix):
                sec, body = "inline", line[len(prefix):]
                break
        else:
            if line.startswith("## Allowed files"):
                sec = "heading"
                continue
            if line.startswith("## "):
                sec = ""
            elif not line.strip():
                if sec != "heading":
                    sec = ""
            elif sec:
                body = re.sub(r"^\s*[-*+]\s+", "", line)
        for word in re.split(r"[\s`\"']+", body):
            for tok in ",".join(_expand_braces(word)).split(","):
                tok = _strip_list_punctuation(re.sub(r"^(?:\./)+", "", tok))
                if tok:
                    allowed.add(tok)
    return allowed


def git_root_of(path):
    cur = os.path.dirname(os.path.abspath(path))
    while True:
        if os.path.exists(os.path.join(cur, ".git")):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def effective_session_role():
    """Resolved role for this session (worker stamp, agreed brief role, WORKER_ROLE env, or coordinator markers)."""
    brief = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
    role = stamped_worker_role(brief)
    if not role and brief:
        match = WORKER_STAMP_LINE.search(brief)
        if match:
            role = match.group(1)
    if not role:
        role = agreed_session_role(brief)
    if role:
        return "coordinator" if role == "elon" else role
    env_role = (os.environ.get("WORKER_ROLE") or "").strip().lower()
    if env_role:
        return "coordinator" if env_role == "elon" else env_role
    if brief and "dispatched worker" not in brief.lower():
        if re.search(
            r"(?im)^\s*/(?:elon|ceo)\b|you are the coordinator|otherwise you are the coordinator|follow\s+[`'\"]?\.claude/agents/elon\.md",
            brief,
        ):
            return "coordinator"
    return ""


def _path_matches_allowed_entry(rel, entry):
    entry = re.sub(r"^(?:\./)+", "", entry).strip()
    if not entry:
        return False
    if rel == entry:
        return True
    if any(ch in entry for ch in "*?"):
        return fnmatch.fnmatchcase(rel, entry.replace("[", "[[]"))  # `[storeId]` is a folder name, not a glob set
    prefix = entry.rstrip("/")
    return bool(prefix) and (rel == prefix or rel.startswith(prefix + "/"))


def check_builder_owner_path(tool, full):
    """A builder is refused an Edit or Write on an owner gated path its brief does not allow (#1328)."""
    text = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
    role = stamped_worker_role(text)
    if not role and text:
        m = WORKER_STAMP_LINE.search(text)
        if m:
            role = m.group(1)
    if not is_builder_stamp(role):
        return
    root = git_root_of(full)
    if not root:
        return
    rel = os.path.relpath(os.path.realpath(full), os.path.realpath(root)).replace("\\", "/")
    if rel.startswith("../") or rel in brief_allowed_files(text):
        return
    if rel in ship_protected({rel}):
        deny(f"{tool} on `{rel}` is refused: that path needs the owner, and this brief's `Allowed files:` does not name it. "
             "Take it out of the change, or ask the coordinator to widen the brief.")


BRIEF_REFS = re.compile(r"(?m)^Refs:?[ \t]+([\w.-]+/[\w.-]+|dotfiles)?#(\d+)")


@functools.lru_cache(maxsize=None)  # each tool call is a new process, so nothing outlives one command
def live_allowed_files(brief, root):
    """(issue, paths) from the live body of the issue on the brief's first `Refs` line (#3430).
    The issue is "" when the brief names none. The paths are None when `gh` gives no readable issue body."""
    named = BRIEF_REFS.search(brief)
    if not named:
        return "", None
    repo, number = named.groups()
    if repo == "dotfiles":
        repo = dotfiles_repo(named.group(0))
        if not repo:
            return f"dotfiles#{number}", None
    issue = f"{repo or ''}#{number}"
    raw = gate_run(["gh", "issue", "view", number, *(["-R", repo] if repo else []), "--json", "body,url"], root, timeout=5)
    try:
        shown = json.loads(raw or "")
        # `gh issue view` also shows a pull request, whose body its builder may edit.
        if "/pull/" in str(shown.get("url")) or not isinstance(shown["body"], str):
            return issue, None
        return issue, brief_allowed_files(shown["body"])
    except Exception:
        return issue, None


def check_builder_allowed_files(tool, full):
    """R9: refuse builder edits outside brief Allowed files when brief scope is known. A miss reads the live issue."""
    text = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
    role = stamped_worker_role(text)
    if not role and text:
        m = WORKER_STAMP_LINE.search(text)
        if m:
            role = m.group(1)
    if not is_builder_stamp(role):
        return
    allowed = brief_allowed_files(text)
    if not allowed:
        return
    root = git_root_of(full)
    if not root:
        return
    rel = os.path.relpath(os.path.realpath(full), os.path.realpath(root)).replace("\\", "/")
    if rel.startswith("../"):
        return
    if rel == "active_run.md" or rel == ".scratch" or rel.startswith(".scratch/"):
        return
    if any(_path_matches_allowed_entry(rel, a) for a in allowed):
        return
    check_builder_owner_path(tool, full)  # a Bash write gets here unchecked, and the live issue cannot allow an owner path
    issue, live = live_allowed_files(text, root)
    if any(_path_matches_allowed_entry(rel, a) for a in live or ()):
        return
    if not issue:
        cause = "the brief names no issue on a `Refs` line to check for a wider list"
    elif live is None:
        cause = f"the live issue {issue} could not be read"
    else:
        cause = f"the live issue {issue} does not list it"
    sample = ", ".join(sorted(allowed)[:8])
    deny(
        f"{tool} on `{rel}` is outside this brief's Allowed files ({sample}), and {cause}. "
        "Stay inside Allowed files, or ask the coordinator with "
        "`orca orchestration ask --from <handle> --question 'May I widen Allowed files to include <path>?'`."
    )


def _is_under_dir(path, base_dir):
    real_p = os.path.realpath(path)
    real_b = os.path.realpath(os.path.expanduser(base_dir))
    return real_p == real_b or real_p.startswith(real_b + os.sep)


def _is_cache_or_state_write(full):
    home = os.path.expanduser("~")
    if any(
        _is_under_dir(full, os.path.join(home, sub))
        for sub in (".claude/state", ".claude/projects", ".claude/notes", ".local/state/agent-team", ".cache/agent-team", "agent-state")
    ):
        return True
    parts = os.path.normpath(full).replace("\\", "/").split("/")
    return ".scratch" in parts


def _is_sales_or_cache_write(full):
    if _is_cache_or_state_write(full):
        return True
    norm = os.path.normpath(full).replace("\\", "/").lower()
    return "/fileserver/sales/" in norm or norm.endswith("/fileserver/sales")


def is_release_manager_deploy_mode(cwd=None):
    mode = (os.environ.get("RELEASE_MANAGER_MODE") or "").strip().lower()
    if mode == "deploy":
        return True
    if mode == "ops":
        return False
    brief = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
    if re.search(r"\brole:ops\b", brief, re.I):
        return False
    if re.search(r"(?i)(?:^|\s)/deploy\b|deploy-stage\.sh|\bdeploy run\b", brief):
        return True
    if brief_allowed_files(brief):
        return False
    branch = git_out("symbolic-ref", "--short", "-q", "HEAD", cwd=cwd or GATE_CWD) or ""
    if re.fullmatch(r"[^/]+/issue-\d+", branch):
        return False
    return True


def _tool_written_text(tool_input):
    if not isinstance(tool_input, dict):
        return ""
    parts = []
    if isinstance(tool_input.get("content"), str):
        parts.append(tool_input["content"])
    if isinstance(tool_input.get("new_string"), str):
        parts.append(tool_input["new_string"])
    if isinstance(tool_input.get("edits"), list):
        for item in tool_input["edits"]:
            if isinstance(item, dict) and isinstance(item.get("new_string"), str):
                parts.append(item["new_string"])
    return "\n".join(parts)


PM_INTENT_DECISION = re.compile(r"(?im)^\s*(?:[*_#>-]\s*)*status(?:\*\*|__)?\s*:[^\n]*\b(?:accepted|rejected)\b")
PM_INTENT_REJECTED = re.compile(r"(?im)^\s*(?:[*_#>-]\s*)*status(?:\*\*|__)?\s*:[^\n]*\brejected\b")
PM_INTENT_STATUS_LINE = re.compile(r"(?im)^\s*(?:[*_#>-]\s*)*status(?:\*\*|__)?\s*:(.*)$")
PM_INTENT_DECISION_TOKEN = re.compile(r"(?i)\b(accepted|rejected)\b(?:[*_]*\s+(\d{4}-\d{2}-\d{2}))?")
PM_INTENT_TOP_STATUS_LINE = re.compile(r"^(?:\*\*Status\*\*:|\*\*Status:\*\*|Status:)\s*(.*)$")
PM_INTENT_FENCE = re.compile(r"^\s*(?:```|~~~)")
PM_INTENT_ACCEPTED_EXACT = re.compile(r"\bAccepted\b")
PM_INTENT_NOT_ACCEPTED = re.compile(r"(?i)\bnot\s+(?:[a-z]+\s+){0,2}accepted\b")
PM_INTENT_REJECTED_WORD = re.compile(r"(?i)\brejected\b")
PM_OWNER_APPROVED_TRAILER = re.compile(r"(?i)^owner-approved:[ \t]*(.*)$")
PM_OWNER_TRAILER_NON_OWNER = re.compile(
    r"(?i)^(?:(?:by|from)\s+)?(?:the\s+)?(?:coordinator|elon|architect-pm|fullstack-dev|qa-sdet|release-manager|secops-finops|ux-uat|muggle)\b"
)
PM_OWNER_TRAILER_INVALID = re.compile(
    r"(?i)(?:^(?:none|n/a|na|no|pending|tbd|todo|required|awaiting|needed|missing|unapproved|not\s+(?:yet|approved))\b"
    r"|\b(?:required|awaiting|pending|tbd|todo|unapproved|not\s+(?:yet|approved))\b)"
)
PM_OWNER_TRAILER_INTENT_REF = re.compile(r"(?i)^intent\s+\S+#\S+\s+accepted\b")
PM_INTENT_DECISION_DENY = (
    "{tool} on `{full}` is refused for `architect-pm`: never mark `docs/intent/**` as "
    "Accepted or Rejected (only `docs/intent/<folder>/spec.md` may carry `Status: Accepted` "
    "when its sibling `intent.md` has a top-level `Status:` containing `Accepted` and an "
    "`Owner-approved:` commit trailer in git history). "
    'Commit the accepted sibling intent.md with an "Owner-approved: <owner>" commit trailer first. '
    "Otherwise write `Status: Proposed YYYY-MM-DD` and let the owner or coordinator record acceptance."
)


def _pm_spec_sibling_intent_info(full):
    """Return (repo_root, sibling_path, rel_intent) for regular `docs/intent/<folder>/spec.md` in git, else None."""
    if not full or os.path.islink(full):
        return None
    parent = os.path.dirname(full)
    if not parent or os.path.islink(parent):
        return None
    root = git_root_of(full)
    if not root:
        return None
    docs_dir = os.path.join(root, "docs")
    intent_dir = os.path.join(docs_dir, "intent")
    if os.path.islink(docs_dir) or os.path.islink(intent_dir):
        return None
    try:
        real_root = os.path.realpath(root)
        real_full = os.path.realpath(full)
        rel_full = os.path.relpath(real_full, real_root).replace("\\", "/")
    except (OSError, ValueError):
        return None
    parts = rel_full.split("/")
    if not (
        len(parts) == 4
        and parts[0] == "docs"
        and parts[1] == "intent"
        and parts[2] not in ("", ".", "..")
        and parts[3] == "spec.md"
    ):
        return None
    sibling = os.path.join(parent, "intent.md")
    if os.path.islink(sibling) or not os.path.isfile(sibling):
        return None
    try:
        real_sibling = os.path.realpath(sibling)
    except OSError:
        return None
    expected_sibling = os.path.join(real_root, "docs", "intent", parts[2], "intent.md")
    if real_sibling != expected_sibling:
        return None
    return real_root, sibling, f"docs/intent/{parts[2]}/intent.md"


def _pm_intent_is_accepted_top_level(text):
    """True when text has a top-level Status: line matching check-intent-roots.sh containing Accepted (not negated/rejected)."""
    in_fence = False
    status_val = None
    for raw in text.splitlines():
        if PM_INTENT_FENCE.match(raw):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        m = PM_INTENT_TOP_STATUS_LINE.match(raw)
        if not m:
            continue
        val = m.group(1).strip()
        if PM_INTENT_REJECTED_WORD.search(val):
            return False
        if status_val is None:
            status_val = val
    if not status_val:
        return False
    return bool(
        PM_INTENT_ACCEPTED_EXACT.search(status_val)
        and not PM_INTENT_NOT_ACCEPTED.search(status_val)
    )


def _pm_valid_owner_approved_value(val):
    val = val.strip()
    if not val or not re.search(r"[A-Za-z0-9]", val):
        return False
    if PM_OWNER_TRAILER_INTENT_REF.match(val):
        return False
    if PM_OWNER_TRAILER_NON_OWNER.match(val):
        return False
    if PM_OWNER_TRAILER_INVALID.search(val):
        return False
    return True


def _pm_intent_has_git_owner_approval(repo_root, rel_intent):
    """True when recent git history on rel_intent has a valid Owner-approved: commit trailer."""
    try:
        proc = subprocess.run(
            ["git", "-C", repo_root, "log", "--format=%B%x1e", "-n", "20", "--", rel_intent],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    if proc.returncode != 0 or not proc.stdout:
        return False
    for record in proc.stdout.split("\x1e"):
        record = record.lstrip("\r\n")
        if not record:
            continue
        lines = record.splitlines()
        for line in lines[1:]:
            m = PM_OWNER_APPROVED_TRAILER.match(line)
            if m and _pm_valid_owner_approved_value(m.group(1)):
                return True
    return False


def _pm_spec_inherits_accepted_intent(full):
    """True only for `docs/intent/<folder>/spec.md` whose regular UTF-8 sibling `intent.md` is Accepted and has an Owner-approved: git commit trailer."""
    info = _pm_spec_sibling_intent_info(full)
    if not info:
        return False
    repo_root, sibling, rel_intent = info
    try:
        with open(sibling, encoding="utf-8") as fh:
            text = fh.read()
    except (OSError, UnicodeDecodeError):
        return False
    if not _pm_intent_is_accepted_top_level(text):
        return False
    return _pm_intent_has_git_owner_approval(repo_root, rel_intent)


def _pm_intent_decisions(text):
    counts: dict[tuple[str, str], int] = {}
    for m in PM_INTENT_STATUS_LINE.finditer(text):
        for tok in PM_INTENT_DECISION_TOKEN.finditer(m.group(1)):
            key = (tok.group(1).lower(), tok.group(2) or "")
            counts[key] = counts.get(key, 0) + 1
    return counts


def _apply_intent_edits(current, tool, tool_input):
    if not isinstance(tool_input, dict):
        return None
    if tool == "Write":
        content = tool_input.get("content")
        return content if isinstance(content, str) else ""
    if tool == "Edit":
        old_s, new_s = tool_input.get("old_string"), tool_input.get("new_string")
        if isinstance(old_s, str) and isinstance(new_s, str) and old_s:
            return current.replace(old_s, new_s) if tool_input.get("replace_all") else current.replace(old_s, new_s, 1)
        return current
    if tool == "MultiEdit":
        result = current
        for item in tool_input.get("edits") or []:
            if not isinstance(item, dict):
                continue
            old_s, new_s = item.get("old_string"), item.get("new_string")
            if isinstance(old_s, str) and isinstance(new_s, str) and old_s:
                result = result.replace(old_s, new_s) if item.get("replace_all") else result.replace(old_s, new_s, 1)
        return result
    return None


def check_role_write_boundary(tool, full, tool_input=None, cwd=None, bash_content_write=False):
    """R5: enforce per-role write boundaries."""
    role = effective_session_role()
    if not role:
        return
    if role == "coordinator":
        if not _is_cache_or_state_write(full):
            deny(
                f"{tool} on `{full}` is refused for the coordinator: Elon writes only state/brief paths "
                "(`~/.claude/state/`, `~/agent-state/`, `~/.cache/agent-team/`, `.scratch/`). "
                "Dispatch a worker with `~/dotfiles/script/worker-startup.sh` for repository changes."
            )
    elif role == "architect-pm":
        norm = os.path.normpath(full).replace("\\", "/")
        if "/docs/intent/" in norm or norm.startswith("docs/intent/"):
            if tool == "Bash":
                if bash_content_write:
                    deny(
                        f"{tool} content write on `{full}` is refused for `architect-pm`: "
                        "use the Write or Edit tool for `docs/intent/**` so status changes can be checked "
                        "(never mark an intent Accepted or Rejected; write `Status: Proposed YYYY-MM-DD`)."
                    )
            else:
                allow_spec_accepted = _pm_spec_inherits_accepted_intent(full)
                written = _tool_written_text(tool_input)
                if allow_spec_accepted:
                    if PM_INTENT_REJECTED.search(written):
                        deny(
                            f"{tool} on `{full}` is refused for `architect-pm`: never mark `docs/intent/**` as "
                            "Rejected. Write `Status: Proposed YYYY-MM-DD` and let the owner or coordinator record decisions."
                        )
                elif PM_INTENT_DECISION.search(written):
                    deny(PM_INTENT_DECISION_DENY.format(tool=tool, full=full))
                current = ""
                if os.path.lexists(full):
                    try:
                        with open(full, encoding="utf-8") as fh:
                            current = fh.read()
                    except (OSError, UnicodeDecodeError) as exc:
                        deny(
                            f"{tool} on `{full}` is refused for `architect-pm`: the existing intent file could not be read "
                            f"({type(exc).__name__}), so its status line cannot be verified."
                        )
                resulting = _apply_intent_edits(current, tool, tool_input)
                if resulting is not None:
                    cur_dec = _pm_intent_decisions(current)
                    res_dec = _pm_intent_decisions(resulting)
                    added = [k for k, cnt in res_dec.items() if cnt > cur_dec.get(k, 0)]
                    if allow_spec_accepted:
                        if any(k[0] == "rejected" for k in added):
                            deny(
                                f"{tool} on `{full}` is refused for `architect-pm`: never mark `docs/intent/**` as "
                                "Rejected. Write `Status: Proposed YYYY-MM-DD` and let the owner or coordinator record decisions."
                            )
                    elif added:
                        deny(PM_INTENT_DECISION_DENY.format(tool=tool, full=full))
        if _is_cache_or_state_write(full):
            return
        if not (norm.endswith(".md") or "/docs/" in norm):
            deny(
                f"{tool} on `{full}` is refused for `architect-pm`: PM never edits code or config files. "
                "Record the specification in `docs/` or the issue and have the coordinator dispatch `fullstack-dev`."
            )
    elif role == "ux-uat":
        if not _is_sales_or_cache_write(full):
            deny(
                f"{tool} on `{full}` is refused for `ux-uat`: store mockups and screenshots only under "
                "`fileServer/sales/` or `~/.cache/agent-team/` and post findings on the GitHub issue."
            )
    elif role == "secops-finops":
        if not _is_cache_or_state_write(full):
            deny(
                f"{tool} on `{full}` is refused for `secops-finops`: this is a read-only audit/reconciliation role. "
                "Write reports under `~/.cache/agent-team/tmp/` or post findings directly on the GitHub PR/issue."
            )
    elif role == "release-manager":
        if is_release_manager_deploy_mode(cwd) and not _is_cache_or_state_write(full):
            deny(
                f"{tool} on `{full}` is refused for `release-manager` in deploy mode: deploy runs are read-only for "
                "application code. Record release notes in deploy logs or PR comments, or work on a `role:ops` branch `mingster/issue-<N>`."
            )


def _is_tmp_scratch_path(path, cwd=None):
    if not path or path == "/dev/null":
        return False
    expanded = os.path.expanduser(path.strip("'\""))
    eff_cwd = cwd or GATE_CWD or os.getcwd()
    cwd_norm = os.path.normpath(eff_cwd).replace("\\", "/")
    if not expanded.startswith(("/tmp/", "/private/tmp/")) and expanded not in ("/tmp", "/private/tmp"):
        if cwd_norm not in ("/tmp", "/private/tmp"):
            return False
        expanded = os.path.join(cwd_norm, expanded)
    norm = os.path.normpath(expanded).replace("\\", "/")
    if "_live-check" in norm:
        return False
    if not (norm == "/tmp" or norm.startswith("/tmp/") or norm == "/private/tmp" or norm.startswith("/private/tmp/")):
        return False
    # Allow test harnesses (such as Linux CI where TMPDIR=/tmp) writing inside their own HOME, git repo, or non-/tmp cwd.
    if _is_under_dir(norm, os.path.expanduser("~")):
        return False
    if git_root_of(norm):
        return False
    if cwd_norm not in ("/tmp", "/private/tmp") and _is_under_dir(norm, eff_cwd):
        return False
    return True


def deny_tmp_scratch(path):
    deny(
        f"Ad-hoc `/tmp/` scratch write (`{path}`) is blocked (R8). "
        "Write ephemeral scratch files under `~/.cache/agent-team/tmp/` instead "
        "(only `_live-check` directories managed by `live-check-server.sh` are exempt)."
    )


def check_tmp_scratch_edit(tool, full):
    if _is_tmp_scratch_path(full):
        deny_tmp_scratch(full)


MAIN_CHECKOUT_MUTATING_GIT = {"commit", "checkout", "switch", "merge", "rebase", "reset", "apply", "am"}


def stamped_worker_session():
    """Return the worker role when this session has a worker stamp (transcript brief or env), else ''."""
    brief = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
    role = stamped_worker_role(brief)
    if not role and brief:
        match = WORKER_STAMP_LINE.search(brief)
        if match:
            role = match.group(1)
    if not role:
        role = agreed_session_role(brief)
    if role and role != "coordinator":
        return role
    env_role = (os.environ.get("WORKER_ROLE") or "").strip().lower()
    if env_role and env_role != "coordinator":
        return env_role
    if (os.environ.get("ORCA_DISPATCH_ID") or "").strip():
        return "worker"
    return ""


def configured_fleet_repos():
    """Realpaths of configured fleet repo main checkouts from fleet config plus ~/dotfiles."""
    repos = set()
    explicit = os.environ.get("FLEET_PULL_CONFIG")
    if explicit:
        candidates = [os.path.expanduser(explicit)]
    else:
        state = os.path.expanduser(os.environ.get("AGENT_STATE_DIR") or "~/agent-state")
        candidates = [
            os.path.join(state, "fleet-pull.json"),
            os.path.join(state, "fleet-config.json"),
            os.path.expanduser("~/.claude/state/fleet-pull.config.json"),
            os.path.expanduser("~/agent-state/fleet-pull.json"),
            os.path.expanduser("~/agent-state/fleet-config.json"),
            os.path.expanduser("~/dotfiles/script/fleet-pull.config.json"),
        ]
    for cfg in candidates:
        if not cfg or not os.path.isfile(cfg):
            continue
        try:
            with open(cfg, encoding="utf-8") as f:
                data = json.load(f)
        except Exception:
            continue
        if isinstance(data, dict) and isinstance(data.get("repos"), list):
            for entry in data["repos"]:
                if isinstance(entry, str) and entry.strip():
                    expanded = os.path.expanduser(entry.strip())
                    repos.add(os.path.realpath(expanded))
    dotfiles_dir = os.path.expanduser("~/dotfiles")
    if os.path.isdir(os.path.join(dotfiles_dir, ".git")):
        repos.add(os.path.realpath(dotfiles_dir))
    return repos


def git_root_for_dir(path):
    """Return (repo_root, is_worktree) for a file or directory path."""
    cur = os.path.abspath(path)
    if not os.path.isdir(cur):
        cur = os.path.dirname(cur)
    while True:
        git_marker = os.path.join(cur, ".git")
        if os.path.isfile(git_marker):
            return None, True
        if os.path.isdir(git_marker):
            return cur, False
        parent = os.path.dirname(cur)
        if parent == cur:
            return None, False
        cur = parent


def _under_temp_dir(real_path):
    temp_roots = {
        "/tmp",
        "/private/tmp",
        "/var/tmp",
        "/private/var/tmp",
        "/var/folders",
        "/private/var/folders",
        os.path.realpath(tempfile.gettempdir()),
    }
    for root in temp_roots:
        if real_path == root or real_path.startswith(root + os.sep):
            return True
    return False


def is_fleet_main_checkout(path):
    """Return the main checkout realpath when `path` lies inside a fleet repo main clone, else None."""
    if not path:
        return None
    root, is_wt = git_root_for_dir(path)
    if is_wt or not root:
        return None
    real_root = os.path.realpath(root)
    if is_linked_worktree(real_root):
        return None
    if real_root in configured_fleet_repos():
        return real_root
    if not os.environ.get("FLEET_PULL_CONFIG") and not _under_temp_dir(real_root):
        if git_out("config", "--get", "remote.origin.url", cwd=real_root):
            return real_root
    return None


def is_gitignored_in_repo(repo_root, path):
    """True when `path` is inside `repo_root` (outside .git) and matched by gitignore rules."""
    try:
        real_root = os.path.realpath(repo_root)
        real_path = os.path.realpath(path)
        rel = os.path.relpath(real_path, real_root).replace("\\", "/")
    except (OSError, ValueError):
        return False
    if rel in ("", ".") or rel.startswith("../") or rel == ".git" or rel.startswith(".git/"):
        return False
    try:
        res = subprocess.run(
            ["git", "-C", real_root, "check-ignore", "-q", "--", rel],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
        )
        return res.returncode == 0
    except Exception:
        return False


def check_worker_main_checkout_edit(tool, full):
    """Block Write/Edit tools by stamped workers in a fleet main checkout, allowing gitignored paths (#3156)."""
    role = stamped_worker_session()
    if not role:
        return
    root = is_fleet_main_checkout(full)
    if not root or is_gitignored_in_repo(root, full):
        return
    deny(
        f"{tool} on `{full}` is blocked for worker `{role}`: `{root}` is a fleet main checkout. "
        "Work in a linked worktree instead; only gitignored paths (such as `fileServer/sales/`) may be written in a main checkout."
    )


def _git_dir_to_repo_target(git_dir_val, eff_cwd):
    resolved = os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(git_dir_val)))
    if os.path.basename(resolved) == ".git" and os.path.isdir(resolved):
        return os.path.dirname(resolved)
    return resolved


def check_worker_main_checkout_bash(segment, tokens, base, args, cwd=None):
    """Block shell write redirects and mutating git commands by stamped workers in fleet main checkouts (#3156)."""
    role = stamped_worker_session()
    if not role:
        return
    eff_cwd = cwd or GATE_CWD or os.getcwd()
    for redir in extract_redirect_targets(segment):
        full = os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(redir)))
        root = is_fleet_main_checkout(full)
        if root and not is_gitignored_in_repo(root, full):
            deny(
                f"Writing to `{redir}` is blocked for worker `{role}`: `{root}` is a fleet main checkout. "
                "Work in a linked worktree instead; only gitignored paths may be written in a main checkout."
            )
    if base != "git":
        return
    sub, _rest, cdir = git_subcommand(args)
    if sub not in MAIN_CHECKOUT_MUTATING_GIT:
        return
    targets = []
    if cdir:
        targets.append(os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(cdir))))
    for wt_val in git_option_values(args, "--work-tree"):
        targets.append(os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(wt_val))))
    for gd_val in git_option_values(args, "--git-dir"):
        targets.append(_git_dir_to_repo_target(gd_val, eff_cwd))
    for tok in tokens:
        if tok.startswith("GIT_WORK_TREE="):
            targets.append(os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(tok.split("=", 1)[1]))))
        elif tok.startswith("GIT_DIR="):
            targets.append(_git_dir_to_repo_target(tok.split("=", 1)[1], eff_cwd))
    if not targets:
        env_wt = os.environ.get("GIT_WORK_TREE")
        env_gd = os.environ.get("GIT_DIR")
        if env_wt:
            targets.append(os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(env_wt))))
        if env_gd:
            targets.append(_git_dir_to_repo_target(env_gd, eff_cwd))
    if not targets:
        targets.append(eff_cwd)
    for target in targets:
        root = is_fleet_main_checkout(target)
        if root:
            deny(
                f"`git {sub}` is blocked for worker `{role}` inside fleet main checkout `{root}`. "
                "Run mutating git commands in a linked worktree instead."
            )


GIT_ENV_ASSIGN = re.compile(r"^GIT_[A-Za-z0-9_]*=")


def git_option_values(args, flag):
    out, i = [], 0
    prefix = flag + "="
    while i < len(args):
        a = args[i]
        if a == flag and i + 1 < len(args):
            out.append(args[i + 1])
            i += 2
            continue
        if a.startswith(prefix):
            out.append(a[len(prefix):])
            i += 1
            continue
        if a in ("-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env") and i + 1 < len(args):
            i += 2
            continue
        if a.startswith(("--git-dir=", "--work-tree=", "--namespace=", "--config-env=", "--exec-path=")):
            i += 1
            continue
        if a.startswith("-"):
            i += 1
            continue
        break
    return out


def git_has_config_override(args):
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            break
        if a in ("-c", "--config-env") or a.startswith("--config-env="):
            return True
        if a.startswith("-c") and not a.startswith("--"):
            return True
        if a in ("-C", "--git-dir", "--work-tree", "--namespace") and i + 1 < len(args):
            i += 2
            continue
        if a.startswith("-"):
            i += 1
            continue
        break
    return False


def command_moves_git_target():
    """True when the command sets any GIT_* variable or changes directories with pushd/popd/cd -."""
    for text in [RAW_COMMAND, *substitutions(RAW_COMMAND)]:
        for seg in segments(text):
            tokens = words(seg)
            while tokens and tokens[0] in {"if", "then", "else", "elif", "do", "while", "until", "!"}:
                tokens = tokens[1:]
            if any(GIT_ENV_ASSIGN.match(t) for t in tokens):
                return True
            prog, args = program_and_args(tokens)
            base = os.path.basename(prog or "")
            if base in {"pushd", "popd"}:
                return True
            if base == "cd" and (not args or any(a == "-" for a in args)):
                return True
    return False


def _abs_under(base, path):
    expanded = os.path.expanduser(path)
    if os.path.isabs(expanded):
        return expanded
    return os.path.normpath(os.path.join(base, expanded))


def push_repo_is_guard(segment_cwd, cdir, git_args):
    """The test-data waiver applies only when the push stays in the guard's own repo."""
    if command_moves_git_target() or git_has_config_override(git_args or []):
        return False
    root = guard_facts_root()
    if not root:
        return False
    guard_top = git_out("rev-parse", "--show-toplevel", cwd=root)
    guard_git = git_out("rev-parse", "--absolute-git-dir", cwd=root)
    if not guard_top or not guard_git:
        return False
    base = segment_cwd or GATE_CWD or os.getcwd()
    for git_dir in git_option_values(git_args or [], "--git-dir"):
        if os.path.realpath(_abs_under(base, git_dir)) != os.path.realpath(guard_git):
            return False
    for work_tree in git_option_values(git_args or [], "--work-tree"):
        if os.path.realpath(_abs_under(base, work_tree)) != os.path.realpath(guard_top):
            return False
    if cdir:
        base = _abs_under(base, cdir)
    top = git_out("rev-parse", "--show-toplevel", cwd=base)
    if not top or os.path.realpath(top) != os.path.realpath(guard_top):
        return False
    fetch_url = git_out("remote", "get-url", "origin", cwd=root)
    push_url = git_out("remote", "get-url", "--push", "origin", cwd=base)
    return bool(fetch_url and push_url and fetch_url == push_url)


def check_git_push(args, cdir, segment_cwd=None, git_args=None):
    base = segment_cwd or GATE_CWD or os.getcwd()
    cwd = _abs_under(base, cdir) if cdir else base
    force = every = delete = repo_flag = False
    positional, i = [], 0
    while i < len(args):
        a = args[i]
        if a == "--":
            positional += args[i + 1:]
            break
        if a in ("-o", "--push-option", "--repo", "--receive-pack", "--exec"):
            repo_flag = repo_flag or a == "--repo"
            i += 2
            continue
        if a.startswith("--"):
            name = a.split("=", 1)[0]
            if name in ("--force", "--force-with-lease"):
                force = True
            elif name in ("--all", "--mirror", "--branches"):
                every = True
            elif name == "--delete":
                delete = True
            elif name == "--repo":
                repo_flag = True
        elif a.startswith("-") and len(a) > 1:
            force = force or "f" in a[1:]
            delete = delete or "d" in a[1:]
        else:
            positional.append(a)
        i += 1
    if not positional:
        remote = ""
    elif len(positional) == 1 and (":" in positional[0] or positional[0] == "HEAD"):
        remote = ""
    else:
        remote = positional[0]

    if every and STAGE_BRANCHES:
        deny(f"`git push {' '.join(args)}` pushes every branch, stage and production included, and cannot be "
             f"approved. Push one named branch (git push origin <branch>). Production moves only through "
             f"/deploy after the owner runs `{APPROVE} promote <sha>` in his own terminal.")

    # R4: refuse bare `git push` without an explicit refspec (unless --tags or --delete).
    has_tags = any(a == "--tags" for a in args)
    if not every and not delete and not has_tags:
        if not positional or (len(positional) == 1 and ":" not in positional[0]):
            deny(
                "Bare `git push` without an explicit refspec is refused (R4). "
                "Push an explicit branch refspec instead: `git push origin HEAD:refs/heads/<branch>`."
            )

    current = git_out("symbolic-ref", "--short", "-q", "HEAD", cwd=cwd)
    refspecs = positional[1:] or ["HEAD"]
    for spec in refspecs:
        plus = spec.startswith("+")
        spec = spec.lstrip("+")
        if delete:
            src, dst = "", spec
        elif ":" in spec:
            src, dst = spec.split(":", 1)
        else:
            src = dst = spec
        if dst == "HEAD":
            dst = current or "HEAD"
        branch = dst[len("refs/heads/"):] if dst.startswith("refs/heads/") else dst
        forced = force or plus
        if matches_stage_branch(branch):
            if not src:
                deny(f"Deleting `{branch}` is never an agent's job and {APPROVE} has no scope for it. "
                     "Report it to Elon, who asks the owner; the owner does it himself.")
            if (not forced and is_production_branch(branch) and remote == "origin" and not repo_flag
                    and push_repo_is_guard(segment_cwd, cdir, git_args)
                    and production_holds_test_data()
                    and session_role() == "release-manager"):
                continue
            sha = resolve(src, cwd) or (src if re.fullmatch(r"[0-9a-fA-F]{7,40}", src) else "<sha>")
            scope = "rollback" if forced else "promote"
            component = STAGE_BRANCH_COMPONENTS.get(branch, "")
            ok, why = approval_for({scope}, lambda t: same_commit(src, t, cwd), component=component)
            if not ok:
                what = f"Force pushing (rollback) to `{branch}`" if forced else f"Pushing to `{branch}`"
                owner_go(what, f"{APPROVE} {scope} {promote_target(component, sha)}", why)
        elif forced and any(fnmatch.fnmatchcase(branch, pat) for pat in FORCE_PUSH_BRANCHES):
            ok, why = approval_for({"force-push"}, lambda t: t == branch)
            if not ok:
                owner_go(f"A force push to `{branch}`", f"{APPROVE} force-push {branch}", why)


def remote_read_only(segment):
    text = " ".join(re.split(r"[ \t]+", segment.strip(" \t")))
    if re.search(r"(?:^|[ /=])(?:\.\.|\.ssh)(?:$|[ /])", text):
        return False
    return any(p.fullmatch(text) for p in REMOTE_READ_ONLY)


def curl_read_only(args):
    blocked = {"--request", "--json", "--form", "--upload-file", "--remote-name", "--dump-header",
               "--cookie-jar", "--config", "--user", "--header", "--cookie"}
    for i, arg in enumerate(args):
        url = arg.removeprefix("--url=")
        scheme = re.match(r"^([A-Za-z][A-Za-z0-9+.-]*)://", url)
        if scheme and scheme[1].lower() not in {"http", "https"}:
            return False
        if arg.startswith("--"):
            name, _, value = arg.partition("=")
            if name in blocked or name.startswith(("--data", "--trace")):
                return False
            if name == "--output":
                output = value if "=" in arg else (args[i + 1] if i + 1 < len(args) else None)
                if output != "/dev/null":
                    return False
        elif arg.startswith("-"):
            for j, flag in enumerate(arg[1:], 2):
                if flag in "XdFTODcKuHb":
                    return False
                if flag == "o":
                    output = arg[j:] or (args[i + 1] if i + 1 < len(args) else None)
                    if output != "/dev/null":
                        return False
                    break
                if flag in "Amw":
                    break
    return True


def printable(text):
    return re.fullmatch(r"[\x20-\x7e\t]*", text) is not None


def host_deploy_command(target, remote):
    """None, or (the release sha or "") when the raw remote text is exactly one of the host_deploy_commands
    for target. No comment or redirect is stripped, only runs of spaces and tabs are collapsed, and any
    shell metacharacter outside the one `&&` of the checkout form refuses."""
    if not printable(remote):
        return None
    joined = " ".join(re.split(r"[ \t]+", remote.strip(" \t")))
    # The one quoted form: git's own receive-pack for a push of the release sha to the app checkout.
    # The path is plain, and the command must still equal a configured host_deploy_commands entry.
    scan = joined.replace(" && ", " ", 1)
    if re.fullmatch(r"git-receive-pack '/[A-Za-z0-9._/-]+'", joined):
        scan = ""
    if re.search(r"[#;&|`$()<>\\'\"{}*?\[\]~]", scan):
        return None
    for pat in HOST_DEPLOY_PATTERNS.get(target.lower(), []):
        m = pat.fullmatch(joined)
        if m:
            return m.groupdict().get("sha") or ""
    return None


def prod_host(arg):
    if PRODUCTION_HOSTS_ERROR:
        return True
    if not PRODUCTION_HOSTS:
        return False
    a = re.sub(r"^(ssh|scp|sftp|rsync)://", "", arg, flags=re.I)
    host = re.split(r"[:/]", a, maxsplit=1)[0].rpartition("@")[2].strip("[]").rstrip(".").lower()
    return host in PRODUCTION_HOSTS


def take_flags(args, i, with_arg, opts):
    a = args[i]
    for j, ch in enumerate(a[1:], 1):
        if ch in with_arg:
            value = a[j + 1:]
            if not value:
                i += 1
                value = args[i] if i < len(args) else ""
            opts.append((ch, value))
            break
        opts.append((ch, None))
    return i + 1


def ssh_argv(args):
    opts, dest, i = [], None, 0
    while i < len(args):
        a = args[i]
        if a == "--":
            i += 1
            if dest is None and i < len(args):
                dest, i = i, i + 1
            break
        if a.startswith("-") and len(a) > 1:
            i = take_flags(args, i, SSH_OPTS_WITH_ARG, opts)
        elif dest is None:
            dest, i = i, i + 1
        else:
            break
    return opts, dest, i


def refuse_ssh_options(prog, opts):
    for ch, value in opts:
        allowed = False
        if ch == "o":
            m = re.fullmatch(r"[ \t]*([A-Za-z]+)[ \t]*(?:=|[ \t])[ \t]*([^ \t]+)[ \t]*", value or "")
            allowed = bool(m) and re.fullmatch(SSH_ALLOWED_OPTIONS.get(m.group(1).lower(), r"(?!)"), m.group(2), re.I) is not None
        if (ch == "o" and not allowed) or ch in SSH_REFUSED_FLAGS.get(prog, ()):
            deny(f"`{prog} -{ch} {value}` can run a command or reach a host the guard never sees (ProxyCommand, "
                 "LocalCommand, HostName, a config file, a jump host, a control socket, another program), so no "
                 "approval covers it. Drop the option: -o takes only BatchMode, ConnectTimeout, ServerAliveInterval "
                 "and ServerAliveCountMax. If it is really needed, report it to Elon, who asks the owner; the owner runs it himself.")


def check_rsh(value, what):
    prog, rargs = program_and_args(words(value))
    if os.path.basename(prog or "") != "ssh":
        deny(f"{what} `{value}` runs a program other than ssh to reach the host. Use rsync -e 'ssh [-p N]'.")
    refuse_ssh_options("ssh", ssh_argv(rargs)[0])


def is_dangerous_git_config(key, value=None):
    key = key.lower()
    if key in ("core.sshcommand", "core.gitproxy"):
        return True
    if key.startswith("remote.") and (key.endswith(".uploadpack") or key.endswith(".receivepack")):
        return True
    if key.startswith("alias."):
        if value is not None:
            return value.startswith("!")
        return True
    return False


def check_git_ssh(args):
    i = 0
    while i < len(args):
        a = args[i]
        key = ""
        val = None
        if a in ("-c", "-C", "--git-dir", "--work-tree", "--namespace", "--config-env") and i + 1 < len(args):
            if a in ("-c", "--config-env"):
                parts = args[i + 1].split("=", 1)
                key = parts[0].lower()
                val = parts[1] if len(parts) > 1 else ""
            i += 2
        elif a.startswith(("--config-env=", "--exec-path=", "--git-dir=", "--work-tree=", "--namespace=")):
            if a.startswith("--config-env="):
                parts = a.split("=", 2)
                key = parts[1].lower()
                val = parts[2] if len(parts) > 2 else ""
            i += 1
        elif a.startswith("-"):
            i += 1
            continue
        else:
            break
        if key and is_dangerous_git_config(key, val):
            deny(f"git `{key}` runs any command in place of ssh, on any host, so no approval covers it. "
                 "Run git without it; report a real need to Elon, who asks the owner.")
    sub, rest, _ = git_subcommand(args)
    if sub == "config":
        for a in rest:
            key = a.split("=", 1)[0].lower()
            if not key.startswith("-") and is_dangerous_git_config(key):
                deny("Setting git core.sshCommand, remote uploadpack/receivepack or aliases can run arbitrary commands. "
                     "No approval covers it; report a real need to Elon, who asks the owner.")
    if rest and any(a in ("--upload-pack", "--receive-pack") or (a == "-u" and sub == "clone") or a.startswith(("--upload-pack=", "--receive-pack=")) for a in rest):
        deny("git --upload-pack, --receive-pack and clone -u run arbitrary commands. No approval covers it.")
    if sub and sub.startswith("!"):
        deny("git aliases starting with ! run arbitrary commands. No approval covers it.")


HOST_METACHARS = re.compile(r"[$`{}*?\[\]\\'\"]")
RSYNC_LONG_WITH_ARG = {"--exclude", "--include", "--filter", "--files-from", "--exclude-from", "--include-from",
                       "--log-file", "--temp-dir", "--partial-dir", "--backup-dir", "--chmod", "--chown",
                       "--link-dest", "--compare-dest", "--copy-dest"}
XARGS_RUNS = re.compile(r"(?<![\w.-])(ssh|scp|sftp|rsync)(?![\w.-])")


def raw_words(segment):
    s, out, buf, quote, i = strip_comment(segment), [], "", None, 0
    while i < len(s):
        c = s[i]
        if quote:
            buf += c
            if c == "\\" and quote == '"' and i + 1 < len(s):
                buf += s[i + 1]
                i += 1
            elif c == quote:
                quote = None
        elif c in "'\"":
            quote, buf = c, buf + c
        elif c == "\\" and i + 1 < len(s):
            buf += c + s[i + 1]
            i += 1
        elif c in " \t\n":
            if buf:
                out.append(buf)
            buf = ""
        else:
            buf += c
        i += 1
    if buf:
        out.append(buf)
    return out


def hidden_host(word):
    m = re.fullmatch(r"'([^']*)'|\"([^\"$`\\]*)\"", word)
    if m:
        inner = m.group(1) if m.group(1) is not None else m.group(2)
        if not HOST_METACHARS.search(inner):
            word = inner
    a = re.sub(r"^(ssh|scp|sftp|rsync)://", "", word, flags=re.I)
    return HOST_METACHARS.search(re.split(r"[:/]", a, maxsplit=1)[0]) is not None


def operands_indices(base, args):
    with_arg = {"scp": SCP_OPTS_WITH_ARG, "sftp": SFTP_OPTS_WITH_ARG, "rsync": RSYNC_OPTS_WITH_ARG}[base]
    out, i = [], 0
    while i < len(args):
        a = args[i]
        if a == "--":
            return out + list(range(i + 1, len(args)))
        if base == "rsync" and a in RSYNC_LONG_WITH_ARG:
            i += 2
        elif a.startswith("--"):
            i += 1
        elif a.startswith("-") and len(a) > 1:
            i = take_flags(args, i, with_arg, [])
        else:
            out.append(i)
            i += 1
    return out


def runs_xargs(tokens):
    return any(os.path.basename(t) == "xargs" and program_and_args(tokens[:k] + ["true"])[0] == "true"
               for k, t in enumerate(tokens))


def check_hidden_hosts(segment, base, args):
    if not PRODUCTION_HOSTS and not PRODUCTION_HOSTS_ERROR:
        return
    tokens = words(segment)
    if runs_xargs(tokens) and XARGS_RUNS.search(" ".join(tokens)):
        deny("xargs running ssh, scp, sftp or rsync takes the destination from its input, where the guard cannot "
             "see it. No approval covers it. Write the command with the literal host instead.")
    if base not in ("ssh", "scp", "sftp", "rsync"):
        return
    raw = raw_words(segment)
    if len(raw) != len(tokens):
        deny(f"The guard cannot read the words of this {base} command, so it is refused. Write it with plain words.")
    raw_args = raw[len(tokens) - len(args):]
    for i in [ssh_argv(args)[1]] if base == "ssh" else operands_indices(base, args):
        if i is not None and i < len(raw_args) and hidden_host(raw_args[i]):
            deny(f"`{raw_args[i]}` in {base} is not a plain host name: the shell would build it from $, a backtick, "
                 "braces, a glob, a backslash or quotes, so the guard cannot tell whether it is production. No "
                 "approval covers it. Write the host literally. Write each host out, one ssh or scp per host, for "
                 "example `ssh blueDevil uptime; ssh niteking uptime`; a path variable in an scp operand also goes "
                 "literal.")


GIT_REMOTE_OPS = {"fetch", "pull", "push", "clone", "ls-remote", "remote", "submodule", "archive"}
NETWORK_PROGRAMS = {"scp", "sftp", "rsync", "nc", "ncat", "netcat", "eval"}


def names_production_host(segment):
    if not PRODUCTION_HOSTS and not BACKSTOP_HOSTS:
        return False
    tokens = sorted(PRODUCTION_HOSTS | BACKSTOP_HOSTS, key=len, reverse=True)
    pattern = r"(?i)(?<![a-zA-Z0-9.-])(?:%s)\.?(?![a-zA-Z0-9.-])" % "|".join(map(re.escape, tokens))
    return re.search(pattern, segment) is not None


def check_backstop(segment, base, args):
    if not names_production_host(segment):
        return
    if runs_xargs(words(segment)):
        pass
    elif base == "ssh":
        dest = ssh_argv(args)[1]
        if dest is not None and prod_host(args[dest]):
            return
    elif base == "curl":
        if curl_read_only(args):
            return
    elif base == "git":
        if git_subcommand(args)[0] not in GIT_REMOTE_OPS:
            return
    elif base in SHELLS:
        if not any(re.match(r"^-[A-Za-z]*c[A-Za-z]*$", a) for a in args):
            return
    elif base not in NETWORK_PROGRAMS:
        return
    ok, why = approval_for({"host"})
    if not ok:
        owner_go(f"`{base}` naming a production host", f"{APPROVE} host", why)


def split_promote_chain(remote):
    """Split a remote command on `&&` outside quotes. Refuse `;` (it does not stop on a failed check),
    newlines, comments, backticks, input redirects, background `&` and `||`."""
    if not remote or not printable(remote) or "\n" in remote or "\r" in remote or "#" in remote or "`" in remote:
        return None
    out, buf, quote, i = [], [], None, 0
    while i < len(remote):
        c = remote[i]
        if quote:
            buf.append(c)
            if c == "\\" and quote == '"' and i + 1 < len(remote):
                buf.append(remote[i + 1])
                i += 1
            elif c == quote:
                quote = None
        elif c in "'\"":
            quote = c
            buf.append(c)
        elif c in "\\<;":
            return None
        elif remote.startswith("&&", i):
            part = " ".join(re.split(r"[ \t]+", "".join(buf).strip(" \t")))
            if not part:
                return None
            out.append(part)
            buf = []
            i += 1
        elif c == "&":
            if i > 0 and remote[i - 1] == ">" and i + 1 < len(remote) and remote[i + 1].isdigit():
                buf.append(c)
            else:
                return None
        elif remote.startswith("||", i) or remote.startswith("|&", i):
            return None
        else:
            buf.append(c)
        i += 1
    if quote is not None:
        return None
    last = " ".join(re.split(r"[ \t]+", "".join(buf).strip(" \t")))
    if not last:
        return None
    out.append(last)
    return out


_STEP_PATH = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"


def promote_host_step(target, remote, opts, cmd_ok):
    """None, or the list of commit refs in remote when remote is a read-only inspection or
    app-checkout Prisma client regeneration covered by a promote approval. The refs bind the
    approval; a regeneration needs one, proved by a HEAD check or checkout earlier in the chain."""
    if not PROMOTE_STEPS or not cmd_ok or any(ch != "o" for ch, _ in opts):
        return None
    host = target.lower()
    if host not in PROMOTE_STEPS["read_hosts"]:
        return None
    segs = split_promote_chain(remote)
    if not segs:
        return None
    app = re.escape(PROMOTE_STEPS["app"])
    app_dir = PROMOTE_STEPS["app"]
    bundle_dir = app_dir + "-bundle"
    path_prefix = rf"(?:PATH={re.escape(_STEP_PATH)} )?"
    schema_hash_stdout = re.compile(
        path_prefix
        + r"""node -e 'process\.stdout\.write\(require\("node:crypto"\)\.createHash\("sha256"\)\.update\(require\("node:fs"\)\.readFileSync\("prisma/schema\.prisma"\)\)\.digest\("hex"\)\)'"""
    )
    client_check = re.compile(
        path_prefix
        + r"""node -e 'const fs=require\("node:fs"\),\s*crypto=require\("node:crypto"\);\s*process\.exit\("""
        + r"""(?:fs\.existsSync\("prisma/generated/client/default\.js"\)\s*&&\s*)?"""
        + r"""fs\.readFileSync\("prisma/generated/client/source-schema\.sha256",\s*"utf8"\)\s*===\s*"""
        + r"""crypto\.createHash\("sha256"\)\.update\(fs\.readFileSync\("prisma/schema\.prisma"\)\)\.digest\("hex"\)\s*\?\s*0\s*:\s*1\)'"""
    )
    schema_hash_assign = re.compile(r"""_schema_hash=\$\(""" + schema_hash_stdout.pattern + r"""\)""")
    client_write_node = re.compile(
        path_prefix
        + r"""node -e 'const fs=require\("node:fs"\),\s*crypto=require\("node:crypto"\);\s*"""
        + r"""fs\.writeFileSync\("prisma/generated/client/source-schema\.sha256",\s*"""
        + r"""crypto\.createHash\("sha256"\)\.update\(fs\.readFileSync\("prisma/schema\.prisma"\)\)\.digest\("hex"\)\)'"""
    )
    shas = [m.group(1) for m in re.finditer(r"(?<![0-9a-fA-F])([0-9a-f]{40})(?![0-9a-fA-F])", remote)]
    cwd = None
    saw_inspect = saw_regen = saw_regen_action = pending_fetch = proved = need_generate = False

    for seg in segs:
        if re.search(r"(?:^|[ /=])(?:\.\.|\.ssh)(?:$|[ /])", seg):  # nothing climbs out of the app directory
            return None
        if pending_fetch:
            m = re.fullmatch(rf"git -C {app} checkout --quiet --detach (?P<sha>[0-9a-f]{{7,40}})", seg)
            if not m:
                return None
            shas.append(m.group("sha"))
            pending_fetch = False
            saw_regen = proved = True
            continue

        m = re.fullmatch(rf"cd ({app}(?:/web|-bundle(?:/current|/schema(?:/web)?)?)?)", seg)
        if m:
            cwd = m.group(1)
            continue

        if seg == f"git -C {app_dir} fetch --quiet origin":
            if host not in PROMOTE_STEPS["write_hosts"]:
                return None
            pending_fetch = True
            saw_regen = True
            continue

        ro = re.sub(r" (?:2>&1|2>/dev/null|>/dev/null)$", "", seg)
        head_match = re.fullmatch(
            rf'(?:test|\[) "\$\(git -C {app} rev-parse HEAD\)" = "?(?P<sha>[0-9a-f]{{7,40}})"?(?: \])?',
            ro,
        )
        if head_match:
            shas.append(head_match.group("sha"))
            saw_inspect = proved = True
            continue

        if ">" not in ro and "$(" not in ro and "|" not in ro:
            m = re.fullmatch(
                rf"git -C {app}(?:/web|-bundle/schema(?:/web)?)? rev-parse (?:--(?:short|verify|quiet) )*(?P<ref>HEAD|[0-9a-f]{{7,40}})(?:\^\{{commit\}})?",
                ro,
            ) or (
                cwd in {app_dir, f"{app_dir}/web", f"{bundle_dir}/schema", f"{bundle_dir}/schema/web"}
                and re.fullmatch(r"git rev-parse (?:--(?:short|verify|quiet) )*(?P<ref>HEAD|[0-9a-f]{7,40})(?:\^\{commit\})?", ro)
            )
            if m:
                if m.group("ref") != "HEAD":
                    shas.append(m.group("ref"))
                saw_inspect = True
                continue

            gen = r"generated/client(?:/[A-Za-z0-9._/-]+)?"
            if (
                re.fullmatch(rf"ls(?: -[1ladrtFh]+)* {app}(?:-bundle)?(?:/[A-Za-z0-9._/@+-]+)?", ro)
                or (cwd == f"{app_dir}/web" and re.fullmatch(r"ls(?: -[1ladrtFh]+)* prisma(?:/generated(?:/client(?:/[A-Za-z0-9._/-]+)?)?)?", ro))
                or re.fullmatch(rf"stat {app}/web/prisma/(?:{gen}|schema\.prisma)", ro)
                or (cwd == f"{app_dir}/web" and re.fullmatch(rf"stat prisma/(?:{gen}|schema\.prisma)", ro))
                or re.fullmatch(rf"(?:test -[efds] {app}/web/prisma/(?:{gen}|schema\.prisma)|\[ -[efds] {app}/web/prisma/(?:{gen}|schema\.prisma) \])", ro)
                or (cwd == f"{app_dir}/web" and re.fullmatch(rf"(?:test -[efds] prisma/(?:{gen}|schema\.prisma)|\[ -[efds] prisma/(?:{gen}|schema\.prisma) \])", ro))
                or re.fullmatch(rf"(?:cat|head(?: -n [0-9]+| -[0-9]+)?|tail(?: -n [0-9]+| -[0-9]+)?) {app}/web/prisma/generated/client/source-schema\.sha256", ro)
                or (cwd == f"{app_dir}/web" and re.fullmatch(r"(?:cat|head(?: -n [0-9]+| -[0-9]+)?|tail(?: -n [0-9]+| -[0-9]+)?) prisma/generated/client/source-schema\.sha256", ro))
                or re.fullmatch(rf"(?:sha256sum|shasum -a 256) {app}/web/prisma/(?:schema\.prisma|generated/client/source-schema\.sha256)(?: {app}/web/prisma/(?:schema\.prisma|generated/client/source-schema\.sha256))?", ro)
                or (cwd == f"{app_dir}/web" and re.fullmatch(r"(?:sha256sum|shasum -a 256) prisma/(?:schema\.prisma|generated/client/source-schema\.sha256)(?: prisma/(?:schema\.prisma|generated/client/source-schema\.sha256))?", ro))
                or (cwd == f"{app_dir}/web" and client_check.fullmatch(ro))
                or (cwd == f"{app_dir}/web" and schema_hash_stdout.fullmatch(ro))
                or re.fullmatch(rf"readlink(?: -[fe])? {app}(?:-bundle)?/(?:current|slots/(?:blue|green)|releases/[0-9a-f]{{40}})", ro)
                or (cwd in {app_dir, bundle_dir} and re.fullmatch(r"readlink(?: -[fe])? current", ro))
            ):
                saw_inspect = True
                continue

        if host in PROMOTE_STEPS["write_hosts"]:
            if (
                re.fullmatch(rf"rm -rf {app}/web/prisma/generated/client", seg)
                or (cwd == f"{app_dir}/web" and seg == "rm -rf prisma/generated/client")
            ):
                if not proved:
                    return None
                saw_regen = need_generate = True
                continue

            if cwd == f"{app_dir}/web" and schema_hash_assign.fullmatch(seg):
                saw_regen = True
                continue

            is_generate = (
                (cwd == f"{app_dir}/web" and re.fullmatch(path_prefix + rf"(?:bunx prisma generate|bun run generate)(?: --schema(?:=| )(?:{app}/web/)?prisma/schema\.prisma)?", seg))
                or re.fullmatch(path_prefix + rf"bunx prisma generate --schema(?:=| ){app}/web/prisma/schema\.prisma", seg)
            )
            if (
                is_generate
                or re.fullmatch(path_prefix + rf"node {app}/web/scripts/link-prisma-client-default\.js", seg)
                or (cwd == f"{app_dir}/web" and re.fullmatch(path_prefix + r"node scripts/link-prisma-client-default\.js", seg))
                or re.fullmatch(rf"""printf '%s' "\$\{{?_schema_hash\}}?" > {app}/web/prisma/generated/client/source-schema\.sha256""", seg)
                or (cwd == f"{app_dir}/web" and re.fullmatch(r"""printf '%s' "\$\{?_schema_hash\}?" > prisma/generated/client/source-schema\.sha256""", seg))
                or re.fullmatch(rf"""(?:sha256sum|shasum -a 256) {app}/web/prisma/schema\.prisma \| (?:cut -d" " -f1|cut -d' ' -f1|awk '\{{print \$1\}}') > {app}/web/prisma/generated/client/source-schema\.sha256""", seg)
                or (cwd == f"{app_dir}/web" and re.fullmatch(r"""(?:sha256sum|shasum -a 256) prisma/schema\.prisma \| (?:cut -d" " -f1|cut -d' ' -f1|awk '\{print \$1\}') > prisma/generated/client/source-schema\.sha256""", seg))
                or (cwd == f"{app_dir}/web" and client_write_node.fullmatch(seg))
            ):
                if not proved:
                    return None
                if is_generate:
                    need_generate = False
                saw_regen = True
                saw_regen_action = True
                continue

        return None

    if pending_fetch or need_generate or (saw_regen and not saw_regen_action) or (not saw_inspect and not saw_regen_action):
        return None
    if saw_regen_action and not shas:  # regeneration must name the release it is for
        return None
    return shas


def check_ssh(args, depth):
    opts, dest, cmd = ssh_argv(args)
    refuse_ssh_options("ssh", opts)
    if dest is None or not prod_host(args[dest]):
        return
    remote = " ".join(args[cmd:]).strip(" \t")
    if not printable(remote):
        ok, why = approval_for({"host"})
        if not ok:
            owner_go("A production host command with characters outside printable ASCII", f"{APPROVE} host", why)
        return
    cleaned = re.sub(r"\d*>>?\s*/dev/null|\d*>&\d", "", remote)
    if remote and not re.search(r"[>`]|\$\(", cleaned) and all(remote_read_only(s) for s in segments(cleaned)):
        for seg in segments(remote):
            check_segment(seg, depth + 1)
        return
    sha = None
    if not opts and cmd == dest + 1:  # promote and rollback pass no ssh options
        sha = host_deploy_command(args[dest], " ".join(args[dest + 1:]))
    if sha is not None:
        ok, _ = approval_for({"host"})
        if not ok:
            ok, why = approval_for({"promote", "rollback"}, lambda t: not sha or t.lower() == sha)
        if not ok:
            owner_go("The deploy command on the production host", f"{APPROVE} promote {sha or '<sha>'}", why)
        return
    step = promote_host_step(args[dest], remote, opts, cmd == dest + 1)
    if step is not None:
        for seg in segments(remote):
            check_segment(seg, depth + 1)  # secrets rules still apply on the host
        ok, _ = approval_for({"host"})
        if not ok:
            ok, why = approval_for({"promote"}, lambda t: bool(t) and all(same_commit(s, t) for s in step))
        if not ok:
            want_sha = next(iter(step), "<sha>")
            owner_go(f"`{remote}` on the production host",
                     f"{APPROVE} promote {want_sha}` or `{APPROVE} host", why)
        return
    ok, why = approval_for({"host"})
    if not ok:
        what = "An interactive ssh session" if not remote else f"`{remote}` on the production host"
        if PRODUCTION_HOSTS_ERROR:
            what += f" (fail closed: {PRODUCTION_HOSTS_ERROR})"
        owner_go(f"{what} (only status, logs and health checks run without approval)", f"{APPROVE} host", why)


def has_redirect(segment):
    quote, i = None, 0
    while i < len(segment):
        c = segment[i]
        if quote:
            if c == "\\" and quote == '"':
                i += 1
            elif c == quote:
                quote = None
        elif c in "'\"":
            quote = c
        elif c == "\\":
            i += 1
        elif c == ">":
            rest = segment[i + 1:].lstrip(">").lstrip()
            if not rest.startswith(("&", "/dev/null")):
                return True
        i += 1
    return False


def prose_tokens(tokens):
    out = set()
    for i, t in enumerate(tokens):
        prev = tokens[i - 1] if i else ""
        if re.search(r"\s", t) or prev in TEXT_FLAGS or (re.match(r"^--?[A-Za-z-]+=", t) and not t.startswith("-c")):
            out.add(i)
    return out


def text_program(base, args):
    if base == "git":
        sub = git_subcommand(args)[0]
        return sub not in GIT_RUNS_PROGRAMS and "-c" not in args and "--config-env" not in args \
            and not any(a.startswith(("--exec", "-x", "--run", "--tree-filter", "--index-filter")) for a in args)
    if base == "gh":
        return bool(args) and args[0] not in GH_RUNS_PROGRAMS
    return base == "orca" and args[:1] == ["orchestration"]


def read_only_viewer(base, args):
    if base in VIEWERS:
        return True
    if base == "git":
        return git_subcommand(args)[0] in GIT_READ_ONLY and not any(
            a.startswith(("--output", "-c", "--exec")) for a in args)
    if base in {"sed", "gsed"}:
        return not any(a == "-i" or a.startswith(("-i", "--in-place")) for a in args)
    if base == "find":
        return not any(a in ("-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprintf", "-fls")
                       for a in args)
    if base in SHELLS:
        return "-n" in args and not any(re.match(r"^-[A-Za-z]*c[A-Za-z]*$", a) for a in args)
    return False


def promote_invocation(script, script_args):
    rule = PROMOTE_RULES.get(script)
    if rule is None:
        return None
    pos = [a for a in script_args if not a.startswith("-")]
    free = rule.get("free_stages") or set()
    if free:
        if pos and pos[0] in free:
            return None
        comp_idx = rule.get("component")
        sha_idx = rule.get("sha", 2)
        comp = pos[comp_idx] if comp_idx is not None and comp_idx < len(pos) else ""
        sha = pos[sha_idx] if sha_idx is not None and sha_idx < len(pos) else (pos[-1] if len(pos) > 1 else "")
        if comp == sha:  # `production <sha>` names no component
            comp = ""
        return {"component": comp, "sha": sha}
    sha = pos[0] if pos else ""
    return {"component": "", "sha": sha}


def approval_secret_file():
    return os.path.join(os.path.dirname(primary_approval_file()), "approval-secret")


def approval_dir_glob():
    """A glob into the approval folder could match the secret file."""
    ns = re.escape(APPROVAL_NAMESPACE) if APPROVAL_NAMESPACE else r"[^/\s'\"]+"
    dirs = [r"\.config/(?:[^/\s'\"]*[*?\[][^/\s'\"]*|" + ns + ")"]
    if APPROVAL_FILE_OVERRIDE:
        dirs.append(re.escape(os.path.dirname(APPROVAL_FILE_OVERRIDE)))
    return re.compile("(?:" + "|".join(dirs) + r")/?[^\s'\"]*[*?\[]")


def names_approval_secret(text):
    if APPROVAL_SECRET_ENV in text or APPROVAL_SECRET_PATH.search(text) or APPROVAL_SECRET_BARE.search(text):
        return True
    if APPROVAL_FILE_OVERRIDE and os.path.join(os.path.dirname(APPROVAL_FILE_OVERRIDE), "approval-secret") in text:
        return True
    return bool(approval_dir_glob().search(text))


def deny_approval_secret():
    deny(f"{approval_secret_file()} and {APPROVAL_SECRET_ENV} sign the owner's sysadmin approval: an agent never "
         "reads them, with any program. Only the owner's own terminal and the server use the secret.")


def check_approval_secret(segment, base, args):
    """Deny a command that names the approval secret file or env name, or globs into the approval folder.
    Prose mentions (echo, commit messages) stay allowed, as for the approval file."""
    tokens = words(segment)
    skip = prose_tokens(tokens) if (text_program(base, args) or base in {"echo", "printf"}) else set()
    if any(i not in skip and names_approval_secret(t) for i, t in enumerate(tokens)):
        deny_approval_secret()


def check_approval_secret_read(path):
    if not path:
        return
    full = os.path.normpath(os.path.join(GATE_CWD or os.getcwd(), os.path.expanduser(path)))
    for p in {full, os.path.realpath(full)}:
        if (os.path.basename(p) == "approval-secret" and APPROVAL_SECRET_PATH.search(p)) or (
                APPROVAL_FILE_OVERRIDE and p == os.path.join(os.path.dirname(APPROVAL_FILE_OVERRIDE), "approval-secret")):
            deny_approval_secret()


def elon_promote_approve_allowed(segment, base, args, depth):
    """True only when a repo opts in (`elon_can_approve_promote: true`) and Elon (coordinator) runs
    `[ELON_OWNER_APPROVED=1] <path>/owner-approve.sh promote [<component>] <40-hex> [--schema [--apply]]`
    directly as one plain single-line command with no wrapper, pipe, redirect, comment, or extra env (#3613)."""
    if not ELON_CAN_APPROVE_PROMOTE or depth != 0 or base != "owner-approve.sh":
        return False
    if has_redirect(segment) or _has_unquoted_redirect(segment):
        return False
    if (os.environ.get("ORCA_DISPATCH_ID") or "").strip():
        return False
    brief = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
    if stamped_worker_role(brief) or (brief and WORKER_STAMP_LINE.search(brief)):
        return False
    env_role = (os.environ.get("WORKER_ROLE") or "").strip().lower()
    if env_role and env_role not in ("coordinator", "elon"):
        return False
    if effective_session_role() != "coordinator":
        return False
    raw_src = RAW_COMMAND if RAW_COMMAND else segment
    if not raw_src or re.search(r"[\x00-\x08\x0a-\x1f\x7f]", raw_src):
        return False
    text = raw_src.strip()
    if not text or text != segment.strip() or re.search(r"[#;&|<>()$`*?\[\]{}\\'\"!]", text):
        return False
    tokens = text.split()
    if not tokens:
        return False
    idx = 1 if tokens[0] == "ELON_OWNER_APPROVED=1" else 0
    if idx >= len(tokens):
        return False
    prog = tokens[idx]
    if os.path.basename(prog) != "owner-approve.sh":
        return False
    cmd_args = tokens[idx + 1:]
    if cmd_args != args or len(cmd_args) < 2 or cmd_args[0] != "promote":
        return False
    rest = cmd_args[1:]
    if rest[0] and rest[0] in STAGE_BRANCH_COMPONENTS.values():
        rest = rest[1:]
    if not rest or not re.fullmatch(r"[0-9a-f]{40}", rest[0]):
        return False
    flags = rest[1:]
    if len(flags) != len(set(flags)) or not all(f in ("--schema", "--apply") for f in flags):
        return False
    if "--apply" in flags and "--schema" not in flags:
        return False
    return True


def check_risky(segment, base, args, depth, segment_cwd=None):
    tokens = words(segment)
    viewer = read_only_viewer(base, args)
    text = text_program(base, args)
    if SCRIPT_NAME.search(segment) and not (viewer or text) and not elon_promote_approve_allowed(segment, base, args, depth):
        deny(f"{APPROVE} is the owner's own approval: an agent never runs it, however wrapped. "
             f"Ask Elon to have the owner run `{APPROVE} <scope>` in his own terminal. "
             "Reading, grepping or committing the script is fine.")
    approval_markers = ["approval.json"]
    if APPROVAL_NAMESPACE:
        approval_markers.append(f".config/{APPROVAL_NAMESPACE}")
    if any(m in segment for m in approval_markers):
        prose = prose_tokens(tokens)
        names_file = any(any(m in t for m in approval_markers) and i not in prose for i, t in enumerate(tokens))
        if has_redirect(segment) or (not viewer and not (text and not names_file)):
            app_file = primary_approval_file()
            deny(f"{app_file} is the owner's approval: only {APPROVE}, run by the owner in his own terminal, "
                 f"writes it. Agents may only read it. Ask the owner to run `{APPROVE} <scope>`.")

    script, script_args = base, args
    if base in SHELLS or base in {"source", "."}:
        idx = next((i for i, a in enumerate(args) if not a.startswith("-")), None)
        script = os.path.basename(args[idx]) if idx is not None and "-n" not in args else ""
        script_args = args[idx + 1:] if idx is not None else []

    pre_go_live = (script == PRE_GO_LIVE_SCRIPT and PRE_GO_LIVE_UNTIL is not None
                   and time.strftime("%Y-%m-%d", time.gmtime()) < PRE_GO_LIVE_UNTIL
                   and pre_go_live_command(script_args))
    if script in APPLY_SCRIPTS and not pre_go_live:
        component, rest = "", script_args
        if rest and rest[0] in STAGE_BRANCH_COMPONENTS.values():  # `<component> <sha> ...`
            component, rest = rest[0], rest[1:]
        sha = rest[0] if rest else "<sha>"
        if not re.fullmatch(r"[0-9a-f]{40}", sha):
            ok, why = False, f"{script} needs the literal 40 character release sha"
        else:
            ok, why = approval_for({"promote"}, lambda t: t == sha, component=component, flags=("schema", "apply"))
        if ok and script == "run-production-data-step.sh":
            ok = len(rest) == 2 and bool(re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", rest[1]))
            if not ok:
                why = "run-production-data-step.sh takes only <release-sha> and <step-name>"
        if not ok:
            target = promote_target(component, sha)
            owner_go(f"{script} for {target}", f"{APPROVE} promote {target} --schema --apply", why)

    promo = promote_invocation(script, script_args)
    sha_arg = promo["sha"] if promo else (next((a for a in script_args if not a.startswith("-")), "") if script in ROLLBACK_SCRIPTS else "")
    comp = promo["component"] if promo else ""

    settings = tokens[:len(tokens) - len(args) - 1]
    if base in {"export", "declare", "typeset", "readonly", "local"}:
        settings += args
    for t in settings:
        if GIT_SSH_ENV.match(t):
            deny(f"`{t.split('=', 1)[0]}` makes git run that command in place of ssh, on any host, so no approval "
                 "covers it. Run git without it; report a real need to Elon, who asks the owner.")
        if t.startswith("RSYNC_RSH="):
            check_rsh(t.split("=", 1)[1], "RSYNC_RSH")
    if any(t == SCHEMA_OVERRIDE or (t.startswith(SCHEMA_OVERRIDE + "=") and t != SCHEMA_OVERRIDE + "=0")
           for t in settings) and not (script in PROMOTE_RULES and promo is None):
        sha = resolve(sha_arg) or sha_arg or "<sha>"
        ok, why = approval_for({"promote"}, (lambda t: same_commit(sha_arg, t)) if sha_arg else None,
                              pre_go_live=True, component=comp, flags=("schema",))
        if not ok:
            owner_go(f"{SCHEMA_OVERRIDE}=1 (a production schema push)",
                     f"{APPROVE} promote {promote_target(comp, sha)} --schema", why)

    if promo is not None:
        if re.search(r"[$`]", sha_arg + comp) or not sha_arg:
            deny(f"Pass {script} the literal sha, so it can be matched against the owner's "
                 f"approval: {script} <sha>. The owner approves it with `{APPROVE} promote <sha>`.")
        sha = resolve(sha_arg) or sha_arg or "<sha>"
        ok, why = approval_for({"promote", "rollback"}, lambda t: same_commit(sha_arg, t), pre_go_live=True,
                              component=comp)
        if not ok:
            owner_go(f"Promoting {sha} to production", f"{APPROVE} promote {promote_target(comp, sha)}", why)

    if script in ROLLBACK_SCRIPTS:
        if re.search(r"[$`]", sha_arg) or not sha_arg:
            deny(f"Pass {script} the literal sha, so it can be matched against the owner's "
                 f"approval: {script} <sha>. The owner approves it with `{APPROVE} rollback <sha>`.")
        sha = resolve(sha_arg) or sha_arg or "<sha>"
        ok, why = approval_for({"rollback"}, lambda t: same_commit(sha_arg, t), pre_go_live=True)
        if not ok:
            owner_go(f"Rolling production back to {sha}", f"{APPROVE} rollback {sha}", why)

    if base == "git":
        check_git_ssh(args)
        sub, rest, cdir = git_subcommand(args)
        if sub == "push":
            check_git_push(rest, cdir, segment_cwd, args)

    if base == "gh" and args[:1] == ["api"] and STAGE_BRANCHES:
        for a in args:
            m = re.search(r"refs/(?:heads/)?([A-Za-z0-9_./-]+)", a)
            if m and matches_stage_branch(m.group(1)):
                method = next((args[i + 1] for i, x in enumerate(args)
                               if x in ("-X", "--method") and i + 1 < len(args)), None)
                fields = any(x in ("-f", "-F", "--field", "--raw-field", "--input") for x in args)
                if (method or ("POST" if fields else "GET")).upper() != "GET":
                    deny("Moving a stage or production branch through the GitHub API skips the deploy gate. "
                         f"Production moves only with git push or the promote script after the owner runs `{APPROVE} promote <sha>`.")

    # An admin merge bypasses branch protection: only inside the owner's `merge` window.
    if base == "gh":
        pr_sub, pr_rest = _gh_subcommand(args, "pr")
        if pr_sub == "merge":
            is_admin = any(
                a == "--admin" or (a.startswith("--admin=") and a.split("=", 1)[1].lower() not in ("0", "false"))
                for a in pr_rest
            )
            if is_admin:
                ok, why = approval_for({"merge"})
                if not ok:
                    owner_go("An admin merge (gh pr merge --admin)", f"{APPROVE} merge [<hours>]", why)
            else:
                deny(
                    "Direct `gh pr merge` outside `ship.sh` is refused (R4). "
                    "Merge only through `~/dotfiles/script/ship.sh <pr>` once checks and review/verdict pass."
                )

    check_hidden_hosts(segment, base, args)
    if base == "ssh":
        check_ssh(args, depth)
    if base in ("scp", "sftp"):
        opts, i = [], 0
        while i < len(args) and args[i] != "--":
            if args[i].startswith("-") and len(args[i]) > 1:
                i = take_flags(args, i, SCP_OPTS_WITH_ARG, opts)
            else:
                i += 1
        refuse_ssh_options(base, opts)
    if base == "rsync":
        i = 0
        while i < len(args) and args[i] != "--":
            a = args[i]
            if a.startswith("--rsh="):
                check_rsh(a.split("=", 1)[1], "rsync --rsh")
            elif a == "--rsh" and i + 1 < len(args):
                check_rsh(args[i + 1], "rsync --rsh")
                i += 1
            elif re.match(r"^-[^-]", a):
                opts = []
                i = take_flags(args, i, RSYNC_OPTS_WITH_ARG, opts) - 1
                for ch, value in opts:
                    if ch == "e":
                        check_rsh(value, "rsync -e")
            i += 1
    if base in ("scp", "rsync", "sftp") and any(prod_host(a) for a in args if not a.startswith("-") or "://" in a):
        ok, why = approval_for({"host"})
        if not ok:
            owner_go(f"{base} to or from the production host" + (f" (fail closed: {PRODUCTION_HOSTS_ERROR})" if PRODUCTION_HOSTS_ERROR else ""),
                     f"{APPROVE} host", why)
    check_backstop(segment, base, args)


# Team gates (#6936): role file commits, the grill gate on dispatch, an owning lead on remote workers.
PROTECTED_PATHS = (
    ".claude/hooks/",
    "templates/agent-team/.claude/hooks/",
    "script/lib/protected-paths.sh",
    "docs/intent/",
)
OWNER_TRAILER = re.compile(r"Owner-approved:\s*\S", re.I)
GRILL_LINE = re.compile(
    r"(?i)\Agrill approved:[ \t]+(coordinator|owner|elon)[ \t]+(\d{4}-\d{2}-\d{2})\Z"
)
GRILL_EXEMPT_LABELS = ("p0",)
# Fail closed. Any of these in the title, body, or a label keeps the grill gate.
# "pay" and "plan" are whole words so "payload" and "planning" stay ordinary.
MONEY_WORD = re.compile(
    r"(?i)(?:\b(?:prices?|pricing|fees?|refund\w*|payments?|pay|paid|payouts?|"
    r"charg(?:e|es|ed|ing)|costs?|costing|tuitions?|checkouts?|deposits?|"
    r"subscriptions?|plans?|discount\w*|coupons?|wallets?|balances?|"
    r"top[ -]?ups?|credits?|billing|invoices?|tax(?:es|ed|able|ing)?|"
    r"memberships?|money|ledgers?|entitlements?)\b|(?:NT|US|HK)?\$\s*\d)"
)
MONEY_ZH = re.compile(
    "價格|價錢|價目|定價|售價|付款|付費|退款|退費|收費|收款|學費|運費|費用|"
    "儲值|加值|結帳|金額|訂閱|方案|折扣|優惠|點數|金流|發票"
)
REMOTE_FLAGS = ("--on", "--environment", "--pairing-code")


def gate_run(cmd, cwd, timeout=10):
    try:
        out = subprocess.run(cmd, cwd=cwd or GATE_CWD, capture_output=True, text=True, timeout=timeout)
    except Exception:
        return None
    return out.stdout if out.returncode == 0 else None


def is_protected(path):
    return any(path.startswith(p) if p.endswith("/") else path == p for p in PROTECTED_PATHS)


PROTECTED_PATHS_LIB_REL = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "..", "..", "..", "script", "lib", "protected-paths.sh")
)
# check_owner_only_paths reads $files through jq and calls refuse; both are stubbed to report the path.
PROTECTED_PATHS_SCRIPT = (
    'source "$1" || exit 1; shift\n'
    'jq() { printf "%s\\n" "$p"; }\n'
    'refuse() { hit=1; }\n'
    'intent_acceptance_receipt() { :; }\n'
    'for p; do hit=0; check_owner_only_paths; protected_path "$p" && hit=1; [ "$hit" = 1 ] && printf "%s\\n" "$p"; done\n'
)


def ship_protected(paths):
    """The paths script/lib/protected-paths.sh (the ship.sh set) protects. Empty when that file is not found."""
    lib = os.environ.get("PROTECTED_PATHS_LIB")
    if not lib:
        lib = PROTECTED_PATHS_LIB_REL
        if not os.path.isfile(lib):
            lib = os.path.join(os.environ.get("DOTFILES") or os.path.expanduser("~/dotfiles"),
                               "script", "lib", "protected-paths.sh")
    if not paths or not os.path.isfile(lib):
        return set()
    out = gate_run(["bash", "-c", PROTECTED_PATHS_SCRIPT, "_", lib, *sorted(paths)], None)
    return set(out.split()) if out else set()


def option_value(args, name):
    for i, a in enumerate(args):
        if a == name and i + 1 < len(args):
            return args[i + 1]
        if a.startswith(name + "="):
            return a.split("=", 1)[1]
    return None


def git_verb(args):
    """(verb, its args, the -C, --git-dir and --work-tree options that name the repo)."""
    i, repo = 0, []
    while i < len(args):
        a = args[i]
        if a in ("-C", "--git-dir", "--work-tree") and i + 1 < len(args):
            repo += [a, os.path.expanduser(args[i + 1])]
            i += 2
        elif a.startswith(("--git-dir=", "--work-tree=")):
            repo += a.split("=", 1)
            i += 1
        elif a in ("-c", "--namespace", "--config-env"):
            i += 2
        elif a.startswith("-"):
            i += 1
        else:
            return a, args[i + 1:], repo
    return None, [], repo


def commit_message_file(rest, repo):
    """The text of `commit -F <file>` / `--file`, read where git reads it (after each -C). Not a FIFO."""
    path = option_value(rest, "-F") or option_value(rest, "--file")
    if not path or path == "-":
        return ""
    folder = GATE_CWD or os.getcwd()
    for flag, value in zip(repo[::2], repo[1::2]):
        if flag == "-C":
            folder = os.path.join(folder, value)
    full = os.path.join(folder, os.path.expanduser(path))
    try:
        if os.path.isfile(full):
            with open(full, errors="replace") as f:
                return f.read(65536)
    except OSError:
        pass
    return ""


def deny_role_files(files, how):
    deny(f"{how} touches {', '.join(sorted(files))}, which only the owner approves (intents and the guard logic itself). Add an "
         "`Owner-approved: <name> <date>` trailer to the commit message once the owner has said yes "
         "(never before; see ~/dotfiles/templates/agent-team/docs/agents/team.md, Role changes), "
         "or take those files out of the change. Role files, model-routing.md and docs/agents/ need no trailer. "
         "A `docs/intent/<slug>/*.md` draft whose intent.md has the one line `Status: Proposed <date>` needs none "
         "either: run `git add <paths>` first, then `git commit -m ...` alone. "
         "In an adopted project, edit "
         "`.claude/hooks/guard-config.json`, `.claude/settings.project.json`, `docs/agents/team-facts.md`, "
         "or `dotfiles/templates/agent-team/` instead.")


def matches_main(git, rel, rest):
    """True when the staged blob of `rel` equals its blob at MERGE_HEAD (a merge in progress) or origin/main.
    A file the merge deleted (absent from the index and at MERGE_HEAD) also matches.
    Not for `commit -a`, where the staged copy is not what lands."""
    if "--all" in rest or any(a.startswith("-") and not a.startswith("--") and "a" in a for a in rest):
        return False
    staged = (gate_run([*git, "rev-parse", f":{rel}"], None) or "").strip()
    if not staged:
        merging = gate_run([*git, "rev-parse", "-q", "--verify", "MERGE_HEAD"], None)
        if merging is None:
            return False
        return not (gate_run([*git, "rev-parse", f"MERGE_HEAD:{rel}"], None) or "").strip()
    for ref in ("MERGE_HEAD", "refs/remotes/origin/main"):
        theirs = (gate_run([*git, "rev-parse", f"{ref}:{rel}"], None) or "").strip()
        if theirs and theirs == staged:
            return True
    return False


# #2658: a `Status: Proposed` intent draft needs no trailer (a worker may not add one; ship.sh still asks the owner
# at merge). Only `docs/intent/<slug>/<name>.md` beside an intent.md whose one Status line is Proposed, read from
# git objects alone, and only when that intent.md is Proposed or absent in every base tree too.
INTENT_DRAFT = re.compile(r"docs/intent/([A-Za-z0-9_-][A-Za-z0-9._-]*)/[A-Za-z0-9_-][A-Za-z0-9._-]*\.md")
STATUS_WORD = re.compile(r"[ \t>*_#-]*status\b", re.I)
PROPOSED_ONLY = re.compile(r"Status:[ \t]*Proposed(?:[ \t]+\d{4}-\d{2}-\d{2})?[ \t]*")


def git_entry(git, treeish, path):
    """(mode, text) of the repo-root path `path` in a tree, or in the index when `treeish` is None, whatever folder
    git runs from. False when absent, None on error. The text is the raw blob, never newline-translated."""
    if treeish is None:
        out = gate_run([*git, "ls-files", "-s", "-z", "--full-name", "--", f":(top,literal){path}"], None)
    else:
        out = gate_run([*git, "--literal-pathspecs", "ls-tree", "-z", "--full-tree", treeish, "--", path], None)
    if out is None:
        return None
    entries = _names(out)
    if not entries:
        return False
    head, _, name = entries[0].partition("\t")
    fields = head.split()
    if len(entries) != 1 or name != path or len(fields) != 3:
        return None
    if treeish is None:
        mode, sha, stage = fields
        if stage != "0":
            return None
    else:
        mode, kind, sha = fields
        if kind != "blob":
            return None
    try:
        blob = subprocess.run([*git, "cat-file", "blob", sha], cwd=GATE_CWD, capture_output=True, timeout=10)
        return (mode, blob.stdout.decode("utf-8")) if blob.returncode == 0 else None
    except Exception:
        return None


def proposed_intent(entry):
    """True for a regular intent.md whose only Status line is `Status: Proposed [date]`."""
    if not entry or entry[0] != "100644":
        return False
    # Split on \n alone, as grep in protected-paths.sh does: a \r or other break inside a line fails the match.
    lines = [line[:-1] if line.endswith("\r") else line for line in entry[1].split("\n")]
    lines = [line for line in lines if STATUS_WORD.match(line)]
    return len(lines) == 1 and bool(PROPOSED_ONLY.fullmatch(lines[0]))


def proposed_drafts(git, files, target, bases):
    """The files that are Proposed intent drafts in `target` (a commit, or None for the index). Fails closed."""
    out = set()
    for f in files:
        m = INTENT_DRAFT.fullmatch(f)
        if not m:
            continue
        intent = f"docs/intent/{m.group(1)}/intent.md"
        own = git_entry(git, target, f)
        if own is None or (own and own[0] != "100644") or not proposed_intent(git_entry(git, target, intent)):
            continue
        if all(git_entry(git, base, intent) is False or proposed_intent(git_entry(git, base, intent))
               for base in bases):
            out.add(f)
    return out


def check_role_file_gate(base, args):
    git = ["git"]
    if base == "git":
        verb, _, repo = git_verb(args)
        git += repo
        if verb != "push":
            return
    elif not (base == "gh" and args[:2] == ["pr", "create"]):
        return
    # Push or PR create: every commit not yet on origin/main that touches a protected path needs the trailer.
    #shas = (gate_run([*git, "rev-list", "origin/main..HEAD"], None) or "").split()
    shas = (gate_run([*git, "rev-list", "refs/remotes/origin/main..HEAD"], None) or "").split()

    for sha in shas:
        changed = (gate_run([*git, "diff-tree", "--no-commit-id", "--name-only", "-r", "--root", sha], None) or "").split()
        files = {f for f in changed if is_protected(f)}
        message = gate_run([*git, "show", "-s", "--format=%B", sha], None) or ""
        if files and not OWNER_TRAILER.search(message):
            files -= proposed_drafts(git, files, sha, [f"{sha}^", "refs/remotes/origin/main"])
        if files and not OWNER_TRAILER.search(message):
            deny_role_files(files, f"Commit {sha[:9]}")


DOTFILES_ISSUE = re.compile(r"(?:([\w.-]+/)?dotfiles)#(\d{3,6})\b")
FIRST_REFS = re.compile(r"\bRefs\s+((?:[\w.-]+/)?[\w.-]*)#\d+")
REMOTE_REPO = re.compile(r"[:/]([\w.-]+/[\w.-]+?)(?:\.git)?/?$")


def dotfiles_repo(spec):
    """`owner/dotfiles`: DOTFILES_REPO, else the owner on a `<owner>/dotfiles#N` ref, else the dotfiles checkout's origin."""
    if os.environ.get("DOTFILES_REPO"):
        return os.environ["DOTFILES_REPO"]
    for item in DOTFILES_ISSUE.finditer(spec):
        if item.group(1):
            return item.group(1) + "dotfiles"
    url = (gate_run(["git", "-C", os.path.expanduser("~/dotfiles"), "remote", "get-url", "origin"], None) or "").strip()
    match = REMOTE_REPO.search(url)
    return match.group(1) if match else None
BRIEF_LINT_REL = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "..", "..", "..", "script", "brief-lint.sh")
)


def brief_lint_script():
    if os.environ.get("BRIEF_LINT"):
        return os.environ["BRIEF_LINT"]
    if os.path.isfile(BRIEF_LINT_REL):
        return BRIEF_LINT_REL
    dotfiles = os.environ.get("DOTFILES") or os.path.expanduser("~/dotfiles")
    return os.path.join(dotfiles, "script", "brief-lint.sh")


HEREDOC = re.compile(r"(?<!<)<<-?(?!<)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
SPEC_HEREDOC = re.compile(r"(?s)\$\(\s*cat\s*<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1[ \t]*\n(.*?)\n[ \t]*\2[ \t]*\n?\s*\)")
SPEC_CAT = re.compile(r"\$\(\s*(?:cat\s+|<\s*)([^\s()`]+)\s*\)|`\s*cat\s+([^\s`]+)\s*`")
SHELL_EXPANSION = re.compile(r"\$[A-Za-z_{(]|`")


def heredocs(command):
    """[(the line that opens it, its body)] for each heredoc in the command."""
    lines, out, i = command.split("\n"), [], 0
    while i < len(lines):
        line = lines[i]
        i += 1
        for m in HEREDOC.finditer(line):
            body = []
            while i < len(lines) and lines[i].strip() != m.group(2):
                body.append(lines[i])
                i += 1
            i += 1
            out.append((line, "\n".join(body)))
    return out


def brief_text(path):
    """A brief's text: the heredoc in this command that writes it (for `-`, the one that feeds
    worker-start or worker-startup.sh), else the file. None when neither has it."""
    if path == "-":
        found = re.compile(r"\b(?:worker-start|worker-startup\.sh|start-cursor-worker\.sh)\b")
    else:
        found = re.compile(r"(?<![\w./~$-])" + re.escape(path) + r"(?![\w./-])")
    for opener, body in heredocs(RAW_COMMAND):
        if found.search(opener):
            return body + "\n"
    full = os.path.join(GATE_CWD or "", os.path.expanduser(os.path.expandvars(path)))
    try:
        if os.path.isfile(full):
            with open(full, errors="replace") as f:
                return f.read(65536)
    except OSError:
        pass
    return None


def check_brief_lint(brief):
    lint = brief_lint_script()
    if not os.path.isfile(lint):
        deny(f"brief-lint.sh is missing at {lint} (fail closed); see ~/.agents/skills/triage/AGENT-BRIEF.md.")
    tmp = None
    try:
        fd, tmp = tempfile.mkstemp(prefix="guard-brief-", suffix=".md")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(brief or "")
        out = subprocess.run(["bash", lint, tmp], capture_output=True, text=True, timeout=10)
    except Exception:
        deny("brief-lint.sh could not run (fail closed); see ~/.agents/skills/triage/AGENT-BRIEF.md.")
    finally:
        if tmp:
            try:
                os.unlink(tmp)
            except OSError:
                pass
    if out.returncode != 0:
        raw = (out.stdout or out.stderr or "").strip()
        missing = [
            line.split("brief-lint: missing ", 1)[1].strip()
            for line in raw.splitlines()
            if line.startswith("brief-lint: missing ")
        ]
        parts = ", ".join(missing) if missing else raw
        deny(f"Brief is incomplete (missing: {parts}). {raw}\n"
             "Follow ~/.agents/skills/triage/AGENT-BRIEF.md.")


def money_text(text):
    return bool(MONEY_WORD.search(text) or MONEY_ZH.search(text))


def money_or_price_issue(issue):
    """A money or price word in the title, body, or any label. One match keeps the gate."""
    labels = issue.get("labels")
    if labels is None:
        labels = []
    elif not isinstance(labels, list):
        return True
    for label in labels:
        if isinstance(label, dict):
            name = str(label.get("name", ""))
        elif isinstance(label, str):
            name = label
        else:
            continue
        if money_text(name):
            return True
    return money_text("\n".join([str(issue.get("title") or ""), str(issue.get("body") or "")]))


def comment_login(comment):
    author = comment.get("author")
    if isinstance(author, dict):
        return str(author.get("login") or "").strip().lower()
    if isinstance(author, str):
        return author.strip().lower()
    return ""


def comment_is_trusted(comment):
    """Owner association or a grill_approvers login.

    On this fleet every agent posts as the owner, so this is a speed bump against a
    missing login, not proof of which agent wrote the line. team.md says so.
    """
    login = comment_login(comment)
    if not login:
        return False
    if str(comment.get("authorAssociation") or "").strip().upper() == "OWNER":
        return True
    return login in GRILL_APPROVERS


def grill_record_ok(comment):
    """An exact approval line from the repo owner or a configured coordinator login."""
    if not isinstance(comment, dict) or not GRILL_LINE.search(str(comment.get("body") or "").strip()):
        return False
    return comment_is_trusted(comment)


def elon_take_over_ok(comment):
    """The same author check as the grill record. The phrase alone is not enough."""
    if not isinstance(comment, dict):
        return False
    if "elon take over" not in str(comment.get("body") or "").lower():
        return False
    return comment_is_trusted(comment)


def load_issue(number, repo_args):
    raw = gate_run(
        ["gh", "issue", "view", number, *repo_args, "--json", "title,labels,body,comments"], None)
    if raw is None or not str(raw).strip():
        return None
    try:
        issue = json.loads(raw)
    except Exception:
        return None
    if not isinstance(issue, dict):
        return None
    return issue


def named_issues(spec, args):
    """Every issue the spec or `--worktree issue:<n>` names, in the order they appear."""
    found, seen = [], set()

    def add(number, repo_args, repo_name):
        key = (number, repo_name)
        if key in seen:
            return
        seen.add(key)
        shown = f"{repo_name}#{number}" if repo_name else f"#{number}"
        found.append((number, repo_args, shown))

    selector = option_value(args, "--worktree") or ""
    match = re.fullmatch(r"issue:(\d+)", selector)
    if match:
        add(match.group(1), [], "")
    occupied = [item.span() for item in DOTFILES_ISSUE.finditer(spec)]
    first = FIRST_REFS.search(spec)
    # A bare #N follows the repo of the brief's first Refs line when that line names the dotfiles repo.
    bare_in_dotfiles = bool(first and DOTFILES_ISSUE.fullmatch(first.group(0)[len("Refs"):].strip()))
    repo = dotfiles_repo(spec) if occupied else None
    for item in DOTFILES_ISSUE.finditer(spec):
        if repo is None:
            deny("A brief names a dotfiles issue, but the dotfiles repo is unknown. Set DOTFILES_REPO, write "
                 "`<owner>/dotfiles#<n>`, or make ~/dotfiles a checkout with an origin remote.")
        add(item.group(2), ["-R", repo], repo)
    for item in re.finditer(r"(?:issues/|#)(\d{3,6})\b", spec):
        if any(start <= item.start() < end for start, end in occupied):
            continue
        if bare_in_dotfiles and repo:
            add(item.group(1), ["-R", repo], repo)
        else:
            add(item.group(1), [], "")
    return found


def issue_is_exempt(issue):
    names = []
    for label in issue.get("labels") or []:
        if isinstance(label, dict):
            names.append(str(label.get("name") or ""))
        elif isinstance(label, str):
            names.append(label)
    if any(name.strip().lower() in GRILL_EXEMPT_LABELS for name in names):
        return True
    return any(elon_take_over_ok(comment) for comment in issue.get("comments") or [] if isinstance(comment, dict))


def check_grill_gate(args, spec):
    if "fullstack-dev" not in spec:
        return
    refs = named_issues(spec, args)
    if not refs:
        deny("This build worker names no issue number, so a money rule or price issue cannot be told apart from "
             "other work. Name the issue (`#<n>`) in the spec, or use `--worktree issue:<n>`.")
    for number, repo_args, shown in refs:
        issue = load_issue(number, repo_args)
        if issue is None:
            deny(f"Issue {shown} could not be read, so a money rule or price cannot be told apart from other work. "
                 "The build stays stopped until `gh issue view` returns the issue.")
        labels = issue.get("labels")
        comments = issue.get("comments")
        if labels is None:
            labels = []
        if comments is None:
            comments = []
        if not isinstance(labels, list) or not isinstance(comments, list):
            deny(f"Issue {shown} could not be read, so a money rule or price cannot be told apart from other work.")
        issue = dict(issue, labels=labels, comments=comments)
        if issue_is_exempt(issue) or not money_or_price_issue(issue):
            continue
        if not any(grill_record_ok(comment) for comment in comments):
            deny(f"Missing: a comment on {shown} recording the coordinator's approval of the grill results "
                 "(~/dotfiles/templates/agent-team/docs/agents/team.md, Pre-build grill gate). "
                 "The comment is one line, `Grill approved: coordinator <YYYY-MM-DD>`, "
                 "`Grill approved: owner <YYYY-MM-DD>`, or `Grill approved: elon <YYYY-MM-DD>`, "
                 "written by the coordinator or the owner. "
                 "Money rules and prices need that record before the build starts. "
                 "The owner checks the same issue at merge. "
                 "P0 and \"Elon take over\" work are exempt.")


def check_worker_start(args, script=False):
    if script:
        path = option_value(args, "--spec") or option_value(args, "--spec-file")
        brief = brief_text(path) if path else None
        if path and brief is None:
            deny(f"The brief `{path}` could not be read, so the grill check cannot tell which role it names. "
                 "Fix the path (or write the brief first) and start the worker again.")
        spec = "\n".join([" ".join(args), brief]) if brief is not None else RAW_COMMAND
    else:
        if any(option_value(args, f) is not None or f in args for f in REMOTE_FLAGS) and not option_value(args, "--from"):
            deny("This worker starts on another host with no owning lead recorded, so its worker_done would reach nobody. "
                 "Add `--from <your terminal handle>` (the lead who receives worker_done) and start it again.")
        spec_file = option_value(args, "--spec-file")
        if spec_file is not None:
            brief = brief_text(spec_file)
            if brief is None:
                deny(f"The brief `{spec_file}` could not be read. Fix the path (or write the brief first) and start the worker again; "
                     "see ~/.agents/skills/triage/AGENT-BRIEF.md.")
            spec = "\n".join([" ".join(args), brief])
        else:
            brief, spec = inline_spec_text(option_value(args, "--spec") or "", args)
    check_grill_gate(args, spec)
    check_brief_lint(brief)


def inline_spec_text(spec, args):
    """(the brief, the text the grill gate reads) for `--spec`. `$(cat f)`, `$(< f)` and a heredoc inside
    `$(...)` reach the hook unexpanded, so read them here. Any other expansion, or a file the hook cannot
    read, falls back to the whole command, so the grill check is never skipped."""
    texts = []

    def expand(m):
        text = m.group(3) + "\n" if m.re is SPEC_HEREDOC else brief_text(m.group(1) or m.group(2))
        texts.append(text)
        return text or ""

    brief = SPEC_CAT.sub(expand, SPEC_HEREDOC.sub(expand, spec))
    rest = SPEC_CAT.sub("", SPEC_HEREDOC.sub("", spec))
    if None in texts or SHELL_EXPANSION.search(rest):
        return spec, RAW_COMMAND
    return brief, "\n".join([" ".join(args), *texts])


TEST_IDENTITY = "test@example.invalid"


def check_test_identity(base, args):
    """Refuse a commit or push signed as the test suites' identity outside a temp checkout (#844)."""
    if base != "git":
        return
    verb = git_verb(args)[0]
    if verb not in ("commit", "push"):
        return
    root = (gate_run(["git", "rev-parse", "--show-toplevel"], None) or "").strip()
    if not root:
        return
    temp = os.path.realpath(tempfile.gettempdir())
    if os.path.realpath(root).startswith(temp + os.sep):
        return
    idents = " ".join(gate_run(["git", "var", name], None) or "" for name in ("GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"))
    if TEST_IDENTITY in idents or TEST_IDENTITY in RAW_COMMAND:
        deny(f"Git identity {TEST_IDENTITY} belongs to the test suites and is refused for real commits and pushes. "
             "Unset GIT_AUTHOR_EMAIL and GIT_COMMITTER_EMAIL (and any `-c user.email=`), or fix `git config user.email`, then retry.")


def check_unread_mail(base, args):
    """Refuse `git push` and `gh pr create` while this worker has unread coordinator mail (#3417): a course
    correction that arrived mid turn has to be read before the work it replaces ships. One bounded read-only
    peek, which fails open when `orca` is missing, slow or unreadable.

    It runs only when the session's brief names the terminal or dispatch in the environment. That is what a
    dispatched worker looks like, and it keeps a coordinator, and a test run inside an Orca terminal, off the
    live inbox."""
    if base == "git":
        if git_verb(args)[0] != "push":
            return
    elif not (base == "gh" and args[:2] == ["pr", "create"]):
        return
    brief = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
    for flag, name in (("--terminal", "ORCA_TERMINAL_HANDLE"), ("--dispatch", "ORCA_DISPATCH_ID")):
        value = (os.environ.get(name) or "").strip()
        if value and value in brief:
            target = [flag, value]
            break
    else:
        return
    try:
        out = subprocess.run(["orca", "orchestration", "check", "--peek", "--json", *target],
                             capture_output=True, text=True, timeout=3)
        unread = json.loads(out.stdout)["result"]["messages"]
    except Exception:
        return
    if out.returncode == 0 and isinstance(unread, list) and unread:
        deny(f"This worker has {len(unread)} unread coordinator message(s), and one may replace the work you are "
             "about to ship. Run `orca orchestration check` and act on them first, then push or open the PR.")


SETTLED_STATES = ("succeeded", "failed", "stopped", "abandoned", "rejected")


def check_settled_recipient(base, args):
    """Refuse mail to a terminal whose every dispatch is settled or released: Orca would open a
    "New messages" follow-up dispatch on that dead terminal and it would fail with terminal_exited (#1221).
    Fails open when the worker list cannot be read."""
    if base == "orca" and args[:2] == ["orchestration", "send"]:
        pass
    elif base != "orca-reply.sh":
        return
    target = option_value(args, "--to")
    if not target or not target.startswith(("term_", "ctx_", "dispatch:")):
        return
    dispatch = target.removeprefix("dispatch:")
    out = gate_run(["orca", "orchestration", "worker-list", "--json", "--limit", "100"], None)
    try:
        workers = json.loads(out)["result"]["workers"]
    except Exception:
        return
    rows = [w for w in workers if isinstance(w, dict) and (w.get("terminal") == target or w.get("dispatchId") == dispatch)]
    if rows and all(w.get("terminalState") == "released" or w.get("state") in SETTLED_STATES for w in rows):
        deny(f"{target} belongs to a settled or released dispatch, so mail to it would open a 'New messages' follow-up "
             "that fails with terminal_exited. Start a fresh dispatch for the new work instead.")


VALID_ORCA_SEND_TYPES = {
    "status", "dispatch", "worker_done", "merge_ready",
    "escalation", "handoff", "decision_gate", "question", "heartbeat",
}
XCODEBUILD_VALUE_FLAGS = {
    "-scheme", "-destination", "-project", "-workspace", "-configuration",
    "-derivedDataPath", "-resultBundlePath", "-xcconfig", "-arch", "-sdk",
    "-toolchain", "-target", "-only-testing", "-skip-testing",
}
REMOTE_BUILD_OR_TEST_RE = re.compile(
    r"(?i)(?:^|[\s;&|()])(?:"
    r"xcodebuild\b|xcrun\s+simctl\b|\bsimctl\b|\bemulator\b|\badb\b|\./gradlew\b|\bgradle\b|"
    r"playwright\b|bunx?\s+(?:run\s+)?(?:test(?::\S*)?|build|playwright)\b|"
    r"(?:npm|pnpm|yarn)\s+(?:run\s+)?(?:test(?::\S*)?|build)\b|"
    r"pytest\b|unittest\b|vitest\b|jest\b|cargo\s+(?:test|build)\b|go\s+test\b|"
    r"swift\s+(?:test|build)\b|next\s+build\b|tsc\b|heavy-gate\.sh\b)"
)
RM_SECRET_CONFIG_RE = re.compile(
    r"(?i)(?:\b(?:secret|secrets|smtp|token|tokens|credential|credentials|keychain|"
    r"oauth|password|passwords|api[_ -]?key|wiring)\b|"
    r"\bpass\s+(?:store|entry|show)\b|\benv\s*(?:var|file|key|wiring)\b|\.env\b|"
    r"\b(?:host|missing|service)\s+config\b)"
)
MERGED_PR_CITE_RE = re.compile(
    r"(?i)(?:\bpr\s*#?\d+\b|pull/\d+|\bmerged\b[^.\n]{0,30}#\d+|#\d+[^.\n]{0,30}\bmerged\b)"
)
POLLING_LOOP_ORCA_RE = re.compile(
    r"\borca(?:-dev)?\s+(?:orchestration\s+(?:worker-list|check|worker-show|worker-read)|terminal\s+read)\b"
)
POLLING_LOOP_CONSTRUCT_RE = re.compile(
    r"(?:^|[;\n|&({])\s*(?:while|until|for)\b|\bwatch\b[^\n]*\borca(?:-dev)?\b"
)
POLLING_SLEEP_RE = re.compile(r"(?:^|[;\n|&({])\s*sleep\s+\d")


def _shell_wrapped_script(base, args):
    """If base is a shell invoking a script file, return (script_basename, script_args), else (base, args)."""
    if base in SHELLS or base in {"source", "."}:
        idx = next((i for i, a in enumerate(args) if not a.startswith("-")), None)
        if idx is not None and not any(re.match(r"^-[A-Za-z]*c[A-Za-z]*$", a) for a in args[:idx]):
            return os.path.basename(args[idx]), args[idx + 1:]
    return base, args


def check_polling_loop(command):
    """R3: refuse polling loops (while/until/for/watch/sleep) calling orca worker-list/check/terminal read."""
    masked = mask_inert_text(command)
    if not POLLING_LOOP_ORCA_RE.search(masked):
        return
    if POLLING_LOOP_CONSTRUCT_RE.search(masked) or POLLING_SLEEP_RE.search(masked):
        deny(
            "Polling loops calling `orca` (`worker-list`, `check`, or `terminal read` in a `while`/`until`/`for`/`watch`/`sleep` loop) "
            "are refused (R3). Wait with `orca orchestration check --run <run_id> --wait "
            "--types worker_done,escalation,status,question,decision_gate --timeout-ms 900000` (run_in_background: true) "
            "and inspect stalls with `~/.claude/skills/orca-team/worker-watch.sh <run_id>`."
        )


def _check_xcodebuild_qa_sdet(args):
    """R4: refuse xcodebuild test without -only-testing: inside qa-sdet."""
    has_test_action = False
    has_only_testing = False
    i = 0
    while i < len(args):
        tok = args[i]
        if tok.startswith("-only-testing:"):
            has_only_testing = True
            i += 1
            continue
        if tok in XCODEBUILD_VALUE_FLAGS:
            if tok == "-only-testing":
                has_only_testing = True
            i += 2
            continue
        if tok in ("test", "test-without-building"):
            has_test_action = True
        i += 1
    if has_test_action and not has_only_testing:
        deny(
            "`xcodebuild test` without `-only-testing:` is refused inside `qa-sdet` (R4). "
            "Scope the run with `-only-testing:<Target>/<Suite>`, for example "
            "`~/dotfiles/script/heavy-gate.sh --weight 2 -- xcodebuild test -scheme <Scheme> -only-testing:<Target>/<Suite>`."
        )


def _orca_warning_error(payload, result, cmd_str):
    for container in (result, payload):
        warnings = container.get("warnings")
        if warnings is None:
            continue
        if not isinstance(warnings, list):
            return (
                f"`{cmd_str}` returned a non-list `warnings` field; "
                f"run `{cmd_str}` by hand and retry the label removal"
            )
        for entry in warnings:
            text = str(entry)
            if re.search(r"\bobservations?\b.*\bincomplete\b", text, re.I) or (
                re.search(r"showing (?:only )?the newest\b", text, re.I)
                and re.search(r"\bpaired servers?\b", text, re.I)
            ):
                return (
                    f"`{cmd_str}` returned an incomplete or capped warning ({text}); "
                    f"run `{cmd_str}` by hand and retry the label removal"
                )
    return None


def _orca_json_result(subargs):
    """Run `orca orchestration <subargs>` and return (result_dict, error_str)."""
    cmd_str = "orca orchestration " + " ".join(subargs)
    out = gate_run(["orca", "orchestration"] + list(subargs), None)
    if out is None:
        return None, f"`{cmd_str}` failed or timed out; run `{cmd_str}` by hand and retry the label removal"
    try:
        payload = json.loads(out)
    except Exception:
        return None, f"`{cmd_str}` returned invalid JSON; run `{cmd_str}` by hand and retry the label removal"
    if not isinstance(payload, dict) or payload.get("ok") is False:
        return None, f"`{cmd_str}` returned an error response; run `{cmd_str}` by hand and retry the label removal"
    result = payload.get("result")
    if not isinstance(result, dict):
        return None, f"`{cmd_str}` response missing `result` object; run `{cmd_str}` by hand and retry the label removal"
    warn_err = _orca_warning_error(payload, result, cmd_str)
    if warn_err:
        return None, warn_err
    return result, None


def _orca_list_pages(subargs, list_key):
    """Collect every result page of an Orca list command; return (pages, error_str)."""
    pages = []
    cursor = None
    seen = set()
    base_cmd = "orca orchestration " + " ".join(subargs)
    while True:
        cmd_args = list(subargs) + (["--cursor", cursor] if cursor is not None else [])
        result, err = _orca_json_result(cmd_args)
        if err:
            return None, err
        if not isinstance(result.get(list_key), list):
            return None, (
                f"`{base_cmd}` response missing `{list_key}` list; "
                f"run `{base_cmd}` by hand and retry the label removal"
            )
        pages.append(result)
        if "page" in result and result["page"] is not None:
            page = result["page"]
            if not isinstance(page, dict) or not isinstance(page.get("hasMore"), bool):
                return None, (
                    f"`{base_cmd}` returned a malformed `page` object; "
                    f"run `{base_cmd}` by hand and retry the label removal"
                )
            cursor = page.get("nextCursor") if page["hasMore"] else None
            if page["hasMore"] and cursor is None:
                return None, (
                    f"`{base_cmd}` reported `hasMore: true` without `nextCursor`; "
                    f"run `{base_cmd}` by hand and retry the label removal"
                )
        else:
            cursor = result.get("nextCursor")
        if cursor is None:
            return pages, None
        if not isinstance(cursor, str) or not cursor or cursor in seen:
            return None, (
                f"`{base_cmd}` returned an invalid or repeated `nextCursor`; "
                f"run `{base_cmd}` by hand and retry the label removal"
            )
        seen.add(cursor)


def _task_matches_issue(task, issue_num):
    """Match issue_num by title first, then Refs: lines, then full spec only when neither names an issue."""
    target_pat = re.compile(rf"(?:#|\bissue(?::\s*|[-/\s])?){re.escape(str(issue_num))}(?!\d)", re.I)
    any_issue_pat = re.compile(r"(?:#|\bissue(?::\s*|[-/\s])?)\d+", re.I)
    title_fields = " ".join(str(task.get(k) or "") for k in ("task_title", "title", "display_name"))
    if any_issue_pat.search(title_fields):
        return bool(target_pat.search(title_fields))
    spec = str(task.get("spec") or "")
    refs_lines = [ln for ln in spec.splitlines() if re.match(r"^\s*(?:[-*]\s+)?Refs\s*:", ln, re.I)]
    if refs_lines:
        return bool(target_pat.search("\n".join(refs_lines)))
    return bool(target_pat.search(spec))


def _active_worker_holding_issue(issue_num):
    """R8: return (holder_id, error_str); fail closed when Orca worker/task data cannot be read."""
    sweep_args = [
        "worker-list",
        "--full",
        "--include-remote",
        "--terminal-state",
        "active",
        "--limit",
        "100",
        "--json",
    ]
    sweep_cmd = "orca orchestration " + " ".join(sweep_args)
    first_pages, err = _orca_list_pages(sweep_args, "workers")
    if err:
        return None, err

    seen_dispatches = {}
    extra_live = []

    def _collect_live(pages, default_run_id=None):
        for page in pages:
            for w in page["workers"]:
                if not (
                    isinstance(w, dict)
                    and w.get("terminalState") != "released"
                    and w.get("workerState") not in SETTLED_STATES
                ):
                    continue
                rid_raw = w.get("runId")
                rid = rid_raw.strip() if isinstance(rid_raw, str) and rid_raw.strip() else default_run_id
                disp = w.get("dispatchId")
                if isinstance(disp, str) and disp:
                    if disp in seen_dispatches:
                        if not seen_dispatches[disp][1] and rid:
                            seen_dispatches[disp] = (seen_dispatches[disp][0], rid)
                        continue
                    seen_dispatches[disp] = (w, rid)
                else:
                    extra_live.append((w, rid))

    scope = first_pages[0].get("scope")
    scope_source = scope.get("source") if isinstance(scope, dict) else None
    scope_run = (
        scope["run"].strip()
        if isinstance(scope, dict) and isinstance(scope.get("run"), str) and scope["run"].strip()
        else None
    )
    _collect_live(first_pages, default_run_id=scope_run)

    if scope_source != "all":
        run_args = ["run-list", "--limit", "100", "--json"]
        run_cmd = "orca orchestration " + " ".join(run_args)
        run_pages, run_err = _orca_list_pages(run_args, "runs")
        if run_err:
            return None, run_err
        run_ids = []
        for page in run_pages:
            for r in page["runs"]:
                if not isinstance(r, dict) or not isinstance(r.get("id"), str) or not r["id"].strip():
                    return None, (
                        f"`{run_cmd}` returned a malformed run entry; "
                        f"run `{run_cmd}` by hand and retry the label removal"
                    )
                rid = r["id"].strip()
                if rid not in run_ids:
                    run_ids.append(rid)
        for rid in run_ids:
            r_pages, r_err = _orca_list_pages(sweep_args + ["--run", rid], "workers")
            if r_err:
                return None, r_err
            _collect_live(r_pages, default_run_id=rid)

    live_entries = list(seen_dispatches.values()) + extra_live
    if not live_entries:
        return None, None

    task_run_ids = []
    for w, rid in live_entries:
        tid = w.get("taskId")
        if isinstance(tid, str) and tid.strip() and rid and rid not in task_run_ids:
            task_run_ids.append(rid)

    tasks_by_run = {}
    for rid in task_run_ids:
        t_args = ["task-list", "--run", rid, "--full", "--json"]
        t_cmd = "orca orchestration " + " ".join(t_args)
        t_res, t_err = _orca_json_result(t_args)
        if t_err:
            return None, t_err
        t_rows = t_res.get("tasks")
        if not isinstance(t_rows, list):
            return None, (
                f"`{t_cmd}` response missing `tasks` list; "
                f"run `{t_cmd}` by hand and retry the label removal"
            )
        idx = {}
        for t in t_rows:
            if isinstance(t, dict) and isinstance(t.get("id"), str) and t["id"]:
                idx[t["id"]] = t
        tasks_by_run[rid] = idx

    issue_str = re.escape(str(issue_num))
    ws_pat = re.compile(rf"(?:^|[^A-Za-z0-9]|issue){issue_str}(?:[^A-Za-z0-9]|$)", re.I)

    for w, rid in live_entries:
        tid_raw = w.get("taskId")
        tid = tid_raw.strip() if isinstance(tid_raw, str) else ""
        disp_id = w.get("dispatchId") or w.get("agentTerminalHandle") or tid or "active-worker"
        task = tasks_by_run.get(rid, {}).get(tid) if (rid and tid) else None
        if task is not None:
            if _task_matches_issue(task, issue_num):
                return disp_id, None
            continue
        proj = w.get("projection")
        ws_obj = proj.get("workspace") if isinstance(proj, dict) else None
        ws_raw = ws_obj.get("id") if isinstance(ws_obj, dict) else ""
        ws_str = ws_raw.strip() if isinstance(ws_raw, str) else ""
        ws_path = ws_str.split("::", 1)[1] if "::" in ws_str else ws_str
        ws_leaf = os.path.basename(ws_path.rstrip("/\\"))
        if not ws_leaf:
            return None, (
                f"live worker `{disp_id}` has no task row and no workspace in `projection.workspace.id`; "
                f"run `{sweep_cmd}` by hand and retry the label removal"
            )
        if ws_pat.search(ws_leaf):
            return disp_id, None
    return None, None


GH_ISSUE_EDIT_VALUE_FLAGS = {
    "--add-assignee", "--add-blocked-by", "--add-blocking", "--add-label",
    "--add-project", "--add-sub-issue", "--attach",
    "-b", "--body", "-F", "--body-file", "-m", "--milestone", "--parent",
    "--remove-assignee", "--remove-blocked-by", "--remove-blocking",
    "--remove-label", "--remove-project", "--remove-sub-issue",
    "-t", "--title", "--type", "-R", "--repo",
}
GH_ISSUE_URL_RE = re.compile(r"https?://[^/\s]+/[^/\s]+/[^/\s]+/issues/(\d+)/?(?:[?#]\S*)?")


def _gh_subcommand(args, group):
    """Parse `gh [-R repo] <group> [-R repo] <subcmd> ...`, returning (subcmd, rest)."""
    def skip_repo_and_redirects(idx):
        while idx < len(args):
            a = args[idx]
            if a in ("-R", "--repo") and idx + 1 < len(args):
                idx += 2
            elif a.startswith("--repo=") or (a.startswith("-R") and len(a) > 2):
                idx += 1
            elif REDIRECT_WORD.match(a):
                idx += 2 if REDIRECT_WORD.fullmatch(a) else 1
            else:
                break
        return idx

    i = skip_repo_and_redirects(0)
    if i >= len(args) or args[i] != group:
        return None, []
    i = skip_repo_and_redirects(i + 1)
    if i >= len(args):
        return None, []
    return args[i], args[i + 1:]


def _gh_issue_subcommand(args):
    """Parse `gh [-R repo] issue [-R repo] <subcmd> ...`, returning (subcmd, rest)."""
    return _gh_subcommand(args, "issue")


def _gh_issue_edit_operands(rest):
    operands, i, opts_done = [], 0, False
    while i < len(rest):
        a = rest[i]
        if REDIRECT_WORD.match(a):
            i += 2 if REDIRECT_WORD.fullmatch(a) else 1
            continue
        if not opts_done and a == "--":
            opts_done = True
            i += 1
            continue
        if not opts_done and a in GH_ISSUE_EDIT_VALUE_FLAGS:
            i += 2 if i + 1 < len(rest) else 1
            continue
        if not opts_done and a.startswith("-"):
            i += 1
            continue
        operands.append(a)
        i += 1
    return operands


def _parse_gh_issue_number(operand):
    m = re.fullmatch(r"#?(\d+)", operand)
    if m:
        return m.group(1)
    m = GH_ISSUE_URL_RE.fullmatch(operand)
    if m:
        return m.group(1)
    return None


def _strip_redirect_tokens(args):
    out, i = [], 0
    while i < len(args):
        a = args[i]
        if REDIRECT_WORD.match(a):
            i += 2 if REDIRECT_WORD.fullmatch(a) else 1
            continue
        out.append(a)
        i += 1
    return out


def _sed_inplace_targets(args):
    in_place, has_script, opts_done, operands, i = False, False, False, [], 0
    while i < len(args):
        a = args[i]
        if REDIRECT_WORD.match(a):
            i += 2 if REDIRECT_WORD.fullmatch(a) else 1
            continue
        if not opts_done and a == "--":
            opts_done = True
            i += 1
            continue
        if not opts_done and a.startswith("--"):
            if a == "--in-place" or a.startswith("--in-place="):
                in_place = True
            elif a in ("--expression", "--file"):
                has_script = True
                i += 1
            elif a.startswith(("--expression=", "--file=")):
                has_script = True
            elif a == "--line-length":
                i += 1
            i += 1
            continue
        if not opts_done and a.startswith("-") and len(a) > 1:
            flags = a[1:]
            j = 0
            while j < len(flags):
                ch = flags[j]
                if ch == "i":
                    in_place = True
                    if j + 1 < len(flags):
                        break
                    if i + 1 < len(args) and args[i + 1] == "":
                        i += 1
                    break
                if ch in ("e", "f"):
                    has_script = True
                    if j + 1 < len(flags):
                        break
                    i += 1
                    break
                if ch == "l":
                    if j + 1 < len(flags):
                        break
                    i += 1
                    break
                j += 1
            i += 1
            continue
        operands.append(a)
        i += 1
    if not in_place:
        return []
    return operands if has_script else operands[1:]


def _is_git_tracked(full):
    root = git_root_of(full)
    if not root:
        return False
    abs_full = os.path.abspath(full)
    target = os.path.join(os.path.realpath(os.path.dirname(abs_full)), os.path.basename(abs_full))
    rel = os.path.relpath(target, os.path.realpath(root)).replace("\\", "/")
    if rel.startswith("../"):
        return False
    if rel == ".":
        return bool(git_out("ls-files", cwd=root))
    return bool(git_out("ls-files", "--", rel, cwd=root))


def _gh_flag_values(args, names):
    vals, i = [], 0
    while i < len(args):
        a = args[i]
        if a in names and i + 1 < len(args):
            vals.append(args[i + 1])
            i += 2
            continue
        matched = False
        for n in names:
            if a.startswith(n + "="):
                vals.append(a.split("=", 1)[1])
                matched = True
                break
        i += 1 if matched else 1
    return vals


GH_API_ISSUE = re.compile(r"(?:https?://[^/\s]+/(?:api/v3/)?|/)?repos(?:itories)?/[^=\s]+?/issues/[^/?#\s]+/?(?:[?#]\S*)?")
GH_API_METHOD = re.compile(r"--method(?:=(.+))?|-i?X=?(.*)")


def _gh_api_edits_issue(args):
    """True for a `gh api` write to one issue: its REST endpoint, or the GraphQL `updateIssue` mutation."""
    if args[:1] != ["api"]:
        return False
    if "graphql" in args:
        return any(re.search(r"\bupdateIssue\b", a) for a in args)
    if not any(GH_API_ISSUE.fullmatch(a) for a in args):
        return False
    # `gh api` uses the last method it is given. With none, it sends a POST when it has fields.
    method = "POST" if any(a.startswith(("-f", "-F", "--field", "--raw-field", "--input")) for a in args) else "GET"
    for i, a in enumerate(args):
        flag = GH_API_METHOD.fullmatch(a)
        if flag:
            method = flag.group(1) or flag.group(2) or "".join(args[i + 1:i + 2])
    return method.upper() not in ("GET", "HEAD")


def check_no_prose_bash(segment, base, args, cwd=None):
    """R2, R4, R5, R6, R7, R8 bash-side rules (runs before secrets/risky only where non-conflicting)."""
    role = effective_session_role()
    worker_role = stamped_worker_session()
    script_base, script_args = _shell_wrapped_script(base, args)

    # R2: orca orchestration reply / send --on / invalid --type; R5: workers no run-use; R7: RM escalations
    if base in ("orca", "orca-dev") and len(args) >= 2 and args[0] == "orchestration":
        sub = args[1]
        if sub == "reply":
            deny(
                "Bare `orca orchestration reply` is refused because it leaves idle workers asleep (R2). "
                "Use `~/dotfiles/script/orca-reply.sh --to <terminal-handle> --id <message-id> --body \"<text>\"` instead."
            )
        if sub == "run-use" and worker_role:
            deny(
                "`orca orchestration run-use` is coordinator-only and refused for worker sessions (R5). "
                "Only the coordinator runs it on takeover via `~/dotfiles/script/elon-startup.sh`."
            )
        if sub == "send":
            msg_type = option_value(args, "--type")
            if msg_type is not None and msg_type not in VALID_ORCA_SEND_TYPES:
                valid = ", ".join(sorted(VALID_ORCA_SEND_TYPES))
                deny(
                    f"`orca orchestration send --type {msg_type}` is invalid and refused (R2). "
                    f"Use a valid Orca --type ({valid}), for example `--type status` or `--type handoff`."
                )
            on_host = option_value(args, "--on")
            if on_host is not None or "--on" in args:
                to_target = option_value(args, "--to") or ""
                if not to_target.startswith("bot:"):
                    deny(
                        "`orca orchestration send --on` to a regular worker is refused (R2). "
                        "Reach a remote worker with `orca terminal send --environment <host> --terminal <handle> --text \"<msg>\" --enter` "
                        "or `~/dotfiles/script/orca-reply.sh --to <handle> --subject \"<s>\" --body \"<text>\"`."
                    )
        if role == "release-manager" and sub in ("send", "ask"):
            msg_type = option_value(args, "--type") or ""
            if sub == "ask" or msg_type in ("escalation", "question"):
                parts = [
                    option_value(args, "--subject") or "",
                    option_value(args, "--body") or "",
                    option_value(args, "--question") or "",
                ]
                bf = option_value(args, "--body-file")
                if bf and bf != "-":
                    try:
                        with open(os.path.join(cwd or GATE_CWD or os.getcwd(), os.path.expanduser(bf)), errors="replace") as fh:
                            parts.append(fh.read(65536))
                    except OSError:
                        pass
                msg_text = "\n".join(parts)
                if RM_SECRET_CONFIG_RE.search(msg_text) and "checked stores:" not in msg_text.lower():
                    deny(
                        "Release-manager secret/config escalations without a `Checked stores:` proof line are refused (R7). "
                        "Inspect all fleet stores first (hosts, ~/.config, /opt/secrets-gate, `pass ls`, Keychain without -w, sibling configs) "
                        "and include `Checked stores: hosts=...; ~/.config=...; /opt/secrets-gate=...; pass=...; keychain=...; sibling=...; reason=...`."
                    )

    # R4 & R5: git subcommand checks
    if base == "git":
        sub, rest, _cdir = git_subcommand(args)
        if sub == "rebase" and worker_role and "--abort" not in rest:
            deny(
                "Worker `git rebase` is refused (R4). "
                "Update your branch with `git fetch origin main && git merge origin/main` instead "
                "(only `git rebase --abort` is allowed to exit an in-progress rebase)."
            )
        if sub == "commit" and any(a == "--allow-empty" for a in rest):
            deny(
                "`git commit --allow-empty` is refused (R4). "
                "Make a real change or rerun CI with `gh run rerun <run_id> --failed`."
            )
        if sub == "push" and role == "qa-sdet":
            deny(
                "`git push` is refused for `qa-sdet` (R5). "
                "Post your Verdict with `~/dotfiles/script/post-verdict.sh` or report findings to the builder/coordinator."
            )
        if role == "secops-finops" and sub in (MAIN_CHECKOUT_MUTATING_GIT | {"push", "rm", "mv"}):
            deny(
                f"`git {sub}` is refused for `secops-finops`: this is a read-only role (R5). "
                "Post audit/reconciliation findings on the GitHub issue or PR instead."
            )
        if role == "release-manager" and sub == "commit" and is_release_manager_deploy_mode(cwd):
            deny(
                "`git commit` is refused for `release-manager` in deploy mode (R5). "
                "Record deploy state in deploy logs and PR comments, or work on a `role:ops` branch `mingster/issue-<N>`."
            )

    # R5: release-manager deploy mode no PR create, never ship.sh
    if role == "release-manager":
        if script_base == "ship.sh":
            deny(
                "`release-manager` never runs `ship.sh` (R5). "
                "Push your branch, open the PR, and hand it to `fleet-watch` or the PR owner to merge."
            )
        if base == "gh" and args[:2] == ["pr", "create"] and is_release_manager_deploy_mode(cwd):
            deny(
                "`gh pr create` is refused for `release-manager` in deploy mode (R5). "
                "Deploy runs never open PRs; switch to a `role:ops` ticket branch `mingster/issue-<N>` for ops PRs."
            )

    # R4: qa-sdet xcodebuild test without -only-testing:
    if role == "qa-sdet":
        if base == "xcodebuild":
            _check_xcodebuild_qa_sdet(args)
        elif script_base == "heavy-gate.sh" and "--" in script_args:
            after = script_args[script_args.index("--") + 1:]
            if after and os.path.basename(after[0]) == "xcodebuild":
                _check_xcodebuild_qa_sdet(after[1:])

    # R6: fullstack-dev and qa-sdet running builds/simulators/tests over ssh
    if base == "ssh" and (is_builder_stamp(role) or role == "qa-sdet"):
        _opts, dest, cmd_idx = ssh_argv(args)
        if dest is not None and cmd_idx < len(args):
            remote_cmd = " ".join(args[cmd_idx:])
            if REMOTE_BUILD_OR_TEST_RE.search(remote_cmd):
                deny(
                    f"Running builds, simulators, or tests over `ssh` is refused for `{role}` (R6). "
                    "Ask the coordinator with `orca orchestration ask --from <handle> --question '...'` "
                    "to dispatch the job on a host that supports it via `~/dotfiles/script/worker-startup.sh --on <host>`."
                )

    # R7: block pass show (and bare pass <entry>) and security find-*-password -w/-g
    if base == "pass":
        pos = [a for a in args if not a.startswith("-")]
        if pos and (pos[0] == "show" or pos[0] not in {"ls", "list", "find", "init", "git", "version", "help"}):
            deny(
                "`pass show` prints raw secret values into the session log and is refused (R7). "
                "List entry names with `pass ls` instead."
            )
    if base == "security" and args:
        idx = 0
        while idx < len(args) and args[idx].startswith("-") and len(args[idx]) > 1:
            a = args[idx]
            if a == "--":
                idx += 1
                break
            if a.startswith("--"):
                idx += 1
                continue
            # macOS security(1) uses getopt("hilqp:v"): only -p takes an argument.
            p_pos = a.find("p", 1)
            if p_pos != -1 and p_pos == len(a) - 1 and idx + 1 < len(args):
                idx += 2
            else:
                idx += 1
        sub = args[idx] if idx < len(args) else ""
        sub_args = args[idx + 1:] if idx < len(args) else []
        opts = sub_args[:sub_args.index("--")] if "--" in sub_args else sub_args
        if re.fullmatch(r"find-[a-z-]+-password", sub):
            has_secret_flag = any(
                a in ("-w", "-g") or (a.startswith("-") and not a.startswith("--") and any(ch in a[1:] for ch in "wg"))
                for a in opts
            )
            if has_secret_flag:
                deny(
                    f"`security {sub} -w/-g` prints raw Keychain secret values and is refused (R7). "
                    f"Omit `-w` and `-g` (`security {sub} -s <service>`) or use `security dump-keychain` to inspect item names only."
                )
        elif sub == "dump-keychain":
            has_decrypt_flag = any(
                a.startswith("-") and not a.startswith("--") and "d" in a[1:]
                for a in opts
            )
            if has_decrypt_flag:
                deny(
                    "`security dump-keychain -d` dumps decrypted Keychain secret data and is refused (R7). "
                    "Use `security dump-keychain` without `-d` to inspect item labels and accounts only."
                )

    # R8: gh issue close as completed without merged PR; gh issue edit --remove-label status:進行中 with live worker
    if base == "gh":
        issue_sub, issue_rest = _gh_issue_subcommand(args)
        if is_builder_stamp(role) and (issue_sub == "edit" or _gh_api_edits_issue(args)):
            deny(
                "Editing a GitHub issue is refused for a builder: the live issue's `## Allowed files` sets your scope (#3430). "
                "Ask the coordinator with `orca orchestration ask --from <handle> --question '<the change you need>'`, "
                "or add a comment with `gh issue comment`."
            )
        if issue_sub == "close":
            reasons = [r.strip().lower() for r in _gh_flag_values(issue_rest, ("--reason", "-r"))]
            non_completed = any(r in ("not planned", "not_planned", "duplicate") for r in reasons)
            if not non_completed:
                comments = _gh_flag_values(issue_rest, ("--comment", "-c"))
                joined = "\n".join(comments)
                if not MERGED_PR_CITE_RE.search(joined):
                    deny(
                        "Closing an issue as completed requires citing the merged PR in `--comment` (R8). "
                        'Run `gh issue close <n> --comment "Closed by merged PR #<pr>"` or pass `--reason "not planned"`.'
                    )
        elif issue_sub == "edit":
            removed = []
            for val in _gh_flag_values(issue_rest, ("--remove-label",)):
                removed.extend(item.strip() for item in val.split(",") if item.strip())
            if "status:進行中" in removed:
                operands = _gh_issue_edit_operands(issue_rest)
                if not operands:
                    deny(
                        "Removing `status:進行中` via `gh issue edit` is refused because the issue number could not be read (none given) (R8). "
                        "Retry with plain issue numbers (for example `gh issue edit 123 --remove-label status:進行中`)."
                    )
                issue_nums, seen = [], set()
                for op in operands:
                    num = _parse_gh_issue_number(op)
                    if not num:
                        deny(
                            f"Removing `status:進行中` via `gh issue edit` is refused because the issue number could not be read (`{op}`) (R8). "
                            "Retry with plain issue numbers (for example `gh issue edit 123 --remove-label status:進行中`)."
                        )
                    if num not in seen:
                        seen.add(num)
                        issue_nums.append(num)
                for num in issue_nums:
                    holder, err = _active_worker_holding_issue(num)
                    if err:
                        deny(
                            f"Removing `status:進行中` from #{num} is refused because the Orca worker list could not be read ({err}) (R8). "
                            "Verify Orca is reachable with `orca orchestration worker-list --full --include-remote --terminal-state active --limit 100 --json`, confirm no active worker holds "
                            f"#{num}, and retry `gh issue edit {num} --remove-label status:進行中`."
                        )
                    if holder:
                        deny(
                            f"Removing `status:進行中` from #{num} is refused while an active worker (`{holder}`) holds it (R8). "
                            "Wait for the worker to settle or release it with `~/.claude/skills/orca-team/worker-pane-close.sh --release <dispatch_id>` first."
                        )


def check_tmp_and_role_bash_writes(segment, base, args, cwd=None):
    """R5 bash write redirects/in-place edits/removals and R8 ad-hoc /tmp/ scratch writes & mv node_modules to /tmp.
    Runs after check_secrets_dir so secrets-dir denials keep their higher-priority message."""
    eff_cwd = cwd or GATE_CWD or os.getcwd()
    clean_args = _strip_redirect_tokens(args)
    # R8: moving node_modules to /tmp
    if base == "mv":
        operands = [a for a in clean_args if not a.startswith("-")]
        if len(operands) >= 2:
            sources, dest = operands[:-1], operands[-1]
            if any("node_modules" in s for s in sources) and _is_tmp_scratch_path(dest, eff_cwd):
                deny(
                    "Moving `node_modules` into `/tmp` is blocked (R8). "
                    "Use `~/.node-modules-store/` or remove/reinstall inside the worktree instead (`~/.cache/agent-team/`)."
                )

    write_targets = [(t, True) for t in extract_redirect_targets(segment)]
    removal_targets = []
    if base in {"mkdir", "touch", "tee", "truncate"}:
        content_write = base != "mkdir"
        opts_done = False
        for a in clean_args:
            if not opts_done and a == "--":
                opts_done = True
            elif not opts_done and a.startswith("-"):
                pass
            else:
                write_targets.append((a, content_write))
    elif base in {"sed", "gsed"}:
        write_targets.extend((t, True) for t in _sed_inplace_targets(args))
    elif base in {"rm", "rmdir"}:
        opts_done = False
        for a in clean_args:
            if not opts_done and a == "--":
                opts_done = True
            elif not opts_done and a.startswith("-"):
                pass
            else:
                removal_targets.append(a)
    elif base in {"cp", "mv", "ln", "install"}:
        operands, target_dir, i, opts_done = [], None, 0, False
        while i < len(clean_args):
            a = clean_args[i]
            if not opts_done and a == "--":
                opts_done = True
            elif not opts_done and a in {"-t", "--target-directory"} and i + 1 < len(clean_args):
                target_dir = clean_args[i + 1]
                i += 1
            elif not opts_done and a.startswith("--target-directory="):
                target_dir = a.split("=", 1)[1]
            elif not opts_done and a.startswith("-"):
                pass
            else:
                operands.append(a)
            i += 1
        if target_dir:
            write_targets.append((target_dir, True))
            if base == "mv":
                removal_targets.extend(operands)
        elif len(operands) >= 2:
            write_targets.append((operands[-1], True))
            if base == "mv":
                removal_targets.extend(operands[:-1])

    for target, content_write in write_targets:
        if _is_tmp_scratch_path(target, eff_cwd):
            deny_tmp_scratch(target)
        full = os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(target.strip("'\""))))
        check_role_write_boundary("Bash", full, cwd=eff_cwd, bash_content_write=content_write)
        check_builder_allowed_files("Bash", full)

    for target in removal_targets:
        full = os.path.normpath(os.path.join(eff_cwd, os.path.expanduser(target.strip("'\""))))
        if _is_git_tracked(full):
            check_role_write_boundary("Bash", full, cwd=eff_cwd, bash_content_write=False)
            check_builder_allowed_files("Bash", full)


def check_team_gates(base, args):
    check_test_identity(base, args)
    check_role_file_gate(base, args)
    check_settled_recipient(base, args)
    check_unread_mail(base, args)
    script_base, script_args = _shell_wrapped_script(base, args)
    if base in ("orca", "orca-dev") and args[:2] == ["orchestration", "worker-start"]:
        extra = " (`--no-parent` is forbidden; worktrees must attach to a repo parent)" if "--no-parent" in args else ""
        deny(
            f"Direct `orca orchestration worker-start` is refused (R1){extra}. "
            "Start every worker through `~/dotfiles/script/worker-startup.sh --run <run_id> --spec <brief-file> "
            "--title '#<issue>|<role>' --from <handle> --name <name>`."
        )
    elif script_base == "worker-startup.sh":
        if "--no-parent" in script_args:
            deny(
                "`--no-parent` is refused on `worker-startup.sh` (R1). "
                "Start workers with `~/dotfiles/script/worker-startup.sh` using `--worktree new-child --base-branch origin/main`."
            )
        if any(a in ("--spec", "--spec-file") or a.startswith(("--spec=", "--spec-file=")) for a in script_args) and not any(
            a in ("--pick-host-only", "--close-after-fails", "--host-check") for a in script_args
        ):
            check_worker_start(script_args, script=True)
    elif script_base == "start-cursor-worker.sh":
        check_worker_start(script_args, script=True)


INTERPRETERS = re.compile(r"^(python[0-9.]*|perl[0-9.]*|ruby[0-9.]*|node|nodejs|php[0-9.]*)$")
INLINE_CODE_FLAG = re.compile(r"^(-[A-Za-z]*[ceEpr]|--eval|--print)$")
GLUED_PERL_CODE = re.compile(r"^-[A-Za-z]*?[eE](.+)$", re.S)  # `perl -esystem...`, `-lesystem`, `-neeval` (#1383)
STARTS_PROCESS = re.compile(r"\b(system|popen\w*|exec\w*|spawn\w*|posix_spawn\w*|subprocess|child_process|pty|"
                            r"__import__|importlib|eval|qx|Open3|shell_exec|passthru|proc_open)\b")
SHELL_OPTS_WITH_ARG = {"-o", "+o", "-O", "+O", "--rcfile", "--init-file"}
REDIRECT = re.compile(r"^[0-9]*(<|>|&>)")
INDIRECT = []  # set by check_indirection; main denies once no specific gate has


def shell_reads_stdin(args):
    """True when a shell (no -c) takes its commands from stdin: a pipe, here-string or heredoc."""
    i = 0
    while i < len(args):
        a = args[i]
        if a in SHELL_OPTS_WITH_ARG:
            i += 2
            continue
        if a.startswith("<<"):
            return True
        if REDIRECT.match(a):
            if a.startswith("<"):
                return False  # `sh < file` runs a file, like `sh file`
            i += 2 if re.fullmatch(r"[0-9]*(>>?|&>>?|>&)", a) else 1
            continue
        if a == "-" or a == "-s" or (a.startswith("-") and "s" in a[1:] and not a.startswith("--")):
            return True
        if not a.startswith(("-", "+")):
            return False
        i += 1
    return True


# An allowlist, not a parser (#1360). A word is plain text or one whole single quoted string, never a find
# action that runs a program or writes a file. Any command outside this grammar scans the whole command.
_PLAIN = r"[A-Za-z0-9_.,/%=+:@-]+"
_WORD = rf"(?!'?-(?:exec|ok|delete|fprint|fls))(?:{_PLAIN}|'[^'\n]*')"
_FIND_STAT = rf"find(?: {_WORD})*? -exec stat(?: {_WORD})*? \{{\}} (?:\+|\\;)"
_PYTHON_STDIN = re.compile(
    rf"(?:{_FIND_STAT}(?: > {_PLAIN})?\n)*(?:{_FIND_STAT} \| )?python3(?: -(?: {_PLAIN})*)? "
    r"<<'([A-Za-z_][A-Za-z0-9_]*)'\n")


def proven_python_stdin_body(command):
    """The heredoc body when the whole command is `find ... -exec stat {} +` lines and then one
    `python3 - <<'TAG'` heredoc that ends the command. None for any other command (fail closed)."""
    try:
        m = _PYTHON_STDIN.match(command)
        if not m:
            return None
        lines = command[m.end():].split("\n")
        end = lines.index(m.group(1))
        return None if any(lines[end + 1:]) else "\n".join(lines[:end])
    except Exception:
        return None


def check_indirection(base, args):
    if base in SHELLS:
        idx = next((i for i, a in enumerate(args) if re.match(r"^-[A-Za-z]*c[A-Za-z]*$", a)), None)
        if idx is None:
            if shell_reads_stdin(args):
                INDIRECT.append(f"`{base}` reading commands from a pipe, here-string or heredoc hides them from the "
                                "guard. Run the commands directly, or as `bash -c '<command>'`.")
        elif idx + 1 < len(args):
            for seg in segments(args[idx + 1]):
                prog = program_and_args(words(seg))[0] or ""
                if prog.startswith(("$(", "`")):
                    INDIRECT.append(f"`{base} -c` running the output of a command substitution hides the command "
                                    "from the guard. Run the inner command directly.")
    elif INTERPRETERS.match(base):
        if base.startswith("perl"):
            glued = [" ".join([m[1], *args[i + 1:]]) for i, a in enumerate(args) if (m := GLUED_PERL_CODE.match(a))]
            if any(STARTS_PROCESS.search(code) or "`" in code for code in glued):
                INDIRECT.append(f"`{base}` code that starts a process (os.system, subprocess, system, child_process "
                                "...) hides the command from the guard. Run the command directly. To edit text "
                                "that names one of these words, use `sed`, or write the code to a file with a "
                                "quoted heredoc and run that file.")
        idx = next((i for i, a in enumerate(args) if INLINE_CODE_FLAG.match(a)), None)
        operand = next((a for a in args if not a.startswith("-") and not REDIRECT.match(a)), None)
        if idx is not None:
            code = " ".join(args[idx + 1:])
        elif operand is None or "-" in args:
            code = proven_python_stdin_body(RAW_COMMAND) if base == "python3" else None
            if code is None:
                code = CODE_COMMAND
        else:
            return
        if STARTS_PROCESS.search(code) or (base.startswith(("perl", "ruby")) and "`" in code):
            INDIRECT.append(f"`{base}` code that starts a process (os.system, subprocess, system, child_process ...) "
                            "hides the command from the guard. Run the command directly. To edit text that names "
                            "one of these words, use `sed`, or write the code to a file with a quoted heredoc and "
                            "run that file.")


def check_segment(segment, depth=0, cwd=None, data=False):
    if depth > 3:
        deny("Shell command nesting exceeds the guard inspection limit. Split the command into separate calls.")
    tokens = words(segment)
    prog, args = program_and_args(tokens)
    if not prog:
        return
    base = os.path.basename(prog)

    transfer_cwd = cwd or GATE_CWD
    for i, token in enumerate(tokens):
        if os.path.basename(token) == "env":
            for j in range(i + 1, len(tokens)):
                arg = tokens[j]
                if arg in {"-C", "--chdir"} and j + 1 < len(tokens):
                    transfer_cwd = os.path.join(transfer_cwd or os.getcwd(), os.path.expanduser(tokens[j + 1]))
                    break
                if arg.startswith("--chdir="):
                    transfer_cwd = os.path.join(transfer_cwd or os.getcwd(), os.path.expanduser(arg.split("=", 1)[1]))
                    break
            break

    check_worktree_env(segment, base, args, transfer_cwd)
    check_template_managed_bash(segment, base, args, transfer_cwd)
    check_worker_main_checkout_bash(segment, tokens, base, args, transfer_cwd)
    check_pattern_kill(segment, base, args)
    try:
        check_team_gates(base, args)
    except Exception:
        pass  # a bug in a team gate must not skip the production guards below
    check_no_prose_bash(segment, base, args, transfer_cwd)
    check_approval_secret(segment, base, args)
    check_risky(segment, base, args, depth, transfer_cwd)
    lead = 0
    while lead < len(tokens) and tokens[lead] in {"if", "then", "else", "elif", "do", "while", "until", "!"}:
        lead += 1
    ind_prog, ind_args = program_and_args(tokens[lead:])
    if ind_prog:
        check_indirection(os.path.basename(ind_prog), ind_args)

    # Heavy jobs must acquire the shared machine budget.
    try:
        heavy_tokens = shlex.split(segment, comments=True)
        while heavy_tokens and heavy_tokens[0] in {"if", "then", "else", "elif", "do", "while", "until", "!"}:
            heavy_tokens = heavy_tokens[1:]
        heavy_prog, heavy_args = program_and_args(heavy_tokens)
    except ValueError:
        heavy_tokens, heavy_prog, heavy_args = [], None, []
    heavy_base = os.path.basename(heavy_prog or "")
    if heavy_base == "bun":
        while heavy_args and heavy_args[0].startswith("-"):
            option = heavy_args[0]
            takes_value = option in {"--cwd", "--config", "--env-file", "--preload", "--require", "--tsconfig-override"}
            heavy_args = heavy_args[2 if takes_value else 1:]
        if heavy_args[:1] == ["x"]:
            heavy_base, heavy_args = "bunx", heavy_args[1:]
    measure = heavy_base == "tsc"
    weight = None
    if heavy_base == "playwright":
        weight = 2
    elif heavy_base == "next" and heavy_args[:1] == ["build"]:
        weight = 2
    elif heavy_base == "bun":
        if heavy_args[:2] == ["run", "build"]:
            weight = 2
        elif len(heavy_args) > 1 and heavy_args[0] == "run" and heavy_args[1].startswith("test:regression"):
            weight = 2
        elif heavy_args[:2] in (["run", "tsc"], ["run", "typecheck"]):
            measure = True
    elif heavy_base in {"bunx", "npx"}:
        if heavy_args[:1] == ["tsc"]:
            measure = True
        elif heavy_args[:1] == ["playwright"] or heavy_args[:2] == ["next", "build"]:
            weight = 2
    if measure and not data:
        deny("Type checks must run through the shared gate in measure mode (no slot wait). "
             f"Run: ~/dotfiles/script/heavy-gate.sh --measure -- {segment}")
    elif weight:
        deny("Heavy jobs must run through the shared machine gate. "
             f"Run: ~/dotfiles/script/heavy-gate.sh --weight {weight} -- {segment}")

    # Only the coordinator calibrates the machine budget (team.md, Heavy jobs). A worker session has a role in its brief.
    if (any(os.path.basename(t) == "hw-probe.sh" for t in heavy_tokens)
            and any(t == "--calibrate" or t.startswith("--calibrate=") for t in heavy_tokens)):
        brief = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
        worker = stamped_worker_role(brief) or session_role()
        if worker and worker != "coordinator":
            deny(f"hw-probe.sh --calibrate is the coordinator's job, and this session is {worker}. "
                 "Ask the coordinator to run it at a quiet time.")

    # 1. Raw deploy scripts.
    if base in BLOCKED_SCRIPTS:
        deny(f"{base} runs only inside the deploy pipeline (the deploy wrapper through /deploy). "
             "Reading, grepping, editing or committing the file is fine; running it is not.")
    if base == "eval":
        for text in [" ".join(args), *substitutions(" ".join(args))]:
            check_hidden_script_paths(text, transfer_cwd)
            for seg in segments(text):
                check_segment(seg, depth + 1, cwd=transfer_cwd)
    if base in SHELLS or base in {"source", "."}:
        idx = next((i for i, a in enumerate(args) if re.match(r"^-[A-Za-z]*c[A-Za-z]*$", a)), None)
        if idx is not None:
            if idx + 1 < len(args):
                script = args[idx + 1]
                positional = args[idx + 2:]
                if positional:
                    script = re.sub(
                        r"\$(?:\{([0-9])\}|([0-9]))",
                        lambda m: positional[int(m.group(1) or m.group(2))]
                        if int(m.group(1) or m.group(2)) < len(positional) else m.group(0),
                        script,
                    )
                for text in [script, *substitutions(script)]:
                    check_hidden_script_paths(text, transfer_cwd)
                    cur_cwd = transfer_cwd
                    for seg in segments(text):
                        check_segment(seg, depth + 1, cwd=cur_cwd)
                        p2, a2 = program_and_args(words(seg))
                        if p2 in ("cd", "pushd") and a2:
                            dest = next((x for x in a2 if not x.startswith("-")), None)
                            if dest:
                                cur_cwd = os.path.normpath(os.path.join(cur_cwd or os.getcwd(), os.path.expanduser(dest)))
        else:
            script = next((a for a in args if not a.startswith("-")), None)
            if script and os.path.basename(script) in BLOCKED_SCRIPTS:
                deny(f"{os.path.basename(script)} runs only inside the deploy pipeline (the deploy wrapper).")

    # 3. PayPal with the read only credentials: GET requests and the token request only.
    if base in {"curl", "wget", "http", "https", "xh"} and any("paypal.com/" in a for a in args):
        token = any("/oauth2/token" in a for a in args)
        method = None
        for i, a in enumerate(args):
            if a in ("-X", "--request") and i + 1 < len(args):
                method = args[i + 1].upper()
            elif a.startswith("-X") and len(a) > 2:
                method = a[2:].upper()
            elif a.startswith("--request="):
                method = a.split("=", 1)[1].upper()
        body = any(a in ("-d", "-F", "-T", "--json", "--form", "--upload-file", "--post-data") or a.startswith(("--data", "--post-")) for a in args)
        if base in {"http", "https", "xh"} and args and args[0].upper() in ("POST", "PUT", "PATCH", "DELETE"):
            method = args[0].upper()
        if not token and ((method and method not in ("GET", "HEAD")) or body):
            deny("The team calls the PayPal API with GET only (plus the oauth2/token request). Refunds, cancellations "
                 "and any other write are gated: report them to Elon, who asks the owner.")

    # 2a. Anything that reads under the secrets dir.
    check_secrets_dir(segment, base, args, prog=prog, cwd=cwd)
    if (any(p.fullmatch(segment.strip()) for p in SECRETS_STDIN_OK) or is_sign_in_invocation(prog, args)
            or is_refs_invocation(prog, args, cwd)):
        return

    # 2. Secrets.
    secret_args = [a for a in args if SECRET_FILE.search(a) or SECRETS_DIR.search(a)]
    if secret_args and is_scratchpad_inspection(base, args, segment, cwd):
        secret_args = []  # #2451: the match is the pattern or program word, the files are scratchpad logs
    if base in READERS and secret_args:
        deny(f"{base} would print {secret_args[0]} into the session log. Use {ENV_PEEK}: it shows which "
             "keys are set, masks passwords, names the database in a connection string and prints fingerprints "
             "to compare values. Copying .env.local into agent worktrees is blocked.")
    if base in GREPS and secret_args and not any(QUIET_GREP_FLAGS.match(a) for a in args):
        deny(f"{base} on {secret_args[0]} prints secret values. Use {ENV_PEEK}, or {base} -q / -c / -l "
             "when only the presence of a key matters.")
    if base in {"sed", "gsed"} and secret_args and not any(a == "-i" or a.startswith("-i") for a in args):
        deny(f"sed on {secret_args[0]} prints secret values. Use {ENV_PEEK}.")
    if base == "printenv" and (not args or any(SECRET_VAR.search(a) for a in args)):
        deny("printenv would print secret environment variables. Test with [ -n \"${NAME:+set}\" ] "
             "or ${#NAME} for the length instead.")
    if base in {"env", "set", "export", "declare", "typeset", "compgen"} and (not args or args in (["-p"], ["-x"], ["-px"])):
        deny(f"`{base}` alone prints every environment variable, secrets included. Test one variable with "
             "[ -n \"${NAME:+set}\" ] instead.")
    if base in {"echo", "printf", "print"}:
        for m in re.finditer(r"\$(\{)?(#|!)?([A-Za-z_][A-Za-z0-9_]*)(:?[-+?=])?", segment):
            brace, hashed, name, op = m.groups()
            if SECRET_VAR.search(name) and not hashed and op not in (":+", "+"):
                deny(f"{base} would print ${name}. Use ${{{name}:+set}} to show it is set, or ${{#{name}}} for its length.")

    check_tmp_and_role_bash_writes(segment, base, args, transfer_cwd)


def check_edit(tool, path, tool_input=None):
    if not path:
        return
    expanded = os.path.expanduser(path)
    full = os.path.normpath(os.path.join(GATE_CWD or os.getcwd(), expanded))
    real = os.path.realpath(full)
    cfg_root = os.path.realpath(os.path.join(os.path.expanduser("~"), ".config"))
    app_file = primary_approval_file()
    # A configured approval folder is the owner's as a whole: its secret and the file alike.
    app_dir = os.path.realpath(os.path.dirname(app_file)) if APPROVAL_NAMESPACE or APPROVAL_FILE_OVERRIDE else None
    if ((real == cfg_root or real.startswith(cfg_root + os.sep)) and os.path.basename(real) == "approval.json") \
            or (app_dir and (real == app_dir or real.startswith(app_dir + os.sep))):
        deny(f"{tool} on {path} is blocked: {app_file} is the owner's approval and only {APPROVE}, run by "
             f"the owner in his own terminal, writes it. Ask the owner to run `{APPROVE} <scope>`.")

    if is_protected_env_name(full) and (is_linked_worktree(full) or is_linked_worktree(GATE_CWD or os.getcwd())):
        deny_worktree_env()

    if not sync_enabled():
        rel, _ = relative_project_path(full, GATE_CWD)
        if is_template_managed_rel(rel):
            deny_template_managed(rel)

    check_tmp_scratch_edit(tool, full)
    check_role_write_boundary(tool, full, tool_input=tool_input)
    check_builder_owner_path(tool, full)
    check_builder_allowed_files(tool, full)
    check_worker_main_checkout_edit(tool, full)


BACKGROUND_WAIT = re.compile(r"orchestration\s+check\b[^;|]*--wait[^;|]*?(?<!&)&\s*(?:$|;|\n)")


def check_background_wait(command):
    if BACKGROUND_WAIT.search(command):
        deny("An `orca orchestration check --wait` started with a trailing shell `&` never wakes this session, so deliveries sit "
             "unread. Run it as its own Bash call with run_in_background: true, and re-arm it after each --ack.")


def substitutions(command):
    """Inspect active expansions; single-quoted and escaped text is data."""
    out, quote, i = [], None, 0
    while i < len(command):
        c = command[i]
        if quote == "'":
            if c == "'":
                quote = None
        elif c == "\\" and i + 1 < len(command):
            i += 1
        elif c == "'" and quote is None:
            quote = "'"
        elif c == '"':
            quote = None if quote == '"' else '"'
        elif c == "`":
            end = i + 1
            while end < len(command):
                if command[end] == "\\" and end + 1 < len(command):
                    end += 2
                    continue
                if command[end] == "`":
                    break
                end += 1
            body = command[i + 1:end]
            out.append(body)
            out.extend(substitutions(body))
            i = end
        elif command.startswith("$(", i):
            depth, start, end = 1, i + 2, i + 2
            while end < len(command) and depth:
                if command.startswith("$(", end):
                    depth += 1
                    end += 2
                    continue
                if command[end] == ")":
                    depth -= 1
                end += 1
            body = command[start:end - 1] if not depth else command[start:]
            out.append(body)
            out.extend(substitutions(body))
            i = end - 1
        i += 1
    return out


# A quoted heredoc whose consumer is a text sink (`cat > f`, `cat <<'EOF' > f`, `git commit -F -`,
# `gh ... --body-file -`), after plain `&&` or `;` steps, `X=value` included (those steps are still checked).
# Its body is data.
QUOTED_HEREDOC = re.compile(r"<<(-?)[ \t]*(['\"])([A-Za-z_][A-Za-z0-9_]*)\2")
_WORD = r"[A-Za-z0-9_./=~-]+"
_PATH = r"(?:[A-Za-z0-9_./~-]|\$\{?[A-Za-z_][A-Za-z0-9_]*\}?|\"(?:[^\"`$\\<>]|\$\{?[A-Za-z_][A-Za-z0-9_]*\}?)*\"|'[^'<>]*')+"
TEXT_SINK = re.compile(
    rf"(?:{_WORD}(?:[ \t]+{_WORD})*[ \t]*(?:&&|;)[ \t]*)*"
    rf"(?:cat[ \t]+>>?[ \t]*{_PATH}"
    r"|git[ \t]+commit(?:[ \t]+-[A-Za-z-]+)*[ \t]+(?:-F[ \t]*-|--file[ \t=]-)"
    rf"|gh(?:[ \t]+{_WORD})+[ \t]+(?:--body-file|-F)[ \t=]-)"
)


# A quoted heredoc that one interpreter (never a shell) reads, with its output going nowhere but a file (#3417).
# No shell runs that body, and check_indirection still refuses interpreter code that starts a process.
INTERPRETER_STDIN = re.compile(
    rf"(?:{_WORD}(?:[ \t]+{_WORD})*[ \t]*(?:&&|;)[ \t]*)*"
    rf"(?:[A-Za-z0-9_.~-]*/)*{INTERPRETERS.pattern.strip('^$')}(?:[ \t]+{_WORD})*(?:[ \t]*>>?[ \t]*{_PATH})?"
)


def text_sink_heredoc(line, sink=TEXT_SINK):
    """The heredoc operator match when `line` only feeds a quoted heredoc to a text sink, else None."""
    ops = list(QUOTED_HEREDOC.finditer(line))
    if len(ops) != 1:
        return None
    rest, tail = line[:ops[0].start()], line[ops[0].end():].strip()
    if tail:  # `cat <<'EOF' > f`: only one output redirect may follow the operator
        if not re.fullmatch(rf">>?[ \t]*{_PATH}", tail):
            return None
        rest += " " + tail
    if "<<" in rest or not sink.fullmatch(" ".join(rest.split())):
        return None
    return ops[0]


HEREDOC_OP = re.compile(r"<<(-?)[ \t]*")
SHELL_WORD = re.compile(r"[A-Za-z0-9_./-]+")


class ShellLines:
    """Shell syntax state across the shell lines of a command (never heredoc bodies): the open quote, the
    `$(` / `(` / backtick stack, `case` nesting, a `\\` continuation, pending heredocs, and `unsure`."""

    def __init__(self):
        self.quote, self.stack, self.case_stack, self.continued, self.pending, self.unsure = "", [], [], False, [], False

    def at_top_level(self):
        return not (self.unsure or self.quote or self.stack or self.case_stack or self.continued or self.pending)

    def _push(self, kind):
        self.stack.append((kind, self.quote, self.case_stack))
        self.quote, self.case_stack = "", []

    def _pop(self):
        _, self.quote, self.case_stack = self.stack.pop()

    def _delimiter(self, text, j):
        """(closing_delimiter_or_None, next_index) for a heredoc operator whose word starts at `text[j]`."""
        delim, q = "", ""
        while j < len(text):
            c = text[j]
            if q:
                if c == q:
                    q = ""
                else:
                    delim += c
            elif c in "'\"":
                q = c
            elif c == "\\" and j + 1 < len(text):
                j += 1
                delim += text[j]
            elif c in " \t;&|<>()":
                break
            else:
                delim += c
            j += 1
        return (delim if delim and not q else None), j

    def scan(self, line):
        text = line.rstrip("\r\n")
        self.continued = False
        i, n = 0, len(text)
        while i < n:
            c = text[i]
            if c == "\\" and self.quote != "'":
                if i + 1 >= n:
                    self.continued = True
                i += 2
                continue
            if self.quote == "'":
                if c == "'":
                    self.quote = ""
            elif self.quote == "`":
                if c == "`":
                    self._pop()
            elif c == "`":
                self._push("`")
                self.quote = "`"
            elif c == "$" and text[i + 1:i + 2] == "(":
                if text[i + 2:i + 3] == "(":
                    self.unsure = True
                    return
                self._push("(")
                i += 2
                continue
            elif c == "$" and text[i + 1:i + 2] in "{'\"":
                self.unsure = True
                return
            elif self.quote:
                if c == self.quote:
                    self.quote = ""
            elif c in "'\"":
                self.quote = c
            elif c == "#" and (i == 0 or text[i - 1] in " \t;&|()<>"):
                break
            elif c in "<>" and text[i + 1:i + 2] == "(":
                self.unsure = True
                return
            elif c == "(":
                if self.case_stack and len(self.stack) <= self.case_stack[-1]:
                    self.unsure = True
                    return
                self._push("(")
            elif c == ")":
                if self.case_stack and len(self.stack) <= self.case_stack[-1]:
                    pass
                elif self.stack:
                    self._pop()
                else:
                    self.unsure = True
                    return
            elif c == "<" and text.startswith("<<", i):
                op = HEREDOC_OP.match(text, i)
                if text.startswith("<<<", i) or text.startswith("<<=", i):
                    i += 3 if text.startswith("<<<", i) else 2
                    continue
                delim, end_j = self._delimiter(text, op.end())
                if delim is None:
                    self.unsure = True
                    return
                self.pending.append((bool(op[1]), delim))
                i = end_j
                continue
            elif c.isascii() and (c.isalnum() or c in "_./-"):
                word = SHELL_WORD.match(text, i)
                if word[0] == "case":
                    self.case_stack.append(len(self.stack))
                elif word[0] == "esac":
                    if not self.case_stack:
                        self.unsure = True
                        return
                    self.case_stack.pop()
                i = word.end()
                continue
            i += 1


def _strip_report_heredocs(command, sink):
    lines = command.splitlines(keepends=True)
    shell, out, i = ShellLines(), [], 0
    while i < len(lines):
        line = lines[i]
        i += 1
        bare = line.rstrip("\r\n")
        match = text_sink_heredoc(bare, sink) if shell.at_top_level() else None
        if match:
            end = i
            while end < len(lines):
                delimiter = lines[end].rstrip("\r\n")
                if match[1]:
                    delimiter = delimiter.lstrip("\t")
                if delimiter == match[3]:
                    break
                end += 1
            if end >= len(lines):
                return command
            out.append(bare[:match.start()].rstrip() + bare[match.end():] + "\n")
            i = end + 1
            continue
        shell.scan(line)
        if shell.unsure:
            return command
        out.append(line)
        if shell.pending and not shell.quote and not shell.continued:
            for dash, delim in shell.pending:
                while i < len(lines):
                    body = lines[i]
                    out.append(body)
                    i += 1
                    if (body.rstrip("\r\n").lstrip("\t") if dash else body.rstrip("\r\n")) == delim:
                        break
                else:
                    return command
            shell.pending = []
    return "".join(out)


def report_command_text(command, sink=TEXT_SINK):
    """Remove each closed quoted heredoc that feeds a text sink, at a top level line. Any exception or
    unsure parser state falls back to returning `command` unstripped (fail closed)."""
    try:
        return _strip_report_heredocs(command, sink)
    except Exception:
        return command


# ---------------------------------------------------------------- Exact only scripts

EXACT_ONLY_UNSAFE = re.compile("[\n$`;|&<>(){}]")


def exact_only_program(token, rel, cwd):
    """True when token names the repo's script `rel`: relative to cwd, or by its absolute path."""
    root = CONFIG_LOADED_FROM
    if not root or os.path.isabs(rel):
        return False
    joined = token if os.path.isabs(token) else os.path.join(cwd or os.getcwd(), token)
    try:
        real_root = os.path.realpath(root)
        expected = os.path.realpath(os.path.join(root, rel))
        if os.path.islink(joined) or os.path.realpath(joined) != expected:
            return False
        return os.path.commonpath([expected, real_root]) == real_root and os.path.isfile(expected)
    except (OSError, ValueError):
        return False


def exact_only_targets():
    root = CONFIG_LOADED_FROM
    if not root:
        return set()
    return {os.path.realpath(os.path.join(root, rel)) for rel in EXACT_ONLY_SCRIPTS if not os.path.isabs(rel)}


# Programs that may name a listed script without running or moving it. Anything else mentioning the script is
# denied. Nothing with an exec or rename option belongs here (rg --pre runs a program, git mv and git rm move it).
EXACT_ONLY_READ_ONLY = {"ls", "cat", "head", "tail", "wc", "grep", "stat", "file", "diff", "shellcheck"}
EXACT_ONLY_GIT_READ_ONLY = {"add", "status", "diff", "log", "show", "ls-files", "blame"}


def exact_only_mentions(command, names, targets, cwd):
    """True when the text names a listed script anywhere: in the raw text, a dequoted word, or a symlink to it.

    Real paths and basenames compare case-insensitively, so a different case cannot hide the file.
    """
    folded_names = {name.lower() for name in names}
    folded_targets = {target.lower() for target in targets}

    def hit(token):
        if not token:
            return False
        if os.path.basename(token).lower() in folded_names:
            return True
        if token.startswith("-"):
            return False
        try:
            real = os.path.realpath(token if os.path.isabs(token) else os.path.join(cwd or os.getcwd(), token))
            return real.lower() in folded_targets
        except (OSError, ValueError):
            return False

    if any(re.search(rf"(?<![\w.-]){re.escape(name)}(?![\w.-])", command, re.IGNORECASE) for name in names):
        return True
    for text in [command, *substitutions(command)]:
        for seg in segments(text):
            if any(hit(t) for t in words(seg)):
                return True
    return False


def exact_only_allowed(tokens, rel_scripts, names, targets, cwd):
    """The whole command is the script then plain arguments, or a read-only program that only names it."""
    if exact_only_mentions(" ".join(tokens[1:]), names, targets, cwd):
        return False
    if any(exact_only_program(tokens[0], rel, cwd) for rel in rel_scripts):
        return True
    return False


def check_exact_only_scripts(command, cwd):
    """A listed script runs only as the whole command: its path, then plain arguments."""
    try:
        if not EXACT_ONLY_SCRIPTS:
            return
        names = {os.path.basename(rel) for rel in EXACT_ONLY_SCRIPTS}
        targets = exact_only_targets()
        if not exact_only_mentions(command, names, targets, cwd):
            return
        text = command.strip()
        if text and not EXACT_ONLY_UNSAFE.search(text):
            try:
                tokens = shlex.split(text)
            except ValueError:
                tokens = []
            if tokens:
                if exact_only_allowed(tokens, EXACT_ONLY_SCRIPTS, names, targets, cwd):
                    return
                if tokens[0] in EXACT_ONLY_READ_ONLY:
                    return
                if tokens[0] == "git" and len(tokens) > 1 and tokens[1] in EXACT_ONLY_GIT_READ_ONLY:
                    return
        listed = ", ".join(f"`{rel}`" for rel in EXACT_ONLY_SCRIPTS)
        deny(f"{listed} look in the secrets dir themselves, so each runs only as the whole command: the first word "
             "is its path (from the repo root, or absolute in this repo), then plain arguments. The script may not "
             "appear anywhere else, and no environment assignment, wrapper program, pipe, redirect (even glued to "
             "the path), `;`, `&&`, `||`, command substitution or other shell syntax is allowed.")
    except Exception:
        # main() allows the command when this rule raises, so the error has to deny on its own.
        deny("exact_only_scripts could not be checked, so the command is denied.")


# Active only outside single quotes. Double quotes still expand $ and backticks.
# A bare $HOME or $(...) has an empty prefix and stays allowed; a prefix under a
# protected directory does not, because the shell can turn it into that path.
_EXPANSION_META = set("*?[{$`")
_SHELL_OPERATORS = {";", "&&", "||", "|", "&"}
# $?, $#, $$, $!, $- and $0 expand to a number, flag letters or the shell name, never a path. $1 to $9 stay
# path words: `set -- secrets` can fill them.
_NONPATH_SPECIALS = "?#$!-0"


def _nonpath_special_len(command, index):
    """Length of $?, $#, $$, $!, or $-, or the ${?} form, starting at index. Otherwise 0."""
    if index >= len(command) or command[index] != "$":
        return 0
    nxt = index + 1
    if nxt >= len(command):
        return 0
    if command[nxt] in _NONPATH_SPECIALS:
        return 2 if _lone_zero_ok(command, index, 2) else 0
    if (nxt + 2 < len(command) and command[nxt] == "{"
            and command[nxt + 1] in _NONPATH_SPECIALS and command[nxt + 2] == "}"):
        return 4 if _lone_zero_ok(command, index, 4) else 0
    return 0


def _lone_zero_ok(command, index, span):
    """`$0` is the shell name, so it is no path word standing alone (`awk "{print $0}"`). Written into a path
    (`bash .claude/bin/$0`, `$0/x`) it stays an expansion the guard cannot read."""
    if "0" not in command[index + 1:index + span]:
        return True
    before = command[index - 1] if index else " "
    after = command[index + span] if index + span < len(command) else " "
    return before in " \t\n\"'{(;|&" and after not in "/."


def hidden_script_dirs():
    """Absolute directories and repo-relative part tuples for exact_only scripts and credential dirs."""
    root = CONFIG_LOADED_FROM
    absolute = []
    relative = []
    if root:
        for rel in EXACT_ONLY_SCRIPTS:
            if not rel or os.path.isabs(rel):
                continue
            script = os.path.realpath(os.path.join(root, rel))
            absolute.append(os.path.dirname(script))
            parent = os.path.dirname(rel.replace("\\", "/"))
            parts = tuple(part.lower() for part in _path_parts(parent))
            if parts:
                relative.append(parts)
        for rel in SECRETS_DIR_RELPATHS:
            path = rel if os.path.isabs(rel) else os.path.join(root, rel)
            absolute.append(os.path.realpath(path))
            parts = tuple(part.lower() for part in _path_parts(rel))
            if parts:
                relative.append(parts)
    return absolute, relative


def _path_parts(path):
    path = os.path.expanduser(path).replace("\\", "/")
    out = []
    for piece in path.split("/"):
        if piece in ("", "."):
            continue
        if piece == "..":
            if out:
                out.pop()
            continue
        out.append(piece)
    return out


def _resolve_fold(path, cwd):
    path = os.path.expanduser(path or ".")
    if not os.path.isabs(path):
        path = os.path.join(cwd or os.getcwd(), path)
    try:
        return os.path.realpath(path).lower()
    except (OSError, ValueError):
        return os.path.normpath(path).lower()


def _expand_braces(text):
    match = re.search(r"\{([^{}]*)\}", text)
    if not match:
        return [text]
    pre, body, post = text[:match.start()], match.group(1), text[match.end():]
    choices = body.split(",") if body else [""]
    out = []
    for choice in choices:
        out.extend(_expand_braces(pre + choice + post))
    return out


def _at_or_inside(parts, pref):
    if not pref or len(parts) < len(pref):
        return False
    if tuple(parts[:len(pref)]) == pref:
        return True
    width = len(pref)
    return any(tuple(parts[i:i + width]) == pref for i in range(1, len(parts) - width + 1))


def _is_ancestor(parts, pref):
    return bool(parts) and len(parts) < len(pref) and tuple(pref[:len(parts)]) == tuple(parts)


def _directory_hit(path, cwd, absolute, relative, ancestor=False):
    """True when path is a protected directory, is inside one, or (find only) is an ancestor of one."""
    if path in ("", ".", "./"):
        folded = _resolve_fold(".", cwd)
        parts = ()
    else:
        folded = _resolve_fold(path, cwd)
        parts = tuple(part.lower() for part in _path_parts(path))
    for directory in absolute:
        other = directory.lower()
        if folded == other or folded.startswith(other + os.sep):
            return True
        if ancestor and other.startswith(folded + os.sep):
            return True
    if any(part == "secrets" for part in parts):
        return True
    for pref in relative:
        if _at_or_inside(parts, pref):
            return True
        if ancestor and _is_ancestor(parts, pref):
            return True
    return False


def _component_patterns(partial, suffix):
    head = suffix.split("/", 1)[0]
    if any(ch in head for ch in "$`"):
        # The characters before the variable still have to match a protected name.
        # A bare "*" matches every directory, so `exit=$?` and `state=$(...)` were denied.
        return [partial + "*"] if partial else ["*"]
    return _expand_braces(partial + head)


def _pattern_hits_name(patterns, name):
    folded = name.lower()
    return any(fnmatch.fnmatch(folded, pattern.lower()) for pattern in patterns)


def _generic_secrets(partial, suffix):
    """A component that can become a directory named secrets. Short globs such as s* stay allowed."""
    comp = partial + suffix.split("/", 1)[0]
    for alt in _expand_braces(comp):
        literal = []
        for ch in alt:
            if ch in _EXPANSION_META:
                break
            literal.append(ch)
        text = "".join(literal).lower()
        if text == "secrets" or text.startswith("secrets"):
            return True
        if len(text) >= 4 and "secrets".startswith(text) and "/" in suffix:
            return True
    return False


def _expansion_hits(literal, decoded, kinds, cwd, absolute, relative):
    if not kinds:
        return False
    if literal == "" and kinds <= {"$", "`"}:
        return False
    suffix = decoded[len(literal):]
    if literal == "":
        if "/" not in decoded and "**" not in decoded:
            return _directory_hit(".", cwd, absolute, relative)
        folded = decoded.lower()
        if any("/".join(pref) in folded for pref in relative if pref):
            return True
        # A slash after the meta can walk from the working directory into the protected one.
        return _directory_hit(".", cwd, absolute, relative, ancestor=True)
    anchor, partial = (literal[:-1], "") if literal.endswith("/") else literal.rpartition("/")[::2]
    if _directory_hit(anchor or ".", cwd, absolute, relative):
        return True
    anchor_parts = tuple(part.lower() for part in _path_parts(anchor)) if anchor else ()
    if any(part == "secrets" for part in anchor_parts):
        return True
    patterns = _component_patterns(partial, suffix)
    if _generic_secrets(partial, suffix):
        return True
    for pref in relative:
        if len(anchor_parts) >= len(pref) or tuple(pref[:len(anchor_parts)]) != anchor_parts:
            continue
        if _pattern_hits_name(patterns, pref[len(anchor_parts)]):
            return True
    return False


def _without_comments(command):
    """Drop unquoted comments through the end of the line. Quoted # stays data."""
    out = []
    quote = None
    i = 0
    while i < len(command):
        ch = command[i]
        if quote:
            out.append(ch)
            if ch == "\\" and quote == '"' and i + 1 < len(command):
                out.append(command[i + 1])
                i += 2
                continue
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in "'\"":
            quote = ch
            out.append(ch)
        elif ch == "\\" and i + 1 < len(command):
            out.append(ch)
            out.append(command[i + 1])
            i += 2
            continue
        elif ch == "#" and (not out or out[-1] in " \t\n;&|()<>"):
            while i < len(command) and command[i] != "\n":
                i += 1
            continue
        else:
            out.append(ch)
        i += 1
    return "".join(out)


def _command_words(command):
    """Quote-aware words: decoded text, literal prefix, and active expansion characters."""
    command = _without_comments(command)
    words = []
    buf, literal, metas = [], [], set()
    seen = False
    quote = None
    i, n = 0, len(command)

    def finish():
        nonlocal buf, literal, metas, seen
        if buf or literal or metas:
            words.append(("".join(buf), "".join(literal), set(metas)))
        buf, literal, metas, seen = [], [], set(), False

    def take(ch, active=False):
        nonlocal seen
        buf.append(ch)
        if active:
            metas.add(ch)
            seen = True
        elif not seen:
            literal.append(ch)

    while i < n:
        ch = command[i]
        if quote == "'":
            if ch == "'":
                quote = None
            else:
                take(ch)
            i += 1
            continue
        if quote == '"':
            if ch == "\\" and i + 1 < n and command[i + 1] in "$`\"\\\n":
                nxt = command[i + 1]
                i += 2
                if nxt != "\n":
                    take(nxt)
                continue
            if ch == '"':
                quote = None
            else:
                span = _nonpath_special_len(command, i)
                if span:
                    for offset in range(span):
                        take(command[i + offset])
                    i += span
                    continue
                if ch in "$`":
                    take(ch, active=True)
                else:
                    take(ch)
            i += 1
            continue
        if quote == "`":
            if ch == "`":
                quote = None
            else:
                take(ch)
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            nxt = command[i + 1]
            i += 2
            if nxt != "\n":
                take(nxt)
            continue
        if ch == "'":
            quote = "'"
            i += 1
            continue
        if ch == '"':
            quote = '"'
            i += 1
            continue
        if ch == "`":
            take(ch, active=True)
            quote = "`"
            i += 1
            continue
        if ch in " \t\r\n":
            finish()
            i += 1
            continue
        if ch in ";|&":
            finish()
            op = ch
            if ch in "|&" and i + 1 < n and command[i + 1] == ch:
                op += ch
                i += 1
            words.append((op, op, set()))
            i += 1
            continue
        span = _nonpath_special_len(command, i)
        if span:
            for offset in range(span):
                take(command[i + offset])
            i += span
            continue
        take(ch, active=ch in _EXPANSION_META)
        i += 1
    finish()
    return words


def _annotate_cwd(words, cwd):
    cwd = cwd or os.getcwd()
    noted = []
    for i, word in enumerate(words):
        noted.append((*word, cwd))
        text, _literal, metas = word
        if text != "cd" or metas or not _at_command(words, i):
            continue
        j = i + 1
        while j < len(words) and words[j][0] not in _SHELL_OPERATORS and words[j][0].startswith("-"):
            j += 1
        if j < len(words) and words[j][0] not in _SHELL_OPERATORS and not words[j][2]:
            dest = words[j][0]
            if dest != "-":
                cwd = os.path.normpath(os.path.join(cwd, os.path.expanduser(dest)))
    return noted


def _at_command(words, index):
    j = index - 1
    while j >= 0 and words[j][0] not in _SHELL_OPERATORS and (
            ENV_ASSIGN.match(words[j][0]) or os.path.basename(words[j][0]) in WRAPPERS
            or os.path.basename(words[j][0]) == "env"):
        j -= 1
    return j < 0 or words[j][0] in _SHELL_OPERATORS


def _programs(words):
    indexes = []
    for i, word in enumerate(words):
        if word[0] in _SHELL_OPERATORS or word[0].startswith("-"):
            continue
        if _at_command(words, i):
            indexes.append(i)
    return indexes


def _find_reaches(words, start, absolute, relative):
    i = start + 1
    while i < len(words) and words[i][0] in ("-L", "-P", "-H"):
        i += 1
    paths = []
    while i < len(words) and words[i][0] not in _SHELL_OPERATORS | {"(", "!"} and not words[i][0].startswith("-"):
        paths.append(words[i])
        i += 1
    if not paths:
        paths = [("", "", set(), words[start][3])]
    for path in paths:
        text, _lit, _metas, path_cwd = path
        if _directory_hit(text or ".", path_cwd, absolute, relative, ancestor=True):
            return True
    return False


def _has_exec(words, start):
    for word in words[start + 1:]:
        if word[0] in _SHELL_OPERATORS:
            break
        if word[0] in ("-exec", "-execdir"):
            return True
    return False


def _path_like(text):
    return text in (".", "..") or text.startswith("~") or "/" in text or text.startswith(".")


def _xargs_reaches(words, absolute, relative):
    for word in words:
        text, _lit, metas, path_cwd = word
        if text in _SHELL_OPERATORS or text.startswith("-") or metas or not _path_like(text):
            continue
        if _directory_hit(text, path_cwd, absolute, relative):
            return True
    return False


def _hidden_script_paths(command, cwd, absolute, relative):
    # bash expands `~+` to the working directory and `~-` to the previous one: judge both as `./`, for cd,
    # find and xargs as well as expansions.
    words = _annotate_cwd([("." + t[2:], "." + lit[2:], m) if t[:2] in ("~+", "~-") and t[2:3] in ("", "/")
                           else (t, lit, m) for t, lit, m in _command_words(command)], cwd)
    for text, literal, metas, path_cwd in words:
        if _expansion_hits(literal, text, metas, path_cwd, absolute, relative):
            _deny_hidden()
    programs = _programs(words)
    find_hits = False
    xargs = False
    for index in programs:
        base = os.path.basename(words[index][0])
        if base == "find" and _has_exec(words, index) and _find_reaches(words, index, absolute, relative):
            _deny_hidden()
        if base == "find" and _find_reaches(words, index, absolute, relative):
            find_hits = True
        if base == "xargs":
            xargs = True
            if _directory_hit(".", words[index][3], absolute, relative):
                _deny_hidden()
    if xargs and (find_hits or _xargs_reaches(words, absolute, relative)):
        _deny_hidden()


def _deny_hidden():
    listed = [f"`{rel}`" for rel in EXACT_ONLY_SCRIPTS]
    listed.extend(f"`{rel}`" for rel in SECRETS_DIR_RELPATHS)
    if not listed:
        listed.append("the credential directory")
    deny("A glob, brace, variable, substitution, find -exec, find -execdir or xargs could build a path under "
         + ", ".join(listed)
         + " without that path appearing as text. The guard cannot see the path the shell would produce, "
         "so the command is denied. Write the path out in full, for example `ls /tmp/p/.claude/skills/*/SKILL.md` "
         "instead of `$P/...`.")


def check_hidden_script_paths(command, cwd):
    """Deny expansion and find/xargs that can name a restricted script or credential path."""
    try:
        absolute, relative = hidden_script_dirs()
        _hidden_script_paths(command, cwd, absolute, relative)
    except SystemExit:
        raise
    except Exception:
        deny("A path that could name a restricted script or the credential directory could not be checked, "
             "so the command is denied.")


# A blocked script name in a command the parsers above can misread (#1383): an allowlist, not a parser.
# Each shell line must be plain: quotes open and close on the line, no backslash, `$`, backtick or process
# substitution, and at most one closing `<<'TAG'` heredoc with a plain tag. Anything else denies.
PLAIN_HEREDOC = re.compile(r"<<(-?)[ \t]*(['\"])([A-Za-z_][A-Za-z0-9_]*)\2[ \t]*")


def _plain_shell_line(line):
    """(text before any comment, heredoc match or None) for a plain shell line, else None."""
    quote, heredoc = "", None
    for i, c in enumerate(line):
        if c in "\\$`\r":
            return None
        if quote:
            quote = "" if c == quote else quote
        elif c in "'\"":
            quote = c
        elif c == "#" and (i == 0 or line[i - 1] in " \t;&|()<>"):
            line = line[:i]
            break
        elif c in "<>" and line[i + 1:i + 2] == "(":
            return None
        elif c == "<" and line[i + 1:i + 2] == "<" and heredoc is None:
            heredoc = i
        elif c == "<" and heredoc is not None and i > heredoc + 1:
            return None
    if quote:
        return None
    if heredoc is None:
        return line, None
    match = PLAIN_HEREDOC.fullmatch(line, heredoc)
    return (line, match) if match else None


def _blocked_mention(text):
    flat = re.sub(r"[\"'\\]", "", text).lower()
    return any(name.lower() in flat for name in BLOCKED_SCRIPTS)


def _deny_unplain_mention():
    deny("This command names a blocked script in a shape the guard cannot read with certainty (a quote across "
         "lines, a backslash, `$`, a backtick, a process substitution, or an unusual heredoc). Put each command on "
         "its own plain line, or write prose about the script into a file with `cat > file <<'EOF'`.")


def check_blocked_script_mentions(command):
    """Deny a blocked script name outside the plain line grammar; check each plain line on its own."""
    try:
        if not BLOCKED_SCRIPTS or not _blocked_mention(command):
            return
        lines, i, cur_cwd = command.split("\n"), 0, GATE_CWD
        while i < len(lines):
            # A text sink heredoc line has its own strict grammar; it may name `$VAR` as the file (#1435).
            sink = text_sink_heredoc(lines[i])
            plain = (lines[i], sink) if sink else _plain_shell_line(lines[i])
            if plain is None:
                _deny_unplain_mention()
            text, heredoc = plain
            i += 1
            for seg in segments(text[:heredoc.start()] if heredoc else text):
                check_segment(seg, cwd=cur_cwd)
                prog, args = program_and_args(words(seg))
                if prog in ("cd", "pushd") and args:
                    dest = next((a for a in args if not a.startswith("-")), None)
                    if dest:
                        cur_cwd = os.path.normpath(os.path.join(cur_cwd or os.getcwd(), os.path.expanduser(dest)))
            if heredoc:
                dash, tag = heredoc[1], heredoc[3]
                end = next((j for j in range(i, len(lines))
                            if (lines[j].lstrip("\t") if dash else lines[j]) == tag), None)
                if end is None or (_blocked_mention("\n".join(lines[i:end])) and not text_sink_heredoc(text.rstrip())):
                    _deny_unplain_mention()
                i = end + 1
    except SystemExit:
        raise
    except Exception:
        _deny_unplain_mention()


# A `$name` (greedy, so `$Xaw.sh` is `$Xaw` then `.sh`) or a special parameter, matched before quotes drop so a
# quote or backslash ends the name as bash does. Each becomes `}`, the end of an expansion, as do the closing `}`,
# `)` or backtick of `${...}`, `$(...)` or `...`, and a glob character (#1870).
PARAMETER = re.compile(r"\$[A-Za-z_][A-Za-z0-9_]*|\$[0-9@*#?$!-]")
EXPANSION_END = re.compile(r"[}`)*?\]]")
ANSI_C_QUOTE = re.compile(r"\$'((?:[^'\\]|\\.)*)'", re.DOTALL)
ANSI_C_ESCAPE = re.compile(r"\\(?:x([0-9A-Fa-f]{1,2})|u([0-9A-Fa-f]{1,4})|U([0-9A-Fa-f]{1,8})|([0-7]{1,3})|c(.)|(.))",
                           re.DOTALL)
ANSI_C_SIMPLE = {"a": "\a", "b": "\b", "e": "\x1b", "E": "\x1b", "f": "\f", "n": "\n", "r": "\r", "t": "\t",
                 "v": "\v", "\\": "\\", "'": "'", '"': '"', "?": "?"}


def _ansi_c_decode(body):
    """Decode the escapes of a `$'...'` body as bash does (`\\x` 1 to 2 hex digits, `\\u` 1 to 4, `\\U` 1 to 8,
    octal, `\\cX`). An escape bash keeps as written stays as written, and nothing raises (#1887)."""
    def one(m):
        hexa, short, long_, octal, ctrl, other = m.groups()
        if hexa or short or long_:
            code = int(hexa or short or long_, 16)
            return chr(code) if code <= 0x10FFFF else m.group(0)
        if octal:
            return chr(int(octal, 8) & 0xFF)
        if ctrl is not None:
            return chr(ord(ctrl) & 0x1F)
        return ANSI_C_SIMPLE.get(other, m.group(0))
    return ANSI_C_ESCAPE.sub(one, body)


def _scan_shell(text):
    """`text` with each `$'...'` outside quotes decoded and each backslash newline outside single quotes and
    comments joined, as bash reads them; comments stay in. Inside a comment a `$'` opens nothing, so only one
    that closes on the same line is decoded, and a backslash at the end of a comment line joins nothing (#1887)."""
    out, stack, quote, comment, i = [], [], "", False, 0
    while i < len(text):
        c = text[i]
        if comment:
            ansi = ANSI_C_QUOTE.match(text, i) if text.startswith("$'", i) else None
            if c == "\n":
                comment = False
            elif ansi and "\n" not in ansi.group(0):
                out.append("'" + _ansi_c_decode(ansi.group(1)) + "'")
                i = ansi.end()
                continue
            out.append(c)
            i += 1
            continue
        if quote == "'":
            quote = "" if c == "'" else quote
            out.append(c)
            i += 1
            continue
        if text.startswith("\\\n", i):
            i += 2
            continue
        if c == "\\":
            out.append(text[i:i + 2])
            i += 2
            continue
        if c == "$" and text.startswith("\\\n", i + 1):
            text = text[:i + 1] + text[i + 3:]
            continue
        ansi = ANSI_C_QUOTE.match(text, i) if text.startswith("$'", i) and quote != '"' else None
        if text.startswith("$(", i):
            stack.append((quote, ")"))
            quote = ""
            out.append("$(")
            i += 2
            continue
        if c == "`" and not (stack and stack[-1][1] == "`" and not quote):
            stack.append((quote, "`"))
            quote = ""
        elif quote == '"':
            quote = "" if c == '"' else quote
        elif ansi:
            out.append("'" + _ansi_c_decode(ansi.group(1)) + "'")
            i = ansi.end()
            continue
        elif c == "`" or (c == ")" and stack and stack[-1][1] == ")"):
            quote = stack.pop()[0]
        elif c == "(" and stack:
            stack.append(("", ")"))
        elif c in "'\"":
            quote = c
        elif c == "#" and (not out or out[-1][-1] in " \t\n;&|()<>"):
            comment = True
        out.append(c)
        i += 1
    return "".join(out)


def _unquoted_text(command, end_parameters=False):
    """The command as one plain text for the two checks below, never split into commands, so a comment, pipe
    or substitution cannot hide a line from them (#1870): backslash newlines joined, `$'..'` decoded and
    `$"..."` read as a quote, then quotes and backslashes dropped. Comment text stays in (#1887)."""
    text = _scan_shell(command).replace('$"', '"')
    if end_parameters:
        text = PARAMETER.sub("}", text)
    return re.sub(r"[\"'\\]", "", text).lower()


def check_built_blocked_names(command):
    """Deny an expansion followed directly by a 5+ character tail of a blocked script name, read as text."""
    flat = _unquoted_text(command, end_parameters=True)
    tails = {name.lower()[i:] for name in BLOCKED_SCRIPTS for i in range(len(name) - 4)}
    for match in EXPANSION_END.finditer(flat):
        rest = flat[match.end():]
        for tail in tails:
            if rest.startswith(tail) and not re.match(r"[a-z0-9_./-]", rest[len(tail):len(tail) + 1]):
                name = next(n for n in sorted(BLOCKED_SCRIPTS) if n.lower().endswith(tail))
                deny(f"{name} runs only inside the deploy pipeline (the deploy wrapper through /deploy). "
                     "A script name built from `$`, a backtick or a glob is refused even to read; "
                     "write the name out in full.")


# ---------------------------------------------------------------- Blocked script run guard (#1887)

# With blocked_scripts set, the guard refuses to run what it cannot read: eval, and a program or script word
# built from `$`, a backtick, a glob or a brace list, also inside `<shell> -c`, `find -exec` and the wrappers.
# _RunReader flattens the command the way bash reads it; what it cannot model is refused, never skipped.
RUN_GUARD_DENY = ("Refused: this project lists blocked_scripts, so eval and a program or script name built from "
                  "`$`, a backtick, a glob, a brace list or a `$'...'` escape cannot run, also inside `<shell> -c`. "
                  "Write the program and script names out in full.")
BUILT_WORD = re.compile(r"[$`*?\[]|\{[^}]*(?:,|\.\.)")
ASSIGN_WORD = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?\+?=")
REDIRECT_WORD = re.compile(r"^[0-9]*(?:&>>?|[<>]&?|>>|<<<?|<>)")
INPUT_REDIRECT = re.compile(r"^[0-9]*<(?![<&>(])")
RUN_LEAD = {"if", "while", "until", "!", "{", "}", "then", "do", "else", "elif", "time", "builtin", "--", "-p"}
RUN_NOT_A_PROGRAM = {"[", "[[", "test", "case", "esac", "for", "select", "in", "done", "fi"}
SHELL_OPTION_VALUE = {"-o", "+o", "-O", "+O", "--rcfile", "--init-file"}
RUN_WRAPPERS = WRAPPERS | {"env", "timeout", "xargs"}
HEREDOC_RUNNERS = SHELLS | {"source", ".", "eval", "xargs"}
# `$((...))` with no parens, quotes or backticks inside is arithmetic, and so is `((...))` in command place in
# the top shell; under `sh -c` a dash reads `((` as two subshells, so there only `$((` counts.
ARITHMETIC = re.compile(r"\(\([A-Za-z0-9_\s$+*/%<>=!&|^~?:,;#.\[\]{}-]*\)\)")
# `${...}` holding no quote, backtick, backslash or substitution; anything else in a `${` is refused.
SIMPLE_PARAMETER = re.compile(r"\$\{(?:[^{}'\"`\\$]|\$[A-Za-z0-9_@*#?!$-]|\$\{[^{}'\"`\\$]*\})*\}")
COMMAND_START_WORD = re.compile(r"(?:^|[\s;&|(){}])(?:then|do|else|elif|if|while|until|!|time)$")


class _Unreadable(Exception):
    pass


class _RunReader:
    """Read `text` as bash does into flat parts: comments dropped, backslash newlines joined, each `$(...)`,
    backtick and `<(...)` body read as its own part and left as `$_`, `$'...'` decoded and quoted again,
    arithmetic and case patterns dropped. Heredoc bodies fed to a shell, eval, source or xargs go to `scripts`;
    a quoted data body is dropped and an unquoted one keeps its substitutions. Raises _Unreadable on what it
    cannot model: an unclosed quote, substitution or heredoc, a quote or substitution inside `${...}`, a
    backslash inside backticks."""

    def __init__(self, text, depth):
        self.text, self.depth, self.parts, self.scripts = text, depth, [], []

    def read(self):
        self._level(0, None)
        return self

    def _sub(self, i, closer):
        """Read the body that starts at `i` as its own part; return the index after its closer."""
        return self._level(i, closer)

    def _level(self, i, closer):
        out, cases, pending, quote = [], [], [], ""

        def last():
            return out[-1][-1] if out and out[-1] else "\n"

        def command_start():
            done = "".join(out).rstrip(" \t")
            return not done or done[-1] in ";&|(){}\n" or COMMAND_START_WORD.search(done)

        while i < len(self.text):
            t = self.text
            c = t[i]
            if cases and cases[-1] == "pattern" and not quote:
                i = self._case_pattern(i, cases, out)
                continue
            if t.startswith("\\\n", i):
                i += 2
                continue
            if c == "$" and t.startswith("\\\n", i + 1):
                self.text = t[:i + 1] + t[i + 3:]
                continue
            if c == "`":
                if closer == "`":
                    if quote or pending or cases:
                        raise _Unreadable
                    self.parts.append("".join(out))
                    return i + 1
                i = self._sub(i + 1, "`")
                out.append("$_")
                continue
            if t.startswith("$((", i):
                m = ARITHMETIC.match(t, i + 1)
                if m:
                    out.append("0")
                    i = m.end()
                    continue
            if t.startswith("$(", i):
                i = self._sub(i + 2, ")")
                out.append("$_")
                continue
            if t.startswith("${", i):
                m = SIMPLE_PARAMETER.match(t, i)
                if not m:
                    raise _Unreadable
                out.append(m.group(0))
                i = m.end()
                continue
            if c == "\\":
                if closer == "`":
                    raise _Unreadable
                out.append(t[i:i + 2])
                i += 2
                continue
            if quote:
                if c == '"':
                    quote = ""
                out.append(c)
                i += 1
                continue
            if t.startswith("$'", i):
                m = ANSI_C_QUOTE.match(t, i)
                if not m:
                    raise _Unreadable
                out.append("$" + shlex.quote(_ansi_c_decode(m.group(1))))
                i = m.end()
                continue
            if t.startswith('$"', i):
                i += 1
                continue
            if c == "'":
                end = t.find("'", i + 1)
                if end < 0:
                    raise _Unreadable
                out.append(t[i:end + 1])
                i = end + 1
            elif c == '"':
                quote = c
                out.append(c)
                i += 1
            elif c == "#" and last() in " \t\n;&|()<>":
                end = t.find("\n", i)
                i = len(t) if end < 0 else end
            elif t.startswith(("<(", ">("), i):
                i = self._sub(i + 2, ")")
                out.append("$_")
            elif c == ")" and closer == ")":
                if pending or cases:
                    raise _Unreadable
                self.parts.append("".join(out))
                return i + 1
            elif (t.startswith("((", i) and not self.depth and ARITHMETIC.match(t, i)
                  and (command_start() or re.search(r"(?:^|\s)for[ \t]*$", "".join(out)))):
                out.append(" 0 ")
                i = ARITHMETIC.match(t, i).end()
            elif t.startswith("<<", i) and not t.startswith("<<<", i):
                i = self._heredoc_operator(i, pending, out)
            elif t.startswith("<<<", i):
                out.append("<<<")
                i += 3
            elif c == "\n":
                out.append(c)
                i = self._heredoc_bodies(i + 1, pending, out)
            elif cases and cases[-1] == "body" and t.startswith((";;&", ";;", ";&"), i):
                out.append("\n")
                cases[-1] = "pattern"
                i += 3 if t.startswith(";;&", i) else 2
            elif c.isascii() and (c.isalnum() or c == "_") and last() in " \t\n;&|(){}!":
                word = SHELL_WORD.match(t, i).group(0)
                end = i + len(word)
                bare = end == len(t) or t[end] in " \t\n;&|()<>"
                if bare and word == "case" and command_start():
                    cases.append("word")
                elif bare and word == "in" and cases and cases[-1] == "word":
                    cases[-1] = "pattern"
                elif bare and word == "esac" and cases and command_start():
                    cases.pop()
                out.append(word)
                i = end
                if cases and cases[-1] == "pattern":
                    out.append("\n")
            else:
                out.append(c)
                i += 1
        if closer or quote or pending or cases:
            raise _Unreadable
        self.parts.append("".join(out))
        return i

    def _case_pattern(self, i, cases, out):
        """Drop one case pattern (`a|b)` or `(a)`), or close the case at `esac`."""
        t = self.text
        while i < len(t) and t[i] in " \t\n":
            i += 1
        if t.startswith("esac", i) and (i + 4 == len(t) or t[i + 4] in " \t\n;&|()<>"):
            cases.pop()
            out.append("esac")
            return i + 4
        if i < len(t) and t[i] == "(":
            i += 1
        depth = 0
        while i < len(t):
            c = t[i]
            if c in "'\"":
                end = t.find(c, i + 1)
                if end < 0:
                    raise _Unreadable
                i = end + 1
                continue
            if c == "\\":
                i += 2
                continue
            if c == "`" or t.startswith("$(", i) or c == "\n":
                raise _Unreadable
            if c == "(":
                depth += 1
            elif c == ")":
                if not depth:
                    cases[-1] = "body"
                    out.append("\n")
                    return i + 1
                depth -= 1
            i += 1
        raise _Unreadable

    def _heredoc_operator(self, i, pending, out):
        t = self.text
        m = HEREDOC_OP.match(t, i)
        j, delim, quoted = m.end(), "", False
        while j < len(t) and t[j] not in " \t\n;&|<>()":
            c = t[j]
            if c in "'\"":
                end = t.find(c, j + 1)
                if end < 0:
                    raise _Unreadable
                delim += t[j + 1:end]
                quoted, j = True, end + 1
            elif c == "\\":
                delim += t[j + 1:j + 2]
                quoted, j = True, j + 2
            else:
                delim += c
                j += 1
        if not delim:
            raise _Unreadable
        pending.append((bool(m.group(1)), delim, quoted))
        out.append("<<" + delim)
        return j

    def _heredoc_bodies(self, i, pending, out):
        """Read the bodies of the heredocs opened on the line that just ended; return the index after them."""
        if not pending:
            return i
        line = "".join(out).rstrip("\n").rsplit("\n", 1)[-1]
        runs = any(os.path.basename(w) in HEREDOC_RUNNERS for w in re.split(r"[\s;&|()<>]+", line))
        lines = self.text[i:].splitlines(keepends=True)
        for dash, delim, quoted in pending:
            body = []
            while True:
                if not lines:
                    raise _Unreadable
                text = lines.pop(0)
                i += len(text)
                if (text.rstrip("\r\n").lstrip("\t") if dash else text.rstrip("\r\n")) == delim:
                    break
                body.append(text)
            if runs:
                self.scripts.append("".join(body))
            elif not quoted:
                self.scripts.extend(substitutions("".join(body)))
        pending.clear()
        out.append("\n")
        return i


def _wrapper_tails(tokens, depth):
    """Check every word after a wrapper's options that an option value may have pushed into program place:
    `sudo -u root $C` and `stdbuf -o L $C` run `$C`. `env -S` in any spelling is refused (#1887 review)."""
    j = 0
    while j < len(tokens) and ENV_ASSIGN.match(tokens[j]):
        j += 1
    if j >= len(tokens) or os.path.basename(tokens[j]) not in RUN_WRAPPERS:
        return
    is_env = os.path.basename(tokens[j]) == "env"
    start = j + 1
    k = start
    while k < len(tokens) and (tokens[k].startswith("-") or (k > start and tokens[k - 1].startswith("-"))
                               or ENV_ASSIGN.match(tokens[k])):
        if is_env and re.match(r"^(?:-[A-Za-z]*S|--sp)", tokens[k]):
            deny(RUN_GUARD_DENY)
        k += 1
    for c in range(start + 1, min(k + 1, len(tokens))):
        if tokens[c - 1].startswith("-") or tokens[c - 2].startswith("-"):
            _check_run_words(tokens[c:], depth)


def _check_run_words(tokens, depth):
    for j, word in enumerate(tokens):  # `bash < bin/$S` and `< bin/$S bash` run the file they read
        m = INPUT_REDIRECT.match(word)
        if m:
            target = word[m.end():] or (tokens[j + 1] if j + 1 < len(tokens) else "")
            if BUILT_WORD.search(target) and any(os.path.basename(w) in SHELLS | {"source", "."} for w in tokens):
                deny(RUN_GUARD_DENY)
    i = 0
    while i < len(tokens):
        if tokens[i] in {"function", "coproc"}:  # `function f {`, `coproc f {`: the name is no program
            i += 2 if i + 2 < len(tokens) and tokens[i + 2] in {"{", "(", "()"} else 1
        elif tokens[i] in RUN_LEAD or tokens[i] == "()" or ASSIGN_WORD.match(tokens[i]):
            i += 1
        elif REDIRECT_WORD.match(tokens[i]):
            i += 2 if REDIRECT_WORD.fullmatch(tokens[i]) else 1
        else:
            break
    tokens = tokens[i:]
    if len(tokens) > 1 and os.path.basename(tokens[0]) == "command" and tokens[1] in {"-v", "-V"}:
        return  # a lookup, it runs nothing
    if tokens and tokens[0].startswith("("):  # `((cmd))` under `sh -c` is two subshells
        tokens = [tokens[0].lstrip("(")] + tokens[1:] if tokens[0].lstrip("(") else tokens[1:]
        return _check_run_words(tokens, depth)
    _wrapper_tails(tokens, depth)
    prog, args = program_and_args(tokens)
    if not prog or prog in RUN_NOT_A_PROGRAM:
        return
    if re.fullmatch(r"[0-9.]+[smhd]?", prog) and args:  # the value of `nice -n 5` or `timeout -k 5 10`
        return _check_run_words(args, depth)
    base = os.path.basename(prog)
    if BUILT_WORD.search(prog) or base == "eval":
        deny(RUN_GUARD_DENY)
    if base in SHELLS or base in {"source", "."}:
        j = 0
        while j < len(args):
            arg = args[j]
            if REDIRECT_WORD.match(arg):
                j += 2 if REDIRECT_WORD.fullmatch(arg) else 1
                continue
            if base in SHELLS and re.match(r"^-[A-Za-z]*c[A-Za-z]*$", arg):
                if j + 1 < len(args):
                    check_blocked_script_runs(args[j + 1], depth + 1)
                return
            if arg in SHELL_OPTION_VALUE:
                j += 2
            elif arg.startswith(("-", "+")):
                j += 1
            else:
                if BUILT_WORD.search(arg):
                    deny(RUN_GUARD_DENY)
                return
    if base == "find":
        for j, arg in enumerate(args):
            if arg in {"-exec", "-execdir", "-ok", "-okdir"}:
                end = next((k for k in range(j + 1, len(args)) if args[k] in {";", "+"}), len(args))
                _check_run_words(args[j + 1:end], depth)


def check_blocked_script_runs(command, depth=0):
    """Deny eval and a built program or script word in every command of `command`, as _RunReader reads it.
    What the reader cannot model is denied."""
    if depth > 3:
        deny("Shell command nesting exceeds the guard inspection limit. Split the command into separate calls.")
    try:
        reader = _RunReader(command, depth).read()
    except _Unreadable:
        deny(RUN_GUARD_DENY)
    for part in reader.parts:
        for seg in segments(part):
            _check_run_words(words(seg), depth)
    for script in reader.scripts:
        check_blocked_script_runs(script, depth + 1)


def _part_named(part, tokens):
    """True when a token holds the path component, or is a glob or brace pattern that could match it."""
    return any(part in token or (re.search(r"[*?\[{]", token)
                                 and fnmatch.fnmatchcase(part, re.sub(r"\{[^}]*\}?", "*", token)))
               for token in tokens)


_GH_JQ_LEAD = WRAPPERS | {"do", "then", "else", "elif", "if", "while", "until", "!"}
_GH_JQ_BAIL_WORDS = {"case", "esac", "alias", "shopt", "function", "coproc", "eval", "select", "source"}


def _mask_gh_jq_braces(command):
    """Replace `{` and `}` with spaces inside complete single-quoted `gh ... --jq` filter values so
    check_secrets_dir_by_variable does not turn jq object constructors into `*` globs (#3057).

    Returns `command` unchanged on any construct it does not model identically to Bash, including any
    unquoted `#` anywhere in the command, backslashes, backticks, carriage returns, `<`, `>(`, `${`,
    `$'`, `$"`, `((`, `$((`, `[[`, glued `(`, bail keywords, or unbalanced quotes/parens.
    """
    if "--jq" not in command or "'" not in command or "{" not in command:
        return command
    out = []
    stack = []
    quote = None
    cmd_base = None
    gh_sub = None
    expect_jq = False
    glued = False
    i, n = 0, len(command)
    while i < n:
        c = command[i]
        if quote == '"':
            if c in "\\`\r" or command.startswith(("${", "$(("), i):
                return command
            if command.startswith("$(", i):
                stack.append((quote, cmd_base, gh_sub, False))
                quote, cmd_base, gh_sub, expect_jq, glued = None, None, None, False, False
                out.append("$(")
                i += 2
            elif c == '"':
                quote = None
                glued = True
                out.append(c)
                i += 1
            else:
                out.append(c)
                i += 1
            continue
        if c in "\\`\r#<":
            return command
        if command.startswith((">(", "${", "$'", '$"', "((", "$(("), i):
            return command
        if c == "'":
            end = command.find("'", i + 1)
            if end < 0:
                return command
            chunk = command[i:end + 1]
            if expect_jq and not glued and (end + 1 == n or command[end + 1] in " \t\n;|&()>"):
                chunk = "'" + command[i + 1:end].replace("{", " ").replace("}", " ") + "'"
            out.append(chunk)
            expect_jq = False
            glued = True
            i = end + 1
            continue
        if c == '"':
            quote = '"'
            expect_jq = False
            out.append(c)
            i += 1
            continue
        if command.startswith("$(", i):
            if cmd_base == "gh" and gh_sub is None:
                return command
            stack.append((None, cmd_base, gh_sub, False))
            cmd_base, gh_sub, expect_jq, glued = None, None, False, False
            out.append("$(")
            i += 2
            continue
        if c == "(":
            prev = out[-1][-1] if out and out[-1] else ""
            if glued or (prev and prev not in " \t\n;&|()"):
                return command
            stack.append((None, cmd_base, gh_sub, False))
            cmd_base, gh_sub, expect_jq, glued = None, None, False, False
            out.append(c)
            i += 1
            continue
        if c == ")":
            if not stack:
                return command
            quote, cmd_base, gh_sub, expect_jq = stack.pop()
            glued = True
            out.append(c)
            i += 1
            continue
        if c in ";|&\n":
            cmd_base, gh_sub, expect_jq, glued = None, None, False, False
            out.append(c)
            i += 1
            continue
        if c in " \t":
            glued = False
            out.append(c)
            i += 1
            continue
        j = i
        while j < n and command[j] not in " \t\r\n;|&()'\"`\\<>#":
            if command.startswith("$(", j):
                break
            j += 1
        if j == i:
            out.append(c)
            expect_jq = False
            glued = True
            i += 1
            continue
        word = command[i:j]
        if (word in _GH_JQ_BAIL_WORDS or "${" in word or "((" in word or "[[" in word
                or (word.endswith("$") and j < n and command[j] in "'\"")):
            return command
        was_glued = glued
        out.append(word)
        i = j
        next_ch = command[j] if j < n else ""
        word_ended = next_ch == "" or next_ch in " \t\n;|&()>"
        if cmd_base is None:
            if not was_glued and word == ".":
                return command
            if not was_glued and not ENV_ASSIGN.match(word):
                base = os.path.basename(word)
                if base not in _GH_JQ_LEAD:
                    cmd_base = base if word_ended else "_glued"
        elif cmd_base == "gh":
            if word in GH_RUNS_PROGRAMS:
                return command
            if gh_sub is None and not was_glued and word_ended and not word.startswith("-"):
                gh_sub = word
            elif (gh_sub is not None and not was_glued and (
                    (word == "--jq" and next_ch in " \t")
                    or (word == "--jq=" and next_ch == "'"))):
                expect_jq = True
                glued = False
                continue
            else:
                expect_jq = False
        glued = not word_ended
    if quote or stack:
        return command
    return "".join(out)


def check_secrets_dir_by_variable(command):
    """Deny any `$` or backtick in a command that names every component of a configured secrets dir, written
    out or through a glob. No split into reading and non reading commands: that parse lost text to comments,
    pipes, `<(...)` and quoted parens, so this check fails closed instead (#1870)."""
    flat = _unquoted_text(_mask_gh_jq_braces(command))
    if "$" not in flat and "`" not in flat:
        return
    # `$?`, `$*` and `${?}` are parameters, not globs; a `${...}` with more inside stays in, as a possible glob.
    plain = PARAMETER.sub(" ", re.sub(r"\$\{(?:[a-z_][a-z0-9_]*|[0-9@*#?$!-])\}", " ", flat))
    # The `${` that opens `${X:-word}` or `${#X}` is no brace pattern (#1887): drop the opening and the name, so
    # only the word stays in; a `}` with no `{` before it in its token goes too.
    plain = re.sub(r"\$\{[#!]?(?:[a-z_][a-z0-9_]*|[0-9@*#?$!-])(?=[}:#%/^,@\[+=?-])", " ", plain)
    tokens = [t for t in (t if "{" in t else t.replace("}", "") for t in re.split(r"[^a-z0-9_.*?\[\]{},-]+", plain))
              if t]
    # #2451: a `{` with no `}` and no `,` is no brace expansion (the awk program `"{print $0}"` splits on its space).
    tokens = [t for t in tokens if not ("{" in t and "}" not in t and "," not in t)]
    if any(all(_part_named(part.lower(), tokens) for part in _path_parts(rel)) for rel in SECRETS_DIR_RELPATHS):
        _deny_hidden()


# ---------------------------------------------------------------- Plain commit gate (#2023)

# Only a command in a small closed grammar ("plain") gets the staged path check. Any other command that may commit
# is refused, so a form the reader gets wrong refuses a command instead of letting a commit through. Agent shell
# state does not carry over between tool calls, so a commit hidden in a variable is spelled out in the same command.
COMMIT_REFUSE = ("This command commits, but the guard cannot read it with certainty ({}). Run `git add <paths>` and "
                 "`git commit -m ...` as plain commands: literal program names, no variables or substitutions in the "
                 "program or folder, no `eval`, `<shell> -c`, wrappers, subshells, functions, globs or line "
                 "continuations. A heredoc message as `-m \"$(cat <<'EOF' ... EOF)\"` is fine.")
MESSAGE_FLAGS = {"-m", "--message", "-b", "--body", "-t", "--title", "--subject", "--spec", "--question", "--reason",
                 "--comment", "--description"}
VALUE_END = r"(?=[ \t\n;&|]|\Z)"
HEREDOC_VALUE = re.compile(r"\"\$\(cat <<(['\"])([A-Za-z_][A-Za-z0-9_]*)\1\n(?:(?!\2\n)[^\n]*\n)*\2\n[ \t]*\)\"" + VALUE_END)
QUOTED_VALUE = re.compile(r"(?:'[^']*'|\"(?:[^\"\\`$]|\\.|\$(?![({]))*\")" + VALUE_END, re.S)
LONG_FLAG_EQ = re.compile(r"(--[a-z-]+)=")
ANSI_C_WITH_ESCAPE = re.compile(r"\$'[^']*\\")
GIT_WORD = re.compile(r"(?<![a-z0-9_.-])git(?![a-z0-9_-])")
COMMIT_WORD = re.compile(r"(?<![a-z0-9_-])commit(?![a-z0-9_])")
BUILT_GIT_SUBCOMMAND = re.compile(r"(?<![a-z0-9_.-])git(?:\s+(?:-[cC]\s+\S+|-\S+))*\s+[$`]")
PLAIN_CHAR = re.compile(r"[A-Za-z0-9_./~=:@%+,-]")
NAME_REF = re.compile(r"\$(?:[A-Za-z_][A-Za-z0-9_]*|\{[A-Za-z_][A-Za-z0-9_]*\})")
OUT_REDIRECT = re.compile(r"[0-9]?>&[0-9](?![A-Za-z0-9_./~=:@%+,-])|[0-9]?>>?[ \t]*")
SHELL_KEYWORDS = {"if", "then", "else", "elif", "fi", "while", "until", "for", "do", "done", "case", "esac", "select",
                  "function", "coproc"}
OPAQUE_PROGRAMS = SHELLS | WRAPPERS | SHELL_KEYWORDS | {"eval", "source", ".", "exec", "command", "builtin", "xargs",
                                                        "find", "env", "timeout", "watch", "script", "alias", "trap"}
EXPORTERS = {"export", "declare", "typeset", "readonly", "local"}
ADD_OPTIONS = {"-A", "--all", "-u", "--update", "-f", "--force", "-v", "--verbose", "-N", "--intent-to-add", "-n",
               "--dry-run", "--"}
COMMIT_VALUE_FLAGS = {"-m", "--message", "-F", "--file", "-C", "-c", "--reuse-message", "--reedit-message", "--author",
                      "--date", "-t", "--template", "--fixup", "--squash", "--trailer", "--cleanup"}
COMMIT_PATHS_FLAGS = {"-i", "-o", "--include", "--only", "--pathspec-from-file", "-p", "--patch", "--interactive"}
# Git verbs that stage or move a path without `git add`, so the staged check cannot see what they touch (#2030).
INDEX_OTHER_VERBS = {"rm", "mv", "apply", "update-index"}


class _NotPlain(Exception):
    """The command is outside the plain grammar. The message is the first reason, for the refusal."""


class _Word:
    def __init__(self, raw, text, quoted, dollar, glob):
        self.raw, self.text, self.quoted, self.dollar, self.glob = raw, text, quoted, dollar, glob


def _mask_word_end(text, i):
    """End of the word at `i` for the mask scan, or None at a `$(`, `${`, backtick, `$'` or `<` (the rest stays
    unmasked). Bash nests quotes inside `${...}`, so the scan cannot tell where such a word ends."""
    n = len(text)
    while i < n:
        c = text[i]
        if c in " \t\n;&|()":
            return i
        if c in "`<" or text.startswith(("$(", "${", "$'"), i):
            return None
        if c == "\\":
            i += 2
        elif c == "'":
            k = text.find("'", i + 1)
            if k < 0:
                raise ValueError("unclosed quote")
            i = k + 1
        elif c == '"':
            i += 1
            while True:
                if i >= n:
                    raise ValueError("unclosed quote")
                if text[i] == "\\":
                    i += 2
                    continue
                if text[i] == "`" or text.startswith(("$(", "${"), i):
                    return None
                i += 1
                if text[i - 1] == '"':
                    break
        else:
            i += 1
    return i


def _mask_scan(text):
    out, seg, value_next, i = [], [], False, 0
    while i < len(text):
        c = text[i]
        if c in " \t":
            out.append(c)
            i += 1
            continue
        if c in "\n;&|()":
            out.append(c)
            seg, value_next, i = [], False, i + 1
            continue
        kind = None
        if seg and seg[0] == "git":
            kind = "git"
        elif seg and (seg[0] == "gh" or seg[:2] == ["orca", "orchestration"]):
            kind = "text"
        flag = LONG_FLAG_EQ.match(text, i) if kind else None
        start = flag.end() if flag and flag.group(1) in MESSAGE_FLAGS else i if value_next else None
        if start is not None:
            value = HEREDOC_VALUE.match(text, start) or (kind == "text" and QUOTED_VALUE.match(text, start))
            if value:
                out.append(text[i:start] + '"TEXT"')
                seg.append("TEXT")
                value_next, i = False, value.end()
                continue
        if c == "#":
            break
        end = _mask_word_end(text, i)
        if end is None:
            break
        word = text[i:end]
        out.append(word)
        seg.append(word)
        value_next, i = bool(kind) and word in MESSAGE_FLAGS, end
    return "".join(out) + text[i:]


def mask_inert_text(text):
    """Step 1 of #2023: the value of a message flag that is inert text becomes "TEXT". A closed `"$(cat <<'X' ...
    X)"` that is a whole value in a git, gh or `orca orchestration` command, and in gh and `orca orchestration` also
    one quoted string with no backtick and no `$(`. Any error or unclosed form leaves the text unmasked."""
    try:
        return _mask_scan(text)
    except Exception:
        return text


def commit_trigger(masked):
    """True when the command may commit: the word `commit`, or `git` and its options followed by a built word."""
    try:
        bare = re.sub(r"\\\n|[\\'\"]", "", masked.lower())
        if COMMIT_WORD.search(bare) or BUILT_GIT_SUBCOMMAND.search(bare):
            return True
        if ANSI_C_WITH_ESCAPE.search(masked) and GIT_WORD.search(bare):
            return True
        flat = _unquoted_text(masked)
        return bool(COMMIT_WORD.search(flat) or BUILT_GIT_SUBCOMMAND.search(flat))
    except Exception:
        return "commit" in re.sub(r"\\\n|[\\'\"\s]", "", RAW_COMMAND.lower())


def _plain_word(text, i):
    start, parts, quoted, dollar, glob, n = i, [], False, False, False, len(text)
    while i < n:
        c = text[i]
        if c in " \t;|>" or text.startswith("&&", i):
            break
        if c == "&":
            raise _NotPlain("a lone `&`")
        if PLAIN_CHAR.match(c):
            parts.append(c)
            i += 1
        elif c == "$":
            ref = NAME_REF.match(text, i)
            if not ref:
                raise _NotPlain("a `$` that is not `$NAME`")
            parts.append(ref.group(0))
            dollar, i = True, ref.end()
        elif c == "'":
            k = text.find("'", i + 1)
            if k < 0:
                raise _NotPlain("an unclosed quote")
            glob = glob or any(ch in text[i + 1:k] for ch in "*?[")
            parts.append(text[i + 1:k])
            quoted, i = True, k + 1
        elif c == '"':
            quoted, i = True, i + 1
            while True:
                if i >= n:
                    raise _NotPlain("an unclosed quote")
                d = text[i]
                if d == '"':
                    i += 1
                    break
                if d == "\\":
                    if text[i + 1:i + 2] not in ('"', "\\", "`", "$"):
                        raise _NotPlain("a backslash")
                    parts.append(text[i + 1])
                    i += 2
                elif d == "`":
                    raise _NotPlain("a backtick")
                elif d == "$":
                    ref = NAME_REF.match(text, i)
                    if not ref:
                        raise _NotPlain("a `$` that is not `$NAME`")
                    parts.append(ref.group(0))
                    dollar, i = True, ref.end()
                else:
                    glob = glob or d in "*?["
                    parts.append(d)
                    i += 1
        elif c == "\\":
            raise _NotPlain("a backslash")
        else:
            raise _NotPlain(f"the character `{c}`")
    return _Word(text[start:i], "".join(parts), quoted, dollar, glob), i


def _plain_segments(text):
    """The words of each segment and the operators between them, or _NotPlain. Output redirects are dropped."""
    if "\n" in text:
        raise _NotPlain("a newline; put each message paragraph in its own `-m`")
    segs, ops, i = [[]], [], 0
    while i < len(text):
        c = text[i]
        if c in " \t":
            i += 1
            continue
        op = next((o for o in ("&&", "||", ";", "|") if text.startswith(o, i)), None)
        if op:
            if not segs[-1]:
                raise _NotPlain(f"an empty command before `{op}`")
            ops.append(op)
            segs.append([])
            i += len(op)
            continue
        redirect = OUT_REDIRECT.match(text, i)
        if redirect and (c == ">" or text[i + 1:i + 2] == ">"):
            i = redirect.end()
            if "&" not in redirect.group(0):
                target, i = _plain_word(text, i)
                if not target.text or target.quoted or target.dollar:
                    raise _NotPlain("a redirect to a target that is not literal")
            continue
        word, i = _plain_word(text, i)
        segs[-1].append(word)
    if not segs[-1]:
        if not ops or ops[-1] != ";":
            raise _NotPlain("an empty command")
        segs.pop()
        ops.pop()
    return segs, ops


class _GitStep:
    def __init__(self, verb, args, folder):
        self.verb, self.args, self.folder = verb, args, folder


def _git_step(words, folder):
    """The add, stage or commit step of one plain `git` segment, or None for any other subcommand."""
    i = 1
    while i < len(words):
        w = words[i]
        if w.raw == "-C":
            value = words[i + 1] if i + 1 < len(words) else None
            if value is None or value.quoted or value.dollar or not value.text:
                raise _NotPlain("a `git -C` folder that is not literal")
            folder = os.path.normpath(os.path.join(folder, os.path.expanduser(value.text)))
            i += 2
        elif w.raw in ("--no-pager", "-P"):
            i += 1
        elif w.text.startswith("-"):
            raise _NotPlain(f"the git option `{w.text}`")
        else:
            break
    if i >= len(words):
        return None
    sub = words[i]
    if sub.quoted or sub.dollar:
        raise _NotPlain("a git subcommand that is not literal")
    if sub.text in GIT_RUNS_PROGRAMS:
        raise _NotPlain(f"`git {sub.text}` runs other programs")
    args = words[i + 1:]
    if sub.text in ("add", "stage"):
        for w in args:
            if w.text == "--":
                break
            if w.text.startswith("-") and w.text not in ADD_OPTIONS:
                raise _NotPlain(f"the `git {sub.text}` option `{w.text}`")
        return _GitStep("add", args, folder)
    if sub.text == "commit":
        return _GitStep("commit", args, folder)
    if sub.text in INDEX_OTHER_VERBS:
        raise _NotPlain(f"`git {sub.text}`, which stages or moves a path without `git add`")
    return None


def plain_commit_steps(masked):
    """Step 2 of #2023: the add and commit steps of a plain command in written order, and whether it has a `|`.
    Raises _NotPlain, naming the first reason, for any command outside the grammar."""
    segs, ops = _plain_segments(masked)
    folder, steps = GATE_CWD or os.getcwd(), []
    for n, words in enumerate(segs):
        if all(ASSIGN_WORD.match(w.raw) for w in words):
            if any(GIT_ENV_ASSIGN.match(w.raw) for w in words):
                raise _NotPlain("a `GIT_*` variable")
            continue
        if ASSIGN_WORD.match(words[0].raw):
            raise _NotPlain("a variable set before a program")
        prog = words[0]
        if prog.quoted or prog.dollar:
            raise _NotPlain("a program name that is quoted or built from a variable")
        base = os.path.basename(prog.text)
        if base in OPAQUE_PROGRAMS or INTERPRETERS.match(base):
            raise _NotPlain(f"`{base}` runs other commands")
        if base in ("pushd", "popd"):
            raise _NotPlain(f"`{base}`")
        if base == "cd":
            dest = words[1] if len(words) == 2 else None
            if (n or not ops or ops[0] != "&&" or dest is None or dest.quoted or dest.dollar
                    or dest.text.startswith("-") or any(o in (";", "||") for o in ops)):
                raise _NotPlain("a `cd` that is not the first step followed only by `&&` and `|`")
            folder = os.path.normpath(os.path.join(folder, os.path.expanduser(dest.text)))
            continue
        if base in EXPORTERS and any(GIT_ENV_ASSIGN.match(w.text) for w in words[1:]):
            raise _NotPlain("a `GIT_*` variable")
        if base != "git":
            if any(os.path.basename(w.text) == "git" for w in words[1:]):
                raise _NotPlain(f"`{base}` is given `git` to run")
            continue
        step = _git_step(words, folder)
        if step:
            steps.append(step)
    return steps, "|" in ops


def _names(text):
    return [p for p in (text or "").split("\0") if p]


def _all_changed(folder):
    """(top level, the modified, deleted, staged and untracked files of the whole repo) seen from `folder`."""
    if not os.path.isdir(folder):
        raise _NotPlain("a folder that does not exist yet")
    top = (gate_run(["git", "rev-parse", "--show-toplevel"], folder) or "").strip()
    if not top:
        return None, set()
    out = set()
    for cmd in (["diff", "--name-only", "-z"], ["diff", "--cached", "--name-only", "-z"],
                ["ls-files", "--others", "--exclude-standard", "-z"]):
        out |= set(_names(gate_run(["git", "-C", top, *cmd], folder)))
    return top, out


def pending_add_paths(step):
    """Repo paths a plain `git add` step stages. A path word is trusted only when it resolves, exactly, to a changed
    file or a folder holding one; any other path counts as itself plus every changed file. `-A`, `-u`, no path,
    a `$`, a leading `:` or a quoted glob count as every changed file. `-n` stages nothing."""
    specs, every, paths_only = [], False, False
    for w in step.args:
        if not paths_only and w.text == "--":
            paths_only = True
        elif not paths_only and w.text.startswith("-"):
            if w.text in ("-n", "--dry-run"):
                return set()
            every = every or w.text in ("-A", "--all", "-u", "--update")
        else:
            specs.append(w)
    top, changed = _all_changed(step.folder)
    if not top:
        return set()
    if every or not specs or any(w.dollar or "$" in w.text or w.text.startswith(":") or w.glob for w in specs):
        return set(changed)
    out = set()
    for w in specs:
        joined = os.path.normpath(os.path.join(step.folder, os.path.expanduser(w.text)))
        # Resolve the parent only: a symlink at the path itself is the staged path, not its target.
        full = os.path.join(os.path.realpath(os.path.dirname(joined)), os.path.basename(joined))
        rel = os.path.relpath(full, os.path.realpath(top)).replace("\\", "/")
        hits = changed if rel == "." else {p for p in changed if p == rel or p.startswith(rel + "/")}
        out |= hits or (changed | ({rel} if rel != ".." and not rel.startswith("../") else set()))
    return out


def _commit_reads(args):
    """(commits the worktree too, counts as every changed file) for the words after `git commit`."""
    worktree, every, i = False, False, 0
    while i < len(args):
        t = args[i].text
        flag = t.split("=", 1)[0] if t.startswith("--") else t
        if flag in COMMIT_VALUE_FLAGS:
            value = t.split("=", 1)[1] if "=" in t and t.startswith("--") else (
                args[i + 1].raw if i + 1 < len(args) else "")
            if flag not in ("-m", "--message") and "$" in value:
                every = True
            i += 1 if "=" in t and t.startswith("--") else 2
            continue
        if "$" in args[i].raw or flag in COMMIT_PATHS_FLAGS or not t.startswith("-") or t in ("-", "--"):
            every = True
        elif t == "--all":
            worktree = True
        elif not t.startswith("--"):
            for k, ch in enumerate(t[1:]):
                worktree = worktree or ch == "a"
                every = every or ch in "iop"
                if ch in "mFCctSu":
                    if k == len(t) - 2 and ch in "mFCct":
                        i += 1
                        if ch != "m" and i < len(args) and "$" in args[i].raw:
                            every = True
                    break
        i += 1
    return worktree, every


def check_commit_step(step, pending, index_only=False):
    """Step 4 of #2023: the owner gate for one plain commit. Staged is the index at the step's folder, the worktree
    for `-a`, every changed file for a path or `$` word, and `pending`, the paths earlier adds stage. Only a file
    that comes from the index alone may be exempt through matches_main."""
    if not os.path.isdir(step.folder):
        raise _NotPlain("a folder that does not exist yet")
    rest = [w.text for w in step.args]
    git = ["git", "-C", step.folder]
    worktree, every = _commit_reads(step.args)
    staged = set(_names(gate_run(["git", "diff", "--cached", "--name-only", "-z"], step.folder)))
    extra = set(pending)
    if worktree:
        extra |= set(_names(gate_run(["git", "diff", "--name-only", "-z"], step.folder)))
    if every:
        extra |= _all_changed(step.folder)[1]
    root = find_project_root(step.folder)
    adopted = is_adopted_project(root) and not sync_enabled(RAW_COMMAND)

    def exempt(f):
        return adopted and is_template_managed_rel(f) and f not in extra and matches_main(git, f, rest)

    staged |= extra
    if adopted:
        managed = sorted(f for f in staged if is_template_managed_rel(f) and not exempt(f))
        if managed:
            deny_template_managed(managed[0])
    staged = {f for f in staged if not exempt(f)}
    staged = {f for f in staged if not (f not in extra and merge_head_copy(git, f, rest))}
    files = {f for f in staged if is_protected(f)} | ship_protected(staged)
    if files and not OWNER_TRAILER.search(RAW_COMMAND + "\n" + commit_message_file(rest, ["-C", step.folder])):
        if index_only and not extra:
            files -= proposed_drafts(git, files, None, ["HEAD", "refs/remotes/origin/main"])
        if files:
            deny_role_files(files, "This commit")


MERGE_INTENT_PREFIX = "docs/intent/"


def merge_head_copy(git, rel, rest):
    """True when a staged `docs/intent/` file, during a merge in progress (MERGE_HEAD), is byte-identical to its
    MERGE_HEAD copy: a merge of origin/main brings those files in untouched (#2667). Any file the branch changed
    differs and stays refused. Not for `commit -a`, where the staged copy is not what lands."""
    if not rel.startswith(MERGE_INTENT_PREFIX):
        return False
    if "--all" in rest or any(a.startswith("-") and not a.startswith("--") and "a" in a for a in rest):
        return False
    if gate_run([*git, "rev-parse", "-q", "--verify", "MERGE_HEAD"], None) is None:
        return False
    staged = (gate_run([*git, "rev-parse", f":{rel}"], None) or "").strip()
    theirs = (gate_run([*git, "rev-parse", f"MERGE_HEAD:{rel}"], None) or "").strip()
    return bool(staged) and staged == theirs


# The only commit flags a standalone index-only commit may carry; each value flag takes the next word.
INDEX_COMMIT_FLAGS = {"-m": True, "--message": True, "-F": True, "--file": True,
                      "-s": False, "--signoff": False, "-q": False, "--quiet": False}


def standalone_index_commit(masked):
    """True only for `git commit` with message flags and nothing else in the command: no other command, no git
    option before `commit`, no variable, redirect or substitution. What lands is then the index the guard reads (#2658)."""
    if re.search(r"[<>`$()]", re.sub(r"'[^']*'|\"(?:[^\"\\]|\\.)*\"", "", masked)):
        return False
    segs, ops = _plain_segments(masked)
    if len(segs) != 1 or ops:
        return False
    words = segs[0]
    if len(words) < 2 or words[0].raw != "git" or words[1].raw != "commit":
        return False
    i = 2
    while i < len(words):
        w = words[i]
        if w.dollar or w.text not in INDEX_COMMIT_FLAGS or w.quoted:
            return False
        if INDEX_COMMIT_FLAGS[w.text]:
            if i + 1 >= len(words) or words[i + 1].dollar:
                return False
            i += 1
        i += 1
    return True


def check_commit_gate(command):
    """The only commit gate (#2023). A command that may commit and is not plain is refused; a plain one gets the
    staged path check. Any error refuses a command that may commit."""
    try:
        masked = mask_inert_text(report_command_text(command).rstrip())
    except Exception:
        masked = command
    if not commit_trigger(masked):
        return
    try:
        steps, piped = plain_commit_steps(masked)
        index_only = standalone_index_commit(masked)
        last = max((n for n, step in enumerate(steps) if step.verb == "commit"), default=-1)
        pending = set()
        if piped and last >= 0:
            for step in steps:
                if step.verb == "add":
                    pending |= pending_add_paths(step)
        for step in steps[:last + 1]:
            if step.verb == "commit":
                check_commit_step(step, pending, index_only)
            elif not piped:
                pending |= pending_add_paths(step)
    except SystemExit:
        raise
    except _NotPlain as reason:
        deny(COMMIT_REFUSE.format(reason))
    except Exception:
        deny(COMMIT_REFUSE.format("the check raised an error"))


def check_command(command):
    command = report_command_text(command)
    global CODE_COMMAND
    CODE_COMMAND = command
    check_exact_only_scripts(command, GATE_CWD)
    check_polling_loop(command)
    texts = [command, *substitutions(command)]
    # #3417: a line found only inside a quoted heredoc that an interpreter reads is data to the type check gate.
    shell_text = report_command_text(command, INTERPRETER_STDIN)
    shell_segments = None
    if shell_text != command:
        shell_segments = {seg for text in (shell_text, *substitutions(shell_text)) for seg in segments(text)}
    for text in texts:
        cur_cwd = GATE_CWD
        for seg in segments(text):
            check_segment(seg, cwd=cur_cwd, data=shell_segments is not None and seg not in shell_segments)
            prog, args = program_and_args(words(seg))
            if prog in ("cd", "pushd") and args:
                dest = next((a for a in args if not a.startswith("-")), None)
                if dest:
                    cur_cwd = os.path.normpath(os.path.join(cur_cwd or os.getcwd(), os.path.expanduser(dest)))
    # After the rules above, so an existing deny keeps its reason. This only closes paths they cannot see.
    for text in texts:
        check_hidden_script_paths(text, GATE_CWD)
    check_blocked_script_mentions(RAW_COMMAND)
    try:
        check_built_blocked_names(command)
        check_secrets_dir_by_variable(command)
    except SystemExit:
        raise
    except Exception:
        deny("A built script name or a credential path could not be checked, so the command is denied.")
    if INDIRECT:
        deny(INDIRECT[0])
    if BLOCKED_SCRIPTS:
        try:
            check_blocked_script_runs(command)
        except SystemExit:
            raise
        except Exception:
            deny(RUN_GUARD_DENY)


# The muggle is blind to the code (#2878). It walks the product as a person who never saw the repo, so unlike the
# rest of this guard its rules fail closed: a tool, program or path they do not name is refused. A session is a
# muggle when the first `Worker role:` line of its brief (the stamp worker-startup.sh writes, below Orca's own
# preamble) says muggle, or when the hook entry in its scratch folder sets MUGGLE_SCRATCH. A hook is weaker than a
# separate OS user: it cannot see what an allowed driver does on the device or in the page.
WORKER_STAMP_LINE = re.compile(r"(?m)^Worker role: ([a-z0-9-]+)\r?$")
MUGGLE_PATH_KEYS = {"Read": "file_path", "Glob": "path", "Grep": "path", "Write": "file_path", "Edit": "file_path",
                    "MultiEdit": "file_path", "NotebookEdit": "notebook_path"}
MUGGLE_PLAIN_TOOLS = {"TodoWrite", "TaskCreate", "TaskGet", "TaskList", "TaskUpdate", "ToolSearch"}
MUGGLE_SKILLS = {"orca-emulator", "orca-emulator-android", "agent-browser", "unslop"}
MUGGLE_CODE_FETCHERS = ("gh", "git", "curl", "ssh")
MUGGLE_FILE_COMMANDS = {"ls", "mkdir", "pwd", "sleep", "date"}
MUGGLE_ORCA = {
    "emulator": {"list", "devices", "attach", "tap", "gesture", "type", "key", "wait", "button", "rotate", "ax",
                 "kill", "shutdown", "screenshot"},
    "skills": {"get"},
    "orchestration": {"check", "ask", "send", "task-update"},
}
MUGGLE_BROWSER = {
    "open", "goto", "navigate", "back", "forward", "reload", "click", "dblclick", "type", "fill", "press", "keyboard",
    "hover", "focus", "check", "uncheck", "select", "scroll", "scrollintoview", "wait", "screenshot", "snapshot",
    "tap", "get", "is", "find", "set", "tab", "close",
}
MUGGLE_SEPARATORS = {"&&", "||", ";", "|"}
MUGGLE_WHY = ("You are the muggle: you judge only what the screen shows, so you never see the code. "
              "Work only inside your scratch folder `{scratch}`. ")


def muggle_scratch():
    """The muggle's scratch folder, or nothing when this session is not a muggle."""
    named = os.environ.get("MUGGLE_SCRATCH", "")
    brief = first_brief(HOOK_INPUT.get("transcript_path") if isinstance(HOOK_INPUT, dict) else "")
    stamp = WORKER_STAMP_LINE.search(brief or "")
    if not named and not (stamp and stamp.group(1) == "muggle"):
        return ""
    return os.path.realpath(named or os.environ.get("CLAUDE_PROJECT_DIR") or GATE_CWD)


def muggle_inside(path, scratch, cwd):
    """True when the path, after links and `..`, is the scratch folder or below it."""
    if not isinstance(path, str) or not path or path.startswith("~"):
        return False
    full = os.path.realpath(os.path.join(cwd, path))
    return full == scratch or full.startswith(scratch + os.sep)


def muggle_deny(scratch, what):
    deny(MUGGLE_WHY.format(scratch=scratch) + what)


def muggle_segments(command):
    """The command as lists of words, one per program run. Anything the shell could read another way is None."""
    if not command.strip() or re.search(r"[$`\n\r\\]", command):
        return None
    lex = shlex.shlex(command, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    try:
        words = list(lex)
    except ValueError:
        return None
    segments = [[]]
    for word in words:
        if word in MUGGLE_SEPARATORS:
            segments.append([])
        elif not word.strip("();<>|&"):
            return None
        else:
            segments[-1].append(word)
    return segments if all(segments) else None


def muggle_driver_allowed(words):
    """True when an orca, agent-browser or screen capture command is one of the shapes the walk needs."""
    name, args = words[0], words[1:]
    if name == "orca":
        if not args or args[0] not in MUGGLE_ORCA:
            return False
        if len(args) < 2 or args[1] not in MUGGLE_ORCA[args[0]]:
            return False
        return args[0] != "skills" or (len(args) > 2 and args[2] in MUGGLE_SKILLS)
    if name == "agent-browser":
        if len(args) > 2 and args[0] == "--session":
            args = args[2:]
        if args[:2] == ["skills", "get"]:
            return True
        return bool(args) and args[0] in MUGGLE_BROWSER
    if name == "xcrun":
        if len(args) != 5 or args[0] != "simctl":
            return False
        if args[1] == "ui":  # light and dark only (#2953): no other display setting, flag or extra word
            return bool(re.fullmatch(r"\w[\w-]*", args[2])) and args[3] == "appearance" and args[4] in ("dark", "light")
        return args[1] == "io" and args[3] == "screenshot"
    if name == "adb":
        if args[:1] == ["-s"]:
            args = args[2:]
        device_file = r"/sdcard/[\w.-]+"
        if args[:3] == ["shell", "screencap", "-p"]:
            return len(args) == 4 and bool(re.fullmatch(device_file, args[3]))
        return len(args) == 3 and args[0] == "pull" and bool(re.fullmatch(device_file, args[1]))
    return False


def check_muggle_command(command, scratch, cwd):
    if not muggle_inside(".", scratch, cwd):
        muggle_deny(scratch, "This command runs outside the scratch folder.")
    segments = muggle_segments(command)
    if segments is None:
        muggle_deny(scratch, "Run plain commands only (chaining allowed commands with `&&` is fine): no `$`, "
                    "backticks, backslashes, redirects, background `&`, brackets or line breaks. Put a long "
                    "message in a file with the Write tool and send it with `--body-file`.")
    for words in segments:
        name = words[0]
        if os.path.basename(name) in MUGGLE_CODE_FETCHERS:
            muggle_deny(scratch, f"A muggle never runs `{os.path.basename(name)}` (nor any of `gh`, `git`, `curl`, "
                        "`ssh`): they fetch code. Hand findings to `qa-sdet`, who confirms and files them.")
        is_file_command = name in MUGGLE_FILE_COMMANDS
        if not is_file_command and not muggle_driver_allowed(words):
            muggle_deny(scratch, f"`{' '.join(words[:3])}` is not on the muggle's list. Use `orca emulator` (not `exec`), "
                        "`agent-browser`, `xcrun simctl io <device> screenshot <file>`, "
                        "`xcrun simctl ui <device> appearance dark|light`, "
                        "`adb shell screencap -p /sdcard/<file>`, `adb pull /sdcard/<file> <file>`, "
                        "`orca orchestration check|ask|send|task-update`, and `ls`, `mkdir`, `pwd`, `sleep`, `date`.")
        device_file = {"pull": words[-2], "screencap": words[-1]}.get(words[-3]) if name == "adb" else None
        # Every word of an Orca screenshot may be its output file, so each is held to the folder, a flag glued to a path too.
        is_shot = words[:3] == ["orca", "emulator", "screenshot"]
        for word in words[1:]:
            if is_shot and word.startswith("-") and "/" in word.split("=")[0]:
                muggle_deny(scratch, f"Give the screenshot file as its own word, not inside `{word}`.")
            if re.search(r"(?i)\b(file|view-source):", word):
                muggle_deny(scratch, "A `file:` or `view-source:` address shows files, not the product.")
            if "{" in word:
                try:
                    json.loads(word)
                except ValueError:
                    muggle_deny(scratch, "Braces are allowed only in a quoted JSON value.")
                continue
            for part in word.split("="):
                looks_like_path = part.startswith(("/", "~", ".")) or "/.." in part
                if part is device_file or part.startswith("-") or not (is_file_command or is_shot or looks_like_path):
                    continue
                if not muggle_inside(part, scratch, cwd):
                    muggle_deny(scratch, f"`{part}` is outside the scratch folder.")


def check_muggle(tool, tool_input, scratch):
    """Refuse everything a muggle session does outside its scratch folder. Returns only when the call is allowed."""
    cwd = os.path.realpath(GATE_CWD)
    if git_root_of(os.path.join(scratch, "x")):
        muggle_deny(scratch, "That folder is inside a git repo, so nothing runs here. Ask the coordinator to start "
                    "you again in an empty folder outside any repo.")
    if tool in MUGGLE_PLAIN_TOOLS:
        return
    if tool == "Skill":
        if tool_input.get("skill") in MUGGLE_SKILLS:
            return
        muggle_deny(scratch, "A muggle loads only these skills: " + ", ".join(sorted(MUGGLE_SKILLS)) + ".")
    if tool == "Bash":
        raw = tool_input.get("command")
        check_muggle_command(raw if isinstance(raw, str) else "", scratch, cwd)
        return
    key = MUGGLE_PATH_KEYS.get(tool)
    if not key:
        muggle_deny(scratch, f"The {tool} tool can reach outside it, so a muggle does not use it.")
    path = tool_input.get(key)
    if tool in ("Glob", "Grep"):
        path = path or "."
        for extra in (tool_input.get("pattern") if tool == "Glob" else None, tool_input.get("glob")):
            if isinstance(extra, str) and (extra.startswith(("/", "~")) or ".." in extra):
                muggle_deny(scratch, f"The pattern `{extra}` points outside the scratch folder.")
    if tool == "Read" and isinstance(path, str) and path:
        role_file = os.path.realpath(os.path.expanduser("~/.claude/agents/muggle.md"))
        if os.path.realpath(os.path.join(cwd, path)) == role_file:
            return
    if not muggle_inside(path, scratch, cwd):
        muggle_deny(scratch, f"{tool} on `{path}` is outside the scratch folder. Ask `qa-sdet` for anything you "
                    "need that is not on the screen.")
    if tool in EDIT_TOOLS and muggle_inside(path, os.path.join(scratch, ".claude"), cwd):
        muggle_deny(scratch, "The `.claude` folder there holds your own rules and stays as it is.")


def main():
    try:
        data = json.load(sys.stdin)
    except Exception:
        return
    if not isinstance(data, dict):
        return
    tool = data.get("tool_name")
    tool_input = data.get("tool_input")
    if not isinstance(tool_input, dict):
        tool_input = {}
    global GATE_CWD, RAW_COMMAND, HOOK_INPUT, EDIT_ASK
    HOOK_INPUT = data
    session_role.cached = None
    raw_cwd = data.get("cwd")
    GATE_CWD = raw_cwd if isinstance(raw_cwd, str) and raw_cwd else os.getcwd()
    scratch = muggle_scratch()
    if scratch:
        check_muggle(tool, tool_input, scratch)
        if tool not in EDIT_TOOLS and tool not in ("Read", "Bash"):
            return
    load_guard_config(GATE_CWD)
    if tool in EDIT_TOOLS:
        path = tool_input.get("file_path") or tool_input.get("notebook_path") or ""
        check_edit(tool, path if isinstance(path, str) else "", tool_input=tool_input)
        return
    if tool == "Read":
        path = tool_input.get("file_path") or ""
        check_approval_secret_read(path if isinstance(path, str) else "")
        return
    if tool != "Bash":
        return
    raw_cmd = tool_input.get("command")
    command = raw_cmd if isinstance(raw_cmd, str) else ""
    RAW_COMMAND = command
    EDIT_ASK = credential_edit_ask(command, GATE_CWD)
    if not EDIT_ASK and any(p.search(command) for p in SECRETS_EDIT_ASK):
        deny("This command holds a credential edit from `secrets_edit_ask` in guard-config.json inside a larger "
             "command. Run the edit alone, exactly as the pattern lists it: then it asks for permission.")
    check_background_wait(command)
    try:
        check_command(command)
    except SystemExit:
        raise
    except Exception:
        pass  # the commit gate below still runs
    check_commit_gate(command)
    if EDIT_ASK:
        ask(EDIT_ASK)


if __name__ == "__main__":
    main()
