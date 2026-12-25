"""Member typing and payload-shape rules of restore-workspace.py, on made-up records."""

from __future__ import annotations

import importlib.util
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / ".claude/scripts/restore-workspace.py"


@pytest.fixture(name="restore", scope="module")
def restore_module():
    spec = importlib.util.spec_from_file_location("restore_members_under_test", SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


@pytest.fixture(name="listed")
def listed_fixture(restore, monkeypatch):
    """Parse a 7-Zip listing that holds one member with the given fields."""

    def listed(*fields: str) -> str:
        listing = "\n".join(["Path = a.7z", "", "-" * 10, "Path = item", *fields, ""])
        monkeypatch.setattr(restore, "seven_zip_binary", lambda: "7z")
        monkeypatch.setattr(
            restore,
            "subprocess",
            SimpleNamespace(
                run=lambda command, **_: subprocess.CompletedProcess(command, 0, listing, ""),
                TimeoutExpired=subprocess.TimeoutExpired,
            ),
        )
        (member,) = restore.seven_zip_members(Path("a.7z"))
        return member["type"]

    return listed


@pytest.mark.parametrize(
    ("attributes", "kind"),
    [
        ("A", "file"),
        ("RA", "file"),
        ("HA", "file"),
        ("HSA", "file"),
        ("R", "file"),
        ("N", "file"),
        ("AP", "file"),
        ("....A", "file"),
        ("A -rw-r--r--", "file"),
        ("A_ -rw-r--r--", "file"),
        ("R -rwsr-xr-t", "file"),
        (" -rw-r--r--", "file"),
        ("A 81A40000", "file"),
        (" 00080000", "file"),
        ("R 00080000", "file"),
        ("RV 01A40000 0rw-r--r--", "file"),
        ("D", "directory"),
        ("HD", "directory"),
        ("RD", "directory"),
        ("D....", "directory"),
        ("D_ drwxr-xr-x", "directory"),
        (" drwxr-xr-x", "directory"),
        ("D 41ED0000", "directory"),
    ],
)
def test_attribute_shape_is_typed(listed, attributes, kind):
    assert listed(f"Attributes = {attributes}") == kind


@pytest.mark.parametrize(
    "attributes",
    [
        "L",
        "AL",
        "RAL",
        "DL",
        "A lrwxrwxrwx",
        " lrwxrwxrwx",
        " lrwsrwsrwt",
        "R lrwxrwxrwx",
        "A lrwxrwxrwx 00010000",
        # 7-Zip 26.06 prints attribute value 0xA1FF0000 like this and extracts a symlink.
        "vXPUMB 81A40000",
        "AvXPUMB 81A40000",
        "R A1FF0000",
        " A1FF0000",
    ],
)
def test_link_attributes_are_refused_as_a_link(restore, listed, attributes):
    with pytest.raises(restore.RestoreError, match="link member is not allowed"):
        listed(f"Attributes = {attributes}")


def test_link_key_is_refused_as_a_link(restore, listed):
    with pytest.raises(restore.RestoreError, match="link member is not allowed"):
        listed("Folder = -", "Attributes = A", "Symbolic Link = target")


def test_link_letter_wins_over_the_folder_key(restore, listed):
    with pytest.raises(restore.RestoreError, match="link member is not allowed"):
        listed("Folder = +", "Attributes = DL")


@pytest.mark.parametrize(
    "attributes",
    [
        "A brw-rw----",
        " crw-rw----",
        " srwxrwxrwx",
        "R prw-rw----",
        "A srw-rw----",
        "D brw-rw----",
        "R 3rw-r--r--",
        "R Frw-r--r--",
        "R 61B00000",
        "Rd",
        "R ????",
        "????",
    ],
)
def test_special_or_unknown_type_is_refused(restore, listed, attributes):
    with pytest.raises(restore.RestoreError, match="not a regular file"):
        listed(f"Attributes = {attributes}")


@pytest.mark.parametrize("fields", [(), ("Attributes = ",), ("Attributes =  ",)])
def test_member_without_any_type_evidence_is_refused(restore, listed, fields):
    with pytest.raises(restore.RestoreError, match="cannot prove member type"):
        listed(*fields)


@pytest.mark.parametrize(("folder", "kind"), [("-", "file"), ("+", "directory")])
def test_folder_key_is_enough_without_attributes(listed, folder, kind):
    assert listed(f"Folder = {folder}") == kind
    assert listed(f"Folder = {folder}", "Attributes = ") == kind


def test_listing_asks_for_utf8_when_only_7zz_exists(restore, monkeypatch):
    commands: list[list[str]] = []

    def run(command, **_):
        commands.append(command)
        listing = "-" * 10 + "\nPath = item\nAttributes = A\n"
        return subprocess.CompletedProcess(command, 0, listing, "")

    monkeypatch.setattr(
        restore,
        "shutil",
        SimpleNamespace(which=lambda name: "/bin/7zz" if name == "7zz" else None),
    )
    monkeypatch.setattr(
        restore,
        "subprocess",
        SimpleNamespace(run=run, TimeoutExpired=subprocess.TimeoutExpired),
    )
    restore.seven_zip_members(Path("a.7z"))
    assert commands == [["/bin/7zz", "l", "-slt", "-sccUTF-8", "a.7z"]]


def files(*paths: str) -> list[dict[str, object]]:
    return [{"archive_path": path, "type": "file", "size": 1} for path in paths]


MIXED = files("workspace/context.md", "kb/a.md")


def test_mixed_payload_is_refused_by_default(restore):
    with pytest.raises(restore.RestoreError, match="mixes flat payload"):
        restore.validated_members(MIXED)


def test_mixed_payload_is_flat_when_the_caller_says_so(restore):
    shape, members = restore.validated_members(MIXED, mixed_is_flat=True)
    assert shape == "flat"
    assert [item["path"] for item in members] == ["kb/a.md", "workspace/context.md"]


def test_wrapped_only_payload_stays_wrapped_when_mixed_is_flat(restore):
    shape, members = restore.validated_members(
        files("workspace/context.md"), mixed_is_flat=True
    )
    assert shape == "wrapped"
    assert [item["path"] for item in members] == ["context.md"]


def test_mixed_is_flat_keeps_the_path_checks(restore):
    with pytest.raises(restore.RestoreError, match="parent traversal"):
        restore.validated_members([*MIXED, *files("../escape")], mixed_is_flat=True)


@pytest.mark.parametrize(
    ("name", "is_backup"),
    [
        ("nase-backup-20261224-010203.zip", True),
        ("mixed.zip", False),
        ("nase-backup-20261224-010203.7z", False),
        ("nase-backup-20261224.zip", False),
        ("old-nase-backup-20261224-010203.zip", False),
        ("nase-backup-20261224-010203.zip.zip", False),
    ],
)
def test_only_the_hooks_archive_names_count_as_a_backup(restore, name, is_backup):
    assert bool(restore.BACKUP_NAME_RE.match(name)) is is_backup


def read_only_tree(folder: Path) -> None:
    folder.mkdir()
    (folder / "read-only.md").write_text("x", encoding="utf-8")
    (folder / "read-only.md").chmod(0o444)


def test_failed_extraction_with_a_read_only_file_reports_the_cause(
    restore, monkeypatch, tmp_path
):
    root = tmp_path / "repo"
    root.mkdir()

    def extract(_archive, extraction):
        read_only_tree(extraction / "kb")

    monkeypatch.setattr(restore, "extract_seven_zip", extract)
    manifest = {"payload_shape": "flat", "members": [{"path": "other.md", "type": "file"}]}
    with pytest.raises(restore.RestoreError, match="does not match inspected"):
        restore.extract_candidate(root, Path("a.7z"), manifest, "t1")
    assert list(tmp_path.iterdir()) == [root]


def test_recover_discards_a_candidate_with_a_read_only_file(restore, tmp_path):
    candidate = tmp_path / "candidate"
    read_only_tree(candidate)
    journal = {"candidate_inventory_hash": restore.inventory(candidate)["inventory_hash"]}
    restore.write_journal(tmp_path, journal)
    result = restore.discard_prepared(tmp_path, journal, {"candidate": candidate})
    assert result["status"] == "rolled_back"
    assert not candidate.exists()
