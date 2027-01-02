#!/usr/bin/env python3
"""Resolved poteto-mode worker.md, SKILL.md, ORCA-ADAPTER, and role-file paths for a worker brief, plus the PR body rule."""
import argparse
import os
import re
import sys

# Claude's rule-checks.py hook runs both checks on `gh pr create`; other agents have no such hook (#3016).
PR_BODY_RULE = """Before `gh pr create`, or `gh pr edit` with a new body, run both checks on the body file and fix it until each exits 0. No hook does this for you outside Claude:
- `bash ~/dotfiles/script/check-pr-body.sh --branch "$(git branch --show-current)" <body file>` (runs `pr-body-gate.py`)
- `bash bin/check-pr-body.sh <body file>` from the repo root, when the repo has that file
"""

# Hard guardrail for qa-sdet verifiers (#3672): stop 20-80 min redundant full-suite reruns on green heads.
QA_VERIFIER_CHECKS_GUARDRAIL = (
    'Verifier hard guardrail: when `Checks: PASS` already exists at the exact PR head SHA, '
    'NEVER rerun `checks-local.sh`, full lint, or full `tsc`. '
    'Run only targeted tests for the changed behavior plus real behavior or UI proof.\n'
)

MUGGLE_ROLES = frozenset({'muggle'})
READ_ONLY_ROLES = frozenset({'qa-sdet', 'ux-uat', 'muggle', 'release-manager'})
QA_VERIFIER_ROLES = frozenset({'qa-sdet'})
WORKER_LINE_RE = re.compile(r'^Read (?:.+/)?poteto-mode/worker\.md before anything else\.$')
SKILL_BULLET_RE = re.compile(r'^-\s+.*poteto-mode/SKILL\.md\s*$')
ADAPTER_BULLET_RE = re.compile(r'^-\s+.*ORCA-ADAPTER\.md\s*$')


class MissingKickoffFileError(FileNotFoundError):
    """Raised when a required pstack kickoff file cannot be resolved."""


def _existing(paths):
    for path in paths:
        full = os.path.expanduser(path)
        if os.path.isfile(full):
            return os.path.abspath(full)
    return ''


def _resolve_dotfiles(home, dotfiles):
    if dotfiles:
        return os.path.expanduser(dotfiles)
    env_dotfiles = os.environ.get('DOTFILES')
    if env_dotfiles:
        return os.path.expanduser(env_dotfiles)
    default_dotfiles = os.path.join(home, 'dotfiles')
    if os.path.isdir(default_dotfiles):
        return default_dotfiles
    script_repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    if os.path.isdir(os.path.join(script_repo, 'templates', 'agent-team')):
        return script_repo
    return default_dotfiles


def _resolve_skill_file(rel, home, dotfiles, repo=None):
    """Resolve a skill file, preferring repo-relative .agents/skills/... when present in the target repo."""
    if repo:
        repo_root = os.path.expanduser(repo)
        repo_rel = os.path.join('.agents', 'skills', rel)
        if os.path.isfile(os.path.join(repo_root, repo_rel)):
            return repo_rel
    team = os.path.join(dotfiles, 'templates', 'agent-team')
    return _existing([
        os.path.join(home, '.agents', 'skills', rel),
        os.path.join(team, '.agents', 'skills', rel),
        os.path.join(dotfiles, '.agents', 'skills', rel),
    ])


def _is_muggle(role):
    return (role or '').strip().lower() in MUGGLE_ROLES


def _is_read_only_role(role):
    return (role or '').strip().lower() in READ_ONLY_ROLES


def _is_qa_verifier_role(role):
    return (role or '').strip().lower() in QA_VERIFIER_ROLES


def _maybe_append_role_rules(text, role):
    if _is_qa_verifier_role(role):
        if QA_VERIFIER_CHECKS_GUARDRAIL in text:
            return text
        return text.rstrip('\n') + '\n\n' + QA_VERIFIER_CHECKS_GUARDRAIL
    if _is_read_only_role(role) or PR_BODY_RULE in text:
        return text
    return text.rstrip('\n') + '\n\n' + PR_BODY_RULE


def kickoff_paths(role, home=None, dotfiles=None, repo=None):
    """Return (worker_md, poteto_skill, adapter, role_file), preferring repo-relative skill paths."""
    home = os.path.expanduser(home) if home else os.path.expanduser('~')
    resolved_dotfiles = _resolve_dotfiles(home, dotfiles)
    team = os.path.join(resolved_dotfiles, 'templates', 'agent-team')
    worker = _resolve_skill_file(os.path.join('poteto-mode', 'worker.md'), home, resolved_dotfiles, repo=repo)
    poteto = _resolve_skill_file(os.path.join('poteto-mode', 'SKILL.md'), home, resolved_dotfiles, repo=repo)
    adapter = _resolve_skill_file(os.path.join('orca-adapter', 'ORCA-ADAPTER.md'), home, resolved_dotfiles, repo=repo)
    role_file = ''
    if role:
        role_candidates = [
            os.path.join(home, '.claude', 'agents', '%s.md' % role),
            os.path.join(team, '.claude', 'agents', '%s.md' % role),
            os.path.join(resolved_dotfiles, '.claude', 'agents', '%s.md' % role),
        ]
        if repo:
            repo_role = os.path.join('.claude', 'agents', '%s.md' % role)
            if os.path.isfile(os.path.join(os.path.expanduser(repo), repo_role)):
                role_file = repo_role
        if not role_file:
            role_file = _existing(role_candidates)
    return worker, poteto, adapter, role_file


def paths(role, home=None, dotfiles=None, repo=None):
    """Return (poteto_skill, adapter, role_file) for callers expecting the 3-tuple."""
    _worker, poteto, adapter, role_file = kickoff_paths(role, home=home, dotfiles=dotfiles, repo=repo)
    return poteto, adapter, role_file


def _require_kickoff_files(worker, poteto, adapter, home, dotfiles, repo):
    missing = []
    if not worker:
        missing.append('poteto-mode/worker.md')
    if not poteto:
        missing.append('poteto-mode/SKILL.md')
    if not adapter:
        missing.append('orca-adapter/ORCA-ADAPTER.md')
    if missing:
        searched = []
        if repo:
            searched.append(os.path.join(os.path.expanduser(repo), '.agents', 'skills'))
        searched.append(os.path.join(home, '.agents', 'skills'))
        searched.append(os.path.join(dotfiles, 'templates', 'agent-team', '.agents', 'skills'))
        raise MissingKickoffFileError(
            'worker-preamble: missing required pstack kickoff file(s): %s (searched: %s)'
            % (', '.join(missing), ', '.join(searched))
        )


def _worker_line(worker_path):
    return 'Read %s before anything else.' % worker_path


def _has_worker_kickoff_line(text):
    first_line = text.splitlines()[0] if text else ''
    return bool(WORKER_LINE_RE.match(first_line))


def _has_skill_header(text):
    head = text.split('\n\n', 1)[0].splitlines()
    return (
        any(SKILL_BULLET_RE.match(ln) for ln in head)
        and any(ADAPTER_BULLET_RE.match(ln) for ln in head)
    )


def block(role, home=None, dotfiles=None, repo=None):
    resolved_home = os.path.expanduser(home) if home else os.path.expanduser('~')
    resolved_dotfiles = _resolve_dotfiles(resolved_home, dotfiles)
    worker, poteto, adapter, role_file = kickoff_paths(role, home=resolved_home, dotfiles=resolved_dotfiles, repo=repo)
    if _is_muggle(role):
        lines = ['Read these files before any work:']
        if role_file:
            lines.append('- %s' % role_file)
        return '\n'.join(lines) + '\n'
    _require_kickoff_files(worker, poteto, adapter, resolved_home, resolved_dotfiles, repo)
    lines = [
        _worker_line(worker),
        '',
        'Read these files before any work:',
        '- %s' % poteto,
        '- %s' % adapter,
    ]
    if role_file:
        lines.append('- %s' % role_file)
    header = '\n'.join(lines) + '\n'
    if _is_qa_verifier_role(role):
        return header + '\n' + QA_VERIFIER_CHECKS_GUARDRAIL
    if _is_read_only_role(role):
        return header
    return header + '\n' + PR_BODY_RULE


def prepend(text, role, home=None, dotfiles=None, repo=None):
    if _is_muggle(role):
        return text
    resolved_home = os.path.expanduser(home) if home else os.path.expanduser('~')
    resolved_dotfiles = _resolve_dotfiles(resolved_home, dotfiles)
    worker, poteto, adapter, _role_file = kickoff_paths(
        role, home=resolved_home, dotfiles=resolved_dotfiles, repo=repo
    )
    _require_kickoff_files(worker, poteto, adapter, resolved_home, resolved_dotfiles, repo)
    if _has_worker_kickoff_line(text):
        return _maybe_append_role_rules(text, role)
    if _has_skill_header(text):
        result = _worker_line(worker) + '\n\n' + text
        return _maybe_append_role_rules(result, role)
    return block(role, home=home, dotfiles=dotfiles, repo=repo) + '\n' + text


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument('--role', default='')
    parser.add_argument('--home', default='')
    parser.add_argument('--dotfiles', default='')
    parser.add_argument('--repo', default='')
    args = parser.parse_args(argv)
    try:
        out = block(args.role, args.home or None, args.dotfiles or None, args.repo or None)
    except MissingKickoffFileError as exc:
        sys.stderr.write(str(exc) + '\n')
        return 1
    sys.stdout.write(out)
    return 0


if __name__ == '__main__':
    sys.exit(main())
