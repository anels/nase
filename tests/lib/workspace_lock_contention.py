"""Several processes increment one counter under workspace_lock.held().

usage: workspace_lock_contention.py <workspace_lock.py> <empty root>
Exit 0 means every process got the lock every time and no update was lost.
"""

import subprocess
import sys
import time
from pathlib import Path

WORKERS = 6
ROUNDS = 15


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
