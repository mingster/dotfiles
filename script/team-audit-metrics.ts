#!/usr/bin/env bun
// Weekly team audit metrics for one repository. One key=value line per metric on stdout.
// Missing data reads "unknown", never zero.
//
// Usage:
//   bun script/team-audit-metrics.ts --repo <owner/name> [--days <n>] [--json] [--dispatches <tsv>]
//   bun script/team-audit-metrics.ts --fixture <data.json> [--dispatches <tsv>] [--json]
//
// --repo makes two gh calls: one GraphQL query for the merged PRs (first commit GitHub Actions
// check runs, app id 15368, the PR body Builder line, the earliest Verdict comment, and the
// closing issue timeline inline; at most 100 PRs) plus open issues, and one gh issue list for
// the month.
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
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

export type VerifierMode = "same-family" | "cross-family";

export type ShipAuditEntry = {
  pr: number;
  verifierMode: VerifierMode;
  verifierModel: string;
  repo?: string;
  mergedAt?: string;
};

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
  verifierMode?: VerifierMode;
  verifierModel?: string;
  hasVerdictFail?: boolean;
  followupDefectWithin72h?: boolean;
  body?: string;
  createdAt?: string;
  size?: "S" | "M" | "L";
  reviewPassAt?: string | null;
  verdictPassAt?: string | null;
  reviewFailCount?: number;
  duplicateChecksPassMax?: number;
  allowedFilesTestBounces?: number;
  mechanicalRedesignKills?: number;
};

export const TOTAL_BUDGET_MINUTES = { S: 30, M: 45, L: 60 } as const;
export const P0_CYCLE_TIME_LIMIT_MINUTES = 30;
export const P0_REVIEW_REWORK_LIMIT = 1;
export const DUPLICATE_CHECKS_PASS_MIN = 2;
export const P0_STARVATION_WAIT_MINUTES = 20;
export const CANARY_FOLLOWUP_WINDOW_HOURS = 72;
export const CANARY_RUBBER_STAMP_THRESHOLD = 0.95;
export const CANARY_RUBBER_STAMP_MIN_PRS = 20;
export const CANARY_FOLLOWUP_MULTIPLIER = 2.0;
export const CANARY_SHADOW_AUDIT_SAMPLE_SIZE = 3;

export type Issue = {
  number: number;
  createdAt: string;
  labels: string[];
  state?: string;
  body?: string;
  allowedFiles?: string[];
  blockedBy?: number[];
};
export type Data = { now: string; repo?: string; prs: Pr[]; issues: Issue[] };

const UNKNOWN = "unknown";
const CLAIM_LABEL = "status:\u9032\u884c\u4e2d";
const READY_LABEL = "ready-for-agent";
const STARVATION_HOLD_LABELS = [
  "blocked",
  "owner",
  "needs-triage",
  "ready-for-human",
  "deferred",
  "needs-elon",
  "needs-redesign",
  "tracking",
  "status:\u7b49\u4f60\u6c7a\u5b9a",
];
const HEAD_RE = /\bhead=([0-9a-f]{7,40})\b/i;
const REVIEW_FAIL_RE = /^Review:\s*FAIL\b/;
const VERDICT_FAIL_RE = /^Verdict:\s*FAIL\b/;
const CHECKS_PASS_RE = /^Checks:\s*PASS\b/;
const ALLOWED_FILES_BOUNCE_RE = /(?:\b(?:outside|not\s+in|not\s+covered\s+by|missing\s+from|exceeds?|violat(?:es?|ed)|omitted\s+from)\b[\s\S]{0,40}\ballowed\s+files\b|\ballowed\s+files\b[\s\S]{0,40}\b(?:bounce[sd]?|reject(?:ed|s)?|refuse[sd]?|block(?:ed|s)?|out\s+of\s+scope|missing|omits?|lacks?)\b)/i;
const TEST_SEED_PATH_RE = /(?:^|[\s/`'"(])(?:tests?|specs?|seeds?|fixtures?)(?:\/|\b)|\.test\.|\.spec\.|_test\.|\btest_[A-Za-z0-9_]+/i;
const REDESIGN_DUE_PATTERN = "^Redesign due:";
const NEEDS_REDESIGN_SIGNAL_PATTERN =
  "(?:^(?:labels?|state|status)\\s*[:=][^\\n]*(?<![A-Za-z0-9_-])needs-redesign(?![A-Za-z0-9_-])" +
  "|^[`'\"]?needs-redesign[`'\"]?\\s*$" +
  "|\\b(?:added|applied|tagged|marked(?:\\s+as)?|escalat(?:ed|ing)\\s+to|moved\\s+to|set\\s+to)\\s+(?:the\\s+)?(?:label\\s+)?[`'\"]?needs-redesign(?![A-Za-z0-9_-]))";
const MECHANICAL_REDESIGN_KILL_RE = new RegExp(
  `(?:${REDESIGN_DUE_PATTERN}|${NEEDS_REDESIGN_SIGNAL_PATTERN}|\\bkill(?:ed|s)?\\b[\\s\\S]{0,40}\\bredesign\\b|\\bmechanical\\b[\\s\\S]{0,40}\\bredesign\\b[\\s\\S]{0,40}\\b(?:kill(?:ed|s)?|stop(?:ped|s)?|refus(?:ed|es)?|clos(?:ed|es)?)\\b|\\b(?:kill(?:ed|s)?|stop(?:ped|s)?|abort(?:ed|s)?)\\b[\\s\\S]{0,40}\\b(?:mechanical|class:\\s*mechanical)\\b)`,
  "im",
);
const KILL_COMMENT_SIGNAL_RE = new RegExp(
  `(?:${REDESIGN_DUE_PATTERN}|${NEEDS_REDESIGN_SIGNAL_PATTERN}|\\b(?:kill(?:ed)?|clos(?:ed|ing)|stop(?:ped)?)\\b)`,
  "im",
);
const BLOCKED_BY_LINE_RE = /^\s*(?:[-*]\s+)?blocked\s+by\b:?(?!\s+(?:red\s+gate|deploy)\b)(.*)$/i;
const BLOCKED_BY_HEADING_RE = /^#{1,6}\s*blocked\s+by\b:?(.*)$/i;
const ISSUE_REF_RE = /(?<![A-Za-z0-9_./-])(?:([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+))?#(\d+)\b/g;
const ALLOWED_START_RE = /^(?:#{1,6}\s*allowed\s+files\b:?|\*\*allowed\s+files:?\*\*|allowed\s+files:)(.*)$/i;
const ALLOWED_STOP_RE = /^(?:#{1,6}\s|\*\*[^*]+:?\*\*|[A-Za-z][A-Za-z ]+:)/;

function hasLabel(labels: string[] | undefined, target: string): boolean {
  const low = target.toLowerCase();
  return (labels ?? []).some((l) => l.toLowerCase() === low);
}

function isP0Pr(p: Pr): boolean {
  return hasLabel(p.labels, "P0") || hasLabel(p.closingIssue?.labels, "P0");
}

export function parseIssueBlockedBy(issue: Issue, repo?: string): number[] {
  if (issue.blockedBy) return issue.blockedBy.filter((n) => Number.isInteger(n) && n !== issue.number);
  const measuredRepo = repo?.trim().toLowerCase() || undefined;
  const refs = new Set<number>();
  let inSection = false;
  for (const line of (issue.body ?? "").split("\n")) {
    const head = line.match(BLOCKED_BY_HEADING_RE);
    let text: string | null = null;
    if (head) {
      inSection = true;
      text = head[1];
    } else {
      if (inSection && /^#{1,6}\s/.test(line)) inSection = false;
      const item = line.match(BLOCKED_BY_LINE_RE);
      if (item) text = item[1];
      else if (inSection && /^\s*[-*]\s+/.test(line)) text = line;
    }
    if (!text) continue;
    for (const m of text.matchAll(ISSUE_REF_RE)) {
      const refRepo = m[1]?.toLowerCase();
      if (refRepo && refRepo !== measuredRepo) continue;
      const n = Number(m[2]);
      if (Number.isInteger(n) && n !== issue.number) refs.add(n);
    }
  }
  return [...refs];
}

function parseIssueAllowedFiles(issue: Issue): string[] {
  if (issue.allowedFiles) return issue.allowedFiles;
  const body = (issue.body ?? "").replace(/^```[\s\S]*?^```/gm, "");
  const out = new Set<string>();
  let inside = false;
  for (const rawLine of body.split("\n")) {
    let line = rawLine;
    const start = line.match(ALLOWED_START_RE);
    if (start) {
      inside = true;
      line = start[1] ?? "";
    } else if (ALLOWED_STOP_RE.test(line)) {
      inside = false;
    }
    if (!inside) continue;
    for (const tok of line.split(/[\s,]+/)) {
      const cleaned = tok.replace(/^[-*([`"']+/, "").replace(/[.,;:)\]`"']+$/, "");
      if (!cleaned || cleaned === "N/A") continue;
      if (/\/|\.[A-Za-z0-9]+$/.test(cleaned)) out.add(cleaned);
    }
  }
  return [...out];
}

function pathsOverlapIgnoringShared(mine: string[], theirs: string[]): boolean {
  const norm = (p: string) => p.trim().replace(/^\.\//, "");
  const shared = (p: string) => {
    const low = norm(p).toLowerCase();
    return low === "changelog.md" || low.startsWith("changelog.d/");
  };
  const meet = (a: string, b: string) => {
    const na = norm(a);
    const nb = norm(b);
    if (!na || !nb) return false;
    return na === nb || (na.endsWith("/") && nb.startsWith(na)) || (nb.endsWith("/") && na.startsWith(nb));
  };
  for (const a of mine) {
    if (!a || a.includes("<issue>") || shared(a)) continue;
    for (const b of theirs) {
      if (!b || b.includes("<issue>") || shared(b)) continue;
      if (meet(a, b)) return true;
    }
  }
  return false;
}

export function commentDetectors(comments: { createdAt: string; body: string | null }[]): Pick<
  Pr,
  "reviewFailCount" | "duplicateChecksPassMax" | "allowedFilesTestBounces" | "mechanicalRedesignKills"
> {
  let reviewFailCount = 0;
  let allowedFilesTestBounces = 0;
  let mechanicalRedesignKills = 0;
  const checksPassCounts = new Map<string, number>();
  for (const c of comments) {
    const body = c.body ?? "";
    const first = body.split("\n")[0].trim();
    const isFail = REVIEW_FAIL_RE.test(first) || VERDICT_FAIL_RE.test(first);
    if (REVIEW_FAIL_RE.test(first)) reviewFailCount += 1;
    if (CHECKS_PASS_RE.test(first)) {
      const hm = first.match(HEAD_RE);
      if (hm) {
        const key = `${hm[1].toLowerCase()}\0${first.replace(/\s+/g, " ")}`;
        checksPassCounts.set(key, (checksPassCounts.get(key) ?? 0) + 1);
      }
    }
    const isPassOnly = /^(?:Review|Checks|Verdict):\s*PASS\b/.test(first);
    if (!isPassOnly && TEST_SEED_PATH_RE.test(body) && ALLOWED_FILES_BOUNCE_RE.test(body)) {
      allowedFilesTestBounces += 1;
    }
    const isKillComment = isFail || KILL_COMMENT_SIGNAL_RE.test(body);
    if (!isPassOnly && isKillComment && MECHANICAL_REDESIGN_KILL_RE.test(body)) {
      mechanicalRedesignKills += 1;
    }
  }
  let duplicateChecksPassMax = 0;
  for (const count of checksPassCounts.values()) {
    if (count >= DUPLICATE_CHECKS_PASS_MIN && count > duplicateChecksPassMax) duplicateChecksPassMax = count;
  }
  return { reviewFailCount, duplicateChecksPassMax, allowedFilesTestBounces, mechanicalRedesignKills };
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

const FOLLOWUP_DEFECT_TITLE_RE = /\b(?:revert|hotfix|bugfix|regression|fix(?:es|ed)?)\b/i;
const FOLLOWUP_DEFECT_LABELS = new Set(["bug", "hotfix", "revert", "regression", "p0"]);

export function inferModelFamily(agent?: string, model?: string): string | null {
  const a = (agent ?? "").trim().toLowerCase();
  const m = (model ?? "").trim().toLowerCase();
  if (!a && !m) return null;
  if (m.startsWith("claude-") || m.startsWith("sonnet") || m.startsWith("opus") || m.startsWith("fable") || m.startsWith("haiku") || a === "claude") {
    return "claude";
  }
  if (m.startsWith("gpt-")) return "gpt";
  if (m.startsWith("composer")) return "composer";
  if (m.startsWith("grok")) return "grok";
  if (m.startsWith("gemini-")) return "gemini";
  return null;
}

export function parseShipAudit(text: string, repo?: string): Map<number, ShipAuditEntry> {
  const out = new Map<number, ShipAuditEntry>();
  const wantRepo = repo?.trim().toLowerCase() || undefined;
  for (const rawLine of text.split("\n")) {
    const line = rawLine.trim();
    if (!line || (!line.startsWith("ship ") && !line.startsWith("fast-ship "))) continue;
    const parts = line.split(/\s+/);
    const mergedAt = parts[1];
    const kv: Record<string, string> = {};
    for (const tok of parts.slice(2)) {
      const eq = tok.indexOf("=");
      if (eq <= 0) continue;
      kv[tok.slice(0, eq)] = tok.slice(eq + 1);
    }
    if (wantRepo && kv.repo && kv.repo.toLowerCase() !== wantRepo) continue;
    const pr = Number(kv.pr);
    const mode = kv.verifier_mode;
    if (!Number.isInteger(pr) || pr <= 0) continue;
    if (mode !== "same-family" && mode !== "cross-family") continue;
    out.set(pr, {
      pr,
      verifierMode: mode,
      verifierModel: kv.verifier_model || UNKNOWN,
      ...(kv.repo ? { repo: kv.repo } : {}),
      ...(mergedAt && Number.isFinite(Date.parse(mergedAt)) ? { mergedAt } : {}),
    });
  }
  return out;
}

function referencesAnyNumber(text: string | undefined, nums: number[]): boolean {
  if (!text || nums.length === 0) return false;
  for (const n of nums) {
    const re = new RegExp(`(?<![0-9A-Za-z_])#${n}(?![0-9])`);
    if (re.test(text)) return true;
  }
  return false;
}

function has72hFollowupDefect(p: Pr, allPrs: Pr[], allIssues: Issue[]): boolean {
  if (p.followupDefectWithin72h !== undefined) return p.followupDefectWithin72h;
  const mergedMs = Date.parse(p.mergedAt);
  if (!Number.isFinite(mergedMs)) return Boolean(p.closingIssue?.reopened);
  const windowEnd = mergedMs + CANARY_FOLLOWUP_WINDOW_HOURS * 3600 * 1000;
  const refNums = [p.number, ...(p.closingIssue?.number ? [p.closingIssue.number] : [])];
  for (const other of allPrs) {
    if (other.number === p.number) continue;
    const otherMs = Date.parse(other.mergedAt);
    if (!Number.isFinite(otherMs) || otherMs <= mergedMs || otherMs > windowEnd) continue;
    const looksDefect =
      FOLLOWUP_DEFECT_TITLE_RE.test(other.title) ||
      other.labels.some((l) => FOLLOWUP_DEFECT_LABELS.has(l.toLowerCase()));
    if (looksDefect && referencesAnyNumber(`${other.title}\n${other.body ?? ""}`, refNums)) {
      return true;
    }
  }
  for (const issue of allIssues) {
    if (p.closingIssue && issue.number === p.closingIssue.number) continue;
    const createdMs = Date.parse(issue.createdAt);
    if (!Number.isFinite(createdMs) || createdMs <= mergedMs || createdMs > windowEnd) continue;
    const looksDefect = issue.labels.some((l) => FOLLOWUP_DEFECT_LABELS.has(l.toLowerCase()));
    if (looksDefect && referencesAnyNumber(issue.body, refNums)) {
      return true;
    }
  }
  return Boolean(p.closingIssue?.reopened);
}

function fnv1a32(input: string): number {
  let h = 0x811c9dc5;
  for (let i = 0; i < input.length; i += 1) {
    h ^= input.charCodeAt(i);
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return h;
}

function isoWeekKey(nowIso: string): string {
  const d = new Date(Date.parse(nowIso));
  if (!Number.isFinite(d.getTime())) return "unknown";
  const utc = new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate()));
  const day = utc.getUTCDay() || 7;
  utc.setUTCDate(utc.getUTCDate() + 4 - day);
  const yearStart = new Date(Date.UTC(utc.getUTCFullYear(), 0, 1));
  const week = Math.ceil(((utc.getTime() - yearStart.getTime()) / 86400000 + 1) / 7);
  return `${utc.getUTCFullYear()}-W${String(week).padStart(2, "0")}`;
}

export function selectShadowAuditSample(sameFamilyPrs: Pr[], nowIso: string, repo?: string): number[] {
  const week = isoWeekKey(nowIso);
  const repoKey = (repo ?? "").trim().toLowerCase();
  const ranked = [...sameFamilyPrs]
    .map((p) => ({ num: p.number, score: fnv1a32(`${week}:${repoKey}:${p.number}`) }))
    .sort((a, b) => (a.score !== b.score ? a.score - b.score : a.num - b.num));
  return ranked
    .slice(0, CANARY_SHADOW_AUDIT_SAMPLE_SIZE)
    .map((item) => item.num)
    .sort((a, b) => a - b);
}

export function computeMetrics(
  data: Data,
  days = 7,
  dispatches: Map<number, string> = new Map(),
  starts: Map<number, number> = new Map(),
  repo?: string,
  shipAudit: Map<number, ShipAuditEntry> = new Map(),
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

  // P0 cycle time (>30m open->merge or >1 review rework round)
  const p0CycleMins: number[] = [];
  const p0Reworks: number[] = [];
  let p0CycleBreaches = 0;
  let p0CycleN = 0;
  let allowedFilesTestBounces = 0;
  let mechanicalRedesignKills = 0;
  let duplicateChecksPrs = 0;
  let duplicateChecksMax = 0;
  for (const p of prs) {
    allowedFilesTestBounces += p.allowedFilesTestBounces ?? 0;
    mechanicalRedesignKills += p.mechanicalRedesignKills ?? 0;
    if ((p.duplicateChecksPassMax ?? 0) >= DUPLICATE_CHECKS_PASS_MIN) {
      duplicateChecksPrs += 1;
      if ((p.duplicateChecksPassMax ?? 0) > duplicateChecksMax) {
        duplicateChecksMax = p.duplicateChecksPassMax ?? 0;
      }
    }
    if (!isP0Pr(p)) continue;
    const cycleMin = minutes(p.createdAt, p.mergedAt);
    const hasRework = p.reviewFailCount !== undefined;
    if (cycleMin !== null) p0CycleMins.push(cycleMin);
    if (hasRework) p0Reworks.push(p.reviewFailCount as number);
    if (cycleMin !== null || hasRework) p0CycleN += 1;
    if (
      (cycleMin !== null && cycleMin > P0_CYCLE_TIME_LIMIT_MINUTES) ||
      (hasRework && (p.reviewFailCount as number) > P0_REVIEW_REWORK_LIMIT)
    ) {
      p0CycleBreaches += 1;
    }
  }
  out.p0_cycle_time_n = String(p0CycleN);
  out.p0_cycle_time_median_minutes = num(median(p0CycleMins));
  out.p0_cycle_time_max_minutes = num(p0CycleMins.length ? Math.max(...p0CycleMins) : null);
  out.p0_review_rework_max = num(p0Reworks.length ? Math.max(...p0Reworks) : null);
  out.p0_cycle_time_breaches = String(p0CycleBreaches);
  out.allowed_files_test_bounces = String(allowedFilesTestBounces);
  out.mechanical_redesign_kills = String(mechanicalRedesignKills);
  out.duplicate_head_checks_prs = String(duplicateChecksPrs);
  out.duplicate_head_checks_max = String(duplicateChecksMax);

  // P0 overlap downstream starvation (open P0 with >=1 open Blocked by: dependent waiting >20m behind fewer-dependent claimed overlap)
  const openIssues = data.issues.filter((i) => !i.state || i.state.toUpperCase() === "OPEN");
  const dependents = new Map<number, Set<number>>();
  const allowedByNum = new Map<number, string[]>();
  const measuredRepo = repo ?? data.repo;
  for (const issue of openIssues) {
    allowedByNum.set(issue.number, parseIssueAllowedFiles(issue));
    for (const blockerNum of parseIssueBlockedBy(issue, measuredRepo)) {
      const set = dependents.get(blockerNum) ?? new Set<number>();
      set.add(issue.number);
      dependents.set(blockerNum, set);
    }
  }
  const claimed = openIssues.filter((i) => hasLabel(i.labels, CLAIM_LABEL));
  let starvationCount = 0;
  let starvationMaxWait: number | null = null;
  for (const p0 of openIssues) {
    if (
      !hasLabel(p0.labels, "P0") ||
      !hasLabel(p0.labels, READY_LABEL) ||
      hasLabel(p0.labels, CLAIM_LABEL) ||
      STARVATION_HOLD_LABELS.some((lbl) => hasLabel(p0.labels, lbl))
    ) {
      continue;
    }
    const p0Deps = dependents.get(p0.number)?.size ?? 0;
    if (p0Deps < 1) continue;
    const p0Paths = allowedByNum.get(p0.number) ?? [];
    if (p0Paths.length === 0) continue;
    const p0Age = (now - Date.parse(p0.createdAt)) / 60000;
    if (!Number.isFinite(p0Age)) continue;
    let worstWait: number | null = null;
    for (const runner of claimed) {
      if (runner.number === p0.number) continue;
      const runnerDeps = dependents.get(runner.number)?.size ?? 0;
      if (runnerDeps >= p0Deps) continue;
      const runnerAge = (now - Date.parse(runner.createdAt)) / 60000;
      if (!Number.isFinite(runnerAge)) continue;
      const waited = Math.min(p0Age, runnerAge);
      if (waited <= P0_STARVATION_WAIT_MINUTES) continue;
      if (!pathsOverlapIgnoringShared(p0Paths, allowedByNum.get(runner.number) ?? [])) continue;
      if (worstWait === null || waited > worstWait) worstWait = waited;
    }
    if (worstWait !== null) {
      starvationCount += 1;
      if (starvationMaxWait === null || worstWait > starvationMaxWait) starvationMaxWait = worstWait;
    }
  }
  out.p0_overlap_downstream_starvation = String(starvationCount);
  out.p0_overlap_downstream_starvation_max_wait_minutes = num(starvationMaxWait);

  // Quality Monitoring Canary telemetry (#3671): split Verdict: FAIL catch rate, 72h follow-up defect rate,
  // rollback alert trigger (>95% rubber-stamp over >=20 same-family PRs, or >2x cross-family 72h defect baseline),
  // and deterministic weekly 3-PR shadow-audit sample list for Claude Opus spot checks.
  const canaryBuckets: Record<VerifierMode, { total: number; caught: number; defects: number; prs: Pr[] }> = {
    "same-family": { total: 0, caught: 0, defects: 0, prs: [] },
    "cross-family": { total: 0, caught: 0, defects: 0, prs: [] },
  };
  for (const p of prs) {
    const mode = p.verifierMode ?? shipAudit.get(p.number)?.verifierMode;
    if (mode !== "same-family" && mode !== "cross-family") continue;
    const bucket = canaryBuckets[mode];
    bucket.total += 1;
    bucket.prs.push(p);
    if (p.hasVerdictFail === true || p.firstVerdict === "FAIL") bucket.caught += 1;
    if (has72hFollowupDefect(p, data.prs, data.issues)) bucket.defects += 1;
  }
  const sf = canaryBuckets["same-family"];
  const cf = canaryBuckets["cross-family"];
  out.same_family_verdict_fail_catch_rate = rate(sf.caught, sf.total);
  out.same_family_verdict_fail_catch_rate_n = String(sf.total);
  out.same_family_rubber_stamp_rate = rate(sf.total - sf.caught, sf.total);
  out.cross_family_verdict_fail_catch_rate = rate(cf.caught, cf.total);
  out.cross_family_verdict_fail_catch_rate_n = String(cf.total);
  out.cross_family_rubber_stamp_rate = rate(cf.total - cf.caught, cf.total);
  out.same_family_72h_followup_defect_rate = rate(sf.defects, sf.total);
  out.same_family_72h_followup_defect_rate_n = String(sf.total);
  out.cross_family_72h_followup_defect_rate = rate(cf.defects, cf.total);
  out.cross_family_72h_followup_defect_rate_n = String(cf.total);

  const alertReasons: string[] = [];
  if (
    sf.total >= CANARY_RUBBER_STAMP_MIN_PRS &&
    (sf.total - sf.caught) * 100 > Math.round(CANARY_RUBBER_STAMP_THRESHOLD * 100) * sf.total
  ) {
    alertReasons.push("rubber_stamp_rate_exceeded");
  }
  if (sf.total > 0 && cf.total > 0 && sf.defects * cf.total > CANARY_FOLLOWUP_MULTIPLIER * cf.defects * sf.total) {
    alertReasons.push("followup_defect_rate_exceeded");
  }
  out.verifier_canary_rollback_alert = alertReasons.length > 0 ? "true" : "false";
  out.verifier_canary_alert_reasons = alertReasons.length > 0 ? alertReasons.join(",") : "none";

  const shadowSample = selectShadowAuditSample(sf.prs, data.now, measuredRepo);
  out.verifier_shadow_audit_sample = shadowSample.length > 0 ? shadowSample.map((n) => `#${n}`).join(",") : "none";
  out.verifier_shadow_audit_sample_n = String(shadowSample.length);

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

const PR_QUERY = `query($q: String!, $owner: String!, $name: String!, $claimLabel: String!) {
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
    issues(states: OPEN, first: 100, orderBy: { field: UPDATED_AT, direction: DESC }) {
      nodes { number createdAt state body labels(first: 20) { nodes { name } } }
    }
    p0Issues: issues(states: OPEN, labels: ["P0"], first: 100, orderBy: { field: CREATED_AT, direction: DESC }) {
      nodes { number createdAt state body labels(first: 20) { nodes { name } } }
    }
    claimedIssues: issues(states: OPEN, labels: [$claimLabel], first: 100, orderBy: { field: CREATED_AT, direction: DESC }) {
      nodes { number createdAt state body labels(first: 20) { nodes { name } } }
    }
  }
}`;

type Run = { conclusion: string | null; completedAt: string | null };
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
  let hasVerdictFail: boolean | undefined;
  let verifierAgent: string | undefined;
  let verifierModel: string | undefined;
  let verifierTaggedSameFamily = false;
  for (const comment of comments) {
    const body = comment.body ?? "";
    const lines = body.split("\n");
    const line = (lines[0] ?? "").replace(/\r$/, "");
    if (/\brole=[a-z-]+\s*$/.test(line)) continue;
    const verdict = line.match(/^Verdict:\s*(PASS\+NOTES|PASS|FAIL)\b/);
    if (!verdict) continue;
    if (!firstVerdict) firstVerdict = verdict[1] as Pr["firstVerdict"];
    if (verdict[1] === "FAIL") hasVerdictFail = true;
    else if (hasVerdictFail === undefined) hasVerdictFail = false;
    const ag = line.match(/\bagent=([A-Za-z0-9._-]+)/)?.[1];
    const mo = line.match(/\bmodel=([A-Za-z0-9._:-]+)/)?.[1];
    const tagged =
      line.endsWith(" same-family-different-model") ||
      lines.slice(1).some((l) => /^\s*(?:Tag:\s*)?same-family-different-model\s*$/.test(l.replace(/\r$/, "")));
    if (ag) verifierAgent = ag;
    if (mo) verifierModel = mo;
    if (tagged) verifierTaggedSameFamily = true;
    else if (verdict[1] !== "FAIL" && mo) verifierTaggedSameFamily = false;
  }
  const extra: Partial<Pr> = {};
  if (match) {
    extra.builderAgent = match[1];
    extra.builderModel = match[2];
  }
  if (firstVerdict) extra.firstVerdict = firstVerdict;
  if (hasVerdictFail !== undefined) extra.hasVerdictFail = hasVerdictFail;
  if (verifierModel) {
    extra.verifierModel = verifierModel;
    const bf = inferModelFamily(extra.builderAgent, extra.builderModel);
    const vf = inferModelFamily(verifierAgent, verifierModel);
    extra.verifierMode = verifierTaggedSameFamily || (bf !== null && vf !== null && bf === vf)
      ? "same-family"
      : "cross-family";
  } else if (verifierTaggedSameFamily) {
    extra.verifierMode = "same-family";
  }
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
    ...(p.comments?.nodes?.length ? commentDetectors(p.comments.nodes) : {}),
  };
}

export function fetchData(repo: string, days: number): Data {
  const now = process.env.TEAM_AUDIT_NOW ? new Date(process.env.TEAM_AUDIT_NOW) : new Date(); // fixed clock for tests
  const since = new Date(now.getTime() - days * 86400000).toISOString().slice(0, 10);
  const monthStart = now.toISOString().slice(0, 7) + "-01";
  const [owner = "", name = ""] = repo.split("/");
  type GqlIssue = { number: number; createdAt: string; labels?: { nodes: { name: string }[] }; state?: string; body?: string };
  type GqlRepo = {
    issues?: { nodes?: GqlIssue[] };
    p0Issues?: { nodes?: GqlIssue[] };
    claimedIssues?: { nodes?: GqlIssue[] };
  };
  const res = gh([
    "api", "graphql", "-f", `query=${PR_QUERY}`, "-f", `q=repo:${repo} is:pr is:merged merged:>=${since}`,
    "-f", `owner=${owner}`, "-f", `name=${name}`, "-f", `claimLabel=${CLAIM_LABEL}`,
  ]) as { data: { search: { nodes: RawPr[] }; repository?: GqlRepo | null } };
  const prs = res.data.search.nodes.filter((p) => p && p.number).map(toPr);
  type RawIssue = { number: number; createdAt: string; labels: { name: string }[]; state?: string; body?: string };
  const monthIssues = gh([
    "issue", "list", "--repo", repo, "--state", "all", "--limit", "500",
    "--search", `created:>=${monthStart}`, "--json", "number,createdAt,labels,state,body",
  ]) as RawIssue[];
  const gqlRepo = res.data.repository;
  const openGql = [
    ...(gqlRepo?.issues?.nodes ?? []),
    ...(gqlRepo?.p0Issues?.nodes ?? []),
    ...(gqlRepo?.claimedIssues?.nodes ?? []),
  ];
  const openIssues: RawIssue[] = openGql.filter((i) => i && i.number).map((i) => ({
    number: i.number,
    createdAt: i.createdAt,
    labels: i.labels?.nodes ?? [],
    ...(i.state ? { state: i.state } : {}),
    ...(i.body !== undefined ? { body: i.body } : {}),
  }));
  const issueByNum = new Map<number, RawIssue>();
  for (const i of [...openIssues, ...monthIssues]) issueByNum.set(i.number, i);
  const issues = [...issueByNum.values()].map((i) => ({
    number: i.number,
    createdAt: i.createdAt,
    labels: i.labels.map((l) => l.name),
    ...(i.state ? { state: i.state } : {}),
    ...(i.body !== undefined ? { body: i.body } : {}),
  }));
  return { now: now.toISOString(), repo, prs, issues };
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
    console.error("usage: team-audit-metrics.ts --repo <owner/name> [--days <n>] [--json] [--dispatches <tsv>] [--ship-audit <log>]");
    return 2;
  }
  try {
    const data = fixture ? (JSON.parse(readFileSync(fixture, "utf8")) as Data) : fetchData(repo as string, days);
    const log = opt("--dispatches");
    const text = log ? readFileSync(log, "utf8") : "";
    const shipAuditOpt = opt("--ship-audit") ?? process.env.SHIP_AUDIT_LOG;
    const defaultAuditPath = !fixture ? join(homedir(), ".claude", "state", "ship-audit.log") : undefined;
    const shipAuditPath = shipAuditOpt || (defaultAuditPath && existsSync(defaultAuditPath) ? defaultAuditPath : undefined);
    const shipAuditText = shipAuditPath && existsSync(shipAuditPath) ? readFileSync(shipAuditPath, "utf8") : "";
    const metrics = computeMetrics(
      data,
      days,
      parseDispatches(text, repo),
      countDispatches(text, repo),
      repo,
      parseShipAudit(shipAuditText, repo ?? data.repo),
    );
    if (argv.includes("--json")) console.log(JSON.stringify(metrics, null, 2));
    else for (const [k, v] of Object.entries(metrics)) console.log(`${k}=${v}`);
    return 0;
  } catch (e) {
    console.error(`team-audit-metrics: ${(e as Error).message}`);
    return 1;
  }
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
