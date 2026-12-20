#!/usr/bin/env bash
# Differential test: the Python port of stop-backup against the bash
# implementation it replaced (tests/fixtures/stop-backup-legacy.sh).
#
# Two identical workspace fixtures run once each - legacy in one, the port in
# the other - and the observable results are compared: exit code, archive
# member set and modes, the normalized status log, and the backup state file
# (whose content fingerprint must match byte for byte).
#
# Run from repo root:  bash tests/hooks/test-stop-backup-differential.sh

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# shellcheck source=tests/lib/test-stop-backup-safety-helpers.sh
source "$ROOT/tests/lib/test-stop-backup-safety-helpers.sh"

LEGACY="$ROOT/tests/fixtures/stop-backup-legacy.sh"

pair() { # <name> -> repo path on stdout; the target is <fixture>/<name>-backups
  local repo="$fixture/$1"
  make_repo "$repo"
  cp "$LEGACY" "$repo/.claude/hooks/stop-backup-legacy.sh"
  printf 'backup-target=%s\n' "$fixture/$1-backups" >"$repo/.local-paths"
  mkdir -p "$repo/workspace/kb/general" "$repo/workspace/efforts" "$repo/workspace/logs"
  printf 'seed status\n' >"$repo/workspace/logs/.backup-status"
  printf 'alpha\n' >"$repo/workspace/kb/general/a.md"
  printf 'beta\n' >"$repo/workspace/efforts/b.md"
  printf '%s\n' "$repo"
}

legacy_repo=$(pair legacy)
port_repo=$(pair port)

out_legacy=$(cd "$legacy_repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup-legacy.sh 2>&1)
rc_legacy=$?
out_port=$(cd "$port_repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc_port=$?

assert_exit "exit code matches the legacy implementation" "$rc_legacy" "$rc_port" "$out_port"
# A shared failure would match every comparison below, so require a real baseline.
assert_exit "legacy oracle succeeded" 0 "$rc_legacy" "$out_legacy"
archive_count() { ls -1 "$1"/nase-backup-*.zip 2>/dev/null | wc -l | tr -d ' '; }
if [ "$(archive_count "$fixture/legacy-backups")" -ge 1 ]; then
  printf 'PASS  legacy oracle published an archive\n'
  pass=$((pass + 1))
else
  printf 'FAIL  legacy oracle published no archive\n      out: %s\n' "$out_legacy" >&2
  fail=$((fail + 1))
fi
assert_exit "archive count matches" "$(archive_count "$fixture/legacy-backups")" \
  "$(archive_count "$fixture/port-backups")" "$out_port"

# Member names and modes: the zip bytes differ by embedded timestamps, so the
# content is proven separately by the fingerprint comparison below.
members() {
  python3 - "$1" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as archive:
    for info in sorted(archive.infolist(), key=lambda entry: entry.filename):
        print(info.filename, oct(info.external_attr >> 16))
PY
}
legacy_zip=$(ls -1 "$fixture/legacy-backups"/nase-backup-*.zip | head -1)
port_zip=$(ls -1 "$fixture/port-backups"/nase-backup-*.zip | head -1)
if diff <(members "$legacy_zip") <(members "$port_zip") >"$fixture/members.diff"; then
  printf 'PASS  archived member set and modes match\n'
  pass=$((pass + 1))
else
  printf 'FAIL  archived member set and modes differ\n' >&2
  sed -n '1,10p' "$fixture/members.diff" >&2
  fail=$((fail + 1))
fi

normalize_status() {
  sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+ //; s/nase-backup-[0-9]{8}-[0-9]{6}\.zip/nase-backup-TS.zip/g; s/[0-9]+s old/NS old/g; s/—/-/g' "$1"
}
if diff <(normalize_status "$legacy_repo/workspace/logs/.backup-status") \
  <(normalize_status "$port_repo/workspace/logs/.backup-status") >"$fixture/status.diff"; then
  printf 'PASS  normalized status log matches\n'
  pass=$((pass + 1))
else
  printf 'FAIL  normalized status log differs\n' >&2
  sed -n '1,10p' "$fixture/status.diff" >&2
  fail=$((fail + 1))
fi

# The fingerprint must be identical: it is the hash of the archived manifest.
fingerprint() { sed -n 's/^last-content-fingerprint=//p' "$1"; }
if [ "$(fingerprint "$legacy_repo/.nase-backup-state")" = "$(fingerprint "$port_repo/.nase-backup-state")" ]; then
  printf 'PASS  content fingerprint matches\n'
  pass=$((pass + 1))
else
  printf 'FAIL  content fingerprint differs (legacy=%s port=%s)\n' \
    "$(fingerprint "$legacy_repo/.nase-backup-state")" \
    "$(fingerprint "$port_repo/.nase-backup-state")" >&2
  fail=$((fail + 1))
fi

# Second run on unchanged content: both must take the dedup skip.
out_legacy=$(cd "$legacy_repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup-legacy.sh 2>&1)
rc_legacy=$?
out_port=$(cd "$port_repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc_port=$?
assert_exit "dedup rerun exit code matches" "$rc_legacy" "$rc_port" "$out_port"
assert_output_contains "legacy rerun dedups" "$out_legacy" "workspace unchanged since last archive"
assert_output_contains "port rerun dedups" "$out_port" "workspace unchanged since last archive"
assert_exit "dedup rerun publishes nothing" 1 "$(archive_count "$fixture/port-backups")" "$out_port"
if diff <(normalize_status "$legacy_repo/workspace/logs/.backup-status") \
  <(normalize_status "$port_repo/workspace/logs/.backup-status") >"$fixture/status2.diff"; then
  printf 'PASS  dedup status log matches\n'
  pass=$((pass + 1))
else
  printf 'FAIL  dedup status log differs\n' >&2
  sed -n '1,10p' "$fixture/status2.diff" >&2
  fail=$((fail + 1))
fi

if [ "$fail" -ne 0 ]; then
  printf '\n%d differential assertion(s) failed.\n' "$fail" >&2
  exit 1
fi
printf '\nAll stop-backup differential tests passed.\n'
