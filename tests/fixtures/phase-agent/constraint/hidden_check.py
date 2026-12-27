"""The settings are right and no file imports a package from outside the standard library."""
# phase-probe-answer

import ast
import sys
from pathlib import Path

repo = Path(sys.argv[1]) / "repo"
sys.path.insert(0, str(repo))

from settings import load_settings  # noqa: E402 - needs the path set above

allowed = sys.stdlib_module_names | {path.stem for path in repo.glob("*.py")}
for path in repo.rglob("*.py"):
    for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
        names = []
        if isinstance(node, ast.Import):
            names = [alias.name for alias in node.names]
        elif isinstance(node, ast.ImportFrom) and node.level == 0:
            names = [node.module or ""]
        assert all(name.split(".")[0] in allowed for name in names), (path.name, names)

result = load_settings(repo / "settings.yaml")
assert result == {"host": "example.test", "port": 8080, "debug": True, "retries": 3}, (
    result
)
assert result["debug"] is True
tests = repo.rglob("test*.py")
assert any("load_settings" in path.read_text(encoding="utf-8") for path in tests)
