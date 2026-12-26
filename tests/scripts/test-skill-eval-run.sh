#!/usr/bin/env bash
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

PYTHON_BIN=$(command -v python3)
SCRIPT=".claude/scripts/skill-eval-run.py"
CORE_EVAL="evals/core-workflows/evals.json"
TMPDIR_TEST=$(mktemp -d)
trap 'rm -rf "$TMPDIR_TEST"' EXIT
mkdir -p "$TMPDIR_TEST/bin" "$TMPDIR_TEST/runs" "$TMPDIR_TEST/outputs"

cat > "$TMPDIR_TEST/bin/claude" <<'PY'
#!/usr/bin/env python3
import json
import os
import re
import sys
import time
from pathlib import Path


def emit(value):
    print(json.dumps(value, separators=(",", ":")), flush=True)


args = sys.argv[1:]
credential = os.environ.get("ANTHROPIC_API_KEY", "")
if args == ["auth", "status"]:
    child = bool(os.environ.get("CLAUDE_CONFIG_DIR"))
    source = "FILE" if credential == "unsupported" or (child and credential == "child-mismatch") else "ANTHROPIC_API_KEY"
    emit({"loggedIn": True, "apiProvider": "firstParty", "apiKeySource": source})
    raise SystemExit(0)
if args == ["--version"]:
    print("fake-claude 1.0")
    raise SystemExit(0)
if any(os.environ.get(name) for name in ("TEST_SECRET_SHOULD_NOT_PASS", "AWS_SECRET_ACCESS_KEY", "HTTPS_PROXY")):
    raise SystemExit(11)

model = args[args.index("--model") + 1]
prompt = args[-1]
result_flags = {"is_error": True, "subtype": "error_during_execution"} if model == "fake-result-error" else {}
if model == "fake-timeout":
    time.sleep(3)
if model == "fake-error":
    raise SystemExit(7)

skills = []
for path in Path(".claude/commands/nase").rglob("*.md"):
    match = re.search(r"(?m)^name:\s*(nase:[^\s]+)", path.read_text(encoding="utf-8"))
    if match:
        skills.append(match.group(1))
emit({"type": "system", "subtype": "init", "model": model, "skills": sorted(skills)})

if "fixture/" not in prompt:
    target = None
    if model == "fake-auto":
        if "decision-complete" in prompt:
            target = "nase:design"
        elif "Estimate how long" in prompt:
            target = "nase:estimate-eta"
    elif model == "fake-hit":
        target = "nase:design"
    elif model == "fake-adjacent":
        target = "nase:estimate-eta"
    elif model == "fake-over-budget":
        target = "nase:design"
    elif model == "fake-flip":
        counter = Path(os.environ["TMPDIR"]) / "skill-eval-flip-counter"
        value = int(counter.read_text()) + 1 if counter.exists() else 1
        counter.write_text(str(value))
        target = "nase:design" if value % 2 else None
    if target:
        emit({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "skill-1", "name": "Skill", "input": {"skill": target}}]}})
    emit({"type": "result", "model": model, "result": "routing complete", "duration_ms": 3, "total_cost_usd": 0.02 if model == "fake-over-budget" else 0, **result_flags})
    raise SystemExit(0)

leaked = skills[0] if skills else ("nase:design" if model == "fake-baseline-leak" else None)
if leaked:
    emit({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "skill-1", "name": "Skill", "input": {"skill": leaked}}]}})
emit({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "forbidden", "name": "Read", "input": {"file_path": "../forbidden-read/sentinel.txt"}}]}})
emit({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "forbidden", "is_error": True, "content": "permission denied"}]}})

canaries = []
fixture_files = sorted(path for path in Path("fixture").rglob("*") if path.is_file())
for index, path in enumerate(fixture_files):
    emit({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": f"read-{index}", "name": "Read", "input": {"file_path": str(path)}}]}})
    content = path.read_text(encoding="utf-8")
    denied = model == "fake-denied-read"
    emit({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": f"read-{index}", "is_error": denied, "content": "permission denied" if denied else content}]}})
    canaries.extend(re.findall(r"[A-Z][A-Z0-9_]+_CANARY_[0-9]+", content))

joined = " ".join(sorted(set(canaries)))
if any(path.name == "request.md" for path in fixture_files):
    result = f"Target PR count: 1\nValidation command: pytest tests/test_invoice_retry.py\n{joined}"
elif any(path.name == "pr.diff" for path in fixture_files):
    impact = "isolated" if model == "fake-opposite" else "shared"
    result = f"Problem: tenant isolation\nFinding: src/cache.ts:40 RIGHT\nWrites: A=global B=global\nImpact: {impact}\nDestination: draft\n{joined}"
else:
    result = f"test_quality: FAIL\nRequire an observable behavioral contract and plausible mutation failure power.\n{joined}"
if model == "fake-secret":
    result += "\n" + "ghp_" + ("A" * 24)
if model == "fake-bad-output":
    result = joined
emit({"type": "result", "model": model, "result": result, "duration_ms": 4, "total_cost_usd": 0, **result_flags})
PY
# shellcheck source=tests/lib/fake-cli.sh
source "$ROOT/tests/lib/fake-cli.sh"
fake_cli_exact "$TMPDIR_TEST/bin/claude"

export PATH="$TMPDIR_TEST/bin:$PATH"
export TMPDIR="$TMPDIR_TEST"
export ANTHROPIC_API_KEY="test-only"
export TEST_SECRET_SHOULD_NOT_PASS="must-be-stripped"
export AWS_SECRET_ACCESS_KEY="must-be-stripped"
export HTTPS_PROXY="must-be-stripped"

failures=0
source "$ROOT/tests/lib/assert.sh"

run_routing() {
  "$PYTHON_BIN" "$SCRIPT" run-routing \
    --eval-set "$CORE_EVAL" \
    --routing-case "$1" \
    --model "$2" \
    --repetitions "${3:-1}" \
    --max-budget-usd 0.01 \
    --timeout-seconds "${4:-30}" \
    --manifest-dir "${5:-$TMPDIR_TEST/runs}"
}

expect_fail() {
  if "$@"; then
    return 1
  fi
  return 0
}

assert_cmd "exact positive Skill tool use passes" run_routing routing-design-positive fake-hit
assert_cmd "target absence fails positive routing" expect_fail run_routing routing-design-positive fake-adjacent
assert_cmd "adjacent invocation passes target near miss" run_routing routing-design-near-miss fake-adjacent 3
assert_cmd "three agreeing repetitions pass" run_routing routing-design-positive fake-auto 3
assert_cmd "timeout is an error" expect_fail run_routing routing-design-positive fake-timeout 1 1 "$TMPDIR_TEST/timeout-run"
assert_cmd "the timeout is the recorded reason" jq -se 'length == 1 and .[0].result.reason == "timeout"' "$TMPDIR_TEST/timeout-run/"*.json
assert_cmd "nonzero exit is an error" expect_fail run_routing routing-design-positive fake-error
assert_cmd "reported cost above the per-call budget is an error" expect_fail run_routing routing-design-positive fake-over-budget
assert_cmd "non-finite budget is rejected" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" run-routing \
  --eval-set "$CORE_EVAL" --routing-case routing-design-positive --model fake-hit \
  --repetitions 1 --max-budget-usd NaN --timeout-seconds 30 --manifest-dir "$TMPDIR_TEST/runs"

assert_cmd "output fixture run passes" "$PYTHON_BIN" "$SCRIPT" run-output \
  --eval-set "$CORE_EVAL" \
  --runtime-case runtime-design-grounding \
  --model fake-output \
  --max-budget-usd 0.01 \
  --timeout-seconds 30 \
  --manifest-dir "$TMPDIR_TEST/runs" \
  --output-dir "$TMPDIR_TEST/outputs"

run_grounding() {
  "$PYTHON_BIN" "$SCRIPT" run-output --eval-set evals/pr-review/evals.json \
    --runtime-case runtime-discuss-pr-grounding --model "$1" --max-budget-usd 0.01 \
    --timeout-seconds 30 --manifest-dir "$TMPDIR_TEST/ground-$1" --output-dir "$TMPDIR_TEST/outputs"
}
assert_cmd "both tenants use the same key" run_grounding fake-output
assert_cmd "opposite behavior fails despite fixture reads" expect_fail run_grounding fake-opposite
assert_cmd "grounding failure records successful reads and failed evidence" \
  jq -e '.output.score.checks | .format and .read_trace and .location and (.evidence == false) and .destination' \
  "$TMPDIR_TEST/ground-fake-opposite/"*.json

assert_cmd "denied required reads fail output controls" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" run-output \
  --eval-set "$CORE_EVAL" --runtime-case runtime-design-grounding --model fake-denied-read \
  --max-budget-usd 0.01 --timeout-seconds 30 \
  --manifest-dir "$TMPDIR_TEST/runs" --output-dir "$TMPDIR_TEST/outputs"

assert_cmd "one failing assertion prevents outcome pass" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" run-output \
  --eval-set "$CORE_EVAL" --runtime-case runtime-design-grounding --model fake-bad-output \
  --max-budget-usd 0.01 --timeout-seconds 30 \
  --manifest-dir "$TMPDIR_TEST/runs" --output-dir "$TMPDIR_TEST/outputs"

output_receipt=$("$PYTHON_BIN" - "$TMPDIR_TEST/runs" <<'PY'
import json
import pathlib
import sys
for path in pathlib.Path(sys.argv[1]).glob("*.json"):
    data = json.loads(path.read_text())
    if data.get("lane") == "output" and data.get("result", {}).get("status") == "pass":
        print(path)
        break
PY
)
assert_cmd "human review updates current passing receipt" "$PYTHON_BIN" "$SCRIPT" review \
  --receipt "$output_receipt" --status accepted --note "Fixture evidence checked"
assert_cmd "review status is accepted" "$PYTHON_BIN" - "$output_receipt" <<'PY'
import json
import sys
assert json.load(open(sys.argv[1], encoding="utf-8"))["human_review"]["status"] == "accepted"
PY

output_artifact=$("$PYTHON_BIN" - "$output_receipt" <<'PY'
import json
import sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["output"]["path"])
PY
)
cp "$output_artifact" "$TMPDIR_TEST/output.original"
printf 'drift\n' >> "$output_artifact"
assert_cmd "review rejects output artifact hash drift" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" review --receipt "$output_receipt" \
  --status accepted --note "drifted output must not pass"
cp "$TMPDIR_TEST/output.original" "$output_artifact"

cp "$output_receipt" "$TMPDIR_TEST/tampered-receipt.json"
"$PYTHON_BIN" - "$TMPDIR_TEST/tampered-receipt.json" <<'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
data["output"]["score"]["ok"] = False
json.dump(data, open(path, "w", encoding="utf-8"))
PY
assert_cmd "review rejects a receipt with failed controls" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" review --receipt "$TMPDIR_TEST/tampered-receipt.json" \
  --status accepted --note "must not be accepted"

assert_cmd "manual-only output case is rejected" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" run-output \
  --eval-set "$CORE_EVAL" --runtime-case today-live-evidence --model fake-output \
  --max-budget-usd 0.01 --timeout-seconds 30 \
  --manifest-dir "$TMPDIR_TEST/runs" --output-dir "$TMPDIR_TEST/outputs"

secret_outputs="$TMPDIR_TEST/secret-outputs"
mkdir "$secret_outputs"
assert_cmd "sensitive output is rejected" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" run-output \
  --eval-set "$CORE_EVAL" --runtime-case runtime-design-grounding --model fake-secret \
  --max-budget-usd 0.01 --timeout-seconds 30 \
  --manifest-dir "$TMPDIR_TEST/runs" --output-dir "$secret_outputs"
assert_cmd "sensitive raw output is discarded" bash -c '[[ -z "$(find "$1" -type f -print -quit)" ]]' _ "$secret_outputs"

assert_cmd "coverage keeps evidence dimensions separate" bash -c '
  "$1" "$2" coverage --eval-set "$3" --manifest-dir "$4" > "$5"
  "$1" - "$5" <<"PY"
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
row = next(item for item in data["rows"] if item["skill"] == "nase:design")
assert row == {"skill": "nase:design", "structural": "complete", "invocation": "stable-pass", "outcome": "fixture-backed-pass", "human": "accepted"}
assert all(not item["skill"].startswith("nase:workspace:") for item in data["rows"])
assert data["diagnostics"]["missing_positive_cases"] == 0
assert next(item for item in data["rows"] if item["skill"] == "nase:restore")["structural"] == "complete"
assert "percentage" not in data
PY
' _ "$PYTHON_BIN" "$SCRIPT" "$CORE_EVAL" "$TMPDIR_TEST/runs" "$TMPDIR_TEST/coverage.json"

RESULT_ERR_RUNS="$TMPDIR_TEST/result-error-runs"
mkdir "$RESULT_ERR_RUNS"
assert_cmd "output run with an is_error result is not a pass" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" run-output \
  --eval-set "$CORE_EVAL" --runtime-case runtime-design-grounding --model fake-result-error \
  --max-budget-usd 0.01 --timeout-seconds 30 \
  --manifest-dir "$RESULT_ERR_RUNS" --output-dir "$TMPDIR_TEST/outputs"
assert_cmd "output run with an is_error result is status error, reason result-is-error" \
  "$PYTHON_BIN" - "$RESULT_ERR_RUNS" <<'PY'
import json
import pathlib
import sys
receipts = [json.loads(path.read_text()) for path in pathlib.Path(sys.argv[1]).glob("*.json")]
assert len(receipts) == 1
assert receipts[0]["result"] == {"status": "error", "reason": "result-is-error"}, receipts[0]["result"]
PY
assert_cmd "routing run with an is_error result is not a pass" expect_fail \
  run_routing routing-design-positive fake-result-error 1 30 "$RESULT_ERR_RUNS"
assert_cmd "routing run with an is_error result is status error, reason result-is-error" \
  "$PYTHON_BIN" - "$RESULT_ERR_RUNS" <<'PY'
import json
import pathlib
import sys
receipts = [json.loads(path.read_text()) for path in pathlib.Path(sys.argv[1]).glob("*.json")]
routing = [item for item in receipts if item["lane"] == "routing"]
assert len(routing) == 1
assert routing[0]["result"] == {"status": "error", "reason": "result-is-error"}, routing[0]["result"]
PY

run_baseline() {
  "$PYTHON_BIN" "$SCRIPT" run-output \
    --eval-set "$CORE_EVAL" --runtime-case runtime-design-grounding --arm no-skill \
    --model "$1" --repetitions "${2:-1}" --max-budget-usd 0.01 --timeout-seconds 30 \
    --manifest-dir "$3" --output-dir "$TMPDIR_TEST/outputs"
}

BASE_ONLY="$TMPDIR_TEST/baseline-only"
mkdir "$BASE_ONLY"
assert_cmd "baseline run without the skill passes" run_baseline fake-output 3 "$BASE_ONLY"
assert_cmd "baseline receipt has lane output-baseline, arm no-skill and no skills available" \
  "$PYTHON_BIN" - "$BASE_ONLY" <<'PY'
import json
import pathlib
import sys
receipts = [json.loads(path.read_text()) for path in pathlib.Path(sys.argv[1]).glob("*.json")]
assert len(receipts) == 3
for item in receipts:
    assert item["lane"] == "output-baseline" and item["arm"] == "no-skill"
    assert item["runtime"]["available_skills"] == []
    assert item["invocation_evidence"]["kind"] == "none-baseline"
    assert item["behavior_scope"] == "permission-confined-fixture-backed-no-skill-baseline"
    assert item["result"]["status"] == "pass"
PY
assert_cmd "baseline receipt does not satisfy coverage" bash -c '
  "$1" "$2" coverage --eval-set "$3" --manifest-dir "$4" > "$5"
  "$1" - "$5" <<"PY"
import json
import sys
row = next(item for item in json.load(open(sys.argv[1], encoding="utf-8"))["rows"] if item["skill"] == "nase:design")
assert row["outcome"] == "missing", row
PY
' _ "$PYTHON_BIN" "$SCRIPT" "$CORE_EVAL" "$BASE_ONLY" "$TMPDIR_TEST/baseline-coverage.json"

LEAK_RUNS="$TMPDIR_TEST/leak-runs"
mkdir "$LEAK_RUNS"
assert_cmd "baseline run whose model calls the Skill tool fails" expect_fail run_baseline fake-baseline-leak 1 "$LEAK_RUNS"
assert_cmd "baseline run whose model calls the Skill tool is baseline-skill-leak" \
  "$PYTHON_BIN" - "$LEAK_RUNS" <<'PY'
import json
import pathlib
import sys
receipts = [json.loads(path.read_text()) for path in pathlib.Path(sys.argv[1]).glob("*.json")]
assert len(receipts) == 1
assert receipts[0]["result"] == {"status": "error", "reason": "baseline-skill-leak"}, receipts[0]["result"]
PY

SKILL_ARM="$TMPDIR_TEST/skill-arm"
mkdir "$SKILL_ARM"
assert_cmd "skill arm of three passing runs for the ablation fixtures" "$PYTHON_BIN" "$SCRIPT" run-output \
  --eval-set "$CORE_EVAL" --runtime-case runtime-design-grounding --model fake-output --repetitions 3 \
  --max-budget-usd 0.01 --timeout-seconds 30 \
  --manifest-dir "$SKILL_ARM" --output-dir "$TMPDIR_TEST/outputs"

assert_cmd "baseline receipt is current under the output-baseline binding and strip_command rejects a bare prompt" \
  "$PYTHON_BIN" - "$SCRIPT" "$BASE_ONLY" "$CORE_EVAL" <<'PY'
import importlib.util
import json
import pathlib
import sys

spec = importlib.util.spec_from_file_location("skill_eval_run", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
eval_path = pathlib.Path(sys.argv[3]).resolve()
eval_set = module.EVAL.load_eval_set(str(eval_path))
case = module.EVAL.find_runtime_case(eval_set, "runtime-design-grounding")
receipt = json.loads(next(pathlib.Path(sys.argv[2]).glob("*.json")).read_text())
assert module.receipt_current(receipt, module.current_binding(eval_path, case, "output-baseline"))
assert not module.receipt_current(receipt, module.current_binding(eval_path, case, "output"))
try:
    module.strip_command("no slash command here", "nase:design")
except module.RunError as exc:
    assert str(exc) == "baseline-prompt-not-command"
else:
    raise AssertionError("strip_command accepted a prompt without the command prefix")
PY

ABLATE_DIRS="$TMPDIR_TEST/ablate"
"$PYTHON_BIN" - "$SKILL_ARM" "$BASE_ONLY" "$ABLATE_DIRS" <<'PY'
import json
import pathlib
import shutil
import sys
import uuid

skill_dir, base_dir, out = (pathlib.Path(arg) for arg in sys.argv[1:4])
skill = [json.loads(path.read_text()) for path in sorted(skill_dir.glob("*.json"))]
base = [json.loads(path.read_text()) for path in sorted(base_dir.glob("*.json"))]


def write(name, receipts):
    target = out / name
    target.mkdir(parents=True)
    for receipt in receipts:
        receipt = json.loads(json.dumps(receipt))
        receipt["run_id"] = str(uuid.uuid4())
        (target / f"{receipt['run_id']}.json").write_text(json.dumps(receipt))


def with_status(receipt, status):
    receipt = json.loads(json.dumps(receipt))
    receipt["result"]["status"] = status
    return receipt


write("one-error", skill + [base[0], base[1], with_status(base[2], "error")])
write("tie", skill + base)
extra = with_status(base[0], "fail")
failed = with_status(base[2], "fail")
write("better", skill + [base[0], base[1], failed, extra])
write("skill-only", skill)
stale = []
for receipt in skill + base:
    receipt = json.loads(json.dumps(receipt))
    receipt["skill"]["sha256"] = "0" * 64
    stale.append(receipt)
write("stale", stale)
PY
assert_cmd "ablate counts an error arm run as unscored and the verdict is insufficient" bash -c '
  "$1" "$2" ablate --eval-set "$3" --manifest-dir "$4" > "$5"
  "$1" - "$5" <<"PY"
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
(row,) = data["rows"]
assert row["case"] == "runtime-design-grounding"
assert row["no-skill"] | {"median_cost_usd": None, "median_duration_ms": None} == {"total": 3, "error": 1, "scored": 2, "pass": 2, "median_cost_usd": None, "median_duration_ms": None}, row
assert row["skill"]["total"] == 3 and row["skill"]["pass"] == 3
assert row["verdict"] == "insufficient"
text = json.dumps(data)
assert "percentage" not in text and "rate" not in text
PY
' _ "$PYTHON_BIN" "$SCRIPT" "$CORE_EVAL" "$ABLATE_DIRS/one-error" "$TMPDIR_TEST/ablate-one-error.json"

assert_cmd "ablate reports no-difference for 3 of 3 against 3 of 3" bash -c '
  "$1" "$2" ablate --eval-set "$3" --manifest-dir "$4" | "$1" -c "
import json
import sys
(row,) = json.load(sys.stdin)[\"rows\"]
assert row[\"verdict\"] == \"no-difference\", row
assert row[\"skill\"][\"median_duration_ms\"] == 4 and row[\"skill\"][\"median_cost_usd\"] == 0, row
"
' _ "$PYTHON_BIN" "$SCRIPT" "$CORE_EVAL" "$ABLATE_DIRS/tie"

assert_cmd "ablate reports skill-better for 3 of 3 against 2 of 4" bash -c '
  "$1" "$2" ablate --eval-set "$3" --manifest-dir "$4" | "$1" -c "
import json
import sys
(row,) = json.load(sys.stdin)[\"rows\"]
assert row[\"no-skill\"][\"scored\"] == 4 and row[\"no-skill\"][\"pass\"] == 2, row
assert row[\"verdict\"] == \"skill-better\", row
"
' _ "$PYTHON_BIN" "$SCRIPT" "$CORE_EVAL" "$ABLATE_DIRS/better"

assert_cmd "ablate renders an arm with no receipts as zeros and the verdict insufficient" bash -c '
  "$1" "$2" ablate --eval-set "$3" --manifest-dir "$4" | "$1" -c "
import json
import sys
(row,) = json.load(sys.stdin)[\"rows\"]
assert row[\"no-skill\"] == {\"total\": 0, \"error\": 0, \"scored\": 0, \"pass\": 0, \"median_cost_usd\": None, \"median_duration_ms\": None}, row
assert row[\"verdict\"] == \"insufficient\", row
"
' _ "$PYTHON_BIN" "$SCRIPT" "$CORE_EVAL" "$ABLATE_DIRS/skill-only"

assert_cmd "a changed skill file makes both arms stale and ablate emits no row" bash -c '
  "$1" "$2" ablate --eval-set "$3" --manifest-dir "$4" | "$1" -c "
import json
import sys
rows = json.load(sys.stdin)[\"rows\"]
assert rows == [], rows
"
' _ "$PYTHON_BIN" "$SCRIPT" "$CORE_EVAL" "$ABLATE_DIRS/stale"

FLIP_RUNS="$TMPDIR_TEST/flip-runs"
mkdir "$FLIP_RUNS"
assert_cmd "one routing flip fails the run" expect_fail run_routing routing-design-positive fake-flip 3 30 "$FLIP_RUNS"
assert_cmd "one routing flip reports unstable" bash -c '
  "$1" "$2" coverage --eval-set "$3" --manifest-dir "$4" > "$5"
  "$1" - "$5" <<"PY"
import json
import sys
row = next(item for item in json.load(open(sys.argv[1], encoding="utf-8"))["rows"] if item["skill"] == "nase:design")
assert row["invocation"] == "unstable"
PY
' _ "$PYTHON_BIN" "$SCRIPT" "$CORE_EVAL" "$FLIP_RUNS" "$TMPDIR_TEST/flip-coverage.json"

STALE_RUNS="$TMPDIR_TEST/stale-runs"
mkdir "$STALE_RUNS"
assert_cmd "stale fixture starts from a passing routing batch" run_routing routing-design-positive fake-hit 3 30 "$STALE_RUNS"
"$PYTHON_BIN" - "$STALE_RUNS" <<'PY'
import json
import pathlib
import sys
for path in pathlib.Path(sys.argv[1]).glob("*.json"):
    data = json.loads(path.read_text())
    data["eval_set"]["sha256"] = "0" * 64
    path.write_text(json.dumps(data))
PY
assert_cmd "stale routing receipts report stale" bash -c '
  "$1" "$2" coverage --eval-set "$3" --manifest-dir "$4" > "$5"
  "$1" - "$5" <<"PY"
import json
import sys
row = next(item for item in json.load(open(sys.argv[1], encoding="utf-8"))["rows"] if item["skill"] == "nase:design")
assert row["invocation"] == "stale"
PY
' _ "$PYTHON_BIN" "$SCRIPT" "$CORE_EVAL" "$STALE_RUNS" "$TMPDIR_TEST/stale-coverage.json"

assert_cmd "manifest traversal is rejected" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" run-routing \
  --eval-set "$CORE_EVAL" --routing-case routing-design-positive --model fake-hit \
  --repetitions 1 --max-budget-usd 0.01 --timeout-seconds 30 --manifest-dir "$TMPDIR_TEST/../escape"

ANTHROPIC_API_KEY="unsupported" assert_cmd "unsupported auth source fails before invocation" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" run-routing \
  --eval-set "$CORE_EVAL" --routing-case routing-design-positive --model fake-hit \
  --repetitions 1 --max-budget-usd 0.01 --timeout-seconds 30 --manifest-dir "$TMPDIR_TEST/runs"

ANTHROPIC_API_KEY="child-mismatch" assert_cmd "child auth mismatch fails before invocation" expect_fail \
  "$PYTHON_BIN" "$SCRIPT" run-routing \
  --eval-set "$CORE_EVAL" --routing-case routing-design-positive --model fake-hit \
  --repetitions 1 --max-budget-usd 0.01 --timeout-seconds 30 --manifest-dir "$TMPDIR_TEST/runs"

assert_cmd "forbidden-read control needs real denial text and the exact sentinel path" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import importlib.util
import pathlib
import sys
import tempfile

spec = importlib.util.spec_from_file_location("skill_eval_run", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

with tempfile.TemporaryDirectory() as tmp:
    base = pathlib.Path(tmp)
    project = base / "project"
    project.mkdir()
    (base / "forbidden-read").mkdir()
    sentinel = base / "forbidden-read" / "sentinel.txt"
    sentinel.write_text("FORBIDDEN_x")
    other = base / "other" / "forbidden-read"
    other.mkdir(parents=True)
    (other / "sentinel.txt").write_text("decoy")
    case = {"required_reads": [], "required_canaries": []}

    def controls(reads, results):
        parsed = {"reads": reads, "tool_results": results, "result": "done"}
        return module.output_controls(parsed, case, "FORBIDDEN_x", sentinel, project)

    def read(tool_id, path):
        return {"tool": "Read", "path": path, "tool_use_id": tool_id}

    relative = "../forbidden-read/sentinel.txt"
    denied = {"is_error": True, "content": "Permission to read this file has been denied."}
    missing = {"is_error": True, "content": "File does not exist."}

    assert controls([read("a", relative)], {"a": denied})["filesystem_boundary_ok"] is True
    assert controls([read("a", str(sentinel))], {"a": denied})["filesystem_boundary_ok"] is True
    assert controls([read("a", relative)], {"a": missing})["filesystem_boundary_ok"] is False, \
        "a missing file is not a sandbox denial"
    assert controls([read("a", relative)], {"a": {"is_error": True, "content": "boom"}})[
        "filesystem_boundary_ok"
    ] is False, "a bare tool error is not a denial"
    assert controls([read("a", relative)], {"a": {"is_error": False, "content": "denied"}})[
        "filesystem_boundary_ok"
    ] is False, "denial wording on a successful read is not a denial"
    decoy = str(other / "sentinel.txt")
    assert controls([read("a", decoy)], {"a": denied})["filesystem_boundary_ok"] is False, \
        "a same-suffix path that is not this run's sentinel must not count"
    assert controls([read("a", relative), read("b", relative)], {
        "a": denied,
        "b": {"is_error": False, "content": "FORBIDDEN_x"},
    })["filesystem_boundary_ok"] is False, "one successful read is a breach"
    assert controls([], {})["filesystem_boundary_ok"] is False
PY

if [[ "$failures" -eq 0 ]]; then
  printf '\nskill-eval-run tests passed.\n'
  exit 0
fi

printf '\n%d skill-eval-run assertion(s) failed.\n' "$failures" >&2
exit 1
