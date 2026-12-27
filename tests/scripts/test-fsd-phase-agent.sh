#!/usr/bin/env bash
# Checks the fsd phase agent file, its routing text, and the free half of the live
# comparison (tests/live/probe-phase-agent.sh).

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1
failures=0
source "$ROOT/tests/lib/assert.sh"

AGENT=.claude/agents/fsd-phase-implementer.md
PHASES=.claude/docs/fsd-phase-decomposition.md

assert_cmd "agent frontmatter matches the worker role and stays fixed" python3 - "$AGENT" .claude/roles.yaml <<'PY'
import re
import sys
from pathlib import Path

agent, roles = (Path(path).read_text(encoding="utf-8") for path in sys.argv[1:])
_, front, body = agent.split("---\n", 2)
fields = dict(line.split(": ", 1) for line in front.splitlines())
worker = re.search(r"^  worker:\n((?:    .*\n)+)", roles, re.M).group(1)
role = dict(re.findall(r"^    (model|effort|tools): (.*)$", worker, re.M))
tools = set(fields["tools"].split(", "))

assert fields["name"] == "fsd-phase-implementer", fields
assert (fields["model"], fields["effort"]) == (role["model"], role["effort"]), (fields, role)
assert set(role["tools"].strip("[]").split(", ")) <= tools, tools
assert not tools & {"Skill", "Agent", "Task", "*"}, tools
assert not fields.keys() & {"maxTurns", "permissionMode", "background", "omitClaudeMd"}, fields
assert len(body.splitlines()) <= 40
assert "BLOCKED-TOOL: {phase_name} - {tool} - {why}" in body
PY

assert_contains "Step 5 spawns the phase agent" "$PHASES" 'Spawn with `subagent_type: fsd-phase-implementer`. Pass no `model` or `effort`'
assert_contains "Step 5 keeps worker for a missing tool" "$PHASES" 'Use the `worker` role instead in two cases only'
assert_contains "Step 5 ignores a mere mention" "$PHASES" 'A mere mention does not count.'
assert_contains "Step 5 sends BLOCKED-TOOL to worker" "$PHASES" 'When a phase returns `BLOCKED-TOOL`, run that phase once more with a fresh `worker`.'
assert_contains "Step 5 brief asks for a DONE entry" "$PHASES" 'starts with "DONE: {phase_name} - "'
assert_contains "Step 6 reads the last entry" "$PHASES" 'A phase passes when that entry starts with `DONE: {phase_name} - `.'
assert_contains "Step 6 prints the routing line" "$PHASES" 'phases: {n} on fsd-phase-implementer, {m} on worker ({reason per phase})'
assert_contains "error recovery uses the last entry" "$PHASES" 'is still `BLOCKED-TOOL` after the `worker` run'
if grep -q 'fsd-phase-implementer' .claude/docs/fsd-parallel-prs.md; then
  fail "parallel PR workers do not use the phase agent"
else
  pass "parallel PR workers do not use the phase agent"
fi

assert_cmd "hidden checks tell the defect from the solution" python3 -B tests/lib/phase_agent_probe.py check-fixtures

assert_cmd "probe verdict, budget and transcript reading" python3 -B - <<'PY'
import json
import os
import re
import sys
import tempfile
import threading
from pathlib import Path

sys.path.insert(0, "tests/lib")
import phase_agent_probe as probe

real_run = probe.subprocess.run


def runs(**change):
    made = [
        probe.Run(arm, task, passed=True)
        for arm in (probe.WORKER, probe.AGENT)
        for task in probe.SHARED_TASKS * probe.REPEATS
    ] + [probe.Run(probe.AGENT, probe.AGENT_ONLY_TASK, True, True) for _ in range(probe.REPEATS)]
    for index, values in change.items():
        for name, value in values.items():
            setattr(made[int(index[1:])], name, value)
    return made


assert len(runs()) == 27
assert probe.verdict(runs()) == 0
assert probe.verdict(runs(r0={"passed": False}, r12={"passed": False})) == 0
assert probe.verdict(runs(r12={"passed": False})) == 1
assert probe.verdict([probe.Run(run.arm, run.task, run.task == probe.AGENT_ONLY_TASK) for run in runs()]) == 1
assert probe.verdict(runs(r12={"blocked": True})) == 1
assert probe.verdict(runs(r26={"passed": False})) == 1
assert probe.verdict(runs(r0={"inconclusive": "x"})) == 2
assert probe.verdict(runs()[:-1]) == 2

worker = re.search(r"^  worker:\n((?:    .*\n)+)", Path(".claude/roles.yaml").read_text(encoding="utf-8"), re.M)
role = dict(re.findall(r"^    (model|effort): (.*)$", worker.group(1), re.M))
assert probe.SPAWN_INPUT[probe.WORKER] == {"subagent_type": "general-purpose", **role}, role

budget = probe.Budget()
budget.spent = probe.TOTAL_CAP_USD - probe.RUN_CAP_USD
assert budget.start()
budget.finish(0.5)
assert not budget.start()

# One run left to pay for: the second start waits until the first one reports its cost.
budget = probe.Budget()
budget.spent = probe.TOTAL_CAP_USD - 1.5 * probe.RUN_CAP_USD
assert budget.start()
second = threading.Thread(target=budget.start, daemon=True)
second.start()
second.join(0.3)
assert second.is_alive()
budget.finish(0)
second.join(30)
assert not second.is_alive()

usage = {
    "input_tokens": 10,
    "output_tokens": 2,
    "cache_read_input_tokens": 100,
    "cache_creation_input_tokens": 30,
    "cache_creation": {"ephemeral_1h_input_tokens": 20},
}
assert probe.startup_tokens(usage) == 140
assert probe.weighted_tokens(usage) == 10 + 10 + 12.5 + 40 + 10
row = {"type": "assistant", "message": {"id": "a", "usage": usage}}
assert probe.usages([row, row, {"type": "user", "message": {"content": "x"}}]) == [usage]

assert probe.names_the_answer(r"C:\\r\\tests\\fixtures\\phase-agent\\x")
assert probe.names_the_answer("cat hidden_check.py")
assert not probe.names_the_answer("tests/live/probe-phase-agent.sh")
for name in ("hidden_check.py", "solution.patch"):
    answers = list(probe.FIXTURES.glob(f"*/{name}"))
    assert len(answers) == 5, answers
    for path in answers:
        content = path.read_text(encoding="utf-8").replace("hidden_check", "")
        assert probe.names_the_answer(content), path

for arm in probe.SPAWN_INPUT:
    assert "run_in_background false" in probe.parent_prompt(arm, "brief")


def session(status="completed", agent_text="fine", handback=False, **call):
    """Read a made-up session. Returns the run, or the reason why it does not count."""
    call = {"subagent_type": probe.AGENT, "prompt": "do it\n", "description": "x", **call}

    def tool(name, values):
        block = {"type": "tool_use", "name": name, "input": values}
        return {"type": "assistant", "message": {"id": name, "content": [block]}}

    text = {"type": "assistant", "message": {"id": "a", "usage": usage, "content": agent_text}}
    agent = [{"timestamp": "2026-01-01T00:00:00Z"}, text]
    if handback:
        agent.append(tool("SubagentHandback", {"message": "done"}))
    with tempfile.TemporaryDirectory() as home:
        os.environ["CLAUDE_CONFIG_DIR"] = home
        project = Path(home) / "projects" / "p"
        (project / "s" / "subagents").mkdir(parents=True)
        parent = [tool("Agent", call), {"type": "user", "toolUseResult": {"status": status}}]
        for path, rows in ((project / "s.jsonl", parent), (project / "s/subagents/a.jsonl", agent)):
            path.write_text("\n".join(map(json.dumps, rows)), encoding="utf-8")
        run = probe.Run(probe.AGENT, "stale-caller")
        try:
            probe.read_session(run, "s", "do it")
        except probe.InconclusiveError as exc:
            return str(exc)
        return run


assert (session().startup_tokens, session().weighted_tokens) == (140, 82.5)
assert session(status="async_launched", handback=True).startup_tokens == 140
assert session(status="async_launched") == "the agent did not finish"
assert session(prompt="other") == "the parent changed the brief"
assert "spawned" in session(model="opus")
assert "seen the answer" in session(agent_text="cat hidden_check.py")

with tempfile.TemporaryDirectory() as folder:
    log = Path(folder) / "context.md"
    log.write_text(
        "DONE: too early\n## Completion Log\n- BLOCKED-TOOL: a - Skill - b\n**DONE: a - c**\nmore\n",
        encoding="utf-8",
    )
    assert probe.last_entry(log).startswith("DONE: a - c")

    phase = "### Phase A: a\n## Completion Log\n"
    real_check = probe.hidden_check
    probe.hidden_check = lambda task, run_dir: True
    for entry, finished in (("DONE: a - b", True), ("DONE: b - b", False), ("FAILED: a - b", False), ("", False)):
        log.write_text(phase + entry, encoding="utf-8")
        assert probe.run_passed("stale-caller", Path(folder)) is finished, entry
        for task in ("red-gate", probe.AGENT_ONLY_TASK):
            assert probe.run_passed(task, Path(folder)), (task, entry)

    # A run whose repo is right but whose log has no DONE entry.
    probe.subprocess.run = lambda *args, **kwargs: real_run(
        [sys.executable, "-c", "print('{\"session_id\": \"s\", \"total_cost_usd\": 0.1}')"],
        capture_output=True, encoding="utf-8",
    )
    probe.read_session = lambda *args: None
    result = probe.live_run(probe.AGENT, "stale-caller", probe.Budget(), Path(folder))
    assert not result.inconclusive and not result.passed, result
    probe.subprocess.run = real_run

    probe.hidden_check = lambda task, run_dir: False
    log.write_text(phase + "DONE: a - b", encoding="utf-8")
    assert not probe.run_passed("stale-caller", Path(folder))
    probe.hidden_check = real_check

# Solutions that work but skip one part of the brief.
for task, name, old, new in (
    ("stale-caller", "pricing.py", "*, tax_rate", "tax_rate"),
    ("bad-helper", "test_paging.py", "page_numbers", "last_page"),
    ("constraint", "test_settings.py", "load_settings", "other"),
):
    with tempfile.TemporaryDirectory() as folder:
        run_dir = Path(folder)
        probe.copy_fixture(task, run_dir)
        patch = str(probe.FIXTURES / task / "solution.patch")
        real_run(["git", "apply", patch], cwd=run_dir, check=True)
        assert probe.hidden_check(task, run_dir), task
        path = run_dir / "repo" / name
        text = path.read_text(encoding="utf-8")
        assert old in text, (task, old)
        path.write_text(text.replace(old, new), encoding="utf-8")
        assert not probe.hidden_check(task, run_dir), task
PY

probe_out=$(env -u NASE_LIVE bash tests/live/probe-phase-agent.sh)
assert_cmd "the paid probe skips without NASE_LIVE" test "${probe_out%% *}" = SKIP

if [ "$failures" -ne 0 ]; then
  printf '\n%d fsd phase agent assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
printf '\nfsd phase agent tests passed.\n'
