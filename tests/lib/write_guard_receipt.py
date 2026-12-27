"""Receipt cases for workspace-write-guard.py, called in one process by
tests/scripts/test-write-guard-receipt.sh. A Python start per case takes minutes on Windows.
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / ".claude" / "scripts"))

from nase_script import load_script  # noqa: E402 - needs the path set above

guard = load_script(
    "workspace_write_guard", REPO / ".claude/scripts/workspace-write-guard.py"
)

TARGET = "workspace/efforts/demo.md"
MOVED = "workspace/efforts/done/demo.md"
RECEIPT = "workspace/tmp/receipt-test-demo.json"
OLD = "keep\nold\n"
NEW = "keep\nnew\n"
APPLY_OPTIONS = (
    "--target",
    "--staged",
    "--expected-mtime-ns",
    "--expected-sha256",
    "--expected-staged-sha256",
)
PLAIN_STAGE_FIELDS = {
    "mode",
    "target_path",
    "target_abs",
    "staged",
    "staged_abs",
    "staged_sha256",
    "target",
    "diff_command",
}


class Box:
    """One temporary workspace with a target and a proposal."""

    def __init__(self, root: Path) -> None:
        self.root = root
        for folder in ("efforts", "tmp", "kb/projects"):
            (root / "workspace" / folder).mkdir(parents=True)
        self.write(TARGET, OLD)
        self.write("proposal.md", NEW)
        self.out: list[str] = []
        self.err = ""

    def path(self, rel: str) -> Path:
        return self.root / rel

    def write(self, rel: str, text: str) -> None:
        self.path(rel).parent.mkdir(parents=True, exist_ok=True)
        self.path(rel).write_text(text, encoding="utf-8", newline="\n")

    def read(self, rel: str) -> str:
        return self.path(rel).read_text(encoding="utf-8")

    def run(self, command: str, *args: str) -> int:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                code = guard.main([command, "--root", str(self.root), *args])
            except SystemExit as exc:
                code = int(exc.code or 0)
        self.out = out.getvalue().splitlines()
        self.err = err.getvalue()
        return code

    def stage(
        self, *args: str, target: str = TARGET, content: str = "proposal.md"
    ) -> int:
        return self.run(
            "stage",
            "--target",
            target,
            "--content-file",
            content,
            "--skill",
            "test",
            *args,
        )

    def preview(self, **kwargs: str) -> int:
        return self.stage("--receipt", RECEIPT, "--show-diff", **kwargs)

    def apply(self, *args: str, receipt: str = RECEIPT) -> int:
        return self.run("apply", "--receipt", receipt, *args)

    def staged(self) -> Path:
        line = next(line for line in self.out if line.startswith("staged: "))
        return self.path(line.removeprefix("staged: "))

    def staged_files(self) -> list[Path]:
        return list(self.path("workspace/tmp").glob("staged-*"))


def round_trip(box: Box) -> None:
    assert box.preview() == 0, box.err
    assert box.out[0] == f"receipt: {RECEIPT}", box.out
    assert box.staged().is_file()
    assert "-old" in box.out and "+new" in box.out, box.out
    assert json.loads(box.read(RECEIPT))["previewed"] is True
    assert box.read(TARGET) == OLD
    assert box.apply() == 0, box.err
    assert box.read(TARGET) == NEW
    assert not box.path(RECEIPT).exists()
    assert box.apply() == 2
    assert "receipt does not exist" in box.err, box.err


def preview_without_final_newline(box: Box) -> None:
    box.write(TARGET, "old")
    box.write("proposal.md", "new")
    assert box.preview() == 0, box.err
    marker = "\\ No newline at end of file"
    assert box.out[-4:] == ["-old", marker, "+new", marker], box.out


def new_target(box: Box) -> None:
    box.path(TARGET).unlink()
    text = "".join(f"line {number}\n" for number in range(1, 61))
    box.write("proposal.md", text)
    assert box.preview() == 0, box.err
    assert f"new file: {TARGET} (60 lines)" in box.out, box.out
    assert "line 40" in box.out and "line 41" not in box.out, box.out
    assert box.apply() == 0, box.err
    assert box.read(TARGET) == text


def bad_receipt_paths(box: Box) -> None:
    for bad in (
        "workspace/receipt-a.json",
        "workspace/tmp/sub/receipt-a.json",
        "workspace/tmp/other.json",
        "workspace/tmp/receipt-a.txt",
        "workspace/efforts/receipt-a.json",
    ):
        box.write(bad, "mine")
        assert box.stage("--receipt", bad, "--show-diff") == 2, bad
        assert box.apply(receipt=bad) == 2, bad
        assert "receipt must be" in box.err, (bad, box.err)
        assert box.read(bad) == "mine", bad
    assert box.staged_files() == []


def receipt_is_a_directory(box: Box) -> None:
    box.path(RECEIPT).mkdir()
    assert box.preview() == 2
    assert box.path(RECEIPT).is_dir()


def receipt_is_a_symlink(box: Box) -> None:
    box.write("outside.json", "mine")
    try:
        os.symlink(box.path("outside.json"), box.path(RECEIPT))
    except OSError:
        print("SKIP  receipt_is_a_symlink: this host cannot create a symlink")
        return
    assert box.preview() == 2
    assert box.apply() == 2
    assert "receipt must be" in box.err, box.err
    assert box.path(RECEIPT).is_symlink()
    assert box.read("outside.json") == "mine"


def receipt_is_the_content_file(box: Box) -> None:
    box.write(RECEIPT, NEW)
    assert box.preview(content=RECEIPT) == 2
    assert box.read(RECEIPT) == NEW


def show_diff_needs_a_receipt(box: Box) -> None:
    assert box.stage("--show-diff") == 2
    assert box.staged_files() == []


def no_preview(box: Box) -> None:
    assert box.stage("--receipt", RECEIPT) == 0, box.err
    assert len(box.out) == 2, box.out
    for command in (("apply",), ("apply-move", "--destination", MOVED)):
        assert box.run(*command, "--receipt", RECEIPT) == 2
        assert box.err == "receipt has no preview; run stage with --show-diff\n", (
            box.err
        )
    assert box.read(TARGET) == OLD
    assert box.path(RECEIPT).is_file()


def receipt_plus_old_options(box: Box) -> None:
    assert box.preview() == 0, box.err
    for option in APPLY_OPTIONS:
        assert box.apply(option, "x") == 2, option
        assert option in box.err, (option, box.err)
    assert box.read(TARGET) == OLD


def old_options_are_all_needed(box: Box) -> None:
    for left_out in APPLY_OPTIONS:
        given = [
            part
            for option in APPLY_OPTIONS
            if option != left_out
            for part in (option, "x")
        ]
        assert box.run("apply", *given) == 2, left_out
        assert left_out in box.err, (left_out, box.err)


def broken_receipts(box: Box) -> None:
    assert box.preview() == 0, box.err
    good = box.read(RECEIPT)
    for text in ('{"previewed": tr', "[]", '{"previewed": "yes"}'):
        box.write(RECEIPT, text)
        assert box.apply() == 2, text
    for field in (
        "previewed",
        "target_path",
        "staged",
        "staged_sha256",
        "target",
        "target.mtime_ns",
        "target.sha256",
    ):
        data = json.loads(good)
        holder = data
        *parents, last = field.split(".")
        for parent in parents:
            holder = holder[parent]
        del holder[last]
        box.write(RECEIPT, json.dumps(data))
        assert box.apply() == 2, field
    assert box.read(TARGET) == OLD


def drift(box: Box) -> None:
    assert box.preview() == 0, box.err
    staged = box.staged()
    box.write(TARGET, "someone else\n")
    assert box.apply() == 3, box.err
    assert box.read(TARGET) == "someone else\n"
    assert staged.is_file() and box.path(RECEIPT).is_file()


def changed_staged_file(box: Box) -> None:
    assert box.preview() == 0, box.err
    box.staged().write_text("swapped\n", encoding="utf-8")
    assert box.apply() == 3, box.err
    assert box.read(TARGET) == OLD


def failed_second_stage(box: Box) -> None:
    kb = "workspace/kb/projects/demo.md"
    box.write(kb, "# Demo\n")
    box.write("proposal.md", "# Demo\n\nMore.\n")
    assert box.preview(target=kb) == 0, box.err
    assert box.path(RECEIPT).is_file()
    box.write("proposal.md", "# Demo\n\n<!-- open\n")
    assert box.preview(target=kb) == 6, box.err
    assert not box.path(RECEIPT).exists()
    assert box.apply() == 2
    assert box.read(kb) == "# Demo\n"


def failed_second_stage_outside_root(box: Box) -> None:
    assert box.preview() == 0, box.err
    with tempfile.NamedTemporaryFile() as outside:
        assert box.preview(content=outside.name) == 2
    assert "outside workspace root" in box.err, box.err
    assert not box.path(RECEIPT).exists()
    assert box.apply() == 2
    assert box.read(TARGET) == OLD


def apply_move(box: Box) -> None:
    assert box.preview() == 0, box.err
    assert box.run("apply-move", "--receipt", RECEIPT, "--destination", MOVED) == 0, (
        box.err
    )
    assert not box.path(TARGET).exists()
    assert box.read(MOVED) == NEW
    assert not box.path(RECEIPT).exists()


def failed_apply_move(box: Box) -> None:
    box.write(MOVED, "taken\n")
    assert box.preview() == 0, box.err
    assert box.run("apply-move", "--receipt", RECEIPT, "--destination", MOVED) == 4, (
        box.err
    )
    assert box.read(TARGET) == OLD and box.read(MOVED) == "taken\n"
    assert box.path(RECEIPT).is_file()


def plain_stage_is_unchanged(box: Box) -> None:
    assert box.stage() == 0, box.err
    assert set(json.loads("\n".join(box.out))) == PLAIN_STAGE_FIELDS


CASES: tuple[Callable[[Box], None], ...] = (
    round_trip,
    preview_without_final_newline,
    new_target,
    bad_receipt_paths,
    receipt_is_a_directory,
    receipt_is_a_symlink,
    receipt_is_the_content_file,
    show_diff_needs_a_receipt,
    no_preview,
    receipt_plus_old_options,
    old_options_are_all_needed,
    broken_receipts,
    drift,
    changed_staged_file,
    failed_second_stage,
    failed_second_stage_outside_root,
    apply_move,
    failed_apply_move,
    plain_stage_is_unchanged,
)


def main() -> int:
    failures = 0
    for case in CASES:
        with tempfile.TemporaryDirectory() as folder:
            try:
                case(Box(Path(folder).resolve()))
            except AssertionError as exc:
                failures += 1
                line = (
                    exc.__traceback__.tb_next.tb_lineno
                    if exc.__traceback__.tb_next
                    else 0
                )
                print(f"FAIL  {case.__name__} (line {line}): {exc}", file=sys.stderr)
            else:
                print(f"PASS  {case.__name__}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
