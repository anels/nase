#!/usr/bin/env bash
# Shared assertion harness for hook and CLI test scripts, with one polarity:
# report 1 = pass. Copying a call between files keeps its meaning because every
# file sources this instead of carrying a private report() with its own reading
# of the first argument.
#
# Source it after ROOT is set; the counters and report() come with it.

pass=0
fail=0

report() {
  local ok="$1" label="$2" detail="${3:-}"
  if [[ "$ok" -eq 1 ]]; then
    printf 'PASS  %-45s %s\n' "$label" "$detail"
    pass=$((pass + 1))
  else
    printf 'FAIL  %-45s %s\n' "$label" "$detail"
    fail=$((fail + 1))
  fi
}

# expect_missing <binary> <label> <script> <input>: the guard must refuse with
# exit 2 and "<binary> is required" when that binary is off PATH. env -i strips
# the caller's environment; the PATH placeholder is unique per binary because
# Ubuntu's /bin symlinks to /usr/bin, which carries both tools.
expect_missing() {
  local binary="$1" label="$2" script="$3" input="$4" rc output
  set +e
  BASH_BIN=$(command -v bash)
  output=$(printf '%s' "$input" | env -i PATH="/nonexistent-nase-${binary}-test" \
    NASE_ROOT="$TMP_ROOT" "$BASH_BIN" "$script" 2>&1)
  rc=$?
  set -e
  if [ "$rc" -eq 2 ] && [[ "$output" == *"$binary is required"* ]]; then
    report 1 "$label"
  else
    report 0 "$label" "rc=$rc output=$output"
  fi
}
