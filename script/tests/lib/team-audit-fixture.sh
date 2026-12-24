# Shared setup for team-audit.test.sh and team-audit-regressions.test.sh (#2900).
# Source it after setting here (the script dir). It sets tmp (removed on exit), D (fake dotfiles), P (fake project),
# setup, the fake gh commands, the clean and breaching snapshots, check, assert_match, assert_not_match, pass and fail.
# shellcheck shell=bash
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
D="$tmp/dotfiles" P="$tmp/proj"

setup() { # a clean dotfiles tree and a project synced from it
  rm -rf "$D" "$P"
  mkdir -p "$D/script" "$D/templates/agent-team/.claude/agents" "$D/templates/agent-team/.agents/skills/elon" \
           "$D/.agents/skills/orca-team" "$P/.claude/agents" "$P/docs/agents"
  # Stand-in for agent-team.sh: records its arguments, and fails ("drift") when a team skill was hand edited.
  cat > "$D/script/agent-team.sh" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "${AGENT_TEAM_CALLS:-/dev/null}"
[ "$1" = "check" ] || exit 2
if grep -rqs 'hand edit' "$2/.agents/skills"; then echo "drift: $2/.agents/skills"; exit 1; fi
EOS
  printf -- '---\nname: elon\ndescription: Elon protocol.\n---\n\nThe Tech Lead pushes and merges.\n' > "$D/templates/agent-team/.agents/skills/elon/SKILL.md"
  printf -- '---\nname: orca-team\ndescription: Orca workers.\n---\n' > "$D/.agents/skills/orca-team/SKILL.md"
  for h in worker-pane-close.sh worker-pane-retry.sh worker-watch.sh role-colors.tsv; do
    touch "$D/.agents/skills/orca-team/$h"
  done
  printf '{"version": 3, "skills": {"orca-cli": {"source": "stablyai/orca"}}}\n' > "$D/.agents/.skill-lock.json"
  printf -- '---\nname: tech-lead\n---\nYou integrate branches and report to Elon.\n' > "$P/.claude/agents/tech-lead.md"
  printf 'The Tech Lead merges every PR.\n' > "$P/docs/agents/team.md"
  mkdir -p "$P/.agents/skills/elon"; cp "$D/templates/agent-team/.agents/skills/elon/SKILL.md" "$P/.agents/skills/elon/"
  mkdir -p "$D/.agents/skills/tdd"; printf -- '---\nname: tdd\ndescription: Test first.\n---\n' > "$D/.agents/skills/tdd/SKILL.md"
  GH_FAIL="" GH_READY="[]"; : > "$GH_CALLS"
}

# Fake gh on PATH. Every call is appended to $GH_CALLS as one line. issue list --label ready-for-agent prints $GH_READY;
# api graphql and the month's issue list print the fixtures; GH_FAIL makes every call fail.
fx="$here/tests/fixtures"
export GH_CALLS="$tmp/gh-calls" GH_FX="$fx"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'EOS'
#!/usr/bin/env bash
echo "$*" | tr '\n' ' ' >> "$GH_CALLS"; echo >> "$GH_CALLS"
[ -n "$GH_FAIL" ] && exit 1
case "$1 $2" in
  "api graphql") cat "$GH_FX/team-audit-graphql.json" ;;
  "issue list") case " $* " in *" --label ready-for-agent "*) printf '%s' "$GH_READY" ;; *) cat "$GH_FX/team-audit-issues.json" ;; esac ;;
  *) exit 1 ;;
esac
EOS
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

withremote() { ( cd "$P" && git init -q && git remote add origin https://github.com/acme/project-alpha.git ); }
with_pipeline() { # expose real pipeline scripts inside fake dotfiles for unified --check/--report/--auto-file tests
  local f base
  for f in "$here"/*; do
    base=$(basename "$f")
    [ "$base" = "agent-team.sh" ] && continue
    [ "$base" = "tests" ] && continue
    [ -e "$D/script/$base" ] || ln -s "$f" "$D/script/$base"
  done
}
commit() { # <repo> <message>: commit everything with a fixed identity
  ( cd "$1" && git add -A && git -c user.name=t -c user.email=t@t commit -qm "$2" )
}

pass=0; fail=0
check() { # name expected_exit output_regex
  out=$(DOTFILES="$D" "$here/team-audit.sh" "$P" 2>&1); code=$?
  if [ "$code" = "$2" ] && echo "$out" | grep -qE "$3"; then pass=$((pass+1)); echo "ok   $1"
  else fail=$((fail+1)); echo "FAIL $1 (exit $code)"; echo "$out"; fi
}


# Every ssh call goes to this stub, which logs it. Without it a --report run could reach a real host.
fake_ssh() {
  cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/bash
echo "ssh $*" >> "$SSH_CALLS"
[ "${SSH_FAIL:-}" = 1 ] && { echo "ssh: connect to host coord port 22: Connection refused" >&2; exit 255; }
printf '2026-11-20T10:00:00Z worker-startup run=a duration_s=40\n2026-11-20T11:00:00Z worker-startup run=b duration_s=60\n'
EOF
  chmod +x "$tmp/bin/ssh"; export SSH_CALLS="$tmp/ssh-calls"; : > "$SSH_CALLS"
}

assert_match() { # name actual expected_exit regex
  local name="$1" actual="$2" code="$3" want_code="$4" re="$5"
  if [ "$code" = "$want_code" ] && printf '%s\n' "$actual" | grep -qE -- "$re"; then
    pass=$((pass+1)); echo "ok   $name"
  else
    fail=$((fail+1)); echo "FAIL $name (exit $code, want $want_code)"; printf '%s\n' "$actual"
  fi
}

assert_not_match() { # name actual regex
  local name="$1" actual="$2" re="$3"
  if printf '%s\n' "$actual" | grep -qE -- "$re"; then
    fail=$((fail+1)); echo "FAIL $name (unexpected match for $re)"; printf '%s\n' "$actual"
  else
    pass=$((pass+1)); echo "ok   $name"
  fi
}

# Build clean and breaching offline snapshots for check-pipeline-sla.py and check-ci-perf.py.
cat > "$tmp/sla-clean.json" <<'JSON'
{
  "repos": ["acme/project-alpha", "mingster/dotfiles"],
  "open_prs": [],
  "merged_prs": [],
  "parked_rework": [],
  "backlog": {"supply": 15, "floor": 12, "merged_tickets": []}
}
JSON

cat > "$tmp/sla-breach.json" <<'JSON'
{
  "repos": ["acme/project-alpha", "mingster/dotfiles"],
  "open_prs": [
    {
      "repo": "mingster/dotfiles",
      "number": 501,
      "state": "OPEN",
      "isDraft": false,
      "labels": [{"name": "size:S"}],
      "createdAt": "2026-12-20T10:00:00Z",
      "updatedAt": "2026-12-20T10:00:00Z",
      "comments": []
    }
  ],
  "merged_prs": [],
  "parked_rework": [],
  "backlog": {"supply": 15, "floor": 12, "merged_tickets": []}
}
JSON

python3 - "$tmp/ci-clean.json" "$tmp/ci-breach.json" <<'PY'
import json, sys

clean_path, breach_path = sys.argv[1], sys.argv[2]
base_ts = [f"2026-12-{d:02d}T10:00:00Z" for d in range(14, 21)]

def make_run(idx, ts, sc_dur, test_dur, fallback=False):
    return {
        "repo": "mingster/dotfiles",
        "id": 1000 + idx,
        "event": "pull_request",
        "status": "completed",
        "conclusion": "success",
        "completed_at": ts,
        "fallback": fallback,
        "jobs": [
            {"id": 2000 + idx, "name": "shellcheck", "status": "completed", "conclusion": "success", "duration_s": sc_dur},
            {"id": 3000 + idx, "name": "script-tests", "status": "completed", "conclusion": "success", "duration_s": test_dur, "fallback": fallback},
        ],
    }

clean = {"generated_at": "2026-12-20T12:00:00Z", "repos": ["mingster/dotfiles"], "runs": [make_run(i, ts, 8, 60, False) for i, ts in enumerate(base_ts)]}
breach = {"generated_at": "2026-12-20T12:00:00Z", "repos": ["mingster/dotfiles"], "runs": [make_run(i, ts, 35, 60, True) for i, ts in enumerate(base_ts)]}
open(clean_path, "w").write(json.dumps(clean))
open(breach_path, "w").write(json.dumps(breach))
PY

# 3. --auto-file stateful fake gh supporting list/view/create and brief-lint verification
mkdir -p "$tmp/afbin"
cat > "$tmp/afbin/gh" <<'EOS'
#!/usr/bin/env python3
import json, os, sys

store_path = os.environ["FAKE_GH_STORE"]
created_path = os.environ["FAKE_GH_CREATED"]

def load_store():
    if os.path.exists(store_path):
        return json.load(open(store_path, encoding="utf-8"))
    return {"next": 100, "issues": []}

def save_store(data):
    json.dump(data, open(store_path, "w", encoding="utf-8"), indent=2)

args = sys.argv[1:]
if args[:2] == ["issue", "list"]:
    data = load_store()
    state = "open"
    search = ""
    i = 2
    while i < len(args):
        if args[i] == "--state":
            state = args[i + 1]; i += 2
        elif args[i] == "--search":
            search = args[i + 1]; i += 2
        elif args[i] in ("--label", "--repo", "--limit", "--json"):
            i += 2
        else:
            i += 1
    rows = []
    for iss in data["issues"]:
        if iss["state"].lower() != state.lower():
            continue
        if search:
            q = search.replace(" in:title", "").strip('"')
            if q and q not in iss["title"]:
                continue
        rows.append({
            "number": iss["number"],
            "title": iss["title"],
            "labels": [{"name": l} for l in iss["labels"]],
            "closedAt": iss.get("closedAt"),
        })
    print(json.dumps(rows))
elif args[:2] == ["issue", "view"]:
    num = int(args[2])
    data = load_store()
    for iss in data["issues"]:
        if iss["number"] == num:
            print(json.dumps({
                "number": iss["number"],
                "state": iss["state"],
                "closedAt": iss.get("closedAt"),
            }))
            sys.exit(0)
    sys.exit(1)
elif args[:2] == ["issue", "create"]:
    title = ""
    labels = []
    body = ""
    i = 2
    while i < len(args):
        if args[i] == "--title":
            title = args[i + 1]; i += 2
        elif args[i] == "--label":
            labels.append(args[i + 1]); i += 2
        elif args[i] == "--body":
            body = args[i + 1]; i += 2
        elif args[i] == "--body-file":
            body = open(args[i + 1], encoding="utf-8").read(); i += 2
        elif args[i] == "--repo":
            i += 2
        else:
            i += 1
    data = load_store()
    num = data["next"]
    data["next"] = num + 1
    rec = {"number": num, "title": title, "labels": labels, "state": "OPEN", "closedAt": None, "body": body}
    data["issues"].append(rec)
    save_store(data)
    with open(created_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec) + "\n")
    print(f"https://github.com/mingster/dotfiles/issues/{num}")
else:
    sys.exit(1)
EOS
chmod +x "$tmp/afbin/gh"

export FAKE_GH_STORE="$tmp/gh-store.json"
export FAKE_GH_CREATED="$tmp/gh-created.jsonl"
reset_af() {
  rm -f "$FAKE_GH_STORE" "$FAKE_GH_CREATED" "$tmp/af-state.json" "$tmp/af-obs.tsv" "$tmp/af-tier0.tsv"
  : > "$FAKE_GH_CREATED"
}
