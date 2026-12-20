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

# True for monotonic-guarded SLA, ratchet, and regression files.
# Changes without an Owner-approved: trailer are refused unless they match the
# strict fail-closed allowlist in monotonic_guard_violations.
monotonic_guarded_path() { # <path>
  case "$1" in
    script/check-pipeline-sla.py|script/check-pipeline-regression.sh|script/tests/check-ci-perf-guards.test.sh|script/team-audit.sh|.agents/ratchets.json) return 0 ;;
  esac
  return 1
}

# Compare merge-base ($1) vs head ($2) for one or more monotonic-guarded paths ($3...).
# Prints one violation per line and returns 0 (allow), 1 (refused), or 2 (error / fail closed).
monotonic_guard_violations() { # <base-sha> <head-sha> <path>...
  local base_sha=$1 head_sha=$2
  shift 2
  [ "$#" -gt 0 ] || return 0
  python3 - "$base_sha" "$head_sha" "$@" <<'PY'
import ast
import copy
import difflib
import json
import math
import re
import subprocess
import sys

CEILING_RE = re.compile(r"(?:^|[_-])(?:max(?:_|$)|ceiling|limit|budget|minutes|seconds|timeout|sla|threshold|cap)(?:$|[_-])", re.I)
FLOOR_RE = re.compile(r"(?:^|[_-])(?:gh_limit|floor|min(?:_|$))", re.I)
GH_LIMIT_RE = re.compile(r"(?:^|[_-])gh_limit(?:$|[_-])", re.I)
UPPER_CONST_RE = re.compile(r"^[A-Z][A-Z0-9_]*$")
PY_GUARD_FUNC_RE = re.compile(r"^(?:check_|_evaluate_|test_)")
PY_TOP_CALL_FUNC_RE = re.compile(r"^(?:check_|test_)")
SH_GUARD_FUNC_RE = re.compile(r"^(?:check_|test_|verify_)")
NUM_LIT_RE = re.compile(r"^\d+(?:\.\d+)?$")
VAR_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
ASSIGN_OP_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)(?:\[[^\]]*\])?\+?=")
PY_FORBIDDEN_CALLS = frozenset(("exec", "eval", "compile", "globals", "setattr", "delattr", "__import__"))
PY_FORBIDDEN_MUTATING_DUNDERS = frozenset(("__setattr__", "__setitem__", "__delattr__", "__delitem__"))
PY_MUTATING_METHODS = frozenset((
    "clear",
    "update",
    "pop",
    "popitem",
    "insert",
    "append",
    "extend",
    "remove",
    "reverse",
    "sort",
    "setdefault",
    "add",
    "discard",
    "difference_update",
    "intersection_update",
    "symmetric_difference_update",
)) | PY_FORBIDDEN_MUTATING_DUNDERS
SH_PROTECTED_ENV_VARS = frozenset((
    "PATH",
    "IFS",
    "BASH_ENV",
    "ENV",
    "CDPATH",
    "PYTHONPATH",
    "LD_PRELOAD",
    "DYLD_INSERT_LIBRARIES",
))
SH_FORBIDDEN_CMDS = frozenset(("eval", "source", ".", "alias", "trap", "shopt", "exec", "builtin", "let"))
SH_DECL_CMDS = frozenset(("declare", "typeset", "local", "readonly", "export"))
SH_READ_CMDS = frozenset(("read", "mapfile", "readarray"))
SH_CMD_KEYWORDS = frozenset(("then", "do", "else", "elif", "!", "time"))
SH_OPERATORS = (";;", ";&", ";;&", "&&", "||", "|&", "<<<", "<<-", "<<", ">>", "<>", ">|", "&>", "&>>", ";", "|", "&", "(", ")", "{", "}", "\n")
SH_PY_HEREDOC_RE = re.compile(r"(?<!<)<<(-?)'([A-Za-z_][A-Za-z0-9_]*)'")
SH_PY_CMD_RE = re.compile(r"(?:^|[\s;|&(!])python3?(?:\s|$)")
SH_ARR_OPEN_RE = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)=\(\s*(?:#.*)?$")
SH_ARR_CLOSE_RE = re.compile(r"^\s*\)\s*(?:#.*)?$")
SH_SINGLE_QUOTED_ENTRY_RE = re.compile(r"^\s*'[^']*'\s*(?:#.*)?$")
SH_DOUBLE_QUOTED_ENTRY_RE = re.compile(r'^\s*"(?:[^"\\$`]|\\[^$`])*"\s*(?:#.*)?$')
SH_PARAM_ASSIGN_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?:\[[^\]]*\])?:?=")
SH_PARAM_REF_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)|(?<!\\)\$([A-Za-z_][A-Za-z0-9_]*)")
SH_THRESHOLD_LINE_RE = re.compile(
    r'^([A-Za-z_][A-Za-z0-9_]*)=(?:"\$\{[A-Za-z_][A-Za-z0-9_]*:-\d+(?:\.\d+)?\}"|"\$\{[A-Za-z_][A-Za-z0-9_]*-\d+(?:\.\d+)?\}"|"\d+(?:\.\d+)?"|\'\d+(?:\.\d+)?\'|\d+(?:\.\d+)?)[ \t]*$'
)
SH_ARITH_MUT_RE = re.compile(
    r"(?:\b([A-Za-z_][A-Za-z0-9_]*)\s*(?:\+\+|--|[+\-*/%&|^]?=(?!=))|(?:\+\+|--)\s*([A-Za-z_][A-Za-z0-9_]*)\b)"
)
SH_BAD_SET_RE = re.compile(r"^\+[a-zA-Z]")


class GuardError(Exception):
    pass


def classify_threshold(name):
    low = (name or "").lower()
    if GH_LIMIT_RE.search(low):
        return "floor"
    has_floor = bool(FLOOR_RE.search(low))
    has_ceiling = bool(CEILING_RE.search(low))
    if has_floor and not has_ceiling:
        return "floor"
    if has_ceiling and not has_floor:
        return "ceiling"
    if has_floor and has_ceiling:
        # e.g. min_size_minutes is ambiguous; fail closed unless exact gh_limit handled above.
        return None
    return None


def is_finite_number(val):
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return False
    if isinstance(val, float) and not math.isfinite(val):
        return False
    return True


def read_blob(rev, path):
    """Return (exists, text) for regular blob at rev:path; raise GuardError on unreadable/non-regular."""
    ls = subprocess.run(
        ["git", "ls-tree", "-z", rev, "--", path],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if ls.returncode != 0:
        raise GuardError(f"git ls-tree failed for {rev}:{path}: {ls.stderr.decode('utf-8', 'replace').strip()}")
    if not ls.stdout:
        return False, None
    entry = ls.stdout.split(b"\0", 1)[0]
    try:
        meta, _name = entry.split(b"\t", 1)
        mode, obj_type, oid = meta.decode("ascii").split(" ")
    except Exception as exc:
        raise GuardError(f"malformed ls-tree entry for {rev}:{path}: {exc}") from exc
    if obj_type != "blob" or mode not in ("100644", "100755"):
        raise GuardError(f"{path} at {rev[:12]} is not a regular file (mode={mode}, type={obj_type})")
    cat = subprocess.run(
        ["git", "cat-file", "blob", oid],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if cat.returncode != 0:
        raise GuardError(f"cannot read blob {oid} for {rev}:{path}: {cat.stderr.decode('utf-8', 'replace').strip()}")
    try:
        return True, cat.stdout.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise GuardError(f"non-UTF-8 content in {rev}:{path}: {exc}") from exc


# ---------------------------------------------------------------------------
# RULE 1: Strict JSON (.agents/ratchets.json)
# ---------------------------------------------------------------------------
def _reject_json_constant(val):
    raise ValueError(f"non-finite JSON constant not allowed: {val}")


def _no_dup_pairs(pairs):
    obj = {}
    for k, v in pairs:
        if k in obj:
            raise ValueError(f"duplicate JSON key: {k!r}")
        obj[k] = v
    return obj


def _parse_strict_json(src):
    return json.loads(src, parse_constant=_reject_json_constant, object_pairs_hook=_no_dup_pairs)


def _check_json_finite(val, path):
    if isinstance(val, dict):
        for k, v in val.items():
            _check_json_finite(v, f"{path}.{k}" if path else k)
    elif isinstance(val, list):
        _check_no_dup_ids(val, path)
        for idx, item in enumerate(val):
            _check_json_finite(item, f"{path}[{idx}]")
    elif isinstance(val, float) and not math.isfinite(val):
        raise ValueError(f"non-finite JSON number at {path}: {val}")


def _detect_id_key(items):
    if not items or not all(isinstance(x, dict) for x in items):
        return None
    for key in ("id", "name"):
        if all(key in x and isinstance(x[key], str) and x[key] for x in items):
            return key
    return None


def _check_no_dup_ids(items, path):
    if not items or not all(isinstance(x, dict) for x in items):
        return
    for key in ("id", "name"):
        present = [x[key] for x in items if key in x and isinstance(x[key], str)]
        if len(present) != len(set(present)):
            raise ValueError(f"duplicate {key!r} in JSON array at {path or '$'}")


def _compare_json_values(old_val, new_val, key_name, path, violations):
    if is_finite_number(old_val):
        if not is_finite_number(new_val):
            violations.append(f"JSON {path}: numeric value changed to non-numeric")
            return
        if new_val == old_val:
            return
        kind = classify_threshold(key_name)
        if kind == "ceiling":
            if new_val > old_val:
                violations.append(f"JSON {path}: ceiling raised ({old_val} -> {new_val})")
        elif kind == "floor":
            if new_val < old_val:
                violations.append(f"JSON {path}: floor lowered ({old_val} -> {new_val})")
        else:
            violations.append(f"JSON {path}: pre-existing numeric key changed ({old_val} -> {new_val})")
        return

    if isinstance(old_val, bool) or old_val is None or isinstance(old_val, str):
        if type(old_val) is not type(new_val) or old_val != new_val:
            violations.append(f"JSON {path}: non-numeric value changed")
        return

    if isinstance(old_val, dict):
        if not isinstance(new_val, dict):
            violations.append(f"JSON {path}: object changed type")
            return
        for k, ov in old_val.items():
            sub_path = f"{path}.{k}" if path else k
            if k not in new_val:
                violations.append(f"JSON {sub_path}: pre-existing key removed")
                continue
            _compare_json_values(ov, new_val[k], k, sub_path, violations)
        return

    if isinstance(old_val, list):
        if not isinstance(new_val, list):
            violations.append(f"JSON {path}: array changed type")
            return
        id_key = _detect_id_key(old_val)
        if id_key is not None:
            if not all(isinstance(x, dict) and id_key in x and isinstance(x[id_key], str) and x[id_key] for x in new_val):
                violations.append(f"JSON {path}: array items must all be objects with non-empty {id_key!r}")
                return
            old_map = {x[id_key]: x for x in old_val}
            new_map = {x[id_key]: x for x in new_val}
            if len(old_map) != len(old_val):
                violations.append(f"JSON {path}: duplicate {id_key!r} in base array")
                return
            if len(new_map) != len(new_val):
                violations.append(f"JSON {path}: duplicate {id_key!r} in head array")
                return
            for item_id, o_item in old_map.items():
                if item_id not in new_map:
                    violations.append(f"JSON {path}[{id_key}={item_id}]: pre-existing entry removed")
                    continue
                _compare_json_values(o_item, new_map[item_id], key_name, f"{path}[{id_key}={item_id}]", violations)
            return
        if len(new_val) < len(old_val):
            violations.append(f"JSON {path}: array shortened ({len(old_val)} -> {len(new_val)})")
            return
        for idx, ov in enumerate(old_val):
            _compare_json_values(ov, new_val[idx], key_name, f"{path}[{idx}]", violations)
        return

    violations.append(f"JSON {path}: unsupported value type")


def compare_json_sources(old_src, new_src, label, violations):
    try:
        new_data = _parse_strict_json(new_src)
        _check_json_finite(new_data, "")
    except ValueError as exc:
        violations.append(f"{label}: invalid strict JSON in head ({exc})")
        return
    if not isinstance(new_data, dict):
        violations.append(f"{label}: root JSON value must be an object")
        return
    if old_src is None:
        return
    try:
        old_data = _parse_strict_json(old_src)
        _check_json_finite(old_data, "")
    except ValueError as exc:
        violations.append(f"{label}: invalid strict JSON in base ({exc})")
        return
    if not isinstance(old_data, dict):
        violations.append(f"{label}: base root JSON value must be an object")
        return
    _compare_json_values(old_data, new_data, "", "", violations)


# ---------------------------------------------------------------------------
# RULE 2: Python AST allowlist
# ---------------------------------------------------------------------------
def _stmt_key(stmt):
    if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef)):
        return ("def", stmt.name)
    if isinstance(stmt, ast.ClassDef):
        return ("class", stmt.name)
    if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
        return ("assign", stmt.targets[0].id)
    if isinstance(stmt, ast.AnnAssign) and stmt.simple and isinstance(stmt.target, ast.Name):
        return ("annassign", stmt.target.id)
    return ("dump", ast.dump(stmt))


def _collect_target_names(target, out):
    if isinstance(target, ast.Name):
        out.add(target.id)
    elif isinstance(target, (ast.Tuple, ast.List)):
        for elt in target.elts:
            _collect_target_names(elt, out)
    elif isinstance(target, ast.Starred):
        _collect_target_names(target.value, out)


def _collect_top_level_names(stmts):
    names = set()

    def walk_block(node_list):
        for stmt in node_list:
            if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                names.add(stmt.name)
            elif isinstance(stmt, ast.Assign):
                for t in stmt.targets:
                    _collect_target_names(t, names)
            elif isinstance(stmt, (ast.AnnAssign, ast.AugAssign)):
                _collect_target_names(stmt.target, names)
            elif isinstance(stmt, (ast.Import, ast.ImportFrom)):
                for alias in stmt.names:
                    names.add(alias.asname or alias.name.split(".", 1)[0])
            elif isinstance(stmt, (ast.If, ast.For, ast.AsyncFor, ast.While, ast.With, ast.AsyncWith, ast.Try)):
                for field_name in ("body", "orelse", "finalbody"):
                    sub = getattr(stmt, field_name, None)
                    if isinstance(sub, list):
                        walk_block(sub)
                for h in getattr(stmt, "handlers", []):
                    if h.name:
                        names.add(h.name)
                    walk_block(h.body)

    walk_block(stmts)
    return names


def _is_pure_literal_node(node):
    if isinstance(node, ast.Constant):
        val = node.value
        if isinstance(val, float) and not math.isfinite(val):
            return False
        return val is None or isinstance(val, (bool, int, float, str, bytes))
    if isinstance(node, (ast.Tuple, ast.List, ast.Set)):
        return all(_is_pure_literal_node(elt) for elt in node.elts)
    if isinstance(node, ast.Dict):
        return all(k is not None and _is_pure_literal_node(k) and _is_pure_literal_node(v) for k, v in zip(node.keys, node.values))
    return False


def _is_nonneg_number_literal(node):
    if not isinstance(node, ast.Constant):
        return False, None
    val = node.value
    if not is_finite_number(val) or val < 0:
        return False, None
    return True, val


def _is_safe_arg_expr(node):
    if isinstance(node, ast.Name):
        return True
    if isinstance(node, ast.Constant):
        val = node.value
        if isinstance(val, float) and not math.isfinite(val):
            return False
        return val is None or isinstance(val, (bool, int, float, str, bytes))
    if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name):
        return True
    return False


def _is_safe_guard_call(node, allowed_funcs):
    if not isinstance(node, ast.Call):
        return False
    if not isinstance(node.func, ast.Name) or node.func.id not in allowed_funcs:
        return False
    for arg in node.args:
        if isinstance(arg, ast.Starred) or not _is_safe_arg_expr(arg):
            return False
    for kw in node.keywords:
        if kw.arg is None or not _is_safe_arg_expr(kw.value):
            return False
    return True


def _is_fresh_container_expr(node):
    if isinstance(node, (ast.List, ast.Dict, ast.Set, ast.ListComp, ast.DictComp, ast.SetComp)):
        return True
    if (
        isinstance(node, ast.Call)
        and isinstance(node.func, ast.Name)
        and node.func.id in ("list", "dict", "set")
        and not node.args
        and not node.keywords
    ):
        return True
    return False


def _is_fresh_scalar_expr(node):
    if isinstance(node, ast.Constant):
        val = node.value
        if isinstance(val, float) and not math.isfinite(val):
            return False
        return val is None or isinstance(val, (bool, int, float, str, bytes))
    return False


def _collect_func_arg_names(args_node, out):
    for a in getattr(args_node, "posonlyargs", []):
        out.add(a.arg)
    for a in args_node.args:
        out.add(a.arg)
    for a in args_node.kwonlyargs:
        out.add(a.arg)
    if args_node.vararg:
        out.add(args_node.vararg.arg)
    if args_node.kwarg:
        out.add(args_node.kwarg.arg)


def _analyze_new_python_locals(root_node, old_names):
    """Return (pure_containers, pure_scalars, tainted) for a newly added Python function."""
    local_containers = set()
    local_scalars = set()
    tainted = set(old_names)

    for sub in ast.walk(root_node):
        if isinstance(sub, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)):
            _collect_func_arg_names(sub.args, tainted)
            if sub is not root_node and isinstance(sub, (ast.FunctionDef, ast.AsyncFunctionDef)):
                tainted.add(sub.name)
        elif isinstance(sub, ast.ClassDef):
            tainted.add(sub.name)
        elif isinstance(sub, (ast.For, ast.AsyncFor, ast.comprehension)):
            _collect_target_names(sub.target, tainted)
        elif isinstance(sub, (ast.With, ast.AsyncWith)):
            for item in sub.items:
                if item.optional_vars is not None:
                    _collect_target_names(item.optional_vars, tainted)
        elif isinstance(sub, ast.ExceptHandler):
            if sub.name:
                tainted.add(sub.name)
        elif isinstance(sub, ast.NamedExpr):
            _collect_target_names(sub.target, tainted)
        elif isinstance(sub, ast.Assign):
            if len(sub.targets) == 1 and isinstance(sub.targets[0], ast.Name):
                name = sub.targets[0].id
                if _is_fresh_container_expr(sub.value):
                    local_containers.add(name)
                elif _is_fresh_scalar_expr(sub.value):
                    local_scalars.add(name)
                else:
                    tainted.add(name)
            else:
                for tgt in sub.targets:
                    _collect_target_names(tgt, tainted)
        elif isinstance(sub, ast.AnnAssign):
            if sub.value is None:
                continue
            if sub.simple and isinstance(sub.target, ast.Name):
                name = sub.target.id
                if _is_fresh_container_expr(sub.value):
                    local_containers.add(name)
                elif _is_fresh_scalar_expr(sub.value):
                    local_scalars.add(name)
                else:
                    tainted.add(name)
            else:
                _collect_target_names(sub.target, tainted)

    pure_containers = local_containers - tainted
    pure_scalars = local_scalars - tainted - pure_containers
    return pure_containers, pure_scalars, tainted


def _check_new_python_code(node, label, old_names, check_mutations, violations):
    pure_containers = set()
    pure_scalars = set()
    allowed_mut_attrs = set()
    if check_mutations:
        pure_containers, pure_scalars, _tainted = _analyze_new_python_locals(node, old_names)
        for sub in ast.walk(node):
            if (
                isinstance(sub, ast.Call)
                and isinstance(sub.func, ast.Attribute)
                and sub.func.attr in PY_MUTATING_METHODS
                and sub.func.attr not in PY_FORBIDDEN_MUTATING_DUNDERS
                and isinstance(sub.func.value, ast.Name)
                and sub.func.value.id in pure_containers
            ):
                allowed_mut_attrs.add(id(sub.func))

    def check_assign_target(tgt):
        if isinstance(tgt, ast.Attribute):
            violations.append(f"{label}: attribute assignment (.{tgt.attr}) not allowed in newly added function")
        elif isinstance(tgt, ast.Subscript):
            if not (isinstance(tgt.value, ast.Name) and tgt.value.id in pure_containers):
                violations.append(f"{label}: subscript assignment on non-local object not allowed in newly added function")
        elif isinstance(tgt, (ast.Tuple, ast.List)):
            for elt in tgt.elts:
                check_assign_target(elt)
        elif isinstance(tgt, ast.Starred):
            check_assign_target(tgt.value)

    def check_delete_target(tgt):
        if isinstance(tgt, ast.Name):
            if tgt.id not in pure_containers and tgt.id not in pure_scalars:
                violations.append(f"{label}: del on non-local name {tgt.id!r} not allowed in newly added function")
        elif isinstance(tgt, ast.Subscript):
            if not (isinstance(tgt.value, ast.Name) and tgt.value.id in pure_containers):
                violations.append(f"{label}: subscript delete on non-local object not allowed in newly added function")
        elif isinstance(tgt, ast.Attribute):
            violations.append(f"{label}: attribute delete (.{tgt.attr}) not allowed in newly added function")
        elif isinstance(tgt, (ast.Tuple, ast.List)):
            for elt in tgt.elts:
                check_delete_target(elt)
        else:
            violations.append(f"{label}: unsupported del target in newly added function")

    for sub in ast.walk(node):
        if isinstance(sub, ast.Call):
            if isinstance(sub.func, ast.Name) and sub.func.id in PY_FORBIDDEN_CALLS:
                violations.append(f"{label}: forbidden call {sub.func.id}() in newly added Python code")
            elif isinstance(sub.func, ast.Attribute) and sub.func.attr in PY_FORBIDDEN_CALLS:
                violations.append(f"{label}: forbidden call .{sub.func.attr}() in newly added Python code")
        if check_mutations:
            if isinstance(sub, (ast.Import, ast.ImportFrom)):
                violations.append(f"{label}: import statement not allowed in newly added function")
            if isinstance(sub, (ast.Global, ast.Nonlocal)):
                violations.append(f"{label}: global/nonlocal statement not allowed in newly added function")
            if isinstance(sub, (ast.Assign, ast.AnnAssign)):
                targets = sub.targets if isinstance(sub, ast.Assign) else [sub.target]
                for tgt in targets:
                    check_assign_target(tgt)
            elif isinstance(sub, ast.AugAssign):
                tgt = sub.target
                if isinstance(tgt, ast.Attribute):
                    violations.append(f"{label}: augmented attribute assignment (.{tgt.attr}) not allowed in newly added function")
                elif isinstance(tgt, ast.Subscript):
                    if not (isinstance(tgt.value, ast.Name) and tgt.value.id in pure_containers):
                        violations.append(f"{label}: augmented subscript assignment on non-local object not allowed in newly added function")
                elif isinstance(tgt, ast.Name):
                    if tgt.id not in pure_containers and tgt.id not in pure_scalars:
                        violations.append(f"{label}: augmented assignment on non-local name {tgt.id!r} not allowed in newly added function")
            elif isinstance(sub, ast.Delete):
                for tgt in sub.targets:
                    check_delete_target(tgt)
            if isinstance(sub, ast.Attribute):
                if sub.attr in PY_MUTATING_METHODS and id(sub) not in allowed_mut_attrs:
                    violations.append(f"{label}: mutating method .{sub.attr} on non-local object not allowed in newly added function")
                if sub.attr in ("__dict__", "__globals__", "__builtins__", "__subclasses__"):
                    violations.append(f"{label}: attribute {sub.attr} not allowed in newly added function")
                if sub.attr == "modules" and isinstance(sub.value, ast.Name) and sub.value.id == "sys":
                    violations.append(f"{label}: sys.modules access not allowed in newly added function")


def _match_top_level_stmts(old_body, new_body):
    n, m = len(old_body), len(new_body)
    old_dumps = [ast.dump(s) for s in old_body]
    new_dumps = [ast.dump(s) for s in new_body]
    old_keys = [_stmt_key(s) for s in old_body]
    new_keys = [_stmt_key(s) for s in new_body]

    dp = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        od, ok = old_dumps[i], old_keys[i]
        for j in range(m - 1, -1, -1):
            best = dp[i + 1][j]
            if dp[i][j + 1] > best:
                best = dp[i][j + 1]
            if od == new_dumps[j]:
                cand = dp[i + 1][j + 1] + 2
                if cand > best:
                    best = cand
            elif ok[0] != "dump" and ok == new_keys[j]:
                cand = dp[i + 1][j + 1] + 1
                if cand > best:
                    best = cand
            dp[i][j] = best

    pairs = []
    i = j = 0
    while i < n and j < m:
        if old_dumps[i] == new_dumps[j] and dp[i][j] == dp[i + 1][j + 1] + 2:
            pairs.append((i, j, True))
            i += 1
            j += 1
        elif old_keys[i][0] != "dump" and old_keys[i] == new_keys[j] and dp[i][j] == dp[i + 1][j + 1] + 1:
            pairs.append((i, j, False))
            i += 1
            j += 1
        elif dp[i + 1][j] >= dp[i][j + 1]:
            i += 1
        else:
            j += 1
    return pairs


def _check_seq_append_calls(old_val, new_val, allowed_funcs):
    if not ((isinstance(old_val, ast.List) and isinstance(new_val, ast.List)) or (isinstance(old_val, ast.Tuple) and isinstance(new_val, ast.Tuple))):
        return False
    if len(new_val.elts) <= len(old_val.elts):
        return False
    for oe, ne in zip(old_val.elts, new_val.elts):
        if ast.dump(oe) != ast.dump(ne):
            return False
    for extra in new_val.elts[len(old_val.elts):]:
        if not _is_safe_guard_call(extra, allowed_funcs):
            return False
    return True


def _check_assign_seq_append(old_stmt, new_stmt, allowed_funcs):
    if isinstance(old_stmt, ast.Assign) and isinstance(new_stmt, ast.Assign):
        if [ast.dump(t) for t in old_stmt.targets] != [ast.dump(t) for t in new_stmt.targets]:
            return False
        return _check_seq_append_calls(old_stmt.value, new_stmt.value, allowed_funcs)
    if isinstance(old_stmt, ast.AnnAssign) and isinstance(new_stmt, ast.AnnAssign):
        if ast.dump(old_stmt.target) != ast.dump(new_stmt.target):
            return False
        if (ast.dump(old_stmt.annotation) if old_stmt.annotation else None) != (ast.dump(new_stmt.annotation) if new_stmt.annotation else None):
            return False
        if old_stmt.value is None or new_stmt.value is None:
            return False
        return _check_seq_append_calls(old_stmt.value, new_stmt.value, allowed_funcs)
    return False


def _fn_signature_dump(fn):
    clone = copy.copy(fn)
    clone.body = []
    return ast.dump(clone)


def _check_constant_tightening(old_stmt, new_stmt):
    name = None
    if isinstance(old_stmt, ast.Assign) and isinstance(new_stmt, ast.Assign):
        if len(old_stmt.targets) == 1 and len(new_stmt.targets) == 1 and isinstance(old_stmt.targets[0], ast.Name) and isinstance(new_stmt.targets[0], ast.Name):
            if old_stmt.targets[0].id != new_stmt.targets[0].id:
                return False, "target name changed"
            name = old_stmt.targets[0].id
            ov_node, nv_node = old_stmt.value, new_stmt.value
        else:
            return False, "unsupported assignment target"
    elif isinstance(old_stmt, ast.AnnAssign) and isinstance(new_stmt, ast.AnnAssign):
        if old_stmt.simple and new_stmt.simple and isinstance(old_stmt.target, ast.Name) and isinstance(new_stmt.target, ast.Name):
            if old_stmt.target.id != new_stmt.target.id:
                return False, "target name changed"
            if (ast.dump(old_stmt.annotation) if old_stmt.annotation else None) != (ast.dump(new_stmt.annotation) if new_stmt.annotation else None):
                return False, "annotation changed"
            name = old_stmt.target.id
            ov_node, nv_node = old_stmt.value, new_stmt.value
        else:
            return False, "unsupported annotated assignment"
    else:
        return False, "not a constant assignment"

    ok_old, ov = _is_nonneg_number_literal(ov_node)
    ok_new, nv = _is_nonneg_number_literal(nv_node)
    if not ok_old or not ok_new:
        return False, f"{name} is not a plain finite non-negative numeric literal"
    kind = classify_threshold(name)
    if kind == "ceiling":
        if nv < ov:
            return True, ""
        return False, f"{name} ceiling not strictly tightened ({ov} -> {nv})"
    if kind == "floor":
        if nv > ov:
            return True, ""
        return False, f"{name} floor not strictly tightened ({ov} -> {nv})"
    return False, f"{name} is not a recognized threshold constant"


def compare_python_sources(old_src, new_src, label, violations):
    try:
        old_tree = ast.parse(old_src)
    except SyntaxError as exc:
        violations.append(f"{label}: base Python failed to parse ({exc})")
        return
    try:
        new_tree = ast.parse(new_src)
    except SyntaxError as exc:
        violations.append(f"{label}: head Python failed to parse ({exc})")
        return

    old_body = old_tree.body
    new_body = new_tree.body
    old_names = _collect_top_level_names(old_body)

    pairs = _match_top_level_stmts(old_body, new_body)
    matched_old = {oi for oi, _nj, _eq in pairs}
    matched_new = {nj for _oi, nj, _eq in pairs}

    for oi in range(len(old_body)):
        if oi not in matched_old:
            violations.append(f"{label}: deleted pre-existing top-level statement ({_stmt_key(old_body[oi])})")

    new_guard_funcs = set()
    new_top_call_funcs = set()
    seen_new_names = set()
    unmatched_new = [nj for nj in range(len(new_body)) if nj not in matched_new]

    # First pass over newly added top-level statements: register brand-new guard functions & validate declarations.
    for nj in unmatched_new:
        stmt = new_body[nj]
        if isinstance(stmt, ast.FunctionDef):
            if stmt.name in old_names or stmt.name in seen_new_names:
                violations.append(f"{label}: newly added function {stmt.name!r} collides with existing name")
                continue
            if not PY_GUARD_FUNC_RE.match(stmt.name):
                violations.append(f"{label}: newly added top-level function {stmt.name!r} must match check_*/_evaluate_*/test_*")
                continue
            if stmt.decorator_list:
                violations.append(f"{label}: decorators not allowed on newly added function {stmt.name!r}")
                continue
            seen_new_names.add(stmt.name)
            new_guard_funcs.add(stmt.name)
            if PY_TOP_CALL_FUNC_RE.match(stmt.name):
                new_top_call_funcs.add(stmt.name)
            _check_new_python_code(stmt, f"{label}:{stmt.name}", old_names, True, violations)
        elif isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
            name = stmt.targets[0].id
            if not UPPER_CONST_RE.match(name):
                violations.append(f"{label}: newly added top-level assignment {name!r} must be UPPER_CASE constant")
                continue
            if name in old_names or name in seen_new_names:
                violations.append(f"{label}: newly added constant {name!r} collides with existing name")
                continue
            if not _is_pure_literal_node(stmt.value):
                violations.append(f"{label}: newly added constant {name!r} must be a pure literal")
                continue
            seen_new_names.add(name)
        elif isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call):
            continue  # validated in second pass after all new_top_call_funcs are registered
        else:
            violations.append(f"{label}: unauthorized newly added top-level statement ({type(stmt).__name__})")

    # Second pass: validate newly added top-level calls.
    for nj in unmatched_new:
        stmt = new_body[nj]
        if isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call):
            if not _is_safe_guard_call(stmt.value, new_top_call_funcs):
                violations.append(f"{label}: top-level call must invoke a newly added check_*/test_* function with safe arguments")

    # Validate modified pre-existing top-level statements against Rule 2(b) and Rule 2(c).
    for oi, nj, is_exact in pairs:
        if is_exact:
            continue
        os_node = old_body[oi]
        ns_node = new_body[nj]
        if isinstance(os_node, (ast.Assign, ast.AnnAssign)):
            ok, reason = _check_constant_tightening(os_node, ns_node)
            if ok:
                continue
            if _check_assign_seq_append(os_node, ns_node, new_guard_funcs):
                continue
            violations.append(f"{label}: pre-existing statement modified outside allowlist ({reason})")
        elif isinstance(os_node, (ast.FunctionDef, ast.AsyncFunctionDef)) and type(os_node) is type(ns_node):
            if _fn_signature_dump(os_node) != _fn_signature_dump(ns_node):
                violations.append(f"{label}: signature of existing function {os_node.name!r} modified")
                continue
            if len(ns_node.body) < len(os_node.body):
                violations.append(f"{label}: statements deleted from existing function {os_node.name!r}")
                continue
            fn_ok = True
            for idx, ob_stmt in enumerate(os_node.body):
                nb_stmt = ns_node.body[idx]
                if ast.dump(ob_stmt) == ast.dump(nb_stmt):
                    continue
                if _check_assign_seq_append(ob_stmt, nb_stmt, new_guard_funcs):
                    continue
                violations.append(f"{label}: existing function {os_node.name!r} body modified outside allowlist")
                fn_ok = False
                break
            if fn_ok:
                for extra_stmt in ns_node.body[len(os_node.body):]:
                    if not (isinstance(extra_stmt, ast.Expr) and _is_safe_guard_call(extra_stmt.value, new_guard_funcs)):
                        violations.append(f"{label}: unauthorized statement appended to existing function {os_node.name!r}")
                        break
        else:
            violations.append(f"{label}: pre-existing top-level statement {_stmt_key(os_node)} modified outside allowlist")


# ---------------------------------------------------------------------------
# RULE 3: Shell diff allowlist + Python heredoc delegation
# ---------------------------------------------------------------------------
def _extract_python_heredocs(src):
    """Return (skeleton_lines, heredocs) where heredocs are dicts with tag, body, start, end."""
    lines = src.splitlines()
    skel = []
    heredocs = []
    i = 0
    while i < len(lines):
        line = lines[i]
        m = SH_PY_HEREDOC_RE.search(line)
        if m:
            # Confirm the match is not inside a comment or single quotes on this line.
            prefix = line[:m.start()]
            in_sq = False
            in_dq = False
            esc = False
            commented = False
            for ch in prefix:
                if esc:
                    esc = False
                    continue
                if in_sq:
                    if ch == "'":
                        in_sq = False
                elif in_dq:
                    if ch == "\\":
                        esc = True
                    elif ch == '"':
                        in_dq = False
                else:
                    if ch == "\\":
                        esc = True
                    elif ch == "'":
                        in_sq = True
                    elif ch == '"':
                        in_dq = True
                    elif ch == "#":
                        commented = True
                        break
            if not commented and not in_sq and not in_dq:
                # Reconstruct logical command line using trailing backslash continuations immediately before line i.
                parts = [prefix]
                j = i - 1
                while j >= 0 and lines[j].rstrip().endswith("\\"):
                    parts.append(lines[j].rstrip()[:-1])
                    j -= 1
                logical = " ".join(reversed(parts))
                if SH_PY_CMD_RE.search(logical):
                    strip_tabs = m.group(1) == "-"
                    tag = m.group(2)
                    k = i + 1
                    found_end = -1
                    while k < len(lines):
                        cand = lines[k].lstrip("\t") if strip_tabs else lines[k]
                        if cand == tag:
                            found_end = k
                            break
                        k += 1
                    if found_end == -1:
                        raise GuardError(f"unclosed Python heredoc <<'{tag}' at line {i + 1}")
                    body = "\n".join(lines[i + 1:found_end]) + ("\n" if found_end > i + 1 else "")
                    skel.append(line)
                    placeholder_idx = len(skel)
                    skel.append(f"<<PY_HEREDOC_PENDING_{len(heredocs)}>>")
                    skel.append(lines[found_end])
                    heredocs.append({
                        "tag": tag,
                        "body": body,
                        "placeholder_idx": placeholder_idx,
                        "start": i,
                        "end": found_end,
                    })
                    i = found_end + 1
                    continue
        skel.append(line)
        i += 1
    return skel, heredocs


def _heredoc_similarity(body_a, body_b):
    if body_a == body_b:
        return 1.0
    la = body_a.splitlines()
    lb = body_b.splitlines()
    if not la and not lb:
        return 1.0
    return difflib.SequenceMatcher(None, la, lb).ratio()


def _match_heredocs(old_h, new_h):
    """Return (pairs, unmatched_old_idxs, unmatched_new_idxs) preserving order and preferring exact matches."""
    n, m = len(old_h), len(new_h)
    dp = [[0.0] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        for j in range(m - 1, -1, -1):
            best = max(dp[i + 1][j], dp[i][j + 1])
            if old_h[i]["tag"] == new_h[j]["tag"]:
                sim = _heredoc_similarity(old_h[i]["body"], new_h[j]["body"])
                score = 10.0 if old_h[i]["body"] == new_h[j]["body"] else (1.0 + sim)
                if dp[i + 1][j + 1] + score > best:
                    best = dp[i + 1][j + 1] + score
            dp[i][j] = best
    pairs = []
    i = j = 0
    while i < n and j < m:
        matched_score = None
        if old_h[i]["tag"] == new_h[j]["tag"]:
            sim = _heredoc_similarity(old_h[i]["body"], new_h[j]["body"])
            matched_score = 10.0 if old_h[i]["body"] == new_h[j]["body"] else (1.0 + sim)
        if matched_score is not None and abs(dp[i][j] - (dp[i + 1][j + 1] + matched_score)) < 1e-9:
            pairs.append((i, j))
            i += 1
            j += 1
        elif dp[i + 1][j] >= dp[i][j + 1]:
            i += 1
        else:
            j += 1
    mo = {a for a, _b in pairs}
    mn = {b for _a, b in pairs}
    return pairs, [i for i in range(n) if i not in mo], [j for j in range(m) if j not in mn]


def _find_multiline_arrays(lines):
    """Return list of (name, open_idx, close_idx) for multi-line NAME=( ... ) arrays."""
    arrays = []
    i = 0
    while i < len(lines):
        m = SH_ARR_OPEN_RE.match(lines[i])
        if m:
            name = m.group(1)
            j = i + 1
            while j < len(lines):
                if SH_ARR_CLOSE_RE.match(lines[j]):
                    arrays.append((name, i, j))
                    i = j
                    break
                j += 1
        i += 1
    return arrays


def _tokenize_shell(text):
    """Quote-aware shell tokenizer yielding (kind, value) where kind in ('WORD', 'OP', 'DQ', 'SQ', 'ARITH')."""
    tokens = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch in (" ", "\t", "\r"):
            i += 1
            continue
        if ch == "#":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "\\" and i + 1 < n and text[i + 1] == "\n":
            i += 2
            continue
        if ch == "(" and i + 1 < n and text[i + 1] == "(":
            # Arithmetic command (( ... ))
            depth = 2
            j = i + 2
            while j < n and depth > 0:
                if text[j] == "(":
                    depth += 1
                elif text[j] == ")":
                    depth -= 1
                j += 1
            tokens.append(("ARITH", text[i + 2:j - 2] if depth == 0 else text[i + 2:]))
            if depth != 0:
                tokens.append(("OP", "("))
            i = j
            continue
        if ch == "$" and i + 1 < n and text[i + 1] == "(":
            if i + 2 < n and text[i + 2] == "(":
                depth = 2
                j = i + 3
                while j < n and depth > 0:
                    if text[j] == "(":
                        depth += 1
                    elif text[j] == ")":
                        depth -= 1
                    j += 1
                tokens.append(("ARITH", text[i + 3:j - 2] if depth == 0 else text[i + 3:]))
                i = j
                continue
        matched_op = None
        for op in SH_OPERATORS:
            if text.startswith(op, i):
                matched_op = op
                break
        if matched_op is not None:
            tokens.append(("OP", matched_op))
            i += len(matched_op)
            continue
        # Read a shell word (may concatenate unquoted, single-quoted, double-quoted, and $(...) parts).
        raw_parts = []
        embedded_dq = []
        word_substs = []
        unquoted_prefix = []
        saw_quote_or_subst = False
        while i < n:
            c = text[i]
            if c in (" ", "\t", "\r", "\n"):
                break
            if c in (";", "|", "&", "(", ")", "{", "}"):
                break
            if c == "\\" and i + 1 < n:
                raw_parts.append(text[i:i + 2])
                if not saw_quote_or_subst:
                    unquoted_prefix.append(text[i + 1])
                i += 2
                continue
            if c == "'":
                saw_quote_or_subst = True
                j = i + 1
                while j < n and text[j] != "'":
                    j += 1
                raw_parts.append(text[i:j + 1])
                i = j + 1 if j < n else n
                continue
            if c == '"':
                saw_quote_or_subst = True
                j = i + 1
                buf = []
                while j < n and text[j] != '"':
                    if text[j] == "\\" and j + 1 < n:
                        buf.append(text[j:j + 2])
                        j += 2
                        continue
                    buf.append(text[j])
                    j += 1
                embedded_dq.append("".join(buf))
                raw_parts.append(text[i:j + 1])
                i = j + 1 if j < n else n
                continue
            if c == "$" and i + 1 < n and text[i + 1] == "(":
                saw_quote_or_subst = True
                j = i + 2
                if j < n and text[j] == "(":
                    depth = 2
                    j += 1
                    while j < n and depth > 0:
                        if text[j] == "(":
                            depth += 1
                        elif text[j] == ")":
                            depth -= 1
                        j += 1
                    word_substs.append(("ARITH", text[i + 3:j - 2] if depth == 0 else text[i + 3:]))
                else:
                    depth = 1
                    in_s = in_d = False
                    while j < n and depth > 0:
                        cc = text[j]
                        if cc == "\\" and not in_s:
                            j += 2
                            continue
                        if in_s:
                            if cc == "'":
                                in_s = False
                        elif in_d:
                            if cc == '"':
                                in_d = False
                        else:
                            if cc == "'":
                                in_s = True
                            elif cc == '"':
                                in_d = True
                            elif cc == "(":
                                depth += 1
                            elif cc == ")":
                                depth -= 1
                        j += 1
                    word_substs.append(("SUBST", text[i + 2:j - 1] if depth == 0 else text[i + 2:]))
                raw_parts.append(text[i:j])
                i = j
                continue
            if c == "`":
                saw_quote_or_subst = True
                j = i + 1
                while j < n and text[j] != "`":
                    if text[j] == "\\":
                        j += 2
                        continue
                    j += 1
                word_substs.append(("SUBST", text[i + 1:j]))
                raw_parts.append(text[i:j + 1])
                i = j + 1 if j < n else n
                continue
            raw_parts.append(c)
            if not saw_quote_or_subst:
                unquoted_prefix.append(c)
            i += 1
        word_raw = "".join(raw_parts)
        prefix_str = "".join(unquoted_prefix)
        tokens.append(("WORD", (word_raw, prefix_str, embedded_dq)))
        for sk, sv in word_substs:
            tokens.append((sk, sv))
    return tokens


def _extract_embedded_substs(dq_text):
    """Yield inner strings of $(...), `...`, and $((...)) inside a double-quoted string."""
    i = 0
    n = len(dq_text)
    while i < n:
        c = dq_text[i]
        if c == "\\" and i + 1 < n:
            i += 2
            continue
        if c == "$" and i + 1 < n and dq_text[i + 1] == "(":
            if i + 2 < n and dq_text[i + 2] == "(":
                depth = 2
                j = i + 3
                while j < n and depth > 0:
                    if dq_text[j] == "(":
                        depth += 1
                    elif dq_text[j] == ")":
                        depth -= 1
                    j += 1
                yield ("ARITH", dq_text[i + 3:j - 2] if depth == 0 else dq_text[i + 3:])
                i = j
                continue
            depth = 1
            j = i + 2
            in_s = in_d = False
            while j < n and depth > 0:
                cc = dq_text[j]
                if cc == "\\" and not in_s:
                    j += 2
                    continue
                if in_s:
                    if cc == "'":
                        in_s = False
                elif in_d:
                    if cc == '"':
                        in_d = False
                else:
                    if cc == "'":
                        in_s = True
                    elif cc == '"':
                        in_d = True
                    elif cc == "(":
                        depth += 1
                    elif cc == ")":
                        depth -= 1
                j += 1
            yield ("SUBST", dq_text[i + 2:j - 1] if depth == 0 else dq_text[i + 2:])
            i = j
            continue
        if c == "`":
            j = i + 1
            while j < n and dq_text[j] != "`":
                if dq_text[j] == "\\":
                    j += 2
                    continue
                j += 1
            yield ("SUBST", dq_text[i + 1:j])
            i = j + 1 if j < n else n
            continue
        i += 1


def _collect_old_shell_symbols(skel_lines):
    """Collect all variable/array names and function names defined or referenced in merge-base."""
    vars_set = set(SH_PROTECTED_ENV_VARS)
    funcs_set = set()
    src = "\n".join(skel_lines)
    tokens = _tokenize_shell(src)

    def scan_tokens(toks):
        cmd_pos = True
        idx = 0
        while idx < len(toks):
            kind, val = toks[idx]
            if kind == "SUBST":
                scan_tokens(_tokenize_shell(val))
                idx += 1
                continue
            if kind == "ARITH":
                for m in SH_ARITH_MUT_RE.finditer(val):
                    vname = m.group(1) or m.group(2)
                    if vname:
                        vars_set.add(vname)
                idx += 1
                continue
            if kind == "OP":
                if val in (";", "&&", "||", "|", "|&", "&", "(", "{", "\n"):
                    cmd_pos = True
                elif val in (";;", ";&", ";;&", ")"):
                    cmd_pos = True
                idx += 1
                continue
            raw, prefix, dq_list = val
            for m in SH_PARAM_REF_RE.finditer(raw):
                vn = m.group(1) or m.group(2)
                if vn and VAR_NAME_RE.match(vn):
                    vars_set.add(vn)
            for dq in dq_list:
                for sk, sv in _extract_embedded_substs(dq):
                    if sk == "SUBST":
                        scan_tokens(_tokenize_shell(sv))
                    elif sk == "ARITH":
                        for m in SH_ARITH_MUT_RE.finditer(sv):
                            vname = m.group(1) or m.group(2)
                            if vname:
                                vars_set.add(vname)
            if cmd_pos:
                if raw in SH_CMD_KEYWORDS:
                    idx += 1
                    continue
                if raw == "function" and idx + 1 < len(toks) and toks[idx + 1][0] == "WORD":
                    fname = toks[idx + 1][1][0]
                    if VAR_NAME_RE.match(fname):
                        funcs_set.add(fname)
                    cmd_pos = False
                    idx += 2
                    continue
                if VAR_NAME_RE.match(raw) and idx + 1 < len(toks) and toks[idx + 1] == ("OP", "("):
                    funcs_set.add(raw)
                    cmd_pos = False
                    idx += 2
                    continue
                am = ASSIGN_OP_RE.match(prefix)
                if am:
                    vars_set.add(am.group(1))
                    idx += 1
                    continue
                if raw in SH_DECL_CMDS:
                    j = idx + 1
                    while j < len(toks) and toks[j][0] == "WORD":
                        w = toks[j][1][0]
                        if w == "--":
                            j += 1
                            continue
                        if w.startswith("-") or w.startswith("+"):
                            j += 1
                            continue
                        nm = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)", w)
                        if nm:
                            vars_set.add(nm.group(1))
                        j += 1
                    idx = j
                    cmd_pos = False
                    continue
                if raw == "for" and idx + 1 < len(toks) and toks[idx + 1][0] == "WORD":
                    vn = toks[idx + 1][1][0]
                    if VAR_NAME_RE.match(vn):
                        vars_set.add(vn)
                    idx += 2
                    cmd_pos = False
                    continue
                if raw in SH_READ_CMDS:
                    j = idx + 1
                    skip_next = False
                    while j < len(toks) and toks[j][0] == "WORD":
                        w = toks[j][1][0]
                        if skip_next:
                            skip_next = False
                            j += 1
                            continue
                        if w == "-a":
                            if j + 1 < len(toks) and toks[j + 1][0] == "WORD" and VAR_NAME_RE.match(toks[j + 1][1][0]):
                                vars_set.add(toks[j + 1][1][0])
                            j += 2
                            continue
                        if w in ("-p", "-d", "-n", "-N", "-t", "-u", "-i", "-C", "-c", "-O"):
                            skip_next = True
                            j += 1
                            continue
                        if w.startswith("-") and w != "--":
                            j += 1
                            continue
                        if VAR_NAME_RE.match(w):
                            vars_set.add(w)
                        j += 1
                    idx = j
                    cmd_pos = False
                    continue
                if raw == "printf":
                    j = idx + 1
                    while j < len(toks) and toks[j][0] == "WORD":
                        if toks[j][1][0] == "-v" and j + 1 < len(toks) and toks[j + 1][0] == "WORD":
                            vn = toks[j + 1][1][0]
                            if VAR_NAME_RE.match(vn):
                                vars_set.add(vn)
                            j += 2
                            continue
                        j += 1
                    idx = j
                    cmd_pos = False
                    continue
                cmd_pos = False
            idx += 1

    scan_tokens(tokens)
    return vars_set, funcs_set


def _check_shell_additive_hunk(added_lines, old_vars, old_funcs, label, violations):
    """Validate a purely additive (0 '-' lines) standalone shell hunk."""
    text = "\n".join(added_lines)
    tokens = _tokenize_shell(text)

    def scan_chunk(toks, top_level):
        cmd_pos = True
        paren_depth = 0
        brace_depth = 0
        if_depth = 0
        case_depth = 0
        do_depth = 0
        func_brace_depths = []
        expect_func_brace = False
        case_in_pattern = False
        idx = 0
        while idx < len(toks):
            kind, val = toks[idx]
            if kind == "SUBST":
                scan_chunk(_tokenize_shell(val), True)
                idx += 1
                continue
            if kind == "ARITH":
                for m in SH_ARITH_MUT_RE.finditer(val):
                    vname = m.group(1) or m.group(2)
                    if vname and vname in old_vars:
                        violations.append(f"{label}: arithmetic mutation of pre-existing variable {vname!r}")
                idx += 1
                continue
            if kind == "OP":
                if val == "(":
                    if not case_in_pattern:
                        paren_depth += 1
                    cmd_pos = True
                elif val == ")":
                    if case_in_pattern:
                        case_in_pattern = False
                    else:
                        paren_depth -= 1
                        if paren_depth < 0:
                            violations.append(f"{label}: unmatched ')' in added shell hunk")
                    cmd_pos = True
                elif val == "{":
                    brace_depth += 1
                    if expect_func_brace:
                        func_brace_depths.append(brace_depth)
                        expect_func_brace = False
                    cmd_pos = True
                elif val == "}":
                    if func_brace_depths and func_brace_depths[-1] == brace_depth:
                        func_brace_depths.pop()
                    brace_depth -= 1
                    if brace_depth < 0:
                        violations.append(f"{label}: unmatched '}}' in added shell hunk")
                    cmd_pos = True
                elif val in (";;", ";&", ";;&"):
                    if case_depth > 0:
                        case_in_pattern = True
                    cmd_pos = True
                elif val in (";", "&&", "||", "|", "|&", "&", "\n"):
                    if not (case_in_pattern and val == "|"):
                        cmd_pos = True
                idx += 1
                continue

            raw, prefix, dq_list = val
            # Check parameter assignment expansions like ${BUDGET:=9999} anywhere (unquoted or double-quoted).
            for target_text in [raw] + dq_list:
                for m in SH_PARAM_ASSIGN_RE.finditer(target_text):
                    vn = m.group(1)
                    if vn in old_vars:
                        violations.append(f"{label}: parameter assignment mutates pre-existing variable {vn!r}")
            for dq in dq_list:
                for sk, sv in _extract_embedded_substs(dq):
                    if sk == "SUBST":
                        scan_chunk(_tokenize_shell(sv), True)
                    elif sk == "ARITH":
                        for m in SH_ARITH_MUT_RE.finditer(sv):
                            vname = m.group(1) or m.group(2)
                            if vname and vname in old_vars:
                                violations.append(f"{label}: arithmetic mutation of pre-existing variable {vname!r}")

            if cmd_pos:
                if raw in SH_CMD_KEYWORDS:
                    if raw == "do":
                        do_depth += 1
                    idx += 1
                    continue
                if raw == "if":
                    if_depth += 1
                    idx += 1
                    continue
                if raw == "fi":
                    if_depth -= 1
                    if if_depth < 0:
                        violations.append(f"{label}: unmatched 'fi' in added shell hunk")
                    idx += 1
                    continue
                if raw == "case":
                    case_depth += 1
                    idx += 1
                    cmd_pos = False
                    continue
                if raw == "in" and case_depth > 0:
                    case_in_pattern = True
                    idx += 1
                    cmd_pos = False
                    continue
                if raw == "esac":
                    case_depth -= 1
                    case_in_pattern = False
                    if case_depth < 0:
                        violations.append(f"{label}: unmatched 'esac' in added shell hunk")
                    idx += 1
                    cmd_pos = False
                    continue
                if raw == "done":
                    do_depth -= 1
                    if do_depth < 0:
                        violations.append(f"{label}: unmatched 'done' in added shell hunk")
                    idx += 1
                    cmd_pos = False
                    continue
                if raw == "function" and idx + 1 < len(toks) and toks[idx + 1][0] == "WORD":
                    fname = toks[idx + 1][1][0]
                    if fname in old_funcs:
                        violations.append(f"{label}: redefines pre-existing function {fname!r}")
                    elif not SH_GUARD_FUNC_RE.match(fname):
                        violations.append(f"{label}: new function {fname!r} must match check_*/test_*/verify_*")
                    expect_func_brace = True
                    cmd_pos = False
                    idx += 2
                    continue
                if VAR_NAME_RE.match(raw) and idx + 1 < len(toks) and toks[idx + 1] == ("OP", "(") and idx + 2 < len(toks) and toks[idx + 2] == ("OP", ")"):
                    if raw in old_funcs:
                        violations.append(f"{label}: redefines pre-existing function {raw!r}")
                    elif not SH_GUARD_FUNC_RE.match(raw):
                        violations.append(f"{label}: new function {raw!r} must match check_*/test_*/verify_*")
                    expect_func_brace = True
                    cmd_pos = False
                    idx += 3
                    continue
                am = ASSIGN_OP_RE.match(prefix)
                if am:
                    vname = am.group(1)
                    if vname in old_vars:
                        violations.append(f"{label}: reassigns pre-existing variable/array {vname!r}")
                    idx += 1
                    continue
                if raw in SH_FORBIDDEN_CMDS:
                    violations.append(f"{label}: forbidden command {raw!r} in added shell line")
                    idx += 1
                    cmd_pos = False
                    continue
                if raw == "env":
                    j = idx + 1
                    while j < len(toks) and toks[j][0] == "WORD":
                        w_raw, w_pre, _ = toks[j][1]
                        if w_raw.startswith("-"):
                            if w_raw in ("-u", "--unset") and j + 1 < len(toks) and toks[j + 1][0] == "WORD":
                                uvar = toks[j + 1][1][0]
                                if uvar in old_vars or "$" in uvar:
                                    violations.append(f"{label}: env -u targets pre-existing or dynamic variable {uvar!r}")
                                j += 2
                                continue
                            j += 1
                            continue
                        em = ASSIGN_OP_RE.match(w_pre)
                        if em:
                            if em.group(1) in old_vars:
                                violations.append(f"{label}: env reassigns pre-existing variable {em.group(1)!r}")
                            j += 1
                            continue
                        break
                    idx = j
                    continue
                if raw == "unset":
                    j = idx + 1
                    while j < len(toks) and toks[j][0] == "WORD":
                        w = toks[j][1][0]
                        if w in ("-v", "-f", "--"):
                            j += 1
                            continue
                        if "$" in w:
                            violations.append(f"{label}: dynamic unset not allowed ({w!r})")
                        elif w in old_vars or w in old_funcs:
                            violations.append(f"{label}: unset targets pre-existing name {w!r}")
                        j += 1
                    idx = j
                    cmd_pos = False
                    continue
                if raw in SH_DECL_CMDS:
                    j = idx + 1
                    while j < len(toks) and toks[j][0] == "WORD":
                        w_raw, w_pre, _ = toks[j][1]
                        if w_raw == "--":
                            j += 1
                            continue
                        if w_raw.startswith("-") or w_raw.startswith("+"):
                            if "n" in w_raw[1:]:
                                violations.append(f"{label}: nameref flag -n not allowed in {raw}")
                            j += 1
                            continue
                        if "$" in w_pre:
                            violations.append(f"{label}: dynamic {raw} target not allowed ({w_raw!r})")
                        nm = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)", w_pre)
                        if nm and nm.group(1) in old_vars:
                            violations.append(f"{label}: {raw} targets pre-existing variable/array {nm.group(1)!r}")
                        j += 1
                    idx = j
                    cmd_pos = False
                    continue
                if raw in SH_READ_CMDS:
                    j = idx + 1
                    skip_next = False
                    while j < len(toks) and toks[j][0] == "WORD":
                        w = toks[j][1][0]
                        if skip_next:
                            skip_next = False
                            j += 1
                            continue
                        if w == "-a":
                            if j + 1 < len(toks) and toks[j + 1][0] == "WORD":
                                tv = toks[j + 1][1][0]
                                if tv in old_vars or "$" in tv:
                                    violations.append(f"{label}: {raw} -a targets pre-existing or dynamic variable {tv!r}")
                            j += 2
                            continue
                        if w in ("-p", "-d", "-n", "-N", "-t", "-u", "-i", "-C", "-c", "-O"):
                            skip_next = True
                            j += 1
                            continue
                        if w.startswith("-") and w != "--":
                            j += 1
                            continue
                        if "$" in w:
                            violations.append(f"{label}: dynamic {raw} target not allowed ({w!r})")
                        elif w in old_vars:
                            violations.append(f"{label}: {raw} targets pre-existing variable {w!r}")
                        j += 1
                    idx = j
                    cmd_pos = False
                    continue
                if raw == "printf":
                    j = idx + 1
                    while j < len(toks) and toks[j][0] == "WORD":
                        w = toks[j][1][0]
                        if w == "-v" and j + 1 < len(toks) and toks[j + 1][0] == "WORD":
                            tv = toks[j + 1][1][0]
                            if tv in old_vars or "$" in tv:
                                violations.append(f"{label}: printf -v targets pre-existing or dynamic variable {tv!r}")
                            j += 2
                            continue
                        if w.startswith("-v") and len(w) > 2:
                            tv = w[2:]
                            if tv in old_vars or "$" in tv:
                                violations.append(f"{label}: printf -v targets pre-existing or dynamic variable {tv!r}")
                        j += 1
                    idx = j
                    cmd_pos = False
                    continue
                if raw == "for" and idx + 1 < len(toks) and toks[idx + 1][0] == "WORD":
                    tv = toks[idx + 1][1][0]
                    if tv in old_vars:
                        violations.append(f"{label}: for loop reassigns pre-existing variable {tv!r}")
                    idx += 2
                    cmd_pos = False
                    continue
                if raw == "set":
                    j = idx + 1
                    while j < len(toks) and toks[j][0] == "WORD":
                        if SH_BAD_SET_RE.match(toks[j][1][0]):
                            violations.append(f"{label}: set option {toks[j][1][0]!r} disables shell safety")
                        j += 1
                    idx = j
                    cmd_pos = False
                    continue
                if raw == "exit":
                    violations.append(f"{label}: exit not allowed in added shell lines")
                    idx += 1
                    cmd_pos = False
                    continue
                if raw == "return" and (not func_brace_depths) and top_level:
                    violations.append(f"{label}: return outside new guard function not allowed")
                    idx += 1
                    cmd_pos = False
                    continue
                if raw == "command":
                    if not (idx + 1 < len(toks) and toks[idx + 1][0] == "WORD" and toks[idx + 1][1][0] == "-v"):
                        violations.append(f"{label}: only 'command -v' is allowed in added shell lines")
                    idx += 1
                    cmd_pos = False
                    continue
                cmd_pos = False
            idx += 1

        if paren_depth != 0 or brace_depth != 0 or if_depth != 0 or case_depth != 0 or do_depth != 0:
            violations.append(f"{label}: unbalanced control flow or grouping in added shell hunk")

    scan_chunk(tokens, True)


def _check_shell_threshold_tightening(old_line, new_line):
    m = SH_THRESHOLD_LINE_RE.match(old_line)
    if not m:
        return False, "not a simple top-level threshold assignment"
    if not SH_THRESHOLD_LINE_RE.match(new_line):
        return False, "replacement is not a simple top-level threshold assignment"
    name = m.group(1)
    kind = classify_threshold(name)
    if kind is None:
        return False, f"{name} is not a recognized threshold constant"

    # Find exact common prefix and suffix, expanding over [0-9.] to isolate the full numeric literal.
    min_len = min(len(old_line), len(new_line))
    p = 0
    while p < min_len and old_line[p] == new_line[p]:
        p += 1
    s = 0
    while s < (min_len - p) and old_line[len(old_line) - 1 - s] == new_line[len(new_line) - 1 - s]:
        s += 1
    a = p
    while a > 0 and old_line[a - 1] in "0123456789.":
        a -= 1
    b_old = len(old_line) - s
    while b_old < len(old_line) and old_line[b_old] in "0123456789.":
        b_old += 1
    b_new = len(new_line) - s
    while b_new < len(new_line) and new_line[b_new] in "0123456789.":
        b_new += 1

    if old_line[:a] != new_line[:a] or old_line[b_old:] != new_line[b_new:]:
        return False, "changed more than a single numeric literal"
    old_num_s = old_line[a:b_old]
    new_num_s = new_line[a:b_new]
    if not NUM_LIT_RE.match(old_num_s) or not NUM_LIT_RE.match(new_num_s):
        return False, "value is not a plain decimal literal"
    if ("." in old_num_s) != ("." in new_num_s):
        return False, "numeric literal kind changed (int vs float)"
    old_v = float(old_num_s) if "." in old_num_s else int(old_num_s)
    new_v = float(new_num_s) if "." in new_num_s else int(new_num_s)
    if not is_finite_number(old_v) or not is_finite_number(new_v):
        return False, "non-finite number"
    if kind == "ceiling":
        if new_v < old_v:
            return True, ""
        return False, f"{name} ceiling not strictly tightened ({old_v} -> {new_v})"
    if new_v > old_v:
        return True, ""
    return False, f"{name} floor not strictly tightened ({old_v} -> {new_v})"


def _parse_unified_hunks(old_lines, new_lines):
    diff_lines = list(difflib.unified_diff(old_lines, new_lines, lineterm="", n=0))
    hunks = []
    i = 0
    while i < len(diff_lines):
        line = diff_lines[i]
        if line.startswith("@@ "):
            hm = re.match(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", line)
            if not hm:
                raise GuardError(f"malformed unified diff header: {line}")
            old_start = int(hm.group(1))
            old_count = int(hm.group(2)) if hm.group(2) is not None else 1
            new_start = int(hm.group(3))
            new_count = int(hm.group(4)) if hm.group(4) is not None else 1
            removed = []
            added = []
            i += 1
            while i < len(diff_lines) and not diff_lines[i].startswith("@@ "):
                dl = diff_lines[i]
                if dl.startswith("-"):
                    removed.append(dl[1:])
                elif dl.startswith("+"):
                    added.append(dl[1:])
                i += 1
            hunks.append((old_start, old_count, new_start, new_count, removed, added))
            continue
        i += 1
    return hunks


def compare_shell_sources(old_src, new_src, label, violations):
    try:
        old_skel, old_h = _extract_python_heredocs(old_src)
        new_skel, new_h = _extract_python_heredocs(new_src)
    except GuardError as exc:
        violations.append(f"{label}: {exc}")
        return

    h_pairs, unmatched_old_h, unmatched_new_h = _match_heredocs(old_h, new_h)
    if unmatched_old_h:
        violations.append(f"{label}: deleted pre-existing Python heredoc")

    # Normalize matched heredoc placeholder lines so shell diff ignores verified Python body edits.
    for pair_id, (oi, nj) in enumerate(h_pairs):
        ph = f"<<PY_HEREDOC_PAIR_{pair_id}>>"
        old_skel[old_h[oi]["placeholder_idx"]] = ph
        new_skel[new_h[nj]["placeholder_idx"]] = ph
        if old_h[oi]["body"] != new_h[nj]["body"]:
            compare_python_sources(old_h[oi]["body"], new_h[nj]["body"], f"{label}:heredoc#{oi}", violations)

    # Validate brand-new unpaired Python heredocs parse cleanly with no forbidden calls.
    for nj in unmatched_new_h:
        new_skel[new_h[nj]["placeholder_idx"]] = f"<<NEW_PY_HEREDOC_{nj}>>"
        try:
            nt = ast.parse(new_h[nj]["body"])
        except SyntaxError as exc:
            violations.append(f"{label}: newly added Python heredoc failed to parse ({exc})")
            continue
        _check_new_python_code(nt, f"{label}:new-heredoc#{nj}", set(), False, violations)

    old_vars, old_funcs = _collect_old_shell_symbols(old_skel)
    arrays = _find_multiline_arrays(old_skel)

    hunks = _parse_unified_hunks(old_skel, new_skel)
    for old_start, old_count, _new_start, new_count, removed, added in hunks:
        if old_count == 0 and new_count > 0:
            # Purely additive hunk (zero '-' lines).
            # Check if insertion point sits strictly inside an existing multi-line array definition.
            inside_array = any(open_i < old_start <= close_i for _name, open_i, close_i in arrays)
            if inside_array:
                for line in added:
                    stripped = line.strip()
                    if not stripped or stripped.startswith("#"):
                        continue
                    if not (SH_SINGLE_QUOTED_ENTRY_RE.match(line) or SH_DOUBLE_QUOTED_ENTRY_RE.match(line)):
                        violations.append(f"{label}: invalid line added inside existing array: {line.strip()[:80]}")
            else:
                filtered = [ln for ln in added if not re.match(r"^<<NEW_PY_HEREDOC_\d+>>$", ln)]
                if filtered:
                    _check_shell_additive_hunk(filtered, old_vars, old_funcs, label, violations)
        elif old_count > 0 and old_count == new_count:
            for o_line, n_line in zip(removed, added):
                ok, reason = _check_shell_threshold_tightening(o_line, n_line)
                if not ok:
                    violations.append(f"{label}: modified line outside allowlist ({reason}): {o_line.strip()[:60]}")
        else:
            violations.append(f"{label}: deleted or replaced lines outside allowlist (-{old_count}/+{new_count} at line {old_start})")


def main(argv):
    if len(argv) < 4:
        print("usage: monotonic_guard_violations <base-sha> <head-sha> <path>...", file=sys.stderr)
        return 2
    base_sha, head_sha, paths = argv[1], argv[2], argv[3:]
    violations = []
    for path in paths:
        try:
            old_exists, old_src = read_blob(base_sha, path)
            new_exists, new_src = read_blob(head_sha, path)
        except GuardError as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            return 2
        if not old_exists and not new_exists:
            continue
        if old_exists and not new_exists:
            violations.append(f"{path}: monotonic-guarded file deleted")
            continue
        if old_exists and old_src == new_src:
            continue
        if path == ".agents/ratchets.json":
            compare_json_sources(old_src if old_exists else None, new_src, path, violations)
        elif path.endswith(".py"):
            if not old_exists:
                violations.append(f"{path}: creating monotonic-guarded Python file requires Owner-approved")
            else:
                compare_python_sources(old_src, new_src, path, violations)
        elif path.endswith(".sh"):
            if not old_exists:
                violations.append(f"{path}: creating monotonic-guarded shell file requires Owner-approved")
            else:
                compare_shell_sources(old_src, new_src, path, violations)
        else:
            violations.append(f"{path}: unrecognized monotonic-guarded file type")

    for v in violations:
        print(v)
    return 1 if violations else 0


raise SystemExit(main(sys.argv))
PY
}

check_monotonic_guards() {
  local f guarded=() base_sha ancestor out rc first
  while IFS= read -r f; do
    if monotonic_guarded_path "$f"; then
      guarded+=("$f")
    fi
  done < <(jq -r '.[]' <<<"$files")
  [ "${#guarded[@]}" -gt 0 ] || return 0

  base_sha=$(field .baseRefOid)
  ensure_commit_in_store "$head" || die "cannot read head $head for monotonic guard check"
  ensure_commit_in_store "$base_sha" || die "cannot read base $base_sha for monotonic guard check"
  ancestor=$(git merge-base "$base_sha" "$head" 2>/dev/null) || die "cannot find merge base for monotonic guard check"

  for f in "${guarded[@]}"; do
    if out=$(monotonic_guard_violations "$ancestor" "$head" "$f" 2>&1); then
      rc=0
    else
      rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
      continue
    fi
    if [ "$rc" -ge 2 ]; then
      die "monotonic guard check failed for $f: ${out:-exit $rc}"
    fi
    load_owner_receipts owner "$ancestor..$head" "$f" || die "cannot list commits for monotonic guard check"
    if [ "$owner_receipt_count" -gt 0 ] && [ -z "$owner_receipt_missing" ]; then
      echo "ship: monotonic guard violation in $f approved by Owner-approved: trailer" >&2
      continue
    fi
    first=${out%%$'\n'*}
    refuse "PR modifies monotonic-guarded file $f outside allowlist without an Owner-approved: trailer on every commit that touches it ($first)"
  done
}

check_protected_paths() {
  check_owner_only_paths
  check_monotonic_guards
  check_countersign_gate
}
