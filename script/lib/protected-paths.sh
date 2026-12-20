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
  local py_script
  IFS= read -r -d '' py_script <<'PY' || true
import collections
import re
import sys

diff_text = sys.stdin.read()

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
    r"at_least|supply)",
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
PY_ASSIGN_RE = re.compile(rf"^\s*([A-Za-z_][A-Za-z0-9_]*)(?:\s*:\s*[A-Za-z0-9_.\[\] |]+)?\s*=\s*({NUM_RE})\s*(?:#.*)?$")
PY_KWARG_NUM_RE = re.compile(rf"\b([A-Za-z_][A-Za-z0-9_]*)\s*=\s*({NUM_RE})\b")
SH_ASSIGN_RE = re.compile(rf"^\s*(?:export\s+|local\s+|readonly\s+)?([A-Za-z_][A-Za-z0-9_]*)=(?:[\"']?\$\{{([A-Za-z_][A-Za-z0-9_]*):-({NUM_RE})\}}[\"']?|({NUM_RE}))\s*(?:#.*)?$")
JSON_NUM_RE = re.compile(rf"^\s*\"([^\"]+)\"\s*:\s*({NUM_RE})\s*,?\s*$")
JSON_BOOL_RE = re.compile(r"^\s*\"([^\"]+)\"\s*:\s*(true|false)\s*,?\s*$")
SH_CMP_RE = re.compile(rf"\$(?:\{{)?([A-Za-z_][A-Za-z0-9_]*)(?:\}})?[\"']?\s+-(gt|ge|lt|le)\s+[\"']?({NUM_RE})\b")

PY_DEF_RE = re.compile(r"^\s*def\s+((?:test_|check_|_evaluate_)[A-Za-z0-9_]*)\s*\(")
SH_DEF_RE = re.compile(r"^\s*(?:function\s+)?((?:test_|check_)[A-Za-z0-9_]*)\s*\(\s*\)")
CALL_CHECK_RE = re.compile(r"^\s*((?:check|verify|assert|expect)_[A-Za-z0-9_]+)\s*(?:\(|$|\s)")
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

def is_comment_or_blank(line, path):
    s = line.strip()
    if not s:
        return True
    if path.endswith(".json"):
        return False
    return s.startswith("#")

def extract_numerics(line, path):
    """Yield (key, float_val, direction) for threshold/ratchet numeric assignments."""
    if path.endswith(".json"):
        m = JSON_NUM_RE.match(line)
        if m:
            key, raw = m.group(1), m.group(2)
            yield (key, float(raw), direction_of(key))
        return
    if path.endswith(".py"):
        m = PY_ASSIGN_RE.match(line)
        if m:
            key, raw = m.group(1), m.group(2)
            if THRESHOLD_KEY_RE.search(key):
                yield (key, float(raw), direction_of(key))
            return
        m = JSON_NUM_RE.match(line)
        if m:
            key, raw = m.group(1), m.group(2)
            if THRESHOLD_KEY_RE.search(key):
                yield (key, float(raw), direction_of(key))
            return
        for m in PY_KWARG_NUM_RE.finditer(line):
            key, raw = m.group(1), m.group(2)
            if THRESHOLD_KEY_RE.search(key):
                yield (key, float(raw), direction_of(key))
        return
    if path.endswith(".sh"):
        m = SH_ASSIGN_RE.match(line)
        if m:
            var, default_var, default_num, plain_num = m.groups()
            if default_num is not None:
                key, raw = default_var, default_num
            else:
                key, raw = var, plain_num
            if THRESHOLD_KEY_RE.search(key):
                yield (key, float(raw), direction_of(key))
            return
        m = PY_ASSIGN_RE.match(line)
        if m:
            key, raw = m.group(1), m.group(2)
            if THRESHOLD_KEY_RE.search(key):
                yield (key, float(raw), direction_of(key))
            return
        for m in SH_CMP_RE.finditer(line):
            var, op, raw = m.groups()
            if THRESHOLD_KEY_RE.search(var):
                # -gt/-ge compare against a ceiling (higher=looser); -lt/-le against a floor (lower=looser).
                d = "ceiling" if op in ("gt", "ge") else "floor"
                yield (f"cmp:{var}:-{op}", float(raw), d)
        for m in PY_KWARG_NUM_RE.finditer(line):
            key, raw = m.group(1), m.group(2)
            if THRESHOLD_KEY_RE.search(key):
                yield (key, float(raw), direction_of(key))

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
        m = CALL_CHECK_RE.match(line)
        if m:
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
        m = CALL_CHECK_RE.match(line)
        if m:
            yield ("call", m.group(1))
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

# Parse unified diff into file sections with hunks.
sections = []
cur = None
cur_hunk = None
old_path = None
rename_from = None

def start_section(old_p, new_p):
    global cur, cur_hunk
    cur = {"old": old_p, "new": new_p, "hunks": []}
    cur_hunk = None
    sections.append(cur)

for raw in diff_text.splitlines():
    if raw.startswith("diff --git "):
        old_path = None
        rename_from = None
        cur = None
        cur_hunk = None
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
        continue
    if raw.startswith("+++ "):
        new_path = clean_diff_path(raw[4:])
        start_section(old_path, new_path)
        old_path = None
        continue
    if cur is None:
        continue
    if raw.startswith("@@ "):
        cur_hunk = {"rem": [], "add": []}
        cur["hunks"].append(cur_hunk)
        continue
    if raw.startswith("-") and not raw.startswith("---"):
        if cur_hunk is None:
            cur_hunk = {"rem": [], "add": []}
            cur["hunks"].append(cur_hunk)
        cur_hunk["rem"].append(raw[1:])
    elif raw.startswith("+") and not raw.startswith("+++"):
        if cur_hunk is None:
            cur_hunk = {"rem": [], "add": []}
            cur["hunks"].append(cur_hunk)
        cur_hunk["add"].append(raw[1:])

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

    # Per-hunk numeric, bool, and guard extractions.
    hunk_num_rem = []
    hunk_num_add = []
    num_dirs = {}
    bool_rem = collections.defaultdict(list)
    bool_add = collections.defaultdict(list)
    guard_rem = collections.Counter()
    guard_add = collections.Counter()

    for hunk in sec["hunks"]:
        nr = collections.defaultdict(list)
        na = collections.defaultdict(list)
        for line in hunk["rem"]:
            if is_comment_or_blank(line, path):
                continue
            for key, val, d in extract_numerics(line, path):
                nr[key].append(val)
                num_dirs[key] = d
            for key, bval in extract_bools(line, path):
                bool_rem[key].append(bval)
            for sig in extract_guards(line, path):
                guard_rem[sig] += 1
        for line in hunk["add"]:
            if is_comment_or_blank(line, path):
                continue
            for key, val, d in extract_numerics(line, path):
                na[key].append(val)
                num_dirs[key] = d
            for key, bval in extract_bools(line, path):
                bool_add[key].append(bval)
            for sig in extract_guards(line, path):
                guard_add[sig] += 1
            if path.endswith(".py") or path.endswith(".sh"):
                m = PY_ASSERT_RE.match(line)
                if m and PY_TRIVIAL_ASSERT_RE.match(m.group(1)):
                    violations.append((path, "added trivial assert True/1"))
        hunk_num_rem.append(nr)
        hunk_num_add.append(na)

    all_num_keys = set(num_dirs.keys())
    for key in sorted(all_num_keys):
        # Step 1: cancel identical (key, value) pairs across the whole file.
        rem_all = collections.Counter()
        add_all = collections.Counter()
        for nr, na in zip(hunk_num_rem, hunk_num_add):
            rem_all.update(nr.get(key, ()))
            add_all.update(na.get(key, ()))
        for val in list(rem_all.keys()):
            common = min(rem_all[val], add_all[val])
            if common:
                rem_all[val] -= common
                add_all[val] -= common

        # Step 2: pair remaining values within each hunk first (for duplicate keys).
        rem_leftover = []
        add_leftover = []
        rem_budget = dict(rem_all)
        add_budget = dict(add_all)
        direction = num_dirs[key]

        def check_pair(old_v, new_v, k=key, d=direction, p=path):
            if d == "ceiling" and new_v > old_v:
                violations.append((p, f"raised ceiling {k} ({old_v:g} -> {new_v:g})"))
            elif d == "floor" and new_v < old_v:
                violations.append((p, f"lowered floor {k} ({old_v:g} -> {new_v:g})"))

        for nr, na in zip(hunk_num_rem, hunk_num_add):
            r_vals = []
            for v in nr.get(key, ()):
                if rem_budget.get(v, 0) > 0:
                    rem_budget[v] -= 1
                    r_vals.append(v)
            a_vals = []
            for v in na.get(key, ()):
                if add_budget.get(v, 0) > 0:
                    add_budget[v] -= 1
                    a_vals.append(v)
            r_vals.sort()
            a_vals.sort()
            paired = min(len(r_vals), len(a_vals))
            for idx in range(paired):
                check_pair(r_vals[idx], a_vals[idx])
            rem_leftover.extend(r_vals[paired:])
            add_leftover.extend(a_vals[paired:])

        # Step 3: pair any remaining values across hunks (refactored/moved + changed).
        rem_leftover.sort()
        add_leftover.sort()
        paired = min(len(rem_leftover), len(add_leftover))
        for idx in range(paired):
            check_pair(rem_leftover[idx], add_leftover[idx])
        for old_v in rem_leftover[paired:]:
            violations.append((path, f"removed threshold {key} ({old_v:g})"))

    # Boolean guard checks (JSON ratchets).
    for key in sorted(set(bool_rem.keys()) | set(bool_add.keys())):
        rc = collections.Counter(bool_rem.get(key, ()))
        ac = collections.Counter(bool_add.get(key, ()))
        for bval in (True, False):
            common = min(rc[bval], ac[bval])
            rc[bval] -= common
            ac[bval] -= common
        true_removed = rc[True]
        false_added = ac[False]
        if true_removed > 0 and false_added > 0:
            violations.append((path, f"disabled boolean guard {key} (true -> false)"))
        elif true_removed > ac[True]:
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
  printf '%s\n' "$diff" | python3 -c "$py_script"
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
