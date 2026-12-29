#!/usr/bin/env bash
# Fast, deterministic synthetic end-to-end regression suite for the agent pipeline (#2751).
# Verifies five core invariants together against a repo checkout (offline, temp fixtures only):
#   1. pr-body-gate: rejects malformed PR bodies before PR open and accepts valid ones.
#   2. checks-pass-triggers-review: Checks: PASS launches detached pr-review.sh once per head.
#   3. cross-family-strong-review: enforces cross-family Strong review and blocks duplicate runs.
#   4. fleet-watch-wake-and-unpark: routes FAIL to needs_fix, dedupes live fix workers, clears overlap holds.
#   5. backlog-supply-floor: flags unassigned ready-for-agent supply < 12 and passes >= 12.
# Usage: check-pipeline-regression.sh [-h | --help] [--root DIR]
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
default_root=$(cd "$script_dir/.." && pwd)
target_root="$default_root"

usage() { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit "${1:-2}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage 0 ;;
    --root)
      [ $# -ge 2 ] || usage 2
      target_root=$2
      shift 2
      ;;
    *) usage 2 ;;
  esac
done

if [ ! -d "$target_root/script" ]; then
  echo "FAIL: invalid --root directory: $target_root" >&2
  exit 2
fi
target_root=$(cd "$target_root" && pwd)

fail=0

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export FLEET_WATCH_LOG_PATH="$tmp/fleet-watch.log"

# Run all synthetic invariant checks in Python for speed, determinism, and zero network access.
if ! python3 - "$target_root" "$tmp" <<'PY'
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time

root = pathlib.Path(sys.argv[1])
tmp = pathlib.Path(sys.argv[2])
scripts = root / "script"

results = []


def record(name, ok, detail):
    results.append((name, bool(ok), detail))


def load_mod(mod_name, path):
    spec = importlib.util.spec_from_file_location(mod_name, str(path))
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


def wait_for(predicate, timeout=6.0, interval=0.05):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(interval)
    return predicate()


# ---------------------------------------------------------------------------
# Invariant 1: pr-body-gate rejects malformed bodies before PR open
# ---------------------------------------------------------------------------
def check_pr_body_gate():
    name = "pr-body-gate"
    gate = scripts / "pr-body-gate.py"
    pr_review = scripts / "pr-review.sh"
    if not gate.is_file():
        return record(name, False, "missing script/pr-body-gate.py")

    def run_gate(body, extra_args=()):
        return subprocess.run(
            [sys.executable, str(gate), *extra_args],
            input=body,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )

    valid_body = (
        "Closes #42\n"
        "Builder: agent=antigravity model=gemini-helium-high\n\n"
        "## Acceptance\n"
        "- [x] invariant passes\n\n"
        "## Verification\n"
        "- invariant passes: `python3 -m unittest script/tests/test_example.py` -> Ran 1 test in 0.01s, OK\n"
    )
    res_ok = run_gate(valid_body, ["--issue", "42"])
    if res_ok.returncode != 0:
        return record(name, False, f"valid body rejected: {res_ok.stdout.strip()}")

    missing_proof_body = (
        "Closes #42\n"
        "Builder: agent=antigravity model=gemini-helium-high\n\n"
        "## Acceptance\n"
        "- [x] invariant passes\n\n"
        "## Verification\n"
        "```sh\n"
        "python3 -m unittest script/tests/test_example.py\n"
        "Ran 1 test in 0.01s\n"
        "OK\n"
        "```\n"
    )
    unproved_entry_body = (
        "Closes #42\n"
        "Builder: agent=antigravity model=gemini-helium-high\n\n"
        "## Acceptance\n"
        "- [x] invariant passes\n\n"
        "## Verification\n"
        "- invariant passes: done\n"
        "- `python3 -m unittest script/tests/test_example.py` -> Ran 1 test in 0.01s, OK\n"
    )

    malformed_cases = [
        ("missing self-check", "Closes #42\nBuilder: agent=antigravity model=gemini-helium-high\n"),
        ("missing builder", "Closes #42\n## Self-check\npython3 -m unittest x.py\nOK\n"),
        ("unchecked acceptance", valid_body.replace("- [x]", "- [ ]")),
        ("missing issue link", valid_body.replace("Closes #42", "No link here")),
        ("missing acceptance proof", missing_proof_body),
        ("unproved acceptance entry", unproved_entry_body),
    ]
    for label, body in malformed_cases:
        res = run_gate(body, ["--issue", "42"])
        if res.returncode == 0:
            return record(name, False, f"malformed body accepted ({label})")
        if not res.stdout.strip():
            return record(name, False, f"malformed body rejected without reason ({label})")

    diff_file = tmp / "change.diff"
    diff_file.write_text(
        "diff --git a/src/app.py b/src/app.py\n"
        "--- a/src/app.py\n"
        "+++ b/src/app.py\n"
        "@@ -1,2 +1,2 @@\n"
        "-def compute(x):\n"
        "+def compute(x, y=0):\n"
        "     return x + y\n",
        encoding="utf-8",
    )
    res_readers = run_gate(valid_body, ["--issue", "42", "--diff", str(diff_file)])
    if res_readers.returncode == 0:
        return record(name, False, "changed definition without Readers: was accepted")

    if not pr_review.is_file():
        return record(name, False, "missing script/pr-review.sh")
    review_text = pr_review.read_text(encoding="utf-8", errors="replace")
    if "pr-body-gate.py" not in review_text:
        return record(name, False, "pr-review.sh no longer invokes pr-body-gate.py")

    record(name, True, "malformed rejected, valid accepted, Readers enforced")


# ---------------------------------------------------------------------------
# Invariant 2: Checks: PASS triggers detached pr-review.sh once per head
# ---------------------------------------------------------------------------
def check_checks_pass_triggers_review():
    name = "checks-pass-triggers-review"
    runner = scripts / "head-checks.sh"
    if not runner.is_file():
        return record(name, False, "missing script/head-checks.sh")

    work = tmp / "hc"
    repo = work / "fixture"
    binpath = work / "bin"
    home = work / "home"
    logs = work / "logs"
    locks = work / "locks"
    for d in (repo, binpath, home, logs, locks):
        d.mkdir(parents=True, exist_ok=True)

    reader = binpath / "reader"
    reader.write_text(
        "#!/usr/bin/env bash\n"
        'case "$1" in hardware) echo "12 8 1000000000";; model) echo fixture;; *) echo "0 90";; esac\n',
        encoding="utf-8",
    )
    reader.chmod(0o755)

    gh = binpath / "gh"
    gh.write_text(
        "#!/usr/bin/env python3\n"
        "import json, os, pathlib, sys\n"
        'if sys.argv[1:3] == ["pr", "view"]:\n'
        '    vf = pathlib.Path(os.environ["GH_VIEW_COUNT"])\n'
        "    n = int(vf.read_text()) + 1 if vf.exists() else 1\n"
        "    vf.write_text(str(n))\n"
        "    if n == 1:\n"
        '        print(json.dumps({"headRefOid": os.environ["GH_HEAD"], "baseRefOid": os.environ["GH_BASE"], "headRefName": "topic"}))\n'
        "    else:\n"
        '        comments = json.loads(os.environ.get("GH_COMMENTS_JSON", "[]"))\n'
        '        print(json.dumps({"state": "OPEN", "headRefOid": os.environ["GH_HEAD"], "comments": comments}))\n'
        'elif sys.argv[1:3] == ["pr", "comment"]:\n'
        '    body = pathlib.Path(sys.argv[sys.argv.index("--body-file") + 1]).read_text()\n'
        '    pathlib.Path(os.environ["COMMENTS"]).write_text(body)\n'
        "else:\n"
        "    sys.exit(1)\n",
        encoding="utf-8",
    )
    gh.chmod(0o755)

    fake_review = binpath / "fake-pr-review.sh"
    fake_review.write_text(
        "#!/usr/bin/env bash\n"
        'printf "%s %s\\n" "${1:-}" "${2:-}" >> "$REVIEW_CALLS"\n',
        encoding="utf-8",
    )
    fake_review.chmod(0o755)

    def git(*args):
        return subprocess.check_output(
            ["git", "-C", str(repo), *args],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()

    git("init", "-q")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.invalid")
    (repo / ".agents").mkdir()
    (repo / ".agents" / "head-checks.conf").write_text("exit 0\n", encoding="utf-8")
    (repo / "code.txt").write_text("base\n", encoding="utf-8")
    git("add", ".")
    git("commit", "-qm", "base")
    base = git("rev-parse", "HEAD")
    git("update-ref", "refs/remotes/origin/main", base)

    (repo / "code.txt").write_text("change\n", encoding="utf-8")
    git("add", ".")
    git("commit", "-qm", "change")
    head = git("rev-parse", "HEAD")

    calls = work / "calls.txt"
    view_count = work / "views.txt"
    comments_file = work / "comments.txt"
    env = dict(
        os.environ,
        PATH=str(binpath) + os.pathsep + os.environ["PATH"],
        HOME=str(home),
        GH_BASE=base,
        GH_HEAD=head,
        GH_VIEW_COUNT=str(view_count),
        COMMENTS=str(comments_file),
        HEAVY_GATE_READER=str(reader),
        HEAVY_GATE_POLL_SECONDS="0.02",
        HEAD_CHECKS_WAIT_SECONDS="0",
        HEAD_CHECKS_SLOTS="1",
        HEAD_CHECKS_LOG_DIR=str(logs),
        HEAD_CHECKS_REVIEW_LOCK_DIR=str(locks),
        HEAD_CHECKS_REVIEW_SCRIPT=str(fake_review),
        REVIEW_CALLS=str(calls),
    )
    res = subprocess.run(
        ["bash", str(runner), "--repo", str(repo), "--pr", "42"],
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=30,
        check=False,
    )
    if res.returncode != 0:
        return record(name, False, f"head-checks exited {res.returncode}: {res.stderr.strip()[:200]}")

    expected = f"42 {head}"
    if not wait_for(lambda: calls.exists() and expected in calls.read_text(encoding="utf-8")):
        return record(name, False, "detached pr-review.sh was not triggered on Checks: PASS")

    # Second run with existing cold Review: PASS must skip duplicate trigger.
    calls.unlink(missing_ok=True)
    view_count.unlink(missing_ok=True)
    env["GH_COMMENTS_JSON"] = json.dumps([
        {"body": f"Review: PASS head={head} model=grok-4.7", "createdAt": "2026-12-20T09:00:00Z"}
    ])
    res2 = subprocess.run(
        ["bash", str(runner), "--repo", str(repo), "--pr", "42"],
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=30,
        check=False,
    )
    if res2.returncode != 0:
        return record(name, False, f"second head-checks exited {res2.returncode}")
    time.sleep(0.25)
    if calls.exists() and calls.read_text(encoding="utf-8").strip():
        return record(name, False, "duplicate pr-review.sh launched despite existing cold Review PASS")

    record(name, True, "detached trigger fired once and skipped already-reviewed head")


# ---------------------------------------------------------------------------
# Invariant 3: cross-family Strong review avoids duplicate same-family runs
# ---------------------------------------------------------------------------
def check_cross_family_strong_review():
    name = "cross-family-strong-review"
    ug_path = scripts / "usage-gate.py"
    rs_path = scripts / "receipt-state.py"
    fw_path = scripts / "fleet-watch.py"
    pr_review = scripts / "pr-review.sh"
    for p in (ug_path, rs_path, fw_path):
        if not p.is_file():
            return record(name, False, f"missing {p.name}")

    try:
        ug = load_mod("reg_usage_gate", ug_path)
        rs = load_mod("reg_receipt_state", rs_path)
        fw = load_mod("reg_fleet_watch", fw_path)
    except Exception as exc:
        return record(name, False, f"module load error: {exc}")

    # No family may map to itself in VERIFIERS.
    for builder_fam, verifier_fams in ug.VERIFIERS.items():
        if builder_fam in verifier_fams:
            return record(name, False, f"VERIFIERS maps {builder_fam} to itself")

    # Select a Strong review model dynamically so no Claude model literal is hardcoded here.
    strong_map = getattr(fw, "STRONG_REVIEW_MODELS", {})
    if not strong_map:
        return record(name, False, "STRONG_REVIEW_MODELS missing or empty")

    # Prefer a non-claude Strong model when present; otherwise use the first entry.
    review_model, review_family = next(
        ((m, f) for m, f in strong_map.items() if f != "claude"),
        next(iter(strong_map.items())),
    )
    other_family = next((f for f in ug.VERIFIERS if f != review_family), None)
    if not other_family:
        return record(name, False, "could not find another family in VERIFIERS")

    builder_by_family = {
        "claude": ("claude", "claude-3-5-haiku"),
        "gemini": ("antigravity", "gemini-helium-high"),
        "grok": ("grok", "grok-4.7"),
    }
    diff_agent, diff_model = builder_by_family[other_family]
    same_agent, same_model = builder_by_family[review_family]

    diff_body = f"Closes #1\nBuilder: agent={diff_agent} model={diff_model}\n"
    same_body = f"Closes #1\nBuilder: agent={same_agent} model={same_model}\n"

    if not fw.strong_cross_family_review(review_model, diff_body):
        return record(name, False, f"rejected cross-family Strong review ({review_model} vs {diff_agent}/{diff_model})")
    if fw.strong_cross_family_review(review_model, same_body):
        return record(name, False, f"accepted same-family Strong review ({review_model} vs {same_agent}/{same_model})")
    if fw.strong_cross_family_review("grok-4.7", diff_body):
        return record(name, False, "accepted non-Strong model as Strong review")
    if fw.strong_cross_family_review(review_model, "Closes #1\n"):
        return record(name, False, "accepted Strong review without Builder line")

    head = "a" * 40
    if not rs.cold_review_passed(
        [{"body": f"Review: PASS head={head} model={review_model}", "createdAt": "2026-12-20T09:00:00Z"}],
        head,
    ):
        return record(name, False, "cold_review_passed rejected valid Review PASS")
    if rs.cold_review_passed(
        [{"body": f"Review: PASS head={head} model=none", "createdAt": "2026-12-20T09:00:00Z"}],
        head,
    ):
        return record(name, False, "cold_review_passed accepted model=none")

    if not pr_review.is_file():
        return record(name, False, "missing script/pr-review.sh")
    text = pr_review.read_text(encoding="utf-8", errors="replace")
    if "head already reviewed" not in text:
        return record(name, False, "pr-review.sh missing head already reviewed dedup guard")

    record(name, True, "cross-family Strong check and cold dedup guard intact")


# ---------------------------------------------------------------------------
# Invariant 4: fleet-watch wakes existing builder on FAIL and auto-unparks overlaps
# ---------------------------------------------------------------------------
def check_fleet_watch_wake_and_unpark():
    name = "fleet-watch-wake-and-unpark"
    fw = sys.modules.get("reg_fleet_watch")
    if fw is None:
        fw_path = scripts / "fleet-watch.py"
        if not fw_path.is_file():
            return record(name, False, "missing script/fleet-watch.py")
        try:
            fw = load_mod("reg_fleet_watch", fw_path)
        except Exception as exc:
            return record(name, False, f"fleet-watch load error: {exc}")

    head = "b" * 40
    failing_pr = {
        "number": 77,
        "state": "OPEN",
        "isDraft": False,
        "headRefOid": head,
        "headRefName": "mingster/issue-77",
        "mergeable": "MERGEABLE",
        "mergeStateStatus": "CLEAN",
        "comments": [
            {"body": f"Checks: FAIL head={head}", "createdAt": "2026-12-20T09:00:00Z"},
        ],
        "statusCheckRollup": [],
    }
    if fw.classify_open_pr(failing_pr) != "needs_fix":
        return record(name, False, "classify_open_pr did not classify Checks: FAIL as needs_fix")

    review_fail_pr = dict(
        failing_pr,
        comments=[
            {"body": f"Checks: PASS head={head}", "createdAt": "2026-12-20T09:00:00Z"},
            {"body": f"Review: FAIL head={head} model=grok-4.7", "createdAt": "2026-12-20T09:02:00Z"},
        ],
    )
    if fw.classify_open_pr(review_fail_pr) != "needs_fix":
        return record(name, False, "classify_open_pr did not classify Review: FAIL as needs_fix")

    active_builder = {
        "dispatchId": "ctx_builder",
        "role": "fullstack-dev",
        "state": "running",
        "branch": "mingster/issue-77",
        "prNumber": 77,
    }
    verifier_only = {
        "dispatchId": "ctx_qa",
        "role": "qa-sdet",
        "state": "running",
        "branch": "mingster/issue-77",
        "prNumber": 77,
    }
    if not fw.pr_has_live_fix_worker([active_builder], failing_pr):
        return record(name, False, "pr_has_live_fix_worker missed live builder worker")
    if fw.pr_has_live_fix_worker([verifier_only], failing_pr):
        return record(name, False, "pr_has_live_fix_worker wrongly counted verifier as fix worker")

    # Overlap hold must hold when unchanged and auto-clear when PR heads change or max passes reached.
    issue_row = {"number": 88, "title": "sample", "body": "Allowed files: a.py\n"}
    prs_v1 = [{"number": 77, "headRefOid": "1" * 40}]
    prs_v2 = [{"number": 77, "headRefOid": "2" * 40}]
    fp1 = fw.overlap_fingerprint(issue_row, prs_v1)
    state = {"issue_scan_overlap": {"owner/app": {"88": {"fp": fp1, "passes": 1}}}}
    if not fw.overlap_hold(state, "owner/app", issue_row, prs_v1):
        return record(name, False, "overlap_hold did not hold identical fingerprint")
    if fw.overlap_hold(state, "owner/app", issue_row, prs_v2):
        return record(name, False, "overlap_hold did not auto-clear when PR head changed")

    state2 = {"issue_scan_overlap": {"owner/app": {"88": {"fp": fp1, "passes": fw.OVERLAP_HOLD_PASSES}}}}
    if fw.overlap_hold(state2, "owner/app", issue_row, prs_v1):
        return record(name, False, "overlap_hold did not auto-expire after OVERLAP_HOLD_PASSES")

    # Verify #2742 builder wake and transient overlap auto-unpark helpers directly.
    if not hasattr(fw, "builder_dispatch_for_pr"):
        return record(name, False, "missing fleet-watch.py builder_dispatch_for_pr")
    if not hasattr(fw, "transient_overlap_refusal"):
        return record(name, False, "missing fleet-watch.py transient_overlap_refusal")

    found = fw.builder_dispatch_for_pr([verifier_only, active_builder], failing_pr)
    if not found:
        return record(name, False, "builder_dispatch_for_pr did not locate existing builder")
    if not fw.transient_overlap_refusal("refused: overlaps other work in flight"):
        return record(name, False, "transient_overlap_refusal missed overlap refusal")
    if not fw.transient_overlap_refusal("refused: already has live worker"):
        return record(name, False, "transient_overlap_refusal missed live worker contention")
    if fw.transient_overlap_refusal("brief-lint: missing Acceptance"):
        return record(name, False, "transient_overlap_refusal wrongly matched brief-lint refusal")

    record(name, True, "needs_fix routing, live fix dedup, overlap auto-clear, #2742 wake/unpark ok")


# ---------------------------------------------------------------------------
# Invariant 5: check-backlog-floor flags supply < 12 and passes >= 12
# ---------------------------------------------------------------------------
def check_backlog_supply_floor():
    name = "backlog-supply-floor"
    floor_script = scripts / "check-backlog-floor.sh"
    if not floor_script.is_file():
        return record(name, False, "missing script/check-backlog-floor.sh")

    work = tmp / "backlog"
    repo = work / "app"
    binpath = work / "bin"
    (repo / "docs" / "intent" / "sample").mkdir(parents=True, exist_ok=True)
    binpath.mkdir(parents=True, exist_ok=True)

    subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(repo), "config", "user.name", "Fixture"], check=True)
    subprocess.run(["git", "-C", str(repo), "config", "user.email", "fixture@example.invalid"], check=True)
    (repo / "docs" / "intent" / "sample" / "tickets.md").write_text("# tickets\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
    subprocess.run(["git", "-C", str(repo), "commit", "-qm", "seed tickets"], check=True)
    subprocess.run(["git", "-C", str(repo), "update-ref", "refs/remotes/origin/main", "HEAD"], check=True)

    gh = binpath / "gh"
    gh.write_text(
        "#!/usr/bin/env python3\n"
        "import json, os, sys\n"
        'if sys.argv[1:3] == ["issue", "list"]:\n'
        '    n = int(os.environ["FAKE_ISSUE_COUNT"])\n'
        '    rows = [{"number": i, "title": f"Item {i}", "labels": [{"name": "ready-for-agent"}], "assignees": []} for i in range(1, n + 1)]\n'
        "    print(json.dumps(rows))\n"
        'elif sys.argv[1:3] == ["pr", "list"]:\n'
        '    print("[]")\n'
        "else:\n"
        "    sys.exit(1)\n",
        encoding="utf-8",
    )
    gh.chmod(0o755)

    cfg = work / "config.json"
    cfg.write_text(
        json.dumps({"work_order": {"min_active": 12}, "repo_roots": {"owner/app": str(repo)}}),
        encoding="utf-8",
    )

    def run_floor(count):
        env = dict(os.environ, PATH=str(binpath) + os.pathsep + os.environ["PATH"], FAKE_ISSUE_COUNT=str(count))
        return subprocess.run(
            ["bash", str(floor_script), "--config", str(cfg)],
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=20,
            check=False,
        )

    under = run_floor(3)
    if under.returncode != 1 or "UNDER FLOOR" not in under.stdout:
        return record(name, False, f"supply=3 expected exit 1 UNDER FLOOR, got rc={under.returncode}")

    ok = run_floor(12)
    if ok.returncode != 0 or "STATUS: OK" not in ok.stdout:
        return record(name, False, f"supply=12 expected exit 0 STATUS: OK, got rc={ok.returncode}")

    record(name, True, "flagged supply=3 (< 12) and passed supply=12")


check_pr_body_gate()
check_checks_pass_triggers_review()
check_cross_family_strong_review()
check_fleet_watch_wake_and_unpark()
check_backlog_supply_floor()

failed = 0
for inv_name, ok, detail in results:
    if ok:
        print(f"PASS: {inv_name} ({detail})")
    else:
        failed += 1
        print(f"FAIL: {inv_name} ({detail})", file=sys.stderr)

if failed:
    print(f"pipeline-regression: FAIL ({len(results) - failed}/{len(results)} invariants)", file=sys.stderr)
    sys.exit(1)
print(f"pipeline-regression: PASS ({len(results)}/{len(results)} invariants)")
PY
then
  fail=1
fi

exit "$fail"
