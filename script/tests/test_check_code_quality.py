#!/usr/bin/env python3
"""Offline unit and CLI tests for script/check-code-quality.py (#2776)."""
from __future__ import annotations

import json
import pathlib
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "script" / "check-code-quality.py"


def _git(cwd: pathlib.Path, *args: str) -> None:
    subprocess.run(
        ["git", "-C", str(cwd), *args],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def _init_fixture_repo(root: pathlib.Path, files: dict[str, str], ratchets: dict | str | None = None) -> None:
    _git(root, "init", "-q")
    _git(root, "config", "user.email", "test@example.com")
    _git(root, "config", "user.name", "Test User")
    for rel, content in files.items():
        target = root / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    if ratchets is not None:
        rpath = root / ".agents" / "quality-ratchets.json"
        rpath.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(ratchets, str):
            rpath.write_text(ratchets, encoding="utf-8")
        else:
            rpath.write_text(json.dumps(ratchets), encoding="utf-8")
    _git(root, "add", "-A")


def _run_cli(
    repo_root: pathlib.Path,
    *extra_args: str,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--repo-root", str(repo_root), *extra_args],
        capture_output=True,
        text=True,
        check=False,
    )


def _zero_ceilings() -> dict:
    return {
        "schema_version": 1,
        "ceilings": {
            "console_log_count": 0,
            "empty_catch_count": 0,
            "suppression_debt_count": 0,
            "unbounded_find_many_count": 0,
            "loop_await_query_count": 0,
            "god_files_gt_600": 0,
            "god_functions_gt_120": 0,
        },
    }


class CheckCodeQualityTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_clean_repo_passes_zero_ratchets(self) -> None:
        _init_fixture_repo(
            self.root,
            {
                "src/service.ts": (
                    "export async function listUsers(prisma: any) {\n"
                    "  try {\n"
                    "    // console.log('commented out')\n"
                    "    const msg = 'console.log(in string) @ts-ignore eslint-disable';\n"
                    "    console.info(msg);\n"
                    "    return await prisma.user.findMany({ where: { active: true }, take: 25 });\n"
                    "  } catch (err) {\n"
                    "    throw new Error(String(err));\n"
                    "  }\n"
                    "}\n"
                ),
                "scripts/helper.py": (
                    "def run():\n"
                    "    msg = 'shellcheck disable=SC2086'\n"
                    "    try:\n"
                    "        return len(msg)\n"
                    "    except ValueError as exc:\n"
                    "        raise RuntimeError(msg) from exc\n"
                ),
            },
            ratchets=_zero_ceilings(),
        )
        proc = _run_cli(self.root, "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        self.assertEqual(proc.stderr, "")
        data = json.loads(proc.stdout)
        self.assertEqual(data["files_scanned"], 2)
        self.assertEqual(data["breach_count"], 0)
        for metric, val in data["metrics"].items():
            if metric.endswith(("_seconds", "_kb")):
                self.assertIsNone(val)
            else:
                self.assertEqual(val, 0, f"unexpected count for {metric}")

    def test_bad_code_patterns_and_offender_cap(self) -> None:
        many_logs = "\n".join(f"console.log('line {i}');" for i in range(15)) + "\n"
        _init_fixture_repo(
            self.root,
            {
                "src/logs.ts": many_logs,
                "src/catches.ts": (
                    "function a() {\n"
                    "  try { work(); } catch (e) {}\n"
                    "  try { work(); } catch { /* swallowed */ }\n"
                    "}\n"
                ),
                "src/catches.kt": "fun run() { try { go() } catch (e: Exception) {} }\n",
                "src/catches.swift": "func run() { do { try go() } catch {} }\n",
                "src/catches.py": (
                    "def a():\n"
                    "    try:\n"
                    "        x()\n"
                    "    except:\n"
                    "        pass\n"
                    "    try:\n"
                    "        y()\n"
                    "    except ValueError:\n"
                    "        ...\n"
                ),
                "src/suppressions.ts": (
                    "// @ts-ignore\n"
                    "// @ts-expect-error legacy\n"
                    "/* eslint-disable no-console */\n"
                    "// biome-ignore lint/suspicious/noExplicitAny: legacy\n"
                    "export const x = 1;\n"
                ),
                "scripts/lint.sh": (
                    "#!/usr/bin/env bash\n"
                    "# shellcheck disable=SC2086\n"
                    "echo ok\n"
                ),
            },
            ratchets=_zero_ceilings(),
        )
        proc = _run_cli(self.root, "--json")
        self.assertEqual(proc.returncode, 1)
        data = json.loads(proc.stdout)
        self.assertEqual(data["metrics"]["console_log_count"], 15)
        self.assertEqual(data["metrics"]["empty_catch_count"], 6)
        self.assertEqual(data["metrics"]["suppression_debt_count"], 5)
        by_metric = {f["metric"]: f for f in data["findings"]}
        self.assertEqual(by_metric["console_log_count"]["routing"], "auto_file")
        self.assertEqual(len(by_metric["console_log_count"]["offenders"]), 10)
        self.assertEqual(by_metric["empty_catch_count"]["routing"], "auto_file")
        self.assertEqual(by_metric["suppression_debt_count"]["routing"], "auto_file")

    def test_unbounded_find_many_detection(self) -> None:
        _init_fixture_repo(
            self.root,
            {
                "src/repo.ts": (
                    "export async function queries(prisma: any, lastId: string) {\n"
                    "  const a = await prisma.user.findMany();\n"
                    "  const b = await prisma.user.findMany({ where: { active: true } });\n"
                    "  const c = await prisma.user.findMany({\n"
                    "    where: { active: true },\n"
                    "    include: { posts: { take: 5 } },\n"
                    "  });\n"
                    "  const d = await prisma.user.findMany({ where: { active: true }, take: 20 });\n"
                    "  const e = await prisma.user.findMany({\n"
                    "    cursor: { id: lastId },\n"
                    "    where: { active: true },\n"
                    "  });\n"
                    "  const f = await prisma.user.findMany({ take: 10 });\n"
                    "  return { a, b, c, d, e, f };\n"
                    "}\n"
                ),
            },
            ratchets=_zero_ceilings(),
        )
        proc = _run_cli(self.root, "--json")
        self.assertEqual(proc.returncode, 1)
        data = json.loads(proc.stdout)
        self.assertEqual(data["metrics"]["unbounded_find_many_count"], 3)
        by_metric = {f["metric"]: f for f in data["findings"]}
        locs = [o["location"] for o in by_metric["unbounded_find_many_count"]["offenders"]]
        self.assertEqual(locs, ["src/repo.ts:2", "src/repo.ts:3", "src/repo.ts:4"])

    def test_loop_await_query_detection(self) -> None:
        _init_fixture_repo(
            self.root,
            {
                "src/nplus1.ts": (
                    "export async function load(prisma: any, db: any, client: any, ids: string[]) {\n"
                    "  for (const id of ids) {\n"
                    "    await prisma.user.findUnique({ where: { id } });\n"
                    "    await fetch('/api/' + id);\n"
                    "    await client.get('/http/' + id);\n"
                    "  }\n"
                    "  let i = 0;\n"
                    "  while (i < ids.length) {\n"
                    "    await db.query('SELECT 1');\n"
                    "    i++;\n"
                    "  }\n"
                    "  await Promise.all(ids.map(async (id) => {\n"
                    "    return await prisma.order.findFirst({ where: { id } });\n"
                    "  }));\n"
                    "  for (const id of ids) {\n"
                    "    await prisma.$queryRaw`SELECT ${id}`;\n"
                    "  }\n"
                    "}\n"
                ),
                "src/nplus1.py": (
                    "async def load_py(db, ids):\n"
                    "    for item_id in ids:\n"
                    "        await db.execute('SELECT 1', item_id)\n"
                    "    for item_id in ids:\n"
                    "        async def inner():\n"
                    "            await db.execute('SELECT 2')\n"
                    "        return inner\n"
                ),
            },
            ratchets=_zero_ceilings(),
        )
        proc = _run_cli(self.root, "--json")
        self.assertEqual(proc.returncode, 1)
        data = json.loads(proc.stdout)
        self.assertEqual(data["metrics"]["loop_await_query_count"], 5)
        by_metric = {f["metric"]: f for f in data["findings"]}
        locs = [o["location"] for o in by_metric["loop_await_query_count"]["offenders"]]
        self.assertEqual(
            locs,
            [
                "src/nplus1.py:3",
                "src/nplus1.ts:13",
                "src/nplus1.ts:16",
                "src/nplus1.ts:3",
                "src/nplus1.ts:9",
            ],
        )

    def test_ignored_vendor_generated_and_test_paths(self) -> None:
        bad_ts = "console.log('bad');\ntry {} catch (e) {}\n// @ts-ignore\nprisma.u.findMany();\n"
        huge = "export const x = 1;\n" * 650
        _init_fixture_repo(
            self.root,
            {
                "node_modules/pkg/index.js": bad_ts + huge,
                "vendor/lib/foo.ts": bad_ts,
                "dist/bundle.js": bad_ts,
                "src/generated/client.ts": bad_ts + huge,
                "src/__tests__/foo.ts": bad_ts,
                "tests/sample.py": "def x():\n    try:\n        pass\n    except:\n        pass\n",
                "e2e/flow.ts": bad_ts,
                "src/foo.test.ts": bad_ts,
                "src/foo.spec.tsx": bad_ts,
                "src/test_foo.py": "def x():\n    try:\n        pass\n    except:\n        pass\n",
                "src/types.d.ts": bad_ts,
                "src/app.min.js": bad_ts,
                "src/clean.ts": "export const ok = 42;\n",
            },
            ratchets=_zero_ceilings(),
        )
        proc = _run_cli(self.root, "--json")
        self.assertEqual(proc.returncode, 0, proc.stdout)
        data = json.loads(proc.stdout)
        self.assertEqual(data["files_scanned"], 1)
        self.assertEqual(data["breach_count"], 0)

    def test_god_file_and_god_function_detection_and_boundaries(self) -> None:
        exact_600 = "export const a = 1;\n" * 600
        over_601 = "export const b = 1;\n" * 601

        exact_120_py = "def ok_fn():\n" + "".join(f"    x = {i}\n" for i in range(119))
        over_121_py = "def big_fn():\n" + "".join(f"    x = {i}\n" for i in range(120))
        over_121_ts = "export function bigTs() {\n" + "".join(f"  const v{i} = {i};\n" for i in range(119)) + "}\n"
        over_121_sh = "big_sh() {\n" + "".join(f"  echo {i}\n" for i in range(119)) + "}\n"
        over_121_swift = "func bigSwift() {\n" + "".join(f"  let v{i} = {i}\n" for i in range(119)) + "}\n"
        over_121_kt = "fun bigKt() {\n" + "".join(f"  val v{i} = {i}\n" for i in range(119)) + "}\n"

        _init_fixture_repo(
            self.root,
            {
                "src/exact600.ts": exact_600,
                "src/over601.ts": over_601,
                "src/exact120.py": exact_120_py,
                "src/over121.py": over_121_py,
                "src/over121.ts": over_121_ts,
                "src/over121.sh": over_121_sh,
                "src/over121.swift": over_121_swift,
                "src/over121.kt": over_121_kt,
            },
            ratchets=_zero_ceilings(),
        )
        proc = _run_cli(self.root, "--json")
        self.assertEqual(proc.returncode, 1)
        data = json.loads(proc.stdout)
        self.assertEqual(data["metrics"]["god_files_gt_600"], 1)
        self.assertEqual(data["metrics"]["god_functions_gt_120"], 5)
        by_metric = {f["metric"]: f for f in data["findings"]}
        self.assertEqual(by_metric["god_files_gt_600"]["routing"], "auto_file")
        self.assertEqual(by_metric["god_files_gt_600"]["offenders"][0]["location"], "src/over601.ts:1")
        self.assertEqual(by_metric["god_functions_gt_120"]["routing"], "digest_only")
        self.assertEqual(len(data["design_advisories"]), 1)
        self.assertEqual(data["design_advisories"][0]["affected_files"], 5)

    def test_timings_json_derived_and_breach(self) -> None:
        ratchets = _zero_ceilings()
        ratchets["ceilings"].update({
            "slowest_test_file_seconds": 30.0,
            "test_suite_p95_seconds": 25.0,
            "build_duration_seconds": 60.0,
            "max_route_bundle_kb": 200.0,
        })
        _init_fixture_repo(self.root, {"src/ok.ts": "export const ok = 1;\n"}, ratchets=ratchets)
        timings_path = self.root / "timings.json"
        timings_path.write_text(
            json.dumps({
                "test_files": [
                    {"path": "tests/a.test.ts", "seconds": 5.0},
                    {"path": "tests/b.test.ts", "seconds": 10.0},
                    {"path": "tests/c.test.ts", "seconds": 42.5},
                ],
                "build_duration_seconds": 75.2,
                "build_label": "next build",
                "routes": {
                    "/": 120.0,
                    "/checkout": 245.5,
                },
            }),
            encoding="utf-8",
        )
        proc = _run_cli(self.root, "--timings-json", str(timings_path), "--json")
        self.assertEqual(proc.returncode, 1)
        data = json.loads(proc.stdout)
        self.assertEqual(data["metrics"]["slowest_test_file_seconds"], 42.5)
        self.assertEqual(data["metrics"]["test_suite_p95_seconds"], 42.5)
        self.assertEqual(data["metrics"]["build_duration_seconds"], 75.2)
        self.assertEqual(data["metrics"]["max_route_bundle_kb"], 245.5)
        by_metric = {f["metric"]: f for f in data["findings"]}
        self.assertEqual(by_metric["slowest_test_file_seconds"]["offenders"][0]["location"], "tests/c.test.ts")
        self.assertEqual(by_metric["max_route_bundle_kb"]["offenders"][0]["location"], "/checkout")

    def test_timings_json_invalid_fails_closed(self) -> None:
        _init_fixture_repo(self.root, {"src/ok.ts": "export const ok = 1;\n"}, ratchets=_zero_ceilings())
        bad_timings = self.root / "bad.json"
        bad_timings.write_text(json.dumps({"build_duration_seconds": -5}), encoding="utf-8")
        proc = _run_cli(self.root, "--timings-json", str(bad_timings), "--json")
        self.assertEqual(proc.returncode, 2)

        missing_timings = self.root / "missing.json"
        proc_missing = _run_cli(self.root, "--timings-json", str(missing_timings), "--json")
        self.assertEqual(proc_missing.returncode, 2)

    def test_missing_and_malformed_ratchets_fail_closed(self) -> None:
        _init_fixture_repo(self.root, {"src/ok.ts": "export const ok = 1;\n"}, ratchets=None)
        proc = _run_cli(self.root, "--json")
        self.assertEqual(proc.returncode, 2)

        proc_report = _run_cli(self.root, "--report-only", "--json")
        self.assertEqual(proc_report.returncode, 0)
        self.assertEqual(json.loads(proc_report.stdout)["ratchets_status"], "missing_report_only")

        malformed_cases = [
            "{not valid json",
            json.dumps([]),
            json.dumps({"schema_version": 2, "ceilings": {}}),
            json.dumps({"schema_version": 1}),
            json.dumps({"schema_version": 1, "ceilings": {"unknown_metric": 0}}),
            json.dumps({"schema_version": 1, "ceilings": {"console_log_count": -1}}),
            json.dumps({"schema_version": 1, "ceilings": {"console_log_count": True}}),
            json.dumps({"schema_version": 1, "ceilings": {"console_log_count": 1.5}}),
        ]
        rpath = self.root / ".agents" / "quality-ratchets.json"
        rpath.parent.mkdir(parents=True, exist_ok=True)
        for case in malformed_cases:
            rpath.write_text(case, encoding="utf-8")
            proc_bad = _run_cli(self.root, "--json")
            self.assertEqual(proc_bad.returncode, 2, f"expected exit 2 for ratchet {case!r}")
            proc_bad_ro = _run_cli(self.root, "--report-only", "--json")
            self.assertEqual(proc_bad_ro.returncode, 2, f"expected exit 2 in report-only for {case!r}")

    def test_propose_tighten_monotonicity(self) -> None:
        ratchets = {
            "schema_version": 1,
            "ceilings": {
                "console_log_count": 10,     # measured 8 -> 20% drop -> tighten to 8
                "empty_catch_count": 10,     # measured 9 -> 10% drop -> keep 10
                "suppression_debt_count": 1, # measured 2 -> breach -> NEVER loosen, keep 1
                "unbounded_find_many_count": 0, # measured 0 -> keep 0
                "build_duration_seconds": 100.0, # measured 85.0 -> exact 15% drop -> tighten to 85.0
                "max_route_bundle_kb": 200.0,    # unmeasured -> keep 200.0
            },
        }
        src = (
            "".join(f"console.log({i});\n" for i in range(8))
            + "".join(f"try {{ a{i}(); }} catch (e) {{}}\n" for i in range(9))
            + "// @ts-ignore\n// @ts-ignore\n"
        )
        _init_fixture_repo(self.root, {"src/app.ts": src}, ratchets=ratchets)
        timings = self.root / "timings.json"
        timings.write_text(json.dumps({"build_duration_seconds": 85.0}), encoding="utf-8")

        proc = _run_cli(self.root, "--timings-json", str(timings), "--propose-tighten", "--json")
        # Breach on suppression_debt_count still exits 1.
        self.assertEqual(proc.returncode, 1)
        data = json.loads(proc.stdout)
        proposed = data["proposed_ceilings"]
        self.assertEqual(proposed["console_log_count"], 8)
        self.assertEqual(proposed["empty_catch_count"], 10)
        self.assertEqual(proposed["suppression_debt_count"], 1)
        self.assertEqual(proposed["unbounded_find_many_count"], 0)
        self.assertEqual(proposed["build_duration_seconds"], 85.0)
        self.assertEqual(proposed["max_route_bundle_kb"], 200.0)
        tightened_names = [t["metric"] for t in data["tightened"]]
        self.assertEqual(tightened_names, ["console_log_count", "build_duration_seconds"])

    def test_python_syntax_warning_suppressed_in_json_output(self) -> None:
        _init_fixture_repo(
            self.root,
            {"src/regex_old.py": "PATTERN = r'foo'\nOTHER = '\\]'\n"},
            ratchets=_zero_ceilings(),
        )
        proc = _run_cli(self.root, "--json")
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(proc.stderr, "")
        self.assertEqual(json.loads(proc.stdout)["breach_count"], 0)

    def test_non_git_directory_fails_closed(self) -> None:
        proc = _run_cli(self.root, "--report-only", "--json")
        self.assertEqual(proc.returncode, 2)

    def test_human_output_report_only_breach_and_custom_ratchets(self) -> None:
        _init_fixture_repo(
            self.root,
            {
                "src/arrow.ts": (
                    "export const bigArrow = async () => {\n"
                    + "".join(f"  const x{i} = {i};\n" for i in range(119))
                    + "};\n"
                    + "class Svc {\n"
                    + "  async bigMethod() {\n"
                    + "".join(f"    const y{i} = {i};\n" for i in range(119))
                    + "  }\n"
                    + "}\n"
                ),
                "src/loops.py": (
                    "async def run(db, items):\n"
                    "    while items:\n"
                    "        await db.query('SELECT 1')\n"
                    "    return [await db.fetch('SELECT 2') for _ in items]\n"
                ),
            },
            ratchets=_zero_ceilings(),
        )
        proc_ro = _run_cli(self.root, "--report-only", "--propose-tighten")
        self.assertEqual(proc_ro.returncode, 0, proc_ro.stderr)
        self.assertIn("Breaches (2 total: 1 auto_file, 1 digest_only):", proc_ro.stdout)
        self.assertIn("[auto_file] loop_await_query_count: 2 > 0", proc_ro.stdout)
        self.assertIn("[digest_only] god_functions_gt_120: 2 > 0", proc_ro.stdout)
        self.assertIn("Proposed tightened ceilings: none", proc_ro.stdout)

        custom_missing = self.root / "custom-missing.json"
        proc_missing = _run_cli(self.root, "--ratchets", str(custom_missing), "--json")
        self.assertEqual(proc_missing.returncode, 2)


if __name__ == "__main__":
    unittest.main()
