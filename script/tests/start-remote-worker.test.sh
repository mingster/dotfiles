#!/usr/bin/env bash
# start-remote-worker.sh hands --effort through to Orca's worker start unchanged (#2509) and enforces the
# "#<issue>|<role>" title of worker-startup.sh before any gate or Orca call (#2845).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/orca" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/orca.log"
case "\$1 \$2" in
  "worktree list") printf '%s\n' '{"result":{"worktrees":[{"path":"/srv/main","isMainWorktree":true}]}}' ;;
  "terminal create") printf '%s\n' '{"result":{"terminal":{"handle":"term_fixture"}}}' ;;
  "terminal wait") printf '%s\n' '{"result":{"wait":{"satisfied":true,"status":"exited","exitCode":0}}}' ;;
  "terminal close"|"orchestration worker-start") printf '%s\n' '{"result":{}}' ;;
  *) exit 99 ;;
esac
EOS
chmod +x "$tmp/orca"
cat >"$tmp/gate.py" <<EOS
import sys
with open("$tmp/gate.log", "a") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\\n")
sys.exit(0)
EOS

pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { echo "FAIL: $*"; fail=$((fail + 1)); }
start() { # [title flags...]: runs the script with fresh logs and sets ec
  : >"$tmp/orca.log"
  : >"$tmp/gate.log"
  ec=0
  ORCA_CLI_COMMAND="$tmp/orca" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/../start-remote-worker.sh" --on fixture-environment --agent claude --model opus --effort high \
    --worktree path:/srv/fixture --spec 'Fixture task' "$@" >"$tmp/out" 2>"$tmp/err" || ec=$?
}
accepts() { # <title> [flag]
  start "${2:---task-title}" "$1"
  if [ "$ec" = 0 ] && grep -Fq -- "--task-title $1" "$tmp/orca.log" && ! grep -Fq -- ' --title ' "$tmp/orca.log"; then
    ok
  else
    bad "${2:---task-title} '$1' should start and reach Orca as --task-title (ec=$ec) $(cat "$tmp/err" "$tmp/orca.log")"
  fi
}
refuses() { # <text the reason names> [title flags...]
  local want=$1
  shift
  start "$@"
  if [ "$ec" = 2 ] && grep -Fq -- "$want" "$tmp/err" && grep -Fq "'#<issue>|<role>'" "$tmp/err" \
    && grep -Fq 'script/worker-startup.sh' "$tmp/err" && [ ! -s "$tmp/orca.log" ] && [ ! -s "$tmp/gate.log" ]; then
    ok
  else
    bad "title args '$*' should exit 2 before the gate and Orca, naming '$want' (ec=$ec) $(cat "$tmp/err" "$tmp/orca.log" "$tmp/gate.log")"
  fi
}

accepts '#123|fullstack-dev'
grep -q '^orchestration worker-start .*--agent claude --model opus --effort high ' "$tmp/orca.log" && ok \
  || bad "--effort did not reach worker start ($(cat "$tmp/orca.log"))"
grep -Fq -- 'check --provider claude --model opus --host fixture-environment' "$tmp/gate.log" && ok \
  || bad "--host did not reach the usage gate ($(cat "$tmp/gate.log"))"
accepts '#123|qa-sdet|r2-review'
accepts '#123|qa-sdet|r2-review' --title
for role in ux-uat fullstack-dev-small fullstack-dev-strong; do accepts "#123|$role"; done

refuses 'no title given'
refuses 'no title given' --task-title ''
refuses "malformed title 'Fix bug'" --task-title 'Fix bug'
refuses "malformed title 'Fix bug'" --title 'Fix bug'
refuses 'malformed title' --task-title '123|fullstack-dev'
refuses 'malformed title' --task-title '#123|qa-sdet|'
refuses "unknown role 'unknown-role'" --task-title '#123|unknown-role'

refuses "malformed title 'Fix bug'" --task task_1 --retry-of ctx_1 --task-title 'Fix bug'
refuses 'no title given' --task task_1
start --task task_1 --retry-of ctx_1
[ "$ec" = 0 ] && grep -q '^orchestration worker-start .*--task task_1 --retry-of ctx_1' "$tmp/orca.log" && ok \
  || bad "a retry of an existing task needs no title (ec=$ec) $(cat "$tmp/err")"

start --title '#123|qa-sdet' --task-title 'Fix bug'
[ "$ec" = 2 ] && grep -q 'title given twice' "$tmp/err" && ok || bad "two titles should exit 2 (ec=$ec) $(cat "$tmp/err")"

# One form rule: both scripts must hold the same regex.
form() { grep -oE '=~ \^#\[0-9\][^ ]+' "$here/../$1" | head -n 1; }
[ -n "$(form worker-startup.sh)" ] && [ "$(form worker-startup.sh)" = "$(form start-remote-worker.sh)" ] && ok \
  || bad "title regex differs: '$(form worker-startup.sh)' and '$(form start-remote-worker.sh)'"

# Strict remote fast-forward (#3097): execute the preflight command against real bare-backed repos.
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/git-identity.sh
. "$here/lib/git-identity.sh"
use_test_git_identity "$tmp"
rem_home="$tmp/rem-home"
rem_bin="$tmp/rem-bin"
mkdir -p "$rem_home" "$rem_bin"
printf '#!/bin/sh\nexit 0\n' >"$rem_bin/claude"
chmod +x "$rem_bin/claude"

mk_bare_repo() { # <workdir> <bare.git>
  git init -q --bare "$2"
  git init -q "$1"
  git -C "$1" checkout -q -b main
  git -C "$1" remote add origin "$2"
  echo init >"$1/README"
  git -C "$1" add README
  git -C "$1" commit -qm init
  git -C "$1" push -q -u origin main
  git --git-dir="$2" symbolic-ref HEAD refs/heads/main
}
advance_bare() { # <bare.git>
  local w
  w=$(mktemp -d)
  git clone -q "$1" "$w"
  git -C "$w" checkout -q -B main origin/main
  echo more >>"$w/README"
  git -C "$w" add README
  git -C "$w" commit -qm advance
  git -C "$w" push -q origin main
  rm -rf "$w"
}
mk_bare_repo "$rem_home/dotfiles" "$tmp/rem-dotfiles.git"
mk_bare_repo "$tmp/rem-target" "$tmp/rem-target.git"
cat >"$tmp/orca-exec" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/orca-exec.log"
case "\$1 \$2" in
  "worktree list") printf '%s\n' '{"result":{"worktrees":[{"path":"/srv/main","isMainWorktree":true}]}}' ;;
  "terminal create")
    cmd=""
    while [ \$# -gt 0 ]; do
      if [ "\$1" = "--command" ]; then cmd=\$2; break; fi
      shift
    done
    set +e
    HOME="$rem_home" AGENT_STATE_DIR="\${EXEC_STATE_DIR:-$rem_home/no-state}" PATH="$rem_bin:$PATH" bash -c "\$cmd" >"$tmp/exec-term.out" 2>&1
    rc=\$?
    set -e
    printf '%s' "\$rc" >"$tmp/exec-term.rc"
    printf '%s\n' '{"result":{"terminal":{"handle":"term_exec"}}}' ;;
  "terminal wait")
    rc=\$(cat "$tmp/exec-term.rc")
    cause=
    if [ -n "\${WAIT_UNKNOWN:-}" ]; then rc=null; cause=',"exitCause":{"kind":"unknown","reason":"host_status_unavailable"}'; fi
    printf '%s\n' "{\"result\":{\"wait\":{\"satisfied\":true,\"status\":\"exited\",\"exitCode\":\$rc\$cause}}}" ;;
  "terminal read")
    python3 -c 'import json,sys; print(json.dumps({"result":{"terminal":{"tail":open(sys.argv[1]).read().splitlines()}}}))' "$tmp/exec-term.out" ;;
  "terminal close"|"orchestration worker-start") printf '%s\n' '{"result":{}}' ;;
  *) exit 99 ;;
esac
EOS
chmod +x "$tmp/orca-exec"

exec_start() { # <repo_env_or_empty> [extra flags...]
  local r=$1; shift
  : >"$tmp/orca-exec.log"
  ec=0
  env REMOTE_REPO="$r" ORCA_CLI_COMMAND="$tmp/orca-exec" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/../start-remote-worker.sh" --on fixture-environment --agent claude --model opus \
    --task-title '#123|fullstack-dev' --worktree path:/srv/fixture --spec 'Fixture task' "$@" \
    >"$tmp/exec.out" 2>"$tmp/exec.err" || ec=$?
}
exec_refused() { # <label> <expected_path> <expected_reason>
  if [ "$ec" = 1 ] && grep -Fq -- "$2" "$tmp/exec.err" && grep -Fq -- "$3" "$tmp/exec.err" \
    && ! grep -Fq 'install-agent-clis.sh' "$tmp/exec.err" \
    && ! grep -q 'orchestration worker-start' "$tmp/orca-exec.log"; then
    ok
  else
    bad "$1: want exit 1 with '$2' and '$3', no install-agent-clis hint, and no dispatch (ec=$ec) err=$(cat "$tmp/exec.err")"
  fi
}

# Clean start fast-forwards both remote ~/dotfiles and target repo.
advance_bare "$tmp/rem-dotfiles.git"
advance_bare "$tmp/rem-target.git"
exec_start "$tmp/rem-target"
if [ "$ec" = 0 ] \
  && [ "$(git -C "$rem_home/dotfiles" rev-parse HEAD)" = "$(git --git-dir="$tmp/rem-dotfiles.git" rev-parse refs/heads/main)" ] \
  && [ "$(git -C "$tmp/rem-target" rev-parse HEAD)" = "$(git --git-dir="$tmp/rem-target.git" rev-parse refs/heads/main)" ]; then
  ok
else
  bad "remote clean start fast-forwards dotfiles and target (ec=$ec) err=$(cat "$tmp/exec.err")"
fi

# Missing ~/dotfiles fails loudly with path and reason.
mv "$rem_home/dotfiles" "$rem_home/dotfiles.bak"
exec_start "$tmp/rem-target"
exec_refused "remote missing dotfiles" "$rem_home/dotfiles" "missing"
mv "$rem_home/dotfiles.bak" "$rem_home/dotfiles"

# Dirty ~/dotfiles rescues tracked diff + untracked file, preserves gitignored file, resets to origin/main, and dispatches (#3153).
printf 'ignored.env\n' >"$rem_home/dotfiles/.gitignore"
git -C "$rem_home/dotfiles" add .gitignore
git -C "$rem_home/dotfiles" commit -qm "add gitignore"
git -C "$rem_home/dotfiles" push -q origin main
advance_bare "$tmp/rem-dotfiles.git"
echo "secret=df" >"$rem_home/dotfiles/ignored.env"
echo "dirty-df-edit" >>"$rem_home/dotfiles/README"
echo "df-scratch" >"$rem_home/dotfiles/untracked.tmp"
srw_today=$(date +%Y-%m-%d)
df_rescue="$rem_home/.local/state/agent-team/agent-state-untracked-$srw_today/dotfiles"
exec_start "$tmp/rem-target"
if [ "$ec" = 0 ] \
  && [ "$(git -C "$rem_home/dotfiles" rev-parse HEAD)" = "$(git --git-dir="$tmp/rem-dotfiles.git" rev-parse refs/heads/main)" ] \
  && [ -z "$(git -C "$rem_home/dotfiles" status --porcelain)" ] \
  && grep -qF "+dirty-df-edit" "$df_rescue/tracked.patch" \
  && [ "$(cat "$df_rescue/untracked/untracked.tmp" 2>/dev/null)" = "df-scratch" ] \
  && [ ! -e "$rem_home/dotfiles/untracked.tmp" ] \
  && [ "$(cat "$rem_home/dotfiles/ignored.env" 2>/dev/null)" = "secret=df" ] \
  && grep -q 'orchestration worker-start' "$tmp/orca-exec.log"; then
  ok
else
  bad "remote dirty dotfiles should rescue, reset to origin/main, preserve gitignored file, and dispatch (ec=$ec) err=$(cat "$tmp/exec.err")"
fi

# Missing target repo (--repo) fails loudly with path and reason.
exec_start "" --repo "path:$tmp/no-such-target"
exec_refused "remote missing target via --repo" "$tmp/no-such-target" "missing"

# Dirty target repo rescues tracked diff + untracked file, preserves gitignored fileServer/ assets, resets to origin/main, and dispatches (#3153).
printf 'fileServer/\n' >"$tmp/rem-target/.gitignore"
git -C "$tmp/rem-target" add .gitignore
git -C "$tmp/rem-target" commit -qm "ignore fileServer"
git -C "$tmp/rem-target" push -q origin main
advance_bare "$tmp/rem-target.git"
mkdir -p "$tmp/rem-target/fileServer/sales"
echo "keep-asset" >"$tmp/rem-target/fileServer/sales/asset.png"
echo "dirty-target-edit" >>"$tmp/rem-target/README"
echo "target-untracked" >"$tmp/rem-target/note.txt"
tgt_rescue="$rem_home/.local/state/agent-team/agent-state-untracked-$srw_today/rem-target"
exec_start "$tmp/rem-target"
if [ "$ec" = 0 ] \
  && [ "$(git -C "$tmp/rem-target" rev-parse HEAD)" = "$(git --git-dir="$tmp/rem-target.git" rev-parse refs/heads/main)" ] \
  && [ -z "$(git -C "$tmp/rem-target" status --porcelain)" ] \
  && grep -qF "+dirty-target-edit" "$tgt_rescue/tracked.patch" \
  && [ "$(cat "$tgt_rescue/untracked/note.txt" 2>/dev/null)" = "target-untracked" ] \
  && [ ! -e "$tmp/rem-target/note.txt" ] \
  && [ ! -e "$tgt_rescue/untracked/fileServer" ] \
  && [ "$(cat "$tmp/rem-target/fileServer/sales/asset.png" 2>/dev/null)" = "keep-asset" ] \
  && grep -q 'orchestration worker-start' "$tmp/orca-exec.log"; then
  ok
else
  bad "remote dirty target should rescue, reset to origin/main, preserve gitignored asset, and dispatch (ec=$ec) err=$(cat "$tmp/exec.err")"
fi

# Negative path: dirty target repo held open by a live process fails closed without losing data.
echo "held-target-edit" >>"$tmp/rem-target/README"
echo "held-note" >"$tmp/rem-target/held.txt"
(cd "$tmp/rem-target" && exec sleep 30) &
srw_holder=$!
srw_lsof=$(command -v lsof || echo /usr/sbin/lsof)
for _ in 1 2 3 4 5 6 7 8 9 10; do
  "$srw_lsof" -w -a -p "$srw_holder" -d cwd -Fn 2>/dev/null | grep -qF "rem-target" && break
  sleep 0.2
done
exec_start "$tmp/rem-target"
kill "$srw_holder" 2>/dev/null || true
wait "$srw_holder" 2>/dev/null || true
exec_refused "remote held-open dirty target" "$tmp/rem-target" "held open"
if grep -qF "held-target-edit" "$tmp/rem-target/README" \
  && [ "$(cat "$tmp/rem-target/held.txt" 2>/dev/null)" = "held-note" ] \
  && [ "$(cat "$tmp/rem-target/fileServer/sales/asset.png" 2>/dev/null)" = "keep-asset" ]; then
  ok
else
  bad "remote held-open dirty target lost data"
fi

# Negative path: dirty target repo fails closed when rescue fails (invalid state path) without losing data.
echo "blocker" >"$tmp/bad-rescue-root"
FLEET_PULL_STATE_DIR="$tmp/bad-rescue-root" exec_start "$tmp/rem-target"
exec_refused "remote dirty target rescue failed" "$tmp/rem-target" "rescue failed"
if grep -qF "held-target-edit" "$tmp/rem-target/README" \
  && [ "$(cat "$tmp/rem-target/held.txt" 2>/dev/null)" = "held-note" ] \
  && [ "$(cat "$tmp/rem-target/fileServer/sales/asset.png" 2>/dev/null)" = "keep-asset" ]; then
  ok
else
  bad "remote dirty target rescue failure lost data"
fi
git -C "$tmp/rem-target" checkout -q -- README
rm -f "$tmp/rem-target/held.txt"

# Negative path: dirty .gitignore addition in target repo keeps pre-reset gitignored local-data/ untouched.
echo "local-data/" >>"$tmp/rem-target/.gitignore"
mkdir -p "$tmp/rem-target/local-data"
echo "keep-local" >"$tmp/rem-target/local-data/item.txt"
exec_start "$tmp/rem-target"
if [ "$ec" = 0 ] && [ "$(cat "$tmp/rem-target/local-data/item.txt" 2>/dev/null)" = "keep-local" ]; then
  ok
else
  bad "remote dirty .gitignore reset deleted local-data/ or failed (ec=$ec) err=$(cat "$tmp/exec.err")"
fi
rm -rf "$tmp/rem-target/local-data"

# Negative path: dirty remote agent-state resets tracked edits while keeping untracked usage-gate-pauses.json intact.
mk_bare_repo "$rem_home/agent-state" "$tmp/rem-state.git"
advance_bare "$tmp/rem-state.git"
echo '{"pauses":[{"provider":"claude"}]}' >"$rem_home/agent-state/usage-gate-pauses.json"
echo "state-edit" >>"$rem_home/agent-state/README"
EXEC_STATE_DIR="$rem_home/agent-state" exec_start "$tmp/rem-target"
if [ "$ec" = 0 ] \
  && [ "$(git -C "$rem_home/agent-state" rev-parse HEAD)" = "$(git --git-dir="$tmp/rem-state.git" rev-parse refs/heads/main)" ] \
  && [ "$(cat "$rem_home/agent-state/usage-gate-pauses.json" 2>/dev/null)" = '{"pauses":[{"provider":"claude"}]}' ]; then
  ok
else
  bad "remote dirty agent-state lost usage-gate-pauses.json or failed (ec=$ec) err=$(cat "$tmp/exec.err")"
fi
rm -rf "$rem_home/agent-state"

# Diverged target repo fails loudly with path and reason.
git -C "$tmp/rem-target" commit -q --allow-empty -m diverge
advance_bare "$tmp/rem-target.git"
exec_start "$tmp/rem-target"
exec_refused "remote diverged target" "$tmp/rem-target" "not fast-forward"
git -C "$tmp/rem-target" reset -q --hard origin/main

# Off-main target repo fails loudly with path and reason.
git -C "$tmp/rem-target" checkout -q -b side
exec_start "$tmp/rem-target"
exec_refused "remote off-main target" "$tmp/rem-target" "not on main"
git -C "$tmp/rem-target" checkout -q main
git -C "$tmp/rem-target" branch -q -D side

# Local REMOTE_REPO differing from the remote checkout path succeeds when the remote worktree resolves via git-common-dir.
rem_wt="$tmp/rem-wt-linked"
git -C "$tmp/rem-target" worktree add -q -b wt-branch "$rem_wt"
advance_bare "$tmp/rem-dotfiles.git"
advance_bare "$tmp/rem-target.git"
: >"$tmp/orca-exec.log"
ec=0
env REMOTE_REPO="/local/nonexistent/project" ORCA_CLI_COMMAND="$tmp/orca-exec" USAGE_GATE_CLI="$tmp/gate.py" \
  bash "$here/../start-remote-worker.sh" --on fixture-environment --agent claude --model opus \
  --task-title '#123|fullstack-dev' --worktree "path:$rem_wt" --spec 'Fixture task' \
  >"$tmp/exec.out" 2>"$tmp/exec.err" || ec=$?
if [ "$ec" = 0 ] \
  && [ "$(git -C "$rem_home/dotfiles" rev-parse HEAD)" = "$(git --git-dir="$tmp/rem-dotfiles.git" rev-parse refs/heads/main)" ] \
  && [ "$(git -C "$tmp/rem-target" rev-parse HEAD)" = "$(git --git-dir="$tmp/rem-target.git" rev-parse refs/heads/main)" ]; then
  ok
else
  bad "remote worktree git-common-dir overrides stale local REMOTE_REPO (ec=$ec) err=$(cat "$tmp/exec.err")"
fi
git -C "$tmp/rem-target" worktree remove --force "$rem_wt"
git -C "$tmp/rem-target" branch -q -D wt-branch

# Missing secondary repo in fleet-pull.json does NOT block a remote start.
mkdir -p "$rem_home/no-state"
printf '{"repos":["%s/missing-secondary"]}\n' "$tmp" >"$rem_home/no-state/fleet-pull.json"
exec_start "$tmp/rem-target"
if [ "$ec" = 0 ] && grep -q 'orchestration worker-start' "$tmp/orca-exec.log"; then
  ok
else
  bad "missing secondary repo in fleet-pull.json must not block remote start (ec=$ec) err=$(cat "$tmp/exec.err")"
fi
rm -f "$rem_home/no-state/fleet-pull.json"

# Paired hosts can report exitCode null with host_status_unavailable (#3145): the sentinel line decides.
dispatched() { grep -q 'orchestration worker-start' "$tmp/orca-exec.log"; }
export WAIT_UNKNOWN=1
exec_start "$tmp/rem-target"
if [ "$ec" = 0 ] && dispatched; then ok; else bad "null exitCode with preflight-ok should dispatch (ec=$ec) err=$(cat "$tmp/exec.err")"; fi
git -C "$tmp/rem-target" checkout -q -b side-unknown
exec_start "$tmp/rem-target"
exec_refused "null exitCode off-main target" "$tmp/rem-target" "not on main"
git -C "$tmp/rem-target" checkout -q main
git -C "$tmp/rem-target" branch -q -D side-unknown
unset WAIT_UNKNOWN

# Canned terminal tails: only a whole sentinel line counts, and an error sentinel beats ok.
cat >"$tmp/orca-tail" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/orca-exec.log"
case "\$1 \$2" in
  "terminal create")
    while [ \$# -gt 1 ]; do
      [ "\$1" != --command ] || printf '%s\n' "\$2" >"$tmp/command"
      shift
    done
    printf '%s\n' '{"result":{"terminal":{"handle":"term_tail"}}}' ;;
  "terminal wait") printf '%s\n' '{"result":{"wait":{"satisfied":true,"status":"exited","exitCode":null,"exitCause":{"kind":"unknown","reason":"host_status_unavailable"}}}}' ;;
  "terminal read")
    python3 -c 'import json,os,sys
lines = open(sys.argv[1]).read().splitlines() + os.environ.get("TAIL", "").splitlines()
print(json.dumps({"result":{"terminal":{"tail":lines}}}))' "$tmp/command" ;;
  "terminal close"|"orchestration worker-start") printf '%s\n' '{"result":{}}' ;;
  *) exit 99 ;;
esac
EOS
chmod +x "$tmp/orca-tail"
tail_case() { # <label> <want_ec> <text in stderr> <tail lines after the echoed command>
  : >"$tmp/orca-exec.log"
  ec=0
  env TAIL="$4" ORCA_CLI_COMMAND="$tmp/orca-tail" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/../start-remote-worker.sh" --on fixture-environment --agent claude --model opus \
    --task-title '#123|fullstack-dev' --worktree path:/srv/fixture --spec 'Fixture task' \
    >"$tmp/exec.out" 2>"$tmp/exec.err" || ec=$?
  if [ "$ec" = "$2" ] && grep -Fq -- "$3" "$tmp/exec.err" && ! dispatched; then
    ok
  else
    bad "$1: want exit $2 naming '$3' and no dispatch (ec=$ec) err=$(cat "$tmp/exec.err")"
  fi
}
sr='start-remote-worker: preflight-'
tail_case 'no sentinel, only the echoed command' 1 'preflight unconfirmed' ''
tail_case 'sentinel inside a longer line' 1 'preflight unconfirmed' "echo ${sr}ok"
tail_case 'busy sentinel' 4 'pull lock busy' "${sr}busy"
tail_case 'cli-missing sentinel' 1 'required CLI claude missing' "${sr}cli-missing"
tail_case 'error sentinel beats ok' 1 'repo check failed' "${sr}ok
${sr}repo-fail"

# A path that several workspaces share is ambiguous as a selector (#3145): take one that occurs once.
cat >"$tmp/orca-dup" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/orca.log"
case "\$1 \$2" in
  "worktree list") cat "$tmp/worktrees.json" ;;
  "terminal create") printf '%s\n' '{"result":{"terminal":{"handle":"term_dup"}}}' ;;
  "terminal wait") printf '%s\n' '{"result":{"wait":{"satisfied":true,"status":"exited","exitCode":0}}}' ;;
  *) printf '%s\n' '{"result":{}}' ;;
esac
EOS
chmod +x "$tmp/orca-dup"
selects() { # <label> <want selector> <worktrees array>
  printf '{"result":{"worktrees":%s}}\n' "$3" >"$tmp/worktrees.json"
  : >"$tmp/orca.log"
  ec=0
  ORCA_CLI_COMMAND="$tmp/orca-dup" USAGE_GATE_CLI="$tmp/gate.py" \
    bash "$here/../start-remote-worker.sh" --on fixture-environment --agent claude \
    --task-title '#123|fullstack-dev' --worktree new-top-level --spec 'Fixture task' >"$tmp/out" 2>"$tmp/err" || ec=$?
  if [ "$ec" = 0 ] && grep -Fq -- "--worktree $2 --command" "$tmp/orca.log"; then
    ok
  else
    bad "$1: want preflight worktree $2 (ec=$ec) $(grep -m1 '^terminal create ' "$tmp/orca.log") $(cat "$tmp/err")"
  fi
}
selects 'duplicate paths skipped' path:/home/u/projects/app '[
  {"id":"r1::/home/u","worktreeId":null,"path":"/home/u","isMainWorktree":true},
  {"id":"r1::/home/u::workspace:w","worktreeId":null,"path":"/home/u","isMainWorktree":false},
  {"id":"r2::/home/u/projects/app","worktreeId":null,"path":"/home/u/projects/app","isMainWorktree":true}]'
selects 'only duplicate paths: use the id' 'id:r1::/home/u' '[
  {"id":"r1::/home/u","path":"/home/u","isMainWorktree":true},
  {"id":"r1::/home/u::workspace:w","path":"/home/u","isMainWorktree":false}]'

echo "start-remote-worker: $pass passed, $fail failed"
[ "$fail" = 0 ]
