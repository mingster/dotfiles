// Offline tests for script/team-audit-metrics.ts. No network, no gh.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  analyzePrComments,
  computeMetrics,
  countDispatches,
  countP0OverlapStarvation,
  median,
  parseDispatches,
  passTimes,
  percentile,
  sizeOf,
  toPr,
  type Data,
} from "../team-audit-metrics";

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

test("p0_cycle_time detects slow (>30m) and reworked (>1 Review FAIL) P0 PRs separately from P2s", () => {
  const at = (m: number) => new Date(Date.parse("2026-12-30T00:00:00Z") + m * 60000).toISOString();
  const makePr = (
    number: number,
    opts: { labels?: string[]; issueLabels?: string[]; durationMin: number; comments?: string[] },
  ) =>
    toPr({
      number,
      title: `PR ${number}`,
      createdAt: at(0),
      mergedAt: at(opts.durationMin),
      labels: { nodes: (opts.labels ?? []).map((name) => ({ name })) },
      commits: { nodes: [] },
      closingIssuesReferences: {
        nodes: opts.issueLabels
          ? [{ number: 100 + number, labels: { nodes: opts.issueLabels.map((name) => ({ name })) }, timelineItems: { nodes: [] } }]
          : [],
      },
      comments: {
        nodes: (opts.comments ?? []).map((body, idx) => ({ createdAt: at(idx + 1), body })),
      },
    });

  const prs = [
    // P0 via PR label: 45m -> breach
    makePr(1, { labels: ["P0"], durationMin: 45 }),
    // P0 via closing issue label: 20m but 2 Review FAIL rounds -> breach
    makePr(2, {
      issueLabels: ["P0"],
      durationMin: 20,
      comments: ["Review: FAIL head=aaaa111", "Review: FAIL head=bbbb222", "Review: PASS head=cccc333"],
    }),
    // Fast clean P0: 15m, 1 Review FAIL -> NOT a breach
    makePr(3, {
      issueLabels: ["P0"],
      durationMin: 15,
      comments: ["Review: FAIL head=aaaa111", "Review: PASS head=bbbb222"],
    }),
    // Slow P2 with 3 Review FAILs -> ignored by P0 detector
    makePr(4, {
      labels: ["P2"],
      durationMin: 90,
      comments: ["Review: FAIL head=1111111", "Review: FAIL head=2222222", "Review: FAIL head=3333333"],
    }),
  ];
  const m = computeMetrics({ now: at(120), prs, issues: [] }, 7);
  expect(m.p0_cycle_time_n).toBe("3");
  expect(m.p0_cycle_time_median_minutes).toBe("20");
  expect(m.p0_cycle_time_max_minutes).toBe("45");
  expect(m.p0_cycle_time_breaches).toBe("2");
});

test("allowed_files_test_bounces, mechanical_redesign_kills, and duplicate_head_checks_per_sha", () => {
  const shaA = "a".repeat(40);
  const shaB = "b".repeat(40);
  const a1 = analyzePrComments([
    { body: `Review: FAIL head=${shaA}\nClass: mechanical\nModified script/tests/foo.test.ts outside Allowed files.` },
    { body: `Review: FAIL head=${shaA}\nClass: mechanical\nRedesign due: second FAIL.` },
    { body: `Checks: PASS head=${shaA}` },
    { body: `Checks: PASS head=${shaA}` },
    { body: `Checks: PASS head=${shaA}` },
    { body: `Checks: PASS head=${shaB}` },
  ]);
  expect(a1.reviewFailRounds).toBe(2);
  expect(a1.allowedFilesTestBounce).toBe(true);
  expect(a1.mechanicalRedesignKill).toBe(true);
  expect(a1.duplicateChecksPassCount).toBe(1);
  expect(a1.duplicateChecksPassMax).toBe(3);

  // Different SHAs, design-only redesign, "Third patch allowed" prose, and Review: PASS prose must not fire.
  const a2 = analyzePrComments([
    { body: `Checks: PASS head=${shaA}` },
    { body: `Checks: PASS head=${shaB}` },
    { body: `Review: FAIL head=${shaB}\nClass: design\nRedesign due: architectural mismatch.` },
    { body: `Review: FAIL head=${shaB}\nClass: mechanical\nThird patch allowed: one more fix on this PR. The next FAIL is Redesign due.` },
    { body: `Review: PASS head=${shaB}\nStays in Allowed files, tests fine, nothing out of scope.` },
  ]);
  expect(a2.allowedFilesTestBounce).toBeUndefined();
  expect(a2.mechanicalRedesignKill).toBeUndefined();
  expect(a2.duplicateChecksPassCount).toBeUndefined();

  const m = computeMetrics({
    now: "2026-12-30T12:00:00Z",
    prs: [
      {
        number: 18769,
        title: "fix: checkout",
        mergedAt: "2026-12-30T11:00:00Z",
        labels: ["P0"],
        firstChecksConclusion: "success",
        closingIssue: null,
        ...a1,
      },
    ],
    closedUnmergedPrs: [
      {
        number: 18770,
        title: "fix: killed mechanical",
        closedAt: "2026-12-30T10:00:00Z",
        mechanicalRedesignKill: true,
        allowedFilesTestBounce: true,
      },
    ],
    issues: [],
  }, 7);
  expect(m.allowed_files_test_bounces).toBe("2");
  expect(m.mechanical_redesign_kills).toBe("2");
  expect(m.duplicate_head_checks_per_sha).toBe("1");
  expect(m.duplicate_head_checks_per_sha_max).toBe("3");
});

test("p0_overlap_downstream_starvation flags waiting P0 unblockers and ignores negative cases", () => {
  const nowMs = Date.parse("2026-12-30T12:00:00Z");
  const minsAgo = (m: number) => new Date(nowMs - m * 60000).toISOString();

  const openIssues = [
    // #10: P0 unblocker (2 open dependents #11, #12), waiting 35m behind claimed leaf #20 (0 deps) on src/auth.ts -> STARVED
    {
      number: 10,
      createdAt: minsAgo(35),
      labels: ["P0", "ready-for-agent"],
      state: "OPEN" as const,
      body: "## Allowed files\n- src/auth.ts\n- changelog.d/\n",
    },
    { number: 11, createdAt: minsAgo(30), labels: ["P0", "blocked"], state: "OPEN" as const, body: "Blocked by: #10" },
    { number: 12, createdAt: minsAgo(25), labels: ["P1", "blocked"], state: "OPEN" as const, body: "## Blocked by\n- #10" },
    // #20: claimed leaf overlapping src/auth.ts with 0 dependents
    {
      number: 20,
      createdAt: minsAgo(40),
      labels: ["P1", "status:\u9032\u884c\u4e2d"],
      state: "OPEN" as const,
      body: "## Allowed files\n- src/auth.ts\n",
    },
    // #30: P0 unblocker waiting only 15m (<=20m) -> NOT starved
    {
      number: 30,
      createdAt: minsAgo(15),
      labels: ["P0", "ready-for-agent"],
      state: "OPEN" as const,
      body: "## Allowed files\n- src/auth.ts\n",
    },
    { number: 31, createdAt: minsAgo(10), labels: ["P1", "blocked"], state: "OPEN" as const, body: "Blocked by #30" },
    // #40: P0 in triage (not ready-for-agent) -> NOT starved
    {
      number: 40,
      createdAt: minsAgo(60),
      labels: ["P0", "needs-triage"],
      state: "OPEN" as const,
      body: "## Allowed files\n- src/auth.ts\n",
    },
    { number: 41, createdAt: minsAgo(50), labels: ["P1", "blocked"], state: "OPEN" as const, body: "Blocked by #40" },
    // #50: P0 unblocker overlapping ONLY changelog.d/ -> NOT starved
    {
      number: 50,
      createdAt: minsAgo(50),
      labels: ["P0", "ready-for-agent"],
      state: "OPEN" as const,
      body: "## Allowed files\n- src/other.ts\n- changelog.d/\n",
    },
    { number: 51, createdAt: minsAgo(45), labels: ["P1", "blocked"], state: "OPEN" as const, body: "Blocked by #50" },
    // #60: P0 unblocker already covered by an open PR (Closes #60) -> NOT starved
    {
      number: 60,
      createdAt: minsAgo(50),
      labels: ["P0", "ready-for-agent"],
      state: "OPEN" as const,
      body: "## Allowed files\n- src/auth.ts\n",
    },
    { number: 61, createdAt: minsAgo(45), labels: ["P1", "blocked"], state: "OPEN" as const, body: "Blocked by #60" },
    // #70: created 3 days ago, marked ready-for-agent 1m ago -> NOT starved (readyAt wins over createdAt)
    {
      number: 70,
      createdAt: minsAgo(4320),
      readyAt: minsAgo(1),
      labels: ["P0", "ready-for-agent"],
      state: "OPEN" as const,
      body: "## Allowed files\n- src/auth.ts\n",
    },
    { number: 71, createdAt: minsAgo(40), labels: ["P1", "blocked"], state: "OPEN" as const, body: "Blocked by #70" },
    // #80: only referenced by "Blocked by: red gate #80" and cross-repo "Blocked by: other/repo#80" -> 0 local deps -> NOT starved
    {
      number: 80,
      createdAt: minsAgo(60),
      labels: ["P0", "ready-for-agent"],
      state: "OPEN" as const,
      body: "## Allowed files\n- src/auth.ts\n",
    },
    { number: 81, createdAt: minsAgo(40), labels: ["P1", "blocked"], state: "OPEN" as const, body: "Blocked by: red gate #80\nBlocked by: other/repo#80" },
  ];

  const openPrs = [
    {
      number: 600,
      title: "fix: #60",
      createdAt: minsAgo(10),
      isDraft: false,
      body: "Closes #60",
      files: ["src/auth.ts"],
    },
  ];

  expect(countP0OverlapStarvation(openIssues, openPrs, nowMs, "mingster/dotfiles")).toBe(1);
  const m = computeMetrics({ now: new Date(nowMs).toISOString(), prs: [], issues: [], openIssues, openPrs }, 7, new Map(), new Map(), "mingster/dotfiles");
  expect(m.p0_overlap_downstream_starvation).toBe("1");
});
