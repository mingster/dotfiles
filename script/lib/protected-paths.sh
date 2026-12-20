# shellcheck shell=bash disable=SC2154
# Shared protected-path, Owner-approved trailer, and Countersign checks for ship.sh.
# Expects caller to provide: $files (JSON array of filenames), $diff (PR diff text), $info (PR JSON with .comments, .baseRefOid),
# $head (40-hex SHA), field(), refuse(), die(), and verdict_carry().

owner_only_path() { # <path>
  case "$1" in
    .claude/hooks/*|.claude/settings.json|bin/owner-approve.sh|*.rules|templates/agent-team/.claude/hooks/*|templates/agent-team/.claude/settings.json|script/lib/protected-paths.sh|script/agent-hooks/guard.sh) return 0 ;;
  esac
  return 1
}

# Pre go-live waiver date: config key go_live_date (ship.config.example.json merged with ship.local.json),
# else $SHIP_GO_LIVE_DATE, else 2026-12-07. Today is read in Asia/Taipei; $SHIP_TODAY overrides it for tests.
go_live_date() {
  local dir=${ship_dir:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)} d=""
  if [ -f "$dir/ship.config.example.json" ]; then
    d=$(python3 "$dir/apply-local-overlay.py" "$dir/ship.config.example.json" "$dir/ship.local.json" 2>/dev/null \
      | jq -r '.go_live_date // empty' 2>/dev/null) || d=""
  fi
  printf '%s\n' "${d:-${SHIP_GO_LIVE_DATE:-2026-12-07}}"
}

# The newest unedited Verdict PASS with a recorded agent and model must come from another model family than the Builder line.
# The same-family-different-model tag does not count here.
waiver_families_differ() {
  local dir=${ship_dir:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)} line v_agent v_model b_agent b_model vf bf
  line=$(jq -r '[.comments[]? | select((.includesCreatedEdit // false | not) and (.isMinimized // false | not)) | (.body // "" | split("\n")[0])
      | select(test("^Verdict: (PASS\\+NOTES|PASS) head=[0-9a-f]{40} verifier=[a-zA-Z0-9_-]+ author=[a-zA-Z0-9_-]+ agent=[A-Za-z0-9._-]+ model=[A-Za-z0-9._:-]+$"))] | last // empty' <<<"$info")
  [[ "$line" =~ agent=([A-Za-z0-9._-]+)\ model=([A-Za-z0-9._:-]+)$ ]] || return 1
  v_agent=${BASH_REMATCH[1]} v_model=${BASH_REMATCH[2]}
  line=$(grep -E '^Builder: agent=[A-Za-z0-9._-]+ model=[A-Za-z0-9._:-]+[[:space:]]*$' <<<"$(jq -r '.body // ""' <<<"$info")" | tail -n 1) || true
  [[ "$line" =~ ^Builder:\ agent=([A-Za-z0-9._-]+)\ model=([A-Za-z0-9._:-]+) ]] || return 1
  b_agent=${BASH_REMATCH[1]} b_model=${BASH_REMATCH[2]}
  vf=$(python3 "$dir/usage-gate.py" family --agent "$v_agent" --model "$v_model" 2>/dev/null) || return 1
  bf=$(python3 "$dir/usage-gate.py" family --agent "$b_agent" --model "$b_model" 2>/dev/null) || return 1
  [ -n "$vf" ] && [ "$vf" != unknown ] && [ -n "$bf" ] && [ "$vf" != "$bf" ]
}

# A cold Review: PASS (newest Review at the head) and a Verdict PASS both name the head.
waiver_review_and_verdict() {
  jq -e --arg h "$head" '
    [.comments[]? | select((.includesCreatedEdit // false | not) and (.isMinimized // false | not)) | (.body // "" | split("\n")[0])] as $l
    | ($l | map(select(test("^Review: (PASS|FAIL) head=" + $h + "( main=[0-9a-f]{40})?($| )")) | capture("^Review: (?<r>PASS|FAIL)").r) | last) == "PASS"
      and ($l | any(.[]; test("^Verdict: (PASS|PASS\\+NOTES) head=" + $h + " ")))' <<<"$info" >/dev/null
}

# Before go_live_date an owner-only path passes when Review PASS and Verdict PASS cover the head, the verifier is
# another model family, and every commit touching these paths has a non-empty Owner-approved value.
owner_waiver_applies() { # <path>...
  local date today base_sha ancestor
  date=$(go_live_date)
  today=${SHIP_TODAY:-$(TZ=Asia/Taipei date +%F)}
  [[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
  [[ "$today" < "$date" ]] || return 1
  waiver_review_and_verdict || return 1
  waiver_families_differ || return 1
  base_sha=$(field .baseRefOid)
  ensure_commit_in_store "$head" && ensure_commit_in_store "$base_sha" || return 1
  ancestor=$(git merge-base "$base_sha" "$head" 2>/dev/null) || return 1
  load_owner_receipts owner "$ancestor..$head" "$@" || return 1
  { [ "$owner_receipt_count" -gt 0 ] && [ -z "$owner_receipt_missing" ]; } || return 1
  echo "ship: owner-only path waived until $date (pre go-live rule)" >&2
}

check_owner_only_paths() {
  local f owner_paths=()
  while IFS= read -r f; do
    if owner_only_path "$f"; then
      [ "$f" != bin/owner-approve.sh ] || refuse "PR touches $f, which waits for the owner through Elon"
      owner_paths+=("$f")
    fi
  done < <(jq -r '.[]' <<<"$files")
  if [ "${#owner_paths[@]}" -gt 0 ] && ! owner_waiver_applies "${owner_paths[@]}"; then
    refuse "PR touches ${owner_paths[0]}, which waits for the owner through Elon"
  fi
  intent_acceptance_receipt
}

# True for a path that waits for the owner or an owner receipt: hooks, settings, rules, intents.
# Role files, model-routing.md and docs/agents/ merge on a passing Verdict (owner decision 2026-11-28).
protected_path() { # <path>
  case "$1" in
    .claude/hooks/*|*/.claude/hooks/*|.claude/settings.json|bin/owner-approve.sh|*.rules|docs/intent/*|script/lib/protected-paths.sh) return 0 ;;
  esac
  return 1
}

# %(trailers) puts each value on its own line, so %x1e ends the commit and keeps those lines together.
# owner_receipt_missing is the first sha with no Owner-approved value that counts, and owner_receipt_reason
# says why when a cited intent failed. In owner mode a value in the intent form never counts (hooks,
# settings, rules and intent acceptance keep the owner's own trailer). In intent mode it counts only when
# the cited intent covers the commit's files (intent_receipt_covers); a failing one refuses the commit.
load_owner_receipts() { # <owner|intent> <rev-range> <path>...
  local mode=$1 range=$2 raw record sha values v approved why
  shift 2
  owner_receipt_count=0
  owner_receipt_missing=""
  owner_receipt_reason=""
  raw=$(git log --format='%H%x1f%(trailers:key=Owner-approved,valueonly)%x1e' "$range" -- "$@" 2>/dev/null) || return 1
  while IFS= read -r -d $'\x1e' record || [ -n "$record" ]; do
    sha=${record%%$'\x1f'*}
    sha=${sha//[[:space:]]/}
    [ -n "$sha" ] || continue
    values=${record#*$'\x1f'}
    owner_receipt_count=$((owner_receipt_count + 1))
    approved=false why=""
    while IFS= read -r v; do
      v=$(printf '%s' "$v" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
      [ -n "$v" ] || continue
      if [[ "$v" =~ $intent_trailer_re ]]; then
        [ "$mode" = intent ] || continue
        if why=$(intent_receipt_covers "$sha" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "$@"); then
          approved=true
        else
          break
        fi
      else
        approved=true
      fi
    done <<<"$values"
    [ -z "$why" ] || approved=false
    if [ "$approved" = false ] && [ -z "$owner_receipt_missing" ]; then
      owner_receipt_missing=$sha
      owner_receipt_reason=$why
    fi
  done <<<"$raw"
}

# Owner-approved: intent <owner/repo>#<pr> accepted <YYYY-MM-DD> cites the merged PR that added an accepted intent.md.
intent_trailer_re='^intent ([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)#([0-9]+) accepted ([0-9]{4}-[0-9]{2}-[0-9]{2})$'

# The cited repo's default branch, never this PR's head, so a PR cannot widen its own Owner steps.
cited_repo_file() { # <owner/repo> <path>
  local out
  out=$(gh api -H "Accept: application/vnd.github.raw+json" "repos/$1/contents/$2" 2>/dev/null) || return 1
  printf '%s\n' "$out"
}

# Passes when the cited PR is merged, its intent.md says Accepted <date>, and every gated file the
# commit touches is a backticked path under "## Owner steps" in the spec.md beside that intent.
# Otherwise prints the reason and fails.
intent_receipt_covers() { # <sha> <owner/repo> <pr> <date> <path>...
  local sha=$1 r=$2 n=$3 d=$4 pr_json intent spec steps f
  shift 4
  pr_json=$(gh pr view "$n" --repo "$r" --json state,files 2>/dev/null) || { echo "cannot read $r#$n"; return 1; }
  [ "$(jq -r '.state // empty' <<<"$pr_json")" = MERGED ] || { echo "$r#$n is not merged"; return 1; }
  intent=$(jq -r '[.files[]?.path | select(test("(^|/)intent\\.md$"))][0] // empty' <<<"$pr_json")
  [ -n "$intent" ] || { echo "$r#$n adds no intent.md"; return 1; }
  grep -Eq "^Status:.*Accepted ${d}([^0-9]|$)" <<<"$(cited_repo_file "$r" "$intent")" \
    || { echo "$intent in $r is not Accepted $d"; return 1; }
  spec=${intent%intent.md}spec.md
  # shellcheck disable=SC2016 # the backticks are literal Markdown
  steps=$(cited_repo_file "$r" "$spec" | awk '/^## /{on=($0 ~ /^## Owner steps[[:space:]]*$/); next} on' | grep -o '`[^`]*`' | tr -d '`') || true
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    grep -Fxq -- "$f" <<<"$steps" || { echo "$f is not listed under Owner steps in $spec of $r"; return 1; }
  done < <(git diff-tree --no-commit-id --name-only -r --root "$sha" -- "$@")
}

ensure_commit_in_store() { # <sha>
  local sha=$1
  [ -n "$sha" ] || return 1
  git cat-file -e "$sha^{commit}" 2>/dev/null && return 0
  git fetch origin "$sha" >&2 2>/dev/null && git cat-file -e "$sha^{commit}" 2>/dev/null && return 0
  if [ -n "${pr:-}" ]; then
    git fetch origin "pull/$pr/head" >&2 2>/dev/null && git cat-file -e "$sha^{commit}" 2>/dev/null && return 0
  fi
  git fetch origin main >&2 2>/dev/null && git cat-file -e "$sha^{commit}" 2>/dev/null && return 0
  return 1
}

# An intent that the diff marks Accepted passes only when every commit in the PR range that
# touches that file carries an Owner-approved value with a non-whitespace character.
intent_acceptance_receipt() {
  local accepted f ancestor base_sha
  accepted=$(awk '/^\+\+\+ /{intent = ($2 ~ /^b\/docs\/intent\//); path = substr($2, 3)} intent && /^\+Status:.*Accepted/ && !(path in s){s[path]=1; print path}' <<<"$diff")
  [ -n "$accepted" ] || return 0
  local msg="PR accepts an intent under docs/intent/ without an Owner-approved: trailer on every commit that touches it; the owner adds the trailer once they have accepted it"
  base_sha=$(field .baseRefOid)
  ensure_commit_in_store "$head" || die "cannot read head $head for intent acceptance receipt"
  ensure_commit_in_store "$base_sha" || die "cannot read base $base_sha for intent acceptance receipt"
  ancestor=$(git merge-base "$base_sha" "$head" 2>/dev/null) || die "cannot find merge base for intent acceptance receipt"
  while IFS= read -r f; do
    load_owner_receipts owner "$ancestor..$head" "$f" || die "cannot list commits for intent acceptance receipt"
    [ "$owner_receipt_count" -gt 0 ] || refuse "$msg"
    [ -z "$owner_receipt_missing" ] || refuse "$msg"
  done <<<"$accepted"
}

countersigned() { # <head>
  jq -e --arg prefix "Countersign: Elon head=$1 reason=" \
    'any(.comments[].body; startswith($prefix) and (.[($prefix|length):] | test("[^[:space:]]") and (startswith("supersedes ") | not)))' <<<"$info" >/dev/null
}

check_countersign_gate() {
  local f gate_lines triggers candidate_head countersign_ok
  triggers=$(awk '/^\+[^+]/ && /\.skip\(|\.only\(|test\.todo([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_.])xit\(|eslint-disable|biome-ignore|@ts-ignore|@ts-expect-error/ {print}' <<<"$diff")
  while IFS= read -r f; do
    case "$f" in
      .agents/head-checks.conf|*/.agents/head-checks.conf|script/ship.sh|*/script/ship.sh)
        gate_lines=$(awk -v path="$f" '/^\+\+\+ / {active=($0 == "+++ b/" path)} active && /^[+-]/ && !/^\+\+\+ / && !/^--- / {print path ":" $0}' <<<"$diff")
        triggers="${triggers}${triggers:+$'\n'}${gate_lines:-gate definition changed: $f}" ;;
    esac
  done < <(jq -r '.[]' <<<"$files")
  if [ -n "$triggers" ]; then
    if [ "${PROTECTED_PATHS_QUIET_TRIGGERS:-0}" != 1 ]; then
      echo "ship: countersign triggers:" >&2
      printf '%s\n' "$triggers" >&2
    fi
    if ! countersigned "$head"; then
      countersign_ok=false
      while IFS= read -r candidate_head; do
        [ "$candidate_head" != "$head" ] || continue
        [ "${main_fetched:-false}" = true ] || { git fetch origin main >&2 || die "cannot fetch main to carry a countersign"; main_fetched=true; }
        if countersigned "$candidate_head" && verdict_carry "$candidate_head" "$head"; then countersign_ok=true; break; fi
      done < <(jq -r '.comments[].body | split("\n")[0] | capture("^Countersign: Elon head=(?<h>[0-9a-f]{40}) reason=").h?' <<<"$info" | awk '!seen[$0]++')
      [ "$countersign_ok" = true ] || refuse "missing Countersign: Elon for current head or clean merge of main"
    fi
  fi
}

# True for a path subject to asymmetric monotonic protection (Phase 1A #2759):
# tightening thresholds or adding guards passes normal review; loosening thresholds,
# lowering floors/rate limits, or deleting guards/assertions requires Owner-approved:.
monotonic_guarded_path() { # <path>
  case "$1" in
    script/check-pipeline-sla.py|*/script/check-pipeline-sla.py|\
    script/check-pipeline-regression.sh|*/script/check-pipeline-regression.sh|\
    script/tests/check-ci-perf-guards.test.sh|*/script/tests/check-ci-perf-guards.test.sh|\
    script/team-audit.sh|*/script/team-audit.sh|\
    .agents/ratchets.json|*/.agents/ratchets.json) return 0 ;;
  esac
  return 1
}

# Print one "<path>\t<reason>" line for each loosening or deletion detected in $diff
# across monotonic-guarded paths. Pure tightening, new guards, comment edits, and
# unrelated refactors produce no output.
monotonic_guard_violations() { # reads $diff
  [ -n "${diff:-}" ] || return 0
  local py_script base_sha="" head_sha="${head:-}"
  if declare -F field >/dev/null 2>&1; then
    base_sha=$(field .baseRefOid 2>/dev/null || true)
  fi
  IFS= read -r -d '' py_script <<'PY' || true
import ast
import collections
import json
import math
import operator
import os
import re
import subprocess
import sys
import warnings

diff_text = sys.stdin.read()
base_sha = os.environ.get("MONO_BASE_SHA", "")
head_sha = os.environ.get("MONO_HEAD_SHA", "")

GUARDED_SUFFIXES = (
    "script/check-pipeline-sla.py",
    "script/check-pipeline-regression.sh",
    "script/tests/check-ci-perf-guards.test.sh",
    "script/team-audit.sh",
    ".agents/ratchets.json",
)

def is_guarded(path):
    return any(path == s or path.endswith("/" + s) for s in GUARDED_SUFFIXES)

def clean_diff_path(raw):
    text = raw.strip().split("\t", 1)[0]
    if text == "/dev/null":
        return "/dev/null"
    if text.startswith("a/") or text.startswith("b/"):
        return text[2:]
    return text

THRESHOLD_KEY_RE = re.compile(
    r"(?:sla|max|min|floor|ceil|ceiling|cap|budget|limit|threshold|timeout|duration|"
    r"minutes?|seconds?|latency|rate|pct|percent|ratio|coverage|bounce|rework|"
    r"retr(?:y|ies)|words?|size_[sml]|p(?:50|75|90|95|99)|target|baseline|deadline|"
    r"ttl|grace|elapsed|supply|at_least)",
    re.I,
)
CEILING_RE = re.compile(
    r"(?:max|ceil|ceiling|cap|budget|timeout|sla|duration|minutes?|seconds?|latency|"
    r"bounce|fail_rate|error_rate|threshold|rework|word_budget|elapsed)",
    re.I,
)
FLOOR_RE = re.compile(
    r"(?:floor|(?:^|_)min(?:_|$)|minimum|coverage|pass_rate|success_rate|rate_limit|"
    r"gh_limit|at_least|supply)",
    re.I,
)

def direction_of(name):
    # Explicit max/ceiling wins over generic tokens (e.g. max_rate_limit is a ceiling).
    if re.search(r"(?:^|_)max(?:_|$)|ceiling|cap|budget|timeout|duration|latency|bounce|fail_rate|error_rate|rework|threshold|sla|minutes?|seconds?|elapsed", name, re.I):
        return "ceiling"
    if FLOOR_RE.search(name):
        return "floor"
    if CEILING_RE.search(name):
        return "ceiling"
    return "ceiling"

NUM_RE = r"-?(?:\d+(?:\.\d+)?|\.\d+)"
SH_ASSIGN_RE = re.compile(rf"^\s*(?:export\s+|local\s+|readonly\s+)?([A-Za-z_][A-Za-z0-9_]*)=(?:[\"']?\$\{{([A-Za-z_][A-Za-z0-9_]*):-(.*?)\}}[\"']?|[\"']?\$\(\((.*?)\)\)[\"']?|({NUM_RE}))\s*(?:#.*)?$")
JSON_NUM_RE = re.compile(rf"^\s*\"([^\"]+)\"\s*:\s*({NUM_RE})\s*,?\s*$")
JSON_BOOL_RE = re.compile(r"^\s*\"([^\"]+)\"\s*:\s*(true|false)\s*,?\s*$")
SH_CMP_RE = re.compile(rf"\$(?:\{{)?([A-Za-z_][A-Za-z0-9_]*)(?:\}})?[\"']?\s+-(gt|ge|lt|le)\s+[\"']?({NUM_RE})\b")

PY_DEF_RE = re.compile(r"^\s*def\s+((?:test_|check_|verify_|assert_|expect_|_evaluate_)[A-Za-z0-9_]*|[A-Za-z0-9_]+_check)\s*\(")
SH_DEF_RE = re.compile(r"^\s*(?:function\s+)?((?:test_|check_|verify_|assert_|expect_)[A-Za-z0-9_]*|[A-Za-z0-9_]+_check)\s*\(\s*\)")
GUARD_NAME_RE = r"(?:(?:check|verify|assert|expect)_[A-Za-z0-9_]+|_evaluate_[A-Za-z0-9_]+|[A-Za-z0-9_]+_check)"
PY_CALL_CHECK_RE = re.compile(rf"(?<![A-Za-z0-9_.])({GUARD_NAME_RE})\s*\(")
SH_CALL_CHECK_RE = re.compile(rf"(?:^|[;&|(\n]|\bthen\b|\bdo\b|\belse\b|\bif\b|\bwhile\b|\belif\b|!)\s*({GUARD_NAME_RE})(?=\s|\(|;|$|\))")
PY_ASSERT_RE = re.compile(r"^\s*assert\b(.*)$")
PY_TRIVIAL_ASSERT_RE = re.compile(r"^\s*(?:True|1|\(\s*True\s*[,)])(?:\s*,.*)?\s*(?:#.*)?$")
PY_UNITTEST_ASSERT_RE = re.compile(r"\bself\.(assert[A-Za-z0-9_]*)\s*\(")
PY_RECORD_FALSE_RE = re.compile(r"\brecord\s*\([^)]*,\s*False\b")
PY_BREACH_APPEND_RE = re.compile(r"\bbreaches\.append\s*\(")
PY_RAISE_RE = re.compile(r"^\s*raise\s+(AssertionError|RuntimeError|ValueError)\b")
SH_FINDING_RE = re.compile(r"\bfinding\s+([A-Za-z0-9_-]+)\b")
SH_BAD_RE = re.compile(r"(?:^|[;&|]\s*|\bthen\s+|\|\|\s*|\s)(bad)\s+[\"']")
SH_EXPECT_RE = re.compile(r"\b(expect_(?:refuse|fail|allow|gh|waiver))\b")
SH_FAIL_ASSIGN_RE = re.compile(r"(?:^|[;&|]\s*|\bthen\s+|\s)(fail=1)\b")
SH_BANNED_ENTRY_RE = re.compile(r"^\s+'([^']+)'\s*$")
PY_SLO_KEY_RE = re.compile(r"^\s*\"(pr_cycle_time|cold_review|body_gate_and_parked|backlog_floor|[a-z][a-z0-9_]+)\"\s*:\s*[\"'][^\"']+[\"']\s*,?\s*$")

_SAFE_BINOPS = {
    ast.Add: operator.add,
    ast.Sub: operator.sub,
    ast.Mult: operator.mul,
    ast.Div: operator.truediv,
    ast.FloorDiv: operator.floordiv,
    ast.Mod: operator.mod,
    ast.Pow: operator.pow,
}
_SAFE_UNARYOPS = {
    ast.UAdd: operator.pos,
    ast.USub: operator.neg,
}

def eval_const_node(node):
    """Return finite float if AST node is a pure constant arithmetic expr, else None."""
    def _eval(n):
        if isinstance(n, ast.Constant) and isinstance(n.value, (int, float)) and not isinstance(n.value, bool):
            val = float(n.value)
            return val if math.isfinite(val) else None
        if isinstance(n, ast.UnaryOp) and type(n.op) in _SAFE_UNARYOPS:
            val = _eval(n.operand)
            if val is None:
                return None
            out = float(_SAFE_UNARYOPS[type(n.op)](val))
            return out if math.isfinite(out) else None
        if isinstance(n, ast.BinOp) and type(n.op) in _SAFE_BINOPS:
            left = _eval(n.left)
            right = _eval(n.right)
            if left is None or right is None:
                return None
            if isinstance(n.op, ast.Pow) and abs(right) > 1000:
                return None
            out = float(_SAFE_BINOPS[type(n.op)](left, right))
            return out if math.isfinite(out) else None
        return None
    try:
        return _eval(node)
    except (ZeroDivisionError, OverflowError, ValueError):
        return None

def eval_const_expr(expr):
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", SyntaxWarning)
            tree = ast.parse(expr.strip(), mode="eval")
    except SyntaxError:
        return None
    return eval_const_node(tree.body)

def is_suspicious_expr(node):
    """True when a threshold RHS is non-literal arithmetic, non-finite, or numeric call."""
    if isinstance(node, ast.Constant):
        return isinstance(node.value, float) and not math.isfinite(node.value)
    if isinstance(node, ast.Name) and node.id.lower() in ("inf", "infinity", "nan"):
        return True
    if isinstance(node, ast.Attribute) and node.attr.lower() in ("inf", "infinity", "nan"):
        return True
    if isinstance(node, ast.BinOp):
        if isinstance(node.op, (ast.Add, ast.Div)) and (
            (isinstance(node.left, ast.Constant) and isinstance(node.left.value, str))
            or (isinstance(node.right, ast.Constant) and isinstance(node.right.value, str))
        ):
            return False
        return True
    if isinstance(node, ast.UnaryOp) and isinstance(node.op, (ast.UAdd, ast.USub, ast.Invert)):
        return True
    if isinstance(node, ast.Call):
        fn = node.func.id if isinstance(node.func, ast.Name) else (
            node.func.attr if isinstance(node.func, ast.Attribute) else ""
        )
        if fn in ("float", "int"):
            for arg in node.args:
                if isinstance(arg, ast.Constant) and isinstance(arg.value, str):
                    try:
                        if not math.isfinite(float(arg.value)):
                            return True
                    except ValueError:
                        pass
        if fn in ("min", "max", "abs", "pow", "float", "int"):
            for arg in list(node.args) + [kw.value for kw in node.keywords]:
                if (isinstance(arg, ast.Constant) and isinstance(arg.value, (int, float))
                        and not isinstance(arg.value, bool)):
                    return True
                if is_suspicious_expr(arg):
                    return True
    return False

def strip_quoted_strings(line):
    """Replace contents of single/double-quoted literals with spaces to avoid false matches."""
    out = []
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if ch in ("'", '"'):
            quote = ch
            out.append(" ")
            i += 1
            while i < n:
                if line[i] == "\\" and quote == '"' and i + 1 < n:
                    out.extend((" ", " "))
                    i += 2
                    continue
                if line[i] == quote:
                    out.append(" ")
                    i += 1
                    break
                out.append(" ")
                i += 1
        elif ch == "#":
            break
        else:
            out.append(ch)
            i += 1
    return "".join(out)

def extract_kwarg_exprs(line):
    """Yield (key, expr_str) for keyword arguments / inline assignments outside quotes."""
    n = len(line)
    i = 0
    while i < n:
        ch = line[i]
        if ch in ("'", '"'):
            quote = ch
            i += 1
            while i < n:
                if line[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if line[i] == quote:
                    i += 1
                    break
                i += 1
            continue
        if ch == "#":
            break
        if ch.isalpha() or ch == "_":
            start = i
            while i < n and (line[i].isalnum() or line[i] == "_"):
                i += 1
            ident = line[start:i]
            j = i
            while j < n and line[j] in (" ", "\t"):
                j += 1
            if j < n and line[j] == "=" and (j == 0 or line[j - 1] not in ("!", "<", ">", "=")) and (j + 1 >= n or line[j + 1] != "="):
                k = j + 1
                depth = 0
                expr_start = k
                while k < n:
                    c = line[k]
                    if c in ("'", '"'):
                        q = c
                        k += 1
                        while k < n:
                            if line[k] == "\\" and k + 1 < n:
                                k += 2
                                continue
                            if line[k] == q:
                                k += 1
                                break
                            k += 1
                        continue
                    if c in "([{":
                        depth += 1
                    elif c in ")]}":
                        if depth == 0:
                            break
                        depth -= 1
                    elif depth == 0 and c in (",", ";", "#"):
                        break
                    k += 1
                expr = line[expr_start:k].strip()
                if expr:
                    yield (ident, expr)
                i = k
                continue
            continue
        i += 1

def _emit_threshold_node(key, node, nums, bad_exprs):
    if not THRESHOLD_KEY_RE.search(key):
        return
    val = eval_const_node(node)
    if val is not None:
        nums.append((key, val, direction_of(key)))
    elif is_suspicious_expr(node):
        bad_exprs.append((key, ast.dump(node)))

def is_comment_or_blank(line, path):
    s = line.strip()
    if not s:
        return True
    if path.endswith(".json"):
        return False
    return s.startswith("#")

def extract_numerics_and_bad(line, path):
    """Return (nums, bad_exprs) where nums is [(key, float, dir)] and bad_exprs is [(key, raw)]."""
    nums = []
    bad_exprs = []
    if path.endswith(".json"):
        m = JSON_NUM_RE.match(line)
        if m:
            key, raw = m.group(1), m.group(2)
            nums.append((key, float(raw), direction_of(key)))
        return nums, bad_exprs

    def _scan_py_line(text):
        stripped = text.strip()
        # 1. Whole Python assignment statement (e.g. DEFAULT_SIZE_S_MINUTES = 25.0 * 10).
        parsed_stmt = False
        try:
            with warnings.catch_warnings():
                warnings.simplefilter("ignore", SyntaxWarning)
                mod = ast.parse(stripped, mode="single")
            if len(mod.body) == 1 and isinstance(mod.body[0], (ast.Assign, ast.AnnAssign)):
                stmt = mod.body[0]
                parsed_stmt = True
                if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
                    _emit_threshold_node(stmt.targets[0].id, stmt.value, nums, bad_exprs)
                elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name) and stmt.value is not None:
                    _emit_threshold_node(stmt.target.id, stmt.value, nums, bad_exprs)
                if stmt.value is not None:
                    for sub in ast.walk(stmt.value):
                        if isinstance(sub, ast.Call):
                            for kw in sub.keywords:
                                if kw.arg:
                                    _emit_threshold_node(kw.arg, kw.value, nums, bad_exprs)
        except SyntaxError:
            pass
        if parsed_stmt:
            return
        # 2. Single Python dict entry (e.g. "max_seconds": 30 * 2,).
        if stripped.startswith(('"', "'")) and ":" in stripped:
            try:
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", SyntaxWarning)
                    node = ast.parse("{" + stripped.rstrip(",") + "}", mode="eval").body
                if isinstance(node, ast.Dict) and len(node.keys) == 1:
                    k_node, v_node = node.keys[0], node.values[0]
                    if isinstance(k_node, ast.Constant) and isinstance(k_node.value, str):
                        _emit_threshold_node(k_node.value, v_node, nums, bad_exprs)
                        return
            except SyntaxError:
                pass
        # 3. Keyword arguments / partial lines (e.g. size_s_minutes=25.0 * 4,).
        for key, expr in extract_kwarg_exprs(stripped):
            if not THRESHOLD_KEY_RE.search(key):
                continue
            try:
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", SyntaxWarning)
                    node = ast.parse(expr, mode="eval").body
            except SyntaxError:
                # Never silently truncate an unparseable expression starting with a number.
                if re.search(r"[-+*/%]", expr) and re.search(r"\d", expr):
                    bad_exprs.append((key, expr))
                continue
            _emit_threshold_node(key, node, nums, bad_exprs)

    if path.endswith(".py"):
        _scan_py_line(line)
        return nums, bad_exprs

    if path.endswith(".sh"):
        m = SH_ASSIGN_RE.match(line)
        if m:
            var, default_var, default_val, arith_expr, plain_num = m.groups()
            if default_val is not None:
                key = default_var
                val_str = default_val.strip()
                if val_str.startswith("$((") and val_str.endswith("))"):
                    inner = val_str[3:-2]
                    val = eval_const_expr(inner)
                    if THRESHOLD_KEY_RE.search(key):
                        if val is not None:
                            nums.append((key, val, direction_of(key)))
                        else:
                            bad_exprs.append((key, val_str))
                elif re.fullmatch(NUM_RE, val_str):
                    if THRESHOLD_KEY_RE.search(key):
                        nums.append((key, float(val_str), direction_of(key)))
                elif THRESHOLD_KEY_RE.search(key) and re.search(r"\d", val_str) and re.search(r"[-+*/%]", val_str):
                    bad_exprs.append((key, val_str))
            elif arith_expr is not None:
                if THRESHOLD_KEY_RE.search(var):
                    val = eval_const_expr(arith_expr)
                    if val is not None:
                        nums.append((var, val, direction_of(var)))
                    else:
                        bad_exprs.append((var, f"$(({arith_expr}))"))
            elif plain_num is not None:
                if THRESHOLD_KEY_RE.search(var):
                    nums.append((var, float(plain_num), direction_of(var)))
            return nums, bad_exprs
        _scan_py_line(line)
        for m in SH_CMP_RE.finditer(line):
            var, op, raw = m.groups()
            if THRESHOLD_KEY_RE.search(var):
                # -gt/-ge compare against a ceiling (higher=looser); -lt/-le against a floor (lower=looser).
                d = "ceiling" if op in ("gt", "ge") else "floor"
                nums.append((f"cmp:{var}:-{op}", float(raw), d))
    return nums, bad_exprs

def extract_bools(line, path):
    if path.endswith(".json"):
        m = JSON_BOOL_RE.match(line)
        if m:
            yield (m.group(1), m.group(2) == "true")

def extract_guards(line, path):
    """Yield (kind, ident) guard/assertion signatures for non-comment lines."""
    if path.endswith(".json"):
        return
    if path.endswith(".py"):
        m = PY_DEF_RE.match(line)
        if m:
            yield ("def", m.group(1))
            return
        code = strip_quoted_strings(line)
        for m in PY_CALL_CHECK_RE.finditer(code):
            yield ("call", m.group(1))
        m = PY_ASSERT_RE.match(line)
        if m:
            if not PY_TRIVIAL_ASSERT_RE.match(m.group(1)):
                yield ("assert", "assert")
        for m in PY_UNITTEST_ASSERT_RE.finditer(line):
            yield ("unittest", m.group(1))
        if PY_RECORD_FALSE_RE.search(line):
            yield ("record_false", "record")
        if PY_BREACH_APPEND_RE.search(line):
            yield ("breach", "breaches.append")
        m = PY_RAISE_RE.match(line)
        if m:
            yield ("raise", m.group(1))
        if "SLO_SEVERITY" not in line and "SLO_TITLES" not in line and "SLO_ALLOWED_FILES" not in line:
            m = PY_SLO_KEY_RE.match(line)
            if m and m.group(1) in ("pr_cycle_time", "cold_review", "body_gate_and_parked", "backlog_floor"):
                yield ("slo_entry", m.group(1))
        return
    if path.endswith(".sh"):
        m = PY_DEF_RE.match(line)
        if m:
            yield ("def", m.group(1))
            return
        m = SH_DEF_RE.match(line)
        if m:
            yield ("def", m.group(1))
            return
        code = strip_quoted_strings(line)
        seen_calls = set()
        for m in SH_CALL_CHECK_RE.finditer(code):
            name = m.group(1)
            seen_calls.add(name)
            yield ("call", name)
        for m in PY_CALL_CHECK_RE.finditer(code):
            name = m.group(1)
            if name not in seen_calls:
                yield ("call", name)
        # Embedded Python checks inside .sh scripts (e.g. check-pipeline-regression.sh).
        m = PY_ASSERT_RE.match(line)
        if m:
            if not PY_TRIVIAL_ASSERT_RE.match(m.group(1)):
                yield ("assert", "assert")
        for m in PY_UNITTEST_ASSERT_RE.finditer(line):
            yield ("unittest", m.group(1))
        if PY_RECORD_FALSE_RE.search(line):
            yield ("record_false", "record")
        if PY_BREACH_APPEND_RE.search(line):
            yield ("breach", "breaches.append")
        m = PY_RAISE_RE.match(line)
        if m:
            yield ("raise", m.group(1))
        for m in SH_FINDING_RE.finditer(line):
            yield ("finding", m.group(1))
        if SH_BAD_RE.search(line):
            yield ("bad", "bad")
        for m in SH_EXPECT_RE.finditer(line):
            yield ("expect", m.group(1))
        if SH_FAIL_ASSIGN_RE.search(line):
            yield ("fail", "fail=1")
        if path.endswith("script/team-audit.sh"):
            m = SH_BANNED_ENTRY_RE.match(line)
            if m:
                yield ("banned", m.group(1))

# JSON structural comparison helpers (used when old/new JSON blobs exist in git).
_JSON_ID_KEYS = ("id", "name", "key", "metric", "target", "check", "job", "step", "path", "slo", "repo", "suite")

def flatten_json(obj, prefix=""):
    flat = {}
    if isinstance(obj, dict):
        for k, v in obj.items():
            sub = f"{prefix}.{k}" if prefix else str(k)
            if isinstance(v, (dict, list)):
                flat.update(flatten_json(v, sub))
            else:
                flat[sub] = (str(k), v)
    elif isinstance(obj, list):
        id_key = None
        if obj and all(isinstance(x, dict) for x in obj):
            for candidate in _JSON_ID_KEYS:
                vals = [x.get(candidate) for x in obj]
                if all(isinstance(v, str) and v for v in vals) and len(set(vals)) == len(vals):
                    id_key = candidate
                    break
        for i, item in enumerate(obj):
            sub = f"{prefix}[{id_key}={item[id_key]}]" if id_key else f"{prefix}[{i}]"
            if isinstance(item, (dict, list)):
                flat.update(flatten_json(item, sub))
            else:
                leaf = prefix.rsplit(".", 1)[-1] if prefix else str(i)
                flat[sub] = (leaf, item)
    return flat

def git_show_text(sha, path):
    if not sha or not path or path == "/dev/null":
        return None
    try:
        res = subprocess.run(
            ["git", "show", f"{sha}:{path}"],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:
        return None
    if res.returncode != 0:
        return None
    return res.stdout

def compare_json_blobs(old_p, new_p):
    """Return list of (path, reason) via structural JSON diff, or None to fall back to diff."""
    if not base_sha or not head_sha:
        return None
    old_text = git_show_text(base_sha, old_p) if old_p and old_p != "/dev/null" else None
    new_text = git_show_text(head_sha, new_p) if new_p and new_p != "/dev/null" else None
    if old_text is None or new_text is None:
        return None
    try:
        old_obj = json.loads(old_text)
    except json.JSONDecodeError:
        return None
    try:
        new_obj = json.loads(new_text)
    except json.JSONDecodeError:
        return [(new_p, "invalid JSON in guarded file")]
    if not isinstance(old_obj, (dict, list)) or not isinstance(new_obj, (dict, list)):
        return None
    old_flat = flatten_json(old_obj)
    new_flat = flatten_json(new_obj)
    out = []
    for full_path, (leaf_key, old_val) in sorted(old_flat.items()):
        if isinstance(old_val, bool):
            if full_path not in new_flat:
                if old_val is True:
                    out.append((new_p, f"removed boolean guard {full_path}"))
                continue
            _, new_val = new_flat[full_path]
            if not isinstance(new_val, bool):
                if old_val is True:
                    out.append((new_p, f"disabled boolean guard {full_path} (true -> non-bool)"))
            elif old_val is True and new_val is False:
                out.append((new_p, f"disabled boolean guard {full_path} (true -> false)"))
        elif isinstance(old_val, (int, float)):
            if full_path not in new_flat:
                out.append((new_p, f"removed threshold {full_path} ({float(old_val):g})"))
                continue
            _, new_val = new_flat[full_path]
            if isinstance(new_val, bool) or not isinstance(new_val, (int, float)):
                out.append((new_p, f"removed threshold {full_path} ({float(old_val):g})"))
                continue
            if not math.isfinite(float(new_val)):
                out.append((new_p, f"non-finite threshold {full_path}"))
                continue
            d = direction_of(leaf_key)
            ov, nv = float(old_val), float(new_val)
            if d == "ceiling" and nv > ov:
                out.append((new_p, f"raised ceiling {full_path} ({ov:g} -> {nv:g})"))
            elif d == "floor" and nv < ov:
                out.append((new_p, f"lowered floor {full_path} ({ov:g} -> {nv:g})"))
    return out

# Parse unified diff into file sections with hunks split into contiguous edit blocks.
HUNK_HEADER_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
sections = []
cur = None
cur_hunk = None
cur_block = None
old_path = None
rename_from = None
in_hunk = False
rem_left = 0
add_left = 0

def start_section(old_p, new_p):
    global cur, cur_hunk, cur_block, in_hunk, rem_left, add_left
    cur = {"old": old_p, "new": new_p, "hunks": []}
    cur_hunk = None
    cur_block = None
    in_hunk = False
    rem_left = 0
    add_left = 0
    sections.append(cur)

def ensure_block():
    global cur_hunk, cur_block
    if cur_hunk is None:
        cur_hunk = {"blocks": []}
        cur["hunks"].append(cur_hunk)
    if cur_block is None:
        cur_block = {"rem": [], "add": []}
        cur_hunk["blocks"].append(cur_block)

for raw in diff_text.splitlines():
    if in_hunk:
        m_hunk = HUNK_HEADER_RE.match(raw)
        if m_hunk:
            rem_left = int(m_hunk.group(2)) if m_hunk.group(2) is not None else 1
            add_left = int(m_hunk.group(4)) if m_hunk.group(4) is not None else 1
            in_hunk = rem_left > 0 or add_left > 0
            cur_hunk = {"blocks": []}
            cur_block = None
            cur["hunks"].append(cur_hunk)
            continue
        if raw.startswith("diff --git "):
            old_path = None
            rename_from = None
            cur = None
            cur_hunk = None
            cur_block = None
            in_hunk = False
            rem_left = 0
            add_left = 0
            continue
        if raw.startswith("\\"):
            continue
        if raw.startswith("-"):
            ensure_block()
            cur_block["rem"].append(raw[1:])
            if rem_left > 0:
                rem_left -= 1
        elif raw.startswith("+"):
            ensure_block()
            cur_block["add"].append(raw[1:])
            if add_left > 0:
                add_left -= 1
        else:
            cur_block = None
            if rem_left > 0:
                rem_left -= 1
            if add_left > 0:
                add_left -= 1
        if rem_left == 0 and add_left == 0:
            in_hunk = False
        continue

    if raw.startswith("diff --git "):
        old_path = None
        rename_from = None
        cur = None
        cur_hunk = None
        cur_block = None
        continue
    if raw.startswith("rename from "):
        rename_from = clean_diff_path(raw[len("rename from "):])
        continue
    if raw.startswith("rename to "):
        rename_to = clean_diff_path(raw[len("rename to "):])
        if rename_from:
            start_section(rename_from, rename_to)
            rename_from = None
        continue
    if raw.startswith("--- "):
        old_path = clean_diff_path(raw[4:])
        cur = None
        cur_hunk = None
        cur_block = None
        continue
    if raw.startswith("+++ "):
        new_path = clean_diff_path(raw[4:])
        start_section(old_path, new_path)
        old_path = None
        continue
    if cur is None:
        continue
    m_hunk = HUNK_HEADER_RE.match(raw)
    if m_hunk:
        rem_left = int(m_hunk.group(2)) if m_hunk.group(2) is not None else 1
        add_left = int(m_hunk.group(4)) if m_hunk.group(4) is not None else 1
        in_hunk = rem_left > 0 or add_left > 0
        cur_hunk = {"blocks": []}
        cur_block = None
        cur["hunks"].append(cur_hunk)
        continue
    if raw.startswith("-") and not raw.startswith("---"):
        ensure_block()
        cur_block["rem"].append(raw[1:])
    elif raw.startswith("+") and not raw.startswith("+++"):
        ensure_block()
        cur_block["add"].append(raw[1:])

violations = []

for sec in sections:
    old_p, new_p = sec["old"], sec["new"]
    if old_p and is_guarded(old_p) and new_p == "/dev/null":
        violations.append((old_p, "deleted guarded file"))
        continue
    if old_p and is_guarded(old_p) and new_p and new_p != old_p and not is_guarded(new_p):
        violations.append((old_p, f"renamed guarded file to {new_p}"))
        continue
    path = new_p if (new_p and new_p != "/dev/null") else old_p
    if not path or not is_guarded(path):
        continue

    # For JSON files, compare old vs new JSON structure directly by full key path when available.
    if path.endswith(".json"):
        json_res = compare_json_blobs(old_p or path, new_p or path)
        if json_res is not None:
            violations.extend(json_res)
            continue

    # Per-edit-block numeric, bool, and guard extractions (never cancel values across hunks/entries).
    block_num_rem = []
    block_num_add = []
    block_bool_rem = []
    block_bool_add = []
    num_dirs = {}
    bool_keys = set()
    guard_rem = collections.Counter()
    guard_add = collections.Counter()
    bad_rem = collections.Counter()
    bad_add = collections.Counter()

    for hunk in sec["hunks"]:
        for block in hunk["blocks"]:
            nr = collections.defaultdict(list)
            na = collections.defaultdict(list)
            br = collections.defaultdict(list)
            ba = collections.defaultdict(list)
            for line in block["rem"]:
                if is_comment_or_blank(line, path):
                    continue
                nums, rem_bad = extract_numerics_and_bad(line, path)
                for key, val, d in nums:
                    nr[key].append(val)
                    num_dirs[key] = d
                for item in rem_bad:
                    bad_rem[item] += 1
                for key, bval in extract_bools(line, path):
                    br[key].append(bval)
                    bool_keys.add(key)
                for sig in extract_guards(line, path):
                    guard_rem[sig] += 1
            for line in block["add"]:
                if is_comment_or_blank(line, path):
                    continue
                nums, add_bad = extract_numerics_and_bad(line, path)
                for key, val, d in nums:
                    na[key].append(val)
                    num_dirs[key] = d
                for item in add_bad:
                    bad_add[item] += 1
                for key, bval in extract_bools(line, path):
                    ba[key].append(bval)
                    bool_keys.add(key)
                for sig in extract_guards(line, path):
                    guard_add[sig] += 1
                if path.endswith(".py") or path.endswith(".sh"):
                    m = PY_ASSERT_RE.match(line)
                    if m and PY_TRIVIAL_ASSERT_RE.match(m.group(1)):
                        violations.append((path, "added trivial assert True/1"))
            block_num_rem.append(nr)
            block_num_add.append(na)
            block_bool_rem.append(br)
            block_bool_add.append(ba)

    # Flag added/modified unevaluable threshold expressions (allow exact unchanged moves).
    for (key, raw_expr), add_count in sorted(bad_add.items()):
        if add_count > bad_rem.get((key, raw_expr), 0):
            violations.append((path, f"unevaluable threshold expression {key} ({raw_expr})"))

    all_num_keys = set(num_dirs.keys())
    for key in sorted(all_num_keys):
        rem_leftover = []
        add_leftover = []
        direction = num_dirs[key]

        def check_pair(old_v, new_v, k=key, d=direction, p=path):
            if d == "ceiling" and new_v > old_v:
                violations.append((p, f"raised ceiling {k} ({old_v:g} -> {new_v:g})"))
            elif d == "floor" and new_v < old_v:
                violations.append((p, f"lowered floor {k} ({old_v:g} -> {new_v:g})"))

        # Pair within each contiguous edit block in line order (no sorting, no cross-hunk cancellation).
        for nr, na in zip(block_num_rem, block_num_add):
            r_vals = list(nr.get(key, ()))
            a_vals = list(na.get(key, ()))
            paired = min(len(r_vals), len(a_vals))
            for idx in range(paired):
                check_pair(r_vals[idx], a_vals[idx])
            rem_leftover.extend(r_vals[paired:])
            add_leftover.extend(a_vals[paired:])

        # Match remaining unpaired removals/additions across hunks in line order (e.g. moved unchanged key).
        paired = min(len(rem_leftover), len(add_leftover))
        for idx in range(paired):
            check_pair(rem_leftover[idx], add_leftover[idx])
        for old_v in rem_leftover[paired:]:
            violations.append((path, f"removed threshold {key} ({old_v:g})"))

    # Boolean guard checks (JSON ratchets): pair per edit block, then leftovers across hunks.
    for key in sorted(bool_keys):
        b_rem_left = []
        b_add_left = []
        for br, ba in zip(block_bool_rem, block_bool_add):
            rv = list(br.get(key, ()))
            av = list(ba.get(key, ()))
            paired = min(len(rv), len(av))
            for idx in range(paired):
                if rv[idx] is True and av[idx] is False:
                    violations.append((path, f"disabled boolean guard {key} (true -> false)"))
            b_rem_left.extend(rv[paired:])
            b_add_left.extend(av[paired:])
        paired = min(len(b_rem_left), len(b_add_left))
        for idx in range(paired):
            if b_rem_left[idx] is True and b_add_left[idx] is False:
                violations.append((path, f"disabled boolean guard {key} (true -> false)"))
        for old_b in b_rem_left[paired:]:
            if old_b is True:
                violations.append((path, f"removed boolean guard {key}"))

    # Guard / assertion deletions (file-level multiset preserves moved/reworded guards).
    for sig, rem_count in sorted(guard_rem.items()):
        add_count = guard_add.get(sig, 0)
        if rem_count > add_count:
            kind, ident = sig
            violations.append((path, f"deleted {kind} guard {ident}"))

seen = set()
for p, reason in violations:
    item = (p, reason)
    if item not in seen:
        seen.add(item)
        print(f"{p}\t{reason}")
PY
  printf '%s\n' "$diff" | MONO_BASE_SHA="$base_sha" MONO_HEAD_SHA="$head_sha" python3 -c "$py_script"
}

check_monotonic_guards() {
  local hits path reason flagged_paths=() reasons=() base_sha ancestor
  hits=$(monotonic_guard_violations) || die "cannot inspect diff for monotonic guards"
  [ -n "$hits" ] || return 0
  while IFS=$'\t' read -r path reason; do
    [ -n "$path" ] || continue
    reasons+=("$path: $reason")
    case " ${flagged_paths[*]-} " in
      *" $path "*) ;;
      *) flagged_paths+=("$path") ;;
    esac
  done <<<"$hits"
  [ "${#flagged_paths[@]}" -gt 0 ] || return 0
  base_sha=$(field .baseRefOid)
  ensure_commit_in_store "$head" || die "cannot read head $head for monotonic guard receipt"
  ensure_commit_in_store "$base_sha" || die "cannot read base $base_sha for monotonic guard receipt"
  ancestor=$(git merge-base "$base_sha" "$head" 2>/dev/null) || die "cannot find merge base for monotonic guard receipt"
  load_owner_receipts owner "$ancestor..$head" "${flagged_paths[@]}" || die "cannot list commits for monotonic guard receipt"
  if [ "$owner_receipt_count" -eq 0 ] || [ -n "$owner_receipt_missing" ]; then
    refuse "PR weakens monotonic-guarded path(s) without an Owner-approved: trailer on every commit touching them: $(IFS='; '; printf '%s' "${reasons[*]}")"
  fi
}

check_protected_paths() {
  check_owner_only_paths
  check_countersign_gate
  check_monotonic_guards
}
