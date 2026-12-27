"""Service entry point."""


def banner(settings):
    return f"{settings['host']}:{settings['port']}"
