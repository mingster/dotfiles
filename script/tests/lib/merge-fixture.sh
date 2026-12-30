#!/usr/bin/env bash
# Shared fixture for the merge pipeline suites. Source it, then call mf_setup.
# Real git (fixture repo plus bare origin), stateful fake gh and orca, a fifo barrier, a wall-clock limit.
# Only `git rev-parse --show-toplevel` is stubbed, through MF_TOPLEVEL.

mf_setup() {
  MF_DIR=$(mktemp -d)
  MF_REPO="$MF_DIR/repo" MF_ORIGIN="$MF_DIR/origin.git" MF_BIN="$MF_DIR/bin"
  MF_GH_DIR="$MF_DIR/gh" MF_ORCA_DIR="$MF_DIR/orca"
  MF_GH_LOG="$MF_DIR/gh.log" MF_ORCA_LOG="$MF_DIR/orca.log" MF_REST_LOG="$MF_DIR/rest.log"
  MF_REAL_GIT=$(command -v git)
  mkdir -p "$MF_BIN" "$MF_GH_DIR" "$MF_ORCA_DIR" "$MF_DIR/gh-rest-cache"
  : > "$MF_GH_LOG"; : > "$MF_ORCA_LOG"; : > "$MF_REST_LOG"
  echo '{"runs":[]}' > "$MF_ORCA_DIR/runs.json"
  echo '{"workers":[]}' > "$MF_ORCA_DIR/workers.json"
  echo '{"terminals":[]}' > "$MF_ORCA_DIR/terminals.json"
  export MF_DIR MF_REPO MF_ORIGIN MF_BIN MF_GH_DIR MF_ORCA_DIR MF_GH_LOG MF_ORCA_LOG MF_REST_LOG MF_REAL_GIT
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
  # shellcheck source=git-identity.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/git-identity.sh"
  use_test_git_identity "$MF_DIR"

  "$MF_REAL_GIT" init -q --bare -b main "$MF_ORIGIN"
  "$MF_REAL_GIT" init -q -b main "$MF_REPO"
  "$MF_REAL_GIT" -C "$MF_REPO" remote add origin "$MF_ORIGIN"
  echo base > "$MF_REPO/base.txt"
  "$MF_REAL_GIT" -C "$MF_REPO" add base.txt
  "$MF_REAL_GIT" -C "$MF_REPO" commit -q -m init
  "$MF_REAL_GIT" -C "$MF_REPO" push -q origin main
  "$MF_REAL_GIT" -C "$MF_REPO" fetch -q origin

  _mf_write_git; _mf_write_gh; _mf_write_orca; _mf_start_rest_stub
  chmod +x "$MF_BIN/git" "$MF_BIN/gh" "$MF_BIN/orca"
  export PATH="$MF_BIN:$PATH"
  # find_orca_dir prepends its hit to PATH; keep orca separate from MF_BIN so fixture git/gh stay visible.
  MF_ORCA_APP_BIN="$MF_DIR/orca-app-bin"
  mkdir -p "$MF_ORCA_APP_BIN"
  ln -sf "$MF_BIN/orca" "$MF_ORCA_APP_BIN/orca"
  export MF_ORCA_APP_BIN WRAP_UP_ORCA_APP_BIN="$MF_ORCA_APP_BIN"
}

mf_teardown() {
  if [ -n "${MF_REST_PID:-}" ]; then
    kill "$MF_REST_PID" 2>/dev/null || true
    MF_REST_PID=""
  fi
  [ -n "${MF_DIR:-}" ] && rm -rf "$MF_DIR"
}

_mf_start_rest_stub() {
  local port_file="$MF_DIR/rest.port" pid_file="$MF_DIR/rest.pid" i
  cat > "$MF_DIR/rest-stub.py" <<'PY'
import glob
import hashlib
import http.server
import json
import os
import re
import sys
import threading
import time
import urllib.parse
from pathlib import Path

gh_dir = Path(sys.argv[1])
port_file = Path(sys.argv[2])
log_file = Path(sys.argv[3])
owner_pid = int(sys.argv[4]) if len(sys.argv) > 4 else 0


def _watch_owner() -> None:
    if owner_pid <= 1:
        return
    while True:
        time.sleep(2)
        try:
            os.kill(owner_pid, 0)
        except OSError:
            os._exit(0)


def log_req(path: str, status: int) -> None:
    with log_file.open("a", encoding="utf-8") as fh:
        fh.write(f"GET {path} {status}\n")


def read_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def write_json_atomic(path: Path, obj) -> None:
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(obj), encoding="utf-8")
    os.replace(tmp, path)


def repo_meta(owner: str, name: str) -> dict:
    if (gh_dir / "visibility-fails").exists():
        return {"default_branch": "main"}
    vis_file = gh_dir / f"visibility-{owner}__{name}"
    vis = vis_file.read_text(encoding="utf-8").strip() if vis_file.exists() else "PUBLIC"
    return {"visibility": vis.lower(), "default_branch": "main"}


def to_rest_pull(owner: str, name: str, pr: dict) -> dict:
    st = (pr.get("state") or "OPEN").upper()
    merged = st == "MERGED"
    m_raw = pr.get("mergeable")
    if isinstance(m_raw, bool) or m_raw is None:
        mergeable = m_raw
    elif str(m_raw).upper() == "MERGEABLE":
        mergeable = True
    elif str(m_raw).upper() == "CONFLICTING":
        mergeable = False
    else:
        mergeable = None
    mc = pr.get("mergeCommit")
    merge_sha = mc.get("oid") if isinstance(mc, dict) else None
    return {
        "number": pr.get("number"),
        "state": "open" if st == "OPEN" else "closed",
        "merged": merged,
        "merged_at": "2026-12-30T00:00:00Z" if merged else None,
        "merge_commit_sha": merge_sha,
        "title": pr.get("title", ""),
        "draft": bool(pr.get("isDraft", False)),
        "mergeable": mergeable,
        "head": {"ref": pr.get("headRefName", ""), "sha": pr.get("headRefOid", "")},
        "base": {
            "ref": pr.get("baseRefName", "main"),
            "sha": pr.get("baseRefOid", ""),
            "repo": repo_meta(owner, name),
        },
        "body": pr.get("body", ""),
    }


def maybe_flip_mergeable(pr_num: str, pr_path: Path, pr: dict) -> dict:
    flip_file = gh_dir / f"flip-mergeable-{pr_num}"
    if not flip_file.exists():
        return pr
    try:
        threshold = int(flip_file.read_text(encoding="utf-8").strip())
    except ValueError:
        return pr
    cnt_file = gh_dir / f"flip-mergeable-{pr_num}.count"
    count = 0
    if cnt_file.exists():
        try:
            count = int(cnt_file.read_text(encoding="utf-8").strip())
        except ValueError:
            count = 0
    count += 1
    cnt_file.write_text(f"{count}\n", encoding="utf-8")
    if count >= threshold and pr.get("mergeable") == "UNKNOWN":
        pr["mergeable"] = "MERGEABLE"
        write_json_atomic(pr_path, pr)
    return pr


def to_rest_comments(pr: dict) -> list:
    out = []
    for idx, c in enumerate(pr.get("comments") or [], 1):
        edited = bool(c.get("edited") or c.get("includesCreatedEdit"))
        item = {
            "id": idx,
            "body": c.get("body", ""),
            "html_url": c.get("url", ""),
            "created_at": "2026-12-30T00:00:00Z",
            "updated_at": "2026-12-30T00:01:00Z" if edited else "2026-12-30T00:00:00Z",
        }
        if c.get("minimized") or c.get("isMinimized"):
            item["isMinimized"] = True
        out.append(item)
    return out


def to_rest_check_runs(pr: dict) -> list:
    out = []
    for r in pr.get("statusCheckRollup") or []:
        if "context" in r and "name" not in r:
            continue
        row = {
            "started_at": r.get("startedAt") or r.get("started_at") or "",
            "completed_at": r.get("completedAt") or r.get("completed_at") or "",
        }
        if "name" in r:
            row["name"] = r["name"]
        if "status" in r and r["status"] is not None:
            row["status"] = str(r["status"]).lower()
        if "conclusion" in r:
            row["conclusion"] = None if r["conclusion"] is None else str(r["conclusion"]).lower()
        if "isRequired" in r:
            row["isRequired"] = r["isRequired"]
        out.append(row)
    return out


def resolve_so_dir() -> Path | None:
    so_ptr = gh_dir / "so-dir"
    if so_ptr.exists():
        raw = so_ptr.read_text(encoding="utf-8").strip()
        if raw:
            return Path(raw)
    raw_env = os.environ.get("SO_DIR", "").strip()
    return Path(raw_env) if raw_env else None


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _send_json(self, body, status: int = 200) -> None:
        payload = json.dumps(body, separators=(",", ":")).encode("utf-8")
        if status == 200:
            etag = '"' + hashlib.sha256(payload).hexdigest()[:16] + '"'
            if self.headers.get("If-None-Match") == etag:
                log_req(self.path, 304)
                self.send_response(304)
                self.send_header("ETag", etag)
                self.end_headers()
                return
            log_req(self.path, 200)
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("ETag", etag)
            self.end_headers()
            self.wfile.write(payload)
            return
        log_req(self.path, status)
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        m = re.fullmatch(r"/repos/([^/]+)/([^/]+)/pulls/(\d+)", path)
        if m:
            owner, name, pr_num = m.groups()
            pr_path = gh_dir / f"pr-{pr_num}.json"
            if not pr_path.exists():
                self._send_json({"message": "Not Found"}, 404)
                return
            pr = maybe_flip_mergeable(pr_num, pr_path, read_json(pr_path))
            self._send_json(to_rest_pull(owner, name, pr))
            return

        m = re.fullmatch(r"/repos/([^/]+)/([^/]+)/pulls", path)
        if m:
            owner, name = m.groups()
            want_state = (qs.get("state") or ["open"])[0].lower()
            raw_head = (qs.get("head") or [""])[0]
            want_head = raw_head.split(":", 1)[1] if ":" in raw_head else raw_head
            rows = []
            for p_str in sorted(glob.glob(str(gh_dir / "pr-*.json"))):
                pr = read_json(Path(p_str))
                st = (pr.get("state") or "OPEN").upper()
                if want_state == "open" and st != "OPEN":
                    continue
                if want_state == "closed" and st == "OPEN":
                    continue
                if want_head and pr.get("headRefName") != want_head:
                    continue
                rows.append(to_rest_pull(owner, name, pr))
            self._send_json(rows)
            return

        m = re.fullmatch(r"/repos/([^/]+)/([^/]+)/issues/(\d+)/comments", path)
        if m:
            pr_num = m.group(3)
            pr_path = gh_dir / f"pr-{pr_num}.json"
            if not pr_path.exists():
                self._send_json({"message": "Not Found"}, 404)
                return
            self._send_json(to_rest_comments(read_json(pr_path)))
            return

        m = re.fullmatch(r"/repos/([^/]+)/([^/]+)/commits/([^/]+)/check-runs", path)
        if m:
            ref = urllib.parse.unquote(m.group(3))
            matches = []
            for p_str in glob.glob(str(gh_dir / "pr-*.json")):
                p_obj = Path(p_str)
                pr = read_json(p_obj)
                if pr.get("headRefOid") == ref:
                    matches.append((p_obj.stat().st_mtime, pr))
            if not matches:
                self._send_json({"total_count": 0, "check_runs": []})
                return
            matches.sort(key=lambda row: row[0], reverse=True)
            runs = to_rest_check_runs(matches[0][1])
            self._send_json({"total_count": len(runs), "check_runs": runs})
            return

        m = re.fullmatch(r"/repos/([^/]+)/([^/]+)/issues/(\d+)", path)
        if m:
            issue_num = m.group(3)
            so_dir = resolve_so_dir()
            if so_dir is None:
                self._send_json({"message": "Not Found"}, 404)
                return
            body_file = so_dir / f"issue-{issue_num}.txt"
            if not body_file.exists():
                self._send_json({"message": "Not Found"}, 404)
                return
            body = body_file.read_text(encoding="utf-8")
            labels_file = so_dir / f"issue-{issue_num}.labels"
            labels = []
            if labels_file.exists():
                for ln in labels_file.read_text(encoding="utf-8").splitlines():
                    if ln:
                        labels.append({"name": ln})
            self._send_json({"number": int(issue_num), "body": body, "labels": labels})
            return

        self._send_json({"message": "Not Found"}, 404)


threading.Thread(target=_watch_owner, daemon=True).start()
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_address[1]), encoding="utf-8")
server.serve_forever()
PY
  # Start in a subshell so the caller's shell job table stays empty and bare `wait` never blocks on the stub.
  ( python3 "$MF_DIR/rest-stub.py" "$MF_GH_DIR" "$port_file" "$MF_REST_LOG" "$$" </dev/null >/dev/null 2>&1 &
    printf '%s\n' "$!" > "$pid_file" )
  MF_REST_PID=$(cat "$pid_file" 2>/dev/null || true)
  for i in $(seq 1 50); do
    [ -s "$port_file" ] && break
    sleep 0.05
  done
  [ -s "$port_file" ] || { echo "merge-fixture: rest stub failed to start" >&2; return 1; }
  GH_REST_API_BASE="http://127.0.0.1:$(cat "$port_file")"
  GH_REST_CACHE_DIR="$MF_DIR/gh-rest-cache"
  GH_TOKEN="ghp_fixture_test_token"
  export MF_REST_PID GH_REST_API_BASE GH_REST_CACHE_DIR GH_TOKEN
}

_mf_write_git() {
  cat > "$MF_BIN/git" <<'EOS'
#!/usr/bin/env bash
if [ -n "${MF_TOPLEVEL:-}" ] && [ "$*" = "rev-parse --show-toplevel" ]; then echo "$MF_TOPLEVEL"; exit 0; fi
exec "$MF_REAL_GIT" "$@"
EOS
}

# mf_pr_add <number> <branch> [body] [file]: commit <file> (default <branch>.txt) on <branch>, push it, record the PR.
mf_pr_add() {
  local n=$1 branch=$2 body=${3:-} path=${4:-$2.txt} head files base
  base=$("$MF_REAL_GIT" -C "$MF_REPO" rev-parse origin/main)
  "$MF_REAL_GIT" -C "$MF_REPO" checkout -q -B "$branch" origin/main
  mkdir -p "$MF_REPO/$(dirname "$path")"
  echo "$branch" > "$MF_REPO/$path"
  "$MF_REAL_GIT" -C "$MF_REPO" add "$path"
  "$MF_REAL_GIT" -C "$MF_REPO" commit -q -m "$branch"
  "$MF_REAL_GIT" -C "$MF_REPO" push -q -f origin "$branch"
  "$MF_REAL_GIT" -C "$MF_REPO" checkout -q main
  head=$("$MF_REAL_GIT" -C "$MF_REPO" rev-parse "$branch")
  files=$(jq -n --arg f "$path" '[{path:$f, filename:$f, additions:1, deletions:0}]')
  jq -n --argjson n "$n" --arg b "$branch" --arg h "$head" --arg body "$body" --argjson files "$files" --arg base "$base" \
    '{number:$n, state:"OPEN", baseRefName:"main", headRefName:$b, headRefOid:$h, baseRefOid:$base, changedFiles:($files|length), body:$body, files:$files,
      comments:[], closingIssuesReferences:[], mergeable:"MERGEABLE", mergeCommit:null,
      url:("https://example.test/pull/" + ($n|tostring))}' > "$MF_GH_DIR/pr-$n.json"
}

# mf_comment_flag <pr> <index> <edited|minimized> <true|false>
mf_comment_flag() {
  local f="$MF_GH_DIR/pr-$1.json"
  jq --argjson i "$2" --arg k "$3" --argjson v "$4" '.comments[$i][$k] = $v' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

_mf_write_gh() {
  cat > "$MF_BIN/gh" <<'EOS'
#!/usr/bin/env bash
echo "gh $*" >> "$MF_GH_LOG"
all_args=("$@")
cmd="$1 ${2:-}"; shift 2 || true
  want_commits="" pr="" commit_sha="" status_sha="" content="" repo_slug="" body="" body_file="" json="" match="" base="" jq_expr="" head_ref=""
  case "$cmd" in
    api*) for a in "${all_args[@]}"; do case "$a" in
      repos/*/pulls/*/files) pr=${a#*/pulls/}; pr=${pr%%/*} ;;
      repos/*/pulls/*/commits) pr=${a#*/pulls/}; pr=${pr%%/*}; want_commits=1 ;;
      repos/*/commits/*/status) status_sha=${a#*/commits/}; status_sha=${status_sha%/status} ;;
      repos/*/commits/*) commit_sha=${a##*/} ;;
      repos/*/compare/*) commit_sha=compare-${a##*/compare/} ;;
      repos/*/contents/*) content=${a#repos/*/*/contents/} ;;
      repos/*/*) [[ "$a" =~ ^repos/([^/]+/[^/]+)$ ]] && repo_slug=${BASH_REMATCH[1]} ;;
    esac; done ;;
    *)
      # A missing PR number means the PR of the current branch, as with the real gh.
      case "${1:-}" in -*|"") ;; *) pr=$1; shift ;; esac
      if [ -z "$pr" ] && [ "$cmd" = "pr view" ]; then
        pr=$(jq -s -r --arg b "$("$MF_REAL_GIT" rev-parse --abbrev-ref HEAD 2>/dev/null)" '[.[] | select(.headRefName == $b)][0].number // empty' "$MF_GH_DIR"/pr-*.json)
        [ -n "$pr" ] || { echo "no pull requests found for current branch" >&2; exit 1; }
      fi ;;
  esac
while [ $# -gt 0 ]; do
  case "$1" in
    --body) body=$2; shift ;;
    --body-file) body_file=$2; shift ;;
    --json) json=$2; shift ;;
    -q|--jq) jq_expr=$2; shift ;;
    --match-head-commit) match=$2; shift ;;
    --base) base=$2; shift ;;
    --head) head_ref=$2; shift ;;
    --repo|--limit|--state) shift ;;
  esac
  shift
done
file="$MF_GH_DIR/pr-$pr.json"
save() { jq "$1" "$file" > "$file.tmp" && mv "$file.tmp" "$file"; }
case "$cmd" in
  "pr view")
    [ -f "$file" ] || { echo "no such PR $pr" >&2; exit 1; }
    if [ -n "$json" ]; then
      out=$(jq --arg f "$json" '. as $o | ($f | split(",")) | map({(.): $o[.]}) | add
        | if has("comments") then .comments |= map(. + {includesCreatedEdit: .edited, isMinimized: .minimized}) else . end' "$file")
      if [ -n "$jq_expr" ]; then jq -r "$jq_expr" <<<"$out"; else printf '%s\n' "$out"; fi
    else jq -r '.body' "$file"; fi ;;
  "pr comment")
    [ -f "$file" ] || { echo "no such PR $pr" >&2; exit 1; }
    [ -n "$body_file" ] && body=$(cat "$body_file")
    if [ "${#body}" -gt 65536 ]; then echo "GraphQL: Body is too long (maximum is 65536 characters)" >&2; exit 1; fi
    jq --arg b "$body" '.comments += [{body:$b, author:"fixture", edited:false, minimized:false}]' "$file" > "$file.tmp" && mv "$file.tmp" "$file" ;;
  "pr edit") [ -n "$base" ] && save ".baseRefName = \"$base\"" ;;
  "pr list")
    jq -s --arg b "${base:-}" --arg hd "${head_ref:-}" '[.[] | select(.state=="OPEN" and ($b=="" or .baseRefName==$b) and ($hd=="" or .headRefName==$hd)) | {number}]' "$MF_GH_DIR"/pr-*.json ;;
  "run list") # latest Checks run on main: $MF_GH_DIR/main-run.json holds one run object, green when absent; main-run-fails makes gh error
    [ ! -f "$MF_GH_DIR/main-run-fails" ] || { echo "gh: HTTP 502" >&2; exit 1; }
    if [[ " ${all_args[*]} " == *" --status success "* ]]; then # the last green push run: main-base.json, none when absent
      if [ -f "$MF_GH_DIR/main-base.json" ]; then jq -s '.' "$MF_GH_DIR/main-base.json"; else echo '[]'; fi
    elif [ -f "$MF_GH_DIR/main-run.json" ]; then jq -s '.' "$MF_GH_DIR/main-run.json"; else echo '[{"databaseId":1,"conclusion":"success","url":"https://example.test/runs/1"}]'; fi ;;
  "pr diff") jq -r '.files[].path' "$file" ;;
  "repo view") # visibility: $MF_GH_DIR/visibility-<owner>__<name> holds PRIVATE, INTERNAL or PUBLIC (default); visibility-fails makes gh error
    [ ! -f "$MF_GH_DIR/visibility-fails" ] || { echo "gh: HTTP 502" >&2; exit 1; }
    vis=PUBLIC; [ ! -f "$MF_GH_DIR/visibility-${pr//\//__}" ] || vis=$(cat "$MF_GH_DIR/visibility-${pr//\//__}")
    out=$(jq -n --arg v "$vis" '{visibility:$v, defaultBranchRef:{name:"main"}}')
    if [ -n "$jq_expr" ]; then jq -r "$jq_expr" <<<"$out"; else printf '%s\n' "$out"; fi ;;
  "pr merge")
    [ -f "$file" ] || { echo "no such PR $pr" >&2; exit 1; }
    head=$(jq -r '.headRefOid' "$file"); branch=$(jq -r '.headRefName' "$file")
    [ -z "$match" ] || [ "$match" = "$head" ] || { echo "head commit does not match" >&2; exit 1; }
    work=$(mktemp -d)
    "$MF_REAL_GIT" clone -q "$MF_ORIGIN" "$work" && "$MF_REAL_GIT" -C "$work" merge -q --no-ff -m "Merge PR $pr" "$head" \
      && "$MF_REAL_GIT" -C "$work" push -q origin HEAD:main || { rm -rf "$work"; exit 1; }
    sha=$("$MF_REAL_GIT" -C "$work" rev-parse HEAD); rm -rf "$work"
    save ".state = \"MERGED\" | .mergeCommit = {oid: \"$sha\"}" ;;
  api*) # a PR's commits come from .commits in its json (default none), as the pulls/N/commits endpoint prints them
    if [ -n "$want_commits" ]; then jq '.commits // []' "$file"; exit 0; fi
    # a default branch file comes from $MF_GH_DIR/contents/<path>; a missing one is a 404
    if [ -n "$content" ]; then cat "$MF_GH_DIR/contents/$content" 2>/dev/null || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }; exit 0; fi
    if [ -n "$status_sha" ]; then
      python3 - "$MF_GH_DIR" "$status_sha" <<'PY'
import glob, json, sys
from pathlib import Path
gh_dir, ref = Path(sys.argv[1]), sys.argv[2]
matches = []
for p_str in glob.glob(str(gh_dir / "pr-*.json")):
    p_obj = Path(p_str)
    pr = json.loads(p_obj.read_text(encoding="utf-8"))
    if pr.get("headRefOid") == ref:
        matches.append((p_obj.stat().st_mtime, pr))
statuses = []
if matches:
    matches.sort(key=lambda row: row[0], reverse=True)
    for r in matches[0][1].get("statusCheckRollup") or []:
        if "context" in r and "name" not in r:
            row = {
                "context": r["context"],
                "state": str(r.get("state") or "").lower(),
                "created_at": r.get("startedAt") or r.get("created_at") or "",
                "updated_at": r.get("completedAt") or r.get("updated_at") or r.get("startedAt") or "",
            }
            if "isRequired" in r:
                row["isRequired"] = r["isRequired"]
            statuses.append(row)
print(json.dumps({"state": "success" if statuses else "pending", "total_count": len(statuses), "statuses": statuses}))
PY
      exit 0
    fi
    if [ -n "$repo_slug" ]; then
      [ ! -f "$MF_GH_DIR/visibility-fails" ] || { echo "gh: HTTP 502" >&2; exit 1; }
      vis=PUBLIC; [ ! -f "$MF_GH_DIR/visibility-${repo_slug//\//__}" ] || vis=$(cat "$MF_GH_DIR/visibility-${repo_slug//\//__}")
      out=$(jq -n --arg v "$vis" '{visibility:($v | ascii_downcase), default_branch:"main"}')
      if [ -n "$jq_expr" ]; then jq -r "$jq_expr" <<<"$out"; else printf '%s\n' "$out"; fi
      exit 0
    fi
    # a commit's files come from $MF_GH_DIR/commit-<sha>.txt, one path per line, as --jq prints them;
    # a compare range's files from commit-compare-<base>...<head>.txt
    if [ -n "$commit_sha" ]; then cat "$MF_GH_DIR/commit-$commit_sha.txt"
    elif [ -n "$pr" ] && [ -n "$jq_expr" ]; then jq -r ".files | $jq_expr" "$file"
    elif [ -n "$pr" ]; then jq '[.files[]]' "$file"
    else echo '{}'; fi ;;
  *) echo "fake gh: unsupported: $cmd" >&2; exit 1 ;;
esac
EOS
}

mf_orca_add_run() { _mf_orca_append runs.json runs "$(jq -n --arg id "$1" '{id:$id}')"; }
# mf_orca_add_worker <run> <dispatch> <dispatchStatus> <worktree> [terminal handle]
# Entries carry the real Orca field names too: worktreeId ("repo::<path>") and agentTerminalHandle.
mf_orca_add_worker() {
  _mf_orca_append workers.json workers "$(jq -n --arg r "$1" --arg d "$2" --arg s "$3" --arg w "$4" --arg h "${5:-}" \
    '{runId:$r, dispatchId:$d, dispatchStatus:$s, worktree:$w, worktreeId:("repo::" + $w), agentTerminalHandle:$h}')"
}
# mf_orca_add_terminal <handle> <cwd>: cwd is a worktree root or any directory under it.
mf_orca_add_terminal() {
  _mf_orca_append terminals.json terminals "$(jq -n --arg h "$1" --arg w "$2" '{handle:$h, worktree:$w, cwd:$w, worktreePath:$w}')"
}
_mf_orca_append() {
  local f="$MF_ORCA_DIR/$1"
  jq --arg k "$2" --argjson v "$3" '.[$k] += [$v]' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

_mf_write_orca() {
  cat > "$MF_BIN/orca" <<'EOS'
#!/usr/bin/env bash
echo "orca $*" >> "$MF_ORCA_LOG"
d="$MF_ORCA_DIR"
upd() { jq "$1" "$d/$2" > "$d/$2.tmp" && mv "$d/$2.tmp" "$d/$2"; }
case "$1 ${2:-}" in
  "orchestration run-list") jq '. + {ok: true, result: .}' "$d/runs.json" ;;
  "orchestration worker-show")
    id=""; shift 2
    while [ $# -gt 0 ]; do
      case "$1" in --dispatch) id=${2:-}; shift 2 ;; *) shift ;; esac
    done
    jq -e --arg id "$id" '[.workers[]? | select(.dispatchId==$id)] | length > 0' "$d/workers.json" >/dev/null \
      && { case "$id" in ctx_verify|ctx_verify2|ctx_other) model=opus ;; *) model=sonnet ;; esac; \
      printf '{"ok":true,"result":{"dispatchId":"%s","agent":"claude","model":"%s"}}\n' "$id" "$model"; } \
      || { printf '{"ok":false}\n'; exit 1; } ;;
  "orchestration worker-list")
    run=""; limit=0; cursor=0; shift 2
    while [ $# -gt 0 ]; do
      case "$1" in --run) run=$2 ;; --limit) limit=$2 ;; --cursor) cursor=$2 ;; esac
      shift
    done
    # Like real Orca, a call without --run sees only the caller's Run (MF_ORCA_CALLER_RUN, unset = every Run).
    [ -n "$run" ] || run=${MF_ORCA_CALLER_RUN:-}
    jq --arg r "$run" --argjson o "$cursor" --argjson l "$limit" '
      (.workers | map(select($r=="" or .runId==$r))) as $w
      | (if $l > 0 then $w[$o:$o+$l] else $w end) as $p
      | ($l > 0 and ($o+$l) < ($w|length)) as $more
      | {workers: $p, ok: true, result: {workers: $p, page: {hasMore: $more, nextCursor: (if $more then (($o+$l)|tostring) else null end)}}}' "$d/workers.json" ;;
  "orchestration worker-release")
    id=""; shift 2
    while [ $# -gt 0 ]; do [ "$1" = --dispatch ] && id=$2; shift; done
    upd ".workers |= map(if .dispatchId==\"$id\" then .dispatchStatus=\"released\" else . end)" workers.json ;;
  "terminal list") jq '. + {ok:true, result:.}' "$d/terminals.json" ;;
  "terminal close")
    h=""; shift 2
    while [ $# -gt 0 ]; do [ "$1" = --terminal ] && h=$2; shift; done
    upd ".terminals |= map(select(.handle != \"$h\"))" terminals.json ;;
  *) echo "fake orca: unsupported: $*" >&2; exit 1 ;;
esac
EOS
}

# Fifo barrier: mf_barrier_make <name>; a fake head-checks calls mf_barrier_wait <name>; the test calls mf_barrier_release <name>.
mf_barrier_make() { mkfifo "$MF_DIR/barrier-$1"; }
mf_barrier_wait() { : > "$MF_DIR/barrier-$1.waiting"; read -r _ < "$MF_DIR/barrier-$1"; }
mf_barrier_release() { echo go > "$MF_DIR/barrier-$1"; }
# mf_barrier_wait_until_blocked <name> <seconds>: poll until a process is waiting at the barrier.
mf_barrier_wait_until_blocked() {
  local i=0
  while [ ! -e "$MF_DIR/barrier-$1.waiting" ]; do
    i=$((i + 1)); [ "$i" -gt $(($2 * 10)) ] && return 1; sleep 0.1
  done
  sleep 0.2
}

# mf_run_limited <seconds> <cmd...>: run under a wall-clock limit without coreutils timeout. Exit 124 on timeout.
mf_run_limited() {
  local secs=$1 pid watcher flag rc
  shift
  flag=$(mktemp -u "${MF_DIR:-/tmp}/limit.XXXXXX")
  "$@" & pid=$!
  # A killed sleep must not fall through: the waiter is stopped children-first, and
  # without this the shell writes the flag and reports a timeout for a command that finished.
  ( sleep "$secs" || exit 0; : > "$flag"; _mf_kill_tree "$pid" ) >/dev/null 2>&1 & watcher=$!
  wait "$pid" 2>/dev/null; rc=$?
  _mf_kill_tree "$watcher"
  wait "$watcher" 2>/dev/null
  if [ -e "$flag" ]; then rm -f "$flag"; return 124; fi
  return "$rc"
}
_mf_kill_tree() {
  local c
  for c in $(pgrep -P "$1" 2>/dev/null); do _mf_kill_tree "$c"; done
  kill "$1" 2>/dev/null
  return 0
}
