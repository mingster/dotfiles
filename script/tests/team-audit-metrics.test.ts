// Offline tests for script/team-audit-metrics.ts. No network, no gh.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { computeMetrics, median, parseDispatches, passTimes, percentile, sizeOf, toPr, type Data } from "../team-audit-metrics";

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
