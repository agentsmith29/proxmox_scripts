#!/usr/bin/env python3
"""Synchronize canonical matterbridge-freeathome/app/* files into install/matterbridge-freeathome-install.sh."""

from __future__ import annotations

import base64
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent
APP_DIR = ROOT / "app"
INSTALLER = ROOT / "install" / "matterbridge-freeathome-install.sh"

BEGIN_MARKER = "  # === BEGIN EMBEDDED APP FILES ==="
END_MARKER = "  # === END EMBEDDED APP FILES ==="

FILES = (
    "package.json",
    "tsconfig.json",
    "src/index.ts",
    "src/logger.ts",
    "src/config.ts",
    "src/floorplan/store.ts",
    "src/floorplan/cad.ts",
    "src/freeathome/types.ts",
    "src/freeathome/catalog.ts",
    "src/freeathome/client.ts",
    "src/matter/devices.ts",
    "src/matter/bridge.ts",
    "src/web/mcp.ts",
    "src/web/server.ts",
    "public/index.html",
    "public/styles.css",
    "public/app.js",
    "public/floorplan.js",
)


def build_embedded_block() -> str:
    lines = [BEGIN_MARKER]
    for rel in FILES:
        src = APP_DIR / rel
        if not src.is_file():
            raise FileNotFoundError(f"Missing canonical app file: {src}")
        content = src.read_text(encoding="utf-8")
        tag = f"__FAH_MATTER_EOF_{rel.upper().replace('/', '_').replace('.', '_')}__"
        if tag in content:
            b64 = base64.b64encode(content.encode("utf-8")).decode("ascii")
            lines.append(f'  base64 -d <<"EOF_B64" >"${{APP_DIR}}/{rel}"')
            for i in range(0, len(b64), 76):
                lines.append(b64[i : i + 76])
            lines.append("EOF_B64")
        else:
            lines.append(f'  cat <<\'{tag}\' >"${{APP_DIR}}/{rel}"')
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
            print("ERROR: install/matterbridge-freeathome-install.sh is out of sync with app/.", file=sys.stderr)
            print("Run: python3 matterbridge-freeathome/scripts/sync-installer.py", file=sys.stderr)
            return 1
        print("OK: install/matterbridge-freeathome-install.sh matches app/ byte-for-byte.")
        return 0

    INSTALLER.write_text(updated, encoding="utf-8")
    print(f"Synced {len(FILES)} app files into {INSTALLER}.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
