#!/usr/bin/env bash
# Tests for script/copilot-trust.sh (#2279). Every case runs with a temp HOME, never the real ~/.copilot.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
SCRIPT="$ROOT/script/copilot-trust.sh"
TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME"
unset COPILOT_HOME
CFG="$HOME/.copilot/config.json"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
mkdir -p "$TMP/wt-a" "$TMP/wt-b"
A="$TMP/wt-a" B="$TMP/wt-b"
folders() { sed '/^[[:space:]]*\/\//d' "$CFG" | jq -c '.trustedFolders'; }
run() { out=$(bash "$SCRIPT" "$@" 2>&1); rc=$?; }

# 1. missing file: created with the path
run "$A"
if [ "$rc" -eq 0 ] && [ "$(folders)" = "[\"$A\"]" ]; then ok "missing file is created with the path"; else bad "missing file (rc=$rc, $out)"; fi

# 2. existing list, comment lines, other keys and a token: all kept, path appended, nothing secret printed
mkdir -p "$HOME/.copilot"
cat >"$CFG" <<JSON
// User settings belong in settings.json.
// This file is managed automatically.
{
  "firstLaunchAt": "2026-06-26T03:34:44.357Z",
  "trustedFolders": [
    "/Users/x/projects/other"
  ],
  "copilot_tokens": {"u": "SECRET-TOKEN-VALUE"},
  "keep": true
}
JSON
chmod 600 "$CFG"
run "$A"
if [ "$rc" -eq 0 ] && [ "$(folders)" = "[\"/Users/x/projects/other\",\"$A\"]" ]; then ok "existing list keeps its entries and gains the path"; else bad "existing list (rc=$rc, $out)"; fi
if [ "$(sed '/^[[:space:]]*\/\//d' "$CFG" | jq -r '.keep, .firstLaunchAt, .copilot_tokens.u' | tr '\n' ' ')" = "true 2026-06-26T03:34:44.357Z SECRET-TOKEN-VALUE " ]; then ok "other keys are preserved"; else bad "other keys changed"; fi
if [ "$(head -2 "$CFG")" = "$(printf '// User settings belong in settings.json.\n// This file is managed automatically.')" ]; then ok "leading comment lines are kept"; else bad "comment lines lost"; fi
if ! grep -q SECRET <<<"$out"; then ok "no token value in the output"; else bad "token printed"; fi
if [ "$(stat -c %a "$CFG" 2>/dev/null || stat -f %Lp "$CFG")" = 600 ]; then ok "file mode stays 600"; else bad "file mode changed"; fi

# 3. path already present: no duplicate, file untouched
before=$(cksum <"$CFG")
run "$A"
if [ "$rc" -eq 0 ] && [ "$(cksum <"$CFG")" = "$before" ] && grep -q "already trusted" <<<"$out"; then ok "a listed path is not added twice"; else bad "duplicate handling (rc=$rc, $out)"; fi

# 4. two paths in one call, one of them listed
run "$A" "$B"
if [ "$rc" -eq 0 ] && [ "$(folders | jq -r 'map(select(. == "'"$A"'")) | length')" = 1 ] && folders | grep -qF "$B"; then ok "several paths in one call"; else bad "several paths (rc=$rc, $out)"; fi

# 5. COPILOT_HOME override and a path that is not a directory
COPILOT_HOME="$TMP/alt" run "$A"
if [ "$rc" -eq 0 ] && [ -f "$TMP/alt/config.json" ]; then ok "COPILOT_HOME is honored"; else bad "COPILOT_HOME (rc=$rc, $out)"; fi
run "$TMP/nope"
[ "$rc" -ne 0 ] && ok "a missing directory fails" || bad "missing directory passed"

# 6. a config that is not JSON is left unchanged
printf '// c\n{ not json\n' >"$CFG"; before=$(cksum <"$CFG")
run "$B"
if [ "$rc" -ne 0 ] && [ "$(cksum <"$CFG")" = "$before" ]; then ok "unparsable config is left unchanged"; else bad "unparsable config (rc=$rc)"; fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
