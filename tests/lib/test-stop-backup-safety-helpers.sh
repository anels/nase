#!/usr/bin/env bash
# Setup shared by test-stop-backup-safety.sh, test-stop-backup-archive.sh and
# test-stop-backup-locks.sh. Source it after ROOT is set.

# The hook prefers NASE_ROOT to the repo it runs in. Never inherit a real workspace.
unset NASE_ROOT

source "$ROOT/tests/lib/stage-scripts.sh"
HOOK="$ROOT/.claude/hooks/stop-backup.sh"

fail=0
pass=0

assert_exit() {
  local desc="$1" expected="$2" actual="$3" out="$4"
  if [ "$actual" = "$expected" ]; then
    printf 'PASS  %s (exit=%s)\n' "$desc" "$actual"
    pass=$((pass + 1))
  else
    printf 'FAIL  %s (expected exit=%s, got %s)\n      out: %s\n' "$desc" "$expected" "$actual" "$out" >&2
    fail=$((fail + 1))
  fi
}

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT

# The hook runs on a restricted PATH so a real archiver cannot shadow the stubs. Where
# git, python3, or jq live outside the system directories (Git Bash on Windows), reach
# each through a one-tool wrapper instead of exposing its whole install directory.
SYSPATH="/usr/bin:/bin:/usr/sbin:/sbin"
sysbin="$fixture/sysbin"
mkdir -p "$sysbin"
for tool in git python3 jq; do
  if ! PATH="$SYSPATH" command -v "$tool" >/dev/null 2>&1 && tool_path=$(command -v "$tool" 2>/dev/null); then
    printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$tool_path" > "$sysbin/$tool"
    chmod +x "$sysbin/$tool"
  fi
done
SYSPATH="$SYSPATH:$sysbin"
skips=0
skip() {
  printf 'SKIP  %s\n' "$1"
  skips=$((skips + 1))
}
# Git Bash without native symlink support makes `ln -s` copy the target, so a symlink
# case there would pass or fail for the wrong reason.
# shellcheck disable=SC2034 # read by the test files that source this one
if ln -s probe-target "$fixture/symlink-probe" 2>/dev/null && [ -L "$fixture/symlink-probe" ]; then
  SYMLINKS=1
else
  SYMLINKS=0
fi
rm -rf "$fixture/symlink-probe"

# Three stubs wrap a working archiver. Use the system zip where there is one, and the
# Python stand-in defined below where there is not.
if [ -x /usr/bin/zip ]; then
  export REAL_ZIP=/usr/bin/zip
else
  export REAL_ZIP="$fixture/fakebin/zip"
fi

make_repo() {
  local repo_path="$1"
  mkdir -p "$repo_path/.claude/hooks" "$repo_path/.claude/scripts" "$repo_path/tests" "$repo_path/workspace"
  git -C "$repo_path" init -q
  cp "$HOOK" "$repo_path/.claude/hooks/stop-backup.sh"
  cp "${HOOK%.sh}.py" "$repo_path/.claude/hooks/stop-backup.py"
  stage_hook_lib "$repo_path"
  stage_scripts "$repo_path/.claude/scripts" verify-bundle.py commit-log-append.py nase_log.py nase_config.py
  cp "$ROOT/tests/check-local-sensitive-artifacts.sh" "$repo_path/tests/check-local-sensitive-artifacts.sh"
  printf '# Workspace Context\n' > "$repo_path/workspace/context.md"
  # These tests drive the hook repeatedly within seconds. The production default
  # throttle (30 minutes) would make every run after the first a no-op, so each
  # fixture disables it explicitly; the throttle's own cases are in
  # test-stop-backup-archive.sh.
  printf 'backup_min_interval_minutes: 0\n' > "$repo_path/workspace/config.md"
}

assert_output_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$haystack"; then
    printf 'PASS  %s\n' "$desc"
    pass=$((pass + 1))
  else
    printf 'FAIL  %s\n      missing: %s\n      out: %s\n' "$desc" "$needle" "$haystack" >&2
    fail=$((fail + 1))
  fi
}

# stop-backup.sh prefers 7z and only falls back to zip, so a fixture that shadows zip alone
# is bypassed wherever 7z sits on the restricted PATH (/usr/bin on Linux, but not the
# Homebrew prefix on macOS). That silently ran the real archiver: the rejection cases failed
# on CI and the success cases passed vacuously. Shadow 7z in every fixture and route it to
# that fixture's own zip stub so both archiver branches exercise the same fake archive.
install_7z_shim() {
  local dir="$1"
  cat > "$dir/7z" <<'SH'
#!/usr/bin/env bash
out=""
for arg in "$@"; do
  case "$arg" in
    *.zip) out="$arg"; break ;;
  esac
done
[ -n "$out" ] || exit 2
exec "$(dirname "$0")/zip" -qry "$out" . -x "tmp/*"
SH
  chmod +x "$dir/7z"
}

fakebin="$fixture/fakebin"
mkdir -p "$fakebin"
cat > "$fakebin/zip" <<'SH'
#!/usr/bin/env bash
out=""
for arg in "$@"; do
  case "$arg" in
    -*) ;;
    *) out="$arg"; break ;;
  esac
done
[ -n "$out" ] || exit 1
mkdir -p "$(dirname "$out")"
python3 - "$out" <<'PY'
import os
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1], "w") as archive:
    for directory, dirnames, filenames in os.walk("."):
        if directory == ".":
            dirnames[:] = [name for name in dirnames if name != "tmp"]
        for name in dirnames:
            source = os.path.join(directory, name)
            archive.write(source, os.path.relpath(source, "."))
        for name in filenames:
            source = os.path.join(directory, name)
            archive.write(source, os.path.relpath(source, "."))
PY
SH
chmod +x "$fakebin/zip"
install_7z_shim "$fakebin"

has_archive() {
  local found
  found=$(find "$1" -name 'nase-backup-*.zip' -print -quit) && [[ -n "$found" ]]
}

count_archives() {
  ls -1 "$1"/nase-backup-*.zip 2>/dev/null | wc -l | tr -d ' '
}
