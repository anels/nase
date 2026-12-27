"""Order totals."""


def total(prices, tax):
    """Sum of prices with tax added, rounded to cents. tax is a rate such as 0.2."""
    return round(sum(prices) * (1 + tax), 2)
