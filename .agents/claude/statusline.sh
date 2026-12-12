#!/bin/bash

# Read JSON input once
input=$(cat)

# Save the weekly rate limits for script/usage-gate.py (Claude Code sends them to subscribers)
rl=$(echo "$input" | jq -c '.rate_limits // empty' 2>/dev/null)
if [ -n "$rl" ]; then
  mkdir -p "$HOME/.claude/state/usage-gate"
  echo "$rl" | jq -c --argjson t "$(date +%s)" '. + {_written_at: $t}' \
    > "$HOME/.claude/state/usage-gate/claude-rate-limits.json.tmp" 2>/dev/null \
    && mv "$HOME/.claude/state/usage-gate/claude-rate-limits.json.tmp" "$HOME/.claude/state/usage-gate/claude-rate-limits.json"
  # First reading of the local day: the gate's start-of-day baseline for "used today"
  day="$HOME/.claude/state/usage-gate/claude-day-start.json"
  if [ "$(jq -r '._date // empty' "$day" 2>/dev/null)" != "$(date +%F)" ]; then
    echo "$rl" | jq -c --argjson t "$(date +%s)" --arg d "$(date +%F)" '. + {_written_at: $t, _date: $d}' \
      > "$day.tmp" 2>/dev/null && mv "$day.tmp" "$day"
  fi
fi

# Extract current directory
cwd=$(echo "$input" | jq -r '.workspace.current_dir // .cwd // empty' 2>/dev/null)
[ -n "$cwd" ] || cwd="$PWD"

# Extract model name
model=$(echo "$input" | jq -r '.model.display_name // .model // empty' 2>/dev/null)
[ -n "$model" ] || model="Neon"

# Extract context percentage
ctx_pct=$(echo "$input" | jq -r '.context_window.used_percentage // 0' 2>/dev/null | cut -d. -f1)
[ -n "$ctx_pct" ] || ctx_pct=0

# Directory, with $HOME shortened to ~ (like the shell prompt)
dir="${cwd/#$HOME/~}"

# Color the context percentage based on usage
if [ "$ctx_pct" -ge 60 ]; then
  ctx_color='\033[01;31m' # red
elif [ "$ctx_pct" -ge 40 ]; then
  ctx_color='\033[01;33m' # yellow
else
  ctx_color='\033[01;32m' # green
fi

printf '\033[90m[%s]\033[00m \033[01;36m%s\033[00m | ctx: %b%s%%\033[00m' \
  "$model" "$dir" "$ctx_color" "$ctx_pct"
