#!/usr/bin/env bash
# Issue 2743: head-checks.sh triggers pr-review.sh immediately in a detached logged run when
# Checks: PASS posts on an open PR, skips on FAIL / non-open / already-reviewed / locked runs,
# never blocks waiting for review, and never flips a green Checks: PASS exit code to non-zero.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$here/tests/lib/asdf-pin.sh"
runner="$here/head-checks.sh"

python3 - "$runner" <<'PY'
import json, os, pathlib, signal, subprocess, sys, tempfile, time

runner = sys.argv[1]
passed = failed = 0

def record(ok, name, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print(f"ok   {name}")
    else:
        failed += 1
        print(f"FAIL {name}{': ' + detail if detail else ''}")

def wait_for(predicate, timeout=10.0, interval=0.05):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(interval)
    return predicate()

with tempfile.TemporaryDirectory() as temp:
    root = pathlib.Path(temp)
    repo = root / "fixture"
    repo.mkdir()
    binpath = root / "bin"
    binpath.mkdir()
    home = root / "home"
    home.mkdir()
    log_dir = root / "logs"
    log_dir.mkdir()
    lock_dir = root / "locks"
    lock_dir.mkdir()

    reader = binpath / "reader"
    reader.write_text(
        '#!/usr/bin/env bash\n'
        'case "$1" in hardware) echo "12 8 1000000000";; model) echo fixture;; *) echo "0 90";; esac\n'
    )
    reader.chmod(0o755)

    gh = binpath / "gh"
    gh.write_text(
        '#!/usr/bin/env python3\n'
        'import json, os, pathlib, sys\n'
        'if sys.argv[1:3] == ["pr", "view"]:\n'
        '    n_file = pathlib.Path(os.environ["GH_VIEW_COUNT"])\n'
        '    n = int(n_file.read_text()) + 1 if n_file.exists() else 1\n'
        '    n_file.write_text(str(n))\n'
        '    if n > 1 and os.environ.get("GH_SECOND_VIEW_FAIL") == "1":\n'
        '        sys.exit(1)\n'
        '    if n == 1:\n'
        '        print(json.dumps({\n'
        '            "headRefOid": os.environ["GH_HEAD"],\n'
        '            "baseRefOid": os.environ["GH_BASE"],\n'
        '            "headRefName": "topic",\n'
        '        }))\n'
        '    else:\n'
        '        comments = json.loads(os.environ.get("GH_COMMENTS_JSON", "[]"))\n'
        '        print(json.dumps({\n'
        '            "state": os.environ.get("GH_STATE", "OPEN"),\n'
        '            "headRefOid": os.environ.get("GH_STATE_HEAD", os.environ["GH_HEAD"]),\n'
        '            "comments": comments,\n'
        '        }))\n'
        'elif sys.argv[1:3] == ["pr", "comment"]:\n'
        '    if os.environ.get("GH_COMMENT_FAIL") == "1":\n'
        '        sys.exit(1)\n'
        '    body = pathlib.Path(sys.argv[sys.argv.index("--body-file") + 1]).read_text()\n'
        '    pathlib.Path(os.environ["COMMENTS"]).write_text(body)\n'
        'else:\n'
        '    sys.exit(1)\n'
    )
    gh.chmod(0o755)

    def git(*args):
        return subprocess.check_output(
            ["git", "-C", str(repo), *args], text=True, stderr=subprocess.DEVNULL
        ).strip()

    git("init", "-q")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.invalid")
    (repo / "code.txt").write_text("base\n")
    git("add", ".")
    git("commit", "-qm", "base")
    base = git("rev-parse", "HEAD")
    git("update-ref", "refs/remotes/origin/main", base)
    (repo / ".agents").mkdir()
    conf = repo / ".agents" / "head-checks.conf"

    fake_review = binpath / "fake-pr-review.sh"
    fake_review.write_text(
        '#!/usr/bin/env bash\n'
        'set -euo pipefail\n'
        'echo "$$" > "$REVIEW_PID_FILE"\n'
        'if [ "${REVIEW_SLEEP:-0}" != "0" ]; then\n'
        '  sleep "$REVIEW_SLEEP"\n'
        'fi\n'
        'printf "%s %s\\n" "${1:-}" "${2:-}" >> "$REVIEW_CALLS"\n'
        'echo "fake-pr-review ran for $1 $2"\n'
        'exit "${REVIEW_EXIT:-0}"\n'
    )
    fake_review.chmod(0o755)

    def new_head(label, command="exit 0"):
        conf.write_text(command + "\n")
        (repo / "code.txt").write_text(label + "\n")
        git("add", ".")
        git("commit", "-qm", label)
        return git("rev-parse", "HEAD")

    def run_hc(head, extra_env=None, pr=True, case_name=""):
        calls = root / f"calls-{case_name}.log"
        pid_file = root / f"pid-{case_name}.txt"
        view_count = root / f"views-{case_name}.txt"
        comments_file = root / f"comments-{case_name}.txt"
        for p in (calls, pid_file, view_count, comments_file):
            p.unlink(missing_ok=True)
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
            HEAD_CHECKS_LOG_DIR=str(log_dir),
            HEAD_CHECKS_REVIEW_LOCK_DIR=str(lock_dir),
            HEAD_CHECKS_REVIEW_SCRIPT=str(fake_review),
            REVIEW_CALLS=str(calls),
            REVIEW_PID_FILE=str(pid_file),
        )
        for k in ("GH_STATE", "GH_STATE_HEAD", "GH_COMMENTS_JSON", "GH_COMMENT_FAIL",
                  "GH_SECOND_VIEW_FAIL", "REVIEW_SLEEP", "REVIEW_EXIT", "HEAD_CHECKS_TRIGGER_REVIEW"):
            env.pop(k, None)
        if extra_env:
            env.update(extra_env)
        target = ["--pr", "42"] if pr else ["--ref", head, "--base", base]
        t0 = time.monotonic()
        res = subprocess.run(
            ["bash", runner, "--repo", str(repo), *target],
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=30,
        )
        elapsed = time.monotonic() - t0
        review_log = log_dir / f"pr-review-fixture-pr42-{head[:12]}.log"
        review_lock = lock_dir / f"_review-pr42-{head[:12]}.lock"
        return res, elapsed, calls, pid_file, comments_file, review_log, review_lock

    # 1. Immediate detached trigger on Checks: PASS for an open PR + log + lock release.
    h1 = new_head("pass-open", "exit 0")
    res, _, calls, pid_file, comments_file, rlog, rlock = run_hc(h1, case_name="pass")
    triggered = wait_for(lambda: calls.exists() and not rlock.exists(), timeout=5.0)
    log_text = rlog.read_text() if rlog.exists() else ""
    call_text = calls.read_text().strip() if calls.exists() else ""
    record(
        res.returncode == 0
        and f"Checks: PASS head={h1}" in comments_file.read_text()
        and triggered
        and call_text == f"42 {h1}"
        and "fake-pr-review ran" in log_text
        and "exited rc=0" in log_text
        and not rlock.exists(),
        "Checks: PASS triggers detached logged pr-review with <pr> <head_sha> and releases lock",
        f"rc={res.returncode} call={call_text!r} lock={rlock.exists()} stderr={res.stderr!r} log={log_text!r}",
    )

    # 2. Skip on Checks: FAIL.
    h2 = new_head("fail-skip", "exit 1")
    res, _, calls, _, comments_file, rlog, rlock = run_hc(h2, case_name="fail")
    time.sleep(0.3)
    record(
        res.returncode == 1
        and f"Checks: FAIL head={h2}" in comments_file.read_text()
        and not calls.exists()
        and not rlog.exists()
        and not rlock.exists(),
        "Checks: FAIL skips pr-review trigger",
        f"rc={res.returncode} calls={calls.exists()} log={rlog.exists()}",
    )

    # 3. Skip on --ref (no --pr).
    h3 = new_head("ref-skip", "exit 0")
    res, _, calls, _, _, rlog, rlock = run_hc(h3, pr=False, case_name="ref")
    time.sleep(0.3)
    record(
        res.returncode == 0 and not calls.exists() and not rlog.exists() and not rlock.exists(),
        "--ref run skips pr-review trigger",
        f"rc={res.returncode} calls={calls.exists()}",
    )

    # 4. Skip when gh pr comment fails (Checks: PASS was not posted).
    h4 = new_head("comment-fail", "exit 0")
    res, _, calls, _, _, rlog, rlock = run_hc(h4, {"GH_COMMENT_FAIL": "1"}, case_name="commentfail")
    time.sleep(0.3)
    record(
        res.returncode == 1 and not calls.exists() and not rlog.exists() and not rlock.exists(),
        "failed gh pr comment skips pr-review trigger",
        f"rc={res.returncode} calls={calls.exists()}",
    )

    # 5. Non-blocking: review sleeps 4s, head-checks exits well before 4s, detached review finishes later.
    h5 = new_head("nonblock", "exit 0")
    res, elapsed, calls, pid_file, comments_file, rlog, rlock = run_hc(
        h5, {"REVIEW_SLEEP": "4"}, case_name="nonblock"
    )
    saw_pid = wait_for(lambda: pid_file.exists(), timeout=3.0)
    finished = wait_for(lambda: calls.exists() and not rlock.exists(), timeout=8.0)
    record(
        res.returncode == 0 and elapsed < 2.5 and saw_pid and finished and calls.read_text().strip() == f"42 {h5}",
        "detached pr-review does not block head-checks exit",
        f"rc={res.returncode} elapsed={elapsed:.2f}s saw_pid={saw_pid} finished={finished}",
    )

    # 6. Signal handling: detached pr-review can be terminated with SIGTERM (does not inherit trap '' TERM).
    h6 = new_head("sigterm", "exit 0")
    res, _, calls, pid_file, _, rlog, rlock = run_hc(h6, {"REVIEW_SLEEP": "30"}, case_name="sigterm")
    saw_pid = wait_for(lambda: pid_file.exists(), timeout=3.0)
    killed_cleanly = False
    if saw_pid:
        pid = int(pid_file.read_text().strip())
        os.kill(pid, signal.SIGTERM)
        killed_cleanly = wait_for(lambda: not rlock.exists(), timeout=4.0)
        if not killed_cleanly:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
    record(
        res.returncode == 0 and saw_pid and killed_cleanly and not calls.exists(),
        "detached pr-review handles SIGTERM instead of inheriting ignored trap",
        f"saw_pid={saw_pid} killed_cleanly={killed_cleanly} lock={rlock.exists()}",
    )

    # 7. Trigger failure (review script exits 1, missing script, unwritable log dir) never flips exit 0.
    h7a = new_head("rev-exit-1", "exit 0")
    res, _, calls, _, _, rlog, rlock = run_hc(h7a, {"REVIEW_EXIT": "1"}, case_name="revexit1")
    done = wait_for(lambda: calls.exists() and not rlock.exists(), timeout=5.0)
    record(
        res.returncode == 0 and done and "exited rc=1" in rlog.read_text(),
        "failing pr-review exit code never flips Checks: PASS",
        f"rc={res.returncode} done={done} log={rlog.read_text() if rlog.exists() else ''!r}",
    )

    h7b = new_head("rev-missing", "exit 0")
    res, _, calls, _, _, _, rlock = run_hc(
        h7b, {"HEAD_CHECKS_REVIEW_SCRIPT": str(root / "no-such-pr-review.sh")}, case_name="missing"
    )
    record(
        res.returncode == 0 and not calls.exists() and not rlock.exists(),
        "missing review script never flips Checks: PASS",
        f"rc={res.returncode} stderr={res.stderr!r}",
    )

    bad_log_dir = root / "not-a-dir"
    bad_log_dir.write_text("file")
    h7c = new_head("rev-badlog", "exit 0")
    res, _, calls, _, _, _, rlock = run_hc(
        h7c, {"HEAD_CHECKS_LOG_DIR": str(bad_log_dir)}, case_name="badlog"
    )
    record(
        res.returncode == 0 and not calls.exists() and not rlock.exists(),
        "unwritable log dir never flips Checks: PASS and releases lock",
        f"rc={res.returncode} lock={rlock.exists()} stderr={res.stderr!r}",
    )

    # 8. Deduplication against an already-running lock for the same PR and head SHA.
    h8 = new_head("live-lock", "exit 0")
    live_lock = lock_dir / f"_review-pr42-{h8[:12]}.lock"
    live_lock.mkdir()
    (live_lock / "pid").write_text(f"{os.getpid()}\n")
    res, _, calls, _, _, rlog, _ = run_hc(h8, case_name="livelock")
    time.sleep(0.3)
    record(
        res.returncode == 0 and not calls.exists() and live_lock.exists()
        and "already running" in res.stderr,
        "live review lock deduplicates duplicate trigger for same head SHA",
        f"rc={res.returncode} calls={calls.exists()} stderr={res.stderr!r}",
    )
    (live_lock / "pid").unlink(missing_ok=True)
    live_lock.rmdir()

    # 9. Stale lock (dead PID) is taken over cleanly.
    h9 = new_head("stale-lock", "exit 0")
    stale_lock = lock_dir / f"_review-pr42-{h9[:12]}.lock"
    stale_lock.mkdir()
    dead = subprocess.Popen(["true"])
    dead.wait()
    (stale_lock / "pid").write_text(f"{dead.pid}\n")
    res, _, calls, _, _, rlog, rlock = run_hc(h9, case_name="stalelock")
    done = wait_for(lambda: calls.exists() and not rlock.exists(), timeout=5.0)
    record(
        res.returncode == 0 and done and calls.read_text().strip() == f"42 {h9}",
        "stale dead-pid review lock is taken over and triggers review",
        f"rc={res.returncode} done={done} stderr={res.stderr!r}",
    )

    # 10. Deduplication against already-posted cold Review: PASS for same head SHA.
    h10 = new_head("already-pass", "exit 0")
    pass_comments = json.dumps([
        {"body": f"Review: PASS head={h10} model=claude-opus-4-6", "createdAt": "2026-12-20T09:00:00Z"}
    ])
    res, _, calls, _, _, rlog, rlock = run_hc(h10, {"GH_COMMENTS_JSON": pass_comments}, case_name="alreadypass")
    time.sleep(0.3)
    record(
        res.returncode == 0 and not calls.exists() and "already posted" in res.stderr,
        "already-posted cold Review: PASS skips trigger for same head SHA",
        f"rc={res.returncode} calls={calls.exists()} stderr={res.stderr!r}",
    )

    # 11. Deduplication against already-posted Review: FAIL for same head SHA.
    h11 = new_head("already-fail", "exit 0")
    fail_comments = json.dumps([
        {"body": f"Review: FAIL head={h11} model=claude-opus-4-6\nClass: mechanical agent=claude", "createdAt": "2026-12-20T09:00:00Z"}
    ])
    res, _, calls, _, _, rlog, rlock = run_hc(h11, {"GH_COMMENTS_JSON": fail_comments}, case_name="alreadyfail")
    time.sleep(0.3)
    record(
        res.returncode == 0 and not calls.exists() and "already posted" in res.stderr,
        "already-posted Review: FAIL skips trigger for same head SHA",
        f"rc={res.returncode} calls={calls.exists()} stderr={res.stderr!r}",
    )

    # 12. Does NOT skip for model=none or for a different head SHA.
    h12a = new_head("model-none", "exit 0")
    none_comments = json.dumps([
        {"body": f"Review: PASS head={h12a} model=none", "createdAt": "2026-12-20T09:00:00Z"}
    ])
    res, _, calls, _, _, rlog, rlock = run_hc(h12a, {"GH_COMMENTS_JSON": none_comments}, case_name="modelnone")
    done = wait_for(lambda: calls.exists() and not rlock.exists(), timeout=5.0)
    record(
        res.returncode == 0 and done and calls.read_text().strip() == f"42 {h12a}",
        "Review: PASS with model=none does not suppress cold review trigger",
        f"rc={res.returncode} done={done} stderr={res.stderr!r}",
    )

    h12b = new_head("other-head", "exit 0")
    other_comments = json.dumps([
        {"body": f"Review: PASS head={h12a} model=claude-opus-4-6", "createdAt": "2026-12-20T09:00:00Z"}
    ])
    res, _, calls, _, _, rlog, rlock = run_hc(h12b, {"GH_COMMENTS_JSON": other_comments}, case_name="otherhead")
    done = wait_for(lambda: calls.exists() and not rlock.exists(), timeout=5.0)
    record(
        res.returncode == 0 and done and calls.read_text().strip() == f"42 {h12b}",
        "Review: PASS for another head SHA does not suppress trigger",
        f"rc={res.returncode} done={done} stderr={res.stderr!r}",
    )

    # 13. Skips when PR is MERGED, CLOSED, or moved to another head SHA.
    for st in ("MERGED", "CLOSED"):
        hs = new_head(f"state-{st.lower()}", "exit 0")
        res, _, calls, _, _, rlog, rlock = run_hc(hs, {"GH_STATE": st}, case_name=st.lower())
        time.sleep(0.2)
        record(
            res.returncode == 0 and not calls.exists() and not rlock.exists(),
            f"{st} PR skips review trigger",
            f"rc={res.returncode} calls={calls.exists()}",
        )

    h13m = new_head("moved-head", "exit 0")
    res, _, calls, _, _, rlog, rlock = run_hc(h13m, {"GH_STATE_HEAD": h1}, case_name="moved")
    time.sleep(0.2)
    record(
        res.returncode == 0 and not calls.exists() and not rlock.exists(),
        "PR moved to another head skips review trigger",
        f"rc={res.returncode} calls={calls.exists()}",
    )

    # 14. Opt-out via HEAD_CHECKS_TRIGGER_REVIEW=0.
    h14 = new_head("opt-out", "exit 0")
    res, _, calls, _, _, rlog, rlock = run_hc(
        h14, {"HEAD_CHECKS_TRIGGER_REVIEW": "0"}, case_name="optout"
    )
    time.sleep(0.2)
    record(
        res.returncode == 0 and not calls.exists() and not rlock.exists(),
        "HEAD_CHECKS_TRIGGER_REVIEW=0 skips trigger",
        f"rc={res.returncode} calls={calls.exists()}",
    )

    # 15. gh pr view failure inside trigger skips cleanly without flipping exit 0.
    h15 = new_head("view-fail", "exit 0")
    res, _, calls, _, _, rlog, rlock = run_hc(
        h15, {"GH_SECOND_VIEW_FAIL": "1"}, case_name="viewfail"
    )
    time.sleep(0.2)
    record(
        res.returncode == 0 and not calls.exists() and not rlock.exists(),
        "gh pr view failure during trigger skips without flipping Checks: PASS",
        f"rc={res.returncode} calls={calls.exists()} stderr={res.stderr!r}",
    )

print(f"{passed} passed, {failed} failed")
sys.exit(0 if failed == 0 else 1)
PY
