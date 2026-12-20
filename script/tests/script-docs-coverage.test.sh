#!/usr/bin/env bash
# Every script/*.sh|py|ts is named in a doc (README.md, AGENTS.md, docs/, .github/, templates/agent-team/docs/) (#1600).
# A script that is only a test helper or an example goes on the exempt list below, with the reason.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
cd "$root" || exit 1

# Exempt by name (no doc needed): *.test.* files and test_setup.sh (a test wrapper), skipped in the loop below. Add
# `name.sh  # reason` lines here for other helpers and examples.
exempt='
'
exempt_names=$(printf '%s' "$exempt" | sed 's/#.*//' | tr -s ' \n' '\n\n')

docs=()
for d in README.md AGENTS.md docs .github templates/agent-team/docs; do [ -e "$d" ] && docs+=("$d"); done
missing=()
for f in script/*.sh script/*.py script/*.ts; do
  [ -f "$f" ] || continue
  name=${f#script/}
  case "$name" in *.test.*|test_setup.sh) continue ;; esac # tests and the test wrapper
  printf '%s\n' "$exempt_names" | grep -qxF "$name" && continue
  grep -rqF -- "$name" "${docs[@]}" || missing+=("$name")
done

rc=0
if [ "${#missing[@]}" -eq 0 ]; then
  echo "ok   every script/ file is named in a doc"
else
  echo "FAIL script/ files named in no doc (add a row to docs/agents/team-reference.md, or exempt them in this test):"
  printf '  %s\n' "${missing[@]}"
  rc=1
fi

# Tripwire (#2499 Fix round 1, test 16): the places under script/ that name a Claude model. It lives here because changed
# file test selection goes by base name, so this test runs on every script change and test_claude_model_sites.py does not.
# Note: script/pr-review.sh only matches builder family prefixes in review_author_family (it never picks a model).
model_sites='script/fleet-watch.config.example.json
script/fleet-watch.py
script/pr-body-gate.py
script/pr-review.sh
script/usage-gate.config.json
script/usage-gate.py
script/worker-startup.sh'
found=$(grep -rlwiE 'fable|opus|sonnet' script --exclude-dir=tests --exclude-dir=__pycache__ --exclude='*.test.sh' | sort)
if [ "$found" = "$model_sites" ]; then
  echo "ok   the script/ files that name a Claude model are the known list"
else
  echo "FAIL the script/ files that name fable, opus or sonnet changed. Add the new place to test 15 in"
  echo "     script/tests/test_claude_model_sites.py or to the shell tests, then to the list in this test:"
  diff <(printf '%s\n' "$model_sites") <(printf '%s\n' "$found") | sed 's/^/  /'
  rc=1
fi
exit "$rc"
