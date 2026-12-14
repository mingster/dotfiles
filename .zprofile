# Login zsh (#2588): run after /etc/zprofile, so the managed toolchains stay first.
# Managed toolchains go first (#2588): ~/.bun/bin and the asdf shims ahead of the system /usr/bin node and bun.
# Login zsh also reads .zprofile, where path_helper can reorder PATH, so that file repeats this block.
for d in "$HOME/.bun/bin" "${ASDF_DATA_DIR:-$HOME/.asdf}/shims"; do
  [ -d "$d" ] && PATH="$d:$(printf '%s' "$PATH" | tr ':' '\n' | grep -vxF "$d" | paste -sd: -)"
done
export PATH
