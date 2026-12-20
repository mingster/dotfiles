#!/usr/bin/env python3
"""Monotonic high-water mark ratchet checker and downward tightener (#2773).

Reads `.agents/ratchets.json` and enforces numeric high-water mark ceilings
using Python 3 stdlib only (no network or third-party imports).

Modes:
  --check            Compare measured metrics against ceilings.
                     When --metrics-json is omitted, measures all source="local"
                     metrics directly from --root and skips source="ci" metrics.
                     When --metrics-json is provided, evaluates the fixture
                     values strictly against the ratchet ceilings.
  --propose-tighten  Analyze a 14-day continuous history JSON (--history-json)
                     and propose tightened ceilings for metrics beaten by >= 20%
                     every day over the most recent 14 consecutive calendar days
                     (rounded safely up with 10% headroom above the 14-day max).
                     With --write, atomically updates the ratchets file without
                     ever loosening an existing ceiling.

Exit codes:
  0  all checked metrics pass (or proposals printed / written cleanly)
  1  one or more metrics breached their ceiling
  2  usage, missing/malformed JSON, schema, or measurement error (fail closed)
"""
from __future__ import annotations

import argparse
import datetime as dt
from decimal import Decimal, ROUND_CEILING
import json
import os
import pathlib
import sys
import tempfile
from typing import Any

DEFAULT_ROOT = pathlib.Path(__file__).resolve().parents[1]
DEFAULT_RATCHETS_REL = pathlib.Path(".agents") / "ratchets.json"
REQUIRED_WINDOW_DAYS = 14
BEAT_RATIO = Decimal("0.8")
HEADROOM_FACTOR = Decimal("1.1")


class RatchetError(RuntimeError):
    """Raised on invalid CLI usage, missing/malformed JSON, or bad measurements."""


def _is_valid_number(value: Any) -> bool:
    if isinstance(value, bool):
        return False
    if isinstance(value, Decimal):
        return value.is_finite() and value >= 0
    if isinstance(value, int):
        return value >= 0
    if isinstance(value, float):
        return Decimal(str(value)).is_finite() and value >= 0
    return False


def _to_decimal(value: Any, label: str) -> Decimal:
    if not _is_valid_number(value):
        raise RatchetError(f"{label}: expected finite non-negative number, got {value!r}")
    return value if isinstance(value, Decimal) else Decimal(str(value))


def _format_number(value: Decimal | int | float) -> str:
    if isinstance(value, int) and not isinstance(value, bool):
        return str(value)
    dec = value if isinstance(value, Decimal) else Decimal(str(value))
    if dec == dec.to_integral_value():
        return str(int(dec))
    return format(dec.normalize(), "f")


def load_strict_json(path: pathlib.Path, label: str) -> dict[str, Any]:
    """Read a JSON object while rejecting duplicate keys and non-finite constants."""
    try:
        raw = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise RatchetError(f"cannot read {label} {path}: {exc}") from exc

    def reject_constant(token: str) -> None:
        raise RatchetError(f"invalid {label} {path}: disallowed JSON constant {token}")

    def no_dup_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        obj: dict[str, Any] = {}
        for key, val in pairs:
            if key in obj:
                raise RatchetError(f"invalid {label} {path}: duplicate JSON key {key!r}")
            obj[key] = val
        return obj

    def parse_float(token: str) -> Decimal:
        dec = Decimal(token)
        if not dec.is_finite():
            raise RatchetError(f"invalid {label} {path}: non-finite number {token}")
        return dec

    try:
        data = json.loads(
            raw,
            parse_constant=reject_constant,
            parse_float=parse_float,
            object_pairs_hook=no_dup_pairs,
        )
    except RatchetError:
        raise
    except (ValueError, json.JSONDecodeError) as exc:
        raise RatchetError(f"invalid JSON in {label} {path}: {exc}") from exc

    if not isinstance(data, dict):
        raise RatchetError(f"invalid {label} {path}: expected top-level JSON object")
    return data


def load_ratchets(path: pathlib.Path) -> tuple[dict[str, Any], dict[str, dict[str, Any]]]:
    """Load and validate `.agents/ratchets.json`."""
    data = load_strict_json(path, "ratchets file")
    if data.get("version") != 1 or isinstance(data.get("version"), bool):
        raise RatchetError(f"invalid ratchets file {path}: version must be 1")
    ratchets = data.get("ratchets")
    if not isinstance(ratchets, dict) or not ratchets:
        raise RatchetError(f"invalid ratchets file {path}: ratchets must be a non-empty object")
    validated: dict[str, dict[str, Any]] = {}
    for name, entry in ratchets.items():
        if not isinstance(name, str) or not name.strip():
            raise RatchetError(f"invalid ratchets file {path}: metric name must be non-empty string")
        if not isinstance(entry, dict):
            raise RatchetError(f"invalid ratchets file {path}: entry {name!r} must be an object")
        if "ceiling" not in entry:
            raise RatchetError(f"invalid ratchets file {path}: entry {name!r} missing 'ceiling'")
        _to_decimal(entry["ceiling"], f"{path}:{name}.ceiling")
        source = entry.get("source")
        if source not in ("ci", "local"):
            raise RatchetError(f"invalid ratchets file {path}: entry {name!r} source must be 'ci' or 'local'")
        if source == "local":
            kind = entry.get("kind")
            if kind not in ("max_role_words", "max_agent_guide_bytes", "script_lines"):
                raise RatchetError(f"invalid ratchets file {path}: entry {name!r} has unknown local kind {kind!r}")
            if kind == "script_lines":
                rel = entry.get("path")
                if not isinstance(rel, str) or not rel.strip():
                    raise RatchetError(f"invalid ratchets file {path}: entry {name!r} requires non-empty 'path'")
        validated[name] = entry
    return data, validated


def measure_local_metric(root: pathlib.Path, name: str, entry: dict[str, Any]) -> Decimal:
    """Measure a local repository ratchet directly from disk."""
    kind = entry.get("kind")
    if kind == "max_role_words":
        role_dir = root / "templates" / "agent-team" / ".claude" / "agents"
        files = sorted(role_dir.glob("*.md"))
        if not files:
            raise RatchetError(f"local metric {name}: no role files under {role_dir}")
        max_words = 0
        for fp in files:
            try:
                words = len(fp.read_text(encoding="utf-8").split())
            except OSError as exc:
                raise RatchetError(f"local metric {name}: cannot read {fp}: {exc}") from exc
            if words > max_words:
                max_words = words
        return Decimal(max_words)

    if kind == "max_agent_guide_bytes":
        docs_dir = root / "templates" / "agent-team" / "docs" / "agents"
        claude_dir = root / "templates" / "agent-team" / ".claude"
        files = sorted(list(docs_dir.glob("*.md")) + list(claude_dir.rglob("*.md")))
        if not files:
            raise RatchetError(f"local metric {name}: no guide files under {root / 'templates' / 'agent-team'}")
        max_bytes = 0
        for fp in files:
            try:
                size = fp.stat().st_size
            except OSError as exc:
                raise RatchetError(f"local metric {name}: cannot stat {fp}: {exc}") from exc
            if size > max_bytes:
                max_bytes = size
        return Decimal(max_bytes)

    if kind == "script_lines":
        target = root / str(entry["path"])
        if not target.is_file():
            raise RatchetError(f"local metric {name}: missing script file {target}")
        try:
            content = target.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            raise RatchetError(f"local metric {name}: cannot read {target}: {exc}") from exc
        return Decimal(len(content.splitlines()))

    raise RatchetError(f"local metric {name}: unsupported kind {kind!r}")


def load_metrics_fixture(path: pathlib.Path) -> dict[str, Decimal]:
    """Load an offline metrics JSON fixture (`{"metrics": {...}}` or flat `{name: val}`)."""
    data = load_strict_json(path, "metrics JSON")
    if "metrics" in data:
        raw_metrics = data["metrics"]
        if not isinstance(raw_metrics, dict):
            raise RatchetError(f"invalid metrics JSON {path}: 'metrics' must be an object")
    else:
        raw_metrics = data
    if not raw_metrics:
        raise RatchetError(f"invalid metrics JSON {path}: no metrics provided")
    parsed: dict[str, Decimal] = {}
    for name, value in raw_metrics.items():
        if not isinstance(name, str) or not name.strip():
            raise RatchetError(f"invalid metrics JSON {path}: metric key must be non-empty string")
        parsed[name] = _to_decimal(value, f"{path}:{name}")
    return parsed


def _parse_sample_date(raw: dict[str, Any], label: str) -> dt.date:
    date_val = raw.get("date")
    if isinstance(date_val, str) and date_val.strip():
        try:
            return dt.date.fromisoformat(date_val.strip())
        except ValueError as exc:
            raise RatchetError(f"{label}: invalid date {date_val!r}") from exc
    ts_val = raw.get("timestamp")
    if isinstance(ts_val, str) and ts_val.strip():
        text = ts_val.strip()
        if text.endswith("Z"):
            text = text[:-1] + "+00:00"
        try:
            parsed = dt.datetime.fromisoformat(text)
        except ValueError as exc:
            raise RatchetError(f"{label}: invalid timestamp {ts_val!r}") from exc
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.astimezone(dt.timezone.utc).date()
    raise RatchetError(f"{label}: sample requires 'date' or 'timestamp'")


def load_history_json(path: pathlib.Path) -> dict[str, list[tuple[dt.date, Decimal]]]:
    """Load and validate a history JSON file (`{"metrics": {name: [{date, value}, ...]}}`)."""
    data = load_strict_json(path, "history JSON")
    raw_metrics = data.get("metrics")
    if not isinstance(raw_metrics, dict):
        raise RatchetError(f"invalid history JSON {path}: expected top-level 'metrics' object")
    history: dict[str, list[tuple[dt.date, Decimal]]] = {}
    for name, samples in raw_metrics.items():
        if not isinstance(name, str) or not name.strip():
            raise RatchetError(f"invalid history JSON {path}: metric name must be non-empty string")
        if not isinstance(samples, list):
            raise RatchetError(f"invalid history JSON {path}: history for {name!r} must be a list")
        parsed_samples: list[tuple[dt.date, Decimal]] = []
        for idx, item in enumerate(samples):
            label = f"{path}:{name}[{idx}]"
            if not isinstance(item, dict):
                raise RatchetError(f"{label}: sample must be an object")
            if "value" not in item:
                raise RatchetError(f"{label}: sample missing 'value'")
            day = _parse_sample_date(item, label)
            val = _to_decimal(item["value"], f"{label}.value")
            parsed_samples.append((day, val))
        history[name] = parsed_samples
    return history


def _round_safe_ceiling(max_14d: Decimal, current_ceiling: Any) -> int | Decimal:
    """Apply 10% headroom above max_14d and round safely upward."""
    raw = max_14d * HEADROOM_FACTOR
    if isinstance(current_ceiling, int) and not isinstance(current_ceiling, bool):
        return int(raw.to_integral_value(rounding=ROUND_CEILING))
    current_dec = _to_decimal(current_ceiling, "ceiling")
    if current_dec == current_dec.to_integral_value() and current_dec >= 10:
        return int(raw.to_integral_value(rounding=ROUND_CEILING))
    return raw.quantize(Decimal("0.01"), rounding=ROUND_CEILING)


def compute_tighten_proposals(
    ratchets: dict[str, dict[str, Any]],
    history: dict[str, list[tuple[dt.date, Decimal]]],
    *,
    window_days: int = REQUIRED_WINDOW_DAYS,
) -> list[dict[str, Any]]:
    """Return monotonic tighten proposals for metrics beaten by >= 20% over 14 continuous days."""
    proposals: list[dict[str, Any]] = []
    for name, entry in ratchets.items():
        samples = history.get(name)
        if not samples:
            continue
        latest_day = max(day for day, _ in samples)
        required_days = {latest_day - dt.timedelta(days=offset) for offset in range(window_days)}
        in_window = [(day, val) for day, val in samples if day in required_days]
        present_days = {day for day, _ in in_window}
        if len(present_days) < window_days:
            continue
        current_raw = entry["ceiling"]
        current = _to_decimal(current_raw, f"{name}.ceiling")
        if current <= 0:
            continue
        max_val = max(val for _, val in in_window)
        if max_val > current * BEAT_RATIO:
            continue
        proposed = _round_safe_ceiling(max_val, current_raw)
        proposed_dec = Decimal(proposed) if isinstance(proposed, int) else proposed
        if proposed_dec >= current:
            continue
        proposals.append({
            "name": name,
            "current": current,
            "proposed": proposed,
            "max_14d": max_val,
            "window_start": min(required_days).isoformat(),
            "window_end": latest_day.isoformat(),
        })
    return proposals


def _json_default(obj: Any) -> Any:
    if isinstance(obj, Decimal):
        if obj == obj.to_integral_value():
            return int(obj)
        return float(obj)
    raise TypeError(f"Object of type {type(obj).__name__} is not JSON serializable")


def write_ratchets_monotonic(
    path: pathlib.Path,
    original_data: dict[str, Any],
    proposals: list[dict[str, Any]],
) -> None:
    """Atomically write updated ceilings, refusing any loosening or deletion."""
    updated = json.loads(json.dumps(original_data, default=_json_default))
    orig_ratchets = original_data["ratchets"]
    new_ratchets = updated["ratchets"]

    for prop in proposals:
        name = prop["name"]
        if name not in orig_ratchets or name not in new_ratchets:
            raise RatchetError(f"refusing update for unknown metric {name!r}")
        old_ceiling = _to_decimal(orig_ratchets[name]["ceiling"], f"{name}.ceiling")
        new_val = prop["proposed"]
        new_ceiling = _to_decimal(new_val, f"{name}.proposed")
        if new_ceiling > old_ceiling:
            raise RatchetError(
                f"refusing to loosen {name}: {_format_number(old_ceiling)} -> {_format_number(new_ceiling)}"
            )
        new_ratchets[name]["ceiling"] = int(new_val) if isinstance(new_val, int) else float(new_val)

    for name, orig_entry in orig_ratchets.items():
        if name not in new_ratchets:
            raise RatchetError(f"refusing to remove existing metric {name!r}")
        old_c = _to_decimal(orig_entry["ceiling"], f"{name}.ceiling")
        new_c = _to_decimal(new_ratchets[name]["ceiling"], f"{name}.ceiling")
        if new_c > old_c:
            raise RatchetError(f"refusing to loosen {name}: {_format_number(old_c)} -> {_format_number(new_c)}")

    payload = json.dumps(updated, indent=2) + "\n"
    fd, tmp_name = tempfile.mkstemp(prefix=".ratchets.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(payload)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def run_check(
    root: pathlib.Path,
    ratchets: dict[str, dict[str, Any]],
    metrics_path: pathlib.Path | None,
) -> int:
    """Evaluate ratchets and print per-metric PASS/BREACH/SKIP lines."""
    fixture: dict[str, Decimal] | None = None
    if metrics_path is not None:
        fixture = load_metrics_fixture(metrics_path)

    checked = 0
    breached = 0
    skipped = 0
    for name, entry in ratchets.items():
        ceiling = _to_decimal(entry["ceiling"], f"{name}.ceiling")
        unit = str(entry.get("unit") or "").strip()
        unit_suffix = f" {unit}" if unit else ""

        if fixture is not None:
            if name not in fixture:
                skipped += 1
                continue
            measured = fixture[name]
        elif entry["source"] == "local":
            measured = measure_local_metric(root, name, entry)
        else:
            skipped += 1
            print(f"SKIP {name}: source=ci not measured offline (ceiling={_format_number(ceiling)}{unit_suffix})")
            continue

        checked += 1
        if measured > ceiling:
            breached += 1
            print(
                f"BREACH {name}: measured={_format_number(measured)} "
                f"ceiling={_format_number(ceiling)}{unit_suffix}"
            )
        else:
            print(
                f"PASS {name}: measured={_format_number(measured)} "
                f"ceiling={_format_number(ceiling)}{unit_suffix}"
            )

    if fixture is not None and checked == 0:
        raise RatchetError(f"metrics JSON {metrics_path} matched zero configured ratchets")

    if breached:
        print(f"check-ratchets: FAIL ({breached}/{checked} breached, {skipped} skipped)")
        return 1
    print(f"check-ratchets: PASS ({checked} checked, {skipped} skipped)")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Check monotonic ratchets and propose safe downward tightenings.",
    )
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="Check measured metrics against ratchet ceilings.")
    mode.add_argument(
        "--propose-tighten",
        action="store_true",
        help="Propose tightened ceilings from a 14-day continuous history JSON.",
    )
    parser.add_argument("--ratchets", type=pathlib.Path, default=None, help="Path to ratchets.json.")
    parser.add_argument("--root", type=pathlib.Path, default=DEFAULT_ROOT, help="Repository root for local metrics.")
    parser.add_argument("--metrics-json", type=pathlib.Path, default=None, help="Offline metrics JSON for --check.")
    parser.add_argument("--history-json", type=pathlib.Path, default=None, help="14-day history JSON for --propose-tighten.")
    parser.add_argument("--write", action="store_true", help="Atomically apply tightened ceilings with --propose-tighten.")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    ratchets_path = args.ratchets if args.ratchets is not None else (args.root / DEFAULT_RATCHETS_REL)

    if args.check:
        if args.history_json is not None or args.write:
            parser.error("--history-json and --write are only valid with --propose-tighten")
        try:
            _data, ratchets = load_ratchets(ratchets_path)
            return run_check(args.root, ratchets, args.metrics_json)
        except RatchetError as exc:
            print(f"check-ratchets: ERROR: {exc}", file=sys.stderr)
            return 2

    if args.metrics_json is not None:
        parser.error("--metrics-json is only valid with --check")
    if args.history_json is None:
        parser.error("--propose-tighten requires --history-json")

    try:
        data, ratchets = load_ratchets(ratchets_path)
        history = load_history_json(args.history_json)
        proposals = compute_tighten_proposals(ratchets, history)
        if not proposals:
            print("check-ratchets: no tighten proposals")
            return 0
        for prop in proposals:
            print(
                f"PROPOSE {prop['name']}: current={_format_number(prop['current'])} "
                f"proposed={_format_number(prop['proposed'])} "
                f"max_14d={_format_number(prop['max_14d'])} "
                f"window={prop['window_start']}..{prop['window_end']}"
            )
        if args.write:
            write_ratchets_monotonic(ratchets_path, data, proposals)
            print(f"check-ratchets: updated {len(proposals)} ceiling(s) in {ratchets_path}")
        return 0
    except RatchetError as exc:
        print(f"check-ratchets: ERROR: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
