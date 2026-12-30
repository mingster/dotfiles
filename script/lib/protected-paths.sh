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
# the cited intent covers the commit's files (intent_receipt_covers); in spec mode it counts only when
# the cited merged PR added the sibling intent.md Accepted on that date (spec_intent_receipt_covers).
# A failing intent trailer refuses the commit.
load_owner_receipts() { # <owner|intent|spec> <rev-range> <path>...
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
        if [ "$mode" = intent ]; then
          if why=$(intent_receipt_covers "$sha" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "$@"); then
            approved=true
          else
            break
          fi
        elif [ "$mode" = spec ]; then
          if why=$(spec_intent_receipt_covers "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "$@"); then
            approved=true
          else
            break
          fi
        else
          continue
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

# Passes when the cited PR is merged, includes the sibling intent.md in the same folder
# (not deleted), and that intent.md says Accepted <date> on the default branch.
# Otherwise prints the reason and fails.
spec_intent_receipt_covers() { # <owner/repo> <pr> <date> <spec-path>
  [ "$#" -eq 4 ] || { echo "spec receipt expects one spec path"; return 1; }
  local r=$1 n=$2 d=$3 spec_path=$4 pr_json expected_intent intent_text
  [[ "$spec_path" =~ ^docs/intent/[^/]+/spec\.md$ ]] || { echo "$spec_path is not a docs/intent/<folder>/spec.md"; return 1; }
  expected_intent="${spec_path%spec.md}intent.md"
  pr_json=$(gh pr view "$n" --repo "$r" --json state,files 2>/dev/null) || { echo "cannot read $r#$n"; return 1; }
  [ "$(jq -r '.state // empty' <<<"$pr_json")" = MERGED ] || { echo "$r#$n is not merged"; return 1; }
  jq -e --arg p "$expected_intent" 'any(.files[]?; .path == $p and (.changeType // "") != "DELETED")' <<<"$pr_json" >/dev/null \
    || { echo "$r#$n does not add $expected_intent"; return 1; }
  intent_text=$(cited_repo_file "$r" "$expected_intent") || { echo "cannot read $expected_intent in $r"; return 1; }
  grep -Eq "^Status:.*Accepted ${d}([^0-9]|$)" <<<"$intent_text" \
    || { echo "$expected_intent in $r is not Accepted $d"; return 1; }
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
# touches that file carries a plain Owner-approved value. A docs/intent/<folder>/spec.md that
# becomes Accepted also passes with Owner-approved: intent <owner/repo>#<PR> accepted <date>
# when the cited merged PR added the sibling intent.md Accepted on that date on the default branch.
intent_acceptance_receipt() {
  local accepted f ancestor base_sha mode
  accepted=$(awk '/^\+\+\+ /{intent = ($2 ~ /^b\/docs\/intent\//); path = substr($2, 3)} intent && /^\+Status:.*Accepted/ && !(path in s){s[path]=1; print path}' <<<"$diff")
  [ -n "$accepted" ] || return 0
  local msg="PR accepts an intent under docs/intent/ without an Owner-approved: trailer on every commit that touches it; the owner adds the trailer once they have accepted it"
  base_sha=$(field .baseRefOid)
  ensure_commit_in_store "$head" || die "cannot read head $head for intent acceptance receipt"
  ensure_commit_in_store "$base_sha" || die "cannot read base $base_sha for intent acceptance receipt"
  ancestor=$(git merge-base "$base_sha" "$head" 2>/dev/null) || die "cannot find merge base for intent acceptance receipt"
  while IFS= read -r f; do
    if [[ "$f" =~ ^docs/intent/[^/]+/spec\.md$ ]]; then
      mode=spec
    else
      mode=owner
    fi
    load_owner_receipts "$mode" "$ancestor..$head" "$f" || die "cannot list commits for intent acceptance receipt"
    [ "$owner_receipt_count" -gt 0 ] || refuse "$msg"
    [ -z "$owner_receipt_missing" ] || refuse "${msg}${owner_receipt_reason:+ ($owner_receipt_reason)}"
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

# Paths protected by asymmetric monotonic rules (#2759): tightening thresholds, adding pure literal
# BANNED entries, appending top-level guard checks, adding new check-*-guards.test.sh files, or
# tightening/adding .agents/ratchets.json entries pass without Owner-approved:. Everything else is
# refused unless every commit touching a violating path carries a plain Owner-approved: trailer.
monotonic_guard_path() { # <path>
  case "$1" in
    script/check-pipeline-sla.py|\
    script/check-pipeline-regression.sh|\
    script/team-audit.sh|\
    script/tests/check-ci-perf-guards.test.sh|\
    script/tests/check-*-guards.test.sh|\
    .agents/ratchets.json) return 0 ;;
  esac
  return 1
}

# Prints "<path>: <reason>" lines for any non-allowlisted change between <base> and <head>.
# Exit 0 clean, 1 policy violation (requires Owner-approved:), 2 git/blob/runtime error (fail closed).
monotonic_guard_violations() { # <base_commit> <head_commit> <path>...
  local base=$1 head_rev=$2
  shift 2
  [ "$#" -gt 0 ] || return 0
  python3 - "$base" "$head_rev" "$@" <<'PY'
import ast
import difflib
from decimal import Decimal
import json
import math
import re
import subprocess
import sys

CEILING_TOKENS = frozenset((
    "ceiling", "limit", "budget", "minutes", "seconds",
    "timeout", "sla", "threshold", "cap",
))
PLAIN_NUM_RE = re.compile(r"^(?:0|[1-9][0-9]*)(?:\.[0-9]+)?$")
PY_CONST_RE = re.compile(
    r"^([A-Z][A-Z0-9_]*)[ \t]*=[ \t]*((?:0|[1-9][0-9]*)(?:\.[0-9]+)?)(?:[ \t]+#.*)?$"
)
SH_ENV_CONST_RE = re.compile(
    r'^([A-Z][A-Z0-9_]*)="\$\{[A-Z][A-Z0-9_]*:-((?:0|[1-9][0-9]*)(?:\.[0-9]+)?)\}"$'
)
SH_PLAIN_CONST_RE = re.compile(
    r'^([A-Z][A-Z0-9_]*)="?((?:0|[1-9][0-9]*)(?:\.[0-9]+)?)"?$'
)
BANNED_SINGLE_RE = re.compile(r"^[ \t]+'[^'$`();\r\n]+'[ \t]*$")
BANNED_DOUBLE_RE = re.compile(r'^[ \t]+"[^"\\$`();\r\n]+"[ \t]*$')
SH_PROTECTED_ENV_VARS = frozenset((
    "PATH", "IFS", "BASH_ENV", "ENV", "CDPATH",
    "PYTHONPATH", "LD_PRELOAD", "DYLD_INSERT_LIBRARIES",
))
SH_FORBIDDEN_CMDS = frozenset((
    "exit", "return", "exec", "eval", "alias", "unalias", "source",
    "enable", "builtin", "trap", "set", "unset", "export", "readonly",
    "declare", "typeset", "shopt", "command", "function",
))
SH_PROTECTED_UTILS = frozenset((
    "grep", "sed", "awk", "bash", "sh", "python", "python3",
    "cp", "mv", "rm", "cat", "head", "tail", "cut", "mktemp",
    "echo", "printf", "test", "true", "false", "env", "command",
))
SH_CMD_SEP_RE = re.compile(
    r"(?:^|[;&|({`]|\$\(|(?<![A-Za-z0-9_])(?:then|do|else|elif|!)(?![A-Za-z0-9_]))[ \t]*"
)
SH_GUARD_SCRIPTS = frozenset((
    "script/check-pipeline-sla.py",
    "script/check-pipeline-regression.sh",
    "script/team-audit.sh",
))
NEW_GUARD_RE = re.compile(r"^script/tests/check-.+-guards\.test\.sh$")
CI_PERF_GUARD = "script/tests/check-ci-perf-guards.test.sh"


def die_err(msg: str) -> None:
    print(f"monotonic-guard error: {msg}", file=sys.stderr)
    raise SystemExit(2)


def git_run(*args: str) -> subprocess.CompletedProcess:
    proc = subprocess.run(["git", *args], capture_output=True)
    return proc


def tree_entry(rev: str, path: str) -> tuple[str, str] | None:
    proc = git_run("ls-tree", rev, "--", path)
    if proc.returncode != 0:
        die_err(f"git ls-tree {rev} -- {path} failed: {proc.stderr.decode('utf-8', 'replace').strip()}")
    out = proc.stdout.decode("utf-8", "replace").strip()
    if not out:
        return None
    line = out.splitlines()[0]
    meta, _ = line.split("\t", 1)
    mode, _obj_type, sha = meta.split(" ", 2)
    return mode, sha


def read_blob(sha: str, label: str) -> str:
    proc = git_run("cat-file", "-p", sha)
    if proc.returncode != 0:
        die_err(f"cannot read blob {label} ({sha})")
    try:
        return proc.stdout.decode("utf-8", errors="strict")
    except UnicodeDecodeError as exc:
        raise ValueError(f"non-UTF-8 content in {label}: {exc}") from exc


def diff_status(base: str, head: str, path: str) -> str | None:
    proc = git_run("diff", "--find-renames", "--name-status", base, head)
    if proc.returncode != 0:
        die_err(f"git diff --name-status failed: {proc.stderr.decode('utf-8', 'replace').strip()}")
    for line in proc.stdout.decode("utf-8", "replace").splitlines():
        parts = line.split("\t")
        if len(parts) == 2 and parts[1] == path:
            return parts[0]
        if len(parts) == 3 and parts[2] == path:
            return parts[0]
    return None


def classify_key(name: str) -> str | None:
    low = name.lower()
    if low == "gh_limit" or low.endswith("_gh_limit"):
        return "floor"
    tokens = [t for t in re.split(r"[^a-z0-9]+", low) if t]
    if not tokens:
        return None
    if tokens[0] == "min" or "floor" in tokens:
        return "floor"
    if tokens[0] == "max" or any(t in CEILING_TOKENS for t in tokens):
        return "ceiling"
    return None


def _is_number(val: object) -> bool:
    return not isinstance(val, bool) and isinstance(val, (int, float, Decimal))


def _to_decimal(val: object) -> Decimal:
    return val if isinstance(val, Decimal) else Decimal(str(val))


def parse_strict_json(text: str, label: str) -> object:
    def reject_const(val: str) -> None:
        raise ValueError(f"{label}: disallowed JSON constant {val}")

    def parse_float(raw: str) -> Decimal:
        if not math.isfinite(float(raw)):
            raise ValueError(f"{label}: non-finite JSON number {raw}")
        dec = Decimal(raw)
        if not dec.is_finite():
            raise ValueError(f"{label}: non-finite JSON number {raw}")
        return dec

    def no_dup_pairs(pairs: list[tuple[str, object]]) -> dict:
        obj: dict = {}
        for k, v in pairs:
            if k in obj:
                raise ValueError(f"{label}: duplicate JSON key {k!r}")
            obj[k] = v
        return obj

    try:
        data = json.loads(
            text,
            parse_constant=reject_const,
            parse_float=parse_float,
            object_pairs_hook=no_dup_pairs,
        )
    except ValueError as exc:
        raise ValueError(f"{label}: invalid JSON ({exc})") from exc

    def validate_arrays(node: object, loc: str) -> None:
        if isinstance(node, dict):
            for k, v in node.items():
                validate_arrays(v, f"{loc}.{k}")
        elif isinstance(node, list):
            for field in ("id", "name"):
                seen: set[tuple[str, object]] = set()
                for idx, item in enumerate(node):
                    if isinstance(item, dict) and field in item:
                        val = item[field]
                        if isinstance(val, bool) or not isinstance(val, (str, int)):
                            raise ValueError(f"{label}: {loc}[{idx}].{field} must be string or int")
                        key = (type(val).__name__, val)
                        if key in seen:
                            raise ValueError(f"{label}: duplicate {field} {val!r} in {loc}")
                        seen.add(key)
            for idx, item in enumerate(node):
                validate_arrays(item, f"{loc}[{idx}]")

    validate_arrays(data, "$")
    return data


def _array_key_field(items: list) -> str | None:
    if not items or not all(isinstance(x, dict) for x in items):
        return None
    for field in ("id", "name"):
        if all(field in x for x in items):
            return field
    return None


def check_json_monotonic(old_val: object, new_val: object, loc: str, direction: str | None, out: list[str]) -> None:
    if isinstance(old_val, dict):
        if not isinstance(new_val, dict):
            out.append(f"{loc}: type changed from object")
            return
        for k, ov in old_val.items():
            if k not in new_val:
                out.append(f"{loc}.{k}: pre-existing key removed")
                continue
            check_json_monotonic(ov, new_val[k], f"{loc}.{k}", classify_key(k) or direction, out)
        return
    if isinstance(old_val, list):
        if not isinstance(new_val, list):
            out.append(f"{loc}: type changed from array")
            return
        key_field = _array_key_field(old_val)
        if key_field is not None:
            new_map: dict[tuple[str, object], object] = {}
            for item in new_val:
                if isinstance(item, dict) and key_field in item:
                    kv = item[key_field]
                    new_map[(type(kv).__name__, kv)] = item
            for item in old_val:
                kv = item[key_field]
                if (type(kv).__name__, kv) not in new_map:
                    out.append(f"{loc}[{key_field}={kv!r}]: pre-existing entry removed")
                    continue
                check_json_monotonic(
                    item,
                    new_map[(type(kv).__name__, kv)],
                    f"{loc}[{key_field}={kv!r}]",
                    direction,
                    out,
                )
            return
        if len(new_val) < len(old_val):
            out.append(f"{loc}: array shortened from {len(old_val)} to {len(new_val)}")
            return
        for idx, old_item in enumerate(old_val):
            check_json_monotonic(old_item, new_val[idx], f"{loc}[{idx}]", direction, out)
        return
    if isinstance(old_val, (bool, str)) or old_val is None:
        if type(new_val) is not type(old_val) or new_val != old_val:
            out.append(f"{loc}: pre-existing non-numeric value changed ({old_val!r} -> {new_val!r})")
        return
    if _is_number(old_val):
        if not _is_number(new_val):
            out.append(f"{loc}: numeric value changed to non-numeric ({old_val!r} -> {new_val!r})")
            return
        old_d = _to_decimal(old_val)
        new_d = _to_decimal(new_val)
        if direction == "ceiling":
            if new_d > old_d:
                out.append(f"{loc}: ceiling loosened ({old_d} -> {new_d})")
        elif direction == "floor":
            if new_d < old_d:
                out.append(f"{loc}: floor lowered ({old_d} -> {new_d})")
        elif new_d != old_d:
            out.append(f"{loc}: unclassified numeric key changed ({old_d} -> {new_d})")
        return
    out.append(f"{loc}: unsupported JSON value type")


def _python_top_level_const_lines(text: str) -> set[int]:
    try:
        tree = ast.parse(text)
    except SyntaxError as exc:
        raise ValueError(f"cannot parse base Python file: {exc}") from exc
    lines: set[int] = set()
    for node in tree.body:
        if (
            isinstance(node, ast.Assign)
            and len(node.targets) == 1
            and isinstance(node.targets[0], ast.Name)
            and isinstance(node.value, ast.Constant)
            and not isinstance(node.value.value, bool)
            and isinstance(node.value.value, (int, float))
        ):
            lines.add(node.lineno)
    return lines


def _check_numeric_tightening_line(
    old_line: str,
    new_line: str,
    is_py: bool,
    old_py_const_lines: set[int],
    lineno: int,
) -> str | None:
    max_p = min(len(old_line), len(new_line))
    p = 0
    while p < max_p and old_line[p] == new_line[p]:
        p += 1
    s = 0
    while s < max_p - p and old_line[len(old_line) - 1 - s] == new_line[len(new_line) - 1 - s]:
        s += 1
    while p > 0 and (old_line[p - 1].isdigit() or old_line[p - 1] == "."):
        p -= 1
    while s > 0 and (
        old_line[len(old_line) - s].isdigit() or old_line[len(old_line) - s] == "."
    ):
        s -= 1
    old_end = len(old_line) - s
    new_end = len(new_line) - s
    if p > old_end or p > new_end:
        return "cannot isolate single numeric literal change"
    prefix = old_line[:p]
    suffix = old_line[old_end:]
    old_num = old_line[p:old_end]
    new_num = new_line[p:new_end]
    if prefix + new_num + suffix != new_line:
        return "line change is not a single literal replacement"
    if not PLAIN_NUM_RE.match(old_num) or not PLAIN_NUM_RE.match(new_num):
        return f"replacement is not a plain decimal/integer literal ({old_num!r} -> {new_num!r})"
    if prefix and (prefix[-1].isalnum() or prefix[-1] in "_."):
        return "numeric literal is not standalone on the left"
    if suffix and (suffix[0].isalnum() or suffix[0] in "_."):
        return "numeric literal is not standalone on the right"

    if is_py:
        if lineno not in old_py_const_lines:
            return f"line {lineno} is not an existing top-level numeric constant"
        match = PY_CONST_RE.match(old_line)
    else:
        match = SH_ENV_CONST_RE.match(old_line) or SH_PLAIN_CONST_RE.match(old_line)
    if not match or match.start(2) != p or match.end(2) != old_end:
        return "change is not on an existing top-level threshold constant"
    const_name = match.group(1)
    direction = classify_key(const_name)
    if direction is None:
        return f"constant {const_name} is not a recognized ceiling or floor"
    old_d = Decimal(old_num)
    new_d = Decimal(new_num)
    if direction == "ceiling" and not (new_d < old_d):
        return f"ceiling {const_name} must strictly decrease ({old_d} -> {new_d})"
    if direction == "floor" and not (new_d > old_d):
        return f"floor {const_name} must strictly increase ({old_d} -> {new_d})"
    return None


def _find_banned_array_span(lines: list[str]) -> tuple[int, int] | None:
    starts = [i for i, ln in enumerate(lines) if ln == "BANNED=("]
    if len(starts) != 1:
        return None
    start = starts[0]
    for i in range(start + 1, len(lines)):
        if lines[i] == ")":
            return start, i
    return None


def check_guard_script(path: str, old_text: str, new_text: str) -> list[str]:
    if "\r" in new_text and "\r" not in old_text:
        return [f"{path}: CR line endings introduced"]
    old_lines = old_text.splitlines()
    new_lines = new_text.splitlines()
    is_py = path.endswith(".py")
    old_py_const_lines = _python_top_level_const_lines(old_text) if is_py else set()
    banned_span = _find_banned_array_span(old_lines) if path == "script/team-audit.sh" else None

    violations: list[str] = []
    matcher = difflib.SequenceMatcher(None, old_lines, new_lines, autojunk=False)
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag == "equal":
            continue
        if tag == "replace":
            if (i2 - i1) != (j2 - j1):
                violations.append(f"{path}: non-1-to-1 edit at lines {i1 + 1}-{i2}")
                continue
            for k in range(i2 - i1):
                err = _check_numeric_tightening_line(
                    old_lines[i1 + k],
                    new_lines[j1 + k],
                    is_py,
                    old_py_const_lines,
                    i1 + k + 1,
                )
                if err:
                    violations.append(f"{path}: {err}")
        elif tag == "insert":
            if path != "script/team-audit.sh" or banned_span is None:
                violations.append(f"{path}: adding lines is not allowed without Owner-approved:")
                continue
            b_start, b_end = banned_span
            if not (b_start < i1 <= b_end):
                violations.append(f"{path}: inserted lines outside BANNED=(...) at line {i1 + 1}")
                continue
            for ln in new_lines[j1:j2]:
                if not (BANNED_SINGLE_RE.match(ln) or BANNED_DOUBLE_RE.match(ln)):
                    violations.append(f"{path}: non-literal BANNED entry rejected: {ln!r}")
        else:
            violations.append(f"{path}: deleting lines is not allowed without Owner-approved: (lines {i1 + 1}-{i2})")
    return violations


def _collect_sh_protected_names(lines: list[str]) -> set[str]:
    names = set(SH_PROTECTED_ENV_VARS) | set(SH_PROTECTED_UTILS)
    hd_end: str | None = None
    for ln in lines:
        if hd_end is not None:
            if ln == hd_end:
                hd_end = None
            continue
        m_hd = re.search(r"<<-?['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", ln)
        if m_hd:
            hd_end = m_hd.group(1)
        m_fn = re.match(r"^[ \t]*([A-Za-z_][A-Za-z0-9_-]*)[ \t]*\(\)[ \t]*\{?", ln)
        if m_fn:
            names.add(m_fn.group(1))
        m_fn2 = re.match(r"^[ \t]*function[ \t]+([A-Za-z_][A-Za-z0-9_-]*)\b", ln)
        if m_fn2:
            names.add(m_fn2.group(1))
        for m in re.finditer(r"(?:^|[;&|({ \t])([A-Za-z_][A-Za-z0-9_]*)(?:\[[^\]]*\])?\+?=", ln):
            names.add(m.group(1))
        for m in re.finditer(r"\b(?:local|export|readonly|declare|typeset)\b([^;#]*)", ln):
            for tok in m.group(1).split():
                if tok.startswith("-"):
                    continue
                var = tok.split("=", 1)[0].split("[", 1)[0]
                if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", var):
                    names.add(var)
        for m in re.finditer(r"\bfor[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]+in\b", ln):
            names.add(m.group(1))
        for m in re.finditer(r"\bprintf[ \t]+-v[ \t]+([A-Za-z_][A-Za-z0-9_]*)\b", ln):
            names.add(m.group(1))
        for m in re.finditer(r"\bread(?:array)?\b([^;#]*)", ln):
            for tok in m.group(1).split():
                if tok.startswith("-") or tok.startswith("<") or tok.startswith(">"):
                    continue
                if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", tok):
                    names.add(tok)
    return names


def _sh_old_structure(lines: list[str]) -> tuple[int, list[tuple[int, int]]]:
    last_func_end = 0
    heredocs: list[tuple[int, int]] = []
    in_func = False
    func_depth = 0
    hd_end: str | None = None
    hd_start = -1
    for i, ln in enumerate(lines):
        if hd_end is not None:
            if ln == hd_end:
                heredocs.append((hd_start, i))
                hd_end = None
            continue
        m_hd = re.search(r"<<-?['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", ln)
        if m_hd:
            hd_end = m_hd.group(1)
            hd_start = i
        if not in_func and re.match(r"^[A-Za-z_][A-Za-z0-9_-]*[ \t]*\(\)[ \t]*\{", ln):
            opens = ln.count("{")
            closes = ln.count("}")
            func_depth = opens - closes
            if func_depth <= 0:
                last_func_end = i + 1
            else:
                in_func = True
        elif in_func:
            func_depth += ln.count("{") - ln.count("}")
            if func_depth <= 0:
                in_func = False
                last_func_end = i + 1
    if hd_end is not None:
        heredocs.append((hd_start, len(lines)))
    if in_func:
        last_func_end = len(lines)
    return last_func_end, heredocs


def _strip_sh_quotes_for_balance(line: str) -> tuple[str, str | None]:
    out: list[str] = []
    quote: str | None = None
    i = 0
    while i < len(line):
        ch = line[i]
        if quote is None:
            if ch == "#":
                if not out or out[-1].isspace() or out[-1] in ";&|()":
                    break
            elif ch == "\\":
                i += 2
                continue
            elif ch in ("'", '"'):
                quote = ch
                out.append(" ")
            else:
                out.append(ch)
        elif quote == "'":
            if ch == "'":
                quote = None
        else:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                quote = None
        i += 1
    return "".join(out), quote


def _check_ci_perf_chunk(path: str, chunk: list[str], protected: set[str]) -> list[str]:
    violations: list[str] = []
    first_code = next((ln.lstrip() for ln in chunk if ln.strip() and not ln.lstrip().startswith("#")), "")
    if first_code and first_code[0] in "|&);":
        return [f"{path}: added line continues previous statement ({first_code[:40]!r})"]
    if first_code.startswith("}"):
        return [f"{path}: added line starts with closing brace"]

    hd_end: str | None = None
    if_depth = 0
    loop_depth = 0
    case_depth = 0
    brace_depth = 0
    paren_depth = 0

    for ln in chunk:
        if hd_end is not None:
            if ln == hd_end:
                hd_end = None
            continue
        stripped = ln.strip()
        if not stripped or stripped.startswith("#"):
            continue

        # Check heredocs: allow only balanced single-quoted heredocs inside the added chunk.
        m_hd = re.search(
            r"(?<!<)<<(?!<)-?[ \t]*(?:'([A-Za-z_][A-Za-z0-9_]*)'|\"?([A-Za-z_][A-Za-z0-9_]*)\"?)",
            ln,
        )
        if m_hd:
            if not m_hd.group(1):
                violations.append(f"{path}: unquoted heredoc rejected in added lines")
            else:
                hd_end = m_hd.group(1)

        # Reject ${NAME:=...} or ${NAME=...} on protected names anywhere (even inside double quotes).
        for m in re.finditer(r"\$\{([A-Za-z_][A-Za-z0-9_]*):?=", ln):
            if m.group(1) in protected:
                violations.append(f"{path}: assignment via parameter expansion to protected name {m.group(1)}")

        # Reject function definitions on any existing/protected name or overriding builtins/utils.
        m_fn = re.match(r"^[ \t]*([A-Za-z_][A-Za-z0-9_-]*)[ \t]*\(\)", ln)
        if m_fn:
            violations.append(f"{path}: function definition not allowed in added lines ({m_fn.group(1)})")

        # Check forbidden commands and protected assignments in command position (including VAR=val prefixes).
        for sep in SH_CMD_SEP_RE.finditer(ln):
            rest = ln[sep.end():]
            while True:
                m_assign = re.match(
                    r"""([A-Za-z_][A-Za-z0-9_]*)(?:\[[^\]]*\])?\+?=(?:"[^"]*"|'[^']*'|[^ \t;&|()>`]*)[ \t]*""",
                    rest,
                )
                if not m_assign:
                    break
                if m_assign.group(1) in protected:
                    violations.append(f"{path}: overwrites protected variable/env {m_assign.group(1)}")
                rest = rest[m_assign.end():]
            m_cmd = re.match(r"([A-Za-z_][A-Za-z0-9_.-]*|\.)(?=[ \t;&|()>`]|$)", rest)
            if m_cmd:
                cmd = m_cmd.group(1)
                if cmd in SH_FORBIDDEN_CMDS or cmd == ".":
                    violations.append(f"{path}: forbidden command {cmd!r} in added lines")
            if rest.startswith("env ") or rest.startswith("env\t"):
                for m_env in re.finditer(r"[ \t]+([A-Za-z_][A-Za-z0-9_]*)=", rest):
                    if m_env.group(1) in protected:
                        violations.append(f"{path}: env overrides protected variable {m_env.group(1)}")

        for m in re.finditer(r"\bprintf[ \t]+-v[ \t]+([A-Za-z_][A-Za-z0-9_]*)\b", ln):
            if m.group(1) in protected:
                violations.append(f"{path}: printf -v overwrites protected name {m.group(1)}")
        for m in re.finditer(r"\bfor[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]+in\b", ln):
            if m.group(1) in protected:
                violations.append(f"{path}: for-loop overwrites protected name {m.group(1)}")
        for m in re.finditer(r"\bread(?:array)?\b([^;#|&]*)", ln):
            for tok in m.group(1).split():
                if tok.startswith("-") or tok.startswith("<") or tok.startswith(">"):
                    continue
                if tok in protected:
                    violations.append(f"{path}: read overwrites protected name {tok}")
        for m in re.finditer(r"\(\(([^)]*)\)\)", ln):
            expr = m.group(1)
            for name in protected:
                if re.search(rf"(?<![A-Za-z0-9_]){re.escape(name)}(?![A-Za-z0-9_])[ \t]*(?:\+\+|--|[+\-*/%&|^]?=)", expr):
                    violations.append(f"{path}: arithmetic modifies protected name {name}")
                if re.search(rf"(?:\+\+|--)[ \t]*(?<![A-Za-z0-9_]){re.escape(name)}(?![A-Za-z0-9_])", expr):
                    violations.append(f"{path}: arithmetic modifies protected name {name}")

        clean, open_quote = _strip_sh_quotes_for_balance(ln)
        if open_quote is not None:
            violations.append(f"{path}: unbalanced quote in added line")
        brace_depth += clean.count("{") - clean.count("}")
        paren_depth += clean.count("(") - clean.count(")")
        if brace_depth < 0 or paren_depth < 0:
            violations.append(f"{path}: unbalanced braces/parentheses in added lines")
        for kw in re.findall(r"(?<![A-Za-z0-9_-])(?:if|fi|elif|else|for|while|until|done|case|esac)(?![A-Za-z0-9_-])", clean):
            if kw == "if":
                if_depth += 1
            elif kw == "fi":
                if_depth -= 1
            elif kw in ("elif", "else") and if_depth <= 0:
                violations.append(f"{path}: stray {kw} outside added if-block")
            elif kw in ("for", "while", "until"):
                loop_depth += 1
            elif kw == "done":
                loop_depth -= 1
            elif kw == "case":
                case_depth += 1
            elif kw == "esac":
                case_depth -= 1
            if if_depth < 0 or loop_depth < 0 or case_depth < 0:
                violations.append(f"{path}: unbalanced shell keyword {kw!r}")

    if hd_end is not None:
        violations.append(f"{path}: unclosed heredoc {hd_end!r} in added lines")
    if if_depth != 0 or loop_depth != 0 or case_depth != 0 or brace_depth != 0 or paren_depth != 0:
        violations.append(f"{path}: unbalanced shell block structure in added lines")
    return violations


def check_ci_perf_guards(path: str, old_text: str, new_text: str) -> list[str]:
    if "\r" in new_text and "\r" not in old_text:
        return [f"{path}: CR line endings introduced"]
    old_lines = old_text.splitlines()
    new_lines = new_text.splitlines()
    protected = _collect_sh_protected_names(old_lines)
    last_func_end, heredocs = _sh_old_structure(old_lines)

    violations: list[str] = []
    matcher = difflib.SequenceMatcher(None, old_lines, new_lines, autojunk=False)
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag == "equal":
            continue
        if tag != "insert":
            violations.append(f"{path}: deleting or modifying existing lines is refused without Owner-approved: (lines {i1 + 1}-{i2})")
            continue
        if i1 == len(old_lines) and old_lines and not old_text.endswith("\n"):
            violations.append(f"{path}: base file lacks trailing newline; appending is refused")
            continue
        if i1 < last_func_end:
            violations.append(f"{path}: inserted lines must be at top-level after existing functions (line {i1 + 1})")
            continue
        if any(hs < i1 <= he for hs, he in heredocs):
            violations.append(f"{path}: inserted lines inside existing heredoc at line {i1 + 1}")
            continue
        violations.extend(_check_ci_perf_chunk(path, new_lines[j1:j2], protected))
    return violations


def check_path(base: str, head: str, path: str) -> list[str]:
    old_entry = tree_entry(base, path)
    new_entry = tree_entry(head, path)
    if new_entry is not None and new_entry[0] not in ("100644", "100755"):
        return [f"{path}: non-regular file mode {new_entry[0]} rejected"]
    if old_entry is not None and old_entry[0] not in ("100644", "100755"):
        return [f"{path}: base has non-regular file mode {old_entry[0]}"]
    if old_entry is not None and new_entry is not None and old_entry == new_entry:
        return []

    if path == CI_PERF_GUARD:
        if old_entry is None or new_entry is None:
            return [f"{path}: deleting or replacing guard test file requires Owner-approved:"]
        try:
            old_text = read_blob(old_entry[1], f"{base}:{path}")
            new_text = read_blob(new_entry[1], f"{head}:{path}")
        except ValueError as exc:
            return [f"{path}: {exc}"]
        return check_ci_perf_guards(path, old_text, new_text)

    if NEW_GUARD_RE.match(path):
        if old_entry is None and new_entry is not None:
            st = diff_status(base, head, path)
            if st == "A":
                return []
            return [f"{path}: guard test file status must be A (got {st!r})"]
        return [f"{path}: modifying or deleting existing guard test file requires Owner-approved:"]

    if path == ".agents/ratchets.json":
        if new_entry is None:
            return [f"{path}: deleting ratchets file requires Owner-approved:"]
        try:
            new_text = read_blob(new_entry[1], f"{head}:{path}")
            new_data = parse_strict_json(new_text, f"head:{path}")
            if old_entry is None:
                return []
            old_text = read_blob(old_entry[1], f"{base}:{path}")
            old_data = parse_strict_json(old_text, f"base:{path}")
        except ValueError as exc:
            return [f"{path}: {exc}"]
        out: list[str] = []
        check_json_monotonic(old_data, new_data, "$", None, out)
        return [f"{path}: {msg}" for msg in out]

    if path in SH_GUARD_SCRIPTS:
        if old_entry is None or new_entry is None:
            return [f"{path}: adding or deleting guarded script requires Owner-approved:"]
        try:
            old_text = read_blob(old_entry[1], f"{base}:{path}")
            new_text = read_blob(new_entry[1], f"{head}:{path}")
        except ValueError as exc:
            return [f"{path}: {exc}"]
        return check_guard_script(path, old_text, new_text)

    return [f"{path}: unknown monotonic-guarded path"]


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        die_err("usage: <base> <head> <path>...")
    base, head = argv[1], argv[2]
    all_violations: list[str] = []
    for path in argv[3:]:
        all_violations.extend(check_path(base, head, path))
    if all_violations:
        for line in all_violations:
            print(line)
        return 1
    return 0


try:
    raise SystemExit(main(sys.argv))
except SystemExit:
    raise
except Exception as exc:
    die_err(f"unexpected error: {exc}")
PY
}

check_monotonic_guards() {
  local f base_sha ancestor violations rc vp
  local mono_paths=() violating_paths=()
  while IFS= read -r f; do
    if monotonic_guard_path "$f"; then
      mono_paths+=("$f")
    fi
  done < <(jq -r '.[]' <<<"$files")
  [ "${#mono_paths[@]}" -gt 0 ] || return 0
  base_sha=$(field .baseRefOid)
  ensure_commit_in_store "$head" || die "cannot read head $head for monotonic guard check"
  ensure_commit_in_store "$base_sha" || die "cannot read base $base_sha for monotonic guard check"
  ancestor=$(git merge-base "$base_sha" "$head" 2>/dev/null) || die "cannot find merge base for monotonic guard check"
  rc=0
  violations=$(monotonic_guard_violations "$ancestor" "$head" "${mono_paths[@]}") || rc=$?
  [ "$rc" -ne 2 ] || die "monotonic guard check failed: ${violations:-error}"
  [ "$rc" -eq 0 ] && return 0
  [ "$rc" -eq 1 ] || die "monotonic guard check exited $rc"
  while IFS= read -r f; do
    vp=${f%%: *}
    [ -n "$vp" ] && monotonic_guard_path "$vp" || continue
    case " ${violating_paths[*]:-} " in *" $vp "*) ;; *) violating_paths+=("$vp") ;; esac
  done <<<"$violations"
  [ "${#violating_paths[@]}" -gt 0 ] || die "monotonic guard check returned no violating paths"
  load_owner_receipts owner "$ancestor..$head" "${violating_paths[@]}" || die "cannot list commits for monotonic guard check"
  if [ "$owner_receipt_count" -gt 0 ] && [ -z "$owner_receipt_missing" ]; then
    return 0
  fi
  refuse "PR weakens monotonic guard without Owner-approved: trailer (${violations%%$'\n'*})"
}

check_protected_paths() {
  check_owner_only_paths
  check_countersign_gate
  check_monotonic_guards
}
