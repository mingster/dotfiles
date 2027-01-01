# shellcheck shell=bash
# The one definition of the money and secrets paths. pr-review.sh picks its dual review from it and
# ship.sh asks for a secops-finops Verdict on a PR that touches one (#2142). Source it, do not run it.
REVIEW_MODEL_MONEY='(^|/)(payment|payments|stripe|wallet|ledger|billing|subscription|secrets)'
# Test-only and locale-only paths ignored for secops-finops money gating when no production money path changed (#3458).
SECOPS_MONEY_IGNORE='(^|/)__tests__/|(^|/)locales/|\.(test|spec)\.[^/]+$'

# Print the first production money path from newline-separated stdin paths (ignoring test/locale-only paths), or nothing.
# Avoids head/grep -m1 early pipe close under pipefail on large file lists.
secops_money_path_hit() {
  local out=""
  out=$(grep -iE -- "$REVIEW_MODEL_MONEY" | grep -ivE -- "$SECOPS_MONEY_IGNORE" || true)
  [ -z "$out" ] || printf '%s\n' "${out%%$'\n'*}"
}
