#!/usr/bin/env bash
# muggle-shots-share.sh: copy ONLY validated full-resolution screenshots/*.png from a Muggle #1
# walk folder into a clean Muggle #2 walk folder's shared-screenshots/ and generate a neutral
# shared-screenshots/manifest.tsv (seq, file, unit, screen, width, height, sha256) (#3155, refs #3147).
#
# Usage:
#   script/muggle-shots-share.sh <walk-1-dir> <walk-2-dir> [--from <host>]
#
# Never copies report.md, brief.md, non-PNG files, symlinks, or subdirectories.
# Never downscales or re-encodes PNGs.
# Refuses non-PNG files, malformed filenames, verdict words in filenames, or a dirty target slot.
set -euo pipefail

usage() {
  echo "Usage: muggle-shots-share.sh <walk-1-dir> <walk-2-dir> [--from <host>]" >&2
  exit "${1:-2}"
}

die() {
  echo "muggle-shots-share: $*" >&2
  exit "${2:-1}"
}

from_host=''
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --from)
      [ $# -ge 2 ] || die "--from requires a host name" 2
      from_host=$2
      shift 2
      ;;
    --from=*)
      from_host=${1#--from=}
      [ -n "$from_host" ] || die "--from requires a host name" 2
      shift
      ;;
    -h|--help)
      usage 0
      ;;
    --)
      shift
      while [ $# -gt 0 ]; do args+=("$1"); shift; done
      ;;
    -*)
      die "unknown option: $1" 2
      ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done

[ "${#args[@]}" -eq 2 ] || usage 2
walk1_raw=${args[0]}
walk2_raw=${args[1]}

if [ -n "$from_host" ]; then
  [[ "$from_host" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "invalid --from host: $from_host" 2
fi

check_safe_path_arg() { # <label> <value>
  local label=$1 val=$2
  [ -n "$val" ] || die "empty $label path" 2
  case "$val" in
    .|*$'\n'*|*$'\r'*|*$'\t'*) die "refused: invalid $label path" 2 ;;
  esac
  case "/$val/" in
    */../*) die "refused: $label path contains traversal: $val" 2 ;;
  esac
}

expand_local_tilde() { # <path>
  case "$1" in
    '~') printf '%s' "$HOME" ;;
    '~'/*) printf '%s/%s' "$HOME" "${1#\~/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

check_safe_path_arg "walk-1-dir" "$walk1_raw"
check_safe_path_arg "walk-2-dir" "$walk2_raw"

walk2_path=$(expand_local_tilde "$walk2_raw")
while [ "$walk2_path" != "/" ] && [ "${walk2_path%/}" != "$walk2_path" ]; do
  walk2_path=${walk2_path%/}
done
[ -n "$walk2_path" ] && [ "$walk2_path" != "/" ] || die "invalid walk-2-dir: $walk2_raw" 2

walk2_name=$(basename "$walk2_path")
slot2_dir=$(dirname "$walk2_path")

case "$walk2_name" in
  ''|.|..|.claude|archive|*/*) die "invalid target walk folder name: $walk2_name" 2 ;;
esac
[[ "$walk2_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid target walk folder name: $walk2_name" 2

[ ! -L "$slot2_dir" ] || die "refused: target slot is a symlink: $slot2_dir" 1
[ -d "$slot2_dir" ] || die "refused: target slot does not exist: $slot2_dir" 1
slot2_real=$(cd -P "$slot2_dir" && pwd -P)

# Guard target slot cleanliness: fail closed if anything sits in the slot outside .claude/ and <walk-2-name>/.
for entry in "$slot2_real"/* "$slot2_real"/.[!.]* "$slot2_real"/..?*; do
  [ -e "$entry" ] || [ -L "$entry" ] || continue
  base=${entry##*/}
  if [ -L "$entry" ]; then
    die "refused: target slot $slot2_real contains symlink: $base" 1
  fi
  case "$base" in
    .claude)
      [ -d "$entry" ] || die "refused: target slot $slot2_real has non-directory .claude" 1
      ;;
    "$walk2_name")
      [ -d "$entry" ] || die "refused: target walk path $entry is not a directory" 1
      ;;
    *)
      die "refused: target slot $slot2_real holds unexpected entry outside .claude/ and $walk2_name/: $base" 1
      ;;
  esac
done

walk2_target="$slot2_real/$walk2_name"
if [ -d "$walk2_target" ]; then
  for child in "$walk2_target"/* "$walk2_target"/.[!.]* "$walk2_target"/..?*; do
    [ -e "$child" ] || [ -L "$child" ] || continue
    cbase=${child##*/}
    if [ -L "$child" ]; then
      die "refused: target walk folder $walk2_target contains symlink: $cbase" 1
    fi
    case "$cbase" in
      shared-screenshots)
        [ -d "$child" ] || die "refused: $child is not a directory" 1
        for sub in "$child"/* "$child"/.[!.]* "$child"/..?*; do
          [ -e "$sub" ] || [ -L "$sub" ] || continue
          [ ! -L "$sub" ] || die "refused: existing shared-screenshots contains symlink: ${sub##*/}" 1
        done
        ;;
      screenshots)
        [ -d "$child" ] || die "refused: $child is not a directory" 1
        for sub in "$child"/* "$child"/.[!.]* "$child"/..?*; do
          if [ -e "$sub" ] || [ -L "$sub" ]; then
            die "refused: target walk folder $walk2_target already has entries in screenshots/" 1
          fi
        done
        ;;
      *)
        die "refused: target walk folder $walk2_target holds unexpected entry: $cbase" 1
        ;;
    esac
  done
fi

work_dir=$(mktemp -d)
target_tmp=''
target_backup=''
created_walk2=0
cleanup() {
  if [ -n "$target_tmp" ] && [ -e "$target_tmp" ]; then
    rm -rf -- "$target_tmp" 2>/dev/null || true
  fi
  if [ -n "$target_backup" ] && [ -e "$target_backup" ] && [ ! -e "$walk2_target/shared-screenshots" ]; then
    mv -- "$target_backup" "$walk2_target/shared-screenshots" 2>/dev/null || true
  fi
  if [ "$created_walk2" -eq 1 ] && [ -d "$walk2_target" ] && [ ! -e "$walk2_target/shared-screenshots" ]; then
    rmdir -- "$walk2_target" 2>/dev/null || true
  fi
  rm -rf -- "$work_dir" 2>/dev/null || true
}
trap cleanup EXIT

shots_src=''
if [ -z "$from_host" ]; then
  walk1_path=$(expand_local_tilde "$walk1_raw")
  while [ "$walk1_path" != "/" ] && [ "${walk1_path%/}" != "$walk1_path" ]; do
    walk1_path=${walk1_path%/}
  done
  [ -n "$walk1_path" ] && [ "$walk1_path" != "/" ] || die "invalid walk-1-dir: $walk1_raw" 2
  [ ! -L "$walk1_path" ] || die "refused: source walk folder is a symlink: $walk1_path" 1
  [ -d "$walk1_path" ] || die "refused: source walk folder does not exist: $walk1_path" 1
  walk1_real=$(cd -P "$walk1_path" && pwd -P)
  if [ "$walk1_real" = "$walk2_target" ] || [ "$walk1_real" = "$slot2_real" ]; then
    die "refused: source and target walk directories must differ" 1
  fi
  shots_src="$walk1_real/screenshots"
  [ ! -L "$shots_src" ] || die "refused: source screenshots folder is a symlink: $shots_src" 1
  [ -d "$shots_src" ] || die "refused: source screenshots folder does not exist: $shots_src" 1
else
  stage_tar="$work_dir/remote-shots.tar"
  ssh_err="$work_dir/ssh.err"
  stage_in="$work_dir/remote-shots"
  mkdir -p "$stage_in"

  IFS= read -r -d '' remote_body <<'REMOTE_EOF' || true
set -euo pipefail
case "$walk1_raw" in
  '~') walk1=$HOME ;;
  '~'/*) walk1="$HOME/${walk1_raw#\~/}" ;;
  *) walk1=$walk1_raw ;;
esac
while [ "$walk1" != "/" ] && [ "${walk1%/}" != "$walk1" ]; do
  walk1=${walk1%/}
done
[ -n "$walk1" ] && [ "$walk1" != "/" ] || { echo "refused: invalid remote walk-1-dir: $walk1_raw" >&2; exit 1; }
[ ! -L "$walk1" ] || { echo "refused: remote source walk folder is a symlink: $walk1" >&2; exit 1; }
[ -d "$walk1" ] || { echo "refused: remote source walk folder does not exist: $walk1" >&2; exit 1; }
shots="$walk1/screenshots"
[ ! -L "$shots" ] || { echo "refused: remote screenshots folder is a symlink: $shots" >&2; exit 1; }
[ -d "$shots" ] || { echo "refused: remote screenshots folder does not exist: $shots" >&2; exit 1; }
files=()
for entry in "$shots"/* "$shots"/.[!.]* "$shots"/..?*; do
  [ -e "$entry" ] || [ -L "$entry" ] || continue
  base=${entry##*/}
  if [ -L "$entry" ]; then
    echo "refused: symlink not allowed in screenshots/: $base" >&2
    exit 1
  fi
  if [ ! -f "$entry" ]; then
    echo "refused: non-file entry not allowed in screenshots/: $base" >&2
    exit 1
  fi
  case "$base" in
    [A-Za-z0-9]*.png) files+=("$base") ;;
    *.png)
      echo "refused: filename does not match <seq>-<unit>-<screen>.png: $base" >&2
      exit 1
      ;;
    *)
      echo "refused: non-PNG file in screenshots/: $base" >&2
      exit 1
      ;;
  esac
done
[ "${#files[@]}" -gt 0 ] || { echo "refused: no PNG screenshots found in $shots" >&2; exit 1; }
COPYFILE_DISABLE=1 tar -cf - -C "$shots" "${files[@]}"
REMOTE_EOF
  remote_script=$(printf 'walk1_raw=%q\n%s\n' "$walk1_raw" "$remote_body")
  if ! ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$from_host" bash -s <<<"$remote_script" >"$stage_tar" 2>"$ssh_err"; then
    err_msg=$(cat "$ssh_err" 2>/dev/null || true)
    [ -n "$err_msg" ] && printf '%s\n' "$err_msg" >&2
    die "failed to fetch screenshots from $from_host:$walk1_raw" 1
  fi

  python3 - "$stage_tar" "$stage_in" <<'PY' || exit 1
import os
import sys
import tarfile

tar_path, out_dir = sys.argv[1], sys.argv[2]
if not os.path.isfile(tar_path) or os.path.getsize(tar_path) == 0:
    print("muggle-shots-share: refused: remote screenshot archive is empty", file=sys.stderr)
    sys.exit(1)

seen = set()
try:
    with tarfile.open(tar_path, "r:*") as tf:
        members = tf.getmembers()
        if not members:
            print("muggle-shots-share: refused: remote screenshot archive has no entries", file=sys.stderr)
            sys.exit(1)
        for member in members:
            raw_name = member.name
            norm = raw_name[2:] if raw_name.startswith("./") else raw_name
            if not member.isreg():
                print(f"muggle-shots-share: refused: remote archive contains non-regular entry: {raw_name}", file=sys.stderr)
                sys.exit(1)
            if not norm or "/" in norm or "\\" in norm or norm.startswith(".") or norm in (".", ".."):
                print(f"muggle-shots-share: refused: remote archive contains unsafe path: {raw_name}", file=sys.stderr)
                sys.exit(1)
            if not norm.endswith(".png"):
                print(f"muggle-shots-share: refused: non-PNG file in remote archive: {norm}", file=sys.stderr)
                sys.exit(1)
            if norm in seen:
                print(f"muggle-shots-share: refused: duplicate entry in remote archive: {norm}", file=sys.stderr)
                sys.exit(1)
            seen.add(norm)
            src = tf.extractfile(member)
            if src is None:
                print(f"muggle-shots-share: refused: cannot read remote entry: {norm}", file=sys.stderr)
                sys.exit(1)
            dest = os.path.join(out_dir, norm)
            with open(dest, "wb") as dst:
                while True:
                    chunk = src.read(65536)
                    if not chunk:
                        break
                    dst.write(chunk)
except tarfile.TarError as exc:
    print(f"muggle-shots-share: refused: invalid remote screenshot archive: {exc}", file=sys.stderr)
    sys.exit(1)
PY
  shots_src="$stage_in"
fi

stage_out="$work_dir/shared-screenshots"
mkdir -p "$stage_out"

count=$(python3 - "$shots_src" "$stage_out" <<'PY'
from __future__ import annotations
import hashlib
import os
import re
import stat
import struct
import sys
import zlib

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
NAME_RE = re.compile(r"^([0-9]+)-([A-Za-z0-9][A-Za-z0-9_]*)-([A-Za-z0-9](?:[A-Za-z0-9_-]*[A-Za-z0-9])?)\.png$")

VERDICT_WORDS = frozenset({
    "pass", "passed", "passing",
    "fail", "failed", "failing", "failure",
    "hold", "held", "verdict",
    "ok", "okay", "good", "bad", "great", "poor", "worse", "worst",
    "clean", "approved", "approve", "rejected", "reject",
    "blocker", "blocking", "blocked",
    "stuck", "lost", "annoyed", "annoying",
    "confused", "confusing", "confusion",
    "frustrated", "frustrating", "overwhelming", "overwhelmed",
    "cluttered", "ugly", "jargon", "unclear",
    "misleading", "lying", "unusable",
    "friction", "finding", "findings",
    "suspect", "suspicious", "weird", "terrible", "awful", "horrible",
    "bug", "buggy", "defect", "defects",
    "broken", "wrong", "deadend", "trap", "bluff",
    "p0", "p1", "p2", "p3", "sev0", "sev1", "sev2", "sev3",
    "warn", "warning", "issue", "problem", "flaw",
    "fix", "fixme", "todo", "hack", "slop",
})

VERDICT_PHRASES = frozenset({
    ("dead", "end"),
    ("not", "run"),
    ("looks", "good"),
    ("too", "hard"),
    ("too", "busy"),
    ("no", "bug"),
    ("no", "issue"),
    ("no", "problem"),
    ("must", "fix"),
    ("needs", "fix"),
})


def fail(msg: str) -> None:
    print(f"muggle-shots-share: {msg}", file=sys.stderr)
    sys.exit(1)


def split_tokens(segment: str) -> list[str]:
    split = re.sub(r"([a-z0-9])([A-Z])", r"\1-\2", segment)
    split = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1-\2", split)
    return [tok for tok in re.split(r"[-_]+", split.lower()) if tok]


def check_verdict_words(filename: str, unit: str, screen: str) -> None:
    toks = split_tokens(unit) + split_tokens(screen)
    for tok in toks:
        if tok in VERDICT_WORDS:
            fail(f"refused: filename contains verdict word '{tok}': {filename}")
    for first, second in zip(toks, toks[1:]):
        if (first, second) in VERDICT_PHRASES:
            fail(f"refused: filename contains verdict phrase '{first}-{second}': {filename}")


def parse_png(data: bytes, filename: str) -> tuple[int, int]:
    if len(data) < 33 or data[:8] != PNG_SIGNATURE:
        fail(f"refused: file is not a valid PNG: {filename}")
    pos = 8
    total = len(data)
    width = 0
    height = 0
    saw_ihdr = False
    saw_idat = False
    saw_iend = False
    while pos < total:
        if pos + 12 > total:
            fail(f"refused: truncated PNG chunk in {filename}")
        chunk_len = struct.unpack(">I", data[pos:pos + 4])[0]
        chunk_type = data[pos + 4:pos + 8]
        data_start = pos + 8
        data_end = data_start + chunk_len
        crc_end = data_end + 4
        if crc_end > total:
            fail(f"refused: truncated PNG chunk payload in {filename}")
        chunk_data = data[data_start:data_end]
        expected_crc = struct.unpack(">I", data[data_end:crc_end])[0]
        actual_crc = zlib.crc32(chunk_type + chunk_data) & 0xFFFFFFFF
        if actual_crc != expected_crc:
            fail(f"refused: corrupt PNG CRC in {filename}")
        if not saw_ihdr:
            if chunk_type != b"IHDR" or chunk_len != 13:
                fail(f"refused: invalid PNG IHDR chunk in {filename}")
            width, height = struct.unpack(">II", chunk_data[:8])
            if width <= 0 or height <= 0:
                fail(f"refused: non-positive PNG dimensions in {filename}")
            saw_ihdr = True
        elif chunk_type == b"IDAT":
            saw_idat = True
        elif chunk_type == b"IEND":
            if chunk_len != 0:
                fail(f"refused: invalid PNG IEND chunk in {filename}")
            saw_iend = True
            pos = crc_end
            break
        pos = crc_end
    if not (saw_ihdr and saw_idat and saw_iend) or pos != total:
        fail(f"refused: incomplete or trailing data in PNG: {filename}")
    return width, height


src_dir, out_dir = sys.argv[1], sys.argv[2]
entries = sorted(os.listdir(src_dir))
if not entries:
    fail(f"refused: no PNG screenshots found in {src_dir}")

rows = []
for name in entries:
    full_path = os.path.join(src_dir, name)
    if os.path.islink(full_path):
        fail(f"refused: symlink not allowed in screenshots/: {name}")
    st = os.lstat(full_path)
    if not stat.S_ISREG(st.st_mode):
        fail(f"refused: non-file entry not allowed in screenshots/: {name}")
    if not name.endswith(".png"):
        fail(f"refused: non-PNG file in screenshots/: {name}")
    match = NAME_RE.match(name)
    if not match:
        fail(f"refused: filename does not match <seq>-<unit>-<screen>.png: {name}")
    seq, unit, screen = match.group(1), match.group(2), match.group(3)
    check_verdict_words(name, unit, screen)
    with open(full_path, "rb") as fh:
        raw = fh.read()
    width, height = parse_png(raw, name)
    digest = hashlib.sha256(raw).hexdigest()
    out_path = os.path.join(out_dir, name)
    with open(out_path, "wb") as dst:
        dst.write(raw)
    os.chmod(out_path, 0o644)
    rows.append((int(seq), seq, name, unit, screen, width, height, digest))

rows.sort(key=lambda r: (r[0], r[1], r[2]))
manifest_path = os.path.join(out_dir, "manifest.tsv")
with open(manifest_path, "w", encoding="utf-8", newline="\n") as mf:
    mf.write("seq\tfile\tunit\tscreen\twidth\theight\tsha256\n")
    for _, seq, name, unit, screen, width, height, digest in rows:
        mf.write(f"{seq}\t{name}\t{unit}\t{screen}\t{width}\t{height}\t{digest}\n")
os.chmod(manifest_path, 0o644)
print(len(rows))
PY
)

if [ ! -d "$walk2_target" ]; then
  created_walk2=1
  mkdir -p "$walk2_target" || die "cannot create target walk folder $walk2_target" 1
fi
target_tmp=$(mktemp -d "$walk2_target/.shared-screenshots.tmp.XXXXXX") || die "cannot create staging folder in $walk2_target" 1
cp -p "$stage_out"/* "$target_tmp"/ || die "cannot stage shared screenshots into $walk2_target" 1

final_dir="$walk2_target/shared-screenshots"
if [ -d "$final_dir" ]; then
  target_backup="$walk2_target/.shared-screenshots.old.$$"
  mv -- "$final_dir" "$target_backup" || die "cannot replace existing $final_dir" 1
fi
if ! mv -- "$target_tmp" "$final_dir"; then
  die "cannot move staged screenshots into $final_dir" 1
fi
target_tmp=''
if [ -n "$target_backup" ] && [ -d "$target_backup" ]; then
  rm -rf -- "$target_backup" || true
  target_backup=''
fi

echo "muggle-shots-share: copied $count PNG(s) and wrote $final_dir/manifest.tsv"
