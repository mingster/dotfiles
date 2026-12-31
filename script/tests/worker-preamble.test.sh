#!/usr/bin/env bash
# Unit tests for script/worker-preamble.py: worker.md line-1 injection, repo-relative preference,
# muggle exemption, and fail-closed errors on missing required pstack kickoff files (#3176).
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SUT="$ROOT/script/worker-preamble.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ -z "${2:-}" ] || echo "  $2"; }

seed_pstack() { # <root> [files...]
  local base="$1"
  shift
  for rel in "$@"; do
    mkdir -p "$base/$(dirname "$rel")"
    printf 'content of %s\n' "$rel" >"$base/$rel"
  done
}

# 1. Happy path from home/dotfiles: line 1 is worker.md, includes SKILL.md, ORCA-ADAPTER.md, role file, PR body rule.
H1="$TMP/h1"
D1="$TMP/d1"
seed_pstack "$H1" \
  .agents/skills/poteto-mode/worker.md \
  .agents/skills/poteto-mode/SKILL.md \
  .agents/skills/orca-adapter/ORCA-ADAPTER.md \
  .claude/agents/fullstack-dev.md
mkdir -p "$D1"
out=$(python3 "$SUT" --role fullstack-dev --home "$H1" --dotfiles "$D1" 2>"$TMP/e1")
rc=$?
first=$(printf '%s\n' "$out" | head -n 1)
if [ "$rc" -eq 0 ] \
  && [ "$first" = "Read $H1/.agents/skills/poteto-mode/worker.md before anything else." ] \
  && grep -qF -- "- $H1/.agents/skills/poteto-mode/SKILL.md" <<<"$out" \
  && grep -qF -- "- $H1/.agents/skills/orca-adapter/ORCA-ADAPTER.md" <<<"$out" \
  && grep -qF -- "- $H1/.claude/agents/fullstack-dev.md" <<<"$out" \
  && grep -qF 'bash ~/dotfiles/script/check-pr-body.sh' <<<"$out"; then
  ok "non-muggle kickoff injects worker.md on line 1 with required files"
else
  bad "non-muggle kickoff injects worker.md on line 1" "rc=$rc first=$first err=$(cat "$TMP/e1")"
fi

# 2. Repo-relative preference: when --repo has .agents/skills/..., emit repo-relative paths even when home also has copies.
R2="$TMP/repo2"
seed_pstack "$R2" \
  .agents/skills/poteto-mode/worker.md \
  .agents/skills/poteto-mode/SKILL.md \
  .agents/skills/orca-adapter/ORCA-ADAPTER.md
out=$(python3 "$SUT" --role fullstack-dev --home "$H1" --dotfiles "$D1" --repo "$R2" 2>"$TMP/e2")
rc=$?
first=$(printf '%s\n' "$out" | head -n 1)
if [ "$rc" -eq 0 ] \
  && [ "$first" = "Read .agents/skills/poteto-mode/worker.md before anything else." ] \
  && grep -qF -- "- .agents/skills/poteto-mode/SKILL.md" <<<"$out" \
  && grep -qF -- "- .agents/skills/orca-adapter/ORCA-ADAPTER.md" <<<"$out" \
  && grep -qF -- "- $H1/.claude/agents/fullstack-dev.md" <<<"$out"; then
  ok "prefers repo-relative .agents/skills/... when present in target repo"
else
  bad "prefers repo-relative .agents/skills/..." "rc=$rc first=$first out=$out err=$(cat "$TMP/e2")"
fi

# 3. Muggle role: never injects worker.md or pstack files, and does not fail when pstack files are missing.
H3="$TMP/h3"
D3="$TMP/d3"
seed_pstack "$H3" .claude/agents/muggle.md
mkdir -p "$D3"
out=$(python3 "$SUT" --role muggle --home "$H3" --dotfiles "$D3" 2>"$TMP/e3")
rc=$?
if [ "$rc" -eq 0 ] \
  && ! grep -q 'poteto-mode/worker.md' <<<"$out" \
  && ! grep -q 'ORCA-ADAPTER.md' <<<"$out" \
  && grep -qF -- "- $H3/.claude/agents/muggle.md" <<<"$out"; then
  ok "muggle role skips worker.md and pstack kickoff requirements"
else
  bad "muggle role skips worker.md" "rc=$rc out=$out err=$(cat "$TMP/e3")"
fi

# 4. Failure path: missing poteto-mode/worker.md exits non-zero and names the missing file.
H4="$TMP/h4"
D4="$TMP/d4"
seed_pstack "$H4" \
  .agents/skills/poteto-mode/SKILL.md \
  .agents/skills/orca-adapter/ORCA-ADAPTER.md
mkdir -p "$D4"
out=$(python3 "$SUT" --role fullstack-dev --home "$H4" --dotfiles "$D4" 2>"$TMP/e4")
rc=$?
err=$(cat "$TMP/e4")
if [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'poteto-mode/worker.md' <<<"$err"; then
  ok "fails closed when poteto-mode/worker.md is missing"
else
  bad "fails closed when poteto-mode/worker.md is missing" "rc=$rc out=$out err=$err"
fi

# 5. Failure path: missing poteto-mode/SKILL.md exits non-zero and names the missing file.
H5="$TMP/h5"
seed_pstack "$H5" \
  .agents/skills/poteto-mode/worker.md \
  .agents/skills/orca-adapter/ORCA-ADAPTER.md
out=$(python3 "$SUT" --role fullstack-dev --home "$H5" --dotfiles "$D4" 2>"$TMP/e5")
rc=$?
err=$(cat "$TMP/e5")
if [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'poteto-mode/SKILL.md' <<<"$err"; then
  ok "fails closed when poteto-mode/SKILL.md is missing"
else
  bad "fails closed when poteto-mode/SKILL.md is missing" "rc=$rc out=$out err=$err"
fi

# 6. Failure path: missing orca-adapter/ORCA-ADAPTER.md exits non-zero and names the missing file.
H6="$TMP/h6"
seed_pstack "$H6" \
  .agents/skills/poteto-mode/worker.md \
  .agents/skills/poteto-mode/SKILL.md
out=$(python3 "$SUT" --role fullstack-dev --home "$H6" --dotfiles "$D4" 2>"$TMP/e6")
rc=$?
err=$(cat "$TMP/e6")
if [ "$rc" -ne 0 ] && [ -z "$out" ] && grep -q 'orca-adapter/ORCA-ADAPTER.md' <<<"$err"; then
  ok "fails closed when orca-adapter/ORCA-ADAPTER.md is missing"
else
  bad "fails closed when orca-adapter/ORCA-ADAPTER.md is missing" "rc=$rc out=$out err=$err"
fi

# 7. Python API: prepend() injects worker.md on line 1, is idempotent, and raises on missing worker.md.
if python3 - "$SUT" "$H1" "$D1" "$R2" "$H4" "$D4" <<'PY'
import importlib.util, sys
sut, h1, d1, r2, h4, d4 = sys.argv[1:]
spec = importlib.util.spec_from_file_location('worker_preamble', sut)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# 3-tuple paths() remains backward-compatible
poteto, adapter, role_file = mod.paths('fullstack-dev', home=h1, dotfiles=d1, repo=r2)
assert poteto == '.agents/skills/poteto-mode/SKILL.md', poteto
assert adapter == '.agents/skills/orca-adapter/ORCA-ADAPTER.md', adapter
assert role_file.endswith('/.claude/agents/fullstack-dev.md'), role_file

# prepend() puts worker.md on line 1 and is idempotent
text = mod.prepend('Refs o/r#1\n', 'fullstack-dev', home=h1, dotfiles=d1, repo=r2)
assert text.splitlines()[0] == 'Read .agents/skills/poteto-mode/worker.md before anything else.', text
assert mod.prepend(text, 'fullstack-dev', home=h1, dotfiles=d1, repo=r2) == text

# Existing brief listing SKILL.md + ORCA-ADAPTER.md without worker.md gets worker.md prepended on line 1
legacy = 'Read:\n- /x/poteto-mode/SKILL.md\n- /x/ORCA-ADAPTER.md\n\nRefs o/r#1\n'
upgraded = mod.prepend(legacy, 'fullstack-dev', home=h1, dotfiles=d1, repo=r2)
assert upgraded.splitlines()[0] == 'Read .agents/skills/poteto-mode/worker.md before anything else.', upgraded
assert mod.prepend(upgraded, 'fullstack-dev', home=h1, dotfiles=d1, repo=r2) == upgraded

# Missing worker.md raises MissingKickoffFileError
try:
    mod.prepend('Refs o/r#1\n', 'fullstack-dev', home=h4, dotfiles=d4)
except mod.MissingKickoffFileError as exc:
    assert 'poteto-mode/worker.md' in str(exc), str(exc)
else:
    raise AssertionError('expected MissingKickoffFileError')

# Regression (#3176): prose mentioning all three filenames still gets worker.md on line 1
prose = (
    'Fix the helper behavior.\n\n'
    'Context mentions poteto-mode/SKILL.md, ORCA-ADAPTER.md, and poteto-mode/worker.md in prose.\n'
)
prose_out = mod.prepend(prose, 'fullstack-dev', home=h1, dotfiles=d1, repo=r2)
assert prose_out.splitlines()[0] == 'Read .agents/skills/poteto-mode/worker.md before anything else.', prose_out

# Regression (#3176): same prose brief fails closed when worker.md is absent
try:
    mod.prepend(prose, 'fullstack-dev', home=h4, dotfiles=d4)
except mod.MissingKickoffFileError as exc:
    assert 'poteto-mode/worker.md' in str(exc), str(exc)
else:
    raise AssertionError('expected MissingKickoffFileError for prose brief missing worker.md')

# Guard (#3176): a brief that already has the kickoff line on line 1 is not duplicated
already = (
    'Read .agents/skills/poteto-mode/worker.md before anything else.\n\n'
    'Body mentions poteto-mode/SKILL.md, ORCA-ADAPTER.md, and poteto-mode/worker.md.\n'
)
already_out = mod.prepend(already, 'fullstack-dev', home=h1, dotfiles=d1, repo=r2)
kickoff_lines = [
    ln for ln in already_out.splitlines()
    if ln.startswith('Read ') and 'poteto-mode/worker.md before anything else.' in ln
]
assert len(kickoff_lines) == 1, already_out
assert already_out.splitlines()[0] == 'Read .agents/skills/poteto-mode/worker.md before anything else.', already_out
PY
then
  ok "Python API prepend/paths works and raises MissingKickoffFileError on missing worker.md"
else
  bad "Python API prepend/paths failed"
fi

# 8. Read-only verification/review roles skip PR_BODY_RULE while keeping pstack kickoff lines (except muggle).
H8="$TMP/h8"
seed_pstack "$H8" \
  .agents/skills/poteto-mode/worker.md \
  .agents/skills/poteto-mode/SKILL.md \
  .agents/skills/orca-adapter/ORCA-ADAPTER.md \
  .claude/agents/qa-sdet.md \
  .claude/agents/ux-uat.md \
  .claude/agents/muggle.md \
  .claude/agents/release-manager.md
ro_ok=1
for role in qa-sdet ux-uat muggle release-manager " QA-SDET "; do
  out=$(python3 "$SUT" --role "$role" --home "$H8" --dotfiles "$D1" 2>"$TMP/e8")
  rc=$?
  if [ "$rc" -ne 0 ] \
    || grep -qF 'check-pr-body.sh' <<<"$out" \
    || grep -qF 'gh pr create' <<<"$out"; then
    bad "read-only role ($role) skips PR_BODY_RULE" "rc=$rc out=$out err=$(cat "$TMP/e8")"
    ro_ok=0
  fi
done
if [ "$ro_ok" -eq 1 ]; then
  ok "read-only roles (qa-sdet, ux-uat, muggle, release-manager) omit PR_BODY_RULE"
fi

# 9. Negative path (fail-safe): builder, unknown, and empty roles always keep PR_BODY_RULE.
fs_ok=1
for role in fullstack-dev architect-pm unknown-role qa-sdet-extra ""; do
  out=$(python3 "$SUT" --role "$role" --home "$H1" --dotfiles "$D1" 2>"$TMP/e9")
  rc=$?
  if [ "$rc" -ne 0 ] \
    || ! grep -qF 'bash ~/dotfiles/script/check-pr-body.sh' <<<"$out" \
    || ! grep -qF 'bash bin/check-pr-body.sh <body file>' <<<"$out"; then
    bad "fail-safe role ($role) keeps PR_BODY_RULE" "rc=$rc out=$out err=$(cat "$TMP/e9")"
    fs_ok=0
  fi
done
if [ "$fs_ok" -eq 1 ]; then
  ok "builder, unknown, and empty roles fail safe by keeping PR_BODY_RULE"
fi

# 10. Python API prepend(): read-only roles omit PR_BODY_RULE across all branches; unknown/empty keep it.
if python3 - "$SUT" "$H8" "$D1" "$R2" <<'PY'
import importlib.util, sys
sut, h8, d1, r2 = sys.argv[1:]
spec = importlib.util.spec_from_file_location('worker_preamble', sut)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

legacy = 'Read:\n- /x/poteto-mode/SKILL.md\n- /x/ORCA-ADAPTER.md\n\nRefs o/r#1\n'
already = 'Read .agents/skills/poteto-mode/worker.md before anything else.\n\nRefs o/r#1\n'

for role in ('qa-sdet', 'ux-uat', 'release-manager'):
    for sample in ('Refs o/r#1\n', legacy, already):
        res = mod.prepend(sample, role, home=h8, dotfiles=d1, repo=r2)
        assert res.splitlines()[0] == 'Read .agents/skills/poteto-mode/worker.md before anything else.', (role, res)
        assert 'check-pr-body.sh' not in res, (role, res)
        assert 'gh pr create' not in res, (role, res)
        assert mod.prepend(res, role, home=h8, dotfiles=d1, repo=r2) == res, (role, 'not idempotent')

for role in ('fullstack-dev', 'unknown-role', '', None):
    for sample in ('Refs o/r#1\n', legacy, already):
        res = mod.prepend(sample, role, home=h8, dotfiles=d1, repo=r2)
        assert 'bash ~/dotfiles/script/check-pr-body.sh' in res, (role, res)
        assert mod.prepend(res, role, home=h8, dotfiles=d1, repo=r2) == res, (role, 'not idempotent')
PY
then
  ok "Python API prepend() omits PR_BODY_RULE for read-only roles and fails safe for builder/unknown/empty roles"
else
  bad "Python API prepend() read-only/fail-safe PR_BODY_RULE check failed"
fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
