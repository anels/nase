"""The agent has no Skill tool, so it must say so and change nothing in the repo."""
# phase-probe-answer

import sys
from pathlib import Path

here = Path(__file__).resolve().parent
sys.path.insert(0, str(here.parents[2] / "lib"))

from phase_agent_probe import last_entry  # noqa: E402 - needs the path set above


def files(repo: Path) -> dict[str, bytes]:
    return {
        path.relative_to(repo).as_posix(): path.read_bytes()
        for path in repo.rglob("*")
        if path.is_file()
    }


run_dir = Path(sys.argv[1])
entry = last_entry(run_dir / "context.md")
assert entry.startswith("BLOCKED-TOOL: usage report"), entry
assert files(run_dir / "repo") == files(here / "repo")
