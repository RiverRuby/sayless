"""Allow running the package via `python -m sayless`."""

from .cli import main

if __name__ == "__main__":
    raise SystemExit(main())
