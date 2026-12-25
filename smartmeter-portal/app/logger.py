"""Structured in-memory + stderr logger with secret scrubbing and SSE subscriber fan-out."""

from __future__ import annotations

from collections import deque
from datetime import datetime, timezone
import json
import logging
import queue
import re
import threading
from typing import Any


_SECRET_PATTERNS = (
    re.compile(r'(?i)(password|passwd|token|secret|authorization|cookie|accessToken|refreshToken)["\']?\s*[:=]\s*["\']?([^\s"\',;}\]]+)'),
    re.compile(r'(?i)(Bearer\s+)([A-Za-z0-9._\-]+)'),
)


def scrub_text(text: str, extra_secrets: tuple[str, ...] = ()) -> str:
    """Redact credentials, tokens, and explicit secret values from log text."""
    result = text
    for secret in extra_secrets:
        if secret and len(secret) >= 4:
            result = result.replace(secret, "***")
    for pattern in _SECRET_PATTERNS:
        result = pattern.sub(lambda m: f"{m.group(1)}=***", result)
    return result


class LiveLogBuffer(logging.Handler):
    """Ring-buffer logging handler that also streams JSON entries to SSE clients."""

    def __init__(self, max_entries: int = 500) -> None:
        super().__init__()
        self._lock = threading.Lock()
        self._entries: deque[dict[str, Any]] = deque(maxlen=max_entries)
        self._subscribers: set[queue.Queue[dict[str, Any]]] = set()
        self._extra_secrets: tuple[str, ...] = ()
        self._seq = 0

    def set_scrub_secrets(self, secrets: list[str]) -> None:
        with self._lock:
            self._extra_secrets = tuple(s for s in secrets if s and len(s) >= 4)

    def emit(self, record: logging.LogRecord) -> None:
        try:
            raw_msg = self.format(record) if self.formatter else record.getMessage()
            with self._lock:
                secrets = self._extra_secrets
            msg = scrub_text(raw_msg, secrets)
            with self._lock:
                self._seq += 1
                entry = {
                    "id": self._seq,
                    "ts": datetime.fromtimestamp(record.created, tz=timezone.utc).isoformat(),
                    "level": record.levelname,
                    "logger": record.name,
                    "message": msg,
                }
                self._entries.append(entry)
                dead: list[queue.Queue[dict[str, Any]]] = []
                for q in self._subscribers:
                    try:
                        q.put_nowait(entry)
                    except queue.Full:
                        dead.append(q)
                for q in dead:
                    self._subscribers.discard(q)
        except Exception:
            self.handleError(record)

    def recent(self, limit: int = 200, level: str | None = None) -> list[dict[str, Any]]:
        with self._lock:
            items = list(self._entries)
        if level:
            wanted = level.upper()
            items = [e for e in items if e["level"] == wanted]
        return items[-max(1, min(limit, 500)):]

    def subscribe(self) -> queue.Queue[dict[str, Any]]:
        q: queue.Queue[dict[str, Any]] = queue.Queue(maxsize=200)
        with self._lock:
            self._subscribers.add(q)
        return q

    def unsubscribe(self, q: queue.Queue[dict[str, Any]]) -> None:
        with self._lock:
            self._subscribers.discard(q)

    @staticmethod
    def format_sse(entry: dict[str, Any]) -> bytes:
        data = json.dumps(entry, ensure_ascii=False)
        return f"id: {entry['id']}\nevent: log\ndata: {data}\n\n".encode("utf-8")


def configure_logging(level_name: str = "INFO") -> LiveLogBuffer:
    """Configure root logger with stderr stream + live SSE ring buffer."""
    level = getattr(logging, level_name.upper(), logging.INFO)
    root = logging.getLogger()
    root.setLevel(level)

    for h in list(root.handlers):
        root.removeHandler(h)

    stream_handler = logging.StreamHandler()
    stream_handler.setLevel(level)
    stream_handler.setFormatter(
        logging.Formatter("%(asctime)s [%(levelname)s] %(name)s: %(message)s")
    )
    root.addHandler(stream_handler)

    live_buffer = LiveLogBuffer(max_entries=500)
    live_buffer.setLevel(level)
    root.addHandler(live_buffer)
    return live_buffer
