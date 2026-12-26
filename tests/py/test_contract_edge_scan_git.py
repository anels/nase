"""contract-edge-scan reaches git through nase_git, so a timeout is a GitTimeout.

scan_repo must report the repository as skipped. An uncaught GitTimeout would abort
the whole scan, and one slow checkout would hide every other repository's result.
"""

import importlib.util
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "contract_edge_scan", ROOT / ".claude/scripts/contract-edge-scan.py"
)
edge_scan = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules["contract_edge_scan"] = edge_scan
SPEC.loader.exec_module(edge_scan)


def test_git_timeout_marks_the_repo_skipped(monkeypatch, tmp_path):
    def slow_git(*args, **kwargs):
        # The scan's repository is the one passed, never the ambient checkout.
        assert kwargs["repo"] == tmp_path
        assert kwargs["text"] is True
        assert kwargs["timeout"] == 3
        raise edge_scan.nase_git.GitTimeout(["git", *args], kwargs["timeout"])

    monkeypatch.setattr(edge_scan.nase_git, "run", slow_git)
    info, hits = edge_scan.scan_repo({"repo": "r", "path": tmp_path}, [], timeout=3)
    assert info["skipped"] == "git timed out after 3s"
    assert hits == []


def test_git_grep_error_marks_the_repo_skipped(monkeypatch, tmp_path):
    def broken_grep(_repo, *args, **_kwargs):
        rc = 128 if args[0] == "grep" else 0
        return subprocess.CompletedProcess(args, rc, "origin/main\n", "")

    monkeypatch.setattr(edge_scan, "git", broken_grep)
    info, hits = edge_scan.scan_repo({"repo": "r", "path": tmp_path}, [], timeout=3)
    assert info["skipped"] == "git grep exit 128"
    assert hits == []
