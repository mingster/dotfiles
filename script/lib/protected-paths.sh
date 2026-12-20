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

monotonic_guarded_path() { # <path>
  case "$1" in
    script/check-pipeline-sla.py|\
    script/check-pipeline-regression.sh|\
    script/tests/check-ci-perf-guards.test.sh|\
    script/team-audit.sh|\
    .agents/ratchets.json) return 0 ;;
  esac
  return 1
}

# Compare merge-base and head versions of a monotonic-guarded file structurally.
# Args: <relpath> <old_blob_path> <new_blob_path>
# Prints one violation per line on stdout; exits 0 when clean, 1 on violations, 2 on error.
monotonic_guard_violations() {
  local rel=$1 old_file=$2 new_file=$3
  python3 - "$rel" "$old_file" "$new_file" <<'PY'
from __future__ import annotations

import ast
import collections
import difflib
import json
import math
import operator
import pathlib
import re
import shlex
import sys

rel, old_path, new_path = sys.argv[1], pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
old_text = old_path.read_text(encoding="utf-8", errors="replace")
new_text = new_path.read_text(encoding="utf-8", errors="replace")

THRESHOLD_NAME_RE = re.compile(
    r"(?:^|_)(?:minutes?|seconds?|hours?|days?|ms|budget|max|min|minimum|floor|ceiling|"
    r"sla|threshold|timeout|limit|rate_limit|quota|passes)(?:$|_)",
    re.I,
)
FLOOR_NAME_RE = re.compile(
    r"(?:^|_)(?:floor|min|minimum|quota|rate_limit|gh_limit)(?:$|_)",
    re.I,
)
GUARD_CALL_RE = re.compile(
    r"^(?:_?(?:evaluate|check|verify|assert|expect)_|assert[A-Z]|.*_check$)"
)
GUARD_DEF_RE = re.compile(
    r"^(?:_?(?:evaluate|check|verify|assert|expect|test)_|.*_check$)"
)
BOOL_GUARD_NAME_RE = re.compile(
    r"(?:^|_)(?:enable|enabled|require|required|enforce|enforced|strict|guard|check)(?:$|_)",
    re.I,
)
PROTECTED_COLLECTION_NAME_RE = re.compile(
    r"^(?:SLO_SEVERITY|SLO_TITLES|SLO_ALLOWED_FILES|BANNED|.*_BANNED|.*_REQUIRED)$"
)

BIN_OPS = {
    ast.Add: operator.add,
    ast.Sub: operator.sub,
    ast.Mult: operator.mul,
    ast.Div: operator.truediv,
    ast.FloorDiv: operator.floordiv,
    ast.Mod: operator.mod,
}
UNARY_OPS = {
    ast.UAdd: operator.pos,
    ast.USub: operator.neg,
}

violations: list[str] = []


def add_violation(msg: str) -> None:
    violations.append(f"{rel}: {msg}")


def is_number(val: object) -> bool:
    if isinstance(val, bool):
        return False
    if isinstance(val, int):
        return True
    if isinstance(val, float):
        return math.isfinite(val)
    return False


def is_threshold_name(name: str) -> bool:
    return bool(THRESHOLD_NAME_RE.search(name))


def direction_of(name: str) -> str:
    return "floor" if FLOOR_NAME_RE.search(name) else "ceiling"


def is_loosening(direction: str, old_val: float, new_val: float) -> bool:
    if direction == "floor":
        return new_val < old_val
    return new_val > old_val


def eval_const(node: ast.AST | None, consts: dict[str, int | float]):
    if node is None:
        return None
    if isinstance(node, ast.Constant):
        if is_number(node.value):
            return node.value
        return None
    if isinstance(node, ast.Name):
        return consts.get(node.id)
    if isinstance(node, ast.UnaryOp) and type(node.op) in UNARY_OPS:
        operand = eval_const(node.operand, consts)
        if operand is None:
            return None
        try:
            res = UNARY_OPS[type(node.op)](operand)
        except (OverflowError, ZeroDivisionError, ValueError):
            return None
        return res if is_number(res) else None
    if isinstance(node, ast.BinOp):
        left = eval_const(node.left, consts)
        right = eval_const(node.right, consts)
        if left is None or right is None:
            return None
        if isinstance(node.op, ast.Pow):
            if abs(right) > 100 or abs(left) > 1e6:
                return None
            try:
                res = left ** right
            except (OverflowError, ZeroDivisionError, ValueError):
                return None
            return res if is_number(res) else None
        fn = BIN_OPS.get(type(node.op))
        if fn is None:
            return None
        if type(node.op) in (ast.Div, ast.FloorDiv, ast.Mod) and right == 0:
            return None
        try:
            res = fn(left, right)
        except (OverflowError, ZeroDivisionError, ValueError):
            return None
        return res if is_number(res) else None
    return None


def collect_module_consts(tree: ast.Module) -> dict[str, int | float]:
    consts: dict[str, int | float] = {}
    for _ in range(6):
        changed = False
        for node in tree.body:
            target_name = None
            val_node = None
            if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
                target_name = node.targets[0].id
                val_node = node.value
            elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.value is not None:
                target_name = node.target.id
                val_node = node.value
            if target_name is not None and val_node is not None:
                val = eval_const(val_node, consts)
                if val is not None and consts.get(target_name) != val:
                    consts[target_name] = val
                    changed = True
        if not changed:
            break
    return consts


def call_target_name(node: ast.AST) -> str:
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        return node.attr
    return ""


def target_label(node: ast.AST) -> str:
    try:
        return ast.unparse(node)
    except Exception:
        return ast.dump(node)


def norm_expr(node: ast.AST) -> str:
    return ast.dump(node, include_attributes=False)


def is_truthy_constant(node: ast.AST) -> bool:
    if isinstance(node, ast.Constant):
        return bool(node.value)
    if isinstance(node, ast.UnaryOp) and isinstance(node.op, ast.Not) and isinstance(node.operand, ast.Constant):
        return not bool(node.operand.value)
    return False


def aug_op_loosens(direction: str, op: ast.operator, rhs_val):
    if rhs_val is None:
        return True, "non-constant expression"
    if isinstance(op, ast.Add):
        if direction == "ceiling" and rhs_val > 0:
            return True, f"+= {rhs_val} raises ceiling"
        if direction == "floor" and rhs_val < 0:
            return True, f"+= {rhs_val} lowers floor"
        return False, ""
    if isinstance(op, ast.Sub):
        if direction == "ceiling" and rhs_val < 0:
            return True, f"-= {rhs_val} raises ceiling"
        if direction == "floor" and rhs_val > 0:
            return True, f"-= {rhs_val} lowers floor"
        return False, ""
    if isinstance(op, ast.Mult):
        if direction == "ceiling" and (rhs_val > 1 or rhs_val <= 0):
            return True, f"*= {rhs_val} may loosen ceiling"
        if direction == "floor" and rhs_val < 1:
            return True, f"*= {rhs_val} lowers floor"
        return False, ""
    if isinstance(op, (ast.Div, ast.FloorDiv)):
        if rhs_val == 0:
            return True, "division by zero"
        if direction == "ceiling" and (rhs_val < 1 or rhs_val <= 0):
            return True, f"/= {rhs_val} may loosen ceiling"
        if direction == "floor" and rhs_val > 1:
            return True, f"/= {rhs_val} lowers floor"
        return False, ""
    return True, f"unsupported AugAssign {type(op).__name__} {rhs_val}"


def extract_python_facts(tree: ast.Module):
    consts = collect_module_consts(tree)
    bindings: dict[tuple, list[dict]] = collections.defaultdict(list)
    aug_assigns: dict[tuple, list[dict]] = collections.defaultdict(list)
    bool_guards: dict[tuple, list[bool]] = collections.defaultdict(list)
    collections_map: dict[str, set[str]] = {}
    guard_calls: collections.Counter[str] = collections.Counter()
    scoped_guard_calls: collections.Counter[tuple[tuple[str, ...], str]] = collections.Counter()
    guard_defs: set[str] = set()
    fn_defaults: dict[tuple[str, str], object] = {}
    record_false_count = 0
    assert_count = 0
    trivial_asserts = 0

    def add_binding(scope: tuple[str, ...], kind: str, owner: str, name: str, val_node: ast.AST) -> None:
        if isinstance(val_node, ast.Constant) and isinstance(val_node.value, bool):
            bool_guards[(scope, kind, owner, name)].append(val_node.value)
            return
        bindings[(scope, kind, owner, name)].append({
            "name": name,
            "val": eval_const(val_node, consts),
            "expr": norm_expr(val_node),
            "src": target_label(val_node),
        })

    def handle_assign_target(scope: tuple[str, ...], target: ast.AST, val_node: ast.AST) -> None:
        if isinstance(target, (ast.Tuple, ast.List)) and isinstance(val_node, (ast.Tuple, ast.List)):
            if len(target.elts) == len(val_node.elts):
                for t_elt, v_elt in zip(target.elts, val_node.elts):
                    handle_assign_target(scope, t_elt, v_elt)
            return
        if isinstance(target, ast.Name):
            name = target.id
            if scope == () and PROTECTED_COLLECTION_NAME_RE.match(name):
                if isinstance(val_node, ast.Dict):
                    items = {
                        str(k.value)
                        for k in val_node.keys
                        if isinstance(k, ast.Constant) and isinstance(k.value, str)
                    }
                    collections_map[name] = items
                elif isinstance(val_node, (ast.List, ast.Tuple, ast.Set)):
                    items = {
                        target_label(e) for e in val_node.elts
                    }
                    collections_map[name] = items
            if is_threshold_name(name):
                add_binding(scope, "assign", "", name, val_node)
            elif BOOL_GUARD_NAME_RE.search(name) and isinstance(val_node, ast.Constant) and isinstance(val_node.value, bool):
                bool_guards[(scope, "assign", "", name)].append(val_node.value)
        elif isinstance(target, ast.Attribute):
            if is_threshold_name(target.attr):
                add_binding(scope, "attr", target_label(target.value), target.attr, val_node)
            elif BOOL_GUARD_NAME_RE.search(target.attr) and isinstance(val_node, ast.Constant) and isinstance(val_node.value, bool):
                bool_guards[(scope, "attr", target_label(target.value), target.attr)].append(val_node.value)
        elif isinstance(target, ast.Subscript):
            sl = target.slice
            if isinstance(sl, ast.Constant) and isinstance(sl.value, str):
                if is_threshold_name(sl.value):
                    add_binding(scope, "sub", target_label(target.value), sl.value, val_node)

    def walk(node: ast.AST, scope: tuple[str, ...]) -> None:
        nonlocal assert_count, trivial_asserts, record_false_count
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            fn_name = node.name
            if GUARD_DEF_RE.match(fn_name):
                guard_defs.add(".".join((*scope, fn_name)))
            new_scope = (*scope, fn_name)
            pos_args = list(node.args.posonlyargs) + list(node.args.args)
            defaults = list(node.args.defaults)
            if defaults:
                for arg, default_node in zip(pos_args[-len(defaults):], defaults):
                    if is_threshold_name(arg.arg):
                        add_binding(new_scope, "default", fn_name, arg.arg, default_node)
                        ev = eval_const(default_node, consts)
                        if ev is not None:
                            fn_defaults[(fn_name, arg.arg)] = ev
            for arg, default_node in zip(node.args.kwonlyargs, node.args.kw_defaults):
                if default_node is not None and is_threshold_name(arg.arg):
                    add_binding(new_scope, "default", fn_name, arg.arg, default_node)
                    ev = eval_const(default_node, consts)
                    if ev is not None:
                        fn_defaults[(fn_name, arg.arg)] = ev
            for stmt in node.body:
                walk(stmt, new_scope)
            return
        if isinstance(node, ast.ClassDef):
            new_scope = (*scope, node.name)
            for stmt in node.body:
                walk(stmt, new_scope)
            return
        if isinstance(node, ast.Assign):
            for target in node.targets:
                handle_assign_target(scope, target, node.value)
        elif isinstance(node, ast.AnnAssign) and node.value is not None:
            handle_assign_target(scope, node.target, node.value)
        elif isinstance(node, ast.AugAssign):
            name = ""
            owner = ""
            if isinstance(node.target, ast.Name):
                name = node.target.id
            elif isinstance(node.target, ast.Attribute):
                owner = target_label(node.target.value)
                name = node.target.attr
            elif isinstance(node.target, ast.Subscript) and isinstance(node.target.slice, ast.Constant) and isinstance(node.target.slice.value, str):
                owner = target_label(node.target.value)
                name = node.target.slice.value
            if name and is_threshold_name(name):
                aug_assigns[(scope, owner, name)].append({
                    "name": name,
                    "op": node.op,
                    "val": eval_const(node.value, consts),
                    "expr": norm_expr(node.value),
                    "src": f"{target_label(node.target)} {type(node.op).__name__}= {target_label(node.value)}",
                })
        elif isinstance(node, ast.Dict):
            for k, v in zip(node.keys, node.values):
                if isinstance(k, ast.Constant) and isinstance(k.value, str):
                    if is_threshold_name(k.value) and (
                        (isinstance(v, ast.Constant) and is_number(v.value))
                        or isinstance(v, (ast.BinOp, ast.UnaryOp))
                    ):
                        add_binding(scope, "dict", "", k.value, v)
                    elif BOOL_GUARD_NAME_RE.search(k.value) and isinstance(v, ast.Constant) and isinstance(v.value, bool):
                        bool_guards[(scope, "dict", "", k.value)].append(v.value)
        elif isinstance(node, ast.Call):
            cname = call_target_name(node.func)
            if cname and GUARD_CALL_RE.match(cname):
                guard_calls[cname] += 1
                if scope:
                    scoped_guard_calls[(scope, cname)] += 1
            if cname == "record" and len(node.args) >= 2:
                arg2 = node.args[1]
                if isinstance(arg2, ast.Constant) and arg2.value is False:
                    record_false_count += 1
            if cname == "add_argument":
                flag_names = []
                for arg in node.args:
                    if isinstance(arg, ast.Constant) and isinstance(arg.value, str) and arg.value.startswith("-"):
                        norm = arg.value.lstrip("-").replace("-", "_")
                        if norm and is_threshold_name(norm) and norm not in flag_names:
                            flag_names.append(norm)
                if flag_names:
                    for kw in node.keywords:
                        if kw.arg == "default":
                            for fname in flag_names:
                                add_binding(scope, "kwarg", "add_argument", fname, kw.value)
            for kw in node.keywords:
                if kw.arg and is_threshold_name(kw.arg):
                    add_binding(scope, "kwarg", cname or "<call>", kw.arg, kw.value)
        elif isinstance(node, ast.Assert):
            assert_count += 1
            if is_truthy_constant(node.test):
                trivial_asserts += 1

        for child in ast.iter_child_nodes(node):
            walk(child, scope)

    walk(tree, ())
    def tighten_val(current, candidate, name: str):
        if current is None:
            return candidate
        return max(current, candidate) if direction_of(name) == "floor" else min(current, candidate)

    name_baselines: dict[str, int | float] = {}
    for k, v in consts.items():
        if is_threshold_name(k) and is_number(v):
            name_baselines[k] = tighten_val(name_baselines.get(k), v, k)
    for (_fn, param), v in fn_defaults.items():
        if is_number(v):
            name_baselines[param] = tighten_val(name_baselines.get(param), v, param)
    for (_scope, kind, owner, bname), items in bindings.items():
        if kind == "kwarg" and owner == "add_argument":
            for item in items:
                if item["val"] is not None:
                    name_baselines[bname] = tighten_val(name_baselines.get(bname), item["val"], bname)

    return {
        "consts": consts,
        "bindings": bindings,
        "aug_assigns": aug_assigns,
        "bool_guards": bool_guards,
        "collections": collections_map,
        "guard_calls": guard_calls,
        "scoped_guard_calls": scoped_guard_calls,
        "guard_defs": guard_defs,
        "fn_defaults": fn_defaults,
        "name_baselines": name_baselines,
        "record_false_count": record_false_count,
        "assert_count": assert_count,
        "trivial_asserts": trivial_asserts,
    }


def match_subsequence(old_items: list[dict], new_items: list[dict]) -> tuple[bool, list[dict]]:
    idx = 0
    extras: list[dict] = []
    for item in new_items:
        if idx < len(old_items) and item["val"] == old_items[idx]["val"] and (
            item["val"] is not None or item["expr"] == old_items[idx]["expr"]
        ):
            idx += 1
        else:
            extras.append(item)
    return idx == len(old_items), extras


def compare_binding_entry(label: str, name: str, old_item: dict, new_item: dict) -> None:
    direction = direction_of(name)
    ov, nv = old_item["val"], new_item["val"]
    if ov is not None and nv is not None:
        if is_loosening(direction, ov, nv):
            kind = "lowered floor" if direction == "floor" else "raised ceiling"
            add_violation(f"{kind} for {label} ({ov} -> {nv})")
    elif old_item["expr"] != new_item["expr"]:
        add_violation(
            f"non-constant/unevaluable threshold expression changed for {label} "
            f"({old_item['src']} -> {new_item['src']})"
        )


def find_threshold_baseline(scope: tuple[str, ...], kind: str, owner: str, name: str, old_f: dict):
    if kind == "kwarg" and (owner, name) in old_f["fn_defaults"]:
        return old_f["fn_defaults"][(owner, name)]
    if scope and (scope[-1], name) in old_f["fn_defaults"]:
        return old_f["fn_defaults"][(scope[-1], name)]
    if name in old_f["consts"]:
        return old_f["consts"][name]
    old_items = old_f["bindings"].get((scope, kind, owner, name), [])
    known = [item["val"] for item in old_items if item["val"] is not None]
    if known:
        return max(known) if direction_of(name) == "floor" else min(known)
    return old_f["name_baselines"].get(name)


def compare_python_sources(old_src: str, new_src: str, context: str = "") -> None:
    pfx = f"{context}: " if context else ""
    try:
        old_tree = ast.parse(old_src)
    except SyntaxError as exc:
        add_violation(f"{pfx}cannot parse base Python AST ({exc.msg} at line {exc.lineno})")
        return
    try:
        new_tree = ast.parse(new_src)
    except SyntaxError as exc:
        add_violation(f"{pfx}cannot parse head Python AST ({exc.msg} at line {exc.lineno})")
        return

    old_f = extract_python_facts(old_tree)
    new_f = extract_python_facts(new_tree)

    for key, old_list in old_f["bindings"].items():
        scope, kind, owner, name = key
        scope_s = ".".join(scope) if scope else "<module>"
        label = f"{pfx}{scope_s}:{kind}:{owner + '.' if owner else ''}{name}"
        new_list = new_f["bindings"].get(key, [])
        if len(new_list) < len(old_list):
            add_violation(f"removed threshold binding {label} ({len(old_list)} -> {len(new_list)})")
            continue
        if len(new_list) == len(old_list):
            for o_item, n_item in zip(old_list, new_list):
                compare_binding_entry(label, name, o_item, n_item)
        else:
            is_subseq, extra_items = match_subsequence(old_list, new_list)
            if not is_subseq:
                for o_item, n_item in zip(old_list, new_list):
                    compare_binding_entry(label, name, o_item, n_item)
                extra_items = new_list[len(old_list):]
            # Also check any newly added bindings against known baseline value for this name;
            # fail closed when no baseline can be proven.
            baseline = find_threshold_baseline(scope, kind, owner, name, old_f)
            direction = direction_of(name)
            for n_item in extra_items:
                if n_item["val"] is None:
                    add_violation(f"added non-constant threshold binding {label} ({n_item['src']})")
                elif baseline is None:
                    add_violation(f"added threshold binding {label} without baseline ({n_item['src']})")
                elif is_loosening(direction, baseline, n_item["val"]):
                    add_violation(f"added looser threshold binding {label} (baseline {baseline} -> {n_item['val']})")

    # Check brand-new assign/attr/sub bindings, add_argument defaults, and kwargs on known callees.
    for key, new_list in new_f["bindings"].items():
        if key in old_f["bindings"]:
            continue
        scope, kind, owner, name = key
        check_new = kind in ("assign", "attr", "sub") or (
            kind == "kwarg" and (owner == "add_argument" or (owner, name) in old_f["fn_defaults"])
        )
        if not check_new:
            continue
        baseline = find_threshold_baseline(scope, kind, owner, name, old_f)
        direction = direction_of(name)
        scope_s = ".".join(scope) if scope else "<module>"
        label = f"{pfx}{scope_s}:{kind}:{owner + '.' if owner else ''}{name}"
        for n_item in new_list:
            if n_item["val"] is None:
                add_violation(f"added non-constant threshold {kind} {label} ({n_item['src']})")
            elif baseline is None:
                add_violation(f"added threshold {kind} {label} without baseline ({n_item['src']})")
            elif is_loosening(direction, baseline, n_item["val"]):
                add_violation(f"added looser threshold {kind} {label} (baseline {baseline} -> {n_item['val']})")

    # Check AugAssign additions and changes on threshold names.
    all_aug_keys = set(old_f["aug_assigns"]) | set(new_f["aug_assigns"])
    for key in sorted(all_aug_keys):
        scope, owner, name = key
        scope_s = ".".join(scope) if scope else "<module>"
        label = f"{pfx}{scope_s}:aug:{owner + '.' if owner else ''}{name}"
        old_list = old_f["aug_assigns"].get(key, [])
        new_list = new_f["aug_assigns"].get(key, [])
        direction = direction_of(name)
        if len(new_list) > len(old_list):
            for n_item in new_list[len(old_list):]:
                loosens, reason = aug_op_loosens(direction, n_item["op"], n_item["val"])
                if loosens:
                    add_violation(f"added loosening AugAssign {label}: {n_item['src']} ({reason})")
        for o_item, n_item in zip(old_list, new_list):
            if type(o_item["op"]) is not type(n_item["op"]) or o_item["expr"] != n_item["expr"]:
                loosens, reason = aug_op_loosens(direction, n_item["op"], n_item["val"])
                if loosens or (o_item["val"] is not None and n_item["val"] is not None and is_loosening(direction, o_item["val"], n_item["val"])):
                    add_violation(f"modified AugAssign {label}: {o_item['src']} -> {n_item['src']} ({reason or 'loosened'})")

    # Boolean guards disabled (True -> False) or removed.
    for key, old_bools in old_f["bool_guards"].items():
        scope, kind, owner, name = key
        scope_s = ".".join(scope) if scope else "<module>"
        label = f"{pfx}{scope_s}:{kind}:{owner + '.' if owner else ''}{name}"
        new_bools = new_f["bool_guards"].get(key, [])
        if len(new_bools) < len(old_bools):
            add_violation(f"removed boolean guard {label}")
            continue
        for ob, nb in zip(old_bools, new_bools):
            if ob is True and nb is False:
                add_violation(f"disabled boolean guard {label} (True -> False)")

    # Protected collections (e.g. SLO_ALLOWED_FILES, BANNED) cannot lose entries.
    for name, old_items in old_f["collections"].items():
        new_items = new_f["collections"].get(name)
        if new_items is None:
            add_violation(f"{pfx}removed protected collection {name}")
            continue
        for missing in sorted(old_items - new_items):
            add_violation(f"{pfx}removed entry from {name}: {missing}")

    # Guard / SLO function definitions.
    for fn in sorted(old_f["guard_defs"] - new_f["guard_defs"]):
        add_violation(f"{pfx}removed guard/test function {fn}")

    # Global guard / SLO call counts.
    for cname, old_cnt in sorted(old_f["guard_calls"].items()):
        new_cnt = new_f["guard_calls"].get(cname, 0)
        if new_cnt < old_cnt:
            add_violation(f"{pfx}removed guard/SLO call {cname} ({old_cnt} -> {new_cnt})")

    # Per-scope guard / SLO call counts for core evaluators and checkers.
    for (scope, cname), old_cnt in sorted(old_f["scoped_guard_calls"].items()):
        scope_leaf = scope[-1]
        if not GUARD_DEF_RE.match(scope_leaf):
            continue
        new_cnt = new_f["scoped_guard_calls"].get((scope, cname), 0)
        if new_cnt < old_cnt:
            scope_s = ".".join(scope)
            add_violation(f"{pfx}removed guard/SLO call {cname} from {scope_s} ({old_cnt} -> {new_cnt})")

    # record(..., False, ...) failure branches (used in check-pipeline-regression.sh).
    if new_f["record_false_count"] < old_f["record_false_count"]:
        add_violation(f"{pfx}removed record(..., False) failure checks ({old_f['record_false_count']} -> {new_f['record_false_count']})")

    # Assert statements and trivial assert checks.
    if new_f["assert_count"] < old_f["assert_count"]:
        add_violation(f"{pfx}removed assert statements ({old_f['assert_count']} -> {new_f['assert_count']})")
    if new_f["trivial_asserts"] > old_f["trivial_asserts"]:
        add_violation(f"{pfx}added trivial constant assert ({old_f['trivial_asserts']} -> {new_f['trivial_asserts']})")


def compare_json_values(old_val, new_val, path: str, leaf_key: str) -> None:
    if isinstance(old_val, dict):
        if not isinstance(new_val, dict):
            add_violation(f"changed JSON object at {path} to {type(new_val).__name__}")
            return
        for key, ov in old_val.items():
            sub_path = f"{path}.{key}" if path else key
            if key not in new_val:
                add_violation(f"removed JSON key {sub_path}")
            else:
                compare_json_values(ov, new_val[key], sub_path, key)
        return
    if isinstance(old_val, list):
        if not isinstance(new_val, list):
            add_violation(f"changed JSON array at {path} to {type(new_val).__name__}")
            return
        if len(new_val) < len(old_val):
            add_violation(f"removed JSON array entries at {path} ({len(old_val)} -> {len(new_val)})")
            return
        # Match lists of uniquely-named dicts by id/name so reordering still compares each item strictly.
        for id_key in ("id", "name"):
            if old_val and all(isinstance(x, dict) and isinstance(x.get(id_key), str) for x in old_val):
                old_ids = [x[id_key] for x in old_val]
                if len(old_ids) == len(set(old_ids)) and all(isinstance(x, dict) and isinstance(x.get(id_key), str) for x in new_val):
                    new_ids = [x[id_key] for x in new_val]
                    if len(new_ids) != len(set(new_ids)):
                        dups = sorted({k for k in new_ids if new_ids.count(k) > 1})
                        add_violation(f"duplicate JSON {id_key} entries at {path}: {', '.join(dups)}")
                        return
                    new_by_id = {x[id_key]: x for x in new_val}
                    for item in old_val:
                        ident = item[id_key]
                        if ident not in new_by_id:
                            add_violation(f"removed JSON entry {path}[{id_key}={ident}]")
                        else:
                            compare_json_values(item, new_by_id[ident], f"{path}[{id_key}={ident}]", leaf_key)
                    return
        if all(isinstance(x, str) for x in old_val) and all(isinstance(x, str) for x in new_val):
            for missing in sorted(set(old_val) - set(new_val)):
                add_violation(f"removed JSON string entry at {path}: {missing}")
            return
        for idx, ov in enumerate(old_val):
            compare_json_values(ov, new_val[idx], f"{path}[{idx}]", leaf_key)
        return
    if isinstance(old_val, bool):
        if not isinstance(new_val, bool):
            add_violation(f"changed JSON boolean at {path} to {type(new_val).__name__}")
        elif old_val is True and new_val is False:
            add_violation(f"disabled JSON boolean guard at {path} (true -> false)")
        return
    if is_number(old_val):
        if not is_number(new_val):
            add_violation(f"changed JSON numeric threshold at {path} ({old_val!r} -> {new_val!r})")
            return
        direction = direction_of(leaf_key) if leaf_key else "ceiling"
        if is_loosening(direction, old_val, new_val):
            kind = "lowered floor" if direction == "floor" else "raised ceiling"
            add_violation(f"{kind} at {path} ({old_val} -> {new_val})")
        return
    if isinstance(old_val, str) and old_val.strip() and (not isinstance(new_val, str) or not new_val.strip()):
        add_violation(f"cleared JSON guard value at {path}")


def _reject_nonfinite_json(token: str):
    raise ValueError(f"non-finite JSON constant: {token}")


def compare_json_sources(old_src: str, new_src: str) -> None:
    try:
        old_data = json.loads(old_src, parse_constant=_reject_nonfinite_json)
    except ValueError as exc:
        add_violation(f"cannot parse base JSON ({exc})")
        return
    try:
        new_data = json.loads(new_src, parse_constant=_reject_nonfinite_json)
    except ValueError as exc:
        add_violation(f"cannot parse head JSON ({exc})")
        return
    compare_json_values(old_data, new_data, "", "")


PY_HEREDOC_START_RE = re.compile(r"\bpython3\b.*<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?")


def split_shell_and_python_heredocs(src: str) -> tuple[str, list[tuple[str, str]]]:
    lines = src.splitlines()
    shell_lines: list[str] = []
    py_blocks: list[tuple[str, str]] = []
    i = 0
    while i < len(lines):
        line = lines[i]
        m = PY_HEREDOC_START_RE.search(line)
        if m and not line.lstrip().startswith("#"):
            tag = m.group(1)
            shell_lines.append(line)
            i += 1
            body: list[str] = []
            while i < len(lines) and lines[i].strip() != tag:
                body.append(lines[i])
                i += 1
            if i < len(lines):
                i += 1
            py_blocks.append((tag, "\n".join(body)))
            continue
        shell_lines.append(line)
        i += 1
    return "\n".join(shell_lines), py_blocks


def strip_shell_comments(shell_src: str) -> list[str]:
    out: list[str] = []
    for raw in shell_src.splitlines():
        stripped = raw.lstrip()
        if stripped.startswith("#"):
            continue
        out.append(raw)
    return out


def _parse_single_line_array_body(rest: str) -> tuple[bool, set[str]]:
    """Parse contents up to matching ')' outside quotes. Returns (closed, entries)."""
    quote = None
    escaped = False
    end = None
    for idx, ch in enumerate(rest):
        if escaped:
            escaped = False
            continue
        if quote == "'":
            if ch == "'":
                quote = None
            continue
        if quote == '"':
            if ch == "\\":
                escaped = True
            elif ch == '"':
                quote = None
            continue
        if ch == "\\":
            escaped = True
        elif ch in ("'", '"'):
            quote = ch
        elif ch == ")":
            end = idx
            break
    if end is None:
        return False, set()
    inner = rest[:end].strip()
    if not inner:
        return True, set()
    try:
        tokens = shlex.split(inner, posix=False)
    except ValueError:
        return True, set()
    return True, {t for t in tokens if t}


SH_MULTILINE_ARR_RE = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)=\(\s*(?:#.*)?$")
SH_SINGLE_ARR_RE = re.compile(r"(?:^\s*|[;&|]\s*)(?:(?:export|local|readonly)\s+)?([A-Za-z_][A-Za-z0-9_]*)=\((.*)")
SH_UNSET_RE = re.compile(r"(?:^\s*|[;&|]\s*)unset\b([^;&|\n#]*)")
SH_SCALAR_CLEAR_RE = re.compile(r"(?:^\s*|[;&|]\s*)(?:(?:export|local|readonly)\s+)?([A-Za-z_][A-Za-z0-9_]*)=(?:''|\"\"|)(?=\s|[;&|#]|$)")


def extract_bash_array_entries(lines: list[str], array_names: set[str]) -> dict[str, set[str]]:
    arrays: dict[str, set[str]] = {}
    i = 0
    while i < len(lines):
        line = lines[i]
        m = SH_MULTILINE_ARR_RE.match(line)
        if m and m.group(1) in array_names:
            name = m.group(1)
            entries: set[str] = set()
            i += 1
            while i < len(lines) and lines[i].strip() != ")":
                entry = lines[i].strip()
                if entry:
                    entries.add(entry)
                i += 1
            arrays[name] = entries
            i += 1
            continue
        sm = SH_SINGLE_ARR_RE.search(line)
        if sm and sm.group(1) in array_names:
            closed, entries = _parse_single_line_array_body(sm.group(2))
            if closed:
                arrays[sm.group(1)] = entries
        else:
            cm = SH_SCALAR_CLEAR_RE.search(line)
            if cm and cm.group(1) in array_names:
                arrays[cm.group(1)] = set()
        for um in SH_UNSET_RE.finditer(line):
            for tok in um.group(1).split():
                if tok.startswith("-"):
                    continue
                cleaned = tok.strip("'\"")
                bm = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)", cleaned)
                if bm and bm.group(1) in array_names:
                    arrays[bm.group(1)] = set()
        i += 1
    return arrays


SH_ASSIGN_RE = re.compile(r"^\s*(?:export\s+|local\s+|readonly\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.+?)\s*$")
SH_DEFAULT_NUM_RE = re.compile(r"^['\"]?\$\{[A-Za-z_][A-Za-z0-9_]*:-(-?\d+(?:\.\d+)?)\}['\"]?$")
SH_PLAIN_NUM_RE = re.compile(r"^['\"]?(-?\d+(?:\.\d+)?)['\"]?$")
SH_DEF_RE = re.compile(r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\)\s*\{")
SH_GUARD_TOKEN_RE = re.compile(r"\b([a-zA-Z_][a-zA-Z0-9_]*_check|(?:check|verify|expect|assert)_[a-zA-Z0-9_]+)\b")
SH_FINDING_RE = re.compile(r"\bfinding\s+([a-zA-Z0-9_-]+)")
SH_FAIL_CALL_RE = re.compile(r"(?:^\s*|[;&|]\s*|\bthen\s+|\belse\s+)fail(?:\s+|$)")
SH_FAIL_ASSIGN_RE = re.compile(r"\bfail=1\b")
SH_BAD_RE = re.compile(r"\bbad\b")
SH_NONZERO_RETURN_RE = re.compile(r"\breturn\s+[1-9][0-9]*\b")
SH_NONZERO_EXIT_RE = re.compile(r"\bexit\s+[1-9][0-9]*\b")
SH_INLINE_INVARIANT_RE = re.compile(r"\|\|\s*(?:\{[^}]*\b(?:return|exit)\s+[1-9][0-9]*\b|\b(?:return|exit)\s+[1-9][0-9]*\b)")
SH_NUM_CMP_RE = re.compile(r"-(gt|ge|lt|le)\s+['\"]?(-?\d+(?:\.\d+)?)['\"]?(?=\s|\]|;|$)")


def count_multiline_invariant_branches(lines: list[str]) -> int:
    count = 0
    i = 0
    while i < len(lines):
        line = lines[i]
        if SH_INLINE_INVARIANT_RE.search(line):
            count += 1
            i += 1
            continue
        if re.search(r"\|\|\s*\{", line) and "}" not in line:
            j = i + 1
            found = bool(SH_NONZERO_RETURN_RE.search(line) or SH_NONZERO_EXIT_RE.search(line))
            while j < len(lines):
                if SH_NONZERO_RETURN_RE.search(lines[j]) or SH_NONZERO_EXIT_RE.search(lines[j]):
                    found = True
                if "}" in lines[j]:
                    break
                j += 1
            if found:
                count += 1
            i = j + 1
            continue
        i += 1
    return count


def extract_shell_facts(shell_src: str):
    lines = strip_shell_comments(shell_src)
    thresholds: dict[str, list[dict]] = collections.defaultdict(list)
    cmp_nums: dict[str, list[float]] = collections.defaultdict(list)
    guard_defs: set[str] = set()
    guard_calls: collections.Counter[str] = collections.Counter()
    finding_cats: collections.Counter[str] = collections.Counter()
    fail_calls = 0
    fail_assigns = 0
    bad_count = 0
    nonzero_returns = 0
    nonzero_exits = 0

    for line in lines:
        dm = SH_DEF_RE.match(line)
        if dm:
            fn = dm.group(1)
            if SH_GUARD_TOKEN_RE.fullmatch(fn):
                guard_defs.add(fn)
            # Don't count the definition line itself as a guard call or fail call.
            if fn in ("fail", "bad", "finding"):
                continue

        am = SH_ASSIGN_RE.match(line)
        if am:
            var, rhs = am.group(1), am.group(2)
            if is_threshold_name(var):
                m_num = SH_DEFAULT_NUM_RE.match(rhs) or SH_PLAIN_NUM_RE.match(rhs)
                thresholds[var].append({
                    "val": float(m_num.group(1)) if m_num else None,
                    "src": rhs,
                })

        for cm in SH_NUM_CMP_RE.finditer(line):
            op, num = cm.group(1), float(cm.group(2))
            cmp_nums[op].append(num)

        for gm in SH_GUARD_TOKEN_RE.finditer(line):
            tok = gm.group(1)
            if dm and dm.group(1) == tok:
                continue
            guard_calls[tok] += 1

        for fm in SH_FINDING_RE.finditer(line):
            finding_cats[fm.group(1)] += 1

        if SH_FAIL_CALL_RE.search(line):
            fail_calls += 1
        fail_assigns += len(SH_FAIL_ASSIGN_RE.findall(line))
        bad_count += len(SH_BAD_RE.findall(line))
        nonzero_returns += len(SH_NONZERO_RETURN_RE.findall(line))
        nonzero_exits += len(SH_NONZERO_EXIT_RE.findall(line))

    return {
        "thresholds": thresholds,
        "cmp_nums": cmp_nums,
        "guard_defs": guard_defs,
        "guard_calls": guard_calls,
        "finding_cats": finding_cats,
        "fail_calls": fail_calls,
        "fail_assigns": fail_assigns,
        "bad_count": bad_count,
        "nonzero_returns": nonzero_returns,
        "nonzero_exits": nonzero_exits,
        "invariant_branches": count_multiline_invariant_branches(lines),
        "arrays": extract_bash_array_entries(lines, {"BANNED"}),
    }


def python_block_violations(old_src: str, new_src: str, context: str) -> list[str]:
    saved = list(violations)
    violations.clear()
    compare_python_sources(old_src, new_src, context=context)
    out = list(violations)
    violations[:] = saved
    return out


def match_python_heredocs(old_pys: list[tuple[str, str]], new_pys: list[tuple[str, str]]) -> None:
    if len(new_pys) == len(old_pys):
        for idx, (o_tag, o_body) in enumerate(old_pys):
            compare_python_sources(o_body, new_pys[idx][1], context=f"heredoc[{idx}:{o_tag}]")
        return

    # Fast path: exact body subsequence match handles pure insertions anywhere (including before existing blocks).
    exact_pos = 0
    exact_ok = True
    for o_idx, (_o_tag, o_body) in enumerate(old_pys):
        limit = len(new_pys) - (len(old_pys) - o_idx) + 1
        found = None
        for n_idx in range(exact_pos, limit):
            if new_pys[n_idx][1] == o_body:
                found = n_idx
                break
        if found is None:
            exact_ok = False
            break
        exact_pos = found + 1
    if exact_ok:
        return

    m, n = len(old_pys), len(new_pys)
    if m * n > 100:
        for idx, (o_tag, o_body) in enumerate(old_pys):
            compare_python_sources(o_body, new_pys[idx][1], context=f"heredoc[{idx}:{o_tag}]")
        return

    # Order-preserving DP maximizing total text similarity (ties broken by fewer violations, tag match).
    # Preferring similarity keeps an unrelated newly inserted block from masking a weakened original block.
    pair_cache: dict[tuple[int, int], tuple[list[str], float, int]] = {}
    for i in range(m):
        o_tag, o_body = old_pys[i]
        for j in range(n):
            n_tag, n_body = new_pys[j]
            if o_body == n_body:
                pair_cache[(i, j)] = ([], 1.0, 0 if o_tag == n_tag else 1)
            else:
                vs = python_block_violations(o_body, n_body, context=f"heredoc[{i}:{o_tag}]")
                sim = difflib.SequenceMatcher(None, o_body, n_body).ratio()
                pair_cache[(i, j)] = (vs, sim, 0 if o_tag == n_tag else 1)

    inf = (10**9, 10**9, 10**9)
    dp: list[list[tuple[float, int, int]]] = [[inf] * (n + 1) for _ in range(m + 1)]
    choice: list[list[int]] = [[-1] * (n + 1) for _ in range(m + 1)]
    for j in range(n + 1):
        dp[m][j] = (0.0, 0, 0)
    for i in range(m - 1, -1, -1):
        for j in range(n - (m - i), -1, -1):
            best = inf
            best_k = -1
            for k in range(j, n - (m - i) + 1):
                vs, sim, tag_pen = pair_cache[(i, k)]
                sub = dp[i + 1][k + 1]
                cost = (-sim + sub[0], len(vs) + sub[1], tag_pen + sub[2])
                if cost < best:
                    best = cost
                    best_k = k
            dp[i][j] = best
            choice[i][j] = best_k

    cur_j = 0
    for i in range(m):
        k = choice[i][cur_j]
        violations.extend(pair_cache[(i, k)][0])
        cur_j = k + 1


def compare_shell_sources(old_src: str, new_src: str) -> None:
    old_sh, old_pys = split_shell_and_python_heredocs(old_src)
    new_sh, new_pys = split_shell_and_python_heredocs(new_src)

    old_f = extract_shell_facts(old_sh)
    new_f = extract_shell_facts(new_sh)

    for var, old_list in sorted(old_f["thresholds"].items()):
        new_list = new_f["thresholds"].get(var, [])
        if len(new_list) < len(old_list):
            add_violation(f"removed shell threshold {var} ({len(old_list)} -> {len(new_list)})")
            continue
        direction = direction_of(var)
        for o_item, n_item in zip(old_list, new_list):
            ov, nv = o_item["val"], n_item["val"]
            if ov is not None and nv is not None:
                if is_loosening(direction, ov, nv):
                    kind = "lowered floor" if direction == "floor" else "raised ceiling"
                    add_violation(f"{kind} for shell threshold {var} ({ov} -> {nv})")
            elif o_item["src"] != n_item["src"]:
                add_violation(f"non-constant shell threshold changed for {var} ({o_item['src']} -> {n_item['src']})")
        if len(new_list) > len(old_list):
            known_vals = [o_item["val"] for o_item in old_list if o_item["val"] is not None]
            baseline = (max(known_vals) if direction == "floor" else min(known_vals)) if known_vals else None
            for n_item in new_list[len(old_list):]:
                nv = n_item["val"]
                if nv is None:
                    add_violation(f"added non-constant shell threshold reassignment for {var} ({n_item['src']})")
                elif baseline is None:
                    add_violation(f"added shell threshold reassignment for {var} without baseline ({n_item['src']})")
                elif is_loosening(direction, baseline, nv):
                    kind = "lowered floor" if direction == "floor" else "raised ceiling"
                    add_violation(f"added {kind} reassignment for shell threshold {var} (baseline {baseline} -> {nv})")

    for op, old_vals in sorted(old_f["cmp_nums"].items()):
        new_vals = new_f["cmp_nums"].get(op, [])
        direction = "floor" if op in ("lt", "ge") else "ceiling"
        if len(new_vals) < len(old_vals):
            add_violation(f"removed numeric shell comparison -{op} ({len(old_vals)} -> {len(new_vals)})")
            continue
        if len(new_vals) == len(old_vals):
            for ov, nv in zip(old_vals, new_vals):
                if is_loosening(direction, ov, nv):
                    kind = "lowered floor" if direction == "floor" else "raised ceiling"
                    add_violation(f"{kind} in shell -{op} comparison ({ov} -> {nv})")
        else:
            # Pure insertions keep all old values in order; otherwise compare pairwise.
            idx = 0
            for nv in new_vals:
                if idx < len(old_vals) and nv == old_vals[idx]:
                    idx += 1
            if idx < len(old_vals):
                for ov, nv in zip(old_vals, new_vals):
                    if is_loosening(direction, ov, nv):
                        kind = "lowered floor" if direction == "floor" else "raised ceiling"
                        add_violation(f"{kind} in shell -{op} comparison ({ov} -> {nv})")

    for arr_name, old_entries in old_f["arrays"].items():
        new_entries = new_f["arrays"].get(arr_name)
        if new_entries is None:
            add_violation(f"removed shell array {arr_name}")
            continue
        for missing in sorted(old_entries - new_entries):
            add_violation(f"removed entry from {arr_name}: {missing}")

    for fn in sorted(old_f["guard_defs"] - new_f["guard_defs"]):
        add_violation(f"removed shell guard function {fn}")

    for tok, old_cnt in sorted(old_f["guard_calls"].items()):
        new_cnt = new_f["guard_calls"].get(tok, 0)
        if new_cnt < old_cnt:
            add_violation(f"removed shell guard call {tok} ({old_cnt} -> {new_cnt})")

    for cat, old_cnt in sorted(old_f["finding_cats"].items()):
        new_cnt = new_f["finding_cats"].get(cat, 0)
        if new_cnt < old_cnt:
            add_violation(f"removed finding check '{cat}' ({old_cnt} -> {new_cnt})")

    for label, key in (
        ("fail assertion call", "fail_calls"),
        ("fail=1 assignment", "fail_assigns"),
        ("bad check", "bad_count"),
        ("non-zero return", "nonzero_returns"),
        ("non-zero exit", "nonzero_exits"),
        ("invariant failure branch", "invariant_branches"),
    ):
        ov, nv = old_f[key], new_f[key]
        if nv < ov:
            add_violation(f"removed {label} ({ov} -> {nv})")

    if len(new_pys) < len(old_pys):
        add_violation(f"removed embedded Python block ({len(old_pys)} -> {len(new_pys)})")
    else:
        match_python_heredocs(old_pys, new_pys)


if rel.endswith(".py"):
    compare_python_sources(old_text, new_text)
elif rel.endswith(".json"):
    compare_json_sources(old_text, new_text)
elif rel.endswith(".sh"):
    compare_shell_sources(old_text, new_text)
else:
    add_violation("unsupported monotonic-guarded file type")

if violations:
    for v in violations:
        print(v)
    sys.exit(1)
sys.exit(0)
PY
}

collect_monotonic_candidates() {
  {
    jq -r '.[]' <<<"$files" 2>/dev/null || true
    awk '
      /^--- a\// { sub(/^--- a\//, ""); print; next }
      /^\+\+\+ b\// { sub(/^\+\+\+ b\//, ""); print; next }
      /^rename from / { sub(/^rename from /, ""); print; next }
      /^rename to / { sub(/^rename to /, ""); print; next }
    ' <<<"$diff"
  } | awk 'NF && !seen[$0]++'
}

check_monotonic_guards() {
  local f base_sha merge_base tmp_dir old_blob new_blob v_out v_rc
  local -a candidates=() guarded=() flagged=() violations=()

  while IFS= read -r f; do
    monotonic_guarded_path "$f" && candidates+=("$f")
  done < <(collect_monotonic_candidates)

  [ "${#candidates[@]}" -gt 0 ] || return 0

  base_sha=$(field .baseRefOid)
  ensure_commit_in_store "$head" || die "cannot read head $head for monotonic guard check"
  ensure_commit_in_store "$base_sha" || die "cannot read base $base_sha for monotonic guard check"
  merge_base=$(git merge-base "$base_sha" "$head" 2>/dev/null) || die "cannot find merge base for monotonic guard check"

  while IFS= read -r f; do
    monotonic_guarded_path "$f" && candidates+=("$f")
  done < <(git diff --name-only --no-renames "$merge_base" "$head" 2>/dev/null || true)

  while IFS= read -r f; do
    [ -n "$f" ] && guarded+=("$f")
  done < <(printf '%s\n' "${candidates[@]}" | awk 'NF && !seen[$0]++')

  [ "${#guarded[@]}" -gt 0 ] || return 0

  tmp_dir=$(mktemp -d) || die "cannot create temp dir for monotonic guard check"
  for f in "${guarded[@]}"; do
    local has_old=false has_new=false base_tree="" head_tree=""
    base_tree=$(git ls-tree --name-only "$merge_base" -- "$f" 2>/dev/null) || {
      rm -rf "$tmp_dir"
      die "cannot inspect $f at merge-base $merge_base"
    }
    head_tree=$(git ls-tree --name-only "$head" -- "$f" 2>/dev/null) || {
      rm -rf "$tmp_dir"
      die "cannot inspect $f at head $head"
    }
    [ -n "$base_tree" ] && has_old=true
    [ -n "$head_tree" ] && has_new=true

    if [ "$has_old" = false ] && [ "$has_new" = true ]; then
      continue
    fi
    if [ "$has_old" = true ] && [ "$has_new" = false ]; then
      flagged+=("$f")
      violations+=("$f: deleted or renamed away guarded file")
      continue
    fi
    if [ "$has_old" = false ] && [ "$has_new" = false ]; then
      if awk -v p="$f" '$0 == "--- a/" p || $0 == "+++ b/" p || $0 == "rename from " p || $0 == "rename to " p { found=1 } END { exit found ? 0 : 1 }' <<<"$diff"; then
        flagged+=("$f")
        violations+=("$f: guarded file unreadable at both merge-base and head")
      fi
      continue
    fi

    old_blob="$tmp_dir/old"
    new_blob="$tmp_dir/new"
    if ! git show "$merge_base:$f" >"$old_blob" 2>/dev/null; then
      flagged+=("$f")
      violations+=("$f: cannot read file at merge-base $merge_base")
      continue
    fi
    if ! git show "$head:$f" >"$new_blob" 2>/dev/null; then
      flagged+=("$f")
      violations+=("$f: cannot read file at head $head")
      continue
    fi

    v_rc=0
    v_out=$(monotonic_guard_violations "$f" "$old_blob" "$new_blob" 2>&1) || v_rc=$?
    if [ "$v_rc" -ne 0 ]; then
      flagged+=("$f")
      while IFS= read -r line; do
        [ -n "$line" ] && violations+=("$line")
      done <<<"${v_out:-$f: monotonic guard check failed (exit $v_rc)}"
    fi
  done
  rm -rf "$tmp_dir"

  [ "${#flagged[@]}" -gt 0 ] || return 0

  load_owner_receipts owner "$merge_base..$head" "${flagged[@]}" || die "cannot list commits for monotonic guard check"
  if [ "$owner_receipt_count" -eq 0 ] || [ -n "$owner_receipt_missing" ]; then
    echo "ship: monotonic guard violations:" >&2
    printf '  %s\n' "${violations[@]}" >&2
    refuse "PR loosens monotonic-guarded thresholds/ratchets or removes guards without an Owner-approved: trailer (${violations[0]})"
  fi
}

check_protected_paths() {
  check_owner_only_paths
  check_countersign_gate
  check_monotonic_guards
}
