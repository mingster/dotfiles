#!/usr/bin/env bash
# The pr-body-gate check, run locally before a PR opens (#1676), so a builder fixes the body
# before review instead of at review time. Same rules as fleet-watch and ship.sh (script/pr-body-gate.py).
# Usage: check-pr-body.sh [--issue <n>] [--title "<PR title>"] [--repo <owner/name>] [--diff <file>] [--asked yes|no] [--repo-dir <dir>] [--branch <name>] <body file>
# --branch <name> (#2106): a <user>/issue-<N> branch needs Closes #<N> (or Closes <owner>/<repo>#<N>) in the body; any other branch is not checked. When omitted, reads the current branch of --repo-dir (#2741).
# Exit 0: the body may open. Exit 1: refused; the message names the missing section. Exit 2: usage.
# Required: ## Verification (or legacy ## Self-check) with a command and its output, a Builder: line, the issue closing
# line (Closes #<n> when --issue is given), and no unchecked Acceptance box. With --title it also runs
# check-pr-body-issues.sh (#1688): each issue number in the title must be closed or referred to in the body.
# Then each acceptance box of the linked issue needs its own ## Verification (or ## Self-check) list entry; a failed issue read refuses (#2334, #3213).
# --repo-dir <dir> names the target project checkout (default the current directory) for the diff and the Perf: rule.
# Readers: rule (#1882): --diff <file>, else the target checkout's diff from its merge base with origin/HEAD
# (or origin/main) to HEAD; outside a checkout the rule is off. --asked yes|no is passed on (no means the
# Decisions: rule applies).
# Mobile parity (#3308, #3636): when the target checkout has bin/check-mobile-parity.ts (or web/bin/check-mobile-parity.ts),
# bun is installed, and the merge-base..HEAD diff touches ios/, android/, web/src/app/api/mobile/v1/,
# web/src/app/storeAdmin/, or web/src/actions/storeAdmin/, runs it with --base <merge-base> --head HEAD --body <file>.
# When the checker file exists but bun, a merge base, or git diff is unavailable, prints one line on stderr without changing exit code.
# UX scar (#3463): when the target checkout is a git repo with a merge base, runs script/check-ux-scar.sh
# with --repo <repo root> --base <merge base> --head HEAD --title <title> (using --title, or the oldest
# commit subject since the merge base when --title is omitted).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
usage() { echo "usage: check-pr-body.sh [--issue <n>] [--title <PR title>] [--repo <owner/name>] [--diff <file>] [--asked yes|no] [--repo-dir <dir>] [--branch <name>] <body file>" >&2; exit 2; }

issue="" file="" title="" repo="" diff="" asked="" repo_dir=. branch="" base=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage ;;
    --issue) [ $# -ge 2 ] || usage; issue=$2; shift 2 ;;
    --title) [ $# -ge 2 ] || usage; title=$2; shift 2 ;;
    --repo) [ $# -ge 2 ] || usage; repo=$2; shift 2 ;;
    --diff) [ $# -ge 2 ] && [ -f "$2" ] || usage; diff=$2; shift 2 ;;
    --asked) [ $# -ge 2 ] || usage; asked=$2; shift 2 ;;
    --branch) [ $# -ge 2 ] || usage; branch=$2; shift 2 ;;
    --repo-dir) [ $# -ge 2 ] && [ -d "$2" ] || usage; repo_dir=$2; shift 2 ;;
    *) [ -z "$file" ] || usage; file=$1; shift ;;
  esac
done
[ -n "$file" ] && [ -f "$file" ] || usage
issue=${issue#\#}
case "$issue" in *[!0-9]*) usage ;; esac
case "$asked" in ""|yes|no) ;; *) usage ;; esac

if [ -z "$diff" ]; then
  base=$(git -C "$repo_dir" merge-base HEAD origin/HEAD 2>/dev/null || git -C "$repo_dir" merge-base HEAD origin/main 2>/dev/null) || base=""
  if [ -n "$base" ]; then
    diff=$(mktemp)
    trap 'rm -f "$diff"' EXIT
    git -C "$repo_dir" diff "$base" HEAD >"$diff"
  fi
fi

if [ -z "$branch" ]; then
  branch=$(git -C "$repo_dir" branch --show-current 2>/dev/null || true)
fi

if ! reason=$(python3 "$here/pr-body-gate.py" ${issue:+--issue "$issue"} ${diff:+--diff "$diff"} ${asked:+--asked "$asked"} ${branch:+--branch "$branch"} --repo-dir "$repo_dir" <"$file"); then
  echo "check-pr-body: refused: ${reason:-pr-body-gate failed}" >&2
  echo "Fix the PR body, then open the PR. Sections: closing line, Builder: line, ## Verification (or ## Self-check) with command and result, plus Readers:, Perf:, and Decisions: when required." >&2
  exit 1
fi
if [ -n "$title" ]; then
  bash "$here/check-pr-body-issues.sh" --title "$title" --body-file "$file" ${repo:+--repo "$repo"} || {
    echo "check-pr-body: refused: the body does not match the title's issues" >&2
    exit 1
  }
fi

repo_root=$(git -C "$repo_dir" rev-parse --show-toplevel 2>/dev/null || true)
merge_base=$base
if [ -n "$repo_root" ] && [ -z "$merge_base" ]; then
  merge_base=$(git -C "$repo_root" merge-base HEAD origin/HEAD 2>/dev/null || git -C "$repo_root" merge-base HEAD origin/main 2>/dev/null) || merge_base=""
fi

# Repo mobile-parity check (#3308): when the target checkout ships bin/check-mobile-parity.ts (or
# web/bin/check-mobile-parity.ts), bun is installed, and the branch diff touches mobile or Store Admin
# paths, validate the draft PR body with --base <merge-base> --head HEAD --body <abs_file>.
parity_cwd=""
if [ -n "$repo_root" ]; then
  if [ -f "$repo_root/bin/check-mobile-parity.ts" ]; then
    parity_cwd=$repo_root
  elif [ -f "$repo_root/web/bin/check-mobile-parity.ts" ]; then
    parity_cwd="$repo_root/web"
  fi
fi
if [ -n "$parity_cwd" ]; then
  if ! command -v bun >/dev/null 2>&1; then
    echo "check-pr-body: mobile parity check skipped: bun is not installed" >&2
  elif [ -z "$merge_base" ]; then
    echo "check-pr-body: mobile parity check skipped: no merge base with origin/HEAD or origin/main" >&2
  elif ! parity_changed=$(git -C "$repo_root" diff --name-only "$merge_base" HEAD 2>/dev/null); then
    echo "check-pr-body: mobile parity check skipped: git diff failed" >&2
  else
    parity_touched=0
    while IFS= read -r changed_path; do
      case "$changed_path" in
        ios/*|android/*|web/src/app/api/mobile/v1/*|web/src/app/storeAdmin/*|web/src/actions/storeAdmin/*)
          parity_touched=1
          ;;
      esac
    done <<<"$parity_changed"
    if [ "$parity_touched" -eq 1 ]; then
      abs_file="$(cd "$(dirname -- "$file")" && pwd)/$(basename -- "$file")"
      if ! parity_out=$(cd "$parity_cwd" && bun bin/check-mobile-parity.ts --base "$merge_base" --head HEAD --body "$abs_file" 2>&1); then
        if [ -n "$parity_out" ]; then
          echo "check-pr-body: refused: mobile parity check failed:" >&2
          printf '%s\n' "$parity_out" >&2
        else
          echo "check-pr-body: refused: mobile parity check failed" >&2
        fi
        exit 1
      fi
    fi
  fi
fi

# UX scar check (#3463): run R22 locally before the PR opens so builders see missing scar tests
# before head-checks.sh runs. Without --title, use the oldest commit subject since the merge base so
# a later fix: commit on a feat branch does not turn the PR into a bugfix.
if [ -n "$repo_root" ] && [ -n "$merge_base" ] && [ -f "$here/check-ux-scar.sh" ]; then
  ux_title=$title
  if [ -z "$ux_title" ]; then
    ux_title=$(git -C "$repo_root" log --reverse --format=%s "${merge_base}..HEAD" 2>/dev/null | sed -n '1p') || ux_title=""
  fi
  if ! ux_scar_out=$(bash "$here/check-ux-scar.sh" --repo "$repo_root" --base "$merge_base" --head HEAD --title "$ux_title" 2>&1); then
    if [ -n "$ux_scar_out" ]; then
      echo "check-pr-body: refused: UX scar check failed:" >&2
      printf '%s\n' "$ux_scar_out" >&2
    else
      echo "check-pr-body: refused: UX scar check failed" >&2
    fi
    exit 1
  fi
fi

# Linked issue acceptance (#2334): each "- [ ]" box under the issue's ## Acceptance needs its own
# ## Self-check list entry holding the box's first 4 words. --issue names the issue, else the first
# closes/fixes/resolves/refs directive in the body; with neither there is nothing to check.
# "directive <body>" prints "<n> <owner/repo or nothing>"; "match <body> <n>" reads the issue from $ISSUE_BODY.
IFS= read -r -d '' acceptance_py <<'PY' || true
import os, re, sys

FENCE = re.compile(r'^\s*```')
DIRECTIVE = re.compile(r'(?i)\b(?:closes|closed|close|fixes|fixed|fix|resolves|resolved|resolve|refs)\s+'
                       r'(?:([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+))?#([0-9]+)\b')
BOX = re.compile(r'^\s*[-*]\s+\[[ xX]\]\s+(.+)')
ITEM = re.compile(r'^[ \t]?(?:[-*]|\d+[.)])\s+(?:\[[ xX]\]\s+)?(.+)')
STRIP = '.,:;!?()[]{}"\'`*_'


def section(text, heading):
    """Lines of the first section whose ## heading matches, as (line, in_fence) pairs."""
    out, inside, fence = [], False, False
    for line in text.splitlines():
        if not fence and line.startswith('## '):
            if inside:
                break
            inside = bool(heading.match(line))
            continue
        if FENCE.match(line):
            fence = not fence
            continue
        if inside:
            out.append((line, fence))
    return out


def tokens(text):
    return [t for t in (w.strip(STRIP).lower() for w in text.split()) if t]


def entries(body):
    found = []
    for pat in (re.compile(r'^##\s+verification\b', re.I), re.compile(r'^##\s+self-check\b', re.I)):
        cur = None
        for line, fence in section(body, pat):
            if fence:
                if cur is not None:
                    cur.append(line)
                continue
            m = ITEM.match(line)
            if m:
                cur = [m.group(1)]
                found.append(cur)
            elif cur is not None and line.strip() and (line.startswith('  ') or line.startswith('\t')):
                cur.append(line)
            else:
                cur = None
    return [('\n'.join(e), tokens(' '.join(e))) for e in found]


def contains(seq, key):
    return any(seq[i:i + len(key)] == key for i in range(len(seq) - len(key) + 1))


def load_gate(here):
    import importlib.util
    spec = importlib.util.spec_from_file_location('pr_body_gate', os.path.join(here, 'pr-body-gate.py'))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def main():
    mode, body = sys.argv[1], open(sys.argv[2]).read()
    if mode == 'directive':
        m = DIRECTIVE.search(body)
        if m:
            print(m.group(2), m.group(1) or '')
        return 0
    n, issue = sys.argv[3], os.environ.get('ISSUE_BODY', '')
    heading = re.compile(r'^##\s+acceptance(\s+criteria)?\s*$', re.I)
    boxes = [m.group(1).strip() for line, fence in section(issue, heading) if not fence
             for m in [BOX.match(line)] if m]
    keys = [tokens(b)[:4] for b in boxes]
    ents = entries(body)
    owner = {}  # entry index -> box index

    def assign(b, seen):
        for e, (_raw, toks) in enumerate(ents):
            if e in seen or not contains(toks, keys[b]):
                continue
            seen.add(e)
            if e not in owner or assign(owner[e], seen):
                owner[e] = b
                return True
        return False

    missing = [boxes[b] for b in range(len(boxes)) if keys[b] and not assign(b, set())]
    if missing:
        print(f'check-pr-body: refused: ## Verification (or ## Self-check) has no entry for these acceptance lines of #{n}:', file=sys.stderr)
        for box in missing:
            print(f'  - {box}', file=sys.stderr)
        return 1
    gate = load_gate(sys.argv[4])
    box_to_entry = {b: e for e, b in owner.items()}
    unproved = [boxes[b] for b in range(len(boxes)) if b in box_to_entry and not gate.self_check_entry_has_proof(ents[box_to_entry[b]][0])]
    if unproved:
        print(f'check-pr-body: refused: ## Verification (or ## Self-check) entries for acceptance lines of #{n} must include command/output or n/a: <reason>:', file=sys.stderr)
        for box in unproved:
            print(f'  - {box}', file=sys.stderr)
        return 1
    return 0


sys.exit(main())
PY
link=""
[ -n "$issue" ] || link=$(python3 -c "$acceptance_py" directive "$file")
n=${issue:-${link%% *}}
[ -n "$n" ] || exit 0
link_repo=""
[ -n "$issue" ] || link_repo=${link#* }
api_repo=${repo:-${link_repo:-"{owner}/{repo}"}}
issue_body=$(cd "$repo_dir" && gh api "repos/${api_repo}/issues/$n" --jq '.body // ""') || {
  echo "check-pr-body: refused: cannot read issue #$n (gh api failed)" >&2
  exit 1
}
ISSUE_BODY=$issue_body python3 -c "$acceptance_py" match "$file" "$n" "$here" || exit 1
exit 0
