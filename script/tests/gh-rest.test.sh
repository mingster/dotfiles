#!/usr/bin/env bash
# End-to-end CLI tests for script/lib/gh-rest.sh against a local http.server stub (zero network calls).
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
CLI="$ROOT/script/lib/gh-rest.sh"
TMP=$(mktemp -d)
STUB_PID=""
cleanup() {
  if [ -n "$STUB_PID" ]; then
    kill "$STUB_PID" 2>/dev/null || true
    wait "$STUB_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

PORT_FILE="$TMP/port"
STATE_FILE="$TMP/state.json"
LOG_FILE="$TMP/requests.jsonl"
CACHE_DIR="$TMP/cache"
SECRET_TOKEN="ghp_shell_test_secret_token_9876543210"

cat >"$TMP/stub.py" <<'PY'
import http.server
import json
import os
import sys
from pathlib import Path

port_file = Path(sys.argv[1])
state_file = Path(sys.argv[2])
log_file = Path(sys.argv[3])


def load_routes():
    if not state_file.exists():
        return {}
    return json.loads(state_file.read_text(encoding="utf-8"))


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def do_GET(self):
        rec = {
            "path": self.path,
            "accept": self.headers.get("Accept"),
            "api_version": self.headers.get("X-GitHub-Api-Version"),
            "authorization": self.headers.get("Authorization"),
            "if_none_match": self.headers.get("If-None-Match"),
        }
        routes = load_routes()
        route = routes.get(self.path)
        if route is None:
            rec["response_status"] = 404
            with log_file.open("a", encoding="utf-8") as f:
                f.write(json.dumps(rec) + "\n")
            payload = json.dumps({"message": "Not Found"}).encode("utf-8")
            self.send_response(404)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        status = route.get("status", 200)
        etag = route.get("etag")
        link = route.get("link")
        if status == 200 and etag and self.headers.get("If-None-Match") == etag:
            rec["response_status"] = 304
            with log_file.open("a", encoding="utf-8") as f:
                f.write(json.dumps(rec) + "\n")
            self.send_response(304)
            self.send_header("ETag", etag)
            self.end_headers()
            return

        rec["response_status"] = status
        with log_file.open("a", encoding="utf-8") as f:
            f.write(json.dumps(rec) + "\n")
        payload = json.dumps(route.get("body")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        if etag:
            self.send_header("ETag", etag)
        if link:
            self.send_header("Link", link)
        self.end_headers()
        self.wfile.write(payload)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_address[1]), encoding="utf-8")
server.serve_forever()
PY

python3 "$TMP/stub.py" "$PORT_FILE" "$STATE_FILE" "$LOG_FILE" &
STUB_PID=$!

for _ in $(seq 1 50); do
  [ -s "$PORT_FILE" ] && break
  sleep 0.05
done
[ -s "$PORT_FILE" ] || { echo "FAIL stub server did not start" >&2; exit 1; }
PORT=$(cat "$PORT_FILE")
export GH_REST_API_BASE="http://127.0.0.1:$PORT"
export GH_REST_CACHE_DIR="$CACHE_DIR"
export GH_TOKEN="$SECRET_TOKEN"

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok: $1"; }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

write_routes() {
  python3 - "$STATE_FILE" "$GH_REST_API_BASE" "$1" <<'PY'
import json, sys
state_file, base, mode = sys.argv[1], sys.argv[2], sys.argv[3]
if mode == "v1":
    routes = {
        "/repos/acme/demo/issues?state=open&per_page=100&labels=P1": {
            "status": 200,
            "etag": '"iss-v1"',
            "link": f'<{base}/repos/acme/demo/issues?state=open&per_page=100&labels=P1&page=2>; rel="next"',
            "body": [
                {"number": 1, "title": "Issue 1"},
                {"number": 2, "title": "PR 2", "pull_request": {"url": "https://api.github.com/pulls/2"}},
            ],
        },
        "/repos/acme/demo/issues?state=open&per_page=100&labels=P1&page=2": {
            "status": 200,
            "etag": '"iss-p2-v1"',
            "body": [
                {"number": 3, "title": "Issue 3"},
                {"number": 4, "title": "Issue 4"},
            ],
        },
        "/repos/acme/demo/issues/1": {
            "status": 200,
            "etag": '"i1-v1"',
            "body": {"number": 1, "title": "Issue 1"},
        },
        "/repos/acme/demo/pulls?state=open&per_page=100&head=acme%3Atopic": {
            "status": 200,
            "etag": '"pr-list-1"',
            "body": [{"number": 20, "head": {"ref": "topic"}}],
        },
        "/repos/acme/demo/pulls/20": {
            "status": 200,
            "etag": '"pr-20"',
            "body": {"number": 20, "state": "open"},
        },
        "/repos/acme/demo/issues/20/comments?per_page=100": {
            "status": 200,
            "etag": '"c-20"',
            "body": [{"id": 7, "body": "LGTM"}],
        },
        "/repos/acme/demo/commits/deadbeef/check-runs?per_page=100": {
            "status": 200,
            "etag": '"cr-1"',
            "body": {"total_count": 1, "check_runs": [{"name": "ci", "conclusion": "success"}]},
        },
        "/search/issues?q=repo%3Aacme%2Fdemo+is%3Aopen&per_page=5": {
            "status": 200,
            "etag": '"search-1"',
            "body": {"total_count": 1, "items": [{"number": 1}]},
        },
    }
elif mode == "v2":
    routes = {
        "/repos/acme/demo/issues/1": {
            "status": 200,
            "etag": '"i1-v2"',
            "body": {"number": 1, "title": "Issue 1 updated"},
        },
    }
elif mode == "err401":
    routes = {
        "/repos/acme/demo/issues/1": {
            "status": 401,
            "body": {"message": "Bad token ghp_shell_test_secret_token_9876543210"},
        },
    }
elif mode == "err403":
    routes = {
        "/repos/acme/demo/issues/1": {
            "status": 403,
            "body": {"message": "Forbidden ghp_shell_test_secret_token_9876543210"},
        },
    }
elif mode == "err500":
    routes = {
        "/repos/acme/demo/issues/1": {
            "status": 500,
            "body": {"message": "Server boom Bearer ghp_shell_test_secret_token_9876543210"},
        },
    }
open(state_file, "w", encoding="utf-8").write(json.dumps(routes))
PY
}

write_routes v1

# 1. list-issues filters PRs and follows Link rel="next" up to --limit.
out=$(bash "$CLI" list-issues --repo acme/demo --state open --label P1 --limit 2)
if [ "$(jq -c '[.[].number]' <<<"$out")" = "[1,3]" ]; then
  ok "list-issues filters PRs and paginates up to --limit"
else
  bad "list-issues output mismatch: $out"
fi

# 2. Second list-issues call hits 304 on both pages and returns same JSON.
out2=$(bash "$CLI" list-issues --repo acme/demo --state open --label P1 --limit 2)
last_two=$(tail -n 2 "$LOG_FILE" | jq -sc '[.[].response_status]')
if [ "$out" = "$out2" ] && [ "$last_two" = "[304,304]" ]; then
  ok "second list-issues receives 304 and returns cached JSON"
else
  bad "304 check failed: statuses=$last_two out2=$out2"
fi

# 3. get-issue 200 -> 304 -> changed ETag 200 updates cache.
g1=$(bash "$CLI" get-issue --repo acme/demo --number 1)
g2=$(bash "$CLI" get-issue --repo acme/demo --number 1)
last_status=$(tail -n 1 "$LOG_FILE" | jq -r '.response_status')
if [ "$(jq -r .title <<<"$g1")" = "Issue 1" ] && [ "$g1" = "$g2" ] && [ "$last_status" = "304" ]; then
  ok "get-issue caches 200 and serves 304"
else
  bad "get-issue 304 failed: $g1 / $g2 / $last_status"
fi

write_routes v2
g3=$(bash "$CLI" get-issue --repo acme/demo --number 1)
if [ "$(jq -r .title <<<"$g3")" = "Issue 1 updated" ]; then
  ok "changed ETag 200 updates cached body"
else
  bad "changed ETag failed: $g3"
fi

# 4. Corrupt cache file recovers safely on next GET.
for f in "$CACHE_DIR"/*.json; do printf '{corrupt' >"$f"; done
g4=$(bash "$CLI" get-issue --repo acme/demo --number 1)
if [ "$(jq -r .title <<<"$g4")" = "Issue 1 updated" ]; then
  ok "corrupt cache JSON recovers safely"
else
  bad "corrupt cache recovery failed: $g4"
fi

# 5. Remaining subcommands: list-pulls, get-pull, list-comments, list-check-runs, search-issues.
write_routes v1
p_list=$(bash "$CLI" list-pulls --repo acme/demo --head topic)
p_one=$(bash "$CLI" get-pull --repo acme/demo --number 20)
c_list=$(bash "$CLI" list-comments --repo acme/demo --number 20)
cr_list=$(bash "$CLI" list-check-runs --repo acme/demo --ref deadbeef)
s_list=$(bash "$CLI" search-issues --query "repo:acme/demo is:open" --limit 5)
if [ "$(jq -r '.[0].number' <<<"$p_list")" = "20" ] \
  && [ "$(jq -r '.number' <<<"$p_one")" = "20" ] \
  && [ "$(jq -r '.[0].body' <<<"$c_list")" = "LGTM" ] \
  && [ "$(jq -r '.[0].name' <<<"$cr_list")" = "ci" ] \
  && [ "$(jq -r '.[0].number' <<<"$s_list")" = "1" ]; then
  ok "list-pulls, get-pull, list-comments, list-check-runs, search-issues succeed"
else
  bad "subcommand check failed"
fi

# 6. Negative paths (401, 404, 500) fail closed with primed cache and never leak token.
write_routes err401
err_out=""
if err_out=$(bash "$CLI" get-issue --repo acme/demo --number 1 2>&1); then
  bad "HTTP 401 unexpectedly succeeded: $err_out"
elif grep -qF "$SECRET_TOKEN" <<<"$err_out"; then
  bad "HTTP 401 leaked token: $err_out"
else
  ok "HTTP 401 fails closed without leaking token"
fi

write_routes err403
if err_out=$(bash "$CLI" get-issue --repo acme/demo --number 1 2>&1); then
  bad "HTTP 403 unexpectedly succeeded: $err_out"
elif grep -qF "$SECRET_TOKEN" <<<"$err_out"; then
  bad "HTTP 403 leaked token: $err_out"
else
  ok "HTTP 403 fails closed without leaking token"
fi

write_routes err500
if err_out=$(bash "$CLI" get-issue --repo acme/demo --number 1 2>&1); then
  bad "HTTP 500 unexpectedly succeeded: $err_out"
elif grep -qF "$SECRET_TOKEN" <<<"$err_out"; then
  bad "HTTP 500 leaked token: $err_out"
else
  ok "HTTP 500 fails closed without leaking token"
fi

if err_out=$(bash "$CLI" get-issue --repo acme/demo --number 99999 2>&1); then
  bad "HTTP 404 unexpectedly succeeded: $err_out"
elif grep -qF "$SECRET_TOKEN" <<<"$err_out"; then
  bad "HTTP 404 leaked token: $err_out"
else
  ok "HTTP 404 fails closed without leaking token"
fi

# 7. Fallback to `gh auth token` when GH_TOKEN and GITHUB_TOKEN are unset.
FAKE_BIN="$TMP/fakebin"
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/gh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = auth ] && [ "${2:-}" = token ]; then
  printf 'gho_fallback_token_abc\n'
  exit 0
fi
exit 1
SH
chmod +x "$FAKE_BIN/gh"
write_routes v1
fb_out=$(env -u GH_TOKEN -u GITHUB_TOKEN PATH="$FAKE_BIN:$PATH" bash "$CLI" get-issue --repo acme/demo --number 1)
last_auth=$(tail -n 1 "$LOG_FILE" | jq -r '.authorization')
if [ "$(jq -r .number <<<"$fb_out")" = "1" ] && [ "$last_auth" = "Bearer gho_fallback_token_abc" ]; then
  ok "gh auth token fallback works when env tokens are unset"
else
  bad "gh auth token fallback failed: out=$fb_out auth=$last_auth"
fi

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
