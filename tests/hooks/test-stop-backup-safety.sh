#!/usr/bin/env bash
# Regression tests for .claude/hooks/stop-backup.sh safety guards.
#
# Run from repo root:  bash tests/hooks/test-stop-backup-safety.sh
# Exit 0 = all tests pass, exit N = N failures.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# shellcheck source=tests/lib/test-stop-backup-safety-helpers.sh
source "$ROOT/tests/lib/test-stop-backup-safety-helpers.sh"

# The literal path has depth 3, but canonicalizes to /tmp. The hook must reject
# the resolved path instead of trusting the raw string.
repo="$fixture/shallow-repo"
make_repo "$repo"
printf 'backup-target=/tmp/nase-stop-backup-test/..\n' > "$repo/.local-paths"
out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "reject canonicalized shallow target" 1 "$rc" "$out"
# On a drive-letter host the temp directory is not a shallow system path, so the same
# target is refused as an ancestor of the fixture repo; the resolved path is still named.
if { grep -qF -- "/tmp/nase-stop-backup-test/.." <<< "$out" \
  && grep -Eq -- 'resolves to: /(private/)?tmp' <<< "$out"; } \
  || grep -Eq -- 'target is ancestor of NASE_ROOT: [A-Za-z]:/' <<< "$out"; then
  printf 'PASS  rejection message includes raw and resolved paths\n'
  pass=$((pass + 1))
else
  printf 'FAIL  rejection message missing raw or resolved path\n      out: %s\n' "$out" >&2
  fail=$((fail + 1))
fi

# A workspace that lost its content must not become the newest backup.
repo="$fixture/empty-workspace-repo"
target="$fixture/empty-workspace-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
rm "$repo/workspace/context.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "reject a workspace without context.md and kb/" 1 "$rc" "$out"
assert_output_contains "the empty workspace rejection says why" "$out" "source workspace/ is missing or empty"
assert_exit "an empty workspace publishes nothing" 0 "$(count_archives "$target")" "$out"
mkdir "$repo/workspace/kb"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "kb/ alone is enough for a backup" 0 "$rc" "$out"
assert_exit "a kb/-only workspace publishes one backup" 1 "$(count_archives "$target")" "$out"

# A case-variant spelling of a path inside the workspace is the same directory on
# macOS and Windows; the guard compares case-insensitively so it is refused even on
# a case-sensitive volume.
repo="$fixture/case-target-repo"
make_repo "$repo"
printf 'backup-target=%s\n' "$repo/WORKSPACE/backups" > "$repo/.local-paths"
out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "reject a workspace target spelled in another case" 1 "$rc" "$out"
assert_output_contains "the case-variant rejection names workspace/" "$out" "must be outside workspace/"

# APFS and Windows also fold Unicode case and normalization: "ß" and "SS", or a
# composed and a decomposed accent, name one directory there.
repo="$fixture/Straße-repo"
make_repo "$repo"
printf 'backup-target=%s\n' "$fixture/STRASSE-repo/workspace/backups" > "$repo/.local-paths"
out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "reject a workspace target that differs only by Unicode folding" 1 "$rc" "$out"

# Normalization counts too: "café" composed and decomposed are one name on APFS.
# Spell the combining accent as bytes: printf's \u escape only expands in a UTF-8
# locale, and CI runs bash with --noprofile in the C locale.
repo="$fixture/café-repo"
make_repo "$repo"
printf 'backup-target=%s\n' "$fixture/cafe$(printf '\xcc\x81')-repo/workspace/backups" > "$repo/.local-paths"
out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "reject a workspace target that differs only by Unicode normalization" 1 "$rc" "$out"

omitbin="$fixture/omitbin"
mkdir -p "$omitbin"
cat > "$omitbin/zip" <<'SH'
#!/usr/bin/env bash
out=""
for arg in "$@"; do
  case "$arg" in
    -*) ;;
    *) out="$arg"; break ;;
  esac
done
python3 - "$out" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1], "w") as archive:
    archive.write("context.md", "context.md")
PY
SH
chmod +x "$omitbin/zip"
install_7z_shim "$omitbin"
repo="$fixture/incomplete-archive-repo"
target="$fixture/incomplete-archive-backups"
make_repo "$repo"
printf 'must be backed up\n' > "$repo/workspace/important.md"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$omitbin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup rejects an archive that omits a source file" 1 "$rc" "$out"
assert_output_contains "incomplete archive rejection is explicit" "$out" "does not match its source manifest"
if ! has_archive "$target" 2>/dev/null; then
  printf 'PASS  incomplete archive creates no external backup\n'
  pass=$((pass + 1))
else
  printf 'FAIL  incomplete archive was published\n' >&2
  fail=$((fail + 1))
fi

authoritybin="$fixture/authoritybin"
mkdir -p "$authoritybin"
cat > "$authoritybin/zip" <<'SH'
#!/usr/bin/env bash
out=""
for arg in "$@"; do
  case "$arg" in
    -*) ;;
    *) out="$arg"; break ;;
  esac
done
printf '{}\n' > "$(dirname "$out")/source-manifest.json"
exec "$REAL_ZIP" "$@"
SH
chmod +x "$authoritybin/zip"
install_7z_shim "$authoritybin"
repo="$fixture/manifest-authority-repo"
target="$fixture/manifest-authority-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$authoritybin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup rejects an archiver that rewrites the bound manifest" 1 "$rc" "$out"
assert_output_contains "manifest authority rejection is explicit" "$out" "snapshot authority changed"

extradirbin="$fixture/extradirbin"
mkdir -p "$extradirbin"
cat > "$extradirbin/zip" <<'SH'
#!/usr/bin/env bash
out=""
for arg in "$@"; do
  case "$arg" in
    -*) ;;
    *) out="$arg"; break ;;
  esac
done
"$REAL_ZIP" "$@" || exit $?
python3 - "$out" <<'PY'
import stat
import sys
import zipfile

entry = zipfile.ZipInfo("unexpected/")
entry.create_system = 3
entry.external_attr = (stat.S_IFDIR | 0o755) << 16
with zipfile.ZipFile(sys.argv[1], "a") as archive:
    archive.writestr(entry, b"")
PY
SH
chmod +x "$extradirbin/zip"
install_7z_shim "$extradirbin"
repo="$fixture/extra-directory-repo"
target="$fixture/extra-directory-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$extradirbin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup rejects an archive with an extra directory" 1 "$rc" "$out"
assert_output_contains "extra directory rejection is explicit" "$out" "does not match its source manifest"

repo="$fixture/inside-workspace-repo"
make_repo "$repo"
printf 'backup-target=%s\n' "$repo/workspace/backups" > "$repo/.local-paths"
out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "reject target inside workspace" 1 "$rc" "$out"
assert_output_contains "inside-workspace rejection explains boundary" "$out" "backup target must be outside workspace/"

repo="$fixture/canonical-inside-workspace-repo"
make_repo "$repo"
printf 'backup-target=%s\n' "$repo/workspace/../workspace/backups" > "$repo/.local-paths"
out=$(cd "$repo" && bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "reject canonicalized target inside workspace" 1 "$rc" "$out"
assert_output_contains "canonical inside-workspace message includes resolved path" "$out" "resolves to:"
assert_output_contains "canonical inside-workspace message includes workspace target" "$out" "canonical-inside-workspace-repo/workspace/backups"

repo="$fixture/no-repo-paths-repo"
target="$fixture/no-repo-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup succeeds with only backup-target configured" 0 "$rc" "$out"
if has_archive "$target"; then
  printf 'PASS  backup archive created without repo path entries\n'
  pass=$((pass + 1))
else
  printf 'FAIL  expected backup archive was not created\n      out: %s\n' "$out" >&2
  fail=$((fail + 1))
fi

repo="$fixture/runtime-reference-repo"
target="$fixture/runtime-reference-backups"
make_repo "$repo"
runtime_field='pass''word'
runtime_client_field='client_''secret'
printf '%s\n' \
  "$runtime_field = secrets.token_urlsafe(32)" \
  "$runtime_client_field = vault.get_secret(\"client-secret\")" \
  "$runtime_field = getpass.getpass()" \
  "$runtime_field = input(\"Password: \")" \
  > "$repo/workspace/safe-runtime-references.py"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "safe runtime credential expressions do not block backup" 0 "$rc" "$out"
if has_archive "$target"; then
  printf 'PASS  runtime-reference backup archive created\n'
  pass=$((pass + 1))
else
  printf 'FAIL  runtime-reference backup archive missing\n' >&2
  fail=$((fail + 1))
fi

if [ "$SYMLINKS" != 1 ]; then
  skip "backup rejects workspace symlink before archive (no symlink support)"
  skip "symlink rejection names the security preflight (no symlink support)"
  skip "symlink rejection creates no archive (no symlink support)"
else
repo="$fixture/symlink-source-repo"
target="$fixture/symlink-source-backups"
outside="$fixture/symlink-outside.txt"
make_repo "$repo"
printf 'outside marker\n' > "$outside"
ln -s "$outside" "$repo/workspace/external-link.txt"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup rejects workspace symlink before archive" 1 "$rc" "$out"
assert_output_contains "symlink rejection names the security preflight" "$out" "workspace security preflight failed"
if ! has_archive "$target" 2>/dev/null; then
  printf 'PASS  symlink rejection creates no archive\n'
  pass=$((pass + 1))
else
  printf 'FAIL  symlink rejection created an archive\n' >&2
  fail=$((fail + 1))
fi
fi

racebin="$fixture/racebin"
mkdir -p "$racebin"
cat > "$racebin/zip" <<'SH'
#!/usr/bin/env bash
rm -f mutable.txt
ln -s "$RACE_OUTSIDE" mutable.txt
exec "$REAL_ZIP" "$@"
SH
chmod +x "$racebin/zip"
install_7z_shim "$racebin"
repo="$fixture/raced-symlink-source-repo"
target="$fixture/raced-symlink-source-backups"
outside="$fixture/raced-symlink-outside.txt"
make_repo "$repo"
printf 'safe before preflight\n' > "$repo/workspace/mutable.txt"
printf 'external marker\n' > "$outside"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && RACE_OUTSIDE="$outside" PATH="$racebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup rejects symlink inserted after live preflight" 1 "$rc" "$out"
assert_output_contains "raced snapshot rejection is explicit" "$out" "private workspace snapshot changed during archive creation"
if ! has_archive "$target" 2>/dev/null; then
  printf 'PASS  raced symlink creates no external archive\n'
  pass=$((pass + 1))
else
  printf 'FAIL  raced symlink created an external archive\n' >&2
  fail=$((fail + 1))
fi

repo="$fixture/plaintext-source-repo"
target="$fixture/plaintext-source-backups"
make_repo "$repo"
credential_key='ADMIN_PASSWORD'
printf '%s\n' "$credential_key = \"two word canary\"" > "$repo/workspace/local-config.txt"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup with quoted plaintext credential still runs" 0 "$rc" "$out"
assert_output_contains "quoted plaintext credential is reported as a warning" "$out" "credential-like values in workspace were backed up"
if grep -q '\[WARNING\] credential-like values in workspace were backed up' \
  "$repo/workspace/logs/.backup-status" 2>/dev/null; then
  printf 'PASS  the advisory warning is recorded in .backup-status for the next session\n'
  pass=$((pass + 1))
else
  printf 'FAIL  the advisory warning is missing from .backup-status\n' >&2
  fail=$((fail + 1))
fi
if has_archive "$target" 2>/dev/null; then
  printf 'PASS  quoted plaintext credential is advisory and the archive is created\n'
  pass=$((pass + 1))
else
  printf 'FAIL  quoted plaintext credential blocked the archive\n' >&2
  fail=$((fail + 1))
fi

repo="$fixture/escaped-json-source-repo"
target="$fixture/escaped-json-source-backups"
make_repo "$repo"
printf '{\\"%s\\":\\"%s\\"}\n' "$credential_key" "escaped-json-canary-4831" \
  > "$repo/workspace/escaped.json"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup with escaped JSON credential still runs" 0 "$rc" "$out"
assert_output_contains "escaped JSON credential is reported as a warning" "$out" "credential-like values in workspace were backed up"
if has_archive "$target" 2>/dev/null; then
  printf 'PASS  escaped JSON credential is advisory and the archive is created\n'
  pass=$((pass + 1))
else
  printf 'FAIL  escaped JSON credential blocked the archive\n' >&2
  fail=$((fail + 1))
fi

repo="$fixture/triple-quoted-source-repo"
target="$fixture/triple-quoted-source-backups"
make_repo "$repo"
printf '%s=%s%s%s\n' "$credential_key" '"""' "triple-quoted-canary-4831" '"""' \
  > "$repo/workspace/local-config.py"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup with triple-quoted credential still runs" 0 "$rc" "$out"
assert_output_contains "triple-quoted credential is reported as a warning" "$out" "credential-like values in workspace were backed up"
if has_archive "$target" 2>/dev/null; then
  printf 'PASS  triple-quoted credential is advisory and the archive is created\n'
  pass=$((pass + 1))
else
  printf 'FAIL  triple-quoted credential blocked the archive\n' >&2
  fail=$((fail + 1))
fi

repo="$fixture/short-declaration-source-repo"
target="$fixture/short-declaration-source-backups"
make_repo "$repo"
printf '%s := "%s"\n' "$credential_key" "short-declaration-canary" > "$repo/workspace/local-config.go"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup with a short-declaration credential still runs" 0 "$rc" "$out"
assert_output_contains "a short-declaration credential is reported as a warning" "$out" "credential-like values in workspace were backed up"
if has_archive "$target" 2>/dev/null; then
  printf 'PASS  a short-declaration credential is advisory and the archive is created\n'
  pass=$((pass + 1))
else
  printf 'FAIL  a short-declaration credential blocked the archive\n' >&2
  fail=$((fail + 1))
fi

repo="$fixture/overlong-credential-source-repo"
target="$fixture/overlong-credential-source-backups"
make_repo "$repo"
printf '%s="' "$credential_key" > "$repo/workspace/local-config.txt"
printf '%04097d' 0 | tr '0' 'x' >> "$repo/workspace/local-config.txt"
printf '"\n' >> "$repo/workspace/local-config.txt"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup with an overlong quoted credential still runs" 0 "$rc" "$out"
assert_output_contains "an overlong quoted credential is reported as a warning" "$out" "credential-like values in workspace were backed up"
if has_archive "$target" 2>/dev/null; then
  printf 'PASS  an overlong quoted credential is advisory and the archive is created\n'
  pass=$((pass + 1))
else
  printf 'FAIL  an overlong quoted credential blocked the archive\n' >&2
  fail=$((fail + 1))
fi

repo="$fixture/sensitive-commit-subject-repo"
target="$fixture/sensitive-commit-subject-backups"
commit_repo="$fixture/sensitive-commit-source"
make_repo "$repo"
mkdir -p "$commit_repo"
git -C "$commit_repo" init -q
git -C "$commit_repo" config user.email "nase-test@example.com"
git -C "$commit_repo" config user.name "nase test"
printf 'safe\n' > "$commit_repo/file.txt"
git -C "$commit_repo" add file.txt
commit_subject="$credential_key = \"subject_canary_2481\""
git -C "$commit_repo" commit -q -m "$commit_subject"
printf 'second\n' >> "$commit_repo/file.txt"
git -C "$commit_repo" add file.txt
escaped_subject="{\\\"$credential_key\\\":\\\"escaped_subject_canary_2481\\\"}"
git -C "$commit_repo" commit -q -m "$escaped_subject"
printf 'backup-target=%s\nsource=%s\n' "$target" "$commit_repo" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "credential-like commit subject is skipped before workspace write" 0 "$rc" "$out"
assert_output_contains "credential-like commit subject skip is reported" "$out" "skipped a commit summary containing a credential-like value"
if ! grep -R -q subject_canary_2481 "$repo/workspace"; then
  printf 'PASS  credential-like commit subject never reaches workspace\n'
  pass=$((pass + 1))
else
  printf 'FAIL  credential-like commit subject reached workspace\n' >&2
  fail=$((fail + 1))
fi
if ! grep -R -q escaped_subject_canary_2481 "$repo/workspace"; then
  printf 'PASS  escaped credential commit subject never reaches workspace\n'
  pass=$((pass + 1))
else
  printf 'FAIL  escaped credential commit subject reached workspace\n' >&2
  fail=$((fail + 1))
fi

repo="$fixture/tilde-target-repo"
home_dir="$fixture/home"
target="$home_dir/nase-backups"
mkdir -p "$home_dir"
make_repo "$repo"
printf 'backup-target=~/nase-backups\n' > "$repo/.local-paths"
out=$(cd "$repo" && HOME="$home_dir" PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup expands tilde target before archive" 0 "$rc" "$out"
if has_archive "$target"; then
  printf 'PASS  tilde backup archive created under HOME\n'
  pass=$((pass + 1))
else
  printf 'FAIL  expected tilde backup archive under HOME\n      out: %s\n' "$out" >&2
  fail=$((fail + 1))
fi
if [ ! -d "$repo/~/nase-backups" ]; then
  printf 'PASS  no literal tilde backup directory created\n'
  pass=$((pass + 1))
else
  printf 'FAIL  literal tilde backup directory was created\n' >&2
  fail=$((fail + 1))
fi

repo="$fixture/append-only-log-repo"
target="$fixture/append-only-backups"
make_repo "$repo"
git -C "$repo" config user.email "nase-test@example.com"
git -C "$repo" config user.name "nase test"
git -C "$repo" add workspace/context.md
git -C "$repo" commit -q -m "seed workspace"
today=$(date +%Y-%m-%d)
mkdir -p "$repo/workspace/logs"
cat > "$repo/workspace/logs/$today.md" <<'LOG'
# Work Log

## Sessions
- 09:00 | test: keep this session entry

## Commits
manual commit note that must stay
LOG
printf 'backup-target=%s\nself=%s\n' "$target" "$repo" > "$repo/.local-paths"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "backup keeps existing commit log content" 0 "$rc" "$out"
if grep -qF "manual commit note that must stay" "$repo/workspace/logs/$today.md"; then
  printf 'PASS  existing commit section was not rewritten\n'
  pass=$((pass + 1))
else
  printf 'FAIL  existing commit section was rewritten\n      log: %s\n' "$(cat "$repo/workspace/logs/$today.md")" >&2
  fail=$((fail + 1))
fi
assert_output_contains "new commit summary appended" "$(cat "$repo/workspace/logs/$today.md")" "seed workspace"

# --- content dedup: an unchanged workspace must not publish a second archive ----------
# The hook appends to workspace/logs/.backup-status on every run, so a naive manifest
# fingerprint would differ every time and dedup would never fire. These cases pin that
# the churn file is excluded from the fingerprint but real content changes are not.
repo="$fixture/dedup-repo"
target="$fixture/dedup-backups"
make_repo "$repo"
printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
# A real workspace already has logs/; without it the first run would create the
# directory and the second would see a genuinely different tree.
mkdir -p "$repo/workspace/logs"
cat > "$repo/workspace/logs/$(date +%Y-%m-%d).md" <<'LOG'
# Work Log

## Sessions
- 09:00 | test: seed entry
LOG

out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "first backup succeeds" 0 "$rc" "$out"
assert_exit "first run published one archive" 1 "$(count_archives "$target")" "$out"

sleep 1
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "unchanged rerun succeeds" 0 "$rc" "$out"
assert_output_contains "unchanged rerun reports a skip" "$out" "workspace unchanged since last archive"
assert_exit "unchanged rerun published no second archive" 1 "$(count_archives "$target")" "$out"

sleep 1
printf 'changed content\n' > "$repo/workspace/context.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "changed workspace succeeds" 0 "$rc" "$out"
assert_exit "changed workspace published a second archive" 2 "$(count_archives "$target")" "$out"

# Dedup must stay bound to the exact validated archive. If that archive disappears
# while an older one remains, the older bytes cannot satisfy the current fingerprint.
latest_archive=$(ls -1 "$target"/nase-backup-*.zip | sort | tail -1)
rm -f "$latest_archive"
sleep 1
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "missing fingerprint-bound archive re-publishes" 0 "$rc" "$out"
assert_exit "older unrelated archive does not suppress replacement" 2 "$(count_archives "$target")" "$out"

# The recorded archive name alone is not enough: storage corruption must not
# leave an empty or changed file satisfying the current workspace fingerprint.
latest_archive=$(ls -1 "$target"/nase-backup-*.zip | sort | tail -1)
: > "$latest_archive"
sleep 1
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "corrupted fingerprint-bound archive re-publishes" 0 "$rc" "$out"
assert_exit "corrupted archive does not suppress replacement" 3 "$(count_archives "$target")" "$out"

# Dedup must never mean "no current backup": once the fingerprint-bound archive
# falls outside a days policy, the hook publishes a replacement before pruning it.
rm -f "$target"/nase-backup-*.zip "$repo/.nase-backup-state"
printf 'backup_retention: days:1\nbackup_min_interval_minutes: 0\n' > "$repo/workspace/config.md"
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "days-policy seed backup succeeds" 0 "$rc" "$out"
latest_archive=$(ls -1 "$target"/nase-backup-*.zip | sort | tail -1)
expired_archive="$target/nase-backup-20000101-000000.zip"
mv "$latest_archive" "$expired_archive"
sed -i.bak 's/^last-archive=.*/last-archive=nase-backup-20000101-000000.zip/' "$repo/.nase-backup-state"
rm -f "$repo/.nase-backup-state.bak"
sleep 1
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "expired fingerprint-bound archive triggers replacement" 0 "$rc" "$out"
assert_exit "expired archive is pruned after replacement" 1 "$(count_archives "$target")" "$out"

# With the same content but every archive removed, the hook has to publish again
# rather than trust the stored fingerprint.
sleep 1
rm -f "$target"/nase-backup-*.zip
out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
rc=$?
assert_exit "empty target re-publishes despite matching fingerprint" 0 "$rc" "$out"
assert_exit "empty target regained an archive" 1 "$(count_archives "$target")" "$out"

# --- names that restore treats as one -------------------------------------------------
# "café.md" composed and decomposed, spelled as bytes: two files on Linux and NTFS.
repo="$fixture/name-collision-repo"
target="$fixture/name-collision-backups"
make_repo "$repo"
mkdir -p "$repo/workspace/names"
printf 'composed\n' > "$repo/workspace/names/caf$(printf '\xc3\xa9').md"
printf 'decomposed\n' > "$repo/workspace/names/cafe$(printf '\xcc\x81').md"
if [ "$(find "$repo/workspace/names" -type f | wc -l | tr -d ' ')" != 2 ]; then
  skip "a backup with colliding names is still made (this file system merges them)"
  skip "colliding names are recorded before the archive (this file system merges them)"
  skip "a backup with colliding names publishes an archive (this file system merges them)"
else
  printf 'backup-target=%s\n' "$target" > "$repo/.local-paths"
  out=$(cd "$repo" && PATH="$fakebin:$SYSPATH" bash .claude/hooks/stop-backup.sh 2>&1)
  rc=$?
  assert_exit "a backup with colliding names is still made" 0 "$rc" "$out"
  collision_order=$(awk '
    /\[WARNING\].*restore will refuse this backup until one is renamed/ { printf "warning " }
    /\[OK\] created / { printf "created " }' "$repo/workspace/logs/.backup-status")
  assert_exit "colliding names are recorded before the archive" "warning created " "$collision_order" "$out"
  assert_exit "a backup with colliding names publishes an archive" 1 "$(count_archives "$target")" "$out"
fi

printf '\n--- %d pass, %d fail, %d skipped ---\n' "$pass" "$fail" "$skips"
exit "$fail"
