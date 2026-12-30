#!/usr/bin/env bun
// Weekly team audit metrics for one repository. One key=value line per metric on stdout.
// Missing data reads "unknown", never zero.
//
// Usage:
//   bun script/team-audit-metrics.ts --repo <owner/name> [--days <n>] [--json] [--dispatches <tsv>]
//   bun script/team-audit-metrics.ts --fixture <data.json> [--dispatches <tsv>] [--json]
//
// --repo makes two gh calls: one GraphQL search for the merged PRs (first commit GitHub Actions
// check runs, app id 15368, the PR body Builder line, the earliest Verdict comment, and the
// closing issue timeline inline; at most 100 PRs) and one gh
// issue list for the month.
// --fixture reads the data from a JSON file instead of GitHub (offline tests):
//   { "now": ISO, "prs": [{ "number", "title", "mergedAt", "labels": [name],
//       "firstChecksConclusion": "success"|"failure"|null, "firstChecksAt": ISO|null,
//       "closingIssue": { "number", "readyAt": ISO|null, "reopened": bool } | null }],
//     "issues": [{ "number", "createdAt", "labels": [name] }] }
// --dispatches reads the worker dispatch log (issue<TAB>dispatched_at ISO, header first; the
// earliest row per issue counts). Stages per merged PR: queue is ready-for-agent to dispatch,
// build is dispatch to the first Checks result on the PR's first commit, merge is that result to
// merge. A PR is fully verified when all four timestamps exist and run in order.
// Stage budgets (#2244): per merged PR, build is dispatch (else PR open) to the first Checks result,
// review is that result to the first Review PASS, verify is the Review PASS before the first Verdict
// PASS to that Verdict, merge is the Verdict to merge, total is dispatch (else PR open) to merge.
// budget_hit_rate_<S|M|L> is the share of PRs whose total fits the size's Total budget (30, 45, 60;
// the closing issue's size label, none is M), written rate/n.
// Worker starts per merged PR: the number of log rows for its closing issue plus the rows keyed by
// the PR's own number (every start writes one), reported per size label (size:S, size:M, size:L; no size label counts as M) as median,
// p90, max and sample count. A PR with no log row under either number is left out, never counted as zero.
import { readFileSync } from "node:fs";

export type Pr = {
  number: number;
  title: string;
  mergedAt: string;
  labels: string[];
  firstChecksConclusion: string | null;
  firstChecksAt?: string | null;
  closingIssue: { number: number; readyAt: string | null; reopened: boolean; labels?: string[] } | null;
  builderAgent?: string;
  builderModel?: string;
  firstVerdict?: "PASS" | "PASS+NOTES" | "FAIL";
  createdAt?: string;
  size?: "S" | "M" | "L";
  reviewPassAt?: string | null;
  verdictPassAt?: string | null;
  reviewFailRounds?: number;
  allowedFilesTestBounce?: boolean;
  mechanicalRedesignKill?: boolean;
  duplicateChecksPassCount?: number;
  duplicateChecksPassMax?: number;
};

export type OpenPr = {
  number: number;
  title?: string;
  createdAt?: string;
  isDraft?: boolean;
  body?: string;
  labels?: string[];
  files?: string[];
  closingIssueNumbers?: number[];
};

export type ClosedUnmergedPr = {
  number: number;
  title?: string;
  closedAt?: string;
  allowedFilesTestBounce?: boolean;
  mechanicalRedesignKill?: boolean;
};

export const TOTAL_BUDGET_MINUTES = { S: 30, M: 45, L: 60 } as const;
export const P0_CYCLE_TIME_MAX_MINUTES = 30;
export const P0_REWORK_MAX_ROUNDS = 1;
export const P0_STARVATION_WAIT_MINUTES = 20;

export type Issue = {
  number: number;
  createdAt: string;
  labels: string[];
  state?: "OPEN" | "CLOSED";
  body?: string;
  assignees?: string[];
  readyAt?: string | null;
};

export type Data = {
  now: string;
  prs: Pr[];
  issues: Issue[];
  openIssues?: Issue[];
  openPrs?: OpenPr[];
  closedUnmergedPrs?: ClosedUnmergedPr[];
};

const UNKNOWN = "unknown";
const CLAIM_LABEL = "status:\u9032\u884c\u4e2d";
const HOLD_LABELS = new Set([
  "blocked",
  "owner",
  "deferred",
  "tracking",
  "needs-triage",
  "needs-elon",
  "needs-redesign",
  "ready-for-human",
  "status:\u7b49\u4f60\u6c7a\u5b9a",
]);
const ALLOWED_FILES_RE = /\ballowed[\s_-]+files\b|\boutside\s+allowed\b|\bnot\s+in\s+allowed\b/i;
const TEST_SEED_FILE_RE = /\b(?:tests?|specs?|seeds?|seeders?|fixtures?)\b|\.test\.|\btest_[a-z0-9_]+|\b__tests__\b/i;
const PASS_HEADER_RE = /^(?:Review|Verdict|Checks|PR body gate):\s*PASS(?:\+NOTES)?\b/i;
const FAILURE_BOUNCE_RE = /^(?:Review|Verdict|Checks|PR body gate):\s*FAIL\b|\b(?:SHIP REFUSED|outside\s+allowed\s+files|not\s+in\s+allowed\s+files|bounced?)\b/i;
const REDESIGN_DUE_RE = /^Redesign due:/m;
const MECHANICAL_RE = /\bclass:\s*mechanical\b|\bmechanical\b/i;
const NON_MECHANICAL_CLASS_RE = /\bclass:\s*(?:design|lazy-test|repeat)\b/i;
const CHECKS_PASS_HEAD_RE = /^Checks:\s*PASS\b.*\bhead=([0-9a-f]{7,40})\b/i;
const REVIEW_FAIL_RE = /^Review:\s*FAIL\b/;
const BLOCKED_BY_LINE_RE = /^\s*(?:[-*]\s+)?blocked by\b(?![:\s]+red gate\b):?(.*)$/i;
const BLOCKED_BY_HEADING_RE = /^#{1,6}\s*blocked by\b:?(.*)$/i;
const ALLOWED_FILES_HEADING_RE = /^#{1,6}\s*allowed\s+files\b/i;
const ANY_HEADING_RE = /^#{1,6}\s/;
const ISSUE_REF_RE = /(?:([\w.-]+\/[\w.-]+))?#(\d+)\b/g;

export function hasP0Label(labels: string[] | undefined): boolean {
  return (labels ?? []).some((l) => l.toLowerCase() === "p0");
}

export function extractBlockedByNumbers(body: string | undefined, selfNumber?: number, repo?: string): number[] {
  if (!body) return [];
  const found = new Set<number>();
  let inSection = false;
  for (const raw of body.split("\n")) {
    const trimmed = raw.trim();
    let text = "";
    if (ANY_HEADING_RE.test(trimmed)) {
      const m = trimmed.match(BLOCKED_BY_HEADING_RE);
      inSection = m !== null;
      if (m) text = m[1] ?? "";
    } else {
      const m = raw.match(BLOCKED_BY_LINE_RE);
      if (m) text = m[1] ?? "";
      else if (inSection) text = raw;
    }
    if (!text.trim()) continue;
    for (const m of text.matchAll(ISSUE_REF_RE)) {
      const refRepo = m[1];
      if (refRepo && (!repo || refRepo.toLowerCase() !== repo.toLowerCase())) continue;
      const n = Number(m[2]);
      if (Number.isInteger(n) && n > 0 && n !== selfNumber) found.add(n);
    }
  }
  return [...found];
}

export function extractAllowedFiles(body: string | undefined): string[] {
  if (!body) return [];
  const paths: string[] = [];
  let inSection = false;
  for (const raw of body.split("\n")) {
    const trimmed = raw.trim();
    if (ANY_HEADING_RE.test(trimmed)) {
      inSection = ALLOWED_FILES_HEADING_RE.test(trimmed);
      continue;
    }
    if (!inSection) continue;
    const item = trimmed.match(/^[-*]\s+(.+)$/);
    if (!item) continue;
    const token = item[1].split(/\s+\(/, 1)[0].trim().replace(/^`+|`+$/g, "").replace(/^\.\//, "");
    if (!token || token.startsWith("changelog.d/") || token === "changelog.d" || token === "CHANGELOG.md") continue;
    paths.push(token);
  }
  return paths;
}

export function pathsOverlap(a: string[], b: string[]): boolean {
  if (a.length === 0 || b.length === 0) return false;
  for (const pa of a) {
    const na = pa.replace(/\/+$/, "");
    for (const pb of b) {
      const nb = pb.replace(/\/+$/, "");
      if (!na || !nb) continue;
      if (na === nb || na.startsWith(`${nb}/`) || nb.startsWith(`${na}/`)) return true;
    }
  }
  return false;
}

export function analyzePrComments(
  comments: { createdAt?: string; body: string | null }[],
): Pick<Pr, "reviewFailRounds" | "allowedFilesTestBounce" | "mechanicalRedesignKill" | "duplicateChecksPassCount" | "duplicateChecksPassMax"> {
  let reviewFailRounds = 0;
  let allowedFilesTestBounce = false;
  let sawRedesignDue = false;
  let sawMechanicalOrTestBounce = false;
  const checksBySha = new Map<string, number>();

  for (const c of comments) {
    const body = c.body ?? "";
    const first = body.split("\n")[0]?.trim() ?? "";
    if (REVIEW_FAIL_RE.test(first)) reviewFailRounds += 1;
    const checksMatch = first.match(CHECKS_PASS_HEAD_RE);
    if (checksMatch) {
      const sha = checksMatch[1].toLowerCase();
      checksBySha.set(sha, (checksBySha.get(sha) ?? 0) + 1);
    }
    if (!PASS_HEADER_RE.test(first) && FAILURE_BOUNCE_RE.test(body) && ALLOWED_FILES_RE.test(body) && TEST_SEED_FILE_RE.test(body)) {
      allowedFilesTestBounce = true;
      sawMechanicalOrTestBounce = true;
    }
    if (MECHANICAL_RE.test(body)) sawMechanicalOrTestBounce = true;
    if (REDESIGN_DUE_RE.test(body) && (MECHANICAL_RE.test(body) || (!NON_MECHANICAL_CLASS_RE.test(body) && sawMechanicalOrTestBounce))) {
      sawRedesignDue = true;
    }
  }

  let duplicateChecksPassCount = 0;
  let duplicateChecksPassMax = 0;
  for (const cnt of checksBySha.values()) {
    if (cnt >= 2) {
      duplicateChecksPassCount += 1;
      if (cnt > duplicateChecksPassMax) duplicateChecksPassMax = cnt;
    }
  }

  const out: Pick<
    Pr,
    "reviewFailRounds" | "allowedFilesTestBounce" | "mechanicalRedesignKill" | "duplicateChecksPassCount" | "duplicateChecksPassMax"
  > = {};
  if (reviewFailRounds > 0) out.reviewFailRounds = reviewFailRounds;
  if (allowedFilesTestBounce) out.allowedFilesTestBounce = true;
  if (sawRedesignDue) out.mechanicalRedesignKill = true;
  if (duplicateChecksPassCount > 0) {
    out.duplicateChecksPassCount = duplicateChecksPassCount;
    out.duplicateChecksPassMax = duplicateChecksPassMax;
  }
  return out;
}

const CLOSING_REF_RE = /\b(?:closes?|fix(?:es|ed)?|resolves?)\s+(?:([\w.-]+\/[\w.-]+))?#(\d+)\b/gi;

export function extractClosingIssueNumbers(body: string | undefined, repo?: string): number[] {
  if (!body) return [];
  const found = new Set<number>();
  for (const m of body.matchAll(CLOSING_REF_RE)) {
    const refRepo = m[1];
    if (refRepo && (!repo || refRepo.toLowerCase() !== repo.toLowerCase())) continue;
    const n = Number(m[2]);
    if (Number.isInteger(n) && n > 0) found.add(n);
  }
  return [...found];
}

export function countP0OverlapStarvation(openIssues: Issue[], openPrs: OpenPr[], nowMs: number, repo?: string): number {
  const dependents = new Map<number, Set<number>>();
  for (const iss of openIssues) {
    for (const blocker of extractBlockedByNumbers(iss.body, iss.number, repo)) {
      let set = dependents.get(blocker);
      if (!set) {
        set = new Set<number>();
        dependents.set(blocker, set);
      }
      set.add(iss.number);
    }
  }
  const depCount = (num: number) => dependents.get(num)?.size ?? 0;

  const openPrClosedIssues = new Set<number>();
  const activeBlockers: { files: string[]; deps: number; issueNum: number | null }[] = [];

  for (const pr of openPrs) {
    if (pr.isDraft) continue;
    const linked = [...new Set([...(pr.closingIssueNumbers ?? []), ...extractClosingIssueNumbers(pr.body, repo)])];
    for (const n of linked) openPrClosedIssues.add(n);
    const files = (pr.files ?? []).filter((f) => f && !f.startsWith("changelog.d/") && f !== "CHANGELOG.md");
    const prDeps = linked.length ? Math.max(...linked.map(depCount)) : 0;
    if (files.length > 0) activeBlockers.push({ files, deps: prDeps, issueNum: linked[0] ?? null });
  }

  for (const iss of openIssues) {
    const labels = new Set(iss.labels);
    const isClaimed = labels.has(CLAIM_LABEL) || (iss.assignees?.length ?? 0) > 0;
    if (!isClaimed) continue;
    const files = extractAllowedFiles(iss.body);
    if (files.length > 0) activeBlockers.push({ files, deps: depCount(iss.number), issueNum: iss.number });
  }

  let starved = 0;
  for (const iss of openIssues) {
    if (!hasP0Label(iss.labels)) continue;
    const labels = new Set(iss.labels);
    if (!labels.has("ready-for-agent")) continue;
    if (labels.has(CLAIM_LABEL) || (iss.assignees?.length ?? 0) > 0) continue;
    if ([...labels].some((l) => HOLD_LABELS.has(l))) continue;
    if (openPrClosedIssues.has(iss.number)) continue;

    const p0Deps = depCount(iss.number);
    if (p0Deps < 1) continue;
    const waitSince = Date.parse(iss.readyAt ?? iss.createdAt);
    if (!Number.isFinite(waitSince)) continue;
    if ((nowMs - waitSince) / 60000 <= P0_STARVATION_WAIT_MINUTES) continue;

    const p0Files = extractAllowedFiles(iss.body);
    if (p0Files.length === 0) continue;
    if (activeBlockers.some((b) => b.issueNum !== iss.number && b.deps < p0Deps && pathsOverlap(p0Files, b.files))) {
      starved += 1;
    }
  }
  return starved;
}

// Nearest rank percentile, matching the report table.
export function percentile(values: number[], p: number): number | null {
  if (values.length === 0) return null;
  const s = [...values].sort((a, b) => a - b);
  return s[Math.max(0, Math.ceil(p * s.length) - 1)];
}

export function median(values: number[]): number | null {
  if (values.length === 0) return null;
  const s = [...values].sort((a, b) => a - b);
  const mid = Math.floor(s.length / 2);
  return s.length % 2 ? s[mid] : (s[mid - 1] + s[mid]) / 2;
}

const num = (v: number | null): string => (v === null ? UNKNOWN : String(Math.round(v * 100) / 100));
const rate = (hit: number, total: number): string => (total === 0 ? UNKNOWN : num(hit / total));

export function computeMetrics(
  data: Data,
  days = 7,
  dispatches: Map<number, string> = new Map(),
  starts: Map<number, number> = new Map(),
  repo?: string,
): Record<string, string> {
  const now = Date.parse(data.now);
  const since = now - days * 86400000;
  const prs = data.prs.filter((p) => {
    const t = Date.parse(p.mergedAt);
    return t >= since && t <= now;
  });
  const out: Record<string, string> = {};

  const mins = prs.flatMap((p) => {
    const ready = p.closingIssue?.readyAt;
    if (!ready) return [];
    return [(Date.parse(p.mergedAt) - Date.parse(ready)) / 60000];
  });
  out.median_ticket_start_to_merge_minutes = num(median(mins));
  out.median_ticket_start_to_merge_minutes_n = String(mins.length);

  const checked = prs.filter((p) => p.firstChecksConclusion);
  const failed = checked.filter((p) => p.firstChecksConclusion === "failure").length;
  out.first_pass_checks_fail_rate = rate(failed, checked.length);
  out.first_pass_checks_fail_rate_n = String(checked.length);

  const verdicts = new Map<string, { hit: number; total: number }>();
  for (const p of prs) {
    if (!p.builderAgent || !p.builderModel || !p.firstVerdict) continue;
    const key = `agent=${p.builderAgent} model=${p.builderModel}`;
    const row = verdicts.get(key) ?? { hit: 0, total: 0 };
    row.total += 1;
    if (p.firstVerdict === "PASS" || p.firstVerdict === "PASS+NOTES") row.hit += 1;
    verdicts.set(key, row);
  }
  const verdictParts = [...verdicts.entries()]
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([key, row]) => `${key}:${rate(row.hit, row.total)}/${row.total}`);
  out.first_pass_verdict_rate = verdictParts.length === 0 ? UNKNOWN : verdictParts.join(",");

  const month = new Date(now).toISOString().slice(0, 7);
  const filed = (label: string) =>
    data.issues.filter((i) => i.createdAt.startsWith(month) && i.labels.some((l) => l.toLowerCase() === label)).length;
  out.p0_filed_this_month = String(filed("p0"));
  out.p1_filed_this_month = String(filed("p1"));

  const bad = prs.filter(
    (p) => p.closingIssue?.reopened || /hotfix/i.test(p.title) || p.labels.some((l) => /hotfix/i.test(l)),
  ).length;
  out.reopened_or_hotfix_rate = rate(bad, prs.length);
  out.reopened_or_hotfix_rate_n = String(prs.length);

  const minutes = (from?: string | null, to?: string | null): number | null => {
    if (!from || !to) return null;
    const m = (Date.parse(to) - Date.parse(from)) / 60000;
    return Number.isFinite(m) && m >= 0 ? m : null;
  };
  const samples: Record<string, { v: number; verified: boolean }[]> = { queue: [], build: [], merge: [] };
  let verified = 0;
  for (const p of prs) {
    const ready = p.closingIssue?.readyAt;
    const dispatched = p.closingIssue ? dispatches.get(p.closingIssue.number) : undefined;
    const stage = {
      queue: minutes(ready, dispatched),
      build: minutes(dispatched, p.firstChecksAt),
      merge: minutes(p.firstChecksAt, p.mergedAt),
    };
    const full = stage.queue !== null && stage.build !== null && stage.merge !== null;
    if (full) verified++;
    for (const [k, v] of Object.entries(stage)) if (v !== null) samples[k].push({ v, verified: full });
  }
  out.stage_samples = String(prs.length);
  out.stage_samples_verified = String(verified);
  for (const stage of ["queue", "build", "merge"]) {
    const v = samples[stage].map((x) => x.v);
    out[`median_stage_${stage}_minutes`] = num(median(v));
    out[`median_stage_${stage}_minutes_n`] = String(v.length);
    out[`p75_stage_${stage}_minutes`] = num(percentile(v, 0.75));
    out[`max_stage_${stage}_minutes`] = num(v.length ? Math.max(...v) : null);
    out[`stage_${stage}_verified`] = String(samples[stage].filter((x) => x.verified).length);
  }

  const budget: Record<string, number[]> = { build: [], review: [], verify: [], merge: [], total: [] };
  const hits = { S: { hit: 0, total: 0 }, M: { hit: 0, total: 0 }, L: { hit: 0, total: 0 } };
  for (const p of prs) {
    const dispatched = p.closingIssue ? dispatches.get(p.closingIssue.number) : undefined;
    const start = dispatched ?? p.createdAt ?? null;
    const stage = {
      build: minutes(start, p.firstChecksAt),
      review: minutes(p.firstChecksAt, p.reviewPassAt),
      verify: minutes(p.reviewPassAt, p.verdictPassAt),
      merge: minutes(p.verdictPassAt, p.mergedAt),
      total: minutes(start, p.mergedAt),
    };
    for (const [k, v] of Object.entries(stage)) if (v !== null) budget[k].push(v);
    if (stage.total !== null) {
      const size = p.size ?? "M";
      hits[size].total += 1;
      if (stage.total <= TOTAL_BUDGET_MINUTES[size]) hits[size].hit += 1;
    }
  }
  for (const [stage, v] of Object.entries(budget)) {
    out[`median_budget_${stage}_minutes`] = num(median(v));
    out[`median_budget_${stage}_minutes_n`] = String(v.length);
  }
  for (const size of ["S", "M", "L"] as const) {
    const row = hits[size];
    out[`budget_hit_rate_${size}`] = `${rate(row.hit, row.total)}/${row.total}`;
  }
  const bySize: Record<string, number[]> = { S: [], M: [], L: [] };
  for (const p of prs) {
    const a = p.closingIssue ? starts.get(p.closingIssue.number) : undefined;
    const b = starts.get(p.number); // verifier rows are often keyed by the PR number
    if (a === undefined && b === undefined) continue;
    const n = (a ?? 0) + (b ?? 0);
    const sizeOf = (labels: string[]) => labels.map((l) => l.match(/^size:([SML])$/i)?.[1].toUpperCase()).find(Boolean);
    const size = sizeOf(p.labels) ?? sizeOf(p.closingIssue?.labels ?? []) ?? "M"; // PR label, then issue label (as pr-review.sh)
    bySize[size].push(n);
  }
  for (const [size, v] of Object.entries(bySize)) {
    const k = `worker_starts_per_pr_${size.toLowerCase()}`;
    out[`${k}_median`] = num(median(v));
    out[`${k}_p90`] = num(percentile(v, 0.9));
    out[`${k}_max`] = num(v.length ? Math.max(...v) : null);
    out[`${k}_n`] = String(v.length);
  }

  // P0 and pipeline bottleneck detectors (#3352)
  const p0CycleMins: number[] = [];
  let p0CycleBreaches = 0;
  let allowedFilesTestBounces = 0;
  let mechanicalRedesignKills = 0;
  let dupChecksPairs = 0;
  let dupChecksMax = 0;

  for (const p of prs) {
    const isP0 = hasP0Label(p.labels) || hasP0Label(p.closingIssue?.labels);
    if (isP0) {
      const cycle = minutes(p.createdAt, p.mergedAt);
      if (cycle !== null) p0CycleMins.push(cycle);
      if ((cycle !== null && cycle > P0_CYCLE_TIME_MAX_MINUTES) || (p.reviewFailRounds ?? 0) > P0_REWORK_MAX_ROUNDS) {
        p0CycleBreaches += 1;
      }
    }
    if (p.allowedFilesTestBounce) allowedFilesTestBounces += 1;
    if (p.mechanicalRedesignKill) mechanicalRedesignKills += 1;
    if (p.duplicateChecksPassCount) {
      dupChecksPairs += p.duplicateChecksPassCount;
      if ((p.duplicateChecksPassMax ?? 0) > dupChecksMax) dupChecksMax = p.duplicateChecksPassMax ?? 0;
    }
  }
  for (const cp of data.closedUnmergedPrs ?? []) {
    if (cp.closedAt) {
      const ct = Date.parse(cp.closedAt);
      if (!Number.isFinite(ct) || ct < since || ct > now) continue;
    }
    if (cp.allowedFilesTestBounce) allowedFilesTestBounces += 1;
    if (cp.mechanicalRedesignKill) mechanicalRedesignKills += 1;
  }

  out.p0_cycle_time_median_minutes = num(median(p0CycleMins));
  out.p0_cycle_time_max_minutes = num(p0CycleMins.length ? Math.max(...p0CycleMins) : null);
  out.p0_cycle_time_n = String(p0CycleMins.length);
  out.p0_cycle_time_breaches = String(p0CycleBreaches);
  out.allowed_files_test_bounces = String(allowedFilesTestBounces);
  out.mechanical_redesign_kills = String(mechanicalRedesignKills);
  out.duplicate_head_checks_per_sha = String(dupChecksPairs);
  out.duplicate_head_checks_per_sha_max = String(dupChecksMax);

  const openIssues = data.openIssues ?? data.issues.filter((i) => i.state === "OPEN");
  const openPrs = data.openPrs ?? [];
  out.p0_overlap_downstream_starvation = String(countP0OverlapStarvation(openIssues, openPrs, now, repo));

  return out;
}

// Rows are issue<TAB>dispatched_at, optionally followed by <TAB>owner/repo<TAB>role (legacy rows have no repo; a blank repo column also matches any repo).
export function parseDispatches(text: string, repo?: string): Map<number, string> {
  const out = new Map<number, string>();
  for (const line of text.split("\n").slice(1)) {
    const [issue, at, rowRepo] = line.split("\t").map((x) => x?.trim());
    if (repo && rowRepo && rowRepo.toLowerCase() !== repo.toLowerCase()) continue;
    const n = Number(issue);
    if (!Number.isInteger(n) || !at || !Number.isFinite(Date.parse(at))) continue;
    const prev = out.get(n);
    if (!prev || Date.parse(at) < Date.parse(prev)) out.set(n, at);
  }
  return out;
}

// Worker starts per issue: every start appends one row, so the row count is the start count.
export function countDispatches(text: string, repo?: string): Map<number, number> {
  const out = new Map<number, number>();
  for (const line of text.split("\n").slice(1)) {
    const [issue, at, rowRepo] = line.split("\t").map((x) => x?.trim());
    if (repo && rowRepo && rowRepo.toLowerCase() !== repo.toLowerCase()) continue;
    const n = Number(issue);
    if (!Number.isInteger(n) || !at || !Number.isFinite(Date.parse(at))) continue;
    out.set(n, (out.get(n) ?? 0) + 1);
  }
  return out;
}

function gh(args: string[]): unknown {
  const r = Bun.spawnSync(["gh", ...args]);
  if (r.exitCode !== 0) throw new Error(`gh ${args.join(" ")} failed: ${r.stderr.toString().trim()}`);
  return JSON.parse(r.stdout.toString() || "null");
}

const PR_QUERY = `query($q: String!, $owner: String!, $name: String!) {
  search(query: $q, type: ISSUE, first: 100) {
    nodes { ... on PullRequest {
      number title mergedAt createdAt body
      comments(first: 100) { nodes { createdAt body } }
      labels(first: 10) { nodes { name } }
      commits(first: 1) { nodes { commit { checkSuites(first: 5, filterBy: { appId: 15368 }) { nodes {
        checkRuns(first: 20) { nodes { conclusion completedAt } } } } } } }
      closingIssuesReferences(first: 1) { nodes { number
        labels(first: 20) { nodes { name } }
        timelineItems(itemTypes: [LABELED_EVENT, REOPENED_EVENT], first: 20) { nodes {
          __typename ... on LabeledEvent { createdAt label { name } } } } } }
    } }
  }
  repository(owner: $owner, name: $name) {
    openIssues: issues(states: OPEN, first: 100, orderBy: { field: UPDATED_AT, direction: DESC }) {
      nodes {
        number createdAt body
        labels(first: 20) { nodes { name } }
        assignees(first: 5) { nodes { login } }
        timelineItems(itemTypes: [LABELED_EVENT], last: 20) {
          nodes { ... on LabeledEvent { createdAt label { name } } }
        }
      }
    }
    openPrs: pullRequests(states: OPEN, first: 50, orderBy: { field: UPDATED_AT, direction: DESC }) {
      nodes {
        number title createdAt isDraft body
        labels(first: 10) { nodes { name } }
        files(first: 50) { nodes { path } }
        closingIssuesReferences(first: 5) { nodes { number } }
      }
    }
    closedPrs: pullRequests(states: CLOSED, first: 30, orderBy: { field: UPDATED_AT, direction: DESC }) {
      nodes {
        number title closedAt
        comments(first: 50) { nodes { createdAt body } }
      }
    }
  }
}`;

type Run = { conclusion: string | null; completedAt: string | null };
type RawOpenIssue = {
  number: number;
  createdAt: string;
  body?: string | null;
  labels?: { nodes: { name: string }[] };
  assignees?: { nodes: { login: string }[] };
  timelineItems?: { nodes: { createdAt?: string; label?: { name: string } }[] };
};
type RawOpenPr = {
  number: number;
  title?: string;
  createdAt?: string;
  isDraft?: boolean;
  body?: string | null;
  labels?: { nodes: { name: string }[] };
  files?: { nodes: { path: string }[] };
  closingIssuesReferences?: { nodes: { number: number }[] };
};
type RawClosedPr = {
  number: number;
  title?: string;
  closedAt?: string;
  comments?: { nodes: { createdAt: string; body: string | null }[] };
};
type RawPr = {
  number: number;
  title: string;
  mergedAt: string;
  createdAt?: string;
  body?: string | null;
  comments?: { nodes: { createdAt: string; body: string | null }[] };
  labels: { nodes: { name: string }[] };
  commits: { nodes: { commit: { checkSuites: { nodes: { checkRuns: { nodes: Run[] } }[] } } }[] };
  closingIssuesReferences: {
    nodes: { number: number; labels?: { nodes: { name: string }[] }; timelineItems: { nodes: { __typename: string; createdAt?: string; label?: { name: string } }[] } }[];
  };
};

// The first Verdict PASS, and the newest Review PASS at or before it (or the first Review PASS when no Verdict passed).
export function passTimes(comments: { createdAt: string; body: string | null }[]): Pick<Pr, "reviewPassAt" | "verdictPassAt"> {
  const sorted = [...comments].sort((a, b) => Date.parse(a.createdAt) - Date.parse(b.createdAt));
  const first = (c: { body: string | null }) => (c.body ?? "").split("\n")[0];
  const verdict = sorted.find((c) => /^Verdict: PASS(\+NOTES)?\b/.test(first(c)));
  const reviews = sorted.filter((c) => /^Review: PASS\b/.test(first(c)));
  const review = verdict
    ? reviews.filter((c) => Date.parse(c.createdAt) <= Date.parse(verdict.createdAt)).at(-1)
    : reviews[0];
  return { reviewPassAt: review?.createdAt ?? null, verdictPassAt: verdict?.createdAt ?? null };
}

export function sizeOf(labels: string[]): "S" | "M" | "L" {
  return labels.includes("size:S") ? "S" : labels.includes("size:L") ? "L" : "M";
}

function builderAndVerdict(p: RawPr): Partial<Pr> {
  const matches = [...(p.body ?? "").matchAll(/^Builder:\s*agent=(\S+)\s+model=(\S+)/gm)];
  const match = matches.at(-1);
  const comments = [...(p.comments?.nodes ?? [])].sort(
    (a, b) => Date.parse(a.createdAt) - Date.parse(b.createdAt),
  );
  let firstVerdict: Pr["firstVerdict"];
  for (const comment of comments) {
    const line = (comment.body ?? "").split("\n")[0];
    const verdict = line.match(/^Verdict:\s*(PASS\+NOTES|PASS|FAIL)\b/);
    if (verdict) {
      firstVerdict = verdict[1] as Pr["firstVerdict"];
      break;
    }
  }
  const extra: Partial<Pr> = {};
  if (match) {
    extra.builderAgent = match[1];
    extra.builderModel = match[2];
  }
  if (firstVerdict) extra.firstVerdict = firstVerdict;
  return extra;
}

export function toPr(p: RawPr): Pr {
  const runs = (p.commits.nodes[0]?.commit.checkSuites.nodes ?? []).flatMap((s) => s.checkRuns.nodes);
  const done = runs.filter((r) => r.conclusion && r.completedAt);
  const conclusion = done.length === 0 ? null : done.some((r) => r.conclusion === "FAILURE") ? "failure" : "success";
  const firstChecksAt = done.map((r) => r.completedAt as string).sort()[0] ?? null;
  const issue = p.closingIssuesReferences.nodes[0];
  const events = issue?.timelineItems.nodes ?? [];
  const ready = events.find((e) => e.__typename === "LabeledEvent" && e.label?.name === "ready-for-agent");
  return {
    number: p.number,
    title: p.title,
    mergedAt: p.mergedAt,
    labels: p.labels.nodes.map((l) => l.name),
    firstChecksConclusion: conclusion,
    firstChecksAt,
    closingIssue: issue
      ? { number: issue.number, readyAt: ready?.createdAt ?? null, reopened: events.some((e) => e.__typename === "ReopenedEvent"), ...(issue.labels ? { labels: issue.labels.nodes.map((l) => l.name) } : {}) }
      : null,
    createdAt: p.createdAt,
    size: sizeOf(issue?.labels?.nodes.map((l) => l.name) ?? []),
    ...passTimes(p.comments?.nodes ?? []),
    ...builderAndVerdict(p),
    ...analyzePrComments(p.comments?.nodes ?? []),
  };
}

export function fetchData(repo: string, days: number): Data {
  const now = process.env.TEAM_AUDIT_NOW ? new Date(process.env.TEAM_AUDIT_NOW) : new Date(); // fixed clock for tests
  const since = new Date(now.getTime() - days * 86400000).toISOString().slice(0, 10);
  const monthStart = now.toISOString().slice(0, 7) + "-01";
  const [owner = "", name = ""] = repo.split("/");
  const res = gh([
    "api", "graphql", "-f", `query=${PR_QUERY}`, "-f", `q=repo:${repo} is:pr is:merged merged:>=${since}`,
    "-f", `owner=${owner}`, "-f", `name=${name}`,
  ]) as {
    data: {
      search: { nodes: RawPr[] };
      repository?: {
        openIssues?: { nodes: RawOpenIssue[] };
        openPrs?: { nodes: RawOpenPr[] };
        closedPrs?: { nodes: RawClosedPr[] };
      };
    };
  };
  const prs = res.data.search.nodes.filter((p) => p && p.number).map(toPr);
  const openIssues: Issue[] = (res.data.repository?.openIssues?.nodes ?? [])
    .filter((i) => i && i.number)
    .map((i) => {
      const readyEvents = (i.timelineItems?.nodes ?? [])
        .filter((e) => e?.label?.name === "ready-for-agent" && e.createdAt)
        .map((e) => e.createdAt as string)
        .sort();
      return {
        number: i.number,
        createdAt: i.createdAt,
        labels: (i.labels?.nodes ?? []).map((l) => l.name),
        state: "OPEN",
        body: i.body ?? "",
        assignees: (i.assignees?.nodes ?? []).map((a) => a.login),
        readyAt: readyEvents.at(-1) ?? null,
      };
    });
  const openPrs: OpenPr[] = (res.data.repository?.openPrs?.nodes ?? [])
    .filter((p) => p && p.number)
    .map((p) => ({
      number: p.number,
      title: p.title,
      createdAt: p.createdAt,
      isDraft: p.isDraft,
      body: p.body ?? "",
      labels: (p.labels?.nodes ?? []).map((l) => l.name),
      files: (p.files?.nodes ?? []).map((f) => f.path),
      closingIssueNumbers: (p.closingIssuesReferences?.nodes ?? []).map((c) => c.number),
    }));
  const closedUnmergedPrs: ClosedUnmergedPr[] = (res.data.repository?.closedPrs?.nodes ?? [])
    .filter((p) => p && p.number)
    .map((p) => {
      const analysis = analyzePrComments(p.comments?.nodes ?? []);
      return {
        number: p.number,
        title: p.title,
        closedAt: p.closedAt,
        ...(analysis.allowedFilesTestBounce ? { allowedFilesTestBounce: true } : {}),
        ...(analysis.mechanicalRedesignKill ? { mechanicalRedesignKill: true } : {}),
      };
    });
  const issues = (gh([
    "issue", "list", "--repo", repo, "--state", "all", "--limit", "500",
    "--search", `created:>=${monthStart}`, "--json", "number,createdAt,labels",
  ]) as { number: number; createdAt: string; labels: { name: string }[] }[]).map((i) => ({
    number: i.number,
    createdAt: i.createdAt,
    labels: i.labels.map((l) => l.name),
  }));
  return { now: now.toISOString(), prs, issues, openIssues, openPrs, closedUnmergedPrs };
}

function main(argv: string[]): number {
  const opt = (name: string): string | undefined => {
    const i = argv.indexOf(name);
    return i >= 0 ? argv[i + 1] : undefined;
  };
  const repo = opt("--repo");
  const fixture = opt("--fixture");
  const days = Number(opt("--days") ?? 7);
  if ((!repo && !fixture) || !Number.isFinite(days) || days <= 0) {
    console.error("usage: team-audit-metrics.ts --repo <owner/name> [--days <n>] [--json] [--dispatches <tsv>]");
    return 2;
  }
  try {
    const data = fixture ? (JSON.parse(readFileSync(fixture, "utf8")) as Data) : fetchData(repo as string, days);
    const log = opt("--dispatches");
    const text = log ? readFileSync(log, "utf8") : "";
    const metrics = computeMetrics(data, days, parseDispatches(text, repo), countDispatches(text, repo), repo);
    if (argv.includes("--json")) console.log(JSON.stringify(metrics, null, 2));
    else for (const [k, v] of Object.entries(metrics)) console.log(`${k}=${v}`);
    return 0;
  } catch (e) {
    console.error(`team-audit-metrics: ${(e as Error).message}`);
    return 1;
  }
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
