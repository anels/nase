#!/usr/bin/env bash
# Regression tests for transactional workspace restore.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/restore-workspace.py"
TMPROOT=$(mktemp -d)
failures=0
source "$ROOT/tests/lib/assert.sh"
trap 'rm -rf "$TMPROOT"' EXIT

SEVEN_ZIP=$(command -v 7z 2>/dev/null || command -v 7zz 2>/dev/null || true)
assert_cmd "real 7z binary is available" test -n "$SEVEN_ZIP"

make_zip() {
  local source=$1 destination=$2
  if command -v zip >/dev/null 2>&1; then
    (cd "$source" && zip -qr "$destination" .)
  else
    (cd "$source" && "$SEVEN_ZIP" a -tzip -bso0 -bsp0 "$destination" . >/dev/null)
  fi
}

skips=0
skip() {
  printf 'SKIP  %s\n' "$1"
  skips=$((skips + 1))
}
# Git Bash without native symlink support makes `ln -s` copy the target.
if ln -s probe-target "$TMPROOT/symlink-probe" 2>/dev/null && [ -L "$TMPROOT/symlink-probe" ]; then
  SYMLINKS=1
else
  SYMLINKS=0
fi
rm -rf "$TMPROOT/symlink-probe"

# Restore must work with the environment a user actually has, Windows included.
unset NASE_WEAK_LOCK

case_dir="$TMPROOT/flat"
mkdir -p "$case_dir/root/workspace" "$case_dir/source/kb"
printf 'old\n' > "$case_dir/root/workspace/local-only.md"
printf 'context\n' > "$case_dir/source/context.md"
printf 'knowledge\n' > "$case_dir/source/kb/a.md"
make_zip "$case_dir/source" "$case_dir/flat.zip"
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/flat.zip" --manifest-out "$case_dir/manifest.json" > "$case_dir/inspect.out"
assert_cmd "flat zip shape is inspected" test "$(jq -r .payload_shape "$case_dir/manifest.json")" = flat
assert_cmd "local deletion preview is persisted" test "$(jq -r '.local_only[0]' "$case_dir/manifest.json")" = local-only.md
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" > "$case_dir/apply.out"
snapshot=$(jq -r .snapshot "$case_dir/apply.out")
assert_cmd "flat zip restores content" test "$(cat "$case_dir/root/workspace/context.md")" = context
assert_cmd "non-empty workspace is renamed into snapshot" test "$(cat "$snapshot/workspace/local-only.md")" = old
assert_cmd "successful apply removes journal" test ! -e "$case_dir/root/.nase-restore/transaction.json"

case_dir="$TMPROOT/wrapped"
mkdir -p "$case_dir/root" "$case_dir/source/workspace/kb"
printf 'wrapped\n' > "$case_dir/source/workspace/context.md"
printf 'value\n' > "$case_dir/source/workspace/kb/a.md"
make_zip "$case_dir/source" "$case_dir/wrapped.zip"
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/wrapped.zip" --manifest-out "$case_dir/manifest.json" >/dev/null
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" > "$case_dir/apply.out"
assert_cmd "wrapped zip restores missing workspace" test "$(cat "$case_dir/root/workspace/context.md")" = wrapped
assert_cmd "missing workspace needs no snapshot" test "$(jq -r .snapshot "$case_dir/apply.out")" = null

case_dir="$TMPROOT/empty"
mkdir -p "$case_dir/root/workspace" "$case_dir/source"
printf 'empty-start\n' > "$case_dir/source/context.md"
make_zip "$case_dir/source" "$case_dir/archive.zip"
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.zip" --manifest-out "$case_dir/manifest.json" >/dev/null
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" > "$case_dir/apply.out"
assert_cmd "empty workspace restores without snapshot" test "$(jq -r .snapshot "$case_dir/apply.out")" = null

case_dir="$TMPROOT/sevenzip"
mkdir -p "$case_dir/root" "$case_dir/source/workspace/kb"
printf 'seven\n' > "$case_dir/source/workspace/context.md"
printf 'archive\n' > "$case_dir/source/workspace/kb/a.md"
(cd "$case_dir/source" && "$SEVEN_ZIP" a -t7z "$case_dir/archive.7z" workspace >/dev/null)
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.7z" --manifest-out "$case_dir/manifest.json" >/dev/null
assert_cmd "7z metadata Path is not treated as a member" bash -c '! jq -e --arg archive "$1" '\''any(.members[]; .archive_path == $archive)'\'' "$2" >/dev/null' _ "$case_dir/archive.7z" "$case_dir/manifest.json"
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" >/dev/null
assert_cmd "real 7z payload restores" test "$(cat "$case_dir/root/workspace/context.md")" = seven

# expect_damaged <name> <archive>: the archive lists cleanly but its data is damaged.
expect_damaged() {
  local name=$1 archive=$2 rc
  mkdir -p "$case_dir/root/workspace"
  printf 'old\n' > "$case_dir/root/workspace/context.md"
  python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$archive" --manifest-out "$case_dir/manifest.json" >/dev/null
  assert_cmd "$name inspects" test "$?" = 0
  python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" >/dev/null 2> "$case_dir/err"
  rc=$?
  assert_cmd "$name exits 2 (rc=$rc)" test "$rc" = 2
  assert_cmd "$name reports an error" test "$(head -c 7 "$case_dir/err")" = "ERROR: "
  assert_cmd "$name leaves the workspace alone" test "$(cat "$case_dir/root/workspace/context.md")" = old
  assert_cmd "$name leaves no partial files" test -z "$(find "$case_dir" -maxdepth 1 -name '.root-restore-*')"
}

# overwrite <file> <offset>
overwrite() {
  printf '\377\377\377\377\377\377\377\377' | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}

# The member data of a zip starts after the 30-byte header, the name and the extra field.
zip_data_offset() {
  local name_length extra_length
  read -r name_length extra_length < <(od -An -tu2 -j26 -N4 "$1")
  echo $((30 + name_length + extra_length))
}

case_dir="$TMPROOT/damaged-zip"
mkdir -p "$case_dir/source"
seq 1 2000 > "$case_dir/source/context.md"
make_zip "$case_dir/source" "$case_dir/archive.zip"
overwrite "$case_dir/archive.zip" "$(zip_data_offset "$case_dir/archive.zip")"
expect_damaged "zip with a broken stream" "$case_dir/archive.zip"

case_dir="$TMPROOT/damaged-zip-crc"
mkdir -p "$case_dir/source"
printf 'new context\n' > "$case_dir/source/context.md"
make_zip "$case_dir/source" "$case_dir/archive.zip"
overwrite "$case_dir/archive.zip" "$(zip_data_offset "$case_dir/archive.zip")"
expect_damaged "zip with a wrong checksum" "$case_dir/archive.zip"

# zipfile raises an error type of its own for these two, not BadZipFile.
case_dir="$TMPROOT/damaged-zip-zstd"
mkdir -p "$case_dir"
python3 - "$case_dir/archive.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_ZSTANDARD) as archive:
    archive.writestr("context.md", "new context\n" * 500)
PY
overwrite "$case_dir/archive.zip" "$(zip_data_offset "$case_dir/archive.zip")"
expect_damaged "zip with a broken zstd stream" "$case_dir/archive.zip"

case_dir="$TMPROOT/encrypted-zip"
mkdir -p "$case_dir"
python3 - "$case_dir/archive.zip" <<'PY'
import pathlib, sys, zipfile
path = pathlib.Path(sys.argv[1])
with zipfile.ZipFile(path, "w") as archive:
    archive.writestr("context.md", "new context\n")
data = bytearray(path.read_bytes())
data[6] |= 1  # the encryption flag, in the member header and in the directory
data[data.index(b"PK\x01\x02") + 8] |= 1
path.write_bytes(data)
PY
expect_damaged "encrypted zip" "$case_dir/archive.zip"

case_dir="$TMPROOT/damaged-7z"
mkdir -p "$case_dir/source/workspace"
printf 'new context\n' > "$case_dir/source/workspace/context.md"
(cd "$case_dir/source" && "$SEVEN_ZIP" a -t7z "$case_dir/archive.7z" workspace >/dev/null)
overwrite "$case_dir/archive.7z" 34
expect_damaged "7z with damaged data" "$case_dir/archive.7z"

case_dir="$TMPROOT/pending-journal"
mkdir -p "$case_dir/root/workspace" "$case_dir/root/.nase-restore" "$case_dir/source"
printf 'old\n' > "$case_dir/root/workspace/context.md"
printf 'new\n' > "$case_dir/source/context.md"
printf '{}\n' > "$case_dir/root/.nase-restore/transaction.json"
make_zip "$case_dir/source" "$case_dir/archive.zip"
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.zip" --manifest-out "$case_dir/manifest.json" >/dev/null
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" >/dev/null 2> "$case_dir/err"
assert_cmd "apply refuses while a restore journal is pending" test "$?" = 2
assert_contains "pending journal points at recover" "$case_dir/err" "restore journal already exists; run recover"
assert_cmd "pending journal is kept" test "$(cat "$case_dir/root/.nase-restore/transaction.json")" = '{}'
assert_cmd "pending journal leaves the workspace alone" test "$(cat "$case_dir/root/workspace/context.md")" = old

case_dir="$TMPROOT/drift"
mkdir -p "$case_dir/root/workspace" "$case_dir/source"
printf 'old\n' > "$case_dir/root/workspace/context.md"
printf 'new\n' > "$case_dir/source/context.md"
make_zip "$case_dir/source" "$case_dir/archive.zip"
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.zip" --manifest-out "$case_dir/manifest.json" >/dev/null
printf 'changed\n' > "$case_dir/root/workspace/context.md"
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" > "$case_dir/workspace.out" 2> "$case_dir/workspace.err"
workspace_rc=$?
assert_cmd "workspace drift rejects apply" test "$workspace_rc" = 2
assert_contains "workspace drift explains re-inspect" "$case_dir/workspace.err" "workspace changed after inspect"
printf 'old\n' > "$case_dir/root/workspace/context.md"
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.zip" --manifest-out "$case_dir/manifest.json" >/dev/null
printf 'tamper' >> "$case_dir/archive.zip"
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" > "$case_dir/archive.out" 2> "$case_dir/archive.err"
archive_rc=$?
assert_cmd "archive drift rejects apply" test "$archive_rc" = 2
assert_contains "archive drift explains re-inspect" "$case_dir/archive.err" "archive changed after inspect"

python3 - "$TMPROOT" <<'PY'
import stat
import sys
import zipfile
from pathlib import Path

root = Path(sys.argv[1]) / "unsafe"
root.mkdir()
cases = {
    "traversal": ["../escape"],
    "absolute": ["/absolute"],
    "unc": [r"\\server\share\x"],
    "drive": [r"C:\escape"],
    "duplicate": ["same", "./same"],
    "case": ["Readme", "README"],
    "file-dir": ["a", "a/b"],
    "mixed": ["workspace/context.md", "kb/a.md"],
}
for name, members in cases.items():
    with zipfile.ZipFile(root / f"{name}.zip", "w") as archive:
        for member in members:
            archive.writestr(member, b"x")
with zipfile.ZipFile(root / "symlink.zip", "w") as archive:
    info = zipfile.ZipInfo("link")
    info.create_system = 3
    info.external_attr = (stat.S_IFLNK | 0o777) << 16
    archive.writestr(info, b"target")
PY
for archive in "$TMPROOT"/unsafe/*.zip; do
  name=$(basename "$archive")
  root="$TMPROOT/unsafe-root-${name%.zip}"
  mkdir -p "$root"
  python3 "$SCRIPT" inspect --root "$root" --archive "$archive" --manifest-out "$root/manifest.json" > "$root/out" 2> "$root/err"
  rc=$?
  assert_cmd "unsafe archive is rejected: $name" test "$rc" = 2
done

assert_contains "file-directory conflict is named in the rejection" "$TMPROOT/unsafe-root-file-dir/err" "file-directory conflict"

case_dir="$TMPROOT/nested-workspace"
mkdir -p "$case_dir/root"
cp "$TMPROOT/unsafe/mixed.zip" "$case_dir/nase-backup-20261224-010203.zip"
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/nase-backup-20261224-010203.zip" --manifest-out "$case_dir/manifest.json" > "$case_dir/inspect.out" 2>&1
assert_cmd "backup that holds a folder named workspace is inspected as flat" test "$(jq -r .payload_shape "$case_dir/manifest.json" 2>/dev/null)" = flat
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" > "$case_dir/apply.out" 2>&1
assert_cmd "backup that holds a folder named workspace restores it in place" test "$(cat "$case_dir/root/workspace/workspace/context.md" 2>/dev/null)" = x
assert_cmd "backup that holds a folder named workspace restores its siblings" test "$(cat "$case_dir/root/workspace/kb/a.md" 2>/dev/null)" = x

case_dir="$TMPROOT/wrapped-backup-name"
mkdir -p "$case_dir/root"
cp "$TMPROOT/wrapped/wrapped.zip" "$case_dir/nase-backup-20261224-010203.zip"
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/nase-backup-20261224-010203.zip" --manifest-out "$case_dir/manifest.json" >/dev/null
assert_cmd "wrapped archive with a backup name stays wrapped" test "$(jq -r .payload_shape "$case_dir/manifest.json")" = wrapped

case_dir="$TMPROOT/many"
mkdir -p "$case_dir/root"
python3 - "$case_dir/many.zip" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1], "w") as archive:
    for index in range(20000):
        archive.writestr(f"d{index % 200}/f{index}.md", b"x")
PY
start=$SECONDS
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/many.zip" --manifest-out "$case_dir/manifest.json" >/dev/null 2> "$case_dir/err"
inspect_rc=$?
elapsed=$((SECONDS - start))
assert_cmd "20k-member archive inspects" test "$inspect_rc" = 0
assert_cmd "20k-member inspect stays near-linear (took ${elapsed}s)" test "$elapsed" -lt 30

case_dir="$TMPROOT/mtime-zip"
mkdir -p "$case_dir/root"
python3 - "$case_dir/archive.zip" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1], "w") as archive:
    info = zipfile.ZipInfo("efforts/old.md", date_time=(2025, 3, 1, 12, 0, 0))
    archive.writestr(info, b"x")
PY
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.zip" --manifest-out "$case_dir/manifest.json" >/dev/null
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" >/dev/null
expected=$(python3 -c 'import time; print(int(time.mktime((2025, 3, 1, 12, 0, 0, 0, 0, -1))))')
actual=$(python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$case_dir/root/workspace/efforts/old.md")
assert_cmd "zip restore keeps the member's stored mtime" test "$actual" = "$expected"

# Apple's zip stores UTF-8 names without the UTF-8 flag. The placeholder has the same
# byte length as the real name, so swapping it in leaves every offset valid.
case_dir="$TMPROOT/unflagged-name"
mkdir -p "$case_dir/root"
python3 - "$case_dir/archive.zip" <<'PY'
import pathlib
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1], "w") as archive:
    archive.writestr("kb/@@.md", b"accent\n")
path = pathlib.Path(sys.argv[1])
path.write_bytes(path.read_bytes().replace(b"kb/@@.md", "kb/é.md".encode("utf-8")))
PY
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.zip" --manifest-out "$case_dir/manifest.json" >/dev/null
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" >/dev/null
restored=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1], "kb", "é.md").read_text(), end="")' "$case_dir/root/workspace" 2>/dev/null)
assert_cmd "zip restore reads a UTF-8 name stored without the UTF-8 flag" test "$restored" = accent

case_dir="$TMPROOT/mtime-7z"
mkdir -p "$case_dir/root" "$case_dir/source/efforts"
printf 'x\n' > "$case_dir/source/efforts/old.md"
touch -t 202503011200 "$case_dir/source/efforts/old.md"
(cd "$case_dir/source" && "$SEVEN_ZIP" a -t7z "$case_dir/archive.7z" . >/dev/null)
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.7z" --manifest-out "$case_dir/manifest.json" >/dev/null
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" >/dev/null
expected=$(python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$case_dir/source/efforts/old.md")
actual=$(python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$case_dir/root/workspace/efforts/old.md")
assert_cmd "7z restore keeps the member's stored mtime" test "$actual" = "$expected"

case_dir="$TMPROOT/non-ascii-7z"
mkdir -p "$case_dir/root"
python3 - "$case_dir/source/kb" <<'PY'
import sys
from pathlib import Path

folder = Path(sys.argv[1])
folder.mkdir(parents=True)
for name in ("会议.md", "café.md"):
    (folder / name).write_text("meeting\n", encoding="utf-8")
PY
(cd "$case_dir/source" && "$SEVEN_ZIP" a -t7z "$case_dir/archive.7z" . >/dev/null)
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.7z" --manifest-out "$case_dir/manifest.json" > "$case_dir/inspect.out" 2>&1
assert_cmd "7z manifest holds the non-ASCII names" jq -e '[.members[].path] | contains(["kb/会议.md", "kb/café.md"])' "$case_dir/manifest.json"
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" > "$case_dir/apply.out" 2>&1
assert_cmd "7z restores a non-ASCII name" test "$(cat "$case_dir/root/workspace/kb/会议.md" 2>/dev/null)" = meeting

case_dir="$TMPROOT/attributes-7z"
mkdir -p "$case_dir/root"
python3 - "$case_dir/source" <<'PY'
import ctypes
import sys
from pathlib import Path

source = Path(sys.argv[1])
source.mkdir()
(source / "read-only.md").write_text("kept\n", encoding="utf-8")
(source / "read-only.md").chmod(0o444)
(source / "hidden").mkdir()
(source / "hidden" / "note.md").write_text("found\n", encoding="utf-8")
if sys.platform == "win32":
    for name in ("hidden", "hidden/note.md"):
        if not ctypes.windll.kernel32.SetFileAttributesW(str(source / name), 0x2):
            raise ctypes.WinError()
PY
(cd "$case_dir/source" && "$SEVEN_ZIP" a -t7z "$case_dir/archive.7z" . >/dev/null)
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/archive.7z" --manifest-out "$case_dir/manifest.json" > "$case_dir/inspect.out" 2>&1
assert_cmd "7z with read-only and hidden members inspects" test "$?" = 0
assert_cmd "7z hidden folder is typed as a directory" jq -e '.members[] | select(.path == "hidden") | .type == "directory"' "$case_dir/manifest.json"
python3 "$SCRIPT" apply --root "$case_dir/root" --manifest "$case_dir/manifest.json" > "$case_dir/apply.out" 2>&1
assert_cmd "7z restores a read-only file" test "$(cat "$case_dir/root/workspace/read-only.md" 2>/dev/null)" = kept
assert_cmd "7z restores a hidden folder" test "$(cat "$case_dir/root/workspace/hidden/note.md" 2>/dev/null)" = found

# Patching the stored attribute value gives a link member without symlink support here.
case_dir="$TMPROOT/link-attributes"
mkdir -p "$case_dir/root" "$case_dir/source"
printf 'target' > "$case_dir/source/link"
(cd "$case_dir/source" && "$SEVEN_ZIP" a -t7z -mhc=off "$case_dir/plain.7z" link >/dev/null)
python3 - "$case_dir" <<'PY'
import struct
import sys
import zlib
from pathlib import Path

base = Path(sys.argv[1])
plain = (base / "plain.7z").read_bytes()
offset, size = struct.unpack_from("<QQ", plain, 12)
start, end = 32 + offset, 32 + offset + size
field = plain.rindex(b"\x15\x06\x01\x00", start, end) + 4
for name, attributes in {
    "windows-link": 0x00000420,
    "unix-link": 0xA1FF8020,
    "unmarked-unix-link": 0xA1FF0000,
}.items():
    data = bytearray(plain)
    struct.pack_into("<I", data, field, attributes)
    struct.pack_into("<I", data, 28, zlib.crc32(data[start:end]))
    struct.pack_into("<I", data, 8, zlib.crc32(data[12:32]))
    (base / f"{name}.7z").write_bytes(data)
PY
for name in windows-link unix-link unmarked-unix-link; do
  python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/$name.7z" --manifest-out "$case_dir/$name.json" > "$case_dir/$name.out" 2> "$case_dir/$name.err"
  rc=$?
  assert_cmd "7z member stored as a link is rejected: $name" test "$rc" = 2
  assert_contains "7z link rejection is explicit: $name" "$case_dir/$name.err" "link member is not allowed"
done

if [ "$SYMLINKS" != 1 ]; then
  skip "legacy 7z symlink metadata fails closed (no symlink support)"
  skip "legacy 7z link rejection is explicit (no symlink support)"
else
case_dir="$TMPROOT/link7z"
mkdir -p "$case_dir/root" "$case_dir/source"
printf 'target\n' > "$case_dir/source/file"
ln -s file "$case_dir/source/link"
(cd "$case_dir/source" && "$SEVEN_ZIP" a -t7z -snl "$case_dir/link.7z" . >/dev/null)
python3 "$SCRIPT" inspect --root "$case_dir/root" --archive "$case_dir/link.7z" --manifest-out "$case_dir/manifest.json" > "$case_dir/out" 2> "$case_dir/err"
link_rc=$?
assert_cmd "legacy 7z symlink metadata fails closed" test "$link_rc" = 2
assert_contains "legacy 7z link rejection is explicit" "$case_dir/err" "link member is not allowed"
fi

python3 - "$ROOT" "$TMPROOT/candidate-types" <<'PY'
import importlib.util
import os
import sys
from pathlib import Path

repo, base = Path(sys.argv[1]), Path(sys.argv[2])
sys.path.insert(0, str(repo / ".claude/scripts"))
spec = importlib.util.spec_from_file_location("restore_workspace", repo / ".claude/scripts/restore-workspace.py")
module = importlib.util.module_from_spec(spec)
assert spec.loader
spec.loader.exec_module(module)

hard = base / "hard"
hard.mkdir(parents=True)
(hard / "a").write_text("x")
os.link(hard / "a", hard / "b")
try:
    module.validate_candidate(hard, [{"path": "a", "type": "file"}, {"path": "b", "type": "file"}])
except module.RestoreError:
    pass
else:
    raise SystemExit("hard-link candidate was accepted")

special = base / "special"
special.mkdir()
if hasattr(os, "mkfifo"):
    os.mkfifo(special / "fifo")
    try:
        module.validate_candidate(special, [{"path": "fifo", "type": "file"}])
    except module.RestoreError:
        pass
    else:
        raise SystemExit("special-file candidate was accepted")
else:
    print("SKIP  special-file candidate is rejected (no os.mkfifo)")
PY
assert_cmd "candidate hard links and special files are rejected" test "$?" = 0

python3 - "$ROOT" "$TMPROOT/fault" <<'PY'
import importlib.util
import sys
import zipfile
from pathlib import Path
from unittest import mock

repo, base = Path(sys.argv[1]), Path(sys.argv[2])
sys.path.insert(0, str(repo / ".claude/scripts"))
spec = importlib.util.spec_from_file_location("restore_workspace", repo / ".claude/scripts/restore-workspace.py")
module = importlib.util.module_from_spec(spec)
assert spec.loader
spec.loader.exec_module(module)

root = base / "root"
(root / "workspace").mkdir(parents=True)
(root / "workspace/old").write_text("old")
archive = base / "archive.zip"
base.mkdir(exist_ok=True)
with zipfile.ZipFile(archive, "w") as target:
    target.writestr("context.md", "new")
manifest = base / "manifest.json"
module.inspect_archive(root, archive, manifest)


def fail_promotion(_root, journal):
    # Windows does not delete a read-only file before its flag is cleared.
    (Path(journal["candidate"]) / "context.md").chmod(0o444)
    raise OSError("injected promotion failure")


with mock.patch.object(module, "promote_candidate", side_effect=fail_promotion):
    try:
        module.apply_restore(root, manifest)
    except OSError:
        pass
    else:
        raise SystemExit("injected promotion failure did not escape")
assert (root / "workspace/old").read_text() == "old"
assert not (root / ".nase-restore/transaction.json").exists()
assert not list(base.glob(".root-restore-candidate-*"))

# The workspace cannot be moved aside, and one extracted file cannot be deleted.
with zipfile.ZipFile(archive, "w") as target:
    for name in ("a.md", "stuck.md", "z.md"):
        target.writestr(name, "new")
manifest.unlink()
module.inspect_archive(root, archive, manifest)
real_rename, real_unlink = Path.rename, module.os.unlink


def refuse_workspace(self, target):
    if self.name == "workspace":
        for path in base.glob(".root-restore-candidate-*/**/a.md"):
            path.chmod(0o444)
        raise PermissionError(13, "in use", str(self))
    return real_rename(self, target)


def refuse_stuck(path, **kwargs):
    if Path(path).name == "stuck.md":
        raise PermissionError(13, "in use", str(path))
    return real_unlink(path, **kwargs)


with mock.patch.object(Path, "rename", refuse_workspace), mock.patch.object(module.os, "unlink", refuse_stuck):
    try:
        module.apply_restore(root, manifest)
    except module.RestoreError as exc:
        assert "nothing was restored" in str(exc), exc
    else:
        raise SystemExit("a workspace that cannot be moved aside was restored")
assert (root / "workspace/old").read_text() == "old"
assert not (root / ".nase-restore/transaction.json").exists()
left = [path.name for path in base.glob(".root-restore-candidate-*/**/*") if path.is_file()]
assert left == ["stuck.md"], left

# Recovery refuses a promoted workspace whose journal still says old_moved, so a failed
# journal write must not leave that state behind.
journal_root = base / "journal-root"
(journal_root / "workspace").mkdir(parents=True)
(journal_root / "workspace/old").write_text("old")
manifest.unlink()
module.inspect_archive(journal_root, archive, manifest)
real_write_journal = module.write_journal


def fail_promoted_write(call_root, journal):
    if journal["state"] == "new_promoted":
        raise OSError(28, "injected journal failure")
    real_write_journal(call_root, journal)


with mock.patch.object(module, "write_journal", fail_promoted_write):
    try:
        module.apply_restore(journal_root, manifest)
    except OSError as exc:
        assert "injected journal failure" in str(exc), exc
    else:
        raise SystemExit("injected journal failure did not escape")
assert [path.name for path in (journal_root / "workspace").iterdir()] == ["old"]
assert not (journal_root / ".nase-restore/transaction.json").exists()
assert not list(base.glob(".journal-root-restore-candidate-*"))

# The journal can reach the disk before its write fails. Without old content there is no
# snapshot to go back to, so recovery has to promote the candidate again.
late_root = base / "late-root"
late_root.mkdir()
manifest.unlink()
module.inspect_archive(late_root, archive, manifest)


def fail_after_promoted_write(call_root, journal):
    real_write_journal(call_root, journal)
    if journal["state"] == "new_promoted":
        raise OSError(5, "injected directory sync failure")


with mock.patch.object(module, "write_journal", fail_after_promoted_write):
    try:
        module.apply_restore(late_root, manifest)
    except OSError as exc:
        assert "injected directory sync failure" in str(exc), exc
    else:
        raise SystemExit("injected directory sync failure did not escape")
assert module.recover_restore(late_root)["status"] == "restored"
assert any((late_root / "workspace").iterdir())
assert not (late_root / ".nase-restore/transaction.json").exists()
assert not list(base.glob(".late-root-restore-candidate-*"))

bound_root = base / "bound-root"
bound_root.mkdir()
bound_archive = base / "bound.zip"
with zipfile.ZipFile(bound_archive, "w") as target:
    target.writestr("context.md", "approved")
bound_manifest = base / "bound-manifest.json"
module.inspect_archive(bound_root, bound_archive, bound_manifest)
original_extract = module.extract_candidate

def mutate_source_after_copy(call_root, extraction_archive, manifest_data, transaction_id):
    assert call_root == bound_root.resolve()
    assert extraction_archive != bound_archive.resolve()
    with zipfile.ZipFile(bound_archive, "w") as target:
        target.writestr("context.md", "unreview")
    return original_extract(call_root, extraction_archive, manifest_data, transaction_id)

with mock.patch.object(module, "extract_candidate", side_effect=mutate_source_after_copy):
    module.apply_restore(bound_root, bound_manifest)
assert (bound_root / "workspace/context.md").read_text() == "approved"
PY
assert_cmd "promotion faults roll back and extraction uses approved archive bytes" test "$?" = 0

python3 - "$ROOT" "$TMPROOT/recover" <<'PY'
import importlib.util
import json
import os
import sys
import uuid
from pathlib import Path

repo, base = Path(sys.argv[1]), Path(sys.argv[2])
sys.path.insert(0, str(repo / ".claude/scripts"))
spec = importlib.util.spec_from_file_location("restore_workspace", repo / ".claude/scripts/restore-workspace.py")
module = importlib.util.module_from_spec(spec)
assert spec.loader
spec.loader.exec_module(module)

TIMESTAMP = "20260716T120000"

def tx_paths(root, with_snapshot=True):
    root = root.resolve()
    txid = uuid.uuid4().hex
    candidate = root.parent / f".{root.name}-restore-candidate-{txid}"
    snapshot_dir = root.parent / f"workspace-pre-restore-{TIMESTAMP}-{txid}" if with_snapshot else None
    snapshot = snapshot_dir / "workspace" if snapshot_dir else None
    return txid, candidate, snapshot_dir, snapshot

def write_journal(root, state, txid, candidate, candidate_hash, old_hash, snapshot_dir=None, snapshot=None, overrides=None):
    root = root.resolve()
    payload = {
        "version": 1,
        "state": state,
        "transaction_id": txid,
        "root": str(root),
        "candidate": str(candidate),
        "candidate_inventory_hash": candidate_hash,
        "snapshot_timestamp": TIMESTAMP if snapshot else None,
        "snapshot_dir": str(snapshot_dir) if snapshot_dir else None,
        "snapshot_workspace": str(snapshot) if snapshot else None,
        "had_live_workspace": snapshot is not None,
        "had_old_content": snapshot is not None,
        "old_inventory_hash": old_hash,
    }
    if overrides:
        payload.update(overrides)
    module.atomic_write_json(root / ".nase-restore/transaction.json", payload)
    return root / ".nase-restore/transaction.json"

prepared = base / "prepared"
(prepared / "workspace").mkdir(parents=True)
(prepared / "workspace/old").write_text("old")
old_hash = module.inventory(prepared / "workspace")["inventory_hash"]
txid, candidate, snapshot_dir, snapshot = tx_paths(prepared)
candidate.mkdir()
(candidate / "new").write_text("new")
candidate_hash = module.inventory(candidate)["inventory_hash"]
write_journal(prepared, "prepared", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
result = module.recover_restore(prepared)
assert result["status"] == "rolled_back"
assert (prepared / "workspace/old").read_text() == "old"
assert not candidate.exists()

prepared_snapshot = base / "prepared-snapshot"
(prepared_snapshot / "workspace").mkdir(parents=True)
(prepared_snapshot / "workspace/old").write_text("old")
old_hash = module.inventory(prepared_snapshot / "workspace")["inventory_hash"]
txid, candidate, snapshot_dir, snapshot = tx_paths(prepared_snapshot)
candidate.mkdir()
(candidate / "new").write_text("new")
candidate_hash = module.inventory(candidate)["inventory_hash"]
snapshot_dir.mkdir()
write_journal(prepared_snapshot, "prepared", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
result = module.recover_restore(prepared_snapshot)
assert result["status"] == "rolled_back"
assert (prepared_snapshot / "workspace/old").read_text() == "old"
assert not candidate.exists()
assert not snapshot_dir.exists()

rolled_back = base / "rolled-back"
(rolled_back / "workspace").mkdir(parents=True)
(rolled_back / "workspace/old").write_text("old")
old_hash = module.inventory(rolled_back / "workspace")["inventory_hash"]
txid, candidate, snapshot_dir, snapshot = tx_paths(rolled_back)
candidate.mkdir()
(candidate / "new").write_text("new")
snapshot_dir.mkdir()
candidate_hash = module.inventory(candidate)["inventory_hash"]
write_journal(rolled_back, "old_moved", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
try:
    module.recover_restore(rolled_back)
except module.RestoreError:
    pass
else:
    raise SystemExit("old_moved live workspace with candidate was guessed as owned")
assert (rolled_back / "workspace/old").read_text() == "old"
assert candidate.exists()
assert (rolled_back / ".nase-restore/transaction.json").exists()

old_moved = base / "old-moved"
old_moved.mkdir()
txid, candidate, snapshot_dir, snapshot = tx_paths(old_moved)
candidate.mkdir()
(candidate / "new").write_text("new")
snapshot.mkdir(parents=True)
(snapshot / "old").write_text("old")
candidate_hash = module.inventory(candidate)["inventory_hash"]
old_hash = module.inventory(snapshot)["inventory_hash"]
write_journal(old_moved, "old_moved", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
result = module.recover_restore(old_moved)
assert result["status"] == "restored"
assert (old_moved / "workspace/new").read_text() == "new"
assert (snapshot / "old").read_text() == "old"

promoted_before_journal = base / "promoted-before-journal"
(promoted_before_journal / "workspace").mkdir(parents=True)
(promoted_before_journal / "workspace/new").write_text("new")
txid, consumed_candidate, snapshot_dir, snapshot = tx_paths(promoted_before_journal)
snapshot.mkdir(parents=True)
(snapshot / "old").write_text("old")
candidate_hash = module.inventory(promoted_before_journal / "workspace")["inventory_hash"]
old_hash = module.inventory(snapshot)["inventory_hash"]
write_journal(promoted_before_journal, "old_moved", txid, consumed_candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
try:
    module.recover_restore(promoted_before_journal)
except module.RestoreError:
    pass
else:
    raise SystemExit("old_moved workspace without a candidate was guessed as owned")
assert (promoted_before_journal / "workspace/new").read_text() == "new"
assert (snapshot / "old").read_text() == "old"
assert (promoted_before_journal / ".nase-restore/transaction.json").exists()

foreign = base / "foreign"
(foreign / "workspace").mkdir(parents=True)
(foreign / "workspace/foreign").write_text("foreign")
txid, candidate, snapshot_dir, snapshot = tx_paths(foreign)
candidate.mkdir()
(candidate / "new").write_text("new")
snapshot.mkdir(parents=True)
(snapshot / "old").write_text("old")
candidate_hash = module.inventory(candidate)["inventory_hash"]
old_hash = module.inventory(snapshot)["inventory_hash"]
write_journal(foreign, "old_moved", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
try:
    module.recover_restore(foreign)
except module.RestoreError:
    pass
else:
    raise SystemExit("foreign workspace was overwritten")
assert (foreign / "workspace/foreign").read_text() == "foreign"
assert (candidate / "new").read_text() == "new"
assert (snapshot / "old").read_text() == "old"

# Byte-identical foreign recreation is still foreign once a snapshot artifact proves the old workspace moved.
prepared_identical = base / "prepared-identical-foreign"
(prepared_identical / "workspace").mkdir(parents=True)
(prepared_identical / "workspace/old").write_text("old")
txid, candidate, snapshot_dir, snapshot = tx_paths(prepared_identical)
candidate.mkdir()
(candidate / "new").write_text("new")
snapshot.mkdir(parents=True)
(snapshot / "old").write_text("old")
snapshot_stat = (snapshot / "old").stat()
os.utime(prepared_identical / "workspace/old", ns=(snapshot_stat.st_atime_ns, snapshot_stat.st_mtime_ns))
candidate_hash = module.inventory(candidate)["inventory_hash"]
old_hash = module.inventory(snapshot)["inventory_hash"]
assert module.inventory(prepared_identical / "workspace")["inventory_hash"] == old_hash
write_journal(prepared_identical, "prepared", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
try:
    module.recover_restore(prepared_identical)
except module.RestoreError:
    pass
else:
    raise SystemExit("prepared identical foreign workspace was treated as owned")
assert (prepared_identical / "workspace/old").read_text() == "old"
assert (snapshot / "old").read_text() == "old"
assert (candidate / "new").read_text() == "new"
assert (prepared_identical / ".nase-restore/transaction.json").exists()

old_moved_identical = base / "old-moved-identical-foreign"
(old_moved_identical / "workspace").mkdir(parents=True)
(old_moved_identical / "workspace/old").write_text("old")
txid, candidate, snapshot_dir, snapshot = tx_paths(old_moved_identical)
candidate.mkdir()
(candidate / "new").write_text("new")
snapshot.mkdir(parents=True)
(snapshot / "old").write_text("old")
snapshot_stat = (snapshot / "old").stat()
os.utime(old_moved_identical / "workspace/old", ns=(snapshot_stat.st_atime_ns, snapshot_stat.st_mtime_ns))
candidate_hash = module.inventory(candidate)["inventory_hash"]
old_hash = module.inventory(snapshot)["inventory_hash"]
assert module.inventory(old_moved_identical / "workspace")["inventory_hash"] == old_hash
write_journal(old_moved_identical, "old_moved", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
try:
    module.recover_restore(old_moved_identical)
except module.RestoreError:
    pass
else:
    raise SystemExit("old_moved identical foreign workspace was treated as owned")
assert (old_moved_identical / "workspace/old").read_text() == "old"
assert (snapshot / "old").read_text() == "old"
assert (candidate / "new").read_text() == "new"
assert (old_moved_identical / ".nase-restore/transaction.json").exists()

promoted = base / "promoted"
(promoted / "workspace").mkdir(parents=True)
(promoted / "workspace/new").write_text("new")
txid, candidate_path, _, _ = tx_paths(promoted, with_snapshot=False)
candidate_hash = module.inventory(promoted / "workspace")["inventory_hash"]
write_journal(promoted, "new_promoted", txid, candidate_path, candidate_hash, "missing", overrides={"had_live_workspace": False})
result = module.recover_restore(promoted)
assert result["status"] == "restored"
assert not (promoted / ".nase-restore/transaction.json").exists()

# A tampered journal must never rename or delete unrelated paths.
tampered = base / "tampered"
(tampered / "workspace").mkdir(parents=True)
(tampered / "workspace/old").write_text("old")
old_hash = module.inventory(tampered / "workspace")["inventory_hash"]
txid, candidate, snapshot_dir, snapshot = tx_paths(tampered)
candidate.mkdir()
(candidate / "new").write_text("new")
candidate_hash = module.inventory(candidate)["inventory_hash"]
unrelated = base / "unrelated"
unrelated.mkdir()
(unrelated / "keep").write_text("keep")
write_journal(tampered, "prepared", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot, {"candidate": str(unrelated)})
try:
    module.recover_restore(tampered)
except module.RestoreError:
    pass
else:
    raise SystemExit("tampered candidate path was accepted")
assert (unrelated / "keep").read_text() == "keep"
assert candidate.exists()

write_journal(tampered, "prepared", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot, {"snapshot_dir": str(unrelated), "snapshot_workspace": str(unrelated / "workspace")})
try:
    module.recover_restore(tampered)
except module.RestoreError:
    pass
else:
    raise SystemExit("tampered snapshot path was accepted")
assert (unrelated / "keep").read_text() == "keep"

write_journal(tampered, "prepared", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot, {"snapshot_workspace": str(unrelated / "workspace")})
try:
    module.recover_restore(tampered)
except module.RestoreError:
    pass
else:
    raise SystemExit("tampered snapshot workspace path was accepted")
assert (unrelated / "keep").read_text() == "keep"

# Exact namespace paths still fail closed when replaced by symlinks.
(candidate / "new").unlink()
candidate.rmdir()
candidate.symlink_to(unrelated, target_is_directory=True)
write_journal(tampered, "prepared", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
try:
    module.recover_restore(tampered)
except module.RestoreError:
    pass
else:
    raise SystemExit("symlink candidate was accepted")
assert (unrelated / "keep").read_text() == "keep"
candidate.unlink()
candidate.mkdir()
(candidate / "new").write_text("new")
snapshot_dir.symlink_to(unrelated, target_is_directory=True)
write_journal(tampered, "prepared", txid, candidate, module.inventory(candidate)["inventory_hash"], old_hash, snapshot_dir, snapshot)
try:
    module.recover_restore(tampered)
except module.RestoreError:
    pass
else:
    raise SystemExit("symlink snapshot parent was accepted")
assert (unrelated / "keep").read_text() == "keep"

# Candidate drift in prepared state is preserved without touching live workspace.
prepared_drift = base / "prepared-drift"
(prepared_drift / "workspace").mkdir(parents=True)
(prepared_drift / "workspace/old").write_text("old")
old_hash = module.inventory(prepared_drift / "workspace")["inventory_hash"]
txid, candidate, snapshot_dir, snapshot = tx_paths(prepared_drift)
candidate.mkdir()
(candidate / "new").write_text("new")
candidate_hash = module.inventory(candidate)["inventory_hash"]
write_journal(prepared_drift, "prepared", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
(candidate / "new").write_text("drift")
try:
    module.recover_restore(prepared_drift)
except module.RestoreError:
    pass
else:
    raise SystemExit("prepared candidate drift was deleted")
assert (prepared_drift / "workspace/old").read_text() == "old"
assert (candidate / "new").read_text() == "drift"
assert (prepared_drift / ".nase-restore/transaction.json").exists()

# Candidate drift after old_moved restores only a verified snapshot and retains the candidate.
candidate_drift = base / "candidate-drift"
candidate_drift.mkdir()
txid, candidate, snapshot_dir, snapshot = tx_paths(candidate_drift)
candidate.mkdir()
(candidate / "new").write_text("new")
candidate_hash = module.inventory(candidate)["inventory_hash"]
snapshot.mkdir(parents=True)
(snapshot / "old").write_text("old")
old_hash = module.inventory(snapshot)["inventory_hash"]
write_journal(candidate_drift, "old_moved", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
(candidate / "new").write_text("drift")
result = module.recover_restore(candidate_drift)
assert result["status"] == "rolled_back"
assert result["retained_candidate"] == str(candidate)
assert (candidate_drift / "workspace/old").read_text() == "old"
assert (candidate / "new").read_text() == "drift"

# If both candidate and snapshot drift, recover preserves both and leaves workspace absent.
both_drift = base / "both-drift"
both_drift.mkdir()
txid, candidate, snapshot_dir, snapshot = tx_paths(both_drift)
candidate.mkdir()
(candidate / "new").write_text("new")
candidate_hash = module.inventory(candidate)["inventory_hash"]
snapshot.mkdir(parents=True)
(snapshot / "old").write_text("old")
old_hash = module.inventory(snapshot)["inventory_hash"]
write_journal(both_drift, "old_moved", txid, candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
(candidate / "new").write_text("candidate drift")
(snapshot / "old").write_text("snapshot drift")
try:
    module.recover_restore(both_drift)
except module.RestoreError:
    pass
else:
    raise SystemExit("drifted snapshot was restored")
assert not (both_drift / "workspace").exists()
assert candidate.exists() and snapshot.exists()

# A promoted workspace that drifts is treated as live/foreign and never overwritten.
promoted_drift = base / "promoted-drift"
(promoted_drift / "workspace").mkdir(parents=True)
(promoted_drift / "workspace/new").write_text("new")
txid, consumed_candidate, snapshot_dir, snapshot = tx_paths(promoted_drift)
candidate_hash = module.inventory(promoted_drift / "workspace")["inventory_hash"]
snapshot.mkdir(parents=True)
(snapshot / "old").write_text("old")
old_hash = module.inventory(snapshot)["inventory_hash"]
write_journal(promoted_drift, "new_promoted", txid, consumed_candidate, candidate_hash, old_hash, snapshot_dir, snapshot)
(promoted_drift / "workspace/new").write_text("live drift")
try:
    module.recover_restore(promoted_drift)
except module.RestoreError:
    pass
else:
    raise SystemExit("drifted live workspace was replaced")
assert (promoted_drift / "workspace/new").read_text() == "live drift"
assert (snapshot / "old").read_text() == "old"
PY
assert_cmd "recovery validates journal namespaces and candidate/snapshot inventories" test "$?" = 0

python3 - "$ROOT" "$TMPROOT/interrupted" <<'PY'
import importlib.util
import os
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path
from unittest import mock

repo, base = Path(sys.argv[1]), Path(sys.argv[2])
base.mkdir()
# CreateProcess finds System32\bash.exe (WSL) before PATH, so resolve Git Bash the way the shell does.
bash = shutil.which("bash") or "bash"
sys.path.insert(0, str(repo / ".claude/scripts"))
spec = importlib.util.spec_from_file_location("restore_workspace", repo / ".claude/scripts/restore-workspace.py")
module = importlib.util.module_from_spec(spec)
assert spec.loader
spec.loader.exec_module(module)
failed = []

def check(label, ok):
    if not ok:
        failed.append(label)

def fresh(name):
    root = base / name
    (root / "workspace").mkdir(parents=True)
    (root / "workspace/old").write_text("old")
    archive = base / f"{name}.zip"
    with zipfile.ZipFile(archive, "w") as target:
        target.writestr("context.md", "new")
    manifest = base / f"{name}.json"
    module.inspect_archive(root, archive, manifest)
    return root, manifest

# `C:name` is drive-relative on Windows and `name:stream` addresses a data stream.
for member in ("C:escaped.txt", "kb/C:escaped.txt", "kb/a.md:stream"):
    with mock.patch.object(sys, "platform", "win32"):
        try:
            module.normalize_member(member)
        except module.RestoreError:
            pass
        else:
            failed.append(f"colon member accepted on Windows: {member}")
with mock.patch.object(sys, "platform", "linux"):
    check("colon stays a legal name off Windows", module.normalize_member("kb/a:b.md") == "kb/a:b.md")

# The first rename fails, as it does on Windows while any file under workspace/ is open.
root, manifest = fresh("held")
real_rename = Path.rename

def refuse_workspace(self, target):
    if self.name == "workspace" and self.parent == root.resolve():
        raise PermissionError(5, "Access is denied")
    return real_rename(self, target)

with mock.patch.object(Path, "rename", refuse_workspace):
    try:
        module.apply_restore(root, manifest)
    except (module.RestoreError, OSError):
        pass
    else:
        failed.append("apply succeeded although workspace could not be moved")
check("failed first move keeps workspace", (root / "workspace/old").read_text() == "old")
check("failed first move clears the journal", not (root / ".nase-restore/transaction.json").exists())
check("failed first move leaves no candidate", not list(base.glob(".held-restore-candidate-*")))
check("failed first move leaves no snapshot dir", not list(base.glob("workspace-pre-restore-*")))

class Killed(BaseException):
    pass

# Killed before the first move, then an ordinary write lands in workspace/.
root, manifest = fresh("killed-early")
def kill_on_first_move(self, target):
    if self.name == "workspace" and self.parent == root.resolve():
        raise Killed
    return real_rename(self, target)

with mock.patch.object(Path, "rename", kill_on_first_move):
    try:
        module.apply_restore(root, manifest)
    except Killed:
        pass
check("kill before the first move leaves a prepared journal", '"prepared"' in (root / ".nase-restore/transaction.json").read_text())
(root / "workspace/log-line").write_text("written after the kill")
try:
    result = module.recover_restore(root)
except module.RestoreError as exc:
    failed.append(f"recover refused a transaction that never moved anything: {exc}")
else:
    check("recover rolls back the unmoved transaction", result["status"] == "rolled_back")
    check("recover keeps the later write", (root / "workspace/log-line").read_text() == "written after the kill")
    check("recover keeps the old content", (root / "workspace/old").read_text() == "old")

# Killed after workspace/ was moved aside, then hooks fire in a new session.
root, manifest = fresh("killed-late")
with mock.patch.object(module, "promote_candidate", side_effect=Killed):
    try:
        module.apply_restore(root, manifest)
    except Killed:
        pass
check("kill after the move leaves no workspace", not (root / "workspace").exists())
for part in ("hooks", "lib", "scripts"):
    for source in (repo / ".claude" / part).rglob("*"):
        if source.is_file() and "__pycache__" not in source.parts:
            target = root / ".claude" / source.relative_to(repo / ".claude")
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(source.read_bytes())
env = {**os.environ, "NASE_ROOT": root.as_posix(), "CLAUDE_PROJECT_DIR": root.as_posix()}
dispatch = (root / ".claude/scripts/hook-dispatch.sh").as_posix()
payload = '{"session_id":"s","prompt":"/nase:restore","tool_name":"Skill","tool_input":{"skill":"nase:restore"}}'
outputs = {}
for hook in ("session-start.sh", "track-skill-prompt.sh", "track-skill.sh", "stop-todos.sh", "stop-backup.sh"):
    run = subprocess.run([bash, dispatch, hook], input=payload, env=env, cwd=root,
                         capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=120)
    outputs[hook] = run.stdout
    if run.returncode != 0:
        failed.append(f"{hook} exited {run.returncode} via {bash}: {run.stderr.strip()[:300]}")
    check(f"{hook} does not recreate workspace/ during a pending restore", not (root / "workspace").exists())
check("session-start names the pending restore", "interrupted workspace restore" in outputs["session-start.sh"])
if (root / "workspace").exists():
    failed.append("skipping recover: a hook recreated workspace/")
else:
    result = module.recover_restore(root)
    check("recover completes after a new session opened", result["status"] == "restored")
    check("recovered workspace holds the archive", (root / "workspace/context.md").read_text() == "new")

for line in failed:
    print("FAIL-DETAIL", line)
raise SystemExit(1 if failed else 0)
PY
assert_cmd "interrupted and blocked restores stay recoverable" test "$?" = 0

# --- resolve-backup: guards the restore skill used to inline in shell ---------
backup_target="$TMPROOT/backups"
outside_dir="$TMPROOT/outside"
mkdir -p "$backup_target" "$outside_dir"
printf 'zip\n' > "$backup_target/nase-backup-20260101-000000.zip"
printf '7z\n' > "$backup_target/nase-backup-20260102-000000.7z"
printf 'notes\n' > "$backup_target/notes.zip"
printf 'evil\n' > "$outside_dir/nase-backup-20260103-000000.zip"
ln -s "$outside_dir/nase-backup-20260103-000000.zip" "$backup_target/nase-backup-escape.zip"

resolve_backup() {
  python3 "$SCRIPT" resolve-backup --target "$1" --selection "$2" 2>"$TMPROOT/resolve.err"
}

# Output is canonical, so expectations compare against the resolved target
# (macOS /var is a symlink to /private/var).
backup_target_real=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).resolve().as_posix())' "$backup_target")

out=$(resolve_backup "$backup_target" "nase-backup-20260101-000000.zip")
assert_cmd "bare name resolves under the backup target" \
  test "${out//\\//}" = "$backup_target_real/nase-backup-20260101-000000.zip"

out=$(resolve_backup "$backup_target/" "nase-backup-20260102-000000.7z")
assert_cmd "trailing-slash target still resolves a .7z archive" \
  test "${out//\\//}" = "$backup_target_real/nase-backup-20260102-000000.7z"

out=$(resolve_backup "$backup_target" "$backup_target/nase-backup-20260101-000000.zip")
assert_cmd "absolute selection inside the target is accepted" \
  test "${out//\\//}" = "$backup_target_real/nase-backup-20260101-000000.zip"

# A drive-letter absolute path starts with neither `/` nor `~`.
if command -v cygpath >/dev/null 2>&1; then
  out=$(resolve_backup "$backup_target" "$(cygpath -w "$backup_target/nase-backup-20260101-000000.zip")")
  assert_cmd "drive-letter absolute selection inside the target is accepted" \
    test "${out//\\//}" = "$backup_target_real/nase-backup-20260101-000000.zip"
fi

resolve_backup "$backup_target" "../outside/nase-backup-20260103-000000.zip" >/dev/null
assert_cmd "traversal outside the backup target is rejected" test "$?" = 2
assert_cmd "traversal error names the containment guard" \
  grep -q "outside backup-target" "$TMPROOT/resolve.err"

if [ "$SYMLINKS" != 1 ]; then
  skip "symlink escaping the backup target is rejected (no symlink support)"
else
  resolve_backup "$backup_target" "nase-backup-escape.zip" >/dev/null
  assert_cmd "symlink escaping the backup target is rejected" test "$?" = 2
fi

resolve_backup "$backup_target" "notes.zip" >/dev/null
assert_cmd "non-nase archive name is rejected" test "$?" = 2
assert_cmd "name error states the required pattern" \
  grep -q "nase-backup-\*.zip" "$TMPROOT/resolve.err"

resolve_backup "$backup_target" "$backup_target" >/dev/null
assert_cmd "the target directory itself is not a valid selection" test "$?" = 2

# 7z byte and member ceilings are enforced before and during extraction.
case_dir="$TMPROOT/sevenzip-ceiling"
mkdir -p "$case_dir/root" "$case_dir/source/workspace" "$case_dir/out"
head -c 200000 /dev/zero > "$case_dir/source/workspace/big.bin"
printf 'x\n' > "$case_dir/source/workspace/small.md"
(cd "$case_dir/source" && "$SEVEN_ZIP" a -t7z "$case_dir/archive.7z" workspace >/dev/null)
cat > "$case_dir/probe.py" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("rw", sys.argv[1])
rw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rw)
archive, out, mode = Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4]
if mode == "bytes":
    rw.MAX_RESTORE_UNCOMPRESSED_BYTES = 1000
elif mode == "members":
    rw.MAX_RESTORE_MEMBERS = 1
try:
    rw.extract_seven_zip(archive, out)
except rw.RestoreError as exc:
    print(f"RestoreError: {exc}")
    sys.exit(2)
print("extracted")
PY
python3 -I "$case_dir/probe.py" "$SCRIPT" "$case_dir/archive.7z" "$case_dir/out" ok > "$case_dir/ok.out" 2>&1
assert_cmd "7z extraction within the ceilings succeeds" grep -q '^extracted$' "$case_dir/ok.out"
assert_cmd "7z extraction within the ceilings writes the payload" test -f "$case_dir/out/workspace/big.bin"
rm -rf "$case_dir/out" && mkdir "$case_dir/out"
python3 -I "$case_dir/probe.py" "$SCRIPT" "$case_dir/archive.7z" "$case_dir/out" bytes > "$case_dir/bytes.out" 2>&1
assert_cmd "7z extraction past the byte ceiling fails closed" test "$?" = 2
assert_cmd "7z byte-ceiling failure is explicit" grep -q 'uncompressed byte ceiling' "$case_dir/bytes.out"
rm -rf "$case_dir/out" && mkdir "$case_dir/out"
python3 -I "$case_dir/probe.py" "$SCRIPT" "$case_dir/archive.7z" "$case_dir/out" members > "$case_dir/members.out" 2>&1
assert_cmd "7z member-ceiling failure is explicit" grep -q 'member ceiling' "$case_dir/members.out"
python3 -I - "$SCRIPT" "$case_dir/archive.7z" "$case_dir/m.json" "$case_dir/root" > "$case_dir/list.out" 2>&1 <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("rw", sys.argv[1])
rw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rw)
rw.MAX_RESTORE_UNCOMPRESSED_BYTES = 1000
try:
    rw.inspect_archive(Path(sys.argv[4]), Path(sys.argv[2]), Path(sys.argv[3]))
except rw.RestoreError as exc:
    print(f"RestoreError: {exc}")
    sys.exit(2)
PY
assert_cmd "7z listing over the declared byte ceiling is rejected before extraction" grep -q 'above the' "$case_dir/list.out"
assert_cmd "7z listing rejection writes no manifest" test ! -e "$case_dir/m.json"

if [[ "$failures" -eq 0 ]]; then
  printf '\nrestore workspace tests passed (%d skipped).\n' "$skips"
  exit 0
fi

printf '\n%d restore workspace assertion(s) failed.\n' "$failures" >&2
exit "$failures"
