#!/usr/bin/env bash
# High-confidence scan for sensitive values in ignored local debug artifacts.

set -uo pipefail

SOURCE_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ROOT="${NASE_SENSITIVE_SCAN_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
cd "$ROOT" || exit 1

# `--advisory` (last argument) downgrades credential-like hits to warnings in the
# `--workspace` and `--archive` scans. Unsafe links, unreadable files, incomplete
# coverage, and manifest drift stay fatal. Tracked files are never scanned here.
NASE_SCAN_ADVISORY=0
if [ "$#" -gt 0 ] && [ "${!#}" = "--advisory" ]; then
  NASE_SCAN_ADVISORY=1
  set -- "${@:1:$#-1}"
fi
export NASE_SCAN_ADVISORY

# Refuse a silent no-op: `--advisory` only means something to these two modes.
if [ "$NASE_SCAN_ADVISORY" = "1" ] && [ "${1:-}" != "--workspace" ] && [ "${1:-}" != "--archive" ]; then
  printf 'FAIL: --advisory is only valid with --workspace or --archive.\n' >&2
  exit 2
fi

if [ "${1:-}" = "--stdin" ]; then
  # The program goes in through -c so stdin stays the scanned stream. Handing the stream
  # over on fd 3 does not survive into a native Windows Python.
  stdin_scan_program=$(cat <<'PY'
import importlib.util
import pathlib
import sys

module_path = pathlib.Path(sys.argv[1]).resolve() / ".claude" / "scripts" / "verify-bundle.py"
spec = importlib.util.spec_from_file_location("verify_bundle", module_path)
if spec is None or spec.loader is None:
    raise SystemExit(2)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
match = module.scan_stream_for_secret(sys.stdin.buffer)
if match:
    print(f"FAIL: possible {match[0]} in input; value is redacted.", file=sys.stderr)
    raise SystemExit(1)
PY
)
  python3 -c "$stdin_scan_program" "$SOURCE_ROOT"
  exit $?
fi

if [ "${1:-}" = "--manifest" ]; then
  if [ "$#" -ne 3 ]; then
    printf 'Usage: %s --manifest SOURCE_DIR OUTPUT_JSON\n' "$0" >&2
    exit 2
  fi
  python3 - "$2" "$3" <<'PY'
import hashlib
import json
import os
import pathlib
import stat
import sys

source = pathlib.Path(sys.argv[1])
output = pathlib.Path(sys.argv[2])
manifest = {}
if not source.is_dir() or source.is_symlink():
    raise SystemExit("FAIL: snapshot source is missing or unsafe.")


def walk_error(_error):
    raise SystemExit("FAIL: snapshot manifest coverage is incomplete.")


for directory, dirnames, filenames in os.walk(
    source, topdown=True, onerror=walk_error, followlinks=False
):
    parent = pathlib.Path(directory)
    if parent == source:
        dirnames[:] = [name for name in dirnames if name != "tmp"]
    for name in list(dirnames):
        path = parent / name
        try:
            metadata = path.lstat()
        except OSError:
            raise SystemExit("FAIL: snapshot manifest coverage is incomplete.") from None
        if stat.S_ISLNK(metadata.st_mode):
            raise SystemExit("FAIL: snapshot manifest contains an unsafe directory entry.")
        if not stat.S_ISDIR(metadata.st_mode):
            raise SystemExit("FAIL: snapshot manifest contains a non-directory entry.")
        manifest[path.relative_to(source).as_posix()] = {
            "mode": stat.S_IMODE(metadata.st_mode),
            "type": "directory",
        }
    for name in filenames:
        path = parent / name
        relative = path.relative_to(source).as_posix()
        try:
            descriptor = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
            try:
                metadata = os.fstat(descriptor)
                if not stat.S_ISREG(metadata.st_mode):
                    raise OSError("not a regular file")
                digest = hashlib.sha256()
                with os.fdopen(descriptor, "rb", closefd=False) as stream:
                    while chunk := stream.read(64 * 1024):
                        digest.update(chunk)
            finally:
                os.close(descriptor)
        except OSError:
            raise SystemExit("FAIL: snapshot manifest coverage is incomplete.") from None
        manifest[relative] = {
            "mode": stat.S_IMODE(metadata.st_mode),
            "sha256": digest.hexdigest(),
            "type": "file",
        }
output.write_text(json.dumps(manifest, ensure_ascii=False, sort_keys=True), encoding="utf-8")
PY
  exit $?
fi

if [ "${1:-}" = "--archive" ]; then
  if [ "$#" -ne 3 ]; then
    printf 'Usage: %s --archive ZIP MANIFEST_JSON [--advisory]\n' "$0" >&2
    exit 2
  fi
  python3 - "$SOURCE_ROOT" "$2" "$3" <<'PY'
import hashlib
import importlib.util
import json
import os
import pathlib
import stat
import sys
import zipfile

advisory = os.environ.get("NASE_SCAN_ADVISORY") == "1"
source_root = pathlib.Path(sys.argv[1]).resolve()
archive_path = pathlib.Path(sys.argv[2])
manifest_path = pathlib.Path(sys.argv[3])
module_path = source_root / ".claude" / "scripts" / "verify-bundle.py"
spec = importlib.util.spec_from_file_location("verify_bundle", module_path)
if spec is None or spec.loader is None:
    raise SystemExit("FAIL: cannot load the shared secret scanner.")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
sys.path.insert(0, str(module_path.parent))
from nase_fs import zip_member_name


def safe_member(raw):
    encoded = raw.encode("utf-8", "surrogateescape")
    if (
        any(ord(character) < 32 or 0xD800 <= ord(character) <= 0xDFFF for character in raw)
        or module.secret_kind(encoded)
    ):
        return f"<redacted-member:{hashlib.sha256(encoded).hexdigest()[:12]}>"
    return raw


hits = []
unsafe = set()
unreadable = set()
incomplete = set()
files = 0
actual = {}
advisory_hits = 0
try:
    expected = json.loads(manifest_path.read_text(encoding="utf-8"))
    if not isinstance(expected, dict):
        raise ValueError
except (OSError, UnicodeError, json.JSONDecodeError, ValueError):
    print("FAIL: backup snapshot manifest is unreadable or invalid.", file=sys.stderr)
    raise SystemExit(1)
allowlist = set()
allowlist_error = None
try:
    with zipfile.ZipFile(archive_path) as archive:
        # The archive carries its own reviewed exceptions at its root. Reading them from
        # inside the zip - rather than from the live workspace - keeps this scan bound to
        # the bytes actually being published, and the manifest comparison below already
        # pins that file's hash, so the allowlist cannot be swapped independently.
        try:
            allowlist, allowlist_error = module.parse_secret_scan_allowlist(
                archive.read(".secret-scan-allowlist").decode("utf-8")
            )
        except KeyError:
            pass
        except (UnicodeError, RuntimeError, OSError, NotImplementedError):
            allowlist_error = "the archived copy could not be read"
        for info in archive.infolist():
            raw = zip_member_name(info).replace("\\", "/")
            parts = pathlib.PurePosixPath(raw).parts
            if not raw or raw.startswith("/") or ".." in parts:
                unsafe.add(safe_member(raw))
                continue
            canonical = pathlib.PurePosixPath(raw).as_posix()
            member = safe_member(canonical)
            mode = (info.external_attr >> 16) & 0xFFFF
            kind = stat.S_IFMT(mode)
            is_directory = info.is_dir() or kind == stat.S_IFDIR
            permissions = stat.S_IMODE(mode)
            # 7-Zip on Windows writes MS-DOS entries with no Unix mode. A Windows st_mode
            # comes from the DOS read-only bit, which they do carry, so compare that.
            # Every other entry, and every other host, compares the stored Unix mode.
            if os.name == "nt" and info.create_system == 0 and mode == 0:
                permissions = 0o444 if info.external_attr & 0x01 else 0o666
                if is_directory:
                    permissions |= 0o111
            if is_directory:
                if canonical in actual:
                    unsafe.add(member)
                    continue
                actual[canonical] = {
                    "mode": permissions,
                    "type": "directory",
                }
                continue
            if info.flag_bits & 0x1:
                unreadable.add(member)
                continue
            if kind not in {0, stat.S_IFREG}:
                unsafe.add(member)
                continue
            if canonical in actual:
                unsafe.add(member)
                continue
            files += 1
            try:
                match = module.scan_source_for_secret(
                    lambda info=info: archive.open(info), canonical, allowlist
                )
                with archive.open(info) as stream:
                    digest = hashlib.sha256()
                    while chunk := stream.read(64 * 1024):
                        digest.update(chunk)
            except (KeyError, NotImplementedError, RuntimeError, OSError):
                unreadable.add(member)
                continue
            actual[canonical] = {
                "mode": permissions,
                "sha256": digest.hexdigest(),
                "type": "file",
            }
            if match is module.ALLOWLIST_BUDGET_EXHAUSTED:
                unreadable.add(member)
            elif match:
                secret_kind, line = match
                hits.append((member, line, secret_kind))
except (OSError, zipfile.BadZipFile, zipfile.LargeZipFile):
    print("FAIL: backup snapshot is unreadable or invalid.", file=sys.stderr)
    raise SystemExit(1)

if files == 0:
    unreadable.add("<empty-archive>")
for name in set(expected) - set(actual):
    incomplete.add(f"missing {safe_member(name)}")
for name in set(actual) - set(expected):
    incomplete.add(f"unexpected {safe_member(name)}")
for name in set(expected) & set(actual):
    if expected[name] != actual[name]:
        incomplete.add(f"changed {safe_member(name)}")
if allowlist_error is not None:
    print(
        f"FAIL: archived .secret-scan-allowlist is unusable: {allowlist_error}",
        file=sys.stderr,
    )
    raise SystemExit(1)

if hits and advisory:
    print("WARN: credential-like values found in backup snapshot. Values are redacted:")
    for member, line, kind in sorted(hits):
        suffix = f":{line}" if line else ""
        print(f"{member}{suffix}\t{kind}")
    advisory_hits = len(hits)
    hits = []

if hits or unsafe or unreadable or incomplete:
    if hits:
        print("FAIL: credential-like values found in backup snapshot. Values are redacted:", file=sys.stderr)
        for member, line, kind in sorted(hits):
            suffix = f":{line}" if line else ""
            print(f"{member}{suffix}\t{kind}", file=sys.stderr)
    if unsafe:
        print("FAIL: backup snapshot contains unsafe member(s):", file=sys.stderr)
        for member in sorted(unsafe):
            print(member, file=sys.stderr)
    if unreadable:
        print("FAIL: backup snapshot coverage is incomplete:", file=sys.stderr)
        for member in sorted(unreadable):
            print(member, file=sys.stderr)
    if incomplete:
        print("FAIL: backup snapshot does not match its source manifest:", file=sys.stderr)
        for item in sorted(incomplete):
            print(item, file=sys.stderr)
    raise SystemExit(1)

if advisory_hits:
    print(
        f"WARN: {advisory_hits} credential-like hit(s) left in the published "
        "snapshot because --advisory downgrades them to warnings."
    )
else:
    print("PASS: backup snapshot contains no credential-like values or unsafe members.")
PY
  exit $?
fi

if [ "${1:-}" = "--workspace" ]; then
  python3 - "$SOURCE_ROOT" "$ROOT" <<'PY'
import hashlib
import importlib.util
import os
import pathlib
import stat
import sys

source_root = pathlib.Path(sys.argv[1]).resolve()
root = pathlib.Path(sys.argv[2]).resolve()
module_path = source_root / ".claude" / "scripts" / "verify-bundle.py"
spec = importlib.util.spec_from_file_location("verify_bundle", module_path)
if spec is None or spec.loader is None:
    raise SystemExit("FAIL: cannot load the shared secret scanner.")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

advisory = os.environ.get("NASE_SCAN_ADVISORY") == "1"
workspace = root / "workspace"
hits = []
unreadable = set()
unsafe_links = set()
advisory_hits = 0

# Reviewed exceptions: `{sha256-of-line}  {workspace-relative path}  # reason`.
# Keyed by content hash rather than line number so appending to or compacting a
# daily log does not silently re-open a reviewed line, and editing that line
# does re-open it. No wildcards: one entry acknowledges exactly one line in
# exactly one file. Malformed or unreadable -> fail closed.
ALLOWLIST_PATH = workspace / ".secret-scan-allowlist"
allowlist = set()
allowlist_used = set()
allowlist_error = None

if ALLOWLIST_PATH.is_file() and not ALLOWLIST_PATH.is_symlink():
    try:
        allowlist, allowlist_error = module.parse_secret_scan_allowlist(
            ALLOWLIST_PATH.read_text(encoding="utf-8")
        )
    except (OSError, UnicodeError):
        allowlist_error = "the file could not be read"

BUDGET_EXHAUSTED = module.ALLOWLIST_BUDGET_EXHAUSTED


def scan_file(path):
    try:
        relative = path.relative_to(workspace).as_posix()
    except ValueError:
        relative = None
    return module.scan_source_for_secret(
        lambda: path.open("rb"), relative, allowlist, allowlist_used
    )


def safe_path(path):
    try:
        raw = pathlib.Path(path).relative_to(root).as_posix()
    except ValueError:
        raw = "<outside-root>"
    encoded = raw.encode("utf-8", "surrogateescape")
    if (
        any(ord(character) < 32 or 0xD800 <= ord(character) <= 0xDFFF for character in raw)
        or module.secret_kind(encoded)
    ):
        return f"<redacted-path:{hashlib.sha256(encoded).hexdigest()[:12]}>"
    return raw


def walk_error(error):
    unreadable.add(safe_path(error.filename or workspace))


def is_junction(path):
    # A Windows junction is a directory link that is_symlink() does not report.
    tag = getattr(os.lstat(path), "st_reparse_tag", 0)
    return tag == getattr(stat, "IO_REPARSE_TAG_MOUNT_POINT", -1)


if workspace.is_symlink() or (workspace.is_dir() and is_junction(workspace)):
    unsafe_links.add(safe_path(workspace))
elif workspace.is_dir():
    for directory, dirnames, filenames in os.walk(
        workspace,
        topdown=True,
        onerror=walk_error,
        followlinks=False,
    ):
        parent = pathlib.Path(directory)
        retained_dirs = []
        for name in dirnames:
            # Top-level `tmp` never enters the backup: the snapshot copy skips an
            # entry of that name of any type (2026-12 review A1), and it is excluded
            # from the manifest above, so scanning it here would let a scratch file
            # block a backup that could never have contained it. Nested `tmp/` is
            # backed up on both archivers and must stay scanned.
            if parent == workspace and name == "tmp":
                continue
            path = parent / name
            try:
                if path.is_symlink() or is_junction(path):
                    unsafe_links.add(safe_path(path))
                else:
                    retained_dirs.append(name)
            except OSError:
                unreadable.add(safe_path(path))
        dirnames[:] = retained_dirs

        for name in filenames:
            path = parent / name
            try:
                mode = os.lstat(path).st_mode
                if stat.S_ISLNK(mode):
                    unsafe_links.add(safe_path(path))
                    continue
                if not stat.S_ISREG(mode):
                    unreadable.add(safe_path(path))
                    continue
                match = scan_file(path)
            except OSError:
                unreadable.add(safe_path(path))
                continue
            if match is BUDGET_EXHAUSTED:
                unreadable.add(safe_path(path))
                continue
            if match:
                kind, line = match
                hits.append((safe_path(path), line, kind))

if allowlist_error is not None:
    print(f"FAIL: {ALLOWLIST_PATH.name} is unusable: {allowlist_error}", file=sys.stderr)
    raise SystemExit(1)

if hits and advisory:
    print("WARN: credential-like values found in the ignored workspace. Values are redacted:")
    for path, line, kind in sorted(hits):
        suffix = f":{line}" if line else ""
        print(f"{path}{suffix}\t{kind}")
    advisory_hits = len(hits)
    hits = []

if hits or unreadable or unsafe_links:
    if hits:
        print("FAIL: credential-like values found in the ignored workspace. Values are redacted:", file=sys.stderr)
        for path, line, kind in sorted(hits):
            suffix = f":{line}" if line else ""
            print(f"{path}{suffix}\t{kind}", file=sys.stderr)
        print(
            "Inspect each line locally without rendering the value. If it is genuinely not a\n"
            "credential, acknowledge that exact line by appending to workspace/.secret-scan-allowlist:\n"
            "  printf '%s' \"$(sed -n \"${LINE}p\" \"$FILE\")\" | shasum -a 256   # hash excludes the newline\n"
            "  then append '<sha256>  <path-relative-to-workspace/>  # reason'\n"
            "Editing the line later re-opens the finding. If it IS a credential, remove and rotate it.",
            file=sys.stderr,
        )
    if unreadable:
        print("FAIL: workspace secret scan was incomplete; unreadable file(s):", file=sys.stderr)
        for path in sorted(unreadable):
            print(path, file=sys.stderr)
    if unsafe_links:
        print("FAIL: workspace contains symbolic link(s) that could escape backup scope:", file=sys.stderr)
        for path in sorted(unsafe_links):
            print(path, file=sys.stderr)
    raise SystemExit(1)

stale = allowlist - allowlist_used
if stale:
    print(
        f"WARNING: {len(stale)} allowlist entr(y/ies) matched nothing; the line changed or moved:",
        file=sys.stderr,
    )
    for digest, target in sorted(stale):
        print(f"{digest[:12]}...  {target}", file=sys.stderr)

if advisory_hits:
    print(
        f"WARN: {advisory_hits} credential-like hit(s) left in the ignored workspace "
        "because --advisory downgrades them to warnings."
    )
else:
    print("PASS: no credential-like values found in the ignored workspace.")
PY
  exit $?
fi

if [ "$#" -ne 0 ]; then
  printf 'Usage: %s [--workspace [--advisory]|--stdin|--manifest SOURCE_DIR OUTPUT_JSON|--archive ZIP MANIFEST_JSON [--advisory]]\n' "$0" >&2
  exit 2
fi

if ! command -v rg >/dev/null 2>&1; then
  printf 'FAIL: rg is required for sensitive artifact scan.\n' >&2
  exit 1
fi

targets=(
  ".playwright-cli"
  ".playwright-mcp"
  ".omc"
  ".serena"
  ".full-review"
  ".claude/settings.local.json"
  "workspace/tmp"
  "workspace/logs"
  "workspace/cache"
)

existing_targets=()
for target in "${targets[@]}"; do
  if [ -e "$target" ]; then
    existing_targets+=("$target")
  fi
done

if [ "${#existing_targets[@]}" -eq 0 ]; then
  printf 'PASS: no local sensitive artifact directories found.\n'
  exit 0
fi

pattern='([Aa]uthorization[":[:space:]]*[[:space:]]*[Bb]earer[[:space:]]+[A-Za-z0-9._-]{20,}|(access_token|id_token|refresh_token)[A-Za-z0-9_"[:space:]=:-]{0,24}eyJ[A-Za-z0-9._-]+|-----BEGIN ([A-Z ]+ )?PRIVATE KEY-----)'

# rg exits 0 on a hit, 1 on none, and 2 on an error. An error with no hit printed would
# read as a clean scan, so it fails below.
rg_err=$(mktemp "${TMPDIR:-/tmp}/sensitive-scan-rg.XXXXXX")
trap 'rm -f "$rg_err"' EXIT
rg_rc=0
# Vendored dependency trees are third-party distributions, not local debug artifacts.
# Their bundled examples carry placeholder keys (botocore's IAM example includes a stub
# private key) that no author wrote here, and a scratch checkout under workspace/tmp can
# drop a whole virtualenv into scope.
hits=$(rg -nIl --hidden --no-ignore \
  -g '*.log' \
  -g '*.json' \
  -g '*.md' \
  -g '*.txt' \
  -g '*.yml' \
  -g '*.yaml' \
  -g '!**/.venv/**' \
  -g '!**/site-packages/**' \
  -g '!**/node_modules/**' \
  -e "$pattern" \
  "${existing_targets[@]}" 2>"$rg_err") || rg_rc=$?

# Windows ripgrep reports `\` paths. Rewrite them here: passing `--path-separator /`
# through MSYS makes rg fail, and the `|| true` above would turn that into a PASS.
if [[ "$OSTYPE" == msys || "$OSTYPE" == cygwin ]]; then
  hits=${hits//\\//}
fi

if [ -n "$hits" ]; then
  printf 'FAIL: sensitive values found in ignored local artifacts. Remove/rotate before sharing this workspace:\n' >&2
  printf '%s\n' "$hits" >&2
  exit 1
fi

if [ "$rg_rc" -gt 1 ]; then
  printf 'FAIL: the scan did not finish (rg exit %s), so a clean result cannot be trusted:\n' "$rg_rc" >&2
  head -n 5 "$rg_err" >&2
  exit 1
fi

printf 'PASS: no sensitive values found in local artifacts.\n'
