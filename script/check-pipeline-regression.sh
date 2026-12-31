#!/usr/bin/env bash
# Fast, deterministic synthetic end-to-end regression suite for the agent pipeline (#2751).
# Verifies eight core invariants together against a repo checkout (offline, temp fixtures only):
#   1. pr-body-gate: rejects malformed PR bodies before PR open and accepts valid ones.
#   2. checks-pass-triggers-review: Checks: PASS launches detached pr-review.sh once per head.
#   3. cross-family-strong-review: enforces cross-family Strong review and blocks duplicate runs.
#   4. fleet-watch-wake-and-unpark: routes FAIL to needs_fix, dedupes live fix workers, clears overlap holds.
#   5. backlog-supply-floor: flags unassigned ready-for-agent supply < ready_floor (12) and passes >= 12.
#   6. issue-scan-no-budget-death-spiral: a late pass starts workers instead of spending its time on placement.
#   7. backlog-sweep-pending-self-heal: a stale refill pending flag with no live worker clears itself.
#   8. auto-scale-and-starvation-alarm: "auto" follows host load, and the second starved pass sends URGENT.
#   9. pr-close-priority-and-caps: babysit+issue_scan beat worktree_sweep, SHIP/BABYSIT caps>=8, 10m pending self-heal.
#  10. agy-wave-fit-and-babysit-traps: 150-180s window, conflict-skipping packing, fix-round overlap, 3 babysit traps.
#  11. daily-brief-pr-close-metrics: daily brief reports open PRs > 60m and median/P90 PR time-to-close.
#  12. supply-fairness-and-unlabeled-guard: disjoint startable ready_supply, changelog.d/ shared path, refill fairness,
#      non-refill audit PM alarm, unlabeled_issues alert, and heavy-job-alone placement.
# Usage: check-pipeline-regression.sh [-h | --help] [--root DIR]
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
default_root=$(cd "$script_dir/.." && pwd)
target_root="$default_root"

# Recover ASDF_DATA_DIR when invoked under an empty temp HOME on a host using asdf shims,
# and pin tool versions from .tool-versions so python3 does not exit 126.
if [ -z "${ASDF_DATA_DIR:-}" ]; then
  _py_shim=$(command -v python3 2>/dev/null || true)
  case "$_py_shim" in
    */.asdf/shims/python3)
      _asdf_dir="${_py_shim%/shims/python3}"
      [ -d "$_asdf_dir" ] && export ASDF_DATA_DIR="$_asdf_dir"
      ;;
  esac
  unset _py_shim _asdf_dir
fi
_pin_root="$default_root"
if [ ! -r "$_pin_root/script/tests/lib/asdf-pin.sh" ] && [ -L "${BASH_SOURCE[0]}" ]; then
  _link_target=$(readlink "${BASH_SOURCE[0]}" 2>/dev/null || true)
  if [ -n "$_link_target" ]; then
    case "$_link_target" in
      /*) _pin_root=$(cd "$(dirname "$_link_target")/.." 2>/dev/null && pwd -P || echo "$_pin_root") ;;
      *) _pin_root=$(cd "$script_dir/$(dirname "$_link_target")/.." 2>/dev/null && pwd -P || echo "$_pin_root") ;;
    esac
  fi
  unset _link_target
fi
if [ -r "$_pin_root/script/tests/lib/asdf-pin.sh" ]; then
  # shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
  . "$_pin_root/script/tests/lib/asdf-pin.sh"
fi
unset _pin_root

usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//' >&2; exit "${1:-2}"; }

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
import contextlib
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch

root = pathlib.Path(sys.argv[1])
tmp = pathlib.Path(sys.argv[2])
scripts = root / "script"

# Self-contained fixture HOME so worker-preamble.py resolves required kickoff and role files
# without reading the real $HOME (empty on GitHub Actions runners and under temp HOME).
fixture_home = tmp / "fixture-home"
for _rel in (
    ".agents/skills/poteto-mode/worker.md",
    ".agents/skills/poteto-mode/SKILL.md",
    ".agents/skills/orca-adapter/ORCA-ADAPTER.md",
    ".claude/agents/fullstack-dev.md",
    ".claude/agents/architect-pm.md",
    ".claude/agents/qa-sdet.md",
    ".claude/agents/secops-finops.md",
):
    _p = fixture_home / _rel
    _p.parent.mkdir(parents=True, exist_ok=True)
    _p.write_text("# synthetic regression fixture\n", encoding="utf-8")
os.environ["HOME"] = str(fixture_home)
# Keep in-process helpers strictly offline and isolated from caller fake gh on PATH;
# subprocess invariants (2, 5, 11) prepend their own binpath ahead of PATH.
offline_bin = tmp / "offline-bin"
offline_bin.mkdir(parents=True, exist_ok=True)
offline_gh = offline_bin / "gh"
offline_gh.write_text("#!/usr/bin/env bash\nexit 1\n", encoding="utf-8")
offline_gh.chmod(0o755)
os.environ["PATH"] = str(offline_bin) + os.pathsep + os.environ.get("PATH", "")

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
# Invariant 5: check-backlog-floor flags supply < ready_floor (12) and passes >= 12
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
        '    shared = os.environ.get("FAKE_SHARED_FILE", "")\n'
        '    rows = [{"number": i, "title": f"Item {i}", "body": f"## Allowed files\\n- {shared or f\'src/f{i}.py\'}\\n- changelog.d/\\n", "labels": [{"name": "ready-for-agent"}], "assignees": []} for i in range(1, n + 1)]\n'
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
        json.dumps({"work_order": {}, "repo_roots": {"owner/app": str(repo)}}),
        encoding="utf-8",
    )

    def run_floor(count, shared=""):
        env = dict(os.environ, PATH=str(binpath) + os.pathsep + os.environ["PATH"],
                   FAKE_ISSUE_COUNT=str(count), FAKE_SHARED_FILE=shared)
        return subprocess.run(
            ["bash", str(floor_script), "--config", str(cfg)],
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=20,
            check=False,
        )

    under = run_floor(11)
    if under.returncode != 1 or "UNDER FLOOR" not in under.stdout:
        return record(name, False, f"supply=11 expected exit 1 UNDER FLOOR, got rc={under.returncode}")

    ok = run_floor(12)
    if ok.returncode != 0 or "STATUS: OK" not in ok.stdout:
        return record(name, False, f"supply=12 expected exit 0 STATUS: OK, got rc={ok.returncode}")

    collapsed = run_floor(12, shared="src/shared.py")
    if collapsed.returncode != 1 or "supply 1 < floor 12" not in collapsed.stdout:
        return record(name, False, f"12 overlapping issues should collapse to 1 UNDER FLOOR, got rc={collapsed.returncode}: {collapsed.stdout.strip()[:160]}")

    record(name, True, "flagged supply=11 (< 12), passed disjoint supply=12 (with changelog.d/), collapsed 12 overlapping to 1")


# ---------------------------------------------------------------------------
# Shared fixture for invariants 6 to 8: one fleet-watch issue scan pass, every outside call replaced
# ---------------------------------------------------------------------------
SCAN_REPO = "owner/app"
SCAN_T0 = 1_800_000_000.0


class FakeClock:
    """time.time() for fleet-watch; a step moves it forward."""

    def __init__(self, elapsed):
        self.now = SCAN_T0 + elapsed

    def __call__(self):
        return self.now


def fleet_watch_module():
    return sys.modules.get("reg_fleet_watch") or load_mod("reg_fleet_watch", scripts / "fleet-watch.py")


def ready_issue(number):
    return {
        "number": number,
        "title": f"feat: item {number}",
        "body": f"## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/f{number}.py\n",
        "comments": [],
        "labels": [{"name": "ready-for-agent"}, {"name": "P1"}],
        "createdAt": "2026-01-01T00:00:00Z",
        "updatedAt": "2026-01-01T00:00:00Z",
    }


def scan_pass(fw, state, now, issues=(), work_order=None, host_caps=None, elapsed=0.0, workers=(), start_rc=0,
              step=0.0):
    """Run one pass. ``step`` is the seconds each remote admission, repo lookup and start takes."""
    clock = FakeClock(now - SCAN_T0 + elapsed)
    calls = {"admits": [], "starts": []}

    def admit(host, _config, _workers):
        if host == "local" and host_caps:
            return {"admitted": False, "occupied": 1, "cap": 1, "reason": "host_cap"}
        if host != "local":
            clock.now += step
            calls["admits"].append(host)
        return {"admitted": True, "occupied": 0, "cap": 10}

    def lookup(_host, _repo):
        clock.now += step
        return "repo-id"

    def start(command):
        clock.now += step
        calls["starts"].append(command)
        return start_rc

    config = {
        "issue_scan": {"enabled": True, "repos": [SCAN_REPO], "run": "run_x", "from_terminal": "term", "host": "local",
                       "agent": "cursor", "model": "m", "repo_roots": {SCAN_REPO: str(tmp)}},
        "host_caps": host_caps or {"local": 4},
        "work_order": work_order or {"min_active": 1, "target_workers": 4, "max_workers": 4},
    }
    with patch.object(fw.time, "time", clock), \
            patch.object(fw, "run_gh", return_value=0), \
            patch.object(fw, "lint_issue_body", return_value=("clean", [])), \
            patch.object(fw, "brief_lint_missing", return_value=[]), \
            patch.object(fw, "local_repo_selector", return_value="id:local"), \
            patch.object(fw, "_host_maps_repo", return_value=True), \
            patch.dict(os.environ, {"FLEET_WATCH_TEST_LOAD_PER_CORE": "0.1", "FLEET_WATCH_TEST_FREE_GB": "64"}):
        fw.begin_pass_counts()
        fw.begin_pass_clock(now=now)
        try:
            notices, bits = fw.issue_scan_pass(
                config, state, now, list(workers), list_issues=lambda _r: list(issues), pr_fetch=lambda _r: [],
                list_claimed=lambda _r: [], list_backlog=lambda _r: 0, gate_check=lambda _c: True, admit_fn=admit,
                repo_id_lookup=lookup, start_worker=start, act=lambda _c: 0,
                pick_fn=lambda _role, **_kw: {"selected": {"provider": "claude", "model": "m"}},
            )
        finally:
            fw.end_pass_clock()
    return notices, bits, calls


# ---------------------------------------------------------------------------
# Invariant 6: a late pass with a large backlog still starts workers (#3272)
# ---------------------------------------------------------------------------
def check_issue_scan_no_budget_death_spiral():
    name = "issue-scan-no-budget-death-spiral"
    fw = fleet_watch_module()
    order = {"min_active": 12, "target_workers": 18, "max_workers": 18}
    caps = {"local": 1, "host-a": 10, "host-b": 10}
    issues = [ready_issue(n) for n in range(1, 17)]

    _n, bits, calls = scan_pass(fw, {"issue_scan_backlog_sweep_at": SCAN_T0}, SCAN_T0, issues, order, caps,
                                elapsed=130.0, step=4.0)
    if not calls["starts"]:
        return record(name, False, f"started=0 with 16 ready issues and free remote hosts: {bits}")
    if len(calls["admits"]) != len(set(calls["admits"])):
        return record(name, False, f"remote admission repeated in one pass: {len(calls['admits'])} calls")
    started = len(calls["starts"])

    _n, bits, calls = scan_pass(fw, {"issue_scan_backlog_sweep_at": SCAN_T0}, SCAN_T0, issues, order, caps,
                                elapsed=211.0, step=4.0)
    if calls["admits"]:
        return record(name, False, f"spent {len(calls['admits'])} remote admissions on starts that cannot fit the pass")

    record(name, True, f"started {started} of 16 at 130s with one admission per host, none tried at 211s")


# ---------------------------------------------------------------------------
# Invariant 7: a refill pending flag with no live worker clears itself (#3273)
# ---------------------------------------------------------------------------
def check_backlog_sweep_pending_self_heal():
    name = "backlog-sweep-pending-self-heal"
    fw = fleet_watch_module()
    live_pm = {"dispatchId": "d1", "dispatchStatus": "running", "terminalState": "active",
               "_task_title": "#0|architect-pm",
               "projection": {"liveness": {"verdict": "live"}, "host": {"id": "local"}}}
    cleared = "backlog_sweep_pending_cleared"
    for label, age, workers, want in (
        ("stale flag, no live worker", 601, (), True),
        ("flag younger than 10 minutes", 300, (), False),
        ("stale flag, live refill worker", 601, (live_pm,), False),
    ):
        state = {"issue_scan_backlog_sweep_pending": True, "issue_scan_backlog_sweep_pending_at": SCAN_T0 - age}
        _n, bits, calls = scan_pass(fw, state, SCAN_T0, workers=workers)
        if (cleared in bits) != want:
            return record(name, False, f"{label}: cleared={cleared in bits}, expected {want}: {bits}")
        if want and not any("backlog-architect-pm" in str(c) for c in calls["starts"]):
            return record(name, False, f"{label}: no refill started after the flag cleared: {bits}")

    record(name, True, "stale flag cleared and refill started, young flag and live worker kept")


# ---------------------------------------------------------------------------
# Invariant 8: "auto" follows host load, and the second starved pass sends URGENT (#3273)
# ---------------------------------------------------------------------------
def check_auto_scale_and_starvation_alarm():
    name = "auto-scale-and-starvation-alarm"
    fw = fleet_watch_module()
    config = {"work_order": {"min_active": 1, "target_workers": "auto", "max_workers": "auto"}}

    def limits(load):
        loads = {"host-a": {"load_1m": load, "cores": 20, "free_gb": 64}}
        return fw.work_order_limits(config, host_loads=loads, workers=[])[1:]

    idle, busy = limits(1.0), limits(11.0)
    if not (idle[0] > busy[0] and idle[1] > busy[1]):
        return record(name, False, f"auto target and max do not follow host load: idle={idle} busy={busy}")

    def urgent(notices):
        return [n for n in notices if isinstance(n, fw.Urgent) and "fleet starved" in n]

    for label, issues, order, cause in (
        ("ready work, no start", [ready_issue(1)], {"min_active": 3, "target_workers": 8, "ready_floor": 0},
         "0 of 3 active"),
        ("low supply, no architect-pm", [], {"min_active": 1, "target_workers": 8}, "backlog_sweep_skip_recent"),
    ):
        state = {"issue_scan_backlog_sweep_at": SCAN_T0}
        first, _b, _c = scan_pass(fw, state, SCAN_T0, issues, order, start_rc=1)
        if urgent(first):
            return record(name, False, f"{label}: URGENT after a single starved pass")
        second, bits, _c = scan_pass(fw, state, SCAN_T0 + 300, issues, order, start_rc=1)
        if len(urgent(second)) != 1 or cause not in urgent(second)[0]:
            return record(name, False, f"{label}: second starved pass sent no URGENT naming {cause}: {second} {bits}")

    record(name, True, f"auto target {idle[0]} idle and {busy[0]} busy, URGENT on starved pass 2 and not on pass 1")


# ---------------------------------------------------------------------------
# Invariant 9: PR close priority, raised caps (>=8), and 10m pending self-heal (#3279)
# ---------------------------------------------------------------------------
def check_pr_close_priority_and_caps():
    name = "pr-close-priority-and-caps"
    fw = fleet_watch_module()
    if getattr(fw, "SHIP_PER_PASS", 0) < 8:
        return record(name, False, f"SHIP_PER_PASS={getattr(fw, 'SHIP_PER_PASS', None)} < 8")
    if getattr(fw, "BABYSIT_PASS_CAP", 0) < 8:
        return record(name, False, f"BABYSIT_PASS_CAP={getattr(fw, 'BABYSIT_PASS_CAP', None)} < 8")

    # Verify phase priority in main(): babysit and issue_scan run BEFORE finished_worktree_sweep.
    work = tmp / "prio"
    work.mkdir(parents=True, exist_ok=True)
    cfg_path = work / "cfg.json"
    state_path = work / "state.json"
    cfg_path.write_text(json.dumps({
        "runs": [{"id": "run_1", "terminal": "term_1", "waiter_pattern": "w1"}],
        "pr_watch": {"repos": [SCAN_REPO]},
        "issue_scan": {"enabled": True, "repos": [SCAN_REPO], "repo_roots": {SCAN_REPO: str(work)}},
        "host_caps": {"local": 4},
    }), encoding="utf-8")
    order = []

    def fake_rpc(*args):
        if args[:2] == ("orchestration", "inbox"):
            return {"messages": []}
        if args[:2] == ("orchestration", "worker-list"):
            return {"workers": [], "page": {"hasMore": False}}
        if args[:2] == ("terminal", "list"):
            return {"terminals": []}
        return {}

    with contextlib.ExitStack() as stack:
        for cm in (
            patch.dict(os.environ, {
                "SHIP_FLEET_PULL_LOG": str(work / "pull.log"),
                "TEMPLATE_SYNC_STATE": str(work / "template-sync.json"),
            }),
            patch("sys.argv", ["fleet-watch", "--config", str(cfg_path), "--state", str(state_path)]),
            patch.object(fw, "bind_pass_config", return_value="ok"),
            patch.object(fw, "coordinator_stage", return_value=([], False)),
            patch.object(fw, "rpc", side_effect=fake_rpc),
            patch.object(fw, "github_rate_limit_remaining", return_value=4500),
            patch.object(fw, "fetch_prs", return_value=[]),
            patch.object(fw, "fetch_open_prs", return_value=[]),
            patch.object(fw, "fetch_open_issue_rows", return_value=[]),
            patch.object(fw, "fetch_tracking_prs", return_value=[]),
            patch.object(fw, "babysit_pass", side_effect=lambda *a, **k: (order.append("babysit"), ([], [], []))[1]),
            patch.object(fw, "issue_scan_pass", side_effect=lambda *a, **k: (order.append("issue_scan"), ([], []))[1]),
            patch.object(fw, "finished_worktree_sweep", side_effect=lambda *a, **k: (order.append("worktree_sweep"), [])[1]),
            patch.object(fw, "pr_notices", return_value=[]),
            patch.object(fw, "usage_notices", return_value=[]),
            patch.object(fw, "cancelled_checks_pass", return_value=([], [])),
            patch.object(fw, "workflow_notices", return_value=[]),
            patch.object(fw, "main_red_notices", return_value=[]),
            patch.object(fw, "stale_board_notices", return_value=[]),
            patch.object(fw, "template_pin_notices", return_value=[]),
            patch.object(fw, "template_sync_reconcile", return_value=[]),
            patch.object(fw, "stale_worktree_notices", return_value=[]),
            patch.object(fw, "orphan_reaper_notices", return_value=[]),
            patch.object(fw, "mailbox_alert_pass", return_value=[]),
            patch.object(fw, "tier0_audit_pass", return_value=([], [])),
            patch.object(fw, "parked_unread_pass", return_value=[]),
            patch.object(fw, "heavy_jobs_pass", return_value=None),
            patch.object(fw, "deliver_notices"),
        ):
            stack.enter_context(cm)
        rc = fw.main()
    if rc != 0 or not {"babysit", "issue_scan", "worktree_sweep"} <= set(order):
        return record(name, False, f"main() failed or missed phases: rc={rc} order={order}")
    if not (order.index("babysit") < order.index("worktree_sweep") and order.index("issue_scan") < order.index("worktree_sweep")):
        return record(name, False, f"worktree_sweep ran before babysit/issue_scan: {order}")

    # Verify 10m TTL self-heal on stale rework_pending and ship_pending marks.
    rw_head = "6" * 40
    sh_head = "7" * 40
    rw_pr = {
        "number": 61, "state": "OPEN", "isDraft": False, "headRefOid": rw_head, "headRefName": "dev/61",
        "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "labels": [],
        "files": [{"path": "src/a.py"}],
        "comments": [{"body": f"Checks: FAIL head={rw_head}\nsrc/a.py failed", "createdAt": "2026-12-30T10:00:00Z"}],
        "statusCheckRollup": [],
    }
    sh_pr = {
        "number": 62, "state": "OPEN", "isDraft": False, "headRefOid": sh_head, "headRefName": "dev/62",
        "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "labels": [],
        "files": [{"path": "docs/a.md", "additions": 2, "deletions": 0}],
        "comments": [
            {"body": f"Checks: PASS head={sh_head}", "createdAt": "2026-12-30T09:00:00Z"},
            {"body": f"Review: PASS head={sh_head} model=gemini-4-neon-high", "createdAt": "2026-12-30T09:05:00Z"},
        ],
        "statusCheckRollup": [{"name": "Checks", "status": "COMPLETED", "conclusion": "SUCCESS"}],
    }
    sh_gate = fw.ship_gate_fingerprint(sh_pr)
    stale_state = {
        "issue_scan_backlog_sweep_at": SCAN_T0,
        "issue_scan_rework_pending": {SCAN_REPO: {rw_head: True}},
        "issue_scan_rework_pending_at": {SCAN_REPO: {rw_head: SCAN_T0 - 601}},
        "issue_scan_ship": {SCAN_REPO: {sh_head: sh_gate}},
        "issue_scan_ship_pending": {SCAN_REPO: {sh_head: SCAN_T0 - 601}},
    }
    heal_starts = []
    cfg = {
        "issue_scan": {"enabled": True, "repos": [SCAN_REPO], "run": "run_x", "from_terminal": "term",
                       "host": "local", "agent": "cursor", "model": "m", "repo_roots": {SCAN_REPO: str(work)}},
        "host_caps": {"local": 4}, "work_order": None,
    }
    with patch.object(fw, "run_gh", return_value=0):
        _n, bits = fw.issue_scan_pass(
            cfg, stale_state, SCAN_T0, [], list_issues=lambda _r: [], pr_fetch=lambda _r: [rw_pr, sh_pr],
            list_claimed=lambda _r: [], list_backlog=lambda _r: 0,
            gate_check=lambda _c: True, admit_fn=lambda *_a: {"admitted": True, "occupied": 0, "cap": 4},
            start_worker=lambda cmd: (heal_starts.append(cmd), 0)[1], act=lambda _c: 0,
        )
    if "rework_pending_cleared=61" not in bits or "ship_pending_cleared=62" not in bits or len(heal_starts) != 2:
        return record(name, False, f"10m rework/ship pending self-heal failed: starts={len(heal_starts)} bits={bits}")

    record(name, True, f"babysit+issue_scan before worktree_sweep, SHIP={fw.SHIP_PER_PASS} BABYSIT={fw.BABYSIT_PASS_CAP}, 10m pending heal ok")


# ---------------------------------------------------------------------------
# Invariant 10: 150-180s floor window, conflict-skipping packing, fix-round overlap, 3 babysit traps (#3279)
# ---------------------------------------------------------------------------
def check_agy_wave_fit_and_babysit_traps():
    name = "agy-wave-fit-and-babysit-traps"
    fw = fleet_watch_module()

    # 1. Floor wave with unknown agent starts at 145s (145+105+25=275<=280), holds at 155s (285>280),
    #    and pr_close_start_fits reserves START_COST_AGY against PASS_KILL_LIMIT (holds 45s wave at 110s, allows at 100s).
    order = {"min_active": 12, "target_workers": 18, "max_workers": 18}
    caps = {"local": 1, "host-a": 18}
    issues = [ready_issue(n) for n in range(1, 20)]
    _n, bits_145, calls_145 = scan_pass(fw, {"issue_scan_backlog_sweep_at": SCAN_T0}, SCAN_T0, issues, order, caps,
                                        elapsed=145.0, step=1.0)
    if not calls_145["starts"]:
        return record(name, False, f"floor wave at 145s dropped all issues with started=0: {bits_145}")
    _n, bits_155, calls_155 = scan_pass(fw, {"issue_scan_backlog_sweep_at": SCAN_T0}, SCAN_T0, issues, order, caps,
                                        elapsed=155.0, step=1.0)
    if calls_155["starts"]:
        return record(name, False, f"floor wave with unknown agent wrongly started at 155s (risks 280s kill): {bits_155}")
    with patch.object(fw.time, "time", return_value=SCAN_T0 + 110.0):
        fw.begin_pass_clock(now=SCAN_T0)
        if fw.pr_close_start_fits(45.0, {"work_order": order}, [], waves_done=1):
            return record(name, False, "pr_close_start_fits failed to reserve START_COST_AGY at 110s under min_active")
    with patch.object(fw.time, "time", return_value=SCAN_T0 + 100.0):
        fw.begin_pass_clock(now=SCAN_T0)
        if not fw.pr_close_start_fits(45.0, {"work_order": order}, [], waves_done=1):
            return record(name, False, "pr_close_start_fits wrongly blocked 45s wave at 100s under min_active")

    # 2. Conflict-skipping wave packing: issue #2 conflicts with #1 on src/shared.py, #3..#7 are disjoint -> Wave 1 packs 6!
    packed_issues = [
        {**ready_issue(1), "body": "## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/shared.py\n"},
        {**ready_issue(2), "body": "## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/shared.py\n"},
        *[ready_issue(n) for n in range(3, 8)],
    ]
    wave_sizes = []
    orig_wave = fw.run_start_wave

    def spy_wave(fn, cmds):
        wave_sizes.append(len(cmds))
        return orig_wave(fn, cmds)

    with patch.object(fw, "run_start_wave", side_effect=spy_wave):
        _n, pbits, _pcalls = scan_pass(fw, {"issue_scan_backlog_sweep_at": SCAN_T0}, SCAN_T0, packed_issues, order, caps,
                                       elapsed=10.0, step=0.0)
    if not wave_sizes or wave_sizes[0] != 6:
        return record(name, False, f"conflict terminated wave early instead of skipping and packing 6: wave_sizes={wave_sizes} bits={pbits}")

    # 3. Stale Checks: FAIL superseded by newer GitHub Checks SUCCESS clears needs_fix (negative: older SUCCESS stays needs_fix).
    head = "c" * 40
    superseded_pr = {
        "number": 18467, "state": "OPEN", "isDraft": False, "headRefOid": head, "headRefName": "dev/18467",
        "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN",
        "body": "Closes #1\nBuilder: agent=grok model=grok-4.7\n## Self-check\nexit 0\n",
        "files": [{"path": "src/app.py", "additions": 200, "deletions": 10}], "labels": [],
        "comments": [
            {"body": f"Checks: FAIL head={head}\nsrc/app.py failed", "createdAt": "2026-12-30T10:00:00Z"},
            {"body": f"Review: PASS head={head} model=gemini-4-neon-high", "createdAt": "2026-12-30T10:16:00Z"},
        ],
        "statusCheckRollup": [
            {"name": "Checks", "status": "COMPLETED", "conclusion": "SUCCESS",
             "completedAt": "2026-12-30T10:15:00Z", "headSha": head},
        ],
    }
    if fw.checks_fail_at_head(superseded_pr) or fw.classify_open_pr(superseded_pr) == "needs_fix":
        return record(name, False, "stale Checks: FAIL was not cleared by newer Checks SUCCESS")

    still_red_pr = dict(superseded_pr, statusCheckRollup=[
        {"name": "Checks", "status": "COMPLETED", "conclusion": "SUCCESS",
         "completedAt": "2026-12-30T09:50:00Z", "headSha": head},
    ])
    if not fw.checks_fail_at_head(still_red_pr) or fw.classify_open_pr(still_red_pr) != "needs_fix":
        return record(name, False, "older SUCCESS wrongly cleared newer Checks: FAIL")

    # 4. Dual-verdict: secops-finops PASS never blocks launching qa-sdet.
    money_pr = dict(superseded_pr, number=18484, files=[{"path": "src/payments/charge.py", "additions": 200, "deletions": 5}],
                    comments=[
                        {"body": f"Review: PASS head={head} model=gemini-4-neon-high", "createdAt": "2026-12-30T10:05:00Z"},
                        {"body": f"Verdict: PASS head={head} verifier=ctx_s author=ctx_b agent=antigravity model=gemini-4-neon-high role=secops-finops",
                         "createdAt": "2026-12-30T10:10:00Z"},
                    ])
    dual_state = {
        "babysit": {SCAN_REPO: {"18484": {"head": head, "action": "verifier"}}},
        "own_dispatches": {"ctx_s": {"kind": "secops", "repo": SCAN_REPO, "pr": 18484, "head": head}},
    }
    qa_starts = []
    cfg = {
        "issue_scan": {"run": "run_x", "from_terminal": "term_x", "repo_roots": {SCAN_REPO: str(tmp)}},
        "babysit": {"repos": [SCAN_REPO], "startup": "/bin/true"},
    }
    with patch.object(fw, "pr_base_ref", return_value="main"), patch.object(fw, "run_gh", return_value=0), \
            patch.object(fw, "issue_label_names_or_none", return_value=[]), \
            patch.object(fw, "issue_labels_and_body_or_none", return_value=None), \
            patch.object(fw, "fetch_lint_issue", return_value=None):
        _n, _lines, _b = fw.babysit_pass(
            cfg, dual_state, [{"dispatchId": "ctx_s", "dispatchStatus": "completed", "workerState": "succeeded"}],
            pr_fetch=lambda _r: [money_pr],
            start_worker=lambda cmd: (qa_starts.append(cmd), fw.BabysitStartResult(0, "", "ctx_qa", "term_qa"))[1],
            pick=lambda _role, **_kw: {"selected": {"provider": "antigravity", "model": "gemini-4-neon-high", "eligible": True}},
            owner_check=lambda _pr, **_kw: None, release_worker=lambda *_a, **_k: None, notify_worker=lambda *_a: None,
            now=SCAN_T0, term_times={},
        )
    if len(qa_starts) != 1 or "#18484|qa-sdet" not in qa_starts[0]:
        return record(name, False, f"dual-verdict PR did not start qa-sdet after secops PASS: {qa_starts}")

    # 5. Parked verifier with settled dispatch auto-unparks after one cooldown pass (negative: running dispatch stays parked).
    park_key = fw.park_id("verifier", SCAN_REPO, 18441, head)
    park_state = {"parked": {park_key: {"reason": "operation_unknown ctx_dead1", "config_mtime": 1, "dispatch_id": "ctx_dead1"}}}
    cfg["config_mtime"] = 1
    p_pr = dict(superseded_pr, number=18441, comments=[{"body": f"Review: PASS head={head} model=gemini-4-neon-high", "createdAt": "2026-12-30T10:16:00Z"}])
    unpark_starts = []
    running_row = {"dispatchId": "ctx_dead1", "dispatchStatus": "running", "terminalState": "active", "projection": {"liveness": {"verdict": "live"}}}
    settled_row = {"dispatchId": "ctx_dead1", "dispatchStatus": "failed", "workerState": "failed", "terminalState": "released"}
    with patch.object(fw, "pr_base_ref", return_value="main"), patch.object(fw, "run_gh", return_value=0), \
            patch.object(fw, "issue_label_names_or_none", return_value=[]), \
            patch.object(fw, "issue_labels_and_body_or_none", return_value=None), \
            patch.object(fw, "fetch_lint_issue", return_value=None):
        def run_park(w):
            return fw.babysit_pass(
                cfg, park_state, w, pr_fetch=lambda _r: [p_pr],
                start_worker=lambda cmd: (unpark_starts.append(cmd), fw.BabysitStartResult(0, "", "ctx_new", "term_new"))[1],
                pick=lambda _role, **_kw: {"selected": {"provider": "antigravity", "model": "gemini-4-neon-high", "eligible": True}},
                owner_check=lambda _pr, **_kw: None, release_worker=lambda *_a, **_k: None, notify_worker=lambda *_a: None,
                now=SCAN_T0, term_times={},
            )
        run_park([running_row])
        run_park([running_row])
        if unpark_starts:
            return record(name, False, "running parked verifier dispatch was wrongly unparked")
        run_park([settled_row])
        if unpark_starts:
            return record(name, False, "parked verifier skipped cooldown pass")
        run_park([settled_row])
        if len(unpark_starts) != 1:
            return record(name, False, "settled parked verifier did not auto-unpark after cooldown")

    record(name, True, "145s floor wave ok, 155s held, 110s reserve ok, conflict-skipping packed 6, stale Checks FAIL cleared, dual-verdict qa-sdet ok, settled park unparked")


# ---------------------------------------------------------------------------
# Invariant 11: daily brief reports open PRs > 60m and median/P90 PR time-to-close (#3279)
# ---------------------------------------------------------------------------
def check_daily_brief_pr_close_metrics():
    name = "daily-brief-pr-close-metrics"
    brief_script = scripts / "self-regression-daily-brief.py"
    if not brief_script.is_file():
        return record(name, False, "missing script/self-regression-daily-brief.py")

    import datetime as dt
    work = tmp / "brief"
    binpath = work / "bin"
    binpath.mkdir(parents=True, exist_ok=True)
    now = dt.datetime.now(dt.timezone.utc)
    fmt = lambda delta_m: (now - dt.timedelta(minutes=delta_m)).strftime("%Y-%m-%dT%H:%M:%SZ")
    gh_data = {
        "mingster/dotfiles": {
            "issue open": [],
            "issue closed": [],
            "pr open": [
                {"number": 901, "title": "old open pr", "url": "https://example.test/pull/901",
                 "headRefName": "dev/901", "mergeable": "MERGEABLE", "createdAt": fmt(95), "isDraft": False},
                {"number": 902, "title": "fresh open pr", "url": "https://example.test/pull/902",
                 "headRefName": "dev/902", "mergeable": "MERGEABLE", "createdAt": fmt(20), "isDraft": False},
            ],
            "pr merged": [
                {"number": 801, "title": "pr 1", "url": "https://example.test/pull/801",
                 "createdAt": fmt(120), "mergedAt": fmt(90), "closingIssuesReferences": []},
                {"number": 802, "title": "pr 2", "url": "https://example.test/pull/802",
                 "createdAt": fmt(120), "mergedAt": fmt(60), "closingIssuesReferences": []},
                {"number": 803, "title": "pr 3", "url": "https://example.test/pull/803",
                 "createdAt": fmt(200), "mergedAt": fmt(80), "closingIssuesReferences": []},
            ],
        }
    }
    (work / "gh.json").write_text(json.dumps(gh_data), encoding="utf-8")
    (work / "fleet.json").write_text(json.dumps({"runs": [], "pr_watch": {"repos": ["mingster/dotfiles"]}}), encoding="utf-8")
    fake_gh = binpath / "gh"
    fake_gh.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "a = sys.argv[1:]\n"
        'repo = a[a.index("--repo") + 1]\n'
        'st = a[a.index("--state") + 1]\n'
        'data = json.load(open(os.environ["BRIEF_GH_DATA"]))\n'
        'print(json.dumps(data.get(repo, {}).get(a[0] + " " + st, [])))\n',
        encoding="utf-8",
    )
    fake_gh.chmod(0o755)
    env = dict(os.environ, HOME=str(work), PATH=str(binpath) + os.pathsep + os.environ["PATH"],
               BRIEF_GH_DATA=str(work / "gh.json"), FLEET_WATCH_CONFIG=str(work / "fleet.json"))
    clean_audit = "team-audit: clean\n## Auto-file summary (x, repo=o/r, dry_run=no)\nAUTO-FILE CLEAN: no actionable findings\n"
    res = subprocess.run([sys.executable, str(brief_script)], input=clean_audit, env=env,
                         text=True, capture_output=True, timeout=30, check=False)
    if res.returncode != 0:
        return record(name, False, f"brief exited {res.returncode}: {res.stderr.strip()[:160]}")
    brief_path = work / ".local/state/agent-team/self-regression-daily.md"
    if not brief_path.is_file():
        return record(name, False, "brief file was not written")
    text = brief_path.read_text(encoding="utf-8")
    if "Open PRs > 60m: 1." not in text or "#901" not in text or "#902" in text:
        return record(name, False, f"missing or wrong Open PRs > 60m output in brief")
    if "PR time-to-close (24h): median 60m, P90 120m (n=3)." not in text:
        return record(name, False, f"missing or wrong PR time-to-close median/P90 in brief")
    record(name, True, "reports Open PRs > 60m and median/P90 PR time-to-close")


# ---------------------------------------------------------------------------
# Invariant 12: disjoint startable ready_supply, changelog.d/ shared path, refill fairness,
# non-refill audit PM alarm, unlabeled_issues alert, and heavy-job-alone placement (#3280)
# ---------------------------------------------------------------------------
def check_supply_fairness_and_unlabeled_guard():
    name = "supply-fairness-and-unlabeled-guard"
    fw = fleet_watch_module()

    # 1. ready_supply subtracts open PR files and claimed status:進行中 issues.
    issues = [(SCAN_REPO, ready_issue(n)) for n in range(1, 17)]
    open_prs = {SCAN_REPO: [{"number": 401, "state": "OPEN", "body": "", "headRefName": "dev/401",
                             "files": [{"path": "src/f1.py"}, {"path": "src/f2.py"}, {"path": "src/f3.py"}]}]}
    claimed = {SCAN_REPO: [{"number": 501, "title": "claimed",
                            "body": "## Allowed files\n- src/f4.py\n- src/f5.py\n- src/f6.py\n",
                            "labels": [{"name": fw.ISSUE_CLAIM_LABEL}]}]}
    startable = fw.ready_supply(issues, lambda _r, _i: False, claimed_by_repo=claimed, prs_by_repo=open_prs)
    if startable != 10:
        return record(name, False, f"ready_supply expected 10 after open PR & claimed subtraction, got {startable}")

    # 2. changelog.d/ shared path never collapses 40 disjoint issues to 1 in ready_supply or wave packing.
    forty = [(SCAN_REPO, {**ready_issue(n), "body": f"## Acceptance\n- [ ] ok\n\n## Allowed files\n- src/f{n}.py\n- changelog.d/\n"})
             for n in range(1, 41)]
    if fw.ready_supply(forty, lambda _r, _i: False) != 40:
        return record(name, False, "changelog.d/ collapsed 40 disjoint issues in ready_supply")
    if fw.issue_starts_conflict(SCAN_REPO, forty[0][1], SCAN_REPO, forty[1][1]):
        return record(name, False, "changelog.d/ falsely conflicted in issue_starts_conflict")

    # 3. Refill repo fairness: lower supply first, and rotation when equal supply so repo[0] never starves repo[1].
    ordered_by_supply = fw.order_refill_repos(
        ["owner/dotfiles", "owner/app"], state={}, supply_by_repo={"owner/dotfiles": 9, "owner/app": 2},
    )
    if ordered_by_supply != ["owner/app", "owner/dotfiles"]:
        return record(name, False, f"refill repo order ignored lower supply: {ordered_by_supply}")
    ordered_rotated = fw.order_refill_repos(
        ["owner/dotfiles", "owner/app"],
        state={"issue_scan_backlog_sweep_repo_at": {"owner/dotfiles": SCAN_T0}},
        supply_by_repo={"owner/dotfiles": 0, "owner/app": 0},
    )
    if ordered_rotated != ["owner/app", "owner/dotfiles"]:
        return record(name, False, f"refill repo order starved secondary repo on tie: {ordered_rotated}")

    # 4. Unrelated non-refill audit PM does NOT suppress low-supply URGENT; live refill PM does.
    audit_pm = {"dispatchId": "d_audit", "dispatchStatus": "running", "terminalState": "active",
                "_task_title": "#3273|architect-pm", "name": "audit-pm",
                "projection": {"liveness": {"verdict": "live"}, "host": {"id": "local"}}}
    refill_pm = {"dispatchId": "d_refill", "dispatchStatus": "running", "terminalState": "active",
                 "_task_title": "#0|architect-pm", "name": "backlog-architect-pm",
                 "projection": {"liveness": {"verdict": "live"}, "host": {"id": "local"}}}
    st_audit = {"issue_scan_backlog_sweep_at": SCAN_T0}
    scan_pass(fw, st_audit, SCAN_T0, [], {"min_active": 1, "target_workers": 8}, workers=(audit_pm,))
    n2_audit, _b2, _c2 = scan_pass(fw, st_audit, SCAN_T0 + 300, [], {"min_active": 1, "target_workers": 8}, workers=(audit_pm,))
    if not any(isinstance(n, fw.Urgent) and "fleet starved" in n for n in n2_audit):
        return record(name, False, f"unrelated audit PM suppressed low-supply URGENT: {n2_audit}")
    st_refill = {"issue_scan_backlog_sweep_at": SCAN_T0}
    scan_pass(fw, st_refill, SCAN_T0, [], {"min_active": 1, "target_workers": 8}, workers=(refill_pm,))
    n2_refill, _b3, _c3 = scan_pass(fw, st_refill, SCAN_T0 + 300, [], {"min_active": 1, "target_workers": 8}, workers=(refill_pm,))
    if any(isinstance(n, fw.Urgent) and "fleet starved" in n for n in n2_refill):
        return record(name, False, f"live backlog-refill PM failed to suppress low-supply URGENT: {n2_refill}")

    # 5. unlabeled_issues alert flags open issues missing workflow state labels and skips labeled ones.
    open_mix = [
        {"number": 18079, "title": "no state", "labels": [{"name": "P0"}]},
        {"number": 201, "title": "tracking", "labels": [{"name": "tracking"}]},
        {"number": 202, "title": "blocked", "labels": [{"name": "blocked"}]},
        {"number": 203, "title": "triage", "labels": [{"name": "needs-triage"}]},
        {"number": 204, "title": "human", "labels": [{"name": "ready-for-human"}]},
        {"number": 205, "title": "ready", "labels": [{"name": "ready-for-agent"}]},
        {"number": 206, "title": "claimed", "labels": [{"name": fw.ISSUE_CLAIM_LABEL}]},
    ]
    flagged = fw.unlabeled_open_issues(open_mix)
    if [r["number"] for r in flagged] != [18079]:
        return record(name, False, f"unlabeled_open_issues mismatch: {[r['number'] for r in flagged]}")

    # 6. Heavy-job-alone placement: a Heavy: yes start skips a remote host busy with xcodebuild, while plain tests never block.
    heavy_state = {
        "issue_scan_backlog_sweep_at": SCAN_T0,
        "heavy_jobs": {"at": SCAN_T0 - 30, "hosts": {
            "host-a": {"env": "host-a", "jobs": [{"worker": "ctx_h", "kind": "xcodebuild", "minutes": 3}], "orphans": []},
        }},
    }
    heavy_issue = {**ready_issue(1), "body": "Heavy: yes\n\n" + ready_issue(1)["body"]}
    _nh, bh, ch = scan_pass(fw, heavy_state, SCAN_T0, [heavy_issue],
                            {"min_active": 1, "target_workers": 4, "max_workers": 4},
                            {"local": 1, "host-a": 4, "host-b": 4})
    if not ch["starts"] or "--on" not in ch["starts"][0] or ch["starts"][0][ch["starts"][0].index("--on") + 1] != "host-b":
        return record(name, False, f"heavy-job-alone failed to skip busy host-a for Heavy: yes issue: starts={ch['starts']} bits={bh}")
    tests_state = {
        "issue_scan_backlog_sweep_at": SCAN_T0,
        "heavy_jobs": {"at": SCAN_T0 - 30, "hosts": {
            "host-a": {"env": "host-a", "jobs": [{"worker": "ctx_t", "kind": "tests", "minutes": 1}], "orphans": []},
        }},
    }
    _nt, bt, ct = scan_pass(fw, tests_state, SCAN_T0, [ready_issue(2)],
                            {"min_active": 1, "target_workers": 4, "max_workers": 4},
                            {"local": 1, "host-a": 4, "host-b": 4})
    if not ct["starts"] or "--on" not in ct["starts"][0] or ct["starts"][0][ct["starts"][0].index("--on") + 1] != "host-a":
        return record(name, False, f"plain tests wrongly blocked light start on host-a: starts={ct['starts']} bits={bt}")

    record(name, True, "disjoint supply=10, changelog.d/=40, fair refill order, non-refill PM alarm, unlabeled guard, heavy-job-alone ok")


check_pr_body_gate()
check_checks_pass_triggers_review()
check_cross_family_strong_review()
check_fleet_watch_wake_and_unpark()
check_backlog_supply_floor()
for new_name, check in (
    ("issue-scan-no-budget-death-spiral", check_issue_scan_no_budget_death_spiral),
    ("backlog-sweep-pending-self-heal", check_backlog_sweep_pending_self_heal),
    ("auto-scale-and-starvation-alarm", check_auto_scale_and_starvation_alarm),
    ("pr-close-priority-and-caps", check_pr_close_priority_and_caps),
    ("agy-wave-fit-and-babysit-traps", check_agy_wave_fit_and_babysit_traps),
    ("daily-brief-pr-close-metrics", check_daily_brief_pr_close_metrics),
    ("supply-fairness-and-unlabeled-guard", check_supply_fairness_and_unlabeled_guard),
):
    try:
        check()
    except Exception as exc:
        record(new_name, False, f"{type(exc).__name__}: {exc}")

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
