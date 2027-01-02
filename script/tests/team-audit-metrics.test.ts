// Offline tests for script/team-audit-metrics.ts. No network, no gh.
import { expect, test } from "bun:test";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { commentDetectors, computeMetrics, countDispatches, median, parseDispatches, parseIssueBlockedBy, passTimes, percentile, sizeOf, toPr, type Data } from "../team-audit-metrics";

const dir = import.meta.dir;
const script = join(dir, "..", "team-audit-metrics.ts");
const fixture = join(dir, "fixtures", "team-audit-metrics.json");
const dispatchLog = join(dir, "fixtures", "team-audit-dispatches.tsv");
const dispatches = parseDispatches(readFileSync(dispatchLog, "utf8"));
const data = JSON.parse(readFileSync(fixture, "utf8")) as Data;

test("median handles empty, odd and even", () => {
  expect(median([])).toBeNull();
  expect(median([3, 1, 2])).toBe(2);
  expect(median([1, 2, 3, 4])).toBe(2.5);
  expect(percentile([20, 60, 120], 0.75)).toBe(120);
  expect(percentile([10, 30], 0.75)).toBe(30);
});

test("dispatch log keeps the earliest valid row per issue", () => {
  expect(dispatches.get(10)).toBe("2026-11-08T11:10:00Z");
  expect(dispatches.get(11)).toBe("2026-11-07T08:30:00Z");
  expect(dispatches.has(99)).toBe(false);
});

test("dispatch log filters by repo and still accepts legacy two column rows", () => {
  const tsv = [
    "issue\tdispatched_at\trepo",
    "10\t2026-11-08T11:10:00Z\tmingster/dotfiles",
    "10\t2026-11-01T00:00:00Z\tmingster/project-a",
    "12\t2026-11-02T00:00:00Z\tMingster/Project-A",
    "13\t2026-11-03T00:00:00Z",
  ].join("\n");
  const dot = parseDispatches(tsv, "mingster/dotfiles");
  expect(dot.get(10)).toBe("2026-11-08T11:10:00Z");
  expect(dot.has(12)).toBe(false);
  expect(dot.get(13)).toBe("2026-11-03T00:00:00Z");
  const pa = parseDispatches(tsv, "mingster/project-a");
  expect(pa.get(10)).toBe("2026-11-01T00:00:00Z");
  expect(pa.get(12)).toBe("2026-11-02T00:00:00Z");
  expect(parseDispatches(tsv).get(10)).toBe("2026-11-01T00:00:00Z");
});

test("dispatch log handles four-column rows with a blank repo column", () => {
  // Real dispatch log rows often have issue<TAB>at<TAB><blank><TAB>role when the repo was not recorded.
  const tsv = [
    "issue\tdispatched_at",
    "20\t2026-11-08T10:00:00Z\t\tfullstack-dev",
    "21\t2026-11-08T11:00:00Z\tmingster/dotfiles\tfullstack-dev",
    "22\t2026-11-08T12:00:00Z\tmingster/project-a\tfullstack-dev",
  ].join("\n");
  const dot = parseDispatches(tsv, "mingster/dotfiles");
  expect(dot.get(20)).toBe("2026-11-08T10:00:00Z"); // blank repo → included
  expect(dot.get(21)).toBe("2026-11-08T11:00:00Z"); // matching repo → included
  expect(dot.has(22)).toBe(false); // different repo → filtered
});

test("delivery metrics over the 7 day window", () => {
  const m = computeMetrics(data, 7, dispatches);
  expect(m.median_ticket_start_to_merge_minutes).toBe("150"); // 60 and 240 minutes
  expect(m.median_ticket_start_to_merge_minutes_n).toBe("2");
  expect(m.first_pass_checks_fail_rate).toBe("0.33");
  expect(m.first_pass_checks_fail_rate_n).toBe("3");
  expect(m.p0_filed_this_month).toBe("1");
  expect(m.p1_filed_this_month).toBe("2");
  expect(m.reopened_or_hotfix_rate).toBe("0.67");
  expect(m.reopened_or_hotfix_rate_n).toBe("3");
});

test("stage times run from dispatch to the first Checks result", () => {
  const m = computeMetrics(data, 7, dispatches);
  expect(m.stage_samples).toBe("3");
  expect(m.stage_samples_verified).toBe("2"); // the PR without a closing issue has no dispatch
  expect([m.median_stage_queue_minutes, m.p75_stage_queue_minutes, m.max_stage_queue_minutes]).toEqual(["20", "30", "30"]);
  expect([m.median_stage_build_minutes, m.p75_stage_build_minutes, m.max_stage_build_minutes]).toEqual(["60", "90", "90"]);
  expect(m.median_stage_build_minutes_n).toBe("2");
  expect([m.median_stage_merge_minutes, m.p75_stage_merge_minutes, m.max_stage_merge_minutes]).toEqual(["60", "120", "120"]);
  expect(m.median_stage_merge_minutes_n).toBe("3");
  expect(m.stage_merge_verified).toBe("2");
});

test("without a dispatch log build reads unknown", () => {
  const m = computeMetrics(data, 7);
  expect(m.median_stage_build_minutes).toBe("unknown");
  expect(m.stage_samples_verified).toBe("0");
});

test("GraphQL nodes map to the fixture shape", () => {
  const raw = JSON.parse(readFileSync(join(dir, "fixtures", "team-audit-graphql.json"), "utf8"));
  const prs = raw.data.search.nodes.filter((p: { number?: number }) => p.number).map(toPr);
  // The stage budget fields (#2244) are checked in their own tests; the fixture predates them.
  const base = prs.map(({ createdAt: _c, size: _s, reviewPassAt: _r, verdictPassAt: _v, ...rest }: Record<string, unknown>) => rest);
  expect(base).toEqual(data.prs);
});

test("missing data reads unknown, never zero", () => {
  const m = computeMetrics({ now: data.now, prs: [], issues: [] }, 7);
  expect(m.median_ticket_start_to_merge_minutes).toBe("unknown");
  expect(m.first_pass_checks_fail_rate).toBe("unknown");
  expect(m.first_pass_verdict_rate).toBe("unknown");
  expect(m.reopened_or_hotfix_rate).toBe("unknown");
  expect(m.median_stage_queue_minutes).toBe("unknown");
  expect(m.p0_filed_this_month).toBe("0");
});

test("first-pass Verdict rate is per builder agent and model", () => {
  const pr = (number: number, agent: string, model: string, firstVerdict: "PASS" | "PASS+NOTES" | "FAIL") => ({
    number,
    title: "t",
    mergedAt: "2026-11-08T12:00:00Z",
    labels: [],
    firstChecksConclusion: "success",
    closingIssue: null,
    builderAgent: agent,
    builderModel: model,
    firstVerdict,
  });
  const m = computeMetrics({
    now: data.now,
    prs: [
      pr(1, "cursor", "grok-4.7-high", "PASS"),
      pr(2, "cursor", "grok-4.7-high", "FAIL"),
      pr(3, "claude", "claude-opus-5-5", "PASS+NOTES"),
      { ...pr(4, "cursor", "grok-4.7-high", "PASS"), mergedAt: "2026-10-01T12:00:00Z" },
      { ...pr(5, "cursor", "grok-4.7-high", "PASS"), builderAgent: null, builderModel: null },
    ],
    issues: [],
  }, 7);
  expect(m.first_pass_verdict_rate).toBe(
    "agent=claude model=claude-opus-5-5:1/1,agent=cursor model=grok-4.7-high:0.5/2",
  );
});

function verdictRateForBody(body: string): string {
  const parsed = toPr({
    number: 868,
    title: "t",
    mergedAt: "2026-11-08T12:00:00Z",
    labels: { nodes: [] },
    commits: { nodes: [] },
    closingIssuesReferences: { nodes: [] },
    body,
    comments: {
      nodes: [{ createdAt: "2026-11-08T12:00:00Z", body: "Verdict: PASS head=" + "a".repeat(40) }],
    },
  });
  return computeMetrics({ now: data.now, prs: [parsed], issues: [] }, 7).first_pass_verdict_rate;
}

test("a quoted Builder format counts under the real Builder line", () => {
  const body = [
    "Builder source: a `Builder: agent=<a> model=<m>` line in the PR body.",
    "Builder: agent=cursor model=grok-4.7-high",
  ].join("\n");
  expect(verdictRateForBody(body)).toBe("agent=cursor model=grok-4.7-high:1/1");
});

test("the last line-start Builder line is the one that counts", () => {
  const body = [
    "Builder: agent=<a> model=<m>",
    "Builder: agent=cursor model=grok-4.7-high",
  ].join("\n");
  expect(verdictRateForBody(body)).toBe("agent=cursor model=grok-4.7-high:1/1");
});

test("a Builder format quoted only in a sentence is not a builder", () => {
  expect(verdictRateForBody("Builder source: a `Builder: agent=<a> model=<m>` line in the PR body.\n")).toBe("unknown");
});

test("toPr keeps the earliest Verdict and the Builder line", () => {
  const parsed = toPr({
    number: 8,
    title: "t",
    mergedAt: "2026-11-08T12:00:00Z",
    labels: { nodes: [] },
    commits: { nodes: [] },
    closingIssuesReferences: { nodes: [] },
    body: "Builder: agent=cursor model=grok-4.7-high\n",
    comments: { nodes: [
      { createdAt: "2026-11-08T13:00:00Z", body: "Verdict: PASS head=" + "a".repeat(40) + " verifier=ctx_v author=ctx_a" },
      { createdAt: "2026-11-08T12:00:00Z", body: "Verdict: FAIL head=" + "b".repeat(40) + " verifier=ctx_v author=ctx_a\n\n- [ ] fix it" },
    ] },
  });
  expect(parsed.builderAgent).toBe("cursor");
  expect(parsed.builderModel).toBe("grok-4.7-high");
  expect(parsed.firstVerdict).toBe("FAIL");
});

test("cli prints key=value lines from a fixture", () => {
  const r = Bun.spawnSync(["bun", script, "--fixture", fixture, "--dispatches", dispatchLog]);
  expect(r.exitCode).toBe(0);
  const out = r.stdout.toString();
  expect(out).toContain("first_pass_checks_fail_rate=0.33\n");
  expect(out).toContain("p1_filed_this_month=2\n");
  expect(out).toContain("median_stage_build_minutes=60\n");
});

test("cli --json prints an object", () => {
  const r = Bun.spawnSync(["bun", script, "--fixture", fixture, "--json"]);
  expect(JSON.parse(r.stdout.toString()).p0_filed_this_month).toBe("1");
});

test("cli without --repo or --fixture is a usage error", () => {
  const r = Bun.spawnSync(["bun", script]);
  expect(r.exitCode).toBe(2);
});

test("stage budget medians and the hit rate per size (#2244)", () => {
  const at = (m: number) => new Date(Date.parse("2026-11-30T00:00:00Z") + m * 60000).toISOString();
  const pr = (n: number, size: "S" | "M" | "L", total: number) => ({
    number: n, title: `t${n}`, labels: [], firstChecksConclusion: "success", closingIssue: null, size,
    createdAt: at(0), firstChecksAt: at(10), reviewPassAt: at(14), verdictPassAt: at(20), mergedAt: at(total),
  });
  const m = computeMetrics({ now: at(200), prs: [pr(1, "S", 25), pr(2, "S", 40), pr(3, "L", 50), pr(4, "M", 22)], issues: [] });
  expect(m.median_budget_build_minutes).toBe("10");
  expect(m.median_budget_review_minutes).toBe("4");
  expect(m.median_budget_verify_minutes).toBe("6");
  expect(m.median_budget_merge_minutes).toBe("12.5");
  expect(m.median_budget_total_minutes_n).toBe("4");
  expect(m.budget_hit_rate_S).toBe("0.5/2");
  expect(m.budget_hit_rate_M).toBe("1/1");
  expect(m.budget_hit_rate_L).toBe("1/1");
});

test("pass times take the Review PASS before the first Verdict PASS; no size label is M", () => {
  const c = (createdAt: string, body: string) => ({ createdAt, body });
  expect(passTimes([
    c("2026-11-30T00:05:00Z", "Review: PASS head=a model=x"),
    c("2026-11-30T00:09:00Z", "Verdict: FAIL head=a"),
    c("2026-11-30T00:20:00Z", "Review: PASS head=b model=x"),
    c("2026-11-30T00:30:00Z", "Verdict: PASS head=b"),
    c("2026-11-30T00:40:00Z", "Review: PASS head=c model=x"),
  ])).toEqual({ reviewPassAt: "2026-11-30T00:20:00Z", verdictPassAt: "2026-11-30T00:30:00Z" });
  expect([sizeOf(["size:S"]), sizeOf(["bug"]), sizeOf(["size:L"])]).toEqual(["S", "M", "L"]);
});

test("worker starts per merged PR by size", () => {
  const pr = (number: number, issue: number, labels: string[]) => ({
    number, title: `t${number}`, mergedAt: "2026-11-08T12:00:00Z", labels,
    firstChecksConclusion: "success", closingIssue: { number: issue, readyAt: null, reopened: false },
  });
  const d: Data = {
    now: "2026-11-09T12:00:00Z",
    issues: [],
    prs: [pr(1, 101, ["size:S"]), pr(2, 102, ["size:S"]), pr(3, 103, ["size:S"]), pr(4, 104, []), pr(5, 105, ["size:L"])],
  };
  const row = (issue: number) => `${issue}\t2026-11-08T10:00:00Z\tmingster/dotfiles\tfullstack-dev`;
  const rows = [101, 102, 102, 103, 103, 103, 103, 103, 104, 104, 999]; // 1, 2 and 5 starts for S; 2 for unlabeled
  const tsv = ["issue\tdispatched_at\trepo\trole", ...rows.map(row)].join("\n");
  const m = computeMetrics(d, 7, new Map(), countDispatches(tsv, "mingster/dotfiles"));
  expect([m.worker_starts_per_pr_s_median, m.worker_starts_per_pr_s_p90, m.worker_starts_per_pr_s_max, m.worker_starts_per_pr_s_n]).toEqual(["2", "5", "5", "3"]);
  expect([m.worker_starts_per_pr_m_median, m.worker_starts_per_pr_m_n]).toEqual(["2", "1"]); // no label counts as M
  expect([m.worker_starts_per_pr_l_median, m.worker_starts_per_pr_l_max, m.worker_starts_per_pr_l_n]).toEqual(["unknown", "unknown", "0"]); // no log row: not zero
});

test("size falls back to the closing issue label when the PR has none", () => {
  const d: Data = {
    now: "2026-11-09T12:00:00Z",
    issues: [],
    prs: [
      { number: 1, title: "a", mergedAt: "2026-11-08T12:00:00Z", labels: [], firstChecksConclusion: null, closingIssue: { number: 7, readyAt: null, reopened: false, labels: ["size:S"] } },
      { number: 2, title: "b", mergedAt: "2026-11-08T12:00:00Z", labels: ["size:L"], firstChecksConclusion: null, closingIssue: { number: 8, readyAt: null, reopened: false, labels: ["size:S"] } },
    ],
  };
  const m = computeMetrics(d, 7, new Map(), new Map([[7, 2], [8, 4]]));
  expect([m.worker_starts_per_pr_s_n, m.worker_starts_per_pr_s_max]).toEqual(["1", "2"]);
  expect([m.worker_starts_per_pr_l_n, m.worker_starts_per_pr_l_max]).toEqual(["1", "4"]); // the PR label wins
  expect(m.worker_starts_per_pr_m_n).toBe("0");
});

test("worker starts count rows keyed by the PR number as well as the closing issue", () => {
  const d: Data = {
    now: "2026-11-09T12:00:00Z",
    issues: [],
    prs: [
      { number: 50, title: "a", mergedAt: "2026-11-08T12:00:00Z", labels: ["size:S"], firstChecksConclusion: null, closingIssue: { number: 7, readyAt: null, reopened: false } },
      { number: 51, title: "b", mergedAt: "2026-11-08T12:00:00Z", labels: ["size:S"], firstChecksConclusion: null, closingIssue: { number: 8, readyAt: null, reopened: false } },
    ],
  };
  // PR 50: 3 rows under issue 7 plus 1 verifier row under 50. PR 51: only a verifier row under 51.
  const m = computeMetrics(d, 7, new Map(), new Map([[7, 3], [50, 1], [51, 1]]));
  expect([m.worker_starts_per_pr_s_n, m.worker_starts_per_pr_s_max, m.worker_starts_per_pr_s_median]).toEqual(["2", "4", "2.5"]);
});

test("p0_cycle_time detects >30m open->merge and >1 review rework round", () => {
  const at = (m: number) => new Date(Date.parse("2026-12-30T00:00:00Z") + m * 60000).toISOString();
  const m = computeMetrics({
    now: at(200),
    issues: [],
    prs: [
      { number: 1, title: "p0 slow", labels: ["P0"], createdAt: at(0), mergedAt: at(45), firstChecksConclusion: "success", closingIssue: null, reviewFailCount: 0 },
      { number: 2, title: "p0 rework", labels: ["P0"], createdAt: at(0), mergedAt: at(20), firstChecksConclusion: "success", closingIssue: null, reviewFailCount: 2 },
      { number: 3, title: "p0 fast", labels: ["P0"], createdAt: at(0), mergedAt: at(25), firstChecksConclusion: "success", closingIssue: null, reviewFailCount: 1 },
      { number: 4, title: "p2 slow", labels: ["P2"], createdAt: at(0), mergedAt: at(120), firstChecksConclusion: "success", closingIssue: null, reviewFailCount: 4 },
    ],
  }, 7);
  expect(m.p0_cycle_time_n).toBe("3");
  expect(m.p0_cycle_time_median_minutes).toBe("25");
  expect(m.p0_cycle_time_max_minutes).toBe("45");
  expect(m.p0_review_rework_max).toBe("2");
  expect(m.p0_cycle_time_breaches).toBe("2");
});

test("commentDetectors catches duplicate Checks: PASS, allowed-files test bounces, and mechanical redesign kills", () => {
  const shaA = "a".repeat(40);
  const shaB = "b".repeat(40);
  const det = commentDetectors([
    { createdAt: "2026-12-30T00:01:00Z", body: `Checks: PASS head=${shaA}` },
    { createdAt: "2026-12-30T00:02:00Z", body: `Checks: PASS head=${shaA}` },
    { createdAt: "2026-12-30T00:03:00Z", body: `Checks: PASS head=${shaA}` },
    { createdAt: "2026-12-30T00:04:00Z", body: `Checks: PASS head=${shaB}` },
    { createdAt: "2026-12-30T00:05:00Z", body: `Review: FAIL head=${shaB} model=opus\nscript/tests/foo.test.ts is outside Allowed files` },
    { createdAt: "2026-12-30T00:06:00Z", body: `Verdict: FAIL head=${shaB}\nRedesign due: mechanical fix broke seed assumptions` },
  ]);
  expect(det).toEqual({
    reviewFailCount: 1,
    duplicateChecksPassMax: 3,
    allowedFilesTestBounces: 1,
    mechanicalRedesignKills: 1,
  });

  // Negative case: passing comments, normal first-round Class: design Review: FAIL, and passing Allowed files mentions do not fire.
  const clean = commentDetectors([
    { createdAt: "2026-12-30T00:01:00Z", body: `Checks: PASS head=${shaA} runner=linux` },
    { createdAt: "2026-12-30T00:02:00Z", body: `Checks: PASS head=${shaA} runner=mac` },
    { createdAt: "2026-12-30T00:03:00Z", body: `Review: PASS head=${shaA} model=opus\nAllowed files and tests look good` },
    { createdAt: "2026-12-30T00:04:00Z", body: `Review: FAIL head=${shaB} model=gemini-4-neon-high\nClass: design agent=antigravity\nAllowed files are fine. Fix the tests.` },
  ]);
  expect(clean).toEqual({
    reviewFailCount: 1,
    duplicateChecksPassMax: 0,
    allowedFilesTestBounces: 0,
    mechanicalRedesignKills: 0,
  });

  // Positive case: explicit needs-redesign escalation or label/header signal counts as a mechanical redesign kill.
  const redesign = commentDetectors([
    { createdAt: "2026-12-30T00:05:00Z", body: `Review: FAIL head=${shaB} model=gemini-4-neon-high\nClass: design agent=antigravity\nEscalated to needs-redesign` },
  ]);
  expect(redesign.mechanicalRedesignKills).toBe(1);
  const redesignLabel = commentDetectors([
    { createdAt: "2026-12-30T00:05:00Z", body: `Review: FAIL head=${shaB} model=gemini-4-neon-high\nLabels: P1, needs-redesign` },
  ]);
  expect(redesignLabel.mechanicalRedesignKills).toBe(1);

  // Negative case: pr-review.sh 2nd mechanical FAIL warning and bare prose needs-redesign mentions do not fire.
  const secondMechFail = commentDetectors([
    {
      createdAt: "2026-12-30T00:05:00Z",
      body: `Review: FAIL head=${shaB} model=opus\nClass: mechanical\nThird patch allowed: one more fix on this PR. The next FAIL is Redesign due.`,
    },
    {
      createdAt: "2026-12-30T00:06:00Z",
      body: `Review: FAIL head=${shaB} model=opus\nFix the guard so it does not trigger needs-redesign by mistake.`,
    },
  ]);
  expect(secondMechFail.mechanicalRedesignKills).toBe(0);
  expect(secondMechFail.reviewFailCount).toBe(2);

  const m = computeMetrics({
    now: "2026-12-30T01:00:00Z",
    issues: [],
    prs: [
      { number: 10, title: "bad", mergedAt: "2026-12-30T00:30:00Z", labels: [], firstChecksConclusion: "success", closingIssue: null, ...det },
      { number: 11, title: "clean", mergedAt: "2026-12-30T00:40:00Z", labels: [], firstChecksConclusion: "success", closingIssue: null, ...clean },
    ],
  }, 7);
  expect(m.duplicate_head_checks_prs).toBe("1");
  expect(m.duplicate_head_checks_max).toBe("3");
  expect(m.allowed_files_test_bounces).toBe("1");
  expect(m.mechanical_redesign_kills).toBe("1");
});

test("commentDetectors ignores SHIP REFUSED mentions while Verdict: PASS+NOTES and Verdict: FAIL still count", () => {
  const sha = "c".repeat(40);
  const prose = commentDetectors([
    {
      createdAt: "2026-12-30T00:01:00Z",
      body: `Review: PASS head=${sha} model=opus\nNote: SHIP REFUSED is only printed to stdout.\nTouched script/tests/foo.test.ts outside Allowed files.\nRedesign due: none`,
    },
    {
      createdAt: "2026-12-30T00:02:00Z",
      body: `Verdict: PASS head=${sha}\nNo SHIP REFUSED occurred. Touched script/tests/bar.test.ts outside Allowed files.`,
    },
    {
      createdAt: "2026-12-30T00:03:00Z",
      body: "Discussion: SHIP REFUSED when mechanical redesign refused earlier.",
    },
  ]);
  expect(prose).toEqual({
    reviewFailCount: 0,
    duplicateChecksPassMax: 0,
    allowedFilesTestBounces: 0,
    mechanicalRedesignKills: 0,
  });

  // Negative path: Verdict: FAIL still triggers detectors and Verdict: PASS+NOTES / FAIL still count in toPr + metrics.
  const verdictFail = commentDetectors([
    {
      createdAt: "2026-12-30T00:04:00Z",
      body: `Verdict: FAIL head=${sha}\nTouched script/tests/foo.test.ts outside Allowed files\nRedesign due: mechanical fix broke seed`,
    },
  ]);
  expect(verdictFail).toEqual({
    reviewFailCount: 0,
    duplicateChecksPassMax: 0,
    allowedFilesTestBounces: 1,
    mechanicalRedesignKills: 1,
  });

  const makeRaw = (number: number, verdictBody: string) => ({
    number,
    title: `pr ${number}`,
    mergedAt: "2026-12-30T01:00:00Z",
    createdAt: "2026-12-30T00:00:00Z",
    labels: { nodes: [] },
    commits: { nodes: [] },
    closingIssuesReferences: { nodes: [] },
    body: "Builder: agent=antigravity model=gemini-4-neon-high\n",
    comments: {
      nodes: [{ createdAt: "2026-12-30T00:30:00Z", body: verdictBody }],
    },
  });
  const passNotesPr = toPr(makeRaw(21, `Verdict: PASS+NOTES head=${sha} verifier=v1 author=b1`));
  const failPr = toPr(makeRaw(22, `Verdict: FAIL head=${sha} verifier=v1 author=b1`));
  expect(passNotesPr.firstVerdict).toBe("PASS+NOTES");
  expect(passNotesPr.verdictPassAt).toBe("2026-12-30T00:30:00Z");
  expect(failPr.firstVerdict).toBe("FAIL");
  expect(failPr.verdictPassAt).toBeNull();
  const m = computeMetrics({ now: "2026-12-30T02:00:00Z", prs: [passNotesPr, failPr], issues: [] }, 7);
  expect(m.first_pass_verdict_rate).toBe("agent=antigravity model=gemini-4-neon-high:0.5/2");
});

test("p0_overlap_downstream_starvation flags waiting unblocker P0 only when wait >20m and overlap is non-shared", () => {
  const at = (m: number) => new Date(Date.parse("2026-12-30T00:00:00Z") + m * 60000).toISOString();
  const m = computeMetrics({
    now: at(60),
    prs: [],
    issues: [
      // Starving P0 (#100): 2 open dependents, overlapping claimed #101 (0 dependents), waited min(50, 35)=35m
      { number: 100, createdAt: at(10), state: "OPEN", labels: ["P0", "ready-for-agent"], body: "## Allowed files\n- script/core.py\n- changelog.d/\n" },
      { number: 101, createdAt: at(25), state: "OPEN", labels: ["P2", "status:\u9032\u884c\u4e2d"], body: "## Allowed files\n- script/core.py\n" },
      { number: 102, createdAt: at(20), state: "OPEN", labels: ["P1"], body: "Blocked by: #100\n" },
      { number: 103, createdAt: at(20), state: "OPEN", labels: ["P2"], body: "Blocked by: #100\n" },
      // Non-starving P0 (#110): shares only changelog.d/
      { number: 110, createdAt: at(10), state: "OPEN", labels: ["P0", "ready-for-agent"], body: "## Allowed files\n- script/a.py\n- changelog.d/\n" },
      { number: 111, createdAt: at(10), state: "OPEN", labels: ["P2", "status:\u9032\u884c\u4e2d"], body: "## Allowed files\n- script/b.py\n- changelog.d/\n" },
      { number: 112, createdAt: at(15), state: "OPEN", labels: ["P2"], body: "Blocked by: #110\n" },
      // Non-starving P0 (#120): runner only 15m old (<=20m)
      { number: 120, createdAt: at(10), state: "OPEN", labels: ["P0", "ready-for-agent"], body: "## Allowed files\n- script/c.py\n" },
      { number: 121, createdAt: at(45), state: "OPEN", labels: ["P2", "status:\u9032\u884c\u4e2d"], body: "## Allowed files\n- script/c.py\n" },
      { number: 122, createdAt: at(15), state: "OPEN", labels: ["P2"], body: "Blocked by: #120\n" },
      // Non-starving P0s: hold labels or missing ready-for-agent
      { number: 130, createdAt: at(10), state: "OPEN", labels: ["P0", "ready-for-agent", "blocked"], body: "## Allowed files\n- script/core.py\n" },
      { number: 131, createdAt: at(15), state: "OPEN", labels: ["P1"], body: "Blocked by: #130\n" },
      { number: 132, createdAt: at(10), state: "OPEN", labels: ["P0", "owner"], body: "## Allowed files\n- script/core.py\n" },
      { number: 133, createdAt: at(15), state: "OPEN", labels: ["P1"], body: "Blocked by: #132\n" },
      { number: 134, createdAt: at(10), state: "OPEN", labels: ["P0", "ready-for-agent", "needs-triage"], body: "## Allowed files\n- script/core.py\n" },
      { number: 135, createdAt: at(15), state: "OPEN", labels: ["P1"], body: "Blocked by: #134\n" },
    ],
  }, 7);
  expect(m.p0_overlap_downstream_starvation).toBe("1");
  expect(m.p0_overlap_downstream_starvation_max_wait_minutes).toBe("35");
});

test("p0_overlap_downstream_starvation ignores other-repo Blocked by refs and keeps local refs", () => {
  const at = (m: number) => new Date(Date.parse("2026-12-30T00:00:00Z") + m * 60000).toISOString();
  const baseIssues = [
    { number: 100, createdAt: at(10), state: "OPEN", labels: ["P0", "ready-for-agent"], body: "## Allowed files\n- script/core.py\n" },
    { number: 200, createdAt: at(10), state: "OPEN", labels: ["P0", "ready-for-agent"], body: "## Allowed files\n- script/core.py\n" },
    { number: 101, createdAt: at(25), state: "OPEN", labels: ["P2", "status:\u9032\u884c\u4e2d"], body: "## Allowed files\n- script/core.py\n" },
  ];
  const run = (blockedBody: string, repo?: string) =>
    computeMetrics(
      {
        now: at(60),
        prs: [],
        issues: [...baseIssues, { number: 102, createdAt: at(20), state: "OPEN", labels: ["P1"], body: blockedBody }],
        ...(repo ? { repo } : {}),
      },
      7,
    ).p0_overlap_downstream_starvation;

  // Foreign repo ref adds no local blocker (whether repo is provided or omitted).
  expect(run("Blocked by: other/repo#100\n", "mingster/dotfiles")).toBe("0");
  expect(run("Blocked by: other/repo#100\n")).toBe("0");
  // Local bare #100 and measured-repo qualified refs still count.
  expect(run("Blocked by: #100\n", "mingster/dotfiles")).toBe("1");
  expect(run("Blocked by: mingster/dotfiles#100\n", "mingster/dotfiles")).toBe("1");
  expect(run("Blocked by: Mingster/Dotfiles#100\n", "mingster/dotfiles")).toBe("1");
  // Negative path: mixed line with both foreign and local numbers counts only the local one.
  expect(run("Blocked by: other/repo#100, #200\n", "mingster/dotfiles")).toBe("1");
  expect(run("Blocked by: other/repo#100, mingster/dotfiles#200\n", "mingster/dotfiles")).toBe("1");
});

test("parseIssueBlockedBy filters foreign repo prefixes and handles sections and boundaries", () => {
  const issue = (body: string, number = 50) => ({ number, createdAt: "2026-12-30T00:00:00Z", labels: [], body });

  expect(parseIssueBlockedBy(issue("Blocked by: other/repo#100"), "mingster/dotfiles")).toEqual([]);
  expect(parseIssueBlockedBy(issue("Blocked by: other/repo#100"))).toEqual([]);
  expect(parseIssueBlockedBy(issue("Blocked by: #100"), "mingster/dotfiles")).toEqual([100]);
  expect(parseIssueBlockedBy(issue("Blocked by: mingster/dotfiles#100"), "mingster/dotfiles")).toEqual([100]);
  expect(parseIssueBlockedBy(issue("Blocked by: Mingster/Dotfiles#100"), "mingster/dotfiles")).toEqual([100]);
  expect(parseIssueBlockedBy(issue("Blocked by: mingster/dotfiles#100"))).toEqual([]);
  expect(parseIssueBlockedBy(issue("Blocked by: other/repo#100, #200"), "mingster/dotfiles")).toEqual([200]);
  expect(parseIssueBlockedBy(issue("Blocked by: #200, other/repo#100, mingster/dotfiles#300"), "mingster/dotfiles")).toEqual([200, 300]);
  expect(
    parseIssueBlockedBy(
      issue("## Blocked by\n- other/repo#100\n- #200\n- mingster/dotfiles#300\n- mingster/dotfiles#50\n"),
      "mingster/dotfiles",
    ),
  ).toEqual([200, 300]);
  expect(parseIssueBlockedBy(issue("Blocked by: a/b/mingster/dotfiles#100, foo#200"), "mingster/dotfiles")).toEqual([]);
});

test("fetchData reads open issues inside the GraphQL call and keeps gh calls at two", () => {
  const tmp = mkdtempSync(join(tmpdir(), "audit-metrics-"));
  const ghCalls = join(tmp, "gh-calls.log");
  try {
    const ghPath = join(tmp, "gh");
    writeFileSync(
      ghPath,
      `#!/usr/bin/env bash
echo "$1 $2" >> "${ghCalls}"
if [ "$1" = "api" ]; then
  cat <<'EOF'
{"data":{"search":{"nodes":[]},"repository":{"issues":{"nodes":[
  {"number":1,"createdAt":"2026-11-15T00:00:00Z","labels":{"nodes":[{"name":"P0"},{"name":"ready-for-agent"}]},"state":"OPEN","body":"## Allowed files\\n- script/old.py\\n"},
  {"number":2,"createdAt":"2026-11-20T00:00:00Z","labels":{"nodes":[{"name":"P2"},{"name":"status:\\u9032\\u884c\\u4e2d"}]},"state":"OPEN","body":"## Allowed files\\n- script/old.py\\n"},
  {"number":3,"createdAt":"2026-11-25T00:00:00Z","labels":{"nodes":[{"name":"P1"}]},"state":"OPEN","body":"Blocked by: mingster/dotfiles#1, other/repo#5\\n"},
  {"number":5,"createdAt":"2026-11-15T00:00:00Z","labels":{"nodes":[{"name":"P0"},{"name":"ready-for-agent"}]},"state":"OPEN","body":"## Allowed files\\n- script/old.py\\n"}
]}}}}
EOF
elif [ "$1" = "issue" ]; then
  echo '[{"number":4,"createdAt":"2026-12-01T01:00:00Z","labels":[{"name":"P0"}],"state":"OPEN","body":""}]'
fi
`,
    );
    chmodSync(ghPath, 0o755);
    const out = Bun.spawnSync(
      [process.execPath, script, "--repo", "mingster/dotfiles", "--json"],
      {
        env: {
          ...process.env,
          PATH: `${tmp}:${process.env.PATH ?? ""}`,
          TEAM_AUDIT_NOW: "2026-12-01T02:00:00Z",
        },
      },
    );
    expect(out.exitCode).toBe(0);
    const calls = readFileSync(ghCalls, "utf8").trim().split("\n");
    expect(calls).toEqual(["api graphql", "issue list"]);
    const m = JSON.parse(out.stdout.toString()) as Record<string, string>;
    expect(m.p0_filed_this_month).toBe("1");
    expect(m.p0_overlap_downstream_starvation).toBe("1");
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});
