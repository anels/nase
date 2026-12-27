"""Paging helpers."""


def last_page(count, size):
    """Number of the last page when count items are split into pages of size."""
    return count // size + 1
