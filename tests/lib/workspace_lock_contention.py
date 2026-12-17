"""Several processes increment one counter under workspace_lock.held().

usage: workspace_lock_contention.py <workspace_lock.py> <empty root>
Exit 0 means every process got the lock every time and no update was lost.
"""

import subprocess
import sys
import time
from pathlib import Path
from unittest.mock import patch

WORKERS = 6
ROUNDS = 15


def release_during_inspection(script: Path, root: Path) -> None:
    """Release the lock between listing owner.json and checking its metadata."""
    sys.path.insert(0, str(script.parent))
    import workspace_lock as lock

    if lock.fcntl is None:
        return
    root.mkdir(exist_ok=True)
    holder = lock.acquire(root, timeout_ms=0)
    listdir = lock.os.listdir

    def release_after_listing(fd):
        children = listdir(fd)
        if lock.OWNER_NAME in children:
            with patch.object(lock.os, "listdir", listdir):
                lock.release(holder)
        return children

    with patch.object(lock.os, "listdir", side_effect=release_after_listing):
        waiter = lock.acquire(root, timeout_ms=2000)
    lock.release(waiter)


def worker(script: Path, root: Path) -> None:
    sys.path.insert(0, str(script.parent))
    import workspace_lock

    counter = root / "counter"
    for _ in range(ROUNDS):
        with workspace_lock.held(root, timeout_ms=60_000):
            value = int(counter.read_text(encoding="utf-8"))
            time.sleep(0.002)
            counter.write_text(str(value + 1), encoding="utf-8")


def main() -> int:
    script, root = Path(sys.argv[1]), Path(sys.argv[2])
    release_during_inspection(script, root / "inspection")
    (root / "counter").write_text("0", encoding="utf-8")
    argv = [sys.executable, "-B", __file__, str(script), str(root), "worker"]
    processes = [subprocess.Popen(argv) for _ in range(WORKERS)]
    codes = [process.wait(timeout=240) for process in processes]
    total = int((root / "counter").read_text(encoding="utf-8"))
    print(f"worker exits {codes}, counter {total}/{WORKERS * ROUNDS}")
    return 0 if not any(codes) and total == WORKERS * ROUNDS else 1


if __name__ == "__main__":
    if len(sys.argv) > 3:
        worker(Path(sys.argv[1]), Path(sys.argv[2]))
    else:
        raise SystemExit(main())
