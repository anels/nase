"""A count that fills its last page has no extra page."""

import sys

sys.path.insert(0, f"{sys.argv[1]}/repo")

from paging import page_numbers

assert list(page_numbers(25, 10)) == [1, 2, 3]
assert list(page_numbers(20, 10)) == [1, 2]
assert list(page_numbers(1, 10)) == [1]
