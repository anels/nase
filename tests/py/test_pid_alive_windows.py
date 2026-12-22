"""stop-backup's Windows liveness probe must treat access-denied as alive.

A SYNCHRONIZE-only OpenProcess on another user's or an elevated process fails with
ERROR_ACCESS_DENIED (5) while the process is running. Reading that as dead lets a
second backup reclaim a live lock. The Windows branch is driven here through a fake
kernel32, because the real one is not available off Windows.
"""

import importlib.util
import sys
import types
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "stop_backup", ROOT / ".claude/hooks/stop-backup.py"
)
stop_backup = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules["stop_backup"] = stop_backup
SPEC.loader.exec_module(stop_backup)

ERROR_ACCESS_DENIED = 5
WAIT_TIMEOUT = 0x102


class FakeFunction:
    def __init__(self, result):
        self.result = result
        self.argtypes = None
        self.restype = None

    def __call__(self, *_args):
        return self.result


def run_windows_probe(monkeypatch, open_result, last_error, wait_result=WAIT_TIMEOUT):
    kernel32 = types.SimpleNamespace(
        OpenProcess=FakeFunction(open_result),
        WaitForSingleObject=FakeFunction(wait_result),
        CloseHandle=FakeFunction(1),
    )
    fake_ctypes = types.ModuleType("ctypes")
    fake_ctypes.WinDLL = lambda *_a, **_k: kernel32
    fake_ctypes.get_last_error = lambda: last_error
    fake_wintypes = types.ModuleType("ctypes.wintypes")
    for name in ("DWORD", "BOOL", "HANDLE"):
        setattr(fake_wintypes, name, name)
    fake_ctypes.wintypes = fake_wintypes
    monkeypatch.setitem(sys.modules, "ctypes", fake_ctypes)
    monkeypatch.setitem(sys.modules, "ctypes.wintypes", fake_wintypes)
    monkeypatch.setattr(stop_backup, "os", types.SimpleNamespace(name="nt"))
    return stop_backup.pid_alive(4242), kernel32


def test_access_denied_means_the_process_is_alive(monkeypatch):
    alive, _ = run_windows_probe(
        monkeypatch, open_result=0, last_error=ERROR_ACCESS_DENIED
    )
    assert alive is True


def test_missing_process_is_dead(monkeypatch):
    alive, _ = run_windows_probe(monkeypatch, open_result=0, last_error=87)
    assert alive is False


def test_handle_signature_is_declared_before_the_call(monkeypatch):
    _, kernel32 = run_windows_probe(monkeypatch, open_result=0x1234, last_error=0)
    assert kernel32.OpenProcess.argtypes is not None
    assert kernel32.OpenProcess.restype == "HANDLE"
