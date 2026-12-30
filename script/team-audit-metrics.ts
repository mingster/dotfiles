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

export type PrComment = { createdAt: string; body: string | null; isMinimized?: boolean };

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
  reviewFailCount?: number;
  allowedFilesTestBounce?: boolean;
  mechanicalRedesignKill?: boolean;
  duplicateHeadChecksCount?: number;
};

export type ClosedUnmergedPr = {
  number: number;
  title: string;
  closedAt: string;
  labels?: string[];
  comments?: PrComment[];
  allowedFilesTestBounce?: boolean;
  mechanicalRedesignKill?: boolean;
  duplicateHeadChecksCount?: number;
};

export type OpenPr = {
  number: number;
  title?: string;
  createdAt?: string;
  labels?: string[];
  files?: string[];
  closingIssueNumbers?: number[];
  comments?: PrComment[];
};

export const TOTAL_BUDGET_MINUTES = { S: 30, M: 45, L: 60 } as const;
export const P0_CYCLE_TIME_LIMIT_MINUTES = 30;
export const P0_REWORK_LIMIT = 1;
export const P0_STARVATION_WAIT_MINUTES = 20;

export type Issue = {
  number: number;
  createdAt: string;
  labels: string[];
  state?: string;
  body?: string;
  readyAt?: string | null;
};

export type Data = {
  now: string;
  prs: Pr[];
  issues: Issue[];
  closedUnmergedPrs?: ClosedUnmergedPr[];
  openPrs?: OpenPr[];
};

const UNKNOWN = "unknown";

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

const REVIEW_FAIL_LINE_RE = /^Review:\s*FAIL\b/;
const CHECKS_PASS_LINE_RE = /^Checks:\s*PASS\b/;
const HEAD_SHA_RE = /\bhead=([0-9a-f]{7,40})\b/i;
const MECHANICAL_CLASS_RE = /^Class:\s*mechanical\b/m;
const REDESIGN_DUE_RE = /(?:^|\n)Redesign due:/;
const ALLOWED_FILES_BOUNCE_RE = /\b(?:allowed files|outside allowed|not in allowed|out of allowed|scope violation|allowlist)\b/i;
const TEST_OR_SEED_FILE_RE =
  /(?:\btests?\/|\b__tests__\b|\bfixtures?\/|\bseed(?:er|s|ing)?\b|[\w.-]+\.(?:test|spec)\.[a-z0-9]+|\btest_[\w.-]+\.py\b|[\w.-]+_test\.[a-z0-9]+)/i;
const BOUNCE_CONTEXT_RE = /(?:^(?:Review|Verdict|Checks):\s*FAIL\b|\bSHIP REFUSED\b|\bbrief-lint\b)/m;
const BLOCKED_BY_LINE_RE = /^\s*(?:[-*]\s+)?blocked by\b:?(?!\s+red gate\b)(.*)$/i;
const BLOCKED_BY_HEADING_RE = /^#{1,6}\s*blocked by\b:?(.*)$/i;
const ANY_HEADING_RE = /^#{1,6}\s/;
const ISSUE_REF_RE = /(?:[\w.-]+\/[\w.-]+)?#(\d+)\b/g;
const ALLOWED_START_RE = /^(?:## Allowed files\b|(?:\*\*Allowed files:\*\*|Allowed files:)(.*))/i;
const ALLOWED_STOP_RE = /^(?:#|(?:- )?\*\*[^*]+:\*\*|[A-Z][A-Za-z -]*: )/;
const CLAIM_LABEL = "status:\u9032\u884c\u4e2d";

export function isP0Labels(labels: string[] | undefined): boolean {
  return (labels ?? []).some((l) => l.toLowerCase() === "p0");
}

export function isP0Pr(p: Pick<Pr, "labels" | "closingIssue">): boolean {
  return isP0Labels(p.labels) || isP0Labels(p.closingIssue?.labels);
}

export function analyzePrComments(comments: PrComment[]): {
  reviewFailCount: number;
  allowedFilesTestBounce: boolean;
  mechanicalRedesignKill: boolean;
  duplicateHeadChecksCount: number;
} {
  let reviewFailCount = 0;
  let mechanicalFailCount = 0;
  let allowedFilesTestBounce = false;
  let hasRedesignDue = false;
  let redesignOnMechanicalComment = false;
  const checksPassBySha = new Map<string, number>();

  for (const comment of comments) {
    if (comment.isMinimized) continue;
    const body = comment.body ?? "";
    const firstLine = (body.split("\n")[0] ?? "").trim();
    const isReviewFail = REVIEW_FAIL_LINE_RE.test(firstLine);
    const isMechanical = MECHANICAL_CLASS_RE.test(body);
    if (isReviewFail) {
      reviewFailCount += 1;
      if (isMechanical) mechanicalFailCount += 1;
    }
    if (REDESIGN_DUE_RE.test(body)) {
      hasRedesignDue = true;
      if (isMechanical) redesignOnMechanicalComment = true;
    }
    if (
      BOUNCE_CONTEXT_RE.test(body) &&
      ALLOWED_FILES_BOUNCE_RE.test(body) &&
      TEST_OR_SEED_FILE_RE.test(body)
    ) {
      allowedFilesTestBounce = true;
    }
    if (CHECKS_PASS_LINE_RE.test(firstLine)) {
      const m = firstLine.match(HEAD_SHA_RE);
      if (m) {
        const sha = m[1].toLowerCase();
        checksPassBySha.set(sha, (checksPassBySha.get(sha) ?? 0) + 1);
      }
    }
  }

  let duplicateHeadChecksCount = 0;
  for (const count of checksPassBySha.values()) {
    if (count >= 2) duplicateHeadChecksCount += 1;
  }
  const mechanicalRedesignKill =
    hasRedesignDue &&
    (redesignOnMechanicalComment || (reviewFailCount > 0 && mechanicalFailCount === reviewFailCount));

  return {
    reviewFailCount,
    allowedFilesTestBounce,
    mechanicalRedesignKill,
    duplicateHeadChecksCount,
  };
}

export function parseBlockedByRefs(body: string | undefined, selfNumber?: number): number[] {
  const refs: number[] = [];
  let inSection = false;
  for (const line of (body ?? "").split("\n")) {
    const trimmed = line.trim();
    let text: string | null = null;
    if (ANY_HEADING_RE.test(trimmed)) {
      const hm = trimmed.match(BLOCKED_BY_HEADING_RE);
      inSection = hm !== null;
      if (hm) text = hm[1] ?? "";
    } else {
      const lm = line.match(BLOCKED_BY_LINE_RE);
      if (lm) text = lm[1] ?? "";
      else if (inSection) text = line;
    }
    if (!text || !text.trim()) continue;
    for (const m of text.matchAll(ISSUE_REF_RE)) {
      const n = Number(m[1]);
      if (Number.isInteger(n) && n !== selfNumber && !refs.includes(n)) refs.push(n);
    }
  }
  return refs;
}

function expandBraces(path: string): string[] {
  const m = path.match(/\{([^{},]+(?:,[^{},]+)+)\}/);
  if (!m) return [path];
  const prefix = path.slice(0, m.index ?? 0);
  const suffix = path.slice((m.index ?? 0) + m[0].length);
  return m[1].split(",").flatMap((opt) => expandBraces(prefix + opt.trim() + suffix));
}

export function parseAllowedFiles(body: string | undefined): string[] {
  const stripped = (body ?? "").replace(/^```[\s\S]*?^```/gm, "");
  const out: string[] = [];
  let inside = false;
  for (const rawLine of stripped.split("\n")) {
    let line = rawLine;
    const start = line.match(ALLOWED_START_RE);
    if (start) {
      inside = true;
      line = start[1] ?? "";
    } else if (ALLOWED_STOP_RE.test(line)) {
      inside = false;
    }
    if (!inside) continue;
    const cleaned = line.replace(/\(\s*via\b[^)]*\)/gi, "");
    for (const tok of cleaned.split(/\s+/)) {
      const candidate = tok.replace(/^[-*([`"']+/, "").replace(/[.,;:)\]`"']+$/, "");
      if (!candidate || candidate === "N/A") continue;
      for (const expanded of expandBraces(candidate)) {
        if (expanded !== "N/A" && (/\/|\.[A-Za-z0-9]+$/.test(expanded)) && !out.includes(expanded)) {
          out.push(expanded);
        }
      }
    }
  }
  return out;
}

function isSharedPath(path: string): boolean {
  const norm = path.replace(/^\.?\//, "");
  return (
    norm === "changelog.d" ||
    norm.startsWith("changelog.d/") ||
    norm.startsWith("locales/") ||
    norm.includes("/locales/")
  );
}

function normalizeOverlapPath(path: string): string {
  const norm = path.replace(/^\.?\//, "");
  if (/\/\*+$/.test(norm)) return norm.replace(/\/\*+$/, "/");
  return norm;
}

function pathsOverlap(a: string[], b: string[]): boolean {
  const cleanA = a.map(normalizeOverlapPath).filter((p) => p && !isSharedPath(p));
  const cleanB = b.map(normalizeOverlapPath).filter((p) => p && !isSharedPath(p));
  for (const pa of cleanA) {
    for (const pb of cleanB) {
      if (pa === pb) return true;
      if (pa.endsWith("/") && pb.startsWith(pa)) return true;
      if (pb.endsWith("/") && pa.startsWith(pb)) return true;
    }
  }
  return false;
}

export function detectP0OverlapStarvation(
  issues: Issue[],
  openPrs: OpenPr[],
  nowMs: number,
): { issueNumber: number; waitMinutes: number; dependents: number; blocker: string; blockerDependents: number }[] {
  const openIssues = issues.filter((i) => !i.state || i.state.toUpperCase() === "OPEN");
  const dependents = new Map<number, Set<number>>();
  for (const issue of openIssues) {
    for (const ref of parseBlockedByRefs(issue.body, issue.number)) {
      const set = dependents.get(ref) ?? new Set<number>();
      set.add(issue.number);
      dependents.set(ref, set);
    }
  }

  const claimed = openIssues.filter((i) => i.labels.includes(CLAIM_LABEL));
  const hits: { issueNumber: number; waitMinutes: number; dependents: number; blocker: string; blockerDependents: number }[] = [];

  for (const issue of openIssues) {
    if (!isP0Labels(issue.labels)) continue;
    if (issue.labels.includes(CLAIM_LABEL)) continue;
    const depCount = dependents.get(issue.number)?.size ?? 0;
    if (depCount < 1) continue;
    const waitStart = Date.parse(issue.readyAt ?? issue.createdAt);
    if (!Number.isFinite(waitStart)) continue;
    const waitMinutes = (nowMs - waitStart) / 60000;
    if (waitMinutes <= P0_STARVATION_WAIT_MINUTES) continue;
    const mine = parseAllowedFiles(issue.body);
    if (mine.length === 0) continue;

    let matchedBlocker: { label: string; deps: number } | null = null;
    for (const other of claimed) {
      if (other.number === issue.number) continue;
      const otherDeps = dependents.get(other.number)?.size ?? 0;
      if (otherDeps >= depCount) continue;
      if (pathsOverlap(mine, parseAllowedFiles(other.body))) {
        matchedBlocker = { label: `#${other.number}`, deps: otherDeps };
        break;
      }
    }
    if (!matchedBlocker) {
      for (const pr of openPrs) {
        if ((pr.closingIssueNumbers ?? []).includes(issue.number)) continue;
        const prDeps = Math.max(0, ...(pr.closingIssueNumbers ?? []).map((n) => dependents.get(n)?.size ?? 0));
        if (prDeps >= depCount) continue;
        if (pathsOverlap(mine, pr.files ?? [])) {
          matchedBlocker = { label: `PR #${pr.number}`, deps: prDeps };
          break;
        }
      }
    }
    if (matchedBlocker) {
      hits.push({
        issueNumber: issue.number,
        waitMinutes: Math.round(waitMinutes * 10) / 10,
        dependents: depCount,
        blocker: matchedBlocker.label,
        blockerDependents: matchedBlocker.deps,
      });
    }
  }
  return hits;
}

export function computeMetrics(
  data: Data,
  days = 7,
  dispatches: Map<number, string> = new Map(),
  starts: Map<number, number> = new Map(),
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

  // P0 and pipeline bottleneck detectors (#3352).
  const p0Prs = prs.filter(isP0Pr);
  const p0CycleMins: number[] = [];
  const p0Reworks: number[] = [];
  let p0Breaches = 0;
  for (const p of p0Prs) {
    const cycle = minutes(p.createdAt, p.mergedAt);
    if (cycle !== null) p0CycleMins.push(cycle);
    const rework = p.reviewFailCount ?? 0;
    p0Reworks.push(rework);
    if ((cycle !== null && cycle > P0_CYCLE_TIME_LIMIT_MINUTES) || rework > P0_REWORK_LIMIT) {
      p0Breaches += 1;
    }
  }
  out.p0_cycle_time_median_minutes = num(median(p0CycleMins));
  out.p0_cycle_time_max_minutes = num(p0CycleMins.length ? Math.max(...p0CycleMins) : null);
  out.p0_cycle_time_n = String(p0Prs.length);
  out.p0_cycle_time_breaches = String(p0Breaches);
  out.p0_rework_max = num(p0Reworks.length ? Math.max(...p0Reworks) : null);

  let allowedFilesTestBounces = 0;
  let mechanicalRedesignKills = 0;
  let duplicateHeadChecksPerSha = 0;
  for (const p of prs) {
    if (p.allowedFilesTestBounce) allowedFilesTestBounces += 1;
    if (p.mechanicalRedesignKill) mechanicalRedesignKills += 1;
    duplicateHeadChecksPerSha += p.duplicateHeadChecksCount ?? 0;
  }
  const closedUnmerged = (data.closedUnmergedPrs ?? []).filter((p) => {
    const t = Date.parse(p.closedAt);
    return t >= since && t <= now;
  });
  for (const p of closedUnmerged) {
    const analyzed = p.comments ? analyzePrComments(p.comments) : null;
    if (p.allowedFilesTestBounce || analyzed?.allowedFilesTestBounce) allowedFilesTestBounces += 1;
    if (p.mechanicalRedesignKill || analyzed?.mechanicalRedesignKill) mechanicalRedesignKills += 1;
    duplicateHeadChecksPerSha += p.duplicateHeadChecksCount ?? analyzed?.duplicateHeadChecksCount ?? 0;
  }
  for (const p of data.openPrs ?? []) {
    if (!p.comments) continue;
    const analyzed = analyzePrComments(p.comments);
    if (analyzed.allowedFilesTestBounce) allowedFilesTestBounces += 1;
    if (analyzed.mechanicalRedesignKill) mechanicalRedesignKills += 1;
    duplicateHeadChecksPerSha += analyzed.duplicateHeadChecksCount;
  }
  out.allowed_files_test_bounces = String(allowedFilesTestBounces);
  out.mechanical_redesign_kills = String(mechanicalRedesignKills);
  out.duplicate_head_checks_per_sha = String(duplicateHeadChecksPerSha);

  const starvation = detectP0OverlapStarvation(data.issues, data.openPrs ?? [], now);
  out.p0_overlap_downstream_starvation = String(starvation.length);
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

const PR_QUERY = `query($q: String!, $qOpen: String!, $qClosed: String!) {
  search(query: $q, type: ISSUE, first: 100) {
    nodes { ... on PullRequest {
      number title mergedAt createdAt body
      comments(first: 100) { nodes { createdAt body isMinimized } }
      labels(first: 10) { nodes { name } }
      commits(first: 1) { nodes { commit { checkSuites(first: 5, filterBy: { appId: 15368 }) { nodes {
        checkRuns(first: 20) { nodes { conclusion completedAt } } } } } } }
      closingIssuesReferences(first: 1) { nodes { number
        labels(first: 20) { nodes { name } }
        timelineItems(itemTypes: [LABELED_EVENT, REOPENED_EVENT], first: 20) { nodes {
          __typename ... on LabeledEvent { createdAt label { name } } } } } }
    } }
  }
  openPrs: search(query: $qOpen, type: ISSUE, first: 50) {
    nodes { ... on PullRequest {
      number title createdAt
      labels(first: 10) { nodes { name } }
      files(first: 50) { nodes { path } }
      closingIssuesReferences(first: 5) { nodes { number } }
      comments(first: 50) { nodes { createdAt body isMinimized } }
    } }
  }
  closedUnmergedPrs: search(query: $qClosed, type: ISSUE, first: 50) {
    nodes { ... on PullRequest {
      number title closedAt
      labels(first: 10) { nodes { name } }
      comments(first: 50) { nodes { createdAt body isMinimized } }
    } }
  }
}`;

type Run = { conclusion: string | null; completedAt: string | null };
type RawPr = {
  number: number;
  title: string;
  mergedAt: string;
  createdAt?: string;
  body?: string | null;
  comments?: { nodes: PrComment[] };
  labels: { nodes: { name: string }[] };
  commits: { nodes: { commit: { checkSuites: { nodes: { checkRuns: { nodes: Run[] } }[] } } }[] };
  closingIssuesReferences: {
    nodes: { number: number; labels?: { nodes: { name: string }[] }; timelineItems: { nodes: { __typename: string; createdAt?: string; label?: { name: string } }[] } }[];
  };
};
type RawOpenPr = {
  number?: number;
  title?: string;
  createdAt?: string;
  labels?: { nodes: { name: string }[] };
  files?: { nodes: { path: string }[] };
  closingIssuesReferences?: { nodes: { number: number }[] };
  comments?: { nodes: PrComment[] };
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
  const commentStats = analyzePrComments(p.comments?.nodes ?? []);
  const detectorFields: Partial<Pr> = {};
  if (commentStats.reviewFailCount > 0) detectorFields.reviewFailCount = commentStats.reviewFailCount;
  if (commentStats.allowedFilesTestBounce) detectorFields.allowedFilesTestBounce = true;
  if (commentStats.mechanicalRedesignKill) detectorFields.mechanicalRedesignKill = true;
  if (commentStats.duplicateHeadChecksCount > 0) {
    detectorFields.duplicateHeadChecksCount = commentStats.duplicateHeadChecksCount;
  }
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
    ...detectorFields,
  };
}

type RawClosedUnmergedPr = {
  number?: number;
  title?: string;
  closedAt?: string;
  labels?: { nodes: { name: string }[] };
  comments?: { nodes: PrComment[] };
};

export function fetchData(repo: string, days: number): Data {
  const now = process.env.TEAM_AUDIT_NOW ? new Date(process.env.TEAM_AUDIT_NOW) : new Date(); // fixed clock for tests
  const since = new Date(now.getTime() - days * 86400000).toISOString().slice(0, 10);
  const monthStart = now.toISOString().slice(0, 7) + "-01";
  const res = gh([
    "api",
    "graphql",
    "-f",
    `query=${PR_QUERY}`,
    "-f",
    `q=repo:${repo} is:pr is:merged merged:>=${since}`,
    "-f",
    `qOpen=repo:${repo} is:pr is:open`,
    "-f",
    `qClosed=repo:${repo} is:pr is:closed is:unmerged closed:>=${since}`,
  ]) as {
    data: {
      search: { nodes: RawPr[] };
      openPrs?: { nodes: RawOpenPr[] };
      closedUnmergedPrs?: { nodes: RawClosedUnmergedPr[] };
    };
  };
  const prs = res.data.search.nodes.filter((p) => p && p.number).map(toPr);
  const openPrs: OpenPr[] = (res.data.openPrs?.nodes ?? [])
    .filter((p): p is RawOpenPr & { number: number } => Boolean(p && p.number))
    .map((p) => ({
      number: p.number,
      title: p.title,
      createdAt: p.createdAt,
      labels: (p.labels?.nodes ?? []).map((l) => l.name),
      files: (p.files?.nodes ?? []).map((f) => f.path),
      closingIssueNumbers: (p.closingIssuesReferences?.nodes ?? []).map((i) => i.number),
      comments: p.comments?.nodes ?? [],
    }));
  const closedUnmergedPrs: ClosedUnmergedPr[] = (res.data.closedUnmergedPrs?.nodes ?? [])
    .filter((p): p is RawClosedUnmergedPr & { number: number; closedAt: string } => Boolean(p && p.number && p.closedAt))
    .map((p) => ({
      number: p.number,
      title: p.title ?? "",
      closedAt: p.closedAt,
      labels: (p.labels?.nodes ?? []).map((l) => l.name),
      comments: p.comments?.nodes ?? [],
    }));
  const issues = (gh([
    "issue", "list", "--repo", repo, "--state", "all", "--limit", "500",
    "--search", `created:>=${monthStart}`, "--json", "number,createdAt,labels,state,body",
  ]) as { number: number; createdAt: string; labels: { name: string }[]; state?: string; body?: string }[]).map((i) => ({
    number: i.number,
    createdAt: i.createdAt,
    labels: i.labels.map((l) => l.name),
    ...(i.state ? { state: i.state } : {}),
    ...(i.body ? { body: i.body } : {}),
  }));
  return {
    now: now.toISOString(),
    prs,
    issues,
    ...(openPrs.length > 0 ? { openPrs } : {}),
    ...(closedUnmergedPrs.length > 0 ? { closedUnmergedPrs } : {}),
  };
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
    const metrics = computeMetrics(data, days, parseDispatches(text, repo), countDispatches(text, repo));
    if (argv.includes("--json")) console.log(JSON.stringify(metrics, null, 2));
    else for (const [k, v] of Object.entries(metrics)) console.log(`${k}=${v}`);
    return 0;
  } catch (e) {
    console.error(`team-audit-metrics: ${(e as Error).message}`);
    return 1;
  }
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
