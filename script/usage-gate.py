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
import argparse, contextlib, errno, hashlib, re, json, math, os, shlex, shutil, socket, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
try:
    import fcntl
except ImportError:
    fcntl = None

HOME = os.path.expanduser("~")
STATE = os.environ.get("USAGE_GATE_STATE", HOME + "/.claude/state/usage-gate")
WEEK_MIN = 10080
MAX_AGE = 15 * 60  # seconds; an older reading is no reading
STATE_VERSION = 2  # a state file written before the day baseline rules below is recomputed
ANTIGRAVITY_MIN_PACE = 5.0  # points per day to the pool reset under which an Antigravity start gets a pacing note
MIN_DAYS = 0.25  # floor on days left, so a reset minutes away does not rank infinitely high
ORCA = os.environ.get("USAGE_GATE_ORCA", "orca")
SSH = os.environ.get("USAGE_GATE_SSH", "ssh")
PS = os.environ.get("USAGE_GATE_PS", "ps")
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
CLAUDE_POOL_COOLDOWN_MAX_SEC = 32 * 86400  # longest real limit window is a monthly spend limit (~31d)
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
AGY_SWITCH_MIN_ADVANTAGE_PCT = 10.0
AGY_SWITCH_COOLDOWN_SEC = 300.0
AGY_AUTH_BROKEN_TTL_SEC = 3600.0
AGY_PROBE_BACKOFF_SEC = 3600.0  # probe-agy leaves an account alone this long after a probe that read nothing
AGY_SESSION_NAMES = ("agy", "antigravity-cli")
_NODE_BIN_NAMES = frozenset({"node", "nodejs"})
_NODE_EVAL_FLAGS = frozenset({"-e", "--eval", "-p", "--print"})
_NODE_VALUE_FLAGS = frozenset({
    "-r", "--require", "--import", "--loader", "--experimental-loader",
    "-C", "--conditions", "--env-file", "--env-file-if-exists",
    "--input-type", "--redirect-warnings", "--diagnostic-dir", "--title",
})
AGY_SELECT_TIMEOUT_SEC = 4.5
AGY_VERIFY_TIMEOUT_SEC = 5.0
AGY_ROLLBACK_VERIFY_TIMEOUT_SEC = 4.0
AGY_VERIFY_POLL_SEC = 0.5
AGY_VERIFY_MAX_ATTEMPTS = 10
AGY_REMOTE_SWITCH_SSH_CONNECT_TIMEOUT_SEC = 5
# Strictly longer than remote switch + rollback limits (4.5 + 5.0 + 4.5 + 4.0 = 18.0s),
# while staying inside caller timeouts (25s hook, 30s placement).
AGY_REMOTE_SWITCH_TIMEOUT_SEC = (
    AGY_SELECT_TIMEOUT_SEC + AGY_VERIFY_TIMEOUT_SEC
    + AGY_SELECT_TIMEOUT_SEC + AGY_ROLLBACK_VERIFY_TIMEOUT_SEC + 6.0
)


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


def _orca_list(timeout=5):
    if not ORCA or ORCA == "false":
        raise RuntimeError("orca disabled")
    response = subprocess.run([ORCA, "account", "list", "--json"], capture_output=True, text=True, timeout=timeout)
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


def antigravity_account_key(subject=None, email=None):
    """Canonical Antigravity account identity: stripped subject, else normalized lowercase email, else None."""
    if isinstance(subject, str) and subject.strip():
        return subject.strip()
    if isinstance(email, str) and email.strip():
        return email.strip().lower()
    return None


def _agy_norm_email(email):
    if isinstance(email, str) and email.strip():
        return email.strip().lower()
    return None


def _agy_key_aliases(subject=None, email=None, account_key=None):
    aliases = set()
    if isinstance(subject, str) and subject.strip():
        aliases.add(subject.strip())
    em = _agy_norm_email(email)
    if em:
        aliases.add(em)
    if isinstance(account_key, str) and account_key.strip():
        tok = account_key.strip()
        aliases.add(tok.lower() if "@" in tok else tok)
    return aliases


def _agy_keys_match(left, right):
    if left is None or right is None:
        return False
    left_set = left if isinstance(left, (set, frozenset)) else _agy_key_aliases(account_key=left)
    right_set = right if isinstance(right, (set, frozenset)) else _agy_key_aliases(account_key=right)
    return bool(left_set & right_set)


def _write_json_atomic(path, payload, prefix=".ug-"):
    parent = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=prefix, suffix=".tmp", dir=parent)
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


def _agy_accounts_last_good_path():
    return os.path.join(STATE, "antigravity-accounts.last-good.json")


def _agy_switch_state_path():
    return os.path.join(STATE, "antigravity-switch-state.json")


def _agy_switch_lock_path():
    return os.path.join(STATE, "antigravity-switch.lock")


class _AgySwitchLockState:
    __slots__ = ("acquired", "busy", "error")

    def __init__(self, acquired, busy=False, error=None):
        self.acquired = acquired
        self.busy = busy
        self.error = error

    def __bool__(self):
        return self.acquired


@contextlib.contextmanager
def _agy_switch_lock(exclusive=True):
    """Non-blocking flock serializing local Antigravity account switches and recovery."""
    if fcntl is None:
        yield _AgySwitchLockState(True)
        return
    lock_path = _agy_switch_lock_path()
    mode = (fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH) | fcntl.LOCK_NB
    try:
        os.makedirs(os.path.dirname(os.path.abspath(lock_path)) or ".", exist_ok=True)
        handle = open(lock_path, "a", encoding="utf-8")
    except OSError as exc:
        yield _AgySwitchLockState(False, error=f"could not be opened: {exc.strerror or type(exc).__name__}")
        return
    try:
        fcntl.flock(handle.fileno(), mode)
    except OSError as exc:
        try:
            handle.close()
        except OSError:
            pass
        if isinstance(exc, BlockingIOError) or exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
            yield _AgySwitchLockState(False, busy=True)
        else:
            yield _AgySwitchLockState(False, error=f"could not be locked: {exc.strerror or type(exc).__name__}")
        return
    try:
        yield _AgySwitchLockState(True)
    finally:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        except OSError:
            pass
        try:
            handle.close()
        except OSError:
            pass


def _agy_switch_lock_busy():
    """True when another process holds the exclusive Antigravity switch lock."""
    with _agy_switch_lock(exclusive=False) as lock:
        return lock.busy


def _agy_switch_busy_result(pool=None):
    provider = "antigravity" + ("/" + pool if pool else "")
    return {
        "provider": provider,
        "verdict": "blocked",
        "reason": "antigravity account switch in progress",
        "source": _agy_switch_lock_path(),
        "reading_age_min": None,
        "switch_in_progress": True,
    }


def _agy_switch_lock_error_result(error=None, pool=None):
    provider = "antigravity" + ("/" + pool if pool else "")
    reason = f"antigravity switch lock {error}" if error else "antigravity switch lock could not be opened"
    return {
        "provider": provider,
        "verdict": "blocked",
        "reason": reason,
        "source": _agy_switch_lock_path(),
        "reading_age_min": None,
        "switch_lock_error": True,
    }


def _agy_switch_lock_blocked_result(lock, pool=None):
    return _agy_switch_busy_result(pool=pool) if lock.busy else _agy_switch_lock_error_result(lock.error, pool=pool)


def _agy_switch_lock_skip_reason(lock):
    if lock.busy:
        return "switch in progress"
    return f"switch lock {lock.error}" if lock.error else "switch lock could not be opened"


def _agy_pending_blocked_result(ps, pool=None):
    provider = "antigravity" + ("/" + pool if pool else "")
    return {
        "provider": provider,
        "verdict": "blocked",
        "reason": "interrupted antigravity switch pending recovery",
        "source": _agy_switch_state_path(),
        "reading_age_min": None,
        "pending_switch": True,
    }


def _load_agy_switch_state(now=None):
    now = time.time() if now is None else now
    empty = {
        "last_switch_at": None, "last_switch_from": None, "last_switch_to": None,
        "broken_accounts": {}, "pending_switch": None, "rollback_failed": None, "probe_backoff_until": {},
    }
    try:
        with open(_agy_switch_state_path(), encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return empty
    if not isinstance(data, dict):
        return empty
    last_at = epoch(data.get("last_switch_at"))
    if last_at is not None and not math.isfinite(last_at):
        last_at = None
    broken = {}
    raw_broken = data.get("broken_accounts")
    if isinstance(raw_broken, dict):
        for key, entry in raw_broken.items():
            if not isinstance(key, str) or not key.strip() or not isinstance(entry, dict):
                continue
            until = epoch(entry.get("until"))
            if until is not None and math.isfinite(until) and until > now:
                broken[key.strip()] = {
                    "until": until,
                    "reason": _safe_cooldown_reason(entry.get("reason"), fallback="auth verification failed"),
                    "recorded_at": epoch(entry.get("recorded_at")) or now,
                }
    probe_backoff = {}
    raw_backoff = data.get("probe_backoff_until")
    if isinstance(raw_backoff, dict):
        for key, raw_until in raw_backoff.items():
            until = epoch(raw_until)
            if isinstance(key, str) and key.strip() and until is not None and math.isfinite(until) and until > now:
                probe_backoff[key.strip()] = until
    raw_pending = data.get("pending_switch")
    pending_switch = None
    if isinstance(raw_pending, dict) and isinstance(raw_pending.get("to_id"), str) and raw_pending["to_id"].strip():
        raw_from = raw_pending.get("from_id")
        pending_switch = {
            "from_id": raw_from.strip() if isinstance(raw_from, str) and raw_from.strip() else None,
            "from_key": raw_pending.get("from_key") if isinstance(raw_pending.get("from_key"), str) else None,
            "to_id": raw_pending["to_id"].strip(),
            "to_key": raw_pending.get("to_key") if isinstance(raw_pending.get("to_key"), str) else None,
            "started_at": epoch(raw_pending.get("started_at")) or now,
        }
    raw_rb = data.get("rollback_failed")
    rollback_failed = None
    if isinstance(raw_rb, dict) and isinstance(raw_rb.get("expected_account_id"), str) and raw_rb["expected_account_id"].strip():
        # Non-expiring safety latch: stays set across arbitrary time (>24h+) until explicitly cleared.
        rollback_failed = {
            "expected_account_id": raw_rb["expected_account_id"].strip(),
            "expected_account_key": raw_rb.get("expected_account_key") if isinstance(raw_rb.get("expected_account_key"), str) else None,
            "actual_account_id": raw_rb.get("actual_account_id") if isinstance(raw_rb.get("actual_account_id"), str) else None,
            "reason": _safe_cooldown_reason(raw_rb.get("reason"), fallback="rollback verification failed"),
            "recorded_at": epoch(raw_rb.get("recorded_at")) or now,
        }
    return {
        "last_switch_at": last_at,
        "last_switch_from": data.get("last_switch_from") if isinstance(data.get("last_switch_from"), str) else None,
        "last_switch_to": data.get("last_switch_to") if isinstance(data.get("last_switch_to"), str) else None,
        "broken_accounts": broken,
        "pending_switch": pending_switch,
        "rollback_failed": rollback_failed,
        "probe_backoff_until": probe_backoff,
    }


def _save_agy_switch_state(state):
    try:
        _write_json_atomic(_agy_switch_state_path(), state, prefix=".agy-switch-")
        return True
    except OSError as exc:
        print(f"usage-gate: warning: cannot write {_agy_switch_state_path()}: {exc.strerror or type(exc).__name__}",
              file=sys.stderr)
        return False


def _mark_agy_account_broken(account_key, reason, now):
    if not account_key:
        return True
    state = _load_agy_switch_state(now)
    state["broken_accounts"][account_key] = {
        "until": now + AGY_AUTH_BROKEN_TTL_SEC,
        "reason": _safe_cooldown_reason(reason, fallback="auth verification failed"),
        "recorded_at": now,
    }
    saved = _save_agy_switch_state(state)
    carry_antigravity_account_readings({}, now=now, drop_keys=(account_key,))
    return saved


def _record_agy_rollback_failed(expected_id, expected_key, actual_id, reason, now):
    state = _load_agy_switch_state(now)
    state["pending_switch"] = None
    state["rollback_failed"] = {
        "expected_account_id": str(expected_id or ""),
        "expected_account_key": expected_key if isinstance(expected_key, str) else None,
        "actual_account_id": actual_id if isinstance(actual_id, str) else None,
        "reason": _safe_cooldown_reason(reason, fallback="rollback verification failed"),
        "recorded_at": now,
    }
    return _save_agy_switch_state(state)


def _clear_agy_rollback_failed(now):
    state = _load_agy_switch_state(now)
    if state.get("rollback_failed") is not None or state.get("pending_switch") is not None:
        state["rollback_failed"] = None
        state["pending_switch"] = None
        return _save_agy_switch_state(state)
    return True


def _record_agy_switch(prev_key, new_key, now):
    state = _load_agy_switch_state(now)
    state["last_switch_at"] = now
    state["last_switch_from"] = prev_key
    state["last_switch_to"] = new_key
    state["broken_accounts"].pop(new_key, None)
    state["pending_switch"] = None
    state["rollback_failed"] = None
    return _save_agy_switch_state(state)


def _agy_rollback_blocked_result(rb, pool=None):
    provider = "antigravity" + ("/" + pool if pool else "")
    reason = rb.get("reason") or "rollback verification failed"
    raw_id = str(rb.get("expected_account_id") or "").strip()
    safe_id = raw_id if re.fullmatch(r"[A-Za-z0-9._-]{1,64}", raw_id) else "<account-id>"
    state_path = _agy_switch_state_path()
    return {
        "provider": provider,
        "verdict": "blocked",
        "reason": (
            f"antigravity rollback failed ({reason}); recover by running "
            f"orca account select --agent antigravity --account {safe_id} and signing in "
            f"(or remove {state_path})"
        ),
        "source": state_path,
        "reading_age_min": None,
        "rollback_failed": True,
        "auth_broken": True,
    }


def _iso_utc(ts):
    return datetime.fromtimestamp(float(ts), tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _agy_pools_to_telemetry(verified_pools):
    """Convert parsed usage-gate pools into host-telemetry.json agy.pools format."""
    out = {}
    for pool_name, reading in (verified_pools or {}).items():
        if not isinstance(reading, dict):
            continue
        windows = reading.get("windows") if isinstance(reading.get("windows"), dict) else {}
        entry = {
            "weekly_remaining_pct": None,
            "weekly_resets_at": None,
            "five_hour_remaining_pct": None,
            "five_hour_resets_at": None,
        }
        for win_name, rem_key, reset_key in (
            ("weekly", "weekly_remaining_pct", "weekly_resets_at"),
            ("five_hour", "five_hour_remaining_pct", "five_hour_resets_at"),
        ):
            win = windows.get(win_name)
            if not isinstance(win, dict):
                continue
            rem = win.get("remaining_pct")
            if rem is None and _percent_used(win.get("used_pct")) is not None:
                rem = round(100.0 - float(win["used_pct"]), 2)
            r_iso = win.get("resets_at_iso")
            if not r_iso and epoch(win.get("resets_at")) is not None:
                r_iso = _iso_utc(win["resets_at"])
            if rem is not None and r_iso:
                entry[rem_key] = int(rem) if float(rem).is_integer() else round(float(rem), 2)
                entry[reset_key] = r_iso
        if entry["weekly_remaining_pct"] is None and entry["five_hour_remaining_pct"] is None:
            pct = _percent_used(reading.get("pct"))
            resets = epoch(reading.get("resets_at"))
            if pct is not None and resets is not None:
                rem = round(100.0 - pct, 2)
                r_iso = reading.get("resets_at_iso") or _iso_utc(resets)
                if reading.get("window") == "five_hour":
                    entry["five_hour_remaining_pct"] = int(rem) if rem.is_integer() else rem
                    entry["five_hour_resets_at"] = r_iso
                else:
                    entry["weekly_remaining_pct"] = int(rem) if rem.is_integer() else rem
                    entry["weekly_resets_at"] = r_iso
        if entry["weekly_remaining_pct"] is not None or entry["five_hour_remaining_pct"] is not None:
            out[pool_name] = entry
    return out


def _update_agy_host_telemetry(account, verified_pools, now):
    """Update only the agy fields and agy timestamp in host-telemetry.json, preserving Claude/Orca/top-level timestamps."""
    tele_path = os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
    if not tele_path or not os.path.isfile(tele_path):
        return False
    try:
        with open(tele_path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, TypeError):
        return False
    if not isinstance(data, dict) or data.get("schema") != 1:
        return False
    pools_doc = _agy_pools_to_telemetry(verified_pools)
    if not pools_doc:
        return False
    old_agy = data.get("agy") if isinstance(data.get("agy"), dict) else {}
    new_agy = dict(old_agy)
    email = _agy_norm_email((account or {}).get("email"))
    subject = (account or {}).get("subject")
    subject = subject.strip() if isinstance(subject, str) and subject.strip() else None
    key = (account or {}).get("account_key") or antigravity_account_key(subject, email)
    obs_ts = int(now)
    new_agy["signed_in"] = True
    new_agy["usage_ok"] = True
    new_agy["account_email"] = email
    new_agy["account_subject"] = subject
    new_agy["account_key"] = key
    new_agy["account_id_hash"] = hashlib.sha256(email.encode("utf-8")).hexdigest()[:12] if email else None
    new_agy["pools"] = pools_doc
    new_agy["updated_at"] = _iso_utc(obs_ts)
    new_agy["updated_at_epoch"] = obs_ts
    updated = dict(data)
    updated["agy"] = new_agy
    try:
        _write_json_atomic(tele_path, updated, prefix=".host-telemetry-")
        return True
    except OSError:
        return False


def _agy_rl_matches_account(rl_block, expected_id, expected_aliases=None, forbidden_id=None, forbidden_aliases=None):
    """Verify rateLimits.antigravity usageMetadata does not attribute the reading to another account."""
    if not isinstance(rl_block, dict):
        return False, "missing rateLimits.antigravity"
    meta = rl_block.get("usageMetadata")
    if not isinstance(meta, dict):
        return True, None
    exp_aliases = expected_aliases or set()
    forb_aliases = forbidden_aliases or set()
    ra = meta.get("readingAccount")
    if isinstance(ra, dict):
        ra_id = ra.get("accountId") or ra.get("id")
        if isinstance(ra_id, str) and ra_id.strip():
            rid = ra_id.strip()
            if forbidden_id and rid == forbidden_id:
                return False, f"readingAccount.accountId names previous account {rid[:8]}"
            if expected_id and rid != expected_id:
                return False, f"readingAccount.accountId is {rid[:8]} instead of {expected_id[:8]}"
        ra_aliases = _agy_key_aliases(
            subject=ra.get("subject"), email=ra.get("email"), account_key=ra.get("accountKey"),
        )
        if ra_aliases:
            if forb_aliases and (ra_aliases & forb_aliases) and not (ra_aliases & exp_aliases):
                return False, "readingAccount names previous account"
            if exp_aliases and not (ra_aliases & exp_aliases):
                return False, "readingAccount does not match target account"
    ma = meta.get("account")
    if isinstance(ma, dict):
        ma_id = ma.get("accountId") or ma.get("id")
        if isinstance(ma_id, str) and ma_id.strip():
            mid = ma_id.strip()
            if forbidden_id and mid == forbidden_id:
                return False, f"usageMetadata.account names previous account {mid[:8]}"
            if expected_id and mid != expected_id:
                return False, f"usageMetadata.account is {mid[:8]} instead of {expected_id[:8]}"
        ma_aliases = _agy_key_aliases(
            subject=ma.get("subject"), email=ma.get("email"), account_key=ma.get("accountKey"),
        )
        if ma_aliases:
            if forb_aliases and (ma_aliases & forb_aliases) and not (ma_aliases & exp_aliases):
                return False, "usageMetadata.account names previous account"
            if exp_aliases and not (ma_aliases & exp_aliases):
                return False, "usageMetadata.account does not match target account"
    elif isinstance(ma, str) and ma.strip():
        tok = ma.strip()
        tok_aliases = _agy_key_aliases(account_key=tok)
        if (forbidden_id and tok == forbidden_id) or (
            forb_aliases and (tok_aliases & forb_aliases)
            and tok != expected_id and not (tok_aliases & exp_aliases)
        ):
            return False, "usageMetadata.account names previous account"
        if expected_id and tok != expected_id and (not exp_aliases or not (tok_aliases & exp_aliases)):
            return False, "usageMetadata.account does not match target account"
    return True, None


def _check_orca_agy_snapshot(result, expected_id, expected_aliases, check_now, pool=None, ceiling=None,
                             forbidden_id=None, forbidden_aliases=None):
    """Evaluate one `orca account list --json` reply.
    Returns ('ok', pools, matched_acct) | ('retry', None, reason) | ('fail', None, reason)."""
    agy = (result or {}).get("antigravity")
    if not isinstance(agy, dict):
        return "retry", None, "missing antigravity block from orca"
    saved = _parse_saved_agy_accounts(agy.get("accounts") or [], agy.get("currentAccount"))
    matched_acct = _match_agy_saved_account(saved, account_id=expected_id)
    eff_aliases = set(expected_aliases or set())
    if matched_acct:
        eff_aliases |= matched_acct.get("aliases") or set()
    active_id = agy.get("activeAccountId") or agy.get("selectedAccountId")
    if not isinstance(active_id, str) or active_id.strip() != expected_id:
        return "retry", None, f"activeAccountId is {str(active_id)[:12]} instead of {expected_id[:12]}"
    signed_out = agy.get("chatAgySignedOut")
    if signed_out is True:
        return "fail", None, "selected account is signed out"
    if signed_out is not False:
        return "retry", None, "chatAgySignedOut missing or null"
    rate_limits = (result or {}).get("rateLimits")
    rl = rate_limits.get("antigravity") if isinstance(rate_limits, dict) else None
    if not isinstance(rl, dict):
        return "retry", None, "missing rateLimits.antigravity"
    status = str(rl.get("status") or "").strip().lower()
    if status != "ok":
        if status in ("", "not-read", "pending", "loading"):
            return "retry", None, f"rateLimits.antigravity status is {status or 'missing'}"
        return "fail", None, f"rateLimits.antigravity status is {status}"
    meta_ok, meta_err = _agy_rl_matches_account(
        rl, expected_id, expected_aliases=eff_aliases,
        forbidden_id=forbidden_id, forbidden_aliases=forbidden_aliases,
    )
    if not meta_ok:
        return "retry", None, meta_err
    pools = _agy_pools_from_orca_rate_limits(rl, check_now, max_age_sec=MAX_AGE)
    if pool is not None:
        if not pools:
            return "retry", None, "no fresh pools in rateLimits.antigravity"
        if pool not in pools:
            return "fail", None, f"requested pool {pool} missing after switch"
        if ceiling is not None and float(pools[pool]["pct"]) >= float(ceiling):
            return "fail", None, f"requested pool {pool} has no headroom after switch"
    return "ok", pools, matched_acct


def _poll_orca_agy_ok(expected_id, expected_aliases, now, live_clock=True, pool=None, ceiling=None,
                      forbidden_id=None, forbidden_aliases=None, timeout_sec=None):
    """Poll `orca account list --json` within timeout_sec (zero agy calls).
    Returns (ok_bool, pools_or_None, err_or_None, matched_acct_or_None)."""
    budget = AGY_VERIFY_TIMEOUT_SEC if timeout_sec is None else float(timeout_sec)
    deadline = time.monotonic() + max(0.0, budget)
    attempt = 0
    last_err = "verification timed out"
    while True:
        remaining = deadline - time.monotonic()
        call_timeout = min(3.0, max(1.0, remaining)) if budget > 0 else 3.0
        try:
            result = _orca_list(timeout=call_timeout)
        except Exception as exc:
            status, pools, detail = "retry", None, f"orca account list failed ({type(exc).__name__})"
        else:
            check_now = time.time() if live_clock else now
            status, pools, detail = _check_orca_agy_snapshot(
                result, expected_id, expected_aliases, check_now,
                pool=pool, ceiling=ceiling,
                forbidden_id=forbidden_id, forbidden_aliases=forbidden_aliases,
            )
        if status == "ok":
            return True, pools, None, detail
        if status == "fail":
            return False, None, detail, None
        last_err = detail or last_err
        attempt += 1
        remaining = deadline - time.monotonic()
        if budget <= 0 or attempt >= AGY_VERIFY_MAX_ATTEMPTS or remaining <= 0:
            return False, None, last_err, None
        time.sleep(min(AGY_VERIFY_POLL_SEC, remaining))


def _maybe_recover_agy_rollback_failed(rb, now, allow_switch=True, live_clock=True):
    """Recover rollback_failed on an idle check by selecting expected_account_id if needed and
    clearing the block only after `orca account list --json` confirms it active, signed in and ok.
    Never calls agy. Never selects or clears on live workers, unreadable workers, --no-switch or show."""
    expected_id = (rb or {}).get("expected_account_id")
    if not expected_id or not allow_switch:
        return False
    live = live_workers("antigravity")
    if live is None or len(live) > 0:
        return False
    expected_key = rb.get("expected_account_key")
    expected_aliases = _agy_key_aliases(account_key=expected_key) if expected_key else set()
    actual_id = rb.get("actual_account_id")
    forbidden_id = actual_id if (actual_id and actual_id != expected_id) else None

    # Quick check: if expected_id is already active, signed in and ok, clear without another select.
    ok, pools, _err, matched_acct = _poll_orca_agy_ok(
        expected_id, expected_aliases, now, live_clock=live_clock,
        forbidden_id=forbidden_id, timeout_sec=0,
    )
    if not ok:
        try:
            subprocess.run(
                [ORCA, "account", "select", "--agent", "antigravity", "--account", expected_id],
                capture_output=True, text=True, timeout=AGY_SELECT_TIMEOUT_SEC,
            )
        except (OSError, subprocess.SubprocessError):
            pass
        ok, pools, _err, matched_acct = _poll_orca_agy_ok(
            expected_id, expected_aliases, now, live_clock=live_clock,
            forbidden_id=forbidden_id, timeout_sec=AGY_ROLLBACK_VERIFY_TIMEOUT_SEC,
        )
    if not ok:
        return False
    if not _clear_agy_rollback_failed(now):
        return False
    if pools:
        acct_info = matched_acct or {"id": expected_id, "account_key": expected_key}
        done_now = time.time() if live_clock else now
        if acct_info.get("account_key"):
            carry_antigravity_account_readings({acct_info["account_key"]: pools}, now=done_now)
        _update_agy_host_telemetry(acct_info, pools, done_now)
    return True


def _recover_agy_switch_state(now, allow_switch=True, live_clock=True):
    """Handle pending_switch or rollback_failed before evaluating local Antigravity.
    Returns None when ready to proceed, else a blocked result dict."""
    sw_state = _load_agy_switch_state(now)
    rb = sw_state.get("rollback_failed")
    ps = sw_state.get("pending_switch")
    if not rb and not ps:
        return None
    if not allow_switch:
        return _agy_rollback_blocked_result(rb) if rb else _agy_pending_blocked_result(ps)
    live = live_workers("antigravity")
    if live is None or len(live) > 0:
        return _agy_rollback_blocked_result(rb) if rb else _agy_pending_blocked_result(ps)
    with _agy_switch_lock(exclusive=True) as lock:
        if not lock:
            return _agy_switch_lock_blocked_result(lock)
        sw_state = _load_agy_switch_state(now)
        rb = sw_state.get("rollback_failed")
        ps = sw_state.get("pending_switch")
        if ps:
            from_id = ps.get("from_id")
            from_key = ps.get("from_key")
            to_id = ps.get("to_id")
            to_key = ps.get("to_key")
            if to_key and not _mark_agy_account_broken(to_key, "interrupted prior switch", now):
                return _agy_pending_blocked_result(ps)
            if not from_id:
                _record_agy_rollback_failed("", from_key, to_id, "no prior active account id", now)
                return _agy_rollback_blocked_result(_load_agy_switch_state(now).get("rollback_failed") or {
                    "expected_account_id": "", "reason": "no prior active account id",
                })
            from_aliases = _agy_key_aliases(account_key=from_key) if from_key else set()
            ok_already, pools_already, _err, matched_acct = _poll_orca_agy_ok(
                from_id, from_aliases, now, live_clock=live_clock,
                forbidden_id=(to_id if to_id != from_id else None), timeout_sec=0,
            )
            if ok_already:
                if not _clear_agy_rollback_failed(now):
                    return _agy_pending_blocked_result(ps)
                if pools_already:
                    acct_info = matched_acct or {"id": from_id, "account_key": from_key}
                    done_now = time.time() if live_clock else now
                    if acct_info.get("account_key"):
                        carry_antigravity_account_readings({acct_info["account_key"]: pools_already}, now=done_now)
                    _update_agy_host_telemetry(acct_info, pools_already, done_now)
                return None
            rb_ok, _rb_err = _rollback_agy_account(
                from_id, from_key, {"id": to_id or "unknown", "account_key": to_key},
                "interrupted prior switch", now, live_clock=live_clock, prev_aliases=from_aliases,
            )
            if rb_ok:
                return None
            rb_after = _load_agy_switch_state(now).get("rollback_failed") or {
                "expected_account_id": from_id, "reason": _rb_err or "pending switch recovery failed",
            }
            return _agy_rollback_blocked_result(rb_after)
        if rb:
            if _maybe_recover_agy_rollback_failed(rb, now, allow_switch=True, live_clock=live_clock):
                return None
            return _agy_rollback_blocked_result(rb)
    return None


def _agy_serialize_reading(reading):
    keep = {k: reading[k] for k in ("pct", "resets_at", "observed_at", "window", "windows", "resets_at_iso", "source")
            if k in reading and reading[k] is not None}
    return keep


def carry_antigravity_account_readings(account_pools, now=None, drop_keys=()):
    """Persist fresh per-account Antigravity pool readings and carry valid cached readings up to
    last_good_max_age_min. Never infers 0% used for unread, expired, or dropped accounts."""
    now = time.time() if now is None else now
    path = _agy_accounts_last_good_path()
    try:
        with open(path, encoding="utf-8") as handle:
            saved = json.load(handle)
    except (OSError, ValueError):
        saved = {}
    if not isinstance(saved, dict):
        saved = {}
    limit = load_config()["last_good_max_age_min"] * 60
    drop_set = set(drop_keys or ())
    kept = {}
    for key, old_pools in saved.items():
        if key in drop_set or not isinstance(old_pools, dict):
            continue
        valid_old = {}
        for pool, entry in old_pools.items():
            if not isinstance(entry, dict):
                continue
            t = epoch(entry.get("observed_at"))
            resets = epoch(entry.get("resets_at"))
            pct = _percent_used(entry.get("pct"))
            if (t is not None and math.isfinite(t) and 0 <= now - t < limit
                    and pct is not None and (resets is None or (math.isfinite(resets) and resets > now))):
                valid_old[pool] = {**entry, "pct": pct, "observed_at": t, "resets_at": resets}
        if valid_old:
            kept[key] = valid_old

    out = {}
    for key, pools in account_pools.items():
        if key in drop_set:
            out[key] = {}
            continue
        merged = {}
        cached_for_key = kept.get(key) or {}
        if isinstance(pools, dict):
            for pool, reading in pools.items():
                if not reading or _percent_used(reading.get("pct")) is None:
                    continue
                old = cached_for_key.get(pool)
                in_obs = epoch(reading.get("observed_at")) or 0.0
                old_obs = epoch(old.get("observed_at")) if isinstance(old, dict) else None
                if old and old_obs is not None and old_obs > in_obs:
                    merged[pool] = {**old, "carried": True}
                else:
                    merged[pool] = dict(reading)
                    kept.setdefault(key, {})[pool] = _agy_serialize_reading(reading)
        for pool, old in cached_for_key.items():
            if pool not in merged:
                merged[pool] = {**old, "carried": True}
        out[key] = merged
    if kept != saved:
        try:
            _write_json_atomic(path, kept, prefix=".agy-last-good-")
        except OSError:
            pass
    return out


def _agy_pools_from_orca_rate_limits(rl_block, now, max_age_sec=MAX_AGE, strict_lt=False):
    """Parse Orca rateLimits.antigravity (or antigravityAccounts[].rateLimits) buckets into pools.
    Returns {} when status is not 'ok' or no valid fresh buckets are present (never infers 0%)."""
    if not isinstance(rl_block, dict):
        return {}
    if str(rl_block.get("status") or "").lower() != "ok":
        return {}
    observed = _usage_epoch(rl_block.get("updatedAt"))
    if observed is None or not math.isfinite(observed):
        return {}
    age = now - observed
    if age < -5 or (age >= max_age_sec if strict_lt else age > max_age_sec):
        return {}
    buckets = rl_block.get("buckets")
    if not isinstance(buckets, list) or not buckets:
        return {}
    raw_by_pool = {}
    for bucket in buckets:
        if not isinstance(bucket, dict):
            continue
        label = bucket.get("group") or bucket.get("name") or bucket.get("id") or ""
        mapped = _agy_pool_key(label)
        if mapped is None:
            continue
        used = _percent_used(bucket.get("usedPercent"))
        raw_resets = bucket.get("resetsAt")
        resets = _usage_epoch(raw_resets)
        if used is None or resets is None or not math.isfinite(resets) or resets <= now:
            continue
        rem = round(100.0 - used, 10)
        resets_val = raw_resets.strip() if isinstance(raw_resets, str) and raw_resets.strip() else resets
        win_text = str(bucket.get("windowName") or bucket.get("name") or bucket.get("id") or "").lower()
        win_min = bucket.get("windowMinutes")
        entry = raw_by_pool.setdefault(mapped, {})
        if "week" in win_text or (isinstance(win_min, (int, float)) and win_min >= 1440):
            prev_rem = entry.get("weekly_remaining_pct")
            if prev_rem is None or rem < prev_rem:
                entry["weekly_remaining_pct"] = rem
                entry["weekly_resets_at"] = resets_val
        elif ("five" in win_text or "5h" in win_text or "5 hour" in win_text
              or "5-hour" in win_text or "session" in win_text
              or (isinstance(win_min, (int, float)) and 0 < win_min < 1440)):
            prev_rem = entry.get("five_hour_remaining_pct")
            if prev_rem is None or rem < prev_rem:
                entry["five_hour_remaining_pct"] = rem
                entry["five_hour_resets_at"] = resets_val
    pools = {}
    for mapped, entry in raw_by_pool.items():
        reading = _agy_window_reading(entry, observed, now)
        if reading is None:
            continue
        reading["source"] = "orca-rate-limits"
        if mapped == "gemini":
            pools.setdefault("gemini-flash", dict(reading))
            pools.setdefault("gemini-pro", dict(reading))
        else:
            pools[mapped] = reading
    return pools


def _merge_agy_pool_readings(dest_pools, src_pools):
    """Merge pool readings, keeping the freshest observed_at (tie-break conservatively by highest pct)."""
    for pool, reading in (src_pools or {}).items():
        if not isinstance(reading, dict):
            continue
        obs = epoch(reading.get("observed_at"))
        pct = _percent_used(reading.get("pct"))
        if obs is None or pct is None:
            continue
        cur = dest_pools.get(pool)
        if cur is None:
            dest_pools[pool] = dict(reading)
            continue
        cur_obs = epoch(cur.get("observed_at")) or -1.0
        cur_pct = _percent_used(cur.get("pct")) or -1.0
        if (obs, pct) > (cur_obs, cur_pct):
            dest_pools[pool] = dict(reading)


def _scan_peer_agy_quotas(now):
    """Yield (host_name, path, pools, identity) for every fresh signed-in peer antigravity-quota.json
    that carries an account identity."""
    hosts_dir = os.path.join(STATE, "hosts")
    try:
        names = sorted(os.listdir(hosts_dir))
    except OSError:
        return []
    found = []
    for name in names:
        status, path, pools, identity = _per_host_agy_info(name, now)
        if status == "ok" and pools and identity and identity.get("account_key"):
            tagged = {p: {**r, "source": f"peer:{name} ({path})"} for p, r in pools.items()}
            found.append((name, path, tagged, identity))
    return found


_AGY_PEER_STDIN_CACHE = _UNSET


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
    found = []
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
        em = _agy_norm_email(item.get("account_email"))
        raw_key = item.get("account_key")
        akey = antigravity_account_key(sub, em) or (
            raw_key.strip().lower() if isinstance(raw_key, str) and "@" in raw_key and raw_key.strip()
            else (raw_key.strip() if isinstance(raw_key, str) and raw_key.strip() else None)
        )
        if not akey:
            continue
        identity = {"account_subject": sub, "account_email": em, "account_key": akey}
        host_name = str(item.get("host") or "coordinator-peer")
        found.append((host_name, "coordinator-peer", pools, identity))
    return found


def _collect_coordinator_agy_peers(now, exclude_host=None):
    """Collect sanitized fresh peer Antigravity pool readings from coordinator state for remote switch handoff."""
    peers = []
    excl = exclude_host.lower() if isinstance(exclude_host, str) else None
    for host_name, _path, pools, identity in _scan_peer_agy_quotas(now):
        if excl and host_name.lower() == excl:
            continue
        obs_vals = [epoch(r.get("observed_at")) for r in pools.values() if isinstance(r, dict)]
        obs_vals = [v for v in obs_vals if v is not None and math.isfinite(v)]
        if not obs_vals:
            continue
        peers.append({
            "host": host_name,
            "account_email": identity.get("account_email"),
            "account_subject": identity.get("account_subject"),
            "account_key": identity.get("account_key"),
            "observed_at": max(obs_vals),
            "pools": {p: _agy_serialize_reading(r) for p, r in pools.items()},
        })
    tele_path = os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
    local_status, local_pools, local_id, local_obs = _read_agy_telemetry_file(tele_path, now)
    if (local_status == "ok" and local_pools and local_id and local_id.get("account_key")
            and local_obs is not None and (not excl or this_host().lower() != excl)):
        peers.append({
            "host": this_host(),
            "account_email": local_id.get("account_email"),
            "account_subject": local_id.get("account_subject"),
            "account_key": local_id.get("account_key"),
            "observed_at": local_obs,
            "pools": {p: _agy_serialize_reading(r) for p, r in local_pools.items()},
        })
    return peers


def _agy_matching_current_subject(raw_accounts, current_account, email):
    """Return currentAccount's subject for an email-only saved row when emails match and no saved row owns it."""
    if not email or not isinstance(current_account, dict):
        return None
    cur_sub = current_account.get("subject").strip() if isinstance(current_account.get("subject"), str) and current_account.get("subject").strip() else None
    cur_em = _agy_norm_email(current_account.get("email"))
    if not cur_sub or not cur_em or cur_em != email:
        return None
    explicit_subs = {
        acct.get("subject").strip()
        for acct in (raw_accounts or ())
        if isinstance(acct, dict) and isinstance(acct.get("subject"), str) and acct.get("subject").strip()
    }
    return None if cur_sub in explicit_subs else cur_sub


def _active_antigravity_account_key(now=None):
    """Best-effort canonical account_key for the local host's active Antigravity account, else None."""
    try:
        data = _orca_list()
        agy = (data or {}).get("antigravity")
        if isinstance(agy, dict) and agy.get("accounts"):
            accts = [a for a in agy["accounts"] if isinstance(a, dict)]
            raw_active_id = agy.get("activeAccountId") or agy.get("selectedAccountId")
            active_id = raw_active_id.strip() if isinstance(raw_active_id, str) and raw_active_id.strip() else None
            current = agy.get("currentAccount") if isinstance(agy.get("currentAccount"), dict) else {}
            cur_sub = current.get("subject").strip() if isinstance(current.get("subject"), str) and current.get("subject").strip() else None
            cur_em = _agy_norm_email(current.get("email"))
            matched = next(
                (a for a in accts if active_id and isinstance(a.get("id"), str) and a.get("id").strip() == active_id),
                None,
            )
            if matched is None and cur_em:
                matched = next((a for a in accts if _agy_norm_email(a.get("email")) == cur_em), None)
            if matched is not None:
                m_sub = matched.get("subject").strip() if isinstance(matched.get("subject"), str) and matched.get("subject").strip() else None
                m_em = _agy_norm_email(matched.get("email"))
                usable_cur_sub = None if m_sub else _agy_matching_current_subject(accts, current, m_em)
                return antigravity_account_key(m_sub or usable_cur_sub, m_em)
            return antigravity_account_key(cur_sub, cur_em)
    except Exception:
        pass
    _st, _pools, identity, _obs = _read_agy_telemetry_file(
        os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE,
        time.time() if now is None else now,
    )
    return (identity or {}).get("account_key")


def _match_agy_saved_account(saved, account_id=None, subject=None, email=None, account_key=None):
    """Match an account reference against saved Orca Antigravity accounts by id, subject, or email."""
    if account_id:
        for entry in saved:
            if entry["id"] == account_id:
                return entry
    aliases = _agy_key_aliases(subject=subject, email=email, account_key=account_key)
    if not aliases:
        return None
    for entry in saved:
        if entry["aliases"] & aliases:
            return entry
    return None


def _parse_saved_agy_accounts(raw_accounts, current_account=None):
    """Normalize Orca antigravity.accounts rows into [{id, subject, email, account_key, aliases}]."""
    rows = [acct for acct in (raw_accounts or ()) if isinstance(acct, dict)]
    saved = []
    for acct in rows:
        acct_id = acct.get("id")
        if not isinstance(acct_id, str) or not acct_id.strip():
            continue
        sub = acct.get("subject").strip() if isinstance(acct.get("subject"), str) and acct.get("subject").strip() else None
        em = _agy_norm_email(acct.get("email"))
        key = antigravity_account_key(sub, em)
        if not key:
            continue
        aliases = _agy_key_aliases(subject=sub, email=em, account_key=key)
        if sub is None:
            cur_sub = _agy_matching_current_subject(rows, current_account, em)
            if cur_sub:
                aliases.add(cur_sub)
        saved.append({
            "id": acct_id.strip(),
            "subject": sub,
            "email": em,
            "account_key": key,
            "aliases": aliases,
        })
    return saved


def orca_antigravity_accounts(now=None):
    """Managed Antigravity accounts from Orca, enriched with fresh peer hosts/*/antigravity-quota.json
    readings and per-account antigravity-accounts.last-good.json cache.

    Never infers 0% used for accounts marked 'not-read' or missing readings.
    Returns None when Orca lists no managed Antigravity accounts or the call fails.
    """
    try:
        now = time.time() if now is None else now
        result = _orca_list()
        agy_block = (result or {}).get("antigravity")
        if not isinstance(agy_block, dict) or not isinstance(agy_block.get("accounts"), list):
            return None
        saved = _parse_saved_agy_accounts(agy_block["accounts"], agy_block.get("currentAccount"))
        if not saved:
            return None

        current = agy_block.get("currentAccount") if isinstance(agy_block.get("currentAccount"), dict) else {}
        active_id = agy_block.get("activeAccountId") or agy_block.get("selectedAccountId")
        active_entry = _match_agy_saved_account(
            saved, account_id=active_id, subject=current.get("subject"), email=current.get("email"),
        )
        active_id = active_entry["id"] if active_entry else (active_id if isinstance(active_id, str) else None)
        active_key = active_entry["account_key"] if active_entry else antigravity_account_key(
            current.get("subject"), current.get("email"),
        )

        switch_state = _load_agy_switch_state(now)
        raw_pools = {entry["account_key"]: {} for entry in saved}
        unsaved_active_pools = {}
        active_in_saved = active_entry is not None
        inactive_max_age = load_config()["last_good_max_age_min"] * 60
        rate_limits = (result or {}).get("rateLimits") if isinstance((result or {}).get("rateLimits"), dict) else {}
        for item in rate_limits.get("antigravityAccounts") or []:
            if not isinstance(item, dict):
                continue
            matched = _match_agy_saved_account(saved, account_id=item.get("accountId"), email=item.get("email"))
            if matched:
                is_item_active = bool(item.get("active")) or (matched["account_key"] == active_key)
                max_age = MAX_AGE if is_item_active else inactive_max_age
                _merge_agy_pool_readings(
                    raw_pools[matched["account_key"]],
                    _agy_pools_from_orca_rate_limits(
                        item.get("rateLimits"), now, max_age_sec=max_age, strict_lt=(not is_item_active),
                    ),
                )
        active_rl_pools = _agy_pools_from_orca_rate_limits(rate_limits.get("antigravity"), now, max_age_sec=MAX_AGE)
        if active_key and active_key in raw_pools:
            _merge_agy_pool_readings(raw_pools[active_key], active_rl_pools)
        elif not active_in_saved:
            _merge_agy_pool_readings(unsaved_active_pools, active_rl_pools)

        tele_path = os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
        tele_status, tele_pools, tele_id, tele_obs = _read_agy_telemetry_file(tele_path, now)
        if tele_status == "ok" and tele_pools:
            if tele_id and tele_id.get("account_key"):
                matched = _match_agy_saved_account(
                    saved,
                    subject=tele_id.get("account_subject"),
                    email=tele_id.get("account_email"),
                    account_key=tele_id.get("account_key"),
                )
                if matched:
                    _merge_agy_pool_readings(raw_pools[matched["account_key"]], tele_pools)
                elif not active_in_saved and active_key and _agy_keys_match(active_key, tele_id.get("account_key")):
                    _merge_agy_pool_readings(unsaved_active_pools, tele_pools)
            else:
                last_sw = switch_state.get("last_switch_at")
                if last_sw is None or (tele_obs is not None and tele_obs > last_sw):
                    if active_key and active_key in raw_pools:
                        _merge_agy_pool_readings(raw_pools[active_key], tele_pools)
                    elif not active_in_saved:
                        _merge_agy_pool_readings(unsaved_active_pools, tele_pools)

        for _peer_host, _peer_path, peer_pools, peer_id in (*_scan_peer_agy_quotas(now), *_read_peer_agy_stdin(now)):
            matched = _match_agy_saved_account(
                saved,
                subject=peer_id.get("account_subject"),
                email=peer_id.get("account_email"),
                account_key=peer_id.get("account_key"),
            )
            if matched:
                _merge_agy_pool_readings(raw_pools[matched["account_key"]], peer_pools)

        broken_keys = set(switch_state["broken_accounts"])
        effective_broken = set(broken_keys)
        for entry in saved:
            if entry["aliases"] & broken_keys:
                effective_broken.add(entry["account_key"])
        good_pools = carry_antigravity_account_readings(raw_pools, now=now, drop_keys=effective_broken)

        accounts_out, others, unread = [], [], []
        for entry in saved:
            key = entry["account_key"]
            pools = dict(good_pools.get(key) or {})
            for pool_name, resets in read_banners(now, account_key=entry["aliases"]).items():
                pools[pool_name] = {"pct": 100.0, "resets_at": resets, "observed_at": now, "source": "banner"}
            is_active = key == active_key
            is_broken = key in effective_broken
            row = {
                "id": entry["id"], "account_key": key, "email": entry["email"],
                "subject": entry["subject"], "aliases": entry["aliases"],
                "active": is_active, "pools": pools, "auth_broken": is_broken,
            }
            accounts_out.append(row)
            if is_broken or not pools:
                unread.append(key)
            if not is_active and not is_broken and pools:
                others.append(row)

        if active_in_saved:
            active_pools = next((a["pools"] for a in accounts_out if a["active"]), None)
        else:
            unsaved_aliases = _agy_key_aliases(
                subject=current.get("subject"), email=current.get("email"), account_key=active_key,
            )
            for pool_name, resets in read_banners(now, account_key=unsaved_aliases or None).items():
                unsaved_active_pools[pool_name] = {"pct": 100.0, "resets_at": resets, "observed_at": now, "source": "banner"}
            active_pools = unsaved_active_pools or None
        active_aliases = set(active_entry["aliases"]) if active_entry else _agy_key_aliases(
            subject=current.get("subject"), email=current.get("email"), account_key=active_key,
        )
        return {
            "active": active_pools or None,
            "active_id": active_id,
            "active_in_saved": active_in_saved,
            "active_account_key": active_key,
            "active_email": active_entry["email"] if active_entry else _agy_norm_email(current.get("email")),
            "active_subject": active_entry["subject"] if active_entry else (
                current.get("subject").strip() if isinstance(current.get("subject"), str) and current.get("subject").strip() else None
            ),
            "active_aliases": active_aliases,
            "accounts": accounts_out,
            "others": others,
            "unread": unread,
            "auth_broken": effective_broken,
        }
    except Exception:
        return None


def _active_agy_pause(provider, model, now, include_runtime=True, account_key=None):
    """Query active_pause for Antigravity with optional account_key; tolerates 3-arg test stubs."""
    try:
        return active_pause(
            provider, model, now,
            include_runtime=include_runtime,
            account_key=account_key,
        )
    except TypeError:
        return active_pause(provider, model, now)


def _agy_account_paused(pool, account_key, now, include_runtime=True):
    """Return active pause covering Antigravity pool for account_key, else None."""
    if not pool:
        return None
    return _active_agy_pause(
        f"antigravity/{pool}", None, now,
        include_runtime=include_runtime, account_key=account_key,
    )


def _verify_antigravity_switch(target_account, pool, now, ceiling=None, prev_id=None, prev_aliases=None,
                               live_clock=True):
    """Verify the newly selected Antigravity account via `orca account list --json` only (zero agy calls).
    Requires activeAccountId == target, chatAgySignedOut is False, rateLimits.antigravity.status == 'ok',
    reading metadata not naming the previous account, and requested pool present with headroom."""
    target_id = (target_account or {}).get("id")
    if not target_id:
        return False, None, "missing target account id"
    target_aliases = (target_account or {}).get("aliases") or _agy_key_aliases(
        subject=(target_account or {}).get("subject"),
        email=(target_account or {}).get("email"),
        account_key=(target_account or {}).get("account_key"),
    )
    ok, pools, err, _matched = _poll_orca_agy_ok(
        target_id, target_aliases, now, live_clock=live_clock,
        pool=pool, ceiling=ceiling,
        forbidden_id=prev_id, forbidden_aliases=prev_aliases,
        timeout_sec=AGY_VERIFY_TIMEOUT_SEC,
    )
    return ok, pools, err


def _rank_agy_switch_candidates(accts, pool, ceiling, active_headroom, active_urgent, min_adv,
                                in_cooldown, last_from, now):
    """Filter and rank non-active Antigravity accounts eligible as switch targets for pool."""
    ranked = []
    for cand in accts.get("others") or []:
        c_key = cand["account_key"]
        c_aliases = cand.get("aliases") or _agy_key_aliases(
            subject=cand.get("subject"), email=cand.get("email"), account_key=c_key,
        )
        c_reading = (cand.get("pools") or {}).get(pool)
        if not c_reading or _percent_used(c_reading.get("pct")) is None:
            continue
        if _agy_account_paused(pool, c_aliases, now) or pool in read_banners(now, account_key=c_aliases):
            continue
        c_used = float(c_reading["pct"])
        if c_used >= ceiling:
            continue
        c_headroom = max(ceiling - c_used, 0.0)
        if not active_urgent and (c_headroom - (active_headroom or 0.0)) < min_adv:
            continue
        if in_cooldown and last_from == c_key:
            continue
        ranked.append((c_headroom, epoch(c_reading.get("observed_at")) or 0.0, cand))
    ranked.sort(key=lambda item: (-item[0], -item[1]))
    return ranked


def _confirm_active_agy_account_id():
    """Query `orca account list --json` to verify which Antigravity account id is currently active."""
    try:
        result = _orca_list()
        agy = (result or {}).get("antigravity")
        if not isinstance(agy, dict):
            return False, None
        saved = _parse_saved_agy_accounts(agy.get("accounts") or [], agy.get("currentAccount"))
        current = agy.get("currentAccount") if isinstance(agy.get("currentAccount"), dict) else {}
        active_id = agy.get("activeAccountId") or agy.get("selectedAccountId")
        matched = _match_agy_saved_account(
            saved, account_id=active_id, subject=current.get("subject"), email=current.get("email"),
        )
        if matched:
            return True, matched["id"]
        if isinstance(active_id, str) and active_id.strip():
            return True, active_id.strip()
        return False, None
    except Exception:
        return False, None


def _rollback_agy_account(prev_id, prev_key, failed_cand, failure_reason, now, live_clock=True, prev_aliases=None):
    """Roll back to prev_id and verify via `orca account list --json` that prev_id is active, signed in and ok.

    Never logs 'rolled back' unless verified. Persists non-expiring rollback_failed when rollback
    select or post-rollback verification fails. Returns (verified_bool, fail_reason_or_None)."""
    failed_key = (failed_cand or {}).get("account_key")
    failed_id = str((failed_cand or {}).get("id") or "unknown")
    _mark_agy_account_broken(failed_key, failure_reason or "verification failed", now)
    rb_err = None
    try:
        rb = subprocess.run(
            [ORCA, "account", "select", "--agent", "antigravity", "--account", prev_id],
            capture_output=True, text=True, timeout=AGY_SELECT_TIMEOUT_SEC,
        )
        if rb.returncode != 0:
            rb_err = f"rollback select exited {rb.returncode}"
    except (OSError, subprocess.SubprocessError) as exc:
        rb_err = f"rollback select failed ({type(exc).__name__})"
    eff_prev_aliases = set(prev_aliases or set())
    if prev_key:
        eff_prev_aliases |= _agy_key_aliases(account_key=prev_key)
    ok_confirm, pools, confirm_err, matched_acct = _poll_orca_agy_ok(
        prev_id, eff_prev_aliases, now, live_clock=live_clock,
        forbidden_id=(failed_id if failed_id != prev_id else None),
        forbidden_aliases=(failed_cand or {}).get("aliases"),
        timeout_sec=AGY_ROLLBACK_VERIFY_TIMEOUT_SEC,
    )
    if ok_confirm:
        if not _clear_agy_rollback_failed(now):
            return False, "cannot clear switch state after rollback"
        if pools:
            acct_info = matched_acct or {"id": prev_id, "account_key": prev_key}
            done_now = time.time() if live_clock else now
            if acct_info.get("account_key"):
                carry_antigravity_account_readings({acct_info["account_key"]: pools}, now=done_now)
            _update_agy_host_telemetry(acct_info, pools, done_now)
        suffix = f" (verified active despite {rb_err})" if rb_err else ""
        print(f"usage-gate: antigravity switch to {failed_id[:8]} failed ({failure_reason}), "
              f"rolled back to {prev_id[:8]}{suffix}", file=sys.stderr)
        return True, None
    _ok_id, cur_id = _confirm_active_agy_account_id()
    if rb_err is None:
        rb_err = confirm_err or (
            f"active account remained {str(cur_id)[:8]} instead of {prev_id[:8]}"
            if _ok_id else "cannot verify active account after rollback"
        )
    _record_agy_rollback_failed(prev_id, prev_key, cur_id, rb_err, now)
    print(f"usage-gate: antigravity rollback to {prev_id[:8]} FAILED ({rb_err}); blocking antigravity",
          file=sys.stderr)
    return False, rb_err


def _attempt_agy_candidate_switch(active_id, active_key, active_aliases, cand, pool, ceiling, reason, now,
                                  live_clock=True):
    """Run pending_switch journal + select + verify + verified-rollback for one candidate.
    Returns ('switched', result_dict) | ('rollback_failed', err_str) | ('state_unwritable', None) | ('continue', None)."""
    sw_state = _load_agy_switch_state(now)
    sw_state["pending_switch"] = {
        "from_id": active_id,
        "from_key": active_key,
        "to_id": cand["id"],
        "to_key": cand["account_key"],
        "started_at": now,
    }
    if not _save_agy_switch_state(sw_state):
        return "state_unwritable", None

    select_err = None
    try:
        done = subprocess.run(
            [ORCA, "account", "select", "--agent", "antigravity", "--account", cand["id"]],
            capture_output=True, text=True, timeout=AGY_SELECT_TIMEOUT_SEC,
        )
        if done.returncode != 0:
            select_err = f"account select exited {done.returncode}"
    except (OSError, subprocess.SubprocessError) as exc:
        select_err = f"account select failed ({type(exc).__name__})"

    if select_err is not None:
        ok_confirm, cur_id = _confirm_active_agy_account_id()
        if ok_confirm and cur_id == active_id:
            if not _clear_agy_rollback_failed(now):
                return "state_unwritable", None
            print(f"usage-gate: antigravity select {cand['id'][:8]} failed ({select_err}); "
                  f"confirmed still on {active_id[:8]}", file=sys.stderr)
            return "continue", None
        if ok_confirm and cur_id == cand["id"]:
            ok, verified_pools, err = _verify_antigravity_switch(
                cand, pool, now, ceiling=ceiling, prev_id=active_id, prev_aliases=active_aliases,
                live_clock=live_clock,
            )
            if ok:
                done_now = time.time() if live_clock else now
                _record_agy_switch(active_key, cand["account_key"], done_now)
                carry_antigravity_account_readings({cand["account_key"]: verified_pools}, now=done_now)
                _update_agy_host_telemetry(cand, verified_pools, done_now)
                print(f"usage-gate: antigravity account {active_id[:8]} ({reason}), "
                      f"switched to {cand['id'][:8]} (verified after {select_err})", file=sys.stderr)
                return "switched", {
                    "account_id": cand["id"], "account_key": cand["account_key"],
                    "email": cand.get("email"), "subject": cand.get("subject"),
                    "pools": verified_pools, "switched_from": active_key,
                }
            rb_ok, rb_err = _rollback_agy_account(
                active_id, active_key, cand, err or select_err, now,
                live_clock=live_clock, prev_aliases=active_aliases,
            )
            return ("continue", None) if rb_ok else ("rollback_failed", rb_err)
        rb_ok, rb_err = _rollback_agy_account(
            active_id, active_key, cand, select_err, now,
            live_clock=live_clock, prev_aliases=active_aliases,
        )
        return ("continue", None) if rb_ok else ("rollback_failed", rb_err)

    ok, verified_pools, err = _verify_antigravity_switch(
        cand, pool, now, ceiling=ceiling, prev_id=active_id, prev_aliases=active_aliases,
        live_clock=live_clock,
    )
    if ok:
        done_now = time.time() if live_clock else now
        _record_agy_switch(active_key, cand["account_key"], done_now)
        carry_antigravity_account_readings({cand["account_key"]: verified_pools}, now=done_now)
        _update_agy_host_telemetry(cand, verified_pools, done_now)
        new_pct = (verified_pools.get(pool) or {}).get("pct")
        pct_note = f" ({pool} at {new_pct:g}%)" if new_pct is not None else ""
        print(f"usage-gate: antigravity account {active_id[:8]} ({reason}), "
              f"switched to {cand['id'][:8]}{pct_note}", file=sys.stderr)
        return "switched", {
            "account_id": cand["id"], "account_key": cand["account_key"],
            "email": cand.get("email"), "subject": cand.get("subject"),
            "pools": verified_pools, "switched_from": active_key,
        }
    rb_ok, rb_err = _rollback_agy_account(
        active_id, active_key, cand, err or "auth check failed", now,
        live_clock=live_clock, prev_aliases=active_aliases,
    )
    return ("continue", None) if rb_ok else ("rollback_failed", rb_err)


def maybe_switch_antigravity_account(pool, ceiling=None, now=None, host=None, accounts=None, live_clock=None):
    """Switch the local host's active Orca Antigravity account when warranted and safe.

    Guardrails:
    1. Never switches for remote --host queries, when rollback_failed/pending_switch is active,
       when the active account is not in Orca's saved list, or when a live Antigravity worker
       is active (or worker state is unreadable).
    2. Serialized via a non-blocking exclusive flock held for the entire switch/verify/rollback
       sequence, with a crash-safe pending_switch journal saved before the first select.
    3. Only switches when active pool is blocked/paused/exhausted/broken, OR below low_headroom_pct
       while another measured healthy account has >=10pp more headroom (anti-thrash + cooldown).
    4. Never treats 'not-read' / unread accounts as 0% used.
    5. Verifies via `orca account list --json` only (zero agy calls) and persists non-expiring
       rollback_failed if rollback cannot be verified.
    """
    if remote_host(host):
        return None
    if live_clock is None:
        live_clock = now is None
    now = time.time() if now is None else now
    if ceiling is None:
        ceiling = ceiling_for("antigravity")
    pool = pool or "gemini-flash"
    accts = accounts if accounts is not None else orca_antigravity_accounts(now=now)
    if not accts or not accts.get("active_in_saved") or len(accts.get("accounts") or []) < 2:
        return None
    active_id, active_key = accts.get("active_id"), accts.get("active_account_key")
    if not active_id or not active_key:
        return None
    active_aliases = set(accts.get("active_aliases") or ()) or _agy_key_aliases(
        subject=accts.get("active_subject"), email=accts.get("active_email"), account_key=active_key,
    )
    active_reading = (accts.get("active") or {}).get(pool)
    active_pause_hit = _agy_account_paused(pool, active_aliases, now)
    active_banner_hit = pool in read_banners(now, account_key=active_aliases)
    active_used = active_reading["pct"] if active_reading else None
    active_headroom = (
        0.0 if (active_pause_hit or active_banner_hit)
        else (max(ceiling - active_used, 0.0) if active_used is not None else None)
    )
    active_urgent = bool(
        active_pause_hit or active_banner_hit
        or (active_used is not None and active_used >= ceiling)
        or active_key in (accts.get("auth_broken") or set())
    )
    if not active_urgent and not (active_headroom is not None and active_headroom < low_headroom_floor()):
        return None

    live = live_workers("antigravity")
    if live is None or len(live) > 0:
        print(f"usage-gate: skipping antigravity account switch while {len(live) if live is not None else 'unknown'} "
              f"live worker(s) active", file=sys.stderr)
        return None

    with _agy_switch_lock(exclusive=True) as lock:
        if not lock:
            if lock.busy:
                return {"switch_in_progress": True}
            return {"switch_lock_error": lock.error or "cannot open lock"}
        sw_state = _load_agy_switch_state(now)
        if sw_state.get("rollback_failed"):
            if not _maybe_recover_agy_rollback_failed(sw_state["rollback_failed"], now, allow_switch=True, live_clock=live_clock):
                return {"rollback_failed": True, **sw_state["rollback_failed"]}
            sw_state = _load_agy_switch_state(now)
        cfg = load_config()
        min_adv = float(cfg.get("antigravity_switch_min_advantage_pct", AGY_SWITCH_MIN_ADVANTAGE_PCT))
        cooldown = float(cfg.get("antigravity_switch_cooldown_sec", AGY_SWITCH_COOLDOWN_SEC))
        in_cooldown = sw_state["last_switch_at"] is not None and 0 <= now - sw_state["last_switch_at"] < cooldown
        if in_cooldown and not active_urgent:
            return None

        ranked = _rank_agy_switch_candidates(
            accts, pool, ceiling, active_headroom, active_urgent, min_adv,
            in_cooldown, sw_state.get("last_switch_from"), now,
        )
        if not ranked:
            return None

        reason = (
            "account paused or bannered" if (active_pause_hit or active_banner_hit)
            else f"{pool} at {active_used:g}%" if active_used is not None else "auth broken"
        )
        for _cand_hr, _cand_obs, cand in ranked:
            outcome, payload = _attempt_agy_candidate_switch(
                active_id, active_key, active_aliases, cand, pool, ceiling, reason, now, live_clock=live_clock,
            )
            if outcome == "switched":
                return payload
            if outcome == "state_unwritable":
                return None
            if outcome == "rollback_failed":
                rb_state = _load_agy_switch_state(now).get("rollback_failed") or {}
                return {"rollback_failed": True, **rb_state, "reason": payload}
    return None


def antigravity_combined(pool, ceiling, reserve, now, accounts=None):
    """Combined headroom across all saved Orca Antigravity accounts with a real reading for pool."""
    accts = accounts if accounts is not None else orca_antigravity_accounts(now=now)
    if not accts:
        return None
    entries = []
    for entry in accts.get("accounts") or []:
        if entry.get("auth_broken"):
            continue
        reading = (entry.get("pools") or {}).get(pool)
        if not reading or _percent_used(reading.get("pct")) is None:
            continue
        aliases = entry.get("aliases") or _agy_key_aliases(
            subject=entry.get("subject"), email=entry.get("email"), account_key=entry["account_key"],
        )
        paused = bool(_agy_account_paused(pool, aliases, now)) or (pool in read_banners(now, account_key=aliases))
        entries.append((entry["account_key"], reading, paused))
    if not entries:
        return None
    rooms = [0.0 if paused else max(ceiling - r["pct"], 0.0) for _k, r, paused in entries]
    per_day = sum(
        room / (max((float(r["resets_at"]) - now) / 86400, MIN_DAYS) if r.get("resets_at") else 7.0)
        for room, (_k, r, _p) in zip(rooms, entries)
    )
    out = {
        "accounts": len(entries),
        "headroom": round(max(sum(rooms) - reserve, 0.0), 1),
        "pace": round(per_day, 1),
        "unread": list(accts.get("unread") or []),
    }
    if len(entries) > 1:
        out["all_accounts_exhausted"] = all(paused or r["pct"] >= ceiling for _k, r, paused in entries)
        future_resets = []
        for _k, r, _p in entries:
            rt = epoch(r.get("resets_at"))
            if rt is not None and math.isfinite(rt) and rt > now:
                future_resets.append(rt)
        if future_resets:
            out["earliest_resets_at"] = min(future_resets)
    return out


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
    Falls back to a bounded CLAUDE_POOL_COOLDOWN_DEFAULT_SEC when no future reset time is present
    or the parsed reset time exceeds CLAUDE_POOL_COOLDOWN_MAX_SEC.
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
    max_until = now + CLAUDE_POOL_COOLDOWN_MAX_SEC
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
            delta = days * 86400 + hours * 3600 + minutes * 60
            if 0 < delta <= CLAUDE_POOL_COOLDOWN_MAX_SEC:
                until = now + delta
    if until is None or not math.isfinite(until) or until <= now or until > max_until:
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
            "provider": "claude",
            "account": org,
            "account_key": org,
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


def _mask_agy_account(account_key, email=None, subject=None):
    """Non-secret, uniquely distinguishable display label for an Antigravity account."""
    masked_email = None
    norm_em = _agy_norm_email(email)
    if norm_em and "@" in norm_em:
        local_part, domain = norm_em.split("@", 1)
        prefix = local_part[:2] if len(local_part) >= 2 else local_part[:1]
        masked_email = f"{prefix}***@{domain}"
    sub = subject.strip() if isinstance(subject, str) and subject.strip() else None
    if sub:
        return f"{sub[:8]} ({masked_email})" if masked_email else sub[:8]
    if norm_em:
        digest = hashlib.sha256(norm_em.encode("utf-8")).hexdigest()[:8]
        return f"{digest} ({masked_email})" if masked_email else digest
    raw = str(account_key or "unknown")
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:8] if "@" in raw else raw[:8]


def _extract_raw_agy_resets(raw_pools):
    """Return earliest valid reset timestamp from raw telemetry pools dict, else None."""
    resets = []
    if not isinstance(raw_pools, dict):
        return None
    for entry in raw_pools.values():
        if not isinstance(entry, dict):
            continue
        for key in ("weekly_resets_at", "five_hour_resets_at", "resets_at"):
            ts = _usage_epoch(entry.get(key))
            if ts is not None and math.isfinite(ts):
                resets.append(ts)
    return min(resets) if resets else None


def _inspect_agy_quota_file(path, now, source_tag=None):
    """Inspect a host-telemetry.json or hosts/<host>/antigravity-quota.json file for pool views.

    Preserves identity and observed_at on stale files so pools degrades cleanly to 'stale'
    instead of losing the account or crashing on corrupt JSON.
    """
    if not path or not os.path.isfile(path):
        return {"status": "missing", "pools": {}, "identity": None, "observed_at": None, "stale_resets_at": None, "error": None}
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, TypeError) as exc:
        return {
            "status": "corrupt",
            "pools": {},
            "identity": None,
            "observed_at": None,
            "stale_resets_at": None,
            "error": f"unreadable or invalid JSON ({type(exc).__name__})",
        }
    if not isinstance(data, dict) or data.get("schema") != 1 or not isinstance(data.get("agy"), dict):
        return {"status": "invalid", "pools": {}, "identity": None, "observed_at": None, "stale_resets_at": None, "error": None}
    agy = data["agy"]
    observed_at = None
    for raw_ts in (agy.get("updated_at_epoch"), agy.get("updated_at"), data.get("generated_at_epoch"), data.get("generated_at")):
        parsed = epoch(raw_ts)
        if parsed is not None and math.isfinite(parsed):
            observed_at = parsed
            break
    sub = agy.get("account_subject").strip() if isinstance(agy.get("account_subject"), str) and agy.get("account_subject").strip() else None
    em = _agy_norm_email(agy.get("account_email"))
    raw_key = agy.get("account_key")
    key = antigravity_account_key(sub, em) or (
        raw_key.strip().lower() if isinstance(raw_key, str) and "@" in raw_key and raw_key.strip()
        else (raw_key.strip() if isinstance(raw_key, str) and raw_key.strip() else None)
    )
    identity = {"account_subject": sub, "account_email": em, "account_key": key} if (sub or em or key) else None
    raw_pools = agy.get("pools") if isinstance(agy.get("pools"), dict) else {}
    stale_resets = _extract_raw_agy_resets(raw_pools)
    if observed_at is None or not (-5 <= now - observed_at <= MAX_AGE):
        return {
            "status": "stale",
            "pools": {},
            "identity": identity,
            "observed_at": observed_at,
            "stale_resets_at": stale_resets,
            "error": None,
        }
    if agy.get("signed_in") is False:
        return {
            "status": "signed_out",
            "pools": {},
            "identity": identity,
            "observed_at": observed_at,
            "stale_resets_at": stale_resets,
            "error": None,
        }
    pools = {}
    for raw_key_name, entry in raw_pools.items():
        mapped = _agy_pool_key(raw_key_name)
        if mapped is None:
            continue
        reading = _agy_window_reading(entry, observed_at, now)
        if reading is None:
            continue
        if source_tag is not None:
            reading["source"] = source_tag
        if mapped == "gemini":
            pools.setdefault("gemini-flash", dict(reading))
            pools.setdefault("gemini-pro", dict(reading))
        else:
            pools[mapped] = reading
    if not pools and raw_pools:
        return {
            "status": "stale",
            "pools": {},
            "identity": identity,
            "observed_at": observed_at,
            "stale_resets_at": stale_resets,
            "error": None,
        }
    return {
        "status": "ok",
        "pools": pools,
        "identity": identity,
        "observed_at": observed_at,
        "stale_resets_at": stale_resets,
        "error": None,
    }


def _agy_registry_upsert(entries, subject=None, email=None, account_key=None, account_id=None):
    """Find or create a canonical account bucket, merging alias-linked buckets if a later source links them."""
    sub = subject.strip() if isinstance(subject, str) and subject.strip() else None
    em = _agy_norm_email(email)
    key = antigravity_account_key(sub, em) or (
        account_key.strip().lower() if isinstance(account_key, str) and "@" in account_key and account_key.strip()
        else (account_key.strip() if isinstance(account_key, str) and account_key.strip() else None)
    )
    aid = account_id.strip() if isinstance(account_id, str) and account_id.strip() else None
    aliases = _agy_key_aliases(subject=sub, email=em, account_key=key)
    if not aliases and not aid:
        return None
    matches = [
        item for item in entries
        if (aid and item.get("id") == aid) or (aliases and (item["aliases"] & aliases))
    ]
    if not matches:
        item = {
            "id": aid,
            "subject": sub,
            "email": em,
            "account_key": key or aid,
            "aliases": set(aliases),
            "hosts": set(),
            "signed_out_hosts": set(),
            "pools": {},
            "stale_observed_at": None,
            "stale_resets_at": None,
            "signed_out_observed_at": None,
            "saved": False,
        }
        entries.append(item)
        return item
    primary = matches[0]
    for extra in matches[1:]:
        if extra.get("id") and not primary.get("id"):
            primary["id"] = extra["id"]
        if extra.get("subject") and not primary.get("subject"):
            primary["subject"] = extra["subject"]
        if extra.get("email") and not primary.get("email"):
            primary["email"] = extra["email"]
        primary["aliases"] |= extra["aliases"]
        primary["hosts"] |= extra["hosts"]
        primary["signed_out_hosts"] |= extra["signed_out_hosts"]
        primary["saved"] = primary["saved"] or extra["saved"]
        _merge_agy_pool_readings(primary["pools"], extra["pools"])
        for ts_field in ("stale_observed_at", "signed_out_observed_at"):
            if extra[ts_field] is not None and (primary[ts_field] is None or extra[ts_field] > primary[ts_field]):
                primary[ts_field] = extra[ts_field]
        if extra["stale_resets_at"] is not None and primary["stale_resets_at"] is None:
            primary["stale_resets_at"] = extra["stale_resets_at"]
        entries.remove(extra)
    if aid and not primary.get("id"):
        primary["id"] = aid
    if sub and not primary.get("subject"):
        primary["subject"] = sub
    if em and not primary.get("email"):
        primary["email"] = em
    primary["aliases"] |= aliases
    canon = antigravity_account_key(primary.get("subject"), primary.get("email"))
    if canon:
        primary["account_key"] = canon
        primary["aliases"].add(canon)
    return primary


def _record_agy_stale_meta(bucket, observed_at=None, resets_at=None):
    """Track newest stale observed_at and associated reset time without inventing live usage."""
    if observed_at is not None and math.isfinite(observed_at):
        if bucket["stale_observed_at"] is None or observed_at > bucket["stale_observed_at"]:
            bucket["stale_observed_at"] = observed_at
            if resets_at is not None and math.isfinite(resets_at):
                bucket["stale_resets_at"] = resets_at
    elif resets_at is not None and math.isfinite(resets_at) and bucket["stale_resets_at"] is None:
        bucket["stale_resets_at"] = resets_at


def _ingest_agy_orca_accounts(entries, now):
    """Populate registry from `orca account list --json` when available. Returns active meta dict."""
    active_meta = {
        "active_id": None, "active_account_key": None, "active_email": None,
        "active_subject": None, "active_in_saved": False,
    }
    try:
        result = _orca_list()
    except Exception:
        return active_meta
    agy_block = (result or {}).get("antigravity")
    if not isinstance(agy_block, dict) or not isinstance(agy_block.get("accounts"), list):
        return active_meta
    saved = _parse_saved_agy_accounts(agy_block["accounts"], agy_block.get("currentAccount"))
    for acct in saved:
        bucket = _agy_registry_upsert(
            entries, subject=acct["subject"], email=acct["email"],
            account_key=acct["account_key"], account_id=acct["id"],
        )
        if bucket is not None:
            bucket["aliases"] |= acct["aliases"]
            bucket["saved"] = True
    current = agy_block.get("currentAccount") if isinstance(agy_block.get("currentAccount"), dict) else {}
    active_id = agy_block.get("activeAccountId") or agy_block.get("selectedAccountId")
    active_entry = _match_agy_saved_account(
        saved, account_id=active_id, subject=current.get("subject"), email=current.get("email"),
    )
    active_id = active_entry["id"] if active_entry else (active_id if isinstance(active_id, str) else None)
    active_key = active_entry["account_key"] if active_entry else antigravity_account_key(
        current.get("subject"), current.get("email"),
    )
    active_aliases = set(active_entry["aliases"]) if active_entry else _agy_key_aliases(
        subject=current.get("subject"), email=current.get("email"), account_key=active_key,
    )
    active_meta.update({
        "active_id": active_id,
        "active_account_key": active_key,
        "active_email": active_entry["email"] if active_entry else _agy_norm_email(current.get("email")),
        "active_subject": active_entry["subject"] if active_entry else (
            current.get("subject").strip() if isinstance(current.get("subject"), str) and current.get("subject").strip() else None
        ),
        "active_aliases": active_aliases,
        "active_in_saved": active_entry is not None,
    })
    inactive_max_age = load_config()["last_good_max_age_min"] * 60
    rate_limits = (result or {}).get("rateLimits") if isinstance((result or {}).get("rateLimits"), dict) else {}
    for item in rate_limits.get("antigravityAccounts") or []:
        if not isinstance(item, dict):
            continue
        bucket = _agy_registry_upsert(entries, email=item.get("email"), account_id=item.get("accountId"))
        if bucket is None:
            continue
        is_act = bool(item.get("active")) or (active_key and bucket["account_key"] == active_key)
        rl_block = item.get("rateLimits")
        parsed = _agy_pools_from_orca_rate_limits(
            rl_block, now, max_age_sec=(MAX_AGE if is_act else inactive_max_age), strict_lt=(not is_act),
        )
        if parsed:
            _merge_agy_pool_readings(bucket["pools"], parsed)
        elif isinstance(rl_block, dict) and str(rl_block.get("status") or "").lower() == "ok":
            obs = _usage_epoch(rl_block.get("updatedAt"))
            wk = rl_block.get("weekly") if isinstance(rl_block.get("weekly"), dict) else {}
            _record_agy_stale_meta(bucket, observed_at=obs, resets_at=_usage_epoch(wk.get("resetsAt")))
    active_rl = _agy_pools_from_orca_rate_limits(rate_limits.get("antigravity"), now, max_age_sec=MAX_AGE)
    if active_rl and active_key:
        act_bucket = _agy_registry_upsert(
            entries, subject=active_meta["active_subject"], email=active_meta["active_email"],
            account_key=active_key, account_id=active_id,
        )
        if act_bucket is not None:
            _merge_agy_pool_readings(act_bucket["pools"], active_rl)
    return active_meta


def _ingest_agy_quota_source(entries, host_name, path, info, host_accounts, errors):
    """Merge one inspected host-telemetry or hosts/<host>/antigravity-quota.json result into entries."""
    status = info["status"]
    if status == "corrupt":
        errors.append({"path": path, "host": host_name, "error": info["error"]})
        return
    ident = info.get("identity")
    if not ident or not ident.get("account_key"):
        return
    bucket = _agy_registry_upsert(
        entries,
        subject=ident.get("account_subject"),
        email=ident.get("account_email"),
        account_key=ident.get("account_key"),
    )
    if bucket is None:
        return
    bucket["hosts"].add(host_name)
    host_accounts[host_name.lower()] = bucket["account_key"]
    if status == "ok" and info["pools"]:
        _merge_agy_pool_readings(bucket["pools"], info["pools"])
    elif status == "signed_out":
        bucket["signed_out_hosts"].add(host_name)
        obs = info.get("observed_at")
        if obs is not None and (bucket["signed_out_observed_at"] is None or obs > bucket["signed_out_observed_at"]):
            bucket["signed_out_observed_at"] = obs
    elif status == "stale":
        _record_agy_stale_meta(bucket, observed_at=info.get("observed_at"), resets_at=info.get("stale_resets_at"))


def _ingest_agy_last_good_cache(entries, base, now, errors):
    """Merge valid cached readings from antigravity-accounts.last-good.json; record stale/corrupt safely."""
    cache_path = os.path.join(base, "antigravity-accounts.last-good.json")
    try:
        with open(cache_path, encoding="utf-8") as handle:
            saved = json.load(handle)
    except FileNotFoundError:
        return
    except (OSError, ValueError, TypeError) as exc:
        errors.append({"path": cache_path, "host": this_host(), "error": f"unreadable or invalid JSON ({type(exc).__name__})"})
        return
    if not isinstance(saved, dict):
        errors.append({"path": cache_path, "host": this_host(), "error": "antigravity last-good cache must be a JSON object"})
        return
    limit = load_config()["last_good_max_age_min"] * 60
    for key, old_pools in saved.items():
        if not isinstance(key, str) or not key.strip() or not isinstance(old_pools, dict):
            continue
        em = _agy_norm_email(key) if "@" in key else None
        sub = None if em else key.strip()
        bucket = _agy_registry_upsert(entries, subject=sub, email=em, account_key=key.strip())
        if bucket is None:
            continue
        carried_pools = {}
        for pool_name, entry in old_pools.items():
            if not isinstance(entry, dict):
                continue
            t = epoch(entry.get("observed_at"))
            resets = epoch(entry.get("resets_at"))
            pct = _percent_used(entry.get("pct"))
            if (t is not None and math.isfinite(t) and 0 <= now - t < limit
                    and pct is not None and (resets is None or (math.isfinite(resets) and resets > now))):
                carried_pools[pool_name] = {**entry, "pct": pct, "observed_at": t, "resets_at": resets, "carried": True}
            else:
                _record_agy_stale_meta(bucket, observed_at=t, resets_at=resets)
        if carried_pools:
            _merge_agy_pool_readings(bucket["pools"], carried_pools)


def _collect_fleet_agy_accounts(now, state=None, include_orca=True, include_local_telemetry=None):
    """Aggregate all known Antigravity accounts across Orca, fleet hosts/*/antigravity-quota.json,
    local host-telemetry.json, and antigravity-accounts.last-good.json."""
    base = state or STATE
    entries = []
    errors = []
    host_accounts = {}
    active_meta = _ingest_agy_orca_accounts(entries, now) if include_orca else {
        "active_id": None, "active_account_key": None, "active_email": None,
        "active_subject": None, "active_in_saved": False,
    }
    hosts_dir = os.path.join(base, "hosts")
    try:
        host_names = sorted(os.listdir(hosts_dir))
    except OSError:
        host_names = []
    for name in host_names:
        host_file = os.path.join(hosts_dir, name, "antigravity-quota.json")
        if os.path.isfile(host_file):
            info = _inspect_agy_quota_file(host_file, now, source_tag=f"peer:{name} ({host_file})")
            _ingest_agy_quota_source(entries, name, host_file, info, host_accounts, errors)
    if include_local_telemetry is None:
        include_local_telemetry = _reads_local_agy_telemetry()
    if include_local_telemetry:
        tele_path = os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
        if os.path.isfile(tele_path):
            info = _inspect_agy_quota_file(tele_path, now, source_tag="host-telemetry")
            _ingest_agy_quota_source(entries, this_host(), tele_path, info, host_accounts, errors)
    _ingest_agy_last_good_cache(entries, base, now, errors)

    switch_state = _load_agy_switch_state(now) if base == STATE else {"broken_accounts": {}}
    broken_keys = set(switch_state.get("broken_accounts") or ())
    active_key = active_meta.get("active_account_key")
    # Re-resolve host_accounts after any alias merge upgraded an email key to a subject key.
    resolved_hosts = {}
    accounts_out = []
    for bucket in sorted(entries, key=lambda b: str(b["account_key"])):
        key = bucket["account_key"]
        for h in bucket["hosts"]:
            resolved_hosts[h.lower()] = key
        is_broken = bool(bucket["aliases"] & broken_keys) or key in broken_keys
        pools = {} if is_broken else dict(bucket["pools"])
        for pool_name, resets in read_banners(now, account_key=bucket["aliases"]).items():
            pools[pool_name] = {"pct": 100.0, "resets_at": resets, "observed_at": now, "source": "banner"}
        accounts_out.append({
            "id": bucket.get("id"),
            "account_key": key,
            "email": bucket.get("email"),
            "subject": bucket.get("subject"),
            "aliases": bucket["aliases"],
            "active": bool(active_key and _agy_keys_match(bucket["aliases"], active_key)),
            "saved": bucket["saved"],
            "hosts": sorted(bucket["hosts"]),
            "signed_out": bool(bucket["signed_out_hosts"]) and not pools,
            "signed_out_observed_at": bucket["signed_out_observed_at"],
            "stale_observed_at": bucket["stale_observed_at"],
            "stale_resets_at": bucket["stale_resets_at"],
            "pools": pools,
            "auth_broken": is_broken,
        })
    return {
        **active_meta,
        "accounts": accounts_out,
        "host_accounts": resolved_hosts,
        "errors": errors,
    }


def _agy_pool_row_summary(pool_name, reading, aliases, ceiling, reserve, now):
    """Build per-pool verdict/headroom dict for one Antigravity account pool."""
    pct = float(reading["pct"])
    resets_at = epoch(reading.get("resets_at"))
    observed_at = epoch(reading.get("observed_at"))
    paused = _agy_account_paused(pool_name, aliases, now)
    banner_hit = pool_name in read_banners(now, account_key=aliases)
    if paused:
        verdict, headroom_val, reason = "blocked", 0.0, paused_result(f"antigravity/{pool_name}", paused).get("reason")
    elif banner_hit:
        verdict, headroom_val, reason = "blocked", 0.0, "quota banner active"
    elif pct + reserve >= ceiling:
        verdict, headroom_val = "blocked", 0.0
        reason = f"{pool_name} above ceiling ({pct:g}% + {reserve:g}% >= {ceiling:g}%)"
    else:
        verdict = "allowed"
        headroom_val = round(max(ceiling - pct - reserve, 0.0), 1)
        reason = None
    days = max((float(resets_at) - now) / 86400, MIN_DAYS) if resets_at else 7.0
    return {
        "verdict": verdict,
        "weekly_used": pct,
        "headroom": headroom_val,
        "ceiling": ceiling,
        "pace": round(headroom_val / days, 1),
        "resets_at": resets_at,
        "resets_local": local(resets_at) if resets_at else None,
        "observed_at": observed_at,
        "reading_age_min": round((now - observed_at) / 60, 1) if observed_at is not None else None,
        "carried": bool(reading.get("carried")),
        "paused": bool(paused or banner_hit),
        "source": reading.get("source"),
        "reason": reason,
    }


def antigravity_subscription_pools(now=None, ceiling=None, reserve=0.0, state=None, role=None):
    """Aggregate all known Antigravity accounts (local + fleet hosts + last-good + Orca) for `pools`."""
    now = time.time() if now is None else now
    if ceiling is None:
        ceiling = ceiling_for("antigravity", role)
    fleet = _collect_fleet_agy_accounts(now, state=state)
    pools_out = {}
    for acct in fleet["accounts"]:
        key = acct["account_key"]
        aliases = acct["aliases"]
        per_pool = {}
        for pname in ("gemini-pro", "gemini-flash", "claude"):
            reading = (acct.get("pools") or {}).get(pname)
            if reading and _percent_used(reading.get("pct")) is not None:
                per_pool[pname] = _agy_pool_row_summary(pname, reading, aliases, ceiling, reserve, now)
        primary_pool = next((p for p in ("gemini-pro", "gemini-flash", "claude") if p in per_pool), None)
        primary = per_pool.get(primary_pool) if primary_pool else None
        pct = headroom_val = pace_val = resets_at = observed_at = None
        carried = False
        if acct.get("auth_broken"):
            verdict, reason = "blocked", "auth verification failed"
        elif primary is not None:
            verdict = primary["verdict"]
            pct = primary["weekly_used"]
            headroom_val = primary["headroom"]
            pace_val = primary["pace"]
            resets_at = primary["resets_at"]
            observed_at = primary["observed_at"]
            carried = primary["carried"]
            reason = primary["reason"]
        elif acct.get("signed_out"):
            verdict, reason = "blocked", "signed out"
            observed_at = acct.get("signed_out_observed_at")
        elif acct.get("stale_observed_at") is not None:
            verdict = "stale"
            observed_at = acct["stale_observed_at"]
            resets_at = acct.get("stale_resets_at")
            age_m = round((now - observed_at) / 60, 1)
            reason = f"stale reading ({age_m:g}m old)"
        else:
            verdict, reason = "unread", "not read yet"
        pools_out[key] = {
            "provider": "antigravity",
            "account": _mask_agy_account(key, email=acct.get("email"), subject=acct.get("subject")),
            "account_key": key,
            "account_id": acct.get("id"),
            "subject": acct.get("subject"),
            "hosts": acct["hosts"],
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
            "carried": carried,
            "signed_out": bool(acct.get("signed_out")),
            "auth_broken": bool(acct.get("auth_broken")),
            "primary_pool": primary_pool,
            "pools": per_pool,
            "reason": reason,
        }
    return {
        "pools": pools_out,
        "host_accounts": fleet["host_accounts"],
        "errors": fleet["errors"],
    }


def all_subscription_pools(now=None, claude_ceiling=None, agy_ceiling=None, reserve=0.0,
                           state=None, cooldowns_path=None, role=None):
    """Combined Claude + Antigravity subscription pools report (backwards-compatible with Claude keys)."""
    now = time.time() if now is None else now
    claude_rep = claude_subscription_pools(
        now=now, ceiling=claude_ceiling, reserve=reserve, state=state, cooldowns_path=cooldowns_path,
    )
    agy_rep = antigravity_subscription_pools(
        now=now, ceiling=agy_ceiling, reserve=reserve, state=state, role=role,
    )
    subscriptions = list(claude_rep["pools"].values()) + list(agy_rep["pools"].values())
    return {
        "pools": claude_rep["pools"],
        "host_pools": claude_rep["host_pools"],
        "antigravity_pools": agy_rep["pools"],
        "antigravity_host_accounts": agy_rep["host_accounts"],
        "subscriptions": subscriptions,
        "errors": claude_rep["errors"] + agy_rep["errors"],
        "cooldown_error": claude_rep["cooldown_error"],
    }


def _fleet_agy_accounts_for_show(now):
    """Fleet-wide Antigravity accounts for `show`, combining Orca, hosts/*/antigravity-quota.json,
    local telemetry, and antigravity-accounts.last-good.json."""
    fleet = _collect_fleet_agy_accounts(now, state=STATE)
    accounts = fleet["accounts"]
    if not accounts:
        return None
    active_acct = next((a for a in accounts if a.get("active")), None)
    unread = [a["account_key"] for a in accounts if a.get("auth_broken") or not a.get("pools")]
    others = [a for a in accounts if not a.get("active") and not a.get("auth_broken") and a.get("pools")]
    display_acct = active_acct
    active_pools = (active_acct or {}).get("pools") or None
    if active_acct is None and not active_pools:
        first_with_pools = next((a for a in accounts if not a.get("auth_broken") and a.get("pools")), None)
        if first_with_pools:
            display_acct = first_with_pools
            active_pools = first_with_pools["pools"]
    return {
        "active": active_pools,
        "active_id": fleet.get("active_id"),
        "active_in_saved": fleet.get("active_in_saved"),
        "active_account_key": fleet.get("active_account_key") or (display_acct["account_key"] if display_acct else None),
        "active_email": fleet.get("active_email") or (display_acct.get("email") if display_acct else None),
        "active_subject": fleet.get("active_subject") or (display_acct.get("subject") if display_acct else None),
        "active_aliases": set(fleet.get("active_aliases") or ()) or (
            set(display_acct.get("aliases") or ()) if display_acct else set()
        ),
        "accounts": accounts,
        "others": others,
        "unread": unread,
        "auth_broken": {a["account_key"] for a in accounts if a.get("auth_broken")},
    }


def _agy_show_account_readings(agy_accts, pool, ceiling, now):
    """Per-account breakdown for one Antigravity pool in `show`."""
    rows = []
    for acct in (agy_accts or {}).get("accounts") or []:
        if acct.get("auth_broken"):
            continue
        reading = (acct.get("pools") or {}).get(pool)
        if not reading or _percent_used(reading.get("pct")) is None:
            continue
        summary = _agy_pool_row_summary(pool, reading, acct.get("aliases") or set(), ceiling, 0.0, now)
        rows.append({
            "account": _mask_agy_account(acct["account_key"], email=acct.get("email"), subject=acct.get("subject")),
            "account_key": acct["account_key"],
            "verdict": summary["verdict"],
            "weekly_used": summary["weekly_used"],
            "headroom": summary["headroom"],
            "resets_local": summary["resets_local"],
            "reading_age_min": summary["reading_age_min"],
            "hosts": list(acct.get("hosts") or []),
            "carried": summary["carried"],
        })
    return rows


def _stale_agy_probe_candidates(accts, now, max_age_sec, backoff_until=None):
    """Return inactive saved accounts whose primary reading is missing, stale (> max_age_sec), or past reset.
    An account whose last probe read nothing is left out until its back-off window ends."""
    if backoff_until is None:
        backoff_until = _load_agy_switch_state(now)["probe_backoff_until"]
    active_id = accts.get("active_id")
    candidates = []
    for acct in accts.get("accounts") or []:
        if acct.get("id") == active_id or acct.get("auth_broken") or not acct.get("id"):
            continue
        if acct.get("account_key") in backoff_until:
            continue
        pools = acct.get("pools") or {}
        primary = pools.get("gemini-pro") or pools.get("gemini-flash") or next(iter(pools.values()), None)
        if not primary or _percent_used(primary.get("pct")) is None:
            candidates.append(acct)
            continue
        obs = epoch(primary.get("observed_at"))
        resets = epoch(primary.get("resets_at"))
        if obs is None or (now - obs) > max_age_sec or (resets is not None and resets <= now):
            candidates.append(acct)
    return candidates


def _restore_agy_after_probe(active_id, active_key, active_aliases, now, live_clock=True):
    """Restore original Antigravity account selection after a secondary-account probe and verify it."""
    rb_err = None
    try:
        done = subprocess.run(
            [ORCA, "account", "select", "--agent", "antigravity", "--account", active_id],
            capture_output=True, text=True, timeout=AGY_SELECT_TIMEOUT_SEC,
        )
        if done.returncode != 0:
            rb_err = f"restore select exited {done.returncode}"
    except (OSError, subprocess.SubprocessError) as exc:
        rb_err = f"restore select failed ({type(exc).__name__})"
    ok, pools, err, matched = _poll_orca_agy_ok(
        active_id, active_aliases, now, live_clock=live_clock, timeout_sec=AGY_ROLLBACK_VERIFY_TIMEOUT_SEC,
    )
    done_now = time.time() if live_clock else now
    if ok:
        _clear_agy_rollback_failed(done_now)
        if pools:
            acct_info = matched or {"id": active_id, "account_key": active_key}
            if acct_info.get("account_key"):
                carry_antigravity_account_readings({acct_info["account_key"]: pools}, now=done_now)
            _update_agy_host_telemetry(acct_info, pools, done_now)
        return True, None
    confirmed, cur_id = _confirm_active_agy_account_id()
    # An account that was already unhealthy before the probe is still restored once it is selected again.
    if confirmed and cur_id == active_id and _clear_agy_rollback_failed(done_now):
        return True, None
    reason = rb_err or err or "cannot verify restored active account"
    _record_agy_rollback_failed(active_id, active_key, cur_id, reason, done_now)
    return False, reason


def _probe_remote_antigravity_accounts(remote, max_age_min, now, live_clock=True):
    """Run non-disruptive `probe-agy` on a remote idle host over SSH and merge fresh pools locally."""
    if _host_state_dir(remote) is None:
        return {"host": remote, "probed": [], "skipped": f"invalid host name: {remote}", "restored": True}
    ssh_bin = os.environ.get("USAGE_GATE_SSH", SSH)
    if not ssh_bin:
        return {"host": remote, "probed": [], "skipped": "ssh disabled", "restored": True}
    remote_cmd = (
        'PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH" '
        f'python3 "$HOME/dotfiles/script/usage-gate.py" probe-agy --max-age-min {float(max_age_min):g} --json'
    )
    try:
        proc = subprocess.run(
            [ssh_bin, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", remote, remote_cmd],
            capture_output=True, text=True, timeout=25,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return {"host": remote, "probed": [], "skipped": f"ssh failed ({type(exc).__name__})", "restored": True}
    try:
        payload = json.loads(proc.stdout or "{}")
    except ValueError:
        return {"host": remote, "probed": [], "skipped": f"invalid JSON from {remote}", "restored": True}
    if not isinstance(payload, dict):
        return {"host": remote, "probed": [], "skipped": f"invalid reply from {remote}", "restored": True}
    if live_clock:
        now = time.time()  # the remote host stamps its readings after the SSH call starts
    to_save = {}
    for item in payload.get("probed") or []:
        if not isinstance(item, dict) or item.get("status") != "ok":
            continue
        akey = item.get("account_key")
        raw_pools = item.get("pools")
        if not isinstance(akey, str) or not akey.strip() or not isinstance(raw_pools, dict):
            continue
        cleaned = {}
        for pname, r in raw_pools.items():
            if isinstance(r, dict) and _percent_used(r.get("pct")) is not None:
                obs = epoch(r.get("observed_at"))
                resets = epoch(r.get("resets_at"))
                if (obs is not None and math.isfinite(obs) and -5 <= now - obs <= MAX_AGE
                        and (resets is None or (math.isfinite(resets) and resets > now))):
                    cleaned[pname] = {**_agy_serialize_reading(r), "source": f"probe:{remote}"}
        if cleaned:
            to_save[akey.strip()] = cleaned
        else:
            item.update(status="unread", reason="no usable reading in the reply")
    if to_save:
        carry_antigravity_account_readings(to_save, now=now)
    return payload


def _record_agy_probe_backoff(account_key, now):
    state = _load_agy_switch_state(now)
    state["probe_backoff_until"][account_key] = now + AGY_PROBE_BACKOFF_SEC
    return _save_agy_switch_state(state)


def _coordinator_run_here():
    """True when this host holds a coordinator config with a run in it, or an unreadable/corrupt config."""
    path = os.environ.get("FLEET_WATCH_COORDINATOR_CONFIG") or HOME + "/.claude/state/fleet-watch-elon.json"
    try:
        with open(path, encoding="utf-8") as handle:
            config = json.load(handle)
    except FileNotFoundError:
        return False
    except (OSError, ValueError):
        return True
    if not isinstance(config, dict):
        return True
    runs = config.get("runs")
    if runs is None:
        return False
    return not isinstance(runs, list) or bool(runs)


def _is_antigravity_process_argv(argv):
    """True when argv runs an Antigravity binary directly or as the script of `node`."""
    if not argv:
        return False
    if any(os.path.basename(word) in AGY_SESSION_NAMES for word in argv[:2]):
        return True
    if os.path.basename(argv[0]) not in _NODE_BIN_NAMES:
        return False
    i = 1
    while i < len(argv):
        arg = argv[i]
        if arg == "--":
            i += 1
            break
        if arg in _NODE_EVAL_FLAGS or arg.startswith(("--eval=", "--print=")):
            return False
        if arg in _NODE_VALUE_FLAGS:
            i += 2
            continue
        if arg.startswith("-") and arg != "-":
            i += 1
            continue
        break
    return i < len(argv) and os.path.basename(argv[i]) in AGY_SESSION_NAMES


def local_antigravity_session():
    """Why switching the Antigravity account on this host would break a live session, else None.
    A switch restarts the local Antigravity server: it ends every agy session here and fences the
    coordinator's Orca terminal. An unreadable process table counts as a session."""
    if os.environ.get("ORCA_TERMINAL_HANDLE") or _coordinator_run_here():
        return "coordinator session bound to this host"
    try:
        done = subprocess.run([PS, "-eo", "pid=,args="], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return "antigravity process state unreadable"
    if done.returncode != 0:
        return "antigravity process state unreadable"
    for line in done.stdout.splitlines():
        if _is_antigravity_process_argv(line.split()[1:]):
            return "active antigravity process running"
    return None


def probe_stale_antigravity_accounts(now=None, max_age_min=60.0, host=None, live_clock=None):
    """Non-disruptively refresh cached quota for saved Antigravity accounts whose reading is missing
    or stale (> max_age_min). Never switches when active AGY workers are running or unreadable, or
    while a live Antigravity or coordinator session is on this host, serializes via _agy_switch_lock,
    always restores the original account selection, and backs off an account that read nothing."""
    if live_clock is None:
        live_clock = now is None
    now = time.time() if now is None else now
    remote = remote_host(host) if host else None
    if remote:
        return _probe_remote_antigravity_accounts(remote, max_age_min, now, live_clock=live_clock)
    with _agy_switch_lock(exclusive=False) as lock:
        if not lock:
            return {"host": this_host(), "probed": [], "skipped": _agy_switch_lock_skip_reason(lock), "restored": True}
        sw_state = _load_agy_switch_state(now)
        if sw_state.get("rollback_failed") or sw_state.get("pending_switch"):
            return {"host": this_host(), "probed": [], "skipped": "switch recovery pending", "restored": False}
    accts = orca_antigravity_accounts(now=now)
    if not accts or not accts.get("active_in_saved") or len(accts.get("accounts") or []) < 2:
        return {"host": this_host(), "probed": [], "skipped": "fewer than 2 saved accounts", "restored": True}
    max_age_sec = max(0.0, float(max_age_min)) * 60.0
    candidates = _stale_agy_probe_candidates(accts, now, max_age_sec)
    if not candidates:
        waiting = _stale_agy_probe_candidates(accts, now, max_age_sec, backoff_until={})
        reason = "stale accounts in probe back-off" if waiting else "all accounts fresh"
        return {"host": this_host(), "probed": [], "skipped": reason, "restored": True}
    session = local_antigravity_session()
    if session:
        return {"host": this_host(), "probed": [], "skipped": session, "restored": True}
    live = live_workers("antigravity")
    if live is None:
        return {"host": this_host(), "probed": [], "skipped": "worker state unreadable", "restored": True}
    if len(live) > 0:
        return {"host": this_host(), "probed": [], "skipped": "active antigravity workers running", "restored": True}
    active_id = accts["active_id"]
    active_key = accts["active_account_key"]
    active_aliases = set(accts.get("active_aliases") or ()) or _agy_key_aliases(
        subject=accts.get("active_subject"), email=accts.get("active_email"), account_key=active_key,
    )
    probed = []
    restored = True
    with _agy_switch_lock(exclusive=True) as lock:
        if not lock:
            return {"host": this_host(), "probed": [], "skipped": _agy_switch_lock_skip_reason(lock), "restored": True}
        sw_state = _load_agy_switch_state(now)
        if sw_state.get("rollback_failed") or sw_state.get("pending_switch"):
            return {"host": this_host(), "probed": [], "skipped": "switch recovery pending", "restored": False}
        for cand in candidates:
            session = local_antigravity_session()
            if session:
                return {"host": this_host(), "probed": probed, "skipped": session, "restored": restored}
            ACTIVE_WORKERS.clear()  # the list read before the lock may miss a worker that started since
            live_again = live_workers("antigravity")
            if live_again is None:
                return {"host": this_host(), "probed": probed, "skipped": "worker state unreadable", "restored": restored}
            if len(live_again) > 0:
                return {"host": this_host(), "probed": probed, "skipped": "active antigravity workers running", "restored": restored}
            sw_state = _load_agy_switch_state(now)
            sw_state["pending_switch"] = {
                "from_id": active_id, "from_key": active_key,
                "to_id": cand["id"], "to_key": cand["account_key"], "started_at": now,
            }
            if not _save_agy_switch_state(sw_state):
                return {"host": this_host(), "probed": probed, "skipped": "switch state unwritable", "restored": restored}
            select_err = None
            try:
                done = subprocess.run(
                    [ORCA, "account", "select", "--agent", "antigravity", "--account", cand["id"]],
                    capture_output=True, text=True, timeout=AGY_SELECT_TIMEOUT_SEC,
                )
                if done.returncode != 0:
                    select_err = f"account select exited {done.returncode}"
            except (OSError, subprocess.SubprocessError) as exc:
                select_err = f"account select failed ({type(exc).__name__})"
            if select_err is None:
                ok, pools, err, _matched = _poll_orca_agy_ok(
                    cand["id"], cand.get("aliases"), now, live_clock=live_clock,
                    forbidden_id=active_id, forbidden_aliases=active_aliases,
                    timeout_sec=AGY_VERIFY_TIMEOUT_SEC,
                )
                if ok and pools:
                    done_now = time.time() if live_clock else now
                    carry_antigravity_account_readings({cand["account_key"]: pools}, now=done_now)
                    probed.append({
                        "account_key": cand["account_key"],
                        "status": "ok",
                        "pools": {p: _agy_serialize_reading(r) for p, r in pools.items()},
                    })
                else:
                    probed.append({"account_key": cand["account_key"], "status": "unread", "reason": err or "unreadable"})
            else:
                probed.append({"account_key": cand["account_key"], "status": "unread", "reason": select_err})
            if probed[-1]["status"] == "unread":
                # Without this the next run switches again: every five minutes under fleet-health-fast.
                _record_agy_probe_backoff(cand["account_key"], now)
            ok_rest, rest_err = _restore_agy_after_probe(active_id, active_key, active_aliases, now, live_clock=live_clock)
            if not ok_rest:
                restored = False
                probed.append({"account_key": active_key, "status": "restore_failed", "reason": rest_err})
                break
    return {"host": this_host(), "probed": probed, "skipped": None, "restored": restored}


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


def _read_agy_telemetry_file(path, now, source_tag=None):
    """Inspect a host-telemetry.json or hosts/<host>/antigravity-quota.json file.

    Returns (status, pools_or_observed_at, identity_dict, observed_at):
      - ("missing", None, None, None)
      - ("corrupt", None, None, None)
      - ("stale_or_invalid", None, None, None)
      - ("signed_out", observed_at, identity_dict, observed_at)
      - ("ok", pools_dict, identity_dict, observed_at)
    """
    if not path or not os.path.isfile(path):
        return "missing", None, None, None
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, TypeError):
        return "corrupt", None, None, None
    if not isinstance(data, dict) or data.get("schema") != 1:
        return "stale_or_invalid", None, None, None
    agy = data.get("agy")
    if not isinstance(agy, dict):
        return "stale_or_invalid", None, None, None
    observed_at = epoch(agy.get("updated_at_epoch"))
    if observed_at is None:
        observed_at = epoch(agy.get("updated_at"))
    if observed_at is None:
        observed_at = epoch(data.get("generated_at_epoch"))
    if observed_at is None:
        observed_at = epoch(data.get("generated_at"))
    if observed_at is None or not math.isfinite(observed_at) or not (-5 <= now - observed_at <= MAX_AGE):
        return "stale_or_invalid", None, None, None
    sub = agy.get("account_subject").strip() if isinstance(agy.get("account_subject"), str) and agy.get("account_subject").strip() else None
    em = _agy_norm_email(agy.get("account_email"))
    raw_key = agy.get("account_key")
    key = antigravity_account_key(sub, em) or (
        raw_key.strip().lower() if isinstance(raw_key, str) and "@" in raw_key and raw_key.strip()
        else (raw_key.strip() if isinstance(raw_key, str) and raw_key.strip() else None)
    )
    identity = {"account_subject": sub, "account_email": em, "account_key": key}
    if agy.get("signed_in") is False:
        return "signed_out", observed_at, identity, observed_at
    raw_pools = agy.get("pools")
    if raw_pools is None:
        raw_pools = {}
    if not isinstance(raw_pools, dict):
        return "stale_or_invalid", None, identity, observed_at
    pools = {}
    for raw_key_name, entry in raw_pools.items():
        mapped = _agy_pool_key(raw_key_name)
        if mapped is None:
            continue
        reading = _agy_window_reading(entry, observed_at, now)
        if reading is None:
            continue
        if source_tag is not None:
            reading["source"] = source_tag
        if mapped == "gemini":
            pools.setdefault("gemini-flash", dict(reading))
            pools.setdefault("gemini-pro", dict(reading))
        else:
            pools[mapped] = reading
    return "ok", pools, identity, observed_at


def antigravity_telemetry_pools(path=None, now=None):
    """Read fresh per-pool Antigravity quota from host-telemetry.json ahead of legacy GetUserStatus."""
    now = time.time() if now is None else now
    target = path or os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE
    status, pools, identity, obs = _read_agy_telemetry_file(target, now)
    if status != "ok" or not pools:
        return None
    if not (identity and identity.get("account_key")):
        last_sw = _load_agy_switch_state(now).get("last_switch_at")
        if last_sw is not None and (obs is None or obs <= last_sw):
            return None
    return pools


def _reads_local_agy_telemetry():
    """False when the antigravity reader is replaced, unless HOST_TELEMETRY_FILE names a file to read."""
    return READERS.get("antigravity") is antigravity_reading or bool(os.environ.get("HOST_TELEMETRY_FILE"))


def antigravity_reading(fetch=None, host=None, now=None):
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
    use_telemetry = fetch is None and _reads_local_agy_telemetry()
    pools = (antigravity_telemetry_pools(now=now) if use_telemetry else None) or antigravity_pools(fetch) or {}
    if not remote:
        pools = dict(pools)
        for pool, resets in read_banners(now).items():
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


def _read_banner_doc(now, path=None):
    """Return (legacy_pools, accounts_pools) with expired timestamps pruned."""
    try:
        with open(path or BANNER_FILE) as f:
            data = json.load(f)
    except (OSError, ValueError, TypeError, AttributeError):
        return {}, {}
    if not isinstance(data, dict):
        return {}, {}
    legacy = {}
    for pool in ("claude", "gemini-flash", "gemini-pro"):
        raw = data.get(pool)
        if raw is None or isinstance(raw, bool):
            continue
        try:
            t = float(raw)
        except (TypeError, ValueError):
            continue
        if math.isfinite(t) and t > now:
            legacy[pool] = t
    accounts = {}
    raw_accts = data.get("accounts")
    if isinstance(raw_accts, dict):
        for raw_key, entry in raw_accts.items():
            if not isinstance(raw_key, str) or not raw_key.strip() or not isinstance(entry, dict):
                continue
            key = raw_key.strip().lower() if "@" in raw_key else raw_key.strip()
            valid = {}
            for pool in ("claude", "gemini-flash", "gemini-pro"):
                raw = entry.get(pool)
                if raw is None or isinstance(raw, bool):
                    continue
                try:
                    t = float(raw)
                except (TypeError, ValueError):
                    continue
                if math.isfinite(t) and t > now:
                    valid[pool] = t
            if valid:
                accounts[key] = valid
    return legacy, accounts


def _block_pool(pool, until, now, path=None, account_key=_UNSET):
    path = path or BANNER_FILE
    resolved_key = _active_antigravity_account_key(now) if account_key is _UNSET else account_key
    if isinstance(resolved_key, str) and resolved_key.strip():
        resolved_key = resolved_key.strip().lower() if "@" in resolved_key else resolved_key.strip()
    else:
        resolved_key = None
    legacy, accounts = _read_banner_doc(now, path)
    if resolved_key:
        accounts.setdefault(resolved_key, {})[pool] = until
    else:
        legacy[pool] = until
    doc = dict(legacy)
    if accounts:
        doc["accounts"] = accounts
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w") as f:
        json.dump(doc, f)
    return pool


def read_banners(now, path=None, account_key=None):
    legacy, accounts = _read_banner_doc(now, path)
    out = dict(legacy)
    if account_key is None:
        for pools in accounts.values():
            for pool, t in pools.items():
                if pool not in out or t > out[pool]:
                    out[pool] = t
    else:
        for stored_key, pools in accounts.items():
            if _agy_keys_match(stored_key, account_key):
                for pool, t in pools.items():
                    if pool not in out or t > out[pool]:
                        out[pool] = t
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
    valid_reading = bool(fresh(reading, now))
    if not valid_reading and reading and reading.get("carried"):
        t_obs = epoch(reading.get("observed_at"))
        resets_ts = epoch(reading.get("resets_at"))
        pct_val = _percent_used(reading.get("pct"))
        max_age_s = load_config()["last_good_max_age_min"] * 60
        valid_reading = (
            t_obs is not None and math.isfinite(t_obs) and 0 <= now - t_obs < max_age_s
            and pct_val is not None and (resets_ts is None or (math.isfinite(resets_ts) and resets_ts > now))
        )
    if not valid_reading:
        # Owner 2026-11-12 and 2026-11-13: no reading starts anyway, in check and pick alike.
        result.update(verdict="allowed", blind=True, reason="GetUserStatus returned no fresh valid pool quota",
                      note="no quota reading: starting anyway, stop at the first quota or sign-in error")
        return result
    if reading.get("carried"):
        result["carried"] = True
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


def _pause_agy_account_key(pause):
    """Canonical Antigravity account_key on a pause entry, or None when unscoped."""
    if not isinstance(pause, dict):
        return None
    raw_key = pause.get("account_key")
    if isinstance(raw_key, str) and raw_key.strip():
        tok = raw_key.strip()
        return tok.lower() if "@" in tok else tok
    return antigravity_account_key(pause.get("account_subject"), pause.get("account_email"))


def _pause_matches(pause, provider, model, pool=None, org_uuid=None, account_key=None):
    target = pause.get("provider")
    if not isinstance(target, str) or not target:
        return False
    pause_org = pause.get("org_uuid")
    if isinstance(pause_org, str) and pause_org.strip():
        if (provider == "claude" or provider.startswith("claude/")) and org_uuid is not None:
            if pause_org.strip() != str(org_uuid).strip():
                return False
    pause_agy_key = _pause_agy_account_key(pause)
    if pause_agy_key:
        if (provider == "antigravity" or provider.startswith("antigravity/")) and account_key is not None:
            if not _agy_keys_match(pause_agy_key, account_key):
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
    When org_uuid is supplied for Claude or account_key is supplied for Antigravity, pauses carrying
    a different account identity do not match.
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
        if (_pause_matches(pause, provider, model, pool=pool, org_uuid=org_uuid, account_key=account_key)
                and until_ts > best_until):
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
    pause_agy_key = _pause_agy_account_key(pause)
    if pause_agy_key:
        res["account_key"] = pause_agy_key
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


def remote_agy_state_path(host):
    """Per-host coordinator state tracking in-flight, failed, or rollback-failed remote switches."""
    host_dir = _host_state_dir(host)
    return os.path.join(host_dir, "antigravity-remote-state.json") if host_dir else None


def _load_remote_agy_state(host, now=None):
    """Read coordinator's sticky remote switch state for host, or None when clean."""
    path = remote_agy_state_path(host)
    if not path or not os.path.exists(path):
        return None
    now = time.time() if now is None else now
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return {"status": "corrupt", "recorded_at": now, "reason": "unreadable remote switch state"}
    if not isinstance(data, dict):
        return {"status": "corrupt", "recorded_at": now, "reason": "invalid remote switch state"}
    status = str(data.get("status") or "").strip().lower()
    if status not in ("in_flight", "ssh_failed", "rollback_failed"):
        return {"status": "corrupt", "recorded_at": now, "reason": "unknown remote switch state"}
    rec = epoch(data.get("recorded_at"))
    return {
        "status": status,
        "recorded_at": rec if (rec is not None and math.isfinite(rec)) else now,
        "reason": _safe_cooldown_reason(data.get("reason"), fallback=f"remote antigravity {status}"),
    }


def _save_remote_agy_state(host, state):
    path = remote_agy_state_path(host)
    if not path:
        return False
    try:
        _write_json_atomic(path, state, prefix=".agy-remote-")
        return True
    except OSError as exc:
        print(f"usage-gate: warning: cannot write {path}: {exc.strerror or type(exc).__name__}", file=sys.stderr)
        return False


def _clear_remote_agy_state(host):
    path = remote_agy_state_path(host)
    if not path:
        return True
    try:
        os.unlink(path)
        return True
    except FileNotFoundError:
        return True
    except OSError as exc:
        print(f"usage-gate: warning: cannot remove {path}: {exc.strerror or type(exc).__name__}", file=sys.stderr)
        return False


def _remote_agy_state_blocked_result(host, state, pool=None, running=None):
    provider = "antigravity" + ("/" + pool if pool else "")
    status = (state or {}).get("status") or "ssh_failed"
    reason = (state or {}).get("reason") or f"remote antigravity {status}"
    res = {
        "provider": provider,
        "host": host,
        "verdict": "blocked",
        "reason": f"remote antigravity on {host} requires clean check ({reason})",
        "source": remote_agy_state_path(host) or STATE,
        "reading_age_min": None,
    }
    if status == "rollback_failed":
        res["rollback_failed"] = True
        res["auth_broken"] = True
    elif status == "ssh_failed":
        res["remote_ssh_failed"] = True
    elif status == "in_flight":
        res["switch_in_progress"] = True
    else:
        res["remote_state_corrupt"] = True
    if running is not None:
        res["running"] = running
    return res


def _sanitize_remote_agy_identity(value, lowercase=False):
    if not isinstance(value, str):
        return None
    cleaned = value.strip()
    if not cleaned or len(cleaned) > 128 or _SECRET_REASON_RE.search(cleaned):
        return None
    return cleaned.lower() if lowercase else cleaned


def _save_remote_agy_quota_from_result(host, payload, target_pool, now):
    """Update STATE/hosts/<host>/antigravity-quota.json with every fresh pool from a verified remote reading.
    Refuses carried/stale readings and backdates observed_at by reading_age_min."""
    path = remote_agy_path(host)
    if (not path or not isinstance(payload, dict) or payload.get("blind")
            or payload.get("signed_out") or payload.get("carried")):
        return False
    age_min = payload.get("reading_age_min")
    age_sec = 0.0
    if age_min is not None:
        if isinstance(age_min, bool) or not isinstance(age_min, (int, float)) or not math.isfinite(float(age_min)):
            return False
        age_sec = float(age_min) * 60.0
        if age_sec < -5.0 or age_sec > MAX_AGE:
            return False
    clean_pools = {}
    raw_pools = payload.get("pools")
    if isinstance(raw_pools, dict):
        for raw_name, entry in raw_pools.items():
            pool_name = _agy_pool_key(raw_name)
            if pool_name not in ("claude", "gemini-flash", "gemini-pro") or not isinstance(entry, dict):
                continue
            cleaned = {}
            for rem_key, reset_key in (
                ("weekly_remaining_pct", "weekly_resets_at"),
                ("five_hour_remaining_pct", "five_hour_resets_at"),
            ):
                rem = _parse_remaining_pct(entry.get(rem_key))
                raw_reset = entry.get(reset_key)
                resets = epoch(raw_reset) if raw_reset is not None else None
                if rem is not None and resets is not None and math.isfinite(resets) and resets > now:
                    cleaned[rem_key] = int(rem) if float(rem).is_integer() else round(float(rem), 2)
                    cleaned[reset_key] = (
                        raw_reset.strip() if isinstance(raw_reset, str) and raw_reset.strip() else _iso_utc(resets)
                    )
            if cleaned:
                clean_pools[pool_name] = cleaned
    if not clean_pools and target_pool:
        pct = _percent_used(payload.get("weekly_used"))
        resets = epoch(payload.get("resets_at"))
        if pct is not None and resets is not None and math.isfinite(resets) and resets > now:
            rem = round(max(100.0 - pct, 0.0), 2)
            rem_val = int(rem) if float(rem).is_integer() else rem
            raw_iso = payload.get("resets_at_iso")
            resets_iso = raw_iso.strip() if isinstance(raw_iso, str) and raw_iso.strip() else _iso_utc(resets)
            if payload.get("window") == "five_hour":
                clean_pools[target_pool] = {"five_hour_remaining_pct": rem_val, "five_hour_resets_at": resets_iso}
            else:
                clean_pools[target_pool] = {"weekly_remaining_pct": rem_val, "weekly_resets_at": resets_iso}
    if not clean_pools:
        return False
    obs_ts = int(now - max(age_sec, 0.0))
    raw_pools_obs = payload.get("pools_observed_at")
    if raw_pools_obs is not None:
        p_obs = epoch(raw_pools_obs)
        if p_obs is None or not math.isfinite(p_obs) or not (-5.0 <= now - p_obs <= MAX_AGE):
            return False
        obs_ts = min(obs_ts, int(p_obs))
    iso_now = _iso_utc(obs_ts)
    email = _sanitize_remote_agy_identity(payload.get("account_email"), lowercase=True)
    subject = _sanitize_remote_agy_identity(payload.get("account_subject"))
    raw_key = _sanitize_remote_agy_identity(payload.get("account_key"))
    if raw_key and "@" in raw_key and not email:
        email = raw_key.lower()
    elif raw_key and "@" not in raw_key and not subject:
        subject = raw_key
    acct_key = antigravity_account_key(subject, email) or (raw_key.lower() if raw_key and "@" in raw_key else raw_key)
    agy_block = {
        "signed_in": True,
        "usage_ok": True,
        "pools": clean_pools,
        "updated_at": iso_now,
        "updated_at_epoch": obs_ts,
    }
    if email:
        agy_block["account_email"] = email
    if subject:
        agy_block["account_subject"] = subject
    if acct_key:
        agy_block["account_key"] = acct_key
    doc = {
        "schema": 1,
        "host": host,
        "generated_at": iso_now,
        "generated_at_epoch": obs_ts,
        "agy": agy_block,
    }
    try:
        _write_json_atomic(path, doc, prefix=".agy-quota-")
        return True
    except OSError:
        return False


def fetch_remote_antigravity_switch(host, model=None, ceiling=None, role=None, per_worker=None, peer_docs=None):
    """Run host's own Antigravity usage-gate over SSH (supplying fresh peer quota on stdin).
    Returns (payload_dict, None) or (None, error_reason)."""
    ssh_bin = os.environ.get("USAGE_GATE_SSH", SSH)
    if not ssh_bin:
        return None, "ssh disabled"
    remote_args = ["check", "--provider", "antigravity"]
    if model:
        remote_args += ["--model", model]
    if ceiling is not None:
        remote_args += ["--ceiling", str(ceiling)]
    if role:
        remote_args += ["--role", role]
    if per_worker is not None:
        remote_args += ["--reserve", str(per_worker)]
    remote_cmd = (
        'PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH" '
        'USAGE_GATE_AGY_PEER_STDIN=1 python3 "$HOME/dotfiles/script/usage-gate.py" '
        + " ".join(shlex.quote(arg) for arg in remote_args)
    )
    payload_in = json.dumps({"peers": list(peer_docs or [])})
    try:
        response = subprocess.run(
            [ssh_bin, "-o", "BatchMode=yes",
             "-o", f"ConnectTimeout={AGY_REMOTE_SWITCH_SSH_CONNECT_TIMEOUT_SEC}",
             host, remote_cmd],
            input=payload_in, capture_output=True, text=True,
            timeout=AGY_REMOTE_SWITCH_TIMEOUT_SEC,
        )
    except subprocess.TimeoutExpired:
        return None, f"ssh timed out after {AGY_REMOTE_SWITCH_TIMEOUT_SEC:g}s"
    except (OSError, subprocess.SubprocessError) as exc:
        return None, f"ssh failed ({type(exc).__name__})"
    if response.returncode not in (0, 3, 4):
        return None, f"remote usage-gate exited {response.returncode}"
    try:
        result = json.loads(response.stdout)
    except ValueError:
        return None, "remote usage-gate returned invalid JSON"
    if not isinstance(result, dict) or result.get("verdict") not in ("allowed", "blocked", "unknown"):
        return None, "remote usage-gate returned no verdict"
    return result, None


def _remote_antigravity_switch(remote, ceiling, now, live_clock, model=None, role=None, per_worker=None,
                               selected_pool=None, deferred_pause=None):
    """Save in-flight state, ask idle remote host's usage-gate over SSH, and persist outcome."""
    in_flight = {
        "status": "in_flight",
        "recorded_at": now,
        "reason": "remote antigravity switch in progress",
    }
    if not _save_remote_agy_state(remote, in_flight):
        return _remote_agy_state_blocked_result(remote, {
            "status": "in_flight",
            "recorded_at": now,
            "reason": "cannot save remote switch state before ssh",
        })
    peer_docs = _collect_coordinator_agy_peers(now, exclude_host=remote)
    remote_res, ssh_err = fetch_remote_antigravity_switch(
        remote, model=model, ceiling=ceiling, role=role, per_worker=per_worker, peer_docs=peer_docs,
    )
    done_now = time.time() if live_clock else now
    if remote_res is None:
        failed_state = {
            "status": "ssh_failed",
            "recorded_at": done_now,
            "reason": _safe_cooldown_reason(ssh_err, fallback="remote ssh check failed"),
        }
        _save_remote_agy_state(remote, failed_state)
        return _remote_agy_state_blocked_result(remote, failed_state)
    source = f"ssh:{remote} ({remote_res.get('source') or 'usage-gate'})"
    if remote_res.get("rollback_failed"):
        rb_state = {
            "status": "rollback_failed",
            "recorded_at": done_now,
            "reason": _safe_cooldown_reason(remote_res.get("reason"), fallback="remote antigravity rollback failed"),
        }
        _save_remote_agy_state(remote, rb_state)
        return {**remote_res, "provider": "antigravity", "host": remote, "verdict": "blocked",
                "rollback_failed": True, "source": source}
    if (remote_res.get("switch_in_progress") or remote_res.get("switch_lock_error")
            or remote_res.get("pending_switch") or remote_res.get("blind")
            or remote_res.get("verdict") not in ("allowed", "blocked")):
        dirty_state = {
            "status": "in_flight",
            "recorded_at": done_now,
            "reason": _safe_cooldown_reason(remote_res.get("reason"), fallback="remote antigravity state uncertain"),
        }
        _save_remote_agy_state(remote, dirty_state)
        return {**remote_res, "provider": "antigravity", "host": remote, "verdict": "blocked", "source": source}
    _clear_remote_agy_state(remote)
    _save_remote_agy_quota_from_result(remote, remote_res, selected_pool, done_now)
    if remote_res.get("verdict") == "allowed":
        new_aliases = _agy_key_aliases(
            subject=remote_res.get("account_subject"),
            email=remote_res.get("account_email"),
            account_key=remote_res.get("account_key"),
        )
        if deferred_pause:
            def_key = _pause_agy_account_key(deferred_pause)
            if not new_aliases or (def_key and _agy_keys_match(def_key, new_aliases)):
                return {**paused_result("antigravity", deferred_pause), "host": remote}
        post_pause = _active_agy_pause(
            "antigravity", model, done_now, include_runtime=False, account_key=(new_aliases or None),
        )
        if post_pause:
            return {**paused_result("antigravity", post_pause), "host": remote}
    return {**remote_res, "provider": "antigravity", "host": remote, "source": source}


def _per_host_agy_info(host, now):
    """Inspect STATE/hosts/<host>/antigravity-quota.json.

    Returns (status, path, payload, identity):
      - ("invalid_host", None, None, None)
      - ("missing", path, None, None)
      - ("corrupt", path, None, None)
      - ("stale_or_invalid", path, None, None)
      - ("signed_out", path, observed_at, identity)
      - ("ok", path, pools_dict, identity)
    """
    path = remote_agy_path(host)
    if path is None:
        return "invalid_host", None, None, None
    status, payload, identity, _obs = _read_agy_telemetry_file(path, now, source_tag=path)
    return status, path, payload, identity


def _per_host_agy_status(host, now):
    """Inspect STATE/hosts/<host>/antigravity-quota.json returning (status, path, payload)."""
    status, path, payload, _identity = _per_host_agy_info(host, now)
    return status, path, payload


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


def _agy_apply_switch_to_accounts(agy_accts, switched):
    """Return an updated copy of agy_accts reflecting a verified switch to switched['account_key']."""
    new_key = switched["account_key"]
    new_pools = dict(switched["pools"])
    updated_accounts = []
    for entry in agy_accts.get("accounts") or []:
        row = dict(entry)
        if row["account_key"] == new_key:
            row["active"] = True
            row["pools"] = new_pools
            row["auth_broken"] = False
        else:
            row["active"] = False
        updated_accounts.append(row)
    return {
        **agy_accts,
        "active": new_pools,
        "active_id": switched["account_id"],
        "active_account_key": new_key,
        "active_email": switched.get("email"),
        "active_subject": switched.get("subject"),
        "accounts": updated_accounts,
        "others": [a for a in updated_accounts if not a["active"] and not a.get("auth_broken") and a.get("pools")],
        "unread": [k for k in (agy_accts.get("unread") or []) if k != new_key],
    }


def _run_antigravity(ceiling, now, live_clock, per_worker=None, model=None, host=None, allow_switch=True, role=None):
    """Evaluate Antigravity gate with per-host identity, account-scoped pauses/banners, and safe auto-switching."""
    allow_switch = bool(allow_switch) and os.environ.get("USAGE_GATE_NO_SWITCH") != "1"
    remote = remote_host(host) if host else None
    if not remote:
        with _agy_switch_lock(exclusive=False) as lock:
            if not lock:
                return _agy_switch_lock_blocked_result(lock)
        recovery_block = _recover_agy_switch_state(now, allow_switch=allow_switch, live_clock=live_clock)
        if recovery_block is not None:
            return recovery_block
    selected_pool = antigravity_pool(model or "gemini-3.8-flash")
    agy_accts = None
    active_key = None
    active_aliases = None
    active_id = None
    active_email = None
    active_subject = None
    remote_info = None
    if READERS["antigravity"] is antigravity_reading:
        if remote:
            remote_info = _per_host_agy_info(remote, now)
            if remote_info[0] == "invalid_host":
                return {"provider": "antigravity", "host": remote, "verdict": "unknown",
                        "reason": f"invalid host name: {remote}", "source": STATE, "reading_age_min": None}
            r_id = remote_info[3] or {}
            active_key = r_id.get("account_key")
            active_email = r_id.get("account_email")
            active_subject = r_id.get("account_subject")
            active_aliases = _agy_key_aliases(
                subject=active_subject, email=active_email, account_key=active_key,
            ) or None
        else:
            agy_accts = orca_antigravity_accounts(now=now)
            if agy_accts:
                active_key = agy_accts.get("active_account_key")
                active_id = agy_accts.get("active_id")
                active_email = agy_accts.get("active_email")
                active_subject = agy_accts.get("active_subject")
                active_aliases = set(agy_accts.get("active_aliases") or ()) or _agy_key_aliases(
                    subject=active_subject,
                    email=active_email,
                    account_key=active_key,
                ) or None
            else:
                _st, _tp, local_id, _obs = _read_agy_telemetry_file(
                    os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE, now,
                )
                if local_id and local_id.get("account_key"):
                    active_key = local_id["account_key"]
                    active_email = local_id.get("account_email")
                    active_subject = local_id.get("account_subject")
                    active_aliases = _agy_key_aliases(
                        subject=active_subject,
                        email=active_email,
                        account_key=active_key,
                    ) or None

    pause = _active_agy_pause("antigravity", model, now, account_key=active_aliases)
    deferred_pause = None
    if pause:
        if pause.get("_corrupt"):
            return paused_result("antigravity", pause)
        is_host_local = bool(pause.get("_source")) and not _is_fleet_pause(pause)
        if is_host_local and remote and remote_info and remote_info[0] in ("invalid_host", "signed_out", "ok"):
            pause = _active_agy_pause("antigravity", model, now, include_runtime=False, account_key=active_aliases)
        if pause and not pause.get("_corrupt") and allow_switch and _pause_agy_account_key(pause):
            if not remote and agy_accts:
                deferred_pause = pause
                pause = None
            elif remote and remote_info and remote_info[0] == "ok" and os.environ.get("USAGE_GATE_SSH", SSH):
                deferred_pause = pause
                pause = None
        if pause:
            paused_out = paused_result("antigravity", pause)
            if remote and not pause.get("_corrupt"):
                running_p = running_workers("antigravity", host=remote)
                if running_p is not None:
                    paused_out["running"] = running_p
            return paused_out

    if remote and READERS["antigravity"] is antigravity_reading:
        remote_state = _load_remote_agy_state(remote, now)
        if remote_state is not None:
            remote_live = live_workers("antigravity", host=remote)
            running_count = None if remote_live is None else len(remote_live)
            if allow_switch and os.environ.get("USAGE_GATE_SSH", SSH) and running_count == 0:
                return _remote_antigravity_switch(
                    remote, ceiling, now, live_clock, model=model, role=role, per_worker=per_worker,
                    selected_pool=selected_pool, deferred_pause=deferred_pause,
                )
            return _remote_agy_state_blocked_result(remote, remote_state, running=running_count)

    switched = None
    if not remote and allow_switch and agy_accts and selected_pool and READERS["antigravity"] is antigravity_reading:
        switched = maybe_switch_antigravity_account(
            selected_pool, ceiling=ceiling, now=now, accounts=agy_accts, live_clock=live_clock,
        )
        if isinstance(switched, dict) and switched.get("switch_in_progress"):
            return _agy_switch_busy_result()
        if isinstance(switched, dict) and switched.get("switch_lock_error"):
            return _agy_switch_lock_error_result(switched["switch_lock_error"])
        if isinstance(switched, dict) and switched.get("rollback_failed"):
            return _agy_rollback_blocked_result(switched)
        if switched:
            agy_accts = _agy_apply_switch_to_accounts(agy_accts, switched)
            active_key = switched["account_key"]
            active_id = switched["account_id"]
            active_email = switched.get("email")
            active_subject = switched.get("subject")
            active_aliases = _agy_key_aliases(
                subject=active_subject, email=active_email, account_key=active_key,
            ) or None
            post_pause = _active_agy_pause("antigravity", model, now, account_key=active_aliases)
            if post_pause:
                return paused_result("antigravity", post_pause)
            deferred_pause = None
        elif deferred_pause:
            return paused_result("antigravity", deferred_pause)
    elif deferred_pause and not remote:
        return paused_result("antigravity", deferred_pause)

    remote_status = None
    if READERS["antigravity"] is antigravity_reading:
        if remote:
            remote_status, path, data, _r_id = remote_info or _per_host_agy_info(remote, now)
            if remote_status == "invalid_host":
                return {"provider": "antigravity", "host": remote, "verdict": "unknown",
                        "reason": f"invalid host name: {remote}", "source": STATE, "reading_age_min": None}
            if remote_status == "signed_out":
                return {"provider": "antigravity", "host": remote, "verdict": "blocked",
                        "reason": f"agy signed out on {remote}", "source": path,
                        "reading_age_min": round((now - data) / 60, 1), "signed_out": True}
            pools = (data or {}) if remote_status == "ok" else (antigravity_reading(now=now) or {})
        elif agy_accts is not None:
            pools = dict(agy_accts.get("active") or {})
            if not pools:
                fallback = antigravity_pools() or {}
                for pool_name, resets in read_banners(now, account_key=active_aliases).items():
                    fallback[pool_name] = {"pct": 100.0, "resets_at": resets, "observed_at": now, "source": "banner"}
                pools = fallback
        else:
            pools = antigravity_reading(now=now) or {}
            if active_aliases:
                for pool_name, resets in read_banners(now, account_key=active_aliases).items():
                    pools[pool_name] = {"pct": 100.0, "resets_at": resets, "observed_at": now, "source": "banner"}
    else:
        pools = READERS["antigravity"]() or {}

    now = time.time() if live_clock else now
    running, points = running_reserve("antigravity", per_worker, host=remote) if pools else (None, 0.0)
    result = antigravity_result(pools, ceiling, now, model=model, reserve=points, running=running, host=remote)
    if remote and remote_status == "ok" and (deferred_pause or result.get("verdict") == "blocked"):
        if allow_switch and os.environ.get("USAGE_GATE_SSH", SSH):
            remote_live = live_workers("antigravity", host=remote)
            if remote_live is not None and len(remote_live) == 0:
                return _remote_antigravity_switch(
                    remote, ceiling, now, live_clock, model=model, role=role, per_worker=per_worker,
                    selected_pool=selected_pool, deferred_pause=deferred_pause,
                )
        if deferred_pause:
            return paused_result("antigravity", deferred_pause)
    if active_key:
        result["account_key"] = active_key
    if active_id:
        result["account_id"] = active_id
    if active_email:
        result["account_email"] = active_email
    if active_subject:
        result["account_subject"] = active_subject
    if switched:
        result["switched_from"] = switched["switched_from"]
    if not remote and pools and not result.get("blind") and not result.get("carried"):
        fresh_pools = {p: r for p, r in pools.items() if isinstance(r, dict) and not r.get("carried") and fresh(r, now)}
        pools_doc = _agy_pools_to_telemetry(fresh_pools)
        if pools_doc:
            result["pools"] = pools_doc
            obs_times = [epoch(r.get("observed_at")) for r in fresh_pools.values()]
            obs_times = [t for t in obs_times if t is not None and math.isfinite(t)]
            if obs_times:
                result["pools_observed_at"] = min(obs_times)
    if not remote and agy_accts and selected_pool and not result.get("blind"):
        combined = antigravity_combined(selected_pool, ceiling, points, now, accounts=agy_accts)
        if combined:
            result["active_headroom"] = result.get("headroom")
            if result.get("verdict") == "blocked":
                result.update({k: v for k, v in combined.items() if k not in ("headroom", "pace")})
                result["headroom"] = 0.0
                result["pace"] = 0.0
            else:
                result.update(combined)
    return result


def run(provider, cap, ceiling, now=None, per_worker=None, model=None, auto=False, host=None, role=None, max_live=None,
        allow_switch=True):
    live_clock = now is None
    now = time.time() if live_clock else now
    if ceiling is None:
        ceiling = ceiling_for(provider, role)
    if provider == "antigravity":
        return _run_antigravity(ceiling, now, live_clock, per_worker=per_worker, model=model, host=host,
                                allow_switch=allow_switch, role=role)
    pause = active_pause(provider, model, now)
    claude_accts = _UNSET
    deferred_pause = None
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
            prov_label = str(r["provider"])
            reset_label = "weekly resets" if prov_label == "claude" else "pool resets"
            lines.append(f"{prov_label} combined headroom: {r['headroom']:g} points across {r['accounts']} accounts, "
                         f"{r['pace']:g} pts/day to the {reset_label}")
            for acct_row in r.get("account_readings") or []:
                age_txt = "?" if acct_row.get("reading_age_min") is None else f"{acct_row['reading_age_min']:g}m"
                hosts_txt = ",".join(acct_row.get("hosts") or []) or "-"
                lines.append(
                    f"  {prov_label} account {acct_row['account']}: {acct_row['weekly_used']:g}% used, "
                    f"{acct_row['headroom']:g}% headroom, age={age_txt}, hosts={hosts_txt}"
                )
            for account in r.get("unread") or []:
                raw_acct = str(account)
                safe_acct = hashlib.sha256(raw_acct.encode("utf-8")).hexdigest()[:8] if "@" in raw_acct else raw_acct[:8]
                lines.append(f"{prov_label} account {safe_acct}: not read yet")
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
    if model.startswith(("claude-", "sonnet", "opus", "fable", "haiku")) or provider == "claude":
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


_HIGH_RISK_VERIFIER_LABELS = frozenset({"p0", "bug", "size:l", "review-strong", "secops:required"})
_SECOPS_REQUIRED_RE = re.compile(r"^\s*Secops:\s*required\s*$", re.I | re.M)
_VERIFIER_HIGH_RISK_STEMS = (
    "auth", "login", "logon", "signin", "signup", "signout", "session",
    "security", "permission", "tenan", "csrf", "token", "webhook",
    "money", "payment", "stripe", "wallet", "ledger", "billing", "subscri",
    "payout", "refund", "invoice", "pricing",
    "deploy", "production", "rollback", "dockerfile", "dockercompose",
    "prisma", "migration", "schema",
    "secret", "credential", "password", "passkey", "passcode",
)
_VERIFIER_HIGH_RISK_SHORT_WORDS = frozenset((
    "prod", "acl", "rls", "cors", "rbac", "jwt", "otp", "mfa", "totp",
))
_VERIFIER_HIGH_RISK_NAMES = frozenset((
    "ship.sh", "post-verdict.sh", "owner-approve.sh", "model-routing.md", "AGENTS.md", "CLAUDE.md", "head-checks.conf",
))
_VERIFIER_HIGH_RISK_RE = re.compile(
    r"(?:^|/)prisma/|\.prisma$|(?:^|/)migrations?/|\.sql$"
    r"|(?:^|/)api/|(?:^|/)routes?/|(?:^|/)route\.[cm]?[jt]sx?$"
    r"|(?:^|/)(?:ios|android)/|\.(?:swift|kt|kts|java|storyboard|xib|xcstrings|pbxproj)$|\.xcassets/"
    r"|(?:^|/)(?:\.claude|\.agents|\.github|\.orca|deploy|infra|terraform|k8s|helm|docker)/"
    r"|(?:^|/)docker-compose(?:\.[^/]*)?$"
    r"|(?:^|/)hooks(?:/|$)"
    r"|^docs/intent/|^docs/agents/(?:elon-dispatch|team)\.md$|^templates/agent-team/"
    r"|^script/(?:usage-gate\.py|heavy-gate|head-checks|pr-body-gate\.py|agent-team\.sh|agent-hooks/guard\.sh|guard-)"
    r"|^script/(?:coordinator-publication|fleet-watch|post-verdict|ship|pr-review|pr-review-gates)\.sh"
    r"|^script/lib/(?:money-paths|protected-paths|pr-review-gates)\.sh"
    r"|(?:^|/)bin/owner-approve\.sh$|\.rules$|(?:^|/)\.env",
    re.I,
)
_VERIFIER_CAMEL_RE = re.compile(r"([a-z0-9])([A-Z])|([A-Z]+)([A-Z][a-z])")


_VERIFIER_REVIEW_HIGH_RISK_RE = re.compile(
    r"(?:^|/)prisma/|\.prisma$|(?:^|/)migrations?/|\.sql$"
    r"|(?:^|/)(?:\.claude|\.github|\.orca|deploy|infra|terraform|k8s|helm|docker)/"
    r"|(?:^|/)docker-compose(?:\.[^/]*)?$"
    r"|(?:^|/)hooks(?:/|$)"
    r"|^docs/intent/|^docs/agents/(?:elon-dispatch|team)\.md$|^templates/agent-team/"
    r"|^script/(?:usage-gate\.py|heavy-gate|head-checks|pr-body-gate\.py|agent-team\.sh|agent-hooks/guard\.sh|guard-)"
    r"|^script/(?:coordinator-publication|fleet-watch|post-verdict|ship|pr-review|pr-review-gates)\.sh"
    r"|^script/lib/(?:money-paths|protected-paths|pr-review-gates)\.sh"
    r"|(?:^|/)bin/owner-approve\.sh$|\.rules$|(?:^|/)\.env",
    re.I,
)


def _high_risk_path_match(path, path_re):
    if not isinstance(path, str) or not path.strip():
        return True
    norm = path.replace("\\", "/")
    parts = [p for p in norm.split("/") if p]
    if not parts:
        return True
    name = parts[-1]
    if name in _VERIFIER_HIGH_RISK_NAMES or re.fullmatch(r"settings[^/]*\.json", name, re.I):
        return True
    if path_re.search(norm):
        return True
    for seg in parts:
        compact = re.sub(r"[^a-z0-9]+", "", seg.lower())
        if any(stem in compact for stem in _VERIFIER_HIGH_RISK_STEMS):
            return True
        split_camel = _VERIFIER_CAMEL_RE.sub(
            lambda m: (m.group(1) or m.group(3)) + "_" + (m.group(2) or m.group(4)), seg,
        )
        if any(tok in _VERIFIER_HIGH_RISK_SHORT_WORDS
               for tok in re.split(r"[^a-z0-9]+", split_camel.lower()) if tok):
            return True
    return False


def is_high_risk_verifier_path(path):
    """Fail-closed check for qa-sdet paths requiring cross-family Claude Opus/Fable verification (Option A)."""
    return _high_risk_path_match(path, _VERIFIER_HIGH_RISK_RE)


def is_high_risk_review_path(path):
    """Fail-closed check for pr-review.sh paths requiring reviewer_strong (auth/money/billing/schema/hooks/protected)."""
    return _high_risk_path_match(path, _VERIFIER_REVIEW_HIGH_RISK_RE)


def classify_verifier_risk(*, labels=(), issue_bodies=(), paths=None, size=None, high_risk_path_fn=None):
    """Option A fail-closed risk classifier: ('high', reasons) or ('low', []).

    High-risk triggers: P0, bug, size:L, review-strong, Secops: required, size not in (S, M),
    missing/empty paths, or any path hitting low_risk_high_risk_path / protected / auth / money / schema / hooks.
    """
    reasons = []
    for raw in labels or ():
        name = (raw.get("name") if isinstance(raw, dict) else raw) or ""
        low = str(name).strip().lower()
        if low in _HIGH_RISK_VERIFIER_LABELS:
            reasons.append(f"label:{low}")
    if size is not None:
        sz = str(size).strip().upper()
        if sz not in ("S", "M"):
            reasons.append(f"size:{sz or 'unknown'}")
    for body in issue_bodies or ():
        if isinstance(body, str) and _SECOPS_REQUIRED_RE.search(body):
            reasons.append("secops:required")
            break
    if paths is None:
        reasons.append("missing_paths")
    else:
        path_list = list(paths)
        if not path_list:
            reasons.append("empty_paths")
        else:
            for p in path_list:
                hit = is_high_risk_verifier_path(p)
                if not hit and high_risk_path_fn is not None:
                    try:
                        hit = bool(high_risk_path_fn(p))
                    except Exception:
                        hit = True
                if hit:
                    reasons.append(f"high_risk_path:{p}")
                    break
    return ("high", reasons) if reasons else ("low", [])


def _same_verifier_model(left_agent, left_model, right_agent, right_model):
    """True when two (agent, model) pairs represent the exact or normalized same model."""
    la = (left_agent or "").strip().lower()
    lm = (left_model or "").strip().lower()
    ra = (right_agent or "").strip().lower()
    rm = (right_model or "").strip().lower()
    if not la or not lm or not ra or not rm:
        return False
    if (la, lm) == (ra, rm):
        return True
    if la == ra == "claude" and same_claude_model(lm, rm):
        return True
    if la == ra == "antigravity" and family({"provider": la, "model": lm}) == "gemini" and same_gemini_model(lm, rm):
        return True
    return False


def validate_verifier_pair(builder_agent, builder_model, verifier_agent, verifier_model, *, tag="", risk=None):
    """Validate verifier vs builder pair fail-closed. Returns (ok, verifier_mode, reason)."""
    ba = (builder_agent or "").strip()
    bm = (builder_model or "").strip()
    va = (verifier_agent or "").strip()
    vm = (verifier_model or "").strip()
    if not ba or not bm:
        return False, "unknown", "missing_builder"
    if not va or not vm:
        return False, "unknown", "missing_verifier"
    bf = model_family(ba, bm)
    vf = model_family(va, vm)
    same_family = bool(bf and vf and bf != "unknown" and vf != "unknown" and bf == vf)
    mode = "same-family" if same_family else "cross-family"
    if _same_verifier_model(ba, bm, va, vm):
        return False, mode, "same_agent_model"
    if same_family and (tag or "").strip() != "same-family-different-model":
        return False, mode, "same_family_untagged"
    if same_family and risk == "high":
        return False, mode, "high_risk_same_family_refused"
    return True, mode, "ok"


def _pick_option_a_gemini_verifier(candidates, rows, avoid_model=None, skip_model=None, failed=(), eval_row=None,
                                   avoid_provider=None, known=None):
    """Option A non-sensitive size:S/size:M Gemini qa-sdet pick: choose the other Gemini model, never avoid_model."""
    if not avoid_model or avoid_provider == "antigravity":
        return None
    now = time.time()
    floor = low_headroom_floor()
    for extra in _GEMINI_FALLBACK:
        if (same_gemini_model(extra["model"], avoid_model)
                or same_gemini_model(extra["model"], skip_model)
                or is_failed(extra, failed)):
            continue
        if known is not None and extra["model"] not in known and antigravity_pool(extra["model"]) is None:
            continue
        extra_key = (extra["provider"], _gated_model(extra))
        if extra_key in rows:
            extra_row = rows[extra_key]
        elif eval_row is not None:
            extra_row = eval_row(extra)
            rows[extra_key] = extra_row
        else:
            continue
        if extra_row.get("verdict") != "allowed":
            continue
        room, fraction = headroom(extra_row)
        low = room is not None and room / extra_row.get("accounts", 1) < floor
        reason = "; ".join(filter(None, (extra_row.get("reason"), "low_headroom" if low else None))) or None
        existing = next((c for c in candidates if c["provider"] == extra["provider"] and c["model"] == extra["model"]), None)
        if existing is not None:
            existing.update({
                "verdict": extra_row["verdict"],
                "headroom": room,
                "headroom_fraction": fraction,
                "headroom_per_day": pace(extra_row, now),
                "reason": reason,
                "low_headroom": low,
                "reading_age_min": extra_row.get("reading_age_min"),
                "last_headroom": extra_row.get("headroom"),
                "excluded_family": False,
                "eligible": True,
                "same_family_fallback": True,
                "option_a_same_family": True,
                "tag": "same-family-different-model",
                "verifier_mode": "same-family",
            })
            return existing
        picked = {
            **extra,
            "verdict": extra_row["verdict"],
            "headroom": room,
            "headroom_fraction": fraction,
            "headroom_per_day": pace(extra_row, now),
            "reason": reason,
            "low_headroom": low,
            "reading_age_min": extra_row.get("reading_age_min"),
            "last_headroom": extra_row.get("headroom"),
            "excluded_family": False,
            "excluded_provider": False,
            "failed": False,
            "cli_args": cli_args(extra),
            "eligible": True,
            "same_family_fallback": True,
            "option_a_same_family": True,
            "tag": "same-family-different-model",
            "verifier_mode": "same-family",
        }
        candidates.append(picked)
        return picked
    return None


def pick(role, avoid, cap, ceiling, per_worker, avoid_provider=None, auto=False, tier=None, hosts=(), sensitive=False, avoid_model=None,
         bounded=False, no_ui=False, skip_model=None, failed=(), risk=None):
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
    # Fail-closed Option A risk tier: --sensitive, --tier strong, or reviewer_strong always override --risk low to high.
    effective_risk = risk
    if sensitive or tier == "strong" or role == REVIEWER_STRONG_ROLE:
        if effective_risk == "low":
            effective_risk = "high"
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
    # Option A non-sensitive size:S/size:M Gemini-built cold review stays cross-family using Claude Sonnet (#3671).
    if role in ("reviewer", REVIEWER_LIGHT_ROLE) and avoid == "gemini" and effective_risk == "low":
        sonnet_entry = {"provider": "claude", "model": "sonnet", "effort": "medium"}
        non_haiku = [e for e in chain if not (e.get("provider") == "claude" and claude_model(e.get("model")) == "haiku")]
        has_sonnet = any(e.get("provider") == "claude" and claude_model(e.get("model")) == "sonnet" for e in non_haiku)
        if not has_sonnet:
            chain = [sonnet_entry, *non_haiku]
        else:
            chain = sorted(non_haiku, key=lambda e: 0 if (e.get("provider") == "claude" and claude_model(e.get("model")) == "sonnet") else 1)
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

    def _eval_fallback_row(entry):
        return run(entry["provider"], cap, ceiling, per_worker=per_worker, model=_gated_model(entry), auto=auto,
                   role=reported, **({"host": target} if target and entry["provider"] in ("grok", "claude", "antigravity") else {}))

    # Option A (#3671): non-sensitive size:S/size:M Gemini-built qa-sdet routes to same-family-different-model Gemini
    # (neon <-> helium, never matching the builder's exact model) and stamps Tag: same-family-different-model.
    if role == "qa-sdet" and avoid == "gemini" and effective_risk == "low" and avoid_model:
        opt_a = _pick_option_a_gemini_verifier(
            candidates, rows, avoid_model=avoid_model, skip_model=skip_model, failed=failed,
            eval_row=_eval_fallback_row, avoid_provider=avoid_provider, known=known,
        )
        if opt_a is not None:
            chosen = opt_a
            print(f"option-a non-sensitive: routing to Gemini {chosen['model']}, "
                  f"same-family-different-model", file=sys.stderr)
    if chosen is None:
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
        fallback = _mark_claude_fallback(candidates, chain, rows, avoid_model, skip_model, failed,
                                         eval_row=_eval_fallback_row)
        if fallback is not None:
            chosen = fallback
            print(f"no other family has room: falling back to Claude {fallback['model']}, "
                  f"same-family-different-model", file=sys.stderr)
    elif (role in GEMINI_FALLBACK_ROLES and avoid == "gemini" and avoid_model and chosen is None
            and not (role == "qa-sdet" and effective_risk == "high")
            and verifier_families and _verifiers_blocked(chain, verifier_families, rows)):
        fallback = _mark_gemini_fallback(candidates, chain, rows, avoid_model, skip_model, failed,
                                         eval_row=_eval_fallback_row, avoid_provider=avoid_provider)
        if fallback is not None:
            chosen = fallback
            print(f"no other family has room: falling back to Gemini {fallback['model']}, "
                  f"same-family-different-model", file=sys.stderr)
    # Fail-closed guard: never select the builder's exact or normalized same model.
    if chosen is not None and avoid_model:
        if ((chosen["provider"] == "antigravity" and family(chosen) == "gemini"
             and same_gemini_model(chosen["model"], avoid_model))
                or (chosen["provider"] == "claude" and same_claude_model(chosen["model"], avoid_model))
                or (avoid_provider and chosen["provider"] == avoid_provider
                    and chosen["model"].lower() == avoid_model.lower())):
            chosen = None
    verifier_mode = None
    if chosen is not None:
        is_same_fam = bool(chosen.get("same_family_fallback") or (avoid and family(chosen) == avoid))
        verifier_mode = "same-family" if is_same_fam else "cross-family"
        chosen["verifier_mode"] = verifier_mode
    resets = [r["blocked_until"] for r in rows.values() if r.get("blocked_until")]
    until = min(resets) if resets else None
    return {"role": reported, "selected": chosen, "queue": chosen is None, "candidates": candidates,
            "low_headroom": bool(chosen and chosen.get("low_headroom")),
            "risk": effective_risk, "verifier_mode": verifier_mode,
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


def _format_pools_lines(report):
    """Render human-readable lines for Claude and Antigravity subscription pools."""
    lines = []
    if report["cooldown_error"]:
        lines.append(f"ERROR: {report['cooldown_error']}")
    for sub in report.get("subscriptions") or []:
        prov = sub.get("provider") or "claude"
        acct = sub.get("account") or sub.get("org_uuid") or sub.get("account_key") or "-"
        hr = "-" if sub.get("headroom") is None else f"{sub['headroom']:g}%"
        used = "-" if sub.get("weekly_used") is None else f"{sub['weekly_used']:g}%"
        resets = sub.get("resets_local") or "-"
        age = "-" if sub.get("reading_age_min") is None else f"{sub['reading_age_min']:g}m"
        hosts = ",".join(sub.get("hosts") or []) or "-"
        extra = f" ({sub['reason']})" if sub.get("reason") else ""
        pool_bits = []
        if prov == "antigravity" and isinstance(sub.get("pools"), dict):
            gem = sub["pools"].get("gemini-pro") or sub["pools"].get("gemini-flash")
            if gem:
                pool_bits.append(f"gemini={gem['weekly_used']:g}%/{gem['headroom']:g}%")
            cl = sub["pools"].get("claude")
            if cl:
                pool_bits.append(f"claude={cl['weekly_used']:g}%/{cl['headroom']:g}%")
        suffix = f"  [{', '.join(pool_bits)}]" if pool_bits else ""
        lines.append(
            f"{prov}  {acct}  {sub['verdict']}  used={used}  headroom={hr}  "
            f"resets={resets}  age={age}  hosts={hosts}{suffix}{extra}"
        )
    if not (report.get("subscriptions") or []) and not report["cooldown_error"]:
        lines.append("no subscription pools found")
    return lines


def _cmd_pools(a):
    claude_ceiling = a.ceiling if a.ceiling is not None else ceiling_for("claude", a.role)
    agy_ceiling = a.ceiling if a.ceiling is not None else ceiling_for("antigravity", a.role)
    reserve = a.reserve if a.reserve is not None else 0.0
    report = all_subscription_pools(
        claude_ceiling=claude_ceiling, agy_ceiling=agy_ceiling, reserve=reserve, role=a.role,
    )
    if a.json:
        print(json.dumps(report))
    else:
        for line in _format_pools_lines(report):
            print(line)
    if report["cooldown_error"]:
        return 3
    subs = list(report.get("subscriptions") or [])
    if any(p["verdict"] == "allowed" for p in subs):
        return 0
    if subs and all(p["verdict"] == "blocked" for p in subs):
        return 3
    return 4


def _cmd_probe_agy(a):
    target_host = a.host[0] if len(a.host) == 1 else None
    result = probe_stale_antigravity_accounts(max_age_min=a.max_age_min, host=target_host)
    if a.json:
        print(json.dumps(result))
    else:
        probed = result.get("probed") or []
        ok_n = sum(1 for item in probed if item.get("status") == "ok")
        if result.get("skipped"):
            if probed:
                print(f"probe-agy ({result.get('host')}): probed {len(probed)} account(s), "
                      f"{ok_n} refreshed, stopped ({result['skipped']}), restored={result.get('restored')}")
            else:
                print(f"probe-agy ({result.get('host')}): skipped ({result['skipped']})")
        else:
            print(f"probe-agy ({result.get('host')}): probed {len(probed)} account(s), "
                  f"{ok_n} refreshed, restored={result.get('restored')}")
    return 0 if result.get("restored", True) else 1


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["check", "show", "pick", "banner", "exhausted", "publish", "link", "family",
                                    "validate-verifier", "pools", "pool-cooldown", "probe-agy"])
    ap.add_argument("--agent")
    ap.add_argument("--builder-agent", help="validate-verifier: builder agent")
    ap.add_argument("--builder-model", help="validate-verifier: builder model")
    ap.add_argument("--verifier-agent", help="validate-verifier: verifier agent")
    ap.add_argument("--verifier-model", help="validate-verifier: verifier model")
    ap.add_argument("--tag", default="", help="validate-verifier: optional verdict tag (e.g. same-family-different-model)")
    ap.add_argument("--org-uuid", help="Claude subscription org_uuid for pool-cooldown")
    ap.add_argument("--until", help="Cooldown reset time (ISO-8601 or epoch seconds) for pool-cooldown")
    ap.add_argument("--reason", help="Short non-secret reason label for pool-cooldown")
    ap.add_argument("--from-stdin", action="store_true",
                    help="pool-cooldown: parse stdin for monthly spend limit / usageLimitReached / rate limit and resetsAt")
    ap.add_argument("--max-age-min", type=float, default=60.0,
                    help="probe-agy: refresh saved Antigravity accounts missing or older than this many minutes (default 60)")
    ap.add_argument("--host", action="append", default=[])
    ap.add_argument("--provider", choices=["claude", "cursor", "antigravity", "grok"])
    ap.add_argument("--model", help="Antigravity model id (pool), Claude model (for model-scoped pauses), or Cursor model checked against included usage")
    ap.add_argument("--role")
    ap.add_argument("--tier", choices=["strong", "medium"],
                    help="medium: a size:M builder unit, Antigravity gemini-helium-high then Claude opus then sonnet (ignored with --sensitive). strong: for architect-pm, Claude opus high then Antigravity gemini-4-neon-high (never fable); for builders, walk the Strong chain, Antigravity gemini-4-neon-high, Claude fable high, then opus high, never Grok; wins over --sensitive")
    ap.add_argument("--sensitive", action="store_true",
                    help="a sensitive fullstack-dev unit (Antigravity gemini-4-neon-high, then Claude opus high, never Grok) or high-stakes qa-sdet/reviewer_strong escalation (Claude fable high ahead of opus high)")
    ap.add_argument("--risk", choices=["low", "high"], default=None,
                    help="Option A verifier risk tier: low routes non-sensitive size:S/size:M Gemini-built qa-sdet to same-family-different-model Gemini and pr-review to Claude Sonnet; high keeps cross-family Claude Opus/Fable")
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
    ap.add_argument("--no-switch", action="store_true",
                    help="check: do not switch active Orca account during evaluation (read-only probe)")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    if a.cmd == "family":
        if not a.agent or not a.model:
            ap.error("family requires --agent and --model")
        print(model_family(a.agent, a.model) or "unknown")
        return 0
    if a.cmd == "validate-verifier":
        ok, mode, reason = validate_verifier_pair(
            a.builder_agent, a.builder_model, a.verifier_agent, a.verifier_model, tag=a.tag, risk=a.risk,
        )
        if a.json:
            print(json.dumps({"ok": ok, "verifier_mode": mode, "reason": reason}))
        else:
            print(f"{mode} {reason}")
        return 0 if ok else 1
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
        return _cmd_pools(a)
    if a.cmd == "probe-agy":
        return _cmd_probe_agy(a)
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
                          bounded=a.bounded, no_ui=a.no_ui, skip_model=a.skip_model, failed=a.failed, risk=a.risk)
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
            if not remote:
                with _agy_switch_lock(exclusive=False) as lock:
                    if not lock:
                        for pool in ("claude", "gemini-flash", "gemini-pro"):
                            out.append(_agy_switch_lock_blocked_result(lock, pool=pool))
                        continue
                sw_state = _load_agy_switch_state(now)
                rb = sw_state.get("rollback_failed")
                ps = sw_state.get("pending_switch")
                if rb:
                    for pool in ("claude", "gemini-flash", "gemini-pro"):
                        out.append(_agy_rollback_blocked_result(rb, pool=pool))
                    continue
                if ps:
                    for pool in ("claude", "gemini-flash", "gemini-pro"):
                        out.append(_agy_pending_blocked_result(ps, pool=pool))
                    continue
            signed_out_path = None
            signed_out_at = None
            has_remote_agy = False
            agy_accts = None
            show_aliases = None
            show_key = None
            if READERS[name] is antigravity_reading:
                if remote:
                    status, path, data, r_id = _per_host_agy_info(remote, now)
                    if status == "invalid_host":
                        for pool in ("claude", "gemini-flash", "gemini-pro"):
                            out.append({"provider": f"{name}/{pool}", "host": remote, "verdict": "unknown",
                                        "reason": f"invalid host name: {remote}", "source": STATE,
                                        "reading_age_min": None})
                        continue
                    remote_state = _load_remote_agy_state(remote, now)
                    if remote_state is not None:
                        for pool in ("claude", "gemini-flash", "gemini-pro"):
                            out.append(_remote_agy_state_blocked_result(remote, remote_state, pool=pool))
                        continue
                    show_key = (r_id or {}).get("account_key")
                    show_aliases = _agy_key_aliases(
                        subject=(r_id or {}).get("account_subject"),
                        email=(r_id or {}).get("account_email"),
                        account_key=show_key,
                    ) or None
                    if status == "signed_out":
                        pools = {}
                        signed_out_path, signed_out_at = path, data
                    elif status == "ok":
                        pools = data or {}
                        has_remote_agy = True
                    else:
                        pools = antigravity_reading(now=now) or {}
                else:
                    agy_accts = _fleet_agy_accounts_for_show(now)
                    if agy_accts:
                        show_key = agy_accts.get("active_account_key")
                        show_aliases = set(agy_accts.get("active_aliases") or ()) or _agy_key_aliases(
                            subject=agy_accts.get("active_subject"),
                            email=agy_accts.get("active_email"),
                            account_key=show_key,
                        ) or None
                        pools = dict(agy_accts.get("active") or {})
                        if not pools:
                            pools = antigravity_pools() or {}
                            for pool_name, resets in read_banners(now, account_key=show_aliases).items():
                                pools[pool_name] = {"pct": 100.0, "resets_at": resets, "observed_at": now, "source": "banner"}
                    else:
                        _st, _tp, local_id, _obs = _read_agy_telemetry_file(
                            os.environ.get("HOST_TELEMETRY_FILE") or HOST_TELEMETRY_FILE, now,
                        )
                        if local_id and local_id.get("account_key"):
                            show_key = local_id["account_key"]
                            show_aliases = _agy_key_aliases(
                                subject=local_id.get("account_subject"),
                                email=local_id.get("account_email"),
                                account_key=show_key,
                            ) or None
                        pools = antigravity_reading(now=now) or {}
            else:
                pools = READERS[name]() or {}
            running, points = running_reserve(name, a.reserve, host=remote) if pools else (None, 0.0)
            eff_ceiling = a.ceiling or ceiling_for(name, a.role)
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
                    row = antigravity_result(pools, eff_ceiling, now, pool=pool,
                                             reserve=points, running=running, host=remote)
                    if show_key:
                        row["account_key"] = show_key
                    if not remote and agy_accts and not row.get("blind"):
                        combined = antigravity_combined(pool, eff_ceiling, points, now, accounts=agy_accts)
                        if combined:
                            row["active_headroom"] = row.get("headroom")
                            if row.get("verdict") == "blocked":
                                row.update({k: v for k, v in combined.items() if k not in ("headroom", "pace")})
                                row["headroom"] = 0.0
                                row["pace"] = 0.0
                            else:
                                row.update(combined)
                        acct_rows = _agy_show_account_readings(agy_accts, pool, eff_ceiling, now)
                        if acct_rows:
                            row["account_readings"] = acct_rows
                    out.append(row)
        else:
            row = run(name, a.cap, a.ceiling, per_worker=a.reserve, model=a.model, auto=a.auto, role=a.role,
                      allow_switch=(a.cmd != "show" and not a.no_switch),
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
