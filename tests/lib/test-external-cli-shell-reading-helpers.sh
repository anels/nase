#!/usr/bin/env bash
# Setup shared by test-external-cli-shell-reading.sh and its -2 file. Source it after
# ROOT is set, and end each file with shell_reading_summary.

cd "$ROOT"

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT
mkdir -p "$TMP_ROOT/workspace/logs"

pass=0
fail=0

report() {
  local ok="$1" label="$2" detail="${3:-}"
  if [ "$ok" -eq 1 ]; then
    printf 'PASS  %-45s %s\n' "$label" "$detail"
    pass=$((pass + 1))
  else
    printf 'FAIL  %-45s %s\n' "$label" "$detail"
    fail=$((fail + 1))
  fi
}

run_hook() {
  local script="$1" input="$2"
  set +e
  OUTPUT=$(printf '%s' "$input" | NASE_ROOT="$TMP_ROOT" bash "$script" 2>&1)
  RC=$?
  set -e
}

expect_rc() {
  local label="$1" script="$2" input="$3" want="$4" pattern="${5:-}"
  run_hook "$script" "$input"
  if [ "$RC" -ne "$want" ]; then
    report 0 "$label" "rc=$RC want=$want output=$OUTPUT"
    return
  fi
  if [ -n "$pattern" ] && [[ "$OUTPUT" != *"$pattern"* ]]; then
    report 0 "$label" "missing pattern: $pattern output=$OUTPUT"
    return
  fi
  report 1 "$label" "rc=$RC"
}

# The guard parses the hook JSON in Python. A `jq` shim that leaves a marker file shows
# whether anything on its path still starts one.
jq_marker_dir="$TMP_ROOT/jqmarker"
mkdir -p "$jq_marker_dir"
real_jq=$(command -v jq || true)
cat > "$jq_marker_dir/jq" <<SH
#!/usr/bin/env bash
: > "$jq_marker_dir/called"
exec "$real_jq" "\$@"
SH
chmod +x "$jq_marker_dir/jq"

expect_rc_marker_jq() {
  local label="$1" script="$2" input="$3" want="$4"
  set +e
  OUTPUT=$(printf '%s' "$input" | PATH="$jq_marker_dir:$PATH" NASE_ROOT="$TMP_ROOT" bash "$script" 2>&1)
  RC=$?
  set -e
  if [ "$RC" -eq "$want" ]; then
    report 1 "$label" "rc=$RC"
  else
    report 0 "$label" "rc=$RC want=$want output=$OUTPUT"
  fi
}

# The guard asks PowerShell to parse a PowerShell command, so those rows need one.
have_powershell=1
command -v pwsh >/dev/null 2>&1 || command -v powershell >/dev/null 2>&1 \
  || have_powershell=0
skipped=0

# The shell that runs a command can read it differently from the guard's POSIX word
# reader. Each row is `tool`, wanted exit code, and the command as a JSON string body.
shell_rows() {
  local runner="$1" tool want body
  while IFS=$'\t' read -r tool want body; do
    if [ "$tool" = PowerShell ] && [ "$have_powershell" -eq 0 ]; then
      skipped=$((skipped + 1))
      continue
    fi
    "$runner" "shell reading [$tool] $body" .claude/hooks/external-cli-write-guard.sh \
      "{\"tool_name\":\"$tool\",\"tool_input\":{\"command\":\"$body\"}}" "$want"
  done
}

shell_reading_summary() {
  if [ "$skipped" -gt 0 ]; then
    printf 'SKIP  %d PowerShell row(s): no pwsh or powershell on PATH\n' "$skipped"
    [ -z "${CI:-}" ] || report 0 "shell reading PowerShell rows run in CI" "skipped=$skipped"
  fi

  printf '
--- %d pass, %d fail ---
' "$pass" "$fail"
  [ "$fail" -eq 0 ]
}
