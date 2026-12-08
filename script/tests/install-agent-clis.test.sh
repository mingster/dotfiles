#!/usr/bin/env bash
# install-agent-clis.sh tests. Usage (#1588): --help and bad arguments install nothing and touch no rc file.
# Rc handling (#1542): a tracked rc is restored after a vendor append, an unexpected tracked edit fails,
# an untracked rc is reported, and install_claude.sh skips the installer when claude is already on PATH.
# Real agy detection, grok install, independent installs and the final --version check (#2157)
# use new_cli_case below.
# the installer payload, or put on PATH only for the already-installed case). No network.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
# shellcheck source=lib/asdf-pin.sh
. "$(dirname "$0")/lib/asdf-pin.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tests=0

mkdir "$work/bin" "$work/home"
for stub in curl claude agy grok copilot; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\n' "$stub" "$work" > "$work/bin/$stub"
  chmod +x "$work/bin/$stub"
done
: > "$work/calls"
printf 'original\n' > "$work/home/.zshrc"

run() { # <args...>: sets out, err, ec
  ec=0
  HOME="$work/home" PATH="$work/bin:/usr/bin:/bin" bash "$root/script/install-agent-clis.sh" "$@" \
    >"$work/out" 2>"$work/err" || ec=$?
}

check() { # <label> <condition exit status>
  if [[ $2 != 0 ]]; then
    printf 'FAIL: %s\n  stdout: %s\n  stderr: %s\n' "$1" "$(cat "$work/out")" "$(cat "$work/err")" >&2
    exit 1
  fi
  tests=$((tests + 1))
}

for flag in -h --help; do
  run "$flag"
  check "$flag exits 0" "$ec"
  check "$flag prints Usage:" "$(grep -q '^Usage:' "$work/out"; echo $?)"
  check "$flag calls no stub" "$([[ ! -s $work/calls ]]; echo $?)"
  check "$flag leaves rc file" "$([[ $(cat "$work/home/.zshrc") == original ]]; echo $?)"
done
for bad in --bogus --dry-run extra; do
  run "$bad"
  check "$bad exits 2" "$([[ $ec == 2 ]]; echo $?)"
  check "$bad prints Usage: on stderr" "$(grep -q '^Usage:' "$work/err"; echo $?)"
  check "$bad calls no stub" "$([[ ! -s $work/calls ]]; echo $?)"
done
run --help extra
check "--help with more arguments exits 2" "$([[ $ec == 2 ]]; echo $?)"

# Rc cases. Each case dir holds bin/ (stubs), home/ (.zshrc symlinked into the checkout) and
# dotfiles/ (a git checkout whose index tracks .zshrc). The stub curl prints <case>/payload, which
# the installer runs as the vendor installer.
new_case() { # <case dir>
  local d=$1
  mkdir -p "$d/bin" "$d/home" "$d/dotfiles/script" "$d/dotfiles/bin"
  cp "$root/script/install_claude.sh" "$d/dotfiles/script/"
  cp "$root/bin/agy" "$d/dotfiles/bin/agy"
  printf 'original\n' > "$d/dotfiles/.zshrc"
  git -C "$d/dotfiles" init -q
  git -C "$d/dotfiles" add .zshrc
  ln -s "$d/dotfiles/.zshrc" "$d/home/.zshrc"
  printf '#!/usr/bin/env bash\necho "curl $*" >> "%s/calls"\ncat "%s/payload"\n' "$d" "$d" > "$d/bin/curl"
  for stub in agy grok copilot; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\n' "$stub" "$d" > "$d/bin/$stub"
  done
  chmod +x "$d/bin"/*
  : > "$d/calls"
}

write_payload() { # <case dir> <shell lines...>: installs a claude on PATH, then runs the lines
  local d=$1
  shift
  {
    echo 'mkdir -p "$HOME/.local/bin"'
    echo 'printf "#!/usr/bin/env bash\necho claude 1.0\n" > "$HOME/.local/bin/claude"'
    echo 'chmod +x "$HOME/.local/bin/claude"'
    printf '%s\n' "$@"
  } > "$d/payload"
}

run_installer() { # <case dir>: sets out, err, ec. PATH is the stub dir plus /usr/bin (git, python3); no host bin dirs.
  local d=$1
  ec=0
  env -u ZDOTDIR -u ASDF_DATA_DIR -u AGENT_STATE_DIR HOME="$d/home" DOTFILES="$d/dotfiles" \
    PATH="$d/bin:/usr/bin:/bin" \
    bash "$root/script/install-agent-clis.sh" >"$work/out" 2>"$work/err" || ec=$?
}

# Vendor appends to a tracked rc: the rc is restored to its original bytes.
new_case "$work/append"
write_payload "$work/append" 'printf "export VENDOR_PATH=1\n" >> "$HOME/.zshrc"'
run_installer "$work/append"
check "append: exits 0" "$ec"
check "append: prints restore message" \
  "$(grep -q '^install-agent-clis: removed vendor additions from tracked rc' "$work/out"; echo $?)"
check "append: tracked rc has original bytes" \
  "$(printf 'original\n' | cmp -s - "$work/append/dotfiles/.zshrc"; echo $?)"
check "append: home rc is still a symlink" "$([[ -L $work/append/home/.zshrc ]]; echo $?)"

# Vendor overwrites a tracked rc with bytes that do not start with the original: fail, do not restore.
new_case "$work/overwrite"
write_payload "$work/overwrite" 'printf "replaced\n" > "$HOME/.zshrc"'
run_installer "$work/overwrite"
check "overwrite: exits non-zero" "$([[ $ec != 0 ]]; echo $?)"
check "overwrite: reports unexpected rc edit on stderr" \
  "$(grep -q '^install-agent-clis: unexpected rc edit' "$work/err"; echo $?)"

# Vendor replaces the symlink with a regular file that starts with the original bytes: the symlink check fails it.
new_case "$work/symlink"
write_payload "$work/symlink" 'rm "$HOME/.zshrc"' 'printf "original\nVENDOR\n" > "$HOME/.zshrc"'
run_installer "$work/symlink"
check "replaced symlink: exits non-zero" "$([[ $ec != 0 ]]; echo $?)"
check "replaced symlink: reports unexpected rc edit on stderr" \
  "$(grep -q '^install-agent-clis: unexpected rc edit' "$work/err"; echo $?)"

# Vendor touches an rc outside dotfiles: report it and still exit 0.
new_case "$work/untracked"
write_payload "$work/untracked" 'printf "export VENDOR=1\n" >> "$HOME/.bashrc"'
run_installer "$work/untracked"
check "untracked: exits 0" "$ec"
check "untracked: reports the untracked rc" \
  "$(grep -q '^install-agent-clis: vendor touched untracked rc outside dotfiles:' "$work/out"; echo $?)"
check "untracked: tracked rc unchanged" \
  "$(printf 'original\n' | cmp -s - "$work/untracked/dotfiles/.zshrc"; echo $?)"

# claude already on PATH: install_claude.sh exits 0 and never runs the curl installer.
new_case "$work/preinstalled"
printf '#!/usr/bin/env bash\necho "claude $*" >> "%s/calls"\n' "$work/preinstalled" > "$work/preinstalled/bin/claude"
chmod +x "$work/preinstalled/bin/claude"
ec=0
env -u ZDOTDIR HOME="$work/preinstalled/home" PATH="$work/preinstalled/bin:/usr/bin:/bin" \
  bash "$root/script/install_claude.sh" >"$work/out" 2>"$work/err" || ec=$?
check "claude on PATH: install_claude exits 0" "$ec"
check "claude on PATH: reports already in PATH" \
  "$(grep -q '^install_claude: claude already in PATH' "$work/out"; echo $?)"
check "claude on PATH: no curl call" "$(! grep -q '^curl' "$work/preinstalled/calls"; echo $?)"

# #2157 cases. new_cli_case builds a case with only a curl stub: the stub logs the URL and prints
# <case>/payload.<claude|agy|grok> for claude.ai, antigravity.google and x.ai. The repo wrapper
# bin/agy sits in dotfiles/bin, which is on PATH, so it must never count as a real agy.
mk_payload() { # <case dir> <tool> <bin dir expr> <body line>: installer payload that creates the tool
  printf 'mkdir -p "%s"\nprintf "#!/usr/bin/env bash\\n%s\\n" > "%s/%s"\nchmod +x "%s/%s"\n' \
    "$3" "$4" "$3" "$2" "$3" "$2" > "$1/payload.$2"
}

new_cli_case() { # <case dir>
  local d=$1
  mkdir -p "$d/bin" "$d/home" "$d/dotfiles/script" "$d/dotfiles/bin"
  cp "$root/script/install_claude.sh" "$d/dotfiles/script/"
  cp "$root/bin/agy" "$d/dotfiles/bin/agy"
  cat > "$d/bin/curl" <<STUB
#!/usr/bin/env bash
echo "curl \$*" >> "$d/calls"
case "\$*" in
  *claude.ai*) cat "$d/payload.claude" ;;
  *antigravity.google*) cat "$d/payload.agy" ;;
  *x.ai*) cat "$d/payload.grok" ;;
esac
STUB
  printf '#!/usr/bin/env bash\necho "GitHub Copilot CLI 1.0.0."\n' > "$d/bin/copilot"
  chmod +x "$d/bin/curl" "$d/bin/copilot"
  : > "$d/calls"
  mk_payload "$d" claude '$HOME/.local/bin' 'echo claude 1.0'
  mk_payload "$d" agy '$HOME/.local/bin' 'echo agy 1.0'
  mk_payload "$d" grok '$HOME/.grok/bin' 'echo grok 1.0'
}

run_cli() { # <case dir> [extra PATH dir]: PATH has the repo wrapper dir
  local d=$1
  ec=0
  env -u ZDOTDIR -u ASDF_DATA_DIR -u AGENT_STATE_DIR HOME="$d/home" DOTFILES="$d/dotfiles" \
    PATH="$d/bin:$d/dotfiles/bin:${2:+$2:}/usr/bin:/bin" \
    bash "$root/script/install-agent-clis.sh" >"$work/out" 2>"$work/err" || ec=$?
}

# Only the wrapper on PATH: the agy installer runs, grok is installed, all three print a version.
new_cli_case "$work/wrapper"
run_cli "$work/wrapper"
check "wrapper only: exits 0" "$ec"
check "wrapper only: agy installer ran" "$(grep -q 'antigravity.google' "$work/wrapper/calls"; echo $?)"
check "wrapper only: grok installer ran" "$(grep -q 'x.ai/cli/install.sh' "$work/wrapper/calls"; echo $?)"
for tool in claude agy grok; do
  check "wrapper only: $tool version line" "$(grep -q "^install-agent-clis: $tool ok ($tool 1.0)" "$work/out"; echo $?)"
done

# A real agy and a grok in ~/.grok/bin are already installed: neither installer runs.
new_cli_case "$work/present"
mkdir -p "$work/present/real" "$work/present/home/.grok/bin"
printf '#!/usr/bin/env bash\necho agy 2.0\n' > "$work/present/real/agy"
printf '#!/usr/bin/env bash\necho grok 2.0\n' > "$work/present/home/.grok/bin/grok"
chmod +x "$work/present/real/agy" "$work/present/home/.grok/bin/grok"
run_cli "$work/present" "$work/present/real"
check "present: exits 0" "$ec"
check "present: no agy installer" "$(! grep -q 'antigravity.google' "$work/present/calls"; echo $?)"
check "present: no grok installer for ~/.grok/bin grok" "$(! grep -q 'x.ai' "$work/present/calls"; echo $?)"
check "present: grok version line" "$(grep -q 'grok ok (grok 2.0)' "$work/out"; echo $?)"

# agy in ~/.antigravity/antigravity/bin (where its installer puts it) counts as present, and a
# multi-line --version does not abort the script.
new_cli_case "$work/agydir"
mkdir -p "$work/agydir/home/.antigravity/antigravity/bin"
printf '#!/usr/bin/env bash\nprintf "agy 3.0\\nbuild 9\\n"\n' > "$work/agydir/home/.antigravity/antigravity/bin/agy"
chmod +x "$work/agydir/home/.antigravity/antigravity/bin/agy"
run_cli "$work/agydir"
check "agy dir: exits 0" "$ec"
check "agy dir: no agy installer" "$(! grep -q 'antigravity.google' "$work/agydir/calls"; echo $?)"
check "agy dir: first version line only" "$(grep -q '^install-agent-clis: agy ok (agy 3.0)$' "$work/out"; echo $?)"
check "agy dir: grok line still printed" "$(grep -q 'grok ok' "$work/out"; echo $?)"

# An installer leaves a tool that cannot run: exit non-zero and name it.
new_cli_case "$work/brokengrok"
mk_payload "$work/brokengrok" grok '$HOME/.grok/bin' 'exit 1'
run_cli "$work/brokengrok"
check "broken grok: exits non-zero" "$([[ $ec != 0 ]]; echo $?)"
check "broken grok: names grok on stderr" \
  "$(grep -q '^install-agent-clis: not runnable after install: grok$' "$work/err"; echo $?)"
new_cli_case "$work/brokenagy"
mk_payload "$work/brokenagy" agy '$HOME/.local/bin' 'exit 1'
run_cli "$work/brokenagy"
check "broken agy: exits non-zero" "$([[ $ec != 0 ]]; echo $?)"
check "broken agy: names agy only" \
  "$(grep -q '^install-agent-clis: not runnable after install: agy$' "$work/err"; echo $?)"

# The claude installer fails: agy and grok still install and print a version; claude is named.
new_cli_case "$work/brokenclaude"
printf 'exit 1\n' > "$work/brokenclaude/payload.claude"
run_cli "$work/brokenclaude"
check "broken claude: exits non-zero" "$([[ $ec != 0 ]]; echo $?)"
check "broken claude: agy installer ran" "$(grep -q 'antigravity.google' "$work/brokenclaude/calls"; echo $?)"
check "broken claude: grok installer ran" "$(grep -q 'x.ai/cli/install.sh' "$work/brokenclaude/calls"; echo $?)"
for tool in agy grok; do
  check "broken claude: $tool version line" "$(grep -q "^install-agent-clis: $tool ok ($tool 1.0)" "$work/out"; echo $?)"
done
check "broken claude: names claude only" \
  "$(grep -q '^install-agent-clis: not runnable after install: claude$' "$work/err"; echo $?)"

# The agy download fails (curl exits non-zero) and grok's installed tool cannot run: grok is still
# installed and both are named.
new_cli_case "$work/twofail"
sed -i.bak 's|\*antigravity.google\*) cat .*|*antigravity.google*) exit 22 ;;|' "$work/twofail/bin/curl"
mk_payload "$work/twofail" grok '$HOME/.grok/bin' 'exit 1'
run_cli "$work/twofail"
check "two fail: exits non-zero" "$([[ $ec != 0 ]]; echo $?)"
check "two fail: reports the agy installer failure" \
  "$(grep -q '^install-agent-clis: agy installer failed$' "$work/err"; echo $?)"
check "two fail: grok installer ran" "$(grep -q 'x.ai/cli/install.sh' "$work/twofail/calls"; echo $?)"
check "two fail: claude version line" "$(grep -q '^install-agent-clis: claude ok (claude 1.0)' "$work/out"; echo $?)"
check "two fail: names agy and grok" \
  "$(grep -q '^install-agent-clis: not runnable after install: agy grok$' "$work/err"; echo $?)"

# Run with the SSH variables set: agy (its version check and its installer) never sees them.
# The installed stub agy fails when any is set, and the installer payload records what it saw.
new_cli_case "$work/ssh"
cat > "$work/ssh/payload.agy" <<'PAYLOAD'
echo "installer ssh=${SSH_CONNECTION-unset},${SSH_TTY-unset},${SSH_CLIENT-unset}" >> "$HOME/ssh-seen"
mkdir -p "$HOME/.local/bin"
printf '#!/usr/bin/env bash\necho "agy ssh=${SSH_CONNECTION-unset},${SSH_TTY-unset},${SSH_CLIENT-unset}" >> "$HOME/ssh-seen"\n[ -z "${SSH_CONNECTION-}${SSH_TTY-}${SSH_CLIENT-}" ] || exit 1\necho agy 1.0\n' > "$HOME/.local/bin/agy"
chmod +x "$HOME/.local/bin/agy"
PAYLOAD
SSH_CONNECTION='10.0.0.1 1 10.0.0.2 22' SSH_TTY=/dev/ttys009 SSH_CLIENT='10.0.0.1 1 22' run_cli "$work/ssh"
check "ssh: exits 0" "$ec"
check "ssh: agy version line" "$(grep -q '^install-agent-clis: agy ok (agy 1.0)' "$work/out"; echo $?)"
check "ssh: installer and agy saw no SSH variables" \
  "$([[ $(sort -u "$work/ssh/home/ssh-seen") == $'agy ssh=unset,unset,unset\ninstaller ssh=unset,unset,unset' ]]; echo $?)"

# #2406: claude, grok and copilot follow the coordinator's versions; agy is only reported.
# versioned <path> <version file> <--version format>: a CLI that records every other call and takes the new version.
versioned() {
  cat > "$1" <<STUB
#!/usr/bin/env bash
if [ "\$1" = --version ]; then printf '$3\n' "\$(cat "$2")"; exit 0; fi
echo "\$(basename "\$0") \$*" >> "$(dirname "$2")/calls"
[ -n "\${STUCK-}" ] || printf '%s' "\${*: -1}" | sed 's/.*@//' > "$2"
STUB
  chmod +x "$1"
}
align_case() { # <case dir> <claude> <agy> <grok> <copilot>
  local d=$1
  new_cli_case "$d"
  mkdir -p "$d/real" "$d/home/agent-state"
  printf '%s' "$2" > "$d/claude.v"; printf '%s' "$3" > "$d/agy.v"; printf '%s' "$4" > "$d/grok.v"; printf '%s' "$5" > "$d/copilot.v"
  versioned "$d/bin/claude" "$d/claude.v" '%s (Claude Code)'
  versioned "$d/real/agy" "$d/agy.v" '%s'
  versioned "$d/bin/grok" "$d/grok.v" 'grok %s (abc123)'
  versioned "$d/bin/copilot" "$d/copilot.v" 'GitHub Copilot CLI %s.'
  printf '#!/usr/bin/env bash\necho "npm $*" >> "%s/calls"\nprintf "%%s" "${*: -1}" | sed "s/.*@//" > "%s/copilot.v"\n' "$d" "$d" > "$d/bin/npm"
  chmod +x "$d/bin/npm"
  printf '{"host":"not-this-host","tools":{"claude":"2.0.0","agy":"3.0.0","grok":"4.0.0","copilot":"5.0.0"}}\n' > "$d/home/agent-state/fleet-floor.json"
}
# A copilot installed by npm lives under node_modules, which is how the script tells it from the Homebrew cask.
npm_copilot() { # <case dir>
  mkdir -p "$1/lib/node_modules/@github/copilot"
  mv "$1/bin/copilot" "$1/lib/node_modules/@github/copilot/npm-loader.js"
  ln -s "$1/lib/node_modules/@github/copilot/npm-loader.js" "$1/bin/copilot"
}

d=$work/align; align_case "$d" 1.0.0 1.0.0 1.0.0 1.0.0; npm_copilot "$d"
run_cli "$d" "$d/real"
check "align: exits 0" "$ec"
check "align: claude installs the target" "$(grep -qx 'claude install 2.0.0' "$d/calls"; echo $?)"
check "align: grok updates to the target" "$(grep -qx 'grok update --version 4.0.0' "$d/calls"; echo $?)"
check "align: copilot installs the target through npm" "$(grep -qx 'npm install -g @github/copilot@5.0.0' "$d/calls"; echo $?)"
check "align: agy is never updated" "$(! grep -q '^agy \|antigravity.google' "$d/calls"; echo $?)"
check "align: agy mismatch is reported" "$(grep -q '^install-agent-clis: agy mismatch: have 1.0.0, want 3.0.0' "$work/out"; echo $?)"

d=$work/aligned; align_case "$d" 2.0.0 3.0.0 4.0.0 5.0.0
run_cli "$d" "$d/real"
check "aligned: exits 0" "$ec"
check "aligned: nothing is changed" "$([[ ! -s $d/calls ]]; echo $?)"
check "aligned: no mismatch line" "$(! grep -q mismatch "$work/out"; echo $?)"

d=$work/stuck; align_case "$d" 1.0.0 3.0.0 4.0.0 5.0.0
STUCK=1 run_cli "$d" "$d/real"
check "stuck: an update that changes nothing exits 1" "$([[ $ec == 1 ]]; echo $?)"
check "stuck: names claude" "$(grep -q '^install-agent-clis: version not aligned: claude$' "$work/err"; echo $?)"

# The Homebrew cask cannot pin a version: an older copilot takes the latest, a newer one is only reported.
d=$work/cask; align_case "$d" 2.0.0 3.0.0 4.0.0 6.0.0
run_cli "$d" "$d/real"
check "newer cask copilot: exits 0, nothing changed" "$([[ $ec == 0 && ! -s $d/calls ]]; echo $?)"
check "newer cask copilot: reported" "$(grep -q '^install-agent-clis: copilot mismatch: have 6.0.0, want 5.0.0' "$work/out"; echo $?)"
d=$work/caskold; align_case "$d" 2.0.0 3.0.0 4.0.0 1.0.0
STUCK=1 run_cli "$d" "$d/real"
check "older cask copilot: runs copilot update" "$(grep -qx 'copilot update' "$d/calls"; echo $?)"
check "older cask copilot: still reported, exit 0" "$([[ $ec == 0 ]] && grep -q 'copilot mismatch' "$work/out"; echo $?)"

# The coordinator is the reference: its own floor file never moves it. An env target still does.
d=$work/coord; align_case "$d" 9.0.0 9.0.0 9.0.0 9.0.0
sed -i.bak "s/not-this-host/$(hostname -s)/" "$d/home/agent-state/fleet-floor.json"
run_cli "$d" "$d/real"
check "coordinator: nothing is changed" "$([[ $ec == 0 && ! -s $d/calls ]]; echo $?)"
AGENT_CLI_CLAUDE_VERSION=7.0.0 run_cli "$d" "$d/real"
check "env target wins" "$(grep -qx 'claude install 7.0.0' "$d/calls"; echo $?)"

# A missing copilot is installed at the target with npm when there is no brew.
d=$work/nocopilot; align_case "$d" 2.0.0 3.0.0 4.0.0 5.0.0
rm "$d/bin/copilot"
if ! PATH=/usr/bin:/bin command -v brew copilot >/dev/null; then
  printf '#!/usr/bin/env bash\necho "npm $*" >> "%s/calls"\nprintf "#!/bin/sh\\necho GitHub Copilot CLI 5.0.0.\\n" > "%s/bin/copilot"\nchmod +x "%s/bin/copilot"\n' "$d" "$d" "$d" > "$d/bin/npm"
  run_cli "$d" "$d/real"
  check "missing copilot: npm installs the target" "$([[ $ec == 0 ]] && grep -qx 'npm install -g @github/copilot@5.0.0' "$d/calls"; echo $?)"
fi

printf 'PASS: %s tests\n' "$tests"
