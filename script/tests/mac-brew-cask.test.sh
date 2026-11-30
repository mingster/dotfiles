#!/usr/bin/env bash
# mac/bin/brew-cask.sh needs bash (select) and names the cask it uninstalls (#2182).
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
script="$root/mac/bin/brew-cask.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL $1"; exit 1; }

[ "$(head -n1 "$script")" = "#!/bin/bash" ] || fail "first line must be #!/bin/bash, got $(head -n1 "$script")"

# Stub brew: one cask with an update. The cache folder lives in the temp dir.
mkdir -p "$tmp/bin" "$tmp/cache"
cat >"$tmp/bin/brew" <<STUB
#!/bin/sh
case "\$1" in
  --cache) echo "$tmp/cache" ;;
  list) echo mycask ;;
  info) printf 'mycask: 1.0\nhttps://example.test\nNot installed\n' ;;
  *) echo "brew \$*" ;;
esac
STUB
chmod +x "$tmp/bin/brew"

out=$(echo 1 | PATH="$tmp/bin:$PATH" bash "$script" 2>&1) || fail "script exited non-zero: $out"
echo "$out" | grep -q 'Uninstalling mycask' || fail "expected 'Uninstalling mycask', got: $out"
echo "ok: mac brew-cask"
