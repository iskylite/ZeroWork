set -eu
p=$1 mode=$2 old_size=$3 new_size=$4 expected_stamp=$5
fail() { printf 'ZWFILEERROR1 %s\n' "$1" >&2; exit 1; }
stamp() {
  stat -c '%d:%i:%s:%Y:%Z:%a:%u:%g:%h' "$1" 2>/dev/null ||
  stat -f '%d:%i:%z:%m:%c:%Lp:%u:%g:%l' "$1" 2>/dev/null
}
metadata() {
  value=$(stamp "$1") || return 1
  saved_ifs=$IFS
  IFS=:
  set -- $value
  IFS=$saved_ifs
  printf '%s:%s:%s' "$6" "$7" "$8"
}
parent=${p%/*} base=${p##*/}
[ -n "$parent" ] || parent=/
cd -P "$parent" || fail InvalidParent
p=./$base
[ ! -L "$p" ] || fail SymlinkUnsupported
umask 077
tmp=$(mktemp -d ./.zerowork-file.XXXXXXXX) || fail TemporaryFileFailed
cleanup() {
  rm -f "$tmp/before" "$tmp/new/$base"
  rmdir "$tmp/new" 2>/dev/null || :
  rmdir "$tmp" 2>/dev/null || :
}
trap cleanup 0
trap 'exit 1' 1 2 15
read_exact() {
  size=$1 out=$2
  if [ "$size" -eq 0 ]; then
    : > "$out" || return 1
    return 0
  fi
  # Never use `head -c` on a non-seekable pipe: buffered stdio read-ahead
  # consumes bytes belonging to the subsequent payload. Use unbuffered os.read
  # via python3 when present, else GNU dd iflag=fullblock, else POSIX dd bs=1.
  if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import os, sys
rem = int(sys.argv[1])
out = sys.argv[2]
with open(out, "wb") as f:
    while rem > 0:
        chunk = os.read(0, 65536 if rem > 65536 else rem)
        if not chunk:
            sys.exit(1)
        f.write(chunk)
        rem -= len(chunk)
' "$size" "$out" || return 1
  elif dd iflag=fullblock count=0 </dev/null >/dev/null 2>&1; then
    blocks=$((size / 4096))
    rem=$((size % 4096))
    : > "$out" || return 1
    if [ "$blocks" -gt 0 ]; then
      dd ibs=4096 obs=4096 iflag=fullblock count="$blocks" >> "$out" 2>/dev/null || return 1
    fi
    if [ "$rem" -gt 0 ]; then
      dd ibs=1 obs=1 count="$rem" >> "$out" 2>/dev/null || return 1
    fi
  else
    dd bs=1 count="$size" > "$out" 2>/dev/null || return 1
  fi
}
mkdir "$tmp/new" || fail TemporaryFileFailed
candidate=$tmp/new/$base
read_exact "$old_size" "$tmp/before" || fail TemporaryFileFailed
actual_size=$(wc -c < "$tmp/before") || fail TemporaryFileFailed
[ "$actual_size" -eq "$old_size" ] || fail IncompleteInput
if [ "$mode" = replace ]; then
  [ -f "$p" ] && [ ! -L "$p" ] || fail SourceChanged
  [ -w "$p" ] || fail FileNotWritable
  [ "$(stamp "$p")" = "$expected_stamp" ] || fail SourceChanged
  cmp -s "$tmp/before" "$p" || fail SourceChanged
  # cp -p must succeed: ownership/mode preservation is never silently dropped.
  if cp --version >/dev/null 2>&1; then
    cp --preserve=all "$p" "$candidate" || fail MetadataPreservationFailed
  else
    cp -p "$p" "$candidate" || fail MetadataPreservationFailed
  fi
  [ "$(metadata "$p")" = "$(metadata "$candidate")" ] || fail MetadataPreservationFailed
else
  [ ! -e "$p" ] && [ ! -L "$p" ] || fail PathAlreadyExists
  if command -v link >/dev/null 2>&1; then
    link_mode=link
  elif ln --version 2>/dev/null | grep -q 'GNU coreutils'; then
    link_mode=ln_T
  elif command -v python3 >/dev/null 2>&1; then
    link_mode=python
  else
    fail ExclusiveCommitUnsupported
  fi
fi
read_exact "$new_size" "$candidate" || fail TemporaryFileFailed
actual_size=$(wc -c < "$candidate") || fail TemporaryFileFailed
[ "$actual_size" -eq "$new_size" ] || fail IncompleteInput
[ "$(dd bs=1 count=1 2>/dev/null | wc -c)" -eq 0 ] || fail InvalidInput
if [ "$mode" = replace ]; then
  [ ! -L "$p" ] && [ -f "$p" ] || fail SourceChanged
  [ "$(stamp "$p")" = "$expected_stamp" ] || fail SourceChanged
  cmp -s "$tmp/before" "$p" || fail SourceChanged
  # Destination is the pinned working directory, never a raced target directory.
  mv -f "$candidate" . || fail CommitFailed
else
  # link(2) fails if the exact destination exists, including a directory.
  case "$link_mode" in
    link) link "$candidate" "$p" || fail ExclusiveCommitFailed ;;
    ln_T) ln -T "$candidate" "$p" || fail ExclusiveCommitFailed ;;
    python) python3 -c 'import os, sys; os.link(sys.argv[1], sys.argv[2])' "$candidate" "$p" || fail ExclusiveCommitFailed ;;
    *) fail ExclusiveCommitUnsupported ;;
  esac
fi
printf 'ZWCOMMIT1\n'
