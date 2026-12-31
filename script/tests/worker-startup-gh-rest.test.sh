#!/usr/bin/env bash
# End-to-end REST + ETag conditional-GET tests for script/worker-startup.sh against a local http.server stub (#3296).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/worker-startup-stubs.sh
. "$here/lib/worker-startup-stubs.sh"
setup_shard_fixtures
set -e

# Always exercise the real script/lib/gh-rest.sh -> script/lib/gh_rest.py (never a stub GH_REST_CLI).
unset GH_REST_CLI

# 0. Static check: worker-startup.sh contains zero GraphQL gh pr/issue view/list reads.
if grep -nE '(^|[^a-zA-Z0-9_])gh (pr|issue) (view|list)\b' "$script" >/dev/null; then
  bad "worker-startup.sh still contains a GraphQL gh pr/issue view/list read"
else
  ok
fi

# Start local GitHub REST + ETag HTTP server (zero network calls).
PORT_FILE="$tmp/rest-port"
ROUTES_FILE="$tmp/rest-routes.json"
REQ_LOG="$tmp/rest-requests.jsonl"
CACHE_DIR="$tmp/rest-cache"
SECRET_TOKEN="ghp_worker_startup_rest_secret_9876543210"
: >"$REQ_LOG"

cat >"$tmp/rest-server.py" <<'PY'
import http.server
import json
import socketserver
import sys
from pathlib import Path

port_file = Path(sys.argv[1])
routes_file = Path(sys.argv[2])
log_file = Path(sys.argv[3])


def load_routes():
    if not routes_file.exists():
        return {}
    return json.loads(routes_file.read_text(encoding="utf-8"))


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def do_GET(self):
        rec = {
            "path": self.path,
            "if_none_match": self.headers.get("If-None-Match"),
            "authorization": self.headers.get("Authorization"),
        }
        routes = load_routes()
        route = routes.get(self.path)
        if route is None:
            rec["status"] = 404
            with log_file.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(rec) + "\n")
            payload = json.dumps({"message": f"Not Found: {self.path}"}).encode("utf-8")
            self.send_response(404)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        status = int(route.get("status", 200))
        etag = route.get("etag")
        if status == 200 and etag and self.headers.get("If-None-Match") == etag:
            rec["status"] = 304
            with log_file.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(rec) + "\n")
            self.send_response(304)
            self.send_header("ETag", etag)
            self.end_headers()
            return

        rec["status"] = status
        with log_file.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(rec) + "\n")
        payload = json.dumps(route.get("body")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        if etag:
            self.send_header("ETag", etag)
        self.end_headers()
        self.wfile.write(payload)


class LocalServer(http.server.ThreadingHTTPServer):
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = "127.0.0.1", self.server_address[1]


server = LocalServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_address[1]), encoding="utf-8")
server.serve_forever()
PY

"$python3_real" "$tmp/rest-server.py" "$PORT_FILE" "$ROUTES_FILE" "$REQ_LOG" &
REST_PID=$!
trap 'kill "$REST_PID" 2>/dev/null || true; wait "$REST_PID" 2>/dev/null || true; chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

for _ in $(seq 1 50); do
  [ -s "$PORT_FILE" ] && break
  sleep 0.05
done
[ -s "$PORT_FILE" ] || { echo "FAIL: local REST stub server failed to start" >&2; exit 1; }
REST_PORT=$(cat "$PORT_FILE")
export GH_REST_API_BASE="http://127.0.0.1:$REST_PORT"
export GH_REST_CACHE_DIR="$CACHE_DIR"
export GH_TOKEN="$SECRET_TOKEN"

# Guarded gh stub: allows writes (pr close, issue edit) and REST events (gh api),
# but FAILS HARD (exit 99) if worker-startup.sh ever attempts a GraphQL pr/issue view/list call.
gh_guard="$tmp/gh-guard"
mkdir -p "$gh_guard"
GH_LOG="$tmp/gh-guard.log"
FORBIDDEN_LOG="$tmp/gh-forbidden.log"
: >"$GH_LOG"
: >"$FORBIDDEN_LOG"
cat >"$gh_guard/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "${1:-} ${2:-}" in
  "pr view"|"pr list"|"issue view"|"issue list")
    printf 'FORBIDDEN_GRAPHQL: %s\n' "$*" >>"$FORBIDDEN_LOG"
    exit 99 ;;
  "api repos/"*)
    printf '%s\n' "${REST_TEST_EVENTS:-[]}" | jq -r "${@: -1}"
    exit 0 ;;
  "pr close"|"issue edit")
    exit 0 ;;
esac
exit 0
EOS
chmod +x "$gh_guard/gh"
export GH_LOG FORBIDDEN_LOG

# Seed a PR checkout with a real origin branch so --pr tests run end-to-end.
pr_bare="$tmp/pr-app.git"
pr_co="$tmp/pr-app"
make_repo "$pr_co" "$pr_bare"
git -C "$pr_co" checkout -q -b feat/pr-501
echo hi >"$pr_co/pr.txt"
git -C "$pr_co" add pr.txt
git -C "$pr_co" commit -qm pr-501
pr_head_sha=$(git -C "$pr_co" rev-parse HEAD)
git -C "$pr_co" push -q origin feat/pr-501
git -C "$pr_co" checkout -q main
git -C "$pr_co" remote set-url origin git@github.com:acme/app.git
git -C "$pr_co" config url."$pr_bare".insteadOf git@github.com:acme/app.git
ln -sfn "$(command -v git)" "$bin/git"

cat >"$tmp/orca-rest" <<EOS
#!/usr/bin/env bash
log="\${ORCA_STUB_LOG:-/dev/null}"
case " \$* " in
  *" worktree list "*)
    printf '%s\n' "\$0 \$*" >>"\$log"
    printf '%s\n' '{"ok":true,"result":{"worktrees":[]}}'
    exit 0 ;;
esac
exec "$orca_stub" "\$@"
EOS
chmod +x "$tmp/orca-rest"

rest_path="$gh_guard:$run_path"
spec_base=$(cat "$spec_file")
# Stub out check-issue-overlap.sh so overlap checks do not invoke gh pr/issue list on their own.
cat >"$tmp/no-overlap.sh" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$tmp/no-overlap.sh"

run_ws() { # <title> <spec> [extra args...]
  local title=$1 sp=$2
  shift 2
  : >"$tmp/orca-rest.log"
  set +e
  env -u BASH_ENV -u GH_REST_CLI \
    PATH="$rest_path" ORCA_CLI_COMMAND="$tmp/orca-rest" ORCA_STUB_LOG="$tmp/orca-rest.log" \
    FLEET_PULL_CONFIG="$tmp/fleet.json" PYTHON="$PYTHON" USAGE_GATE_CLI="$USAGE_GATE_CLI" \
    USAGE_GATE_PICK="$tmp/pick-stub.py" USAGE_GATE_PRESETS="$root/.orca/presets.json" \
    PICK_STUB_MODE=sonnet PICK_STUB_LOG="$tmp/pick-stub.log" \
    ISSUE_OVERLAP_CLI="$tmp/no-overlap.sh" WORKER_STARTUP_NO_LABEL_GATE=1 \
    WORKER_STARTUP_STATE="$route_state" WORKER_STARTUP_AGY_WAIT=0 \
    GH_REST_API_BASE="$GH_REST_API_BASE" GH_REST_CACHE_DIR="$GH_REST_CACHE_DIR" GH_TOKEN="$GH_TOKEN" \
    GH_LOG="$GH_LOG" FORBIDDEN_LOG="$FORBIDDEN_LOG" \
    bash --noprofile --norc "$script" --run run_rest --spec "$sp" --title "$title" \
    --agent claude --model claude-sonnet-5-5-medium \
    --from term_coord --name nrest --repo "path:$pr_co" "$@" \
    >"$tmp/ws.out" 2>"$tmp/ws.err"
  ws_ec=$?
  set -e
}

set_routes() { # <python expression building routes dict>
  "$python3_real" - "$ROUTES_FILE" "$pr_head_sha" "$SECRET_TOKEN" "$1" <<'PY'
import json, sys, urllib.parse
routes_file, head_sha, secret, mode = sys.argv[1:]

def q(s):
    return "/search/issues?" + urllib.parse.urlencode([("q", s), ("per_page", "30")])

routes = {
    "/repos/acme/app/issues/101": {
        "status": 200,
        "etag": '"iss-101-v1"',
        "body": {"number": 101, "title": "feat: small task", "labels": [{"name": "P2"}, {"name": "size:S"}]},
    },
    "/repos/acme/app/issues/102": {
        "status": 200,
        "etag": '"iss-102-v1"',
        "body": {"number": 102, "title": "feat: large task", "labels": [{"name": "P2"}, {"name": "size:L"}]},
    },
    "/repos/acme/app/issues/103": {
        "status": 200,
        "etag": '"iss-103-v1"',
        "body": {"number": 103, "title": "feat: delivered", "labels": [{"name": "P2"}]},
    },
    "/repos/acme/app/issues/104": {
        "status": 200,
        "etag": '"iss-104-v1"',
        "body": {"number": 104, "title": "feat: backlog", "labels": [{"name": "P2"}]},
    },
    "/repos/acme/app/issues/105": {
        "status": 200,
        "etag": '"iss-105-v1"',
        "body": {"number": 105, "title": "feat: two fails", "labels": [{"name": "P2"}]},
    },
    "/repos/acme/app/issues/106": {
        "status": 200,
        "etag": '"iss-106-v1"',
        "body": {"number": 106, "title": "fix: urgent", "labels": [{"name": "P0"}]},
    },
    q("is:pr is:merged repo:acme/app 101 in:body"): {"status": 200, "etag": '"s-m-101"', "body": {"items": []}},
    q("is:pr is:closed is:unmerged repo:acme/app 101 in:body"): {"status": 200, "etag": '"s-c-101"', "body": {"items": []}},
    q("is:pr is:merged repo:acme/app 102 in:body"): {"status": 200, "etag": '"s-m-102"', "body": {"items": []}},
    q("is:pr is:closed is:unmerged repo:acme/app 102 in:body"): {"status": 200, "etag": '"s-c-102"', "body": {"items": []}},
    q("is:pr is:merged repo:acme/app 103 in:body"): {
        "status": 200,
        "etag": '"s-m-103"',
        "body": {"items": [{"number": 880, "body": "Done.\nCloses #103"}]},
    },
    q("is:pr is:merged repo:acme/app 104 L12 in:title"): {
        "status": 200,
        "etag": '"s-b-104"',
        "body": {"items": [{"number": 881, "title": "feat: line (#104 L12)"}]},
    },
    q("is:pr is:merged repo:acme/app 105 in:body"): {"status": 200, "etag": '"s-m-105"', "body": {"items": []}},
    q("is:pr is:closed is:unmerged repo:acme/app 105 in:body"): {
        "status": 200,
        "etag": '"s-c-105"',
        "body": {"items": [
            {"number": 882, "closed_at": "2026-12-20T03:00:00Z", "pull_request": {"merged_at": None}, "body": "Closes acme/app#105"},
        ]},
    },
    "/repos/acme/app/issues/882/comments?per_page=100": {
        "status": 200,
        "etag": '"c-882"',
        "body": [
            {"id": 1, "body": "Review: FAIL head=aaa model=opus\nissue 1"},
            {"id": 2, "body": "Verdict: FAIL head=bbb\nissue 2"},
        ],
    },
    q("is:pr is:merged repo:acme/app 106 in:body"): {"status": 200, "etag": '"s-m-106"', "body": {"items": []}},
    q("is:pr is:closed is:unmerged repo:acme/app 106 in:body"): {"status": 200, "etag": '"s-c-106"', "body": {"items": []}},
    "/repos/acme/app/pulls/501": {
        "status": 200,
        "etag": '"pr-501-v1"',
        "body": {
            "number": 501,
            "state": "open",
            "merged": False,
            "merged_at": None,
            "head": {"ref": "feat/pr-501", "sha": head_sha, "repo": {"full_name": "acme/app"}},
            "base": {"ref": "main", "repo": {"full_name": "acme/app"}},
        },
    },
    "/repos/acme/app/issues/501": {
        "status": 200,
        "etag": '"iss-501"',
        "body": {"number": 501, "title": "pr 501", "labels": []},
    },
    q("is:pr is:merged repo:acme/app 501 in:body"): {"status": 200, "etag": '"s-m-501"', "body": {"items": []}},
    q("is:pr is:closed is:unmerged repo:acme/app 501 in:body"): {"status": 200, "etag": '"s-c-501"', "body": {"items": []}},
    "/repos/acme/app/pulls/502": {
        "status": 200,
        "etag": '"pr-502"',
        "body": {
            "number": 502,
            "state": "closed",
            "merged": False,
            "merged_at": None,
            "head": {"ref": "feat/pr-502", "sha": head_sha, "repo": {"full_name": "acme/app"}},
            "base": {"ref": "main", "repo": {"full_name": "acme/app"}},
        },
    },
    "/repos/acme/app/pulls/503": {
        "status": 200,
        "etag": '"pr-503"',
        "body": {
            "number": 503,
            "state": "closed",
            "merged": True,
            "merged_at": "2026-12-20T00:00:00Z",
            "head": {"ref": "feat/pr-503", "sha": head_sha, "repo": {"full_name": "acme/app"}},
            "base": {"ref": "main", "repo": {"full_name": "acme/app"}},
        },
    },
    "/repos/acme/app/pulls/504": {
        "status": 200,
        "etag": '"pr-504"',
        "body": {
            "number": 504,
            "state": "open",
            "merged": False,
            "merged_at": None,
            "head": {"ref": "fork-branch", "sha": head_sha, "repo": {"full_name": "outsider/app"}},
            "base": {"ref": "main", "repo": {"full_name": "acme/app"}},
        },
    },
    "/repos/acme/app/pulls/505": {
        "status": 200,
        "etag": '"pr-505"',
        "body": {
            "number": 505,
            "state": "open",
            "merged": False,
            "merged_at": None,
            "head": {"ref": "deleted-fork-branch", "sha": head_sha, "repo": None},
            "base": {"ref": "main", "repo": {"full_name": "acme/app"}},
        },
    },
    "/repos/acme/app/pulls/506": {
        "status": 403,
        "body": {"message": f"Forbidden token {secret}"},
    },
    "/repos/acme/app/pulls/883": {
        "status": 200,
        "etag": '"pr-883"',
        "body": {"number": 883, "body": "Closes #107\nRefs #108\n"},
    },
    "/repos/acme/app/issues/107": {
        "status": 200,
        "etag": '"iss-107"',
        "body": {"number": 107, "state": "open", "title": "feat: fail close target", "labels": [{"name": "status:進行中"}, {"name": "P2"}]},
    },
    "/repos/acme/app/issues/501/comments?per_page=100": {
        "status": 200,
        "etag": '"c-501-none"',
        "body": [],
    },
}

if mode == "issue101_403":
    routes["/repos/acme/app/issues/101"] = {"status": 403, "body": {"message": f"Rate limit {secret}"}}
elif mode == "issue101_404":
    routes["/repos/acme/app/issues/101"] = {"status": 404, "body": {"message": "Not Found"}}
elif mode == "pr501_pass":
    routes["/repos/acme/app/issues/501/comments?per_page=100"] = {
        "status": 200,
        "etag": '"c-501-pass"',
        "body": [{"id": 10, "body": f"Review: PASS head={head_sha} model=opus"}],
    }
elif mode == "pr501_comments_500":
    routes["/repos/acme/app/issues/501/comments?per_page=100"] = {
        "status": 500,
        "body": {"message": "Internal Error"},
    }
elif mode == "dotfiles_ready":
    routes["/repos/acme/dots/issues?state=open&per_page=100&labels=ready-for-agent"] = {
        "status": 200,
        "etag": '"dots-ready-1"',
        "body": [
            {"number": 50, "title": "chore: dot task", "body": "## Acceptance\n- [ ] done", "comments": 0, "labels": [{"name": "ready-for-agent"}, {"name": "P2"}]},
            {"number": 51, "title": "PR disguised as issue", "body": "## Acceptance\n- [ ] pr", "pull_request": {"url": "x"}, "labels": [{"name": "ready-for-agent"}, {"name": "P2"}]},
        ],
    }
    routes["/repos/acme/dots/pulls?state=open&per_page=100"] = {"status": 200, "etag": '"dots-prs-empty"', "body": []}
elif mode == "dotfiles_comment_acceptance":
    routes["/repos/acme/dots/issues?state=open&per_page=100&labels=ready-for-agent"] = {
        "status": 200,
        "etag": '"dots-ready-c1"',
        "body": [
            {"number": 52, "title": "chore: comment criteria", "body": "no criteria here", "comments": 1, "labels": [{"name": "ready-for-agent"}, {"name": "P2"}]},
        ],
    }
    routes["/repos/acme/dots/issues/52/comments?per_page=100"] = {
        "status": 200,
        "etag": '"dots-c-52"',
        "body": [{"id": 99, "body": "## Acceptance criteria\n- [ ] verified"}],
    }
    routes["/repos/acme/dots/pulls?state=open&per_page=100"] = {"status": 200, "etag": '"dots-prs-empty"', "body": []}
elif mode == "dotfiles_open_pr":
    routes["/repos/acme/dots/issues?state=open&per_page=100&labels=ready-for-agent"] = {
        "status": 200,
        "etag": '"dots-ready-1"',
        "body": [
            {"number": 50, "title": "chore: dot task", "body": "## Acceptance\n- [ ] done", "comments": 0, "labels": [{"name": "ready-for-agent"}, {"name": "P2"}]},
        ],
    }
    routes["/repos/acme/dots/pulls?state=open&per_page=100"] = {
        "status": 200,
        "etag": '"dots-prs-50"',
        "body": [
            {"number": 900, "state": "open", "draft": False, "merged_at": None, "closed_at": None, "body": "Closes #50", "labels": [], "head": {"ref": "mingster/issue-50", "sha": head_sha}},
        ],
    }

open(routes_file, "w", encoding="utf-8").write(json.dumps(routes))
PY
}

# 1. Happy path + ETag 304 cache hit on get-issue (read_issue_labels) and search-issues.
set_routes default
spec_101="$tmp/spec-101.txt"
printf 'Refs acme/app#101\n\n# fullstack-dev - issue 101\n\n%s\n' "$spec_base" >"$spec_101"
: >"$REQ_LOG"
run_ws "#101|fullstack-dev" "$spec_101"
[ "$ws_ec" = 0 ] && ok || bad "1a: happy-path REST builder start exits 0 (ec=$ws_ec) $(cat "$tmp/ws.err")"
grep -q '"/repos/acme/app/issues/101".*"status": 200' "$REQ_LOG" && ok || bad "1b: first start fetches issue #101 with 200 ($(cat "$REQ_LOG"))"
: >"$REQ_LOG"
run_ws "#101|fullstack-dev" "$spec_101"
[ "$ws_ec" = 0 ] && ok || bad "1c: second REST builder start exits 0 (ec=$ws_ec) $(cat "$tmp/ws.err")"
grep -q '"/repos/acme/app/issues/101".*"if_none_match": "\\"iss-101-v1\\"".*"status": 304' "$REQ_LOG" \
  && ok || bad "1d: second start reuses ETag 304 cache on issue #101 ($(cat "$REQ_LOG"))"

# 2. Negative path: size:L refused via REST get-issue.
spec_102="$tmp/spec-102.txt"
printf 'Refs acme/app#102\n\n# fullstack-dev - issue 102\n\n%s\n' "$spec_base" >"$spec_102"
run_ws "#102|fullstack-dev" "$spec_102"
[ "$ws_ec" -ne 0 ] && grep -Fq 'refused: acme/app#102 is size:L' "$tmp/ws.err" \
  && ok || bad "2: size:L issue refused via REST (ec=$ws_ec) $(cat "$tmp/ws.err")"

# 3. Negative path: REST 403 and 404 on get-issue fail closed even after cache was primed, never leaking token.
set_routes issue101_403
run_ws "#101|fullstack-dev" "$spec_101"
[ "$ws_ec" -ne 0 ] && grep -Fq 'refused: could not read the labels of acme/app#101' "$tmp/ws.err" \
  && ! grep -Fq "$SECRET_TOKEN" "$tmp/ws.err" \
  && ok || bad "3a: REST 403 fails closed without serving stale cache or leaking token (ec=$ws_ec) $(cat "$tmp/ws.err")"
set_routes issue101_404
run_ws "#101|fullstack-dev" "$spec_101"
[ "$ws_ec" -ne 0 ] && grep -Fq 'refused: could not read the labels of acme/app#101' "$tmp/ws.err" \
  && ok || bad "3b: REST 404 fails closed on labels read (ec=$ws_ec) $(cat "$tmp/ws.err")"

# 4. --pr N: open PR 200 + 304 cache reuse; closed, merged, fork, deleted-fork, and 403/404 refusals.
set_routes default
spec_501="$tmp/spec-501.txt"
printf 'Refs acme/app#501\n\n# fullstack-dev - pr 501\n\n%s\n' "$spec_base" >"$spec_501"
: >"$REQ_LOG"
run_ws "#501|fullstack-dev" "$spec_501" --pr 501
[ "$ws_ec" = 0 ] && grep -q -- '--branch feat/pr-501' "$tmp/orca-rest.log" \
  && ok || bad "4a: --pr 501 open PR succeeds via REST (ec=$ws_ec) $(cat "$tmp/ws.err")"
: >"$REQ_LOG"
run_ws "#501|fullstack-dev" "$spec_501" --pr 501
[ "$ws_ec" = 0 ] && grep -q '"/repos/acme/app/pulls/501".*"status": 304' "$REQ_LOG" \
  && ok || bad "4b: second --pr 501 hits HTTP 304 cache ($(cat "$REQ_LOG"))"

run_ws "#502|fullstack-dev" "$spec_501" --pr 502
[ "$ws_ec" = 2 ] && grep -Fq 'refused: PR #502 is closed' "$tmp/ws.err" \
  && ok || bad "4c: closed PR refused with exit 2 (ec=$ws_ec) $(cat "$tmp/ws.err")"

run_ws "#503|fullstack-dev" "$spec_501" --pr 503
[ "$ws_ec" = 2 ] && grep -Fq 'refused: PR #503 is merged' "$tmp/ws.err" \
  && ok || bad "4d: merged PR refused with exit 2 (ec=$ws_ec) $(cat "$tmp/ws.err")"

run_ws "#504|fullstack-dev" "$spec_501" --pr 504
[ "$ws_ec" = 2 ] && grep -Fq 'refused: PR #504 is from a fork' "$tmp/ws.err" \
  && ok || bad "4e: fork PR refused with exit 2 (ec=$ws_ec) $(cat "$tmp/ws.err")"

run_ws "#505|fullstack-dev" "$spec_501" --pr 505
[ "$ws_ec" = 2 ] && grep -Fq 'refused: PR #505 is from a fork' "$tmp/ws.err" \
  && ok || bad "4f: deleted-fork PR (head.repo=null) refused with exit 2 (ec=$ws_ec) $(cat "$tmp/ws.err")"

run_ws "#506|fullstack-dev" "$spec_501" --pr 506
[ "$ws_ec" -ne 0 ] && grep -Fq 'cannot read PR #506 in acme/app' "$tmp/ws.err" \
  && ! grep -Fq "$SECRET_TOKEN" "$tmp/ws.err" \
  && ok || bad "4g: REST 403 on --pr fails closed without leaking token (ec=$ws_ec) $(cat "$tmp/ws.err")"

run_ws "#599|fullstack-dev" "$spec_501" --pr 599
[ "$ws_ec" -ne 0 ] && grep -Fq 'cannot read PR #599 in acme/app' "$tmp/ws.err" \
  && ok || bad "4h: REST 404 on --pr fails closed (ec=$ws_ec) $(cat "$tmp/ws.err")"

# 5. Verifier --pr Review: PASS gate via REST get-pull + list-comments.
run_ws "#501|qa-sdet" "$spec_501" --role qa-sdet --pr 501
[ "$ws_ec" = 2 ] && grep -Fq 'Review: PASS' "$tmp/ws.err" \
  && ok || bad "5a: verifier --pr without Review: PASS refused with exit 2 (ec=$ws_ec) $(cat "$tmp/ws.err")"

set_routes pr501_pass
: >"$REQ_LOG"
run_ws "#501|qa-sdet" "$spec_501" --role qa-sdet --pr 501
[ "$ws_ec" = 0 ] && ok || bad "5b: verifier --pr with Review: PASS succeeds via REST (ec=$ws_ec) $(cat "$tmp/ws.err")"
: >"$REQ_LOG"
run_ws "#501|qa-sdet" "$spec_501" --role qa-sdet --pr 501
[ "$ws_ec" = 0 ] && grep -q '"/repos/acme/app/issues/501/comments?per_page=100".*"status": 304' "$REQ_LOG" \
  && ok || bad "5c: second verifier --pr hits HTTP 304 on comments ($(cat "$REQ_LOG"))"

set_routes pr501_comments_500
run_ws "#501|qa-sdet" "$spec_501" --role qa-sdet --pr 501
[ "$ws_ec" = 2 ] && grep -Fq 'cannot read PR #501 comments in acme/app' "$tmp/ws.err" \
  && ok || bad "5d: REST 500 on verifier comments fails closed with exit 2 (ec=$ws_ec) $(cat "$tmp/ws.err")"

# 6. Delivered-issue gate via REST search-issues.
set_routes default
spec_103="$tmp/spec-103.txt"
printf 'Refs acme/app#103\n\n# fullstack-dev - issue 103\n\n%s\n' "$spec_base" >"$spec_103"
run_ws "#103|fullstack-dev" "$spec_103"
[ "$ws_ec" -ne 0 ] && grep -Fq 'already delivered by merged PR #880' "$tmp/ws.err" \
  && ok || bad "6: delivered issue refused via REST search-issues (ec=$ws_ec) $(cat "$tmp/ws.err")"

# 7. Merged backlog line gate via REST search-issues.
spec_104="$tmp/spec-104.txt"
printf 'Refs acme/app#104\n\n# fullstack-dev - #104 L12: item\n\n%s\n' "$spec_base" >"$spec_104"
run_ws "#104|fullstack-dev" "$spec_104"
[ "$ws_ec" -ne 0 ] && grep -Fq '#104 L12 already merged in PR #881' "$tmp/ws.err" \
  && ok || bad "7: merged backlog line refused via REST search-issues (ec=$ws_ec) $(cat "$tmp/ws.err")"

# 8. Two-FAIL closed-PR gate via REST search-issues + list-comments.
spec_105="$tmp/spec-105.txt"
printf 'Refs acme/app#105\n\n# fullstack-dev - issue 105\n\n%s\n' "$spec_base" >"$spec_105"
REST_TEST_EVENTS='[]' run_ws "#105|fullstack-dev" "$spec_105"
[ "$ws_ec" = 2 ] && grep -Fq 'refused: last PR #882 closed after two FAILs; relabel needs-triage' "$tmp/ws.err" \
  && ok || bad "8: two-FAIL closed PR refused with exit 2 via REST (ec=$ws_ec) $(cat "$tmp/ws.err")"

# 9. Dotfiles-first gate via REST list-issues, list-comments, list-pulls, and get-issue tier lookup.
set_routes dotfiles_ready
DOTFILES_REPO=acme/dots run_ws "#101|fullstack-dev" "$spec_101"
[ "$ws_ec" -ne 0 ] && grep -Fq 'dotfiles issue #50 is ready and not started' "$tmp/ws.err" \
  && ! grep -Fq '#51' "$tmp/ws.err" \
  && ok || bad "9a: dotfiles-first refuses with PR #51 filtered out (ec=$ws_ec) $(cat "$tmp/ws.err")"

spec_106="$tmp/spec-106.txt"
printf 'Refs acme/app#106\n\n# fullstack-dev - urgent P0\n\n%s\n' "$spec_base" >"$spec_106"
DOTFILES_REPO=acme/dots run_ws "#106|fullstack-dev" "$spec_106" --route-override "dotfiles-first test"
[ "$ws_ec" = 0 ] && ok || bad "9b: P0 project issue beats waiting dotfiles P2 via REST tier lookup (ec=$ws_ec) $(cat "$tmp/ws.err")"

set_routes dotfiles_comment_acceptance
DOTFILES_REPO=acme/dots run_ws "#101|fullstack-dev" "$spec_101"
[ "$ws_ec" -ne 0 ] && grep -Fq 'dotfiles issue #52 is ready and not started' "$tmp/ws.err" \
  && ok || bad "9c: dotfiles issue with acceptance in REST comment still blocks (ec=$ws_ec) $(cat "$tmp/ws.err")"

set_routes dotfiles_open_pr
DOTFILES_REPO=acme/dots run_ws "#101|fullstack-dev" "$spec_101"
[ "$ws_ec" = 0 ] && ok || bad "9d: dotfiles issue with open non-fix-round PR dropped via REST list-pulls (ec=$ws_ec) $(cat "$tmp/ws.err")"

# 10. --close-after-fails reads PR body over REST and still runs write commands (gh pr close, gh issue edit).
set_routes default
printf 'Two failed Reviews.\n' >"$tmp/close-lesson.md"
: >"$GH_LOG"
set +e
close_out=$(env -u BASH_ENV -u GH_REST_CLI PATH="$rest_path" \
  GH_REST_API_BASE="$GH_REST_API_BASE" GH_REST_CACHE_DIR="$GH_REST_CACHE_DIR" GH_TOKEN="$GH_TOKEN" \
  GH_LOG="$GH_LOG" FORBIDDEN_LOG="$FORBIDDEN_LOG" \
  bash "$script" --close-after-fails --repo acme/app --pr 883 --comment-file "$tmp/close-lesson.md" 2>&1)
close_ec=$?
set -e
[ "$close_ec" = 0 ] \
  && grep -Fxq 'pr close 883 -R acme/app --comment Two failed Reviews.' "$GH_LOG" \
  && grep -Fxq 'issue edit 107 --repo acme/app --add-label needs-triage --remove-label status:進行中' "$GH_LOG" \
  && ! grep -q '^issue edit 108 ' "$GH_LOG" \
  && ok || bad "10a: --close-after-fails reads PR body over REST and runs writes (ec=$close_ec out=$close_out log=$(cat "$GH_LOG"))"

: >"$GH_LOG"
set +e
close404_out=$(env -u BASH_ENV -u GH_REST_CLI PATH="$rest_path" \
  GH_REST_API_BASE="$GH_REST_API_BASE" GH_REST_CACHE_DIR="$GH_REST_CACHE_DIR" GH_TOKEN="$GH_TOKEN" \
  GH_LOG="$GH_LOG" FORBIDDEN_LOG="$FORBIDDEN_LOG" \
  bash "$script" --close-after-fails --repo acme/app --pr 884 --comment-file "$tmp/close-lesson.md" 2>&1)
close404_ec=$?
set -e
[ "$close404_ec" -ne 0 ] && grep -Fq 'cannot read PR #884 in acme/app' <<<"$close404_out" \
  && ! grep -q '^pr close' "$GH_LOG" \
  && ok || bad "10b: --close-after-fails fails closed on REST 404 (ec=$close404_ec out=$close404_out)"

# 11. Runtime invariant: zero GraphQL gh pr/issue view/list calls occurred across the entire suite.
if [ -s "$FORBIDDEN_LOG" ]; then
  bad "11: forbidden GraphQL gh calls detected: $(cat "$FORBIDDEN_LOG")"
else
  ok
fi

echo "worker-startup-gh-rest: $pass passed, $fail failed"
[ "$fail" = 0 ]
