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
# #2714, #3182, #3291, #3682, on the same build briefs: an Allowed files entry that is a UI file (.tsx, a screen, component or view
# .swift or .kt, a web/src/app or components folder; tests and api/ do not count) needs "UX reviewed: Yes (...)",
# "UX reviewed: exempt (<reason>)" or "UI-MOCKUP: PASS"; when the brief also references a docs/intent/ path (in Refs,
# Context, Evidence, Allowed files, or other non-Out-of-scope lines), it strictly requires "UI-MOCKUP: PASS" (refusing
# "UX reviewed: exempt" bypass). A wording file (locales/, translation.json, marketing.json,
# .xcstrings, strings*.xml) needs "Sales reviewed: Yes (...bot:sales-agent...)", "Sales reviewed: Yes (...sales-marketing...)"
# (refusing pending, tbd, or negated lines) or "Sales reviewed: exempt (<reason>)".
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
# #3133, #3152: briefs outside Out of scope, Context and Allowed files cannot direct workers to ad-hoc scratch paths directly
# under $HOME (such as ~/.r4-*, ~/orca/briefs, ~/qa-*, ~/muggle-*, ~/.local/state/qa-*, ~/.cursor/chrome-*, or
# ~/.claude/state/<ad-hoc>, including legacy ~/.claude/state/screenshots/) outside ~/.cache/agent-team/.
# #3182 (R15-R17):
#   R15: Role: secops-finops briefs require Threat model:; all UI briefs require Mobile parity:; App UI files
#   (.tsx, UI .swift, UI .kt) require UI-MOCKUP: PASS or UX reviewed: (Sales reviewed: cannot bypass UI review);
#   non-sweep briefs mixing multiple platform test harnesses (Web, iOS, Android) fail closed.
#   R16: UI form-submit briefs require payload fields, inline error, and focus behavior in ## Acceptance;
#   ## Fix round briefs require fail-first tests and explicit Allowed files; briefs invoking agent-browser require
#   --session; unresolved template placeholders (<issue>, <pr>, <sha>) and /tmp/ scratch directives outside
#   Context/Out of scope fail closed; DELTA walk briefs exceeding scope cap emit a warning on stderr.
#   R17: a brief adding a new Store Admin route requires all 5 Store Admin route registry files in Allowed files;
#   when the target repo has .agents/brief-lint-extra.sh, brief-lint.sh runs it and fails closed on non-zero exit.
# #3291, #3639: wording/locale briefs (locales/, .xcstrings, strings*.xml, translation.json, marketing.json) require
#   "Sales reviewed: Yes (...bot:sales-agent...)" / "Sales reviewed: Yes (...sales-marketing...)" (refusing pending, tbd,
#   or negated lines such as "not sent to ...") or "Sales reviewed: exempt (<reason>)"; self-stamped lines such as
#   "Sales reviewed: owner ..." fail closed.
# #3678: on Type: build briefs (non-exempt, non-canned), Allowed files must list exact literal test file paths:
#   - refuses vague test placeholders (e.g. "Matching unit tests", "corresponding unit tests", "related tests"),
#   - refuses bare test directories and globs (e.g. __tests__/, ux-invariants/, script/tests/, __tests__/*.test.ts),
#   - validates ux-invariants/ filenames (ux-<issue>-<slug>.spec.ts) and refuses mismatched ux-<other>-*.spec.ts when
#     an issue number is known (--issue, BRIEF_LINT_ISSUE, or Refs) unless the file already exists in <target-repo-dir>
#     (warns on stderr when a valid ux-<N>-*.spec.ts is listed with no issue number passed),
#   - when <target-repo-dir> exists, checks direct co-located tests (sibling, __tests__/, tests/) for each existing
#     literal source file in Allowed files and fails with the exact missing path(s) unless listed in Allowed files or
#     explicitly excluded under Out of scope.
# Usage: brief-lint.sh [--issue-body] [--labels <csv>] [--issue <N>] [--repo <owner/repo|dir>] <file> [<target-repo-dir>]   (-h and --help print this line; an unreadable file exits 2)
set -euo pipefail

lint_rc=0
lint_here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
print_usage() { sed -n '/^# Usage:/{s/^# //p;q;}' "${BASH_SOURCE[0]}"; }
need_refs=1
labels=""
cli_issue=""
cli_repo=""
pos_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) print_usage; exit 0 ;;
    --issue-body) need_refs=0; shift ;;
    --labels)
      [ $# -ge 2 ] || { print_usage >&2; exit 2; }
      labels=$2
      shift 2
      ;;
    --issue)
      [ $# -ge 2 ] || { print_usage >&2; exit 2; }
      cli_issue=${2#\#}
      case "$cli_issue" in ''|*[!0-9]*) print_usage >&2; exit 2 ;; esac
      shift 2
      ;;
    --repo)
      [ $# -ge 2 ] || { print_usage >&2; exit 2; }
      cli_repo=$2
      shift 2
      ;;
    --) shift; while [ $# -gt 0 ]; do pos_args+=("$1"); shift; done ;;
    -*) print_usage >&2; exit 2 ;;
    *) pos_args+=("$1"); shift ;;
  esac
done

[ "${#pos_args[@]}" -ge 1 ] && [ "${#pos_args[@]}" -le 2 ] || { print_usage >&2; exit 2; }
file="${pos_args[0]}"
if [ ! -f "$file" ] || [ ! -r "$file" ]; then
  echo "brief-lint: cannot read $file" >&2
  exit 2
fi
repo_dir="${pos_args[1]:-}"
cli_repo_slug=""
if [ -n "$cli_repo" ]; then
  cli_repo_exp=${cli_repo/#\~/$HOME}
  if [ -d "$cli_repo_exp" ]; then
    [ -n "$repo_dir" ] || repo_dir=$cli_repo_exp
  else
    cli_repo_slug=$cli_repo
    [ -n "${BRIEF_LINT_REPO:-}" ] || BRIEF_LINT_REPO=$cli_repo
  fi
fi
[ -z "$repo_dir" ] || repo_dir=${repo_dir/#\~/$HOME}
if [ -z "$cli_issue" ] && [ -n "${BRIEF_LINT_ISSUE:-}" ]; then
  env_issue=${BRIEF_LINT_ISSUE#\#}
  case "$env_issue" in ''|*[!0-9]*) ;; *) cli_issue=$env_issue ;; esac
fi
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
    cfg_out=$("$py_bin" - "$file" "$repo_dir" "$cli_repo_slug" "${fleet_cfgs[@]}" <<'PY' 2>/dev/null || true
import json, os, re, subprocess, sys
brief_path, repo_dir, cli_slug, cfg_paths = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]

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

if not slug and cli_slug:
    slug = cli_slug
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
BEGIN {
  home_tmp = ENVIRON["HOME"]
  sub(/\/+$/, "", home_tmp)
  if (home_tmp !~ /^\/tmp\//) home_tmp = ""
}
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
    else {
      allow_value = allow_value " " line
      allow_lines[++n_allow_lines] = line
    }
  }
  if (line ~ /^## Allowed files/) {
    has_allowed = 1; allow_on = 1
  } else if (line ~ /^(\*\*Allowed files:\*\*|Allowed files:)/) {
    has_allowed = 1; allow_on = 1
    rest = line
    sub(/^(\*\*Allowed files:\*\*|Allowed files:)/, "", rest)
    allow_value = allow_value " " rest
    allow_lines[++n_allow_lines] = rest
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
  if (ui_mockup_pass_line(line)) has_ui_mockup_pass = 1
  if (ux_review_line(line)) has_ux_review = 1
  if (sales_only_line(line)) has_sales_review = 1
  if (parity_line(line)) has_parity = 1
  if (threat_model_line(line)) has_threat_model = 1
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

# #2714, #3182 (R15) App UI path vs wording path. Names keep their case, so LoginView.swift counts and ReviewService.swift does not.
function app_ui_path(t) {
  if (t ~ /(^|\/)(tests?|__tests__)(\/|$)/ || t ~ /\.(test|spec)\./) return 0
  if (t ~ /\.tsx$/) return 1
  if (t ~ /\.(swift|kt)$/ && (t ~ /Screen|Component|View/ || t ~ /(^|[^A-Za-z])(screen|component|view|ui)s?([^a-z]|$)/)) return 1
  # A folder entry, with or without a glob, can hold any UI file.
  return (t !~ /\.[A-Za-z0-9]+$/ && t !~ /\/api(\/|$)/ && t ~ /(^|\/)(web\/src\/app|components)(\/|$)/)
}

function wording_path(t) {
  if (t ~ /(^|\/)(tests?|__tests__)(\/|$)/ || t ~ /\.(test|spec)\./) return 0
  return (t ~ /(^|\/)locales(\/|$)/ || t ~ /(^|[\/}])(translation|marketing)\.json$/ || t ~ /\.xcstrings$/ || t ~ /(^|\/)strings[^\/]*\.xml$/)
}

# #2714, #2794, #3182 (R15), #3682 UI-MOCKUP: PASS vs UX review line.
function ui_mockup_pass_line(line) {
  gsub(/[*`]/, "", line)
  sub(/^[[:space:]]*(-[[:space:]]+)?/, "", line)
  return (line ~ /^UI-MOCKUP:[[:space:]]*PASS([[:space:].,;(]|$)/)
}

function ux_review_line(line,    v) {
  if (ui_mockup_pass_line(line)) return 1
  gsub(/[*`]/, "", line)
  sub(/^[[:space:]]*(-[[:space:]]+)?/, "", line)
  if (line !~ /^UX reviewed:/) return 0
  v = tolower(line)
  sub(/^ux reviewed:/, "", v)
  gsub(/[^a-z0-9]+/, " ", v)
  gsub(/^ | $/, "", v)
  return (v != "" && v != "exempt" && v !~ /^(no|not|none|n a|tbd|todo|pending)( |$)/)
}

# #3682 Detect docs/intent/ references outside Out of scope / Non-goals / Leave alone (and outside fences).
function harvest_intent_ref(line) {
  if (line !~ /(^|[^A-Za-z0-9_-])docs\/intent\//) return
  if (line ~ /^## (Out of scope|Non-goals)([[:space:]]|$)/) return
  if (line ~ /^\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/ ||
      line ~ /^[[:space:]]*-[[:space:]]+\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/ ||
      line ~ /^Leave alone:/) return
  if (oos_strict && line !~ /^(\*\*)?(Refs|Closes|Fixes|Resolves|Evidence|Context|Spec):?(\*\*)?[[:space:]]/) return
  intent_ref = 1
}

# #2714, #3182 (R15), #3291, #3639 Sales review line (valid for wording/locale files, never bypasses App UI review).
# Requires "Sales reviewed: Yes (...bot:sales-agent...)" / "Sales reviewed: Yes (...sales-marketing...)"
# without pending, placeholder, or negation wording, or "Sales reviewed: exempt (<reason>)".
# Rejects self-stamped lines such as "Sales reviewed: owner ...".
function sales_only_line(line,    raw, inner, rest, clean) {
  gsub(/[*`]/, "", line)
  sub(/^[[:space:]]*(-[[:space:]]+)?/, "", line)
  if (line !~ /^Sales reviewed:/) return 0
  raw = tolower(line)
  sub(/^sales reviewed:[[:space:]]*/, "", raw)
  sub(/[[:space:].;]+$/, "", raw)
  if (raw ~ /^yes[[:space:]]*\(.*\)/) {
    inner = raw
    sub(/^yes[[:space:]]*\(/, "", inner)
    sub(/\)[^)]*$/, "", inner)
    if (inner !~ /(^|[^a-z0-9_:-])(bot:sales-agent|sales-marketing)([^a-z0-9_:-]|$)/) return 0
    rest = raw
    sub(/^yes[[:space:]]*/, "", rest)
    if (rest ~ /(^|[^a-z0-9])(pending|tbd|todo|to-do|awaiting|waiting|unreviewed|unapproved|skipped|bypassed|not|never|cannot|can\047t|cant|couldn\047t|couldnt|didn\047t|didnt|don\047t|dont|hasn\047t|hasnt|haven\047t|havent|won\047t|wont)([^a-z0-9]|$)/) return 0
    if (rest ~ /(^|[^a-z0-9])n\/a([^a-z0-9]|$)/) return 0
    if (rest ~ /(^|[^a-z0-9])(no|without)[[:space:]]+(review|sales|bot:sales-agent|sales-marketing|sign-?off|approval|response|reply)([^a-z0-9]|$)/) return 0
    if (rest ~ /(^|[^a-z0-9])(needs?|requires?|missing|blocked)([[:space:]]+(on|by|from))?[[:space:]]+(review|sales|bot:sales-agent|sales-marketing)([^a-z0-9]|$)/) return 0
    if (rest ~ /(^|[^a-z0-9])(bot:sales-agent|sales-marketing|review)[[:space:]:,-]+(review[[:space:]]+)?(needed|required|missing)([^a-z0-9]|$)/) return 0
    return 1
  }
  if (raw ~ /^exempt[[:space:]]*\(.*\)/) {
    inner = raw
    sub(/^exempt[[:space:]]*\(/, "", inner)
    sub(/\)[^)]*$/, "", inner)
    clean = inner
    gsub(/[[:space:][:punct:]]/, "", clean)
    if (clean == "") return 0
    if (clean ~ /^(tbd|todo|pending|none|na)$/) return 0
    return 1
  }
  return 0
}

# #3182 (R15) Threat model line for Role: secops-finops briefs.
function threat_model_line(line,    v) {
  gsub(/[*`]/, "", line)
  sub(/^[[:space:]]*([-*][[:space:]]+)?/, "", line)
  if (line !~ /^Threat model:/) return 0
  v = tolower(line)
  sub(/^threat model:/, "", v)
  gsub(/[^a-z0-9]+/, " ", v)
  gsub(/^ | $/, "", v)
  return (v != "" && v !~ /^(tbd|todo|n a|pending)( |$)/)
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

# #2716, #3182 A Mobile parity line with an issue number, or a platform-only/n/a reason that is more than spaces and punctuation.
function parity_line(line) {
  gsub(/[*`]/, "", line)
  sub(/^[[:space:]]*(-[[:space:]]+)?/, "", line)
  if (line ~ /^Mobile parity:[[:space:]]*(paired|deferred)[[:space:]]+#[0-9]+([^A-Za-z0-9_]|$)/) return 1
  if (line !~ /^Mobile parity:[[:space:]]*(web-only|ios-only|android-only|n\/a)[[:space:]]*\(.*\)/) return 0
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

# #3678: literal test file detection, vague placeholder rejection, and bare test dir / ux-invariants checks.
function is_literal_test_file(t,    lt) {
  if (t == "" || t ~ /\/$/ || t ~ /[*?]/) return 0
  lt = tolower(t)
  if (lt ~ /\.(test|spec)\.[a-z0-9]+$/) return 1
  if (lt ~ /(_test|_spec)\.[a-z0-9]+$/) return 1
  if (lt ~ /(^|\/)test_[^\/]+\.py$/) return 1
  if (t ~ /(Tests?|UITests?)\.swift$/ || t ~ /(Test|Tests|UiTest|ComposeTest)\.kt$/) return 1
  if (lt ~ /(^|\/)(__tests__|tests?|e2e|uitests|uxinvariants|androidtest)\/[^\/]+\.[a-z0-9]+$/) return 1
  return 0
}

function check_vague_test_line(raw,    line, n, i, toks, t, has_lit, prose, trimmed, stripped) {
  trimmed = raw
  gsub(/^[[:space:]]+|[[:space:]]+$/, "", trimmed)
  if (trimmed == "") return
  line = trimmed
  sub(/^([-*]|[0-9]+[.)])[[:space:]]+/, "", line)
  sub(/^\[[ xX]\][[:space:]]+/, "", line)
  gsub(/[*`]/, "", line)
  n = split(line, toks, /[[:space:],]+/)
  has_lit = 0
  prose = ""
  for (i = 1; i <= n; i++) {
    t = toks[i]
    stripped = t
    while (stripped != "" && index("-*([\"\047`", substr(stripped, 1, 1)) > 0) stripped = substr(stripped, 2)
    while (stripped != "" && index(".,;:)]\"\047`", substr(stripped, length(stripped), 1)) > 0) stripped = substr(stripped, 1, length(stripped) - 1)
    sub(/^\.\//, "", stripped)
    if (is_literal_test_file(stripped)) has_lit = 1
    if (stripped != "" && (index(stripped, "/") > 0 || stripped ~ /[^.]\.[^.]/)) continue
    prose = (prose == "" ? t : prose " " t)
  }
  prose = tolower(prose)
  if (has_lit) {
    while (match(prose, /\([^)]*\)/)) {
      t = substr(prose, RSTART, RLENGTH)
      if (t ~ /^\([[:space:]]*(\+|plus|and|also|with)([^a-z]|$)/) {
        prose = substr(prose, 1, RSTART - 1) " " substr(t, 2, length(t) - 2) " " substr(prose, RSTART + RLENGTH)
      } else {
        prose = substr(prose, 1, RSTART - 1) " " substr(prose, RSTART + RLENGTH)
      }
    }
  }
  gsub(/[[:space:]]+/, " ", prose)
  gsub(/^ | $/, "", prose)
  if (prose == "") return
  if (prose ~ /(^|[^a-z])(matching|corresponding|related|associated|relevant|affected|existing|co-?located|sibling|appropriate|applicable|necessary|required|needed|other|any)[[:space:]]+((unit|integration|e2e|ux|ui|contract|regression|guard|invariant|component|api|mobile|web|ios|android|new|updated)[[:space:]\/&,-]+)*(tests?|specs?)([[:space:]]+files?)?([^a-z]|$)/ ||
      prose ~ /^(all[[:space:]]+)?((unit|integration|e2e|ux|ui|regression|contract|guard)[[:space:]\/&-]+)?(tests?|specs?)([[:space:]]+(files?|for|covering|under|in|as[[:space:]]+needed|if[[:space:]]+needed|to[[:space:]]+be[[:space:]]+added|tbd|etc\.?)([^a-z]|$)|$)/ ||
      prose ~ /(^|[^a-z])(tests?|specs?)([[:space:]]+files?)?[[:space:]]+(as[[:space:]]+needed|if[[:space:]]+needed|to[[:space:]]+be[[:space:]]+added|for[[:space:]]+(the[[:space:]]+)?(changed|modified|affected|above|new)[[:space:]]+files?)([^a-z]|$)/) {
    if (!(trimmed in vague_tests)) {
      vague_tests[trimmed] = 1
      vague_test_order[++n_vague_tests] = trimmed
    }
  }
}

function check_bare_test_path(t,    lt, fname) {
  lt = tolower(t)
  if (t ~ /\/$/ && (lt ~ /(^|\/)(__tests__|ux-invariants|tests?|e2e|uitests|uxinvariants|androidtest)\/$/ ||
                    lt ~ /(^|\/)(__tests__|ux-invariants|tests?|e2e)\// ||
                    t ~ /(^|\/)[A-Za-z0-9_-]*Tests\/$/)) {
    if (!(t in bare_test_dirs)) {
      bare_test_dirs[t] = 1
      bare_test_dir_order[++n_bare_test_dirs] = t
    }
    return
  }
  if (t !~ /\/$/ && lt ~ /\/(__tests__|ux-invariants|tests?|e2e|uitests|uxinvariants|androidtest)$/) {
    if (!(t in bare_test_dirs)) {
      bare_test_dirs[t] = 1
      bare_test_dir_order[++n_bare_test_dirs] = t
    }
    return
  }
  if (t ~ /[*?]/ && (lt ~ /(^|\/)(__tests__|ux-invariants|tests?|e2e|uitests|uxinvariants|androidtest)(\/|$)/ ||
                     lt ~ /\.(test|spec)\.|_test\.|_spec\.|test_[^\/]*\.py/)) {
    if (!(t in bare_test_dirs)) {
      bare_test_dirs[t] = 1
      bare_test_dir_order[++n_bare_test_dirs] = t
    }
    return
  }
  if (lt ~ /(^|\/)ux-invariants\/[^\/]+$/) {
    fname = t
    sub(/^.*\//, "", fname)
    if (fname !~ /\.[A-Za-z0-9]+$/) {
      if (!(t in bare_test_dirs)) {
        bare_test_dirs[t] = 1
        bare_test_dir_order[++n_bare_test_dirs] = t
      }
    } else if (tolower(fname) ~ /\.(ts|tsx|js|jsx)$/ && fname !~ /^ux-[1-9][0-9]*-[a-z0-9][a-z0-9-]*\.(spec|test)\.(ts|tsx|js|jsx)$/) {
      if (!(t in bad_ux_names)) {
        bad_ux_names[t] = 1
        bad_ux_name_order[++n_bad_ux_names] = t
      }
    }
  }
}

# #2434 Sets broad_root (first catch-all directory named) and guarded (a script, parser, guard or auth path).
# #2714, #3182 Sets app_ui_work (App UI paths) and wording_work (locale/marketing copy paths), and checks Store Admin routes.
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
    check_bare_test_path(t)
    if (guarded_path(t)) guarded = 1
    if (app_ui_path(t)) app_ui_work = 1
    if (wording_path(t)) wording_work = 1
    if (t ~ /(^|\/)web\/src\/app\/storeAdmin\/.*\(routes\)\/.*\/page\.tsx$/ && t !~ /\/components\//) {
      sa_route_pages[++n_sa_route_pages] = t
    }
    allowed_paths[t] = 1
  }
}

# #3182 (R17) Check whether all 5 Store Admin route registry files are in Allowed files when adding a new route.
function missing_sa_registry(    reg, nreg, k, miss) {
  nreg = split("web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/components/store-admin-breadcrumb.tsx" \
    " web/src/lib/platform-help/draft-page-help.ts" \
    " web/src/lib/platform-help/store-ai-page-context.ts" \
    " web/src/lib/platform-help/platform-faq-install.ts" \
    " web/src/lib/help-chat/help-chat-route-key.ts", reg, " ")
  miss = ""
  for (k = 1; k <= nreg; k++) {
    if (!(reg[k] in allowed_paths)) {
      miss = (miss == "" ? reg[k] : miss ", " reg[k])
    }
  }
  return miss
}

# #3203: allow worker-preamble.py injected kickoff lines referencing /.agents/skills/
# (or /.claude/agents/<role>.md under a temp HOME) without exempting real /tmp/ scratch directives.
function is_kickoff_tmp_line(line, tok) {
  if (index(tok, "/../") > 0) return 0
  if (line ~ /^Read \/tmp\/[^[:space:]]+\/\.agents\/skills\/[^[:space:]]+[[:space:]]+before anything else\.$/ ||
      line ~ /^-[[:space:]]+\/tmp\/[^[:space:]]+\/\.agents\/skills\/[^[:space:]]+$/) {
    return 1
  }
  if (home_tmp != "" && index(tok, home_tmp "/") == 1 &&
      line ~ /^-[[:space:]]+\/tmp\/[^[:space:]]+\/\.claude\/agents\/[A-Za-z0-9_-]+\.md$/) {
    return 1
  }
  return 0
}

# #3182 (R16) Refuse unresolved template placeholders (<issue>, <pr>, <sha>) and /tmp/ scratch directives outside Context/Out of scope.
function harvest_r16_hygiene(line,    rest, clean, tok, rstart, rlen) {
  if (sec == "Out of scope" || sec == "Context") return
  if (line ~ /^\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/ ||
      line ~ /^[[:space:]]*-[[:space:]]+\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/ ||
      line ~ /^Leave alone:/) return
  # Unresolved placeholders (<issue>, <pr>, <sha>) in plain text. Skip fenced blocks and inline code spans
  # (command patterns such as `gh issue edit <issue>` or `pr-review.sh <pr>`).
  if (!in_fence) {
    clean = line
    gsub(/`[^`]*`/, " ", clean)
    rest = tolower(clean)
    while (match(rest, /<(issue|pr|sha)>/)) {
      tok = substr(rest, RSTART, RLENGTH)
      rest = substr(rest, RSTART + RLENGTH)
      if (!(tok in unresolved_ph)) {
        unresolved_ph[tok] = 1
        unresolved_ph_order[++n_unresolved_ph] = tok
      }
    }
  }
  # /tmp/ scratch directives (skip Allowed files section).
  if (sec == "Allowed" || line ~ /^(\*\*)?Allowed files:/) return
  rest = line
  while (match(rest, /(^|[^A-Za-z0-9_.\-~}])\/tmp\/[^[:space:]`"\047),;=<>]+/)) {
    rstart = RSTART
    rlen = RLENGTH
    tok = substr(rest, rstart, rlen)
    rest = substr(rest, rstart + rlen)
    sub(/^[^\/]+/, "", tok)
    while (tok != "" && index(".,;:)]*", substr(tok, length(tok), 1)) > 0) tok = substr(tok, 1, length(tok) - 1)
    if (tok != "" && !is_kickoff_tmp_line(line, tok) && !(tok in tmp_scratch)) {
      tmp_scratch[tok] = 1
      tmp_scratch_order[++n_tmp_scratch] = tok
    }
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

# #3133, #3152 Flag ad-hoc scratch paths directly under $HOME outside ~/.cache/agent-team/ (including legacy ~/.claude/state/screenshots/).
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
    if (rel ~ /^orca\/briefs(\/|$)/ ||
        rel ~ /^\.r[0-9]+-/ ||
        rel ~ /^\.?qa-/ ||
        rel ~ /^\.?muggle-/ ||
        rel ~ /^\.local\/state\/(qa-|muggle-|tmp-|scratch-|briefs(\/|$)|[0-9]+-)/ ||
        rel ~ /^\.claude\/state\/(qa-|muggle-|tmp-|scratch-|briefs(\/|$)|screenshots(\/|$)|[0-9]+-)/ ||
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
  total_lines++
  if ($0 ~ /^[[:space:]]*```/) in_fence = !in_fence
  else if (!in_fence) {
    scope_line($0)
    harvest_intent_ref($0)
  }
  harvest_searches($0)
  harvest_installers($0)
  harvest_adhoc_scratch($0)
  harvest_r16_hygiene($0)
  if ($0 ~ /^(\*\*)?Allowed files:(\*\*)?/) {
    rest = $0
    sub(/^(\*\*)?Allowed files:(\*\*)?/, "", rest)
    note_allowed(rest)
    if (tolower(rest) ~ /(^|[^a-z])new([^a-z]|$)/) sa_route_new_hint = 1
  } else if (sec == "Allowed" && $0 !~ /Decision owner:/) {
    note_allowed($0)
    if (tolower($0) ~ /\(new\)/) sa_route_new_hint = 1
  }
  if (sec == "ThreatModel" && !in_fence) {
    v = tolower($0)
    gsub(/[^a-z0-9]+/, " ", v)
    gsub(/^ | $/, "", v)
    if (v != "" && v !~ /^(tbd|todo|n a|pending)( |$)/) has_threat_model = 1
  }
  if (sec == "FixRound") {
    fix_round_text = fix_round_text "\n" $0
  }
  if (sec != "Out of scope" && sec != "Context") {
    low = tolower($0)
    if (low ~ /(^|[^a-z0-9_-])xcodebuild([^a-z0-9_-]|$)/ || index(low, "build-and-test.sh") > 0 || low ~ /ios[[:space:]]+unit[[:space:]]+tests?([^a-z]|$)/ || low ~ /simulator[[:space:]]+screenshots?([^a-z]|$)/) ios_work = 1
    # R15(4): platform test harnesses.
    if (low ~ /(^|[^a-z0-9_-])(playwright|vitest|jest|cypress)([^a-z0-9_-]|$)/ || low ~ /(^|[^a-z0-9_-])bun[[:space:]]+(run[[:space:]]+)?test([^a-z0-9_-]|$)/ || low ~ /(^|[^a-z0-9_-])npm[[:space:]]+test([^a-z0-9_-]|$)/) harnesses["web"] = 1
    if (low ~ /(^|[^a-z0-9_-])(xcodebuild|xcuitest)([^a-z0-9_-]|$)/ || low ~ /(^|[^a-z0-9_-])swift[[:space:]]+test([^a-z0-9_-]|$)/ || index(low, "build-and-test.sh") > 0) harnesses["ios"] = 1
    if (low ~ /(^|[^a-z0-9_-])(gradlew|connectedandroidtest|testdebugunittest|espresso)([^a-z0-9_-]|$)/) harnesses["android"] = 1
    # R16(1): UI form-submit detection.
    if (sec != "Allowed" && $0 !~ /^(\*\*)?Allowed files:/) {
      if (low ~ /(form[[:space:]-]*submit|submit(s|ting|ted)?[[:space:]]+(the[[:space:]]+|a[[:space:]]+)?form|submitting[[:space:]]+to[[:space:]]|form[[:space:]]+submission|form[[:space:]]+validation|onsubmit|handlesubmit)/) form_submit_signal = 1
      if (low ~ /(^|[^a-z])form([^a-z]|$)/) saw_form_word = 1
      if (low ~ /(^|[^a-z])(submit|submits|submitting|payload|endpoint)([^a-z]|$)/) saw_submit_word = 1
      if (low ~ /(add|adding|new|create|creating)[[:space:]]+([a-z0-9_-]+[[:space:]]+){0,4}(route|page|screen)([^a-z]|$)/) sa_route_new_hint = 1
      # R16(3): agent-browser invocation requires --session.
      if ($0 !~ /^\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/ &&
          $0 !~ /^[[:space:]]*-[[:space:]]+\*\*(Out of scope|Non-goals|Allowed files \/ scope boundaries):\*\*/ &&
          $0 !~ /^Leave alone:/ &&
          $0 ~ /(^|[^A-Za-z0-9_.-])agent-browser([[:space:]`]|$)/ &&
          low !~ /(never|do not|don\047t|no)[[:space:]]+(use[[:space:]]+)?agent-browser/ &&
          $0 !~ /--session([[:space:]=`]|$)/) {
        missing_ab_session = 1
      }
    }
    # R16(5): DELTA walk scope cap signals.
    if (low ~ /(^|[^a-z])mode:[[:space:]]*delta([^a-z]|$)/ || low ~ /(^|[^a-z])delta[[:space:]]+walk([^a-z]|$)/) is_delta_walk = 1
    if (low ~ /^##+[[:space:]]*(walk[[:space:]]+)?unit[[:space:]]+[0-9a-z]/ || low ~ /^[[:space:]]*[-*][[:space:]]+(\*\*)?(walk[[:space:]]+)?unit[[:space:]]+[0-9a-z]/) delta_units++
    if (sec == "Screens" && $0 ~ /^[[:space:]]*([-*]|[0-9]+[.)])[[:space:]]+[^[:space:]]/) delta_screens++
    if (low ~ /(^|[^a-z])all[[:space:]]+(6|six)[[:space:]]+missions([^a-z]|$)/) delta_all_missions = 1
    mrest = $0
    while (match(mrest, /(^|[^A-Za-z0-9])M[1-6]([^A-Za-z0-9]|$)/)) {
      mtok = substr(mrest, RSTART, RLENGTH)
      mrest = substr(mrest, RSTART + RLENGTH)
      gsub(/[^M1-6]/, "", mtok)
      if (mtok != "") delta_missions[mtok] = 1
    }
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
  if (!in_fence) oos_strict = ($0 ~ /^\*\*(Out of scope|Non-goals):\*\*/) ? 1 : 0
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
  if (!in_fence) oos_strict = ($0 ~ /^## (Out of scope|Non-goals)([[:space:]]|$)/) ? 1 : 0
  if ($0 ~ /^## Acceptance( criteria)?([[:space:]]|$)/) sec = "Acceptance"
  else if ($0 ~ /^## (Out of scope|Non-goals|Scope)([[:space:]]|$)/) sec = "Out of scope"
  else if ($0 ~ /^## Verify([[:space:]]|$)/) sec = "Verify"
  else if ($0 ~ /^## Allowed files([[:space:]]|$)/) sec = "Allowed"
  else if ($0 ~ /^## (Problem|Why|Background|Context|Evidence|Source|Owner decision)/) sec = "Context"
  else if (tolower($0) ~ /^##[[:space:]]+fix[[:space:]]+round([[:space:]:]|$)/ && !in_fence) { sec = "FixRound"; has_fix_round = 1 }
  else if (tolower($0) ~ /^##[[:space:]]+threat[[:space:]]+model([[:space:]:]|$)/ && !in_fence) sec = "ThreatModel"
  else if (tolower($0) ~ /^##[[:space:]]+(changed[[:space:]]+)?screens([[:space:]:]|$)/ && !in_fence) sec = "Screens"
  else sec = ""
  next
}
sec == "Acceptance" {
  acc_text = acc_text "\n" $0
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
  kind = brief_type
  if (type_count != 1 || kind == "") kind = "build"
  if (kind == "rule/guide change") kind = "rule/guide"
  verifier_green_ok = ((qa_sdet || (role_word == "secops-finops" && kind == "verify")) && github_green)
  if (verify_cmd != "") {
    if (has_verify && !has_verify_cmd && !verifier_green_ok) { print "brief-lint: Verify must run " verify_cmd (dotfiles_ok == 1 ? " (or bash ~/dotfiles/script/checks-local.sh)" : ""); rc = 1 }
  } else if (need_checks_local == 1 && has_verify && !has_checks_local && !verifier_green_ok) {
    print "brief-lint: Verify must run script/checks-local.sh (in a repo without it: bash ~/dotfiles/script/checks-local.sh)"; rc = 1
  }
  exempt = (role_word == "qa-sdet" || role_word == "release-manager" || role_word == "architect-pm")
  verdict = has_allowed ? allowed_verdict(allow_value) : "empty"
  none_ok = (kind == "verify" || (kind == "build" && exempt))
  if (verdict == "empty" || (verdict == "none" && !none_ok)) { print "brief-lint: missing Allowed files"; rc = 1 }
  if (match(allow_value, /[^[:space:],`"\047]*[{][^{}]*(,|[.][.])[^{}]*[}][^[:space:],`"\047]*/)) { print "brief-lint: Allowed files uses shell brace expansion (" substr(allow_value, RSTART, RLENGTH) "); list each explicit path on its own line"; rc = 1 }
  if (kind == "build" && !exempt && !grill_filled) { print "brief-lint: missing Grill approved"; rc = 1 }
  if (kind == "build" && !exempt && !canned_brief) {
    note_paths(allow_value)
    if (allow_value ~ /(^|[^A-Za-z0-9_-])docs\/intent\//) intent_ref = 1
    for (i = 1; i <= n_allow_lines; i++) check_vague_test_line(allow_lines[i])
    if (broad_root != "") { print "brief-lint: missing narrow Allowed files (" broad_root " is a whole directory; name files or a subfolder, such as changelog.d/<issue>-<slug>.md)"; rc = 1 }
    for (i = 1; i <= n_vague_tests; i++) { print "brief-lint: Allowed files contains vague test placeholder (\"" vague_test_order[i] "\"); list exact literal test file paths"; rc = 1 }
    for (i = 1; i <= n_bare_test_dirs; i++) { print "brief-lint: Allowed files contains bare test directory or glob (" bare_test_dir_order[i] "); list exact literal test file paths (e.g. __tests__/<name>.test.ts or ux-invariants/ux-<issue>-<slug>.spec.ts)"; rc = 1 }
    for (i = 1; i <= n_bad_ux_names; i++) { print "brief-lint: Allowed files has malformed ux-invariants path (" bad_ux_name_order[i] "); use ux-<issue>-<slug>.spec.ts"; rc = 1 }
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
  # R15(1): Role: secops-finops briefs require Threat model: (verify briefs review one rather than writing one).
  if (role_word == "secops-finops" && kind != "verify" && !has_threat_model) {
    print "brief-lint: secops-finops brief requires a Threat model: line"; rc = 1
  }
  # R15(3), #3291, #3682: App UI files require UI-MOCKUP: PASS or UX reviewed: (Sales reviewed: cannot bypass UI review);
  # intent App UI build briefs (referencing docs/intent/) require UI-MOCKUP: PASS (refusing UX reviewed: exempt bypass);
  # wording/locale files require Sales reviewed: Yes (...bot:sales-agent...|...sales-marketing...) or Sales reviewed: exempt (<reason>).
  sales_scope = (need_refs == 1 || (("ready-for-agent" in has_label) && (("role:dev" in has_label) || ("role:growth" in has_label) || ("role:ux" in has_label))))
  if (app_ui_work && sales_scope) {
    if (intent_ref && !has_ui_mockup_pass) {
      print "brief-lint: intent App UI brief requires UI-MOCKUP: PASS (UX reviewed: exempt cannot bypass a new intent mockup)"; rc = 1
    } else if (!intent_ref && !has_ux_review) {
      print "brief-lint: App UI brief requires UI-MOCKUP: PASS or UX reviewed: exempt (<reason>) (Sales reviewed: does not satisfy UI review)"; rc = 1
    }
  }
  if (wording_work && sales_scope && !has_sales_review) {
    print "brief-lint: wording/locale brief must be reviewed by bot:sales-agent by default (add Sales reviewed: Yes (bot:sales-agent <date>) or Sales reviewed: exempt (<reason>))"; rc = 1
  }
  # R15(2): all UI briefs (not only storeAdmin) require Mobile parity:.
  if (kind == "build" && !exempt && !canned_brief && !has_parity) {
    if (app_ui_work) {
      print "brief-lint: UI brief needs a Mobile parity: line (paired #<n>, deferred #<n>, or web-only (<reason>))"; rc = 1
    } else if (need_refs == 0 && store_admin_work(allow_value)) {
      print "brief-lint: Store Admin issue needs a Mobile parity: line (paired #<n>, deferred #<n> or web-only (<reason>))"; rc = 1
    }
  }
  # R15(4): non-sweep briefs mixing multiple platform test harnesses fail closed.
  if (!nsweep && kind != "verify" && !exempt && !canned_brief) {
    nharnesses = 0
    hlist = ""
    if ("web" in harnesses) { nharnesses++; hlist = (hlist == "" ? "web" : hlist ", web") }
    if ("ios" in harnesses) { nharnesses++; hlist = (hlist == "" ? "ios" : hlist ", ios") }
    if ("android" in harnesses) { nharnesses++; hlist = (hlist == "" ? "android" : hlist ", android") }
    if (nharnesses > 1) {
      print "brief-lint: non-sweep brief mixes multiple platform test harnesses (" hlist "); split into one brief per platform"; rc = 1
    }
  }
  # R16(1): UI form-submit briefs require payload fields, inline error, and focus behavior in ## Acceptance.
  if (kind == "build" && !exempt && !canned_brief && (app_ui_work || ui_brief) && (form_submit_signal || (saw_form_word && saw_submit_word))) {
    acc_low = tolower(acc_text)
    miss_form = ""
    if (acc_low !~ /(payload|required[[:space:]]+fields?|server-required|request[[:space:]]+body)/) miss_form = (miss_form == "" ? "payload fields" : miss_form ", payload fields")
    if (acc_low !~ /(inline[[:space:]]+error|field[[:space:]-]+level[[:space:]]+error|inline[[:space:]]+validation|error[[:space:]]+(beside|under|next to|below))/) miss_form = (miss_form == "" ? "inline error" : miss_form ", inline error")
    if (acc_low !~ /(focus(es|ed|ing)?|autofocus|scroll[[:space:]]+to[[:space:]]+(the[[:space:]]+)?first[[:space:]]+invalid)/) miss_form = (miss_form == "" ? "focus behavior" : miss_form ", focus behavior")
    if (miss_form != "") {
      print "brief-lint: UI form-submit brief must specify " miss_form " in ## Acceptance"; rc = 1
    }
  }
  # R16(2): ## Fix round briefs require fail-first tests and explicit Allowed files.
  if (has_fix_round) {
    fr_low = tolower(fix_round_text "\n" acc_text)
    if (fr_low !~ /(fail[- ]first|failing[[:space:]]+test|red[- ]first|red[[:space:]]+test)/) {
      print "brief-lint: Fix round brief requires fail-first tests in ## Fix round"; rc = 1
    }
    if (verdict != "files") {
      print "brief-lint: Fix round brief requires explicit Allowed files"; rc = 1
    }
  }
  # R16(3): briefs invoking agent-browser require --session (canned fleet briefs paste raw failure receipts).
  if (missing_ab_session && !canned_brief) {
    print "brief-lint: brief invoking agent-browser requires --session <name>"; rc = 1
  }
  # R16(4): unresolved template placeholders (<issue>, <pr>, <sha>) and /tmp/ scratch directives.
  if (!canned_brief) {
    for (i = 1; i <= n_unresolved_ph; i++) {
      print "brief-lint: unresolved template placeholder (" unresolved_ph_order[i] ") in brief"; rc = 1
    }
    for (i = 1; i <= n_tmp_scratch; i++) {
      print "brief-lint: /tmp/ scratch directive (" tmp_scratch_order[i] ") outside Context/Out of scope (use ~/.cache/agent-team/tmp/ or <worktree>/.scratch/)"; rc = 1
    }
  }
  # R17: new Store Admin route requires all 5 Store Admin route registry files in Allowed files.
  if (n_sa_route_pages > 0 && !sa_route_new_hint && repo_root != "") {
    if ((getline _sa_chk < (repo_root "/web/src/lib/help-chat/help-chat-route-key.ts")) >= 0) {
      close(repo_root "/web/src/lib/help-chat/help-chat-route-key.ts")
      for (i = 1; i <= n_sa_route_pages; i++) {
        if ((getline _sa_pg < (repo_root "/" sa_route_pages[i])) < 0) sa_route_new_hint = 1
        else close(repo_root "/" sa_route_pages[i])
      }
    }
  }
  if (n_sa_route_pages > 0 && sa_route_new_hint) {
    sa_miss = missing_sa_registry()
    if (sa_miss != "") {
      print "brief-lint: new Store Admin route requires all 5 route registry files in Allowed files (missing: " sa_miss ")"; rc = 1
    }
  }
  # R16(5): warn when DELTA walk brief exceeds scope cap.
  if (is_delta_walk) {
    n_delta_missions = 0
    for (s in delta_missions) n_delta_missions++
    d_reasons = ""
    if (delta_units > 3) d_reasons = (d_reasons == "" ? delta_units " walk units (> 3)" : d_reasons ", " delta_units " walk units (> 3)")
    if (delta_screens > 5) d_reasons = (d_reasons == "" ? delta_screens " screens (> 5)" : d_reasons ", " delta_screens " screens (> 5)")
    if (delta_all_missions || n_delta_missions >= 4) d_reasons = (d_reasons == "" ? "too many missions for DELTA" : d_reasons ", too many missions for DELTA")
    if (total_lines > 120) d_reasons = (d_reasons == "" ? total_lines " lines (> 120)" : d_reasons ", " total_lines " lines (> 120)")
    if (d_reasons != "") {
      print "brief-lint: warning: DELTA walk brief exceeds scope cap (" d_reasons "); split into smaller walk units (<= 3 units, <= 5 screens, <= 120 lines)" > "/dev/stderr"
    }
  }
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
    print "brief-lint: ad-hoc scratch path (" adhoc_scratch_order[i] ") outside ~/.cache/agent-team/ (use ~/.cache/agent-team/ subdirs briefs/, profiles/, screenshots/, qa/, tmp/)"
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

# #3678: Check ux-invariants issue-number match and co-located test discovery when <repo_dir> exists or ux-invariants is named.
if { [ -n "$repo_dir" ] && [ -d "$repo_dir" ]; } || grep -qi 'ux-invariants' "$file"; then
  tp_py=""
  for cand in "${PYTHON:-}" python3; do
    [ -n "$cand" ] && command -v "$cand" >/dev/null 2>&1 && "$cand" -c '' >/dev/null 2>&1 && { tp_py=$cand; break; }
  done
  if [ -z "$tp_py" ]; then
    echo "brief-lint: python3 is needed to check co-located tests and UX scar paths"; lint_rc=1
  else
    "$tp_py" - "$file" "$repo_dir" "$cli_issue" <<'PY' || lint_rc=1
import os
import posixpath
import re
import sys

brief_path, repo_dir, cli_issue = sys.argv[1:4]
has_repo_dir = bool(repo_dir and os.path.isdir(repo_dir))
real_repo = os.path.abspath(repo_dir) if has_repo_dir else ""

REFS_RE = re.compile(r"(?:^|[^A-Za-z0-9_])(?:Refs|Closes|Fixes|Resolves):?\s+[A-Za-z0-9_./-]*#([0-9]+)(?![0-9])")
UX_SCAR_RE = re.compile(
    r"(?:^|/)ux-invariants/ux-([1-9][0-9]*)-[a-z0-9][a-z0-9-]*\.(?:spec|test)\.(?:ts|tsx|js|jsx)$",
    re.I,
)
UX_BASE_RE = re.compile(r"^ux-([1-9][0-9]*)-[a-z0-9][a-z0-9-]*\.(?:spec|test)\.(?:ts|tsx|js|jsx)$")
TEST_FILE_RE = re.compile(
    r"(\.(?:test|spec)\.[a-z0-9]+$)|((?:_test|_spec)\.[a-z0-9]+$)|((?:^|/)test_[^/]+\.py$)|"
    r"((?:^|/)(?:__tests__|tests?|e2e|uitests|uxinvariants|androidtest)/)",
    re.I,
)
NATIVE_TEST_RE = re.compile(r"(?:Tests?|UITests?)\.swift$|(?:Test|Tests|UiTest|ComposeTest)\.kt$")


def norm_tok(raw):
    t = raw.lstrip("-*([\"'`").rstrip(".,;:)]\"'`*")
    while t.startswith("./"):
        t = t[2:]
    return t


def extract_path_tokens(lines):
    out = []
    for line in lines:
        for raw in re.split(r"[\s,]+", line):
            t = norm_tok(raw)
            if not t or t.lower() == "n/a":
                continue
            if "/" in t or re.search(r"[^.]\.[^.]", t):
                out.append(t)
    return list(dict.fromkeys(out))


def safe_isfile(rel_path):
    if not has_repo_dir or not rel_path or rel_path.startswith("/"):
        return False
    full = os.path.abspath(os.path.join(real_repo, rel_path))
    if full != real_repo and not full.startswith(real_repo + os.sep):
        return False
    return os.path.isfile(full)


def is_test_file(rel_path):
    return bool(TEST_FILE_RE.search(rel_path) or NATIVE_TEST_RE.search(rel_path))


def colocated_candidates(rel_path):
    dir_part, base = posixpath.split(rel_path)
    stem, ext = posixpath.splitext(base)
    if not stem or not ext:
        return []
    ext_low = ext.lower()
    prefix = f"{dir_part}/" if dir_part else ""
    cands = []
    if ext_low in (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs"):
        for sub in ("", "__tests__/", "tests/"):
            for kind in ("test", "spec"):
                for e in (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs"):
                    cands.append(f"{prefix}{sub}{stem}.{kind}{e}")
    elif ext_low == ".py":
        stems = list(dict.fromkeys([stem, stem.replace("-", "_")]))
        for sub in ("", "tests/", "__tests__/"):
            for s in stems:
                cands.append(f"{prefix}{sub}test_{s}.py")
                cands.append(f"{prefix}{sub}{s}_test.py")
                cands.append(f"{prefix}{sub}{s}.test.py")
    elif ext_low in (".sh", ".bash", ".zsh"):
        for sub in ("", "tests/", "__tests__/"):
            cands.append(f"{prefix}{sub}{stem}.test.sh")
    elif ext_low == ".go":
        cands.append(f"{prefix}{stem}_test.go")
    elif ext_low == ".swift":
        cands.append(f"{prefix}{stem}Tests.swift")
        cands.append(f"{prefix}{stem}Test.swift")
        cands.append(f"{prefix}Tests/{stem}Tests.swift")
    elif ext_low == ".kt":
        cands.append(f"{prefix}{stem}Test.kt")
        cands.append(f"{prefix}{stem}Tests.kt")
    return list(dict.fromkeys(cands))


in_fence = False
sec = ""
allow_on = False
type_count = 0
brief_type = ""
role_seen = False
role_word = ""
canned_brief = False
UX_ANY_RE = re.compile(r"\bux-([1-9][0-9]*)-[a-z0-9][a-z0-9-]*\.(?:spec|test)\.(?:ts|tsx|js|jsx)\b")
allow_lines = []
oos_lines = []
refs_issues = []
brief_ux_nums = []

with open(brief_path, encoding="utf-8", errors="replace") as fh:
    for raw in fh:
        line = raw.rstrip("\r\n")
        if line.lstrip().startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence:
            continue

        if allow_on:
            if (
                line.startswith("#")
                or re.match(r"^(- )?(\*\*)?Sweep:", line)
                or re.match(r"^(- )?\*\*[^*]+:\*\*", line)
                or re.match(r"^[A-Z][A-Za-z -]*: ", line)
            ):
                allow_on = False
            else:
                allow_lines.append(line)

        if line.startswith("## Allowed files"):
            allow_on = True
        elif re.match(r"^(\*\*Allowed files:\*\*|Allowed files:)", line):
            allow_on = True
            allow_lines.append(re.sub(r"^(\*\*Allowed files:\*\*|Allowed files:)", "", line))

        if not role_seen and line.startswith("Role:"):
            role_seen = True
            rw = re.sub(r"^Role:\s*", "", line)
            role_word = re.sub(r"[ .,].*$", "", rw)

        m_grill = re.match(r"^(?:- )?(?:\*\*)?Grill approved:(?:\*\*)?(.*)$", line)
        if m_grill:
            gval = re.sub(r"[*_`]", "", m_grill.group(1)).strip().lower()
            if re.match(r"^(fleet-watch (head-checks fix|rework) of|main-red auto-file rule|red-gate auto-file rule)", gval):
                canned_brief = True

        if line.startswith("Type:"):
            type_count += 1
            brief_type = re.sub(r"^Type:\s*", "", line).strip()
            continue

        if line.startswith("## "):
            if re.match(r"^## (Out of scope|Non-goals)(\s|$)", line):
                sec = "Out of scope"
            elif re.match(r"^## (Problem|Why|Background|Context|Evidence|Source|Owner decision)", line):
                sec = "Context"
            else:
                sec = ""
            continue

        if re.match(r"^\*\*[^*]+:\*\*", line):
            if re.match(r"^\*\*(Out of scope|Non-goals):\*\*", line):
                sec = "Out of scope"
                oos_lines.append(re.sub(r"^\*\*[^*]+:\*\*", "", line))
            else:
                sec = ""
            continue

        if re.match(r"^\s*-\s+\*\*(Out of scope|Non-goals):\*\*", line):
            oos_lines.append(re.sub(r"^\s*-\s+\*\*[^*]+:\*\*", "", line))
            continue

        if re.match(r"^Leave alone:\s*\S", line):
            oos_lines.append(re.sub(r"^Leave alone:\s*", "", line))
            continue

        if sec == "Out of scope":
            oos_lines.append(line)

        if sec not in ("Out of scope", "Context"):
            for m in REFS_RE.finditer(line):
                num = m.group(1)
                if num not in refs_issues:
                    refs_issues.append(num)
            if not allow_on:
                for raw_tok in re.split(r"[\s,]+", line):
                    tok = norm_tok(raw_tok)
                    if not tok or (has_repo_dir and safe_isfile(tok)):
                        continue
                    m = UX_ANY_RE.search(tok)
                    if m and m.group(1) not in brief_ux_nums:
                        brief_ux_nums.append(m.group(1))

kind = brief_type if (type_count == 1 and brief_type) else "build"
if kind == "rule/guide change":
    kind = "rule/guide"
exempt = role_word in ("qa-sdet", "release-manager", "architect-pm")
if kind != "build" or exempt or canned_brief:
    sys.exit(0)

allowed_paths = extract_path_tokens(allow_lines)
allowed_set = set(allowed_paths)
oos_set = set(extract_path_tokens(oos_lines))
rc = 0

# 1. UX scar test issue-number check.
ux_entries = []
for path in allowed_paths:
    if UX_SCAR_RE.search(path):
        base = posixpath.basename(path)
        m = UX_BASE_RE.match(base)
        if not m:
            continue
        if has_repo_dir and safe_isfile(path):
            continue
        ux_entries.append((path, m.group(1)))

if ux_entries:
    if cli_issue:
        expected = {cli_issue}
        single_expected = cli_issue
    elif len(refs_issues) == 1:
        expected = {refs_issues[0]}
        single_expected = refs_issues[0]
    elif len(refs_issues) > 1:
        expected = set(refs_issues)
        single_expected = None
    else:
        expected = set()
        single_expected = None

    if expected:
        for path, ux_num in ux_entries:
            if ux_num not in expected:
                if single_expected:
                    print(
                        f"brief-lint: Allowed files names mismatched UX scar test {path} for issue #{single_expected} "
                        f"(expected ux-{single_expected}-<slug>.spec.ts)"
                    )
                else:
                    refs_str = ", ".join("#" + n for n in refs_issues)
                    print(f"brief-lint: Allowed files names mismatched UX scar test {path} (brief references {refs_str})")
                rc = 1
    else:
        distinct_nums = list(dict.fromkeys([num for _, num in ux_entries] + brief_ux_nums))
        if len(distinct_nums) > 1:
            nums_str = ", ".join(f"ux-{n}-*" for n in distinct_nums)
            print(
                f"brief-lint: Allowed files mixes multiple UX scar test issue numbers ({nums_str}) in one brief; "
                "pass --issue <N> or use one issue number"
            )
            rc = 1
        else:
            for path, _ in ux_entries:
                print(
                    f"brief-lint: warning: Allowed files names {path} with no issue number passed "
                    "(pass --issue <N> or Refs #<N> to verify ux-<issue>-<slug>.spec.ts)",
                    file=sys.stderr,
                )

# 2. Co-located test discovery on existing source files when <target-repo-dir> exists.
if has_repo_dir:
    for src in allowed_paths:
        if src.endswith("/") or any(ch in src for ch in "*?{}"):
            continue
        if is_test_file(src) or not safe_isfile(src):
            continue
        existing_tests = [c for c in colocated_candidates(src) if safe_isfile(c)]
        missing = [c for c in existing_tests if c not in allowed_set and c not in oos_set]
        if missing:
            print(
                f"brief-lint: missing co-located test(s) in Allowed files for {src}: {', '.join(missing)} "
                "(add to ## Allowed files or explicitly exclude under ## Out of scope)"
            )
            rc = 1

sys.exit(rc)
PY
  fi
fi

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

# #3668: Layer 3 dispatch backstop for --issue-body --labels ...ready-for-agent... (cross-provider Cause/Evidence + P3 gate).
if [ "$need_refs" -eq 0 ] && [ -n "$labels" ]; then
  norm_labels=",$(printf '%s' "$labels" | tr -d '[:space:]'),"
  case "$norm_labels" in
    *,ready-for-agent,*)
      intake_py_bin=""
      for cand in "${PYTHON:-}" python3; do
        [ -n "$cand" ] && command -v "$cand" >/dev/null 2>&1 && "$cand" -c '' >/dev/null 2>&1 && { intake_py_bin=$cand; break; }
      done
      intake_py="$lint_here/lib/issue_intake_gate.py"
      if [ ! -f "$intake_py" ] && [ -n "$intake_py_bin" ]; then
        real_lint_dir=$("$intake_py_bin" -c 'import os, sys; print(os.path.dirname(os.path.realpath(sys.argv[1])))' "${BASH_SOURCE[0]}" 2>/dev/null || true)
        [ -n "$real_lint_dir" ] && [ -f "$real_lint_dir/lib/issue_intake_gate.py" ] && intake_py="$real_lint_dir/lib/issue_intake_gate.py"
      fi
      if [ ! -f "$intake_py" ] || [ -z "$intake_py_bin" ]; then
        echo "brief-lint: issue_intake_gate.py could not run (missing validator or python3)"
        lint_rc=1
      else
        intake_args=(--lint-only --labels "$labels")
        if [ -n "${BRIEF_LINT_ISSUE_JSON:-}" ] && [ -f "${BRIEF_LINT_ISSUE_JSON}" ]; then
          intake_args+=(--issue-json "$BRIEF_LINT_ISSUE_JSON")
        else
          intake_args+=(--body-file "$file")
        fi
        [ -z "${BRIEF_LINT_REPO:-}" ] || intake_args+=(--repo "$BRIEF_LINT_REPO")
        [ -z "${BRIEF_LINT_ISSUE:-}" ] || intake_args+=(--issue "$BRIEF_LINT_ISSUE")
        [ -z "${BRIEF_LINT_ACTOR:-}" ] || intake_args+=(--actor "$BRIEF_LINT_ACTOR")
        "$intake_py_bin" "$intake_py" "${intake_args[@]}" || lint_rc=1
      fi
      ;;
  esac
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

# #3182 (R17): project-specific brief-lint hook (.agents/brief-lint-extra.sh) when present in target repo.
if [ -n "$repo_dir" ] && [ -f "$repo_dir/.agents/brief-lint-extra.sh" ] && [ -r "$repo_dir/.agents/brief-lint-extra.sh" ]; then
  BRIEF_LINT_ISSUE_BODY="$((1 - need_refs))" BRIEF_LINT_LABELS="$labels" \
    bash "$repo_dir/.agents/brief-lint-extra.sh" "$file" "$repo_dir" || lint_rc=1
fi

exit "$lint_rc"
