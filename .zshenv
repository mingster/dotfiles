# Environment for every zsh. Machine specific or private lines go in ~/.zshenv.local.
export BUN_FEATURE_FLAG_DISABLE_IPV6=1
export HOMEBREW_NO_ANALYTICS=1
export HOMEBREW_NO_ENV_HINTS=1
export npm_config_prefix="$HOME/.node_modules"
for d in "$HOME/.node_modules/bin" "$HOME/.yarn/bin" "$HOME/.grok/bin" "$HOME/.antigravity-ide/antigravity-ide/bin"; do
  [ -d "$d" ] && case ":$PATH:" in *":$d:"*) ;; *) PATH="$d:$PATH" ;; esac
done
export PATH

# Tell tools the terminal does 24 bit color. Kitty and its peers reach us over ssh with TERM set but no COLORTERM.
if [ -z "${COLORTERM:-}" ]; then
  case "${TERM:-}:${TERM_PROGRAM:-}" in
    *kitty*|*ghostty*|*iTerm*) export COLORTERM=truecolor ;;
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
