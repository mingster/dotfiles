# Shared setup for ship.test.sh and its -verdicts and -generated-copies parts (#2900).
# Source it after setting here (the script dir). It builds the merge fixture, enters its repo, and sets so_dir (issue
# fixtures), ok, bad, pass, fail, green_checks and the PR helpers. A part ends by removing so_dir and printing the counts.
# shellcheck shell=bash
# shellcheck disable=SC1091
. "$here/tests/lib/merge-fixture.sh"

mf_setup
trap mf_teardown EXIT
cd "$MF_REPO" || exit 1
# ship.sh checks the PR text for private names and fails without a pattern file.
printf 'xyzzynomatch\nzzprivproj\n' >"$MF_DIR/names.pattern"
export NO_PROJECT_NAMES_FILE="$MF_DIR/names.pattern"

# ship.sh calls Orca only to list worktrees and set the board status after a merge: the stub logs every call and exits ORCA_FAKE_RC (default 0).
# `worktree list` answers from $MF_DIR/orca-list when that file exists (the board lookup by path).
printf '#!/usr/bin/env bash\necho "$*" >> "%s/orca-called"\ncase "$*" in "worktree list"*) cat "%s/orca-list" 2>/dev/null; exit 0 ;; esac\nexit "${ORCA_FAKE_RC:-0}"\n' "$MF_DIR" "$MF_DIR" > "$MF_DIR/fake-orca"
chmod +x "$MF_DIR/fake-orca"
export ORCA_CLI_COMMAND="$MF_DIR/fake-orca"

# session-sync must not add its offline notice to ship output: the switch skips it even when the
# dotfiles checkout cannot fetch (#1325).
mkdir -p "$MF_DIR/dotfiles-offline"
git -C "$MF_DIR/dotfiles-offline" init -q -b main
git -C "$MF_DIR/dotfiles-offline" remote add origin "$MF_DIR/no-such-remote.git"
export DOTFILES_DIR="$MF_DIR/dotfiles-offline" DOTFILES_FRESH_DONE=1

# #2142: ship.sh reads a linked issue with `gh issue view`; the fixture gh has none, so a wrapper answers from $SO_DIR/issue-<n>.txt.
so_dir=$(mktemp -d); mkdir -p "$so_dir/bin"
cat > "$so_dir/bin/gh" <<'EOS'
#!/usr/bin/env bash
if [ "${1:-}" = issue ] && [ "${2:-}" = view ]; then
  f="$SO_DIR/issue-$3.txt"
  # #2259: --json labels answers from issue-<n>.labels (one name per line); a readable issue with no such file has none.
  # #2525: --json labels,body answers one JSON object from issue-<n>.labels and issue-<n>.txt.
  case " $* " in *" labels,body "*)
    [ -f "$f" ] || { echo "gh: Could not resolve to an issue" >&2; exit 1; }
    jq -n --rawfile b "$f" --arg l "$(cat "$SO_DIR/issue-$3.labels" 2>/dev/null)" \
      '{body: $b, labels: [$l | split("\n")[] | select(length > 0) | {name: .}]}'; exit 0 ;;
  esac
  case " $* " in *" labels "*)
    [ -f "$f" ] || { echo "gh: Could not resolve to an issue" >&2; exit 1; }
    [ ! -f "$SO_DIR/issue-$3.labels" ] || cat "$SO_DIR/issue-$3.labels"; exit 0 ;;
  esac
  [ -f "$f" ] || { echo "gh: Could not resolve to an issue" >&2; exit 1; }
  cat "$f"; exit 0
fi
exec "$REAL_FAKE_GH" "$@"
EOS
chmod +x "$so_dir/bin/gh"
export SO_DIR="$so_dir" REAL_FAKE_GH="$MF_BIN/gh"
printf '%s\n' "$so_dir" > "$MF_GH_DIR/so-dir"
PATH="$so_dir/bin:$PATH"
echo 'no secops line' > "$so_dir/issue-4242.txt"
pass=0 fail=0
ok() { echo "ok   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1: $2"; fail=$((fail + 1)); }

set_checks() { # <pr> <json array>
  local f="$MF_GH_DIR/pr-$1.json"
  jq --argjson c "$2" '.statusCheckRollup = $c' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

green_checks='[{"name":"script-tests","status":"COMPLETED","conclusion":"SUCCESS"},{"name":"shellcheck","status":"COMPLETED","conclusion":"SUCCESS"}]'

post_verdict() { # <pr> <result> <head> [verifier] [author] [agent/model, default claude/opus; "none" omits it]
  local n=$1 res=$2 h=$3 v=${4:-ctx_verifier} a=${5:-ctx_author} am=${6:-claude/opus} suffix=""
  [ "$am" = none ] || suffix=" agent=${am%%/*} model=${am#*/}"
  gh pr comment "$n" --repo example/repo --body "Verdict: $res head=$h verifier=$v author=$a$suffix" >/dev/null
}

# The builder's own record on the PR: one body line. The head argument is unused (the old Self-review gate is gone).
mf_self_review() { # <pr> <head> [agent/model, default cursor/grok-4.7-high]
  local pr_n=$1 am=${3:-cursor/grok-4.7-high} f block
  f="$MF_GH_DIR/pr-${pr_n}.json"
  block=$(printf 'Builder: agent=%s model=%s\n\n## Self-check\n$ bash script/checks-local.sh\nexit 0' "${am%%/*}" "${am#*/}")
  jq --arg l "$block" '.body = ((.body // "") + "\n\n" + $l + "\n")' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

run_ship() { # <args...>
  SHIP_OUT=$(bash "$here/ship.sh" "$@" 2>&1)
  SHIP_RC=$?
}

# A project repo with a feat-gen sync PR 200, a fixture dotfiles checkout in fx, and vf to run --verdict-from on it.
ship_generated_copies_setup() {
  # ship.sh renders templates from origin/main, so the fixture syncs from origin/main too: a branch that edits a template must not fail here.
  repo_root="$MF_DIR/main-tree"; mkdir -p "$repo_root"
  git -C "$here/.." archive origin/main | tar -x -C "$repo_root"
  # agent-team.sh syncs every file it lists, so a template file this branch adds (and origin/main lacks) is overlaid as is.
  while IFS= read -r added; do
    mkdir -p "$repo_root/$(dirname "$added")"; cp "$here/../$added" "$repo_root/$added"
  done < <(git -C "$here/.." diff --diff-filter=A --name-only origin/main HEAD -- templates/agent-team)
  fx="$MF_DIR/dot"; mkdir -p "$fx/script" "$fx/.agents/skills"
  cp "$here/ship.sh" "$here/check-project-names.sh" "$here/check-commit-trailers.sh" "$here/usage-gate.py" "$here/pr-body-gate.py" "$here/agent-team.sh" "$here/check-skill-collisions.sh" "$here/check-skill-refs.sh" "$here/apply-local-overlay.py" "$here/ship.config.example.json" "$fx/script/"
  cp -R "$here/lib" "$fx/script/lib"; cp -R "$repo_root/templates" "$fx/templates"
  cp -R "$repo_root/.agents/skills/setup-matt-pocock-skills" "$fx/.agents/skills/setup-matt-pocock-skills"
  # check-skill-refs.sh looks each /skill the generated AGENTS.md names up under $fx; stub SKILL.md files stand in (git drops empty dirs, and the pinned check reads the commit) for the vendored skills.
  for d in "$repo_root"/.agents/skills/*/; do mkdir -p "$fx/.agents/skills/$(basename "$d")"; : > "$fx/.agents/skills/$(basename "$d")/SKILL.md"; done
  # #2039: `check --pinned` takes about 5 s and most cases below hand it the same tree, so the real check runs
  # once per distinct input (checked tree plus fixture refs) and its exit code and output are replayed.
  mv "$fx/script/agent-team.sh" "$fx/script/agent-team.real.sh"
  mkdir -p "$MF_DIR/check-cache"
  cat > "$fx/script/agent-team.sh" <<EOS
#!/usr/bin/env bash
real="\$(dirname "\$0")/agent-team.real.sh"
[ "\${1:-} \${2:-} \$#" = "check --pinned 3" ] || exec bash "\$real" "\$@"
key=\$({ "$MF_REAL_GIT" -C "$fx" rev-parse HEAD refs/remotes/origin/main
  cd "\$3" && find . -name .git -prune -o -print | LC_ALL=C sort | while IFS= read -r f; do
    if [ -L "\$f" ]; then echo "l \$f \$(readlink "\$f")"
    elif [ -f "\$f" ]; then x=-; [ -x "\$f" ] && x=x; echo "f\$x \$f \$(cksum < "\$f")"
    else echo "d \$f"; fi
  done; } | cksum | tr ' ' -)
hit="$MF_DIR/check-cache/\$key"
if [ ! -f "\$hit.rc" ]; then bash "\$real" "\$@" >"\$hit.out" 2>&1; echo \$? >"\$hit.rc"; fi
cat "\$hit.out"
exit "\$(cat "\$hit.rc")"
EOS
  "$MF_REAL_GIT" -C "$fx" init -q -b main && "$MF_REAL_GIT" -C "$fx" add . && "$MF_REAL_GIT" -C "$fx" commit -qm fx
  "$MF_REAL_GIT" -C "$fx" update-ref refs/remotes/origin/main HEAD
  g() { "$MF_REAL_GIT" -C "$MF_REPO" "$@"; }
  g fetch -q origin; g checkout -q -B main origin/main
  DOTFILES="$repo_root" bash "$here/agent-team.sh" project "$MF_REPO" --project-name acme >/dev/null 2>&1
  echo "# old" > "$MF_REPO/docs/agents/team.md"; echo "# old" >> "$MF_REPO/bin/changelog-compile.sh"
  echo "# old" >> "$MF_REPO/bin/check-commit-trailers.sh"; echo "# old" >> "$MF_REPO/.githooks/commit-msg"
  g add -A && g commit -qm seed-base && g push -q origin main && g fetch -q origin
  base_sha=$(g rev-parse HEAD)
  g checkout -q -B feat-gen
  DOTFILES="$repo_root" bash "$here/agent-team.sh" sync "$MF_REPO" --project-name acme >/dev/null 2>&1
  g add -A && g commit -qm sync && g push -q -f origin feat-gen
  gen_head=$(g rev-parse HEAD)
  gen_files=$(g diff --name-only "$base_sha" "$gen_head" | jq -Rsc 'split("\n")[:-1]')
  mkpr() { # <n> <head> <files json> <body>
    jq -n --argjson n "$1" --arg h "$2" --arg base "$base_sha" --argjson fl "$3" --arg body "$4" \
      '{number:$n,state:"OPEN",baseRefName:"main",headRefName:"feat-gen",headRefOid:$h,baseRefOid:$base,changedFiles:($fl|length),body:$body,
        files:($fl|map({path:., filename:.})),comments:[],closingIssuesReferences:[],mergeable:"MERGEABLE",mergeCommit:null,statusCheckRollup:[]}' > "$MF_GH_DIR/pr-$1.json"
  }
  mkpr 200 "$gen_head" "$gen_files" "Body"; set_checks 200 "$green_checks"
  DH=dddddddddddddddddddddddddddddddddddddd99
  GOOD="Verdict: PASS head=$DH verifier=ctx_verify author=ctx_author agent=claude model=opus"
  BADF="Verdict: FAIL head=$DH verifier=ctx_verify author=ctx_author agent=claude model=opus"
  src() { # <state> <json comments> [builder line]
    local default=$'Builder: agent=cursor model=grok-4.7-high\n\n## Self-check\n$ bash script/checks-local.sh\nexit 0'
    jq -n --arg st "$1" --arg h "$DH" --argjson c "$2" --arg b "${3:-$default}" \
      '{number:9,state:$st,headRefName:"src",headRefOid:$h,baseRefOid:$h,body:$b,comments:$c,files:[],changedFiles:0,mergeable:"MERGEABLE",mergeCommit:null}' > "$MF_GH_DIR/pr-9.json"
  }
  one() { jq -nc --arg b "$1" '[{body:$b}]'; }
  vf() { # <label> <expect rc> <text> [repo]
    local lbl=$1 want=$2 text=$3 r=${4:-example/repo} saved_dry=1
    : > "$MF_GH_LOG"
    SHIP_OUT=$(bash "$fx/script/ship.sh" --repo "$r" --pr 200 --verdict-from d/dotfiles#9 --dry-run 2>&1); SHIP_RC=$?
    if { [ "$want" = 0 ] && [ "$SHIP_RC" -eq 0 ]; } || { [ "$want" != 0 ] && [ "$SHIP_RC" -ne 0 ]; }; then
      if grep -Fq -- "$text" <<<"$SHIP_OUT"; then ok "$lbl"; else bad "$lbl" "missing [$text] in: $SHIP_OUT"; fi
    else bad "$lbl" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  }
}
