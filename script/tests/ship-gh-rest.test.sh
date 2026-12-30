#!/usr/bin/env bash
# End-to-end REST + ETag tests for script/ship.sh against a local http.server stub (#3297).
# Verifies zero GraphQL gh pr view/list, gh issue view, or gh repo view calls, ETag 304 reuse,
# and fail-closed parity across Checks, Review, Verdict, PASS+NOTES, Countersign, and protected paths.
set -uo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$here/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/git-identity.sh disable=SC1091
. "$here/tests/lib/git-identity.sh"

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

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1: $2"; }

# 1. Static guard: ship.sh must perform zero GraphQL gh pr view/list, gh issue view, or gh repo view reads.
gql_hits=$(grep -nE '^[[:space:]]*[^#]*\bgh[[:space:]]+(pr[[:space:]]+(view|list)|issue[[:space:]]+view|repo[[:space:]]+view)\b' "$here/ship.sh" || true)
if [ -z "$gql_hits" ]; then
  ok "static guard: zero GraphQL gh pr view/list, gh issue view, or gh repo view in ship.sh"
else
  bad "static guard: found GraphQL reads in ship.sh" "$gql_hits"
fi

# Real local git repo + bare origin.
REPO="$TMP/repo"
ORIGIN="$TMP/origin.git"
REAL_GIT=$(command -v git)
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
use_test_git_identity "$TMP"

"$REAL_GIT" init -q --bare -b main "$ORIGIN"
"$REAL_GIT" init -q -b main "$REPO"
"$REAL_GIT" -C "$REPO" remote add origin "$ORIGIN"
echo "base" > "$REPO/base.txt"
"$REAL_GIT" -C "$REPO" add base.txt
"$REAL_GIT" -C "$REPO" commit -q -m init
"$REAL_GIT" -C "$REPO" push -q origin main
"$REAL_GIT" -C "$REPO" fetch -q origin
BASE_SHA=$("$REAL_GIT" -C "$REPO" rev-parse origin/main)

# Pattern file + offline dotfiles dir + fake orca.
printf 'xyzzynomatch\nzzprivproj\n' > "$TMP/names.pattern"
export NO_PROJECT_NAMES_FILE="$TMP/names.pattern"
mkdir -p "$TMP/dotfiles-offline"
"$REAL_GIT" -C "$TMP/dotfiles-offline" init -q -b main
"$REAL_GIT" -C "$TMP/dotfiles-offline" remote add origin "$TMP/no-such.git"
export DOTFILES_DIR="$TMP/dotfiles-offline" DOTFILES_FRESH_DONE=1

cat > "$TMP/fake-orca" <<'EOS'
#!/usr/bin/env bash
case "$*" in "worktree list"*) echo '{"result":{"worktrees":[]}}'; exit 0 ;; esac
exit 0
EOS
chmod +x "$TMP/fake-orca"
export ORCA_CLI_COMMAND="$TMP/fake-orca"

STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"
PORT_FILE="$TMP/port"
REST_LOG="$TMP/rest.jsonl"
GH_LOG="$TMP/gh.log"
CACHE_DIR="$TMP/cache"
: > "$REST_LOG"
: > "$GH_LOG"

# Strict fake gh: FAILS LOUDLY (exit 99) if ship.sh ever invokes GraphQL pr view/list, issue view, or repo view.
FAKE_BIN="$TMP/bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/gh" <<EOS
#!/usr/bin/env bash
echo "gh \$*" >> "$GH_LOG"
case "\${1:-} \${2:-}" in
  "pr view"|"pr list"|"issue view"|"repo view")
    echo "UNEXPECTED GRAPHQL CALL: gh \$*" >&2
    exit 99 ;;
  "run list")
    echo '[{"databaseId":1,"conclusion":"success","url":"https://example.test/runs/1"}]'
    exit 0 ;;
  "pr diff")
    pr=\$3
    cat "$STATE_DIR/diff-\$pr.txt" 2>/dev/null || echo ""
    exit 0 ;;
  "pr merge")
    pr=\$3
    sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    python3 - "$STATE_DIR/pr-\$pr.json" "\$sha" <<'PY'
import json, os, sys
p, sha = sys.argv[1], sys.argv[2]
d = json.loads(open(p, encoding="utf-8").read())
d["state"] = "closed"
d["merged"] = True
d["merged_at"] = "2026-12-30T12:00:00Z"
d["merge_commit_sha"] = sha
tmp = p + ".tmp"
open(tmp, "w", encoding="utf-8").write(json.dumps(d))
os.replace(tmp, p)
PY
    exit 0 ;;
  "issue edit")
    exit 0 ;;
  api*)
    for a in "\$@"; do
      case "\$a" in
        repos/*/commits/*/status)
          sha=\${a#*/commits/}; sha=\${sha%/status}
          if [ -f "$STATE_DIR/status-err-\$sha" ]; then
            echo "gh: HTTP 500" >&2; exit 1
          fi
          cat "$STATE_DIR/status-\$sha.json" 2>/dev/null || echo '{"state":"pending","total_count":0,"statuses":[]}'
          exit 0 ;;
        repos/*/pulls/*/commits)
          echo '[]'; exit 0 ;;
        repos/*/pulls/*/files)
          pr=\${a#*/pulls/}; pr=\${pr%%/*}
          cat "$STATE_DIR/files-\$pr.json" 2>/dev/null || echo '[]'
          exit 0 ;;
        repos/*/contents/.agents/head-checks.conf)
          echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
      esac
    done
    echo '{}'
    exit 0 ;;
esac
echo "unexpected fake gh command: \$*" >&2
exit 98
EOS
chmod +x "$FAKE_BIN/gh"
export PATH="$FAKE_BIN:$PATH"

# Local Python REST + ETag stub server.
cat > "$TMP/stub.py" <<'PY'
import hashlib
import http.server
import json
import re
import sys
import urllib.parse
from pathlib import Path

state_dir = Path(sys.argv[1])
port_file = Path(sys.argv[2])
log_file = Path(sys.argv[3])


def log(rec: dict) -> None:
    with log_file.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec) + "\n")


def load_overrides() -> dict:
    p = state_dir / "overrides.json"
    if not p.exists():
        return {}
    return json.loads(p.read_text(encoding="utf-8"))


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _reply(self, body, status: int = 200) -> None:
        rec = {
            "path": self.path,
            "if_none_match": self.headers.get("If-None-Match"),
        }
        payload = json.dumps(body, separators=(",", ":")).encode("utf-8")
        if status == 200:
            etag = '"' + hashlib.sha256(payload).hexdigest()[:16] + '"'
            if self.headers.get("If-None-Match") == etag:
                rec["status"] = 304
                log(rec)
                self.send_response(304)
                self.send_header("ETag", etag)
                self.end_headers()
                return
            rec["status"] = 200
            log(rec)
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("ETag", etag)
            self.end_headers()
            self.wfile.write(payload)
            return
        rec["status"] = status
        log(rec)
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        overrides = load_overrides()
        if path in overrides:
            ov = overrides[path]
            self._reply(ov.get("body", {"message": "Error"}), int(ov["status"]))
            return

        m = re.fullmatch(r"/repos/[^/]+/[^/]+/pulls/(\d+)", path)
        if m:
            p = state_dir / f"pr-{m.group(1)}.json"
            if not p.exists():
                self._reply({"message": "Not Found"}, 404)
                return
            self._reply(json.loads(p.read_text(encoding="utf-8")))
            return

        m = re.fullmatch(r"/repos/[^/]+/[^/]+/pulls", path)
        if m:
            head = (qs.get("head") or [""])[0]
            p = state_dir / "pulls-list.json"
            rows = json.loads(p.read_text(encoding="utf-8")) if p.exists() else []
            want_ref = head.split(":", 1)[1] if ":" in head else head
            if want_ref:
                rows = [r for r in rows if (r.get("head") or {}).get("ref") == want_ref]
            self._reply(rows)
            return

        m = re.fullmatch(r"/repos/[^/]+/[^/]+/issues/(\d+)/comments", path)
        if m:
            p = state_dir / f"comments-{m.group(1)}.json"
            if not p.exists():
                self._reply([], 200)
                return
            self._reply(json.loads(p.read_text(encoding="utf-8")))
            return

        m = re.fullmatch(r"/repos/[^/]+/[^/]+/commits/([^/]+)/check-runs", path)
        if m:
            ref = urllib.parse.unquote(m.group(1))
            p = state_dir / f"checks-{ref}.json"
            runs = json.loads(p.read_text(encoding="utf-8")) if p.exists() else []
            self._reply({"total_count": len(runs), "check_runs": runs})
            return

        m = re.fullmatch(r"/repos/[^/]+/[^/]+/issues/(\d+)", path)
        if m:
            p = state_dir / f"issue-{m.group(1)}.json"
            if not p.exists():
                self._reply({"message": "Not Found"}, 404)
                return
            self._reply(json.loads(p.read_text(encoding="utf-8")))
            return

        self._reply({"message": "Not Found"}, 404)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_address[1]), encoding="utf-8")
server.serve_forever()
PY

python3 "$TMP/stub.py" "$STATE_DIR" "$PORT_FILE" "$REST_LOG" &
STUB_PID=$!
for _ in $(seq 1 50); do
  [ -s "$PORT_FILE" ] && break
  sleep 0.05
done
[ -s "$PORT_FILE" ] || { echo "FAIL rest stub did not start" >&2; exit 1; }

export GH_REST_API_BASE="http://127.0.0.1:$(cat "$PORT_FILE")"
export GH_REST_CACHE_DIR="$CACHE_DIR"
export GH_TOKEN="ghp_ship_rest_test_token_12345"

make_branch() { # <branch> <file> -> prints head sha
  local br=$1 file=$2
  "$REAL_GIT" -C "$REPO" checkout -q -B "$br" origin/main
  mkdir -p "$REPO/$(dirname "$file")"
  printf '%s\n' "$br" > "$REPO/$file"
  "$REAL_GIT" -C "$REPO" add "$file"
  "$REAL_GIT" -C "$REPO" commit -q -m "$br"
  "$REAL_GIT" -C "$REPO" push -q -f origin "$br"
  "$REAL_GIT" -C "$REPO" checkout -q main
  "$REAL_GIT" -C "$REPO" rev-parse "$br"
}

seed_pr() { # <pr> <branch> <head> <file> <body> [base_ref]
  local n=$1 br=$2 h=$3 file=$4 body=$5 base_ref=${6:-main}
  jq -n --argjson n "$n" --arg br "$br" --arg h "$h" --arg b "$BASE_SHA" --arg body "$body" --arg base_ref "$base_ref" \
    '{number:$n, state:"open", merged:false, merged_at:null, merge_commit_sha:null, title:("PR " + ($n|tostring)),
      draft:false, mergeable:true,
      head:{ref:$br, sha:$h},
      base:{ref:$base_ref, sha:$b, repo:{visibility:"public", default_branch:"main"}},
      body:$body}' > "$STATE_DIR/pr-$n.json"
  jq -n --arg f "$file" '[{filename:$f, path:$f, additions:1, deletions:0}]' > "$STATE_DIR/files-$n.json"
  "$REAL_GIT" -C "$REPO" diff "$BASE_SHA" "$h" > "$STATE_DIR/diff-$n.txt"
}

seed_green_checks() { # <head>
  cat > "$STATE_DIR/checks-$1.json" <<'JSON'
[
  {"name":"script-tests","status":"completed","conclusion":"success","started_at":"2026-12-30T09:00:00Z","completed_at":"2026-12-30T09:01:00Z"},
  {"name":"shellcheck","status":"completed","conclusion":"success","started_at":"2026-12-30T09:00:00Z","completed_at":"2026-12-30T09:00:30Z"}
]
JSON
}

seed_issue() { # <num> <body> [labels_json]
  local n=$1 body=$2 labels=${3:-'[]'}
  jq -n --argjson n "$n" --arg b "$body" --argjson l "$labels" '{number:$n, body:$b, labels:$l}' > "$STATE_DIR/issue-$n.json"
}

set_overrides() { # <json>
  printf '%s\n' "$1" > "$STATE_DIR/overrides.json"
}

clear_overrides() {
  rm -f "$STATE_DIR/overrides.json"
}

run_ship() {
  SHIP_OUT=$(cd "$REPO" && bash "$here/ship.sh" "$@" 2>&1)
  SHIP_RC=$?
}

std_body() { # [extra line]
  printf '## Why\nTest REST ship\n\n%s\n\nBuilder: agent=cursor model=grok-4.7-high\n\n## Self-check\n$ bash script/checks-local.sh\nexit 0\n' "${1:-}"
}

# 2. Happy path --dry-run over REST + ETag 304 reuse on second run.
h101=$(make_branch feat-rest-101 "notes/rest-101.txt")
seed_pr 101 feat-rest-101 "$h101" "notes/rest-101.txt" "$(std_body 'Closes #501')"
seed_green_checks "$h101"
seed_issue 501 "Normal issue body" '[{"name":"size:M"}]'
jq -n --arg h "$h101" '[{id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"}]' \
  > "$STATE_DIR/comments-101.json"

: > "$REST_LOG"; : > "$GH_LOG"
run_ship --repo example/repo --pr 101 --dry-run
if [ "$SHIP_RC" -eq 0 ] && grep -Fq "[dry-run] would ship PR 101 at head $h101" <<<"$SHIP_OUT" \
  && ! grep -Eq 'gh (pr view|pr list|issue view|repo view)' "$GH_LOG"; then
  ok "happy-path --dry-run succeeds over REST with zero GraphQL calls"
else
  bad "happy-path --dry-run failed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# Second run with same cache must receive HTTP 304 on pull, comments, checks, and issue.
: > "$REST_LOG"
run_ship --repo example/repo --pr 101 --dry-run
s_pull=$(jq -r 'select(.path == "/repos/example/repo/pulls/101") | .status' "$REST_LOG" | tail -n 1)
s_comm=$(jq -r 'select(.path == "/repos/example/repo/issues/101/comments?per_page=100") | .status' "$REST_LOG" | tail -n 1)
s_chk=$(jq -r --arg h "$h101" 'select(.path == ("/repos/example/repo/commits/" + $h + "/check-runs?per_page=100")) | .status' "$REST_LOG" | tail -n 1)
s_iss=$(jq -r 'select(.path == "/repos/example/repo/issues/501") | .status' "$REST_LOG" | tail -n 1)
if [ "$SHIP_RC" -eq 0 ] && [ "$s_pull" = "304" ] && [ "$s_comm" = "304" ] && [ "$s_chk" = "304" ] && [ "$s_iss" = "304" ]; then
  ok "second --dry-run hits HTTP 304 ETag cache on PR, comments, check-runs, and issue"
else
  bad "ETag 304 reuse check failed" "rc=$SHIP_RC pull=$s_pull comm=$s_comm chk=$s_chk iss=$s_iss"
fi

# 3. Negative paths: REST 404 and 500 fail closed even with a primed ETag cache.
run_ship --repo example/repo --pr 108 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot read PR 108" <<<"$SHIP_OUT"; then
  ok "REST 404 on pull fails closed"
else
  bad "REST 404 on pull did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

set_overrides '{"/repos/example/repo/pulls/101":{"status":500,"body":{"message":"boom"}}}'
run_ship --repo example/repo --pr 101 --dry-run
clear_overrides
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot read PR 101" <<<"$SHIP_OUT"; then
  ok "REST 500 on pull fails closed even with primed ETag cache"
else
  bad "REST 500 on pull did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

set_overrides '{"/repos/example/repo/issues/101/comments":{"status":500,"body":{"message":"boom"}}}'
run_ship --repo example/repo --pr 101 --dry-run
clear_overrides
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot read PR 101" <<<"$SHIP_OUT"; then
  ok "REST 500 on comments fails closed"
else
  bad "REST 500 on comments did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

set_overrides "{\"\/repos\/example\/repo\/commits\/$h101\/check-runs\":{\"status\":500,\"body\":{\"message\":\"boom\"}}}"
run_ship --repo example/repo --pr 101 --dry-run
clear_overrides
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot read PR 101" <<<"$SHIP_OUT"; then
  ok "REST 500 on check-runs fails closed"
else
  bad "REST 500 on check-runs did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

set_overrides '{"/repos/example/repo/issues/501":{"status":404,"body":{"message":"Not Found"}}}'
run_ship --repo example/repo --pr 101 --dry-run
clear_overrides
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot read linked issue #501" <<<"$SHIP_OUT"; then
  ok "REST 404 on linked issue fails closed"
else
  bad "REST 404 on linked issue did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

set_overrides '{"/repos/example/repo/issues/501":{"status":500,"body":{"message":"boom"}}}'
run_ship --repo example/repo --pr 101 --dry-run
clear_overrides
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot read linked issue #501" <<<"$SHIP_OUT"; then
  ok "REST 500 on linked issue fails closed"
else
  bad "REST 500 on linked issue did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 4. size:S lane over REST (closing issue labels + cold Review: PASS, no Verdict; edited Review refused).
h102=$(make_branch feat-rest-102 "notes/rest-102.txt")
seed_pr 102 feat-rest-102 "$h102" "notes/rest-102.txt" "$(std_body 'Closes #502')"
seed_green_checks "$h102"
seed_issue 502 "Small task" '[{"name":"size:S"}]'
jq -n --arg h "$h102" '[{id:1, body:("Review: PASS head=" + $h + " model=sonnet"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"}]' \
  > "$STATE_DIR/comments-102.json"
run_ship --repo example/repo --pr 102 --dry-run
if [ "$SHIP_RC" -eq 0 ] && grep -Fq "size:S (#2259)" <<<"$SHIP_OUT" && grep -Fq "would ship PR 102" <<<"$SHIP_OUT"; then
  ok "size:S lane ships via REST issue labels and cold Review: PASS"
else
  bad "size:S lane over REST failed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# Edited Review (updated_at != created_at) must not count as a cold Review.
jq -n --arg h "$h102" '[{id:1, body:("Review: PASS head=" + $h + " model=sonnet"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:06:00Z"}]' \
  > "$STATE_DIR/comments-102.json"
run_ship --repo example/repo --pr 102 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "needs a cold 'Review: PASS" <<<"$SHIP_OUT"; then
  ok "edited Review: PASS (updated_at != created_at) is refused"
else
  bad "edited Review: PASS was not refused" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# Missing Review on size:S PR is refused.
echo '[]' > "$STATE_DIR/comments-102.json"
run_ship --repo example/repo --pr 102 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "needs a cold 'Review: PASS" <<<"$SHIP_OUT"; then
  ok "missing Review on size:S PR is refused"
else
  bad "missing Review on size:S PR was not refused" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 5. Stacked PR open-base check over REST list-pulls (live, merged, and REST 500).
h103=$(make_branch feat-rest-103 "notes/rest-103.txt")
seed_pr 103 feat-rest-103 "$h103" "notes/rest-103.txt" "$(std_body)" "feat-stack-base"
seed_green_checks "$h103"
jq -n --arg h "$h103" '[{id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"}]' \
  > "$STATE_DIR/comments-103.json"
echo '[{"number":99,"state":"open","head":{"ref":"feat-stack-base"}}]' > "$STATE_DIR/pulls-list.json"
run_ship --repo example/repo --pr 103 --dry-run
if [ "$SHIP_RC" -eq 0 ] && grep -Fq "would ship PR 103" <<<"$SHIP_OUT"; then
  ok "stacked PR with live base PR passes via REST list-pulls"
else
  bad "stacked PR live base failed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

echo '[]' > "$STATE_DIR/pulls-list.json"
run_ship --repo example/repo --pr 103 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "base feat-stack-base is merged; retarget to main and rebase" <<<"$SHIP_OUT"; then
  ok "stacked PR with merged base refuses via REST list-pulls"
else
  bad "stacked PR merged base did not refuse" "rc=$SHIP_RC out=$SHIP_OUT"
fi

set_overrides '{"/repos/example/repo/pulls":{"status":500,"body":{"message":"boom"}}}'
run_ship --repo example/repo --pr 103 --dry-run
clear_overrides
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot list open PRs on base feat-stack-base" <<<"$SHIP_OUT"; then
  ok "REST 500 on list-pulls fails closed"
else
  bad "REST 500 on list-pulls did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 6. Checks, missing Verdict, edited Verdict, and PASS+NOTES gates over REST.
h104=$(make_branch feat-rest-104 "notes/rest-104.txt")
seed_pr 104 feat-rest-104 "$h104" "notes/rest-104.txt" "$(std_body)"
jq -n --arg h "$h104" '[{id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"}]' \
  > "$STATE_DIR/comments-104.json"

echo '[]' > "$STATE_DIR/checks-$h104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "no checks reported" <<<"$SHIP_OUT"; then
  ok "missing Checks over REST fails closed"
else
  bad "missing Checks did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

echo '[{"name":"script-tests","status":"in_progress","conclusion":null}]' > "$STATE_DIR/checks-$h104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "required checks are not all SUCCESS" <<<"$SHIP_OUT"; then
  ok "pending Check over REST fails closed"
else
  bad "pending Check did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

seed_green_checks "$h104"
echo '[]' > "$STATE_DIR/comments-104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "missing Verdict comment" <<<"$SHIP_OUT"; then
  ok "missing Verdict over REST fails closed"
else
  bad "missing Verdict did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

jq -n --arg h "$h104" '[{id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:08:00Z"}]' \
  > "$STATE_DIR/comments-104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "missing Verdict comment" <<<"$SHIP_OUT"; then
  ok "edited Verdict PASS (updated_at != created_at) is ignored and refused"
else
  bad "edited Verdict PASS was not refused" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# Minimized Verdict PASS (REST minimized object) must be ignored and refused.
jq -n --arg h "$h104" '[{id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z", minimized:{reason:"OUTDATED"}}]' \
  > "$STATE_DIR/comments-104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "missing Verdict comment" <<<"$SHIP_OUT"; then
  ok "minimized Verdict PASS (REST minimized object) is ignored and refused"
else
  bad "minimized Verdict PASS was not refused" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# Commit statuses (/commits/{sha}/status): failure, pending, fetch error, and status-only PR.
jq -n --arg h "$h104" '[{id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"}]' \
  > "$STATE_DIR/comments-104.json"
echo '{"state":"failure","statuses":[{"context":"review","state":"failure","created_at":"2026-12-30T09:05:00Z","updated_at":"2026-12-30T09:05:00Z"}]}' \
  > "$STATE_DIR/status-$h104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "required checks are not all SUCCESS" <<<"$SHIP_OUT"; then
  ok "failing commit status blocks merge even when check runs are green"
else
  bad "failing commit status did not block merge" "rc=$SHIP_RC out=$SHIP_OUT"
fi

echo '{"state":"pending","statuses":[{"context":"deploy","state":"pending","created_at":"2026-12-30T09:05:00Z","updated_at":"2026-12-30T09:05:00Z"}]}' \
  > "$STATE_DIR/status-$h104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "required checks are not all SUCCESS" <<<"$SHIP_OUT"; then
  ok "pending commit status blocks merge even when check runs are green"
else
  bad "pending commit status did not block merge" "rc=$SHIP_RC out=$SHIP_OUT"
fi

: > "$STATE_DIR/status-err-$h104"
run_ship --repo example/repo --pr 104 --dry-run
rm -f "$STATE_DIR/status-err-$h104"
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "cannot read PR 104" <<<"$SHIP_OUT"; then
  ok "commit status fetch error fails closed"
else
  bad "commit status fetch error did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

echo '[]' > "$STATE_DIR/checks-$h104.json"
echo '{"state":"success","statuses":[{"context":"ci","state":"success","created_at":"2026-12-30T09:05:00Z","updated_at":"2026-12-30T09:05:00Z"}]}' \
  > "$STATE_DIR/status-$h104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -eq 0 ] && grep -Fq "would ship PR 104" <<<"$SHIP_OUT"; then
  ok "status-only PR with green commit status succeeds"
else
  bad "status-only PR failed" "rc=$SHIP_RC out=$SHIP_OUT"
fi
rm -f "$STATE_DIR/status-$h104.json"
seed_green_checks "$h104"

# Large comments payload (>150 KB, exceeding Linux 128 KB MAX_ARG_STRLEN) must succeed via --slurpfile.
python3 - "$STATE_DIR/comments-104.json" "$h104" <<'PY'
import json, sys
out_path, head = sys.argv[1], sys.argv[2]
comments = [{"id": i, "body": f"log {i}: " + ("x" * 2048), "created_at": "2026-12-30T09:00:00Z", "updated_at": "2026-12-30T09:00:00Z"} for i in range(1, 90)]
comments.append({"id": 999, "body": f"Verdict: PASS head={head} verifier=ctx_v author=ctx_a agent=claude model=opus", "created_at": "2026-12-30T09:05:00Z", "updated_at": "2026-12-30T09:05:00Z"})
open(out_path, "w", encoding="utf-8").write(json.dumps(comments))
PY
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -eq 0 ] && grep -Fq "would ship PR 104" <<<"$SHIP_OUT"; then
  ok "large (>150 KB) REST comment list succeeds without argv overflow"
else
  bad "large REST comment list failed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

jq -n --arg h "$h104" '[{id:1, body:("Verdict: PASS+NOTES head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus\n\nNotes:\n- verify timeout handling"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"}]' \
  > "$STATE_DIR/comments-104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "PASS+NOTES has 1 note(s), only 0 addressed" <<<"$SHIP_OUT"; then
  ok "unaddressed PASS+NOTES over REST fails closed"
else
  bad "unaddressed PASS+NOTES did not fail closed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

jq -n --arg h "$h104" '[
  {id:1, body:("Verdict: PASS+NOTES head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus\n\nNotes:\n- verify timeout handling"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"},
  {id:2, body:"- timeout handling: verified safe: bounded by GH_REST_TIMEOUT", created_at:"2026-12-30T09:06:00Z", updated_at:"2026-12-30T09:06:00Z"}
]' > "$STATE_DIR/comments-104.json"
run_ship --repo example/repo --pr 104 --dry-run
if [ "$SHIP_RC" -eq 0 ] && grep -Fq "would ship PR 104" <<<"$SHIP_OUT"; then
  ok "addressed PASS+NOTES over REST succeeds"
else
  bad "addressed PASS+NOTES failed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 7. Countersign and protected-path gates over REST.
h105=$(make_branch feat-rest-105 "script/ship.sh")
seed_pr 105 feat-rest-105 "$h105" "script/ship.sh" "$(std_body)"
seed_green_checks "$h105"
jq -n --arg h "$h105" '[{id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"}]' \
  > "$STATE_DIR/comments-105.json"
run_ship --repo example/repo --pr 105 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "missing Countersign: Elon" <<<"$SHIP_OUT"; then
  ok "gate file without Countersign refuses over REST"
else
  bad "gate file without Countersign did not refuse" "rc=$SHIP_RC out=$SHIP_OUT"
fi

jq -n --arg h "$h105" '[
  {id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"},
  {id:2, body:("Countersign: Elon head=" + $h + " reason=verified"), created_at:"2026-12-30T09:06:00Z", updated_at:"2026-12-30T09:06:00Z"}
]' > "$STATE_DIR/comments-105.json"
run_ship --repo example/repo --pr 105 --dry-run
if [ "$SHIP_RC" -eq 0 ] && grep -Fq "would ship PR 105" <<<"$SHIP_OUT"; then
  ok "gate file with Countersign succeeds over REST"
else
  bad "gate file with Countersign failed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h109=$(make_branch feat-rest-109 ".claude/hooks/guard-bash.py")
seed_pr 109 feat-rest-109 "$h109" ".claude/hooks/guard-bash.py" "$(std_body)"
seed_green_checks "$h109"
jq -n --arg h "$h109" '[{id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"}]' \
  > "$STATE_DIR/comments-109.json"
run_ship --repo example/repo --pr 109 --dry-run
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "waits for the owner" <<<"$SHIP_OUT"; then
  ok "owner-only protected path refuses over REST"
else
  bad "owner-only protected path did not refuse" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 8. Full merge + post-merge mergeCommit readback over REST (gh pr merge unchanged, readback uses REST).
h106=$(make_branch feat-rest-106 "notes/rest-106.txt")
seed_pr 106 feat-rest-106 "$h106" "notes/rest-106.txt" "$(std_body)"
seed_green_checks "$h106"
jq -n --arg h "$h106" '[{id:1, body:("Verdict: PASS head=" + $h + " verifier=ctx_v author=ctx_a agent=claude model=opus"), created_at:"2026-12-30T09:05:00Z", updated_at:"2026-12-30T09:05:00Z"}]' \
  > "$STATE_DIR/comments-106.json"
: > "$GH_LOG"
run_ship --repo example/repo --pr 106
if [ "$SHIP_RC" -eq 0 ] && [ "$SHIP_OUT" = "shipped PR 106 as aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ] \
  && grep -q "gh pr merge 106 --repo example/repo --squash --match-head-commit $h106" "$GH_LOG" \
  && ! grep -Eq 'gh (pr view|pr list|issue view|repo view)' "$GH_LOG"; then
  ok "full merge uses gh pr merge and reads back merge_commit_sha over REST"
else
  bad "full merge + REST readback failed" "rc=$SHIP_RC out=$SHIP_OUT"
fi

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
