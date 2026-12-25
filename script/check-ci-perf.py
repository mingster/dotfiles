#!/usr/bin/env python3
"""Live GitHub Actions CI performance and fallback-rate SLO checker (#2760).

Fetches recent GitHub Actions workflow runs (last 50 via ``gh api``) for one or
more repositories (default ``mingster/dotfiles``) or reads an offline JSON
snapshot via ``--snapshot <path>``.

Evaluates five CI performance SLOs with two-window confirmation (7-day rolling
median + most recent 5 runs) to suppress single-run flakes:
  1. shellcheck p95 <= 15s
  2. scoped script-tests p95 <= 180s
  3. full-suite script-tests p95 <= 300s
  4. PR full-suite fallback rate <= 25% (when sample >= 5)
  5. single test file outlier <= 90s (when Timed lines are present)

Exit codes:
  0  clean (PASS, WARN flake-suppressed, or INSUFFICIENT_SAMPLE)
  1  one or more SLOs confirmed in BREACH
  2  usage, snapshot, gh, network, or JSON error
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import os
import pathlib
import re
import statistics
import subprocess
import sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from typing import Any, Callable

DEFAULT_REPO = "mingster/dotfiles"
DEFAULT_WORKFLOW = "checks.yml"
DEFAULT_LIMIT = 50
DEFAULT_LOG_LIMIT = 15
DEFAULT_WINDOW_DAYS = 7
DEFAULT_RECENT_COUNT = 5
DEFAULT_MIN_DURATION_SAMPLE = 3
DEFAULT_MIN_FALLBACK_SAMPLE = 5
DEFAULT_MIN_OUTLIER_SAMPLE = 2

DEFAULT_SHELLCHECK_P95_S = 15.0
DEFAULT_SCOPED_SCRIPT_TESTS_P95_S = 180.0
DEFAULT_FULL_SUITE_SCRIPT_TESTS_P95_S = 300.0
DEFAULT_FALLBACK_RATE_MAX = 0.25
DEFAULT_TEST_OUTLIER_MAX_S = 90.0

DEFAULT_TIMEOUT_S = 30
FETCH_WORKERS = 8  # gh calls in flight at once

LOG_LINE_PREFIX = r"^\s*(?:\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\s+)?"
ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
FALLBACK_LINE_RE = re.compile(LOG_LINE_PREFIX + r"Fallback:\s+.+->\s*full\s+suite\b", re.I | re.M)
SELECTED_LINE_RE = re.compile(LOG_LINE_PREFIX + r"(?:Selected:|Script tests:\s*\d+)", re.M)
TIMED_LINE_RE = re.compile(
    LOG_LINE_PREFIX + r"Timed\s+(?P<test>\S+):\s*(?P<duration>\d+(?:\.\d+)?)s,\s*exit\s+(?P<exit>-?\d+)\b",
    re.M,
)
GITHUB_URL_PREFIXES = (
    "git@github.com:",
    "ssh://git@github.com/",
    "git://github.com/",
    "https://github.com/",
    "http://github.com/",
)
IGNORED_CONCLUSIONS = frozenset(("cancelled", "skipped", "neutral", "stale"))
SHARD_JOB_RE = re.compile(r"^script-tests-shard\b", re.I)
SCRIPT_TESTS_JOB_RE = re.compile(r"^script-tests$", re.I)
SHELLCHECK_JOB_RE = re.compile(r"^shellcheck$", re.I)
HEAD_CHECKS_JOB_RE = re.compile(r"^(?:head-checks|checks)$", re.I)

SLO_SEVERITY = {
    "shellcheck_p95": "P1",
    "script_tests_scoped_p95": "P1",
    "script_tests_full_suite_p95": "P1",
    "pr_full_suite_fallback_rate": "P1",
    "single_test_file_outlier": "P2",
}


class CheckError(RuntimeError):
    """Raised on recoverable input, snapshot, gh, or JSON errors (exit 2)."""


def parse_ts(value: Any) -> dt.datetime | None:
    """Parse an ISO-8601 timestamp into a timezone-aware UTC datetime."""
    if not value or not isinstance(value, str):
        return None
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def format_ts(value: dt.datetime) -> str:
    return value.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def percentile(values: list[float], p: float) -> float | None:
    """Nearest-rank percentile matching script/team-audit-metrics.ts."""
    if not values:
        return None
    ordered = sorted(values)
    idx = max(0, math.ceil(p * len(ordered)) - 1)
    return float(ordered[idx])


def _round_or_none(value: float | None, digits: int = 2) -> float | None:
    if value is None:
        return None
    return round(float(value), digits)


def _is_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value))


def _duration_between(start_raw: Any, end_raw: Any) -> float | None:
    start = parse_ts(start_raw)
    end = parse_ts(end_raw)
    if start is None or end is None:
        return None
    delta = (end - start).total_seconds()
    return delta if delta >= 0 else None


def _job_duration_s(job: dict[str, Any]) -> float | None:
    raw = job.get("duration_s")
    if _is_number(raw):
        val = float(raw)
        return val if val >= 0 else None
    return _duration_between(job.get("started_at"), job.get("completed_at"))


def _run_timestamp(run: dict[str, Any]) -> dt.datetime | None:
    for key in ("completed_at", "updated_at", "run_started_at", "created_at"):
        ts = parse_ts(run.get(key))
        if ts is not None:
            return ts
    return None


def _run_duration_s(run: dict[str, Any]) -> float | None:
    raw = run.get("duration_s")
    if _is_number(raw):
        val = float(raw)
        return val if val >= 0 else None
    start = run.get("run_started_at") or run.get("created_at")
    end = run.get("completed_at") or run.get("updated_at")
    return _duration_between(start, end)


def _github_repo_from_url(url: str) -> str | None:
    text = url.strip()
    for prefix in GITHUB_URL_PREFIXES:
        if text.startswith(prefix):
            slug = text[len(prefix):].rstrip("/")
            if slug.endswith(".git"):
                slug = slug[:-4]
            parts = slug.split("/")
            if len(parts) == 2 and all(parts):
                return f"{parts[0]}/{parts[1]}"
    return None


def _github_repo_from_origin(path: str) -> str | None:
    if not path or not os.path.isdir(path):
        return None
    try:
        proc = subprocess.run(
            ["git", "-C", path, "config", "--get", "remote.origin.url"],
            capture_output=True,
            text=True,
            errors="replace",
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    return _github_repo_from_url(proc.stdout)


def _iter_repo_root_entries(value: Any):
    """Yield (explicit_repo_or_none, expanded_path_or_value) from dict, list, or string repo_roots."""
    if isinstance(value, str) and value.strip():
        yield None, os.path.expanduser(value.strip())
    elif isinstance(value, list):
        for item in value:
            yield from _iter_repo_root_entries(item)
    elif isinstance(value, dict):
        repo_field = value.get("repo")
        if isinstance(repo_field, str) and "/" in repo_field and not repo_field.startswith("/"):
            yield repo_field.strip(), ""
            return
        for key, item in value.items():
            key_repo = (
                key.strip()
                if isinstance(key, str) and "/" in key and not key.startswith("/") and len(key.strip().split("/")) == 2
                else None
            )
            if isinstance(item, str) and item.strip():
                yield key_repo, os.path.expanduser(item.strip())
            elif key_repo:
                yield key_repo, ""
            else:
                yield from _iter_repo_root_entries(item)


def discover_repos_from_config(config_path: str) -> list[str]:
    """Discover owner/name repos from fleet-watch config formats matching check-pipeline-sla.py."""
    data = load_json_object(config_path)
    repos: list[str] = []
    seen: set[str] = set()

    def _add(repo: str | None) -> None:
        if repo and isinstance(repo, str):
            clean = repo.strip()
            parts = clean.split("/")
            if len(parts) == 2 and all(parts) and not clean.startswith("/") and clean not in seen:
                seen.add(clean)
                repos.append(clean)

    def _add_root_value(val: Any) -> None:
        for key_repo, path in _iter_repo_root_entries(val):
            if key_repo:
                _add(key_repo)
                continue
            if not path:
                continue
            from_url = _github_repo_from_url(path)
            if from_url:
                _add(from_url)
            elif "/" in path and not path.startswith("/") and len(path.split("/")) == 2 and not os.path.isdir(path):
                _add(path)
            else:
                _add(_github_repo_from_origin(path))

    _add_root_value(data.get("repo_roots"))
    for section in ("issue_scan", "babysit"):
        block = data.get(section)
        if isinstance(block, dict):
            _add_root_value(block.get("repo_roots"))
    for section in ("issue_scan", "pr_watch"):
        block = data.get(section)
        if isinstance(block, dict) and isinstance(block.get("repos"), list):
            for entry in block["repos"]:
                if isinstance(entry, str):
                    _add(entry)
    return repos


def load_json_object(path: str) -> dict[str, Any]:
    """Read and validate a JSON object file."""
    try:
        raw = pathlib.Path(path).read_text(encoding="utf-8")
    except OSError as exc:
        raise CheckError(f"cannot read JSON file {path}: {exc}") from exc
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise CheckError(f"invalid JSON in {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise CheckError(f"expected JSON object in {path}, got {type(data).__name__}")
    return data


def _extract_text_blob(obj: dict[str, Any]) -> str:
    chunks: list[str] = []
    for key in ("log", "summary"):
        val = obj.get(key)
        if isinstance(val, str) and val:
            chunks.append(val)
    for key in ("log_lines", "timed_lines"):
        val = obj.get(key)
        if isinstance(val, list):
            for item in val:
                if isinstance(item, str) and item:
                    chunks.append(item)
    return "\n".join(chunks)


def parse_timed_tests(text: str) -> list[dict[str, Any]]:
    """Parse ``Timed <path>: <seconds>s, exit <rc>`` lines from log text."""
    cleaned = ANSI_ESCAPE_RE.sub("", text)
    results: list[dict[str, Any]] = []
    for match in TIMED_LINE_RE.finditer(cleaned):
        try:
            dur = float(match.group("duration"))
            rc = int(match.group("exit"))
        except ValueError:
            continue
        results.append({
            "test": match.group("test"),
            "duration_s": dur,
            "exit_code": rc,
        })
    return results


def detect_fallback_from_text(text: str) -> bool | None:
    """Return True if full-suite fallback marker is seen, False if scoped, else None."""
    if not text:
        return None
    cleaned = ANSI_ESCAPE_RE.sub("", text)
    if FALLBACK_LINE_RE.search(cleaned):
        return True
    if SELECTED_LINE_RE.search(cleaned):
        return False
    return None


def _extract_fallback(obj: dict[str, Any], text: str) -> bool | None:
    if isinstance(obj.get("fallback"), bool):
        return obj["fallback"]
    scope = obj.get("scope")
    if isinstance(scope, str):
        norm = scope.strip().lower()
        if norm in ("full", "full_suite", "full-suite"):
            return True
        if norm == "scoped":
            return False
    return detect_fallback_from_text(text)


def _extract_timed_entries(obj: dict[str, Any], text: str) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    raw_timed = obj.get("timed_tests")
    if isinstance(raw_timed, list):
        for item in raw_timed:
            if not isinstance(item, dict):
                continue
            name = item.get("test") or item.get("name") or item.get("file")
            dur = item.get("duration_s")
            if isinstance(name, str) and name.strip() and _is_number(dur):
                rc = item.get("exit_code", 0)
                entries.append({
                    "test": name.strip(),
                    "duration_s": float(dur),
                    "exit_code": int(rc) if isinstance(rc, int) and not isinstance(rc, bool) else 0,
                })
    entries.extend(parse_timed_tests(text))
    return entries


def _run_gh(
    args: list[str],
    *,
    timeout: int = DEFAULT_TIMEOUT_S,
    run: Callable[..., Any] | None = None,
) -> subprocess.CompletedProcess[str]:
    runner = run or subprocess.run
    try:
        return runner(
            args,
            capture_output=True,
            text=True,
            errors="replace",
            check=False,
            timeout=timeout,
        )
    except FileNotFoundError as exc:
        raise CheckError("gh CLI not found in PATH") from exc
    except subprocess.TimeoutExpired as exc:
        raise CheckError(f"gh command timed out after {timeout}s: {' '.join(args)}") from exc
    except OSError as exc:
        raise CheckError(f"failed to execute gh command: {exc}") from exc


def _gh_api_json(endpoint: str, *, run: Callable[..., Any] | None = None) -> dict[str, Any]:
    proc = _run_gh(["gh", "api", endpoint], run=run)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise CheckError(f"gh api {endpoint} failed (exit {proc.returncode}): {err}")
    try:
        data = json.loads(proc.stdout or "")
    except json.JSONDecodeError as exc:
        raise CheckError(f"invalid JSON from gh api {endpoint}: {exc}") from exc
    if not isinstance(data, dict):
        raise CheckError(f"expected JSON object from gh api {endpoint}, got {type(data).__name__}")
    return data


def _is_expired_log_error(text: str) -> bool:
    low = text.lower()
    return bool(re.search(r"\bhttp\s+(?:404|410)\b|\b404\s+not\s+found\b|\b410\s+gone\b", low))


def _gh_api_job_log(repo: str, job_id: int, *, run: Callable[..., Any] | None = None) -> str | None:
    endpoint = f"repos/{repo}/actions/jobs/{job_id}/logs"
    proc = _run_gh(["gh", "api", endpoint, "--allow-escape-sequences"], run=run)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        if "unknown flag" in err.lower() and "allow-escape-sequences" in err.lower():
            proc = _run_gh(["gh", "api", endpoint], run=run)
            if proc.returncode != 0:
                err = (proc.stderr or proc.stdout or "").strip()
                if _is_expired_log_error(err):
                    return None
                raise CheckError(f"gh api {endpoint} failed (exit {proc.returncode}): {err}")
        elif _is_expired_log_error(err):
            return None
        else:
            raise CheckError(f"gh api {endpoint} failed (exit {proc.returncode}): {err}")
    return proc.stdout or ""


def _fetch_all(fetch: Callable[[Any], Any], items: list[Any]) -> list[Any]:
    """Run fetch over items on at most FETCH_WORKERS threads. Results keep the order of items.

    The first failure in that order is raised, and fetches that have not started are cancelled.
    """
    with ThreadPoolExecutor(max_workers=FETCH_WORKERS) as pool:
        return list(pool.map(fetch, items))


def _fetch_workflow_runs(
    repo: str, workflow: str, limit: int, *, run: Callable[..., Any] | None = None
) -> list[dict[str, Any]]:
    wf_endpoint = f"repos/{repo}/actions/workflows/{workflow}/runs?per_page={limit}"
    proc = _run_gh(["gh", "api", wf_endpoint], run=run)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        if workflow and ("http 404" in err.lower() or "not found" in err.lower()):
            payload = _gh_api_json(f"repos/{repo}/actions/runs?per_page={limit}", run=run)
        else:
            raise CheckError(f"gh api {wf_endpoint} failed (exit {proc.returncode}): {err}")
    else:
        try:
            payload = json.loads(proc.stdout or "")
        except json.JSONDecodeError as exc:
            raise CheckError(f"invalid JSON from gh api {wf_endpoint}: {exc}") from exc
        if not isinstance(payload, dict):
            raise CheckError(f"expected JSON object from gh api {wf_endpoint}, got {type(payload).__name__}")

    raw_runs = payload.get("workflow_runs")
    if not isinstance(raw_runs, list):
        raise CheckError(f"missing workflow_runs list for {repo}")
    return [r for r in raw_runs if isinstance(r, dict) and isinstance(r.get("id"), int)]


def _fetch_jobs(repo: str, raw_run: dict[str, Any], *, run: Callable[..., Any] | None = None) -> list[dict[str, Any]]:
    status = str(raw_run.get("status") or "").lower()
    conclusion = str(raw_run.get("conclusion") or "").lower()
    if status != "completed" or conclusion in IGNORED_CONCLUSIONS:
        return []
    run_id = raw_run["id"]
    raw_jobs = _gh_api_json(f"repos/{repo}/actions/runs/{run_id}/jobs?per_page=100", run=run).get("jobs")
    if not isinstance(raw_jobs, list):
        raise CheckError(f"missing jobs list for {repo} run {run_id}")
    return [j for j in raw_jobs if isinstance(j, dict)]


def _test_job_ids(jobs: list[dict[str, Any]]) -> list[int]:
    ids: list[int] = []
    for job in jobs:
        name = str(job.get("name") or "")
        if isinstance(job.get("id"), int) and (SHARD_JOB_RE.match(name) or SCRIPT_TESTS_JOB_RE.match(name)):
            ids.append(job["id"])
    return ids


def collect_snapshot(
    repos: list[str],
    *,
    workflow: str = DEFAULT_WORKFLOW,
    limit: int = DEFAULT_LIMIT,
    log_limit: int = DEFAULT_LOG_LIMIT,
    now: dt.datetime | None = None,
    run: Callable[..., Any] | None = None,
) -> dict[str, Any]:
    """Fetch recent GitHub Actions runs and jobs for each repo via ``gh api``."""
    runs_by_repo = _fetch_all(lambda repo: _fetch_workflow_runs(repo, workflow, limit, run=run), repos)
    all_runs = [(repo, raw_run) for repo, raw_runs in zip(repos, runs_by_repo) for raw_run in raw_runs]
    jobs_by_run = _fetch_all(lambda item: _fetch_jobs(*item, run=run), all_runs)

    # Logs are large, so only the first log_limit runs of each repo that have a test job are read.
    log_jobs: list[tuple[str, int]] = []
    runs_with_logs: Counter[str] = Counter()
    for (repo, _), raw_jobs in zip(all_runs, jobs_by_run):
        job_ids = _test_job_ids(raw_jobs)
        if job_ids and runs_with_logs[repo] < log_limit:
            runs_with_logs[repo] += 1
            log_jobs.extend((repo, job_id) for job_id in job_ids)
    logs = dict(zip(log_jobs, _fetch_all(lambda item: _gh_api_job_log(*item, run=run), log_jobs)))

    collected_runs: list[dict[str, Any]] = []
    for (repo, raw_run), raw_jobs in zip(all_runs, jobs_by_run):
        jobs_out: list[dict[str, Any]] = []
        run_fallback: bool | None = None
        run_timed: list[dict[str, Any]] = []
        for raw_job in raw_jobs:
            job_id = raw_job.get("id")
            job_entry: dict[str, Any] = {
                "id": job_id,
                "name": str(raw_job.get("name") or ""),
                "status": raw_job.get("status"),
                "conclusion": raw_job.get("conclusion"),
                "started_at": raw_job.get("started_at"),
                "completed_at": raw_job.get("completed_at"),
                "duration_s": _job_duration_s(raw_job),
            }
            log_text = logs.get((repo, job_id)) if isinstance(job_id, int) else None
            if log_text:
                fb = detect_fallback_from_text(log_text)
                if fb is not None:
                    job_entry["fallback"] = fb
                    if fb is True:
                        run_fallback = True
                    elif run_fallback is None:
                        run_fallback = False
                timed = parse_timed_tests(log_text)
                if timed:
                    job_entry["timed_tests"] = timed
                    run_timed.extend(timed)
            jobs_out.append(job_entry)

        entry: dict[str, Any] = {
            "repo": repo,
            "id": raw_run["id"],
            "name": raw_run.get("name"),
            "event": raw_run.get("event"),
            "run_attempt": raw_run.get("run_attempt"),
            "status": raw_run.get("status"),
            "conclusion": raw_run.get("conclusion"),
            "head_branch": raw_run.get("head_branch"),
            "created_at": raw_run.get("created_at"),
            "run_started_at": raw_run.get("run_started_at"),
            "updated_at": raw_run.get("updated_at"),
            "html_url": raw_run.get("html_url"),
            "jobs": jobs_out,
        }
        if run_fallback is not None:
            entry["fallback"] = run_fallback
        if run_timed:
            entry["timed_tests"] = run_timed
        collected_runs.append(entry)

    now_dt = now or dt.datetime.now(dt.timezone.utc)
    return {
        "generated_at": format_ts(now_dt),
        "repos": list(repos),
        "runs": collected_runs,
    }


def _script_tests_sample(run: dict[str, Any], jobs: list[dict[str, Any]]) -> tuple[float | None, bool | None]:
    """Return effective (duration_s, fallback) for a run's script-tests jobs.

    Supports both the legacy single ``script-tests`` job and the sharded
    ``script-tests-shard`` matrix with a lightweight ``script-tests`` summary job.
    A re-run keeps the first attempt's times on shards it did not run again, so the span
    would count the idle time between attempts. Its duration is the longest shard (#3018).
    """
    shard_jobs = [j for j in jobs if SHARD_JOB_RE.match(str(j.get("name") or ""))]
    summary_jobs = [j for j in jobs if SCRIPT_TESTS_JOB_RE.match(str(j.get("name") or ""))]
    target_jobs = shard_jobs if shard_jobs else summary_jobs
    if not target_jobs:
        return None, None

    duration: float | None = None
    if shard_jobs:
        attempt = run.get("run_attempt")
        rerun = _is_number(attempt) and attempt > 1
        starts = [parse_ts(j.get("started_at")) for j in shard_jobs]
        ends = [parse_ts(j.get("completed_at")) for j in shard_jobs]
        valid_starts = [t for t in starts if t is not None]
        valid_ends = [t for t in ends if t is not None]
        if valid_starts and valid_ends and not rerun:
            span = (max(valid_ends) - min(valid_starts)).total_seconds()
            if span >= 0:
                duration = span
        if duration is None:
            durs = [d for d in (_job_duration_s(j) for j in shard_jobs) if d is not None]
            if durs:
                duration = max(durs)
    else:
        duration = _job_duration_s(summary_jobs[0])

    run_text = _extract_text_blob(run)
    fallback = _extract_fallback(run, run_text)
    if fallback is None:
        job_fbs: list[bool] = []
        for j in target_jobs + (summary_jobs if shard_jobs else []):
            fb = _extract_fallback(j, _extract_text_blob(j))
            if fb is not None:
                job_fbs.append(fb)
        if any(job_fbs):
            fallback = True
        elif job_fbs:
            fallback = False
    return duration, fallback


def _eval_duration_slo(
    slo_id: str,
    name: str,
    samples: list[tuple[dt.datetime, float, dict[str, Any]]],
    *,
    threshold: float,
    cutoff: dt.datetime,
    now_dt: dt.datetime,
    recent_count: int,
    min_sample: int,
) -> dict[str, Any]:
    """Evaluate a duration SLO with two-window confirmation (7d median + recent N p95)."""
    ordered = sorted(samples, key=lambda item: item[0], reverse=True)
    in_7d = [item for item in ordered if cutoff <= item[0] <= now_dt]
    recent = in_7d[:recent_count]

    vals_7d = [item[1] for item in in_7d]
    vals_recent = [item[1] for item in recent]

    med_7d = float(statistics.median(vals_7d)) if vals_7d else None
    p95_7d = percentile(vals_7d, 0.95)
    med_recent = float(statistics.median(vals_recent)) if vals_recent else None
    p95_recent = percentile(vals_recent, 0.95)

    metrics = {
        "sample_7d": len(vals_7d),
        "sample_recent": len(vals_recent),
        "median_7d": _round_or_none(med_7d),
        "p95_7d": _round_or_none(p95_7d),
        "median_recent": _round_or_none(med_recent),
        "p95_recent": _round_or_none(p95_recent),
    }

    breaches: list[dict[str, Any]] = []
    confirmed = False
    if len(vals_7d) < min_sample or med_7d is None or p95_recent is None:
        status = "INSUFFICIENT_SAMPLE"
        reason = f"need >= {min_sample} completed runs in 7d window (got {len(vals_7d)})"
    else:
        win_7d_bad = med_7d > threshold
        win_recent_bad = p95_recent > threshold
        if win_7d_bad and win_recent_bad:
            status = "BREACH"
            confirmed = True
            reason = (
                f"7d median {med_7d:.1f}s and recent {len(vals_recent)} p95 {p95_recent:.1f}s "
                f"exceed {threshold:.1f}s (samples 7d={len(vals_7d)}, recent={len(vals_recent)})"
            )
            breaches.append({
                "kind": "two_window_p95_breach",
                "threshold_s": threshold,
                "median_7d_s": _round_or_none(med_7d),
                "p95_recent_s": _round_or_none(p95_recent),
                "sample_7d": len(vals_7d),
                "sample_recent": len(vals_recent),
            })
        elif win_recent_bad:
            status = "WARN"
            reason = (
                f"single-window spike suppressed: recent {len(vals_recent)} p95 {p95_recent:.1f}s > {threshold:.1f}s "
                f"but 7d median {med_7d:.1f}s <= {threshold:.1f}s"
            )
        elif win_7d_bad:
            status = "WARN"
            reason = (
                f"recent window recovered: 7d median {med_7d:.1f}s > {threshold:.1f}s "
                f"but recent {len(vals_recent)} p95 {p95_recent:.1f}s <= {threshold:.1f}s"
            )
        else:
            status = "PASS"
            reason = "within SLO"

    return {
        "id": slo_id,
        "name": name,
        "status": status,
        "severity": SLO_SEVERITY[slo_id],
        "threshold": threshold,
        "unit": "s",
        "metrics": metrics,
        "two_window_confirmed": confirmed,
        "reason": reason,
        "breaches": breaches,
    }


def _eval_fallback_slo(
    samples: list[tuple[dt.datetime, bool, dict[str, Any]]],
    *,
    max_rate: float,
    cutoff: dt.datetime,
    now_dt: dt.datetime,
    recent_count: int,
    min_sample: int,
) -> dict[str, Any]:
    """Evaluate PR full-suite fallback rate with two-window confirmation."""
    slo_id = "pr_full_suite_fallback_rate"
    ordered = sorted(samples, key=lambda item: item[0], reverse=True)
    in_7d = [item for item in ordered if cutoff <= item[0] <= now_dt]
    recent = in_7d[:recent_count]

    fb_7d = sum(1 for item in in_7d if item[1])
    fb_recent = sum(1 for item in recent if item[1])
    rate_7d = (fb_7d / len(in_7d)) if in_7d else None
    rate_recent = (fb_recent / len(recent)) if recent else None

    metrics = {
        "sample_7d": len(in_7d),
        "fallback_7d": fb_7d,
        "rate_7d": _round_or_none(rate_7d, 4),
        "sample_recent": len(recent),
        "fallback_recent": fb_recent,
        "rate_recent": _round_or_none(rate_recent, 4),
    }

    breaches: list[dict[str, Any]] = []
    confirmed = False
    if len(in_7d) < min_sample or rate_7d is None or rate_recent is None:
        status = "INSUFFICIENT_SAMPLE"
        reason = f"need >= {min_sample} PR runs with fallback signal in 7d window (got {len(in_7d)})"
    else:
        win_7d_bad = rate_7d > max_rate
        win_recent_bad = rate_recent > max_rate
        if win_7d_bad and win_recent_bad:
            status = "BREACH"
            confirmed = True
            reason = (
                f"7d fallback rate {rate_7d * 100:.1f}% and recent {len(recent)} rate {rate_recent * 100:.1f}% "
                f"exceed {max_rate * 100:.1f}% ({fb_7d}/{len(in_7d)} in 7d, {fb_recent}/{len(recent)} recent)"
            )
            breaches.append({
                "kind": "two_window_fallback_rate_breach",
                "threshold_rate": max_rate,
                "rate_7d": _round_or_none(rate_7d, 4),
                "rate_recent": _round_or_none(rate_recent, 4),
                "sample_7d": len(in_7d),
                "fallback_7d": fb_7d,
                "sample_recent": len(recent),
                "fallback_recent": fb_recent,
            })
        elif win_recent_bad:
            status = "WARN"
            reason = (
                f"single-window spike suppressed: recent {len(recent)} rate {rate_recent * 100:.1f}% > {max_rate * 100:.1f}% "
                f"but 7d rate {rate_7d * 100:.1f}% <= {max_rate * 100:.1f}%"
            )
        elif win_7d_bad:
            status = "WARN"
            reason = (
                f"recent window recovered: 7d rate {rate_7d * 100:.1f}% > {max_rate * 100:.1f}% "
                f"but recent {len(recent)} rate {rate_recent * 100:.1f}% <= {max_rate * 100:.1f}%"
            )
        else:
            status = "PASS"
            reason = "within SLO"

    return {
        "id": slo_id,
        "name": "PR full-suite fallback rate",
        "status": status,
        "severity": SLO_SEVERITY[slo_id],
        "threshold": max_rate,
        "unit": "ratio",
        "metrics": metrics,
        "two_window_confirmed": confirmed,
        "reason": reason,
        "breaches": breaches,
    }


def _eval_test_outlier_slo(
    timed_by_test: dict[str, list[tuple[dt.datetime, float]]],
    *,
    max_s: float,
    cutoff: dt.datetime,
    now_dt: dt.datetime,
    recent_count: int,
    min_sample: int,
) -> dict[str, Any]:
    """Evaluate single test file duration outliers with two-window confirmation."""
    slo_id = "single_test_file_outlier"
    total_observations = 0
    max_duration_seen: float | None = None
    confirmed_outliers: list[dict[str, Any]] = []
    suppressed_spikes: list[dict[str, Any]] = []

    for test_name in sorted(timed_by_test):
        ordered = sorted(timed_by_test[test_name], key=lambda item: item[0], reverse=True)
        in_7d = [item for item in ordered if cutoff <= item[0] <= now_dt]
        if not in_7d:
            continue
        vals_7d = [item[1] for item in in_7d]
        vals_recent = [item[1] for item in in_7d[:recent_count]]
        total_observations += len(vals_7d)

        local_max = max(vals_7d)
        if max_duration_seen is None or local_max > max_duration_seen:
            max_duration_seen = local_max

        med_7d = float(statistics.median(vals_7d))
        p95_recent = percentile(vals_recent, 0.95)
        if p95_recent is None:
            continue

        entry = {
            "test": test_name,
            "sample_7d": len(vals_7d),
            "sample_recent": len(vals_recent),
            "median_7d_s": _round_or_none(med_7d),
            "p95_recent_s": _round_or_none(p95_recent),
            "max_s": _round_or_none(local_max),
            "threshold_s": max_s,
        }
        if len(vals_7d) >= min_sample and med_7d > max_s and p95_recent > max_s:
            confirmed_outliers.append(entry)
        elif p95_recent > max_s or (len(vals_7d) >= min_sample and med_7d > max_s):
            suppressed_spikes.append(entry)

    metrics = {
        "tests_observed": sum(
            1 for items in timed_by_test.values() if any(cutoff <= ts <= now_dt for ts, _ in items)
        ),
        "observations_7d": total_observations,
        "max_duration_s": _round_or_none(max_duration_seen),
        "confirmed_outliers": len(confirmed_outliers),
        "suppressed_spikes": len(suppressed_spikes),
    }

    confirmed = bool(confirmed_outliers)
    if total_observations == 0:
        status = "INSUFFICIENT_SAMPLE"
        reason = "no timed test lines present in 7d window"
    elif confirmed_outliers:
        status = "BREACH"
        names = ", ".join(
            f"{item['test']} (7d median {item['median_7d_s']}s, recent p95 {item['p95_recent_s']}s)"
            for item in confirmed_outliers[:3]
        )
        reason = f"{len(confirmed_outliers)} test file(s) exceed {max_s:.1f}s: {names}"
    elif suppressed_spikes:
        status = "WARN"
        names = ", ".join(item["test"] for item in suppressed_spikes[:3])
        reason = f"single-window test spike(s) suppressed: {names}"
    else:
        status = "PASS"
        reason = "within SLO"

    return {
        "id": slo_id,
        "name": "Single test file outlier duration",
        "status": status,
        "severity": SLO_SEVERITY[slo_id],
        "threshold": max_s,
        "unit": "s",
        "metrics": metrics,
        "two_window_confirmed": confirmed,
        "reason": reason,
        "breaches": confirmed_outliers,
        "suppressed": suppressed_spikes,
    }


def evaluate_snapshot(
    snapshot: dict[str, Any],
    *,
    now: dt.datetime | None = None,
    window_days: int = DEFAULT_WINDOW_DAYS,
    recent_count: int = DEFAULT_RECENT_COUNT,
    min_duration_sample: int = DEFAULT_MIN_DURATION_SAMPLE,
    min_fallback_sample: int = DEFAULT_MIN_FALLBACK_SAMPLE,
    min_outlier_sample: int = DEFAULT_MIN_OUTLIER_SAMPLE,
    shellcheck_p95_s: float = DEFAULT_SHELLCHECK_P95_S,
    scoped_p95_s: float = DEFAULT_SCOPED_SCRIPT_TESTS_P95_S,
    full_suite_p95_s: float = DEFAULT_FULL_SUITE_SCRIPT_TESTS_P95_S,
    fallback_rate_max: float = DEFAULT_FALLBACK_RATE_MAX,
    test_outlier_max_s: float = DEFAULT_TEST_OUTLIER_MAX_S,
) -> dict[str, Any]:
    """Evaluate all five CI performance SLOs against a snapshot dictionary."""
    raw_runs = snapshot.get("runs")
    if not isinstance(raw_runs, list):
        raise CheckError("snapshot missing 'runs' list")

    if now is not None:
        now_dt = now.astimezone(dt.timezone.utc)
    else:
        snap_ts = parse_ts(snapshot.get("generated_at"))
        now_dt = snap_ts if snap_ts is not None else dt.datetime.now(dt.timezone.utc)
    cutoff = now_dt - dt.timedelta(days=window_days)

    shellcheck_samples: list[tuple[dt.datetime, float, dict[str, Any]]] = []
    scoped_samples: list[tuple[dt.datetime, float, dict[str, Any]]] = []
    full_samples: list[tuple[dt.datetime, float, dict[str, Any]]] = []
    pr_fallback_samples: list[tuple[dt.datetime, bool, dict[str, Any]]] = []
    checks_durations_7d: list[float] = []
    head_checks_durations_7d: list[float] = []
    timed_by_test: dict[str, list[tuple[dt.datetime, float]]] = {}

    runs_completed = 0
    runs_in_7d = 0
    repos_seen: list[str] = list(snapshot.get("repos") or []) if isinstance(snapshot.get("repos"), list) else []

    for run in raw_runs:
        if not isinstance(run, dict):
            continue
        repo = run.get("repo")
        if isinstance(repo, str) and repo and repo not in repos_seen:
            repos_seen.append(repo)

        status = str(run.get("status") or "completed").lower()
        conclusion = str(run.get("conclusion") or "success").lower()
        if status != "completed" or conclusion in IGNORED_CONCLUSIONS:
            continue

        ts = _run_timestamp(run)
        if ts is None:
            continue
        runs_completed += 1
        in_window = cutoff <= ts <= now_dt
        if in_window:
            runs_in_7d += 1
            run_dur = _run_duration_s(run)
            if run_dur is not None:
                checks_durations_7d.append(run_dur)

        raw_jobs = run.get("jobs")
        if raw_jobs is None:
            raw_jobs = []
        elif not isinstance(raw_jobs, list):
            raise CheckError(f"run {run.get('id')!r} has non-list 'jobs' field")
        completed_jobs: list[dict[str, Any]] = []
        for job in raw_jobs:
            if not isinstance(job, dict):
                continue
            j_status = str(job.get("status") or "completed").lower()
            j_conclusion = str(job.get("conclusion") or "success").lower()
            if j_status != "completed" or j_conclusion in IGNORED_CONCLUSIONS:
                continue
            completed_jobs.append(job)
            j_name = str(job.get("name") or "")
            j_dur = _job_duration_s(job)
            if j_dur is not None:
                if SHELLCHECK_JOB_RE.match(j_name):
                    shellcheck_samples.append((ts, j_dur, {"run_id": run.get("id"), "repo": repo}))
                elif HEAD_CHECKS_JOB_RE.match(j_name) and in_window:
                    head_checks_durations_7d.append(j_dur)

        st_dur, st_fb = _script_tests_sample(run, completed_jobs)
        if st_dur is not None:
            if st_fb is True:
                full_samples.append((ts, st_dur, {"run_id": run.get("id"), "repo": repo}))
            elif st_fb is False:
                scoped_samples.append((ts, st_dur, {"run_id": run.get("id"), "repo": repo}))

        event = str(run.get("event") or "").lower()
        if event == "pull_request" and st_fb is not None:
            pr_fallback_samples.append((ts, st_fb, {"run_id": run.get("id"), "repo": repo}))

        # Gather timed test lines from run and completed jobs (dedup per run+test+duration so
        # collect_snapshot storing both job and run entries never double-counts).
        seen_timed: set[tuple[str, float]] = set()
        for source in [run, *completed_jobs]:
            blob = _extract_text_blob(source)
            for item in _extract_timed_entries(source, blob):
                key = (item["test"], round(item["duration_s"], 3))
                if key in seen_timed:
                    continue
                seen_timed.add(key)
                timed_by_test.setdefault(item["test"], []).append((ts, item["duration_s"]))

    slos = [
        _eval_duration_slo(
            "shellcheck_p95",
            "ShellCheck job p95 duration",
            shellcheck_samples,
            threshold=shellcheck_p95_s,
            cutoff=cutoff,
            now_dt=now_dt,
            recent_count=recent_count,
            min_sample=min_duration_sample,
        ),
        _eval_duration_slo(
            "script_tests_scoped_p95",
            "Scoped script-tests p95 duration",
            scoped_samples,
            threshold=scoped_p95_s,
            cutoff=cutoff,
            now_dt=now_dt,
            recent_count=recent_count,
            min_sample=min_duration_sample,
        ),
        _eval_duration_slo(
            "script_tests_full_suite_p95",
            "Full-suite script-tests p95 duration",
            full_samples,
            threshold=full_suite_p95_s,
            cutoff=cutoff,
            now_dt=now_dt,
            recent_count=recent_count,
            min_sample=min_duration_sample,
        ),
        _eval_fallback_slo(
            pr_fallback_samples,
            max_rate=fallback_rate_max,
            cutoff=cutoff,
            now_dt=now_dt,
            recent_count=recent_count,
            min_sample=min_fallback_sample,
        ),
        _eval_test_outlier_slo(
            timed_by_test,
            max_s=test_outlier_max_s,
            cutoff=cutoff,
            now_dt=now_dt,
            recent_count=recent_count,
            min_sample=min_outlier_sample,
        ),
    ]

    findings: list[dict[str, Any]] = []
    warnings: list[dict[str, Any]] = []
    for slo in slos:
        if slo["status"] == "BREACH":
            detail = f"{slo['id']} breach: {slo['reason']}"
            findings.append({
                "check": "ci-perf",
                "slo": slo["id"],
                "severity": slo["severity"],
                "detail": detail,
                "metrics": slo["metrics"],
                "line": f"FINDING ci-perf: {detail}",
            })
        elif slo["status"] == "WARN":
            detail = f"{slo['id']}: {slo['reason']}"
            warnings.append({
                "check": "ci-perf",
                "slo": slo["id"],
                "detail": detail,
                "metrics": slo["metrics"],
                "line": f"WARN ci-perf: {detail}",
            })

    ok = len(findings) == 0
    overall = "BREACH" if findings else ("WARN" if warnings else "PASS")
    return {
        "checked_at": format_ts(now_dt),
        "repos": repos_seen,
        "ok": ok,
        "status": overall,
        "window_days": window_days,
        "recent_count": recent_count,
        "summary": {
            "runs_total": len(raw_runs),
            "runs_completed": runs_completed,
            "runs_in_7d": runs_in_7d,
            "checks_duration_7d_median_s": _round_or_none(
                float(statistics.median(checks_durations_7d)) if checks_durations_7d else None
            ),
            "checks_duration_7d_p95_s": _round_or_none(percentile(checks_durations_7d, 0.95)),
            "head_checks_duration_7d_median_s": _round_or_none(
                float(statistics.median(head_checks_durations_7d)) if head_checks_durations_7d else None
            ),
            "head_checks_duration_7d_p95_s": _round_or_none(percentile(head_checks_durations_7d, 0.95)),
        },
        "slos": slos,
        "findings": findings,
        "warnings": warnings,
    }


def format_human_report(report: dict[str, Any]) -> str:
    """Render a concise human-readable CI perf report with team-audit FINDING lines."""
    lines = [
        f"CI perf ({report['checked_at']}): {report['status']} "
        f"(repos={','.join(report['repos']) or 'none'}, "
        f"runs_7d={report['summary']['runs_in_7d']}, "
        f"window={report['window_days']}d/recent={report['recent_count']})"
    ]
    for slo in report["slos"]:
        lines.append(f"  [{slo['status']}] {slo['id']}: {slo['reason']}")
    for warning in report["warnings"]:
        lines.append(warning["line"])
    for finding in report["findings"]:
        lines.append(finding["line"])
    return "\n".join(lines)


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Evaluate live GitHub Actions CI performance and fallback-rate SLOs."
    )
    parser.add_argument("--check", action="store_true", help="Evaluate all CI perf SLOs (exit 0 clean, 1 breach, 2 error).")
    parser.add_argument("--json", action="store_true", dest="json_only", help="Print structured JSON only.")
    parser.add_argument("--snapshot", default="", help="Read offline snapshot JSON instead of calling gh api.")
    parser.add_argument("--repo", action="append", default=[], help=f"Repository owner/name (repeatable; default {DEFAULT_REPO}).")
    parser.add_argument("--config", default="", help="Optional fleet-watch config JSON to read repo_roots from.")
    parser.add_argument("--workflow", default=DEFAULT_WORKFLOW, help=f"Workflow file name to query (default {DEFAULT_WORKFLOW}).")
    parser.add_argument("--limit", type=int, default=DEFAULT_LIMIT, help=f"Recent runs per repo to fetch (default {DEFAULT_LIMIT}).")
    parser.add_argument("--log-limit", type=int, default=DEFAULT_LOG_LIMIT, help=f"Max completed runs to fetch script-tests logs for per repo (default {DEFAULT_LOG_LIMIT}, 0 skips).")
    parser.add_argument("--now", default="", help="Override current UTC timestamp (ISO 8601).")
    parser.add_argument("--window-days", type=int, default=DEFAULT_WINDOW_DAYS, help=f"Rolling median window in days (default {DEFAULT_WINDOW_DAYS}).")
    parser.add_argument("--recent-count", type=int, default=DEFAULT_RECENT_COUNT, help=f"Recent runs window size (default {DEFAULT_RECENT_COUNT}).")
    parser.add_argument("--min-duration-sample", type=int, default=DEFAULT_MIN_DURATION_SAMPLE)
    parser.add_argument("--min-fallback-sample", type=int, default=DEFAULT_MIN_FALLBACK_SAMPLE)
    parser.add_argument("--min-outlier-sample", type=int, default=DEFAULT_MIN_OUTLIER_SAMPLE)
    parser.add_argument("--shellcheck-p95", type=float, default=DEFAULT_SHELLCHECK_P95_S)
    parser.add_argument("--scoped-p95", type=float, default=DEFAULT_SCOPED_SCRIPT_TESTS_P95_S)
    parser.add_argument("--full-suite-p95", type=float, default=DEFAULT_FULL_SUITE_SCRIPT_TESTS_P95_S)
    parser.add_argument("--fallback-rate-max", type=float, default=DEFAULT_FALLBACK_RATE_MAX)
    parser.add_argument("--test-outlier-max", type=float, default=DEFAULT_TEST_OUTLIER_MAX_S)
    return parser


def _validate_args(args: argparse.Namespace) -> None:
    if args.limit <= 0:
        raise CheckError("--limit must be > 0")
    if args.log_limit < 0:
        raise CheckError("--log-limit must be >= 0")
    if args.window_days <= 0:
        raise CheckError("--window-days must be > 0")
    if args.recent_count <= 0:
        raise CheckError("--recent-count must be > 0")
    if args.min_duration_sample <= 0 or args.min_fallback_sample <= 0 or args.min_outlier_sample <= 0:
        raise CheckError("minimum sample flags must be > 0")
    for flag_name, val in (
        ("--shellcheck-p95", args.shellcheck_p95),
        ("--scoped-p95", args.scoped_p95),
        ("--full-suite-p95", args.full_suite_p95),
        ("--test-outlier-max", args.test_outlier_max),
    ):
        if not math.isfinite(val) or val <= 0:
            raise CheckError(f"{flag_name} must be a finite number > 0")
    if not math.isfinite(args.fallback_rate_max) or not (0.0 <= args.fallback_rate_max <= 1.0):
        raise CheckError("--fallback-rate-max must be between 0.0 and 1.0")


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    if not args.check and not args.json_only:
        args.check = True

    try:
        _validate_args(args)
        now_dt: dt.datetime | None = None
        if args.now:
            now_dt = parse_ts(args.now)
            if now_dt is None:
                raise CheckError(f"invalid --now timestamp: {args.now}")

        if args.snapshot:
            snapshot = load_json_object(args.snapshot)
        else:
            repos = list(args.repo)
            if args.config:
                cfg_repos = discover_repos_from_config(args.config)
                if not cfg_repos and not repos:
                    raise CheckError(f"no repositories discovered from config {args.config}")
                for repo in cfg_repos:
                    if repo not in repos:
                        repos.append(repo)
            if not repos:
                repos = [DEFAULT_REPO]
            snapshot = collect_snapshot(
                repos,
                workflow=args.workflow,
                limit=args.limit,
                log_limit=args.log_limit,
                now=now_dt,
            )

        report = evaluate_snapshot(
            snapshot,
            now=now_dt,
            window_days=args.window_days,
            recent_count=args.recent_count,
            min_duration_sample=args.min_duration_sample,
            min_fallback_sample=args.min_fallback_sample,
            min_outlier_sample=args.min_outlier_sample,
            shellcheck_p95_s=args.shellcheck_p95,
            scoped_p95_s=args.scoped_p95,
            full_suite_p95_s=args.full_suite_p95,
            fallback_rate_max=args.fallback_rate_max,
            test_outlier_max_s=args.test_outlier_max,
        )
    except (CheckError, ValueError, RuntimeError, OSError, subprocess.SubprocessError) as exc:
        print(f"check-ci-perf: {exc}", file=sys.stderr)
        return 2

    if args.json_only:
        print(json.dumps(report, indent=2))
    else:
        print(format_human_report(report))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
