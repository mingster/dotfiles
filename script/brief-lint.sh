#!/usr/bin/env bash
# Lint a worker brief for the parts a person must write: Refs, Acceptance, Out of scope, Verify.
# The fixed Finish steps are appended by worker-startup.sh (#968), so they are not checked here.
# An optional "Type:" line is build (the default when the line is absent), rework, verify, or
# rule/guide change (also "rule/guide"). A rule/guide brief names one rg, grep, or git grep
# command, in backticks or alone on a line under Acceptance or Verify, for the builder and the
# verifier. A command under Out of scope does not count. A verify brief names script/post-verdict.sh
# or the exact first line (Verdict: PASS|PASS+NOTES|FAIL head=<40 hex> ...), since ship.sh parses only that (#1157). A rework brief links the Verdict
# (a comment URL plus the word Verdict) and has a Self-check acceptance item.
# Verify must name script/checks-local.sh unless a target repo dir is given that has no such script (#1195).
# When such a repo's configured verify command names checks-local.sh, bash ~/dotfiles/script/checks-local.sh (or
# $HOME/dotfiles/...) satisfies it (#2359).
# Refs is "Refs #<n>", "Refs: #<n>", "Closes #<n>", "Fixes #<n>" or "Resolves #<n>", each with an optional owner/repo before the #.
# --issue-body lints a draft issue body: the issue has no number yet, so Refs is not required (#1201).
# A builder brief (any Type but verify) whose "Allowed files" names an owner gated path (script/lib/protected-paths.sh) gets a
# "brief-lint: warning:" line. The exit code does not change (#1328).
# #1840: a brief that runs install-fleet-automations.sh, a setup-*.sh or install.sh (outside Out of scope and
# Allowed files) runs it with --dry-run first and has a "Side effects:" line; a script with no --dry-run cannot be
# run from a brief. A build or rework brief whose Allowed files is under web/src/app or a components folder has a
# 390x844 phone step. An explicit "Type: build" brief has a "Tests:" line naming test files.
# A Verify line that runs bun test without --isolate or --parallel gets a "brief-lint: warning:" line on stderr, because
# mock.module fakes leak between test files in one process. The exit code does not change (#1996).
# A brief with a "Size: S" line whose Allowed files names more than 3 non-test files gets a "brief-lint: warning:" line
# on stderr. Tests and changelog.d/ fragments do not count. The exit code does not change (#2246).
# #2369: Allowed files naming 2 or more decision scripts (fleet-watch.py, worker-startup.sh, worker-placement.py,
# usage-gate.py, pr-review.sh) with no "Decision owner:" line gets a "brief-lint: warning:" line on stderr. The exit
# code does not change.
# #2277 Allowed files and Grill approved. Lines inside ``` fences are skipped for these checks.
#   1. Kind: the Type line (none means build) and the first line-start "Role:" word (up to a space, "." or ",").
#      qa-sdet, release-manager and architect-pm are exempt roles. Every kind needs an Allowed files value.
#      None passes for verify and for an exempt build. Grill approved is needed only on a build that is not exempt.
#   2. The value starts at "## Allowed files" (rest of the heading ignored) or at a line starting "Allowed files:" or
#      "**Allowed files:**" (text after the label counts). It stops before a line starting "#", "**<label>:**",
#      "- **<label>:**", or matching ^[A-Z][A-Za-z -]*: . Blank lines do not stop it. The to-tickets form
#      "- **Allowed files / scope boundaries:**" is Out of scope only.
#   3. Tokens split on spaces and commas, with leading -*([ quotes backticks and trailing .,;:)] quotes backticks
#      stripped. A token with "/" (not N/A) or a dot between two non-dot characters is path-like. Any path-like
#      token: filled. Else a first token "none": None. Else (empty, TBD, N/A, prose): not filled.
#   4. Grill approved: a line ^(- )?(\*\*)?Grill approved:(\*\*)? whose value is not empty once *, _ and backticks go.
#   5. "brief-lint: missing Allowed files" and "brief-lint: missing Grill approved", each exit 1. --issue-body too.
# #2501: a qa-sdet or fullstack-dev* brief (Role: line) naming iOS simulator work (xcodebuild, build-and-test.sh, "iOS unit
# tests" or a simulator screenshot, outside Out of scope and Context sections, fences included) or an ios/ path in Allowed
# files needs a line-start "Simulator: yes" or "Simulator: no", the form worker-placement.py reads. Else exit 1.
# #2518: a Verify command that runs xcodebuild with test or test-without-building and no -only-testing: token exits 1,
# because an unscoped suite can hang the simulator. A python3 shlex pass reads Verify up to the next "## " heading:
# fence lines dropped, each inline code span read as its own command, backslash continuations joined, each line split on
# ; & | ( ) and redirects. -only-testing: scopes only an xcodebuild token before it in the same command.
# Any token named xcodebuild starts a scan (wrappers such as env, time, xcrun or timeout do not hide it). The token
# after -scheme, -project, -workspace, -configuration, -destination, -derivedDataPath, -resultBundlePath, -xcconfig,
# -arch, -sdk, -toolchain, -target, -only-testing or -skip-testing is a value, not an action.
# #2434, on a build brief that is not an exempt role and not a canned rework, head-checks fix, main-red or red-gate brief:
#   - an Allowed files entry that is a whole catch-all root (changelog.d/, web/src/actions/, web/src/lib/, script/) fails;
#   - a guarded Allowed files path (script/, bin/, check-*, auth, oauth, security, parser, guard) needs a failure-path Acceptance item;
#   - more than 8 non-test files gets a "brief-lint: warning:" line on stderr (exit code unchanged).
# #2714, on the same build briefs: an Allowed files entry that is a UI file (.tsx, a screen, component or view .swift or .kt,
# a web/src/app or components folder; tests and api/ do not count) or a wording file (locales/ JSON, translation.json,
# marketing.json, .xcstrings, strings.xml) needs a line "Sales reviewed: Yes (...)", "Sales reviewed: exempt (<reason>)",
# "UX reviewed: Yes (...)", "UX reviewed: exempt (<reason>)" or "UI-MOCKUP: PASS".
# --issue-body checks it only when --labels has ready-for-agent and role:dev, role:growth or role:ux.
# #2716: with --issue-body, an Allowed files path under web/src/app/storeAdmin or web/src/actions/storeAdmin that is not a test
# needs a line "Mobile parity: paired #<n>", "Mobile parity: deferred #<n>" or "Mobile parity: web-only (<reason>)".
# #2971: a line starting "Sweep: <pattern>" (optional "- " or bold, not in a fence) makes the brief a same-platform sweep. ship.sh
# reads the same line from the closing issue. Every kind but verify and the canned briefs above then needs: a Size: M line
# (never S or L, by line or label), at most 15 non-test files named one by one (tests and changelog.d/ do not count), a Tests: line
# naming the guard test, one platform (ios/ or .swift, android/ or .kt, web/ or .tsx) in one repo, and the pattern in one sentence.
# #3058: an Allowed files entry with shell brace expansion ({a,b} or {1..3}) exits 1 on every kind of brief, because
# check-issue-overlap.sh splits entries on commas. A brace with no list in it ({slug}) passes.
# --issue-body --labels <a,b,c> fails when the issue is ready-for-agent and size:L (label or "Size: L" line).
# #3133: briefs outside Out of scope, Context and Allowed files cannot direct workers to ad-hoc scratch paths directly
# under $HOME (such as ~/.r4-*, ~/orca/briefs, ~/qa-*, ~/muggle-*, ~/.local/state/qa-*, ~/.cursor/chrome-*, or
# ~/.claude/state/<ad-hoc>) outside ~/.cache/agent-team/ (or ~/.claude/state/screenshots/).
# Usage: brief-lint.sh [--issue-body [--labels <csv>]] <file> [<target-repo-dir>]   (-h and --help print this line; an unreadable file exits 2)
set -euo pipefail

lint_rc=0
lint_here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
print_usage() { sed -n '/^# Usage:/{s/^# //p;q;}' "${BASH_SOURCE[0]}"; }
need_refs=1
case "${1:-}" in -h|--help) print_usage; exit 0 ;; esac
labels=""
if [ "${1:-}" = --issue-body ]; then
  need_refs=0
  shift
  if [ "${1:-}" = --labels ]; then
    [ $# -ge 2 ] || { print_usage >&2; exit 2; }
    labels=$2
    shift 2
  fi
fi

file="${1:-}"
case "$file" in -h|--help) print_usage; exit 0 ;; esac
if [ -z "$file" ]; then
  print_usage >&2
  exit 2
fi
if [ ! -f "$file" ] || [ ! -r "$file" ]; then
  echo "brief-lint: cannot read $file" >&2
  exit 2
fi
repo_dir="${2:-}"
[ -z "$repo_dir" ] || repo_dir=${repo_dir/#\~/$HOME}
need_checks_local=1
verify_cmd=""
verify_none=0
fleet_cfgs=()
if [ -n "${FLEET_WATCH_CONFIG:-}" ]; then
  f=${FLEET_WATCH_CONFIG/#\~/$HOME}
  [ -f "$f" ] && fleet_cfgs+=("$f")
elif [ -n "${FLEET_PLACEMENT_CONFIG:-}" ]; then
  f=${FLEET_PLACEMENT_CONFIG/#\~/$HOME}
  [ -f "$f" ] && fleet_cfgs+=("$f")
else
  for f in "${HOME}/.claude/state/fleet-watch-elon.json" "${HOME}/.config/fleet-watch/config.json"; do
    [ -f "$f" ] && fleet_cfgs+=("$f")
  done
fi
if [ ${#fleet_cfgs[@]} -gt 0 ]; then
  py_bin=""
  for cand in "${PYTHON:-}" python3; do
    [ -n "$cand" ] && command -v "$cand" >/dev/null 2>&1 && "$cand" -c '' >/dev/null 2>&1 && { py_bin=$cand; break; }
  done
  cfg_out=""
  if [ -n "$py_bin" ]; then
    cfg_out=$("$py_bin" - "$file" "$repo_dir" "${fleet_cfgs[@]}" <<'PY' 2>/dev/null || true
import json, os, re, subprocess, sys
brief_path, repo_dir, cfg_paths = sys.argv[1], sys.argv[2], sys.argv[3:]

def git_slug(path):
    if not path or not os.path.isdir(path):
        return ''
    try:
        proc = subprocess.run(
            ['git', '-C', path, 'remote', 'get-url', 'origin'],
            capture_output=True, text=True, timeout=5, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return ''
    if proc.returncode != 0:
        return ''
    m = re.match(r'^(?:git@[^:/]+:|[A-Za-z+]+://[^/]+/)([^/]+/[^/]+?)(?:\.git)?$', proc.stdout.strip())
    return m.group(1) if m else ''

def norm_p(raw):
    p = os.path.expanduser(raw.strip())
    if not p:
        return ''
    if p.startswith(('/', './', '../')) or p in ('.', '..'):
        p = os.path.abspath(p)
    return p.rstrip('/') or '/' if p.startswith('/') else p.rstrip('/')

slug = ''
in_fence = False
try:
    with open(brief_path, encoding='utf-8', errors='replace') as fh:
        for raw in fh:
            line = raw.rstrip('\r\n')
            if line.lstrip().startswith('```'):
                in_fence = not in_fence
                continue
            if in_fence:
                continue
            m = re.match(r'^(?:\*\*)?Repo:(?:\*\*)?\s+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)\b', line)
            if m:
                slug = m.group(1)
                break
            m = re.search(r'\b(?:Refs|Closes|Fixes|Resolves):?\s+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#\d+', line)
            if m and not slug:
                slug = m.group(1)
except OSError:
    pass

slug_to_dir = {}
dir_to_slug = {}
cfgs = []
for cfg_path in cfg_paths:
    try:
        cfg = json.load(open(cfg_path, encoding='utf-8'))
    except Exception:
        continue
    if not isinstance(cfg, dict):
        continue
    cfgs.append(cfg)
    local_host = cfg.get('local_host') if isinstance(cfg.get('local_host'), str) else None
    for block in (
        (cfg.get('issue_scan') or {}).get('repo_roots') if isinstance(cfg.get('issue_scan'), dict) else None,
        (cfg.get('babysit') or {}).get('repo_roots') if isinstance(cfg.get('babysit'), dict) else None,
        cfg.get('repo_roots'),
    ):
        if isinstance(block, dict):
            for k, val in block.items():
                if not isinstance(k, str) or not k.strip():
                    continue
                cand = None
                if isinstance(val, str) and val.strip():
                    cand = val.strip()
                elif isinstance(val, dict):
                    cand = val.get(local_host) if local_host else None
                    if not isinstance(cand, str) or not cand.strip():
                        cand = next((v for v in val.values() if isinstance(v, str) and v.strip()), None)
                if cand:
                    np = norm_p(cand)
                    if np:
                        slug_to_dir.setdefault(k.strip(), np)
                        dir_to_slug.setdefault(np, k.strip())
        elif isinstance(block, list):
            for item in block:
                if not isinstance(item, str) or not item.strip():
                    continue
                np = norm_p(item)
                gs = git_slug(np)
                if gs:
                    slug_to_dir.setdefault(gs, np)
                    dir_to_slug.setdefault(np, gs)

if not repo_dir and slug:
    repo_dir = slug_to_dir.get(slug, '')
norm_dir = norm_p(repo_dir) if repo_dir else ''
if not slug and norm_dir:
    slug = dir_to_slug.get(norm_dir) or git_slug(norm_dir)

verify_cmd = ''
verify_none = '0'
for cfg in cfgs:
    matched = False
    for key_name in ('verify_commands', 'repo_verify_commands'):
        vmap = cfg.get(key_name)
        if not isinstance(vmap, dict):
            continue
        found_key = None
        for cand in (slug, repo_dir, norm_dir):
            if cand and cand in vmap:
                found_key = cand
                break
        if found_key is not None:
            val = vmap[found_key]
            if isinstance(val, str) and val.strip():
                verify_cmd = val.strip()
            else:
                verify_none = '1'
            matched = True
            break
    if matched:
        break

print(repo_dir)
print(verify_cmd)
print(verify_none)
PY
)
  fi
  if [ -n "$cfg_out" ]; then
    cfg_dir=$(printf '%s\n' "$cfg_out" | sed -n '1p')
    cfg_cmd=$(printf '%s\n' "$cfg_out" | sed -n '2p')
    cfg_none=$(printf '%s\n' "$cfg_out" | sed -n '3p')
    [ -n "$repo_dir" ] || repo_dir=$cfg_dir
    [ -z "$cfg_cmd" ] || verify_cmd=$cfg_cmd
    [ "$cfg_none" != 1 ] || verify_none=1
  fi
fi
if [ "$verify_none" = 1 ]; then
  need_checks_local=0
elif [ -z "$verify_cmd" ] && [ -n "$repo_dir" ] && [ -d "$repo_dir" ]; then
  if [ -f "$repo_dir/.agents/head-checks.conf" ]; then
    hc_verify=$(sed -nE '/^[[:space:]]*#[[:space:]]*verify-command:/{s/^[[:space:]]*#[[:space:]]*verify-command://;p;q;}' "$repo_dir/.agents/head-checks.conf")
    hc_verify=${hc_verify%$'\r'}
    hc_verify="${hc_verify#"${hc_verify%%[![:space:]]*}"}"
    hc_verify="${hc_verify%"${hc_verify##*[![:space:]]}"}"
    if [ -n "$hc_verify" ]; then
      case "$(printf '%s' "$hc_verify" | tr '[:upper:]' '[:lower:]')" in
        none|false) need_checks_local=0 ;;
        *) verify_cmd=$hc_verify ;;
      esac
    fi
  fi
  if [ -z "$verify_cmd" ] && [ "$need_checks_local" -eq 1 ] && [ ! -f "$repo_dir/script/checks-local.sh" ]; then
    need_checks_local=0
  fi
fi

# A repo without its own script/checks-local.sh runs the dotfiles copy, which satisfies a verify command naming it (#2359).
dotfiles_ok=0
case "$verify_cmd" in
  *checks-local.sh*) [ -n "$repo_dir" ] && [ ! -f "$repo_dir/script/checks-local.sh" ] && dotfiles_ok=1 ;;
esac

# Bytes, not characters: BSD awk in a UTF-8 locale dies with "towc: multibyte conversion failure" when match()
# and substr() split a multibyte character (#1886). Every pattern below is ASCII, so byte mode matches the same.
LC_ALL=C awk -v need_checks_local="$need_checks_local" -v verify_cmd="$verify_cmd" -v dotfiles_ok="$dotfiles_ok" -v need_refs="$need_refs" -v repo_root="${repo_dir:-$lint_here/..}" -v labels="$labels" '
# The script path when cmd runs an installer (interpreter, arguments, or a ./ or ~/ path), else "".
# A bare name such as `install.sh` is a mention, not a run.
function installer_run(cmd,    c, interp, path, rest, base) {
  c = cmd
  sub(/^[[:space:]]+/, "", c)
  sub(/^\$[[:space:]]+/, "", c)
  while (c ~ /^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+/) sub(/^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+/, "", c)
  interp = 0
  if (c ~ /^(bash|sh|zsh)[[:space:]]+/) { interp = 1; sub(/^(bash|sh|zsh)[[:space:]]+/, "", c) }
  if (!match(c, /^[^[:space:]]+/)) return ""
  path = substr(c, 1, RLENGTH)
  rest = substr(c, RLENGTH + 1)
  base = path
  sub(/.*\//, "", base)
  if (base !~ /^(install-fleet-automations|setup-[A-Za-z0-9_-]+|install)\.sh$/) return ""
  if (!interp && rest !~ /[^[:space:]]/ && path !~ /^(\.|~)\//) return ""
  return path
}

# 1 when the script in the target repo (script/<name>, or install.sh at the root) has a --dry-run flag, 0 when it has
# none, 1 when it is not here (another repo), since only its own file can say.
function supports_dry_run(base,    f, l, found, rc) {
  f = (base == "install.sh") ? repo_root "/install.sh" : repo_root "/script/" base
  found = 0
  rc = (getline l < f)
  if (rc < 0) return 1
  while (rc > 0) {
    if (index(l, "--dry-run") > 0) found = 1
    rc = (getline l < f)
  }
  close(f)
  return found
}

function note_installer(cmd,    path, base) {
  path = installer_run(cmd)
  if (path == "") return
  base = path
  sub(/.*\//, "", base)
  if (!(base in installers)) { installers[base] = 1; installer_order[++ninstallers] = base }
  if (!(base in installer_first_dry)) installer_first_dry[base] = (cmd ~ /(^|[[:space:]])--dry-run([[:space:]=]|$)/) ? 1 : 0
}

# A run is a command in backticks or alone on a line, or "run <installer>" in prose (also "run `<name>`").
# Out of scope, Allowed files and context sections (Problem, Background ...) never run anything.
function harvest_installers(line,    rest, chunk, pre, prose, low, cmd, bare, rstart, rlen) {
  if (sec == "Out of scope" || sec == "Allowed" || sec == "Context" || line ~ /^(\*\*)?Allowed files:/) return
  rest = line
  prose = ""
  while (match(rest, /`[^`]+`/)) {
    # note_installer runs installer_run, which overwrites the awk globals RSTART and RLENGTH, so save them first.
    rstart = RSTART
    rlen = RLENGTH
    pre = substr(rest, 1, rstart - 1)
    chunk = substr(rest, rstart + 1, rlen - 2)
    prose = prose pre " "
    cmd = chunk
    # "run `bash x.sh`" already names its interpreter, so only a bare "run `x.sh`" gets one added.
    if (tolower(pre) ~ /(^|[^a-z])(run|runs|rerun|re-run)[[:space:]]+$/ && cmd !~ /^(bash|sh|zsh)[[:space:]]/) cmd = "bash " cmd
    note_installer(cmd)
    rest = substr(rest, rstart + rlen)
  }
  prose = prose rest
  low = tolower(prose)
  while (match(low, /(^|[^a-z])(run|runs|rerun|re-run)[[:space:]]+[^[:space:]]*(install-fleet-automations|setup-[a-z0-9_-]+|install)\.sh([[:space:]]+-[^[:space:],;]+)*/)) {
    rstart = RSTART
    rlen = RLENGTH
    cmd = substr(prose, rstart, rlen)
    sub(/^[^A-Za-z]*[A-Za-z-]+[[:space:]]+/, "", cmd)
    note_installer("bash " cmd)
    prose = substr(prose, rstart + rlen)
    low = substr(low, rstart + rlen)
  }
  if (index(line, "`") > 0) return
  bare = line
  sub(/^[[:space:]]*((-|\*)[[:space:]]+|[0-9]+[.)][[:space:]]+)/, "", bare)
  sub(/^\[[ xX]\][[:space:]]+/, "", bare)
  sub(/^[A-Za-z ]+:[[:space:]]+/, "", bare)
  note_installer(bare)
}

function note_allowed(text,    n, i, toks, t) {
  gsub(/[,`"\047]/, " ", text)
  n = split(text, toks, /[[:space:]]+/)
  for (i = 1; i <= n; i++) {
    t = toks[i]
    sub(/^\.\//, "", t)
    if (t ~ /(^|\/)web\/src\/app(\/|$)/ || t ~ /(^|\/)components(\/|$)/) ui_brief = 1
    if (tolower(t) ~ /(^|\/)ios\//) ios_work = 1
    if (t ~ /(\/|\.[A-Za-z0-9]+$)/ && t !~ /(^|\/)changelog\.d\// && t !~ /(^|\/)tests?\// && t !~ /\.(test|spec)\.|_test\.|_spec\./ && !(t in size_files)) {
      size_files[t] = 1
      nfiles++
    }
  }
}

# #2277 Steps 2 and 4, and the Role of Step 1, on one line outside a fence.
function scope_line(line,    rest) {
  if (allow_on) {
    if (line ~ /^#/ || line ~ /^(- )?(\*\*)?Sweep:/ || line ~ /^(- )?\*\*[^*]+:\*\*/ || line ~ /^[A-Z][A-Za-z -]*: /) allow_on = 0
    else allow_value = allow_value " " line
  }
  if (line ~ /^## Allowed files/) {
    has_allowed = 1; allow_on = 1
  } else if (line ~ /^(\*\*Allowed files:\*\*|Allowed files:)/) {
    has_allowed = 1; allow_on = 1
    rest = line
    sub(/^(\*\*Allowed files:\*\*|Allowed files:)/, "", rest)
    allow_value = allow_value " " rest
  }
  if (!role_seen && line ~ /^Role:/) {
    role_seen = 1
    role_word = line
    sub(/^Role:[[:space:]]*/, "", role_word)
    sub(/[ .,].*$/, "", role_word)
  }
  if (line ~ /^[[:space:]]*([-*][[:space:]]+)?(\*\*)?Decision owner:/) {
    rest = line
    sub(/^.*Decision owner:/, "", rest)
    gsub(/[*_`[:space:]]/, "", rest)
    if (rest != "") has_decision_owner = 1
  }
  if (line ~ /^(- )?(\*\*)?Sweep:/) {
    nsweep++
    sweep_value = line
    sub(/^(- )?(\*\*)?Sweep:(\*\*)?/, "", sweep_value)
  }
  if (line ~ /^(\*\*)?Repo:(\*\*)?[[:space:]]+[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/) {
    rest = line
    while (match(rest, /[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/)) {
      sweep_repos[substr(rest, RSTART, RLENGTH)] = 1
      rest = substr(rest, RSTART + RLENGTH)
    }
  }
  # Read in any section: a plain "Allowed files:" line does not end Out of scope, where has_tests is not set.
  if (line ~ /^(- )?(\*\*)?Tests:/ && tolower(line) ~ /[^[:space:],`]*(test|spec)[^[:space:],`]*\.[a-z0-9]+/) sweep_guard = 1
  if (sales_line(line)) has_sales = 1
  if (parity_line(line)) has_parity = 1
  if (line ~ /^(- )?(\*\*)?Grill approved:(\*\*)?/) {
    rest = line
    sub(/^(- )?(\*\*)?Grill approved:(\*\*)?/, "", rest)
    gsub(/[*_`]/, "", rest)
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", rest)
    if (rest != "") grill_filled = 1
    # Briefs the scripts write themselves (rework, head-checks fix, main red, red gate): their scope is not one a person can narrow (#2434).
    if (tolower(rest) ~ /^[[:space:]]*(fleet-watch (head-checks fix|rework) of|main-red auto-file rule|red-gate auto-file rule)/) canned_brief = 1
  }
}

# #2714 A UI or user-facing wording path. Names keep their case, so LoginView.swift counts and ReviewService.swift does not.
function sales_path(t) {
  if (t ~ /(^|\/)tests?\// || t ~ /\.(test|spec)\./) return 0
  if (t ~ /\.tsx$/) return 1
  if (t ~ /\.(swift|kt)$/ && (t ~ /Screen|Component|View/ || t ~ /(^|[^A-Za-z])(screen|component|view)s?([^a-z]|$)/)) return 1
  if (t ~ /(^|\/)locales(\/(.*\.json)?)?$/ || t ~ /(^|[\/}])(translation|marketing)\.json$/ || t ~ /\.xcstrings$/ || t ~ /(^|\/)strings\.xml$/) return 1
  # A folder entry, with or without a glob, can hold any UI file.
  return (t !~ /\.[A-Za-z0-9]+$/ && t !~ /\/api(\/|$)/ && t ~ /(^|\/)(web\/src\/app|components)(\/|$)/)
}

# #2714, #2794 A Sales or UX review line with a real answer. A bare "exempt" gives no reason, and PASS+TWEAKS is not signed off.
function sales_line(line,    v) {
  gsub(/[*`]/, "", line)
  sub(/^[[:space:]]*(-[[:space:]]+)?/, "", line)
  if (line ~ /^UI-MOCKUP:[[:space:]]*PASS([[:space:].,;(]|$)/) return 1
  if (line !~ /^(Sales|UX) reviewed:/) return 0
  v = tolower(line)
  sub(/^(sales|ux) reviewed:/, "", v)
  gsub(/[^a-z0-9]+/, " ", v)
  gsub(/^ | $/, "", v)
  return (v != "" && v != "exempt" && v !~ /^(no|not|none|n a|tbd|todo|pending)( |$)/)
}

# #2716 1 when the Allowed files value names a Store Admin path that is not a test.
function store_admin_work(value,    n, i, toks, t) {
  n = split(value, toks, /[[:space:],]+/)
  for (i = 1; i <= n; i++) {
    t = toks[i]
    gsub(/^[^A-Za-z0-9_.\/]+|[]`"\047.,;:)]+$/, "", t)
    if (t ~ /(^|\/)web\/src\/(app|actions)\/storeAdmin(\/|$)/ && t !~ /\/__tests__(\/|$)/ && t !~ /\.test\.tsx?$/) return 1
  }
  return 0
}

# #2716 A Mobile parity line with an issue number, or web-only with a reason that is more than spaces and punctuation.
function parity_line(line) {
  gsub(/[*`]/, "", line)
  sub(/^[[:space:]]*(-[[:space:]]+)?/, "", line)
  if (line ~ /^Mobile parity:[[:space:]]*(paired|deferred)[[:space:]]+#[0-9]+([^A-Za-z0-9_]|$)/) return 1
  if (line !~ /^Mobile parity:[[:space:]]*web-only[[:space:]]*\(.*\)/) return 0
  sub(/^[^(]*\(/, "", line)
  sub(/\)[^)]*$/, "", line)
  gsub(/[[:space:][:punct:]]/, "", line)
  return line != ""
}

# #2971 The sweep facts of the Allowed files value (every form scope_line reads): sweep_files, sweep_folder, sweep_platforms.
function note_sweep(value,    n, i, toks, t, lt, seen) {
  gsub(/[`"\047]/, " ", value)
  n = split(value, toks, /[[:space:],]+/)
  for (i = 1; i <= n; i++) {
    t = toks[i]
    gsub(/^[-([]+|[].;:)]+$/, "", t)
    if (t ~ /^\*\*.+\*\*$/) t = substr(t, 3, length(t) - 4)
    sub(/^\.\//, "", t)
    if (t !~ /\/|[^.]\.[A-Za-z0-9]+$/ || t in seen) continue
    seen[t] = 1
    if (t ~ /(^|\/)changelog\.d\// || t ~ /(^|\/)tests?\// || t ~ /\.(test|spec)\.|_test\.|_spec\./) continue
    sweep_files++
    if (t ~ /\/$|[*{]/) sweep_folder = t
    lt = tolower(t)
    if (lt ~ /(^|\/)ios\/|\.swift$/) sweep_platforms["ios"] = 1
    else if (lt ~ /(^|\/)android\/|\.kt$/) sweep_platforms["android"] = 1
    else if (lt ~ /(^|\/)web\/|\.tsx$/) sweep_platforms["web"] = 1
  }
}

# #2971 A sweep names its one pattern in one sentence of two words or more.
function sweep_sentence(v) {
  gsub(/[*_`]/, "", v)
  gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
  if (v !~ /[^[:space:]][[:space:]]+[^[:space:]]/ || tolower(v) ~ /^(tbd|todo|none|n\/a|pending)([^a-z]|$)/) return 0
  return v !~ /[.!?;][[:space:]]+[A-Z]/
}

# #2434 Sets broad_root (first catch-all directory named) and guarded (a script, parser, guard or auth path).
# #2714 Sets sales_work (a UI or wording path).
function note_paths(value,    n, i, toks, t, norm) {
  n = split(value, toks, /[[:space:],]+/)
  for (i = 1; i <= n; i++) {
    t = toks[i]
    while (t != "" && index("-*([\"\047`", substr(t, 1, 1)) > 0) t = substr(t, 2)
    while (t != "" && index(".,;:)]\"\047`", substr(t, length(t), 1)) > 0) t = substr(t, 1, length(t) - 1)
    sub(/^\.\//, "", t)
    norm = t
    sub(/\/(\*\*?(\/\*)?)?$/, "", norm)
    # A bare "script" is prose; "script/" or "script/**" is the directory.
    if (broad_root == "" && t != "script" && (norm == "changelog.d" || norm == "web/src/actions" || norm == "web/src/lib" || norm == "script")) broad_root = t
    if (index(t, "/") == 0 && t !~ /[^.]\.[^.]/) continue
    if (guarded_path(t)) guarded = 1
    if (sales_path(t)) sales_work = 1
  }
}

# #2434 A path-like entry is guarded when, lower-cased, it has a script/ or bin/ segment, a segment starting check-,
# or a segment or name part (split on / _ . -) equal to auth, oauth, security, parser, parsers, guard or guards.
function guarded_path(t,    lt, parts, np, k) {
  lt = tolower(t)
  if (lt ~ /(^|\/)(script|bin)\// || lt ~ /(^|\/)check-/) return 1
  np = split(lt, parts, /[\/_.-]/)
  for (k = 1; k <= np; k++) if (parts[k] ~ /^(o?auth|security|parsers?|guards?)$/) return 1
  return 0
}

# #2369 How many different decision scripts the Allowed files value names, by file name.
function decision_scripts(value,    n, i, toks, t, seen, count) {
  n = split(value, toks, /[^A-Za-z0-9_.-]+/)
  count = 0
  for (i = 1; i <= n; i++) {
    t = toks[i]
    sub(/\.+$/, "", t)
    if (t ~ /^(fleet-watch\.py|worker-startup\.sh|worker-placement\.py|usage-gate\.py|pr-review\.sh)$/ && !(t in seen)) {
      seen[t] = 1
      count++
    }
  }
  return count
}

# #3133 Flag ad-hoc scratch paths directly under $HOME outside ~/.cache/agent-team/ and ~/.claude/state/screenshots/.
function harvest_adhoc_scratch(line,    rest, tok, rel, rstart, rlen) {
  if (sec == "Out of scope" || sec == "Context" || sec == "Allowed" || line ~ /^(\*\*)?Allowed files:/) return
  if (line ~ /^\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/ ||
      line ~ /^[[:space:]]*-[[:space:]]+\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/ ||
      line ~ /^Leave alone:/) return
  rest = line
  while (match(rest, /(~|\$HOME|\$\{HOME\}|\/(Users|home)\/[^\/[:space:]`"\047),;=<>]+)\/[^[:space:]`"\047),;=<>]+/)) {
    rstart = RSTART
    rlen = RLENGTH
    tok = substr(rest, rstart, rlen)
    rest = substr(rest, rstart + rlen)
    while (tok != "" && index(".,;:)]*", substr(tok, length(tok), 1)) > 0) tok = substr(tok, 1, length(tok) - 1)
    rel = tok
    if (rel ~ /^~\//) sub(/^~\//, "", rel)
    else if (rel ~ /^\$HOME\//) sub(/^\$HOME\//, "", rel)
    else if (rel ~ /^\$\{HOME\}\//) sub(/^\$\{HOME\}\//, "", rel)
    else sub(/^\/(Users|home)\/[^\/]+\//, "", rel)
    if (rel == "" || rel == ".cache/agent-team" || rel ~ /^\.cache\/agent-team\//) continue
    if (rel == ".claude/state/screenshots" || rel ~ /^\.claude\/state\/screenshots\//) continue
    if (rel ~ /^orca\/briefs(\/|$)/ ||
        rel ~ /^\.r[0-9]+-/ ||
        rel ~ /^\.?qa-/ ||
        rel ~ /^\.?muggle-/ ||
        rel ~ /^\.local\/state\/(qa-|muggle-|tmp-|scratch-|briefs(\/|$)|[0-9]+-)/ ||
        rel ~ /^\.claude\/state\/(qa-|muggle-|tmp-|scratch-|briefs(\/|$)|[0-9]+-)/ ||
        rel ~ /^\.cursor\/chrome-/ ||
        rel ~ /^\.[A-Za-z0-9_-]*-profile(\/|$)/ ||
        rel ~ /^(tmp|scratch|briefs|qa|muggle)(\/|$)/ ||
        rel ~ /^\.?[A-Za-z0-9_-]*-scratch(\/|$)/) {
      if (!(tok in adhoc_scratch)) {
        adhoc_scratch[tok] = 1
        adhoc_scratch_order[++n_adhoc_scratch] = tok
      }
    }
  }
}

# #2277 Step 3: "files", "none" or "empty".
function allowed_verdict(value,    n, toks, i, t, first) {
  n = split(value, toks, /[[:space:],]+/)
  first = ""
  for (i = 1; i <= n; i++) {
    t = toks[i]
    while (t != "" && index("-*([\"\047`", substr(t, 1, 1)) > 0) t = substr(t, 2)
    while (t != "" && index(".,;:)]\"\047`", substr(t, length(t), 1)) > 0) t = substr(t, 1, length(t) - 1)
    if (t == "") continue
    if (first == "") first = t
    if (tolower(t) == "n/a") continue
    if (index(t, "/") > 0 || t ~ /[^.]\.[^.]/) return "files"
  }
  return (tolower(first) == "none") ? "none" : "empty"
}

function note_search(cmd,    key) {
  key = cmd
  gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
  sub(/[.;]+$/, "", key)
  gsub(/[[:space:]]+/, " ", key)
  if (key ~ /^git grep[[:space:]]+[^[:space:]]/) searches[key] = 1
  else if (key ~ /^(grep|rg)[[:space:]]+[^[:space:]]/) searches[key] = 1
}

function harvest_searches(line,    rest, chunk, bare) {
  if (sec == "Out of scope") return
  rest = line
  while (match(rest, /`[^`]+`/)) {
    chunk = substr(rest, RSTART + 1, RLENGTH - 2)
    note_search(chunk)
    rest = substr(rest, RSTART + RLENGTH)
  }
  if (index(line, "`") > 0) return
  bare = line
  sub(/^[[:space:]]*(-|\*)[[:space:]]+/, "", bare)
  sub(/^\[[ xX]\][[:space:]]+/, "", bare)
  note_search(bare)
}

{
  sub(/\r$/, "")
  if ($0 ~ /^[[:space:]]*```/) in_fence = !in_fence
  else if (!in_fence) scope_line($0)
  harvest_searches($0)
  harvest_installers($0)
  harvest_adhoc_scratch($0)
  if ($0 ~ /^(\*\*)?Allowed files:(\*\*)?/) {
    rest = $0
    sub(/^(\*\*)?Allowed files:(\*\*)?/, "", rest)
    note_allowed(rest)
  } else if (sec == "Allowed" && $0 !~ /Decision owner:/) {
    note_allowed($0)
  }
  if (sec != "Out of scope" && sec != "Context") {
    low = tolower($0)
    if (low ~ /(^|[^a-z0-9_-])xcodebuild([^a-z0-9_-]|$)/ || index(low, "build-and-test.sh") > 0 || low ~ /ios[[:space:]]+unit[[:space:]]+tests?([^a-z]|$)/ || low ~ /simulator[[:space:]]+screenshots?([^a-z]|$)/) ios_work = 1
  }
  if (tolower($0) ~ /^simulator:[[:space:]]*(yes|no)([^a-z0-9_]|$)/) has_simulator = 1
  if (sec != "Out of scope") {
    if (index($0, "390x844") > 0) has_phone = 1
    if ($0 ~ /^[[:space:]]*([-*][[:space:]]+)?(\*\*)?Side effects:(\*\*)?[[:space:]]*[^[:space:]]/) has_side_effects = 1
    if ($0 ~ /^[[:space:]]*([-*][[:space:]]+)?(\*\*)?Tests:(\*\*)?[[:space:]]/) {
      rest = $0
      sub(/^[[:space:]]*([-*][[:space:]]+)?(\*\*)?Tests:(\*\*)?/, "", rest)
      if (tolower(rest) ~ /[^[:space:],`]*(test|spec)[^[:space:],`]*\.[A-Za-z0-9]+/) has_tests = 1
    }
  }
  if (sec != "Out of scope") {
    prose = $0
    gsub(/`[^`]*`/, " ", prose)
    low = tolower(prose)
    if (low ~ /(^|[^a-z])builder([^a-z]|$)/) saw_builder = 1
    if (low ~ /(^|[^a-z])verifier([^a-z]|$)/) saw_verifier = 1
  }
  if ($0 ~ /https?:\/\/[^[:space:]]*#issuecomment-[0-9]+/) has_verdict_url = 1
  if (index($0, "Verdict") > 0) has_verdict_word = 1
  if ($0 ~ /post-verdict\.sh/ || $0 ~ /Verdict: (PASS|FAIL)[^[:space:]]* head=/) has_verdict_format = 1
}
/^Type:/ {
  type_count++
  brief_type = $0
  sub(/^Type:[[:space:]]*/, "", brief_type)
  sub(/[[:space:]]+$/, "", brief_type)
  next
}
/(Refs|Closes|Fixes|Resolves):?[[:space:]]+[A-Za-z0-9_.\/-]*#[0-9]+/ {
  has_refs = 1
}
/^(\*\*)?Size:(\*\*)?[[:space:]]*L([^A-Za-z0-9_]|$)/ {
  size_l = 1
}
/^(\*\*)?Size:(\*\*)?[[:space:]]*M([^A-Za-z0-9_]|$)/ {
  size_m = 1
}
/^(\*\*)?Size:(\*\*)?[[:space:]]*S([^A-Za-z0-9_]|$)/ {
  size_s = 1
}
# Bold labels from the triage Agent Brief template: **Acceptance criteria:**, **Out of scope:**.
/^\*\*[^*]+:\*\*/ {
  if ($0 ~ /^\*\*Acceptance( criteria)?:\*\*/) sec = "Acceptance"
  else if ($0 ~ /^\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/) sec = "Out of scope"
  else sec = ""
  rest = $0
  sub(/^\*\*[^*]+:\*\*/, "", rest)
  if (sec == "Out of scope" && rest ~ /[^[:space:]]/) has_out_of_scope = 1
  next
}
/^[[:space:]]*-[[:space:]]+\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/ {
  rest = $0
  sub(/^[[:space:]]*-[[:space:]]+\*\*[^*]+:\*\*/, "", rest)
  if (rest ~ /[^[:space:]]/) has_out_of_scope = 1
  next
}
/^Leave alone:[[:space:]]*[^[:space:]]/ {
  has_out_of_scope = 1
  next
}
/^## / {
  if ($0 ~ /^## Acceptance( criteria)?([[:space:]]|$)/) sec = "Acceptance"
  else if ($0 ~ /^## (Out of scope|Non-goals|Scope)([[:space:]]|$)/) sec = "Out of scope"
  else if ($0 ~ /^## Verify([[:space:]]|$)/) sec = "Verify"
  else if ($0 ~ /^## Allowed files([[:space:]]|$)/) sec = "Allowed"
  else if ($0 ~ /^## (Problem|Why|Background|Context|Evidence|Source|Owner decision)/) sec = "Context"
  else sec = ""
  next
}
sec == "Acceptance" && /^[[:space:]]*(- |[0-9]+[.)] )/ {
  line = $0
  sub(/^[[:space:]]*([0-9]+[.)] |- )(\[\][[:space:]]*|\[[[:space:]]\][[:space:]]*)?/, "", line)
  if (line ~ /[^[:space:]]/) has_acceptance = 1
  if (index($0, "Self-check") > 0) has_self_check = 1
  if (tolower(line) ~ /negative|failure|fails|failing|reject|refus|invalid|malformed|error|denied|denies|non-?zero|exits? [1-9]|missing/) has_negative = 1
}
sec == "Out of scope" && /[^[:space:]]/ {
  has_out_of_scope = 1
}
sec == "Verify" && /[^[:space:]]/ {
  has_verify = 1
  if ($0 ~ /checks-local\.sh/) has_checks_local = 1
  if (verify_cmd != "" && index($0, verify_cmd) > 0) has_verify_cmd = 1
  if (dotfiles_ok == 1 && $0 ~ /(~|\$HOME|\$[{]HOME[}])\/dotfiles\/script\/checks-local\.sh/) has_verify_cmd = 1
  if ($0 ~ /GitHub Checks are green/) github_green = 1
  if ($0 ~ /(^|[^A-Za-z0-9_-])bun[[:space:]]+test([^A-Za-z0-9_-]|$)/ && $0 !~ /--(isolate|parallel)/) bun_test_plain = 1
}
/^Role: qa-sdet([^[:alnum:]-]|$)/ { qa_sdet = 1 }
END {
  rc = 0
  nsearch = 0
  for (s in searches) nsearch++
  if (need_refs == 1 && !has_refs) { print "brief-lint: missing Refs"; rc = 1 }
  if ((role_word == "qa-sdet" || role_word ~ /^fullstack-dev/) && ios_work && !has_simulator) { print "brief-lint: iOS simulator work needs a Simulator: line; add Simulator: yes or Simulator: no"; rc = 1 }
  if (!has_acceptance) { print "brief-lint: missing Acceptance"; rc = 1 }
  if (!has_out_of_scope) { print "brief-lint: missing Out of scope"; rc = 1 }
  if (!has_verify) { print "brief-lint: missing Verify"; rc = 1 }
  if (verify_cmd != "") {
    if (has_verify && !has_verify_cmd && !(qa_sdet && github_green)) { print "brief-lint: Verify must run " verify_cmd (dotfiles_ok == 1 ? " (or bash ~/dotfiles/script/checks-local.sh)" : ""); rc = 1 }
  } else if (need_checks_local == 1 && has_verify && !has_checks_local && !(qa_sdet && github_green)) {
    print "brief-lint: Verify must run script/checks-local.sh (in a repo without it: bash ~/dotfiles/script/checks-local.sh)"; rc = 1
  }
  kind = brief_type
  if (type_count != 1 || kind == "") kind = "build"
  if (kind == "rule/guide change") kind = "rule/guide"
  exempt = (role_word == "qa-sdet" || role_word == "release-manager" || role_word == "architect-pm")
  verdict = has_allowed ? allowed_verdict(allow_value) : "empty"
  none_ok = (kind == "verify" || (kind == "build" && exempt))
  if (verdict == "empty" || (verdict == "none" && !none_ok)) { print "brief-lint: missing Allowed files"; rc = 1 }
  if (match(allow_value, /[^[:space:],`"\047]*[{][^{}]*(,|[.][.])[^{}]*[}][^[:space:],`"\047]*/)) { print "brief-lint: Allowed files uses shell brace expansion (" substr(allow_value, RSTART, RLENGTH) "); list each explicit path on its own line"; rc = 1 }
  if (kind == "build" && !exempt && !grill_filled) { print "brief-lint: missing Grill approved"; rc = 1 }
  if (kind == "build" && !exempt && !canned_brief) {
    note_paths(allow_value)
    if (broad_root != "") { print "brief-lint: missing narrow Allowed files (" broad_root " is a whole directory; name files or a subfolder, such as changelog.d/<issue>-<slug>.md)"; rc = 1 }
    if (guarded && !has_negative) { print "brief-lint: missing negative-path Acceptance item (a script, parser, guard or auth change states what it rejects or how it fails)"; rc = 1 }
    if (nfiles > 8 && !nsweep) print "brief-lint: warning: Allowed files names " nfiles " non-test files; more than 8 is usually two units, so slice it" > "/dev/stderr"
  }
  nl = split(labels, label_list, /[[:space:]]*,[[:space:]]*/)
  for (i = 1; i <= nl; i++) has_label[label_list[i]] = 1
  if (nsweep && kind != "verify" && !canned_brief) {
    note_sweep(allow_value)
    if (!size_m || size_s || size_l || ("size:S" in has_label) || ("size:L" in has_label)) { print "brief-lint: a Sweep: brief must declare Size: M on its own line, never S or L"; rc = 1 }
    if (sweep_files > 15) { print "brief-lint: a Sweep: brief names " sweep_files " non-test files; the cap is 15 files and 150 changed lines, so split it"; rc = 1 }
    if (sweep_folder != "") { print "brief-lint: a Sweep: brief names each swept file, not a folder or glob (" sweep_folder ")"; rc = 1 }
    if (!sweep_guard) { print "brief-lint: a Sweep: brief needs a guard test covering the swept files (a Tests: line naming the test file)"; rc = 1 }
    nplatforms = 0
    nrepos = 0
    for (s in sweep_platforms) nplatforms++
    for (s in sweep_repos) nrepos++
    if (nplatforms > 1 || nrepos > 1) { print "brief-lint: a Sweep: brief covers one platform in one repo; file one brief per platform"; rc = 1 }
    if (nsweep > 1 || !sweep_sentence(sweep_value)) { print "brief-lint: the Sweep: line must name its one pattern in a single sentence"; rc = 1 }
  }
  sales_scope = (need_refs == 1 || (("ready-for-agent" in has_label) && (("role:dev" in has_label) || ("role:growth" in has_label) || ("role:ux" in has_label))))
  if (sales_work && sales_scope && !has_sales) { print "brief-lint: UI/wording brief requires Sales review (add Sales reviewed: or UI-MOCKUP: PASS)"; rc = 1 }
  if (need_refs == 0 && !has_parity && store_admin_work(allow_value)) { print "brief-lint: Store Admin issue needs a Mobile parity: line (paired #<n>, deferred #<n> or web-only (<reason>))"; rc = 1 }
  if (("ready-for-agent" in has_label) && (("size:L" in has_label) || size_l)) {
    print "brief-lint: missing size:L slicing (size:L cannot be ready-for-agent; use needs-triage for architect-pm to slice it, or tracking)"; rc = 1
  }
  if (type_count > 1) {
    print "brief-lint: brief has more than one Type"; rc = 1
  } else if (type_count == 1 && brief_type != "build" && brief_type != "rework" && brief_type != "verify" && brief_type != "rule/guide" && brief_type != "rule/guide change") {
    print "brief-lint: unknown brief type"; rc = 1
  } else if (brief_type == "verify") {
    if (!has_verdict_format) { print "brief-lint: verify brief must name script/post-verdict.sh or the exact Verdict first line"; rc = 1 }
  } else if (brief_type == "rework") {
    if (!(has_verdict_url && has_verdict_word)) { print "brief-lint: rework brief must link the Verdict"; rc = 1 }
    if (!has_self_check) { print "brief-lint: rework brief must require a Self-check"; rc = 1 }
  } else if (brief_type == "rule/guide" || brief_type == "rule/guide change") {
    if (nsearch != 1 || !saw_builder || !saw_verifier) {
      print "brief-lint: rule/guide brief must name one search command for the builder and the verifier"; rc = 1
    }
  }
  for (i = 1; i <= n_adhoc_scratch; i++) {
    print "brief-lint: ad-hoc scratch path (" adhoc_scratch_order[i] ") outside ~/.cache/agent-team/ (use ~/.cache/agent-team/ subdirs briefs/, profiles/, screenshots/, qa/, tmp/ or ~/.claude/state/screenshots/)"
    rc = 1
  }
  for (i = 1; i <= ninstallers; i++) {
    b = installer_order[i]
    if (!supports_dry_run(b)) { print "brief-lint: " b " has no --dry-run, so a brief cannot run it; the owner runs it"; rc = 1 }
    else if (!installer_first_dry[b]) { print "brief-lint: the first run of " b " must use --dry-run"; rc = 1 }
  }
  if (ninstallers > 0 && !has_side_effects) { print "brief-lint: a brief that runs an installer needs a Side effects: line"; rc = 1 }
  is_builder = (type_count <= 1 && (brief_type == "" || brief_type == "build" || brief_type == "rework"))
  if (is_builder && ui_brief && !has_phone) { print "brief-lint: UI brief needs a 390x844 phone check step"; rc = 1 }
  if (type_count == 1 && brief_type == "build" && !has_tests) { print "brief-lint: build brief needs a Tests: line naming test files"; rc = 1 }
  if (bun_test_plain) print "brief-lint: warning: Verify runs bun test without --isolate or --parallel, so mock.module fakes leak between test files; add --isolate" > "/dev/stderr"
  if (size_s && nfiles > 3) print "brief-lint: warning: Size S brief names " nfiles " non-test files in Allowed files; size:S fits at most 3 plus tests and a changelog fragment (docs/agents/labels.md)" > "/dev/stderr"
  if (!has_decision_owner && decision_scripts(allow_value) >= 2) print "brief-lint: warning: Allowed files names 2 or more decision scripts and the brief has no Decision owner: line; one decision, one owner (architect-pm-work.md)" > "/dev/stderr"
  exit rc
}
' "$file" || lint_rc=$?

# #2518: xcodebuild test in Verify needs -only-testing:.
if grep -q xcodebuild "$file"; then
  xc_py=""
  for cand in "${PYTHON:-}" python3; do
    [ -n "$cand" ] && command -v "$cand" >/dev/null 2>&1 && "$cand" -c '' >/dev/null 2>&1 && { xc_py=$cand; break; }
  done
  if [ -z "$xc_py" ]; then
    echo "brief-lint: python3 is needed to check xcodebuild in Verify"; lint_rc=1
  else
    "$xc_py" - "$file" <<'PY' || lint_rc=1
import os, re, shlex, sys
VALUE_FLAGS = {'-scheme', '-project', '-workspace', '-configuration', '-destination', '-derivedDataPath',
               '-resultBundlePath', '-xcconfig', '-arch', '-sdk', '-toolchain', '-target', '-only-testing', '-skip-testing'}

def tokens(line):
    for text in (line, re.sub('[\'"]', '', line)):  # the second pass is for an apostrophe in prose
        lex = shlex.shlex(text, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        try:
            return list(lex)
        except ValueError:
            continue
    return []

def segments(toks):
    seg, skip = [], False
    for t in toks:
        if skip:
            skip = False
            continue
        if t and set(t) <= set('();<>|&'):
            if '<' in t or '>' in t:
                skip = not t.endswith('&')  # >file drops the target; >&1 leaves the fd number as a token
                continue
            if seg:
                yield seg
            seg = []
            continue
        seg.append(t)
    if seg:
        yield seg

def unscoped(seg):
    for i, t in enumerate(seg):
        if os.path.basename(t) != 'xcodebuild' or any(u.startswith('-only-testing:') for u in seg[i + 1:]):
            continue
        j = i + 1
        while j < len(seg):
            if seg[j] in VALUE_FLAGS:
                j += 2
                continue
            if seg[j] in ('test', 'test-without-building'):
                return True
            j += 1
    return False

lines, sec = [], False
with open(sys.argv[1], encoding='utf-8', errors='replace') as fh:
    for raw in fh:
        line = raw.rstrip('\r\n')
        if line.startswith('## '):
            sec = re.match(r'## Verify(\s|$)', line) is not None
            continue
        if re.match(r'\*\*[^*]+:\*\*', line):
            sec = False
            continue
        if sec and not line.lstrip().startswith('```'):
            lines.append(line.replace('`', '\n'))  # each inline code span is its own command
for line in re.sub(r'\\\n', ' ', '\n'.join(lines)).split('\n'):
    if 'xcodebuild' in line and any(unscoped(s) for s in segments(tokens(line))):
        print('brief-lint: Verify runs xcodebuild test without -only-testing:; scope it with -only-testing:<Target>/<Suite>')
        sys.exit(1)
PY
  fi
fi

# Warn when a builder brief lets the worker edit an owner gated path. Tokens split without globbing, \r stripped.
warn_owner_paths() {
  [ -r "$file" ] && [ -r "$lint_here/lib/protected-paths.sh" ] || return 0
  # shellcheck source=lib/protected-paths.sh
  . "$lint_here/lib/protected-paths.sh"
  local line sec="" body tok seen=" " btype="" warns=""
  set -f
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in Type:*) btype=${line#Type:}; btype=${btype//[[:space:]]/} ;; esac
    body=""
    case "$line" in
      "## Allowed files"*) sec=heading; continue ;;
      "## "*) sec="" ;;
      "**Allowed files:**"*) sec=inline; body=${line#"**Allowed files:**"} ;;
      "Allowed files:"*) sec=inline; body=${line#"Allowed files:"} ;;
      *) if [ -z "${line//[[:space:]]/}" ]; then [ "$sec" = heading ] || sec=""; elif [ -n "$sec" ]; then body=$line; fi ;;
    esac
    [ -n "$body" ] || continue
    body=${body//,/ }; body=${body//\`/ }; body=${body//\"/ }; body=${body//\'/ }
    for tok in $body; do
      tok=${tok#./}; tok=${tok%%[.;:)]}
      [ -n "$tok" ] || continue
      case "$seen" in *" $tok "*) continue ;; esac
      seen="$seen$tok "
      if owner_only_path "$tok" || protected_path "$tok"; then
        warns="${warns}brief-lint: warning: Allowed files names owner gated path $tok; the PR waits for the owner"$'\n'
      fi
    done
  done <"$file"
  set +f
  [ "$btype" = verify ] || printf '%s' "$warns"
}
warn_owner_paths
exit "$lint_rc"
