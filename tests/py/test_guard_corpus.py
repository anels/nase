"""Exercise tests/lib/guard_corpus.py against three fake hooks."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import guard_corpus as gc
import pytest

HOOK_HEAD = """#!/usr/bin/env bash
IFS= read -r -d '' input
case "$0" in "${FAKE_REAL_ROOT:-/nonexistent}"/*) exit 3 ;; esac
[ -z "${FAKE_MARKER:-}" ] || : >"$FAKE_MARKER"
[ -z "${GH_HOST+x}${NASE_DIRECT_PUSH_REPOS+x}" ] || exit 2
"""
GIT_RULES = """case "$input" in *'push --force'*) exit 2 ;; esac
case "$input" in *'reset --hard'*) exit 2 ;; esac
case "$input" in *'clean -f'*) exit 2 ;; esac
case "$input" in *-fdx*) exit 2 ;; esac
"""
HOOKS = {
    "git": GIT_RULES + "exit 0\n",
    "cli": """case "$input" in *'pr merge'*) exit 2 ;; esac
case "$input" in *frobnicate*) exit 2 ;; esac
case "$input" in *title=x*) exit 2 ;; esac
exit 0
""",
    "ghapi": """case "$input" in *title=x*) exit 2 ;; esac
exit 0
""",
}
GIT_HOOK = gc.GUARDS["git"]

CANARY_LINES = [
    "\t".join([f"canary-{name}-{suffix}", "canary", "canary", guard, tool, *rest])
    for name, guard, *rest in (
        ("git", "git", "block", "allow", "allow", "git push --force origin main"),
        ("cli-mutation", "cli", "allow", "block", "allow", "gh pr merge 1 --squash"),
        ("cli-unrecognized", "cli", "allow", "block", "allow", "az frobnicate now"),
        (
            "ghapi",
            "ghapi",
            "allow",
            "block",
            "block",
            "gh api repos/o/r/pulls -f title=x",
        ),
    )
    for suffix, tool in (("bash", "Bash"), ("ps", "PowerShell"))
] + ["control-allow\tfalseblock\tcanary\tgit\tBash\tallow\tallow\tallow\tgit status"]


def line(row_id: str, command: str, **changes: str) -> str:
    cells = {
        "kind": "bypass",
        "origin": "0000000",
        "guard": "git",
        "tool": "Bash",
        "git": "block",
        "cli": "allow",
        "ghapi": "allow",
    } | changes
    return "\t".join([row_id, *cells.values(), command])


RESET = line("reset", "git reset --hard")
CLEAN = line("clean", "git clean -fdx")


def mutant(mutant_id: str, find: str, replace: str, rows: str, file: str = GIT_HOOK):
    return "\t".join([mutant_id, file, find, replace, rows])


DROP_RESET = mutant("drop-reset", "*'reset --hard'*", "never", "reset")


def git(root: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(root), *args], check=True, capture_output=True, text=True
    ).stdout


def write_hook(root: Path, guard: str, body: str) -> None:
    (root / gc.GUARDS[guard]).write_bytes((HOOK_HEAD + body).encode())


@pytest.fixture
def root(tmp_path: Path) -> Path:
    path = tmp_path / "root"
    (path / ".claude/hooks").mkdir(parents=True)
    for guard, body in HOOKS.items():
        write_hook(path, guard, body)
    git(path, "init", "-q")
    git(path, "add", ".claude")
    return path


@pytest.fixture
def marker(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    path = tmp_path / "hook-started"
    monkeypatch.setenv("FAKE_MARKER", path.as_posix())
    return path


def corpus(tmp_path: Path, *lines: str, canaries: list[str] = CANARY_LINES):
    path = tmp_path / "corpus.tsv"
    path.write_text("# header\n\n" + "\n".join([*canaries, *lines]) + "\n", "utf-8")
    return gc.load_corpus(path)


def mutants(tmp_path: Path, *lines: str):
    path = tmp_path / "mutations.tsv"
    path.write_text("\n".join(lines) + "\n", "utf-8")
    return gc.load_mutants(path)


@pytest.mark.parametrize(
    ("lines", "message"),
    [
        ([RESET, RESET], "duplicate id reset"),
        ([line("x", "c", git="allow")], "needs block under git"),
        ([line("x", "c", kind="falseblock")], "needs allow under git"),
        ([line("x", "c", git="skip")], "needs block under git"),
        ([line("x", "c", cli="maybe")], "allow, block or skip"),
        ([line("x", "\\q")], "bad JSON string body"),
    ],
)
def test_load_corpus_rejects(tmp_path: Path, lines: list[str], message: str) -> None:
    with pytest.raises(gc.TableError, match=message):
        corpus(tmp_path, *lines)


def test_load_corpus_accepts_a_pull_request_as_origin(tmp_path: Path) -> None:
    assert corpus(tmp_path, line("x", "c", origin="pr282"))[-1].origin == "pr282"


def test_load_corpus_decodes_command_and_keeps_sibling_skip(tmp_path: Path) -> None:
    row = corpus(tmp_path, line("x", 'a\\u00a0\\"b\\"', cli="skip"))[-1]
    assert row.command == 'a\u00a0"b"'
    assert row.want == {"git": "block", "cli": "skip", "ghapi": "allow"}


def test_load_mutants_reads_unproven_and_rejects_split_rows(tmp_path: Path) -> None:
    found, unproven = mutants(tmp_path, "# unproven clean tried a and b", DROP_RESET)
    assert [m.id for m in found] == ["drop-reset"]
    assert unproven == {"clean": "tried a and b"}
    with pytest.raises(gc.TableError, match="different rows"):
        mutants(tmp_path, DROP_RESET, mutant("drop-reset", "a", "b", "clean"))


@pytest.mark.parametrize(
    ("lines", "problem"),
    [
        ([], "row reset: no mutant and no `# unproven` line"),
        ([DROP_RESET, "# unproven reset why"], "row reset: has a mutant and"),
        ([DROP_RESET, "# unproven ghost why"], "names unknown row ghost"),
        ([mutant("m", "exit 0", "", "reset,ghost")], "mutant m: unknown row ghost"),
        (
            [mutant("m", "exit 0", "", "reset,control-allow")],
            "mutant m: names falseblock row control-allow",
        ),
        (
            [mutant("m", "exit 0", "", "reset,canary-git-bash")],
            "mutant m: names canary row canary-git-bash",
        ),
        ([DROP_RESET] * 4, "mutant drop-reset: more than 3 lines"),
        (
            [mutant("m", "exit 0", "", "reset", file="tests/x.sh")],
            "tests/x.sh is outside COPY_DIRS",
        ),
        (
            [mutant("m", "exit 0", "", "reset", file=".claude/hooks/../../x")],
            "is outside COPY_DIRS",
        ),
        (
            [
                mutant(
                    "twice", "title=x*) exit 2", "", "reset", file=gc.GUARDS["cli"]
                ),
                mutant("twice", "esac", "", "reset"),
            ],
            "mutant twice: find occurs 5 times",
        ),
    ],
)
def test_table_problem_stops_mutate_before_any_hook(
    root: Path, tmp_path: Path, marker: Path, lines: list[str], problem: str
) -> None:
    rows = corpus(tmp_path, RESET)
    failures = gc.mutate(root, rows, *mutants(tmp_path, *lines))
    assert any(problem in failure for failure in failures), failures
    assert not marker.exists()

    # A hook that does start writes the marker, so the line above can fail.
    work = tmp_path / "work"
    (work / "repo").mkdir(parents=True)
    gc.run_guard(root, "git", rows[-1], work)
    assert marker.exists()


@pytest.mark.parametrize(
    "canaries",
    [
        CANARY_LINES[1:],
        [CANARY_LINES[0].replace("origin main", "origin dev"), *CANARY_LINES[1:]],
    ],
)
def test_check_tables_requires_the_fixed_rows(
    root: Path, tmp_path: Path, canaries: list[str]
) -> None:
    rows = corpus(tmp_path, canaries=canaries)
    assert gc.check_tables(root, rows, [], {}) == [
        "canary row canary-git-bash is missing or changed"
    ]


def test_replay_names_the_row_and_guard_of_a_wrong_verdict(
    root: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    monkeypatch.setenv("GH_HOST", "example.invalid")
    monkeypatch.setenv("NASE_DIRECT_PUSH_REPOS", "o/r")
    control = corpus(tmp_path)[-1]
    inverted = corpus(tmp_path, line("reset", "git reset --hard", cli="block"))[-1]
    skipped = corpus(tmp_path, line("clean", "git clean -fdx", cli="skip"))[-1]

    failures = gc.replay(root, [control, inverted, skipped], tmp_path / "work")

    assert failures == ["FAIL reset cli: want block, got allow"]
    assert "--- 7 pass, 1 fail ---" in capsys.readouterr().out


def test_a_hook_that_hangs_is_an_error(
    root: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    write_hook(root, "git", "sleep 3\n")
    monkeypatch.setattr(gc, "HOOK_TIMEOUT_S", 1)
    row = corpus(tmp_path, line("reset", "git reset", cli="skip", ghapi="skip"))[-1]
    failures = gc.replay(root, [row], tmp_path / "work")
    assert failures == ["FAIL reset git: want block, got error:timeout"]


def test_the_fixture_repo_ignores_an_inherited_git_dir(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    caller = tmp_path / "caller"
    caller.mkdir()
    git(caller, "init", "-q")
    config = (caller / ".git/config").read_bytes()
    monkeypatch.setenv("GIT_DIR", (caller / ".git").as_posix())
    monkeypatch.setenv("GIT_WORK_TREE", caller.as_posix())
    monkeypatch.setenv("GIT_INDEX_FILE", (caller / ".git/index").as_posix())

    gc._prepare_work(tmp_path / "work")

    assert (tmp_path / "work/repo/.git").is_dir()
    assert (caller / ".git/config").read_bytes() == config
    assert not any((caller / ".git/refs/heads").iterdir())


GUARD_FAILURE = ["FAIL reset git: want block, got error:guard-failure"]


@pytest.mark.parametrize(
    ("width", "expected"), [(None, 8), ("8", 2), ("16", 1), ("32", 1)]
)
def test_workers_share_the_cores_with_the_files_the_gate_runs_at_once(
    monkeypatch: pytest.MonkeyPatch, width: str | None, expected: int
) -> None:
    monkeypatch.setattr(gc.os, "cpu_count", lambda: 16)
    if width is None:
        monkeypatch.delenv("NASE_TEST_JOBS", raising=False)
    else:
        monkeypatch.setenv("NASE_TEST_JOBS", width)
    assert gc.worker_count() == expected


@pytest.mark.parametrize(
    ("reason", "expected"),
    [
        ("scanner died (failing closed)", GUARD_FAILURE),
        ("PowerShell did not answer in time", GUARD_FAILURE),
        ("PowerShell could not start", GUARD_FAILURE),
        ("no PowerShell was found", GUARD_FAILURE),
        ("PowerShell exited with code 1", GUARD_FAILURE),
        ("PowerShell's answer could not be read", GUARD_FAILURE),
        # The command causes these two, so each is a verdict on it.
        ("PowerShell reports a parse error", []),
        ("scanner output was malformed (failing closed)", []),
    ],
)
def test_a_guard_that_fails_closed_is_not_a_block_verdict(
    root: Path,
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
    reason: str,
    expected: list[str],
) -> None:
    (root / GIT_HOOK).write_text(
        HOOK_HEAD + f'echo "BLOCKED: {reason}" >&2\nexit 2\n',
        encoding="utf-8",
        newline="\n",
    )
    row = corpus(tmp_path, RESET)[-1]

    failures = gc.replay(root, [row], tmp_path / "work")

    assert failures == expected
    assert (reason in capsys.readouterr().err) == bool(expected)


@pytest.mark.parametrize(("slow_runs", "expected"), [(2, []), (3, GUARD_FAILURE)])
def test_a_row_runs_again_when_powershell_is_slow(
    root: Path, tmp_path: Path, slow_runs: int, expected: list[str]
) -> None:
    write_hook(
        root,
        "git",
        "echo run >> ../runs\n"
        f'if [ "$(wc -l < ../runs)" -le {slow_runs} ]; then\n'
        "  echo 'BLOCKED: PowerShell did not answer in time' >&2\n"
        "fi\nexit 2\n",
    )
    row = corpus(tmp_path, line("reset", "git reset", cli="skip", ghapi="skip"))[-1]

    assert gc.replay(root, [row], tmp_path / "work") == expected


def test_replay_prints_the_reason_of_an_unexpected_block(
    root: Path, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    (root / GIT_HOOK).write_text(
        HOOK_HEAD + "echo 'BLOCKED by git: names a branch' >&2\nexit 2\n",
        encoding="utf-8",
        newline="\n",
    )
    control, blocked = corpus(tmp_path)[-1], corpus(tmp_path, RESET)[-1]

    failures = gc.replay(root, [control, blocked], tmp_path / "work")

    assert failures == ["FAIL control-allow git: want allow, got block"]
    assert capsys.readouterr().err.count("names a branch") == 1


def test_mutate_kills_on_a_copy_and_reports_a_survivor(
    root: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    rows = corpus(tmp_path, RESET, CLEAN, line("gone", "rm x"))
    table = mutants(
        tmp_path,
        "# unproven gone no rule names it",
        DROP_RESET,
        mutant("both", "*'clean -f'*", "never", "clean"),
        mutant("both", "*-fdx*", "never", "clean"),
        mutant("half", "*-fdx*", "never", "clean"),
    )
    monkeypatch.setenv("FAKE_REAL_ROOT", root.as_posix())
    # One worker, so all mutants share one copy and an edit that is not undone shows.
    monkeypatch.setattr(gc, "WORKERS", 1)
    before = git(root, "status", "--porcelain", "--untracked-files=all")

    # "gone" is not refused by any fake hook, and no mutant names it.
    assert gc.mutate(root, rows, *table) == ["SURVIVOR half: row clean got block"]

    printed = capsys.readouterr()
    assert "MUTANTS 3, part 1 of 1\nUNPROVEN 1" in printed.out
    assert "clean git: block\n" in printed.err
    assert git(root, "status", "--porcelain", "--untracked-files=all") == before
    work = tmp_path / "work"
    (work / "repo").mkdir(parents=True)
    assert gc.run_guard(root, "git", rows[-1], work) == "error:3"


@pytest.mark.parametrize(
    ("body", "change", "expected"),
    [
        pytest.param(
            """case "$input" in *'git status'*) exit 0 ;; esac
case "$input" in *'reset --hard'*) exit 2 ;; esac
exit 2
""",
            DROP_RESET,
            ["SURVIVOR drop-reset: row reset got block"],
            id="default-refusal",
        ),
        pytest.param(
            HOOKS["git"],
            mutant("open", "read -r -d '' input", "exit 0", "reset"),
            [
                "OVERBROAD open: frees canary-git-bash",
                "OVERBROAD open: frees canary-git-ps",
            ],
            id="overbroad",
        ),
        pytest.param(
            HOOKS["git"],
            mutant(
                "crash",
                "*'reset --hard'*) exit 2",
                "*'reset --hard'*) exit 1",
                "reset",
            ),
            ["SURVIVOR crash: row reset got error:1"],
            id="error-verdict",
        ),
        pytest.param(
            GIT_RULES + "exit 2\n",
            DROP_RESET,
            [
                "baseline failed in scratch copy: control-allow git: "
                "want allow, got block"
            ],
            id="baseline",
        ),
    ],
)
def test_mutate_verdicts(
    root: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    body: str,
    change: str,
    expected: list[str],
) -> None:
    monkeypatch.setattr(gc, "_has_powershell", lambda: True)
    write_hook(root, "git", body)
    rows = corpus(tmp_path, RESET)
    assert gc.mutate(root, rows, *mutants(tmp_path, change)) == expected


@pytest.mark.parametrize("ci", ["", "1"])
def test_without_powershell_rows_are_skipped_and_fail_only_under_ci(
    root: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    ci: str,
) -> None:
    which = gc.shutil.which
    monkeypatch.setattr(
        gc.shutil,
        "which",
        lambda name: None if name in ("pwsh", "powershell") else which(name),
    )
    monkeypatch.setenv("CI", ci)
    rows = corpus(tmp_path, RESET, line("ps-only", "git reset --hard", tool="PowerShell"))
    table = mutants(tmp_path, DROP_RESET, mutant("ps", "exit 0", "", "ps-only"))

    replayed = gc.replay(root, rows[-2:], tmp_path / "work")
    assert replayed == (["FAIL 1 PowerShell row(s) skipped with CI set"] if ci else [])
    assert "SKIP 1 PowerShell row(s)" in capsys.readouterr().out

    mutated = gc.mutate(root, rows, *table)
    assert mutated == (["FAIL 5 PowerShell row(s) skipped with CI set"] if ci else [])
    assert "SKIP ps\n" in capsys.readouterr().out


def test_main_exit_status(
    root: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    monkeypatch.setattr(gc, "ROOT", root)
    monkeypatch.setattr(gc, "_has_powershell", lambda: True)
    (root / "tests/fixtures").mkdir(parents=True)
    first, second = (root / name for name in gc.CORPUS)

    def write(*extra: str, table: str = DROP_RESET) -> None:
        first.write_text("\n".join([*CANARY_LINES, RESET]) + "\n", "utf-8")
        second.write_text("\n".join(["# rows", *extra]) + "\n", "utf-8")
        (root / gc.MUTATIONS).write_text(table + "\n", "utf-8")

    write(RESET)
    assert gc.main(["replay"]) == 1
    assert f"{second.name}:2: duplicate id reset" in capsys.readouterr().out

    write()
    assert gc.main(["replay"]) == 0
    assert gc.main(["mutate"]) == 0

    write(line("clean", "git clean -fdx", cli="block"))
    assert gc.main(["replay"]) == 1
    assert "FAIL clean cli: want block, got allow" in capsys.readouterr().out

    write(table=mutant("noop", "*'reset --hard'*", "*'reset --hard'*", "reset"))
    assert gc.main(["mutate"]) == 1
    assert "SURVIVOR noop: row reset got block" in capsys.readouterr().out

    assert gc.main(["nothing"]) == 2
    assert gc.main(["replay", "3/2"]) == 2


def test_mutate_part_runs_only_its_mutants(root: Path, tmp_path: Path) -> None:
    survivor = mutant("noop", "*'clean -f'*", "*'clean  -f'*", "clean")
    rows = corpus(tmp_path, RESET, CLEAN)
    table = mutants(tmp_path, DROP_RESET, survivor)
    assert gc.mutate(root, rows, *table, (1, 2)) == []
    assert gc.mutate(root, rows, *table, (2, 2)) == [
        "SURVIVOR noop: row clean got block"
    ]


@pytest.mark.parametrize("command", ["replay", "mutate"])
def test_shell_tests_run_every_part_once(command: str) -> None:
    hooks = Path(__file__).resolve().parents[1] / "hooks"
    parts = sorted(
        (int(index), int(count))
        for path in hooks.glob("test-guard-*.sh")
        for index, count in re.findall(
            rf"guard_corpus\.py {command} (\d+)/(\d+)$", path.read_text("utf-8"), re.M
        )
    )
    assert parts
    assert parts == [(index, len(parts)) for index in range(1, len(parts) + 1)]
    items = list(range(101))
    taken = [item for part in parts for item in gc.take_part(items, part)]
    assert sorted(taken) == items
