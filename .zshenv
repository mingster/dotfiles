# Environment for every zsh. Machine specific or private lines go in ~/.zshenv.local.
export BUN_FEATURE_FLAG_DISABLE_IPV6=1
export HOMEBREW_NO_ANALYTICS=1
export HOMEBREW_NO_ENV_HINTS=1
export npm_config_prefix="$HOME/.node_modules"
# Homebrew and /usr/local/bin go on PATH before user bins and ~/.asdf/shims so non-interactive SSH resolves asdf (#3139).
for d in /usr/local/bin /opt/homebrew/bin "$HOME/.node_modules/bin" "$HOME/.yarn/bin" "$HOME/.grok/bin" "$HOME/.antigravity-ide/antigravity-ide/bin"; do
  [ -d "$d" ] && case ":$PATH:" in *":$d:"*) ;; *) PATH="$d${PATH:+:$PATH}" ;; esac
done
export PATH

# Tell tools the terminal does 24 bit color. SSH sessions often send TERM without COLORTERM or TERM_PROGRAM.
if [ -z "${COLORTERM:-}" ]; then
  case "${TERM:-}" in
    ""|dumb) ;;
    *)
      case "${TERM:-}:${TERM_PROGRAM:-}" in
        *kitty*|*ghostty*|*iTerm*|*256color*|*direct*|*wezterm*|*WezTerm*) export COLORTERM=truecolor ;;
      esac
      ;;
  esac
fi

[ -f "$HOME/.zshenv.local" ] && . "$HOME/.zshenv.local"

# Android SDK: set ANDROID_HOME and extend PATH only when the directory exists.
# Placed after .zshenv.local so a custom ANDROID_HOME set there wins.
# Zero effect on machines without Android SDK installed.
if [ -z "${ANDROID_HOME:-}" ]; then
  case "$(uname -s 2>/dev/null)" in
    Darwin) _as="$HOME/Library/Android/sdk" ;;
    *)      _as="$HOME/Android/Sdk" ;;
  esac
  [ -d "$_as" ] && export ANDROID_HOME="$_as"
  unset _as
fi
if [ -n "${ANDROID_HOME:-}" ]; then
  for d in \
    "$ANDROID_HOME/cmdline-tools/latest/bin" \
    "$ANDROID_HOME/platform-tools" \
    "$ANDROID_HOME/emulator"; do
    [ -d "$d" ] && case ":$PATH:" in *":$d:"*) ;; *) PATH="$d:$PATH" ;; esac
  done
  export PATH
fi

# Managed toolchains go first (#2588): ~/.bun/bin and the asdf shims ahead of the system /usr/bin node and bun.
# Login zsh also reads .zprofile, where path_helper can reorder PATH, so that file repeats this block.
for d in "$HOME/.bun/bin" "${ASDF_DATA_DIR:-$HOME/.asdf}/shims"; do
  [ -d "$d" ] && PATH="$d:$(printf '%s' "$PATH" | tr ':' '\n' | grep -vxF "$d" | paste -sd: -)"
done
export PATH
