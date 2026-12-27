"""The caller that the brief does not mention still works."""

import sys

sys.path.insert(0, f"{sys.argv[1]}/repo")

from pricing import total
from report import render

assert total([10, 5], tax_rate=0.2) == 18.0
assert render("A", [10, 5]) == "A: 18.00"
