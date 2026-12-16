"""An approved argv must not be re-read by cmd.exe when the CLI is a batch file."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / ".claude" / "scripts"))

from external_write import account

INJECTION = "https://management.azure.com/x?a=1&echo.INJECTED>pwned.txt"


def batch(tmp_path: Path, name: str) -> Path:
    path = tmp_path / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("@echo off\r\n", encoding="ascii")
    return path


@pytest.mark.parametrize(
    "argument", [INJECTION, "a|b", "a>b", "a<b", "a^b", "%PATH%", 'say "hi"', "two\nlines"]
)
@pytest.mark.parametrize("name", ["kubectl.cmd", "terraform.bat", "gh.CMD"])
def test_batch_file_refuses_cmd_metacharacters(tmp_path, name, argument):
    program = str(batch(tmp_path, name))
    with pytest.raises(OSError, match="batch file"):
        account.without_cmd_reparse(program, ["apply", argument])


def test_batch_file_keeps_plain_arguments(tmp_path):
    program = str(batch(tmp_path, "kubectl.cmd"))
    args = ["scale", "deploy/api", "--replicas=2", "-n", "prod env"]
    assert account.without_cmd_reparse(program, args) == [program, *args]


def test_real_executable_takes_any_argument():
    assert account.without_cmd_reparse(sys.executable, [INJECTION]) == [
        sys.executable,
        INJECTION,
    ]


def test_az_runs_through_its_bundled_python(tmp_path):
    program = batch(tmp_path, "CLI2/wbin/az.cmd")
    bundled = tmp_path / "CLI2" / "python.exe"
    bundled.write_bytes(b"")
    args = ["rest", "--method", "PATCH", "--url", INJECTION]
    assert account.without_cmd_reparse(str(program), args) == [
        str(bundled),
        "-IBm",
        "azure.cli",
        *args,
    ]


def test_az_without_bundled_python_is_refused(tmp_path):
    program = str(batch(tmp_path, "Scripts/az.bat"))
    with pytest.raises(OSError, match="batch file"):
        account.without_cmd_reparse(program, ["rest", "--url", INJECTION])


@pytest.mark.skipif(os.name != "nt", reason="cmd.exe")
def test_launch_argv_stops_the_injection_end_to_end(tmp_path, monkeypatch):
    batch(tmp_path, "kubectl.cmd")
    monkeypatch.setenv("PATH", str(tmp_path))
    work = tmp_path / "work"
    work.mkdir()
    with pytest.raises(OSError, match="batch file"):
        subprocess.run(account.launch_argv(["kubectl", INJECTION]), cwd=work, check=False)
    assert not (work / "pwned.txt").exists()
