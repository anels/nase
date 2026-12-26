"""Security-substantive doctrine rules, tested against real behavior.

This suite replaces the security half of the retired
``tests/check-skill-doctrine.sh``. The grep-over-docs wording rules from that
script migrated to ``.claude/docs/skill-authoring-contract.md`` and are
enforced in PR review; what remains here asserts behavior or structure that a
reviewer cannot be trusted to re-derive by eye:

- D2: ``init.md`` covers every ``workspace/kb`` stub-write target with mkdir.
- D4: ``session-start.sh`` delivers the configured language, and
  ``settings.json`` registers it for every SessionStart source.
- D6: ``restore-workspace.py`` hardening (traversal, symlink, collision,
  ceilings, journal namespace) holds at the unit level.
- D7/D8: ``kb-teamshare.md`` keeps its import path / frontmatter hardening
  rules. The import flow is agent-executed (no script to drive), so these are
  content assertions on the procedure document itself.
- D17/D18: command frontmatter stays bounded, schema-valid, and ASCII.
"""

from __future__ import annotations

import importlib.util
import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unicodedata
import zipfile
from pathlib import Path

import pytest
from conftest import REPO_ROOT
from frontmatter import unquote

RESTORE_SCRIPT = REPO_ROOT / ".claude" / "scripts" / "restore-workspace.py"
INIT_MD = REPO_ROOT / ".claude" / "commands" / "nase" / "init.md"
KB_TEAMSHARE_MD = REPO_ROOT / ".claude" / "commands" / "nase" / "kb-teamshare.md"
SETTINGS_JSON = REPO_ROOT / ".claude" / "settings.json"
COMMAND_DIR = REPO_ROOT / ".claude" / "commands" / "nase"
SESSION_START = REPO_ROOT / ".claude" / "hooks" / "session-start.sh"


def _load_restore_module():
    spec = importlib.util.spec_from_file_location(
        "restore_workspace", RESTORE_SCRIPT
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# --------------------------------------------------------------------------
# D2: init.md creates every workspace directory its writes depend on
# --------------------------------------------------------------------------

WORKSPACE_REF_RE = re.compile(r"`(workspace/[\w./@-]+)`")
MKDIR_RE = re.compile(r"^\s*mkdir -p\b")
TOKEN_RE = re.compile(r"[\w./{}$-]+")


def workspace_dirs_needing_creation(text: str) -> set[str]:
    """Ancestor directories of every workspace path init.md references."""
    dirs: set[str] = set()
    for line in text.splitlines():
        if MKDIR_RE.match(line):
            continue
        for match in WORKSPACE_REF_RE.finditer(line):
            parts = match.group(1).rstrip("/").split("/")
            if "." in parts[-1]:
                parts = parts[:-1]  # a file reference needs its parents only
            for i in range(1, len(parts) + 1):
                dirs.add("/".join(parts[:i]))
    return dirs


def mkdir_tokens(text: str) -> list[str]:
    tokens: list[str] = []
    for line in text.splitlines():
        if not MKDIR_RE.match(line):
            continue
        tokens.extend(t for t in TOKEN_RE.findall(line) if "/" in t)
    return tokens


def uncovered_workspace_dirs(text: str) -> list[str]:
    tokens = mkdir_tokens(text)
    return [
        needed
        for needed in sorted(workspace_dirs_needing_creation(text))
        if not any(t == needed or t.startswith(needed + "/") for t in tokens)
    ]


def test_init_md_creates_every_workspace_dir_its_writes_depend_on():
    text = INIT_MD.read_text(encoding="utf-8")
    assert mkdir_tokens(text), "init.md lost its mkdir -p skeleton step"
    assert workspace_dirs_needing_creation(text), (
        "init.md lost its workspace references; the gate cannot bind"
    )
    assert uncovered_workspace_dirs(text) == []


def test_stub_checker_detects_a_missing_subdir():
    covered = "mkdir -p workspace/kb/general\n"
    missing = "write the stub to `workspace/kb/other/notes.md`\n"
    assert uncovered_workspace_dirs(covered + missing) == ["workspace/kb/other"]


def test_stub_checker_ignores_ancestor_coverage():
    covered = "mkdir -p workspace/kb/other\n"
    missing = "write the stub to `workspace/kb/other/notes.md`\n"
    assert uncovered_workspace_dirs(covered + missing) == []


# --------------------------------------------------------------------------
# D4: session start delivers the configured language
# --------------------------------------------------------------------------

def test_session_start_emits_configured_language():
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "workspace").mkdir()
        (root / "workspace" / "config.md").write_text(
            "## Language\n- conversation: d4-chat\n- output: d4-artifact\n",
            encoding="utf-8",
        )
        env = dict(os.environ, NASE_ROOT=str(root))
        result = subprocess.run(
            # A bare "bash" on Windows can resolve to the WSL launcher.
            [shutil.which("bash") or "bash", SESSION_START.as_posix()],
            check=False,
            cwd=REPO_ROOT,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=60,
        )
        assert result.returncode == 0, result.stderr
        assert (
            "[language] conversation: d4-chat; "
            "output: d4-artifact; code identifiers: English."
        ) in result.stdout


def test_session_start_is_registered_for_every_sessionstart_source():
    groups = json.loads(SETTINGS_JSON.read_text(encoding="utf-8"))["hooks"][
        "SessionStart"
    ]
    registered = any(
        group.get("matcher", "") in ("", "*")
        and any(
            "session-start.sh" in hook.get("command", "")
            for hook in group.get("hooks", [])
        )
        for group in groups
    )
    assert registered, (
        "session-start.sh needs a matcher-free SessionStart registration so "
        "it re-fires after resume, clear, and compaction"
    )


# --------------------------------------------------------------------------
# D6: restore-workspace.py hardening
# --------------------------------------------------------------------------

@pytest.fixture(name="restore")
def restore_module():
    return _load_restore_module()


def test_normalize_member_rejects_escape_paths(restore):
    for raw in (
        "",
        "\x00",
        "/etc/passwd",
        "\\\\server\\share",
        "C:\\Windows",
        "../escape",
        "a/../../escape",
        "./",
    ):
        with pytest.raises(restore.RestoreError):
            restore.normalize_member(raw)


def test_normalize_member_normalizes_safe_shapes(restore):
    assert restore.normalize_member("a\\b.md") == "a/b.md"
    assert restore.normalize_member("./a/./b.md") == "a/b.md"
    nfd = "cafe\u0301.md"
    assert restore.normalize_member(nfd) == unicodedata.normalize("NFC", nfd)


def _record(name: str, kind: str = "file") -> dict:
    return {"archive_path": name, "type": kind, "size": 1, "mode": None}


def test_validated_members_rejects_mixed_shape(restore):
    records = [_record("workspace/kb/general/a.md"), _record("stray.md")]
    with pytest.raises(restore.RestoreError, match="mixes flat payload"):
        restore.validated_members(records)


def test_validated_members_rejects_duplicate_and_collision(restore):
    with pytest.raises(restore.RestoreError, match="duplicate normalized"):
        restore.validated_members([_record("a//b.md"), _record("a/b.md")])
    with pytest.raises(restore.RestoreError, match="Unicode/case collision"):
        restore.validated_members([_record("File.md"), _record("file.md")])


def test_validated_members_flags_nfc_folding_as_duplicate(restore):
    # normalize_member folds NFD input to NFC, so a decomposed duplicate is
    # caught as an exact duplicate rather than a case collision.
    with pytest.raises(restore.RestoreError, match="duplicate normalized"):
        restore.validated_members(
            [_record("caf\u00e9.md"), _record("cafe\u0301.md")]
        )


def test_validated_members_rejects_empty_payload(restore):
    with pytest.raises(restore.RestoreError, match="payload is empty"):
        restore.validated_members([_record("workspace", kind="directory")])


def test_zip_members_rejects_symlink_member(restore, tmp_path):
    archive_path = tmp_path / "link.zip"
    with zipfile.ZipFile(archive_path, "w") as archive:
        info = zipfile.ZipInfo("link.md")
        info.create_system = 3
        info.external_attr = (stat.S_IFLNK | 0o777) << 16
        archive.writestr(info, "target")
    with pytest.raises(
        restore.RestoreError, match="not a regular file or directory"
    ):
        restore.zip_members(archive_path)


def test_extraction_ceiling_error(restore):
    assert restore.extraction_ceiling_error(0, 0) is None
    assert restore.extraction_ceiling_error(
        restore.MAX_RESTORE_UNCOMPRESSED_BYTES + 1, 0
    )
    assert restore.extraction_ceiling_error(
        0, restore.MAX_RESTORE_MEMBERS + 2
    )


TXID = "12345678123456781234567812345678"
TIMESTAMP = "20261204T100000"


def _journal(root: Path, txid: str = TXID) -> dict:
    candidate = root.parent / f".{root.name}-restore-candidate-{txid}"
    return {
        "transaction_id": txid,
        "had_old_content": False,
        "candidate": str(candidate),
    }


def test_journal_paths_reject_escapes_and_symlinks(restore, tmp_path):
    root = tmp_path / "workspace"
    root.mkdir()
    bad = dict(_journal(root), candidate=str(tmp_path / "elsewhere"))
    with pytest.raises(restore.RestoreError, match="transaction namespace"):
        restore.validate_journal_paths(root, bad)

    (root.parent / f".{root.name}-restore-candidate-{TXID}").symlink_to(
        tmp_path / "victim"
    )
    with pytest.raises(restore.RestoreError, match="candidate cannot be"):
        restore.validate_journal_paths(root, _journal(root))

    with pytest.raises(restore.RestoreError, match="canonical UUID"):
        restore.validate_journal_paths(root, {"transaction_id": "not-a-uuid"})


def test_journal_paths_reject_symlinked_snapshot_dir(restore, tmp_path):
    root = tmp_path / "workspace"
    root.mkdir()
    snapshot_dir = tmp_path / f"workspace-pre-restore-{TIMESTAMP}-{TXID}"
    snapshot_dir.symlink_to(tmp_path / "victim")
    journal = dict(
        _journal(root),
        had_old_content=True,
        snapshot_timestamp=TIMESTAMP,
        snapshot_dir=str(snapshot_dir),
        snapshot_workspace=str(snapshot_dir / "workspace"),
    )
    with pytest.raises(restore.RestoreError, match="snapshot directory"):
        restore.validate_journal_paths(root, journal)


# --------------------------------------------------------------------------
# D7/D8: kb-teamshare import hardening rules stay in the procedure document
# --------------------------------------------------------------------------

def _import_section(text: str) -> str:
    parts = re.split(r"^## ", text, flags=re.M)
    for part in parts:
        if part.startswith("Import mode"):
            return part
    raise AssertionError("kb-teamshare.md lost its '## Import mode' section")


@pytest.mark.parametrize(
    "needle",
    [
        "Import Path Hardening",
        "canonical path is inside",
        "Skip symlinks entirely",
        "Never use an imported path string directly as a write target",
        "Skipped (unsafe path)",
        "YAML double-quoted strings",
        "Strip control characters",
        "Never copy imported frontmatter blocks wholesale",
    ],
)
def test_kb_teamshare_import_hardening_rules_present(needle):
    text = KB_TEAMSHARE_MD.read_text(encoding="utf-8")
    assert needle in _import_section(text), (
        f"kb-teamshare.md import hardening lost: {needle!r}"
    )


# --------------------------------------------------------------------------
# D17/D18: command frontmatter stays bounded, schema-valid, and ASCII
# --------------------------------------------------------------------------

ALLOWED_KEYS = {
    "name",
    "description",
    "argument-hint",
    "when_to_use",
    "category",
    "order",
    "model",
    "effort",
    "context",
    "agent",
    "disable-model-invocation",
}


BLOCK_SCALAR_RE = re.compile(r"^[|>][0-9+-]{0,2}$")


def lint_frontmatter(text: str) -> list[str]:
    """Port of the D17/D18 checks; returns human-readable findings."""
    match = re.match(r"^---\n(.*?)\n---\n", text, re.S)
    if not match:
        return ["missing frontmatter"]
    fields: list[tuple[str, str]] = []
    findings: list[str] = []
    lines = match.group(1).splitlines()
    index = 0
    while index < len(lines):
        raw = lines[index]
        index += 1
        if not raw.strip() or raw.startswith((" ", "#")):
            continue
        if ":" not in raw:
            findings.append(f"malformed frontmatter line {raw!r}")
            continue
        key, value = raw.split(":", 1)
        key = key.strip()
        value = value.strip()
        if BLOCK_SCALAR_RE.match(value):
            # a block scalar hides the value in the indented lines that follow
            block: list[str] = []
            while index < len(lines) and (
                lines[index].startswith((" ", "\t")) or not lines[index].strip()
            ):
                block.append(lines[index].strip() if lines[index].strip() else "")
                index += 1
            joiner = "\n" if value.startswith("|") else " "
            value = joiner.join(part for part in block).strip()
        else:
            value = unquote(value, json_double=True)
        fields.append((key, value))
        if key not in ALLOWED_KEYS:
            findings.append(f"unsupported frontmatter key {key!r}")
    mapping = dict(fields)
    if not mapping.get("argument-hint"):
        findings.append("missing argument-hint")
    when_to_use = mapping.get("when_to_use") or mapping.get("description", "")
    if not when_to_use:
        findings.append("missing when_to_use fallback")
    if len(mapping.get("argument-hint", "")) > 80:
        findings.append("argument-hint length > 80")
    if len(when_to_use) > 360:
        findings.append("when_to_use length > 360")
    if re.search(r"[\u3040-\u30ff\u3400-\u9fff]", when_to_use):
        findings.append("description contains CJK text")
    return findings


def test_every_command_frontmatter_is_bounded_and_ascii():
    offenders = []
    commands = sorted(COMMAND_DIR.glob("*.md"))
    assert commands
    for path in commands:
        findings = lint_frontmatter(path.read_text(encoding="utf-8"))
        if findings:
            offenders.append(f"{path.name}: {'; '.join(findings)}")
    assert offenders == []


def test_frontmatter_linter_catches_drift():
    base = "---\nname: x\nargument-hint: h\ndescription: d\n---\nbody\n"
    assert lint_frontmatter(base) == []
    assert any("unsupported" in f for f in lint_frontmatter(
        base.replace("argument-hint: h", "pattern: x")
    ))
    assert any("CJK" in f for f in lint_frontmatter(
        base.replace("description: d", "description: 摘要")
    ))
    assert any("argument-hint" in f for f in lint_frontmatter(
        base.replace("argument-hint: h\n", "")
    ))
    assert lint_frontmatter("no frontmatter here") == ["missing frontmatter"]
    # block scalars: the folded/literal value is what gets bounded and ASCII-checked
    long_block = "argument-hint: >-\n    " + "w" * 90 + "\n"
    assert any("argument-hint length" in f for f in lint_frontmatter(
        base.replace("argument-hint: h\n", long_block)
    ))
    assert any("CJK" in f for f in lint_frontmatter(
        base.replace("description: d", "description: |\n    摘要")
    ))
    block_base = "argument-hint: |\n    h\n"
    assert lint_frontmatter(base.replace("argument-hint: h\n", block_base)) == []
