#!/usr/bin/env bash
# Classify one Copilot screen read (#2299). Pure: no orca calls, no sleeps. Sourced by worker-startup.sh and its test.
# Input: the JSON of `orca terminal read --screen --json`; the screen rows are .result.terminal.tail (captured on niteking,
# copilot 1.0.118, fixtures in script/tests/fixtures/copilot-screen/). Prints one state word, first match wins:
#   read-failed  no screen text
#   trust        a folder trust question anywhere on the screen
#   question     a permission or choice menu anywhere on the screen ("Requested action", "Copilot needs information",
#                or the menu footer "enter to select")
#   working      Copilot's busy word (Working or Thinking) in the footer, with no paste marker in the input box
#   pending      the "[Paste #N - M lines]" marker inside the input box
#   other        anything else, including a marker outside the input box (stale history)
# The input box has a variable height (it grows with typed text). It starts at the last row beginning with the top border
# "╻▄" and ends at the last row beginning with the bottom border "╹▀". The footer is every row after that bottom border.

copilot_screen_state() { # <orca read json>
  local text region footer
  text=$(jq -r '(.result.terminal.tail // []) | if type == "array" then join("\n") else empty end' <<<"${1:-}" 2>/dev/null || true)
  grep -q "[^[:space:]]" <<<"$text" || { echo read-failed; return 0; }
  if grep -qiE 'Confirm folder trust|trust the files in this folder|trust this folder' <<<"$text"; then echo trust; return 0; fi
  if grep -qE 'Requested action|Copilot needs information|enter to select' <<<"$text"; then echo question; return 0; fi
  region=$(awk '/^╻▄/ { r = ""; on = 1; next } /^╹▀/ { on = 0 } on { r = r $0 "\n" } END { printf "%s", r }' <<<"$text")
  footer=$(awk '/^╹▀/ { f = ""; next } { f = f $0 "\n" } END { printf "%s", f }' <<<"$text")
  if grep -qE '\[Paste #[0-9]+ - [0-9]+ lines?\]' <<<"$region"; then echo pending; return 0; fi
  if grep -qE '(Working|Thinking)' <<<"$footer"; then echo working; return 0; fi
  echo other
}
