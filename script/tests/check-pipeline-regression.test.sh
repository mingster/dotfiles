#!/usr/bin/env bash
# Tests for script/check-pipeline-regression.sh (#2751).
# Verifies the end-to-end synthetic regression suite passes on the repo and
# fails loudly when each core pipeline invariant is mutated in a temp copy.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
runner="$repo/script/check-pipeline-regression.sh"

fail=0
bad() { echo "FAIL: $1" >&2; fail=1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export FLEET_WATCH_LOG_PATH="$tmp/fleet-watch.log"

# 1. --help exits 0 and prints usage.
if ! out=$(bash "$runner" --help 2>&1); then
  bad "--help exited non-zero"
fi
grep -qF "check-pipeline-regression.sh" <<<"$out" || bad "--help missing script name"

# 2. Clean repo passes all 12 invariants.
if ! out=$(bash "$runner" --root "$repo" 2>&1); then
  bad "clean repo failed: $out"
else
  grep -qF "pipeline-regression: PASS" <<<"$out" || bad "missing PASS summary: $out"
  for inv in pr-body-gate checks-pass-triggers-review cross-family-strong-review fleet-watch-wake-and-unpark backlog-supply-floor \
    issue-scan-no-budget-death-spiral backlog-sweep-pending-self-heal auto-scale-and-starvation-alarm \
    pr-close-priority-and-caps agy-wave-fit-and-babysit-traps daily-brief-pr-close-metrics \
    supply-fairness-and-unlabeled-guard; do
    grep -qF "PASS: $inv" <<<"$out" || bad "missing PASS line for $inv: $out"
  done
fi

# Helper: copy the scripts needed by check-pipeline-regression.sh into an isolated temp root.
make_copy() {
  local dst=$1
  mkdir -p "$dst/script/lib"
  cp "$repo/script/pr-body-gate.py" "$dst/script/"
  cp "$repo/script/pr-review.sh" "$dst/script/"
  cp "$repo/script/head-checks.sh" "$dst/script/"
  cp "$repo/script/receipt-state.py" "$dst/script/"
  cp "$repo/script/usage-gate.py" "$dst/script/"
  cp "$repo/script/usage-gate.config.json" "$dst/script/"
  cp "$repo/script/fleet-watch.py" "$dst/script/"
  cp "$repo/script/check-backlog-floor.sh" "$dst/script/"
  cp "$repo/script/self-regression-daily-brief.py" "$dst/script/"
  cp "$repo/script/check-pipeline-sla.py" "$dst/script/" 2>/dev/null || true
  cp "$repo/script/pr-tier.py" "$dst/script/" 2>/dev/null || true
  if [ -d "$repo/script/lib" ]; then
    cp -R "$repo/script/lib/." "$dst/script/lib/"
  fi
  chmod +x "$dst/script/"*.sh "$dst/script/"*.py 2>/dev/null || true
}

# 3. Breaking pr-body-gate.py causes non-zero exit naming pr-body-gate.
c1="$tmp/break-body-gate"
make_copy "$c1"
python3 - "$c1/script/pr-body-gate.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text()
p.write_text(text.replace("def finish_block_reason(", "def _orig_finish_block_reason(") +
             "\ndef finish_block_reason(*args, **kwargs):\n    return None\n")
PY
if out=$(bash "$runner" --root "$c1" 2>&1); then
  bad "broken pr-body-gate.py should fail regression suite"
else
  grep -qF "FAIL: pr-body-gate" <<<"$out" || bad "broken pr-body-gate.py did not name failing invariant: $out"
fi

# 4. Breaking trigger_pr_review in head-checks.sh causes non-zero exit naming checks-pass-triggers-review.
c2="$tmp/break-trigger"
make_copy "$c2"
python3 - "$c2/script/head-checks.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text()
p.write_text(text.replace("trigger_pr_review()", "trigger_pr_review() {\n  return 0\n}\n_disabled_trigger_pr_review()"))
PY
if out=$(bash "$runner" --root "$c2" 2>&1); then
  bad "broken trigger_pr_review should fail regression suite"
else
  grep -qF "FAIL: checks-pass-triggers-review" <<<"$out" || bad "broken trigger_pr_review did not name failing invariant: $out"
fi

# 5. Breaking strong_cross_family_review in fleet-watch.py causes non-zero exit naming cross-family-strong-review.
c3="$tmp/break-cross-family"
make_copy "$c3"
python3 - "$c3/script/fleet-watch.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text()
p.write_text(text.replace(
    "return bool(builder_family) and builder_family != review_family",
    "return True",
))
PY
if out=$(bash "$runner" --root "$c3" 2>&1); then
  bad "broken strong_cross_family_review should fail regression suite"
else
  grep -qF "FAIL: cross-family-strong-review" <<<"$out" || bad "broken strong_cross_family_review did not name failing invariant: $out"
fi

# 6. Breaking overlap_hold in fleet-watch.py causes non-zero exit naming fleet-watch-wake-and-unpark.
c4="$tmp/break-fleet-watch"
make_copy "$c4"
python3 - "$c4/script/fleet-watch.py" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text()
p.write_text(text.replace(
    "if entry.get('fp') != overlap_fingerprint(row, pr_rows) or entry.get('passes', 0) >= OVERLAP_HOLD_PASSES:",
    "if False:",
))
PY
if out=$(bash "$runner" --root "$c4" 2>&1); then
  bad "broken overlap_hold should fail regression suite"
else
  grep -qF "FAIL: fleet-watch-wake-and-unpark" <<<"$out" || bad "broken overlap_hold did not name failing invariant: $out"
fi

# 7. Breaking check-backlog-floor.sh causes non-zero exit naming backlog-supply-floor.
c5="$tmp/break-backlog"
make_copy "$c5"
python3 - "$c5/script/check-backlog-floor.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text()
p.write_text(text.replace("sys.exit(1)", "sys.exit(0)"))
PY
if out=$(bash "$runner" --root "$c5" 2>&1); then
  bad "broken check-backlog-floor.sh should fail regression suite"
else
  grep -qF "FAIL: backlog-supply-floor" <<<"$out" || bad "broken check-backlog-floor.sh did not name failing invariant: $out"
fi

# 8. Deleting script/pr-review.sh causes non-zero exit (no silent skip).
c6="$tmp/missing-pr-review"
make_copy "$c6"
rm -f "$c6/script/pr-review.sh"
if out=$(bash "$runner" --root "$c6" 2>&1); then
  bad "missing pr-review.sh should fail regression suite"
else
  grep -qF "missing script/pr-review.sh" <<<"$out" || bad "missing pr-review.sh did not report missing file: $out"
fi

# 9. Invalid --root exits non-zero.
if bash "$runner" --root "$tmp/does-not-exist" >/dev/null 2>&1; then
  bad "missing --root directory should exit non-zero"
fi

# Helper: apply one text swap to a copied script, run the suite, and expect it to name the broken invariant.
expect_break() {
  local copy="$tmp/break-$1" script=$2 old=$3 new=$4 inv=$5 out
  make_copy "$copy"
  python3 - "$copy/script/$script" "$old" "$new" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text()
assert sys.argv[2] in text, "mutation target is gone: " + sys.argv[2]
p.write_text(text.replace(sys.argv[2], sys.argv[3]))
PY
  if out=$(bash "$runner" --root "$copy" 2>&1); then
    echo "FAIL: $1 should fail the regression suite" >&2
    return 1
  fi
  grep -qF "FAIL: $inv" <<<"$out" || { echo "FAIL: $1 did not name $inv: $out" >&2; return 1; }
}

# 10. Each half of invariants 6 to 8 fails on its own. The copies are independent, so they run at the same time.
pids=()
expect_break admit-cache fleet-watch.py "if candidate not in remote_admit_cache:" "if True:" \
  issue-scan-no-budget-death-spiral & pids+=($!)
expect_break pending-never-clears fleet-watch.py "return ['backlog_sweep_pending_cleared']" "return []" \
  backlog-sweep-pending-self-heal & pids+=($!)
expect_break pending-ignores-live-worker fleet-watch.py \
  "if any(_backlog_sweep_worker_matches(w, '') and worker_row_is_live(w) for w in workers or ()):" "if False:" \
  backlog-sweep-pending-self-heal & pids+=($!)
expect_break alarm-on-first-pass fleet-watch.py "state['issue_scan_starved_passes'] < 2" \
  "state['issue_scan_starved_passes'] < 1" auto-scale-and-starvation-alarm & pids+=($!)
expect_break auto-is-static fleet-watch.py "    return total if seen_data else None" "    return None" \
  auto-scale-and-starvation-alarm & pids+=($!)
expect_break floor-back-to-12 check-backlog-floor.sh "raw_floor >= 0 else 15" "raw_floor >= 0 else 12" \
  backlog-supply-floor & pids+=($!)
expect_break ship-cap-back-to-3 fleet-watch.py "SHIP_PER_PASS = 8" "SHIP_PER_PASS = 3" \
  pr-close-priority-and-caps & pids+=($!)
expect_break babysit-cap-back-to-2 fleet-watch.py "BABYSIT_PASS_CAP = 8" "BABYSIT_PASS_CAP = 2" \
  pr-close-priority-and-caps & pids+=($!)
expect_break pr-close-no-agy-reserve fleet-watch.py "cost + START_COST_AGY + START_TAIL <= PASS_KILL_LIMIT" "cost + START_COST_OTHER + START_TAIL <= PASS_HARD_END" \
  agy-wave-fit-and-babysit-traps & pids+=($!)
expect_break stale-checks-not-cleared fleet-watch.py "return has_newer_success" "return False" \
  agy-wave-fit-and-babysit-traps & pids+=($!)
expect_break dual-verdict-blocked fleet-watch.py "log_bits.append('dual_verdict_needs_qa=%s' % number)" "continue" \
  agy-wave-fit-and-babysit-traps & pids+=($!)
expect_break parked-never-unparks fleet-watch.py "parked.pop(park_key, None)" "return False" \
  agy-wave-fit-and-babysit-traps & pids+=($!)
expect_break brief-missing-close-metrics self-regression-daily-brief.py "out += pr_close_time_lines(github)" "pass" \
  daily-brief-pr-close-metrics & pids+=($!)
expect_break supply-ignores-shared-paths fleet-watch.py "return _paths_overlap_ignoring_shared(paths_a, paths_b, config)" \
  "return any(_paths_meet(a, b) for a in paths_a for b in paths_b)" supply-fairness-and-unlabeled-guard & pids+=($!)
expect_break refill-starves-secondary fleet-watch.py "return [repo for _idx, repo in indexed]" \
  "return list(unexhausted_repos or ())" supply-fairness-and-unlabeled-guard & pids+=($!)
expect_break audit-pm-silences-alarm fleet-watch.py "_is_live_backlog_refill_worker(w, state) for w in workers or ()" \
  "isinstance(w, dict) and str(w.get('_task_title') or '').endswith('|architect-pm') and worker_row_is_live(w) for w in workers or ()" \
  supply-fairness-and-unlabeled-guard & pids+=($!)
expect_break heavy-job-not-skipped fleet-watch.py "heavy_why = _host_heavy_job_reason(candidate, config, state, now, workers=workers, waiting_items=waiting_items)" \
  "heavy_why = None" supply-fairness-and-unlabeled-guard & pids+=($!)
for pid in "${pids[@]}"; do wait "$pid" || fail=1; done

[ "$fail" -eq 0 ] && echo "check-pipeline-regression.test: PASS"
exit "$fail"
