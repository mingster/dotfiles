#!/usr/bin/env python3
"""Provider usage gate: only real usage readings plus a running worker reserve can block.

Ceilings, reserve weights and the missing reading rule live in usage-gate.config.json
(USAGE_GATE_CONFIG overrides the path); check, pick and fleet-watch all read that one file.
check --provider NAME exits 0 allowed, 3 ceiling reached (or daily cap, automatic starts only, never Claude),
4 unknown. A missing reading falls back to the last good one when it is under 2 hours old and at
least 10 points under the ceiling (allowed with a note); otherwise it is unknown and blocks.
Antigravity with no reading is allowed in check and pick alike (owner 2026-11-12, 2026-11-13);
the worker stops at its first quota or sign-in error.
worker_ceilings in the config caps every role but elon below its ceiling: check, show and pick with any other
--role, or none, stop Antigravity at 90, and --role elon keeps 95 (owner 2026-12-13, #2515).
--auto marks an automatic start (fleet-watch issue scan and babysit pass it). Only an
automatic start is blocked by the daily cap; manual and coordinator starts never are, they
get the note "pacing: prefer a lighter model".
show [--json] includes the exact source and reading age; pick --role ROLE retains
its existing flags. Owner decision 2026-12-27 (#3106) and 2026-12-29 (#3240): builder and work roles
(fullstack-dev, fullstack-dev-medium, fullstack-dev-strong, fullstack-dev-sensitive, light,
fullstack-dev-small, sales-marketing, ux-uat, muggle, release-manager, support-csm) walk Antigravity
Gemini FIRST (gemini-helium-high for standard/bounded/light builds and release-manager;
gemini-4-neon-high for strong/sensitive/sales/ux-uat/muggle/support-csm), falling back to Claude only
when Antigravity Gemini is blocked or unavailable, and never Grok.
Owner decision 2026-12-29 (#3216): routine architect-pm walks Antigravity gemini-4-neon-high first,
then Claude opus high, never fable; architect-pm --tier strong walks Claude opus high first, then
Antigravity gemini-4-neon-high, never fable. qa-sdet and reviewer_strong default to Claude opus high
ahead of fable high for non-Claude authors (keeping Antigravity gemini-4-neon-high first for Claude
authors); --sensitive escalates Claude fable high ahead of opus high. secops-finops keeps Claude
fable high first. Verifier and reviewer roles keep cross-family Strong first (direct Claude or
Antigravity claude-opus-5-5-high / claude-sonnet-5-5-high as last resort for --avoid-family gemini).
Fleet-wide untracked pauses in ~/agent-state/usage-gate-pauses.json
or entries with "scope": "fleet" in ~/.local/state/agent-team/usage-gate-runtime-pauses.json apply across
all hosts including remote --host queries, while host-local runtime pauses remain scoped to the local host.
Model-scoped Claude pauses ("provider": "claude/fable", "claude/opus", "claude/sonnet", "claude/haiku")
block only matching Claude models (normalized via claude_model()) while leaving other Claude models allowed.
Corrupt fleet or runtime pause JSON fails closed.
Owner decision 2026-12-26 (#3055): Grok is demoted from automatic routing across
builders, Light, verifiers and every other role, and paused in usage-gate.config.json until the owner
re-enables it. elon walks Antigravity, then Claude; sales-marketing and ux-uat walk only
Antigravity gemini-4-neon-high, then Claude Opus high, and a preset naming neither exits 4 (owner 2026-12-19,
#2672; 2026-12-21, #2794; 2026-12-27, #3106). muggle walks only Antigravity gemini-4-neon-high, then Claude
Opus medium, under the same exit 4 rule (owner 2026-12-28, #3147).
pick --skip-model MODEL drops a Claude model that has no quota or was refused. Avoid and skip compare Claude
models with claude_model(), so claude-fable-5-2-high is fable (#2499).
pick --failed PROVIDER:MODEL (repeatable, #2533) skips that exact pair, which failed or timed out; the rest of its
family stays eligible. A malformed value exits 2. pick --json gives every candidate cli_args, the model and effort
flags its own CLI takes, so callers never rewrite them. A preset entry's max_per_host sets the Grok live limit.
When all eligible providers are blocked, pick reports queue (exit 3).
pick --bounded (kept for caller compatibility): ignored for Grok selection since 2026-12-26 (#3055);
builders walk Antigravity Gemini, then Claude. --sensitive and Strong units ignore it.
pick --tier strong (size:L) on builders is Antigravity gemini-4-neon-high, then Claude Fable, Opus, and wins over --sensitive;
on architect-pm it is Claude Opus high, then Antigravity gemini-4-neon-high, never Fable (#3216).
pick --tier medium (size:M) is Antigravity gemini-helium-high, then Claude Opus, Sonnet; --sensitive wins over it.
pick --no-ui (kept for caller compatibility): ignored for Grok selection since 2026-12-26 (#3055);
qa-sdet and reviewer keep the standard VERIFIERS order.
The verifier of a PR (qa-sdet, reviewer) comes from VERIFIERS, one table of builder family to
ordered verifier families (owner 2026-11-21, #1305; ADR 0003, qa-sdet only; owner 2026-11-28, #2051: the cold reviewer
has the same order; owner 2026-12-26, #3055: Grok omitted): a Claude builder gets Antigravity (gemini-4-neon-high),
else a different Claude model; an Antigravity builder gets Claude, then Antigravity's own claude-opus-5-5-high and
claude-sonnet-5-5-high as last resort (#2700, #2790); a Grok builder gets Claude, then Antigravity Gemini
(owner 2026-12-02, #2300; #2640; #2790). Usage left is not compared. Strong roles never select Grok automatically.
pick drops a provider with fewer weekly points left than low_headroom_pct (config, default 10; per account for
combined Claude) when a measured healthy one is allowed; with none, it still picks and reports low_headroom
(#2819). A provider with no reading (Grok, a blind Antigravity pool) is neither low nor proof of health.
A Grok "You hit your weekly limit" screen blocks Grok for 1 week (#2262) and a "402 usage balance exhausted"
reply blocks Grok for 1 hour (#2224) when fed to `exhausted --agent grok`.
Grok has no usage API: check --provider grok refuses with exit 3 while paused in usage-gate.config.json;
when unpaused, it allows a start only while the host has fewer than GROK_MAX_LIVE (2) live grok workers (Orca worker state).
A "pauses" entry in the config (provider, until YYYY-MM-DD, reason, optional match_family) makes check
and pick treat that provider as blocked until the date. By default it matches only the provider name
(not another provider serving the same model family) unless match_family is true.
family --agent A --model M prints the model family from the one map ship.sh and
fleet-watch share. When qa-sdet is asked to avoid claude and Grok and Antigravity are both
blocked, pick returns a different Claude model with same_family_fallback. Any other builder
family with every verifier blocked queues (exit 3).
Claude has no daily cap (owner 2026-11-21): its headroom is the weekly percent left against the
time to the weekly reset, summed over every managed Orca account (show prints the combined figure).
The active account switches to the least used other one under the ceiling when its own weekly percent
reaches the Claude ceiling (99, owner 2026-11-29) or Orca reports it rate limited (owner 2026-11-23); the reserve
never switches. With every account at the ceiling nothing switches and starts block. An account whose reading
fails keeps its last good reading (under last_good_max_age_min old).
Claude reads statusline seven_day and refreshes via the authenticated OAuth usage
endpoint; Cursor reads included usage from GetCurrentPeriodUsage, which names
every model that percent covers, and falls back to the usage-summary meter only
when that reading is missing; Antigravity queries local GetUserStatus,
defaulting to the Gemini Flash pool.
Missing, stale (>15 minutes), expired, invalid or future readings trigger a refresh.
If the real source cannot supply a fresh reading, never infer zero usage or a stale
ceiling verdict. The reserve holds weekly percentage points per running worker (strong
models 2, others 1; --reserve N sets a flat value); --ceiling N overrides every
provider's configured ceiling. Cursor uses its provider billing cycle when verifiable;
Antigravity uses separate Flash, Pro/Neon/Helium and Claude provider model pools.
On macOS, claude_credentials() prefers the Keychain entry over the credentials file
(headless SSH falls back to file). Rate-limit files include org_uuid; remote_claude_result()
falls back to a same-org peer when SSH fails; account_mismatch is set when resets_at
disagrees with same-org peers by >3600s (#2843).
"""
import argparse, hashlib, re, json, math, os, shlex, shutil, socket, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta

HOME = os.path.expanduser("~")
STATE = os.environ.get("USAGE_GATE_STATE", HOME + "/.claude/state/usage-gate")
WEEK_MIN = 10080
MAX_AGE = 15 * 60  # seconds; an older reading is no reading
STATE_VERSION = 2  # a state file written before the day baseline rules below is recomputed
ANTIGRAVITY_MIN_PACE = 5.0  # points per day to the pool reset under which an Antigravity start gets a pacing note
MIN_DAYS = 0.25  # floor on days left, so a reset minutes away does not rank infinitely high
ORCA = os.environ.get("USAGE_GATE_ORCA", "orca")
SSH = os.environ.get("USAGE_GATE_SSH", "ssh")
NOT_GATED = ()
CONFIG = os.environ.get("USAGE_GATE_CONFIG", os.path.join(os.path.dirname(os.path.abspath(__file__)), "usage-gate.config.json"))
LAUNCHES = os.environ.get("WORKER_STARTUP_STATE", HOME + "/.local/state/worker-startup") + "/launches"
CURSOR_URL = "https://cursor.com/api/usage-summary"
CURSOR_PERIOD_URL = "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage"
CURSOR_SUMMARY = os.environ.get("USAGE_GATE_CURSOR_SUMMARY")  # a summary JSON file instead of the network (tests)
CURSOR_BUILD_MODEL = "grok-4.7-high"
CURSOR_URGENT_MODEL = "grok-4.7-high-fast"
CURSOR_REVIEW_MODEL = "grok-4.7-high"
CURSOR_MODELS = (CURSOR_BUILD_MODEL, CURSOR_URGENT_MODEL, CURSOR_REVIEW_MODEL)
STRONG_NO_GROK = ("elon", "architect-pm", "secops-finops", "fullstack-dev-strong", "fullstack-dev-sensitive",
                  "sales-marketing", "ux-uat", "muggle")  # these roles never take Cursor or Grok
SALES_ROLE = "sales-marketing"
UX_UAT_ROLE = "ux-uat"
MUGGLE_ROLE = "muggle"  # the blind walker; an Audit's two muggles take one model each (#2878)
SALES_ROLES = (SALES_ROLE, UX_UAT_ROLE, MUGGLE_ROLE)
# Sales and ux-uat take only these, so no preset or project override starts them on Sonnet or Light (owner 2026-12-19, #2672; 2026-12-21, #2794; 2026-12-27, #3106)
SALES_MODELS = (("antigravity", "gemini-4-neon-high", None), ("claude", "opus", "high"))
# A muggle takes only these: long screenshot walks burn too much Claude quota at Opus high (owner 2026-12-28, #3147)
MUGGLE_CHAIN = ({"provider": "antigravity", "model": "gemini-4-neon-high"},
                {"provider": "claude", "model": "opus", "effort": "medium"})
MUGGLE_MODELS = tuple((e["provider"], e["model"], e.get("effort")) for e in MUGGLE_CHAIN)
STRONG_TIER_ROLE = "fullstack-dev-strong"  # --tier strong walks this preset chain (#1396)
SENSITIVE_ROLE = "fullstack-dev-sensitive"  # fullstack-dev --sensitive walks this preset chain, never Grok (#2509)
# Owner 2026-12-27 (#3106), 2026-12-29 (#3240): builder/work roles walk Antigravity Gemini first, then Claude.
GEMINI_NEON_FIRST_ROLES = (STRONG_TIER_ROLE, SENSITIVE_ROLE, *SALES_ROLES, "support-csm")
GEMINI_HELIUM_FIRST_ROLES = (
    "fullstack-dev", "fullstack-dev-medium", "light", "fullstack-dev-small",
    "release-manager",
)
GROK_MODEL = "grok-4.7"
GROK_MAX_LIVE = 2  # Grok has no usage API: its gate is a live worker count per host (owner 2026-12-13, #2539)
GROK_BLOCK_FILE = os.environ.get("USAGE_GATE_GROK_FILE", HOME + "/.claude/state/grok-exhausted.json")
# Grok's out-of-balance reply: "402 Payment Required: usage balance exhausted". A bare 402 is not one.
GROK_EXHAUSTED_RE = re.compile(r"\b402\b[^\n]{0,40}payment required|usage balance (?:is )?exhausted", re.I)
GROK_EXHAUSTED_COOLDOWN = 3600  # owner 2026-12-01 (#2224): a Grok 402 blocks Grok for one hour
# Grok's weekly limit screen (#2262): "You hit your weekly limit. Upgrade tier / Buy more credits / Try Again".
# Only a short line that opens with the words counts, so a worker quoting the issue text is not the screen.
GROK_WEEKLY_RE = re.compile(r"^[^\w]{0,6}you(?:'ve| have)? hit your weekly limit\b", re.I)
GROK_WEEKLY_MAX_LINE = 100
GROK_WEEKLY_COOLDOWN = 7 * 86400  # the screen names no reset time, so the block covers a full week
CLAUDE_POOL_COOLDOWN_DEFAULT_SEC = 3600  # bounded 1h cooldown when a limit error omits resetsAt
CLAUDE_POOL_LIMIT_PATTERNS = (
    (re.compile(r"\bmonthly\s+spend\s+limit\b", re.I), "monthly spend limit"),
    (re.compile(r"\busageLimitReached\b|\busage\s+limit\s+reached\b", re.I), "usageLimitReached"),
    (re.compile(r"\brate[_\s-]+limit(?:ed|_error)?\b|\bhit\s+your\s+limit\b", re.I), "rate limit"),
)
CLAUDE_RESETS_KEY_RE = re.compile(r'"?resets_?[Aa]t"?\s*[:=]\s*(?:"([^"]+)"|(\d+(?:\.\d+)?))')
CLAUDE_RESETS_AT_RE = re.compile(
    r"\bresets?\s+(?:at\s+)?(\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2})?(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)?)",
    re.I,
)
CLAUDE_RESETS_IN_RE = re.compile(r"\bresets?\s+in\s+(?:(\d+)d\s*)?(?:(\d+)h\s*)?(?:(\d+)m)?", re.I)
_SECRET_REASON_RE = re.compile(
    r"\bsk-[A-Za-z0-9_-]{8,}|\bBearer\s+\S+|(?:access_?|refresh_?)?token\s*[:=]|"
    r"\bapi[_-]?key\s*[:=]|\bsecret\s*[:=]|\bpassword\s*[:=]|\bauthorization\s*:|\bcookie\s*:|"
    r"\boauth\s*[:=]|[A-Za-z0-9+/=_-]{40,}",
    re.I,
)
_ORG_UUID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
MAX_POOL_RESET_GAP = 3600  # seconds two readings of one org_uuid pool may differ on resets_at
# Verifier table (#1305, ADR 0003; owner 2026-12-26, #3055: Grok demoted from automatic routing):
# builder family -> verifier families, first allowed one wins.
# A family not listed is never a verifier for that builder.
# A Claude builder takes Gemini (gemini-4-neon-high), never Grok; an Antigravity builder takes
# Claude (then Antigravity's own Claude pool as last resort); a Grok builder takes Claude, then Gemini.
VERIFIERS = {
    "claude": ("gemini",),
    "gemini": ("claude",),
    "grok": ("claude", "gemini"),
}
# The cold reviewer (pr-review.sh) uses the same order since 2026-11-28 (#2051).
REVIEWERS = VERIFIERS
# A gemini builder's last resort when direct Claude CLI and Grok are both unavailable (#2700, #2790).
# Antigravity's own Claude pool, so these rank strictly after every non-Claude Antigravity, direct Claude,
# and Grok option, and are never offered for any other builder family.
AGY_CLAUDE_VERIFIERS = (
    {"provider": "antigravity", "model": "claude-opus-5-5-high"},
    {"provider": "antigravity", "model": "claude-sonnet-5-5-high"},
)
# Strong Antigravity Claude subset for reviewer_strong with a Gemini builder, strictly last resort
# after direct Claude CLI and Grok are both unavailable (#2750, #2790).
AGY_CLAUDE_STRONG_VERIFIERS = (
    {"provider": "antigravity", "model": "claude-opus-5-5-high"},
)


LOW_HEADROOM_PCT = 10.0


def load_config():
    """The committed gate config. fleet-watch reads the notice settings from the same file."""
    with open(CONFIG) as f:
        return json.load(f)


def ceiling_for(provider, role=None):
    """The provider ceiling. A worker_ceilings entry caps every role but elon, so the coordinator keeps
    headroom (owner 2026-12-13, #2515: worker Antigravity starts stop at 90, elon keeps 95)."""
    config = load_config()
    ceiling = float(config["ceilings"].get(provider, config["default_ceiling"]))
    worker = config.get("worker_ceilings", {}).get(provider)
    return ceiling if worker is None or role == "elon" else min(ceiling, float(worker))


def low_headroom_floor():
    """Weekly points left under which a provider counts as low headroom (#2819, default 10)."""
    return float(load_config().get("low_headroom_pct", LOW_HEADROOM_PCT))


def epoch(at):
    """Epoch seconds from epoch seconds (claude) or an ISO timestamp; None if unreadable."""
    try:
        return float(at)
    except (TypeError, ValueError):
        try:
            return datetime.fromisoformat(str(at).replace("Z", "+00:00")).timestamp()
        except ValueError:
            return None


def _orca_weekly(limits, observed):
    weekly = (limits or {}).get("weekly") or {}
    pct = _percent_used(weekly.get("usedPercent"))
    resets = weekly.get("resetsAt")
    if pct is None:
        return None
    return {"pct": pct, "resets_at": resets / 1000 if isinstance(resets, (int, float)) else None,
            "observed_at": observed}


def carry_account_readings(readings, preserve_ids=()):
    """readings: {account id: reading or None}. Save each good one. A failed one (for example the usage
    endpoint is rate limited) takes its saved reading while that is under last_good_max_age_min old and
    its week has not reset; with nothing usable saved the account is left out, never counted as zero.
    When an account has no usable reading (past the age cutoff or already reset) or is in preserve_ids,
    its saved resets_at is kept on disk without pct/observed_at so stale-token inactive accounts keep
    both future and expired reset schedules without ever being treated as fresh."""
    path = STATE + "/claude-accounts.last-good.json"
    try:
        with open(path) as f:
            saved = json.load(f)
    except (OSError, ValueError):
        saved = {}
    if not isinstance(saved, dict):
        saved = {}
    now = time.time()
    limit = load_config()["last_good_max_age_min"] * 60
    kept, out = {}, {}
    for key, reading in readings.items():
        old = saved.get(key)
        if reading:
            out[key] = kept[key] = reading
            continue
        if not isinstance(old, dict):
            continue
        raw_resets = old.get("resets_at")
        resets = epoch(raw_resets) if raw_resets is not None else None
        resets_valid = resets is not None and math.isfinite(resets)
        try:
            t = epoch(old["observed_at"])
            if (t is not None and 0 <= now - t < limit
                    and (raw_resets is None or (resets_valid and resets > now))):
                out[key] = kept[key] = old
                continue
        except (TypeError, KeyError, AttributeError):
            pass
        if resets_valid:
            kept[key] = {"resets_at": resets}
    for key in preserve_ids:
        old = saved.get(key)
        if key not in kept and isinstance(old, dict):
            resets = epoch(old.get("resets_at"))
            if resets is not None and math.isfinite(resets):
                kept[key] = {"resets_at": resets}
    if kept != saved:
        try:
            os.makedirs(STATE, exist_ok=True)
            with open(path, "w") as f:
                json.dump(kept, f)
        except OSError:
            pass
    return out


def _orca_list():
    if not ORCA or ORCA == "false":
        raise RuntimeError("orca disabled")
    response = subprocess.run([ORCA, "account", "list", "--json"], capture_output=True, text=True, timeout=5)
    return json.loads(response.stdout)["result"]


def _rate_limited(limits):
    """True when Orca reports the account's usage as rate limited (status such as "rate_limited")."""
    status = str((limits or {}).get("status") or "").lower().replace("_", "").replace("-", "").replace(" ", "")
    return "ratelimit" in status


_UNSET = object()


def _claude_keychain_service(config_dir=None):
    """macOS Keychain service name for Claude Code credentials (scoped when config_dir is set)."""
    if config_dir:
        digest = hashlib.sha256(config_dir.encode("utf-8")).hexdigest()[:8]
        return f"Claude Code-credentials-{digest}"
    return "Claude Code-credentials"


def _active_orca_claude_account(result=None):
    """Active managed Orca Claude account dict (id, home, organizationUuid, email), or None."""
    try:
        data = _orca_list() if result is None else result
        claude = (data or {}).get("claude") or {}
        active_id = claude.get("activeAccountId")
        accounts = claude.get("accounts") or []
        if not active_id or not isinstance(accounts, list):
            return None
        for acct in accounts:
            if isinstance(acct, dict) and acct.get("id") == active_id:
                return acct
    except Exception:
        return None
    return None


def _env_claude_config_dir():
    """Return non-default CLAUDE_CONFIG_DIR from the environment, else None."""
    env_home = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
    if env_home and os.path.normpath(env_home) != os.path.normpath(os.path.join(HOME, ".claude")):
        return env_home
    return None


def _reset_elapsed(limits_or_reading, now):
    """True when a weekly resetsAt/resets_at timestamp is present and at or before now."""
    if not isinstance(limits_or_reading, dict):
        return False
    resets = limits_or_reading.get("resets_at")
    if resets is None:
        weekly = limits_or_reading.get("weekly") or {}
        raw = weekly.get("resetsAt")
        resets = raw / 1000 if isinstance(raw, (int, float)) else None
    ts = epoch(resets)
    return ts is not None and math.isfinite(ts) and ts <= now


def _account_readings(result, now=None):
    """Parse Orca account list into readings, retry times, active keys, rate-limited ids,
    inactive accounts past resetsAt, and account metadata map."""
    now = time.time() if now is None else now
    limits = result["rateLimits"]["claude"]
    observed = limits.get("updatedAt")
    observed = observed / 1000 if isinstance(observed, (int, float)) else None
    claude = result["claude"]
    active_id = claude.get("activeAccountId")
    key = active_id or "system"
    acct_meta = {a["id"]: a for a in claude.get("accounts") or [] if isinstance(a, dict) and a.get("id")}
    readings, retry, reset_eligible = {key: _orca_weekly(limits, observed)}, {}, []
    limited = {key} if _rate_limited(limits) and not _reset_elapsed(limits, now) else set()
    try:
        with open(STATE + "/claude-accounts.last-good.json") as f:
            saved_accounts = json.load(f)
    except (OSError, ValueError):
        saved_accounts = {}
    if not isinstance(saved_accounts, dict):
        saved_accounts = {}
    for other in result["rateLimits"].get("inactiveClaudeAccounts") or []:
        other_id = other.get("accountId")
        if not other_id:
            continue
        other_limits = other.get("rateLimits") or {}
        other_obs = other.get("updatedAt") or other_limits.get("updatedAt")
        other_obs = other_obs / 1000 if isinstance(other_obs, (int, float)) else observed
        meta = acct_meta.get(other_id) or {}
        failure_kind = (other_limits.get("usageMetadata") or {}).get("failureKind")
        saved_entry = saved_accounts.get(other_id) if isinstance(saved_accounts.get(other_id), dict) else None
        if _reset_elapsed(other_limits, now):
            weekly = other_limits.get("weekly") or {}
            raw_reset = weekly.get("resetsAt")
            reset_eligible.append({
                "id": other_id,
                "resets_at": raw_reset / 1000 if isinstance(raw_reset, (int, float)) else None,
                "home": meta.get("home"),
                "org_uuid": meta.get("organizationUuid"),
            })
            continue
        if (other_limits.get("weekly") is None and failure_kind == "stale-token"
                and saved_entry and _reset_elapsed(saved_entry, now)):
            reset_eligible.append({
                "id": other_id,
                "resets_at": epoch(saved_entry.get("resets_at")),
                "home": meta.get("home"),
                "org_uuid": meta.get("organizationUuid"),
            })
            continue
        readings[other_id] = _orca_weekly(other_limits, other_obs)
        if _rate_limited(other_limits):
            limited.add(other_id)
        at = (other_limits.get("usageMetadata") or {}).get("retryAtMs")
        if isinstance(at, (int, float)):
            retry[other_id] = at / 1000
    return readings, retry, key, active_id, limited, reset_eligible, acct_meta


def _org_for_account(acct_id, acct_meta, claude_block):
    """Return organizationUuid for a managed Orca account id or the system default, without mixing homes."""
    if acct_id:
        meta = acct_meta.get(acct_id) or {}
        org = meta.get("organizationUuid")
        if isinstance(org, str) and org.strip():
            return org.strip()
        home = meta.get("home")
        if isinstance(home, str) and home.strip():
            return read_claude_json(home.strip()).get("org_uuid")
        return None
    sys_org = (claude_block or {}).get("systemDefaultOrganizationUuid")
    return sys_org.strip() if isinstance(sys_org, str) and sys_org.strip() else None


def orca_claude_accounts(now=None):
    """Managed Claude accounts from Orca: {"active": reading or None, "active_id", "others": [{"id", **reading}],
    "unread": [ids with no reading yet], "out": {ids that ran out: weekly 100% or rate limited},
    "reset_eligible": [inactive accounts whose resetsAt <= now], "active_org_uuid", "active_home"}.

    An inactive account whose reading failed with a retryAtMs is listed again once that time has passed.
    An inactive account whose weekly resetsAt <= now (including stale-token or rate_limited from the
    previous window) is placed in reset_eligible instead of out so claude_switch() can switch and probe it.
    None when Orca lists no managed Claude accounts or the call fails, so callers keep the old reading.
    """
    try:
        now = time.time() if now is None else now
        result = _orca_list()
        claude_block = result["claude"]
        if not claude_block["accounts"]:
            return None
        readings, retry, key, active_id, limited, reset_eligible, acct_meta = _account_readings(result, now=now)
        if any(readings.get(k) is None and at <= now for k, at in retry.items()):
            again = _account_readings(_orca_list(), now=now)[0]
            readings.update({k: v for k, v in again.items() if k in readings and readings.get(k) is None and v})
        preserve_ids = {item["id"] for item in reset_eligible if item.get("id")}
        good = carry_account_readings(readings, preserve_ids=preserve_ids)
        for k in limited:
            good[k] = {"pct": 100.0, "resets_at": (good.get(k) or {}).get("resets_at"), "observed_at": now}
        for acct_key, reading in list(good.items()):
            aid = None if acct_key == "system" else acct_key
            org = _org_for_account(aid, acct_meta, claude_block)
            if org:
                good[acct_key] = {**reading, "org_uuid": org}
        active_meta = acct_meta.get(active_id) if active_id else None
        active_org = _org_for_account(active_id, acct_meta, claude_block)
        active_home = active_meta.get("home") if active_meta else None
        reset_eligible.sort(key=lambda item: item["resets_at"] if item.get("resets_at") is not None else float("inf"))
        others = []
        for k, v in good.items():
            if k == key:
                continue
            entry = {"id": k, **v}
            meta = acct_meta.get(k) or {}
            if meta.get("home"):
                entry["home"] = meta["home"]
            others.append(entry)
        out = {k for k, v in good.items() if v["pct"] >= 100} | limited
        has_candidate = any(k != key and k not in out for k in good) or bool(reset_eligible)
        if key not in good and not has_candidate:
            return None
        return {
            "active": good.get(key),
            "active_id": active_id,
            "active_org_uuid": active_org,
            "active_home": active_home,
            "others": others,
            "unread": [k for k in readings if k not in good],
            "out": out,
            "reset_eligible": reset_eligible,
        }
    except Exception:
        return None


def _active_org_pause(provider, model, now, org_uuid):
    """Query active_pause for org_uuid without untagged local Claude pauses; tolerates 3-arg test stubs."""
    try:
        return active_pause(
            provider, model, now,
            include_untagged_local_claude=False,
            org_uuid=org_uuid,
        )
    except TypeError:
        return active_pause(provider, model, now)


def _account_org_blocked(org_uuid, now):
    """True when org_uuid has an active pool cooldown or org-scoped runtime pause."""
    if not org_uuid:
        return False
    cooldowns, _ = load_claude_pool_cooldowns(now)
    if org_uuid in cooldowns:
        return True
    pause = _active_org_pause("claude", None, now, org_uuid)
    return bool(pause and pause.get("org_uuid") == org_uuid)


def claude_switch(ceiling=None, now=None):
    """Select another managed Claude account when the active one is at the Claude ceiling (weekly percent
    at or over it, 99 since owner 2026-11-29), Orca reports it rate limited (owner 2026-11-23), or its
    org_uuid is paused/in cooldown. When the active account is unreadable (active is None), probes its own
    scoped credentials first before switching away. The reserve never switches. Prefers the least used
    healthy account under the ceiling; when none is measured healthy, switches to an inactive account
    whose resetsAt <= now and probes its scoped credentials.

    Returns the active refreshed reading or the new account's reading, or None when nothing changed.
    Running workers keep their account.
    """
    now = time.time() if now is None else now
    if ceiling is None:
        ceiling = ceiling_for("claude")
    accounts = orca_claude_accounts(now=now)
    if not accounts:
        return None
    active = accounts.get("active")
    active_key = accounts["active_id"] or "system"
    active_org = accounts.get("active_org_uuid")
    active_org_blocked = _account_org_blocked(active_org, now)
    if active is not None and active_key not in accounts["out"] and active["pct"] < ceiling and not active_org_blocked:
        return None
    if active is None and active_key not in accounts["out"] and not active_org_blocked:
        active_home = accounts.get("active_home")
        active_managed = bool(accounts.get("active_id"))
        if active_managed and not (isinstance(active_home, str) and active_home.strip()):
            probed_active = None
        else:
            try:
                probed_active = claude_refresh(
                    profile_home=active_home.strip() if active_managed else "",
                    org_uuid=active_org,
                )
            except Exception:
                probed_active = None
        if probed_active is not None:
            active = probed_active
            probed_org = probed_active.get("org_uuid") or active_org
            if probed_org and _account_org_blocked(probed_org, now):
                active_org = probed_org
                active_org_blocked = True
            elif active["pct"] < ceiling:
                return probed_active
    if active_org_blocked:
        switch_reason = f"org {active_org} is paused or in cooldown"
    elif active is None:
        switch_reason = "was unreadable after refresh"
    else:
        switch_reason = f"reached the ceiling or ran out ({active['pct']:g}%)"
    free = [o for o in accounts["others"]
            if o["id"] not in accounts["out"] and o["pct"] < ceiling
            and not _account_org_blocked(o.get("org_uuid"), now)]
    if free:
        best = min(free, key=lambda o: o["pct"])
        try:
            done = subprocess.run([ORCA, "account", "select", "--agent", "claude", "--account", best["id"]],
                                  capture_output=True, text=True, timeout=5)
        except Exception:
            return None
        if done.returncode:
            return None
        print(f"usage-gate: claude account {str(accounts['active_id'] or 'system')[:8]} {switch_reason}, "
              f"switched to {best['id'][:8]} at {best['pct']:g}%",
              file=sys.stderr)
        return {k: v for k, v in best.items() if k not in ("id", "home")}
    for cand in accounts.get("reset_eligible") or []:
        if _account_org_blocked(cand.get("org_uuid"), now):
            continue
        try:
            done = subprocess.run([ORCA, "account", "select", "--agent", "claude", "--account", cand["id"]],
                                  capture_output=True, text=True, timeout=5)
        except Exception:
            return None
        if done.returncode:
            continue
        print(f"usage-gate: claude account {str(accounts['active_id'] or 'system')[:8]} {switch_reason}, "
              f"switched to {cand['id'][:8]} (past resetsAt) to probe",
              file=sys.stderr)
        cand_home = cand.get("home")
        if not (isinstance(cand_home, str) and cand_home.strip()):
            probed = None
        else:
            try:
                probed = claude_refresh(profile_home=cand_home.strip(), org_uuid=cand.get("org_uuid"))
            except Exception:
                probed = None
        if probed:
            return probed
        return {"pct": None, "observed_at": None, "resets_at": None,
                "org_uuid": cand.get("org_uuid"), "stale": True}
    return None


def claude_combined(ceiling, reserve, now):
    """Headroom summed over every managed Claude account: weekly percent left (to the ceiling, less the
    reserve), and points per day left until each account's weekly reset. None without Orca accounts."""
    accounts = orca_claude_accounts(now=now)
    if not accounts:
        return None
    active_key = accounts["active_id"] or "system"
    all_entries = ([(active_key, accounts["active"])] if accounts.get("active") is not None else []) + [
        (o["id"], o) for o in accounts["others"]
    ]
    if not all_entries:
        return None
    readings = [r for k, r in all_entries if k not in accounts["out"]]
    rooms = [max(ceiling - r["pct"], 0.0) for r in readings]
    per_day = sum(room / (max((float(r["resets_at"]) - now) / 86400, MIN_DAYS) if r.get("resets_at") else 7.0)
                  for room, r in zip(rooms, readings))
    out = {"accounts": len(all_entries), "headroom": round(max(sum(rooms) - reserve, 0.0), 1),
           "pace": round(per_day, 1), "unread": accounts["unread"]}
    if len(all_entries) > 1:
        # Raw exhaustion uses pct alone (no reserve) so running workers never look like exhausted quota.
        out["all_accounts_exhausted"] = all(k in accounts["out"] or r["pct"] >= ceiling for k, r in all_entries)
        future_resets = []
        for _k, r in all_entries:
            rt = epoch(r.get("resets_at"))
            if rt is not None and math.isfinite(rt) and rt > now:
                future_resets.append(rt)
        if future_resets:
            out["earliest_resets_at"] = min(future_resets)
    return out


def claude_reading(path=None):
    managed_profile = False
    expected_org = None
    if path is None:
        accounts = orca_claude_accounts()
        if accounts:
            return accounts.get("active")
        _home, expected_org, managed_profile = _resolve_claude_profile_context()
    try:
        with open(path or STATE + "/claude-rate-limits.json") as f:
            d = json.load(f)
        w = d["seven_day"]
        reading = {"pct": float(w["used_percentage"]), "resets_at": w.get("resets_at"),
                   "observed_at": d.get("_written_at")}
        org = d.get("org_uuid")
        if isinstance(org, str) and org.strip():
            reading["org_uuid"] = org.strip()
        if d.get("account_mismatch"):
            reading["account_mismatch"] = True
        if path is None and managed_profile:
            cached_org = reading.get("org_uuid")
            if not expected_org or not cached_org or cached_org != expected_org:
                return None
        return reading
    except (OSError, ValueError, KeyError, TypeError):
        return None


def _safe_cooldown_reason(reason, fallback="pool cooldown"):
    """Sanitize a cooldown reason so tokens, secrets, or long raw outputs are never stored."""
    if not isinstance(reason, str):
        return fallback
    cleaned = " ".join(reason.split()).strip()
    if not cleaned or _SECRET_REASON_RE.search(cleaned):
        return fallback
    return cleaned[:120]


def _validate_org_uuid(org_uuid):
    if not isinstance(org_uuid, str):
        return None
    val = org_uuid.strip()
    if not val or not _ORG_UUID_RE.fullmatch(val):
        return None
    return val


def claude_pool_cooldowns_path():
    """Path to the org_uuid-keyed Claude subscription pool cooldown state JSON."""
    env = os.environ.get("USAGE_GATE_CLAUDE_POOLS")
    if env:
        return env
    return os.path.join(STATE, "claude-pool-cooldowns.json")


def parse_claude_pool_limit(text, now=None):
    """Parse a Claude spend/rate limit error into (until_epoch, canonical_reason), or None.

    Accepts explicit resetsAt / resets_at (ISO or epoch/ms), 'resets at <ISO>', or 'resets in Nd Nh Nm'.
    Falls back to a bounded CLAUDE_POOL_COOLDOWN_DEFAULT_SEC when no future reset time is present.
    Never returns raw error text (only canonical labels).
    """
    now = time.time() if now is None else now
    if not isinstance(text, str) or not text.strip():
        return None
    matched_reason = None
    for pattern, label in CLAUDE_POOL_LIMIT_PATTERNS:
        if pattern.search(text):
            matched_reason = label
            break
    if matched_reason is None:
        return None
    until = None
    key_match = CLAUDE_RESETS_KEY_RE.search(text)
    if key_match:
        raw_val = key_match.group(1) or key_match.group(2)
        parsed = _usage_epoch(raw_val)
        if parsed is not None and math.isfinite(parsed) and parsed > now:
            until = parsed
    if until is None:
        at_match = CLAUDE_RESETS_AT_RE.search(text)
        if at_match:
            parsed = epoch(at_match.group(1))
            if parsed is not None and math.isfinite(parsed) and parsed > now:
                until = parsed
    if until is None:
        in_match = CLAUDE_RESETS_IN_RE.search(text)
        if in_match and any(in_match.groups()):
            days, hours, minutes = (int(g or 0) for g in in_match.groups())
            until = now + days * 86400 + hours * 3600 + minutes * 60
    if until is None or not math.isfinite(until) or until <= now:
        until = now + CLAUDE_POOL_COOLDOWN_DEFAULT_SEC
    return until, matched_reason


def load_claude_pool_cooldowns(now=None, path=None):
    """Return (active_pools_dict, error_str) keyed by org_uuid.

    Missing file -> ({}, None). Unreadable, malformed JSON, or invalid cooldown entries return
    an error string so callers fail closed for Claude.
    """
    now = time.time() if now is None else now
    target = path or claude_pool_cooldowns_path()
    try:
        with open(target, encoding="utf-8") as f:
            data = json.load(f)
    except FileNotFoundError:
        return {}, None
    except (OSError, ValueError) as exc:
        return {}, f"claude pool cooldown file unreadable or invalid JSON ({type(exc).__name__})"
    if not isinstance(data, dict):
        return {}, "claude pool cooldown file must be a JSON object"
    raw_pools = data.get("pools")
    if raw_pools is None:
        raw_pools = {}
    if not isinstance(raw_pools, dict):
        return {}, "claude pool cooldown pools field must be a JSON object"
    active = {}
    for raw_org, entry in raw_pools.items():
        org = _validate_org_uuid(raw_org)
        if not org or not isinstance(entry, dict):
            return {}, f"invalid cooldown entry for pool {str(raw_org)[:32]}"
        raw_until = entry.get("until")
        if raw_until is None or isinstance(raw_until, bool):
            return {}, f"invalid cooldown until value for pool {org}"
        until = _usage_epoch(raw_until)
        if until is None or not math.isfinite(until) or until <= 0:
            return {}, f"invalid cooldown until timestamp for pool {org}"
        if until > now:
            item = {
                "until": until,
                "reason": _safe_cooldown_reason(entry.get("reason")),
            }
            rec = _usage_epoch(entry.get("recorded_at"))
            if rec is not None and math.isfinite(rec):
                item["recorded_at"] = rec
            src = entry.get("source")
            if isinstance(src, str) and src.strip() and not _SECRET_REASON_RE.search(src):
                item["source"] = src.strip()[:64]
            active[org] = item
    return active, None


def record_claude_pool_cooldown(org_uuid, until=None, reason=None, text=None, now=None, path=None, source="cli"):
    """Record a pool-level cooldown keyed by org_uuid without storing secrets or raw text.

    Never shortens an existing later cooldown for the same org_uuid. Refuses to overwrite a
    corrupt existing cooldown file. Returns the recorded cooldown dict, or None when `text`
    is supplied without `until` and contains no recognized limit error.
    """
    now = time.time() if now is None else now
    org = _validate_org_uuid(org_uuid)
    if not org:
        raise ValueError("invalid org_uuid")
    parsed_reason = None
    if text is not None:
        parsed = parse_claude_pool_limit(text, now=now)
        if parsed is None and until is None:
            return None
        if parsed is not None:
            parsed_until, parsed_reason = parsed
            if until is None:
                until = parsed_until
    if until is None:
        resolved_until = now + CLAUDE_POOL_COOLDOWN_DEFAULT_SEC
    else:
        resolved_until = _usage_epoch(until)
        if resolved_until is None or not math.isfinite(resolved_until) or resolved_until <= now:
            raise ValueError("cooldown until must be a future timestamp")
    safe_reason = _safe_cooldown_reason(reason if reason is not None else parsed_reason)
    safe_source = _safe_cooldown_reason(source, fallback="cli")[:64]
    target = path or claude_pool_cooldowns_path()
    existing, err = load_claude_pool_cooldowns(now=now, path=target)
    if err:
        raise ValueError(err)
    kept = existing.get(org)
    if kept and kept["until"] > resolved_until:
        entry = dict(kept)
    else:
        entry = {
            "until": resolved_until,
            "reason": safe_reason,
            "recorded_at": now,
            "source": safe_source,
        }
    existing[org] = entry
    os.makedirs(os.path.dirname(target) or ".", exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".claude-pools-", suffix=".tmp", dir=os.path.dirname(target) or ".")
    try:
        os.chmod(tmp_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "pools": existing}, f, indent=2, sort_keys=True)
            f.flush()
        os.replace(tmp_path, target)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    return {"org_uuid": org, **entry, "until_local": local(entry["until"])}


def _read_claude_cache_file(path):
    """Read a claude-rate-limits.json file returning (dict_or_None, corrupt_error_or_None).

    Missing file -> (None, None). Non-object valid JSON is treated as unusable without corrupt error
    so existing malformed-cache peer tests continue to skip it. Syntax errors / OSError report error.
    """
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except FileNotFoundError:
        return None, None
    except (OSError, ValueError) as exc:
        return None, f"unreadable or invalid JSON ({type(exc).__name__})"
    return (data, None) if isinstance(data, dict) else (None, None)


def _host_org_uuid(host=None, state=None):
    """Best-effort org_uuid for local (host=None) or remote host from cached rate-limit files."""
    base = state or STATE
    if host:
        path = os.path.join(base, "hosts", host.lower(), "claude-rate-limits.json")
        if not re.fullmatch(r"[A-Za-z0-9._-]+", host) or host in (".", ".."):
            return None
        data, _ = _read_claude_cache_file(path)
        org = (data or {}).get("org_uuid")
        return org.strip() if isinstance(org, str) and org.strip() else None
    data, _ = _read_claude_cache_file(os.path.join(base, "claude-rate-limits.json"))
    org = (data or {}).get("org_uuid")
    if isinstance(org, str) and org.strip():
        return org.strip()
    return read_claude_json().get("org_uuid")


def claude_subscription_pools(now=None, ceiling=None, reserve=0.0, state=None, cooldowns_path=None):
    """Group local and per-host Claude rate-limit readings by org_uuid subscription pool.

    Returns {"pools": {org_uuid: pool_dict}, "host_pools": {host_lower: org_uuid},
             "errors": [{"path", "error"}], "cooldown_error": str_or_None}.
    """
    now = time.time() if now is None else now
    if ceiling is None:
        ceiling = ceiling_for("claude")
    base = state or STATE
    cooldowns, cooldown_err = load_claude_pool_cooldowns(now=now, path=cooldowns_path)
    errors = []
    host_pools = {}
    grouped = {}  # org_uuid -> {"hosts": set(), "readings": [], "mismatched_hosts": set()}
    local_org = read_claude_json().get("org_uuid") if base == STATE else None

    def ingest(host_name, path, fallback_org=None):
        data, err = _read_claude_cache_file(path)
        if err:
            errors.append({"path": path, "host": host_name, "error": err})
            return
        if not data:
            return
        org = data.get("org_uuid")
        if not (isinstance(org, str) and org.strip()):
            org = fallback_org
        org = _validate_org_uuid(org)
        if not org:
            return
        bucket = grouped.setdefault(org, {"hosts": set(), "readings": [], "mismatched_hosts": set()})
        bucket["hosts"].add(host_name)
        host_pools[host_name.lower()] = org
        if data.get("account_mismatch"):
            bucket["mismatched_hosts"].add(host_name)
            return
        week = data.get("seven_day")
        if not isinstance(week, dict):
            return
        pct = _percent_used(week.get("used_percentage"))
        resets_at = epoch(week.get("resets_at"))
        observed_at = epoch(data.get("_written_at"))
        if pct is None or observed_at is None:
            return
        reading = fresh({"pct": pct, "resets_at": resets_at, "observed_at": observed_at}, now)
        if reading:
            reading["host"] = host_name
            bucket["readings"].append(reading)

    hosts_dir = os.path.join(base, "hosts")
    try:
        host_names = sorted(os.listdir(hosts_dir))
    except OSError:
        host_names = []
    for name in host_names:
        host_file = os.path.join(hosts_dir, name, "claude-rate-limits.json")
        if os.path.isfile(host_file):
            ingest(name, host_file)
    local_file = os.path.join(base, "claude-rate-limits.json")
    if os.path.isfile(local_file):
        ingest(this_host(), local_file, fallback_org=local_org)

    pools = {}
    for org in sorted(set(grouped) | set(cooldowns)):
        info = grouped.get(org, {"hosts": set(), "readings": [], "mismatched_hosts": set()})
        readings = info["readings"]
        cooldown = cooldowns.get(org)
        pct = headroom_val = pace_val = resets_at = observed_at = None
        mismatch = False
        if readings:
            future_resets = [r["resets_at"] for r in readings if r.get("resets_at") is not None and r["resets_at"] > now]
            if len(future_resets) > 1 and max(future_resets) - min(future_resets) > MAX_POOL_RESET_GAP:
                mismatch = True
            # Freshest reading wins; tie-break conservatively by highest used percent.
            best = max(readings, key=lambda r: (r["observed_at"], r["pct"]))
            pct = best["pct"]
            resets_at = best.get("resets_at")
            observed_at = best["observed_at"]
            headroom_val = round(max(ceiling - pct - reserve, 0.0), 1)
            days = max((float(resets_at) - now) / 86400, MIN_DAYS) if resets_at else 7.0
            pace_val = round(headroom_val / days, 1)
        blocked_until = None
        if cooldown:
            verdict = "blocked"
            blocked_until = cooldown["until"]
            reason = (f"subscription pool {org} cooled down until {local(cooldown['until'])}: "
                      f"{cooldown.get('reason') or 'pool cooldown'}")
        elif mismatch:
            verdict = "unknown"
            reason = f"subscription pool {org} has disagreeing resets_at across hosts"
        elif readings and pct + reserve >= ceiling:
            verdict = "blocked"
            blocked_until = resets_at
            reason = (f"subscription pool {org} above ceiling ({pct:g}% + {reserve:g}% >= {ceiling:g}%)"
                      + (f" until {local(resets_at)}" if resets_at else ""))
        elif readings:
            verdict = "allowed"
            reason = None
        else:
            verdict = "unknown"
            reason = f"no fresh reading for subscription pool {org}"
        pools[org] = {
            "org_uuid": org,
            "hosts": sorted(info["hosts"]),
            "verdict": verdict,
            "weekly_used": pct,
            "headroom": headroom_val,
            "ceiling": ceiling,
            "reserve": reserve,
            "pace": pace_val,
            "resets_at": resets_at,
            "resets_local": local(resets_at) if resets_at else None,
            "observed_at": observed_at,
            "reading_age_min": round((now - observed_at) / 60, 1) if observed_at is not None else None,
            "cooldown": ({**cooldown, "until_local": local(cooldown["until"])} if cooldown else None),
            "blocked_until": blocked_until,
            "blocked_until_local": local(blocked_until) if blocked_until else None,
            "account_mismatch": mismatch,
            "reason": reason,
        }
    return {
        "pools": pools,
        "host_pools": host_pools,
        "errors": errors,
        "cooldown_error": cooldown_err,
    }


def _claude_pool_block_result(org_uuid, cooldown, cooldown_err=None, host=None, reason=None,
                              blocked_until=None, source=None):
    """Structured pool-blocked verdict naming the org_uuid and reset time."""
    if cooldown_err:
        res = {
            "provider": "claude",
            "verdict": "blocked",
            "reason": f"claude pool cooldown state error: {cooldown_err}",
            "source": source or claude_pool_cooldowns_path(),
            "reading_age_min": None,
            "pool_blocked": True,
            "pool_cooldown_error": True,
        }
    elif cooldown:
        until = cooldown["until"]
        res = {
            "provider": "claude",
            "verdict": "blocked",
            "org_uuid": org_uuid,
            "pool_blocked": True,
            "pool_cooldown": True,
            "blocked_until": until,
            "blocked_until_local": local(until),
            "resets_at": until,
            "resets_local": local(until),
            "reason": (f"subscription pool {org_uuid} cooled down until {local(until)}: "
                       f"{cooldown.get('reason') or 'pool cooldown'}"),
            "source": source or claude_pool_cooldowns_path(),
            "reading_age_min": None,
        }
    else:
        res = {
            "provider": "claude",
            "verdict": "blocked",
            "org_uuid": org_uuid,
            "pool_blocked": True,
            "reason": reason or f"subscription pool {org_uuid} blocked",
            "source": source or STATE,
            "reading_age_min": None,
        }
        if blocked_until is not None:
            res["blocked_until"] = blocked_until
            res["blocked_until_local"] = local(blocked_until)
            res["resets_at"] = blocked_until
            res["resets_local"] = local(blocked_until)
    if host:
        res["host"] = host
    return res


def _fresher_peer_pool_block(org_uuid, reading_observed_at, ceiling, reserve, now, exclude_host=None,
                             exclude_local=False):
    """Return a pool-blocked dict when a fresher unflagged same-org peer reading is at/above ceiling."""
    if not org_uuid:
        return None
    peers = _peers()
    if not peers:
        return None
    caches = peers.same_org_caches(
        STATE, org_uuid, read_claude_json().get("org_uuid"),
        None if exclude_local else this_host(), exclude_host,
    )
    best = None
    for peer_name, raw in caches:
        week = raw.get("seven_day") if isinstance(raw.get("seven_day"), dict) else {}
        pct = _percent_used(week.get("used_percentage"))
        observed = epoch(raw.get("_written_at"))
        resets_at = epoch(week.get("resets_at"))
        if pct is None or observed is None:
            continue
        r = fresh({"pct": pct, "resets_at": resets_at, "observed_at": observed}, now)
        if not r:
            continue
        if reading_observed_at is not None and r["observed_at"] <= reading_observed_at:
            continue
        if best is None or (r["observed_at"], r["pct"]) > (best[0]["observed_at"], best[0]["pct"]):
            best = (r, peer_name)
    if not best:
        return None
    peer_r, peer_name = best
    if peer_r["pct"] + reserve >= ceiling:
        until = peer_r.get("resets_at")
        reason = (f"subscription pool {org_uuid} above ceiling ({peer_r['pct']:g}% + {reserve:g}% >= {ceiling:g}%)"
                  + (f" until {local(until)}" if until else "")
                  + f" (peer {peer_name})")
        return _claude_pool_block_result(
            org_uuid, None, reason=reason, blocked_until=until,
            source=f"same-org-pool:{peer_name}",
        )
    return None


def claude_day_start(midnight, path=None):
    """First statusline reading of the local day (statusline.sh writes it once a day)."""
    r = claude_reading(path or STATE + "/claude-day-start.json")
    t = epoch((r or {}).get("observed_at"))
    return r if t is not None and t >= midnight else None


def _usage_epoch(at):
    """Epoch seconds from an ISO timestamp, epoch seconds, or unix milliseconds."""
    value = epoch(at)
    if value is not None and value > 10_000_000_000:
        return value / 1000.0
    return value


def _percent_used(value):
    if isinstance(value, bool):
        return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(number) or not 0 <= number <= 100:
        return None
    return number


def cursor_parse(summary, now):
    """Included-usage percent for every model named in autoBucketModels.

    GetCurrentPeriodUsage puts that percent on planUsage and lists the models it
    covers, including Composer and the Grok models a worker can start. The
    usage-summary meter individualUsage.plan.autoPercentUsed is a different number:
    on a weekly included plan it stays 0 while those models run, so it never
    overrides a period reading. Without autoBucketModels, fall back to that
    usage-summary percent. A model absent from autoBucketModels is not measured.
    Missing usage stays unknown, never an inferred zero.
    """
    if not isinstance(summary, dict):
        return None
    reset = _usage_epoch(summary.get("billingCycleEnd"))
    began = _usage_epoch(summary.get("billingCycleStart"))
    models = summary.get("autoBucketModels")
    plan_usage = summary.get("planUsage") if isinstance(summary.get("planUsage"), dict) else None
    if isinstance(models, list) and plan_usage and summary.get("enabled") is not False:
        names = [model for model in models if isinstance(model, str) and model]
        pct = _percent_used(plan_usage.get("autoPercentUsed"))
        if pct is None:
            pct = _percent_used(plan_usage.get("totalPercentUsed"))
        if names and pct is not None and reset is not None:
            reading = {"pct": pct, "resets_at": reset, "observed_at": now, "models": names}
            if began is not None:
                reading["began_at"] = began
            return fresh(reading, now)
        if names:
            return None
    try:
        plan = summary["individualUsage"]["plan"]
        pct = _percent_used(plan.get("autoPercentUsed"))
        if plan.get("enabled") is False or pct is None or reset is None:
            return None
        return fresh({"pct": pct, "resets_at": reset, "observed_at": now}, now)
    except (KeyError, TypeError, AttributeError):
        return None


def cursor_tokens():
    """Read desktop state and installed cursor-agent credential stores without writes.

    The CLI uses macOS keychain service cursor-access-token/account cursor-user;
    its file store uses .cursor/auth.json on macOS or XDG_CONFIG_HOME/cursor/auth.json
    on Linux (default ~/.config), with the accessToken key. Never log these values.
    """
    import sqlite3
    db = (HOME + "/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
          if sys.platform == "darwin" else HOME + "/.config/Cursor/User/globalStorage/state.vscdb")
    try:
        con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=2)
        try:
            row = con.execute("select value from ItemTable where key='cursorAuth/accessToken'").fetchone()
        finally:
            con.close()
        if row:
            yield row[0]
    except (OSError, sqlite3.Error):
        pass
    if sys.platform == "darwin":
        try:
            result = subprocess.run(["security", "find-generic-password", "-a", "cursor-user",
                                     "-s", "cursor-access-token", "-w"], stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, text=True, timeout=3)
            if result.returncode == 0:
                yield result.stdout.strip()
        except (OSError, subprocess.SubprocessError):
            pass
    auth = (HOME + "/.cursor/auth.json" if sys.platform == "darwin" else
            os.path.join(os.environ.get("XDG_CONFIG_HOME") or HOME + "/.config", "cursor/auth.json"))
    try:
        with open(auth) as f:
            yield json.load(f).get("accessToken")
    except (OSError, ValueError, AttributeError):
        pass


def cursor_reading(path=None):
    """Read-only; tokens and the dashboard cookie stay in memory, never in logs or argv."""
    path = path or CURSOR_SUMMARY
    try:
        if path:
            return cursor_parse(json.load(open(path)), time.time())
        import base64, urllib.error, urllib.parse, urllib.request
        now = time.time()
        for token in cursor_tokens():
            # Opaque desktop tokens cannot supply the dashboard user id. Try the CLI
            # store instead; never guess a user id or send an invented credential.
            try:
                if not isinstance(token, str) or len(token.split(".")) != 3:
                    continue
                user = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "==="))["sub"].split("|")[-1]
                if not user:
                    continue
            except (ValueError, KeyError, TypeError, AttributeError):
                continue
            # Included usage names every covered model. A 401/403 is a dead token;
            # try the next store before the usage-summary meter, which can read 0
            # while those models are running.
            try:
                request = urllib.request.Request(
                    CURSOR_PERIOD_URL, data=b"{}", method="POST",
                    headers={"Authorization": "Bearer " + token, "Content-Type": "application/json",
                             "Connect-Protocol-Version": "1"})
                with urllib.request.urlopen(request, timeout=8) as response:
                    reading = cursor_parse(json.load(response), now)
                if reading:
                    reading["source"] = CURSOR_PERIOD_URL
                    return reading
            except urllib.error.HTTPError as error:
                if error.code in (401, 403):
                    continue
            except (OSError, ValueError, TypeError):
                pass
            cookie = "WorkosCursorSessionToken=" + urllib.parse.quote(f"{user}::{token}", safe="")
            try:
                with urllib.request.urlopen(urllib.request.Request(
                        CURSOR_URL, headers={"Cookie": cookie}), timeout=8) as response:
                    reading = cursor_parse(json.load(response), now)
                if reading:
                    reading["source"] = CURSOR_URL
                    return reading
            except urllib.error.HTTPError as error:
                if error.code in (401, 403):
                    continue
                raise
    except Exception:
        return None


def _tool_bin(name, fallback):
    """Resolve a tool that a minimal automation PATH does not include."""
    found = shutil.which(name)
    if found:
        return found
    if fallback and os.access(fallback, os.X_OK):
        return fallback
    return name


def antigravity_fetch():
    """Read local quota without persisting or displaying the server's CSRF token."""
    import re, urllib.request
    deadline = time.monotonic() + 7
    lsof = _tool_bin("lsof", "/usr/sbin/lsof")
    try:
        processes = subprocess.run(["ps", "-axo", "pid,command"], capture_output=True,
                                   text=True, timeout=2).stdout
        for line in processes.splitlines():
            # The binary is language_server_macos in older builds, language_server since 2026-10.
            if not re.search(r"/language_server(?:_macos)?\s", line):
                continue
            token = re.search(r"--csrf_token(?:=|\s+)(\S+)", line)
            if not token or not line.split()[0].isdigit():
                continue
            ports = subprocess.run([lsof, "-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-p",
                                    line.split()[0]], capture_output=True, text=True, timeout=2).stdout
            for port in sorted(set(re.findall(r":(\d+) \(LISTEN\)", ports))):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                request = urllib.request.Request(
                    f"https://127.0.0.1:{port}/exa.language_server_pb.LanguageServerService/GetUserStatus",
                    data=json.dumps({"metadata": {"ideName": "antigravity",
                                    "extensionName": "antigravity", "locale": "en"}}).encode(),
                    headers={"Content-Type": "application/json", "Connect-Protocol-Version": "1",
                             "X-Codeium-Csrf-Token": token.group(1)})
                try:
                    # The local server uses a self-signed certificate. Never use a proxy.
                    # Imported here: a Python built without its OpenSSL library must yield no reading, not raise.
                    import ssl
                    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}),
                        urllib.request.HTTPSHandler(context=ssl._create_unverified_context()))
                    with opener.open(request, timeout=min(2, remaining)) as response:
                        payload = json.load(response)
                    if isinstance(payload, dict) and "userStatus" in payload:
                        return payload
                except Exception:
                    continue
    except Exception:
        pass
    return None


def antigravity_pool(model):
    model = model.lower().replace(" ", "-")
    if model.startswith(("claude-", "gpt-oss")):
        return "claude"
    if model.startswith("gemini-"):
        if "flash" in model.split("-"):
            return "gemini-flash"
        if set(model.split("-")) & {"neon", "helium", "pro"}:
            return "gemini-pro"
    return None


def _agy_pool_key(label):
    lower = (label or "").strip().lower()
    if not lower:
        return None
    if "gemini" in lower:
        tokens = set(re.split(r"[\s_-]+", lower))
        if "flash" in tokens:
            return "gemini-flash"
        if tokens & {"pro", "neon", "helium"}:
            return "gemini-pro"
        return "gemini"
    if "claude" in lower or "gpt" in lower:
        return "claude"
    return None


def _parse_remaining_pct(raw):
    if isinstance(raw, bool):
        return None
    text = str(raw).strip().rstrip("%").strip() if raw is not None else ""
    try:
        val = float(text)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(val) or not 0.0 <= val <= 100.0:
        return None
    return val


def parse_agy_usage_tsv(text):
    """Parse non-TTY `agy usage` TSV lines into per-pool weekly and five-hour remaining windows."""
    cleaned = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", text or "")
    pools = {}
    for raw_line in cleaned.splitlines():
        if "\r" in raw_line:
            raw_line = raw_line.split("\r")[-1]
        line = raw_line.strip()
        if not line or line.lower().startswith("quota:"):
            continue
        parts = [p.strip() for p in line.split("\t")]
        if len(parts) < 4:
            continue
        key = _agy_pool_key(parts[0])
        rem = _parse_remaining_pct(parts[2])
        resets_raw = parts[3]
        if key is None or rem is None or epoch(resets_raw) is None:
            continue
        win = parts[1].lower()
        entry = pools.setdefault(key, {})
        if "weekly" in win:
            entry["weekly_remaining_pct"] = rem
            entry["weekly_resets_at"] = resets_raw
        elif "five hour" in win or "5 hour" in win or "5-hour" in win or "five_hour" in win:
            entry["five_hour_remaining_pct"] = rem
            entry["five_hour_resets_at"] = resets_raw
    return pools


def _agy_window_reading(entry, observed_at, now):
    """Compute effective used % from weekly and five-hour remaining windows; return the binding window."""
    if not isinstance(entry, dict):
        return None
    candidates = []
    windows = {}
    for win_name, rem_key, reset_key in (
        ("weekly", "weekly_remaining_pct", "weekly_resets_at"),
        ("five_hour", "five_hour_remaining_pct", "five_hour_resets_at"),
    ):
        rem = _parse_remaining_pct(entry.get(rem_key))
        raw_reset = entry.get(reset_key)
        resets = epoch(raw_reset) if raw_reset is not None else None
        if rem is None or resets is None or not math.isfinite(resets) or resets <= now:
            continue
        used = round(100.0 - rem, 10)
        resets_iso = str(raw_reset).strip() if isinstance(raw_reset, str) else None
        windows[win_name] = {"used_pct": used, "remaining_pct": rem, "resets_at": resets, "resets_at_iso": resets_iso}
        candidates.append((used, resets, resets_iso, win_name))
    if not candidates:
        return None
    # Highest used % is the binding constraint; on a tie, the later reset governs when both clear.
    used, resets, resets_iso, win_name = max(candidates, key=lambda c: (c[0], c[1]))
    reading = {
        "pct": used,
        "resets_at": resets,
        "window": win_name,
        "observed_at": observed_at,
        "source": "host-telemetry",
        "windows": windows,
    }
    if resets_iso:
        reading["resets_at_iso"] = resets_iso
    return reading


def antigravity_telemetry_pools(path=None, now=None):
    """Read fresh per-pool Antigravity quota from host-telemetry.json ahead of legacy GetUserStatus."""
    now = time.time() if now is None else now
    target = path or os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
    try:
        with open(target, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, TypeError):
        return None
    if not isinstance(data, dict) or data.get("schema") != 1:
        return None
    observed_at = epoch(data.get("generated_at_epoch"))
    if observed_at is None:
        observed_at = epoch(data.get("generated_at"))
    if observed_at is None or not math.isfinite(observed_at) or not (-5 <= now - observed_at <= MAX_AGE):
        return None
    agy = data.get("agy")
    if not isinstance(agy, dict) or agy.get("signed_in") is False:
        return None
    raw_pools = agy.get("pools")
    if not isinstance(raw_pools, dict):
        return None
    pools = {}
    for raw_key, entry in raw_pools.items():
        mapped = _agy_pool_key(raw_key)
        if mapped is None:
            continue
        reading = _agy_window_reading(entry, observed_at, now)
        if reading is None:
            continue
        if mapped == "gemini":
            pools.setdefault("gemini-flash", dict(reading))
            pools.setdefault("gemini-pro", dict(reading))
        else:
            pools[mapped] = reading
    return pools or None


AGY_SWITCH_HYSTERESIS_PCT = 10.0
AGY_SWITCH_COOLDOWN_SEC = 300
AGY_AUTH_BROKEN_COOLDOWN_SEC = 1800


def _agy_account_key(subject=None, email=None):
    """Canonical Antigravity account key: non-empty subject, else normalized lowercase email."""
    sub = subject.strip() if isinstance(subject, str) and subject.strip() else None
    em = email.strip().lower() if isinstance(email, str) and email.strip() else None
    return sub or em


def _same_agy_key(left, right):
    if not isinstance(left, str) or not isinstance(right, str):
        return False
    lval, rval = left.strip(), right.strip()
    if not lval or not rval:
        return False
    if "@" in lval or "@" in rval:
        return lval.lower() == rval.lower()
    return lval == rval


def _agy_key_matches(target_key, candidate):
    if isinstance(candidate, (tuple, list, set, frozenset)):
        return any(_same_agy_key(target_key, item) for item in candidate if isinstance(item, str) and item.strip())
    return _same_agy_key(target_key, candidate)


def _agy_account_aliases(acct_or_key):
    """Return tuple of non-empty identity strings (account_key, subject, email) for matching."""
    if isinstance(acct_or_key, dict):
        vals = []
        for field in ("account_key", "subject", "account_subject", "email", "account_email"):
            raw = acct_or_key.get(field)
            if isinstance(raw, str) and raw.strip():
                norm = raw.strip().lower() if "email" in field else raw.strip()
                if norm not in vals:
                    vals.append(norm)
        return tuple(vals)
    if isinstance(acct_or_key, (tuple, list, set, frozenset)):
        return tuple(v.strip() for v in acct_or_key if isinstance(v, str) and v.strip())
    if isinstance(acct_or_key, str) and acct_or_key.strip():
        return (acct_or_key.strip(),)
    return ()


def _agy_identity_matches(doc_sub, doc_email, doc_key, acct_sub, acct_email, acct_key):
    """Match a telemetry/peer quota doc against an Orca Antigravity account, tolerating null subject."""
    d_sub = doc_sub.strip() if isinstance(doc_sub, str) and doc_sub.strip() else None
    d_em = doc_email.strip().lower() if isinstance(doc_email, str) and doc_email.strip() else None
    d_key = doc_key.strip() if isinstance(doc_key, str) and doc_key.strip() else (d_sub or d_em)
    a_sub = acct_sub.strip() if isinstance(acct_sub, str) and acct_sub.strip() else None
    a_em = acct_email.strip().lower() if isinstance(acct_email, str) and acct_email.strip() else None
    a_key = acct_key.strip() if isinstance(acct_key, str) and acct_key.strip() else (a_sub or a_em)
    if d_sub and a_sub:
        return d_sub == a_sub
    if d_em and a_em:
        return d_em == a_em
    if d_key:
        return any(_same_agy_key(d_key, cand) for cand in (a_key, a_sub, a_em) if cand)
    return False


def _agy_switch_cooldown_sec():
    raw = os.environ.get("USAGE_GATE_AGY_SWITCH_COOLDOWN")
    if raw is not None and raw.strip():
        try:
            val = float(raw)
            if math.isfinite(val) and val >= 0:
                return val
        except ValueError:
            pass
    try:
        val = float(load_config().get("antigravity_switch_cooldown_sec", AGY_SWITCH_COOLDOWN_SEC))
        if math.isfinite(val) and val >= 0:
            return val
    except Exception:
        pass
    return float(AGY_SWITCH_COOLDOWN_SEC)


def _agy_switch_state_path():
    return os.path.join(STATE, "antigravity-switch-state.json")


def _agy_last_good_path():
    return os.path.join(STATE, "antigravity-accounts.last-good.json")


def _write_json_atomic(path, payload):
    parent = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".usage-gate-", suffix=".tmp", dir=parent)
    try:
        os.chmod(tmp_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
            handle.flush()
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


_AGY_PEER_STDIN_CACHE = _UNSET


def _load_agy_switch_state(now=None):
    now = time.time() if now is None else now
    try:
        with open(_agy_switch_state_path(), encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        data = {}
    if not isinstance(data, dict):
        data = {}
    raw_broken = data.get("auth_broken")
    broken = {}
    if isinstance(raw_broken, dict):
        for key, entry in raw_broken.items():
            if not isinstance(key, str) or not key.strip() or not isinstance(entry, dict):
                continue
            until = epoch(entry.get("until"))
            if until is not None and math.isfinite(until) and until > now:
                broken[key.strip()] = {"until": until, "reason": str(entry.get("reason") or "auth failed")[:120]}
    out = {"auth_broken": broken}
    last_at = epoch(data.get("last_switch_at"))
    if last_at is not None and math.isfinite(last_at):
        out["last_switch_at"] = last_at
    for field in ("last_from", "last_to"):
        val = data.get(field)
        if isinstance(val, str) and val.strip():
            out[field] = val.strip()
    rb = data.get("rollback_failed")
    if isinstance(rb, dict):
        rb_until = epoch(rb.get("until"))
        rb_rec = epoch(rb.get("recorded_at"))
        if rb_until is not None and math.isfinite(rb_until) and rb_until > now:
            out["rollback_failed"] = {
                "recorded_at": rb_rec if (rb_rec is not None and math.isfinite(rb_rec)) else now,
                "until": rb_until,
                "from": str(rb.get("from") or "")[:64],
                "failed_target": str(rb.get("failed_target") or "")[:64],
                "reason": str(rb.get("reason") or "rollback select failed")[:120],
            }
    return out


def _save_agy_switch_state(state):
    try:
        _write_json_atomic(_agy_switch_state_path(), state)
    except OSError:
        pass


class _AgySwitchLock:
    """Non-blocking file lock preventing two concurrent usage-gate processes from racing account switches."""
    def __init__(self, path):
        self.path = path
        self.fh = None
        self.acquired = False

    def __enter__(self):
        try:
            import fcntl
            os.makedirs(os.path.dirname(os.path.abspath(self.path)) or ".", exist_ok=True)
            self.fh = open(self.path, "a", encoding="utf-8")
            fcntl.flock(self.fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.acquired = True
        except BlockingIOError:
            self.acquired = False
            if self.fh:
                self.fh.close()
                self.fh = None
        except (ImportError, OSError):
            self.acquired = True
        return self.acquired

    def __exit__(self, *_exc):
        if self.fh:
            try:
                import fcntl
                fcntl.flock(self.fh.fileno(), fcntl.LOCK_UN)
            except Exception:
                pass
            try:
                self.fh.close()
            except OSError:
                pass
            self.fh = None


def _agy_rollback_failed_check(now):
    """Return active rollback_failed dict when host may be stranded after a failed rollback, else None.
    Automatically clears once fresh local host-telemetry.json generated after recorded_at proves signed_in=True."""
    sw_state = _load_agy_switch_state(now=now)
    rb = sw_state.get("rollback_failed")
    if not rb:
        return None
    tele_path = os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
    doc = _read_agy_quota_doc(tele_path, now, source_label="host-telemetry")
    broken_keys = set((sw_state.get("auth_broken") or {}).keys())
    if (doc and doc.get("signed_in") is True and doc.get("pools")
            and doc["observed_at"] > rb["recorded_at"]):
        doc_aliases = _agy_account_aliases(doc)
        if not any(_agy_key_matches(bk, doc_aliases) for bk in broken_keys):
            sw_state.pop("rollback_failed", None)
            _save_agy_switch_state(sw_state)
            return None
    return rb


def _read_peer_agy_stdin(now):
    """Read optional coordinator-supplied peer Antigravity quota JSON from stdin (USAGE_GATE_AGY_PEER_STDIN=1)."""
    global _AGY_PEER_STDIN_CACHE
    if os.environ.get("USAGE_GATE_AGY_PEER_STDIN") != "1":
        return []
    if _AGY_PEER_STDIN_CACHE is _UNSET:
        try:
            raw = sys.stdin.read()
            _AGY_PEER_STDIN_CACHE = json.loads(raw) if raw.strip() else {}
        except (OSError, ValueError):
            _AGY_PEER_STDIN_CACHE = {}
    data = _AGY_PEER_STDIN_CACHE
    if not isinstance(data, dict) or not isinstance(data.get("peers"), list):
        return []
    docs = []
    for item in data["peers"]:
        if not isinstance(item, dict):
            continue
        obs = epoch(item.get("observed_at"))
        if obs is None or not math.isfinite(obs) or not (-5 <= now - obs <= MAX_AGE):
            continue
        raw_pools = item.get("pools")
        if not isinstance(raw_pools, dict) or not raw_pools:
            continue
        pools = {}
        for pname, r in raw_pools.items():
            if not isinstance(r, dict):
                continue
            cleaned = fresh(r, now)
            if cleaned:
                cleaned["source"] = str(r.get("source") or "coordinator-peer")
                pools[pname] = cleaned
        if not pools:
            continue
        sub = item.get("account_subject")
        sub = sub.strip() if isinstance(sub, str) and sub.strip() else None
        em = item.get("account_email")
        em = em.strip().lower() if isinstance(em, str) and em.strip() else None
        akey = item.get("account_key")
        akey = akey.strip() if isinstance(akey, str) and akey.strip() else _agy_account_key(sub, em)
        if not (sub or em or akey):
            continue
        docs.append({
            "signed_in": True,
            "account_subject": sub,
            "account_email": em,
            "account_key": akey,
            "observed_at": obs,
            "pools": pools,
            "source": "coordinator-peer",
            "host": item.get("host"),
        })
    return docs


def _collect_coordinator_agy_peers(now, exclude_host=None):
    """Collect sanitized fresh peer Antigravity pool readings from coordinator state for remote switch handoff."""
    peers = []
    hosts_dir = os.path.join(STATE, "hosts")
    try:
        host_names = sorted(os.listdir(hosts_dir))
    except OSError:
        host_names = []
    excl = exclude_host.lower() if isinstance(exclude_host, str) else None
    for hname in host_names:
        if excl and hname.lower() == excl:
            continue
        qpath = os.path.join(hosts_dir, hname, "antigravity-quota.json")
        if not os.path.isfile(qpath):
            continue
        doc = _read_agy_quota_doc(qpath, now, source_label=f"peer:{hname}", host=hname)
        if doc and doc["signed_in"] is not False and doc["pools"] and (doc["account_subject"] or doc["account_email"] or doc["account_key"]):
            peers.append({
                "host": hname,
                "account_email": doc["account_email"],
                "account_subject": doc["account_subject"],
                "account_key": doc["account_key"],
                "observed_at": doc["observed_at"],
                "pools": doc["pools"],
            })
    tele_path = os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
    local_doc = _read_agy_quota_doc(tele_path, now, source_label=f"peer:{this_host()}", host=this_host())
    if local_doc and local_doc["signed_in"] is not False and local_doc["pools"] and (local_doc["account_subject"] or local_doc["account_email"] or local_doc["account_key"]):
        peers.append({
            "host": this_host(),
            "account_email": local_doc["account_email"],
            "account_subject": local_doc["account_subject"],
            "account_key": local_doc["account_key"],
            "observed_at": local_doc["observed_at"],
            "pools": local_doc["pools"],
        })
    return peers


def _save_remote_agy_quota_from_result(host, payload, target_pool, now):
    """Best-effort update of STATE/hosts/<host>/antigravity-quota.json after a verified remote switch."""
    path = remote_agy_path(host)
    if not path or not isinstance(payload, dict) or not target_pool:
        return
    pct = _percent_used(payload.get("weekly_used"))
    resets = epoch(payload.get("resets_at"))
    if pct is None or resets is None or resets <= now:
        return
    rem = round(max(100.0 - pct, 0.0), 2)
    iso_now = datetime.fromtimestamp(now).astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")
    if len(iso_now) >= 5 and iso_now[-5] in ("+", "-") and ":" not in iso_now[-5:]:
        iso_now = f"{iso_now[:-2]}:{iso_now[-2:]}"
    resets_iso = payload.get("resets_at_iso") or datetime.fromtimestamp(resets).astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")
    if len(resets_iso) >= 5 and resets_iso[-5] in ("+", "-") and ":" not in resets_iso[-5:]:
        resets_iso = f"{resets_iso[:-2]}:{resets_iso[-2:]}"
    pool_entry = {"weekly_remaining_pct": rem, "weekly_resets_at": resets_iso}
    if payload.get("window") == "five_hour":
        pool_entry = {"five_hour_remaining_pct": rem, "five_hour_resets_at": resets_iso}
    agy_block = {"signed_in": True, "pools": {target_pool: pool_entry}}
    acct_key = payload.get("account_key")
    if isinstance(acct_key, str) and acct_key.strip():
        agy_block["account_key"] = acct_key.strip()
        if "@" in acct_key:
            agy_block["account_email"] = acct_key.strip().lower()
            agy_block["account_subject"] = None
        else:
            agy_block["account_subject"] = acct_key.strip()
    doc = {
        "schema": 1,
        "host": host,
        "generated_at": iso_now,
        "generated_at_epoch": int(now),
        "agy": agy_block,
    }
    try:
        _write_json_atomic(path, doc)
    except OSError:
        pass


def fetch_remote_antigravity_switch(host, model=None, ceiling=None, role=None, now=None, peer_docs=None):
    """Ask an idle remote host over SSH to run its local Antigravity usage-gate (which safely switches
    to a healthier saved account with post-switch verification and rollback), supplying fresh peer quota."""
    now = time.time() if now is None else now
    ssh_bin = os.environ.get("USAGE_GATE_SSH", SSH)
    if not ssh_bin:
        return None
    remote_args = ["check", "--provider", "antigravity"]
    if model:
        remote_args += ["--model", model]
    if ceiling is not None:
        remote_args += ["--ceiling", str(ceiling)]
    if role:
        remote_args += ["--role", role]
    remote_cmd = (
        'PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH" '
        'USAGE_GATE_AGY_PEER_STDIN=1 python3 "$HOME/dotfiles/script/usage-gate.py" '
        + " ".join(shlex.quote(arg) for arg in remote_args)
    )
    payload_in = json.dumps({"peers": list(peer_docs or [])})
    try:
        response = subprocess.run(
            [ssh_bin, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", host, remote_cmd],
            input=payload_in, capture_output=True, text=True, timeout=60,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if response.returncode not in (0, 3, 4):
        return None
    try:
        result = json.loads(response.stdout)
    except ValueError:
        return None
    if not isinstance(result, dict) or result.get("verdict") not in ("allowed", "blocked", "unknown"):
        return None
    return result


def _read_agy_quota_doc(path, now, source_label=None, host=None):
    """Read a fresh host-telemetry.json or hosts/<host>/antigravity-quota.json with account identity."""
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, TypeError):
        return None
    if not isinstance(data, dict) or data.get("schema") != 1:
        return None
    observed_at = epoch(data.get("generated_at_epoch"))
    if observed_at is None:
        observed_at = epoch(data.get("generated_at"))
    if observed_at is None or not math.isfinite(observed_at) or not (-5 <= now - observed_at <= MAX_AGE):
        return None
    agy = data.get("agy")
    if not isinstance(agy, dict):
        return None
    raw_email = agy.get("account_email")
    email = raw_email.strip().lower() if isinstance(raw_email, str) and raw_email.strip() else None
    raw_sub = agy.get("account_subject")
    subject = raw_sub.strip() if isinstance(raw_sub, str) and raw_sub.strip() else None
    raw_key = agy.get("account_key")
    account_key = raw_key.strip() if isinstance(raw_key, str) and raw_key.strip() else _agy_account_key(subject, email)
    signed_in = agy.get("signed_in")
    raw_pools = agy.get("pools")
    pools = {}
    if signed_in is not False and isinstance(raw_pools, dict):
        for raw_pool_key, entry in raw_pools.items():
            mapped = _agy_pool_key(raw_pool_key)
            if mapped is None:
                continue
            reading = _agy_window_reading(entry, observed_at, now)
            if reading is None:
                continue
            if source_label:
                reading["source"] = source_label
            if mapped == "gemini":
                pools.setdefault("gemini-flash", dict(reading))
                pools.setdefault("gemini-pro", dict(reading))
            else:
                pools[mapped] = reading
    return {
        "signed_in": signed_in,
        "account_email": email,
        "account_subject": subject,
        "account_key": account_key,
        "observed_at": observed_at,
        "pools": pools,
        "source": source_label or path,
        "host": host,
    }


def _orca_agy_buckets(rate_limits, now):
    """Parse Orca rateLimits.antigravity buckets into per-pool readings when fresh and status=='ok'."""
    if not isinstance(rate_limits, dict):
        return {}
    if str(rate_limits.get("status") or "").lower() != "ok":
        return {}
    raw_obs = rate_limits.get("updatedAt")
    observed = raw_obs / 1000.0 if isinstance(raw_obs, (int, float)) else None
    if observed is None or not math.isfinite(observed) or not (-5 <= now - observed <= MAX_AGE):
        return {}
    buckets = rate_limits.get("buckets")
    if not isinstance(buckets, list) or not buckets:
        return {}
    raw_pools = {}
    for b in buckets:
        if not isinstance(b, dict):
            continue
        label = b.get("group") or b.get("name") or b.get("id") or ""
        mapped = _agy_pool_key(label)
        if mapped is None:
            bid = str(b.get("id") or "").lower()
            if bid.startswith("3p"):
                mapped = "claude"
            elif bid.startswith("gemini"):
                mapped = "gemini"
        if mapped is None:
            continue
        used = _percent_used(b.get("usedPercent"))
        raw_reset = b.get("resetsAt")
        resets = raw_reset / 1000.0 if isinstance(raw_reset, (int, float)) else epoch(raw_reset)
        if used is None or resets is None or not math.isfinite(resets) or resets <= now:
            continue
        rem = round(100.0 - used, 10)
        win_min = b.get("windowMinutes")
        win_name = str(b.get("windowName") or b.get("id") or "").lower()
        entry = raw_pools.setdefault(mapped, {})
        if (isinstance(win_min, (int, float)) and win_min <= 600) or "5h" in win_name or "five hour" in win_name:
            entry["five_hour_remaining_pct"] = rem
            entry["five_hour_resets_at"] = resets
        else:
            entry["weekly_remaining_pct"] = rem
            entry["weekly_resets_at"] = resets
    pools = {}
    for mapped, entry in raw_pools.items():
        reading = _agy_window_reading(entry, observed, now)
        if reading is None:
            continue
        reading["source"] = "orca-account-list"
        if mapped == "gemini":
            pools.setdefault("gemini-flash", dict(reading))
            pools.setdefault("gemini-pro", dict(reading))
        else:
            pools[mapped] = reading
    return pools


def _merge_agy_pools(dest, src):
    """Merge pool readings keeping the freshest valid reading per pool (tie-break: highest used %)."""
    for pool_name, reading in (src or {}).items():
        cur = dest.get(pool_name)
        if cur is None:
            dest[pool_name] = dict(reading)
            continue
        cur_obs = epoch(cur.get("observed_at")) or -1.0
        new_obs = epoch(reading.get("observed_at")) or -1.0
        if (new_obs, float(reading.get("pct", 0.0))) > (cur_obs, float(cur.get("pct", 0.0))):
            dest[pool_name] = dict(reading)


def carry_agy_account_readings(account_pools, now=None, drop_keys=()):
    """Persist and carry forward per-account Antigravity pool readings under antigravity-accounts.last-good.json.

    Missing or not-read accounts are NEVER inferred as 0% used. Expired reset timestamps are kept as
    reset-schedule markers without pct/observed_at so reset_eligible probing mirrors Claude.
    """
    now = time.time() if now is None else now
    path = _agy_last_good_path()
    try:
        with open(path, encoding="utf-8") as handle:
            saved = json.load(handle)
    except (OSError, ValueError):
        saved = {}
    if not isinstance(saved, dict):
        saved = {}
    limit = load_config()["last_good_max_age_min"] * 60
    dropped = {k for k in drop_keys if isinstance(k, str) and k}
    kept = {}
    out = {}
    reset_markers = {}
    for acct_key, pools in (account_pools or {}).items():
        if not acct_key or acct_key in dropped:
            continue
        old_pools = saved.get(acct_key) if isinstance(saved.get(acct_key), dict) else {}
        acct_out = {}
        acct_kept = {}
        for pool_name in sorted(set(pools or {}) | set(old_pools)):
            fresh_r = (pools or {}).get(pool_name)
            if fresh_r and fresh(fresh_r, now):
                acct_out[pool_name] = dict(fresh_r)
                acct_kept[pool_name] = dict(fresh_r)
                continue
            old_r = old_pools.get(pool_name)
            if not isinstance(old_r, dict):
                continue
            raw_resets = old_r.get("resets_at")
            resets = epoch(raw_resets) if raw_resets is not None else None
            resets_valid = resets is not None and math.isfinite(resets)
            obs = epoch(old_r.get("observed_at"))
            if (obs is not None and math.isfinite(obs) and 0 <= now - obs < limit
                    and (raw_resets is None or (resets_valid and resets > now))
                    and _percent_used(old_r.get("pct")) is not None):
                carried = {**old_r, "pct": float(old_r["pct"]), "resets_at": resets, "observed_at": obs}
                acct_out[pool_name] = carried
                acct_kept[pool_name] = carried
                continue
            if resets_valid:
                acct_kept[pool_name] = {"resets_at": resets}
                if resets <= now:
                    reset_markers.setdefault(acct_key, {})[pool_name] = resets
        if acct_out:
            out[acct_key] = acct_out
        if acct_kept:
            kept[acct_key] = acct_kept
    for acct_key, old_pools in saved.items():
        if acct_key not in kept and acct_key not in (account_pools or {}) and acct_key not in dropped and isinstance(old_pools, dict):
            kept[acct_key] = old_pools
    if kept != saved:
        try:
            _write_json_atomic(path, kept)
        except OSError:
            pass
    return out, reset_markers


def _active_agy_account_key(result=None):
    """Best-effort canonical account_key for the active Antigravity account on this host, else None."""
    try:
        data = _orca_list() if result is None else result
        agy = (data or {}).get("antigravity") or {}
        accounts = agy.get("accounts") or []
        active_id = agy.get("activeAccountId") or agy.get("selectedAccountId")
        current = agy.get("currentAccount") if isinstance(agy.get("currentAccount"), dict) else {}
        if isinstance(accounts, list) and active_id:
            for acct in accounts:
                if isinstance(acct, dict) and acct.get("id") == active_id:
                    return _agy_account_key(acct.get("subject") or current.get("subject"),
                                            acct.get("email") or current.get("email"))
        if current:
            return _agy_account_key(current.get("subject"), current.get("email"))
    except Exception:
        pass
    doc = _read_agy_quota_doc(os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE, time.time())
    return (doc or {}).get("account_key")


def _agy_pool_exhausted(reading, ceiling, reserve=0.0):
    if not isinstance(reading, dict):
        return False
    windows = reading.get("windows")
    if isinstance(windows, dict) and windows:
        return any(win["used_pct"] + reserve >= ceiling for win in windows.values())
    return float(reading.get("pct", 0.0)) + reserve >= ceiling


def _active_agy_pause(provider, model, now, pool=None, include_runtime=True, account_key=None):
    """Query active_pause for Antigravity with optional pool/account_key; tolerates 3-arg test stubs."""
    try:
        return active_pause(
            provider, model, now,
            pool=pool,
            include_runtime=include_runtime,
            account_key=account_key,
        )
    except TypeError:
        return active_pause(provider, model, now)


def _agy_account_paused(account_key, pool, now):
    pause = _active_agy_pause("antigravity", None, now, pool=pool, account_key=account_key)
    return bool(pause)


def orca_antigravity_accounts(now=None, result=None):
    """Managed Antigravity accounts from Orca aggregated with local telemetry, fresh peer
    hosts/*/antigravity-quota.json readings, and antigravity-accounts.last-good.json.

    Never infers 0% used for `not-read` inactive accounts. Returns None when Orca lists no
    managed Antigravity accounts or the call fails.
    """
    try:
        now = time.time() if now is None else now
        data = _orca_list() if result is None else result
        agy_block = (data or {}).get("antigravity")
        if not isinstance(agy_block, dict):
            return None
        raw_accounts = agy_block.get("accounts")
        if not isinstance(raw_accounts, list) or not raw_accounts:
            return None
        active_id = agy_block.get("activeAccountId") or agy_block.get("selectedAccountId")
        current = agy_block.get("currentAccount") if isinstance(agy_block.get("currentAccount"), dict) else {}
        rate_limits = (data or {}).get("rateLimits") or {}

        not_read_ids = set()
        for item in rate_limits.get("inactiveAntigravityReads") or []:
            if isinstance(item, dict) and item.get("accountId"):
                status = str(item.get("status") or "").strip().lower()
                if status != "ok":
                    not_read_ids.add(item["accountId"])

        parsed_accounts = []
        for acct in raw_accounts:
            if not isinstance(acct, dict) or not acct.get("id"):
                continue
            aid = str(acct["id"]).strip()
            raw_sub = acct.get("subject")
            raw_email = acct.get("email")
            if aid == active_id:
                raw_sub = raw_sub or current.get("subject")
                raw_email = raw_email or current.get("email")
            sub = raw_sub.strip() if isinstance(raw_sub, str) and raw_sub.strip() else None
            em = raw_email.strip().lower() if isinstance(raw_email, str) and raw_email.strip() else None
            akey = _agy_account_key(sub, em) or aid
            parsed_accounts.append({
                "id": aid,
                "email": em,
                "subject": sub,
                "account_key": akey,
                "active": aid == active_id,
                "not_read": aid in not_read_ids and aid != active_id,
            })
        if not parsed_accounts:
            return None

        sw_state = _load_agy_switch_state(now=now)
        broken_keys = set((sw_state.get("auth_broken") or {}).keys())

        raw_pools_by_key = {a["account_key"]: {} for a in parsed_accounts}

        # 1. Cross-host peer quota aggregation from fresh hosts/*/antigravity-quota.json and optional coordinator stdin handoff.
        peer_docs = list(_read_peer_agy_stdin(now))
        hosts_dir = os.path.join(STATE, "hosts")
        try:
            host_names = sorted(os.listdir(hosts_dir))
        except OSError:
            host_names = []
        for hname in host_names:
            qpath = os.path.join(hosts_dir, hname, "antigravity-quota.json")
            if not os.path.isfile(qpath):
                continue
            doc = _read_agy_quota_doc(qpath, now, source_label=qpath, host=hname)
            if doc:
                peer_docs.append(doc)
        for doc in peer_docs:
            if doc["signed_in"] is False or not doc["pools"]:
                continue
            if not (doc["account_subject"] or doc["account_email"] or doc["account_key"]):
                continue
            for acct in parsed_accounts:
                if _agy_identity_matches(
                    doc["account_subject"], doc["account_email"], doc["account_key"],
                    acct["subject"], acct["email"], acct["account_key"],
                ):
                    _merge_agy_pools(raw_pools_by_key[acct["account_key"]], doc["pools"])

        # 2. Local host-telemetry.json (matched by identity when present, else active account only).
        tele_path = os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
        local_doc = _read_agy_quota_doc(tele_path, now, source_label="host-telemetry")
        if local_doc and local_doc["signed_in"] is not False and local_doc["pools"]:
            has_id = bool(local_doc["account_subject"] or local_doc["account_email"] or local_doc["account_key"])
            for acct in parsed_accounts:
                if has_id:
                    if _agy_identity_matches(
                        local_doc["account_subject"], local_doc["account_email"], local_doc["account_key"],
                        acct["subject"], acct["email"], acct["account_key"],
                    ):
                        _merge_agy_pools(raw_pools_by_key[acct["account_key"]], local_doc["pools"])
                elif acct["active"]:
                    _merge_agy_pools(raw_pools_by_key[acct["account_key"]], local_doc["pools"])

        # 3. Orca rateLimits.antigravityAccounts ONLY for accounts not flagged not-read (and active fallback).
        for row in rate_limits.get("antigravityAccounts") or []:
            if not isinstance(row, dict) or not row.get("accountId"):
                continue
            aid = str(row["accountId"]).strip()
            if aid in not_read_ids and aid != active_id:
                continue
            acct = next((a for a in parsed_accounts if a["id"] == aid), None)
            if not acct:
                continue
            # Local telemetry takes precedence for the active account so synthetic test telemetry is preserved.
            if acct["active"] and raw_pools_by_key[acct["account_key"]]:
                continue
            buckets = _orca_agy_buckets(row.get("rateLimits"), now)
            if buckets:
                _merge_agy_pools(raw_pools_by_key[acct["account_key"]], buckets)

        active_acct = next((a for a in parsed_accounts if a["active"]), parsed_accounts[0])
        if not raw_pools_by_key[active_acct["account_key"]]:
            legacy_pools = antigravity_pools()
            if legacy_pools:
                _merge_agy_pools(raw_pools_by_key[active_acct["account_key"]], legacy_pools)

        # 4. Carry forward per-account last-good cache (never inferring 0% used for not-read accounts).
        good_by_key, reset_markers = carry_agy_account_readings(
            raw_pools_by_key, now=now, drop_keys=broken_keys,
        )

        # 5. Apply account-scoped banners only to their owning account.
        entries = []
        unread = []
        for acct in parsed_accounts:
            akey = acct["account_key"]
            aliases = _agy_account_aliases(acct)
            pools = dict(good_by_key.get(akey) or {})
            is_broken = any(_agy_key_matches(bk, aliases) for bk in broken_keys)
            if is_broken:
                pools = {}
            banners = read_banners(now, account_key=aliases)
            for bpool, bresets in banners.items():
                pools[bpool] = {"pct": 100.0, "resets_at": bresets, "observed_at": now, "source": "banner"}
            entry = {
                **acct,
                "pools": pools,
                "auth_broken": is_broken,
                "reset_eligible_pools": dict(reset_markers.get(akey) or {}),
            }
            entries.append(entry)
            if not pools:
                unread.append(acct["id"])

        active_entry = next((e for e in entries if e["active"]), entries[0])
        others = [e for e in entries if e["id"] != active_entry["id"]]
        return {
            "active": active_entry,
            "active_id": active_entry["id"],
            "active_key": active_entry["account_key"],
            "active_pools": active_entry["pools"],
            "others": others,
            "accounts": entries,
            "unread": unread,
            "auth_broken": sorted(broken_keys),
        }
    except Exception:
        return None


def _refresh_antigravity_after_switch(expected_acct, now=None, target_pool=None):
    """Refresh host-telemetry.json via a temp file after an Orca Antigravity account switch and verify
    sign-in + matching identity + non-empty target pool. Atomically replaces HOST_TELEMETRY_FILE only
    on full verification success so a failed switch never poisons local telemetry before rollback."""
    tele_script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "host-telemetry.sh")
    tele_path = os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
    if not os.path.isfile(tele_script):
        return None
    parent = os.path.dirname(os.path.abspath(tele_path)) or "."
    try:
        os.makedirs(parent, exist_ok=True)
        fd, tmp_path = tempfile.mkstemp(prefix=".host-telemetry-verify-", suffix=".json", dir=parent)
        os.close(fd)
    except OSError:
        return None
    try:
        sub_env = {**os.environ, "HOST_TELEMETRY_TIMEOUT": os.environ.get("HOST_TELEMETRY_TIMEOUT", "15")}
        try:
            proc = subprocess.run(
                ["bash", tele_script, "--out", tmp_path],
                capture_output=True, text=True, timeout=45, env=sub_env,
            )
        except (OSError, subprocess.SubprocessError):
            return None
        if proc.returncode != 0:
            return None
        doc = _read_agy_quota_doc(tmp_path, time.time(), source_label="host-telemetry")
        if not doc or doc["signed_in"] is not True or not doc["pools"]:
            return None
        if target_pool and target_pool not in doc["pools"]:
            return None
        if isinstance(expected_acct, dict):
            expect_has_id = bool(expected_acct.get("subject") or expected_acct.get("email") or expected_acct.get("account_key"))
            doc_has_id = bool(doc["account_subject"] or doc["account_email"] or doc["account_key"])
            if expect_has_id and not doc_has_id:
                return None
            if expect_has_id and not _agy_identity_matches(
                doc["account_subject"], doc["account_email"], doc["account_key"],
                expected_acct.get("subject"), expected_acct.get("email"), expected_acct.get("account_key"),
            ):
                return None
        try:
            os.chmod(tmp_path, 0o600)
            os.replace(tmp_path, tele_path)
            tmp_path = None
        except OSError:
            return None
        return doc["pools"]
    finally:
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def _rollback_agy_account(active_id):
    """Restore previous Orca Antigravity account. Returns True only when select exits 0."""
    try:
        res = subprocess.run(
            [ORCA, "account", "select", "--agent", "antigravity", "--account", active_id],
            capture_output=True, text=True, timeout=10,
        )
        return res.returncode == 0
    except Exception:
        return False


def maybe_switch_antigravity_account(pool, ceiling=None, reserve=0.0, now=None, accounts=None, host=None):
    """Safely switch the local Orca Antigravity account when the active account is exhausted, paused,
    banner-blocked, or below low_headroom_pct while another saved account has >=10pp more headroom.

    Guardrails:
    - Never switches for a remote host query or when USAGE_GATE_NO_SWITCH=1.
    - Never switches while a live Antigravity worker runs on this host (no mid-turn clobber).
    - Serialized with a non-blocking flock so concurrent checks never race switches.
    - Requires >=10pp headroom advantage and respects switch cooldown when active is merely low-headroom.
    - Verifies post-switch sign-in, identity, and target pool; rolls back to the previous account on
      failure or select timeout, and fails closed (`rollback_failed`) if rollback itself fails.
    """
    if os.environ.get("USAGE_GATE_NO_SWITCH") == "1" or remote_host(host):
        return None
    now = time.time() if now is None else now
    if ceiling is None:
        ceiling = ceiling_for("antigravity")
    accounts = accounts if accounts is not None else orca_antigravity_accounts(now=now)
    if not accounts or not accounts.get("others"):
        return None
    active = accounts["active"]
    active_id = accounts.get("active_id")
    active_key = accounts.get("active_key")
    active_aliases = _agy_account_aliases(active)
    target_pool = pool or "gemini-pro"
    if not active_id:
        return None

    active_paused = _agy_account_paused(active_aliases, target_pool, now)
    active_banner = target_pool in read_banners(now, account_key=active_aliases)
    active_reading = (accounts.get("active_pools") or {}).get(target_pool)
    active_fresh = fresh(active_reading, now)
    active_exhausted = bool(active_fresh and _agy_pool_exhausted(active_fresh, ceiling, 0.0))
    active_blocked = active_paused or active_banner or active_exhausted
    active_headroom = max(ceiling - active_fresh["pct"], 0.0) if active_fresh else None
    active_low = (not active_blocked) and (active_headroom is not None) and (active_headroom < low_headroom_floor())
    if not active_blocked and not active_low:
        return None

    live = live_workers("antigravity")
    if live is None or len(live) > 0:
        if live:
            print(
                f"usage-gate: skipping antigravity account switch while {len(live)} live antigravity worker(s) run on this host",
                file=sys.stderr,
            )
        return None

    with _AgySwitchLock(os.path.join(STATE, "antigravity-switch.lock")) as locked:
        if not locked:
            return None
        sw_state = _load_agy_switch_state(now=now)
        if sw_state.get("rollback_failed"):
            return {"rollback_failed": True, "reason": sw_state["rollback_failed"].get("reason") or "rollback select failed"}
        cooldown = _agy_switch_cooldown_sec()
        last_at = epoch(sw_state.get("last_switch_at"))
        if not active_blocked and last_at is not None and 0 <= now - last_at < cooldown:
            return None

        broken_map = sw_state.get("auth_broken") or {}
        measured_candidates = []
        reset_candidates = []
        for other in accounts["others"]:
            oid = other.get("id")
            if not oid or oid == active_id:
                continue
            o_aliases = _agy_account_aliases(other)
            if other.get("auth_broken") or any(_agy_key_matches(bk, o_aliases) for bk in broken_map):
                continue
            if _agy_account_paused(o_aliases, target_pool, now):
                continue
            if target_pool in read_banners(now, account_key=o_aliases):
                continue
            other_r = fresh((other.get("pools") or {}).get(target_pool), now)
            if other_r is not None:
                if _agy_pool_exhausted(other_r, ceiling, 0.0):
                    continue
                other_hr = max(ceiling - other_r["pct"], 0.0)
                if not active_blocked:
                    if active_headroom is None or (other_hr - active_headroom) < AGY_SWITCH_HYSTERESIS_PCT:
                        continue
                measured_candidates.append((other_hr, other))
            elif active_blocked and target_pool in (other.get("reset_eligible_pools") or {}):
                reset_candidates.append((other["reset_eligible_pools"][target_pool], other))

        measured_candidates.sort(key=lambda item: (-item[0], item[1]["id"]))
        reset_candidates.sort(key=lambda item: (item[0], item[1]["id"]))
        ordered = [cand for _, cand in measured_candidates] + [cand for _, cand in reset_candidates]
        if not ordered:
            return None

        if active_paused:
            reason = "account-scoped pause active"
        elif active_banner:
            reason = f"{target_pool} banner active"
        elif active_exhausted:
            reason = f"{target_pool} exhausted ({active_fresh['pct']:g}%)"
        else:
            reason = f"{target_pool} low headroom ({active_headroom:g}%)"

        for cand in ordered:
            select_timed_out = False
            try:
                done = subprocess.run(
                    [ORCA, "account", "select", "--agent", "antigravity", "--account", cand["id"]],
                    capture_output=True, text=True, timeout=10,
                )
            except subprocess.TimeoutExpired:
                select_timed_out = True
                done = None
            except Exception:
                continue
            if not select_timed_out and done.returncode != 0:
                continue

            verified = None if select_timed_out else _refresh_antigravity_after_switch(
                cand, now=now, target_pool=target_pool,
            )
            verified_target = verified.get(target_pool) if isinstance(verified, dict) else None
            if select_timed_out or not verified or (verified_target is not None and _agy_pool_exhausted(verified_target, ceiling, 0.0)):
                rolled_back = _rollback_agy_account(active_id)
                fail_kind = ("select timed out" if select_timed_out
                             else "failed post-switch auth/refresh" if not verified
                             else f"{target_pool} exhausted after refresh")
                if select_timed_out or not verified:
                    broken_map[cand["account_key"]] = {
                        "until": now + AGY_AUTH_BROKEN_COOLDOWN_SEC,
                        "reason": fail_kind,
                    }
                    sw_state["auth_broken"] = broken_map
                    carry_agy_account_readings({}, now=now, drop_keys=_agy_account_aliases(cand))
                else:
                    carry_agy_account_readings({cand["account_key"]: verified}, now=now)
                if not rolled_back:
                    rb_reason = f"antigravity account {cand['id'][:8]} {fail_kind} and rollback to {active_id[:8]} failed"
                    sw_state["rollback_failed"] = {
                        "recorded_at": now,
                        "until": now + AGY_AUTH_BROKEN_COOLDOWN_SEC,
                        "from": active_id,
                        "failed_target": cand["id"],
                        "reason": rb_reason,
                    }
                    _save_agy_switch_state(sw_state)
                    print(f"usage-gate: {rb_reason}; failing closed until verified", file=sys.stderr)
                    return {"rollback_failed": True, "reason": rb_reason}
                _save_agy_switch_state(sw_state)
                print(
                    f"usage-gate: antigravity account {cand['id'][:8]} {fail_kind}, "
                    f"rolled back to {active_id[:8]}",
                    file=sys.stderr,
                )
                continue

            carry_agy_account_readings({cand["account_key"]: verified}, now=now)
            broken_map.pop(cand["account_key"], None)
            sw_state.pop("rollback_failed", None)
            sw_state["auth_broken"] = broken_map
            sw_state["last_switch_at"] = now
            sw_state["last_from"] = active_key
            sw_state["last_to"] = cand["account_key"]
            _save_agy_switch_state(sw_state)
            new_pct = (verified.get(target_pool) or {}).get("pct")
            pct_note = f" at {new_pct:g}%" if isinstance(new_pct, (int, float)) else ""
            print(
                f"usage-gate: antigravity account {active_id[:8]} ({reason}), "
                f"switched to {cand['id'][:8]}{pct_note}",
                file=sys.stderr,
            )
            return {
                "account_id": cand["id"],
                "account_key": cand["account_key"],
                "email": cand.get("email"),
                "subject": cand.get("subject"),
                "pools": verified,
            }
    return None


def antigravity_combined(pool, ceiling, reserve, now, accounts=None, switched=None):
    """Combined multi-account headroom for one Antigravity pool across all measured managed Orca accounts.

    Never counts `not-read` / unread or auth_broken accounts as 0% used. Returns None without Orca accounts.
    """
    accounts = accounts if accounts is not None else orca_antigravity_accounts(now=now)
    if not accounts:
        return None
    target_pool = pool or "gemini-pro"
    entries = list(accounts.get("accounts") or [])
    if not entries:
        return None
    all_entries = []
    unread = []
    blocked_keys = set()
    for acct in entries:
        akey = acct["account_key"]
        aliases = _agy_account_aliases(acct)
        pools = switched["pools"] if (switched and acct["id"] == switched["account_id"]) else (acct.get("pools") or {})
        if acct.get("auth_broken") and not (switched and acct["id"] == switched["account_id"]):
            unread.append(acct["id"])
            continue
        reading = fresh(pools.get(target_pool), now)
        if reading is None:
            unread.append(acct["id"])
            continue
        is_paused = _agy_account_paused(aliases, target_pool, now)
        if is_paused or _agy_pool_exhausted(reading, ceiling, 0.0):
            blocked_keys.add(akey)
        all_entries.append((akey, reading))
    if not all_entries:
        return None
    healthy = [r for k, r in all_entries if k not in blocked_keys]
    rooms = [max(ceiling - r["pct"], 0.0) for r in healthy]
    per_day = sum(
        room / (max((float(r["resets_at"]) - now) / 86400, MIN_DAYS) if r.get("resets_at") else 7.0)
        for room, r in zip(rooms, healthy)
    )
    out = {
        "accounts": len(all_entries),
        "headroom": round(max(sum(rooms) - reserve, 0.0), 1),
        "pace": round(per_day, 1),
        "unread": unread,
    }
    if len(all_entries) > 1:
        out["all_accounts_exhausted"] = all(k in blocked_keys for k, _ in all_entries)
        future_resets = []
        for _k, r in all_entries:
            rt = epoch(r.get("resets_at"))
            if rt is not None and math.isfinite(rt) and rt > now:
                future_resets.append(rt)
        if future_resets:
            out["earliest_resets_at"] = min(future_resets)
    return out


def antigravity_reading(fetch=None, host=None, now=None, account_key=None):
    """One reading per model pool, preferring per-host quota JSON for remote hosts, then local
    host-telemetry.json ahead of GetUserStatus. Banner-blocked pools are forced to exhausted until reset."""
    now = time.time() if now is None else now
    remote = remote_host(host) if host else None
    if fetch is None and remote:
        status, _path, data = _per_host_agy_status(remote, now)
        if status == "ok":
            return data or None
        if status == "signed_out":
            return None
    pools = (antigravity_telemetry_pools(now=now) if fetch is None else None) or antigravity_pools(fetch) or {}
    if not remote:
        resolved_key = account_key
        if resolved_key is None:
            tele_path = os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
            local_doc = _read_agy_quota_doc(tele_path, now, source_label="host-telemetry")
            aliases = _agy_account_aliases(local_doc) if local_doc else ()
            resolved_key = aliases or None
        pools = dict(pools)
        for pool, resets in read_banners(now, account_key=resolved_key, fail_closed_unknown=(resolved_key is None)).items():
            pools[pool] = {"pct": 100.0, "resets_at": resets, "observed_at": now, "source": "banner"}
    return pools or None


def antigravity_pools(fetch=None):
    """One reading per model pool. Duplicate model labels share the same quota."""
    try:
        payload = (fetch or antigravity_fetch)()
        configs = payload["userStatus"]["cascadeModelConfigData"]["clientModelConfigs"]
        pools = {}
        for config in configs:
            label = config.get("label", "")
            pool = antigravity_pool(label)
            if pool is None:
                continue
            quota = config["quotaInfo"]
            # An exhausted pool omits remainingFraction (protobuf drops zero values).
            remaining = float(quota.get("remainingFraction", 0))
            resets = epoch(quota["resetTime"])
            if not 0 <= remaining <= 1 or resets is None:
                continue
            reading = {"pct": round(100 * (1 - remaining), 10), "resets_at": resets,
                       "observed_at": time.time()}
            if pool not in pools or reading["pct"] > pools[pool]["pct"]:
                pools[pool] = reading
        return pools or None
    except (KeyError, TypeError, ValueError, AttributeError, OSError):
        return None


BANNER_FILE = os.environ.get("USAGE_GATE_BANNER_FILE", HOME + "/.claude/state/antigravity-banner.json")
HOST_TELEMETRY_FILE = os.environ.get(
    "HOST_TELEMETRY_FILE",
    os.path.join(os.environ.get("XDG_STATE_HOME") or (HOME + "/.local/state"),
                 "agent-team", "host-telemetry.json"),
)
BANNER_RE = re.compile(r"quota reached.{0,200}?resets? in\s+(?:(\d+)d\s*)?(?:(\d+)h\s*)?(?:(\d+)m)?",
                       re.I | re.S)


def parse_quota_banner(text, now):
    """Pool and reset time from an Antigravity 'quota reached ... Resets in 94h29m' screen, else None."""
    match = BANNER_RE.search(text or "")
    if not match or not any(match.groups()):
        return None
    days, hours, minutes = (int(g or 0) for g in match.groups())
    window = text[max(0, match.start() - 300):match.end()].lower()
    named = re.search(r"\b(?:claude|gpt-oss|gemini)[\w.-]*(?:\s+(?:[\d.]+|flash|neon|helium|pro))*", window)
    pool = antigravity_pool(named.group()) if named else None
    if pool is None:
        return None
    return pool, now + days * 86400 + hours * 3600 + minutes * 60


def record_quota_banner(text, now=None, path=None, account_key=_UNSET):
    """Remember a banner so the pool stays blocked until its reset. Returns the pool or None."""
    now = time.time() if now is None else now
    parsed = parse_quota_banner(text, now)
    if not parsed:
        return None
    return _block_pool(parsed[0], parsed[1], now, path, account_key=account_key)


# agy output that means the pool is out of quota. A bare 429 is not one: any number in an error text matches it.
EXHAUSTED_RE = re.compile(r"credits balance is too low|\bRESOURCE_EXHAUSTED\b", re.I)
# That output names no reset time, so the pool is blocked for one cooldown.
EXHAUSTED_COOLDOWN = 3600


def record_quota_exhausted(model, text, now=None, path=None, account_key=_UNSET):
    """Block each pool the text exhausts. Returns the model's pool when that pool was blocked, else None.

    A banner blocks the pool it names until the banner's reset. The exhaustion sentence blocks the
    model's pool for EXHAUSTED_COOLDOWN, unless a banner already set that same pool's reset. A banner
    for another pool, alone, does not block the model's pool and prints that pool on stderr.
    Raises ValueError when the model's pool must be blocked and the model has none, and OSError when
    a block cannot be written.
    """
    now = time.time() if now is None else now
    banner = parse_quota_banner(text, now)
    sentence = bool(EXHAUSTED_RE.search(text or ""))
    if not banner and not sentence:
        return None
    model_pool = antigravity_pool(model)
    banner_pool, until = banner if banner else (None, None)
    block_model = sentence or banner_pool == model_pool
    if block_model and model_pool is None:
        raise ValueError(f"no quota pool for model {model}")
    if banner:
        _block_pool(banner_pool, until, now, path, account_key=account_key)
    if sentence and banner_pool != model_pool:
        _block_pool(model_pool, now + EXHAUSTED_COOLDOWN, now, path, account_key=account_key)
    if not block_model:
        print(banner_pool, file=sys.stderr)
        return None
    return model_pool


def grok_weekly_limit(text):
    """True when a short line of the text opens with Grok's weekly limit words (#2262)."""
    # A box border and its padding must not count toward the length: a wide terminal pads the line (#2335).
    lines = ((line.strip().strip("\u2502\u2503|").strip()) for line in (text or "").splitlines())
    return any(len(line) <= GROK_WEEKLY_MAX_LINE and GROK_WEEKLY_RE.search(line) for line in lines)


def record_grok_exhausted(text, now=None, path=None, weekly_only=False):
    """Block Grok when the text is its weekly limit screen (a week, #2262) or its 402 balance reply (an hour).

    Returns the reset time or None. A block never shortens a later one already on file. weekly_only skips the
    402 match, for a worker screen that may quote it. Raises OSError when the block cannot be written."""
    now = time.time() if now is None else now
    if grok_weekly_limit(text):
        until, reason = now + GROK_WEEKLY_COOLDOWN, "weekly"
    elif not weekly_only and GROK_EXHAUSTED_RE.search(text or ""):
        until, reason = now + GROK_EXHAUSTED_COOLDOWN, "402"
    else:
        return None
    path = path or GROK_BLOCK_FILE
    kept = grok_blocked_until(now, path) or 0
    if kept > until:
        until, reason = kept, grok_block_reason(path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump({"until": until, "reason": reason}, f)
    return until


def grok_block_reason(path=None):
    """'weekly' or '402'. A block file written before #2335 has no reason and reads as the 402 block."""
    try:
        with open(path or GROK_BLOCK_FILE) as f:
            return "weekly" if json.load(f).get("reason") == "weekly" else "402"
    except (OSError, ValueError, TypeError, AttributeError):
        return "402"


def _grok_block_error(path=None):
    """Short status string when the Grok block file exists but is unreadable or malformed, else None."""
    target = path or GROK_BLOCK_FILE
    try:
        with open(target) as f:
            data = json.load(f)
        if not isinstance(data, dict) or isinstance(data.get("until"), bool):
            return "invalid grok-exhausted.json"
        until = float(data["until"])
        if not math.isfinite(until):
            return "invalid grok-exhausted.json"
    except FileNotFoundError:
        return None
    except (OSError, ValueError, TypeError, KeyError):
        return "unreadable or malformed grok-exhausted.json"
    return None


def grok_blocked_until(now, path=None):
    """The reset time of a live Grok exhaustion record, else None."""
    try:
        with open(path or GROK_BLOCK_FILE) as f:
            raw = json.load(f)["until"]
        if isinstance(raw, bool):
            return None
        until = float(raw)
    except (OSError, ValueError, TypeError, KeyError):
        return None
    return until if math.isfinite(until) and until > now else None


def _read_raw_banners(now, path=None):
    """Return (top_level_pools, by_account_pools) pruned to entries expiring after now."""
    valid_pools = ("claude", "gemini-flash", "gemini-pro")
    try:
        with open(path or BANNER_FILE, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError, TypeError, AttributeError):
        return {}, {}
    if not isinstance(data, dict):
        return {}, {}
    top = {}
    for pool, t in data.items():
        if pool in valid_pools and not isinstance(t, bool):
            try:
                ft = float(t)
                if math.isfinite(ft) and ft > now:
                    top[pool] = ft
            except (TypeError, ValueError):
                pass
    by_acct = {}
    raw_by_acct = data.get("by_account")
    if isinstance(raw_by_acct, dict):
        for acct_key, entries in raw_by_acct.items():
            if not isinstance(acct_key, str) or not acct_key.strip() or not isinstance(entries, dict):
                continue
            kept = {}
            for pool, t in entries.items():
                if pool in valid_pools and not isinstance(t, bool):
                    try:
                        ft = float(t)
                        if math.isfinite(ft) and ft > now:
                            kept[pool] = ft
                    except (TypeError, ValueError):
                        pass
            if kept:
                by_acct[acct_key.strip()] = kept
    return top, by_acct


def _block_pool(pool, until, now, path=None, account_key=_UNSET):
    path = path or BANNER_FILE
    if account_key is _UNSET:
        account_key = _active_agy_account_key()
    top, by_acct = _read_raw_banners(now, path)
    if isinstance(account_key, str) and account_key.strip():
        acct_norm = account_key.strip()
        by_acct.setdefault(acct_norm, {})[pool] = until
    else:
        top[pool] = until
    payload = dict(top)
    if by_acct:
        payload["by_account"] = by_acct
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(payload, f)
    return pool


def read_banners(now, path=None, account_key=None, fail_closed_unknown=False):
    top, by_acct = _read_raw_banners(now, path)
    out = dict(top)
    if account_key is not None:
        for stored_key, entries in by_acct.items():
            if _agy_key_matches(stored_key, account_key):
                for pool, until in entries.items():
                    if pool not in out or until > out[pool]:
                        out[pool] = until
    elif fail_closed_unknown:
        for entries in by_acct.values():
            for pool, until in entries.items():
                if pool not in out or until > out[pool]:
                    out[pool] = until
    return out


# Always the wrapper: it unsets the SSH variables so agy reads the keychain, not the empty file store.
AGY_WRAPPER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin", "agy")


def antigravity_models():
    """Model ids the Antigravity CLI lists, or None when it cannot say."""
    try:
        out = subprocess.run([AGY_WRAPPER, "models"], capture_output=True, text=True, timeout=20).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    ids = {line.split()[0] for line in out.splitlines() if line.strip() and not line.startswith("Fetching")}
    return ids or None


READERS = {"claude": claude_reading, "cursor": cursor_reading, "antigravity": antigravity_reading}
SHOW_PROVIDERS = ("claude", "grok", "antigravity")
DAY_START = {"claude": claude_day_start}


def fresh(reading, now):
    """Accept only fresh, finite real provider readings within the current cycle."""
    try:
        t = epoch((reading or {}).get("observed_at"))
        pct = float(reading["pct"])
        resets = epoch(reading.get("resets_at"))
        if (t is not None and math.isfinite(t) and -5 <= now - t <= MAX_AGE
                and math.isfinite(pct) and 0 <= pct <= 100
                and (resets is None or resets > now)):
            return {**reading, "pct": pct, "resets_at": resets}
    except (TypeError, KeyError, ValueError):
        pass
    return None


def reading_source(provider, refresh=False):
    return {
        "claude": "https://api.anthropic.com/api/oauth/usage seven_day" if refresh else STATE + "/claude-rate-limits.json seven_day",
        "cursor": CURSOR_SUMMARY or CURSOR_PERIOD_URL,
        "antigravity": "local Antigravity LanguageServerService/GetUserStatus quotaInfo",
    }.get(provider, "no reader for " + provider)


def _save_claude_rate_limits(reading, org_uuid=None):
    """Atomically write STATE/claude-rate-limits.json (numbers and org_uuid only, never tokens)."""
    path = os.path.join(STATE, "claude-rate-limits.json")
    body = {
        "_written_at": int(reading["observed_at"]),
        "seven_day": {"used_percentage": float(reading["pct"]), "resets_at": reading.get("resets_at")},
    }
    if org_uuid:
        body["org_uuid"] = org_uuid
    parent = os.path.dirname(path) or "."
    try:
        os.makedirs(parent, exist_ok=True)
        fd, tmp_path = tempfile.mkstemp(prefix=".claude-rate-limits-", suffix=".tmp", dir=parent)
        try:
            os.chmod(tmp_path, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(body, f)
                f.flush()
            os.replace(tmp_path, path)
        except Exception:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            raise
    except OSError:
        pass


def claude_credentials(profile_home=None):
    """Read Claude OAuth credentials for an explicit profile_home, CLAUDE_CONFIG_DIR, or the active
    managed Orca profile on macOS. Never falls back to unscoped Keychain or HOME/.claude/.credentials.json
    when a managed profile is active. On Linux without profile_home or CLAUDE_CONFIG_DIR, reads
    HOME/.claude/.credentials.json with zero subprocess calls."""
    if profile_home is None:
        scoped_home = _env_claude_config_dir()
        if scoped_home is None and sys.platform == "darwin":
            acct = _active_orca_claude_account()
            if acct:
                raw_home = acct.get("home")
                if isinstance(raw_home, str) and raw_home.strip():
                    scoped_home = raw_home.strip()
                else:
                    return None
    elif isinstance(profile_home, str) and profile_home.strip():
        scoped_home = profile_home.strip()
    else:
        scoped_home = None
    path = os.path.join(scoped_home, ".credentials.json") if scoped_home else HOME + "/.claude/.credentials.json"
    if sys.platform == "darwin":
        service = _claude_keychain_service(scoped_home)
        try:
            result = subprocess.run(
                ["security", "find-generic-password", "-s", service, "-w"],
                capture_output=True, text=True, timeout=2, check=True)
            creds = json.loads(result.stdout)
            if isinstance(creds, dict) and isinstance(creds.get("claudeAiOauth"), dict):
                return creds  # Keychain available; expired token is handled by renew_claude_token
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError, ValueError):
            if scoped_home:
                # Fail closed on missing scoped Keychain; never touch unscoped default or HOME/.claude.
                if os.path.isfile(path):
                    try:
                        with open(path) as f:
                            return json.load(f)
                    except (OSError, ValueError):
                        pass
                return None
    if os.path.isfile(path):
        try:
            with open(path) as f:
                return json.load(f)
        except (OSError, ValueError):
            pass
    return None


def read_claude_json(profile_home=None):
    """Read .claude.json for account metadata (org UUID and email). Never logs secrets."""
    base = profile_home if profile_home else HOME
    try:
        with open(os.path.join(base, ".claude.json")) as f:
            data = json.load(f)
        account = data.get("oauthAccount") or {}
        org = account.get("organizationUuid")
        email = account.get("emailAddress")
        return {"org_uuid": org if isinstance(org, str) and org else None,
                "email": email if isinstance(email, str) and email else None}
    except (OSError, ValueError, TypeError, AttributeError):
        return {}


def _resolve_claude_profile_context(profile_home=_UNSET, org_uuid=None):
    """Resolve (profile_home_or_None, org_uuid_or_None, managed_bool) for Claude credential reads.
    Passing profile_home="" explicitly targets the unscoped system login; passing profile_home=None
    or an active Orca account row without `home` marks managed=True with home=None so callers fail closed."""
    if profile_home is not _UNSET:
        if profile_home == "":
            return None, (org_uuid or read_claude_json().get("org_uuid")), False
        resolved_home = profile_home.strip() if isinstance(profile_home, str) and profile_home.strip() else None
        if org_uuid is None and resolved_home:
            org_uuid = read_claude_json(resolved_home).get("org_uuid")
        return resolved_home, org_uuid, True
    acct = _active_orca_claude_account()
    if acct:
        raw_home = acct.get("home")
        resolved_home = raw_home.strip() if isinstance(raw_home, str) and raw_home.strip() else None
        acct_org = acct.get("organizationUuid")
        if not (isinstance(acct_org, str) and acct_org.strip()):
            acct_org = read_claude_json(resolved_home).get("org_uuid") if resolved_home else None
        else:
            acct_org = acct_org.strip()
        return resolved_home, (org_uuid or acct_org), True
    env_home = _env_claude_config_dir()
    if env_home:
        return env_home, (org_uuid or read_claude_json(env_home).get("org_uuid")), True
    return None, (org_uuid or read_claude_json().get("org_uuid")), False


def claude_refresh(profile_home=_UNSET, org_uuid=None):
    """Use Claude's own OAuth credentials in memory; never log tokens or response bodies."""
    import urllib.request
    resolved_home, resolved_org, managed = _resolve_claude_profile_context(profile_home, org_uuid)
    if managed and not resolved_home:
        return None
    cred_arg = resolved_home if resolved_home else ""
    credentials = claude_credentials(profile_home=cred_arg)
    if credentials is None:
        return None
    # The access token lasts hours and renews only when Claude runs. An idle host (no
    # keychain to fall back on) holds an expired one, and the usage call answers 401.
    expires_at = credentials["claudeAiOauth"].get("expiresAt")
    if expires_at and expires_at / 1000 < time.time():
        renew_claude_token(profile_home=cred_arg)
        credentials = claude_credentials(profile_home=cred_arg)
        if credentials is None:
            return None
    token = credentials["claudeAiOauth"]["accessToken"]
    request = urllib.request.Request("https://api.anthropic.com/api/oauth/usage", headers={
        "Authorization": "Bearer " + token, "anthropic-beta": "oauth-2025-04-20"})
    with urllib.request.urlopen(request, timeout=5) as response:
        weekly = json.load(response)["seven_day"]
    reading = {"pct": float(weekly["utilization"]), "resets_at": epoch(weekly.get("resets_at")),
               "observed_at": time.time()}
    if resolved_org:
        reading["org_uuid"] = resolved_org
    _save_claude_rate_limits(reading, org_uuid=resolved_org)
    return reading


def refresh_reading(provider):
    # Re-scan local provider output first: another session/statusline may have updated it.
    try:
        reading = READERS[provider]()
    except Exception:
        reading = None
    if fresh(reading, time.time()):
        return {**reading, "source": reading_source(provider)}
    if provider == "claude":
        return claude_refresh()
    return reading


def renew_claude_token(profile_home=_UNSET):
    """The token renews only when Claude runs, so one minimal prompt keeps an idle host readable."""
    resolved_home, _org, managed = _resolve_claude_profile_context(profile_home)
    if managed and not resolved_home:
        return
    cred_arg = resolved_home if resolved_home else ""
    expires_at = (claude_credentials(profile_home=cred_arg) or {}).get("claudeAiOauth", {}).get("expiresAt")
    if expires_at and expires_at / 1000 - time.time() < 3600:
        env = {**os.environ, "CLAUDE_CONFIG_DIR": resolved_home} if resolved_home else None
        subprocess.run(["claude", "-p", "ok", "--model", "haiku"], capture_output=True, timeout=120, env=env)


def publish(hosts):
    """Copy the Claude reading, numbers only, to hosts that share the same org. Never publishes a
    mismatch-flagged reading (a split-brain host must not spread wrong numbers); an unknown org still publishes."""
    try:
        reading = fresh(claude_reading(), time.time())
        if not reading:
            renew_claude_token()
            reading = fresh(refresh_reading("claude"), time.time())
    except Exception as error:
        print(f"publish: no reading: {type(error).__name__}", file=sys.stderr)
        return 4
    if not reading:
        print("publish: no fresh reading", file=sys.stderr)
        return 4
    org_uuid = reading.get("org_uuid") or read_claude_json().get("org_uuid")
    mismatch = _check_org_mismatch(reading.get("resets_at"), org_uuid, time.time(), exclude_local=True)
    if mismatch or reading.get("account_mismatch"):
        print(f"publish: skipped, account mismatch: {mismatch or 'flagged on reading'}",
              file=sys.stderr)
        return 4
    body = {"_written_at": int(reading["observed_at"]),
            "seven_day": {"used_percentage": reading["pct"], "resets_at": reading["resets_at"]}}
    if org_uuid:
        body["org_uuid"] = org_uuid
    def copy(name, host):
        failed = subprocess.run(["scp", "-q", "-o", "ConnectTimeout=10", name,
                                 host + ":.claude/state/usage-gate/claude-rate-limits.json"],
                                capture_output=True, timeout=30).returncode
        if failed:
            print(f"publish: copy to {host} failed", file=sys.stderr)
        return failed
    with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
        json.dump(body, f)
        f.flush()
        with ThreadPoolExecutor(max_workers=max(len(hosts), 1)) as pool:
            failures = list(pool.map(lambda host: copy(f.name, host), hosts))
    return 1 if any(failures) else 0


def day_baseline(day_start, pct, resets):
    """Weekly percentage at the start of the day, 0 when the week reset since, pct when unknown."""
    if not day_start:
        return pct
    then = day_start.get("resets_at")
    if (then is None) != (resets is None) or (then is not None and abs(float(then) - float(resets)) >= 3600):
        return 0.0
    return min(float(day_start["pct"]), pct)


def start_of_day(reading, provider, midnight):
    """Weekly reading at the start of the local day. A week that began today (its reset minus
    seven days, or the cycle start for cursor, is after midnight) started from 0, whatever
    older logs say."""
    resets = reading.get("resets_at")
    began = reading.get("began_at") or (float(resets) - WEEK_MIN * 60 if resets else None)
    if resets and began is not None and float(began) >= midnight:
        return {"pct": 0.0, "resets_at": resets}
    return DAY_START[provider](midnight) if provider in DAY_START else None


def local_midnight(now):
    return datetime.fromtimestamp(now).replace(hour=0, minute=0, second=0, microsecond=0).timestamp()


def auto_cap(baseline, resets, now, ceiling):
    """Today's share of the week: (ceiling - weekly use at the start of today) / days left
    until the reset, counted from local midnight. Unknown reset: a seventh of the ceiling."""
    if not resets:
        return round(ceiling / 7, 1)
    days = (float(resets) - local_midnight(now)) / 86400
    return round(max(ceiling - baseline, 0.0) / max(days, 1.0), 1)


def decide(reading, state, today, now, cap, ceiling, reserve=0.0, day_start=None, auto=False, daily_cap=True):
    """Return (verdict, detail, new_state). verdict: allowed|blocked|unknown.
    reserve is weekly percent held back for workers already running.
    cap is the daily pacing line; None derives it from the day baseline and weekly reset.
    Past the cap an automatic start (auto) is blocked until midnight; any other start gets a note.
    daily_cap=False (Claude, issue 1275) has no daily cap: only the weekly ceiling blocks."""
    if reading is None:
        return "unknown", {"reason": "no reading"}, state
    pct, resets = reading["pct"], reading.get("resets_at")
    if reading.get("stale") or (resets and float(resets) <= now):
        return "unknown", {"reason": "stale or expired reading"}, state
    st = dict(state or {})
    old = st.get("resets_at")
    # resets_at can jitter by a few seconds between events; only a jump of an hour is a new week
    moved = (old is None) != (resets is None) or (old is not None and abs(float(resets) - float(old)) >= 3600)
    rolled = moved or pct < st.get("baseline", 0)
    # A cycle that began before today and "rolled" mid day is a moved reset, not a fresh cycle,
    # so it is not a zero baseline (Cursor read "100% today" from such a fake zero).
    began = reading.get("began_at")
    zero_on_roll = began is None or float(began) >= local_midnight(now)
    if st.get("date") != today or "baseline" not in st or st.get("v") != STATE_VERSION or rolled:
        st = {"v": STATE_VERSION, "date": today,
              "baseline": 0.0 if rolled and st.get("date") == today and zero_on_roll
              else day_baseline(day_start, pct, resets), "resets_at": resets}
    spent = round(pct - st["baseline"], 1)
    if cap is None:
        cap = auto_cap(st["baseline"], resets, now, ceiling)
    detail = {"weekly_used": pct, "today_used": spent, "cap": cap, "ceiling": ceiling,
              "reserve": reserve, "resets_at": resets}
    if not daily_cap:
        del detail["cap"]
    if pct + reserve >= ceiling:
        detail["reason"] = "weekly ceiling"
        return "blocked", detail, st
    if daily_cap and spent + reserve >= cap:
        if auto:
            detail["reason"] = "daily cap"
            return "blocked", detail, st
        detail["note"] = "pacing: prefer a lighter model"
    return "allowed", detail, st


def orca_pages(*command):
    """Yield the result of every page of an orca list command, following nextCursor.

    Current Orca puts nextCursor at the top level and omits it on the last page; older Orca nested it under page
    with hasMore. A page that cannot prove it is the last, or a repeated cursor, raises.
    """
    cursor, seen = None, set()
    while True:
        args = [ORCA, "orchestration", *command, "--limit", "100", "--json"]
        if cursor:
            args += ["--cursor", cursor]
        response = subprocess.run(args, capture_output=True, text=True, timeout=5)
        receipt = json.loads(response.stdout)
        if receipt.get("ok") is False:
            raise RuntimeError("orca refused the list")
        result = receipt["result"]
        yield result
        if "page" in result:
            if result["page"]["hasMore"] is not True:
                if result["page"]["hasMore"] is not False:
                    raise ValueError("bad page")
                return
            cursor = result["page"]["nextCursor"]
        elif result.get("nextCursor") is not None:
            cursor = result["nextCursor"]
        else:
            return
        if not isinstance(cursor, str) or not cursor or cursor in seen:
            raise ValueError("bad cursor")
        seen.add(cursor)


FINAL_STATES = ("completed", "failed", "cancelled", "abandoned", "succeeded")


ACTIVE_WORKERS = []  # one process reads the active worker list once, for every provider
REMOTE_WORKERS = {}  # the same, per paired host named with --on (#2136)


def active_workers():
    """Rows of every non-terminal worker in every Run. One list call when Orca reports all Runs, else one per Run.

    worker-list without --run shows only the caller's Run, unless its scope.source is "all".
    """
    if ACTIVE_WORKERS:
        return ACTIVE_WORKERS[0]
    rows = None
    try:
        pages = list(orca_pages("worker-list", "--terminal-state", "active"))
        if all((page.get("scope") or {}).get("source") == "all" for page in pages):
            rows = [worker for page in pages for worker in page["workers"]]
    except Exception:
        pass
    if rows is None:
        run_ids = [run["id"] for page in orca_pages("run-list") for run in page["runs"]]
        rows = [worker for run_id in run_ids
                for result in orca_pages("worker-list", "--run", run_id, "--terminal-state", "active")
                for worker in result["workers"]]
    ACTIVE_WORKERS.append(rows)
    return rows


def on_provider(agent, provider):
    """True when the row's agent is this family, including Orca's `family/model` form (`claude/sonnet`)."""
    return agent == provider or (isinstance(agent, str) and agent.startswith(provider + "/"))


def remote_host(host):
    """The host name when it is not this host, else None: only another host is read with worker-list --on."""
    host = (host or "").strip()  # Orca environment names are case sensitive: keep the case, match without it
    return None if host.lower() in ("", "local", this_host()) else host


def remote_workers(host):
    """Rows of every non-terminal worker on a paired host, from that host's own worker list (#2136)."""
    if host not in REMOTE_WORKERS:
        REMOTE_WORKERS[host] = [worker for page in orca_pages("worker-list", "--on", host, "--terminal-state", "active")
                                for worker in page["workers"]]
    return REMOTE_WORKERS[host]


def live_workers(provider, host=None):
    """Live worker rows on provider in every Run and on every page; None when any Run or page cannot be read.
    With host (another host), the rows of that host's own worker list.

    Today's rows carry agent, liveness, state and terminalState at the top level. agent is the family
    (`claude`) or `family/model` (`claude/sonnet`). Older Orca nested provider and liveness under projection.
    """
    try:
        live = []
        for worker in (remote_workers(remote) if (remote := remote_host(host)) else active_workers()):
            projection = worker.get("projection") or {}
            agent = worker.get("agent") or (projection.get("provider") or {}).get("id")
            liveness = worker.get("liveness") or (projection.get("liveness") or {}).get("verdict")
            if (on_provider(agent, provider) and liveness != "exited"
                    and worker.get("terminalState") not in ("released", "reclaimable")
                    and worker.get("dispatchStatus") not in FINAL_STATES
                    and worker.get("state") not in FINAL_STATES):
                live.append(worker)
        return live
    except Exception:
        return None


def running_workers(provider, host=None):
    workers = live_workers(provider, host) if host else live_workers(provider)
    return None if workers is None else len(workers)


def worker_weight(worker):
    """Reserve points for one running worker: strong models hold more than the rest."""
    config = load_config()
    model = ((worker.get("projection") or {}).get("provider") or {}).get("model") or worker.get("model")
    dispatch = worker.get("dispatchId")
    if not model and isinstance(dispatch, str) and re.fullmatch(r"[A-Za-z0-9_-]+", dispatch):
        try:
            with open(f"{LAUNCHES}/{dispatch}.json") as f:
                model = json.load(f).get("model")
        except (OSError, ValueError, AttributeError):
            pass
    strong = isinstance(model, str) and any(tag in model.lower() for tag in config["strong_models"])
    return float(config["reserve_points"]["strong" if strong else "other"])


def running_reserve(provider, per_worker=None, host=None):
    """(running workers, reserve points) for a provider. per_worker, when given, is a flat weight."""
    if per_worker is not None:
        running = running_workers(provider, host=host)
        return running, per_worker * (running or 0)
    workers = live_workers(provider, host) if host else live_workers(provider)
    if workers is None:
        return None, 0.0
    return len(workers), sum(worker_weight(w) for w in workers)


def local(ts):
    return time.strftime("%a %d %b %H:%M %Z", time.localtime(float(ts))).strip() if ts else "unknown"


def next_midnight(now):
    return (datetime.fromtimestamp(now) + timedelta(days=1)).replace(
        hour=0, minute=0, second=0, microsecond=0).timestamp()


def blocked_until(detail, now):
    """The provider's real reset ends a weekly/cycle ceiling block; midnight ends a daily cap block."""
    if detail.get("reason") == "daily cap":
        return next_midnight(now)
    resets = detail.get("resets_at")
    return float(resets) if resets else None


def save_last_good(provider, reading):
    """Keep the newest fresh reading (numbers and org_uuid only) so a later outage can fall back on it."""
    path = f"{STATE}/{provider}.last-good.json"
    keep = {k: reading.get(k) for k in ("pct", "resets_at", "observed_at", "began_at")}
    if reading.get("org_uuid"):
        keep["org_uuid"] = reading["org_uuid"]
    try:
        with open(path) as f:
            if json.load(f).get("observed_at") == keep["observed_at"]:
                return
    except (OSError, ValueError, AttributeError):
        pass
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(path, "w") as f:
            json.dump(keep, f)
    except OSError:
        pass


def last_good(provider, now, ceiling, org_uuid=_UNSET, allow_untagged=False):
    """(reading, age minutes, usable). usable: under the config age limit, margin under the ceiling,
    and matching org_uuid when supplied."""
    try:
        with open(f"{STATE}/{provider}.last-good.json") as f:
            old = json.load(f)
        t, pct = epoch(old["observed_at"]), float(old["pct"])
        resets = epoch(old.get("resets_at"))
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return None, None, False
    if t is None or not math.isfinite(pct) or not 0 <= now - t:
        return None, None, False
    if org_uuid is not _UNSET:
        saved_org = old.get("org_uuid")
        has_saved = isinstance(saved_org, str) and bool(saved_org.strip())
        if org_uuid:
            org_ok = (saved_org.strip() == str(org_uuid).strip()) if has_saved else bool(allow_untagged)
        else:
            org_ok = bool(allow_untagged)
        if not org_ok:
            return None, None, False
    config = load_config()
    age = round((now - t) / 60, 1)
    usable = (now - t < config["last_good_max_age_min"] * 60 and (resets is None or resets > now)
              and ceiling - pct >= config["last_good_margin_points"])
    return {**old, "pct": pct, "resets_at": resets}, age, usable


def antigravity_result(pools, ceiling, now, model=None, pool=None, reserve=0.0, running=None, host=None):
    selected = pool or antigravity_pool(model or "gemini-3.8-flash")
    reading = pools.get(selected) if selected else None
    result = {"provider": "antigravity" + ("/" + pool if pool else ""),
              "verdict": "unknown", "reason": "no reading", "policy": "paced to the pool reset",
              "source": reading_source("antigravity"), "reading_age_min": None}
    if host:
        result["host"] = host
    result["reading_age_min"] = ((now - epoch(reading["observed_at"])) / 60
                                  if reading and epoch(reading.get("observed_at")) is not None else None)
    if not fresh(reading, now):
        # Owner 2026-11-12 and 2026-11-13: no reading starts anyway, in check and pick alike.
        result.update(verdict="allowed", blind=True, reason="GetUserStatus returned no fresh valid pool quota",
                      note="no quota reading: starting anyway, stop at the first quota or sign-in error")
        return result
    blocking_windows = [
        (name, win) for name, win in (reading.get("windows") or {}).items()
        if win["used_pct"] + reserve >= ceiling
    ]
    blocked = bool(blocking_windows) if reading.get("windows") else reading["pct"] + reserve >= ceiling
    if blocking_windows:
        # When both 5-hour and weekly windows exceed the ceiling, report the later reset timestamp.
        active_window, win_info = max(blocking_windows, key=lambda item: (item[1]["resets_at"], item[1]["used_pct"]))
        resets_at = win_info["resets_at"]
        resets_at_iso = win_info.get("resets_at_iso")
    else:
        active_window = reading.get("window")
        resets_at = reading["resets_at"]
        resets_at_iso = reading.get("resets_at_iso")
    if reading.get("source") == "host-telemetry":
        result["source"] = "host-telemetry.json agy usage"
    elif reading.get("source"):
        result["source"] = reading["source"]
    result.update(verdict="blocked" if blocked else "allowed", weekly_used=reading["pct"],
                  ceiling=ceiling, reserve=reserve, running=running, resets_at=resets_at,
                  resets_local=local(resets_at),
                  reading_age_min=round((now - epoch(reading["observed_at"])) / 60, 1))
    if resets_at_iso:
        result["resets_at_iso"] = resets_at_iso
    if active_window:
        result["window"] = active_window
    result.pop("reason")
    room = max(ceiling - reading["pct"] - reserve, 0.0)
    days = max((float(resets_at) - now) / 86400, MIN_DAYS)
    result["headroom"] = round(room, 1)
    result["pace"] = round(room / days, 1)
    if not blocked and result["pace"] < ANTIGRAVITY_MIN_PACE:
        result["note"] = "pacing: prefer a lighter model"
    if blocked:
        result.update(reason="pool ceiling", blocked_until=resets_at,
                      blocked_until_local=local(resets_at))
        if active_window:
            result["blocking_window"] = active_window
        if resets_at_iso:
            result["blocked_until_iso"] = resets_at_iso
    return result


def runtime_pauses_path():
    """Optional host-local runtime pause file path (overridable via USAGE_GATE_RUNTIME_PAUSES)."""
    env = os.environ.get("USAGE_GATE_RUNTIME_PAUSES")
    if env is not None:
        return env
    return os.path.join(
        os.environ.get("XDG_STATE_HOME") or (HOME + "/.local/state"),
        "agent-team", "usage-gate-runtime-pauses.json",
    )


def fleet_pauses_path():
    """Optional untracked fleet-wide pause file path (overridable via USAGE_GATE_FLEET_PAUSES)."""
    env = os.environ.get("USAGE_GATE_FLEET_PAUSES")
    if env is not None:
        return env
    state_dir = os.environ.get("AGENT_STATE_DIR") or (HOME + "/agent-state")
    return os.path.join(state_dir, "usage-gate-pauses.json")


def _is_fleet_pause(pause):
    """True for pauses that apply across all hosts (committed config, fleet pause file, or scope='fleet')."""
    if not isinstance(pause, dict):
        return False
    if pause.get("_scope") == "fleet":
        return True
    scope = pause.get("scope")
    return isinstance(scope, str) and scope.strip().lower() == "fleet"


def _load_pause_file(path, label, default_scope=None):
    """Return (entries, error_str) from a pause JSON file.
    Missing file -> ([], None). Unreadable or invalid JSON -> ([], reason) so callers fail closed."""
    if not path:
        return [], None
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except FileNotFoundError:
        return [], None
    except (OSError, ValueError) as exc:
        return [], f"{label} unreadable or invalid JSON ({type(exc).__name__})"
    if isinstance(data, dict):
        pauses = data.get("pauses", [])
    elif isinstance(data, list):
        pauses = data
    else:
        return [], f"{label} must be a JSON object or list"
    if not isinstance(pauses, list):
        return [], f"{label} pauses field must be a list"
    entries = []
    for item in pauses:
        if not isinstance(item, dict):
            continue
        entry = {**item, "_source": path}
        if default_scope == "fleet" or _is_fleet_pause(item):
            entry["_scope"] = "fleet"
        if default_scope == "fleet":
            entry["_fleet_file"] = True
        entries.append(entry)
    return entries, None


def load_runtime_pauses():
    """Return (entries, error_str) from the host-local runtime pause JSON file.
    Missing file -> ([], None). Unreadable or invalid JSON -> ([], reason) so callers fail closed."""
    return _load_pause_file(runtime_pauses_path(), "runtime pause file")


def load_fleet_pauses():
    """Return (entries, error_str) from the untracked fleet-wide pause JSON file.
    Missing file -> ([], None). Unreadable or invalid JSON -> ([], reason) so callers fail closed."""
    return _load_pause_file(fleet_pauses_path(), "fleet pause file", default_scope="fleet")


def _pause_until_epoch(pause, now=None):
    """Return (until_epoch, label, is_date_only) for a pause entry, or (None, None, False) if invalid.
    Accepts YYYY-MM-DD (local midnight starting that date), ISO-8601 timestamp, or numeric epoch."""
    raw = pause.get("until")
    if raw is None or isinstance(raw, bool):
        return None, None, False
    if isinstance(raw, (int, float)):
        val = float(raw)
        if not math.isfinite(val) or val <= 0:
            return None, None, False
        return val, local(val), False
    if not isinstance(raw, str):
        return None, None, False
    text = raw.strip()
    if not text:
        return None, None, False
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", text):
        try:
            until_dt = datetime.strptime(text, "%Y-%m-%d")
            ts = until_dt.timestamp()
        except (ValueError, OverflowError, OSError):
            return None, None, False
        if until_dt.strftime("%Y-%m-%d") != text:
            return None, None, False
        return ts, text, True
    ts = epoch(text)
    if ts is None or not math.isfinite(ts) or ts <= 0:
        return None, None, False
    return ts, text, False


def _claude_pause_model(target):
    """Normalized Claude model ('fable', 'opus', 'sonnet', 'haiku') for a 'claude/<model>' target, else None."""
    if not isinstance(target, str):
        return None
    prefix, sep, raw = target.partition("/")
    if not sep or prefix.lower() != "claude":
        return None
    return claude_model(raw)


def _pause_matches(pause, provider, model, pool=None, org_uuid=None, account_key=None):
    target = pause.get("provider")
    if not isinstance(target, str) or not target:
        return False
    pause_org = pause.get("org_uuid")
    if isinstance(pause_org, str) and pause_org.strip():
        if (provider == "claude" or provider.startswith("claude/")) and org_uuid is not None:
            if pause_org.strip() != str(org_uuid).strip():
                return False
    pause_acct = pause.get("account_key")
    if isinstance(pause_acct, str) and pause_acct.strip():
        if (provider == "antigravity" or provider.startswith("antigravity/")) and account_key is not None:
            if not _agy_key_matches(pause_acct.strip(), account_key):
                return False
    if target == provider:
        pause_pool = pause.get("pool")
        if pause_pool is None:
            return True
        if provider == "antigravity":
            eff_pool = pool or (antigravity_pool(model) if model else None)
            return eff_pool is not None and pause_pool == eff_pool
        return False
    if provider == "claude":
        pause_model = _claude_pause_model(target)
        if pause_model is not None:
            return model is not None and claude_model(model) == pause_model
    if provider.startswith("claude/"):
        req_model = _claude_pause_model(provider)
        if target == "claude":
            return pause.get("pool") is None
        if req_model is not None and _claude_pause_model(target) == req_model:
            return True
    if provider.startswith("antigravity/"):
        eff_pool = provider.split("/", 1)[1]
        if target == "antigravity":
            pause_pool = pause.get("pool")
            return pause_pool is None or pause_pool == eff_pool
    if provider == "antigravity":
        eff_pool = pool or (antigravity_pool(model) if model else None)
        if eff_pool and target == f"antigravity/{eff_pool}":
            return True
    if pause.get("match_family") is True:
        family_name = model_family(provider, model)
        if family_name is not None and target == family_name:
            return True
    return False


def _collect_pauses(include_runtime=True, include_local_claude_provider=True,
                    include_untagged_local_claude=True):
    """Return (pauses_list, corrupt_pause_or_None) merged from config, fleet, and runtime pause files."""
    fleet_entries, fleet_err = load_fleet_pauses()
    if fleet_err:
        return [], {"reason": fleet_err, "_source": fleet_pauses_path(), "_corrupt": True,
                    "_scope": "fleet", "_fleet_file": True}
    runtime_entries, runtime_err = load_runtime_pauses()
    if runtime_err:
        return [], {"reason": runtime_err, "_source": runtime_pauses_path(), "_corrupt": True}
    cfg_pauses = load_config().get("pauses", [])
    all_pauses = []
    if isinstance(cfg_pauses, list):
        all_pauses.extend(p for p in cfg_pauses if isinstance(p, dict))
    all_pauses.extend(fleet_entries)
    for entry in runtime_entries:
        is_fleet = _is_fleet_pause(entry)
        if not include_runtime and not is_fleet:
            continue
        if (not include_local_claude_provider and not is_fleet
                and entry.get("provider") == "claude"):
            continue
        if (not include_untagged_local_claude and not is_fleet
                and entry.get("provider") == "claude"
                and not (isinstance(entry.get("org_uuid"), str) and entry["org_uuid"].strip())):
            continue
        all_pauses.append(entry)
    return all_pauses, None


def _pause_is_active(pause, now):
    """Return until_epoch when pause is currently active at now, else None."""
    until_ts, _label, is_date_only = _pause_until_epoch(pause, now)
    if until_ts is None:
        return None
    if is_date_only:
        if datetime.fromtimestamp(now).date() >= datetime.fromtimestamp(until_ts).date():
            return None
    elif now >= until_ts:
        return None
    return until_ts


def active_pause(provider, model, now, pool=None, include_runtime=True, include_local_claude_provider=True,
                 org_uuid=None, include_untagged_local_claude=True, account_key=None):
    """The active pause (merged from config, untracked fleet pauses, and optional host-local runtime
    pauses) covering this provider/pool/model (or its model family when match_family is true), or None.
    Fleet-wide pauses (from ~/agent-state/usage-gate-pauses.json or entries with scope='fleet' in
    the runtime pause file) apply even when include_runtime=False.
    When org_uuid is supplied for Claude or account_key is supplied for Antigravity, pauses carrying a
    different identity do not match.
    When multiple pauses match, returns the one expiring latest. Corrupt fleet or runtime pause JSON
    fails closed."""
    all_pauses, corrupt = _collect_pauses(
        include_runtime=include_runtime,
        include_local_claude_provider=include_local_claude_provider,
        include_untagged_local_claude=include_untagged_local_claude,
    )
    if corrupt:
        return {"provider": provider, **corrupt}
    best = None
    best_until = -1.0
    for pause in all_pauses:
        until_ts = _pause_is_active(pause, now)
        if until_ts is None:
            continue
        if _pause_matches(pause, provider, model, pool=pool, org_uuid=org_uuid, account_key=account_key) and until_ts > best_until:
            best = pause
            best_until = until_ts
    return best


def active_claude_model_pauses(now, include_runtime=True):
    """Return {model: latest_active_pause} for active model-scoped Claude pauses ('claude/<model>')."""
    all_pauses, corrupt = _collect_pauses(include_runtime=include_runtime)
    if corrupt:
        return {}
    best = {}
    best_until = {}
    for pause in all_pauses:
        model = _claude_pause_model(pause.get("provider"))
        if model is None:
            continue
        until_ts = _pause_is_active(pause, now)
        if until_ts is None:
            continue
        if until_ts > best_until.get(model, -1.0):
            best[model] = pause
            best_until[model] = until_ts
    return {m: best[m] for m in _CLAUDE_MODELS if m in best}


def paused_result(provider, pause):
    source = pause.get("_source") or CONFIG
    is_fleet_file = bool(pause.get("_fleet_file"))
    is_fleet = _is_fleet_pause(pause)
    is_runtime = bool(pause.get("_source")) and not is_fleet_file
    pause_model = _claude_pause_model(pause.get("provider"))
    if pause.get("_corrupt"):
        res = {"provider": provider, "verdict": "blocked",
               "reason": pause.get("reason") or ("fleet pause file unreadable or invalid JSON"
                                                 if is_fleet_file else "runtime pause file unreadable or invalid JSON"),
               "source": source, "reading_age_min": None, "paused": True}
        if is_fleet_file:
            res.update(fleet_pause=True, fleet_pause_error=True, scope="fleet")
        else:
            res.update(runtime_pause=True, runtime_pause_error=True)
        return res
    until, label, _is_date_only = _pause_until_epoch(pause)
    if until is None:
        res = {"provider": provider, "verdict": "blocked",
               "reason": pause.get("reason") or "invalid pause entry",
               "source": source, "reading_age_min": None, "paused": True}
        if pause_model:
            res["model"] = pause_model
        if is_runtime:
            res["runtime_pause"] = True
        if is_fleet:
            res.update(fleet_pause=True, scope="fleet")
        return res
    reason = f"paused until {label}" + (f": {pause['reason']}" if pause.get("reason") else "")
    res = {"provider": provider, "verdict": "blocked", "reason": reason, "source": source,
           "reading_age_min": None, "paused": True, "blocked_until": until, "blocked_until_local": local(until)}
    pause_org = pause.get("org_uuid")
    if isinstance(pause_org, str) and pause_org.strip():
        res["org_uuid"] = pause_org.strip()
    pause_acct = pause.get("account_key")
    if isinstance(pause_acct, str) and pause_acct.strip():
        res["account_key"] = pause_acct.strip()
    if pause_model:
        res["model"] = pause_model
    if is_runtime:
        res["runtime_pause"] = True
    if is_fleet:
        res.update(fleet_pause=True, scope="fleet")
    return res


def _host_state_dir(host):
    """Validated per-host state directory under STATE/hosts/<host>, or None for an invalid host name."""
    if not isinstance(host, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", host) or host in (".", ".."):
        return None
    return os.path.join(STATE, "hosts", host.lower())


def remote_claude_path(host):
    """Per-host Claude reading path under STATE/hosts/<host>/claude-rate-limits.json."""
    host_dir = _host_state_dir(host)
    return os.path.join(host_dir, "claude-rate-limits.json") if host_dir else None


def remote_agy_path(host):
    """Per-host Antigravity quota path under STATE/hosts/<host>/antigravity-quota.json."""
    host_dir = _host_state_dir(host)
    return os.path.join(host_dir, "antigravity-quota.json") if host_dir else None


def _per_host_agy_account_aliases(host, now):
    """Account identity aliases from fresh STATE/hosts/<host>/antigravity-quota.json, else None."""
    path = remote_agy_path(host)
    if not path or not os.path.isfile(path):
        return None
    doc = _read_agy_quota_doc(path, now, source_label=path, host=host)
    if not doc:
        return None
    aliases = _agy_account_aliases(doc)
    return aliases or None


def _per_host_agy_status(host, now):
    """Inspect STATE/hosts/<host>/antigravity-quota.json.

    Returns (status, path, payload):
      - ("invalid_host", None, None)
      - ("missing", path, None)
      - ("corrupt", path, None)
      - ("stale_or_invalid", path, None)
      - ("signed_out", path, observed_at)
      - ("ok", path, pools_dict)
    """
    path = remote_agy_path(host)
    if path is None:
        return "invalid_host", None, None
    if not os.path.isfile(path):
        return "missing", path, None
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, TypeError):
        return "corrupt", path, None
    if not isinstance(data, dict) or data.get("schema") != 1:
        return "stale_or_invalid", path, None
    observed_at = epoch(data.get("generated_at_epoch"))
    if observed_at is None:
        observed_at = epoch(data.get("generated_at"))
    if observed_at is None or not math.isfinite(observed_at) or not (-5 <= now - observed_at <= MAX_AGE):
        return "stale_or_invalid", path, None
    agy = data.get("agy")
    if not isinstance(agy, dict):
        return "stale_or_invalid", path, None
    if agy.get("signed_in") is False:
        return "signed_out", path, observed_at
    raw_pools = agy.get("pools")
    if raw_pools is None:
        raw_pools = {}
    if not isinstance(raw_pools, dict):
        return "stale_or_invalid", path, None
    pools = {}
    for raw_key, entry in raw_pools.items():
        mapped = _agy_pool_key(raw_key)
        if mapped is None:
            continue
        reading = _agy_window_reading(entry, observed_at, now)
        if reading is None:
            continue
        reading["source"] = path
        if mapped == "gemini":
            pools.setdefault("gemini-flash", dict(reading))
            pools.setdefault("gemini-pro", dict(reading))
        else:
            pools[mapped] = reading
    return "ok", path, pools


def save_remote_claude_reading(host, pct, resets_at, observed_at, org_uuid=None):
    """Cache a fresh remote Claude reading (numbers only) under STATE/hosts/<host>/claude-rate-limits.json."""
    path = remote_claude_path(host)
    if not path:
        return
    body = {"_written_at": int(observed_at),
            "seven_day": {"used_percentage": float(pct), "resets_at": resets_at}}
    if org_uuid:
        body["org_uuid"] = org_uuid
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            json.dump(body, f)
    except OSError:
        pass


def _peers():
    """script/lib/usage_gate_peers.py, loaded only once an org is known. None, with a warning, when this script
    was copied without it: a gate that knows no peers still answers."""
    lib = os.path.join(os.path.dirname(os.path.realpath(__file__)), "lib")
    if lib not in sys.path:
        sys.path.insert(0, lib)
    try:
        import usage_gate_peers
    except ImportError:
        print("usage-gate: script/lib/usage_gate_peers.py is missing, so no same-org peer check", file=sys.stderr)
        return None
    return usage_gate_peers


def find_same_org_peer_reading(failed_host, now, target_org=None):
    """Return (reading, peer_name) from the freshest same-org peer cache, or (None, None).
    target_org is the org the host itself reported; without it, the org in this host's cache of it counts."""
    failed_path = remote_claude_path(failed_host)
    if not target_org and not (failed_path and os.path.isfile(failed_path)):
        return None, None
    peers = _peers()
    target_org = peers and (target_org or (peers.read_cache(failed_path) or {}).get("org_uuid"))
    if not target_org:
        return None, None
    caches = peers.same_org_caches(STATE, target_org, read_claude_json().get("org_uuid"), this_host(), failed_host)
    return peers.freshest_reading(caches, now, epoch, fresh)


def _check_org_mismatch(resets_at, org_uuid, now, exclude_host=None, exclude_local=False):
    """Return a hint when a same-org peer disagrees on resets_at by >3600s (both future), else None.
    exclude_local: the reading is this host's own, so its older local cache is not a peer."""
    peers = _peers() if org_uuid and resets_at else None
    if not peers:
        return None
    caches = peers.same_org_caches(STATE, org_uuid, read_claude_json().get("org_uuid"),
                                   None if exclude_local else "local", exclude_host)
    return peers.mismatch_hint(caches, resets_at, now, epoch)


def fetch_remote_claude(host, cap=None, ceiling=None, per_worker=None, auto=False, role=None):
    """Query a remote host's own Claude usage gate over SSH. Returns (payload, failure_reason)."""
    ssh_bin = os.environ.get("USAGE_GATE_SSH", SSH)
    if not ssh_bin:
        return None, f"no fresh Claude reading for {host}"
    remote_args = ["check", "--provider", "claude"]
    if ceiling is not None:
        remote_args += ["--ceiling", str(ceiling)]
    if cap is not None:
        remote_args += ["--cap", str(cap)]
    if per_worker is not None:
        remote_args += ["--reserve", str(per_worker)]
    if auto:
        remote_args.append("--auto")
    if role:
        remote_args += ["--role", role]
    remote_cmd = (
        'PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH" '
        'python3 "$HOME/dotfiles/script/usage-gate.py" '
        + " ".join(shlex.quote(arg) for arg in remote_args)
    )
    try:
        response = subprocess.run(
            [ssh_bin, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", host, remote_cmd],
            capture_output=True, text=True, timeout=15,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return None, f"remote claude check on {host} failed: {type(exc).__name__}"
    if response.returncode not in (0, 3, 4):
        return None, f"remote claude check on {host} failed (exit {response.returncode})"
    try:
        payload = json.loads(response.stdout)
    except ValueError:
        return None, f"remote claude check on {host} returned invalid JSON"
    if not isinstance(payload, dict) or payload.get("verdict") not in ("allowed", "blocked", "unknown"):
        return None, f"remote claude check on {host} returned no verdict"
    return payload, None


def remote_claude_result(remote, cap, ceiling, now, per_worker=None, auto=False, role=None):
    """Evaluate Claude on a remote host. Falls back to a same-org peer when SSH fails or returns
    unknown/carried; a carried reading stands when no peer is fresh. Sets account_mismatch when
    resets_at disagrees with peers by >3600s (#2843). Checks org_uuid pool cooldowns and pool
    ceilings before allowing Claude (#3197)."""
    host_dir = _host_state_dir(remote)
    if host_dir is None:
        return {"provider": "claude", "host": remote, "verdict": "unknown",
                "reason": f"invalid host name: {remote}", "source": STATE, "reading_age_min": None}
    cooldowns, cooldown_err = load_claude_pool_cooldowns(now)
    if cooldown_err:
        return _claude_pool_block_result(None, None, cooldown_err=cooldown_err, host=remote)
    host_path = os.path.join(host_dir, "claude-rate-limits.json")
    cached_data, cache_err = _read_claude_cache_file(host_path)
    cached_org = (cached_data or {}).get("org_uuid")
    if isinstance(cached_org, str) and cached_org.strip():
        cached_org = cached_org.strip()
        if cached_org in cooldowns:
            return _claude_pool_block_result(cached_org, cooldowns[cached_org], host=remote)
    else:
        cached_org = None
    raw = claude_reading(path=host_path)
    reading = fresh(raw, now)
    if not reading:
        payload, failure = fetch_remote_claude(remote, cap=cap, ceiling=ceiling, per_worker=per_worker,
                                               auto=auto, role=role)
        org_uuid = (payload or {}).get("org_uuid") or cached_org
        if isinstance(org_uuid, str) and org_uuid.strip() in cooldowns:
            return _claude_pool_block_result(org_uuid.strip(), cooldowns[org_uuid.strip()], host=remote)
        known = payload is not None and payload["verdict"] != "unknown"
        carried = known and bool(payload.get("carried"))
        peer_reading = peer_host = None
        if not known or carried:  # no current reading from the host itself: try a same-org peer (#2843)
            peer_reading, peer_host = find_same_org_peer_reading(remote, now, target_org=org_uuid)
        if known and not peer_reading:
            pct = _percent_used(payload.get("weekly_used"))
            age_min = payload.get("reading_age_min")
            mismatch_hint = _check_org_mismatch(
                payload.get("resets_at"), org_uuid, now, exclude_host=remote)
            if (not carried and not mismatch_hint and not payload.get("account_mismatch")
                    and pct is not None
                    and (age_min is None or (isinstance(age_min, (int, float)) and 0 <= age_min * 60 <= MAX_AGE))):
                observed = now - (float(age_min) * 60 if isinstance(age_min, (int, float)) else 0.0)
                save_remote_claude_reading(remote, pct, payload.get("resets_at"), observed, org_uuid=org_uuid)
            result = {**payload, "provider": "claude", "host": remote,
                      "source": f"ssh:{remote} ({payload.get('source') or 'usage-gate'})"}
            if org_uuid and not result.get("org_uuid"):
                result["org_uuid"] = org_uuid
            if result.get("verdict") == "blocked" and org_uuid:
                result["pool_blocked"] = True
            if mismatch_hint:
                result["account_mismatch"] = True
                result["account_mismatch_hint"] = mismatch_hint
            return result
        if peer_reading:
            today = datetime.fromtimestamp(now).strftime("%Y-%m-%d")
            running, points = running_reserve("claude", per_worker, host=remote)
            reserve = round(points, 1)
            verdict, detail, _ = decide(peer_reading, None, today, now, cap, ceiling,
                                        reserve, None, auto, daily_cap=False)
            t = epoch(peer_reading.get("observed_at"))
            detail["source"] = f"same-org-peer:{peer_host}"
            detail["host"] = remote
            detail["reading_age_min"] = round((now - t) / 60) if t is not None else None
            detail["running"] = running
            detail["headroom"] = round(max(ceiling - peer_reading["pct"] - reserve, 0.0), 1)
            detail["resets_local"] = local(detail.get("resets_at"))
            if org_uuid:
                detail["org_uuid"] = org_uuid
            if verdict == "blocked":
                until = blocked_until(detail, now)
                detail["blocked_until"], detail["blocked_until_local"] = until, local(until)
                if org_uuid:
                    detail["pool_blocked"] = True
                    detail["reason"] = (
                        f"subscription pool {org_uuid} above ceiling "
                        f"({peer_reading['pct']:g}% + {reserve:g}% >= {ceiling:g}%)"
                        + (f" until {detail['blocked_until_local']}" if until else "")
                    )
            return {"provider": "claude", "verdict": verdict, **detail}
        prev_t = epoch((raw or {}).get("observed_at"))
        reason = failure if payload is None else (
            f"non-authoritative: {payload.get('reason') or 'remote returned non-authoritative reading'}")
        if cache_err:
            reason = f"{reason}; {host_path}: {cache_err}"
        res = {"provider": "claude", "host": remote, "verdict": "unknown", "reason": reason,
               "source": host_path,
               "reading_age_min": round((now - prev_t) / 60, 1) if prev_t is not None else None}
        if org_uuid:
            res["org_uuid"] = org_uuid
        return res
    reading_org = reading.get("org_uuid") or cached_org
    if reading_org and reading_org in cooldowns:
        return _claude_pool_block_result(reading_org, cooldowns[reading_org], host=remote)
    today = datetime.fromtimestamp(now).strftime("%Y-%m-%d")
    state_path = os.path.join(host_dir, "claude.json")
    try:
        with open(state_path) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = None
    running, points = running_reserve("claude", per_worker, host=remote)
    reserve = round(points, 1)
    if reading_org:
        peer_block = _fresher_peer_pool_block(
            reading_org, epoch(reading.get("observed_at")), ceiling, reserve, now, exclude_host=remote,
        )
        if peer_block:
            peer_block["host"] = remote
            return peer_block
    verdict, detail, new = decide(reading, state, today, now, cap, ceiling, reserve, None, auto, daily_cap=False)
    if new is not state and new:
        try:
            os.makedirs(host_dir, exist_ok=True)
            with open(state_path, "w") as f:
                json.dump(new, f)
        except OSError:
            pass
    t = epoch(reading.get("observed_at"))
    detail["source"] = host_path
    detail["host"] = remote
    detail["reading_age_min"] = round((now - t) / 60) if t is not None else None
    detail["running"] = running
    detail["headroom"] = round(max(ceiling - reading["pct"] - reserve, 0.0), 1)
    detail["resets_local"] = local(detail.get("resets_at"))
    if reading_org:
        detail["org_uuid"] = reading_org
    if verdict == "blocked":
        until = blocked_until(detail, now)
        detail["blocked_until"], detail["blocked_until_local"] = until, local(until)
        if reading_org:
            detail["pool_blocked"] = True
            detail["reason"] = (
                f"subscription pool {reading_org} above ceiling "
                f"({reading['pct']:g}% + {reserve:g}% >= {ceiling:g}%)"
                + (f" until {detail['blocked_until_local']}" if until else "")
            )
    return {"provider": "claude", "verdict": verdict, **detail}


def run(provider, cap, ceiling, now=None, per_worker=None, model=None, auto=False, host=None, role=None, max_live=None):
    live_clock = now is None
    now = time.time() if live_clock else now
    pause = active_pause(provider, model, now)
    if ceiling is None:
        ceiling = ceiling_for(provider, role)
    remote_agy_status = None
    remote_agy_aliases = None
    remote_agy_host = remote_host(host) if provider == "antigravity" and host else None
    claude_accts = _UNSET
    agy_accts = _UNSET
    deferred_pause = None
    deferred_agy_pause = None
    if pause:
        remote_claude_host = remote_host(host) if provider == "claude" and host else None
        is_host_local = bool(pause.get("_source")) and not pause.get("_corrupt") and not _is_fleet_pause(pause)
        # Never let a host-local runtime pause block a remote Claude query (fleet/config pauses still do).
        if is_host_local and remote_claude_host:
            pause = active_pause(provider, model, now, include_runtime=False)
        # Nor let a legacy untagged host-local provider-wide runtime pause block a healthy active account
        # or a multi-account setup with headroom or reset-eligible accounts.
        # An org-tagged pause matching the active org is never dropped: it is only deferred so
        # claude_switch() can move to a different non-paused org; otherwise work stays blocked on that org.
        # Model-scoped Claude pauses (e.g. claude/fable) are never bypassed by overall weekly pct headroom.
        elif is_host_local and provider == "claude" and _claude_pause_model(pause.get("provider")) is None:
            claude_accts = orca_claude_accounts(now=now)
            if claude_accts:
                active_org = claude_accts.get("active_org_uuid")
            else:
                _, active_org, _active_managed = _resolve_claude_profile_context()
            active_org = active_org.strip() if isinstance(active_org, str) and active_org.strip() else None
            if active_org:
                pause = active_pause(provider, model, now, org_uuid=active_org)

            def _is_local_provider_pause(p):
                return (bool(p) and bool(p.get("_source")) and not p.get("_corrupt")
                        and not _is_fleet_pause(p) and _claude_pause_model(p.get("provider")) is None)

            if _is_local_provider_pause(pause):
                pause_org = pause.get("org_uuid")
                pause_org = pause_org.strip() if isinstance(pause_org, str) and pause_org.strip() else None
                if not pause_org:
                    can_bypass_untagged = False
                    if claude_accts:
                        active_key = claude_accts["active_id"] or "system"
                        active_r = claude_accts.get("active")
                        active_fresh = fresh(active_r, now)
                        active_healthy = (active_fresh is not None and active_key not in claude_accts["out"]
                                          and active_fresh["pct"] < ceiling)
                        has_healthy_other = any(
                            o["id"] not in claude_accts["out"] and o["pct"] < ceiling
                            for o in claude_accts["others"]
                        )
                        has_reset_other = bool(claude_accts.get("reset_eligible"))
                        can_bypass_untagged = active_healthy or has_healthy_other or has_reset_other
                    else:
                        cache_reading = fresh(claude_reading(path=os.path.join(STATE, "claude-rate-limits.json")), now)
                        pause_created = epoch(pause.get("created_at"))
                        cache_obs = epoch(cache_reading.get("observed_at")) if cache_reading else None
                        can_bypass_untagged = bool(
                            cache_reading and cache_reading["pct"] < ceiling
                            and active_org and cache_reading.get("org_uuid") == active_org
                            and pause_created is not None and cache_obs is not None
                            and cache_obs >= pause_created
                        )
                    if can_bypass_untagged:
                        pause = active_pause(provider, model, now,
                                             include_untagged_local_claude=False,
                                             org_uuid=active_org)
                if _is_local_provider_pause(pause) and claude_accts:
                    p_org = pause.get("org_uuid")
                    p_org = p_org.strip() if isinstance(p_org, str) and p_org.strip() else None
                    if p_org and (not active_org or p_org == active_org):
                        other_free = any(
                            o["id"] not in claude_accts["out"] and o["pct"] < ceiling
                            and o.get("org_uuid") != p_org
                            and not _account_org_blocked(o.get("org_uuid"), now)
                            for o in claude_accts["others"]
                        )
                        other_reset = any(
                            c.get("org_uuid") != p_org
                            and not _account_org_blocked(c.get("org_uuid"), now)
                            for c in claude_accts.get("reset_eligible") or []
                        )
                        if other_free or other_reset:
                            deferred_pause = pause
                            pause = None
        # Nor let a coordinator host-local runtime pause block a remote Antigravity host with its own fresh quota file,
        # and respect account_key-scoped pauses on both remote and local Antigravity hosts.
        elif provider == "antigravity" and not pause.get("_corrupt") and READERS[provider] is antigravity_reading:
            if remote_agy_host:
                remote_agy_status = _per_host_agy_status(remote_agy_host, now)
                remote_agy_aliases = _per_host_agy_account_aliases(remote_agy_host, now)
                if remote_agy_status[0] in ("invalid_host", "signed_out", "ok"):
                    pause = _active_agy_pause(provider, model, now, include_runtime=False, account_key=remote_agy_aliases)
                elif remote_agy_aliases:
                    pause = _active_agy_pause(provider, model, now, account_key=remote_agy_aliases)
                if (pause and not pause.get("_corrupt")
                        and isinstance(pause.get("account_key"), str) and pause["account_key"].strip()
                        and remote_agy_status[0] == "ok"
                        and os.environ.get("USAGE_GATE_NO_SWITCH") != "1"
                        and os.environ.get("USAGE_GATE_SSH", SSH)):
                    deferred_agy_pause = pause
                    pause = None
            else:
                agy_accts = orca_antigravity_accounts(now=now)
                active_aliases = _agy_account_aliases(agy_accts["active"]) if agy_accts else None
                target_pool = antigravity_pool(model or "gemini-3.8-flash")
                if active_aliases:
                    pause = _active_agy_pause(provider, model, now, pool=target_pool, account_key=active_aliases)
                if (pause and not pause.get("_corrupt")
                        and isinstance(pause.get("account_key"), str) and pause["account_key"].strip()
                        and agy_accts and agy_accts.get("others")):
                    deferred_agy_pause = pause
                    pause = None
        if pause:
            return paused_result(provider, pause)
    if provider == "grok":
        return grok_result(host, max_live)
    claude_cooldowns = {}
    if provider == "claude":
        claude_cooldowns, cooldown_err = load_claude_pool_cooldowns(now)
        if cooldown_err:
            return _claude_pool_block_result(
                None, None, cooldown_err=cooldown_err,
                host=remote_host(host) if host else None,
            )
    if provider == "claude" and (remote := remote_host(host)):
        return remote_claude_result(remote, cap, ceiling, now, per_worker=per_worker, auto=auto, role=role)
    if provider == "claude":
        if claude_cooldowns:
            if claude_accts is _UNSET:
                claude_accts = orca_claude_accounts(now=now)
            if claude_accts:
                local_org = claude_accts.get("active_org_uuid")
                other_orgs_available = any(
                    (o["id"] not in claude_accts["out"] and o["pct"] < ceiling and o.get("org_uuid") not in claude_cooldowns)
                    for o in claude_accts["others"]
                ) or any(
                    c.get("org_uuid") not in claude_cooldowns
                    for c in claude_accts.get("reset_eligible") or []
                )
            else:
                _, ctx_org, ctx_managed = _resolve_claude_profile_context()
                local_org = ctx_org if ctx_managed else _host_org_uuid(host=None)
                other_orgs_available = False
            if local_org and local_org in claude_cooldowns and not other_orgs_available:
                return _claude_pool_block_result(local_org, claude_cooldowns[local_org])
    if provider == "antigravity":
        remote = remote_agy_host
        active_key = None
        switched_agy = None
        target_pool = antigravity_pool(model or "gemini-3.8-flash")
        if READERS[provider] is antigravity_reading:
            if remote:
                status, path, data = remote_agy_status or _per_host_agy_status(remote, now)
                if status == "invalid_host":
                    return {"provider": "antigravity", "host": remote, "verdict": "unknown",
                            "reason": f"invalid host name: {remote}", "source": STATE, "reading_age_min": None}
                if status == "signed_out":
                    return {"provider": "antigravity", "host": remote, "verdict": "blocked",
                            "reason": f"agy signed out on {remote}", "source": path,
                            "reading_age_min": round((now - data) / 60, 1), "signed_out": True}
                if status == "ok":
                    pools = data or {}
                    aliases = remote_agy_aliases if remote_agy_aliases is not None else _per_host_agy_account_aliases(remote, now)
                    if aliases:
                        active_key = aliases[0]
                    # If the remote host's active account is exhausted or low-headroom and switching is allowed,
                    # ask the idle remote host over SSH to switch safely using the coordinator's fresh peer readings.
                    pool_r = fresh(pools.get(target_pool), now) if target_pool else None
                    remote_exhausted = bool(pool_r and _agy_pool_exhausted(pool_r, ceiling, 0.0))
                    remote_hr = max(ceiling - pool_r["pct"], 0.0) if pool_r else None
                    remote_low = (not remote_exhausted) and (remote_hr is not None) and (remote_hr < low_headroom_floor())
                    if ((bool(deferred_agy_pause) or remote_exhausted or remote_low)
                            and os.environ.get("USAGE_GATE_NO_SWITCH") != "1"
                            and os.environ.get("USAGE_GATE_SSH", SSH)):
                        peer_docs = _collect_coordinator_agy_peers(now, exclude_host=remote)
                        has_better_peer = False
                        for pdoc in peer_docs:
                            if aliases and _agy_identity_matches(
                                pdoc.get("account_subject"), pdoc.get("account_email"), pdoc.get("account_key"),
                                None, None, aliases[0],
                            ):
                                continue
                            pr = fresh((pdoc.get("pools") or {}).get(target_pool), now) if target_pool else None
                            if pr and not _agy_pool_exhausted(pr, ceiling, 0.0):
                                phr = max(ceiling - pr["pct"], 0.0)
                                if bool(deferred_agy_pause) or remote_exhausted or (remote_hr is not None and phr - remote_hr >= AGY_SWITCH_HYSTERESIS_PCT):
                                    has_better_peer = True
                                    break
                        if has_better_peer:
                            remote_live = live_workers("antigravity", host=remote)
                            if remote_live is not None and len(remote_live) == 0:
                                remote_res = fetch_remote_antigravity_switch(
                                    remote, model=model, ceiling=ceiling, role=role, now=now, peer_docs=peer_docs,
                                )
                                if remote_res and remote_res.get("verdict") == "allowed":
                                    new_key = remote_res.get("account_key")
                                    if deferred_agy_pause:
                                        def_key = str(deferred_agy_pause.get("account_key") or "").strip()
                                        if not new_key or _agy_key_matches(def_key, new_key):
                                            return paused_result(provider, deferred_agy_pause)
                                        post_p = _active_agy_pause(provider, model, now, include_runtime=False, account_key=new_key)
                                        if post_p:
                                            return paused_result(provider, post_p)
                                    _save_remote_agy_quota_from_result(remote, remote_res, target_pool, now)
                                    out = {**remote_res, "provider": "antigravity", "host": remote,
                                           "source": f"ssh:{remote} ({remote_res.get('source') or 'usage-gate'})"}
                                    return out
                    if deferred_agy_pause:
                        return paused_result(provider, deferred_agy_pause)
                else:
                    pools = antigravity_reading(now=now) or {}
            else:
                rb_fail = _agy_rollback_failed_check(now)
                if rb_fail:
                    return {
                        "provider": "antigravity",
                        "verdict": "blocked",
                        "reason": rb_fail.get("reason") or "antigravity account rollback failed",
                        "source": _agy_switch_state_path(),
                        "reading_age_min": None,
                        "rollback_failed": True,
                        "blocked_until": rb_fail["until"],
                        "blocked_until_local": local(rb_fail["until"]),
                    }
                if agy_accts is _UNSET:
                    agy_accts = orca_antigravity_accounts(now=now)
                if agy_accts:
                    switched_agy = maybe_switch_antigravity_account(
                        target_pool, ceiling=ceiling, reserve=0.0, now=now, accounts=agy_accts,
                    )
                    if isinstance(switched_agy, dict) and switched_agy.get("rollback_failed"):
                        return {
                            "provider": "antigravity",
                            "verdict": "blocked",
                            "reason": switched_agy.get("reason") or "antigravity account rollback failed",
                            "source": _agy_switch_state_path(),
                            "reading_age_min": None,
                            "rollback_failed": True,
                        }
                if deferred_agy_pause:
                    def_key = str(deferred_agy_pause.get("account_key") or "").strip()
                    if not switched_agy or _agy_key_matches(def_key, _agy_account_aliases(switched_agy)):
                        return paused_result(provider, deferred_agy_pause)
                    post_pause = _active_agy_pause(
                        provider, model, now, pool=target_pool,
                        account_key=_agy_account_aliases(switched_agy),
                    )
                    if post_pause:
                        return paused_result(provider, post_pause)
                if switched_agy:
                    pools = switched_agy["pools"]
                    active_key = switched_agy["account_key"]
                elif agy_accts:
                    pools = agy_accts["active_pools"]
                    active_key = agy_accts["active_key"]
                else:
                    pools = antigravity_reading(now=now) or {}
        else:
            pools = READERS[provider]() or {}
        now = time.time() if live_clock else now
        running, points = running_reserve(provider, per_worker, host=remote) if pools else (None, 0.0)
        result = antigravity_result(pools, ceiling, now, model=model, reserve=points, running=running, host=remote)
        if active_key:
            result["account_key"] = active_key
        if switched_agy:
            result["switched_account"] = True
        if not remote and agy_accts is not _UNSET and agy_accts and not result.get("blind"):
            combined = antigravity_combined(
                target_pool, ceiling, points, now, accounts=agy_accts, switched=switched_agy,
            )
            if combined and (combined["accounts"] > 1 or combined["unread"]):
                if os.environ.get("USAGE_GATE_NO_SWITCH") == "1" or result.get("verdict") == "blocked":
                    result["combined_headroom"] = combined["headroom"]
                    result["accounts"] = combined["accounts"]
                    result["unread"] = combined["unread"]
                else:
                    result["active_headroom"] = result["headroom"]
                    result.update(combined)
        return result
    today = datetime.fromtimestamp(now).strftime("%Y-%m-%d")
    midnight = local_midnight(now)
    path = f"{STATE}/{provider}.json"
    try:
        state = json.load(open(path))
    except (OSError, ValueError):
        state = None
    reader = READERS.get(provider)
    switched = claude_switch(ceiling, now=now) if provider == "claude" else None
    if deferred_pause:
        switched_org = switched.get("org_uuid") if isinstance(switched, dict) else None
        def_org = deferred_pause.get("org_uuid")
        def_org = def_org.strip() if isinstance(def_org, str) and def_org.strip() else None
        if not switched or not switched_org or (def_org and switched_org == def_org):
            return paused_result(provider, deferred_pause)
        post_pause = active_pause(provider, model, now,
                                  include_untagged_local_claude=False,
                                  org_uuid=switched_org)
        if post_pause:
            return paused_result(provider, post_pause)
    try:
        raw = switched if switched is not None else (reader() if reader else None)
    except Exception:
        raw = None
    now = time.time() if live_clock else now
    previous = raw
    reading = fresh(raw, now)
    source = (raw or {}).get("source") or reading_source(provider)
    failure = "no fresh provider reading"
    if not reading and reader and not (isinstance(switched, dict) and switched.get("stale")):
        try:
            raw = refresh_reading(provider)
            source = (raw or {}).get("source", reading_source(provider, refresh=True))
            now = time.time() if live_clock else now
            reading = fresh(raw, now)
            failure = "refresh returned no fresh valid usage reading"
        except Exception as exc:
            source = reading_source(provider, refresh=True)
            failure = "refresh failed: " + type(exc).__name__
    # Do not print exception text: provider responses can contain credentials.
    expected_org = None
    require_org = False
    if provider == "claude":
        expected_org = (previous or {}).get("org_uuid")
        if not expected_org and claude_accts is not _UNSET and claude_accts:
            expected_org = claude_accts.get("active_org_uuid")
            if claude_accts.get("active_id"):
                require_org = True
        if not expected_org:
            _, ctx_org, ctx_managed = _resolve_claude_profile_context()
            expected_org = ctx_org
            require_org = require_org or ctx_managed
        elif isinstance(previous, dict) and previous.get("stale"):
            require_org = True
        post_org = (reading or {}).get("org_uuid") or expected_org
        if post_org:
            post_pause = _active_org_pause(provider, model, now, post_org)
            if post_pause:
                return paused_result(provider, post_pause)
    carried, carried_age, carried_ok = (None, None, False)
    if reading:
        save_last_good(provider, reading)
    elif reader:
        if provider == "claude":
            carried, carried_age, carried_ok = last_good(
                provider, now, ceiling, org_uuid=expected_org, allow_untagged=not require_org,
            )
        else:
            carried, carried_age, carried_ok = last_good(provider, now, ceiling)
    basis = reading or (carried if carried_ok else None)
    running, points = running_reserve(provider, per_worker) if basis else (None, 0.0)
    reserve = round(points, 1)
    day_start = None
    if reading and ((state or {}).get("date") != today or (state or {}).get("v") != STATE_VERSION):
        day_start = start_of_day(reading, provider, midnight)
    if cap is None:
        # Owner approved cap: STATE/<provider>.cap-override.json {"date": "YYYY-MM-DD", "cap": N}
        # for one day, or {"until": <epoch>, "cap": N} for a window (owner 2026-10-13).
        try:
            o = json.load(open(f"{STATE}/{provider}.cap-override.json"))
            if o.get("date") == today or ("until" in o and now < float(o["until"])):
                cap = float(o["cap"])
        except (OSError, ValueError, KeyError, TypeError):
            pass
    verdict, detail, new = decide(basis, state, today, now, cap, ceiling, reserve, day_start, auto,
                                  daily_cap=provider != "claude")
    if new is not state and new:
        os.makedirs(STATE, exist_ok=True)
        json.dump(new, open(path, "w"))
    detail["source"] = source
    t = epoch((raw or previous or {}).get("observed_at"))
    if not reading and previous:
        detail["last_reading_source"] = reading_source(provider)
    detail["reading_age_min"] = round((now - t) / 60, 1) if t is not None else None
    if not basis:
        detail["reason"] = ("no reliable Cursor included-usage reading; read the Cursor dashboard"
                            if provider == "cursor" else failure)
        if carried:
            detail["last_good_pct"] = carried["pct"]
            detail["headroom"] = round(max(ceiling - carried["pct"], 0.0), 1)
            detail["reason"] += (f"; last good reading {carried_age:g}m old, "
                                 f"{ceiling - carried['pct']:g} points under the ceiling")
    if not reading and carried_ok:
        stale = f"no fresh reading: using the last good one from {carried_age:g}m ago"
        detail["note"] = "; ".join(filter(None, (stale, detail.get("note"))))
        detail["carried"] = True
    if basis:
        t = epoch(basis.get("observed_at"))
        detail["reading_age_min"] = (round((now - t) / 60, 1) if carried_ok else round((now - t) / 60)) if t is not None else None
        detail["running"] = running
        detail["headroom"] = round(max(ceiling - basis["pct"] - reserve, 0.0), 1)
        combined = claude_combined(ceiling, reserve, now) if provider == "claude" else None
        if combined:
            detail.update(combined)
        detail["resets_local"] = local(detail.get("resets_at"))
        if verdict == "blocked":
            until = blocked_until(detail, now)
            detail["blocked_until"], detail["blocked_until_local"] = until, local(until)
    result = {"provider": provider, "verdict": verdict, **detail}
    if provider == "claude":
        if claude_accts is not _UNSET and claude_accts and claude_accts.get("active_id"):
            org_uuid = (reading or {}).get("org_uuid") or (previous or {}).get("org_uuid") or claude_accts.get("active_org_uuid")
        elif require_org:
            org_uuid = (reading or {}).get("org_uuid") or (previous or {}).get("org_uuid") or expected_org
        else:
            org_uuid = (reading or {}).get("org_uuid") or (previous or {}).get("org_uuid") or expected_org or read_claude_json().get("org_uuid")
        if org_uuid:  # also without a reading: the coordinator needs it to find a same-org peer
            result["org_uuid"] = org_uuid
        if org_uuid and org_uuid in claude_cooldowns:
            return _claude_pool_block_result(org_uuid, claude_cooldowns[org_uuid])
        if org_uuid and reading and result["verdict"] == "allowed":
            peer_block = _fresher_peer_pool_block(
                org_uuid, epoch(reading.get("observed_at")), ceiling, reserve, now, exclude_local=True,
            )
            if peer_block:
                return peer_block
        if org_uuid and result["verdict"] == "blocked":
            result["pool_blocked"] = True
            if result.get("reason") == "weekly ceiling":
                until_lbl = result.get("blocked_until_local")
                result["reason"] = (
                    f"subscription pool {org_uuid} above ceiling "
                    f"({basis['pct']:g}% + {reserve:g}% >= {ceiling:g}%)"
                    + (f" until {until_lbl}" if until_lbl else "")
                )
        if not basis and READERS.get("claude") is claude_reading:
            _, local_cache_err = _read_claude_cache_file(os.path.join(STATE, "claude-rate-limits.json"))
            if local_cache_err:
                result["reason"] = f"{result.get('reason') or 'no reading'}; claude-rate-limits.json: {local_cache_err}"
        mismatch_hint = reading and _check_org_mismatch(result.get("resets_at"), org_uuid, now, exclude_local=True)
        if mismatch_hint:
            result["account_mismatch"] = True
            result["account_mismatch_hint"] = mismatch_hint
    measured = (reading or {}).get("models")
    unmeasured = (provider == "cursor" and model and result["verdict"] == "allowed"
                  and (model not in CURSOR_MODELS or (measured is not None and model not in measured)))
    if unmeasured:
        result = {"provider": "cursor", "verdict": "unknown",
                  "reason": ("Cursor included usage does not measure model "
                             + model + "; read the Cursor dashboard"),
                  "source": result.get("source"), "reading_age_min": result.get("reading_age_min")}
    return result


def grok_result(host=None, max_live=None):
    """Grok gate: under max_live (a preset max_per_host, else GROK_MAX_LIVE) live grok workers on the host (this host
    unless another is named), read from Orca worker state."""
    max_live = GROK_MAX_LIVE if max_live is None else max_live
    remote = remote_host(host)
    live = live_workers("grok", remote) if remote else live_workers("grok")
    running = None if live is None else len(live)
    until = grok_blocked_until(time.time())
    if until:
        return {"provider": "grok", "source": GROK_BLOCK_FILE, "reading_age_min": 0, "verdict": "blocked",
                "running": running,
                "reason": ("weekly limit (screen: You hit your weekly limit)" if grok_block_reason() == "weekly"
                           else "usage balance exhausted (402)"),
                "resets_at": until, "resets_local": local(until),
                "blocked_until": until, "blocked_until_local": local(until)}
    block_err = _grok_block_error()
    if block_err:
        return {"provider": "grok", "source": GROK_BLOCK_FILE, "reading_age_min": None,
                "verdict": "unknown", "running": running, "reason": block_err}
    result = {"provider": "grok", "source": f"Orca worker state: live grok workers on {remote or 'this host'}",
              "reading_age_min": 0 if live is not None else None}
    if live is None:
        return {**result, "verdict": "unknown", "reason": "cannot read Orca worker state"}
    result.update(verdict="allowed", running=len(live))
    if len(live) >= max_live:
        result.update(verdict="blocked", reason=f"{max_live} live grok workers per host")
    return result


def _grok_host_status(host=None):
    """Short note when the fleet pull config is unreadable/malformed or excludes the target host from grok_hosts."""
    path = fleet_pull_path()
    try:
        with open(path) as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return None
    except (OSError, ValueError):
        return "fleet pull config unreadable or malformed"
    if not isinstance(data, dict):
        return "fleet pull config unreadable or malformed"
    if "grok_hosts" not in data or data["grok_hosts"] is None:
        return None
    hosts = data["grok_hosts"]
    if not isinstance(hosts, list):
        return "fleet pull config grok_hosts is not a list"
    listed = {str(h).lower() for h in hosts}
    if not listed:
        return "grok_hosts is empty"
    target = (remote_host(host) or this_host()).lower()
    if target not in listed:
        return f"{target} not in grok_hosts"
    return None


def _annotate_grok_show(row, host=None):
    """Add grok_hosts and fleet pull config status to a grok show row without changing check or pick verdicts."""
    status = _grok_host_status(host)
    if not status:
        return row
    updated = dict(row)
    if updated.get("verdict") == "allowed":
        updated["note"] = "; ".join(filter(None, (updated.get("note"), status)))
    else:
        updated["reason"] = "; ".join(filter(None, (updated.get("reason"), status)))
    return updated


def fleet_pull_path():
    """The one file worker-startup.sh checks a remote start against (resolve_fleet_pull_config), so pick,
    placement and start agree."""
    state = os.environ.get("AGENT_STATE_DIR") or HOME + "/agent-state"
    path = os.environ.get("FLEET_PULL_CONFIG")
    if not path and os.path.isfile(os.path.join(state, "fleet-pull.json")):
        path = os.path.join(state, "fleet-pull.json")
    if not path:
        try:
            with open(os.path.join(state, "fleet-config.json")) as handle:
                data = json.load(handle)
            if "repos" in data or "hosts" in data:
                path = os.path.join(state, "fleet-config.json")
        except (OSError, ValueError, TypeError):
            pass
    return path or os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-pull.config.json")


def grok_hosts():
    """Lowercase grok_hosts, or None when the key is absent or the file is unreadable."""
    try:
        with open(fleet_pull_path()) as handle:
            hosts = json.load(handle).get("grok_hosts")
    except (OSError, ValueError, AttributeError):
        return None
    return {str(host).lower() for host in hosts} if isinstance(hosts, list) else None


VERIFIER_ROLES = ("reviewer", "qa-sdet")
REVIEWER_STRONG_ROLE = "reviewer_strong"
REVIEWER_LIGHT_ROLE = "reviewer_light"
# Built-in chain for docs-only, tier 0, and non-protected size:S PRs (#2750; Grok omitted #3055; Claude first #3106).
REVIEWER_LIGHT_CHAIN = (
    {"provider": "claude", "model": "haiku"},
    {"provider": "antigravity", "model": "gemini-helium-high"},
)


def this_host():
    return socket.gethostname().split(".")[0].lower()


def grok_verifier_row(row, hosts):
    """The Grok gate row for a verifier pick: also blocked when no target host has the Grok CLI (ADR 0003)."""
    listed = grok_hosts()
    if listed is None or (listed & {h.lower() for h in hosts} if hosts else listed):
        return row
    return {**row, "verdict": "blocked", "reason": "target host not in grok_hosts"}


def grok_cli_here():
    """pr-review.sh runs a Grok reviewer on this host, so the grok CLI must be on PATH (#2539)."""
    return shutil.which("grok") is not None


def table(rows):
    head = ("provider", "verdict", "week%", "today%", "cap%", "reserve%", "running", "reading", "source", "week resets", "next start")
    out = []
    for r in rows:
        name = "cursor included" if r["provider"] == "cursor" else r["provider"]
        if r["verdict"] == "unknown" or r.get("blind"):
            note = "not gated" if r["provider"] in NOT_GATED else r.get("reason", "no reading")
            running = "-" if r.get("running") is None else str(r["running"])
            out.append((name, "allowed (no reading)" if r.get("blind") else "unknown", "-", "-", "-", "-", running, ("age unknown" if r.get("reading_age_min") is None else f"{r['reading_age_min']}m ago") + ": " + note, r.get("source", "unknown"), "-", "-"))
            continue
        age = r.get("reading_age_min")
        out.append((name, r["verdict"], f"{r['weekly_used']:g}" if "weekly_used" in r else "-",
                    *(f"{r[k]:g}" if k in r else "?" for k in ("today_used", "cap", "reserve")),
                    "?" if r.get("running") is None else str(r["running"]),
                    "?" if age is None else f"{age}m ago", r.get("source", "unknown"), r.get("resets_local", "-"),
                    f"{r.get('blocked_until_local', 'when a worker ends')} ({r['reason']})" if r["verdict"] == "blocked" else r.get("note", "now")))
    widths = [max(len(str(x[i])) for x in [head] + out) for i in range(len(head))]
    lines = ["  ".join(str(c).ljust(w) for c, w in zip(row, widths)).rstrip() for row in [head] + out]
    lines.append("cap% blocks automatic starts only (fleet-watch), never claude; other starts get a pacing note. "
                 "The ceiling plus reserve% blocks every start.")
    for r in rows:
        if str(r["provider"]).startswith("antigravity/") and "pace" in r:
            lines.append(f"pace of {r['provider']}: {r['pace']:g} pts/day to the pool reset ({r['resets_local']})")
        if "accounts" in r:
            prov_label = "claude" if r["provider"] == "claude" else r["provider"]
            lines.append(f"{prov_label} combined headroom: {r['headroom']:g} points across {r['accounts']} accounts, "
                         f"{r['pace']:g} pts/day to the weekly resets")
            for account in r.get("unread") or []:
                lines.append(f"{prov_label} account {str(account)[:8]}: not read yet")
    now = time.time()
    ordered = sorted(rows, key=lambda r: pace(r, now) if pace(r, now) is not None else -float("inf"),
                     reverse=True)
    order = []
    for row in ordered:
        score = pace(row, now)
        if score is not None:
            note = f"{score:.1f} pts/day"
        elif row["provider"] in NOT_GATED:
            note = "not gated"
        elif row["provider"] == "grok" and row.get("verdict") == "allowed":
            running = "?" if row.get("running") is None else f"{row['running']} running"
            note = f"allowed ({running}" + (f"; {row['note']}" if row.get("note") else "") + ")"
        else:
            note = row.get("reason", "unknown")
        if note == "no reading":
            note = "unknown"
        order.append(f"{row['provider']} {note}")
    lines.append("pick order now: " + ", ".join(order))
    return "\n".join(lines)


def headroom(row):
    """Remaining real weekly/cycle headroom; daily pacing never ranks out a provider."""
    if row.get("verdict") == "unknown" or "weekly_used" not in row:
        return None, None
    if "accounts" in row:
        return row["headroom"], row["headroom"] / (row["ceiling"] * row["accounts"]) if row["ceiling"] > 0 else 0.0
    room = max(row["ceiling"] - row["weekly_used"] - row.get("reserve", 0), 0.0)
    return room, room / row["ceiling"] if row["ceiling"] > 0 else 0.0


def pace(row, now):
    """Headroom points per day left until the provider's reset: quota about to reset is spent first."""
    room = headroom(row)[0]
    if room is None:
        return None
    if "accounts" in row:
        return row["pace"]
    resets = row.get("resets_at")
    days = max((float(resets) - now) / 86400, MIN_DAYS) if resets else 7.0
    return room / days


def link_presets():
    """Keep ~/.orca/presets.json a link to dotfiles, so a worker start never reads a drifted copy."""
    src, dest = HOME + "/dotfiles/.orca/presets.json", HOME + "/.orca/presets.json"
    if "USAGE_GATE_PRESETS" in os.environ or not os.path.exists(src):
        return
    if os.path.islink(dest) and os.readlink(dest) == src:
        return
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    if os.path.isfile(dest):
        shutil.copy2(dest, dest + ".bak-" + datetime.now().strftime("%Y%m%d%H%M%S"))
    tmp = dest + ".tmp-" + str(os.getpid())
    os.symlink(src, tmp)
    os.replace(tmp, dest)


def project_presets_path(cwd=None):
    env_path = os.environ.get("USAGE_GATE_PROJECT_PRESETS")
    if env_path is not None:
        return env_path if env_path and os.path.isfile(env_path) else None
    try:
        cur = os.path.abspath(cwd or os.getcwd())
    except OSError:
        return None
    while True:
        candidate = os.path.join(cur, ".orca", "presets.project.json")
        if os.path.isfile(candidate):
            return candidate
        if os.path.exists(os.path.join(cur, ".git")):
            return None
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def _merge_role_entry(base_entry, override_entry):
    if not isinstance(override_entry, dict):
        return override_entry
    base = dict(base_entry) if isinstance(base_entry, dict) else {}
    merged = {**base, **override_entry}
    if "chain" not in override_entry and "provider" in override_entry and "model" in override_entry:
        pin_item = {k: override_entry[k] for k in ("provider", "model", "effort") if k in override_entry}
        existing_chain = [c for c in base.get("chain", []) if isinstance(c, dict) and c != pin_item]
        merged["chain"] = [pin_item] + existing_chain
        merged.setdefault("pin", True)
    return merged


def load_presets(cwd=None):
    path = os.environ.get("USAGE_GATE_PRESETS", HOME + "/.orca/presets.json")
    with open(path) as f:
        presets = json.load(f)
    base_roles = presets.get("roles")
    if isinstance(base_roles, dict) and SALES_ROLE in base_roles:
        defaults = {UX_UAT_ROLE: dict(base_roles[SALES_ROLE]),
                    MUGGLE_ROLE: {"tier": "strong", "chain": [dict(entry) for entry in MUGGLE_CHAIN]}}
        presets = {**presets, "roles": {**defaults, **base_roles}}
    proj_path = project_presets_path(cwd=cwd)
    if proj_path:
        with open(proj_path) as f:
            proj = json.load(f)
        if isinstance(proj, dict):
            merged_roles = dict(presets.get("roles", {}))
            proj_roles = proj.get("roles") if isinstance(proj.get("roles"), dict) else {
                k: v for k, v in proj.items() if isinstance(v, dict) and k not in ("tiers",)
            }
            for rname, rval in proj_roles.items():
                merged_roles[rname] = _merge_role_entry(merged_roles.get(rname), rval)
            presets = {**presets, **{k: v for k, v in proj.items() if k != "roles"}, "roles": merged_roles}
    return presets


def role_chain(role):
    presets = load_presets()
    roles = presets.get("roles", {})
    if role == "reviewer" and "reviewer" not in roles:
        role = "qa-sdet"
    if role == "light" and role not in roles and "fullstack-dev-small" in roles:
        role = "fullstack-dev-small"
    if role == "fullstack-dev-medium" and role not in roles and "fullstack-dev" in roles:
        role = "fullstack-dev"
    if role == REVIEWER_LIGHT_ROLE and role not in roles:
        return list(REVIEWER_LIGHT_CHAIN), False
    entry = roles.get(role, {})
    if "chain" in entry:
        return entry["chain"], entry.get("pin", False)
    # Unknown roles use workhorse models from this file, never hardcoded ids.
    tier = entry.get("tier", "workhorse")
    models = {p: [m] for p, m in presets.get("tiers", {}).get(tier, {}).items()}
    seen = set()
    for r in presets.get("roles", {}).values():
        if r.get("tier") == tier:
            for candidate in r.get("chain", []):
                key = (candidate["provider"], family(candidate))
                if key not in seen:
                    seen.add(key)
                    models.setdefault(candidate["provider"], []).append(candidate)
    chain = []
    for provider in presets.get("default_chain", []):
        if isinstance(provider, dict):
            chain.append(provider)
        elif provider in models:
            chain.extend({**m, "provider": provider} for m in models[provider])
        else:
            raise ValueError(f"no {tier} model for {provider} in presets")
    return chain, entry.get("pin", False)


def is_builder_role(role):
    """Implementation and light units: their chain is forced to the provider priority order."""
    if role in ("fullstack-dev", STRONG_TIER_ROLE, SENSITIVE_ROLE):
        return True
    presets = load_presets()
    roles = presets.get("roles", {})
    lookup = "qa-sdet" if role == "reviewer" and "reviewer" not in roles else role
    entry = roles.get(lookup, {})
    return isinstance(entry, dict) and entry.get("tier") == "light"


def gemini_first_model(role, sensitive=False):
    """Target Antigravity Gemini model for Gemini-first builder/work roles, or None for other roles."""
    if role in GEMINI_NEON_FIRST_ROLES or (sensitive and role == "fullstack-dev"):
        return "gemini-4-neon-high"
    if role in GEMINI_HELIUM_FIRST_ROLES or is_builder_role(role):
        return "gemini-helium-high"
    return None


def grok_entry(chain):
    """The chain's grok-4.7 entry, or the one the gate always offers."""
    found = [entry for entry in chain if entry.get("provider") == "grok" and entry.get("model") == GROK_MODEL]
    return found[0] if found else {"provider": "grok", "model": GROK_MODEL}


def order_builder_chain(chain, sensitive=False, bounded=False, grok_last=False, gemini_model=None,
                        promote_helium=False):
    """Antigravity Gemini first, then Claude (owner 2026-12-27, #3106; owner 2026-12-26, #3055:
    Grok omitted from automatic builder routing). Antigravity's Claude pool stays strictly last
    when present. When promote_helium is True and gemini_model is gemini-4-neon-high (strong/sensitive/support-csm
    presets that still list gemini-helium-high), that entry is promoted to gemini-4-neon-high.
    SALES_ROLES leave promote_helium False so downgraded presets are still rejected with exit 4."""
    target_gemini = gemini_model or ("gemini-4-neon-high" if sensitive else None)
    agy_gemini = []
    for entry in chain:
        if entry.get("provider") == "antigravity" and not is_agy_claude(entry):
            if promote_helium and target_gemini == "gemini-4-neon-high" and entry.get("model") == "gemini-helium-high":
                agy_gemini.append({**entry, "model": "gemini-4-neon-high"})
            else:
                agy_gemini.append(entry)
    claude = [entry for entry in chain if entry.get("provider") == "claude"]
    agy_claude = [entry for entry in chain if is_agy_claude(entry)]
    return [*agy_gemini, *claude, *agy_claude]


_CLAUDE_MODELS = ("fable", "opus", "sonnet", "haiku")


def claude_model(name):
    """fable, opus, sonnet or haiku when the id names it (claude-fable-5-2-high is fable), else None.
    The one matcher for avoid and skip compares: two ids are the same Claude model when both map to the same word."""
    lowered = (name or "").lower() if isinstance(name, str) else ""
    return next((word for word in _CLAUDE_MODELS if word in lowered), None)


def same_claude_model(left, right):
    word = claude_model(left)
    return word is not None and word == claude_model(right)


_GEMINI_MODELS = ("neon", "helium", "flash", "pro")


def gemini_model(name):
    """neon, helium, flash or pro when a Gemini model id names it, else None."""
    lowered = (name or "").lower() if isinstance(name, str) else ""
    tokens = set(re.split(r"[^a-z0-9]+", lowered))
    return next((word for word in _GEMINI_MODELS if word in tokens), None)


def same_gemini_model(left, right):
    word = gemini_model(left)
    if word is not None and word == gemini_model(right):
        return True
    if not isinstance(left, str) or not isinstance(right, str):
        return False
    lkey = re.sub(r"[^a-z0-9]+", "-", left.strip().lower()).strip("-")
    rkey = re.sub(r"[^a-z0-9]+", "-", right.strip().lower()).strip("-")
    return bool(lkey) and lkey == rkey


def family(entry):
    """One model-family map. ship.sh and fleet-watch call model_family, which uses this."""
    provider, model = entry["provider"], entry["model"]
    if model.startswith(("claude-", "sonnet", "opus", "fable")) or provider == "claude":
        return "claude"
    if model.startswith("gpt-"):
        return "gpt"
    if model.startswith("composer"):
        return "composer"
    if model.startswith("grok"):
        return "grok"
    if model.startswith("gemini-"):
        return "gemini"
    return None


def model_family(agent, model):
    if not isinstance(agent, str) or not isinstance(model, str) or not agent or not model:
        return None
    return family({"provider": agent, "model": model})


def _order_architect_chain(chain, strong=False):
    """Routine architect-pm walks Antigravity Gemini first, then Claude Opus, never Fable (#3216).
    With --tier strong, architect-pm walks Claude Opus first, then Antigravity Gemini, never Fable."""
    cleaned = [entry for entry in chain
               if not (entry.get("provider") == "claude" and claude_model(entry.get("model")) == "fable")]
    agy_gemini = [entry for entry in cleaned if entry.get("provider") == "antigravity" and not is_agy_claude(entry)]
    claude = [entry for entry in cleaned if entry.get("provider") == "claude"]
    other = [entry for entry in cleaned if entry not in agy_gemini and entry not in claude]
    return [*claude, *agy_gemini, *other] if strong else [*agy_gemini, *claude, *other]


def _order_verifier_claude(chain, prefer_fable=False):
    """Order Claude entries in qa-sdet and reviewer_strong: Opus ahead of Fable by default,
    Fable ahead of Opus only on explicit --sensitive escalation (#3216)."""
    claude_entries = [entry for entry in chain if entry.get("provider") == "claude"]
    if len(claude_entries) < 2:
        return chain
    target = "fable" if prefer_fable else "opus"
    ordered_claude = sorted(claude_entries, key=lambda e: 0 if claude_model(e.get("model")) == target else 1)
    it = iter(ordered_claude)
    return [next(it) if entry.get("provider") == "claude" else entry for entry in chain]


_CLAUDE_FALLBACK = (
    {"provider": "claude", "model": "opus", "effort": "high"},
    {"provider": "claude", "model": "fable", "effort": "high"},
    {"provider": "claude", "model": "sonnet", "effort": "medium"},
)
_GEMINI_FALLBACK = (
    {"provider": "antigravity", "model": "gemini-4-neon-high"},
    {"provider": "antigravity", "model": "gemini-helium-high"},
)
GEMINI_FALLBACK_ROLES = ("qa-sdet", "reviewer", REVIEWER_LIGHT_ROLE, REVIEWER_STRONG_ROLE)


def _verifiers_blocked(chain, families, rows):
    """True when the chain has a verifier family and every such entry is quota-blocked."""
    saw = False
    for entry in chain:
        if family(entry) not in families:
            continue
        saw = True
        if rows[(entry["provider"], _gated_model(entry))]["verdict"] != "blocked":
            return False
    return saw


def _mark_claude_fallback(candidates, chain, rows, avoid_model=None, skip_model=None, failed=(), eval_row=None):
    """When no other family has quota, offer Opus, Fable and Sonnet and select the first allowed one."""
    base = next((candidate for candidate in candidates
                 if candidate["provider"] == "claude" and candidate["verdict"] == "allowed"), None)
    if base is None:
        base = next((candidate for candidate in candidates if family(candidate) == "claude"), None)
    if base is None:
        return None
    has_allowed = any(
        family(entry) == "claude" and rows[(entry["provider"], _gated_model(entry))]["verdict"] == "allowed"
        for entry in chain
    )
    has_model_pause = any(
        entry["provider"] == "claude"
        and rows[(entry["provider"], _gated_model(entry))].get("paused")
        and rows[(entry["provider"], _gated_model(entry))].get("model") is not None
        for entry in chain
    )
    if not has_allowed and not has_model_pause:
        return None
    present = {(candidate["provider"], candidate["model"]) for candidate in candidates}
    for extra in _CLAUDE_FALLBACK:
        pair = (extra["provider"], extra["model"])
        if (same_claude_model(extra["model"], avoid_model) or same_claude_model(extra["model"], skip_model)
                or is_failed(extra, failed)):
            continue
        extra_key = (extra["provider"], _gated_model(extra))
        if extra_key in rows:
            extra_row = rows[extra_key]
        elif eval_row is not None:
            extra_row = eval_row(extra)
            rows[extra_key] = extra_row
        else:
            extra_row = None
        if extra_row is not None and extra_row["verdict"] != "allowed":
            continue
        if pair in present:
            for candidate in candidates:
                if (candidate["provider"], candidate["model"]) == pair and candidate["verdict"] == "allowed":
                    candidate["same_family_fallback"] = True
            continue
        extra_fields = {}
        if extra_row is not None and base["verdict"] != "allowed":
            room, fraction = headroom(extra_row)
            extra_fields = {
                "verdict": extra_row["verdict"],
                "headroom": room,
                "headroom_fraction": fraction,
                "headroom_per_day": pace(extra_row, time.time()),
                "reason": extra_row.get("reason"),
                "reading_age_min": extra_row.get("reading_age_min"),
                "last_headroom": extra_row.get("headroom"),
            }
        candidates.append({
            **base,
            **extra_fields,
            **extra,
            "excluded_family": True,
            "eligible": False,
            "same_family_fallback": True,
            "failed": False,
            "cli_args": cli_args({**base, **extra}),
        })
    for candidate in candidates:
        if (candidate.get("same_family_fallback") and candidate["verdict"] == "allowed"
                and not same_claude_model(candidate["model"], avoid_model)
                and not same_claude_model(candidate["model"], skip_model) and not is_failed(candidate, failed)):
            return candidate
    return None


def _mark_gemini_fallback(candidates, chain, rows, avoid_model=None, skip_model=None, failed=(), eval_row=None,
                          avoid_provider=None):
    """When no other family has quota and avoid_model is named, offer the other Gemini model."""
    if not avoid_model or avoid_provider == "antigravity":
        return None
    base = next((candidate for candidate in candidates
                 if candidate["provider"] == "antigravity" and family(candidate) == "gemini"
                 and candidate["verdict"] == "allowed"), None)
    if base is None:
        base = next((candidate for candidate in candidates
                     if candidate["provider"] == "antigravity" and family(candidate) == "gemini"), None)
    if base is None:
        return None
    has_allowed = any(
        entry["provider"] == "antigravity" and family(entry) == "gemini"
        and rows[(entry["provider"], _gated_model(entry))]["verdict"] == "allowed"
        for entry in chain
    )
    if not has_allowed:
        return None
    present = {(candidate["provider"], candidate["model"]) for candidate in candidates}
    for extra in _GEMINI_FALLBACK:
        pair = (extra["provider"], extra["model"])
        if (same_gemini_model(extra["model"], avoid_model) or same_gemini_model(extra["model"], skip_model)
                or is_failed(extra, failed)):
            continue
        extra_key = (extra["provider"], _gated_model(extra))
        if extra_key in rows:
            extra_row = rows[extra_key]
        elif eval_row is not None:
            extra_row = eval_row(extra)
            rows[extra_key] = extra_row
        else:
            extra_row = None
        if extra_row is not None and extra_row["verdict"] != "allowed":
            continue
        if pair in present:
            for candidate in candidates:
                if (candidate["provider"], candidate["model"]) == pair and candidate["verdict"] == "allowed":
                    candidate["same_family_fallback"] = True
            continue
        extra_fields = {}
        if extra_row is not None and base["verdict"] != "allowed":
            room, fraction = headroom(extra_row)
            extra_fields = {
                "verdict": extra_row["verdict"],
                "headroom": room,
                "headroom_fraction": fraction,
                "headroom_per_day": pace(extra_row, time.time()),
                "reason": extra_row.get("reason"),
                "reading_age_min": extra_row.get("reading_age_min"),
                "last_headroom": extra_row.get("headroom"),
            }
        candidates.append({
            **base,
            **extra_fields,
            **extra,
            "excluded_family": True,
            "eligible": False,
            "same_family_fallback": True,
            "failed": False,
            "cli_args": cli_args({**base, **extra}),
        })
    for candidate in candidates:
        if (candidate.get("same_family_fallback") and candidate["provider"] == "antigravity"
                and family(candidate) == "gemini" and candidate["verdict"] == "allowed"
                and not same_gemini_model(candidate["model"], avoid_model)
                and not same_gemini_model(candidate["model"], skip_model)
                and not is_failed(candidate, failed)):
            return candidate
    return None


def is_failed(entry, failed):
    """True when --failed named this exact provider:model pair (a Claude id matches its short name)."""
    return any(entry["provider"] == provider and (entry["model"] == model or (
        provider == "claude" and same_claude_model(entry["model"], model))) for provider, model in failed)


def cli_args(entry):
    """The model and effort flags the provider's own CLI takes (pr-review.sh): Claude takes --effort; Grok takes -m;
    Antigravity takes --model, and its effort lives in its model id."""
    if entry["provider"] == "grok":
        return ["-m", entry["model"]]
    args = ["--model", entry["model"]]
    if entry["provider"] == "claude" and entry.get("effort"):
        args += ["--effort", entry["effort"]]
    return args


def failed_pair(value):
    """argparse type for --failed provider:model."""
    provider, sep, model = value.partition(":")
    if not sep or not provider.strip() or not model.strip():
        raise argparse.ArgumentTypeError(f"expected provider:model (for example claude:fable), got {value!r}")
    return provider.strip(), model.strip()


def is_agy_claude(entry):
    """True for Antigravity's Claude pool, which is strictly last resort after non-Claude agy, Claude CLI, and Grok."""
    return entry["provider"] == "antigravity" and family(entry) == "claude"


def _gated_model(entry):
    """Antigravity readings are per model; Claude models can carry model-scoped pauses; other providers share one pool."""
    if entry["provider"] == "antigravity":
        return entry["model"]
    if entry["provider"] == "claude":
        return claude_model(entry["model"]) or entry["model"]
    return None


def pick(role, avoid, cap, ceiling, per_worker, avoid_provider=None, auto=False, tier=None, hosts=(), sensitive=False, avoid_model=None,
         bounded=False, no_ui=False, skip_model=None, failed=()):
    reported = role
    target = hosts[0] if len(hosts) == 1 else None  # one named host: its grok slot, not this host's (#2136)
    if tier == "strong" and role == "architect-pm":
        pass  # architect-pm --tier strong walks Claude Opus high first, then Antigravity Neon high, never Fable (#3216)
    elif tier == "strong":
        role = STRONG_TIER_ROLE  # size:L wins over --sensitive (owner 2026-12-13, #2509)
    elif sensitive and role == "fullstack-dev" and SENSITIVE_ROLE in load_presets().get("roles", {}):
        role = SENSITIVE_ROLE  # Antigravity Neon high, then Claude Opus high, never Grok (owner 2026-12-27, #3106)
    chain, _pinned = role_chain(role)
    builder = is_builder_role(role)
    if tier == "medium" and builder and role not in (SENSITIVE_ROLE, *SALES_ROLES):
        # size:M on Claude takes Opus, then Sonnet when Opus has no quota (owner 2026-12-12, #2499); other providers keep their entry
        chain = [piece for entry in chain for piece in
                 ([{**entry, "model": "opus", "effort": "medium"}, {**entry, "model": "sonnet", "effort": "medium"}]
                  if entry["provider"] == "claude" else [entry])]
    verifiers = {"qa-sdet": VERIFIERS, "reviewer": REVIEWERS, REVIEWER_LIGHT_ROLE: REVIEWERS}.get(role, {}).get(avoid)
    sensitive = sensitive or role in (STRONG_TIER_ROLE, SENSITIVE_ROLE)
    bounded = bounded and builder and not sensitive
    no_ui = no_ui and role in VERIFIER_ROLES and not builder
    gemini_first = gemini_first_model(role, sensitive=sensitive)
    if builder or gemini_first is not None:
        promote_helium = role in (STRONG_TIER_ROLE, SENSITIVE_ROLE, "support-csm") or (sensitive and role == "fullstack-dev")
        chain = order_builder_chain(chain, sensitive=sensitive, bounded=bounded, grok_last=False,
                                    gemini_model=gemini_first, promote_helium=promote_helium)
    elif role == "architect-pm":
        chain = _order_architect_chain(chain, strong=(tier == "strong"))
    elif role in ("qa-sdet", REVIEWER_STRONG_ROLE):
        chain = _order_verifier_claude(chain, prefer_fable=sensitive)
    if role == REVIEWER_STRONG_ROLE and avoid == "gemini":
        # Append Strong Antigravity Claude after direct Claude so it is used only as last resort
        # when direct Claude CLI is unavailable (#2750, #2790, #3055).
        chain = [*chain, *(entry for entry in AGY_CLAUDE_STRONG_VERIFIERS if entry not in chain)]
    elif verifiers is not None and avoid == "gemini":
        chain = [*chain, *(entry for entry in AGY_CLAUDE_VERIFIERS if entry not in chain)]
    # Owner 2026-12-26 (#3055): omit Grok (and retired Cursor) from automatic pick chains by default.
    chain = [entry for entry in chain
             if entry["provider"] not in ("cursor", "grok")]
    if role in SALES_ROLES:  # last, so no flag or preset tier brings a weaker model back (#2672, #2794)
        models, claude = (MUGGLE_MODELS, "Opus medium") if role == MUGGLE_ROLE else (SALES_MODELS, "Opus high")
        chain = [e for e in chain if (e["provider"], e["model"], e.get("effort")) in models]
        if not chain:
            raise ValueError(f"{role} presets name neither Claude {claude} nor Antigravity Neon high")
    rows = {}
    for entry in chain:
        key = (entry["provider"], _gated_model(entry))
        if key not in rows:
            rows[key] = run(entry["provider"], cap, ceiling, per_worker=per_worker, model=key[1], auto=auto,
                            role=reported, **({"host": target} if target and entry["provider"] in ("grok", "claude", "antigravity") else {}),
                            **({"max_live": entry["max_per_host"]}
                               if entry["provider"] == "grok" and "max_per_host" in entry else {}))
            if entry["provider"] == "grok" and (bounded or (role == "qa-sdet" and (verifiers is not None or no_ui))):
                rows[key] = grok_verifier_row(rows[key], hosts)
            elif entry["provider"] == "grok" and role in ("reviewer", REVIEWER_STRONG_ROLE, REVIEWER_LIGHT_ROLE) and not grok_cli_here():
                rows[key] = {**rows[key], "verdict": "blocked", "reason": "no grok CLI on this host"}
    known = antigravity_models() if any(e["provider"] == "antigravity" for e in chain) else None
    gated = [r for (p, _), r in rows.items() if p in READERS or p == "grok"]
    fallback = all(r["verdict"] == "blocked" for r in gated)
    candidates, allowed = [], []
    now = time.time()
    floor = low_headroom_floor()
    for index, entry in enumerate(chain):
        row = rows[(entry["provider"], _gated_model(entry))]
        room, fraction = headroom(row)
        eligible = (row["verdict"] == "allowed" if entry["provider"] in READERS or entry["provider"] == "grok"
                    else fallback)
        excluded = (family(entry) not in verifiers if verifiers is not None else avoid is not None and family(entry) == avoid)
        excluded_provider = entry["provider"] == avoid_provider
        # --skip-model: a Claude model with no quota or refused is never picked; the entry stays listed, so the
        # same-family fallback still has a Claude reading when it was the chain's only Claude entry (#2499)
        skipped = entry["provider"] == "claude" and same_claude_model(entry["model"], skip_model)
        failed_here = is_failed(entry, failed)  # --failed: only this exact pair, never its family (#2533)
        if (entry["provider"] == "antigravity" and known is not None and entry["model"] not in known
                and antigravity_pool(entry["model"]) is None):
            eligible, row = False, {**row, "verdict": "model not recognized"}
        # Points left per account under the floor: low headroom. No reading (Grok, a blind pool) is not low.
        low = room is not None and room / row.get("accounts", 1) < floor
        reason = "; ".join(filter(None, (row.get("reason"), "low_headroom" if low else None))) or None
        candidate = {**entry, "verdict": row["verdict"], "headroom": room,
                     "headroom_fraction": fraction, "headroom_per_day": pace(row, now),
                     "reason": reason, "low_headroom": low, "reading_age_min": row.get("reading_age_min"),
                     "last_headroom": row.get("headroom"), "excluded_family": excluded,
                     "excluded_provider": excluded_provider, "failed": failed_here, "cli_args": cli_args(entry),
                     "eligible": eligible and not excluded and not excluded_provider and not skipped and not failed_here}
        candidates.append(candidate)
        if candidate["eligible"]:
            allowed.append((index, candidate))
    chosen = None
    if any(not is_agy_claude(pair[1]) for pair in allowed):
        for _, candidate in allowed:
            if is_agy_claude(candidate):
                candidate["eligible"] = False
        allowed = [pair for pair in allowed if not is_agy_claude(pair[1])]
    # After the Antigravity Claude rule, low headroom goes only when a measured healthy provider remains (an unread one, such as Grok, proves nothing);
    # with none, the pick stays and says low_headroom (#2819).
    if any(pair[1]["headroom"] is not None and not pair[1]["low_headroom"] for pair in allowed):
        for _, candidate in allowed:
            if candidate["low_headroom"]:
                candidate["eligible"] = False
        allowed = [pair for pair in allowed if not pair[1]["low_headroom"]]
    if verifiers is not None:
        allowed.sort(key=lambda pair: (is_agy_claude(pair[1]), verifiers.index(family(pair[1])), pair[0]))
    else:
        # Owner 2026-12-27 (#3106): healthy Antigravity Gemini stays ahead of Claude for builder/work roles
        # regardless of pacing; Antigravity's Claude pool stays strictly last.
        allowed.sort(key=lambda pair: (is_agy_claude(pair[1]), pair[0]))
    if allowed:
        chosen = allowed[0][1]
    verifier_families = verifiers if verifiers is not None else VERIFIERS.get(avoid)
    if (role in ("qa-sdet", "reviewer", REVIEWER_LIGHT_ROLE) and avoid == "claude" and chosen is None
            and _verifiers_blocked(chain, verifiers, rows)):
        def _eval_fallback_row(entry):
            return run(entry["provider"], cap, ceiling, per_worker=per_worker, model=_gated_model(entry), auto=auto,
                       role=reported, **({"host": target} if target and entry["provider"] in ("grok", "claude", "antigravity") else {}))
        fallback = _mark_claude_fallback(candidates, chain, rows, avoid_model, skip_model, failed,
                                         eval_row=_eval_fallback_row)
        if fallback is not None:
            chosen = fallback
            print(f"no other family has room: falling back to Claude {fallback['model']}, "
                  f"same-family-different-model", file=sys.stderr)
    elif (role in GEMINI_FALLBACK_ROLES and avoid == "gemini" and avoid_model and chosen is None
            and verifier_families and _verifiers_blocked(chain, verifier_families, rows)):
        def _eval_fallback_row(entry):
            return run(entry["provider"], cap, ceiling, per_worker=per_worker, model=_gated_model(entry), auto=auto,
                       role=reported, **({"host": target} if target and entry["provider"] in ("grok", "claude", "antigravity") else {}))
        fallback = _mark_gemini_fallback(candidates, chain, rows, avoid_model, skip_model, failed,
                                         eval_row=_eval_fallback_row, avoid_provider=avoid_provider)
        if fallback is not None:
            chosen = fallback
            print(f"no other family has room: falling back to Gemini {fallback['model']}, "
                  f"same-family-different-model", file=sys.stderr)
    resets = [r["blocked_until"] for r in rows.values() if r.get("blocked_until")]
    until = min(resets) if resets else None
    return {"role": reported, "selected": chosen, "queue": chosen is None, "candidates": candidates,
            "low_headroom": bool(chosen and chosen.get("low_headroom")),
            "blocked_until": until, "blocked_until_local": local(until)}


def candidate_reason(candidate):
    fraction = candidate["headroom_fraction"]
    room = candidate["headroom"]
    detail = "headroom unknown" if room is None else f"headroom {room:g}% ({fraction * 100:.1f}% of ceiling, {candidate['headroom_per_day']:.1f} pts/day)"
    note = ("excluded provider" if candidate["excluded_provider"] else
            "excluded family" if candidate["excluded_family"] else candidate["verdict"])
    if candidate.get("low_headroom"):
        note += ", low_headroom"
    return f"{candidate['provider']} {candidate['model']}: {detail}, {note}"


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["check", "show", "pick", "banner", "exhausted", "publish", "link", "family",
                                    "pools", "pool-cooldown"])
    ap.add_argument("--agent")
    ap.add_argument("--org-uuid", help="Claude subscription org_uuid for pool-cooldown")
    ap.add_argument("--until", help="Cooldown reset time (ISO-8601 or epoch seconds) for pool-cooldown")
    ap.add_argument("--reason", help="Short non-secret reason label for pool-cooldown")
    ap.add_argument("--from-stdin", action="store_true",
                    help="pool-cooldown: parse stdin for monthly spend limit / usageLimitReached / rate limit and resetsAt")
    ap.add_argument("--host", action="append", default=[])
    ap.add_argument("--provider", choices=["claude", "cursor", "antigravity", "grok"])
    ap.add_argument("--model", help="Antigravity model id (pool), Claude model (for model-scoped pauses), or Cursor model checked against included usage")
    ap.add_argument("--role")
    ap.add_argument("--tier", choices=["strong", "medium"],
                    help="medium: a size:M builder unit, Antigravity gemini-helium-high then Claude opus then sonnet (ignored with --sensitive). strong: for architect-pm, Claude opus high then Antigravity gemini-4-neon-high (never fable); for builders, walk the Strong chain, Antigravity gemini-4-neon-high, Claude fable high, then opus high, never Grok; wins over --sensitive")
    ap.add_argument("--sensitive", action="store_true",
                    help="a sensitive fullstack-dev unit (Antigravity gemini-4-neon-high, then Claude opus high, never Grok) or high-stakes qa-sdet/reviewer_strong escalation (Claude fable high ahead of opus high)")
    ap.add_argument("--bounded", action="store_true",
                    help="kept for caller compatibility; ignored for Grok selection since 2026-12-26 (#3055)")
    ap.add_argument("--no-ui", action="store_true",
                    help="kept for caller compatibility; ignored for Grok selection since 2026-12-26 (#3055)")
    ap.add_argument("--avoid-family", choices=["claude", "gpt", "gemini", "composer", "grok"])
    ap.add_argument("--avoid-model", help="the builder's model: the same-family fallback never picks it")
    ap.add_argument("--skip-model", help="a Claude model with no quota or refused (fable, or a full id such as claude-fable-5-2): the pick never returns it and falls to the next entry")
    ap.add_argument("--failed", action="append", default=[], type=failed_pair, metavar="PROVIDER:MODEL",
                    help="pick: a pair that failed or timed out; skipped, repeatable, the rest of its family stays")
    ap.add_argument("--avoid-provider", choices=["claude", "cursor", "antigravity", "grok"])
    ap.add_argument("--cap", type=float, default=None,
                    help="daily pacing line; blocks automatic starts (--auto) only")
    ap.add_argument("--auto", action="store_true",
                    help="an automatic start (fleet-watch): the daily cap blocks it")
    ap.add_argument("--ceiling", type=float, default=None,
                    help="override every provider's ceiling from usage-gate.config.json")
    ap.add_argument("--reserve", type=float, default=None,
                    help="flat weekly percent held back per running worker; default is the config weights")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    if a.cmd == "family":
        if not a.agent or not a.model:
            ap.error("family requires --agent and --model")
        print(model_family(a.agent, a.model) or "unknown")
        return 0
    if a.cmd in ("check", "pick", "link"):
        link_presets()
    if a.cmd == "link":
        return 0
    if a.cmd == "publish":
        return publish(a.host)
    if a.cmd == "pool-cooldown":
        if not a.org_uuid:
            ap.error("pool-cooldown requires --org-uuid")
        text = sys.stdin.read() if a.from_stdin else None
        try:
            recorded = record_claude_pool_cooldown(
                a.org_uuid, until=a.until, reason=a.reason, text=text, source="cli",
            )
        except (OSError, ValueError) as exc:
            print(str(exc), file=sys.stderr)
            return 2
        if recorded is None:
            print("no claude limit error found")
            return 1
        print(json.dumps(recorded))
        return 0
    if a.cmd == "pools":
        ceiling = a.ceiling if a.ceiling is not None else ceiling_for("claude", a.role)
        reserve = a.reserve if a.reserve is not None else 0.0
        report = claude_subscription_pools(ceiling=ceiling, reserve=reserve)
        if a.json:
            print(json.dumps(report))
        else:
            if report["cooldown_error"]:
                print(f"ERROR: {report['cooldown_error']}")
            for org, p in report["pools"].items():
                hr = "-" if p["headroom"] is None else f"{p['headroom']:g}%"
                used = "-" if p["weekly_used"] is None else f"{p['weekly_used']:g}%"
                hosts = ",".join(p["hosts"]) or "-"
                extra = f" ({p['reason']})" if p["reason"] else ""
                print(f"{org}  {p['verdict']}  used={used}  headroom={hr}  hosts={hosts}{extra}")
            if not report["pools"] and not report["cooldown_error"]:
                print("no claude subscription pools found")
        if report["cooldown_error"]:
            return 3
        pools = list(report["pools"].values())
        if any(p["verdict"] == "allowed" for p in pools):
            return 0
        if pools and all(p["verdict"] == "blocked" for p in pools):
            return 3
        return 4
    if a.cmd == "banner":
        pool = record_quota_banner(sys.stdin.read())
        print(pool or "no quota banner found")
        return 0 if pool else 1
    if a.cmd == "exhausted" and (a.agent == "grok" or (a.model or "").startswith("grok")):
        # stdin: the grok output. 0 blocked Grok (a week on the weekly limit screen, an hour on a 402 balance reply),
        # 1 found neither, 2 could not block.
        try:
            until = record_grok_exhausted(sys.stdin.read())
        except OSError as exc:
            print(exc, file=sys.stderr)
            return 2
        print("grok" if until else "no exhaustion found")
        return 0 if until else 1
    if a.cmd == "exhausted":
        # stdin: the agy output. 0 blocked the --model pool, 1 did not
        # (another pool's banner may still be recorded), 2 could not read it or block.
        if not a.model:
            ap.error("exhausted requires --model")
        try:
            pool = record_quota_exhausted(a.model, sys.stdin.read())
        except (OSError, ValueError) as exc:
            print(exc, file=sys.stderr)
            return 2
        print(pool or "no exhaustion found")
        return 0 if pool else 1
    if a.cmd == "pick":
        if not a.role:
            ap.error("pick requires --role")
        try:
            result = pick(a.role, a.avoid_family, a.cap, a.ceiling, a.reserve, a.avoid_provider, a.auto, a.tier, a.host, a.sensitive, a.avoid_model,
                          bounded=a.bounded, no_ui=a.no_ui, skip_model=a.skip_model, failed=a.failed)
        except (OSError, ValueError, KeyError, TypeError) as exc:
            print(f"cannot read role presets: {type(exc).__name__}", file=sys.stderr)
            return 4
        if a.json:
            print(json.dumps(result))
        else:
            print("; ".join(candidate_reason(c) for c in result["candidates"]), file=sys.stderr)
            chosen = result["selected"]
            if chosen:
                flags = f"--agent {chosen['provider']} --model {chosen['model']}"
                if chosen.get("effort"):
                    flags += f" --effort {chosen['effort']}"
                print(flags)
                if result["low_headroom"]:
                    print(f"low_headroom: every allowed provider is under {low_headroom_floor():g} weekly points; "
                          f"picked {chosen['provider']} {chosen['model']} anyway", file=sys.stderr)
            else:
                print(f"queue: Claude and Antigravity are unavailable (Grok is demoted from automatic routing); "
                      f"earliest reset: {result['blocked_until_local']}", file=sys.stderr)
        open_rows = [c for c in result["candidates"] if not c["excluded_family"]] or result["candidates"]
        return 0 if result["selected"] else (3 if all(c["verdict"] == "blocked" for c in open_rows) else 4)
    if a.cmd == "show" and not a.provider:
        names = list(SHOW_PROVIDERS) + list(NOT_GATED)
    else:
        names = [a.provider] if a.provider else list(READERS)
    out = []
    target_host = a.host[0] if len(a.host) == 1 else None
    for name in names:
        if name == "antigravity" and a.cmd == "show":
            now = time.time()
            remote = remote_host(target_host) if target_host else None
            signed_out_path = None
            signed_out_at = None
            has_remote_agy = False
            show_agy_accts = None
            show_aliases = None
            show_acct_key = None
            if READERS[name] is antigravity_reading:
                if remote:
                    status, path, data = _per_host_agy_status(remote, now)
                    if status == "invalid_host":
                        for pool in ("claude", "gemini-flash", "gemini-pro"):
                            out.append({"provider": f"{name}/{pool}", "host": remote, "verdict": "unknown",
                                        "reason": f"invalid host name: {remote}", "source": STATE,
                                        "reading_age_min": None})
                        continue
                    if status == "signed_out":
                        pools = {}
                        signed_out_path, signed_out_at = path, data
                    elif status == "ok":
                        pools = data or {}
                        has_remote_agy = True
                        show_aliases = _per_host_agy_account_aliases(remote, now)
                        if show_aliases:
                            show_acct_key = show_aliases[0]
                    else:
                        pools = antigravity_reading(now=now) or {}
                else:
                    show_agy_accts = orca_antigravity_accounts(now=now)
                    if show_agy_accts:
                        pools = show_agy_accts["active_pools"]
                        show_aliases = _agy_account_aliases(show_agy_accts["active"])
                        show_acct_key = show_agy_accts["active_key"]
                    else:
                        pools = antigravity_reading(now=now) or {}
            else:
                pools = READERS[name]() or {}
            running, points = running_reserve(name, a.reserve, host=remote) if pools else (None, 0.0)
            for pool in ("claude", "gemini-flash", "gemini-pro"):
                if signed_out_path:
                    out.append({"provider": f"{name}/{pool}", "host": remote, "verdict": "blocked",
                                "reason": f"agy signed out on {remote}", "source": signed_out_path,
                                "reading_age_min": round((now - signed_out_at) / 60, 1), "signed_out": True})
                    continue
                pause = _active_agy_pause(f"{name}/{pool}", None, now, account_key=show_aliases)
                if pause and has_remote_agy and pause.get("_source") and not pause.get("_corrupt") and not _is_fleet_pause(pause):
                    pause = _active_agy_pause(f"{name}/{pool}", None, now, include_runtime=False, account_key=show_aliases)
                if pause:
                    out.append(paused_result(f"{name}/{pool}", pause))
                else:
                    pool_ceiling = a.ceiling or ceiling_for(name, a.role)
                    row = antigravity_result(pools, pool_ceiling, now, pool=pool,
                                             reserve=points, running=running, host=remote)
                    if show_acct_key:
                        row["account_key"] = show_acct_key
                    if not remote and show_agy_accts and not row.get("blind"):
                        combined = antigravity_combined(pool, pool_ceiling, points, now, accounts=show_agy_accts)
                        if combined and (combined["accounts"] > 1 or combined["unread"]):
                            row["active_headroom"] = row["headroom"]
                            row.update(combined)
                    out.append(row)
        else:
            row = run(name, a.cap, a.ceiling, per_worker=a.reserve, model=a.model, auto=a.auto, role=a.role,
                      **({"host": target_host} if name in ("grok", "claude", "antigravity") and target_host else {}))
            if a.cmd == "show" and name == "grok":
                row = _annotate_grok_show(row, target_host)
            out.append(row)
            if a.cmd == "show" and name == "claude" and not a.model and not row.get("paused"):
                now = time.time()
                remote = remote_host(target_host) if target_host else None
                for model_name, pause in active_claude_model_pauses(now, include_runtime=not bool(remote)).items():
                    paused_row = paused_result(f"claude/{model_name}", pause)
                    if remote:
                        paused_row["host"] = remote
                    out.append(paused_row)
    if a.cmd == "show" and not a.json:
        print(table(out))
    else:
        print(json.dumps(out if len(out) > 1 else out[0]))
    if a.cmd == "show":
        return 0
    if a.provider:
        return {"allowed": 0, "blocked": 3, "unknown": 4}[out[0]["verdict"]]
    if any(o["verdict"] == "allowed" for o in out):
        return 0
    return 3 if out and all(o["verdict"] == "blocked" for o in out) else 4


if __name__ == "__main__":
    sys.exit(main())
