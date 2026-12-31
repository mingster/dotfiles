#!/usr/bin/env bash
# agent-team.sh: Single entrypoint for machine and project Agent Team setup, migration, sync, and drift check.
#
# Usage:
#   ~/dotfiles/script/agent-team.sh machine [--dry-run]
#   ~/dotfiles/script/agent-team.sh project [<dir>] [--project-name <name>] [--dry-run] [--labels]
#   ~/dotfiles/script/agent-team.sh sync    [<dir>] [--project-name <name>] [--dry-run] [--labels]
#   ~/dotfiles/script/agent-team.sh check   [--pinned] [<dir> ...]
#   ~/dotfiles/script/agent-team.sh all     [<dir>] [--project-name <name>] [--dry-run] [--labels]
set -euo pipefail

export DOTFILES="${DOTFILES:-$(cd "$(dirname "$0")/.." && pwd)}"
TEMPLATE_DIR="$DOTFILES/templates/agent-team"
SEEDS_DIR="$DOTFILES/.agents/skills/setup-matt-pocock-skills"
# shellcheck disable=SC1091
. "$(cd "$(dirname "$0")" && pwd)/lib/dotfiles-source.sh"

SHARED_BINS=(
  env-peek.py
  state-of-play.sh
)

usage() {
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

die() {
  echo "agent-team: $*" >&2
  exit "${2:-1}"
}

require_templates() {
  [ -d "$TEMPLATE_DIR" ] || die "templates directory not found: $TEMPLATE_DIR" 1
  [ -d "$SEEDS_DIR" ] || die "seeds directory not found: $SEEDS_DIR" 1
}

backup_path() {
  local dest=$1
  local backup suffix=0
  [ -e "$dest" ] || [ -L "$dest" ] || return 0
  backup="$dest.bak.$(date +%Y%m%dT%H%M%S)"
  while [ -e "$backup" ] || [ -L "$backup" ]; do
    suffix=$((suffix + 1))
    backup="$dest.bak.$(date +%Y%m%dT%H%M%S).$suffix"
  done
  mv "$dest" "$backup"
  echo "agent-team: backed up $dest to $backup"
}

link_one() {
  local src=$1 dst=$2 dry=$3 abs
  case "$src" in
    /*) abs=$src ;;
    *) abs="$(dirname "$dst")/$src" ;;
  esac
  # Already right: same text, or a link that resolves to the same file or directory.
  if [ -L "$dst" ] && { [ "$(readlink "$dst")" = "$src" ] || [ "$dst" -ef "$abs" ]; }; then
    return 0
  fi
  if [ "$dry" -eq 1 ]; then
    if [ -e "$dst" ] && [ ! -L "$dst" ]; then
      echo "would back up $dst, then link $dst -> $src"
    else
      echo "would link $dst -> $src"
    fi
    return 0
  fi
  if [ -L "$dst" ]; then
    rm "$dst"
  else
    # A real file or directory is the user's: move it aside, never delete it.
    backup_path "$dst"
  fi
  ln -s "$src" "$dst"
  echo "linked $dst -> $src"
}

# User level files have no project name, so a copy replaces {{PROJECT_NAME}} with "this project".
render_user_level() {
  sed -e 's/the {{PROJECT_NAME}}/this project/g' -e 's/{{PROJECT_NAME}}/this project/g' "$1"
}

render_one() {
  local src=$1 dst=$2 dry=$3 tmp
  tmp=$(mktemp) || return 1
  render_user_level "$src" >"$tmp"
  if [ ! -L "$dst" ] && [ -f "$dst" ] && cmp -s "$tmp" "$dst"; then
    rm -f "$tmp"
    return 0
  fi
  if [ "$dry" -eq 1 ]; then
    rm -f "$tmp"
    echo "would write $dst (rendered from $src)"
    return 0
  fi
  if [ -L "$dst" ]; then
    rm "$dst"
  else
    backup_path "$dst"
  fi
  cat "$tmp" >"$dst"
  rm -f "$tmp"
  echo "wrote $dst (rendered from $src)"
}

ensure_dir() {
  local dir=$1 dry=$2
  [ -d "$dir" ] && return 0
  if [ "$dry" -eq 1 ]; then
    echo "would create dir $dir"
  else
    mkdir -p "$dir"
  fi
}

merge_machine_settings() {
  local tpl=$1 dst=$2 dry=$3
  if [ ! -f "$dst" ]; then
    if [ "$dry" -eq 1 ]; then
      if [ -L "$dst" ]; then
        echo "would back up $dst, then write $dst"
      else
        echo "would write $dst"
      fi
    else
      # A dangling link: keep the link (and where it pointed) aside, never write through it (#797).
      [ ! -L "$dst" ] || backup_path "$dst"
      python3 - "$tpl" "$dst" <<'PY'
import json, re, sys
tpl_path, dst_path = sys.argv[1], sys.argv[2]
with open(tpl_path) as f:
    tpl = json.load(f)
for event, groups in tpl.get("hooks", {}).items():
    for g in groups:
        for h in g.get("hooks", []):
            if "command" in h:
                h["command"] = re.sub(
                    r"\$CLAUDE_PROJECT_DIR/\.claude/(hooks|bin)/",
                    r"$HOME/.claude/\1/",
                    h["command"],
                )
with open(dst_path, "w") as f:
    json.dump(tpl, f, indent=2)
    f.write("\n")
PY
      echo "wrote $dst"
    fi
    return 0
  fi

  python3 - "$tpl" "$dst" "$dry" <<'PY'
import json, os, re, sys

tpl_path, dst_path, dry = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(tpl_path) as f:
    tpl = json.load(f)
try:
    with open(dst_path) as f:
        cur = json.load(f)
except Exception as exc:
    sys.stderr.write(f"error: {dst_path} is not valid JSON: {exc}\n")
    sys.exit(1)
if not isinstance(cur, dict):
    sys.stderr.write(f"error: {dst_path} root must be a JSON object\n")
    sys.exit(1)

orig = json.dumps(cur, sort_keys=True)


def rewrite_cmd(cmd):
    return re.sub(
        r"\$CLAUDE_PROJECT_DIR/\.claude/(hooks|bin)/",
        r"$HOME/.claude/\1/",
        cmd,
    )


perms = cur.setdefault("permissions", {})
tpl_perms = tpl.get("permissions", {})
if "defaultMode" in tpl_perms:
    perms["defaultMode"] = tpl_perms["defaultMode"]
for key in ("allow", "deny", "ask"):
    existing = list(perms.get(key, []))
    for item in tpl_perms.get(key, []):
        if item not in existing:
            existing.append(item)
    if existing or key in perms:
        perms[key] = existing

hooks = cur.setdefault("hooks", {})
for event, groups in tpl.get("hooks", {}).items():
    cur_groups = list(hooks.get(event, []))
    seen = set()
    for g in cur_groups:
        m = g.get("matcher", "")
        for h in g.get("hooks", []):
            seen.add((m, h.get("command", "")))
    for g in groups:
        m = g.get("matcher", "")
        new_hooks = []
        for h in g.get("hooks", []):
            nh = dict(h)
            if "command" in nh:
                nh["command"] = rewrite_cmd(nh["command"])
            key = (m, nh.get("command", ""))
            if key not in seen:
                seen.add(key)
                new_hooks.append(nh)
        if new_hooks:
            entry = {"hooks": new_hooks}
            if "matcher" in g:
                entry["matcher"] = m
            cur_groups.append(entry)
    hooks[event] = cur_groups

if json.dumps(cur, sort_keys=True) == orig:
    sys.exit(0)
if dry:
    print(f"would back up and merge {dst_path}")
    sys.exit(0)
# Keep a copy of the user's file before the first change.
import shutil, time
stamp = time.strftime("%Y%m%dT%H%M%S")
backup, n = f"{dst_path}.bak.{stamp}", 0
while os.path.lexists(backup):
    n += 1
    backup = f"{dst_path}.bak.{stamp}.{n}"
shutil.copy2(dst_path, backup)
print(f"agent-team: backed up {dst_path} to {backup}")
tmp_path = f"{dst_path}.tmp.{os.getpid()}"
with open(tmp_path, "w", encoding="utf-8") as f:
    json.dump(cur, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.replace(tmp_path, dst_path)
print(f"merged {dst_path}")
PY
}

cmd_machine() {
  local dry=0
  for arg in "$@"; do
    case "$arg" in
      --dry-run) dry=1 ;;
      -h|--help) usage 0 ;;
      *) die "unknown machine option: $arg" 2 ;;
    esac
  done
  require_main_dotfiles agent-team "$DOTFILES"
  require_templates

  ensure_skill_link() {
    local src=$1 s=$2
    local agents_dst="$HOME/.agents/skills/$s"
    local claude_dst="$HOME/.claude/skills/$s"
    local claude_rel="../../.agents/skills/$s"
    if [ "$dry" -eq 1 ]; then
      if [ ! -L "$agents_dst" ] && [ -e "$agents_dst" ]; then
        return 0
      fi
      echo "would link $agents_dst -> $src"
      echo "would link $claude_dst -> $claude_rel"
      return 0
    fi
  if [ -e "$agents_dst" ] && [ ! -L "$agents_dst" ]; then
      return 0
    fi
    link_one "$src" "$agents_dst" "$dry"
    ensure_dir "$HOME/.claude/skills" "$dry"
    link_one "$claude_rel" "$claude_dst" "$dry"
  }

  if [ "$dry" -eq 0 ]; then
    bash "$DOTFILES/script/setup-agent-skills.sh"
  fi

  for d in "$DOTFILES/.agents/skills"/*/; do
    [ -d "$d" ] || continue
    ensure_skill_link "${d%/}" "$(basename "$d")"
  done
  for d in "$TEMPLATE_DIR/.agents/skills"/*/; do
    [ -d "$d" ] || continue
    s=$(basename "$d")
    if [ -d "$DOTFILES/.agents/skills/$s" ]; then
      die "skill collision between Tier 1 and Tier 2 in dotfiles: $s" 1
    fi
    ensure_skill_link "${d%/}" "$s"
  done

  if [ "$dry" -eq 0 ] && [ -e "$HOME/.cursor/skills" ]; then
    if [ -d "$HOME/.claude/skills" ] && [ -d "$HOME/.cursor/skills" ]; then
      _c=$(cd "$HOME/.claude/skills" && pwd -P) || _c=
      _u=$(cd "$HOME/.cursor/skills" && pwd -P) || _u=
      if [ -n "$_c" ] && [ "$_c" = "$_u" ]; then
        rm -rf "$HOME/.cursor/skills"
        echo "agent-team: removed duplicate ${HOME}/.cursor/skills (same tree as ~/.claude/skills)"
      fi
    fi
    if [ -d "$HOME/.cursor/skills" ]; then
      dup_only=1
      for link in "$HOME/.cursor/skills"/*; do
        [ -e "$link" ] || [ -L "$link" ] || continue
        base=$(basename "$link")
        if [ ! -L "$HOME/.claude/skills/$base" ]; then
          dup_only=0
          break
        fi
        if [ ! -L "$link" ]; then
          dup_only=0
          break
        fi
        _claude_skill=$(cd "$HOME/.claude/skills/$base" 2>/dev/null && pwd -P) || _claude_skill=
        _cursor_skill=$(cd "$link" 2>/dev/null && pwd -P) || _cursor_skill=
        if [ -z "$_claude_skill" ] || [ "$_claude_skill" != "$_cursor_skill" ]; then
          dup_only=0
          break
        fi
      done
      if [ "$dup_only" -eq 1 ] && [ -n "$(ls -A "$HOME/.cursor/skills" 2>/dev/null || true)" ]; then
        rm -rf "$HOME/.cursor/skills"
        echo "agent-team: removed ${HOME}/.cursor/skills (duplicate symlinks of ~/.claude/skills)"
      fi
    fi
  fi

  ensure_dir "$HOME/.claude/agents" "$dry"
  ensure_dir "$HOME/.claude/hooks" "$dry"
  ensure_dir "$HOME/.claude/bin" "$dry"

  local f name
  for f in "$TEMPLATE_DIR/.claude/agents/"*.md; do
    [ -f "$f" ] || continue
    render_one "$f" "$HOME/.claude/agents/$(basename "$f")" "$dry"
  done

  for name in guard-bash.py strikes.py rule-checks.py worker-budget.py owner-decisions-stop.py session-start.md; do
    [ -f "$TEMPLATE_DIR/.claude/hooks/$name" ] || continue
    if [ "$name" = session-start.md ]; then
      render_one "$TEMPLATE_DIR/.claude/hooks/$name" "$HOME/.claude/hooks/$name" "$dry"
    else
      link_one "$TEMPLATE_DIR/.claude/hooks/$name" "$HOME/.claude/hooks/$name" "$dry"
    fi
  done

  for name in "${SHARED_BINS[@]}"; do
    [ -f "$TEMPLATE_DIR/.claude/bin/$name" ] || continue
    link_one "$TEMPLATE_DIR/.claude/bin/$name" "$HOME/.claude/bin/$name" "$dry"
  done

  if [ -f "$TEMPLATE_DIR/.claude/model-routing.md" ]; then
    link_one "$TEMPLATE_DIR/.claude/model-routing.md" "$HOME/.claude/model-routing.md" "$dry"
  fi

  merge_machine_settings "$TEMPLATE_DIR/.claude/settings.json" "$HOME/.claude/settings.json" "$dry"
  seed_grok_hosts "$dry"
  migrate_legacy_muggle_walks "$dry"
  install_main_checkout_pre_commit_guards "$dry"
}

write_main_pre_commit_hook() { # <chain_mode: local|main-hooks> <dst>
  local mode=$1 dst=$2
  cat >"$dst" <<'HOOK'
#!/usr/bin/env bash
# agent-team-main-checkout-pre-commit-guard (#3156)
# Installed by agent-team.sh machine to keep fleet main checkouts clean.
# Linked worktrees pass through; owner maintenance or weekly-update.sh may set ALLOW_MAIN_COMMIT=1.
set -euo pipefail
git_dir=$(git rev-parse --git-dir 2>/dev/null || true)
common_dir=$(git rev-parse --git-common-dir 2>/dev/null || true)
if [ -n "$git_dir" ] && [ -n "$common_dir" ]; then
  git_dir=$(cd "$git_dir" 2>/dev/null && pwd -P || printf '%s' "$git_dir")
  common_dir=$(cd "$common_dir" 2>/dev/null && pwd -P || printf '%s' "$common_dir")
  if [ "$git_dir" = "$common_dir" ]; then
    worker_role=$(printf '%s' "${WORKER_ROLE:-}" | tr '[:upper:]' '[:lower:]')
    if [ -n "${ORCA_DISPATCH_ID:-}" ] || { [ -n "$worker_role" ] && [ "$worker_role" != coordinator ]; }; then
      echo "pre-commit: refused: direct commit in main checkout is blocked for workers (use a linked worktree)" >&2
      exit 1
    fi
    if [ "${ALLOW_MAIN_COMMIT:-0}" != 1 ]; then
      echo "pre-commit: refused: direct commit in main checkout is blocked (use a linked worktree, or set ALLOW_MAIN_COMMIT=1 for owner maintenance)" >&2
      exit 1
    fi
  fi
fi
HOOK
  if [ "$mode" = main-hooks ]; then
    cat >>"$dst" <<'CHAIN'
prior_file="$(cd "$(dirname "$0")" && pwd)/prior"
if [ -f "$prior_file" ]; then
  prior=$(cat "$prior_file")
  if [ -n "$prior" ] && [ -x "$prior/pre-commit" ]; then
    exec "$prior/pre-commit" "$@"
  fi
fi
CHAIN
  else
    cat >>"$dst" <<'CHAIN'
local_hook="$(cd "$(dirname "$0")" && pwd)/pre-commit.local"
if [ -x "$local_hook" ]; then
  exec "$local_hook" "$@"
fi
CHAIN
  fi
}

install_one_main_pre_commit() { # <repo_dir> <dry>
  local raw=$1 dry=$2 repo_real git_dir hooks_dir hook_path tmp_hook configured_hooks main_hooks_dir prior_dir
  local state_dir state_real home_state_real changed=0 shim_name shim_path tmp_shim h
  [ -d "$raw/.git" ] && [ ! -L "$raw/.git" ] || return 0
  repo_real=$(cd -P "$raw" 2>/dev/null && pwd -P) || return 0
  state_dir=${AGENT_STATE_DIR:-$HOME/agent-state}
  state_real=$(cd -P "$state_dir" 2>/dev/null && pwd -P || printf '%s' "${state_dir%/}")
  home_state_real=$(cd -P "$HOME/agent-state" 2>/dev/null && pwd -P || printf '%s' "$HOME/agent-state")
  if [ "$repo_real" = "$state_real" ] || [ "$repo_real" = "$home_state_real" ] || [ "$(basename "$repo_real")" = agent-state ]; then
    return 0
  fi

  git_dir="$repo_real/.git"
  hooks_dir="$git_dir/hooks"
  hook_path="$hooks_dir/pre-commit"
  tmp_hook=$(mktemp) || return 1
  write_main_pre_commit_hook local "$tmp_hook"

  if [ ! -f "$hook_path" ] || [ -L "$hook_path" ] || ! [ -x "$hook_path" ] || ! cmp -s "$tmp_hook" "$hook_path"; then
    changed=1
    if [ "$dry" -eq 0 ]; then
      mkdir -p "$hooks_dir"
      if { [ -e "$hook_path" ] || [ -L "$hook_path" ]; } && ! grep -q '# agent-team-main-checkout-pre-commit-guard' "$hook_path" 2>/dev/null; then
        if [ ! -e "$hooks_dir/pre-commit.local" ] && [ ! -L "$hooks_dir/pre-commit.local" ]; then
          mv "$hook_path" "$hooks_dir/pre-commit.local"
        else
          backup_path "$hook_path"
        fi
      elif [ -L "$hook_path" ]; then
        rm -f "$hook_path"
      fi
      cat "$tmp_hook" >"$hook_path"
      chmod +x "$hook_path"
    fi
  fi
  rm -f "$tmp_hook"

  configured_hooks=$(git -C "$repo_real" config --get core.hooksPath 2>/dev/null || true)
  if [ -n "$configured_hooks" ]; then
    main_hooks_dir="$git_dir/main-hooks"
    if [ "$configured_hooks" = "$main_hooks_dir" ] && [ -f "$main_hooks_dir/prior" ]; then
      prior_dir=$(cat "$main_hooks_dir/prior")
    else
      prior_dir=${configured_hooks/#\~/$HOME}
      case "$prior_dir" in
        /*) ;;
        *) prior_dir="$repo_real/$prior_dir" ;;
      esac
      if [ -d "$prior_dir" ]; then
        prior_dir=$(cd -P "$prior_dir" 2>/dev/null && pwd -P || printf '%s' "$prior_dir")
      fi
    fi

    tmp_hook=$(mktemp) || return 1
    write_main_pre_commit_hook main-hooks "$tmp_hook"
    local wt_hooks
    wt_hooks=$(git -C "$repo_real" config --worktree --get core.hooksPath 2>/dev/null || true)
    if [ "$wt_hooks" != "$main_hooks_dir" ] || [ ! -f "$main_hooks_dir/pre-commit" ] \
      || ! [ -x "$main_hooks_dir/pre-commit" ] || ! cmp -s "$tmp_hook" "$main_hooks_dir/pre-commit" \
      || [ ! -f "$main_hooks_dir/prior" ] || [ "$(cat "$main_hooks_dir/prior" 2>/dev/null || true)" != "$prior_dir" ]; then
      changed=1
      if [ "$dry" -eq 0 ]; then
        mkdir -p "$main_hooks_dir"
        printf '%s\n' "$prior_dir" >"$main_hooks_dir/prior"
        cat "$tmp_hook" >"$main_hooks_dir/pre-commit"
        chmod +x "$main_hooks_dir/pre-commit"
        for shim_name in commit-msg pre-push prepare-commit-msg post-commit post-checkout post-merge; do
          shim_path="$main_hooks_dir/$shim_name"
          tmp_shim=$(mktemp) || continue
          cat >"$tmp_shim" <<SHIM
#!/usr/bin/env bash
prior_file="\$(cd "\$(dirname "\$0")" && pwd)/prior"
if [ -f "\$prior_file" ]; then
  prior=\$(cat "\$prior_file")
  if [ -n "\$prior" ] && [ -x "\$prior/$shim_name" ]; then
    exec "\$prior/$shim_name" "\$@"
  fi
fi
SHIM
          if [ ! -f "$shim_path" ] || ! [ -x "$shim_path" ] || ! cmp -s "$tmp_shim" "$shim_path"; then
            cat "$tmp_shim" >"$shim_path"
            chmod +x "$shim_path"
          fi
          rm -f "$tmp_shim"
        done
        if [ -d "$prior_dir" ]; then
          for h in "$prior_dir"/*; do
            [ -f "$h" ] && [ -x "$h" ] || continue
            shim_name=$(basename "$h")
            [ "$shim_name" != pre-commit ] || continue
            shim_path="$main_hooks_dir/$shim_name"
            [ -x "$shim_path" ] && continue
            cat >"$shim_path" <<SHIM
#!/usr/bin/env bash
prior_file="\$(cd "\$(dirname "\$0")" && pwd)/prior"
if [ -f "\$prior_file" ]; then
  prior=\$(cat "\$prior_file")
  if [ -n "\$prior" ] && [ -x "\$prior/$shim_name" ]; then
    exec "\$prior/$shim_name" "\$@"
  fi
fi
SHIM
            chmod +x "$shim_path"
          done
        fi
        git -C "$repo_real" config extensions.worktreeConfig true
        git -C "$repo_real" config --worktree core.hooksPath "$main_hooks_dir"
      fi
    fi
    rm -f "$tmp_hook"
  fi

  if [ "$changed" -eq 1 ]; then
    if [ "$dry" -eq 1 ]; then
      echo "would install main-checkout pre-commit guard in $repo_real"
    else
      echo "agent-team: installed main-checkout pre-commit guard in $repo_real"
    fi
  fi
}

install_main_checkout_pre_commit_guards() { # <dry>
  local dry=$1 state=${AGENT_STATE_DIR:-$HOME/agent-state} cfg r exp real
  local -a candidates=() seen=()
  local cfgs=()
  if [ -n "${FLEET_PULL_CONFIG:-}" ]; then
    cfgs=("$FLEET_PULL_CONFIG")
  else
    cfgs=(
      "$state/fleet-pull.json"
      "$state/fleet-config.json"
      "$HOME/.claude/state/fleet-pull.config.json"
      "$HOME/agent-state/fleet-pull.json"
      "$HOME/agent-state/fleet-config.json"
    )
    if ! test_home && [ -f "$DOTFILES/script/fleet-pull.config.json" ]; then
      cfgs+=("$DOTFILES/script/fleet-pull.config.json")
    fi
  fi
  if command -v jq >/dev/null 2>&1; then
    for cfg in "${cfgs[@]}"; do
      [ -n "$cfg" ] && [ -f "$cfg" ] || continue
      while IFS= read -r r; do
        [ -n "$r" ] && candidates+=("$r")
      done < <(jq -r '(.repos // [])[]' "$cfg" 2>/dev/null || true)
    done
  fi
  if [ -d "$HOME/dotfiles/.git" ]; then
    candidates+=("$HOME/dotfiles")
  fi
  if ! test_home && [ -d "$DOTFILES/.git" ]; then
    candidates+=("$DOTFILES")
  fi
  for r in "${candidates[@]+"${candidates[@]}"}"; do
    exp=${r/#\~/$HOME}
    [ -d "$exp/.git" ] && [ ! -L "$exp/.git" ] || continue
    real=$(cd -P "$exp" 2>/dev/null && pwd -P) || continue
    local already=0 s
    for s in "${seen[@]+"${seen[@]}"}"; do
      if [ "$s" = "$real" ]; then already=1; break; fi
    done
    [ "$already" -eq 0 ] || continue
    seen+=("$real")
    install_one_main_pre_commit "$real" "$dry"
  done
}

# Create fixed muggle walk slots under ~/.cache/agent-team/walks/ and perform a one-time
# move of legacy ~/muggle/ and ~/.claude/state/muggle-scratch/ into walks/archive/ (#3154).
migrate_legacy_muggle_walks() { # <dry>
  local dry=$1 scratch_root walks_root archive_dir pair legacy label dest stamp suffix
  scratch_root=${AGENT_SCRATCH_ROOT:-$HOME/.cache/agent-team}
  scratch_root=${scratch_root%/}
  walks_root="$scratch_root/walks"
  archive_dir="$walks_root/archive"

  if [ -L "$walks_root" ] || [ -L "$archive_dir" ]; then
    echo "agent-team: skipping muggle walk layout setup (symlink at $walks_root or $archive_dir)" >&2
    return 0
  fi

  ensure_dir "$walks_root/slot-1" "$dry"
  ensure_dir "$walks_root/slot-2" "$dry"
  ensure_dir "$archive_dir" "$dry"

  stamp=$(date +%Y%m%dT%H%M%S)
  for pair in "$HOME/muggle:legacy-muggle" "$HOME/.claude/state/muggle-scratch:legacy-muggle-scratch"; do
    legacy=${pair%%:*}
    label=${pair#*:}
    if [ ! -e "$legacy" ] && [ ! -L "$legacy" ]; then
      continue
    fi
    if [ -L "$legacy" ]; then
      echo "agent-team: skipping symlinked legacy muggle path $legacy" >&2
      continue
    fi
    dest="$archive_dir/$label"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
      dest="$archive_dir/${label}-${stamp}"
      suffix=0
      while [ -e "$dest" ] || [ -L "$dest" ]; do
        suffix=$((suffix + 1))
        dest="$archive_dir/${label}-${stamp}-${suffix}"
      done
    fi
    if [ "$dry" -eq 1 ]; then
      echo "would move legacy muggle scratch $legacy -> $dest"
    else
      mkdir -p "$archive_dir"
      mv -- "$legacy" "$dest"
      echo "agent-team: moved legacy muggle scratch $legacy -> $dest"
    fi
  done
}

# Seed an empty grok_hosts key in the fleet config so worker-startup's grok host check has a list to read (#1324).
# Touches only an existing file with no grok_hosts key; never creates one and never changes a key already set.
seed_grok_hosts() { # <dry>
  local state=${AGENT_STATE_DIR:-$HOME/agent-state} cfg tmp_cfg
  command -v jq >/dev/null 2>&1 || return 0
  for cfg in "${FLEET_PULL_CONFIG:-}" "$state/fleet-pull.json" "$state/fleet-config.json"; do
    [ -n "$cfg" ] && [ -f "$cfg" ] || continue
    jq -e 'type == "object" and (has("hosts") or has("repos")) and (has("grok_hosts") | not)' "$cfg" >/dev/null 2>&1 || continue
    if [ "$1" -eq 1 ]; then
      echo "would add grok_hosts to $cfg"
      return 0
    fi
    tmp_cfg=$(mktemp "${TMPDIR:-/tmp}/grok-hosts.XXXXXX") || return 0
    if jq '. + {grok_hosts: []}' "$cfg" >"$tmp_cfg"; then
      cat "$tmp_cfg" >"$cfg"
      echo "agent-team: added grok_hosts to $cfg (list the hosts that have the grok CLI)"
    fi
    rm -f "$tmp_cfg"
    return 0
  done
}

validate_target_dir() {
  local raw=$1
  [ -d "$raw" ] || die "target directory does not exist: $raw" 2
  local target root dotfiles_real home_real
  target=$(cd "$raw" && pwd -P)
  dotfiles_real=$(cd "$DOTFILES" && pwd -P)
  home_real=$(cd "$HOME" && pwd -P)
  if [ "$target" = "$home_real" ]; then
    die "refusing home as target: $raw" 2
  fi
  case "$target" in
    "$dotfiles_real"|"$dotfiles_real"/*)
      die "refusing dotfiles repo or subdirectory as target: $raw" 2
      ;;
  esac
  git -C "$target" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $raw" 2
  root=$(git -C "$target" rev-parse --show-toplevel 2>/dev/null) || die "not a git repository: $raw" 2
  root=$(cd "$root" && pwd -P)
  if [ "$target" != "$root" ]; then
    die "target must be a git repository root (not a subdirectory): $raw" 2
  fi
  printf '%s\n' "$target"
}

check_safe_paths() {
  local target=$1
  local rel path cur resolved
  local managed_paths=(
    AGENTS.md
    CLAUDE.md
    .gitignore
    .claude
    .claude/agents
    .claude/hooks
    .claude/hooks/guard-config.json
    .claude/bin
    .claude/skills
    .claude/settings.json
    .claude/settings.project.json
    .claude/model-routing.md
    .claude/agent-team-pin
    .orca
    .orca/presets.project.json
    .cursor
    .cursor/skills
    .cursor/changelog-hook.json
    .agents
    .agents/skills
    docs
    docs/agents
    docs/agents/issue-tracker.md
    docs/agents/triage-labels.md
    docs/agents/domain.md
    docs/agents/team.md
    docs/agents/team-facts.md
    docs/agents/deploy-facts.md
    docs/agents/elon-dispatch.md
    docs/agents/release-manager-work.md
    docs/agents/fleet-watch.md
    bin
    bin/changelog-compile.sh
    bin/changelog-compile.test.sh
    bin/check-commit-trailers.sh
    .githooks
    .githooks/commit-msg
    changelog.d
    changelog.d/README.md
  )
  for rel in "${managed_paths[@]}"; do
    path="$target/$rel"
    if [ -L "$path" ]; then
      die "refused symlinked managed destination $rel" 2
    fi
    cur="$path"
    while [ ! -e "$cur" ] && [ "$cur" != "$target" ]; do
      cur=$(dirname "$cur")
    done
    if [ -d "$cur" ]; then
      resolved=$(cd "$cur" && pwd -P)
    else
      resolved=$(cd "$(dirname "$cur")" && pwd -P)/$(basename "$cur")
    fi
    case "$resolved" in
      "$target"|"$target"/*) ;;
      *) die "managed destination $rel resolves outside $target ($resolved)" 2 ;;
    esac
  done
}

detect_project_name() {
  local target=$1 explicit=${2:-}
  if [ -n "$explicit" ]; then
    printf '%s\n' "$explicit"
    return 0
  fi
  if [ -f "$target/docs/agents/team-facts.md" ]; then
    local h
    # shellcheck disable=SC2016
    h=$(sed -n 's/^\* `team \([^`]*\)`\..*/\1/p' "$target/docs/agents/team-facts.md" | head -n 1)
    if [ -n "$h" ] && [ "$h" != "{{PROJECT_NAME}}" ]; then
      printf '%s\n' "$h"
      return 0
    fi
  fi
  if [ -f "$target/.claude/agent-team-project-name" ]; then
    local n
    n=$(head -n 1 "$target/.claude/agent-team-project-name" | tr -d '\r\n')
    if [ -n "$n" ]; then
      printf '%s\n' "$n"
      return 0
    fi
  fi
  if [ -f "$target/AGENTS.md" ]; then
    local a
    a=$(sed -n '1s/^# //p' "$target/AGENTS.md")
    if [ -n "$a" ]; then
      printf '%s\n' "$a"
      return 0
    fi
  fi
  basename "$target"
}

detect_tracker() {
  local repo=$1 url
  url=$(git -C "$repo" remote get-url origin 2>/dev/null || true)
  case "$url" in
    *github.com*) echo github ;;
    *gitlab*)     echo gitlab ;;
    *)            echo local ;;
  esac
}

github_slug() {
  local repo=$1 url
  url=$(git -C "$repo" remote get-url origin 2>/dev/null || true)
  echo "$url" | sed -E 's#^.*github\.com[:/]##; s#\.git$##'
}

create_github_labels() {
  local target=$1 dry=$2
  local tracker slug name color desc
  tracker=$(detect_tracker "$target")
  if [ "$tracker" != "github" ]; then
    echo "agent-team: $target is $tracker, skipping --labels"
    return 0
  fi
  slug=$(github_slug "$target")
  [ -n "$slug" ] || { echo "agent-team: cannot parse github slug for $target" >&2; return 1; }
  while IFS='|' read -r name color desc; do
    [ -n "$name" ] || continue
    if [ "$dry" -eq 1 ]; then
      echo "would create label $name ($color) on $slug"
    else
      gh label create --repo "$slug" "$name" --color "$color" --description "$desc" --force >/dev/null
      echo "label $name on $slug"
    fi
  done < <(python3 "$(dirname "${BASH_SOURCE[0]}")/issue-labels-migrate.py" --print-labels)
}

# Python helper that performs:
#   mode="project": extraction, removal, seeding, settings compilation, and template sync (or dry-run report)
#   mode="check":   read-only verification of all drift rules
run_project_engine() {
  local mode=$1 target=$2 project_name=$3 dry=$4
  AGENT_TEAM_SYNC=1 python3 - "$mode" "$target" "$project_name" "$dry" "$DOTFILES" "$TEMPLATE_DIR" "$SEEDS_DIR" <<'PY'
import ast
import fnmatch
import hashlib
import json
import os
import re
import shutil
import subprocess
import stat
import sys
import time

mode, target, project_name, dry_str, dotfiles, template_dir, seeds_dir = sys.argv[1:8]
dry = int(dry_str)

CANONICAL_ROLES = [
    "elon.md",
    "architect-pm.md",
    "fullstack-dev.md",
    "qa-sdet.md",
    "secops-finops.md",
    "release-manager.md",
    "sales-marketing.md",
    "ux-uat.md",
    "support-csm.md",
    "muggle.md",
]

SHARED_HOOKS = [
    "guard-bash.py",
    "strikes.py",
    "rule-checks.py",
    "worker-budget.py",
    "owner-decisions-stop.py",
    "session-start.md",
    "production-hosts.txt",
]

SHARED_BINS = [
    "env-peek.py",
    "state-of-play.sh",
]

TIER2_SKILLS = sorted(
    {
        "ceo",
        "deploy",
        "elon",
        "poteto-mode",
        "team-audit",
    }
    | (
        set(os.listdir(os.path.join(template_dir, ".agents", "skills")))
        if os.path.isdir(os.path.join(template_dir, ".agents", "skills"))
        else set()
    )
)

TEMPLATE_SYNC_FILES = [
    ".claude/model-routing.md",
    "docs/agents/team.md",
    "docs/agents/elon-dispatch.md",
    "docs/agents/release-manager-work.md",
    "docs/agents/fleet-watch.md",
    "bin/changelog-compile.sh",
    "bin/changelog-compile.test.sh",
    "bin/check-commit-trailers.sh",
    ".githooks/commit-msg",
    "changelog.d/README.md",
]

GITIGNORE_ENTRIES = [
    "active_run.md",
    ".claude/state/",
    ".claude/release-reports/",
]

PROTECTED_HOOK_SCRIPTS = {
    "guard-bash.py",
    "strikes.py",
    "rule-checks.py",
    "worker-budget.py",
    "owner-decisions-stop.py",
    "session-start.md",
    "production-hosts.txt",
    "env-peek.py",
    "state-of-play.sh",
    "usage-gate-hook.py",
}

DEFAULT_SECRETS_DIR_PATTERN = (
    r"(?:^|[/\s='\"<(])secrets(?:/|$|[\s'\"\)])"
)
GUARD_DEFAULT_PROMOTE = {
    "deploy-stage.sh": {
        "free_stages": ["local", "staging", "status"],
        "component": 1,
        "sha": 2,
    }
}

GUARD_DEFAULTS = {
    "production_hosts": [],
    "backstop_hosts": [],
    "stage_branches": [],
    "promote_scripts": GUARD_DEFAULT_PROMOTE,
    "rollback_scripts": ["rollback-production.sh"],
    "apply_scripts": [
        "apply-production-sql.sh",
        "set-production-secret.sh",
        "run-production-data-step.sh",
    ],
    "schema_override": "SCHEMA_APPROVED",
    "approval_namespace": "",
    "approval_file": "",
    "blocked_scripts": [],
    "secrets_dir": DEFAULT_SECRETS_DIR_PATTERN,
    "sign_in_script": "",
    "secrets_stdin_ok": [],
    "worktree_env_allow": [".env.example", ".env.sample", ".env.template"],
    "host_deploy_commands": {},
    "remote_read_only": [],
}

GUARD_CONST_MAP = {
    "PRODUCTION_HOSTS": "production_hosts",
    "STAGE_BRANCHES": "stage_branches",
    "STAGE_BRANCH_COMPONENTS": "stage_branch_components",
    "PRODUCTION_BRANCHES": "production_branches",
    "PROMOTE_RULES": "promote_rules",
    "PROMOTE_SCRIPTS": "promote_scripts",
    "ROLLBACK_SCRIPTS": "rollback_scripts",
    "APPLY_SCRIPTS": "apply_scripts",
    "SCHEMA_OVERRIDE": "schema_override",
    "APPROVAL_NAMESPACE": "approval_namespace",
    "APPROVAL_FILE": "approval_file",
    "APPROVAL_FILE_OVERRIDE": "approval_file",
    "BLOCKED_SCRIPTS": "blocked_scripts",
    "SECRETS_DIR": "secrets_dir",
    "SIGN_IN_SCRIPT": "sign_in_script",
    "SECRETS_STDIN_OK": "secrets_stdin_ok",
    "WORKTREE_ENV_ALLOW": "worktree_env_allow",
    "HOST_DEPLOY_COMMANDS": "host_deploy_commands",
    "REMOTE_READ_ONLY": "remote_read_only",
}

MANAGED_AGENTS_SECTIONS = (
    "Token budget",
    "Compact instructions",
    "Owner context commands",
)

GENERATED_SKILL_STAMP = (
    "Generated from dotfiles templates/agent-team/.agents/skills/"
)


def json_equal(a, b):
    return json.dumps(a, sort_keys=True) == json.dumps(b, sort_keys=True)


class CommandNameSet(list):
    """Union of literal command name sets. Merged onto the shared read only defaults, not a regex replacement."""


def command_names(val):
    # A list of single token strings (a command name may be "["). A regex pattern has whitespace.
    if isinstance(val, list) and val and all(
        isinstance(item, str) and item.strip() and not any(ch.isspace() for ch in item) for item in val
    ):
        return val
    if isinstance(val, list) and not val:
        return val
    return None


def eval_guard_ast(node, errors, ctx, env=None):
    # Literal values, plus what project guards build them from: names bound earlier at module level
    # (env), f-strings over those names, list comprehensions, re.compile, os.path.join,
    # os.path.expanduser("~") (stays "~" so the config does not pin the migrating machine's HOME),
    # an empty set() call, and a | union of literal command name sets.
    env = env or {}
    if isinstance(node, ast.Constant):
        return node.value
    if isinstance(node, (ast.List, ast.Tuple)):
        return [eval_guard_ast(elt, errors, ctx, env) for elt in node.elts]
    if isinstance(node, ast.Set):
        return [eval_guard_ast(elt, errors, ctx, env) for elt in node.elts]
    if isinstance(node, ast.Dict):
        out = {}
        for k_node, v_node in zip(node.keys, node.values):
            key = eval_guard_ast(k_node, errors, ctx, env) if k_node is not None else None
            if not isinstance(key, str):
                errors.append(f"non-string dict key in {ctx}")
                return None
            val = eval_guard_ast(v_node, errors, ctx, env)
            out[key] = val
        return out
    if isinstance(node, ast.JoinedStr):
        parts = []
        for v in node.values:
            if isinstance(v, ast.Constant) and isinstance(v.value, str):
                parts.append(v.value)
            elif isinstance(v, ast.FormattedValue) and v.conversion == -1 and v.format_spec is None:
                val = eval_guard_ast(v.value, errors, ctx, env)
                if not isinstance(val, (str, int)) or isinstance(val, bool):
                    errors.append(f"f-string field in {ctx} is not a string")
                    return None
                parts.append(str(val))
            else:
                errors.append(f"unsupported f-string field in {ctx}")
                return None
        return "".join(parts)
    if isinstance(node, ast.ListComp):
        gens = node.generators
        if len(gens) != 1 or gens[0].ifs or gens[0].is_async or not isinstance(gens[0].target, ast.Name):
            errors.append(f"unsupported comprehension in {ctx}")
            return None
        items = eval_guard_ast(gens[0].iter, errors, ctx, env)
        if not isinstance(items, list):
            errors.append(f"comprehension in {ctx} does not loop over a literal list")
            return None
        return [eval_guard_ast(node.elt, errors, ctx, {**env, gens[0].target.id: item}) for item in items]
    if isinstance(node, ast.Call):
        func = ast.unparse(node.func)
        if node.keywords or any(isinstance(a, ast.Starred) for a in node.args):
            errors.append(f"unsupported call in {ctx}")
            return None
        # The template compiles secrets_dir with IGNORECASE itself, so that flag adds nothing to migrate (#1896).
        if (ctx.split(" ")[0] == "SECRETS_DIR" and func == "re.compile" and len(node.args) == 2
                and ast.unparse(node.args[1]) in ("re.IGNORECASE", "re.I")):
            node = ast.Call(func=node.func, args=node.args[:1], keywords=[])
        args = [eval_guard_ast(a, errors, ctx, env) for a in node.args]
        if func == "set" and not args:
            return []
        if func == "list" and len(args) == 1 and isinstance(args[0], list):
            return list(args[0])
        if func == "re.compile" and args:
            if isinstance(args[0], str):
                return args[0]
            errors.append(f"re.compile pattern in {ctx} is not a string literal")
            return None
        if func == "os.path.join" and args and all(isinstance(a, str) for a in args):
            return os.path.join(*args)
        if func == "os.path.expanduser" and args == ["~"]:
            return "~"
        errors.append(f"unsupported call in {ctx}")
        return None
    if isinstance(node, ast.Name):
        if node.id == "True":
            return True
        if node.id == "False":
            return False
        if node.id == "None":
            return None
        if node.id in env:
            return env[node.id]
        errors.append(f"unsupported name {node.id} in {ctx}")
        return None
    if isinstance(node, ast.UnaryOp) and isinstance(node.op, ast.USub) and isinstance(node.operand, ast.Constant):
        return -node.operand.value
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.BitOr):
        left = command_names(eval_guard_ast(node.left, errors, ctx, env))
        right = command_names(eval_guard_ast(node.right, errors, ctx, env))
        if left is None or right is None or errors:
            errors.append(f"unsupported expression in {ctx}")
            return None
        return CommandNameSet([*left, *right])
    errors.append(f"unsupported expression in {ctx}")
    return None


def bind_guard_names(node, env):
    # Track module-level names for eval_guard_ast. A name whose value cannot be evaluated is dropped,
    # so a guard constant built from it still fails closed.
    if isinstance(node, ast.Assign):
        targets, value = node.targets, node.value
    elif isinstance(node, ast.AnnAssign) and node.value is not None:
        targets, value = [node.target], node.value
    else:
        return
    for t in targets:
        if isinstance(t, ast.Name):
            pairs = [(t.id, value)]
        elif isinstance(t, ast.Tuple) and all(isinstance(e, ast.Name) for e in t.elts):
            if isinstance(value, ast.Tuple) and len(value.elts) == len(t.elts):
                pairs = [(e.id, v) for e, v in zip(t.elts, value.elts)]
            else:
                pairs = [(e.id, None) for e in t.elts]
        else:
            continue
        for name, v_node in pairs:
            errs = []
            val = eval_guard_ast(v_node, errs, name, env) if v_node is not None else None
            if v_node is None or errs:
                env.pop(name, None)
            else:
                env[name] = val


def normalize_promote_rule_entry(script, rule):
    base = os.path.basename(str(script))
    if isinstance(rule, dict):
        raw_free = rule.get("free_stages")
        if isinstance(raw_free, (list, tuple, set)):
            free = sorted(str(s) for s in raw_free)
        else:
            free = []
        return base, {
            "free_stages": free,
            "component": rule.get("component"),
            "sha": rule.get("sha", 0),
        }
    return base, {"free_stages": [], "component": None, "sha": 0}


def merge_promote_scripts(extracted_parts, errors):
    promote_dict = {}
    promote_list = []
    for part in extracted_parts:
        if part is None:
            continue
        if isinstance(part, dict):
            for name, rule in part.items():
                if isinstance(rule, dict) or rule is None:
                    base, norm = normalize_promote_rule_entry(name, rule or {})
                    promote_dict[base] = norm
                elif isinstance(rule, (list, tuple)) and len(rule) >= 3:
                    promote_list.append(str(rule[0]))
                else:
                    errors.append(f"unsupported PROMOTE_RULES entry for {name!r}")
                    return None
        elif isinstance(part, (list, tuple, set)):
            for item in part:
                if isinstance(item, str) and item.strip():
                    promote_list.append(item.strip())
                elif isinstance(item, (list, tuple)) and len(item) >= 1:
                    promote_list.append(str(item[0]))
                elif isinstance(item, dict):
                    for name, rule in item.items():
                        base, norm = normalize_promote_rule_entry(name, rule)
                        promote_dict[base] = norm
                else:
                    errors.append(f"unsupported promote_scripts list item {item!r}")
                    return None
        else:
            errors.append(f"unsupported promote_scripts value {part!r}")
            return None
    for script in promote_list:
        base = os.path.basename(script)
        promote_dict.setdefault(
            base, {"free_stages": [], "component": None, "sha": 0}
        )
    if not promote_dict:
        return None
    if json_equal(promote_dict, GUARD_DEFAULTS["promote_scripts"]):
        return None
    return promote_dict


def normalize_stage_branches(stage_list, comp_map, errors):
    branches = []
    if stage_list is not None:
        if isinstance(stage_list, dict):
            for br, comp in stage_list.items():
                if not isinstance(br, str):
                    errors.append("stage branch names must be strings")
                    return None
                branches.append(br.strip())
                if isinstance(comp, str) and comp.strip():
                    comp_map[br.strip()] = comp.strip()
        elif isinstance(stage_list, (list, tuple, set)):
            branches = [str(b).strip() for b in stage_list if str(b).strip()]
        else:
            errors.append(f"unsupported STAGE_BRANCHES type {type(stage_list).__name__}")
            return None
    if comp_map:
        out = {}
        for br in branches:
            out[br] = comp_map.get(br, br)
        for br, comp in comp_map.items():
            if br not in out:
                out[br] = comp
        if not json_equal(out, {}):
            return out
    if branches and not json_equal(branches, GUARD_DEFAULTS["stage_branches"]):
        return branches
    return None


def normalize_guard_value(key, raw, errors, ctx):
    if raw is None:
        return None
    if key == "promote_rules":
        return raw
    if key == "promote_scripts":
        return raw
    if key in ("production_hosts", "backstop_hosts", "rollback_scripts", "apply_scripts", "blocked_scripts"):
        if isinstance(raw, (set, tuple, list)):
            lst = sorted({str(x) for x in raw if str(x).strip()})
        else:
            errors.append(f"{ctx}: expected list/set, got {type(raw).__name__}")
            return None
        if not lst or json_equal(lst, GUARD_DEFAULTS.get(key, [])):
            return None
        return lst
    if key in ("stage_branches", "production_branches"):
        return normalize_stage_branches(raw, {}, errors)
    if key == "stage_branch_components":
        if isinstance(raw, dict):
            return normalize_stage_branches(None, {str(k): str(v) for k, v in raw.items()}, errors)
        if isinstance(raw, (list, tuple)):
            return None
        errors.append(f"{ctx}: STAGE_BRANCH_COMPONENTS must be a dict")
        return None
    if key == "secrets_dir":
        if isinstance(raw, str):
            if raw == DEFAULT_SECRETS_DIR_PATTERN or raw == GUARD_DEFAULTS["secrets_dir"]:
                return None
            if re.fullmatch(r"[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)+", raw):
                return raw
            extra = re.search(r"\\\.([A-Za-z0-9._-]+)", raw)
            if extra:
                return f".{extra.group(1)}"
            alt = re.search(r"(?:^|[/\s='\"<(])([A-Za-z0-9._-]+)(?:/|$)", raw)
            if alt and alt.group(1) != "secrets":
                return alt.group(1)
            errors.append(f"{ctx}: could not derive secrets_dir from SECRETS_DIR pattern")
            return None
        errors.append(f"{ctx}: SECRETS_DIR must be a re.compile pattern string")
        return None
    if key == "secrets_stdin_ok":
        if isinstance(raw, list):
            patterns = [str(p) for p in raw if isinstance(p, str) and p.strip()]
        else:
            errors.append(f"{ctx}: SECRETS_STDIN_OK must be a list")
            return None
        if not patterns:
            return None
        return patterns
    if key == "host_deploy_commands":
        if isinstance(raw, list) and not raw:
            return None
        if not isinstance(raw, dict) or not all(
            isinstance(cmds, list) and all(isinstance(c, str) and c.strip() for c in cmds)
            for cmds in raw.values()
        ):
            errors.append(f"{ctx}: HOST_DEPLOY_COMMANDS must map each ssh target to a list of strings")
            return None
        return {host.strip(): list(cmds) for host, cmds in raw.items() if host.strip() and cmds} or None
    if key == "remote_read_only":
        if not isinstance(raw, list) or not all(isinstance(p, str) and p.strip() for p in raw):
            errors.append(f"{ctx}: REMOTE_READ_ONLY must be a list of patterns")
            return None
        for p in raw:
            try:
                re.compile(p)
            except re.error as exc:
                errors.append(f"{ctx}: REMOTE_READ_ONLY pattern {p!r} is not a valid regex ({exc})")
                return None
        return raw or None
    if key == "remote_read_only_commands":
        names = command_names(raw if isinstance(raw, list) else None)
        if names is None:
            errors.append(f"{ctx}: remote read only commands must be a list of single token names")
            return None
        out = []
        seen = set()
        for name in names:
            token = name.strip()
            if token not in seen:
                seen.add(token)
                out.append(token)
        return out or None
    if key == "worktree_env_allow":
        if isinstance(raw, (list, tuple, set)):
            lst = [str(x) for x in raw if str(x).strip()]
        else:
            errors.append(f"{ctx}: WORKTREE_ENV_ALLOW expected list")
            return None
        if json_equal(lst, GUARD_DEFAULTS["worktree_env_allow"]):
            return None
        return lst
    if key in ("schema_override", "approval_namespace", "approval_file", "sign_in_script"):
        if not isinstance(raw, str):
            errors.append(f"{ctx}: expected string")
            return None
        if not raw.strip() or raw == GUARD_DEFAULTS.get(key, ""):
            return None
        return raw
    return raw


def compact_hook_cmd(cmd):
    if not isinstance(cmd, str):
        return False
    if "Context was compacted" in cmd:
        return True
    if re.search(r"\becho\b.*\bcompact", cmd, re.I):
        return True
    return False


def read_text(path):
    with open(path, "r", encoding="utf-8") as f:
        return f.read()


def template_sync_body(rel):
    src = os.path.join(template_dir, rel)
    # Owner adds templates/agent-team/docs/agents/fleet-watch.md. Until that copy
    # exists, sync and check leave projects alone instead of failing every run.
    if rel == "docs/agents/fleet-watch.md" and not os.path.isfile(src):
        return None
    return read_text(src).replace("{{PROJECT_NAME}}", project_name)


def write_text(rel, content, executable=False):
    full = os.path.join(target, rel)
    existed = os.path.exists(full)
    if existed and not os.path.islink(full):
        try:
            old = read_text(full)
        except Exception:
            old = None
        if old == content:
            if executable:
                st = os.stat(full).st_mode
                if not (st & stat.S_IXUSR):
                    if dry:
                        print(f"would chmod +x {rel}")
                    else:
                        os.chmod(full, st | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
            return False
    if dry:
        action = "would update" if existed else "would write"
        print(f"{action} {rel}")
        return True
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, "w", encoding="utf-8") as f:
        f.write(content)
    if executable:
        st = os.stat(full).st_mode
        os.chmod(full, st | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    print(f"{'updated' if existed else 'wrote'} {rel}")
    return True


def detect_tracker_py():
    import subprocess
    res = subprocess.run(
        ["git", "-C", target, "remote", "get-url", "origin"],
        capture_output=True,
        text=True,
    )
    url = (res.stdout or "").strip()
    if "github.com" in url:
        return "github"
    if "gitlab" in url:
        return "gitlab"
    return "local"


def template_guard_config():
    path = os.path.join(template_dir, ".claude", "hooks", "guard-config.json")
    if not os.path.isfile(path):
        return {}
    loaded = json.loads(read_text(path))
    if not isinstance(loaded, dict):
        sys.stderr.write("agent-team: template guard-config.json root must be a JSON object\n")
        sys.exit(1)
    return loaded


def merge_fill(base, overlay):
    """Keep every base key and list entry. Add overlay values that are absent."""
    if isinstance(base, dict) and isinstance(overlay, dict):
        merged = dict(base)
        for key, value in overlay.items():
            if key in merged:
                merged[key] = merge_fill(merged[key], value)
            else:
                merged[key] = value
        return merged
    if isinstance(base, list) and isinstance(overlay, list):
        merged = list(base)
        for item in overlay:
            if item not in merged:
                merged.append(item)
        return merged
    return base


def extract_guard_config():
    guard_rel = ".claude/hooks/guard-config.json"
    guard_cfg_path = os.path.join(target, guard_rel)
    existing = {}
    config_loaded = False
    if os.path.isfile(guard_cfg_path):
        try:
            loaded = json.loads(read_text(guard_cfg_path))
        except json.JSONDecodeError as exc:
            sys.stderr.write(
                f"agent-team: {guard_rel} is not valid JSON: {exc}; left it unchanged\n"
            )
            sys.exit(1)
        except Exception as exc:
            sys.stderr.write(
                f"agent-team: {guard_rel} could not be read: {exc}; left it unchanged\n"
            )
            sys.exit(1)
        if not isinstance(loaded, dict):
            sys.stderr.write(
                f"agent-team: {guard_rel} root must be a JSON object; left it unchanged\n"
            )
            sys.exit(1)
        existing = loaded
        config_loaded = True

    extracted = {}
    raw_assigns = {}
    errors = []
    guard_py = os.path.join(target, ".claude/hooks/guard-bash.py")
    tpl_guard_py = os.path.join(template_dir, ".claude/hooks/guard-bash.py")

    if os.path.isfile(guard_py) and not os.path.islink(guard_py):
        src = read_text(guard_py)
        tpl_src = read_text(tpl_guard_py) if os.path.isfile(tpl_guard_py) else ""
        if src != tpl_src:
            try:
                tree = ast.parse(src)
                env = {}
                for node in tree.body:
                    names = []
                    val_node = None
                    if isinstance(node, ast.Assign):
                        names = [t.id for t in node.targets if isinstance(t, ast.Name)]
                        val_node = node.value
                    elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name):
                        names = [node.target.id]
                        val_node = node.value
                    for cname in names if val_node is not None else []:
                        if cname not in GUARD_CONST_MAP:
                            continue
                        ctx = f"{cname} in .claude/hooks/guard-bash.py"
                        val = eval_guard_ast(val_node, errors, ctx, env)
                        if errors:
                            break
                        key = GUARD_CONST_MAP[cname]
                        if cname == "REMOTE_READ_ONLY" and isinstance(val, CommandNameSet):
                            key = "remote_read_only_commands"
                            val = list(val)
                        raw_assigns.setdefault(key, []).append(val)
                    bind_guard_names(node, env)
                    if isinstance(node, ast.FunctionDef) and node.name == "names_production_host":
                        # Old project guards add hosts such as the artifact store to the backstop here,
                        # outside the config block: a set, list or tuple of host strings.
                        extra = [e.value for n in ast.walk(node) if isinstance(n, (ast.Set, ast.List, ast.Tuple))
                                 for e in n.elts if isinstance(e, ast.Constant) and isinstance(e.value, str)]
                        if extra:
                            raw_assigns.setdefault("backstop_hosts", []).append(extra)
                if errors:
                    for err in errors:
                        sys.stderr.write(f"agent-team: guard config: {err}\n")
                    sys.stderr.write(
                        "agent-team: refusing migration; kept .claude/hooks/guard-bash.py\n"
                    )
                    sys.exit(1)
            except SyntaxError as exc:
                sys.stderr.write(f"agent-team: guard-bash.py syntax error: {exc}\n")
                sys.stderr.write(
                    "agent-team: refusing migration; kept .claude/hooks/guard-bash.py\n"
                )
                sys.exit(1)

    stage_list = None
    comp_map = {}
    promote_parts = []
    for key, parts in raw_assigns.items():
        if key == "promote_rules":
            promote_parts.extend(parts)
            continue
        if key == "promote_scripts":
            promote_parts.extend(parts)
            continue
        if key == "stage_branches":
            for part in parts:
                if isinstance(part, dict):
                    for br, comp in part.items():
                        if isinstance(br, str):
                            stage_list = stage_list or []
                            if br.strip() not in stage_list:
                                stage_list.append(br.strip())
                            if isinstance(comp, str) and comp.strip():
                                comp_map[br.strip()] = comp.strip()
                elif isinstance(part, (list, tuple, set)):
                    stage_list = [str(b).strip() for b in part if str(b).strip()]
                else:
                    errors.append(f"unsupported STAGE_BRANCHES value {part!r}")
            continue
        if key == "stage_branch_components":
            for part in parts:
                if isinstance(part, dict):
                    for k, v in part.items():
                        comp_map[str(k).strip()] = str(v).strip()
                else:
                    errors.append("STAGE_BRANCH_COMPONENTS must be a dict")
            continue
        if key == "production_branches":
            for part in parts:
                norm = normalize_stage_branches(part, {}, errors)
                if norm is not None:
                    extracted["production_branches"] = norm
            continue
        for part in parts:
            norm = normalize_guard_value(key, part, errors, key)
            if errors:
                for err in errors:
                    sys.stderr.write(f"agent-team: guard config: {err}\n")
                sys.stderr.write(
                    "agent-team: refusing migration; kept .claude/hooks/guard-bash.py\n"
                )
                sys.exit(1)
            if norm is not None:
                extracted[key] = norm

    if errors:
        for err in errors:
            sys.stderr.write(f"agent-team: guard config: {err}\n")
        sys.stderr.write(
            "agent-team: refusing migration; kept .claude/hooks/guard-bash.py\n"
        )
        sys.exit(1)

    stage_norm = normalize_stage_branches(stage_list, comp_map, errors)
    if stage_norm is not None:
        extracted["stage_branches"] = stage_norm
    promote_norm = merge_promote_scripts(promote_parts, errors)
    if errors:
        for err in errors:
            sys.stderr.write(f"agent-team: guard config: {err}\n")
        sys.stderr.write(
            "agent-team: refusing migration; kept .claude/hooks/guard-bash.py\n"
        )
        sys.exit(1)
    if promote_norm is not None:
        extracted["promote_scripts"] = promote_norm

    hosts_txt = os.path.join(target, ".claude/hooks/production-hosts.txt")
    if os.path.isfile(hosts_txt) and not os.path.islink(hosts_txt):
        hosts = []
        for line in read_text(hosts_txt).splitlines():
            h = line.split("#", 1)[0].strip()
            if h and h not in hosts:
                hosts.append(h)
        if hosts:
            merged_hosts = list(extracted.get("production_hosts", []))
            for h in hosts:
                if h not in merged_hosts:
                    merged_hosts.append(h)
            extracted["production_hosts"] = merged_hosts

    if config_loaded:
        filled = merge_fill(existing, extracted)
    else:
        filled = extracted
    for key, value in extracted.items():
        if not config_loaded or filled.get(key) != existing.get(key):
            print(f"extract .claude/hooks/guard-config.json: {key}={json.dumps(value)}")

    template = template_guard_config()
    if config_loaded:
        merged = merge_fill(existing, template)
        merged = merge_fill(merged, extracted)
    else:
        merged = merge_fill(extracted, template)
    if not config_loaded or merged != existing:
        write_text(".claude/hooks/guard-config.json", json.dumps(merged, indent=2) + "\n")


def is_legacy_template_hook_cmd(cmd):
    for script in PROTECTED_HOOK_SCRIPTS:
        if (
            f"/.claude/hooks/{script}" in cmd
            or f"/.claude/bin/{script}" in cmd
            or f".claude/hooks/{script}" in cmd
            or f".claude/bin/{script}" in cmd
            or f"script/{script}" in cmd
        ):
            return True
    return False


def removed_file_in_rule(rule):
    # The project path a permission rule names that remove_legacy_copies deletes in this run, or
    # None. A shared copy under ~/.claude or $HOME/.claude is not the project file.
    rels = [f".claude/hooks/{h}" for h in SHARED_HOOKS] + [f".claude/bin/{b}" for b in SHARED_BINS]
    rels.append("bin/team-audit-metrics.ts")
    for rel in rels:
        if not os.path.lexists(os.path.join(target, rel)):
            continue
        pattern = r"(?:^|[\s(=:'\"])(?:\./|\$CLAUDE_PROJECT_DIR/|\$\{CLAUDE_PROJECT_DIR\}/|\"\$CLAUDE_PROJECT_DIR\"/|\"\$\{CLAUDE_PROJECT_DIR\}\"/)?" + re.escape(rel)
        if re.search(pattern, rule):
            return rel
    return None


def extract_settings_project():
    proj_settings_path = os.path.join(target, ".claude/settings.project.json")
    settings_path = os.path.join(target, ".claude/settings.json")
    tpl_settings = json.loads(read_text(os.path.join(template_dir, ".claude/settings.json")))

    existing = {"permissions": {"allow": [], "deny": []}, "hooks": {}}
    if os.path.isfile(proj_settings_path):
        try:
            loaded = json.loads(read_text(proj_settings_path))
            if isinstance(loaded, dict):
                existing = loaded
                existing.setdefault("permissions", {})
                existing["permissions"].setdefault("allow", [])
                existing["permissions"].setdefault("deny", [])
                existing.setdefault("hooks", {})
        except Exception:
            pass

    changed = False
    if os.path.isfile(settings_path) and not os.path.islink(settings_path):
        try:
            cur = json.loads(read_text(settings_path))
        except Exception:
            cur = {}
        if isinstance(cur, dict):
            tpl_allow = set(tpl_settings.get("permissions", {}).get("allow", []))
            tpl_deny = set(tpl_settings.get("permissions", {}).get("deny", []))
            cur_perms = cur.get("permissions", {})
            if isinstance(cur_perms, dict):
                for item in cur_perms.get("allow", []):
                    gone = removed_file_in_rule(item)
                    if gone and item not in tpl_allow:
                        print(f"drop .claude/settings.project.json permissions.allow: {item} (names {gone}, which this run removes)")
                        continue
                    if item not in tpl_allow and item not in existing["permissions"]["allow"]:
                        existing["permissions"]["allow"].append(item)
                        print(f"extract .claude/settings.project.json permissions.allow: {item}")
                        changed = True
                for item in cur_perms.get("deny", []):
                    if item not in tpl_deny and item not in existing["permissions"]["deny"]:
                        existing["permissions"]["deny"].append(item)
                        print(f"extract .claude/settings.project.json permissions.deny: {item}")
                        changed = True

            tpl_hook_cmds = {
                th.get("command", "")
                for tgroups in tpl_settings.get("hooks", {}).values()
                for tg in tgroups
                for th in tg.get("hooks", [])
                if isinstance(th, dict)
            }
            cur_hooks = cur.get("hooks", {})
            if isinstance(cur_hooks, dict):
                for event, groups in cur_hooks.items():
                    if not isinstance(groups, list):
                        continue
                    for g in groups:
                        if not isinstance(g, dict):
                            continue
                        matcher = g.get("matcher", "")
                        kept_hooks = []
                        for h in g.get("hooks", []):
                            if not isinstance(h, dict):
                                continue
                            cmd = h.get("command", "")
                            if (
                                not cmd
                                or cmd in tpl_hook_cmds
                                or is_legacy_template_hook_cmd(cmd)
                                or (event == "SessionStart" and matcher == "compact" and compact_hook_cmd(cmd))
                            ):
                                continue
                            kept_hooks.append(dict(h))
                        if kept_hooks:
                            ev_list = existing["hooks"].setdefault(event, [])
                            seen_cmds = {
                                (eg.get("matcher", ""), eh.get("command", ""))
                                for eg in ev_list
                                for eh in eg.get("hooks", [])
                            }
                            to_add = [
                                kh for kh in kept_hooks if (matcher, kh.get("command", "")) not in seen_cmds
                            ]
                            if to_add:
                                entry = {"hooks": to_add}
                                if "matcher" in g:
                                    entry["matcher"] = matcher
                                ev_list.append(entry)
                                for kh in to_add:
                                    print(
                                        f"extract .claude/settings.project.json hooks.{event}: {kh.get('command', '')}"
                                    )
                                changed = True

    if changed or not os.path.isfile(proj_settings_path):
        write_text(".claude/settings.project.json", json.dumps(existing, indent=2) + "\n")
    return existing


def strip_frontmatter(md):
    lines = md.splitlines()
    if lines and lines[0].strip() == "---":
        for i in range(1, len(lines)):
            if lines[i].strip() == "---":
                return lines[i + 1 :]
    return lines


def norm_role_line(line):
    s = line.strip()
    s = re.sub(r"\s*\(until step \d+ ships[^)]*\)", "", s)
    s = re.sub(r"^[-*]\s+", "", s)
    return s.strip()


def routing_role_rows(text):
    rows = {}
    for line in text.splitlines():
        m = re.match(r"^\|\s*([a-z][a-z-]*)\s*\|.*\|\s*$", line)
        if m and m.group(1) + ".md" in CANONICAL_ROLES:
            rows[m.group(1)] = line.strip()
    return rows


def past_template_rows(rel):
    # Role rows of every committed version of the template file, so a stale project copy of an
    # older template is not mistaken for a fork. Empty when dotfiles is not a git checkout.
    tpl_rel = os.path.relpath(os.path.join(template_dir, rel), dotfiles)
    res = subprocess.run(
        ["git", "-C", dotfiles, "log", "--follow", "--name-only", "--format=%H", "--", tpl_rel],
        capture_output=True,
        text=True,
    )
    seen = set()
    sha = None
    for line in (res.stdout or "").splitlines():
        line = line.strip()
        if re.fullmatch(r"[0-9a-f]{40}", line):
            sha = line
            continue
        if not line or sha is None:
            continue
        show = subprocess.run(["git", "-C", dotfiles, "show", f"{sha}:{line}"], capture_output=True, text=True)
        sha = None
        if show.returncode == 0:
            seen.update(routing_role_rows(show.stdout).values())
    return seen


def extract_model_pins():
    """Rows of the project's .claude/model-routing.md that differ from the template are forked
    model pins. Move each into .orca/presets.project.json (roles.<role>) before the file is
    rewritten, and return the team-facts bullets for ## Model routing."""
    rel = ".claude/model-routing.md"
    path = os.path.join(target, rel)
    if not os.path.isfile(path) or os.path.islink(path):
        return []
    tpl_rows = routing_role_rows(read_text(os.path.join(template_dir, rel)))
    old_rows = None
    bullets = []
    pins = {}
    for role, row in routing_role_rows(read_text(path)).items():
        if tpl_rows.get(role) == row:
            continue
        if old_rows is None:
            old_rows = past_template_rows(rel)
        if row in old_rows:
            print(f"note: {rel} row for {role} matches an older template, not a pin")
            continue
        cells = [c.strip() for c in row.strip("|").split("|")]
        bullets.append(f"- `{role}`: " + "; ".join(c for c in cells[1:] if c))
        m = re.search(r"--agent\s+([\w.-]+)\s+--model\s+([\w.-]+)(?:\s+--effort\s+(\w+))?", cells[-1])
        if not m:
            print(f"warning: {rel} row for {role} differs from the template but names no --agent/--model pin")
            continue
        pin = {"provider": m.group(1), "model": m.group(2)}
        if m.group(3):
            pin["effort"] = m.group(3)
        pins[role] = pin
    if not pins:
        return bullets

    presets_rel = ".orca/presets.project.json"
    presets_path = os.path.join(target, presets_rel)
    presets = {}
    if os.path.isfile(presets_path):
        try:
            presets = json.loads(read_text(presets_path))
        except Exception as exc:
            sys.stderr.write(f"agent-team: {presets_rel} invalid JSON: {exc}\n")
            sys.exit(1)
        if not isinstance(presets, dict):
            sys.stderr.write(f"agent-team: {presets_rel} root must be a JSON object\n")
            sys.exit(1)
    # usage-gate.py reads role entries from "roles", or from top level keys when "roles" is absent.
    if isinstance(presets.get("roles"), dict):
        roles = presets["roles"]
    elif any(isinstance(v, dict) and k != "tiers" for k, v in presets.items()):
        roles = presets
    else:
        roles = presets.setdefault("roles", {})
    changed = False
    for role, pin in pins.items():
        if role in roles:
            if roles[role] != pin:
                print(f"keep {presets_rel} roles.{role}: already set, differs from the {rel} row")
            continue
        roles[role] = pin
        print(f"extract {presets_rel} roles.{role}: " + " ".join(pin.values()))
        changed = True
    if changed:
        write_text(presets_rel, json.dumps(presets, indent=2) + "\n")
    return bullets


def extract_role_facts(model_bullets=()):
    extracted_by_role = {}
    for role_file in CANONICAL_ROLES:
        proj_role_path = os.path.join(target, ".claude/agents", role_file)
        if not os.path.isfile(proj_role_path) or os.path.islink(proj_role_path):
            continue
        tpl_role_path = os.path.join(template_dir, ".claude/agents", role_file)
        if not os.path.isfile(tpl_role_path):
            continue
        # Old adopt kept only <role>.md.sha256 of the role as installed. A role that still
        # hashes to it was never customized, so none of its lines are project facts.
        sha_path = os.path.join(target, ".claude/agent-team-baseline", role_file + ".sha256")
        if os.path.isfile(sha_path):
            with open(proj_role_path, "rb") as fh:
                current_sha = hashlib.sha256(fh.read()).hexdigest()
            if current_sha == read_text(sha_path).strip():
                continue
        tpl_rendered = read_text(tpl_role_path).replace("{{PROJECT_NAME}}", project_name)
        tpl_norms = {norm_role_line(l) for l in strip_frontmatter(tpl_rendered) if norm_role_line(l)}

        proj_lines = strip_frontmatter(read_text(proj_role_path))
        role_name = role_file[:-3]
        custom = []
        for raw in proj_lines:
            s = raw.strip()
            if not s or s.startswith("#"):
                continue
            if re.match(r"^You are on the \*\*.*\*\* agent team\.$", s):
                continue
            nl = norm_role_line(s)
            if not nl or nl in tpl_norms:
                continue
            bullet = s if s.startswith(("- ", "* ")) else f"- {s}"
            if bullet not in custom:
                custom.append(bullet)
        if custom:
            extracted_by_role[role_name] = custom

    team_facts_rel = "docs/agents/team-facts.md"
    team_facts_path = os.path.join(target, team_facts_rel)
    if os.path.isfile(team_facts_path):
        content = read_text(team_facts_path)
    else:
        tpl_tf = read_text(os.path.join(template_dir, "docs/agents/team-facts.md"))
        content = tpl_tf.replace("{{PROJECT_NAME}}", project_name)

    original_content = content if os.path.isfile(team_facts_path) else None
    if original_content is not None:
        tpl_tf_text = read_text(os.path.join(template_dir, "docs/agents/team-facts.md")).replace(
            "{{PROJECT_NAME}}", project_name
        )
        if "# Team facts" not in content:
            content = "# Team facts\n\n" + content.lstrip("\n")
        for part in re.split(r"(?m)^(?=## )", tpl_tf_text):
            heading = part.split("\n", 1)[0].strip()
            if heading.startswith("## ") and heading != "## Role facts" and heading not in content:
                content = content.rstrip("\n") + "\n\n" + part.rstrip("\n") + "\n"

    if "## Role facts" not in content:
        content = content.rstrip("\n") + "\n\n## Role facts\n"

    new_model = [b for b in model_bullets if b not in content]
    for b in new_model:
        print(f"extract docs/agents/team-facts.md (## Model routing): {b}")
    if new_model:
        block = "\n".join(new_model)
        mr = re.search(r"(?m)^## Model routing[ \t]*$", content)
        if mr:
            rest = content[mr.end():]
            next_h2 = re.search(r"\n## ", rest)
            pos = mr.end() + (next_h2.start() if next_h2 else len(rest))
            content = content[:pos].rstrip("\n") + "\n" + block + "\n\n" + content[pos:].lstrip("\n")
        else:
            section = (
                "## Model routing\n\nRole pins forked from `.claude/model-routing.md`. "
                "`.orca/presets.project.json` holds the flags `usage-gate.py` reads.\n\n" + block + "\n\n"
            )
            pos = content.index("## Role facts")
            content = content[:pos] + section + content[pos:]

    for role_name, bullets in extracted_by_role.items():
        new_bullets = [b for b in bullets if b not in content]
        for b in new_bullets:
            print(f"extract docs/agents/team-facts.md (## Role facts / ### {role_name}): {b}")
        if not new_bullets:
            continue
        header = f"### {role_name}"
        if header in content:
            idx = content.index(header) + len(header)
            rest = content[idx:]
            next_h = re.search(r"\n##+ ", rest)
            insert_pos = idx + (next_h.start() if next_h else len(rest))
            block = "\n" + "\n".join(new_bullets)
            content = content[:insert_pos].rstrip("\n") + block + "\n\n" + content[insert_pos:].lstrip("\n")
        else:
            rf_idx = content.index("## Role facts") + len("## Role facts")
            rf_rest = content[rf_idx:]
            next_h2 = re.search(r"\n## ", rf_rest)
            insert_pos = rf_idx + (next_h2.start() if next_h2 else len(rf_rest))
            block = f"\n\n{header}\n\n" + "\n".join(new_bullets)
            content = content[:insert_pos].rstrip("\n") + block + "\n\n" + content[insert_pos:].lstrip("\n")

    if extracted_by_role or original_content is None or content != original_content:
        write_text(team_facts_rel, content.rstrip("\n") + "\n")


def remove_path(rel):
    full = os.path.join(target, rel)
    if not os.path.exists(full) and not os.path.islink(full):
        return
    if dry:
        print(f"would remove {rel}")
        return
    if os.path.isdir(full) and not os.path.islink(full):
        shutil.rmtree(full)
    else:
        os.unlink(full)
    print(f"removed {rel}")


def remove_symlink_only(rel):
    full = os.path.join(target, rel)
    if os.path.islink(full):
        remove_path(rel)


def tier2_template_files(skill):
    root = os.path.join(template_dir, ".agents/skills", skill)
    found = set()
    for base, _dirs, files in os.walk(root):
        for name in files:
            found.add(os.path.relpath(os.path.join(base, name), root))
    return found


def remove_skill_dir(rel, template_files):
    """Remove a generated skill copy. Files that are not template files are the project's:
    warn per path on --dry-run, and back them up before removal otherwise."""
    full = os.path.join(target, rel)
    if os.path.isdir(full) and not os.path.islink(full):
        extras = []
        for base, _dirs, files in os.walk(full):
            for name in sorted(files):
                path = os.path.join(base, name)
                inner = os.path.relpath(path, full)
                if inner not in template_files:
                    extras.append((path, inner))
        for path, inner in extras:
            if dry:
                print(f"warning: {rel}/{inner} is not a template file and would be removed (backed up first)")
        if extras and not dry:
            stamp = time.strftime("%Y%m%dT%H%M%S")
            backup_root = os.path.join(target, ".claude/agent-team-backup", stamp, rel)
            n = 0
            while os.path.exists(backup_root):
                n += 1
                backup_root = os.path.join(target, ".claude/agent-team-backup", f"{stamp}.{n}", rel)
            for path, inner in extras:
                dest = os.path.join(backup_root, inner)
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                shutil.copy2(path, dest)
            print(f"backed up {len(extras)} non-template file(s) from {rel} to {os.path.relpath(backup_root, target)}")
    remove_path(rel)


def prune_empty_dir(rel):
    if dry:
        return
    full = os.path.join(target, rel)
    if os.path.isdir(full) and not os.path.islink(full):
        try:
            if not os.listdir(full):
                os.rmdir(full)
        except OSError:
            pass


FINAL_SETTINGS = None  # the settings this run ends with (compiled merge), set once it is built
_kept_hooks_cache = None


def kept_hooks():
    # Managed hook files that stay, as {file: referrer}. A file stays when something this run keeps
    # loads it by name: a project hook in .claude/hooks/ (sibling runpy.run_path(...with_name("<file>")),
    # a path, or for a .py file `import <stem>` / `from <stem> import`), or a hook command in the
    # settings the run ends with (the same in a dry run, so the plan matches the real run). The scan
    # repeats over the files it keeps until nothing new is kept, so a kept guard-bash.py also keeps
    # production-hosts.txt. .claude/hooks/tests/ is not scanned. User level references ($HOME/.claude/...,
    # ~/.claude/...) name the shared copy, not the project file.
    global _kept_hooks_cache
    if _kept_hooks_cache is not None:
        return _kept_hooks_cache
    hooks_dir = os.path.join(target, ".claude/hooks")
    managed = [h for h in SHARED_HOOKS if os.path.lexists(os.path.join(hooks_dir, h))]

    def refs(text, hook):
        if re.search(r"(?<![\w.-])" + re.escape(hook) + r"(?![\w-])", text):
            return True
        if hook.endswith(".py"):
            stem = re.escape(hook[:-3])
            return bool(
                re.search(
                    r"^[ \t]*(?:from[ \t]+" + stem + r"[ \t]+import\b"
                    r"|import[ \t]+(?:[\w.]+(?:[ \t]+as[ \t]+\w+)?[ \t]*,[ \t]*)*" + stem + r"\b)",
                    text,
                    re.M,
                )
            )
        return False

    sources = []  # (label, text) of what this run keeps and does not manage
    if os.path.isdir(hooks_dir):
        for entry in sorted(os.listdir(hooks_dir)):
            full = os.path.join(hooks_dir, entry)
            if entry in SHARED_HOOKS or not os.path.isfile(full):
                continue
            try:
                sources.append((f".claude/hooks/{entry}", read_text(full)))
            except (OSError, UnicodeDecodeError):
                continue

    user_re = re.compile(r"(?:\$\{?HOME\}?|~)/\.claude/[\w./-]*")

    def commands(node):
        if isinstance(node, dict):
            for key, value in node.items():
                if key == "command" and isinstance(value, str):
                    yield value
                else:
                    yield from commands(value)
        elif isinstance(node, list):
            for value in node:
                yield from commands(value)

    if isinstance(FINAL_SETTINGS, dict):
        for cmd in commands(FINAL_SETTINGS.get("hooks", {})):
            sources.append((".claude/settings.json hook command", user_re.sub("", cmd)))

    kept = {}
    queue = sources
    while queue:
        found = []
        for label, text in queue:
            for hook in managed:
                if hook not in kept and refs(text, hook):
                    kept[hook] = label
                    try:
                        found.append((f".claude/hooks/{hook}", read_text(os.path.join(hooks_dir, hook))))
                    except (OSError, UnicodeDecodeError):
                        pass
        queue = found
    _kept_hooks_cache = kept
    return kept

# A kept hook (and its test) is the project's own, but a copy that is byte for byte an older template
# release is not a customization: it is a stale stock copy that sync never refreshed (#1392). Those
# follow the template; a copy no template release ever had is left alone (#1179).
STALE_COPY_FILES = [".claude/hooks/guard-bash.py", ".claude/hooks/tests/test_guard_bash.py"]
_history_blobs = {}


def template_history_blobs(rel):
    # A dotfiles tree extracted from an archive (check --pinned, ship.sh) has no history, so those callers
    # name the real repo and the commit the tree was cut at.
    if rel not in _history_blobs:
        blobs = set()
        repo = os.environ.get("AGENT_TEAM_HISTORY_REPO") or dotfiles
        rev = os.environ.get("AGENT_TEAM_HISTORY_REV") or "HEAD"
        res = subprocess.run(
            ["git", "-C", repo, "log", "--no-abbrev", "--raw", "--format=", rev, "--", f"templates/agent-team/{rel}"],
            capture_output=True,
            text=True,
        )
        for line in res.stdout.splitlines():
            parts = line.split("\t")[0].split()
            if len(parts) >= 5:
                blobs.update(parts[2:4])
        _history_blobs[rel] = blobs
    return _history_blobs[rel]


def stale_template_copies():
    stale = []
    # An unkept guard-bash.py is a shared copy that sync removes; its test goes with it.
    if "guard-bash.py" not in kept_hooks():
        return stale
    for rel in STALE_COPY_FILES:
        full = os.path.join(target, rel)
        src = os.path.join(template_dir, rel)
        if not os.path.isfile(full) or os.path.islink(full) or not os.path.isfile(src):
            continue
        if read_text(full) == read_text(src):
            continue
        res = subprocess.run(["git", "hash-object", full], capture_output=True, text=True)
        if res.stdout.strip() in template_history_blobs(rel):
            stale.append(rel)
    return stale


def refresh_stale_template_copies():
    for rel in stale_template_copies():
        write_text(rel, read_text(os.path.join(template_dir, rel)), executable=os.access(os.path.join(target, rel), os.X_OK))


def remove_legacy_copies():
    for role_file in CANONICAL_ROLES:
        remove_path(f".claude/agents/{role_file}")
    prune_empty_dir(".claude/agents")

    remove_path(".claude/agent-team-baseline")
    remove_path(".claude/agent-team-project-name")

    if os.path.isdir(os.path.join(target, ".claude/hooks/tests")):
        print("note .claude/hooks/tests/ is not scanned for hook references (tests there do not keep a hook file)")
    kept = kept_hooks()
    for hook in SHARED_HOOKS:
        why = kept.get(hook)
        if why:
            print(f"keep .claude/hooks/{hook} (loaded by {why}, which this run keeps)")
            continue
        remove_path(f".claude/hooks/{hook}")

    for b in SHARED_BINS:
        remove_path(f".claude/bin/{b}")
    prune_empty_dir(".claude/bin")

    for skill in TIER2_SKILLS:
        files = tier2_template_files(skill)
        remove_skill_dir(f".agents/skills/{skill}", files)
        remove_skill_dir(f".claude/skills/{skill}", files)
        remove_skill_dir(f".cursor/skills/{skill}", files)

    prune_empty_dir(".claude/skills")
    prune_empty_dir(".cursor/skills")
    prune_empty_dir(".agents/skills")
    prune_empty_dir(".agents")

    remove_symlink_only(".agent/skills")
    prune_empty_dir(".agent")

    remove_path("bin/team-audit-metrics.ts")

    agents_skills = os.path.join(target, ".agents/skills")
    if os.path.isdir(agents_skills):
        for skill_name in sorted(os.listdir(agents_skills)):
            if skill_name in TIER2_SKILLS:
                continue
            skill_md = os.path.join(agents_skills, skill_name, "SKILL.md")
            if os.path.isfile(skill_md) and GENERATED_SKILL_STAMP in read_text(skill_md):
                remove_skill_dir(f".agents/skills/{skill_name}", {"SKILL.md"})
                remove_skill_dir(f".claude/skills/{skill_name}", {"SKILL.md"})
                remove_skill_dir(f".cursor/skills/{skill_name}", {"SKILL.md"})
        prune_empty_dir(".claude/skills")
        prune_empty_dir(".cursor/skills")
        prune_empty_dir(".agents/skills")


def parse_perm_rule(rule):
    m = re.match(r"^([A-Za-z0-9_]+)\((.*)\)$", rule.strip())
    if m:
        return m.group(1), m.group(2)
    return rule.strip(), ""


def validate_and_compile_settings(proj_override=None):
    tpl_path = os.path.join(template_dir, ".claude/settings.json")
    tpl = json.loads(read_text(tpl_path))
    proj_path = os.path.join(target, ".claude/settings.project.json")

    if proj_override is not None:
        proj = proj_override
    elif not os.path.isfile(proj_path):
        proj = {"permissions": {"allow": [], "deny": []}, "hooks": {}}
    else:
        try:
            proj = json.loads(read_text(proj_path))
        except Exception as exc:
            return None, [f".claude/settings.project.json is not valid JSON: {exc}"]

    errors = []
    if not isinstance(proj, dict):
        return None, [".claude/settings.project.json root must be a JSON object"]

    allowed_top = {"permissions", "hooks", "enabledPlugins", "skillOverrides"}
    extra_top = set(proj.keys()) - allowed_top
    if extra_top:
        errors.append(
            f".claude/settings.project.json has non-additive top-level keys: {sorted(extra_top)}"
        )

    perms = proj.get("permissions", {})
    if not isinstance(perms, dict):
        errors.append(".claude/settings.project.json permissions must be a JSON object")
        perms = {}
    else:
        extra_perm_keys = set(perms.keys()) - {"allow", "deny"}
        if extra_perm_keys:
            errors.append(
                f".claude/settings.project.json permissions has disallowed keys: {sorted(extra_perm_keys)}"
            )

    p_allow = perms.get("allow", [])
    p_deny = perms.get("deny", [])
    if not isinstance(p_allow, list) or not all(isinstance(x, str) and x.strip() for x in p_allow):
        errors.append(".claude/settings.project.json permissions.allow must be a list of strings")
        p_allow = []
    if not isinstance(p_deny, list) or not all(isinstance(x, str) and x.strip() for x in p_deny):
        errors.append(".claude/settings.project.json permissions.deny must be a list of strings")
        p_deny = []

    tpl_deny = tpl.get("permissions", {}).get("deny", [])
    tpl_deny_parsed = [parse_perm_rule(r) for r in tpl_deny]

    for entry in p_allow:
        if entry.startswith("!"):
            errors.append(f".claude/settings.project.json permissions.allow cannot negate rules: {entry}")
            continue
        if entry in tpl_deny:
            errors.append(
                f".claude/settings.project.json permissions.allow weakens template deny rule: {entry}"
            )
            continue
        t_tool, t_arg = parse_perm_rule(entry)
        t_arg_rel = re.sub(r"^\*\*/", "", t_arg)
        for d_tool, d_arg in tpl_deny_parsed:
            d_arg_rel = re.sub(r"^\*\*/", "", d_arg)
            if t_tool == d_tool and (
                fnmatch.fnmatchcase(t_arg, d_arg)
                or fnmatch.fnmatchcase(d_arg, t_arg)
                or fnmatch.fnmatchcase(t_arg_rel, d_arg_rel)
                or fnmatch.fnmatchcase(d_arg_rel, t_arg_rel)
            ):
                errors.append(
                    f".claude/settings.project.json permissions.allow ({entry}) weakens template deny ({d_tool}({d_arg}))"
                )
                break

    for entry in p_deny:
        if entry.startswith("!"):
            errors.append(
                f".claude/settings.project.json permissions.deny cannot negate or remove template rules: {entry}"
            )

    p_hooks = proj.get("hooks", {})
    if not isinstance(p_hooks, dict):
        errors.append(".claude/settings.project.json hooks must be a JSON object")
        p_hooks = {}
    else:
        for event, groups in p_hooks.items():
            if not isinstance(groups, list):
                errors.append(f".claude/settings.project.json hooks.{event} must be a list")
                continue
            if event in tpl.get("hooks", {}) and len(groups) == 0:
                errors.append(
                    f".claude/settings.project.json hooks.{event} cannot be an empty list (weakens template hooks)"
                )
                continue
            for g in groups:
                if not isinstance(g, dict):
                    errors.append(
                        f".claude/settings.project.json hooks.{event} entry must be an object"
                    )
                    continue
                extra_g_keys = set(g.keys()) - {"matcher", "hooks"}
                if extra_g_keys:
                    errors.append(
                        f".claude/settings.project.json hooks.{event} entry has disallowed keys: {sorted(extra_g_keys)}"
                    )
                hlist = g.get("hooks")
                if not isinstance(hlist, list) or not hlist:
                    errors.append(
                        f".claude/settings.project.json hooks.{event} entry must have non-empty hooks list"
                    )
                    continue
                for h in hlist:
                    if not isinstance(h, dict):
                        errors.append(
                            f".claude/settings.project.json hooks.{event} hook must be an object"
                        )
                        continue
                    extra_h_keys = set(h.keys()) - {"type", "command", "timeout"}
                    if extra_h_keys:
                        errors.append(
                            f".claude/settings.project.json hooks.{event} hook has disallowed keys: {sorted(extra_h_keys)}"
                        )
                    if h.get("type") != "command" or not isinstance(h.get("command"), str) or not h.get("command").strip():
                        errors.append(
                            f".claude/settings.project.json hooks.{event} hook must have type='command' and non-empty command"
                        )
                        continue
                    cmd = h["command"]
                    if is_legacy_template_hook_cmd(cmd):
                        errors.append(
                            f".claude/settings.project.json hooks.{event} cannot override or redefine shared template hook: {cmd}"
                        )

    p_plugins = proj.get("enabledPlugins", {})
    p_skills = proj.get("skillOverrides", {})
    for key, val in (("enabledPlugins", p_plugins), ("skillOverrides", p_skills)):
        if not isinstance(val, dict):
            errors.append(f".claude/settings.project.json {key} must be a JSON object")

    if errors:
        return None, errors

    compiled = json.loads(json.dumps(tpl))
    for key, val in (("enabledPlugins", p_plugins), ("skillOverrides", p_skills)):
        if val:
            compiled[key] = {**compiled.get(key, {}), **val}
    c_allow = list(compiled.get("permissions", {}).get("allow", []))
    for item in p_allow:
        if item not in c_allow:
            c_allow.append(item)
    c_deny = list(compiled.get("permissions", {}).get("deny", []))
    for item in p_deny:
        if item not in c_deny:
            c_deny.append(item)
    compiled["permissions"]["allow"] = c_allow
    compiled["permissions"]["deny"] = c_deny

    c_hooks = compiled.setdefault("hooks", {})
    for event, groups in p_hooks.items():
        cur_groups = list(c_hooks.get(event, []))
        seen = {
            (cg.get("matcher", ""), ch.get("command", ""))
            for cg in cur_groups
            for ch in cg.get("hooks", [])
        }
        for g in groups:
            matcher = g.get("matcher", "")
            new_h = []
            for h in g.get("hooks", []):
                key = (matcher, h.get("command", ""))
                if key not in seen:
                    seen.add(key)
                    new_h.append(dict(h))
            if new_h:
                entry = {"hooks": new_h}
                if "matcher" in g:
                    entry["matcher"] = matcher
                cur_groups.append(entry)
        c_hooks[event] = cur_groups

    return json.dumps(compiled, indent=2) + "\n", []


def parse_h2_sections(md):
    sections = []
    cur_title = None
    cur_lines = []
    for line in md.splitlines():
        if line.startswith("## "):
            if cur_title is not None:
                sections.append((cur_title, "\n".join(cur_lines).strip()))
            cur_title = line[3:].strip()
            cur_lines = [line]
        elif cur_title is not None:
            cur_lines.append(line)
    if cur_title is not None:
        sections.append((cur_title, "\n".join(cur_lines).strip()))
    return sections


def replace_or_append_h2(doc, title, section_text):
    pattern = re.compile(
        r"(^## " + re.escape(title) + r"[ \t]*\n.*?)(?=^## |\Z)",
        re.MULTILINE | re.DOTALL,
    )
    replacement = section_text.rstrip() + "\n\n"
    if pattern.search(doc):
        return pattern.sub(lambda _m: replacement, doc, count=1)
    return doc.rstrip() + "\n\n" + section_text.rstrip() + "\n"


def build_agents_md(existing_content, tracker):
    doc = existing_content
    doc = re.sub(
        r"\n*<!-- agent-team:start -->.*?<!-- agent-team:end -->\n*",
        "\n\n",
        doc,
        flags=re.DOTALL,
    )
    budget_md = read_text(os.path.join(template_dir, "AGENTS.token-budget.md"))
    for title, sec in parse_h2_sections(budget_md):
        if title not in MANAGED_AGENTS_SECTIONS:
            continue
        doc = replace_or_append_h2(doc, title, sec)

    if tracker == "github":
        summary = "GitHub issues in this repo, via the `gh` CLI"
    elif tracker == "gitlab":
        summary = "GitLab issues in this repo, via the `glab` CLI"
    else:
        summary = "Local markdown files under `.scratch/<feature>/`"

    skills_block = (
        "## Agent skills\n\n"
        "### Issue tracker\n\n"
        f"{summary}. See `docs/agents/issue-tracker.md`.\n\n"
        "### Triage labels\n\n"
        "The five canonical triage roles, label strings unchanged. See `docs/agents/triage-labels.md`.\n\n"
        "### Domain docs\n\n"
        "Single context: `CONTEXT.md` plus `docs/adr/` at the repo root. See `docs/agents/domain.md`. "
        "All docs live under `docs/`; component docs go in `docs/<component>/`.\n\n"
        "### Invoking skills\n\n"
        "Invoke a skill by name: `/to-tickets` in Claude Code, Cursor and Antigravity, or read "
        "`~/.agents/skills/<name>/SKILL.md` and follow it. Skills marked `disable-model-invocation` "
        "(grill-me, grill-with-docs, handoff, implement, improve-codebase-architecture, retro, to-spec, "
        "to-tickets, triage, wayfinder) run only when named: Antigravity hides them until the prompt "
        "names them, and a Claude Code agent can neither invoke them nor preload them from `skills:`, "
        "so a worker spec names the file to read."
    )
    if not re.search(r"^## Agent skills[ \t]*$", doc, re.MULTILINE):
        doc = doc.rstrip() + "\n\n" + skills_block + "\n"

    doc = re.sub(r"\n{3,}", "\n\n", doc).rstrip() + "\n"
    return doc


def seed_and_sync_project(proj_settings_mem=None):
    tracker = detect_tracker_py()
    seed_map = [
        ("docs/agents/issue-tracker.md", os.path.join(seeds_dir, f"issue-tracker-{tracker}.md"), False),
        ("docs/agents/triage-labels.md", os.path.join(seeds_dir, "triage-labels.md"), False),
        ("docs/agents/domain.md", os.path.join(seeds_dir, "domain.md"), False),
        ("docs/agents/deploy-facts.md", os.path.join(template_dir, "docs/agents/deploy-facts.md"), True),
    ]
    for rel, src_path, render_name in seed_map:
        full = os.path.join(target, rel)
        if not os.path.isfile(full):
            text = read_text(src_path)
            if render_name:
                text = text.replace("{{PROJECT_NAME}}", project_name)
            write_text(rel, text)

    changelog_hook = os.path.join(target, ".cursor/changelog-hook.json")
    if not os.path.isfile(changelog_hook):
        write_text(
            ".cursor/changelog-hook.json",
            json.dumps({"changelog": "CHANGELOG.md", "fragments": "changelog.d/"}, indent=2) + "\n",
        )

    agents_path = os.path.join(target, "AGENTS.md")
    claude_path = os.path.join(target, "CLAUDE.md")
    if not os.path.isfile(agents_path) and os.path.isfile(claude_path):
        c_text = read_text(claude_path).strip()
        if c_text != "@AGENTS.md":
            write_text("AGENTS.md", read_text(claude_path))
            write_text("CLAUDE.md", "@AGENTS.md\n")

    if os.path.isfile(agents_path):
        a_cur = read_text(agents_path)
    else:
        a_cur = f"# {project_name}\n"
    write_text("AGENTS.md", build_agents_md(a_cur, tracker))

    if not os.path.isfile(claude_path):
        write_text("CLAUDE.md", "@AGENTS.md\n")
    else:
        c_cur = read_text(claude_path)
        if "@AGENTS.md" not in c_cur:
            c_clean = re.sub(
                r"\n*<!-- agent-team:start -->.*?<!-- agent-team:end -->\n*",
                "\n",
                c_cur,
                flags=re.DOTALL,
            ).strip()
            if c_clean and c_clean != "@AGENTS.md":
                a_text = read_text(agents_path)
                claude_lines = [ln for ln in c_clean.splitlines() if ln.strip()]
                if claude_lines and not all(ln in a_text for ln in claude_lines):
                    section_body = "## Project notes from CLAUDE.md\n\n" + c_clean + "\n"
                    a_text = replace_or_append_h2(
                        a_text, "Project notes from CLAUDE.md", section_body
                    )
                    write_text("AGENTS.md", a_text)
                    print("agent-team: moved CLAUDE.md content into AGENTS.md")
            write_text("CLAUDE.md", "@AGENTS.md\n")
        elif "<!-- agent-team:start -->" in c_cur:
            c_clean = re.sub(
                r"\n*<!-- agent-team:start -->.*?<!-- agent-team:end -->\n*",
                "\n",
                c_cur,
                flags=re.DOTALL,
            ).strip()
            write_text("CLAUDE.md", (c_clean or "@AGENTS.md") + "\n")

    gitignore_path = os.path.join(target, ".gitignore")
    gi_cur = read_text(gitignore_path) if os.path.isfile(gitignore_path) else ""
    gi_lines = gi_cur.splitlines()
    missing_gi = [e for e in GITIGNORE_ENTRIES if e not in gi_lines]
    if missing_gi:
        prefix = gi_cur.rstrip("\n") + ("\n" if gi_cur.strip() else "")
        write_text(".gitignore", prefix + "\n".join(missing_gi) + "\n")

    compiled_settings, errs = validate_and_compile_settings(proj_settings_mem if dry else None)
    if errs:
        for e in errs:
            sys.stderr.write(f"agent-team: {e}\n")
        sys.exit(1)
    global FINAL_SETTINGS
    FINAL_SETTINGS = json.loads(compiled_settings)
    write_text(".claude/settings.json", compiled_settings)

    for rel in TEMPLATE_SYNC_FILES:
        body = template_sync_body(rel)
        if body is None:
            continue
        write_text(rel, body, executable=is_exec_sync(rel))


def is_exec_sync(rel):
    return rel.endswith(".sh") or rel == ".githooks/commit-msg"


def run_check():
    drifts = []

    for role_file in CANONICAL_ROLES:
        rel = f".claude/agents/{role_file}"
        full = os.path.join(target, rel)
        if os.path.exists(full) or os.path.islink(full):
            drifts.append(f"canonical role file in project: {rel}")

    if os.path.exists(os.path.join(target, ".claude/agent-team-baseline")) or os.path.islink(
        os.path.join(target, ".claude/agent-team-baseline")
    ):
        drifts.append("legacy baseline directory present: .claude/agent-team-baseline")

    global FINAL_SETTINGS
    final_text, final_errs = validate_and_compile_settings()
    if not final_errs:
        FINAL_SETTINGS = json.loads(final_text)
    kept = kept_hooks()
    for hook in SHARED_HOOKS:
        rel = f".claude/hooks/{hook}"
        full = os.path.join(target, rel)
        if (os.path.exists(full) or os.path.islink(full)) and hook not in kept:
            drifts.append(f"shared hook copy or link in project: {rel}")

    for rel in stale_template_copies():
        drifts.append(f"kept hook file is a stale template copy: {rel}")

    for b in SHARED_BINS:
        rel = f".claude/bin/{b}"
        full = os.path.join(target, rel)
        if os.path.exists(full) or os.path.islink(full):
            drifts.append(f"shared bin copy or link in project: {rel}")

    if os.path.exists(os.path.join(target, "bin/team-audit-metrics.ts")) or os.path.islink(
        os.path.join(target, "bin/team-audit-metrics.ts")
    ):
        drifts.append("per-project metrics script present: bin/team-audit-metrics.ts")

    for skill in TIER2_SKILLS:
        for prefix in (".agents/skills", ".claude/skills", ".cursor/skills"):
            rel = f"{prefix}/{skill}"
            full = os.path.join(target, rel)
            if os.path.exists(full) or os.path.islink(full):
                drifts.append(f"Tier 2 skill copy or link in project: {rel}")

    agents_skills_dir = os.path.join(target, ".agents/skills")
    if os.path.isdir(agents_skills_dir):
        for skill_name in sorted(os.listdir(agents_skills_dir)):
            skill_md = os.path.join(agents_skills_dir, skill_name, "SKILL.md")
            if os.path.isfile(skill_md) and GENERATED_SKILL_STAMP in read_text(skill_md):
                drifts.append(
                    f"stale generated Tier 2 skill copy in project: .agents/skills/{skill_name}"
                )

    if os.path.islink(os.path.join(target, ".agent/skills")):
        drifts.append("legacy symlink present: .agent/skills")

    guard_cfg = os.path.join(target, ".claude/hooks/guard-config.json")
    if not os.path.isfile(guard_cfg):
        drifts.append("missing .claude/hooks/guard-config.json")
    else:
        try:
            gdata = json.loads(read_text(guard_cfg))
            if not isinstance(gdata, dict):
                drifts.append(".claude/hooks/guard-config.json root must be a JSON object")
        except Exception as exc:
            drifts.append(f".claude/hooks/guard-config.json invalid JSON: {exc}")

    proj_settings = os.path.join(target, ".claude/settings.project.json")
    if not os.path.isfile(proj_settings):
        drifts.append("missing .claude/settings.project.json")

    compiled_settings, errs = validate_and_compile_settings()
    if errs:
        drifts.extend(errs)
    else:
        settings_full = os.path.join(target, ".claude/settings.json")
        if not os.path.isfile(settings_full):
            drifts.append("missing .claude/settings.json")
        else:
            cur_settings = read_text(settings_full)
            if cur_settings != compiled_settings:
                drifts.append(".claude/settings.json differs from compiled merge")

    for rel in TEMPLATE_SYNC_FILES:
        body = template_sync_body(rel)
        if body is None:
            continue
        full = os.path.join(target, rel)
        if not os.path.isfile(full):
            drifts.append(f"missing template-managed file: {rel}")
        else:
            if read_text(full) != body:
                drifts.append(f"template-managed file drifted: {rel}")
            if is_exec_sync(rel) and not os.access(full, os.X_OK):
                drifts.append(f"template-managed script not executable: {rel}")

    if not os.path.isfile(os.path.join(target, ".cursor/changelog-hook.json")):
        drifts.append("missing .cursor/changelog-hook.json")

    claude_md = os.path.join(target, "CLAUDE.md")
    if not os.path.isfile(claude_md) or "@AGENTS.md" not in read_text(claude_md):
        drifts.append("CLAUDE.md missing or does not include @AGENTS.md")

    agents_md = os.path.join(target, "AGENTS.md")
    if not os.path.isfile(agents_md):
        drifts.append("missing AGENTS.md")
    else:
        a_text = read_text(agents_md)
        if "<!-- agent-team:start -->" in a_text:
            drifts.append("AGENTS.md still contains legacy agent-team marker block")
        if not re.search(r"^## Agent skills[ \t]*$", a_text, re.MULTILINE):
            drifts.append("AGENTS.md missing '## Agent skills' section")
        a_sections = dict(parse_h2_sections(a_text))
        for title in MANAGED_AGENTS_SECTIONS:
            expected_sec = dict(
                parse_h2_sections(
                    read_text(os.path.join(template_dir, "AGENTS.token-budget.md"))
                )
            ).get(title)
            if expected_sec is not None and a_sections.get(title) != expected_sec:
                drifts.append(f"AGENTS.md section '## {title}' drifted from template")

    required_headings = {
        "docs/agents/issue-tracker.md": ["# Issue tracker"],
        "docs/agents/triage-labels.md": ["# Triage Labels"],
        "docs/agents/domain.md": ["# Domain Docs"],
        "docs/agents/team-facts.md": [
            "# Team facts",
            "## Repository",
            "## Worker start",
            "## Checks",
            "## Review",
            "## Changelog",
            "## Role facts",
            "## Terminal shortcut",
        ],
        "docs/agents/deploy-facts.md": [
            "# Deploy facts",
            "## Repository",
            "## Components",
            "## Production window",
            "## local",
            "## staging",
            "## production",
            "## Owner approval",
            "## Host status",
            "## Rollback",
        ],
    }
    for rel, headings in required_headings.items():
        full = os.path.join(target, rel)
        if not os.path.isfile(full):
            drifts.append(f"missing {rel}")
            continue
        text = read_text(full)
        for h in headings:
            if h not in text:
                drifts.append(f"{rel} missing required heading '{h}'")

    gi_path = os.path.join(target, ".gitignore")
    if not os.path.isfile(gi_path):
        drifts.append("missing .gitignore")
    else:
        gi_lines = read_text(gi_path).splitlines()
        for e in GITIGNORE_ENTRIES:
            if e not in gi_lines:
                drifts.append(f".gitignore missing '{e}'")

    if drifts:
        for d in drifts:
            sys.stderr.write(f"DRIFT {target}: {d}\n")
        sys.exit(1)


if mode == "project":
    extract_guard_config()
    proj_settings_mem = extract_settings_project()
    model_bullets = extract_model_pins()
    extract_role_facts(model_bullets)
    seed_and_sync_project(proj_settings_mem)
    remove_legacy_copies()
    refresh_stale_template_copies()
elif mode == "check":
    run_check()
else:
    sys.stderr.write(f"unknown engine mode: {mode}\n")
    sys.exit(2)
PY
}

cmd_project() {
  local dry=0 labels=0 name="" target_raw=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) dry=1; shift ;;
      --labels) labels=1; shift ;;
      --project-name)
        [ $# -ge 2 ] || die "--project-name requires a value" 2
        name=$2
        shift 2
        ;;
      -h|--help) usage 0 ;;
      -*) die "unknown option: $1" 2 ;;
      *)
        [ -z "$target_raw" ] || die "unexpected extra argument: $1" 2
        target_raw=$1
        shift
        ;;
    esac
  done

  require_templates
  local target project_name
  target=$(validate_target_dir "${target_raw:-.}")
  check_safe_paths "$target"
  project_name=$(detect_project_name "$target" "$name")

  run_project_engine project "$target" "$project_name" "$dry"
  write_pin "$target" "$dry"

  if [ "$labels" -eq 1 ]; then
    create_github_labels "$target" "$dry"
  fi
}

# The dotfiles commit a sync rendered from (#1247). check --pinned checks the project against the
# template at this commit, so a later template merge does not turn open project PRs red.
PIN_REL=.claude/agent-team-pin

write_pin() { # <target> <dry>
  local sha
  # A dotfiles tree outside git (an archive copy) has no commit to pin; check then falls back to the plain check.
  sha=$(git -C "$DOTFILES" rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null) || return 0
  if [ -n "$(git -C "$DOTFILES" status --porcelain -- templates script .agents 2>/dev/null)" ]; then
    echo "agent-team: warning: dotfiles has local changes; $PIN_REL names $sha, which does not hold them" >&2
  fi
  if [ "$2" -eq 1 ]; then
    echo "agent-team: [dry-run] would write $PIN_REL = $sha"
    return 0
  fi
  printf '%s\n' "$sha" >"$1/$PIN_REL"
}

# check_pinned <target>: run the check of the dotfiles copy at the target's pin, project rules only.
# No pin file: the check of this copy (projects that have not synced since pins began).
check_pinned() {
  local target pin tmp rc=0
  target=$(validate_target_dir "$1") || return
  if [ ! -f "$target/$PIN_REL" ]; then
    check_project "$target"
    return
  fi
  pin=$(head -n 1 "$target/$PIN_REL" | tr -d '\r')
  if ! [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || ! git -C "$DOTFILES" cat-file -e "$pin^{commit}" 2>/dev/null \
    || ! { git -C "$DOTFILES" merge-base --is-ancestor "$pin" HEAD 2>/dev/null \
      || git -C "$DOTFILES" merge-base --is-ancestor "$pin" refs/remotes/origin/main 2>/dev/null; }; then
    echo "DRIFT $target: $PIN_REL names ${pin:-nothing}, which is not in the dotfiles history at $DOTFILES; re-sync" >&2
    return 1
  fi
  tmp=$(mktemp -d)
  if ! git -C "$DOTFILES" archive "$pin" script templates .agents | tar -x -C "$tmp"; then
    rm -rf "$tmp"
    echo "agent-team: cannot extract dotfiles at $pin" >&2
    return 2
  fi
  # The archive has no history; the stale-copy check reads releases from this repo up to the pin.
  # Prefix assignments are all expanded before any takes effect, so DOTFILES still holds the repo path
  # when the history repo is set.
  # The values are read before the child sees the new DOTFILES, so the warning is a false positive.
  # shellcheck disable=SC2097,SC2098
  AGENT_TEAM_HISTORY_REPO="$DOTFILES" AGENT_TEAM_HISTORY_REV="$pin" DOTFILES="$tmp" \
    bash "$tmp/script/agent-team.sh" check --project-only "$target" || rc=$?
  rm -rf "$tmp"
  return "$rc"
}

check_project() { # <target>
  local target project_name status=0
  target=$(validate_target_dir "$1") || return
  check_safe_paths "$target" || return
  project_name=$(detect_project_name "$target" "")
  run_project_engine check "$target" "$project_name" 0 || status=1
  if [ -d "$target/.agents/skills" ] || [ -d "$target/.claude/skills" ] || [ -d "$target/.cursor/skills" ]; then
    bash "$DOTFILES/script/check-skill-collisions.sh" "$target" || status=1
  fi
  bash "$DOTFILES/script/check-skill-refs.sh" "$target" || status=1
  return "$status"
}

# A machine link into a linked git worktree makes branch code live for every session (#761).
check_machine_links() {
  local link dir top main own="" status=0
  # A test HOME links into the checkout under test, which may itself be a worktree.
  if test_home; then
    own=$(cd "$TEMPLATE_DIR" && cd "$(git rev-parse --show-toplevel 2>/dev/null)" 2>/dev/null && pwd -P) || own=
  fi
  for link in "$HOME/.claude"/* "$HOME/.claude/agents"/* "$HOME/.claude/hooks"/* "$HOME/.claude/bin"/* \
    "$HOME/.claude/skills"/* "$HOME/.agents/skills"/*; do
    [ -L "$link" ] && [ -e "$link" ] || continue
    if [ -d "$link" ]; then
      dir=$(cd "$link" && pwd -P) || continue
    else
      dir=$(python3 -c 'import os, sys; print(os.path.dirname(os.path.realpath(sys.argv[1])))' "$link") || continue
    fi
    main=$(worktree_main "$dir") || continue
    top=$(cd "$dir" && cd "$(git rev-parse --show-toplevel)" && pwd -P) || continue
    [ "$top" != "$own" ] || continue
    echo "agent-team: machine link $link points into worktree $top; rerun machine from the main checkout $main" >&2
    status=1
  done
  return "$status"
}

# User level roles and session-start.md are rendered copies. A copy that differs from its
# rendered template (or is still a link to the raw template) is stale until machine reruns.
check_machine_copies() {
  local src dst status=0 rel
  for src in "$TEMPLATE_DIR/.claude/agents/"*.md "$TEMPLATE_DIR/.claude/hooks/session-start.md"; do
    rel=${src#"$TEMPLATE_DIR/.claude/"}
    dst="$HOME/.claude/$rel"
    [ -f "$src" ] || continue
    [ -e "$dst" ] || [ -L "$dst" ] || continue
    if [ -L "$dst" ] || ! render_user_level "$src" | cmp -s - "$dst"; then
      echo "agent-team: stale copy $dst; rerun machine" >&2
      status=1
    fi
  done
  return "$status"
}

cmd_check() {
  local targets=() pinned=0 project_only=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) shift ;;
      --pinned) pinned=1; shift ;;
      # Host checks (machine links and copies) belong to this host, not to the project under check.
      --project-only) project_only=1; shift ;;
      -h|--help) usage 0 ;;
      -*) die "unknown check option: $1" 2 ;;
      *) targets+=("$1"); shift ;;
    esac
  done
  [ "${#targets[@]}" -gt 0 ] || targets=(".")
  require_templates

  local status=0 raw rc
  for raw in "${targets[@]}"; do
    rc=0
    if [ "$pinned" -eq 1 ]; then
      check_pinned "$raw" || rc=$?
    else
      check_project "$raw" || rc=$?
    fi
    [ "$rc" -le "$status" ] || status=$rc
  done
  if [ "$project_only" -eq 0 ] && [ "$pinned" -eq 0 ]; then
    check_machine_links || status=$(( status > 1 ? status : 1 ))
    check_machine_copies || status=$(( status > 1 ? status : 1 ))
  fi
  return "$status"
}

cmd_all() {
  local dry_args=()
  local arg
  for arg in "$@"; do
    [ "$arg" = "--dry-run" ] && dry_args+=(--dry-run)
  done
  cmd_machine ${dry_args[@]+"${dry_args[@]}"}
  cmd_project "$@"
}

sub=${1:-}
[ -n "$sub" ] || usage 2
shift || true

case "$sub" in
  machine) cmd_machine "$@" ;;
  project|sync) cmd_project "$@" ;;
  check) cmd_check "$@" ;;
  all) cmd_all "$@" ;;
  -h|--help) usage 0 ;;
  *) die "unknown subcommand: $sub" 2 ;;
esac
