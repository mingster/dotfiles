#!/usr/bin/env python3
"""Check quality, rework, and per-model-family verdict regression SLOs (#2774).

Stdlib Python 3 only. Evaluates an offline JSON snapshot (--snapshot <file>)
against the five approved Self-Regression Phase 2B SLOs:
  1. first_pass_checks_fail_rate > 30% (min n >= 5, routing: auto_file)
  2. reopened_or_hotfix_rate > 15% (min n >= 5, routing: auto_file)
  3. worker_starts_per_pr > 3.0 (min n >= 5, routing: auto_file)
  4. tier0_audit_fail_rate > 5% (min n >= 5, routing: auto_file)
  5. model_family_verdict_drop: per-model-family first_pass_verdict_rate drops
     >= 20 percentage points vs 28-day baseline with n >= 6 (routing: digest_only)

Rates in snapshots are fractions in [0.0, 1.0] (matching team-audit-metrics.ts).
String numbers and "unknown" from team-audit-metrics.ts --json are accepted.

Exit codes:
  0  all auto_file SLOs pass or have insufficient samples (even if digest_only breaches)
  1  at least one auto_file SLO breached
  2  usage or snapshot validation error
"""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import math
import pathlib
import re
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent

FIRST_PASS_CHECKS_FAIL_RATE_MAX = 0.30
REOPENED_OR_HOTFIX_RATE_MAX = 0.15
WORKER_STARTS_PER_PR_MAX = 3.0
TIER0_AUDIT_FAIL_RATE_MAX = 0.05
MODEL_FAMILY_VERDICT_DROP_MIN = 0.20

MIN_SLO_SAMPLES = 5
MIN_VERDICT_DROP_SAMPLES = 6

ROUTING_AUTO_FILE = "auto_file"
ROUTING_DIGEST_ONLY = "digest_only"

STATUS_PASS = "PASS"
STATUS_BREACH = "BREACH"
STATUS_INSUFFICIENT = "INSUFFICIENT_SAMPLES"

VERDICT_ITEM_RE = re.compile(r"^\s*agent=(\S+)\s+model=(\S+):([^/\s]+)/(\d+)\s*$")
DROP_EPSILON = 1e-9

_USAGE_GATE_CACHE: dict[str, object | None] = {}


def _load_model_family():
    if "fn" in _USAGE_GATE_CACHE:
        return _USAGE_GATE_CACHE["fn"]
    path = SCRIPT_DIR / "usage-gate.py"
    fn = None
    if path.is_file():
        spec = importlib.util.spec_from_file_location("usage_gate_family", str(path))
        if spec is not None and spec.loader is not None:
            mod = importlib.util.module_from_spec(spec)
            sys.modules["usage_gate_family"] = mod
            spec.loader.exec_module(mod)
            fn = getattr(mod, "model_family", None)
    _USAGE_GATE_CACHE["fn"] = fn
    return fn


def _family_for(agent: str, model: str) -> str:
    fn = _load_model_family()
    if callable(fn):
        resolved = fn(agent, model)
        if resolved:
            return str(resolved)
    return agent or model or "unknown"


def _is_number(value: object) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value))


def _parse_int(value: object, field: str, *, min_value: int = 0) -> int:
    if isinstance(value, bool):
        raise ValueError(f"{field} must be an integer, got boolean")
    if isinstance(value, int):
        parsed = value
    elif isinstance(value, str) and value.strip().isdigit():
        parsed = int(value.strip())
    else:
        raise ValueError(f"{field} must be a non-negative integer, got {value!r}")
    if parsed < min_value:
        raise ValueError(f"{field} must be >= {min_value}, got {parsed}")
    return parsed


def _parse_float(value: object, field: str, *, min_value: float = 0.0, max_value: float | None = None) -> float | None:
    if value is None:
        return None
    if isinstance(value, bool):
        raise ValueError(f"{field} must be a number, got boolean")
    if isinstance(value, str):
        text = value.strip()
        if not text or text.lower() == "unknown":
            return None
        try:
            parsed = float(text)
        except ValueError as exc:
            raise ValueError(f"{field} must be a number or 'unknown', got {value!r}") from exc
    elif _is_number(value):
        parsed = float(value)
    else:
        raise ValueError(f"{field} must be a number or 'unknown', got {value!r}")
    if not math.isfinite(parsed) or parsed < min_value:
        raise ValueError(f"{field} must be finite and >= {min_value}, got {parsed}")
    if max_value is not None and parsed > max_value:
        raise ValueError(f"{field} must be <= {max_value} (fraction in [0, 1]), got {parsed}")
    return parsed


def _parse_ts(value: str) -> dt.datetime:
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    parsed = dt.datetime.fromisoformat(text)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def _extract_metric_pair(
    metrics: dict,
    value_key: str,
    n_key: str,
    *,
    max_value: float | None = None,
) -> tuple[float | None, int]:
    raw_value = metrics.get(value_key)
    raw_n = metrics.get(n_key)
    if raw_n is None:
        return _parse_float(raw_value, value_key, max_value=max_value), 0
    n = _parse_int(raw_n, n_key)
    value = _parse_float(raw_value, value_key, max_value=max_value)
    return value, n


def _extract_worker_starts(metrics: dict) -> tuple[float | None, int]:
    if "worker_starts_per_pr" in metrics or "worker_starts_per_pr_n" in metrics:
        return _extract_metric_pair(metrics, "worker_starts_per_pr", "worker_starts_per_pr_n")

    weighted_sum = 0.0
    total_n = 0
    for size in ("s", "m", "l"):
        med_key = f"worker_starts_per_pr_{size}_median"
        n_key = f"worker_starts_per_pr_{size}_n"
        if med_key not in metrics and n_key not in metrics:
            continue
        med, n = _extract_metric_pair(metrics, med_key, n_key)
        if med is not None and n > 0:
            weighted_sum += med * n
            total_n += n
    if total_n == 0:
        return None, 0
    return weighted_sum / total_n, total_n


def _extract_tier0_audit(snapshot: dict, metrics: dict) -> tuple[float | None, int]:
    tier0 = snapshot.get("tier0_audit")
    if tier0 is not None:
        if not isinstance(tier0, dict):
            raise ValueError("tier0_audit must be an object")
        if "passed" in tier0 or "failed" in tier0:
            passed = _parse_int(tier0.get("passed", 0), "tier0_audit.passed")
            failed = _parse_int(tier0.get("failed", 0), "tier0_audit.failed")
            total = passed + failed
            if total == 0:
                return None, 0
            return failed / total, total
        return _extract_metric_pair(tier0, "fail_rate", "n", max_value=1.0)
    return _extract_metric_pair(metrics, "tier0_audit_fail_rate", "tier0_audit_fail_rate_n", max_value=1.0)


def _parse_family_entry(family: str, entry: object, ctx: str) -> tuple[float | None, int]:
    if not isinstance(entry, dict):
        raise ValueError(f"{ctx}.{family} must be an object")
    if "passed" in entry or "total" in entry:
        passed = _parse_int(entry.get("passed", 0), f"{ctx}.{family}.passed")
        total = _parse_int(entry.get("total", 0), f"{ctx}.{family}.total")
        if passed > total:
            raise ValueError(f"{ctx}.{family}.passed ({passed}) cannot exceed total ({total})")
        if total == 0:
            return None, 0
        return passed / total, total
    raw_n = entry.get("n")
    n = 0 if raw_n is None else _parse_int(raw_n, f"{ctx}.{family}.n")
    rate = _parse_float(entry.get("rate"), f"{ctx}.{family}.rate", max_value=1.0)
    if n == 0 or rate is None:
        return None, n
    return rate, n


def parse_verdict_rate_string(raw: object, field: str = "first_pass_verdict_rate") -> dict[str, tuple[float | None, int]]:
    """Parse team-audit-metrics.ts first_pass_verdict_rate into {family: (rate, n)}."""
    if raw is None:
        return {}
    if not isinstance(raw, str):
        raise ValueError(f"{field} must be a string, got {type(raw).__name__}")
    text = raw.strip()
    if not text or text.lower() == "unknown":
        return {}

    buckets: dict[str, list[float]] = {}
    for item in text.split(","):
        match = VERDICT_ITEM_RE.match(item)
        if not match:
            raise ValueError(f"invalid {field} entry: {item!r}")
        agent, model, raw_rate, raw_n = match.groups()
        rate = _parse_float(raw_rate, f"{field} ({agent}/{model})", max_value=1.0)
        n = _parse_int(raw_n, f"{field} n ({agent}/{model})")
        if rate is None or n == 0:
            continue
        fam = _family_for(agent, model)
        acc = buckets.setdefault(fam, [0.0, 0.0])
        acc[0] += rate * n
        acc[1] += n
    return {fam: (acc[0] / acc[1], int(acc[1])) for fam, acc in buckets.items() if acc[1] > 0}


def _extract_verdict_maps(snapshot: dict, metrics: dict) -> tuple[dict[str, tuple[float | None, int]], dict[str, tuple[float | None, int]]]:
    mv = snapshot.get("model_family_verdicts")
    if mv is not None:
        if not isinstance(mv, dict):
            raise ValueError("model_family_verdicts must be an object")
        raw_cur = mv.get("current") or {}
        raw_base = mv.get("baseline_28d") or {}
        if not isinstance(raw_cur, dict):
            raise ValueError("model_family_verdicts.current must be an object")
        if not isinstance(raw_base, dict):
            raise ValueError("model_family_verdicts.baseline_28d must be an object")
        current = {fam: _parse_family_entry(fam, entry, "model_family_verdicts.current") for fam, entry in raw_cur.items()}
        baseline = {fam: _parse_family_entry(fam, entry, "model_family_verdicts.baseline_28d") for fam, entry in raw_base.items()}
        return current, baseline

    current = parse_verdict_rate_string(metrics.get("first_pass_verdict_rate"), "metrics.first_pass_verdict_rate")
    baseline_metrics = snapshot.get("baseline_metrics_28d")
    if baseline_metrics is None:
        return current, {}
    if not isinstance(baseline_metrics, dict):
        raise ValueError("baseline_metrics_28d must be an object")
    baseline = parse_verdict_rate_string(
        baseline_metrics.get("first_pass_verdict_rate"),
        "baseline_metrics_28d.first_pass_verdict_rate",
    )
    return current, baseline


def _format_value(value: float, is_percent: bool) -> str:
    return f"{value * 100:.1f}%" if is_percent else f"{value:.2f}"


def _evaluate_upper_bound_slo(
    slo_id: str,
    value: float | None,
    n: int,
    threshold: float,
    *,
    is_percent: bool,
    min_n: int = MIN_SLO_SAMPLES,
) -> dict:
    thresh_label = _format_value(threshold, is_percent)
    if value is None or n < min_n:
        return {
            "id": slo_id,
            "routing": ROUTING_AUTO_FILE,
            "status": STATUS_INSUFFICIENT,
            "value": value,
            "threshold": threshold,
            "comparator": ">",
            "n": n,
            "min_n": min_n,
            "detail": f"insufficient samples (n={n}, need >= {min_n}, threshold <= {thresh_label})",
        }
    breached = value > threshold
    val_label = _format_value(value, is_percent)
    op = ">" if breached else "<="
    return {
        "id": slo_id,
        "routing": ROUTING_AUTO_FILE,
        "status": STATUS_BREACH if breached else STATUS_PASS,
        "value": round(value, 6),
        "threshold": threshold,
        "comparator": ">",
        "n": n,
        "min_n": min_n,
        "detail": f"{val_label} {op} {thresh_label} (n={n})",
    }


def _evaluate_model_verdict_drop(
    current: dict[str, tuple[float | None, int]],
    baseline: dict[str, tuple[float | None, int]],
    *,
    min_drop: float = MODEL_FAMILY_VERDICT_DROP_MIN,
    min_n: int = MIN_VERDICT_DROP_SAMPLES,
) -> tuple[dict, list[dict]]:
    families_out: list[dict] = []
    digest_findings: list[dict] = []
    any_evaluated = False
    any_breach = False

    for fam in sorted(set(current) | set(baseline)):
        cur_rate, cur_n = current.get(fam, (None, 0))
        base_rate, base_n = baseline.get(fam, (None, 0))
        if cur_rate is None or cur_n < min_n:
            families_out.append({
                "family": fam,
                "status": STATUS_INSUFFICIENT,
                "current_rate": round(cur_rate, 6) if cur_rate is not None else None,
                "current_n": cur_n,
                "baseline_rate": round(base_rate, 6) if base_rate is not None else None,
                "baseline_n": base_n,
                "drop": None,
                "reason": "insufficient_current_samples",
            })
            continue
        if base_rate is None or base_n < min_n:
            families_out.append({
                "family": fam,
                "status": STATUS_INSUFFICIENT,
                "current_rate": round(cur_rate, 6),
                "current_n": cur_n,
                "baseline_rate": round(base_rate, 6) if base_rate is not None else None,
                "baseline_n": base_n,
                "drop": None,
                "reason": "insufficient_baseline_samples",
            })
            continue

        any_evaluated = True
        drop = base_rate - cur_rate
        breached = (drop + DROP_EPSILON) >= min_drop
        row = {
            "family": fam,
            "status": STATUS_BREACH if breached else STATUS_PASS,
            "current_rate": round(cur_rate, 6),
            "current_n": cur_n,
            "baseline_rate": round(base_rate, 6),
            "baseline_n": base_n,
            "drop": round(drop, 6),
        }
        families_out.append(row)
        if breached:
            any_breach = True
            summary = (
                f"model_family_verdict_drop ({fam}): dropped {drop * 100:.1f} pp "
                f"({base_rate * 100:.1f}% -> {cur_rate * 100:.1f}%, "
                f"n={cur_n} vs baseline n={base_n})"
            )
            digest_findings.append({
                "slo": "model_family_verdict_drop",
                "routing": ROUTING_DIGEST_ONLY,
                "family": fam,
                "current_rate": row["current_rate"],
                "current_n": cur_n,
                "baseline_rate": row["baseline_rate"],
                "baseline_n": base_n,
                "drop": row["drop"],
                "summary": summary,
            })

    if any_breach:
        status = STATUS_BREACH
        detail = "; ".join(f["summary"] for f in digest_findings)
    elif any_evaluated:
        status = STATUS_PASS
        evaluated = sum(1 for row in families_out if row["status"] == STATUS_PASS)
        detail = f"{evaluated} model famil{'y' if evaluated == 1 else 'ies'} within {min_drop * 100:.0f} pp of 28d baseline"
    else:
        status = STATUS_INSUFFICIENT
        detail = f"insufficient samples (need current and 28d baseline n >= {min_n})"

    slo = {
        "id": "model_family_verdict_drop",
        "routing": ROUTING_DIGEST_ONLY,
        "status": status,
        "threshold": min_drop,
        "comparator": ">=",
        "min_n": min_n,
        "families": families_out,
        "detail": detail,
    }
    return slo, digest_findings


def evaluate_snapshot(snapshot: dict, *, now: dt.datetime | None = None) -> dict:
    if not isinstance(snapshot, dict):
        raise ValueError("snapshot root must be a JSON object")
    metrics = snapshot.get("metrics") or {}
    if not isinstance(metrics, dict):
        raise ValueError("metrics must be a JSON object")

    checked_at = snapshot.get("checked_at")
    if not checked_at:
        stamp = now or dt.datetime.now(dt.timezone.utc)
        checked_at = stamp.strftime("%Y-%m-%dT%H:%M:%SZ")
    repo = snapshot.get("repo") or ""

    fpc_val, fpc_n = _extract_metric_pair(
        metrics, "first_pass_checks_fail_rate", "first_pass_checks_fail_rate_n", max_value=1.0
    )
    roh_val, roh_n = _extract_metric_pair(
        metrics, "reopened_or_hotfix_rate", "reopened_or_hotfix_rate_n", max_value=1.0
    )
    ws_val, ws_n = _extract_worker_starts(metrics)
    t0_val, t0_n = _extract_tier0_audit(snapshot, metrics)
    cur_verdicts, base_verdicts = _extract_verdict_maps(snapshot, metrics)

    slos = [
        _evaluate_upper_bound_slo(
            "first_pass_checks_fail_rate", fpc_val, fpc_n, FIRST_PASS_CHECKS_FAIL_RATE_MAX, is_percent=True
        ),
        _evaluate_upper_bound_slo(
            "reopened_or_hotfix_rate", roh_val, roh_n, REOPENED_OR_HOTFIX_RATE_MAX, is_percent=True
        ),
        _evaluate_upper_bound_slo(
            "worker_starts_per_pr", ws_val, ws_n, WORKER_STARTS_PER_PR_MAX, is_percent=False
        ),
        _evaluate_upper_bound_slo(
            "tier0_audit_fail_rate", t0_val, t0_n, TIER0_AUDIT_FAIL_RATE_MAX, is_percent=True
        ),
    ]
    verdict_slo, digest_only = _evaluate_model_verdict_drop(cur_verdicts, base_verdicts)
    slos.append(verdict_slo)

    auto_file = [
        {
            "slo": slo["id"],
            "routing": ROUTING_AUTO_FILE,
            "value": slo["value"],
            "threshold": slo["threshold"],
            "n": slo["n"],
            "summary": f"{slo['id']}: {slo['detail']}",
        }
        for slo in slos
        if slo["routing"] == ROUTING_AUTO_FILE and slo["status"] == STATUS_BREACH
    ]

    ok = len(auto_file) == 0
    return {
        "checked_at": checked_at,
        "repo": repo,
        "ok": ok,
        "exit_code": 0 if ok else 1,
        "slos": slos,
        "auto_file": auto_file,
        "digest_only": digest_only,
    }


def format_human(report: dict) -> str:
    label = report["checked_at"]
    if report.get("repo"):
        label = f"{label}, {report['repo']}"
    lines = [f"Quality SLO ({label}): {'PASS' if report['ok'] else 'BREACH'}"]
    for slo in report["slos"]:
        lines.append(f"  [{slo['status']}] {slo['id']} ({slo['routing']}): {slo['detail']}")

    lines.append(f"AUTO-FILE findings ({len(report['auto_file'])}):")
    if report["auto_file"]:
        for item in report["auto_file"]:
            lines.append(f"  - {item['summary']}")
    else:
        lines.append("  (none)")

    lines.append(f"DIGEST-ONLY findings ({len(report['digest_only'])}):")
    if report["digest_only"]:
        for item in report["digest_only"]:
            lines.append(f"  - {item['summary']}")
    else:
        lines.append("  (none)")
    return "\n".join(lines)


def _load_snapshot(path: str) -> dict:
    try:
        raw = pathlib.Path(path).read_text(encoding="utf-8")
    except OSError as exc:
        raise ValueError(f"cannot read snapshot {path}: {exc}") from exc
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise ValueError(f"invalid JSON in snapshot {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise ValueError(f"snapshot {path} must contain a JSON object")
    return data


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Check quality, rework, and per-model-family verdict SLOs.")
    parser.add_argument("--snapshot", required=True, help="Path to offline JSON snapshot fixture.")
    parser.add_argument("--json", action="store_true", dest="json_only", help="Print JSON output only.")
    parser.add_argument("--now", default="", help="Override current UTC timestamp (ISO 8601).")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    now = None
    if args.now:
        try:
            now = _parse_ts(args.now)
        except ValueError as exc:
            print(f"check-quality-slo: invalid --now timestamp: {exc}", file=sys.stderr)
            return 2
    try:
        snapshot = _load_snapshot(args.snapshot)
        report = evaluate_snapshot(snapshot, now=now)
    except ValueError as exc:
        print(f"check-quality-slo: {exc}", file=sys.stderr)
        return 2

    if args.json_only:
        print(json.dumps(report, indent=2))
    else:
        print(format_human(report))
    return report["exit_code"]


if __name__ == "__main__":
    raise SystemExit(main())
