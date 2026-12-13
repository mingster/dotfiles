#!/usr/bin/env python3
"""PreToolUse Bash hook: enforce the usage gate on every Orca worker-start.

Wired from each agent team's .claude/settings.json. For every
`orca orchestration worker-start ... --agent <id>` in the command it runs
`usage-gate.py check --provider <id>` (claude, cursor, antigravity and grok, whose gate is one live worker per host) and denies the
command when the gate exits 3, with the gate's reason and reset time.
Antigravity gates on the named --model pool, or the approved Gemini Flash pool without a model.
Cursor forwards --model so non-Composer models reach the gate's unknown path (ADR 0001).
Known roles from the task title receive advisory `pick --role` recommendations. A command scoped USAGE_GATE_OVERRIDE reason bypasses
routing enforcement and is logged, but never bypasses the weekly ceiling gate.

Fail closed (owner 2026-11-06): a worker-start with no usable reading is denied, for an unknown agent,
a worker-start without --agent, gate exit 4 (no or stale reading), any gate error and any error here.
Every other command passes untouched. Exit 0 always; a block is a JSON permissionDecision of "deny".
"""
import importlib.util, json, os, re, shlex, subprocess, sys, time
from datetime import datetime, timezone

GATE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "usage-gate.py")
FLEET_WATCH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-watch.py")
GATED = {"claude", "cursor", "antigravity", "grok"}
PUNCT = set(";&|\n()<>")
HEREDOC = re.compile(r"<<-?\s*(['\"]?)(\w+)\1[^\n]*\n.*?\n\s*\2\s*(?=\n|$)", re.S)
VAR = re.compile(r"^\$\{?(\w+)\}?$")


def starts(cmd):
    """Worker starts with provider, title role and command scoped override.

    A `$VAR` agent resolves from a `VAR=x` or `for VAR in x y` in the same command."""
    cmd = HEREDOC.sub("<<", cmd.replace("\\\n", " "))   # heredoc bodies are text, not commands
    try:
        lex = shlex.shlex(cmd, posix=True, punctuation_chars="".join(PUNCT))
        lex.whitespace, lex.commenters, lex.whitespace_split = " \t\r", "", True
        toks = list(lex)
    except ValueError:
        remote = bool(re.search(r"worker-start\b.*?\s--on[=\s]", cmd, re.S))
        return [{"provider": m.group(1), "role": None, "override": None, "remote": remote}
                for m in re.finditer(r"worker-start\b.*?--agent[=\s]+['\"]?([\w.-]+)", cmd, re.S)]
    stop = lambda t: (t and set(t) <= PUNCT) or t == "worker-start"
    env = {}
    for i, t in enumerate(toks):
        if re.match(r"^\w+=", t):
            env[t.split("=", 1)[0]] = [t.split("=", 1)[1]]
        elif t == "for" and toks[i + 2:i + 3] == ["in"]:
            words = toks[i + 3:]
            env[toks[i + 1]] = words[:next((n for n, w in enumerate(words) if stop(w) or w == "do"), len(words))]
    out = []
    for i, t in enumerate(toks):
        if t != "worker-start" or i == 0 or toks[i - 1] != "orchestration":
            continue
        end = next((j for j in range(i + 1, len(toks)) if stop(toks[j])), len(toks))
        flags = toks[i + 1:end]
        def option(name):
            for j, word in enumerate(flags):
                if word == name and j + 1 < len(flags):
                    return flags[j + 1]
                if word.startswith(name + "="):
                    return word.split("=", 1)[1]
            return None
        agent = option("--agent")
        title = option("--task-title") or ""
        role_match = re.match(r"^#\d+\|([a-z][a-z-]*)(?:\|.*)?$", title) or re.match(r"^([a-z][a-z0-9-]*)\s+-\s+\S", title)
        role = role_match.group(1) if role_match else None
        # Overrides are environment prefixes of this simple command only. A spec,
        # an echo argument, or an earlier command cannot grant the override.
        begin = i
        while begin > 0 and not stop(toks[begin - 1]):
            begin -= 1
        prefix = toks[begin:i]
        while prefix and prefix[0] in ("do", "then", "env"):
            prefix = prefix[1:]
        override = None
        for word in prefix:
            if not re.match(r"^\w+=", word):
                break
            if word.startswith("USAGE_GATE_OVERRIDE="):
                override = word.split("=", 1)[1].strip() or None
        m = VAR.match(agent or "")
        providers = env.get(m.group(1), [agent]) if m else [agent]
        # Only one plain --model value names a pool; anything else uses the default Flash pool.
        models = [w.split("=", 1)[1] if "=" in w else (flags[j + 1] if j + 1 < len(flags) else "")
                  for j, w in enumerate(flags) if w == "--model" or w.startswith("--model=")]
        model = models[0] if len(models) == 1 and re.match(r"^[\w.:-]+$", models[0]) \
            and not models[0].startswith("-") else None
        spec = option("--spec")
        out += [{"provider": provider.lower() if provider else None, "role": role,
                 "override": override, "model": model, "spec": spec, "repo": option("--repo"),
                 "remote": option("--on") is not None} for provider in providers]
    return out


def agents(cmd):
    return [start["provider"] for start in starts(cmd)]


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


def load_roles():
    path = os.environ.get("USAGE_GATE_PRESETS", os.path.expanduser("~/.orca/presets.json"))
    with open(path) as f:
        roles = dict(json.load(f).get("roles", {}))
    proj_path = project_presets_path()
    if proj_path:
        with open(proj_path) as f:
            proj = json.load(f)
        if isinstance(proj, dict):
            proj_roles = proj.get("roles") if isinstance(proj.get("roles"), dict) else {
                k: v for k, v in proj.items() if isinstance(v, dict) and k not in ("tiers",)
            }
            for rname, rval in proj_roles.items():
                if isinstance(rval, dict) and isinstance(roles.get(rname), dict):
                    roles[rname] = {**roles[rname], **rval}
                else:
                    roles[rname] = rval
    return roles


def routing(start):
    role, provider = start["role"], start["provider"]
    try:
        if start["override"]:
            state = os.environ.get("USAGE_GATE_STATE", os.path.expanduser("~/.claude/state/usage-gate"))
            os.makedirs(state, exist_ok=True)
            with open(state + "/overrides.log", "a") as f:
                f.write(json.dumps({"at": datetime.now(timezone.utc).isoformat(), "role": role,
                                   "provider": provider, "reason": start["override"]}) + "\n")
        roles = load_roles()
        if role not in roles:
            print("usage-gate-hook: no known role prefix; provider pick not enforced.", file=sys.stderr)
            return None
        if start["override"]:
            return None
        result = subprocess.run([sys.executable, GATE, "pick", "--role", role, "--json"],
                                capture_output=True, text=True, timeout=30)
        if result.returncode not in (0, 3, 4):
            raise ValueError(f"pick exit {result.returncode}")
        picked = json.loads(result.stdout)
        chosen = picked.get("selected")
        if chosen and chosen["provider"] == provider:
            return None
        def room(p):
            c = next((c for c in picked.get("candidates", []) if c["provider"] == p), {})
            value, fraction = c.get("headroom"), c.get("headroom_fraction")
            return "unknown" if value is None else f"{value:g}% ({fraction * 100:.1f}% of ceiling)"
        recommended = chosen["provider"] if chosen else "no provider"
        print(f"Usage gate pick recommends {recommended} for {role}; "
                f"{provider} headroom {room(provider)}, {recommended} headroom {room(recommended)}. "
                "Use the pick flags, or prefix a deliberate override with USAGE_GATE_OVERRIDE='<reason>'.", file=sys.stderr)
        return None
    except Exception as exc:
        print(f"usage-gate-hook: pick failed ({exc}); worker-start allowed without routing enforcement.",
              file=sys.stderr)
        return None


def reason(provider, d):
    reserve = f", incl. {d['reserve']:g}% held for {d['running']} running worker(s)" if d.get("reserve") else ""
    why = (f"weekly ceiling ({d.get('weekly_used')}% of the week used, ceiling {d.get('ceiling')}%{reserve})"
           if "weekly_used" in d else d.get("reason", "see usage-gate.py check"))
    return (f"Usage gate blocked {provider}: {why}. Resets {d.get('blocked_until_local', 'unknown')} (local time). "
            "Use the next provider in the fallback order that passes the gate, or stop dispatching and report it.")


def dispatch_repo(env=None):
    """id:<repo> for this process's Orca dispatch, or None.

    A worker-start with no --repo still belongs to the dispatch that runs the command.
    The workspace id is <repo-id>::<path>, and the placement table keys that repo id.
    """
    source = os.environ if env is None else env
    for key in ("ORCA_WORKSPACE_ID", "ORCA_WORKTREE_ID"):
        repo_id, sep, _path = (source.get(key) or "").strip().partition("::")
        if sep and re.fullmatch(r"[\w.-]+", repo_id):
            return "id:" + repo_id
    return None


def coordinator_overflow(repo=None):
    try:
        spec = importlib.util.spec_from_file_location("fleet_watch", FLEET_WATCH)
        fw = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fw)
        load_per_core = fw.coordinator_load_per_core()
        free_gb = fw.coordinator_free_gb()
        load_breached = load_per_core is not None and load_per_core >= fw.COORDINATOR_MAX_LOAD_PER_CORE
        mem_breached = free_gb is not None and free_gb < fw.COORDINATOR_MIN_FREE_GB
        if not load_breached and not mem_breached:
            return None
        cfg_path = os.environ.get("FLEET_WATCH_CONFIG") or os.path.expanduser("~/.config/fleet-watch/config.json")
        config = {}
        if cfg_path and os.path.isfile(cfg_path):
            with open(cfg_path) as f:
                config = json.load(f)
        receipt = fw.admit(config.get("local_host") or "local", config, repo=repo or None)
        if not receipt.get("admitted"):
            return "Coordinator capacity gate blocked local worker-start: " + (
                receipt.get("reason") or "load or memory threshold exceeded"
            )
    except Exception as exc:
        return f"Coordinator capacity check failed ({exc}); local worker-start denied."
    return None


CACHE_TTL = 30  # seconds a cached allow stands; a block is never cached (#1313)


def cache_file(provider, model):
    state = os.environ.get("USAGE_GATE_STATE", os.path.expanduser("~/.claude/state/usage-gate"))
    return os.path.join(state, "hook-allow-" + re.sub(r"[^\w.-]", "_", f"{provider}-{model or ''}") + ".json")


def cached_over_worker_ceiling(provider, detail):
    """True when a cached allow is already at the current worker ceiling.

    The cache remembers an allow for 30 seconds. A reading taken under a higher ceiling
    (Antigravity 95) must not start a worker once worker_ceilings says 90.
    """
    if not isinstance(detail, dict) or detail.get("weekly_used") is None:
        return False
    try:
        used = float(detail["weekly_used"]) + float(detail.get("reserve") or 0)
    except (TypeError, ValueError):
        return True
    path = os.environ.get("USAGE_GATE_CONFIG") or os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "usage-gate.config.json")
    try:
        with open(path) as handle:
            config = json.load(handle)
        ceilings = config["ceilings"]
        ceiling = float(config.get("worker_ceilings", {}).get(
            provider, ceilings.get(provider, config["default_ceiling"])))
    except (OSError, ValueError, KeyError, TypeError):
        return True
    return used >= ceiling


def cached_allow(provider, model):
    """The gate's last allowed reading for this provider and pool, if it is fresh and still under the worker ceiling."""
    try:
        with open(cache_file(provider, model)) as f:
            entry = json.load(f)
        if 0 <= time.time() - entry["at"] < CACHE_TTL and not cached_over_worker_ceiling(provider, entry.get("detail")):
            return entry["detail"]
    except Exception:
        pass
    return None


def remember_allow(provider, model, detail):
    try:
        path = cache_file(provider, model)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.{os.getpid()}"
        with open(tmp, "w") as f:
            json.dump({"at": time.time(), "detail": detail}, f)
        os.replace(tmp, path)
    except Exception:
        pass


def emit(blocked):
    if blocked:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                 "permissionDecisionReason": " ".join(blocked)}}))


def main():
    global starting
    data = json.load(sys.stdin)
    if data.get("tool_name") != "Bash":
        return
    cmd = (data.get("tool_input") or {}).get("command") or ""
    if "worker-start" not in cmd:
        return
    starting = True
    blocked = []
    commands = starts(cmd)
    # A heredoc inside $( ) can expand to nothing; Orca then starts a worker with no brief.
    if any(c.get("spec") is not None and (not c["spec"].strip() or re.match(r"\$\(\s*cat\s*<<", c["spec"]))
           for c in commands):
        blocked.append("Refused an empty --spec (or a heredoc inside $( ), which can expand empty): "
                       "write the brief to a file and pass --spec \"$(cat <file>)\".")
    # The start tool refreshes the target host; a direct remote start would skip that.
    if any(c.get("remote") for c in commands):
        blocked.append("Refused a direct remote worker-start: use script/start-remote-worker.sh "
                       "with the same arguments.")
    if commands and any(not c.get("remote") for c in commands):
        repos = [c.get("repo") for c in commands if not c.get("remote") and c.get("repo")]
        overflow = coordinator_overflow(repos[0] if repos else dispatch_repo())
        if overflow:
            blocked.append(overflow)
    # Repair the preset link first, so the role check below never reads a stale copy.
    subprocess.run([sys.executable, GATE, "link"], capture_output=True, timeout=25)
    for start in commands:
        if start["provider"] in GATED:
            denial = routing(start)
            if denial:
                blocked.append(denial)
    checks = dict.fromkeys((start["provider"], start.get("model")
                            if start["provider"] in ("antigravity", "cursor") else None) for start in commands)
    for provider, model in checks:
        if provider not in GATED:
            blocked.append(f"Usage gate: no usage reading for agent {provider or '(none given)'}; "
                           "name a gated agent with --agent.")
            continue
        if cached_allow(provider, model) is not None:
            continue
        try:
            args = [sys.executable, GATE, "check", "--provider", provider]
            # Preserve unknown for a named pool; another pool cannot supply its quota.
            if model:
                args += ["--model", model]
            r = subprocess.run(args, capture_output=True, text=True, timeout=25)
            detail = json.loads(r.stdout or "{}")
        except Exception as e:
            blocked.append(f"Usage gate failed for {provider} ({e}); no reading, no start.")
            continue
        if r.returncode == 3:
            try:
                blocked.append(reason(provider, detail))
            except Exception:
                blocked.append(f"Usage gate blocked {provider}: {detail.get('reason', 'see usage-gate.py show')}.")
        elif r.returncode == 0:
            remember_allow(provider, model, detail)
            if detail.get("note"):
                print("usage-gate-hook: " + detail["note"], file=sys.stderr)
        elif r.returncode != 0:
            blocked.append(f"Usage gate: no usage reading for {provider} (gate exit {r.returncode}); "
                           f"source {detail.get('source', 'unknown')}: {detail.get('reason', 'unknown')}. "
                           "Use the next provider that passes the gate.")
    emit(blocked)


starting = False
try:
    main()
except Exception as e:
    if starting:
        emit([f"Usage gate hook failed ({e}); no reading, no start."])
sys.exit(0)
