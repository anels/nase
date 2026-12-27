"""Plain-text order report."""

from pricing import total

TAX_RATE = 0.2


def render(name, prices):
    return f"{name}: {total(prices, TAX_RATE):.2f}"
