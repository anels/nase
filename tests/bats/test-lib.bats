#!/usr/bin/env bats
# Bats suite for the shared test library. tests/lib/assert.sh and
# tests/lib/platform.sh back every handwritten shell suite; a silent regression
# there would turn batches of suites green for the wrong reason or quietly skip
# their platform probes. New bash tests are bats suites (one function per test,
# TAP output); the legacy handwritten suites stay as they are and migrate
# opportunistically when a change touches them. Assertions are bare commands: a
# non-zero return fails the test, which keeps the suite independent of any bats
# version's helper set.

LIB=$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/lib

@test "pass prints the PASS line" {
  # shellcheck source=tests/lib/assert.sh
  source "$LIB/assert.sh"
  run pass "a passing check"
  [ "$status" -eq 0 ]
  [ "$output" = "PASS  a passing check" ]
}

@test "fail prints FAIL to stderr and bumps the counter" {
  # shellcheck source=tests/lib/assert.sh
  source "$LIB/assert.sh"
  failures=0
  fail "a broken check" 2>"$BATS_TEST_TMPDIR/err"
  [ "$failures" -eq 1 ]
  run cat "$BATS_TEST_TMPDIR/err"
  [ "$output" = "FAIL  a broken check" ]
}

@test "assert_cmd passes a true command and counts a false one" {
  # shellcheck source=tests/lib/assert.sh
  source "$LIB/assert.sh"
  run assert_cmd "a true assertion" true
  [ "$status" -eq 0 ]
  [ "$output" = "PASS  a true assertion" ]
  failures=0
  # Not under run(): the counter is the caller's shell, which run() isolates.
  assert_cmd "a false assertion" false 2>"$BATS_TEST_TMPDIR/err"
  [ "$failures" -eq 1 ]
  grep -qF 'FAIL  a false assertion' "$BATS_TEST_TMPDIR/err"
}

@test "assert_contains matches a fixed string and counts an absent one" {
  # shellcheck source=tests/lib/assert.sh
  source "$LIB/assert.sh"
  printf 'alpha beta\n' > "$BATS_TEST_TMPDIR/f"
  run assert_contains "contains alpha" "$BATS_TEST_TMPDIR/f" "alpha"
  [ "$status" -eq 0 ]
  [ "$output" = "PASS  contains alpha" ]
  failures=0
  assert_contains "missing gamma" "$BATS_TEST_TMPDIR/f" "gamma" 2>"$BATS_TEST_TMPDIR/err"
  [ "$failures" -eq 1 ]
  grep -qF 'FAIL  missing gamma' "$BATS_TEST_TMPDIR/err"
}

@test "plat_native_path passes a POSIX path through unchanged where cygpath is absent" {
  # shellcheck source=tests/lib/platform.sh
  source "$LIB/platform.sh"
  run plat_native_path "/tmp/some/path"
  [ "$status" -eq 0 ]
  if command -v cygpath >/dev/null 2>&1; then
    [ "$output" = "$(cygpath -m /tmp/some/path)" ]
  else
    [ "$output" = "/tmp/some/path" ]
  fi
}

@test "plat_sha256 hashes stdin to the known digest" {
  # shellcheck source=tests/lib/platform.sh
  source "$LIB/platform.sh"
  printf abc | plat_sha256 > "$BATS_TEST_TMPDIR/digest"
  [ "$(cat "$BATS_TEST_TMPDIR/digest")" = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" ]
}

@test "the shasum stand-in hashes stdin where shasum is not on PATH" {
  # shellcheck source=tests/lib/platform.sh
  source "$LIB/platform.sh"
  if command -v shasum >/dev/null 2>&1; then
    printf 'shasum is on PATH; the stand-in is not installed here\n' >&2
    return 0
  fi
  out=$(printf abc | shasum -a 256)
  [ "$out" = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" ]
  if shasum -a 1 </dev/null >/dev/null 2>&1; then
    printf 'the stand-in must reject arguments other than -a 256\n' >&2
    return 1
  fi
}

@test "plat_modes_stored agrees with what stat reads back" {
  # shellcheck source=tests/lib/platform.sh
  source "$LIB/platform.sh"
  probe=$(mktemp)
  chmod 600 "$probe" 2>/dev/null
  mode=$(stat -c '%a' "$probe" 2>/dev/null || stat -f '%Lp' "$probe" 2>/dev/null)
  if [ "$mode" = "600" ]; then
    plat_modes_stored
  else
    # stat cannot read the mode back here; the probe must refuse to vouch too.
    if plat_modes_stored; then
      printf 'stat cannot read modes back, but the probe vouched for them\n' >&2
      return 1
    fi
  fi
}

@test "plat_perms_enforced agrees with what a read actually does" {
  # shellcheck source=tests/lib/platform.sh
  source "$LIB/platform.sh"
  probe=$(mktemp)
  chmod 000 "$probe" 2>/dev/null
  if cat "$probe" >/dev/null 2>&1; then
    # Root (or a filesystem that ignores modes) reads anyway; the probe must too.
    if ! plat_perms_enforced; then
      printf 'reads succeed, but the probe claims permissions are enforced\n' >&2
      return 1
    fi
  else
    plat_perms_enforced
  fi
  chmod 600 "$probe" 2>/dev/null
}

@test "make_symlink creates a real symlink where the platform supports it" {
  # shellcheck source=tests/lib/platform.sh
  source "$LIB/platform.sh"
  if ! plat_symlinks_real; then
    printf 'symlinks are not real on this platform\n' >&2
    return 0
  fi
  printf x > "$BATS_TEST_TMPDIR/target"
  make_symlink "$BATS_TEST_TMPDIR/target" "$BATS_TEST_TMPDIR/link"
  [ -L "$BATS_TEST_TMPDIR/link" ]
}

@test "plat_path_tool exposes a real command through an exec wrapper" {
  # shellcheck source=tests/lib/platform.sh
  source "$LIB/platform.sh"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  plat_path_tool bash "$BATS_TEST_TMPDIR/bin"
  [ -x "$BATS_TEST_TMPDIR/bin/bash" ] || {
    printf 'no wrapper written for a real command on PATH\n' >&2
    return 1
  }
  out=$("$BATS_TEST_TMPDIR/bin/bash" -c 'printf ok')
  [ "$out" = "ok" ]
}

@test "plat_export_weak_lock stays quiet when Python has fcntl" {
  # shellcheck source=tests/lib/platform.sh
  source "$LIB/platform.sh"
  if python3 -c 'import fcntl' 2>/dev/null; then
    plat_export_weak_lock
    [ -z "${NASE_WEAK_LOCK:-}" ]
  fi
}
