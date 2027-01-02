#!/usr/bin/env python3
"""PR body gate shared by fleet-watch and ship.sh.

A builder may finish only when Acceptance has no unchecked box, ## Verification
(or legacy ## Self-check) names a command and its output, and the body has a valid
"Builder: agent=<provider> model=<model>" line (#1201, #3213).

Two opt-in rules (#1840), off unless the caller passes the input:
--diff <file>: when the diff changes an existing function or field, the body has a Readers: section
naming each changed name, every item with a test or a reason.
--asked no: the worker sent no ask, so the body has a Decisions: section (Decisions: none is fine).

One per-repo rule (#2065), on with --diff: a "# perf-paths: <prefix> ..." line in .agents/head-checks.conf of the
target checkout, and a diff touching one of those prefixes, need a "Perf: <text>" line in the body.
The target is --repo-dir <dir> (default the current directory; an empty value turns the rule off) or --conf <file>.
"""
import re
import subprocess
import sys

_ACCEPT_HEAD = re.compile(r'^(?:## Acceptance(?: criteria)?\b|\*\*Acceptance(?: criteria)?:\*\*)', re.I)
_ANY_HEAD = re.compile(r'^(?:## |\*\*[^*]+:\*\*)')
_VERIFY_HEAD = re.compile(r'^## Verification\b', re.I)
_SELF_HEAD = re.compile(r'^## Self-check\b', re.I)
_UNCHECKED = re.compile(r'^[ \t]*- \[ \]')
_COMMAND = re.compile(
    r'(?:^\$\s+\S)|(?:^Command\b[^:\n]*:)|(?:(?<![\w./-])(?:bash|sh|python3?|pytest|bun|bunx|npm|npx|uv|node|gh|git|(?:\./)?gradlew|xcodebuild|swift|cargo|go)(?![\w./-]))',
    re.I,
)
_ACCEPT_ISSUE = re.compile(
    r'(?:^|\b)#([0-9]+)\s+acceptance\b|^##\s+Acceptance(?: criteria)?\s*\(\s*#([0-9]+)\s*\)',
    re.I | re.M,
)
_BUILDER_LINE = re.compile(r'^Builder: agent=([A-Za-z0-9._-]+) model=([A-Za-z0-9._:-]+)\s*$')
# template-sync-pr.sh opens bump PRs as a script, not a model. Only this exact pair is allowed (#1291).
_SCRIPT_BUILDER = ('script', 'template-sync-pr.sh')
_PROVIDERS = ('claude', 'antigravity', 'agy', 'grok', 'cursor', 'codex')
# Model prefixes of the families in usage-gate.py family(). A role name or a host fails here.
_MODEL_PREFIXES = ('claude-', 'sonnet', 'opus', 'haiku', 'fable', 'gpt-', 'composer', 'grok', 'gemini-')
# Definitions a diff can change. A hunk header (@@ ... @@ <context>) names the function the hunk edits.
_DEF_PATTERNS = (
    re.compile(r'^\s*(?:async\s+)?def\s+([A-Za-z_]\w*)\s*\('),
    re.compile(r'^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+([A-Za-z_$][\w$]*)'),
    re.compile(r'^\s*(?:export\s+)?(?:const|let)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s*)?(?:\(|function\b)'),
    re.compile(r'^\s*([A-Za-z_][\w-]*)\s*\(\)\s*\{'),
)
_FIELD_PATTERNS = {
    ('.ts', '.tsx'): re.compile(r'^\s*(?:readonly\s+)?([A-Za-z_$][\w$]*)\??\s*:\s*(?![^=(]*,\s*$)[^=(]+;?\s*$'),
    ('.prisma',): re.compile(r'^\s+([a-z_]\w*)\s+[A-Z]\w*(?:\[\])?\??(?:\s|$)'),
}
_TEST_PATH = re.compile(r'(?:^|/)(?:tests?/|__tests__/|test_[^/]*$|[^/]*[._-](?:test|spec)\.[A-Za-z0-9]+$|[^/]*(?:Tests\.swift|Test\.kt)$)')
_TEST_REF = re.compile(r'[\w./-]*(?:test|spec)[\w./-]*\.[A-Za-z0-9]+|\btest\b', re.I)
_REASON_REF = re.compile(r'\b(?:reason|because)\b', re.I)
_PERF_CONF = re.compile(r'^#[ \t]*perf-paths:(.*)$', re.M)
_PERF_LINE = re.compile(r'^Perf:[ \t]*\S', re.M)
_DIFF_PATHS = re.compile(r'^diff --git a/(.+?) b/(.+)$', re.M)
_ISSUE_LINK_FMT = (
    r'\b(?:Closes|Closed|Close|Fixes|Fixed|Fix|Resolves|Resolved|Resolve|Refs)\s+(?:[A-Za-z0-9_./-]+)?#%s\b'
)
_FENCE_RE = re.compile(r'^\s*```')
_CHECKED_BOX = re.compile(r'^[ \t]*[-*]\s+\[[xX]\]\s+(.+)')
_SELF_ITEM = re.compile(r'^[ \t]?(?:[-*]|\d+[.)])\s+(?:\[[ xX]\]\s+)?(.+)')
_TOKEN_STRIP = '.,:;!?()[]{}"\'`*_'
_HOST_LOCAL_PREFIX = r'(?:/Users/|~/|/tmp/|\$HOME/|/home/)'
_HOST_LOCAL_IMG = re.compile(
    r'(?:^|[\s(\["\'`:=])(' + _HOST_LOCAL_PREFIX + r'[^\s)\]`"\'<>]+?\.(?:png|jpe?g|webp|gif|heic))\b',
    re.I,
)
_HOST_LOCAL_MD_IMG = re.compile(r'!\[[^\]]*\]\((' + _HOST_LOCAL_PREFIX + r'[^)\s]+)\)')
_HOST_LOCAL_SCREENSHOT_DIR = re.compile(
    r'(?:^|[\s(\["\'`:=])(' + _HOST_LOCAL_PREFIX + r'[^\s)\]`"\'<>]*screenshot[^\s)\]`"\'<>]*)',
    re.I,
)
_UI_SWIFT_KT = re.compile(r'(?:Screen|Component|View)|(?:^|[^A-Za-z])(?:(?:screen|component|view|ui)s?(?:[^a-z]|$)|UI(?:[^A-Za-z]|$))')
_REAL_UI_CHECK = re.compile(
    r'(?:playwright|e2e/|\.spec\.tsx?|agent-browser|orca\s+(?:snapshot|browser|click|viewport|emulator)|'
    r'live-check-server|390x844|1280x800|820x1180|\bviewport\b|xcuitest|ui-regression|simctl|'
    r'\bsimulator\b|\bemulator\b|connectedandroidtest|espresso|compose\s+ui|rendered\s+ui|live\s+ui|'
    r'interactive\s+check|\btapped\b|\bclicked\b|browser\s+check|\bscreenshot\b|!\[[^\]]*\]\(|\bQ1\b)',
    re.I,
)
_TOKEN_BASENAMES = {'theme.swift', 'globals.css', 'theme.kt', 'color.kt', 'tokens.css', 'theme.css'}
_OPS_STATUS_DECL = re.compile(r'\b(?:enum|struct|class|type|interface|const|object)\s+OpsStatus\b')
_QR_PATH_RE = re.compile(
    r'(?:^|[/_.-])qr(?:[/_.-]|code|view|modal|sheet|card|dialog|scanner|gen|image|svg|banner|poster|display|stand|link|badge|$)',
    re.I,
)
_QR_CAMEL_RE = re.compile(r'(?:QR[A-Z]|[a-z]Qr[A-Z]|[a-z]QR(?:\b|[A-Z]))')
_QR_CODE_LINE = re.compile(r'(?:react-qr-code|qrcode\.react|CIQRCodeGenerator|BarcodeFormat\.QR_CODE|<QRCode\b)')
_NA_REASON = re.compile(r'\bn/a:\s*[^\s]*[A-Za-z0-9]', re.I)
_INLINE_CMD = re.compile(r'`([^`]+)`')
_PR_BODY_LINE_WARN = 60


def _section(body, start_re):
    lines = (body or '').splitlines()
    start = None
    for index, line in enumerate(lines):
        if start_re.match(line.strip()):
            start = index + 1
            break
    if start is None:
        return None
    chunk = []
    for line in lines[start:]:
        stripped = line.strip()
        if _ANY_HEAD.match(stripped) and not start_re.match(stripped):
            break
        chunk.append(line)
    return '\n'.join(chunk)


def unchecked_acceptance(body):
    section = _section(body, _ACCEPT_HEAD)
    if section is None:
        return False
    return any(_UNCHECKED.match(line) for line in section.splitlines())


def _verification_sections(body):
    """Text of ## Verification and legacy ## Self-check sections present in body."""
    sections = []
    for pat in (_VERIFY_HEAD, _SELF_HEAD):
        sec = _section(body, pat)
        if sec is not None:
            sections.append(sec)
    return sections


def _line_has_command_and_output(text):
    """True when a single verification line contains both a command and observed output."""
    if not _COMMAND.search(text):
        return False
    for m in _INLINE_CMD.finditer(text):
        inner = m.group(1)
        if _COMMAND.search(inner) or (' ' in inner or '/' in inner):
            tail = text[m.end():].strip()
            if re.search(r'(?:->|=>|:|\||\(|\b(?:ok|pass|passed|failed|exit\s+\d+|0\s+failed)\b)', tail, re.I):
                cleaned = re.sub(r'^[\s:=>|-]+', '', tail).strip()
                if re.search(r'[A-Za-z0-9]', cleaned):
                    return True
            break
    m_cmd = _COMMAND.search(text)
    if m_cmd:
        tail = text[m_cmd.end():].strip()
        if re.search(r'(?:->|=>)\s*\S', tail):
            return True
    return False


_VERIFY_META_LINE = re.compile(
    r'^(?:Builder:|Docs:|Perf:|Mobile parity:|Decisions:|(?:Closes|Closed|Close|Fixes|Fixed|Fix|Resolves|Resolved|Resolve|Refs)\s+(?:[A-Za-z0-9_./-]+)?#[0-9]+\b)',
    re.I,
)


def _section_has_command_and_output(section):
    commands = []
    other = []
    for line in section.splitlines():
        text = line.strip()
        if not text or text.startswith('#') or _FENCE_RE.match(text) or _VERIFY_META_LINE.match(text):
            continue
        if _line_has_command_and_output(text):
            return True
        if _COMMAND.search(text):
            commands.append(text)
        else:
            other.append(text)
    return bool(commands and other)


def self_check_has_command_and_output(body):
    sections = _verification_sections(body)
    if not sections:
        return False
    return any(_section_has_command_and_output(sec) for sec in sections)


def has_valid_builder_line(body):
    """True when the last Builder: line names a known provider and a model of a known family."""
    found = None
    for line in (body or '').splitlines():
        match = _BUILDER_LINE.match(line.strip())
        if match:
            found = match.groups()
    if not found:
        return False
    if found == _SCRIPT_BUILDER:
        return True
    return found[0].lower() in _PROVIDERS and found[1].lower().startswith(_MODEL_PREFIXES)


def has_issue_link(body, issue_number):
    if not issue_number:
        return True
    return bool(re.search(_ISSUE_LINK_FMT % int(issue_number), body or '', re.I))


_BRANCH_ISSUE = re.compile(r'^[^/]+/issue-([0-9]+)$')
_CLOSES_LINE = re.compile(r'\b(?:Closes|Closed|Close)\s+(?:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#([0-9]+)\b', re.I)


def branch_closes_reason(body, branch):
    """#2106: a <user>/issue-<N> branch must close #N. None for any other branch or a body that does."""
    match = _BRANCH_ISSUE.match((branch or '').strip())
    if not match:
        return None
    want = int(match.group(1))
    closed = [int(n) for n in _CLOSES_LINE.findall(body or '')]
    if want in closed:
        return None
    if closed:
        head = 'branch %s is for issue #%d but the body closes #%s' % (branch, want, ', #'.join(str(n) for n in dict.fromkeys(closed)))
    else:
        head = 'branch %s is for issue #%d: the body needs Closes #%d' % (branch, want, want)
    return ('%s. Fix one of two ways: (a) if this PR finishes #%d, write Closes #%d; '
            '(b) if it does not, open a child issue for this slice, rebuild on <user>/issue-<child>, '
            'and write Closes #<child> plus Refs #%d followed by the concrete follow-up work left on #%d '
            '(Refs #%d alone never passes on this branch)' % (head, want, want, want, want, want))


def unlinked_acceptance_issue(body):
    for match in _ACCEPT_ISSUE.finditer(body or ''):
        num = match.group(1) or match.group(2)
        if num and not has_issue_link(body, num):
            return int(num)
    return None


def _definition_name(line, path):
    for pattern in _DEF_PATTERNS:
        match = pattern.match(line)
        if match:
            return match.group(1)
    for suffixes, pattern in _FIELD_PATTERNS.items():
        if path.endswith(suffixes):
            match = pattern.match(line)
            if match:
                return match.group(1)
    return None


def changed_definitions(diff):
    """Names of existing functions or fields the diff changes, in diff order. A brand new definition
    (only + lines) has no readers yet, and test files are skipped."""
    names = []
    path = ''
    hunk_name = None
    hunk_needs_indent = False
    hunk_counted = True
    for line in (diff or '').splitlines():
        if line.startswith('+++ '):
            path = line[4:].strip()
            path = path[2:] if path.startswith('b/') else path
            hunk_name = None
            hunk_needs_indent = False
            hunk_counted = True
            continue
        if line.startswith('--- ') or line.startswith('diff --git'):
            hunk_name = None
            hunk_needs_indent = False
            hunk_counted = True
            continue
        if _TEST_PATH.search(path):
            continue
        if line.startswith('@@'):
            context = line.split('@@', 2)[2] if line.count('@@') >= 2 else ''
            hunk_name = _definition_name(context, path)
            hunk_needs_indent = bool(hunk_name and (not path or path.endswith('.py')) and _DEF_PATTERNS[0].match(context))
            hunk_counted = False
            continue
        if line[:1] not in ('+', '-'):
            continue
        content = line[1:]
        name = _definition_name(content, path) if line.startswith('-') else None
        if name and name not in names:
            names.append(name)
        if not hunk_counted and hunk_name:
            if not hunk_needs_indent or (content[:1] in (' ', '\t') and bool(content.strip())):
                if hunk_name not in names:
                    names.append(hunk_name)
                hunk_counted = True
    return names


_LIST_ITEM = re.compile(r'^\s*(?:[-*]|[0-9]+[.)])\s+\S')
_OTHER_LABEL = re.compile(
    r'^(?:\*\*)?(?:Perf|Mobile parity|Decisions|Builder|Tests|Checks|Readers)(?:\*\*)?:(?:\*\*)?',
    re.I,
)


def _labeled_section(body, label):
    """Text of a '## <label>' section, or of a '<label>:' line plus the list under it. None when absent."""
    heading = _section(body, re.compile(r'^## %s\b' % label, re.I))
    if heading is not None:
        return heading
    lines = (body or '').splitlines()
    for index, line in enumerate(lines):
        match = re.match(r'^\s*(?:\*\*)?%s:(?:\*\*)?(.*)$' % label, line.strip(), re.I)
        if not match:
            continue
        chunk = [match.group(1)]
        for rest in lines[index + 1:]:
            stripped = rest.strip()
            if not stripped or _ANY_HEAD.match(stripped) or _OTHER_LABEL.match(stripped):
                break
            chunk.append(rest)
        return '\n'.join(chunk)
    return None


def _labeled_section_after_blank(body, label):
    """Lines after the first blank line of an inline '<label>:' section, before the next heading or label."""
    if _section(body, re.compile(r'^## %s\b' % label, re.I)) is not None:
        return []
    lines = (body or '').splitlines()
    for index, line in enumerate(lines):
        if not re.match(r'^\s*(?:\*\*)?%s:(?:\*\*)?(.*)$' % label, line.strip(), re.I):
            continue
        tail = lines[index + 1:]
        for offset, rest in enumerate(tail):
            stripped = rest.strip()
            if _ANY_HEAD.match(stripped) or _OTHER_LABEL.match(stripped):
                return []
            if not stripped:
                after = []
                for follow in tail[offset + 1:]:
                    fstripped = follow.strip()
                    if _ANY_HEAD.match(fstripped) or _OTHER_LABEL.match(fstripped):
                        break
                    after.append(follow)
                return after
        return []
    return []


def readers_block_reason(body, diff):
    names = changed_definitions(diff)
    if not names:
        return None
    need = "PR body needs a Readers: section listing each caller of %s with a test or a reason" % ', '.join(names)
    section = _labeled_section(body, 'Readers')
    if section is None:
        return need
    items = [line.strip() for line in section.splitlines() if _LIST_ITEM.match(line)]
    items = items or [line.strip() for line in section.splitlines() if line.strip()]
    missing = [name for name in names if not re.search(r'\b%s\b' % re.escape(name), section)]
    bare = [item for item in items if not (_TEST_REF.search(item) or _REASON_REF.search(item))]
    if not items or missing or bare:
        after_blank = _labeled_section_after_blank(body, 'Readers')
        truncated = any(
            _LIST_ITEM.match(line) or any(re.search(r'\b%s\b' % re.escape(name), line) for name in missing)
            for line in after_blank
        )
        parts = []
        if truncated:
            parts.append('blank line truncated Readers: list (remove blank lines or use ## Readers)')
        if not items:
            parts.append('no items listed for %s' % ', '.join(names))
        else:
            if missing:
                parts.append('missing symbol(s): %s' % ', '.join(missing))
            if bare:
                parts.append('item(s) missing test file or because/reason: %s' % '; '.join(bare))
        return 'PR body Readers: check failed: ' + '; '.join(parts)
    return None


def decisions_block_reason(body, asked):
    if asked is not False:
        return None
    section = _labeled_section(body, 'Decisions')
    if section is None or not section.strip():
        return "PR body needs a Decisions: section (the worker sent no ask; 'Decisions: none' when there were none)"
    return None


def perf_paths(repo_dir=None, conf_path=None):
    """Path prefixes the target checkout marks perf relevant. Empty outside a checkout or with no line.

    repo_dir None means the current directory; '' means the caller knows no checkout."""
    if repo_dir == '' and not conf_path:
        return []
    try:
        if not conf_path:
            top = subprocess.run(['git', 'rev-parse', '--show-toplevel'], cwd=repo_dir,
                                 capture_output=True, text=True, check=True)
            conf_path = top.stdout.strip() + '/.agents/head-checks.conf'
        with open(conf_path, encoding='utf-8', errors='replace') as handle:
            conf = handle.read()
    except (OSError, subprocess.CalledProcessError):
        return []
    return [prefix for line in _PERF_CONF.findall(conf) for prefix in line.split()]


def perf_block_reason(body, diff, repo_dir=None, conf_path=None):
    prefixes = tuple(perf_paths(repo_dir, conf_path))
    if not prefixes or _PERF_LINE.search(body or ''):
        return None
    for pair in _DIFF_PATHS.findall(diff):
        for path in pair:
            if path.startswith(prefixes):
                return ('PR body needs a Perf: line (Perf: <checked items> or Perf: n/a: no data reads changed) '
                        'because the diff touches %s' % path)
    return None


def _norm_tokens(text):
    return [t for t in (w.strip(_TOKEN_STRIP).lower() for w in text.split()) if t]


def _contains_subseq(seq, key):
    return bool(key) and any(seq[i:i + len(key)] == key for i in range(len(seq) - len(key) + 1))


def host_local_screenshot_path(body):
    """R18(1): first host-local screenshot path (/Users/, ~/, /tmp/, $HOME/, /home/) in ## Verification or ## Self-check, or None."""
    for section in _verification_sections(body):
        for line in section.splitlines():
            for pattern in (_HOST_LOCAL_MD_IMG, _HOST_LOCAL_IMG, _HOST_LOCAL_SCREENSHOT_DIR):
                match = pattern.search(line)
                if match:
                    return match.group(1).rstrip('.,;:)]*')
    return None


def _non_test_diff_paths(diff):
    paths = []
    seen = set()
    for a_path, b_path in _DIFF_PATHS.findall(diff or ''):
        for p in (b_path, a_path):
            if p and p != '/dev/null' and not _TEST_PATH.search(p) and p not in seen:
                seen.add(p)
                paths.append(p)
    return paths


def _is_ui_path(path):
    low = path.lower()
    if low.endswith('.tsx'):
        return True
    if low.endswith(('.swift', '.kt')) and _UI_SWIFT_KT.search(path):
        return True
    return False


def ui_diff_paths(diff):
    return [p for p in _non_test_diff_paths(diff) if _is_ui_path(p)]


def has_valid_mobile_parity(body):
    """R18(1): valid Mobile parity: line outside fences."""
    in_fence = False
    for raw in (body or '').splitlines():
        if _FENCE_RE.match(raw):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        line = raw.replace('*', '').replace('`', '').strip()
        line = re.sub(r'^-\s+', '', line)
        if re.match(r'^Mobile parity:\s*(?:paired|deferred)\s+#[0-9]+(?:\b|$)', line, re.I):
            return True
        m = re.match(r'^Mobile parity:\s*(?:web-only|ios-only|android-only|n/a)\s*\((.*)\)', line, re.I)
        if m and re.search(r'[A-Za-z0-9\u4e00-\u9fff]', m.group(1)):
            return True
        if re.match(r'^Mobile parity:\s*n/a:\s*[^\s]*[A-Za-z0-9\u4e00-\u9fff]', line, re.I):
            return True
    return False


def shared_design_token_trigger(diff):
    """R18(2): first shared design token file/symbol changed in diff, or None."""
    for p in _non_test_diff_paths(diff):
        base = p.rsplit('/', 1)[-1].lower()
        if base in _TOKEN_BASENAMES or 'opsstatus' in p.lower() or 'design-token' in p.lower():
            return p
    cur_path = ''
    for line in (diff or '').splitlines():
        if line.startswith('+++ '):
            p = line[4:].strip()
            cur_path = p[2:] if p.startswith('b/') else p
            continue
        if line.startswith(('--- ', 'diff --git')) or _TEST_PATH.search(cur_path):
            continue
        if line[:1] in ('+', '-') and _OPS_STATUS_DECL.search(line[1:]):
            return 'OpsStatus (%s)' % (cur_path or 'diff')
    return None


def has_affected_baselines(body):
    section = _section(body, re.compile(r'^## Affected baselines\b', re.I))
    if section is None:
        return False
    for raw in section.splitlines():
        text = re.sub(r'[^a-z0-9]+', ' ', raw.lower()).strip()
        if text and text not in ('tbd', 'todo', 'n a', 'none', 'pending'):
            return True
    return False


def self_check_has_real_ui_check(body):
    """R18(3): UI diffs require real UI/interactive check in ## Verification or ## Self-check, not helper unit tests alone."""
    return any(_REAL_UI_CHECK.search(section) for section in _verification_sections(body))


def qr_diff_path(diff):
    """R18(5): first QR component file changed in diff, or None."""
    for p in _non_test_diff_paths(diff):
        if _QR_PATH_RE.search(p) or _QR_CAMEL_RE.search(p):
            return p
    cur_path = ''
    for line in (diff or '').splitlines():
        if line.startswith('+++ '):
            p = line[4:].strip()
            cur_path = p[2:] if p.startswith('b/') else p
            continue
        if line.startswith(('--- ', 'diff --git')) or _TEST_PATH.search(cur_path):
            continue
        if line.startswith('+') and _is_ui_path(cur_path) and _QR_CODE_LINE.search(line[1:]):
            return cur_path
    return None


def has_qr_decoded(body):
    in_fence = False
    for raw in (body or '').splitlines():
        if _FENCE_RE.match(raw):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        line = raw.replace('*', '').replace('`', '').strip()
        line = re.sub(r'^-\s+', '', line)
        m = re.match(r'^QR decoded:\s*(.+)$', line, re.I)
        if not m:
            continue
        val = re.sub(r'[^a-z0-9]+', ' ', m.group(1).lower()).strip()
        if val and val not in ('tbd', 'todo', 'none', 'n a', 'pending'):
            return True
    return False


def self_check_entry_has_proof(entry_text):
    """R18(4): True when a ## Self-check entry has n/a: <reason> or a command plus observed output."""
    if _NA_REASON.search(entry_text or ''):
        return True
    lines = [ln.strip() for ln in (entry_text or '').splitlines() if ln.strip() and not _FENCE_RE.match(ln)]
    if not lines:
        return False
    # Multiline form: at least one command line and at least one separate output line.
    if len(lines) > 1:
        has_cmd = False
        has_out = False
        for idx, ln in enumerate(lines):
            if _COMMAND.search(ln) or any((' ' in c or '/' in c) for c in _INLINE_CMD.findall(ln)):
                has_cmd = True
                # Check if same line also carries output after -> or =>.
                if re.search(r'(?:->|=>)\s*\S', ln):
                    has_out = True
            elif idx > 0:
                has_out = True
        if has_cmd and has_out:
            return True
    # Single-line (or first-line) form: inline command plus output text after ->, =>, :, |, or in parens.
    first = lines[0]
    cmd_spans = list(_INLINE_CMD.finditer(first))
    cmd_end = None
    for m in cmd_spans:
        inner = m.group(1)
        if _COMMAND.search(inner) or (' ' in inner or '/' in inner):
            cmd_end = m.end()
            break
    if cmd_end is not None:
        tail = first[cmd_end:].strip()
        if re.search(r'(?:->|=>|:|\||\(|\b(?:ok|pass|passed|failed|exit\s+\d+|0\s+failed)\b)', tail, re.I):
            cleaned = re.sub(r'^[\s:=>|-]+', '', tail).strip()
            if re.search(r'[A-Za-z0-9]', cleaned):
                return True
    m_cmd = _COMMAND.search(first)
    if m_cmd:
        tail = first[m_cmd.end():].strip()
        if re.search(r'(?:->|=>)\s*\S', tail):
            return True
    return False


def _self_check_entries(body):
    found = []
    for section in _verification_sections(body):
        cur = None
        in_fence = False
        for line in section.splitlines():
            if _FENCE_RE.match(line):
                in_fence = not in_fence
                if cur is not None:
                    cur.append(line)
                continue
            if in_fence:
                if cur is not None:
                    cur.append(line)
                continue
            m = _SELF_ITEM.match(line)
            if m:
                cur = [m.group(1)]
                found.append(cur)
            elif cur is not None and line.strip() and (line.startswith('  ') or line.startswith('\t')):
                cur.append(line)
            else:
                cur = None
    return [('\n'.join(e), _norm_tokens(' '.join(e))) for e in found]


def checked_acceptance_block_reason(body):
    """R18(4): each checked - [x] Acceptance item in the PR body needs command/output or n/a: <reason> in ## Self-check."""
    section = _section(body, _ACCEPT_HEAD)
    if section is None:
        return None
    boxes = []
    in_fence = False
    for line in section.splitlines():
        if _FENCE_RE.match(line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        m = _CHECKED_BOX.match(line)
        if m:
            boxes.append(m.group(1).strip())
    if not boxes:
        return None
    keys = [_norm_tokens(b)[:4] for b in boxes]
    entries = _self_check_entries(body)
    # Single one-word placeholder box (e.g. "- [x] Done.") covered by a general ## Self-check command+output.
    if len(boxes) == 1 and len(keys[0]) <= 1:
        matched_idx = next((idx for idx, (_txt, toks) in enumerate(entries) if _contains_subseq(toks, keys[0])), None)
        if matched_idx is None and self_check_has_command_and_output(body):
            return None
    owner = {}

    def assign(b, seen):
        for e, (_txt, toks) in enumerate(entries):
            if e in seen or not _contains_subseq(toks, keys[b]):
                continue
            seen.add(e)
            if e not in owner or assign(owner[e], seen):
                owner[e] = b
                return True
        return False

    box_to_entry = {}
    missing = []
    for b in range(len(boxes)):
        if keys[b] and not assign(b, set()):
            missing.append(boxes[b])
    if missing:
        return 'PR body ## Verification (or ## Self-check) is missing a proof entry for checked Acceptance item: %s' % '; '.join(missing)
    for e, b in owner.items():
        box_to_entry[b] = e
    unproved = []
    for b in range(len(boxes)):
        e = box_to_entry.get(b)
        if e is not None and not self_check_entry_has_proof(entries[e][0]):
            unproved.append(boxes[b])
    if unproved:
        return 'PR body ## Verification (or ## Self-check) entry lacks command/output or n/a: <reason> for: %s' % '; '.join(unproved)
    return None


def body_size_warning(body):
    """R18(6): warning string when PR body exceeds 60 lines, else None."""
    nlines = len((body or '').splitlines())
    if nlines > _PR_BODY_LINE_WARN:
        return ('pr-body-gate: warning: PR body is %d lines (> %d); move long logs and tables '
                'into a linked PR comment per worker.md' % (nlines, _PR_BODY_LINE_WARN))
    return None


def finish_block_reason(body, issue=None, diff=None, asked=None, repo_dir=None, conf_path=None, branch=None):
    """None when the body may finish. Otherwise the one-line reason.

    diff (unified diff text) turns on the Readers:, Perf:, and R18 diff rules; asked=False turns on the Decisions: rule."""
    if unchecked_acceptance(body):
        return 'unchecked Acceptance items'
    if not self_check_has_command_and_output(body):
        return 'PR body needs ## Verification (or ## Self-check) with a command and its output'
    bad_shot = host_local_screenshot_path(body)
    if bad_shot:
        return ('PR body ## Verification (or ## Self-check) has host-local screenshot path (%s); '
                'attach screenshots to the PR instead of /Users/, ~/ or /tmp/' % bad_shot)
    reason = checked_acceptance_block_reason(body)
    if reason:
        return reason
    missing = int(issue) if (issue and not has_issue_link(body, issue)) else unlinked_acceptance_issue(body)
    if missing:
        return 'PR body needs Closes #%d or Refs #%d' % (missing, missing)
    reason = branch_closes_reason(body, branch)
    if reason:
        return reason
    if not has_valid_builder_line(body):
        return "PR body needs a 'Builder: agent=<provider> model=<model>' line (provider claude, antigravity, grok or cursor, never a role or host)"
    if diff is not None:
        reason = readers_block_reason(body, diff) or perf_block_reason(body, diff, repo_dir, conf_path)
        if reason:
            return reason
        token_hit = shared_design_token_trigger(diff)
        if token_hit and not has_affected_baselines(body):
            return ('PR body needs ## Affected baselines listing affected baselines and screens '
                    'because the diff touches shared design tokens (%s)' % token_hit)
        ui_paths = ui_diff_paths(diff)
        if ui_paths:
            if not has_valid_mobile_parity(body):
                return ('PR body needs a Mobile parity: line (paired #<n>, deferred #<n>, or web-only (<reason>)) '
                        'for UI diff (%s)' % ui_paths[0])
            if not self_check_has_real_ui_check(body):
                return ('PR body ## Verification (or ## Self-check) for UI diff (%s) cannot rely on helper unit tests alone; '
                        'include a real UI/interactive check (Playwright/E2E, browser/390x844, XCUITest/Simulator, or Emulator)' % ui_paths[0])
        qr_hit = qr_diff_path(diff)
        if qr_hit and not has_qr_decoded(body):
            return ('PR body needs a QR decoded: verification line (decoded payload and live URL check) '
                    'because the diff touches a QR component (%s)' % qr_hit)
    return decisions_block_reason(body, asked)


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    opts = dict(zip(argv[::2], argv[1::2])) if len(argv) % 2 == 0 else {}
    if len(argv) % 2 or set(opts) - {'--issue', '--diff', '--asked', '--repo-dir', '--conf', '--branch'} or opts.get('--asked', 'no') not in ('yes', 'no'):
        print('usage: pr-body-gate.py [--issue <n>] [--diff <file>] [--asked yes|no] [--repo-dir <dir>] [--conf <file>] [--branch <name>] < body')
        return 2
    issue = opts['--issue'] if opts.get('--issue', '').isdigit() else None
    diff = None
    if '--diff' in opts:
        with open(opts['--diff'], encoding='utf-8', errors='replace') as handle:
            diff = handle.read()
    asked = {'yes': True, 'no': False}.get(opts.get('--asked'))
    text = sys.stdin.read()
    warn = body_size_warning(text)
    if warn:
        print(warn, file=sys.stderr)
    reason = finish_block_reason(text, issue, diff=diff, asked=asked,
                                 repo_dir=opts.get('--repo-dir'), conf_path=opts.get('--conf'), branch=opts.get('--branch'))
    if reason:
        print(reason)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
