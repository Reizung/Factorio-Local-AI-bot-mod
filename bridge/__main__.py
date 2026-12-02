"""Module runner allowing `python3 -m bridge`."""

from __future__ import annotations

import sys

from bridge.main import main


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
