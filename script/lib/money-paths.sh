# shellcheck shell=bash
# The one definition of the money and secrets paths. pr-review.sh picks its dual review from it and
# ship.sh asks for a secops-finops Verdict on a PR that touches one (#2142). Source it, do not run it.
REVIEW_MODEL_MONEY='(^|/)(payment|payments|stripe|wallet|ledger|billing|subscription|secrets)'
