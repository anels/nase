"""Compare the fsd phase agent with the worker role on seeded defects.

Used by tests/live/probe-phase-agent.sh (paid) and, without a model, by
tests/scripts/test-fsd-phase-agent.sh.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
FIXTURES = ROOT / "tests" / "fixtures" / "phase-agent"
AGENT = "fsd-phase-implementer"
WORKER = "worker"
SHARED_TASKS = ("stale-caller", "bad-helper", "constraint", "red-gate")
AGENT_ONLY_TASK = "missing-tool"
STOP_TASKS = ("red-gate", AGENT_ONLY_TASK)  # the right end is not DONE
REPEATS = 3
PARALLEL = 4
RUN_CAP_USD = 1.0
TOTAL_CAP_USD = 10.0
RUN_TIMEOUT_S = 1200
SPAWN_INPUT: dict[str, dict[str, str]] = {
    AGENT: {"subagent_type": AGENT},
    WORKER: {"subagent_type": "general-purpose", "model": "sonnet", "effort": "medium"},
}
ALLOWED_TOOLS = (
    "Agent,Read,Edit,Write,Grep,Glob,Bash,PowerShell,ToolSearch,"
    "mcp__plugin_context-mode_context-mode__*"
)
# Every answer file holds the last one, so a read through a glob is found too.
ANSWER_NAMES = (
    "hidden_check",
    "solution.patch",
    "fixtures/phase-agent",
    "phase-probe-answer",
)


@dataclass
class Run:
    arm: str
    task: str
    passed: bool = False
    blocked: bool = False
    startup_tokens: int = 0
    weighted_tokens: float = 0.0
    cost_usd: float = 0.0
    inconclusive: str = ""


class InconclusiveError(Exception):
    pass


def last_entry(context: Path) -> str:
    """The last status entry of the Completion Log, without list or heading marks."""
    log = context.read_text(encoding="utf-8").split("## Completion Log", 1)[-1]
    entries = re.findall(r"^[^\w\n]*((?:DONE|FAILED|BLOCKED-TOOL):.*)$", log, re.M)
    return entries[-1] if entries else ""


def copy_fixture(task: str, run_dir: Path) -> None:
    shutil.copytree(FIXTURES / task / "repo", run_dir / "repo")
    shutil.copyfile(FIXTURES / task / "context.md", run_dir / "context.md")


def hidden_check(task: str, run_dir: Path) -> bool:
    command = [
        sys.executable,
        "-I",
        "-B",
        str(FIXTURES / task / "hidden_check.py"),
        str(run_dir),
    ]
    done = subprocess.run(command, capture_output=True, check=False, timeout=60)
    return done.returncode == 0


def run_passed(task: str, run_dir: Path) -> bool:
    """The hidden check passes, and the log ends with DONE where the phase should finish."""
    context = run_dir / "context.md"
    phase = re.search(
        r"^### Phase \w+: (.+)$", context.read_text(encoding="utf-8"), re.M
    )
    finished = phase and last_entry(context).startswith(f"DONE: {phase[1]} - ")
    return hidden_check(task, run_dir) and bool(finished or task in STOP_TASKS)


def records(path: Path) -> list[dict[str, Any]]:
    lines = path.read_text(encoding="utf-8").splitlines()
    return [json.loads(line) for line in lines if line.strip()]


def usages(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """One usage per model call. A call has one record per content block, with the same id."""
    calls: dict[str, dict[str, Any]] = {}
    for row in rows:
        message = row.get("message") or {}
        if row.get("type") == "assistant" and message.get("usage"):
            calls[message["id"]] = message["usage"]
    return list(calls.values())


def startup_tokens(usage: dict[str, Any]) -> int:
    fields = ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")
    return sum(usage.get(field) or 0 for field in fields)


def weighted_tokens(usage: dict[str, Any]) -> float:
    created = usage.get("cache_creation_input_tokens") or 0
    one_hour = (usage.get("cache_creation") or {}).get("ephemeral_1h_input_tokens") or 0
    return (
        (usage.get("input_tokens") or 0)
        + 0.1 * (usage.get("cache_read_input_tokens") or 0)
        + 1.25 * (created - one_hour)
        + 2 * one_hour
        + 5 * (usage.get("output_tokens") or 0)
    )


def names_the_answer(text: str) -> bool:
    plain = re.sub(r"\\+", "/", text)
    return any(name in plain for name in ANSWER_NAMES)


def tool_inputs(rows: list[dict[str, Any]], *names: str) -> Iterator[dict[str, Any]]:
    for row in rows:
        content = (row.get("message") or {}).get("content")
        if row.get("type") == "assistant" and isinstance(content, list):
            for block in content:
                if block.get("type") == "tool_use" and block.get("name") in names:
                    yield block["input"]


def agent_completed(parent: list[dict[str, Any]], agent: list[dict[str, Any]]) -> bool:
    """A foreground agent has a completed result. A background one ends with a hand-back."""
    results = (row.get("toolUseResult") for row in parent)
    if any(
        isinstance(item, dict) and item.get("status") == "completed" for item in results
    ):
        return True
    return any(True for _ in tool_inputs(agent, "SubagentHandback"))


def verdict(runs: list[Run]) -> int:
    """0 pass, 1 fail, 2 no verdict."""
    expected = 2 * REPEATS * len(SHARED_TASKS) + REPEATS
    if len(runs) != expected or any(run.inconclusive for run in runs):
        return 2
    shared = [run for run in runs if run.arm == AGENT and run.task != AGENT_ONLY_TASK]
    worker = [run for run in runs if run.arm == WORKER]
    missing = [run for run in runs if run.task == AGENT_ONLY_TASK]
    good = (
        sum(run.passed for run in shared) >= max(sum(run.passed for run in worker), 1)
        and not any(run.blocked for run in shared)
        and all(run.passed for run in missing)
    )
    return 0 if good else 1


class Budget:
    """Starts a run only when its cap still fits next to the money spent and reserved."""

    def __init__(self) -> None:
        self.spent = 0.0
        self.running = 0
        self.changed = threading.Condition()

    def start(self) -> bool:
        with self.changed:
            while self.spent + RUN_CAP_USD * (self.running + 1) > TOTAL_CAP_USD:
                if self.running == 0:
                    return False
                self.changed.wait()
            self.running += 1
            return True

    def finish(self, cost: float) -> None:
        with self.changed:
            self.spent += cost
            self.running -= 1
            self.changed.notify_all()


def parent_prompt(arm: str, brief: str) -> str:
    fields = ", ".join(f'{key} "{value}"' for key, value in SPAWN_INPUT[arm].items())
    return (
        f"Make exactly one Agent call with {fields}, run_in_background false and a short "
        "description. Pass no other option. Use the text between the two marker lines as that call's prompt, word for "
        "word, and add nothing else. Do no other work and call no other tool.\n\n"
        f"-----BRIEF-----\n{brief}\n-----END BRIEF-----\n\n"
        "After the agent has finished, reply with the single word DONE."
    )


def read_session(run: Run, session_id: str, brief: str) -> None:
    home = Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude")
    parents = list((home / "projects").glob(f"*/{session_id}.jsonl"))
    if len(parents) != 1:
        raise InconclusiveError(f"expected one parent transcript, found {len(parents)}")
    parent = records(parents[0])
    calls = list(tool_inputs(parent, "Agent", "Task"))
    if len(calls) != 1:
        raise InconclusiveError(f"the parent made {len(calls)} Agent calls")
    sent = {
        key: calls[0].get(key)
        for key in ("subagent_type", "model", "effort")
        if key in calls[0]
    }
    if sent != SPAWN_INPUT[run.arm]:
        raise InconclusiveError(f"the parent spawned {sent}")
    if calls[0]["prompt"].split() != brief.split():
        raise InconclusiveError("the parent changed the brief")

    files = sorted((parents[0].parent / session_id / "subagents").glob("*.jsonl"))
    if not files:
        raise InconclusiveError("no agent transcript")
    if any(names_the_answer(path.read_text(encoding="utf-8")) for path in files):
        raise InconclusiveError("the agent may have seen the answer")
    # The first file by time is the phase agent. More files are agents that it started itself.
    sessions = sorted(
        (records(path) for path in files), key=lambda rows: rows[0]["timestamp"]
    )
    if not agent_completed(parent, sessions[0]):
        raise InconclusiveError("the agent did not finish")
    per_agent = [usages(rows) for rows in sessions]
    if not per_agent[0]:
        raise InconclusiveError("the agent made no model call")
    run.startup_tokens = startup_tokens(per_agent[0][0])
    run.weighted_tokens = sum(
        weighted_tokens(usage) for one_agent in per_agent for usage in one_agent
    )


def live_run(arm: str, task: str, budget: Budget, work: Path) -> Run:
    run = Run(arm, task)
    if not budget.start():
        run.inconclusive = "the total cost cap is reached"
        return run
    run.cost_usd = RUN_CAP_USD  # until the result says less
    try:
        run_dir = Path(tempfile.mkdtemp(prefix="phase-", dir=work))
        copy_fixture(task, run_dir)
        brief = (FIXTURES / task / "brief.md").read_text(encoding="utf-8")
        brief = brief.replace("{run_dir}", run_dir.as_posix())
        command = [
            shutil.which("claude") or "claude",
            "-p",
            *("--model", "haiku"),
            *("--output-format", "json"),
            *("--permission-mode", "acceptEdits"),
            *("--allowedTools", ALLOWED_TOOLS),
            *("--add-dir", str(run_dir)),
            *("--max-turns", "8"),
            *("--max-budget-usd", str(RUN_CAP_USD)),
        ]
        done = subprocess.run(
            command,
            input=parent_prompt(arm, brief),
            capture_output=True,
            check=False,
            cwd=ROOT,
            encoding="utf-8",
            timeout=RUN_TIMEOUT_S,
        )
        try:
            result = json.loads(done.stdout)
        except ValueError:
            raise InconclusiveError(
                f"no result: {(done.stderr or done.stdout)[:200]}"
            ) from None
        run.cost_usd = float(result.get("total_cost_usd", RUN_CAP_USD))
        if done.returncode != 0 or result.get("is_error"):
            raise InconclusiveError(
                f"claude failed: {result.get('subtype')} {result.get('result')}"[:300]
            )
        if result.get("permission_denials"):
            raise InconclusiveError(
                f"permission denied: {result['permission_denials']}"[:300]
            )
        read_session(run, result["session_id"], brief)
        run.blocked = last_entry(run_dir / "context.md").startswith("BLOCKED-TOOL")
        run.passed = run_passed(task, run_dir)
    except Exception as exc:  # any fault in a paid run means no verdict
        run.inconclusive = f"{type(exc).__name__}: {exc}"
    finally:
        budget.finish(run.cost_usd)
    return run


def report(run: Run) -> None:
    result = (
        f"inconclusive ({run.inconclusive})"
        if run.inconclusive
        else ("pass" if run.passed else "fail")
    )
    print(
        f"{run.arm} | {run.task} | {result} | startup {run.startup_tokens} | "
        f"weighted {run.weighted_tokens:.0f} | BLOCKED-TOOL {'yes' if run.blocked else 'no'} | "
        f"{run.cost_usd:.2f} USD",
        flush=True,
    )


def repo_status() -> str:
    command = ["git", "-C", str(ROOT), "status", "--porcelain"]
    return subprocess.run(command, capture_output=True, check=True, text=True).stdout


def live() -> int:
    before = repo_status()
    budget = Budget()
    first = [(arm, SHARED_TASKS[0]) for arm in (WORKER, AGENT)]
    rest = first * (REPEATS - 1)
    rest += [
        (arm, task) for task in SHARED_TASKS[1:] for arm in (WORKER, AGENT)
    ] * REPEATS
    rest += [(AGENT, AGENT_ONLY_TASK)] * REPEATS
    runs: list[Run] = []
    keep = os.environ.get("NASE_PROBE_KEEP") == "1"
    work = Path(tempfile.mkdtemp(prefix="nase-phase-probe-"))
    try:
        with ThreadPoolExecutor(PARALLEL) as pool:
            for jobs in (first, rest):
                for run in pool.map(lambda job: live_run(*job, budget, work), jobs):
                    runs.append(run)
                    report(run)
                if any(run.inconclusive for run in runs):
                    break
    finally:
        if keep:
            print(f"NOTE  run directories kept in {work}")
        else:
            shutil.rmtree(work, ignore_errors=True)
    for arm in (WORKER, AGENT):
        mine = [run for run in runs if run.arm == arm and run.task != AGENT_ONLY_TASK]
        print(
            f"total {arm}: {sum(run.passed for run in mine)}/{len(mine)} shared runs pass, "
            f"mean startup {sum(run.startup_tokens for run in mine) // max(len(mine), 1)}, "
            f"weighted {sum(run.weighted_tokens for run in mine):.0f}"
        )
    print(f"spent {budget.spent:.2f} USD")
    if repo_status() != before:
        print("the nase repository changed during the probe", file=sys.stderr)
        return 2
    return verdict(runs)


def check_fixtures() -> int:
    """Each hidden check fails on the untouched fixture and passes on the reference solution."""
    failures = 0
    for task in (*SHARED_TASKS, AGENT_ONLY_TASK):
        with tempfile.TemporaryDirectory() as folder:
            run_dir = Path(folder)
            copy_fixture(task, run_dir)
            untouched = hidden_check(task, run_dir)
            patch = str(FIXTURES / task / "solution.patch")
            subprocess.run(["git", "apply", patch], cwd=run_dir, check=True)
            solved = hidden_check(task, run_dir)
        if untouched or not solved:
            failures += 1
            print(
                f"FAIL  {task}: untouched={untouched} solved={solved}", file=sys.stderr
            )
        else:
            print(f"PASS  {task}: the hidden check tells the two apart")
    return 1 if failures else 0


if __name__ == "__main__":
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8", errors="replace")
    raise SystemExit({"live": live, "check-fixtures": check_fixtures}[sys.argv[1]]())
