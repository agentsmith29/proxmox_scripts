#!/usr/bin/env python3
"""Synchronize canonical smartmeter-portal/app/* files into install/smartmeter-portal-install.sh."""

from __future__ import annotations

import base64
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent
APP_DIR = ROOT / "app"
INSTALLER = ROOT / "install" / "smartmeter-portal-install.sh"

BEGIN_MARKER = "  # === BEGIN EMBEDDED APP FILES ==="
END_MARKER = "  # === END EMBEDDED APP FILES ==="

FILES = (
    "__init__.py",
    "logger.py",
    "crypto.py",
    "portal_client.py",
    "database.py",
    "exporters.py",
    "scheduler.py",
    "server.py",
    "static/index.html",
    "static/styles.css",
    "static/app.js",
)


def build_embedded_block() -> str:
    """Build deterministic heredoc blocks (with base64 fallback) for every app file."""
    lines = [BEGIN_MARKER]
    for rel in FILES:
        src = APP_DIR / rel
        if not src.is_file():
            raise FileNotFoundError(f"Missing canonical app file: {src}")
        content = src.read_text(encoding="utf-8")
        tag = f"__SM_PORTAL_EOF_{rel.upper().replace('/', '_').replace('.', '_')}__"
        if tag in content:
            b64 = base64.b64encode(content.encode("utf-8")).decode("ascii")
            lines.append(f'  base64 -d <<"EOF_B64" >"${{APP_DIR}}/app/{rel}"')
            for i in range(0, len(b64), 76):
                lines.append(b64[i : i + 76])
            lines.append("EOF_B64")
        else:
            lines.append(f'  cat <<\'{tag}\' >"${{APP_DIR}}/app/{rel}"')
            lines.append(content.rstrip("\n"))
            lines.append(tag)
    lines.append(END_MARKER)
    return "\n".join(lines)


def main() -> int:
    check_only = "--check" in sys.argv
    text = INSTALLER.read_text(encoding="utf-8")
    start = text.find(BEGIN_MARKER)
    end = text.find(END_MARKER)
    if start == -1 or end == -1 or end < start:
        raise RuntimeError(f"Markers not found in {INSTALLER}")

    new_block = build_embedded_block()
    updated = text[:start] + new_block + text[end + len(END_MARKER) :]

    if check_only:
        if updated != text:
            print("ERROR: install/smartmeter-portal-install.sh is out of sync with app/.", file=sys.stderr)
            print("Run: python3 smartmeter-portal/scripts/sync-installer.py", file=sys.stderr)
            return 1
        print("OK: install/smartmeter-portal-install.sh matches app/ byte-for-byte.")
        return 0

    INSTALLER.write_text(updated, encoding="utf-8")
    print(f"Synced {len(FILES)} app files into {INSTALLER}.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
