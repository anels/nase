#!/usr/bin/env bash
# Regression tests for .claude/scripts/claim-check.py
#
# Run from repo root: bash tests/scripts/test-claim-check.sh

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/claim-check.py"
FIX="$ROOT/tests/fixtures/transcripts"

pass=0
fail=0

ok() { printf 'PASS  %s\n' "$1"; pass=$((pass+1)); }
bad() { printf 'FAIL  %s%s\n' "$1" "${2:+: $2}" >&2; fail=$((fail+1)); }

run_case() {
  # $1 fixture, $2 expected: silent|warn
  local fx="$1" expected="$2" out rc
  out=$(printf '{"transcript_path":"%s/%s","session_id":"s1"}' "$FIX" "$fx" | python3 "$SCRIPT" 2>&1) || rc=$?
  rc=${rc:-0}
  if [ "$expected" = "silent" ]; then
    if [ -z "$out" ]; then ok "$fx -> silent"; else bad "$fx -> silent" "$out"; fi
  else
    if [ -n "$out" ] && grep -q "claim-check" <<<"$out"; then ok "$fx -> warn"; else bad "$fx -> warn" "$out"; fi
  fi
}

run_case "a-proven.jsonl" "silent"
run_case "b-no-run.jsonl" "warn"
run_case "c-fail-run.jsonl" "warn"
run_case "d-edit-after.jsonl" "warn"
run_case "e-malformed.jsonl" "warn"
run_case "f-bash-edit-after.jsonl" "warn"
run_case "g-ls-makefile.jsonl" "warn"
run_case "h-pipe-tail.jsonl" "warn"
run_case "i-make-deploy.jsonl" "warn"
run_case "j-test-script.jsonl" "silent"
run_case "k-verified-prose.jsonl" "silent"

# hostile session id must not escape workspace/tmp
nroot=$(mktemp -d)
printf '{"transcript_path":"%s/b-no-run.jsonl","session_id":"../../x"}' "$FIX" | NASE_ROOT="$nroot" python3 "$SCRIPT" >/dev/null 2>&1
if [ -z "$(find "$nroot" -name 'claim-check-*.state' -not -path "$nroot/workspace/tmp/*")" ] \
  && [ -n "$(find "$nroot/workspace/tmp" -name 'claim-check-*.state' 2>/dev/null)" ] \
  && [ ! -e "$nroot/../x.state" ]; then
  ok "hostile session id stays inside workspace/tmp"
else
  bad "hostile session id stays inside workspace/tmp" "$(find "$nroot" -type f)"
fi
rm -rf "$nroot"

# table-driven is_verify_run / is_bash_edit
table_out=$(python3 - "$SCRIPT" 2>&1 <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("cc", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

VERIFY = {
    "pytest -q": True,
    "cd x && pytest": True,
    "FOO=1 python3 -m pytest -x": True,
    "uv run pytest": True,
    "time pytest -q 2>&1": True,
    "make": True,
    "make test && echo ok": True,
    "npm run build": True,
    "bash tests/check-all.sh": True,
    "set -o pipefail; pytest -q | tail -3": True,
    "set -o pipefail && pytest -q | tail -3": True,
    "make deploy": False,
    "make -j4 deploy": False,
    "make -j4": True,
    "make test ARGS=x": True,
    "make typecheck": True,
    "ruff format .": False,
    "ruff format --check .": True,
    "ruff check .": True,
    "bash tests/scripts/test-claim-check.sh": True,
    "bash tests/hooks/test-session-start.sh": True,
    "bash tests/check-boundary-terms.sh": True,
    "bash /abs/repo/tests/scripts/test-kb-search.sh": True,
    "bash tests/check-all.sh --links": True,
    "bash tests/fixtures/helper.sh": False,
    "bash tests/scripts/run-other.sh": False,
    "ls Makefile": False,
    "cat mypy.ini": False,
    "grep tox x": False,
    "git log --grep pytest": False,
    "pytest -q | tail -3": False,
    "pytest; echo done": False,
    "pytest || true": False,
    "make\nls": False,
    "npm run test:unit": True,
    "npm run lint:fix": True,
    "npm run build:prod": True,
    "yarn test:ci": True,
    "pytest &": False,
    "echo 'unterminated": False,
    "": False,
}
PS_VERIFY = {
    r"pytest -q": True,
    r"bash tests\check-all.sh": True,
    r"cd C:\repo; pytest": True,
    r"pytest && Write-Output ok": True,
    r"pytest | Out-String": False,
    "$env:NOTE='pipefail'; pytest | Out-String": False,
    r"pytest; Write-Output done": False,
    r"pytest || Write-Output failed": False,
    "": False,
}
PS_EDIT = {
    r"Set-Content -Path src\a.py -Value x": True,
    r"set-content -LiteralPath 'a b.txt' -Value x": True,
    r"Add-Content notes.md x": True,
    r"$x | Out-File -FilePath out.txt": True,
    r"Get-Date | Tee-Object out.txt": True,
    r"Set-Content -Value $env:TEMP\x -Path a.txt": True,
    r"Set-Content -Path $env:TEMPLATES\a.txt -Value x": True,
    r"Get-Date | Out-File": True,
    r"echo x > a.txt": True,
    r"git apply x.patch": True,
    "@'\nit's done\n'@ | Set-Content notes.md": True,
    '@"\r\nsay "hi\r\n"@ | Add-Content notes.md': True,
    r"Set-Content -Path $env:TEMP\a.txt -Value x": False,
    r'set-content -path "$ENV:temp\a b.txt" -value x': False,
    r"Get-Date | Out-File $env:TEMP\a.txt": False,
    r"Get-Date | Out-File -FilePath $null": False,
    r"Get-Date | Tee-Object -Variable out": False,
    r"pytest > $null": False,
    r"pytest 2>$null": False,
    r"pytest *> $env:TEMP\run.log": False,
    r'pytest > "$env:TEMP\run.log"': False,
    r"pytest 2>&1": False,
    r"Get-Content a.txt | Select-String x": False,
    r"sc a.txt x": False,
    "git commit -m @'\nfeat: a > b\n'@": False,
    "": False,
}
EDIT = {
    "Set-Content a.txt x": False,
    "pytest > $null": True,
    "sed -i '' s/a/b/ f": True,
    "perl -pi -e s/a/b/ f": True,
    "echo hi > a.txt": True,
    "echo hi >> a.txt": True,
    "cat f | tee g": True,
    "git apply x.patch": True,
    "git checkout -- f": True,
    "git stash": True,
    "patch -p1 < x": True,
    "git stash push -m wip": True,
    "git stash pop": True,
    "git stash": True,
    "git restore f": True,
    "git restore --staged --worktree f": True,
    "git -C repo apply x.patch": True,
    "echo hi | tee out.txt": True,
    "echo hi > 'a b.txt'": True,
    "gh pr create --title 'x -> main'": False,
    "git commit -m 'feat: x -> y'": False,
    "git commit -m \"a => b\"": False,
    "echo a>b": True,
    "echo 'a>b'": False,
    "jq '.a>1' f": False,
    "git stash list": False,
    "git stash show -p": False,
    "git restore --staged f": False,
    "git log | tee /tmp/x": False,
    "git log | tee": False,
    "echo tee": False,
    "grep tee f": False,
    "perl -Mstrict -e 1": False,
    "ls 2>&1 | head": False,
    "cmd >&2": False,
    "cmd &> /dev/null": False,
    "sed -n 1,3p f": False,
    "grep -i foo f": False,
    "ls > /dev/null": False,
    "pytest > /tmp/o": False,
    "pytest 2>&1": False,
    "pytest 2>/dev/null": False,
    "": False,
}
bad = []
for cmd, want in VERIFY.items():
    if m.is_verify_run(cmd) != want:
        bad.append(f"is_verify_run({cmd!r}) != {want}")
for cmd, want in EDIT.items():
    if m.is_bash_edit(cmd) != want:
        bad.append(f"is_bash_edit({cmd!r}) != {want}")
for cmd, want in PS_VERIFY.items():
    if m.is_verify_run(cmd, powershell=True) != want:
        bad.append(f"is_verify_run({cmd!r}, powershell) != {want}")
for cmd, want in PS_EDIT.items():
    if m.is_bash_edit(cmd, powershell=True) != want:
        bad.append(f"is_bash_edit({cmd!r}, powershell) != {want}")
print("\n".join(bad))
PY
)
if [ -z "$table_out" ]; then ok "is_verify_run / is_bash_edit table, Bash and PowerShell"; else bad "is_verify_run / is_bash_edit table, Bash and PowerShell" "$table_out"; fi

# PowerShell tool calls, as whole transcripts. Each step is: tool, command, ok|fail. The
# transcript ends with a success claim.
PSDIR=$(mktemp -d)
trap 'rm -rf "$PSDIR"' EXIT

ps_case() {
  # $1 case name, $2 expected: silent or a fragment of the warning, then the steps
  local name="$1" expected="$2" path out rc=0
  shift 2
  path=$(python3 - "$PSDIR/case.jsonl" "$@" <<'PY'
import json, pathlib, sys

out, steps = pathlib.Path(sys.argv[1]), sys.argv[2:]


def entry(role, block):
    return json.dumps({"type": role, "message": {"role": role, "content": [block]}})


lines = []
for i in range(0, len(steps), 3):
    tool, command, status = steps[i : i + 3]
    use = {"type": "tool_use", "id": f"t{i}", "name": tool, "input": {"command": command}}
    result = {"type": "tool_result", "tool_use_id": f"t{i}", "content": "out", "is_error": status == "fail"}
    lines += [entry("assistant", use), entry("user", result)]
lines.append(entry("assistant", {"type": "text", "text": "All tests pass, ready to ship."}))
out.write_text("\n".join(lines) + "\n", encoding="utf-8")
print(out.resolve().as_posix(), end="")
PY
  )
  out=$(printf '{"transcript_path":"%s","session_id":"ps"}' "$path" | env -u NASE_ROOT python3 "$SCRIPT" 2>&1) || rc=$?
  if [ "$expected" = "silent" ]; then
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then ok "$name"; else bad "$name" "rc=$rc $out"; fi
  elif [ "$rc" -eq 0 ] && grep -qF "$expected" <<<"$out"; then
    ok "$name"
  else
    bad "$name" "rc=$rc ${out:-silent}"
  fi
}

ps_case "a PowerShell edit after a passing run is reported" "files were edited after" \
  PowerShell 'pytest -q' ok PowerShell 'Set-Content -Path src\a.py -Value x' ok
ps_case "a passing PowerShell run proves the claim" silent \
  PowerShell 'bash tests\check-all.sh' ok
ps_case "a failed PowerShell run does not prove the claim" "no passing verification run" \
  PowerShell 'pytest -q' fail
ps_case "a piped PowerShell run does not prove the claim" "no passing verification run" \
  PowerShell 'pytest -q | Select-Object -Last 3' ok
ps_case "a PowerShell write under TEMP after a passing run stays silent" silent \
  PowerShell 'pytest -q' ok PowerShell 'Get-Date | Out-File $env:TEMP\stamp.txt' ok

# missing transcript path -> silent, no crash
out=$(printf '{"session_id":"s2"}' | python3 "$SCRIPT" 2>&1) || rc=$?
rc=${rc:-0}
if [ -z "$out" ] && [ "$rc" -eq 0 ]; then ok "missing transcript -> silent"; else bad "missing transcript -> silent" "$out"; fi

# non-existent transcript -> silent, no crash
out=$(printf '{"transcript_path":"/no/such/file.jsonl","session_id":"s3"}' | python3 "$SCRIPT" 2>&1) || rc=$?
rc=${rc:-0}
if [ -z "$out" ] && [ "$rc" -eq 0 ]; then ok "missing file -> silent"; else bad "missing file -> silent" "$out"; fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
