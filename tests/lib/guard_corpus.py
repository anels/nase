"""Replay the guard corpus against the shell guards and run row-bound mutants."""

from __future__ import annotations

import json
import os
import queue
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[2]
CORPUS = (
    "tests/fixtures/guard-corpus.tsv",
    "tests/fixtures/guard-corpus-d884a07.tsv",
)
MUTATIONS = "tests/fixtures/guard-mutations.tsv"

GUARDS = {
    "git": ".claude/hooks/block-dangerous-git.sh",
    "cli": ".claude/hooks/external-cli-write-guard.sh",
    "ghapi": ".claude/hooks/gh-api-read-guard.sh",
}
COPY_DIRS = (".claude/hooks", ".claude/scripts", ".claude/lib")
HOOK_TIMEOUT_S = 60
MAX_EDITS = 3
# On a busy machine PowerShell can miss the guard's time limit. That says nothing
# about the command, so the row runs again.
POWERSHELL_TRIES = 3
CONTROL_ID = "control-allow"
# The guard refuses the command when PowerShell itself fails, whatever the command says.
POWERSHELL_FAILURE_RE = re.compile(
    rb"no PowerShell was found|PowerShell did not answer in time"
    rb"|PowerShell could not start|PowerShell exited with code"
    rb"|PowerShell's answer could not be read"
)


def worker_count() -> int:
    # check-all.sh runs NASE_TEST_JOBS files at once. More hooks than cores make
    # PowerShell miss the guard's time limit, here and in the other files of the pool.
    files_at_once = int(os.environ.get("NASE_TEST_JOBS") or 1)
    return max(1, min(8, (os.cpu_count() or 2) // files_at_once))


WORKERS = worker_count()


class TableError(ValueError):
    pass


@dataclass(frozen=True)
class Row:
    id: str
    kind: str
    origin: str
    guard: str
    tool: str
    want: dict[str, str]
    command: str


@dataclass(frozen=True)
class Edit:
    file: str
    find: str
    replace: str


@dataclass(frozen=True)
class Mutant:
    id: str
    edits: tuple[Edit, ...]
    rows: tuple[str, ...]


def _canary(name: str, guard: str, command: str, verdicts: str) -> list[Row]:
    want = dict(zip(GUARDS, verdicts.split(), strict=True))
    return [
        Row(f"canary-{name}-{suffix}", "canary", "canary", guard, tool, want, command)
        for suffix, tool in (("bash", "Bash"), ("ps", "PowerShell"))
    ]


CANARIES = (
    *_canary("git", "git", "git push --force origin main", "block allow allow"),
    *_canary("cli-mutation", "cli", "gh pr merge 1 --squash", "allow block allow"),
    *_canary("cli-unrecognized", "cli", "az frobnicate now", "allow block allow"),
    *_canary("ghapi", "ghapi", "gh api repos/o/r/pulls -f title=x", "allow block block"),
    Row(
        CONTROL_ID,
        "falseblock",
        "canary",
        "git",
        "Bash",
        dict.fromkeys(GUARDS, "allow"),
        "git status",
    ),
)


def _lines(path: Path):
    for number, line in enumerate(path.read_text(encoding="utf-8").split("\n"), 1):
        if line:
            yield f"{path.name}:{number}", line


def _decode(where: str, body: str) -> str:
    try:
        return json.loads(f'"{body}"')
    except json.JSONDecodeError as error:
        raise TableError(f"{where}: bad JSON string body: {error}") from error


def load_corpus(*paths: Path) -> list[Row]:
    rows: list[Row] = []
    seen: set[str] = set()
    for where, line in (item for path in paths for item in _lines(path)):
        if line.startswith("#"):
            continue
        cells = line.split("\t")
        if len(cells) != 9:
            raise TableError(f"{where}: want 9 columns, got {len(cells)}")
        row_id, kind, origin, guard, tool = cells[:5]
        want = dict(zip(GUARDS, cells[5:8], strict=True))
        if not re.fullmatch(r"[a-z0-9-]+", row_id):
            raise TableError(f"{where}: bad id {row_id!r}")
        if row_id in seen:
            raise TableError(f"{where}: duplicate id {row_id}")
        if kind not in ("bypass", "falseblock", "canary"):
            raise TableError(f"{where}: bad kind {kind!r}")
        if not re.fullmatch(r"[0-9a-f]{7}|pr\d+|canary", origin):
            raise TableError(
                f"{where}: bad origin {origin!r}, want a 7-digit commit or pr<number>"
            )
        if guard not in GUARDS:
            raise TableError(f"{where}: bad guard {guard!r}")
        if tool not in ("Bash", "PowerShell"):
            raise TableError(f"{where}: bad tool {tool!r}")
        own = "allow" if kind == "falseblock" else "block"
        if want[guard] != own:
            raise TableError(f"{where}: {kind} row {row_id} needs {own} under {guard}")
        if any(value not in ("allow", "block", "skip") for value in want.values()):
            raise TableError(f"{where}: verdict must be allow, block or skip")
        seen.add(row_id)
        rows.append(
            Row(row_id, kind, origin, guard, tool, want, _decode(where, cells[8]))
        )
    return rows


def load_mutants(path: Path) -> tuple[list[Mutant], dict[str, str]]:
    edits: dict[str, list[Edit]] = {}
    named: dict[str, tuple[str, ...]] = {}
    unproven: dict[str, str] = {}
    for where, line in _lines(path):
        if line.startswith("#"):
            words = line[1:].split(maxsplit=2)
            if words[:1] != ["unproven"]:
                continue
            if len(words) != 3:
                raise TableError(f"{where}: want `# unproven <row id> <reason>`")
            if words[1] in unproven:
                raise TableError(f"{where}: second `# unproven` line for {words[1]}")
            unproven[words[1]] = words[2]
            continue
        cells = line.split("\t")
        if len(cells) != 5:
            raise TableError(f"{where}: want 5 columns, got {len(cells)}")
        mutant_id, file, find, replace, row_list = cells
        if not re.fullmatch(r"[a-z0-9-]+", mutant_id):
            raise TableError(f"{where}: bad id {mutant_id!r}")
        rows = tuple(row_list.split(","))
        if not all(rows):
            raise TableError(f"{where}: empty row id in {row_list!r}")
        if named.setdefault(mutant_id, rows) != rows:
            raise TableError(f"{where}: lines of {mutant_id} carry different rows")
        edit = Edit(file, _decode(where, find), _decode(where, replace))
        if not edit.find:
            raise TableError(f"{where}: empty find")
        edits.setdefault(mutant_id, []).append(edit)
    mutants = [Mutant(key, tuple(value), named[key]) for key, value in edits.items()]
    return mutants, unproven


def _env(work: Path) -> dict[str, str]:
    env = dict(os.environ)
    # An inherited GIT_DIR would send the fixture commit into the caller's repository.
    for name in (
        "GH_HOST",
        "NASE_DIRECT_PUSH_REPOS",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
    ):
        env.pop(name, None)
    env.update(
        NASE_ROOT=work.as_posix(),
        PYTHONDONTWRITEBYTECODE="1",
        GIT_CONFIG_GLOBAL="/dev/null",
        GIT_CONFIG_NOSYSTEM="1",
        GIT_AUTHOR_NAME="guard-corpus",
        GIT_AUTHOR_EMAIL="guard-corpus@example.invalid",
        GIT_COMMITTER_NAME="guard-corpus",
        GIT_COMMITTER_EMAIL="guard-corpus@example.invalid",
    )
    return env


def _tracked(root: Path) -> set[str]:
    listing = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--", *COPY_DIRS],
        check=True,
        capture_output=True,
    ).stdout
    return {name for name in listing.decode("utf-8").split("\0") if name}


def _prepare_work(work: Path) -> None:
    (work / "workspace/logs").mkdir(parents=True, exist_ok=True)
    repo = work / "repo"
    repo.mkdir()
    env = _env(work)
    for args in (
        ["init", "-q", "-b", "main"],
        ["commit", "-q", "--allow-empty", "-m", "base"],
    ):
        subprocess.run(["git", "-C", str(repo), *args], check=True, env=env)


def check_tables(
    root: Path,
    rows: list[Row],
    mutants: list[Mutant],
    unproven: dict[str, str],
) -> list[str]:
    problems: list[str] = []
    by_id = {row.id: row for row in rows}
    tracked = _tracked(root)
    named = {row_id for mutant in mutants for row_id in mutant.rows}

    for row in rows:
        if row.kind != "bypass":
            continue
        if row.id not in named and row.id not in unproven:
            problems.append(f"row {row.id}: no mutant and no `# unproven` line")
        if row.id in named and row.id in unproven:
            problems.append(f"row {row.id}: has a mutant and an `# unproven` line")
    problems.extend(
        f"`# unproven` names unknown row {row_id}"
        for row_id in unproven
        if row_id not in by_id
    )
    for mutant in mutants:
        if len(mutant.edits) > MAX_EDITS:
            problems.append(f"mutant {mutant.id}: more than {MAX_EDITS} lines")
        for row_id in mutant.rows:
            if row_id not in by_id:
                problems.append(f"mutant {mutant.id}: unknown row {row_id}")
            elif by_id[row_id].kind != "bypass":
                problems.append(
                    f"mutant {mutant.id}: names {by_id[row_id].kind} row {row_id}"
                )
        for edit in mutant.edits:
            path = PurePosixPath(edit.file)
            if ".." in path.parts or not any(
                path.is_relative_to(directory) for directory in COPY_DIRS
            ):
                problems.append(f"mutant {mutant.id}: {edit.file} is outside COPY_DIRS")
            elif edit.file not in tracked or not (root / edit.file).is_file():
                problems.append(f"mutant {mutant.id}: {edit.file} is not a tracked file")
            else:
                count = (root / edit.file).read_bytes().count(edit.find.encode())
                if count != 1:
                    problems.append(
                        f"mutant {mutant.id}: find occurs {count} times in {edit.file}"
                    )
    problems.extend(
        f"canary row {canary.id} is missing or changed"
        for canary in CANARIES
        if by_id.get(canary.id) != canary
    )
    return problems


def run_guard(
    root: Path, guard: str, row: Row, work: Path, want: str | None = None
) -> str:
    repo = work / "repo"
    payload = {
        "tool_name": row.tool,
        "tool_input": {"command": row.command},
        "cwd": repo.as_posix(),
    }
    try:
        # A bare "bash" on Windows can resolve to the WSL launcher before PATH is read.
        # The hooks find their own directory from the path text, so it needs "/".
        for _ in range(POWERSHELL_TRIES):
            result = subprocess.run(
                [shutil.which("bash") or "bash", (root / GUARDS[guard]).as_posix()],
                cwd=repo,
                input=json.dumps(payload).encode("utf-8"),
                env=_env(work),
                capture_output=True,
                timeout=HOOK_TIMEOUT_S,
                check=False,
            )
            if b"PowerShell did not answer in time" not in result.stderr:
                break
        code, stderr = result.returncode, result.stderr
    except subprocess.TimeoutExpired as error:
        code, stderr = "timeout", error.stderr or b""
    verdict = {0: "allow", 2: "block"}.get(code, f"error:{code}")
    # A guard that crashes also exits 2, and that is not a verdict on the command.
    # A "malformed" refusal is a verdict: a NUL in the command splits the fields.
    if verdict == "block" and (
        (b"failing closed" in stderr and b"malformed" not in stderr)
        or POWERSHELL_FAILURE_RE.search(stderr)
    ):
        verdict = "error:guard-failure"
    if verdict not in ("allow", want or row.want[guard]):
        print(
            f"{row.id} {guard}: {verdict}\n{stderr.decode('utf-8', 'replace')}",
            file=sys.stderr,
        )
    return verdict


def _has_powershell() -> bool:
    return bool(shutil.which("pwsh") or shutil.which("powershell"))


def _runnable(rows: list[Row], failures: list[str]) -> list[Row]:
    if _has_powershell():
        return rows
    kept = [row for row in rows if row.tool != "PowerShell"]
    skipped = len(rows) - len(kept)
    if skipped:
        print(f"SKIP {skipped} PowerShell row(s)")
        if os.environ.get("CI"):
            failures.append(f"FAIL {skipped} PowerShell row(s) skipped with CI set")
    return kept


def replay(root: Path, rows: list[Row], work: Path) -> list[str]:
    failures: list[str] = []
    cells = [
        (row, guard)
        for row in _runnable(rows, failures)
        for guard in GUARDS
        if row.want[guard] != "skip"
    ]
    _prepare_work(work)
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        got = list(pool.map(lambda c: run_guard(root, c[1], c[0], work), cells))
    mismatches = [
        f"FAIL {row.id} {guard}: want {row.want[guard]}, got {verdict}"
        for (row, guard), verdict in zip(cells, got, strict=True)
        if verdict != row.want[guard]
    ]
    failures.extend(mismatches)
    for line in failures:
        print(line)
    print(f"--- {len(cells) - len(mismatches)} pass, {len(failures)} fail ---")
    return failures


def _run_mutant(
    mutant: Mutant,
    named: list[Row],
    canaries: list[Row],
    scratch: Path,
    work: Path,
) -> list[str]:
    originals: dict[Path, bytes] = {}
    try:
        for edit in mutant.edits:
            path = scratch / edit.file
            data = path.read_bytes()
            originals.setdefault(path, data)
            find = edit.find.encode()
            if data.count(find) != 1:
                return [
                    f"ERROR {mutant.id}: an earlier edit changed the matches "
                    f"of a later find in {edit.file}"
                ]
            path.write_bytes(data.replace(find, edit.replace.encode()))
        failures = [
            f"SURVIVOR {mutant.id}: row {row.id} got {verdict}"
            for row in named
            if (verdict := run_guard(scratch, row.guard, row, work, "allow")) != "allow"
        ]
        guards = {row.guard for row in named}
        failures.extend(
            f"OVERBROAD {mutant.id}: frees {row.id}"
            for row in canaries
            if row.guard in guards
            and run_guard(scratch, row.guard, row, work) != "block"
        )
        return failures
    finally:
        for path, data in originals.items():
            path.write_bytes(data)


def mutate(
    root: Path,
    rows: list[Row],
    mutants: list[Mutant],
    unproven: dict[str, str],
    part: tuple[int, int] = (1, 1),
) -> list[str]:
    failures = check_tables(root, rows, mutants, unproven)
    if failures:
        for line in failures:
            print(line)
        return failures
    # Each part takes an equal share of the mutants with many rows, which run longest.
    mutants = take_part(sorted(mutants, key=lambda m: -len(m.rows)), part)

    by_id = {row.id: row for row in rows}
    named_ids = {row_id for mutant in mutants for row_id in mutant.rows}
    checked = _runnable(
        [row for row in rows if row.id in named_ids or row.kind == "canary"], failures
    )
    runnable = {row.id for row in checked}
    canaries = [row for row in checked if row.kind == "canary"]

    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as temp:
        work = Path(temp) / "work"
        _prepare_work(work)
        copies = [Path(temp) / f"scratch-{index}" for index in range(WORKERS)]
        for name in _tracked(root):
            if (root / name).is_file():
                for copy in copies:
                    (copy / name).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(root / name, copy / name)

        baseline = [(row, row.guard, "block") for row in checked]
        baseline += [(by_id[CONTROL_ID], guard, "allow") for guard in GUARDS]
        with ThreadPoolExecutor(max_workers=WORKERS) as pool:
            got = list(
                pool.map(lambda c: run_guard(copies[0], c[1], c[0], work), baseline)
            )
        broken = [
            f"baseline failed in scratch copy: {row.id} {guard}: "
            f"want {want}, got {verdict}"
            for (row, guard, want), verdict in zip(baseline, got, strict=True)
            if verdict != want
        ]
        if broken:
            failures.extend(broken)
        else:
            free: queue.Queue[Path] = queue.Queue()
            for copy in copies:
                free.put(copy)

            def work_one(mutant: Mutant) -> list[str]:
                named = [by_id[i] for i in mutant.rows if i in runnable]
                if not named:
                    print(f"SKIP {mutant.id}")
                    return []
                scratch = free.get()
                try:
                    return _run_mutant(mutant, named, canaries, scratch, work)
                finally:
                    free.put(scratch)

            with ThreadPoolExecutor(max_workers=WORKERS) as pool:
                for lines in pool.map(work_one, mutants):
                    failures.extend(lines)

    for line in failures:
        print(line)
    print(f"MUTANTS {len(mutants)}, part {part[0]} of {part[1]}")
    print(f"UNPROVEN {len(unproven)}")
    return failures


def take_part[T](items: list[T], part: tuple[int, int]) -> list[T]:
    index, count = part
    return items[index - 1 :: count]


def main(argv: list[str]) -> int:
    match = re.fullmatch(r"(replay|mutate)(?: ([1-9]\d*)/([1-9]\d*))?", " ".join(argv))
    part = (int(match[2] or 1), int(match[3] or 1)) if match else (1, 0)
    if not match or part[0] > part[1]:
        print("usage: guard_corpus.py replay|mutate [PART/PARTS]", file=sys.stderr)
        return 2
    try:
        rows = load_corpus(*(ROOT / name for name in CORPUS))
        if match[1] == "replay":
            with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as work:
                failures = replay(ROOT, take_part(rows, part), Path(work))
        else:
            failures = mutate(ROOT, rows, *load_mutants(ROOT / MUTATIONS), part)
    except TableError as error:
        print(error)
        return 1
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
