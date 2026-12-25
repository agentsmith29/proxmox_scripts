#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Self-contained guest LXC installer for smartmeter-portal

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

APP_NAME="smartmeter-portal"
APP_USER="smartmeter"
APP_DIR="/opt/smartmeter-portal"
CONF_DIR="/etc/smartmeter-portal"
DATA_DIR="/var/lib/smartmeter-portal"
WEB_PORT="${WEB_PORT:-8080}"
PUBLIC_URL="${PUBLIC_URL:-}"
PORTAL_HOST="${PORTAL_HOST:-}"
BOOTSTRAP_ENV_FILE="${BOOTSTRAP_ENV_FILE:-}"
UPDATE_APP_ONLY="${UPDATE_APP_ONLY:-0}"

BL="\033[36m"
GN="\033[1;92m"
YW="\033[33m"
RD="\033[01;31m"
CL="\033[m"

msg_info()  { printf " %bℹ%b %s\n" "${BL}" "${CL}" "$1"; }
msg_ok()    { printf " %b✓%b %s\n" "${GN}" "${CL}" "$1"; }
msg_warn()  { printf " %b⚠%b %s\n" "${YW}" "${CL}" >&2; }
msg_error() { printf " %b✗%b %s\n" "${RD}" "${CL}" >&2; }
die()       { msg_error "$1"; exit 1; }

install_os_packages() {
  msg_info "Installing Debian packages (zero PyPI dependencies)..."
  apt-get update -qq
  apt-get upgrade -y -qq
  apt-get install -y -qq --no-install-recommends \
    python3 \
    python3-cryptography \
    ca-certificates \
    curl \
    iproute2 \
    openssl \
    tzdata
  apt-get autoremove -y -qq
  msg_ok "Required Debian packages installed."
}

setup_user_and_dirs() {
  if ! id -u "${APP_USER}" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin --comment "Smart Meter Portal Service" "${APP_USER}"
  fi
  install -d -m 0750 -o "${APP_USER}" -g "${APP_USER}" "${CONF_DIR}"
  install -d -m 0750 -o "${APP_USER}" -g "${APP_USER}" "${DATA_DIR}"
  install -d -m 0755 -o root -g root "${APP_DIR}" "${APP_DIR}/app" "${APP_DIR}/app/static"
  msg_ok "Directories and '${APP_USER}' user ready."
}

write_app_files() {
  msg_info "Writing ${APP_NAME} application files to ${APP_DIR}..."
  # === BEGIN EMBEDDED APP FILES ===
  cat <<'__SM_PORTAL_EOF___INIT___PY__' >"${APP_DIR}/app/__init__.py"
"""Self-hosted Austrian Smart Meter Portal Archive, Dashboard & Exporters (WPO / mein-portal.at)."""

__version__ = "1.0.0"
__app_name__ = "smartmeter-portal"
__SM_PORTAL_EOF___INIT___PY__
  cat <<'__SM_PORTAL_EOF_LOGGER_PY__' >"${APP_DIR}/app/logger.py"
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
__SM_PORTAL_EOF_LOGGER_PY__
  cat <<'__SM_PORTAL_EOF_CRYPTO_PY__' >"${APP_DIR}/app/crypto.py"
"""Encrypted configuration & secret storage (AES-256-GCM with stdlib HMAC-ETM fallback)."""

from __future__ import annotations

import base64
from dataclasses import dataclass, field
import hashlib
import hmac
import json
import os
from pathlib import Path
import threading
from typing import Any

try:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM  # type: ignore

    _HAS_AESGCM = True
except ImportError:
    AESGCM = None  # type: ignore
    _HAS_AESGCM = False


DEFAULT_PORTAL_HOST = ""


def _default_config() -> dict[str, Any]:
    return {
        "portal": {
            "host": DEFAULT_PORTAL_HOST,
            "base_path": "/bkp",
            "provider_name": "WPO Smart Meter Portal",
            "sync_interval_minutes": 120,
            "settling_hour_vienna": 12,
            "lookback_days": 4,
            "auto_backfill_on_first_sync": True,
            "verify_tls": True,
        },
        "tariff": {
            "energy_price_eur_kwh": 0.16,
            "grid_price_eur_kwh": 0.08,
            "fixed_monthly_eur": 12.0,
            "vat_percent": 20.0,
            "currency": "EUR",
        },
        "exporters": {
            "mqtt": {
                "enabled": False,
                "host": "",
                "port": 1883,
                "use_tls": False,
                "username": "",
                "discovery_prefix": "homeassistant",
                "topic_prefix": "smartmeter_portal",
                "retain": True,
                "client_id": "smartmeter-portal",
            },
            "influxdb": {
                "enabled": False,
                "version": "v2",
                "url": "",
                "org": "",
                "bucket": "smartmeter",
                "database": "smartmeter",
                "username": "",
                "measurement": "smartmeter_energy",
                "verify_tls": True,
            },
            "prometheus": {
                "enabled": True,
            },
        },
        "ui": {
            "title": "Smart Meter Portal",
            "default_theme": "dark",
            "csv_delimiter": ";",
        },
    }


def _default_secrets() -> dict[str, str]:
    return {
        "portal_email": "",
        "portal_password": "",
        "mqtt_password": "",
        "influxdb_token": "",
        "influxdb_password": "",
    }


def _deep_merge(base: dict[str, Any], override: dict[str, Any]) -> dict[str, Any]:
    out = dict(base)
    for key, value in override.items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = _deep_merge(out[key], value)
        else:
            out[key] = value
    return out


def _atomic_write_bytes(path: Path, data: bytes, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".tmp.{os.getpid()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def _xor_keystream(key: bytes, nonce: bytes, length: int) -> bytes:
    """Deterministic SHA-256 CTR keystream for pure-stdlib ETM fallback."""
    out = bytearray()
    counter = 0
    while len(out) < length:
        block = hashlib.sha256(key + nonce + counter.to_bytes(4, "big")).digest()
        out.extend(block)
        counter += 1
    return bytes(out[:length])


def encrypt_payload(key: bytes, plaintext: bytes) -> dict[str, str]:
    """Encrypt bytes using AES-256-GCM (or SHA256-CTR + HMAC-SHA256 ETM fallback)."""
    if len(key) != 32:
        raise ValueError("Master key must be exactly 32 bytes.")
    if _HAS_AESGCM and AESGCM is not None:
        nonce = os.urandom(12)
        ciphertext = AESGCM(key).encrypt(nonce, plaintext, b"smartmeter-portal-v1")
        return {
            "v": "1-aes256gcm",
            "nonce": base64.b64encode(nonce).decode("ascii"),
            "ct": base64.b64encode(ciphertext).decode("ascii"),
        }
    nonce = os.urandom(16)
    enc_key = hmac.new(key, b"enc-v1", hashlib.sha256).digest()
    mac_key = hmac.new(key, b"mac-v1", hashlib.sha256).digest()
    ks = _xor_keystream(enc_key, nonce, len(plaintext))
    ct = bytes(a ^ b for a, b in zip(plaintext, ks))
    tag = hmac.new(mac_key, b"smartmeter-portal-v1" + nonce + ct, hashlib.sha256).digest()
    return {
        "v": "1-etm-sha256",
        "nonce": base64.b64encode(nonce).decode("ascii"),
        "ct": base64.b64encode(ct).decode("ascii"),
        "tag": base64.b64encode(tag).decode("ascii"),
    }


def decrypt_payload(key: bytes, envelope: dict[str, str]) -> bytes:
    """Decrypt payload envelope produced by encrypt_payload."""
    if len(key) != 32:
        raise ValueError("Master key must be exactly 32 bytes.")
    version = envelope.get("v", "")
    nonce = base64.b64decode(envelope["nonce"])
    ct = base64.b64decode(envelope["ct"])
    if version == "1-aes256gcm":
        if not _HAS_AESGCM or AESGCM is None:
            raise RuntimeError("cryptography package is required to decrypt AES-256-GCM secrets.")
        return AESGCM(key).decrypt(nonce, ct, b"smartmeter-portal-v1")
    if version == "1-etm-sha256":
        tag = base64.b64decode(envelope["tag"])
        enc_key = hmac.new(key, b"enc-v1", hashlib.sha256).digest()
        mac_key = hmac.new(key, b"mac-v1", hashlib.sha256).digest()
        expected = hmac.new(mac_key, b"smartmeter-portal-v1" + nonce + ct, hashlib.sha256).digest()
        if not hmac.compare_digest(tag, expected):
            raise ValueError("Secret integrity check failed (invalid MAC).")
        ks = _xor_keystream(enc_key, nonce, len(ct))
        return bytes(a ^ b for a, b in zip(ct, ks))
    raise ValueError(f"Unsupported secret envelope version: {version!r}")


@dataclass
class ConfigStore:
    """Thread-safe persistent config + encrypted secrets manager."""

    config_dir: Path
    _lock: threading.RLock = field(default_factory=threading.RLock, init=False, repr=False)
    _config: dict[str, Any] = field(default_factory=_default_config, init=False, repr=False)
    _secrets: dict[str, str] = field(default_factory=_default_secrets, init=False, repr=False)

    def __post_init__(self) -> None:
        self.config_dir = Path(self.config_dir)
        self.config_path = self.config_dir / "config.json"
        self.secrets_path = self.config_dir / "secrets.enc"
        self.key_path = self.config_dir / "master.key"
        self.config_dir.mkdir(parents=True, exist_ok=True)
        self._ensure_master_key()
        self.reload()

    @property
    def cipher_name(self) -> str:
        return "AES-256-GCM" if _HAS_AESGCM else "SHA256-CTR+HMAC-ETM"

    def _ensure_master_key(self) -> bytes:
        if self.key_path.is_file():
            raw = self.key_path.read_text(encoding="utf-8").strip()
            key = base64.b64decode(raw)
            if len(key) != 32:
                raise ValueError(f"Invalid master key length in {self.key_path}")
            return key
        key = os.urandom(32)
        _atomic_write_bytes(self.key_path, (base64.b64encode(key).decode("ascii") + "\n").encode("ascii"), 0o600)
        return key

    def _load_key(self) -> bytes:
        raw = self.key_path.read_text(encoding="utf-8").strip()
        key = base64.b64decode(raw)
        if len(key) != 32:
            raise ValueError(f"Invalid master key length in {self.key_path}")
        return key

    def reload(self) -> None:
        with self._lock:
            cfg = _default_config()
            if self.config_path.is_file():
                try:
                    loaded = json.loads(self.config_path.read_text(encoding="utf-8"))
                    if isinstance(loaded, dict):
                        cfg = _deep_merge(cfg, loaded)
                except (OSError, ValueError):
                    pass
            self._config = cfg

            sec = _default_secrets()
            if self.secrets_path.is_file():
                envelope = json.loads(self.secrets_path.read_text(encoding="utf-8"))
                plain = decrypt_payload(self._load_key(), envelope)
                loaded_sec = json.loads(plain.decode("utf-8"))
                if isinstance(loaded_sec, dict):
                    for k in sec:
                        if isinstance(loaded_sec.get(k), str):
                            sec[k] = loaded_sec[k]
            self._secrets = sec

    def get_config(self) -> dict[str, Any]:
        with self._lock:
            return json.loads(json.dumps(self._config))

    def get_secrets(self) -> dict[str, str]:
        with self._lock:
            return dict(self._secrets)

    def get_secret_values_for_scrubbing(self) -> list[str]:
        with self._lock:
            return [
                v for k, v in self._secrets.items()
                if k != "portal_email" and v and len(v) >= 4
            ]

    def get_public_config(self) -> dict[str, Any]:
        """Return config + masked secret status (never raw passwords/tokens)."""
        with self._lock:
            cfg = json.loads(json.dumps(self._config))
            sec = self._secrets
            cfg["credentials"] = {
                "portal_email": sec.get("portal_email", ""),
                "has_portal_password": bool(sec.get("portal_password")),
                "has_mqtt_password": bool(sec.get("mqtt_password")),
                "has_influxdb_token": bool(sec.get("influxdb_token")),
                "has_influxdb_password": bool(sec.get("influxdb_password")),
                "cipher": self.cipher_name,
            }
            return cfg

    def update(self, patch: dict[str, Any]) -> dict[str, Any]:
        """Validate, merge, and persist non-secret config + encrypted secrets."""
        with self._lock:
            new_cfg = json.loads(json.dumps(self._config))
            new_sec = dict(self._secrets)

            # Extract optional secrets update (empty string keeps existing unless clear_* flag is True)
            creds = patch.get("credentials")
            if isinstance(creds, dict):
                if "portal_email" in creds and isinstance(creds["portal_email"], str):
                    new_sec["portal_email"] = creds["portal_email"].strip()
                for secret_key in ("portal_password", "mqtt_password", "influxdb_token", "influxdb_password"):
                    if creds.get(f"clear_{secret_key}") is True:
                        new_sec[secret_key] = ""
                    elif isinstance(creds.get(secret_key), str) and creds[secret_key] != "":
                        new_sec[secret_key] = creds[secret_key]

            for section in ("portal", "tariff", "exporters", "ui"):
                if isinstance(patch.get(section), dict):
                    new_cfg[section] = _deep_merge(new_cfg[section], patch[section])

            # Sanitize portal host/base_path
            host = str(new_cfg["portal"].get("host") or DEFAULT_PORTAL_HOST).strip().rstrip("/")
            if host and not host.startswith(("https://", "http://")):
                host = "https://" + host
            new_cfg["portal"]["host"] = host

            base_path = str(new_cfg["portal"].get("base_path") or "/bkp").strip()
            if not base_path.startswith("/"):
                base_path = "/" + base_path
            new_cfg["portal"]["base_path"] = base_path.rstrip("/") or "/bkp"

            sync_min = int(new_cfg["portal"].get("sync_interval_minutes", 120))
            new_cfg["portal"]["sync_interval_minutes"] = max(15, min(1440, sync_min))

            lookback = int(new_cfg["portal"].get("lookback_days", 4))
            new_cfg["portal"]["lookback_days"] = max(2, min(30, lookback))

            settling = int(new_cfg["portal"].get("settling_hour_vienna", 12))
            new_cfg["portal"]["settling_hour_vienna"] = max(0, min(23, settling))

            # Persist config.json (0640) and secrets.enc (0600)
            _atomic_write_bytes(
                self.config_path,
                (json.dumps(new_cfg, indent=2, ensure_ascii=False) + "\n").encode("utf-8"),
                0o640,
            )
            envelope = encrypt_payload(
                self._load_key(),
                json.dumps(new_sec, ensure_ascii=False).encode("utf-8"),
            )
            _atomic_write_bytes(
                self.secrets_path,
                (json.dumps(envelope, indent=2) + "\n").encode("utf-8"),
                0o600,
            )
            self._config = new_cfg
            self._secrets = new_sec
            return self.get_public_config()
__SM_PORTAL_EOF_CRYPTO_PY__
  cat <<'__SM_PORTAL_EOF_PORTAL_CLIENT_PY__' >"${APP_DIR}/app/portal_client.py"
"""Read-only client for Austrian WPO Frontend (*.mein-portal.at) customer portals.

Supports any Austrian Netzbetreiber running the Next.js 15 WPO Frontend platform
(e.g., https://<provider>-bkp.mein-portal.at/bkp).

Zero external dependencies: uses Python standard library urllib + http.cookiejar +
zoneinfo only. Never performs write/mutation actions against the portal.
"""

from __future__ import annotations

from collections.abc import Iterator
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from email.message import Message
import http.cookiejar
import json
import logging
import math
import re
import ssl
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlsplit
import urllib.request
from zoneinfo import ZoneInfo

LOGGER = logging.getLogger(__name__)

VIENNA = ZoneInfo("Europe/Vienna")

# Default fallback action ID for standard WPO Next.js builds.
# Every portal deploy rotates this hash; _discover_login_action() finds it dynamically.
DEFAULT_LOGIN_ACTION_ID = "406365d9e9dfdd13f95b6f0117cd4a29a5e9256134"

SESSION_MAX_AGE = timedelta(minutes=25)
REQUEST_TIMEOUT = 30
QH_WINDOW_MAX_SECONDS = 30 * 24 * 60 * 60  # 30 real days (guards autumn 25h DST day)
INTERVAL_MINUTES = 15

USER_AGENT = (
    "SmartMeterPortal-LXC/1.0 "
    "(+https://github.com/agentsmith29/proxmox_scripts)"
)

ENERGY_TYPES: dict[str, str] = {
    "S": "Strom",
    "G": "Gas",
    "W": "Wasser",
    "I": "Internet",
    "T": "Telefonie",
    "F": "Fernwärme",
    "K": "Kabel-TV",
    "R": "Kombi-Produkt",
}

CHANNEL_LABELS: dict[str, str] = {
    "1-1:1.9.0 G.01": "Verbrauch (gemessen)",
    "1-1:1.9.0 P.01": "Verbrauch (Netzbezug)",
    "1-1:2.9.0 G.01": "Lieferung (gemessen)",
    "1-1:2.9.0 P.01": "Lieferung (Netzeinspeisung)",
    "1-1:2.9.0 G.02": "Energiegemeinschaft (Anteil Erzeugung)",
    "1-1:1.9.0 G.01T": "Energiegemeinschaft (Verbrauch lt. Messung)",
    "1-1:2.9.0 G.03R": "Energiegemeinschaft (Bezug erneuerbar)",
    "1-1:2.9.0 G.03": "Energiegemeinschaft (Bezug)",
    "1-1:2.9.0 P.01T": "Energiegemeinschaft (Restnetz)",
    "1-1:2.9.0 G.01T": "Energiegemeinschaft (Erzeugung lt. Messung)",
}

OBIS_MEASURED_CONSUMPTION = "1-1:1.9.0 G.01"
OBIS_MEASURED_PRODUCTION = "1-1:2.9.0 G.01"

QUALITY_STATUS: dict[str, str] = {
    "L1": "VALID",
    "L2": "VALID",
    "L3": "ESTIMATED",
}

_CREDENTIAL_WORDS = (
    "passwort",
    "password",
    "e-mail",
    "email",
    "benutzer",
    "kennwort",
    "anmeldedaten",
    "credentials",
    "not found",
)

_LOGIN_ACTION_RE = re.compile(
    r'createServerReference\)\("([0-9a-f]+)"[^)]*"authenticateAction"\)'
)
_LOGIN_PATH_RE = re.compile(r"(?:^|/)login$")
_SERVICE_ZONE_PATH_RE = re.compile(r"(?:^|/)service-zone$")
_DASHBOARD_ID_RE = re.compile(r"(?:^|/)dashboard/(\d+)(?:/|$)")


class PortalError(Exception):
    """Base error for portal operations."""


class PortalAuthError(PortalError):
    """Portal rejected credentials."""


class PortalConnectionError(PortalError):
    """Network, TLS, or unexpected portal response error."""


class PortalSessionLost(PortalConnectionError):
    """Session expired and portal redirected back to login/service-zone."""


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Prevent urllib from auto-following 3xx redirects so we inspect headers/cookies."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):  # type: ignore[override]
        return None


@dataclass
class _HttpResponse:
    status: int
    headers: Message
    body: bytes
    url: str


# ---------------------------------------------------------------------------
# Next.js RSC ("Flight") payload parser
# ---------------------------------------------------------------------------


def parse_flight(payload: bytes) -> dict[str, tuple[str, Any]]:
    """Parse a Next.js React Server Components Flight stream into {id: (tag, value)}."""
    rows: dict[str, tuple[str, Any]] = {}
    pos = 0
    size = len(payload)
    while pos < size:
        if payload[pos : pos + 1] == b"\n":
            pos += 1
            continue
        colon = payload.find(b":", pos)
        if colon < 0:
            break
        key = payload[pos:colon].decode("ascii", "replace")
        start = colon + 1
        if payload[start : start + 1] == b"T":
            comma = payload.find(b",", start)
            try:
                length = int(payload[start + 1 : comma], 16) if comma > 0 else -1
            except ValueError:
                length = -1
            if length < 0:
                break
            end = comma + 1 + length
            rows[key] = ("T", payload[comma + 1 : end].decode("utf-8", "replace"))
            pos = end
            continue
        end = payload.find(b"\n", start)
        if end < 0:
            end = size
        line = payload[start:end].decode("utf-8", "replace")
        tag, content = "J", line
        if line.startswith("HL"):
            tag, content = "HL", line[2:]
        elif line[:1] in ("I", "E", "D", "W") and line[1:2] in ("[", "{"):
            tag, content = line[:1], line[1:]
        try:
            rows[key] = (tag, json.loads(content))
        except ValueError:
            rows[key] = (tag, content)
        pos = end + 1
    return rows


def dicts_with(rows: dict[str, tuple[str, Any]], key: str) -> Iterator[dict[str, Any]]:
    """Yield every JSON dict inside parsed Flight rows that contains ``key``."""
    stack = [value for tag, value in reversed(list(rows.values())) if tag == "J"]
    while stack:
        node = stack.pop()
        if isinstance(node, dict):
            if key in node:
                yield node
            stack.extend(reversed(list(node.values())))
        elif isinstance(node, list):
            stack.extend(reversed(node))


def _target_path(target: str) -> str:
    return urlsplit(target.strip()).path.rstrip("/")


def flight_redirects(rows: dict[str, tuple[str, Any]]) -> list[str]:
    """Return target paths of NEXT_REDIRECT error rows."""
    paths: list[str] = []
    for tag, value in rows.values():
        if tag == "E" and isinstance(value, dict):
            digest = str(value.get("digest") or "")
            parts = digest.split(";")
            if len(parts) > 2 and parts[0] == "NEXT_REDIRECT":
                paths.append(_target_path(parts[2]))
    return paths


def extract_assets(rows: dict[str, tuple[str, Any]]) -> list[dict[str, Any]]:
    """Extract unique asset dicts (keyed by vertragsID) from Flight rows."""
    found: dict[int, dict[str, Any]] = {}
    for holder in dicts_with(rows, "asset"):
        asset = holder.get("asset")
        if isinstance(asset, dict):
            vid = asset.get("vertragsID")
            if isinstance(vid, int) and not isinstance(vid, bool):
                found.setdefault(vid, asset)
    # Also scan dicts that directly look like an asset (e.g. inside an assets array)
    for node in dicts_with(rows, "vertragsID"):
        vid = node.get("vertragsID")
        if isinstance(vid, int) and not isinstance(vid, bool) and (
            "assetnumber" in node or "contractnumber" in node
        ):
            found.setdefault(vid, node)
    return list(found.values())


def extract_dashboard_ids(rows: dict[str, tuple[str, Any]]) -> list[int]:
    """Find any /dashboard/<vertragsID>/... links in Flight rows or redirects."""
    ids: list[int] = []
    seen: set[int] = set()

    def _add(match_str: str) -> None:
        m = _DASHBOARD_ID_RE.search(match_str)
        if m:
            vid = int(m.group(1))
            if vid not in seen:
                seen.add(vid)
                ids.append(vid)

    for path in flight_redirects(rows):
        _add(path)

    for holder in dicts_with(rows, "href"):
        href = holder.get("href")
        if isinstance(href, str):
            _add(href)

    return ids


def extract_contact(rows: dict[str, tuple[str, Any]]) -> dict[str, Any] | None:
    """Extract SideBarContactCard contact metadata if present."""
    for holder in dicts_with(rows, "contact"):
        contact = holder.get("contact")
        if isinstance(contact, dict) and ("company" in contact or "phonenumber" in contact):
            return contact
    return None


def extract_login_error(rows: dict[str, tuple[str, Any]]) -> str | None:
    for holder in dicts_with(rows, "errorMessage"):
        msg = holder.get("errorMessage")
        if isinstance(msg, str) and msg.strip():
            return msg.strip()
    return None


# ---------------------------------------------------------------------------
# Time & DST helpers (Europe/Vienna)
# ---------------------------------------------------------------------------


def vienna_now() -> datetime:
    return datetime.now(VIENNA)


def vienna_midnight_utc(day: date) -> datetime:
    return datetime(day.year, day.month, day.day, tzinfo=VIENNA).astimezone(timezone.utc)


def portal_url_date(day: date) -> str:
    return vienna_midnight_utc(day).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def intervals_in_vienna_day(day: date) -> int:
    """96 on normal days, 92 on spring DST forward, 100 on autumn DST fallback."""
    secs = (vienna_midnight_utc(day + timedelta(days=1)) - vienna_midnight_utc(day)).total_seconds()
    return int(secs // (INTERVAL_MINUTES * 60))


def settles_at_vienna(day: date, settling_hour: int = 12) -> datetime:
    following = day + timedelta(days=1)
    return datetime(
        following.year, following.month, following.day, settling_hour, tzinfo=VIENNA
    )


def is_day_settled(day: date, now: datetime | None = None, settling_hour: int = 12) -> bool:
    ref = (now or vienna_now()).astimezone(timezone.utc)
    return ref >= settles_at_vienna(day, settling_hour).astimezone(timezone.utc)


def qh_windows(start: date, end: date) -> list[tuple[date, date]]:
    """Split [start, end] (inclusive) into windows <= 30 real days (86400*30 s)."""
    if start > end:
        start, end = end, start
    windows: list[tuple[date, date]] = []
    first = start
    while first <= end:
        last = first
        while last < end and (
            vienna_midnight_utc(last + timedelta(days=1)) - vienna_midnight_utc(first)
        ).total_seconds() <= QH_WINDOW_MAX_SECONDS:
            last += timedelta(days=1)
        windows.append((first, last))
        first = last + timedelta(days=1)
    return windows


def parse_vienna_timestamp(raw: Any, seen_naive: set[str] | None = None) -> datetime | None:
    """Parse an ISO-8601 timestamp with offset OR naive Europe/Vienna local time.

    During the autumn DST fallback hour, naive timestamps repeat; if ``seen_naive``
    is passed, the first occurrence receives fold=0 (+02:00) and the second fold=1 (+01:00).
    """
    if not isinstance(raw, str) or not raw.strip():
        return None
    text = raw.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.utcoffset() is not None:
        return dt.astimezone(VIENNA)
    fold = 0
    if seen_naive is not None:
        if text in seen_naive:
            fold = 1
        else:
            seen_naive.add(text)
    return dt.replace(tzinfo=VIENNA, fold=fold)


def parse_contract_start(asset: dict[str, Any], point: dict[str, Any] | None = None) -> date | None:
    """Resolve earliest plausible historic start date from asset/meteringPoint."""
    candidates: list[date] = []
    started = asset.get("contractStartAt")
    if isinstance(started, str) and started.strip():
        dt = parse_vienna_timestamp(started)
        if dt is not None:
            candidates.append(dt.date())
    if point:
        for key in ("energieLieferungVon", "vondat"):
            val = str(point.get(key) or "").strip()
            if len(val) == 8 and val.isdigit() and val != "00000000":
                try:
                    candidates.append(datetime.strptime(val, "%Y%m%d").date())
                except ValueError:
                    pass
    return min(candidates) if candidates else None


def normalize_quality(level: Any) -> tuple[str, str]:
    """Return (raw_level, mapped_status)."""
    lvl = str(level or "").strip().upper()
    return lvl or "UNKNOWN", QUALITY_STATUS.get(lvl, "UNKNOWN")


def _text(value: Any) -> str:
    if value is None or isinstance(value, (bool, dict, list)):
        return ""
    return str(value).strip()


# ---------------------------------------------------------------------------
# WPO Portal Client
# ---------------------------------------------------------------------------


class WpoPortalClient:
    """Read-only HTTP/RSC client for *.mein-portal.at WPO Frontend portals."""

    def __init__(
        self,
        host: str = "",
        base_path: str = "/bkp",
        email: str = "",
        password: str = "",
        provider_name: str = "WPO Smart Meter Portal",
        verify_tls: bool = True,
        timeout: int = REQUEST_TIMEOUT,
    ) -> None:
        self.host = host.strip().rstrip("/")
        if self.host and not self.host.startswith(("https://", "http://")):
            self.host = "https://" + self.host
        bp = base_path.strip()
        if not bp.startswith("/"):
            bp = "/" + bp
        self.base_path = bp.rstrip("/") or "/bkp"
        self.portal_base = f"{self.host}{self.base_path}"
        self.login_url = f"{self.portal_base}/login"
        self.service_zone_url = f"{self.portal_base}/service-zone"
        self.dashboard_url = f"{self.portal_base}/dashboard"
        self.dashboard_path_prefix = urlsplit(self.dashboard_url).path + "/"

        self.email = email.strip()
        self.password = password
        self.provider_name = provider_name or "WPO Portal"
        self.timeout = timeout

        self._ssl_ctx = ssl.create_default_context()
        if not verify_tls:
            self._ssl_ctx.check_hostname = False
            self._ssl_ctx.verify_mode = ssl.CERT_NONE

        self._cookie_jar = http.cookiejar.CookieJar()
        self._opener = urllib.request.build_opener(
            _NoRedirectHandler(),
            urllib.request.HTTPSHandler(context=self._ssl_ctx),
            urllib.request.HTTPCookieProcessor(self._cookie_jar),
        )
        self._login_time: datetime | None = None
        self._action_id: str | None = None

    # ---- low-level HTTP ----

    def _http(
        self,
        method: str,
        url: str,
        headers: dict[str, str] | None = None,
        body: bytes | None = None,
    ) -> _HttpResponse:
        req_headers = {"User-Agent": USER_AGENT}
        if headers:
            req_headers.update(headers)
        req = urllib.request.Request(url, data=body, headers=req_headers, method=method)
        try:
            with self._opener.open(req, timeout=self.timeout) as resp:
                self._cookie_jar.extract_cookies(resp, req)
                return _HttpResponse(
                    status=resp.status,
                    headers=resp.headers,
                    body=resp.read(),
                    url=resp.geturl(),
                )
        except HTTPError as err:
            # 3xx (when NoRedirectHandler suppresses follow), 4xx, 5xx land here
            try:
                self._cookie_jar.extract_cookies(err, req)
            except Exception:
                pass
            raw = b""
            try:
                raw = err.read()
            except Exception:
                pass
            return _HttpResponse(
                status=int(err.code),
                headers=err.headers,
                body=raw,
                url=err.geturl() or url,
            )
        except (URLError, TimeoutError, OSError) as err:
            raise PortalConnectionError(
                f"HTTP {method} {url} failed ({type(err).__name__}: {err})"
            ) from None

    def _has_access_token(self) -> bool:
        return any(c.name == "accessToken" and bool(c.value) for c in self._cookie_jar)

    def is_logged_in(self) -> bool:
        if self._login_time is None:
            return False
        return (datetime.now(timezone.utc) - self._login_time) < SESSION_MAX_AGE

    def reset_session(self) -> None:
        self._cookie_jar.clear()
        self._login_time = None

    def ensure_session(self) -> None:
        if not self.is_logged_in():
            self.login()

    # ---- Authentication (Next.js Server Action) ----

    def _login_body(self) -> bytes:
        def esc(text: str) -> str:
            return "$" + text if text.startswith("$") else text

        payload = [{"email": esc(self.email), "password": esc(self.password)}]
        return json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")

    def _discover_login_action(self) -> tuple[str | None, str]:
        resp = self._http("GET", self.login_url)
        if resp.status != 200:
            return None, f"login page returned HTTP {resp.status}"
        page = resp.body.decode("utf-8", "replace")
        chunk_re = re.compile(re.escape(self.base_path) + r"/_next/static/chunks/[\w./%-]+\.js")
        chunks = list(dict.fromkeys(chunk_re.findall(page)))
        LOGGER.debug("%s: scanning %d JS chunks for authenticateAction", self.provider_name, len(chunks))
        for path in chunks:
            chunk = self._http("GET", self.host + path)
            if chunk.status != 200:
                continue
            match = _LOGIN_ACTION_RE.search(chunk.body.decode("utf-8", "replace"))
            if match:
                LOGGER.debug("%s: discovered authenticateAction=%s in %s", self.provider_name, match.group(1), path)
                return match.group(1), ""
        return None, f"none of the {len(chunks)} login scripts referenced authenticateAction"

    def _attempt_login(self, action_id: str) -> str | None:
        headers = {
            "Accept": "text/x-component",
            "Content-Type": "text/plain;charset=UTF-8",
            "Next-Action": action_id,
            "Origin": self.host,
        }
        resp = self._http("POST", self.login_url, headers=headers, body=self._login_body())
        ct = resp.headers.get("Content-Type", "")
        LOGGER.debug("%s: login action %s -> HTTP %d (%s)", self.provider_name, action_id, resp.status, ct)

        if resp.status == 303:
            if self._has_access_token():
                return None
            target = _target_path((resp.headers.get("x-action-redirect") or "").split(";")[0])
            raise PortalConnectionError(
                f"{self.provider_name} redirected login to {target or 'unknown'} without setting accessToken."
            )

        is_2xx = 200 <= resp.status < 300
        is_flight = ct.startswith("text/x-component")
        if resp.status >= 500 or (is_2xx and not is_flight):
            return f"HTTP {resp.status} ({ct or 'no content-type'})"
        if not is_2xx:
            raise PortalConnectionError(
                f"{self.provider_name} login returned HTTP {resp.status} ({ct or 'no content-type'})."
            )

        msg = extract_login_error(parse_flight(resp.body))
        if msg:
            safe_msg = msg.replace(self.email, "<email>") if self.email else msg
            lowered = safe_msg.lower()
            if any(w in lowered for w in _CREDENTIAL_WORDS):
                raise PortalAuthError(f"{self.provider_name} rejected credentials: {safe_msg[:160]}")
            raise PortalConnectionError(f"{self.provider_name} login error: {safe_msg[:160]}")

        raise PortalConnectionError(
            f"{self.provider_name} returned HTTP {resp.status} without session or error message."
        )

    def login(self) -> None:
        """Authenticate against the portal and establish session cookies."""
        if not self.host:
            raise PortalAuthError("Portal host URL is required (e.g. https://<provider>-bkp.mein-portal.at).")
        if not self.email or not self.password:
            raise PortalAuthError("Portal email and password are required.")
        self.reset_session()

        action_id = self._action_id or DEFAULT_LOGIN_ACTION_ID
        refused = self._attempt_login(action_id)
        if refused is not None:
            LOGGER.info("%s: login action %s outdated (%s); discovering current ID", self.provider_name, action_id, refused)
            discovered, detail = self._discover_login_action()
            if discovered is not None:
                action_id = discovered
                refused = self._attempt_login(action_id)
                detail = f"discovered action {discovered} was also rejected"
            if refused is not None:
                raise PortalConnectionError(
                    f"{self.provider_name} login action rejected ({refused}); {detail}."
                )

        self._action_id = action_id
        self._login_time = datetime.now(timezone.utc)
        LOGGER.info("%s: authenticated successfully (action=%s)", self.provider_name, action_id[:12])

    # ---- RSC Flight Requests ----

    def _fetch_rsc_once(self, url: str) -> dict[str, tuple[str, Any]]:
        is_dashboard = urlsplit(url).path.startswith(self.dashboard_path_prefix)

        def _is_lost(path: str) -> bool:
            return bool(_LOGIN_PATH_RE.search(path)) or (
                is_dashboard and bool(_SERVICE_ZONE_PATH_RE.search(path))
            )

        resp = self._http("GET", url, headers={"RSC": "1"})
        if 300 <= resp.status < 400:
            loc = _target_path(resp.headers.get("Location", ""))
            if _is_lost(loc):
                raise PortalSessionLost(f"{url} redirected to {loc}")
            # Handle internal locale / slash normalization redirect once if staying inside portal
            if loc.startswith("/"):
                resp = self._http("GET", self.host + loc, headers={"RSC": "1"})

        ct = resp.headers.get("Content-Type", "")
        if resp.status != 200 or not ct.startswith("text/x-component"):
            raise PortalConnectionError(
                f"GET {url} returned HTTP {resp.status} ({ct or 'no content-type'}) instead of RSC payload."
            )

        rows = parse_flight(resp.body)
        for path in flight_redirects(rows):
            if _is_lost(path):
                raise PortalSessionLost(f"{url} Flight-redirected to {path}")
        return rows

    def fetch_rsc(self, url: str) -> dict[str, tuple[str, Any]]:
        """GET a portal route as a Flight payload, re-authenticating once on session expiry."""
        self.ensure_session()
        try:
            return self._fetch_rsc_once(url)
        except PortalSessionLost:
            LOGGER.info("%s: session expired; re-authenticating", self.provider_name)
        self.login()
        try:
            return self._fetch_rsc_once(url)
        except PortalSessionLost:
            raise PortalConnectionError(
                f"{self.provider_name} ended session immediately after re-login ({url})."
            ) from None

    # ---- High-Level Read-Only Extractors ----

    def discover_assets(self) -> tuple[list[dict[str, Any]], dict[str, Any] | None]:
        """Discover all contracts/Anlagen visible in the portal plus grid operator contact info."""
        rows = self.fetch_rsc(self.service_zone_url)
        assets_by_id: dict[int, dict[str, Any]] = {}
        contact = extract_contact(rows)

        for a in extract_assets(rows):
            assets_by_id[int(a["vertragsID"])] = a

        dashboard_ids = extract_dashboard_ids(rows)
        # Follow first dashboard redirect/link to get the complete sidebar + my-assets list
        if dashboard_ids:
            first_id = dashboard_ids[0]
            for page in ("home", "my-assets"):
                try:
                    p_rows = self.fetch_rsc(f"{self.dashboard_url}/{first_id}/{page}")
                    if contact is None:
                        contact = extract_contact(p_rows)
                    for a in extract_assets(p_rows):
                        assets_by_id[int(a["vertragsID"])] = a
                except PortalError as err:
                    LOGGER.debug("Skipping %s for %s: %s", page, first_id, err)

        # Ensure any discovered dashboard ID without an asset dict gets fetched via asset-details
        for vid in dashboard_ids:
            if vid not in assets_by_id:
                details = self.fetch_asset_details(vid)
                if details.get("asset"):
                    assets_by_id[vid] = details["asset"]
                if contact is None and details.get("contact"):
                    contact = details["contact"]

        return list(assets_by_id.values()), contact

    def fetch_asset_details(self, vertrags_id: int) -> dict[str, Any]:
        """Read /dashboard/<vertragsID>/asset-details (asset + meteringPoints[] + contact)."""
        rows = self.fetch_rsc(f"{self.dashboard_url}/{vertrags_id}/asset-details")
        assets = extract_assets(rows)
        asset = next((a for a in assets if int(a.get("vertragsID", -1)) == int(vertrags_id)), assets[0] if assets else None)
        contact = extract_contact(rows)

        points: list[dict[str, Any]] = []
        seen_mp: set[str] = set()
        for holder in dicts_with(rows, "meteringPoints"):
            mp_list = holder.get("meteringPoints")
            if isinstance(mp_list, list):
                for mp in mp_list:
                    if isinstance(mp, dict) and _text(mp.get("meteringPoint")):
                        key = _text(mp["meteringPoint"])
                        if key not in seen_mp:
                            seen_mp.add(key)
                            points.append(mp)
        if not points:
            for mp in dicts_with(rows, "meteringPoint"):
                key = _text(mp.get("meteringPoint"))
                if key and key not in seen_mp:
                    seen_mp.add(key)
                    points.append(mp)

        return {
            "vertrags_id": int(vertrags_id),
            "asset": asset,
            "metering_points": points,
            "contact": contact,
        }

    def fetch_consumption_window(
        self,
        vertrags_id: int,
        start_day: date,
        end_day: date,
        grid: str = "QH",
        metering_point_param: str | None = None,
    ) -> dict[str, Any]:
        """Read one consumption window (<= 30 days for grid='QH').

        Returns:
          {
            "intervals": [...],   # parsed 15-min interval records
            "daily": [...],       # parsed daily bucket records (if returned)
            "metering_point": str | None,
          }
        """
        params: dict[str, str] = {
            "showCurrent": "false",
            "startDate": portal_url_date(start_day),
            "endDate": portal_url_date(end_day),
        }
        if grid == "QH":
            params["grid"] = "QH"
        if metering_point_param:
            params["meteringPoint"] = metering_point_param

        url = f"{self.dashboard_url}/{vertrags_id}/consumption?{urlencode(params)}"
        rows = self.fetch_rsc(url)
        return parse_consumption_rows(rows, start_day=start_day, end_day=end_day)

    def fetch_account_ledger(self, vertrags_id: int) -> list[dict[str, Any]]:
        """Read /dashboard/<vertragsID>/account (balances[] financial postings)."""
        rows = self.fetch_rsc(f"{self.dashboard_url}/{vertrags_id}/account")
        for holder in dicts_with(rows, "balances"):
            balances = holder.get("balances")
            if isinstance(balances, list):
                return [b for b in balances if isinstance(b, dict)]
        return []

    def fetch_invoices(self, vertrags_id: int) -> list[dict[str, Any]]:
        """Read /dashboard/<vertragsID>/invoices (bills/invoices if present)."""
        rows = self.fetch_rsc(f"{self.dashboard_url}/{vertrags_id}/invoices")
        for key in ("invoices", "bills"):
            for holder in dicts_with(rows, key):
                items = holder.get(key)
                if isinstance(items, list):
                    return [x for x in items if isinstance(x, dict)]
        return []

    def fetch_requests(self, vertrags_id: int) -> list[dict[str, Any]]:
        """Read /dashboard/<vertragsID>/request?tab=0|1|2 (EEG/EDL data-sharing consents)."""
        collected: list[dict[str, Any]] = []
        seen_ids: set[str] = set()
        for tab in (0, 1, 2):
            try:
                rows = self.fetch_rsc(f"{self.dashboard_url}/{vertrags_id}/request?tab={tab}")
            except PortalError as err:
                LOGGER.debug("Request tab %d skipped for %s: %s", tab, vertrags_id, err)
                continue
            for holder in dicts_with(rows, "requests"):
                req_list = holder.get("requests")
                if isinstance(req_list, list):
                    for item in req_list:
                        if isinstance(item, dict):
                            rid = str(item.get("id") or item.get("cmrequestId") or item.get("inquiryNumber") or len(collected))
                            if rid not in seen_ids:
                                seen_ids.add(rid)
                                enriched = dict(item)
                                enriched["_tab"] = tab
                                collected.append(enriched)
        return collected

    def fetch_messages(self, vertrags_id: int) -> list[dict[str, Any]]:
        """Read /dashboard/<vertragsID>/messages (thread summaries)."""
        rows = self.fetch_rsc(f"{self.dashboard_url}/{vertrags_id}/messages")
        unread_ids: set[str] = set()
        for holder in dicts_with(rows, "allUnreadThreads"):
            u = holder.get("allUnreadThreads")
            if isinstance(u, list):
                for item in u:
                    if isinstance(item, dict) and item.get("threadId") is not None:
                        unread_ids.add(str(item["threadId"]))
                    elif item is not None:
                        unread_ids.add(str(item))
        for holder in dicts_with(rows, "threads"):
            threads = holder.get("threads")
            if isinstance(threads, list):
                out: list[dict[str, Any]] = []
                for t in threads:
                    if isinstance(t, dict):
                        item = dict(t)
                        item["_unread"] = str(t.get("threadId", "")) in unread_ids
                        out.append(item)
                return out
        return []


def parse_consumption_rows(
    rows: dict[str, tuple[str, Any]],
    start_day: date | None = None,
    end_day: date | None = None,
) -> dict[str, Any]:
    """Parse consumption intervals & daily buckets from any WPO consumption Flight payload.

    Handles:
      1. Flat export array ``{meteringPointIdentifier, data: [...]}``
      2. Grouped chart dict ``{consumptionData: {ts: [...]}}``
      3. Aggregate ``{from, to, value, channelType, level}`` daily buckets
      4. Both offset-aware and naive Europe/Vienna timestamps (with DST fold handling)
    """
    raw_items: list[dict[str, Any]] = []
    mp_id: str | None = None

    holder = next(dicts_with(rows, "meteringPointIdentifier"), None)
    if holder is not None:
        mp_id = _text(holder.get("meteringPointIdentifier")) or None
        data = holder.get("data")
        if isinstance(data, list):
            raw_items = [x for x in data if isinstance(x, dict)]

    if not raw_items:
        chart = next(dicts_with(rows, "consumptionData"), None)
        if chart is not None:
            cd = chart.get("consumptionData")
            if isinstance(cd, dict):
                for entries in cd.values():
                    if isinstance(entries, list):
                        raw_items.extend(x for x in entries if isinstance(x, dict))
            elif isinstance(cd, list):
                raw_items = [x for x in cd if isinstance(x, dict)]

    intervals: list[dict[str, Any]] = []
    daily: list[dict[str, Any]] = []
    seen_naive_per_channel: dict[str, set[str]] = {}
    seen_interval_keys: set[tuple[str, str]] = set()

    for item in raw_items:
        val = item.get("value")
        if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
            continue
        unit = str(item.get("unit") or "kWh").strip().lower()
        if unit == "kwh":
            val_kwh = float(val)
        elif unit == "wh":
            val_kwh = float(val) / 1000.0
        else:
            continue

        channel = str(item.get("channelType") or OBIS_MEASURED_CONSUMPTION).strip()
        raw_level, status = normalize_quality(item.get("level"))

        # Case A: 15-min interval with timeStamp
        if "timeStamp" in item and item["timeStamp"] is not None:
            seen_set = seen_naive_per_channel.setdefault(channel, set())
            end_dt = parse_vienna_timestamp(item["timeStamp"], seen_naive=seen_set)
            if end_dt is None:
                continue
            start_dt = (end_dt.astimezone(timezone.utc) - timedelta(minutes=INTERVAL_MINUTES)).astimezone(VIENNA)
            vienna_day = start_dt.date()
            if start_day is not None and vienna_day < start_day:
                continue
            if end_day is not None and vienna_day > end_day:
                continue
            end_utc = end_dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            dedup_key = (channel, end_utc)
            if dedup_key in seen_interval_keys:
                continue
            seen_interval_keys.add(dedup_key)
            intervals.append(
                {
                    "channel_type": channel,
                    "interval_start_local": start_dt.isoformat(),
                    "interval_end_local": end_dt.isoformat(),
                    "interval_end_utc": end_utc,
                    "vienna_day": vienna_day.isoformat(),
                    "value_kwh": round(val_kwh, 6) + 0.0,
                    "value_wh": round(val_kwh * 1000.0, 3) + 0.0,
                    "level": raw_level,
                    "status": status,
                }
            )
            continue

        # Case B: Daily bucket with from/to
        if "from" in item and "to" in item:
            d_start = parse_vienna_timestamp(item["from"])
            d_end = parse_vienna_timestamp(item["to"])
            if d_start is None or d_end is None or d_start >= d_end:
                continue
            vienna_day = d_start.date()
            if start_day is not None and vienna_day < start_day:
                continue
            if end_day is not None and vienna_day > end_day:
                continue
            daily.append(
                {
                    "channel_type": channel,
                    "vienna_day": vienna_day.isoformat(),
                    "value_kwh": round(val_kwh, 6) + 0.0,
                    "value_wh": round(val_kwh * 1000.0, 3) + 0.0,
                    "level": raw_level,
                    "status": status,
                }
            )

    intervals.sort(key=lambda r: (r["channel_type"], r["interval_end_utc"]))
    daily.sort(key=lambda r: (r["channel_type"], r["vienna_day"]))
    return {
        "metering_point": mp_id,
        "intervals": intervals,
        "daily": daily,
    }
__SM_PORTAL_EOF_PORTAL_CLIENT_PY__
  cat <<'__SM_PORTAL_EOF_DATABASE_PY__' >"${APP_DIR}/app/database.py"
"""SQLite archive & analytics engine for Smart Meter Portal data."""

from __future__ import annotations

import csv
from datetime import date, datetime, timedelta, timezone
import io
import json
from pathlib import Path
import sqlite3
import threading
from typing import Any

from .portal_client import (
    CHANNEL_LABELS,
    ENERGY_TYPES,
    OBIS_MEASURED_CONSUMPTION,
    OBIS_MEASURED_PRODUCTION,
    VIENNA,
    intervals_in_vienna_day,
    is_day_settled,
    vienna_now,
)


SCHEMA_SQL = """
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
PRAGMA synchronous = NORMAL;

CREATE TABLE IF NOT EXISTS assets (
    vertrags_id INTEGER PRIMARY KEY,
    assetnumber TEXT NOT NULL DEFAULT '',
    contractnumber TEXT NOT NULL DEFAULT '',
    customernumber TEXT NOT NULL DEFAULT '',
    fircd TEXT NOT NULL DEFAULT '',
    eart TEXT NOT NULL DEFAULT 'S',
    contract_typ TEXT NOT NULL DEFAULT '',
    customer_name TEXT NOT NULL DEFAULT '',
    plz TEXT NOT NULL DEFAULT '',
    location TEXT NOT NULL DEFAULT '',
    street TEXT NOT NULL DEFAULT '',
    housenumber TEXT NOT NULL DEFAULT '',
    bank_balance REAL NOT NULL DEFAULT 0.0,
    part_payment REAL NOT NULL DEFAULT 0.0,
    next_payoff INTEGER,
    payment_typ TEXT NOT NULL DEFAULT '',
    is_smart_meter INTEGER NOT NULL DEFAULT 0,
    is_producer INTEGER NOT NULL DEFAULT 0,
    is_active INTEGER NOT NULL DEFAULT 1,
    is_contract_finished INTEGER NOT NULL DEFAULT 0,
    contract_start_at TEXT NOT NULL DEFAULT '',
    contract_end_at TEXT NOT NULL DEFAULT '',
    billing_from TEXT NOT NULL DEFAULT '',
    billing_to TEXT NOT NULL DEFAULT '',
    tariff_names_json TEXT NOT NULL DEFAULT '[]',
    sm_group_new TEXT NOT NULL DEFAULT '',
    contact_json TEXT NOT NULL DEFAULT '{}',
    raw_json TEXT NOT NULL DEFAULT '{}',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS metering_points (
    metering_point TEXT PRIMARY KEY,
    vertrags_id INTEGER NOT NULL,
    serial_number TEXT NOT NULL DEFAULT '',
    metering_point_type TEXT NOT NULL DEFAULT 'E',
    energie_art TEXT NOT NULL DEFAULT 'S',
    lastprofil_code TEXT NOT NULL DEFAULT '',
    lastprofil_name TEXT NOT NULL DEFAULT '',
    netznutzung_ebene INTEGER,
    netzverlust_ebene INTEGER,
    nb TEXT NOT NULL DEFAULT '',
    el TEXT NOT NULL DEFAULT '',
    el_name TEXT NOT NULL DEFAULT '',
    sm_group_shortcut TEXT NOT NULL DEFAULT '',
    sm_group_id INTEGER,
    smart_meter INTEGER NOT NULL DEFAULT 1,
    vondat TEXT NOT NULL DEFAULT '',
    bisdat TEXT NOT NULL DEFAULT '',
    delivery_from TEXT NOT NULL DEFAULT '',
    delivery_to TEXT NOT NULL DEFAULT '',
    netz_rechnung_an TEXT NOT NULL DEFAULT '',
    tariff_names_json TEXT NOT NULL DEFAULT '[]',
    raw_json TEXT NOT NULL DEFAULT '{}',
    updated_at TEXT NOT NULL,
    FOREIGN KEY(vertrags_id) REFERENCES assets(vertrags_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS intervals_15m (
    metering_point TEXT NOT NULL,
    channel_type TEXT NOT NULL,
    interval_end_utc TEXT NOT NULL,
    vertrags_id INTEGER NOT NULL,
    interval_start_local TEXT NOT NULL,
    interval_end_local TEXT NOT NULL,
    vienna_day TEXT NOT NULL,
    value_kwh REAL NOT NULL,
    value_wh REAL NOT NULL,
    level TEXT NOT NULL DEFAULT 'L1',
    status TEXT NOT NULL DEFAULT 'VALID',
    settled INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (metering_point, channel_type, interval_end_utc)
);

CREATE INDEX IF NOT EXISTS idx_intervals_mp_day
    ON intervals_15m (metering_point, channel_type, vienna_day);
CREATE INDEX IF NOT EXISTS idx_intervals_day
    ON intervals_15m (vienna_day);

CREATE TABLE IF NOT EXISTS daily_totals (
    metering_point TEXT NOT NULL,
    channel_type TEXT NOT NULL,
    vienna_day TEXT NOT NULL,
    vertrags_id INTEGER NOT NULL,
    value_kwh REAL NOT NULL,
    value_wh REAL NOT NULL,
    intervals_count INTEGER NOT NULL DEFAULT 0,
    expected_intervals INTEGER NOT NULL DEFAULT 96,
    is_complete INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL DEFAULT 'VALID',
    settled INTEGER NOT NULL DEFAULT 0,
    source TEXT NOT NULL DEFAULT 'qh_rollup',
    updated_at TEXT NOT NULL,
    PRIMARY KEY (metering_point, channel_type, vienna_day)
);

CREATE INDEX IF NOT EXISTS idx_daily_mp_day
    ON daily_totals (metering_point, channel_type, vienna_day);

CREATE TABLE IF NOT EXISTS account_ledger (
    vertrags_id INTEGER NOT NULL,
    document_number TEXT NOT NULL,
    entry_date TEXT NOT NULL,
    document_typ TEXT NOT NULL,
    soll REAL NOT NULL DEFAULT 0.0,
    haben REAL NOT NULL DEFAULT 0.0,
    expire_date TEXT NOT NULL DEFAULT '',
    book_entry_text TEXT NOT NULL DEFAULT '',
    invoice_number TEXT NOT NULL DEFAULT '',
    raw_json TEXT NOT NULL DEFAULT '{}',
    updated_at TEXT NOT NULL,
    PRIMARY KEY (vertrags_id, document_number, entry_date, document_typ)
);

CREATE TABLE IF NOT EXISTS invoices (
    vertrags_id INTEGER NOT NULL,
    invoice_key TEXT NOT NULL,
    invoice_number TEXT NOT NULL DEFAULT '',
    invoice_date TEXT NOT NULL DEFAULT '',
    period_from TEXT NOT NULL DEFAULT '',
    period_to TEXT NOT NULL DEFAULT '',
    total_usage REAL,
    amount REAL,
    raw_json TEXT NOT NULL DEFAULT '{}',
    updated_at TEXT NOT NULL,
    PRIMARY KEY (vertrags_id, invoice_key)
);

CREATE TABLE IF NOT EXISTS data_requests (
    vertrags_id INTEGER NOT NULL,
    request_id TEXT NOT NULL,
    tab_status INTEGER NOT NULL DEFAULT 0,
    release_type TEXT NOT NULL DEFAULT '',
    meter_point_number TEXT NOT NULL DEFAULT '',
    inquiry_name TEXT NOT NULL DEFAULT '',
    metering_interval TEXT NOT NULL DEFAULT '',
    start_date TEXT NOT NULL DEFAULT '',
    end_date TEXT NOT NULL DEFAULT '',
    purpose TEXT NOT NULL DEFAULT '',
    raw_json TEXT NOT NULL DEFAULT '{}',
    updated_at TEXT NOT NULL,
    PRIMARY KEY (vertrags_id, request_id)
);

CREATE TABLE IF NOT EXISTS messages (
    vertrags_id INTEGER NOT NULL,
    thread_id TEXT NOT NULL,
    subject TEXT NOT NULL DEFAULT '',
    category TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL DEFAULT '',
    is_unread INTEGER NOT NULL DEFAULT 0,
    raw_json TEXT NOT NULL DEFAULT '{}',
    updated_at TEXT NOT NULL,
    PRIMARY KEY (vertrags_id, thread_id)
);

CREATE TABLE IF NOT EXISTS sync_runs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    started_at TEXT NOT NULL,
    finished_at TEXT,
    trigger TEXT NOT NULL DEFAULT 'scheduled',
    status TEXT NOT NULL DEFAULT 'running',
    intervals_upserted INTEGER NOT NULL DEFAULT 0,
    days_updated INTEGER NOT NULL DEFAULT 0,
    message TEXT NOT NULL DEFAULT '',
    details_json TEXT NOT NULL DEFAULT '{}'
);
"""


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _fmt_yyyymmdd(val: Any) -> str:
    s = str(val or "").strip()
    if len(s) == 8 and s.isdigit() and s != "00000000":
        return f"{s[:4]}-{s[4:6]}-{s[6:8]}"
    return ""


def _safe_float(val: Any, default: float = 0.0) -> float:
    if isinstance(val, bool) or val is None:
        return default
    try:
        return float(val)
    except (TypeError, ValueError):
        return default


def _safe_int(val: Any) -> int | None:
    if isinstance(val, bool) or val is None:
        return None
    try:
        return int(val)
    except (TypeError, ValueError):
        return None


def _next_payoff_label(next_payoff: int | None, ref: date | None = None) -> str:
    if next_payoff is None:
        return ""
    if next_payoff == 90:
        return "Monatlich"
    if 1 <= next_payoff <= 12:
        months = (
            "Januar", "Februar", "März", "April", "Mai", "Juni",
            "Juli", "August", "September", "Oktober", "November", "Dezember",
        )
        today = ref or vienna_now().date()
        year = today.year if next_payoff >= today.month else today.year + 1
        return f"{months[next_payoff - 1]} {year}"
    return "Sonderform"


class SmartMeterDB:
    """Thread-safe SQLite data warehouse for Austrian Smart Meter portal data."""

    def __init__(self, db_path: Path | str) -> None:
        self.db_path = Path(db_path)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.RLock()
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=30.0)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA foreign_keys = ON;")
        return conn

    def _init_schema(self) -> None:
        with self._lock:
            conn = self._connect()
            try:
                conn.executescript(SCHEMA_SQL)
                conn.commit()
            finally:
                conn.close()

    # ---- Upsert operations ----

    def upsert_asset(self, asset: dict[str, Any], contact: dict[str, Any] | None = None) -> int:
        vid = int(asset["vertragsID"])
        now = _utc_now_iso()
        house = f"{asset.get('housenumber') or ''}{asset.get('housenumberExtension') or ''}".strip()
        is_active = 1 if (
            asset.get("isActivated") is not False and asset.get("isContractFinished") is not True
        ) else 0
        tariffs = asset.get("arbeitspreisNames") if isinstance(asset.get("arbeitspreisNames"), list) else []
        with self._lock:
            conn = self._connect()
            try:
                existing_contact = "{}"
                if contact is None:
                    row = conn.execute("SELECT contact_json FROM assets WHERE vertrags_id = ?", (vid,)).fetchone()
                    if row:
                        existing_contact = row["contact_json"]
                contact_json = json.dumps(contact, ensure_ascii=False) if contact is not None else existing_contact
                conn.execute(
                    """
                    INSERT INTO assets (
                        vertrags_id, assetnumber, contractnumber, customernumber, fircd, eart,
                        contract_typ, customer_name, plz, location, street, housenumber,
                        bank_balance, part_payment, next_payoff, payment_typ,
                        is_smart_meter, is_producer, is_active, is_contract_finished,
                        contract_start_at, contract_end_at, billing_from, billing_to,
                        tariff_names_json, sm_group_new, contact_json, raw_json, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(vertrags_id) DO UPDATE SET
                        assetnumber=excluded.assetnumber,
                        contractnumber=excluded.contractnumber,
                        customernumber=excluded.customernumber,
                        fircd=excluded.fircd,
                        eart=excluded.eart,
                        contract_typ=excluded.contract_typ,
                        customer_name=excluded.customer_name,
                        plz=excluded.plz,
                        location=excluded.location,
                        street=excluded.street,
                        housenumber=excluded.housenumber,
                        bank_balance=excluded.bank_balance,
                        part_payment=excluded.part_payment,
                        next_payoff=excluded.next_payoff,
                        payment_typ=excluded.payment_typ,
                        is_smart_meter=excluded.is_smart_meter,
                        is_producer=excluded.is_producer,
                        is_active=excluded.is_active,
                        is_contract_finished=excluded.is_contract_finished,
                        contract_start_at=excluded.contract_start_at,
                        contract_end_at=excluded.contract_end_at,
                        billing_from=excluded.billing_from,
                        billing_to=excluded.billing_to,
                        tariff_names_json=excluded.tariff_names_json,
                        sm_group_new=excluded.sm_group_new,
                        contact_json=excluded.contact_json,
                        raw_json=excluded.raw_json,
                        updated_at=excluded.updated_at
                    """,
                    (
                        vid,
                        str(asset.get("assetnumber") or "").strip(),
                        str(asset.get("contractnumber") or "").strip(),
                        str(asset.get("customernumber") or "").strip(),
                        str(asset.get("fircd") or "").strip(),
                        str(asset.get("eart") or "S").strip(),
                        str(asset.get("contractTyp") or "").strip(),
                        str(asset.get("customername") or "").strip(),
                        str(asset.get("plz") or "").strip(),
                        str(asset.get("location") or "").strip(),
                        str(asset.get("street") or "").strip(),
                        house,
                        _safe_float(asset.get("bankBalance")),
                        _safe_float(asset.get("partPayment")),
                        _safe_int(asset.get("nextPayoff")),
                        str(asset.get("paymentTyp") or "").strip(),
                        1 if asset.get("isSmartMeter") else 0,
                        1 if asset.get("isMeteringPointProducer") else 0,
                        is_active,
                        1 if asset.get("isContractFinished") else 0,
                        str(asset.get("contractStartAt") or "").strip(),
                        str(asset.get("contractEndAt") or "").strip(),
                        str(asset.get("abrechnungsZeitraumVon") or "").strip(),
                        str(asset.get("abrechnungsZeitraumBis") or "").strip(),
                        json.dumps(tariffs, ensure_ascii=False),
                        str(asset.get("smGruppeNeu") or "").strip(),
                        contact_json,
                        json.dumps(asset, ensure_ascii=False),
                        now,
                    ),
                )
                conn.commit()
                return vid
            finally:
                conn.close()

    def upsert_metering_point(self, vertrags_id: int, mp: dict[str, Any]) -> str:
        zp = str(mp.get("meteringPoint") or "").strip()
        if not zp:
            return ""
        now = _utc_now_iso()
        tariffs = mp.get("arbeitspreisNames") if isinstance(mp.get("arbeitspreisNames"), list) else []
        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    """
                    INSERT INTO metering_points (
                        metering_point, vertrags_id, serial_number, metering_point_type,
                        energie_art, lastprofil_code, lastprofil_name,
                        netznutzung_ebene, netzverlust_ebene, nb, el, el_name,
                        sm_group_shortcut, sm_group_id, smart_meter,
                        vondat, bisdat, delivery_from, delivery_to,
                        netz_rechnung_an, tariff_names_json, raw_json, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(metering_point) DO UPDATE SET
                        vertrags_id=excluded.vertrags_id,
                        serial_number=excluded.serial_number,
                        metering_point_type=excluded.metering_point_type,
                        energie_art=excluded.energie_art,
                        lastprofil_code=excluded.lastprofil_code,
                        lastprofil_name=excluded.lastprofil_name,
                        netznutzung_ebene=excluded.netznutzung_ebene,
                        netzverlust_ebene=excluded.netzverlust_ebene,
                        nb=excluded.nb,
                        el=excluded.el,
                        el_name=excluded.el_name,
                        sm_group_shortcut=excluded.sm_group_shortcut,
                        sm_group_id=excluded.sm_group_id,
                        smart_meter=excluded.smart_meter,
                        vondat=excluded.vondat,
                        bisdat=excluded.bisdat,
                        delivery_from=excluded.delivery_from,
                        delivery_to=excluded.delivery_to,
                        netz_rechnung_an=excluded.netz_rechnung_an,
                        tariff_names_json=excluded.tariff_names_json,
                        raw_json=excluded.raw_json,
                        updated_at=excluded.updated_at
                    """,
                    (
                        zp,
                        int(vertrags_id),
                        str(mp.get("serialNumber") or "").strip(),
                        str(mp.get("meteringPointType") or "E").strip(),
                        str(mp.get("energieArt") or "S").strip(),
                        str(mp.get("lastprofilCode") or "").strip(),
                        str(mp.get("lastprofilName") or "").strip(),
                        _safe_int(mp.get("netznutzungEbene")),
                        _safe_int(mp.get("netzverlustEbene")),
                        str(mp.get("nb") or "").strip(),
                        str(mp.get("el") or "").strip(),
                        str(mp.get("elName") or "").strip(),
                        str(mp.get("smGruppeShortCut") or "").strip(),
                        _safe_int(mp.get("smGruppeId")),
                        1 if mp.get("smartMeter", True) else 0,
                        _fmt_yyyymmdd(mp.get("vondat")),
                        _fmt_yyyymmdd(mp.get("bisdat")),
                        _fmt_yyyymmdd(mp.get("energieLieferungVon")),
                        _fmt_yyyymmdd(mp.get("energieLieferungBis")),
                        str(mp.get("netzRechnungAn") or "").strip(),
                        json.dumps(tariffs, ensure_ascii=False),
                        json.dumps(mp, ensure_ascii=False),
                        now,
                    ),
                )
                conn.commit()
                return zp
            finally:
                conn.close()

    def upsert_intervals(
        self,
        vertrags_id: int,
        metering_point: str,
        intervals: list[dict[str, Any]],
        settling_hour: int = 12,
        now: datetime | None = None,
    ) -> tuple[int, int]:
        """Upsert 15-min intervals and recompute affected daily_totals rows.

        Returns (intervals_upserted, days_recomputed).
        """
        if not intervals or not metering_point:
            return 0, 0
        ts_now = _utc_now_iso()
        ref_now = now or vienna_now()
        affected: set[tuple[str, str]] = set()  # (channel_type, vienna_day)
        rows_to_insert: list[tuple[Any, ...]] = []

        for item in intervals:
            vday = str(item["vienna_day"])
            day_obj = date.fromisoformat(vday)
            settled = 1 if is_day_settled(day_obj, ref_now, settling_hour) else 0
            ch = str(item["channel_type"])
            affected.add((ch, vday))
            rows_to_insert.append(
                (
                    metering_point,
                    ch,
                    str(item["interval_end_utc"]),
                    int(vertrags_id),
                    str(item["interval_start_local"]),
                    str(item["interval_end_local"]),
                    vday,
                    float(item["value_kwh"]),
                    float(item["value_wh"]),
                    str(item.get("level") or "L1"),
                    str(item.get("status") or "VALID"),
                    settled,
                    ts_now,
                )
            )

        with self._lock:
            conn = self._connect()
            try:
                conn.executemany(
                    """
                    INSERT INTO intervals_15m (
                        metering_point, channel_type, interval_end_utc, vertrags_id,
                        interval_start_local, interval_end_local, vienna_day,
                        value_kwh, value_wh, level, status, settled, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(metering_point, channel_type, interval_end_utc) DO UPDATE SET
                        value_kwh=excluded.value_kwh,
                        value_wh=excluded.value_wh,
                        level=excluded.level,
                        status=excluded.status,
                        settled=excluded.settled,
                        updated_at=excluded.updated_at
                    """,
                    rows_to_insert,
                )

                for ch, vday in affected:
                    agg = conn.execute(
                        """
                        SELECT
                            COUNT(*) AS cnt,
                            SUM(value_kwh) AS sum_kwh,
                            SUM(value_wh) AS sum_wh,
                            SUM(CASE WHEN status = 'ESTIMATED' THEN 1 ELSE 0 END) AS est_cnt,
                            SUM(CASE WHEN status = 'VALID' THEN 1 ELSE 0 END) AS val_cnt
                        FROM intervals_15m
                        WHERE metering_point = ? AND channel_type = ? AND vienna_day = ?
                        """,
                        (metering_point, ch, vday),
                    ).fetchone()
                    if not agg or not agg["cnt"]:
                        continue
                    cnt = int(agg["cnt"])
                    day_obj = date.fromisoformat(vday)
                    expected = intervals_in_vienna_day(day_obj)
                    is_complete = 1 if cnt >= expected else 0
                    settled = 1 if is_day_settled(day_obj, ref_now, settling_hour) else 0
                    if int(agg["val_cnt"] or 0) == cnt:
                        status = "VALID"
                    elif int(agg["est_cnt"] or 0) > 0:
                        status = "ESTIMATED"
                    else:
                        status = "UNKNOWN"
                    conn.execute(
                        """
                        INSERT INTO daily_totals (
                            metering_point, channel_type, vienna_day, vertrags_id,
                            value_kwh, value_wh, intervals_count, expected_intervals,
                            is_complete, status, settled, source, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'qh_rollup', ?)
                        ON CONFLICT(metering_point, channel_type, vienna_day) DO UPDATE SET
                            value_kwh=excluded.value_kwh,
                            value_wh=excluded.value_wh,
                            intervals_count=excluded.intervals_count,
                            expected_intervals=excluded.expected_intervals,
                            is_complete=excluded.is_complete,
                            status=excluded.status,
                            settled=excluded.settled,
                            source='qh_rollup',
                            updated_at=excluded.updated_at
                        """,
                        (
                            metering_point,
                            ch,
                            vday,
                            int(vertrags_id),
                            round(float(agg["sum_kwh"] or 0.0), 6) + 0.0,
                            round(float(agg["sum_wh"] or 0.0), 3) + 0.0,
                            cnt,
                            expected,
                            is_complete,
                            status,
                            settled,
                            ts_now,
                        ),
                    )
                conn.commit()
                return len(rows_to_insert), len(affected)
            finally:
                conn.close()

    def upsert_portal_daily_fallback(
        self,
        vertrags_id: int,
        metering_point: str,
        daily_items: list[dict[str, Any]],
        settling_hour: int = 12,
        now: datetime | None = None,
    ) -> int:
        """Store portal-provided daily buckets without overwriting richer qh_rollup days."""
        if not daily_items or not metering_point:
            return 0
        ts_now = _utc_now_iso()
        ref_now = now or vienna_now()
        updated = 0
        with self._lock:
            conn = self._connect()
            try:
                for item in daily_items:
                    vday = str(item["vienna_day"])
                    ch = str(item["channel_type"])
                    existing = conn.execute(
                        "SELECT source FROM daily_totals WHERE metering_point=? AND channel_type=? AND vienna_day=?",
                        (metering_point, ch, vday),
                    ).fetchone()
                    if existing and existing["source"] == "qh_rollup":
                        continue
                    day_obj = date.fromisoformat(vday)
                    expected = intervals_in_vienna_day(day_obj)
                    settled = 1 if is_day_settled(day_obj, ref_now, settling_hour) else 0
                    conn.execute(
                        """
                        INSERT INTO daily_totals (
                            metering_point, channel_type, vienna_day, vertrags_id,
                            value_kwh, value_wh, intervals_count, expected_intervals,
                            is_complete, status, settled, source, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, 0, ?, 1, ?, ?, 'portal_day', ?)
                        ON CONFLICT(metering_point, channel_type, vienna_day) DO UPDATE SET
                            value_kwh=excluded.value_kwh,
                            value_wh=excluded.value_wh,
                            status=excluded.status,
                            settled=excluded.settled,
                            updated_at=excluded.updated_at
                        """,
                        (
                            metering_point,
                            ch,
                            vday,
                            int(vertrags_id),
                            float(item["value_kwh"]),
                            float(item["value_wh"]),
                            expected,
                            str(item.get("status") or "VALID"),
                            settled,
                            ts_now,
                        ),
                    )
                    updated += 1
                conn.commit()
                return updated
            finally:
                conn.close()

    def refresh_settled_flags(self, settling_hour: int = 12, now: datetime | None = None) -> None:
        """Promote previously provisional days to settled once settling_hour passes."""
        ref_now = now or vienna_now()
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    "SELECT DISTINCT vienna_day FROM daily_totals WHERE settled = 0"
                ).fetchall()
                to_settle = [
                    r["vienna_day"]
                    for r in rows
                    if is_day_settled(date.fromisoformat(r["vienna_day"]), ref_now, settling_hour)
                ]
                if to_settle:
                    placeholders = ",".join("?" for _ in to_settle)
                    conn.execute(f"UPDATE daily_totals SET settled = 1 WHERE vienna_day IN ({placeholders})", to_settle)
                    conn.execute(f"UPDATE intervals_15m SET settled = 1 WHERE vienna_day IN ({placeholders})", to_settle)
                    conn.commit()
            finally:
                conn.close()

    def upsert_ledger(self, vertrags_id: int, balances: list[dict[str, Any]]) -> int:
        if not balances:
            return 0
        now = _utc_now_iso()
        with self._lock:
            conn = self._connect()
            try:
                for b in balances:
                    conn.execute(
                        """
                        INSERT INTO account_ledger (
                            vertrags_id, document_number, entry_date, document_typ,
                            soll, haben, expire_date, book_entry_text, invoice_number,
                            raw_json, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(vertrags_id, document_number, entry_date, document_typ) DO UPDATE SET
                            soll=excluded.soll,
                            haben=excluded.haben,
                            expire_date=excluded.expire_date,
                            book_entry_text=excluded.book_entry_text,
                            invoice_number=excluded.invoice_number,
                            raw_json=excluded.raw_json,
                            updated_at=excluded.updated_at
                        """,
                        (
                            int(vertrags_id),
                            str(b.get("documentNumber") or "").strip(),
                            str(b.get("entryDate") or "").strip(),
                            str(b.get("documentTyp") or "").strip(),
                            _safe_float(b.get("soll")),
                            _safe_float(b.get("haben")),
                            str(b.get("expireDate") or "").strip(),
                            str(b.get("bookEntryText") or "").strip(),
                            str(b.get("invoicenumber") or "").strip(),
                            json.dumps(b, ensure_ascii=False),
                            now,
                        ),
                    )
                conn.commit()
                return len(balances)
            finally:
                conn.close()

    def upsert_invoices(self, vertrags_id: int, invoices: list[dict[str, Any]]) -> int:
        if not invoices:
            return 0
        now = _utc_now_iso()
        with self._lock:
            conn = self._connect()
            try:
                for idx, inv in enumerate(invoices):
                    inv_num = str(inv.get("invoiceNumber") or inv.get("invoicenumber") or inv.get("number") or "").strip()
                    inv_date = str(inv.get("invoiceDate") or inv.get("date") or "").strip()
                    key = inv_num or f"{inv_date}_{idx}"
                    conn.execute(
                        """
                        INSERT INTO invoices (
                            vertrags_id, invoice_key, invoice_number, invoice_date,
                            period_from, period_to, total_usage, amount, raw_json, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(vertrags_id, invoice_key) DO UPDATE SET
                            invoice_number=excluded.invoice_number,
                            invoice_date=excluded.invoice_date,
                            period_from=excluded.period_from,
                            period_to=excluded.period_to,
                            total_usage=excluded.total_usage,
                            amount=excluded.amount,
                            raw_json=excluded.raw_json,
                            updated_at=excluded.updated_at
                        """,
                        (
                            int(vertrags_id),
                            key,
                            inv_num,
                            inv_date,
                            str(inv.get("invoiceTimelineFrom") or "").strip(),
                            str(inv.get("invoiceTimelineTo") or "").strip(),
                            _safe_float(inv.get("totalUsage")) if inv.get("totalUsage") is not None else None,
                            _safe_float(inv.get("amount") if inv.get("amount") is not None else inv.get("totalAmount"))
                            if (inv.get("amount") is not None or inv.get("totalAmount") is not None) else None,
                            json.dumps(inv, ensure_ascii=False),
                            now,
                        ),
                    )
                conn.commit()
                return len(invoices)
            finally:
                conn.close()

    def upsert_requests(self, vertrags_id: int, requests_list: list[dict[str, Any]]) -> int:
        now = _utc_now_iso()
        with self._lock:
            conn = self._connect()
            try:
                for idx, req in enumerate(requests_list):
                    rid = str(req.get("id") or req.get("cmrequestId") or req.get("inquiryNumber") or f"req_{idx}")
                    conn.execute(
                        """
                        INSERT INTO data_requests (
                            vertrags_id, request_id, tab_status, release_type,
                            meter_point_number, inquiry_name, metering_interval,
                            start_date, end_date, purpose, raw_json, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(vertrags_id, request_id) DO UPDATE SET
                            tab_status=excluded.tab_status,
                            release_type=excluded.release_type,
                            meter_point_number=excluded.meter_point_number,
                            inquiry_name=excluded.inquiry_name,
                            metering_interval=excluded.metering_interval,
                            start_date=excluded.start_date,
                            end_date=excluded.end_date,
                            purpose=excluded.purpose,
                            raw_json=excluded.raw_json,
                            updated_at=excluded.updated_at
                        """,
                        (
                            int(vertrags_id),
                            rid,
                            int(req.get("_tab", req.get("status", 0)) or 0),
                            str(req.get("releaseType") or "").strip(),
                            str(req.get("meterPointNumber") or "").strip(),
                            str(req.get("inquiryName") or "").strip(),
                            str(req.get("meteringIntervall") or "").strip(),
                            str(req.get("start") or "").strip(),
                            str(req.get("end") or "").strip(),
                            str(req.get("purpose") or "").strip(),
                            json.dumps(req, ensure_ascii=False),
                            now,
                        ),
                    )
                conn.commit()
                return len(requests_list)
            finally:
                conn.close()

    def upsert_messages(self, vertrags_id: int, threads: list[dict[str, Any]]) -> int:
        now = _utc_now_iso()
        with self._lock:
            conn = self._connect()
            try:
                for idx, t in enumerate(threads):
                    tid = str(t.get("threadId") or f"thread_{idx}")
                    conn.execute(
                        """
                        INSERT INTO messages (
                            vertrags_id, thread_id, subject, category, created_at,
                            is_unread, raw_json, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(vertrags_id, thread_id) DO UPDATE SET
                            subject=excluded.subject,
                            category=excluded.category,
                            created_at=excluded.created_at,
                            is_unread=excluded.is_unread,
                            raw_json=excluded.raw_json,
                            updated_at=excluded.updated_at
                        """,
                        (
                            int(vertrags_id),
                            tid,
                            str(t.get("subject") or "").strip(),
                            str(t.get("category") or "").strip(),
                            str(t.get("createdAt") or "").strip(),
                            1 if t.get("_unread") else 0,
                            json.dumps(t, ensure_ascii=False),
                            now,
                        ),
                    )
                conn.commit()
                return len(threads)
            finally:
                conn.close()

    # ---- Sync Runs ----

    def start_sync_run(self, trigger: str = "scheduled") -> int:
        with self._lock:
            conn = self._connect()
            try:
                cur = conn.execute(
                    "INSERT INTO sync_runs (started_at, trigger, status) VALUES (?, ?, 'running')",
                    (_utc_now_iso(), trigger),
                )
                conn.commit()
                return int(cur.lastrowid or 0)
            finally:
                conn.close()

    def finish_sync_run(
        self,
        run_id: int,
        status: str,
        intervals_upserted: int = 0,
        days_updated: int = 0,
        message: str = "",
        details: dict[str, Any] | None = None,
    ) -> None:
        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    """
                    UPDATE sync_runs
                    SET finished_at=?, status=?, intervals_upserted=?, days_updated=?,
                        message=?, details_json=?
                    WHERE id=?
                    """,
                    (
                        _utc_now_iso(),
                        status,
                        int(intervals_upserted),
                        int(days_updated),
                        message[:500],
                        json.dumps(details or {}, ensure_ascii=False),
                        int(run_id),
                    ),
                )
                conn.commit()
            finally:
                conn.close()

    def get_sync_runs(self, limit: int = 20) -> list[dict[str, Any]]:
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    "SELECT * FROM sync_runs ORDER BY id DESC LIMIT ?", (max(1, min(limit, 100)),)
                ).fetchall()
                out = []
                for r in rows:
                    d = dict(r)
                    try:
                        d["details"] = json.loads(d.pop("details_json") or "{}")
                    except ValueError:
                        d["details"] = {}
                    out.append(d)
                return out
            finally:
                conn.close()

    # ---- Query Helpers ----

    def list_assets_with_metering_points(self) -> list[dict[str, Any]]:
        with self._lock:
            conn = self._connect()
            try:
                assets = conn.execute("SELECT * FROM assets ORDER BY vertrags_id ASC").fetchall()
                mps = conn.execute("SELECT * FROM metering_points ORDER BY metering_point ASC").fetchall()
                mp_by_vid: dict[int, list[dict[str, Any]]] = {}
                for row in mps:
                    d = dict(row)
                    d["tariff_names"] = json.loads(d.pop("tariff_names_json") or "[]")
                    d.pop("raw_json", None)
                    d["smart_meter"] = bool(d["smart_meter"])
                    d["type_label"] = "Erzeugung" if d["metering_point_type"] == "O" else "Verbrauch"
                    d["energy_type_label"] = ENERGY_TYPES.get(d["energie_art"], d["energie_art"])
                    mp_by_vid.setdefault(int(d["vertrags_id"]), []).append(d)

                result: list[dict[str, Any]] = []
                for row in assets:
                    d = dict(row)
                    d["tariff_names"] = json.loads(d.pop("tariff_names_json") or "[]")
                    d["contact"] = json.loads(d.pop("contact_json") or "{}")
                    d.pop("raw_json", None)
                    d["is_smart_meter"] = bool(d["is_smart_meter"])
                    d["is_producer"] = bool(d["is_producer"])
                    d["is_active"] = bool(d["is_active"])
                    d["is_contract_finished"] = bool(d["is_contract_finished"])
                    d["energy_type_label"] = ENERGY_TYPES.get(d["eart"], d["eart"])
                    d["next_payoff_label"] = _next_payoff_label(d.get("next_payoff"))
                    d["metering_points"] = mp_by_vid.get(int(d["vertrags_id"]), [])
                    result.append(d)
                return result
            finally:
                conn.close()

    def get_default_metering_point(self) -> str | None:
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT metering_point FROM metering_points ORDER BY metering_point ASC LIMIT 1"
                ).fetchone()
                return str(row["metering_point"]) if row else None
            finally:
                conn.close()

    def has_any_intervals(self, metering_point: str) -> bool:
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT 1 FROM intervals_15m WHERE metering_point = ? LIMIT 1",
                    (metering_point,),
                ).fetchone()
                return row is not None
            finally:
                conn.close()

    def get_channels_for_metering_point(self, metering_point: str) -> list[dict[str, str]]:
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    """
                    SELECT DISTINCT channel_type FROM (
                        SELECT channel_type FROM intervals_15m WHERE metering_point = ?
                        UNION
                        SELECT channel_type FROM daily_totals WHERE metering_point = ?
                    ) ORDER BY channel_type ASC
                    """,
                    (metering_point, metering_point),
                ).fetchall()
                return [
                    {
                        "code": r["channel_type"],
                        "label": CHANNEL_LABELS.get(r["channel_type"], r["channel_type"]),
                    }
                    for r in rows
                ]
            finally:
                conn.close()

    def get_intervals(
        self,
        metering_point: str,
        date_from: str | None = None,
        date_to: str | None = None,
        channel_type: str = OBIS_MEASURED_CONSUMPTION,
        limit: int = 50000,
    ) -> list[dict[str, Any]]:
        clauses = ["metering_point = ?", "channel_type = ?"]
        params: list[Any] = [metering_point, channel_type]
        if date_from:
            clauses.append("vienna_day >= ?")
            params.append(date_from)
        if date_to:
            clauses.append("vienna_day <= ?")
            params.append(date_to)
        params.append(max(1, min(limit, 100000)))
        sql = f"""
            SELECT metering_point, channel_type, interval_start_local, interval_end_local,
                   interval_end_utc, vienna_day, value_kwh, value_wh, level, status, settled
            FROM intervals_15m
            WHERE {' AND '.join(clauses)}
            ORDER BY interval_end_utc ASC
            LIMIT ?
        """
        with self._lock:
            conn = self._connect()
            try:
                return [
                    {
                        **dict(r),
                        "settled": bool(r["settled"]),
                        "power_kw": round(float(r["value_kwh"]) * 4.0, 4) + 0.0,
                    }
                    for r in conn.execute(sql, params).fetchall()
                ]
            finally:
                conn.close()

    def get_daily_totals(
        self,
        metering_point: str,
        date_from: str | None = None,
        date_to: str | None = None,
        channel_type: str = OBIS_MEASURED_CONSUMPTION,
    ) -> list[dict[str, Any]]:
        clauses = ["metering_point = ?", "channel_type = ?"]
        params: list[Any] = [metering_point, channel_type]
        if date_from:
            clauses.append("vienna_day >= ?")
            params.append(date_from)
        if date_to:
            clauses.append("vienna_day <= ?")
            params.append(date_to)
        sql = f"""
            SELECT metering_point, channel_type, vienna_day, value_kwh, value_wh,
                   intervals_count, expected_intervals, is_complete, status, settled, source
            FROM daily_totals
            WHERE {' AND '.join(clauses)}
            ORDER BY vienna_day ASC
        """
        with self._lock:
            conn = self._connect()
            try:
                return [
                    {
                        **dict(r),
                        "is_complete": bool(r["is_complete"]),
                        "settled": bool(r["settled"]),
                    }
                    for r in conn.execute(sql, params).fetchall()
                ]
            finally:
                conn.close()

    def get_monthly_totals(
        self,
        metering_point: str,
        channel_type: str = OBIS_MEASURED_CONSUMPTION,
    ) -> list[dict[str, Any]]:
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    """
                    SELECT
                        substr(vienna_day, 1, 7) AS month,
                        ROUND(SUM(value_kwh), 4) AS value_kwh,
                        ROUND(SUM(value_wh), 2) AS value_wh,
                        COUNT(*) AS days_count,
                        SUM(is_complete) AS complete_days,
                        ROUND(AVG(value_kwh), 4) AS avg_daily_kwh,
                        ROUND(MAX(value_kwh), 4) AS max_daily_kwh
                    FROM daily_totals
                    WHERE metering_point = ? AND channel_type = ?
                    GROUP BY substr(vienna_day, 1, 7)
                    ORDER BY month ASC
                    """,
                    (metering_point, channel_type),
                ).fetchall()
                return [dict(r) for r in rows]
            finally:
                conn.close()

    def get_analytics_profile(
        self,
        metering_point: str,
        days: int = 30,
        channel_type: str = OBIS_MEASURED_CONSUMPTION,
        tariff: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Compute hourly load curve (weekday vs weekend), peak demand, baseload & cost estimates."""
        today = vienna_now().date()
        since = (today - timedelta(days=max(1, min(days, 365)))).isoformat()
        intervals = self.get_intervals(metering_point, date_from=since, channel_type=channel_type)
        daily = self.get_daily_totals(metering_point, date_from=since, channel_type=channel_type)

        hour_all: dict[int, list[float]] = {h: [] for h in range(24)}
        hour_weekday: dict[int, list[float]] = {h: [] for h in range(24)}
        hour_weekend: dict[int, list[float]] = {h: [] for h in range(24)}
        peak_interval: dict[str, Any] | None = None
        min_kw_values: list[float] = []

        for row in intervals:
            kw = float(row["power_kw"])
            dt = datetime.fromisoformat(row["interval_start_local"])
            h = dt.hour
            hour_all[h].append(kw)
            if dt.weekday() < 5:
                hour_weekday[h].append(kw)
            else:
                hour_weekend[h].append(kw)
            if kw > 0:
                min_kw_values.append(kw)
            if peak_interval is None or kw > peak_interval["power_kw"]:
                peak_interval = {
                    "power_kw": kw,
                    "value_kwh": row["value_kwh"],
                    "interval_start_local": row["interval_start_local"],
                    "interval_end_local": row["interval_end_local"],
                }

        def _avg(vals: list[float]) -> float:
            return round(sum(vals) / len(vals), 4) if vals else 0.0

        hourly_profile = [
            {
                "hour": h,
                "label": f"{h:02d}:00",
                "avg_kw": _avg(hour_all[h]),
                "weekday_kw": _avg(hour_weekday[h]),
                "weekend_kw": _avg(hour_weekend[h]),
            }
            for h in range(24)
        ]

        # Baseload = 5th percentile of non-zero 15-min kW readings
        baseload_kw = 0.0
        if min_kw_values:
            min_kw_values.sort()
            p5_idx = max(0, int(len(min_kw_values) * 0.05))
            baseload_kw = round(min_kw_values[p5_idx], 4)

        complete_days = [d for d in daily if d["is_complete"]]
        avg_daily_kwh = (
            round(sum(d["value_kwh"] for d in complete_days) / len(complete_days), 4)
            if complete_days
            else (round(sum(d["value_kwh"] for d in daily) / len(daily), 4) if daily else 0.0)
        )
        total_period_kwh = round(sum(d["value_kwh"] for d in daily), 4)
        projected_monthly_kwh = round(avg_daily_kwh * 30.4375, 2)
        projected_yearly_kwh = round(avg_daily_kwh * 365.25, 2)

        cost_estimate: dict[str, Any] = {}
        if tariff:
            e_price = _safe_float(tariff.get("energy_price_eur_kwh"), 0.16)
            g_price = _safe_float(tariff.get("grid_price_eur_kwh"), 0.08)
            fixed_m = _safe_float(tariff.get("fixed_monthly_eur"), 12.0)
            vat_mult = 1.0 + (_safe_float(tariff.get("vat_percent"), 20.0) / 100.0)
            unit_gross = (e_price + g_price) * vat_mult
            fixed_gross = fixed_m * vat_mult
            cost_estimate = {
                "currency": tariff.get("currency", "EUR"),
                "gross_eur_per_kwh": round(unit_gross, 4),
                "fixed_monthly_gross_eur": round(fixed_gross, 2),
                "projected_monthly_eur": round(projected_monthly_kwh * unit_gross + fixed_gross, 2),
                "projected_yearly_eur": round(projected_yearly_kwh * unit_gross + fixed_gross * 12.0, 2),
                "period_variable_eur": round(total_period_kwh * unit_gross, 2),
            }

        return {
            "metering_point": metering_point,
            "channel_type": channel_type,
            "days": days,
            "intervals_analyzed": len(intervals),
            "days_analyzed": len(daily),
            "total_period_kwh": total_period_kwh,
            "avg_daily_kwh": avg_daily_kwh,
            "baseload_kw": baseload_kw,
            "baseload_w": round(baseload_kw * 1000.0, 1),
            "peak_interval": peak_interval,
            "projected_monthly_kwh": projected_monthly_kwh,
            "projected_yearly_kwh": projected_yearly_kwh,
            "hourly_profile": hourly_profile,
            "cost_estimate": cost_estimate,
        }

    def get_metering_point_summary(self, metering_point: str) -> dict[str, Any]:
        """Compute KPI summary per metering point (consumption + optional production)."""
        today = vienna_now().date()
        month_prefix = today.strftime("%Y-%m")
        year_prefix = today.strftime("%Y")
        d7 = (today - timedelta(days=7)).isoformat()
        d30 = (today - timedelta(days=30)).isoformat()

        def _channel_stats(ch: str) -> dict[str, Any] | None:
            with self._lock:
                conn = self._connect()
                try:
                    total_row = conn.execute(
                        """
                        SELECT COUNT(*) AS cnt, ROUND(SUM(value_kwh), 4) AS total_kwh,
                               MIN(vienna_day) AS first_day, MAX(vienna_day) AS last_day
                        FROM daily_totals WHERE metering_point = ? AND channel_type = ?
                        """,
                        (metering_point, ch),
                    ).fetchone()
                    if not total_row or int(total_row["cnt"] or 0) == 0:
                        return None

                    latest_settled = conn.execute(
                        """
                        SELECT vienna_day, value_kwh, value_wh, intervals_count, is_complete, status, settled
                        FROM daily_totals
                        WHERE metering_point = ? AND channel_type = ? AND is_complete = 1 AND settled = 1
                        ORDER BY vienna_day DESC LIMIT 1
                        """,
                        (metering_point, ch),
                    ).fetchone()
                    latest_any = conn.execute(
                        """
                        SELECT vienna_day, value_kwh, value_wh, intervals_count, is_complete, status, settled
                        FROM daily_totals
                        WHERE metering_point = ? AND channel_type = ?
                        ORDER BY vienna_day DESC LIMIT 1
                        """,
                        (metering_point, ch),
                    ).fetchone()
                    latest_15m = conn.execute(
                        """
                        SELECT interval_start_local, interval_end_local, interval_end_utc,
                               value_kwh, value_wh, level, status, settled
                        FROM intervals_15m
                        WHERE metering_point = ? AND channel_type = ?
                        ORDER BY interval_end_utc DESC LIMIT 1
                        """,
                        (metering_point, ch),
                    ).fetchone()
                    month_kwh = conn.execute(
                        "SELECT ROUND(COALESCE(SUM(value_kwh), 0), 4) FROM daily_totals WHERE metering_point=? AND channel_type=? AND vienna_day LIKE ?",
                        (metering_point, ch, f"{month_prefix}%"),
                    ).fetchone()[0]
                    year_kwh = conn.execute(
                        "SELECT ROUND(COALESCE(SUM(value_kwh), 0), 4) FROM daily_totals WHERE metering_point=? AND channel_type=? AND vienna_day LIKE ?",
                        (metering_point, ch, f"{year_prefix}%"),
                    ).fetchone()[0]
                    rolling_7d = conn.execute(
                        "SELECT ROUND(COALESCE(SUM(value_kwh), 0), 4) FROM daily_totals WHERE metering_point=? AND channel_type=? AND vienna_day >= ?",
                        (metering_point, ch, d7),
                    ).fetchone()[0]
                    rolling_30d = conn.execute(
                        "SELECT ROUND(COALESCE(SUM(value_kwh), 0), 4) FROM daily_totals WHERE metering_point=? AND channel_type=? AND vienna_day >= ?",
                        (metering_point, ch, d30),
                    ).fetchone()[0]
                    peak_30d = conn.execute(
                        "SELECT ROUND(COALESCE(MAX(value_kwh) * 4.0, 0), 4) FROM intervals_15m WHERE metering_point=? AND channel_type=? AND vienna_day >= ?",
                        (metering_point, ch, d30),
                    ).fetchone()[0]
                    intervals_total = conn.execute(
                        "SELECT COUNT(*) FROM intervals_15m WHERE metering_point=? AND channel_type=?",
                        (metering_point, ch),
                    ).fetchone()[0]

                    return {
                        "channel_type": ch,
                        "label": CHANNEL_LABELS.get(ch, ch),
                        "total_archived_kwh": float(total_row["total_kwh"] or 0.0),
                        "days_stored": int(total_row["cnt"] or 0),
                        "intervals_stored": int(intervals_total or 0),
                        "first_day": total_row["first_day"],
                        "last_day": total_row["last_day"],
                        "month_to_date_kwh": float(month_kwh or 0.0),
                        "year_to_date_kwh": float(year_kwh or 0.0),
                        "rolling_7d_kwh": float(rolling_7d or 0.0),
                        "rolling_30d_kwh": float(rolling_30d or 0.0),
                        "peak_power_30d_kw": float(peak_30d or 0.0),
                        "latest_settled_day": dict(latest_settled) if latest_settled else None,
                        "latest_day": dict(latest_any) if latest_any else None,
                        "latest_15m": dict(latest_15m) if latest_15m else None,
                    }
                finally:
                    conn.close()

        return {
            "metering_point": metering_point,
            "consumption": _channel_stats(OBIS_MEASURED_CONSUMPTION),
            "production": _channel_stats(OBIS_MEASURED_PRODUCTION),
        }

    def get_ledger(self, vertrags_id: int | None = None, year: str | None = None) -> list[dict[str, Any]]:
        clauses: list[str] = []
        params: list[Any] = []
        if vertrags_id is not None:
            clauses.append("vertrags_id = ?")
            params.append(int(vertrags_id))
        if year:
            clauses.append("entry_date LIKE ?")
            params.append(f"{year}%")
        where = f"WHERE {' AND '.join(clauses)}" if clauses else ""
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    f"""
                    SELECT vertrags_id, document_number, entry_date, document_typ,
                           soll, haben, expire_date, book_entry_text, invoice_number
                    FROM account_ledger {where}
                    ORDER BY entry_date DESC, document_number DESC
                    """,
                    params,
                ).fetchall()
                return [dict(r) for r in rows]
            finally:
                conn.close()

    def get_invoices(self, vertrags_id: int | None = None) -> list[dict[str, Any]]:
        with self._lock:
            conn = self._connect()
            try:
                if vertrags_id is not None:
                    rows = conn.execute(
                        "SELECT * FROM invoices WHERE vertrags_id = ? ORDER BY invoice_date DESC",
                        (int(vertrags_id),),
                    ).fetchall()
                else:
                    rows = conn.execute("SELECT * FROM invoices ORDER BY invoice_date DESC").fetchall()
                out = []
                for r in rows:
                    d = dict(r)
                    d.pop("raw_json", None)
                    out.append(d)
                return out
            finally:
                conn.close()

    def get_requests(self, vertrags_id: int | None = None) -> list[dict[str, Any]]:
        with self._lock:
            conn = self._connect()
            try:
                if vertrags_id is not None:
                    rows = conn.execute(
                        "SELECT * FROM data_requests WHERE vertrags_id = ? ORDER BY tab_status ASC, start_date DESC",
                        (int(vertrags_id),),
                    ).fetchall()
                else:
                    rows = conn.execute(
                        "SELECT * FROM data_requests ORDER BY tab_status ASC, start_date DESC"
                    ).fetchall()
                out = []
                for r in rows:
                    d = dict(r)
                    d.pop("raw_json", None)
                    out.append(d)
                return out
            finally:
                conn.close()

    def get_messages(self, vertrags_id: int | None = None) -> list[dict[str, Any]]:
        with self._lock:
            conn = self._connect()
            try:
                if vertrags_id is not None:
                    rows = conn.execute(
                        "SELECT * FROM messages WHERE vertrags_id = ? ORDER BY created_at DESC",
                        (int(vertrags_id),),
                    ).fetchall()
                else:
                    rows = conn.execute("SELECT * FROM messages ORDER BY created_at DESC").fetchall()
                out = []
                for r in rows:
                    d = dict(r)
                    d["is_unread"] = bool(d["is_unread"])
                    d.pop("raw_json", None)
                    out.append(d)
                return out
            finally:
                conn.close()

    def get_hourly_statistics(
        self,
        metering_point: str,
        channel_type: str = OBIS_MEASURED_CONSUMPTION,
        settled_only: bool = True,
    ) -> list[dict[str, Any]]:
        """Build hourly cumulative energy series for Home Assistant Energy Dashboard."""
        clause = "AND settled = 1" if settled_only else ""
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    f"""
                    SELECT
                        substr(interval_start_local, 1, 13) || ':00:00' || substr(interval_start_local, 20) AS hour_start,
                        ROUND(SUM(value_kwh), 6) AS state_kwh,
                        COUNT(*) AS intervals
                    FROM intervals_15m
                    WHERE metering_point = ? AND channel_type = ? {clause}
                    GROUP BY hour_start
                    ORDER BY MIN(interval_end_utc) ASC
                    """,
                    (metering_point, channel_type),
                ).fetchall()
                running_sum = 0.0
                out: list[dict[str, Any]] = []
                for r in rows:
                    state = float(r["state_kwh"] or 0.0)
                    running_sum = round(running_sum + state, 6)
                    out.append(
                        {
                            "start": r["hour_start"],
                            "state": state,
                            "sum": running_sum,
                            "intervals": int(r["intervals"]),
                        }
                    )
                return out
            finally:
                conn.close()

    def get_db_counts(self) -> dict[str, Any]:
        with self._lock:
            conn = self._connect()
            try:
                counts = {}
                for tbl in ("assets", "metering_points", "intervals_15m", "daily_totals", "account_ledger", "invoices", "data_requests", "messages"):
                    counts[tbl] = int(conn.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0])
                counts["db_size_bytes"] = self.db_path.stat().st_size if self.db_path.is_file() else 0
                return counts
            finally:
                conn.close()

    # ---- CSV Formatting ----

    @staticmethod
    def to_csv(rows: list[dict[str, Any]], fieldnames: list[str], delimiter: str = ";") -> str:
        buf = io.StringIO()
        writer = csv.DictWriter(buf, fieldnames=fieldnames, delimiter=delimiter, extrasaction="ignore")
        writer.writeheader()
        for row in rows:
            writer.writerow(row)
        return buf.getvalue()
__SM_PORTAL_EOF_DATABASE_PY__
  cat <<'__SM_PORTAL_EOF_EXPORTERS_PY__' >"${APP_DIR}/app/exporters.py"
"""Built-in exporters: Home Assistant MQTT Discovery, Prometheus /metrics, InfluxDB, HA REST summary.

Zero PyPI dependencies: uses pure Python standard library sockets/SSL/urllib.
"""

from __future__ import annotations

from datetime import datetime, timezone
import json
import logging
import re
import socket
import ssl
import struct
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
import urllib.request

from .database import SmartMeterDB
from .portal_client import OBIS_MEASURED_CONSUMPTION, OBIS_MEASURED_PRODUCTION

LOGGER = logging.getLogger(__name__)


def _slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "_", text.lower()).strip("_") or "meter"


# ---------------------------------------------------------------------------
# Minimal Pure-Stdlib MQTT 3.1.1 Publisher (QoS 0, Retain, Auth, Optional TLS)
# ---------------------------------------------------------------------------


def _mqtt_encode_remaining_length(length: int) -> bytes:
    out = bytearray()
    while True:
        byte = length % 128
        length //= 128
        if length > 0:
            byte |= 0x80
        out.append(byte)
        if length == 0:
            break
    return bytes(out)


def _mqtt_encode_str(s: str) -> bytes:
    b = s.encode("utf-8")
    return struct.pack("!H", len(b)) + b


class SimpleMqttClient:
    """Tiny, dependency-free MQTT 3.1.1 TCP/TLS publisher for Home Assistant Discovery."""

    def __init__(
        self,
        host: str,
        port: int = 1883,
        username: str = "",
        password: str = "",
        use_tls: bool = False,
        client_id: str = "smartmeter-portal",
        timeout: float = 10.0,
    ) -> None:
        self.host = host.strip()
        self.port = int(port or (8883 if use_tls else 1883))
        self.username = username
        self.password = password
        self.use_tls = bool(use_tls)
        self.client_id = client_id or "smartmeter-portal"
        self.timeout = timeout
        self._sock: socket.socket | None = None

    def connect(self) -> None:
        raw = socket.create_connection((self.host, self.port), timeout=self.timeout)
        if self.use_tls:
            ctx = ssl.create_default_context()
            raw = ctx.wrap_socket(raw, server_hostname=self.host)
        raw.settimeout(self.timeout)
        self._sock = raw

        connect_flags = 0x02  # Clean Session
        payload = bytearray(_mqtt_encode_str(self.client_id))
        if self.username:
            connect_flags |= 0x80
            payload.extend(_mqtt_encode_str(self.username))
            if self.password:
                connect_flags |= 0x40
                payload.extend(_mqtt_encode_str(self.password))

        variable_header = (
            _mqtt_encode_str("MQTT")
            + bytes([4, connect_flags])
            + struct.pack("!H", 30)  # keepalive 30s
        )
        remaining = variable_header + bytes(payload)
        packet = bytes([0x10]) + _mqtt_encode_remaining_length(len(remaining)) + remaining
        self._sock.sendall(packet)

        ack = self._recv_exact(4)
        if ack[0] != 0x20 or ack[1] != 0x02:
            raise RuntimeError(f"Unexpected MQTT CONNACK header: {ack.hex()}")
        if ack[3] != 0:
            reasons = {
                1: "unacceptable protocol version",
                2: "identifier rejected",
                3: "server unavailable",
                4: "bad username or password",
                5: "not authorized",
            }
            raise RuntimeError(f"MQTT broker refused connection: {reasons.get(ack[3], f'code {ack[3]}')}")

    def _recv_exact(self, n: int) -> bytes:
        assert self._sock is not None
        buf = bytearray()
        while len(buf) < n:
            chunk = self._sock.recv(n - len(buf))
            if not chunk:
                raise ConnectionError("MQTT broker closed connection unexpectedly.")
            buf.extend(chunk)
        return bytes(buf)

    def publish(self, topic: str, payload: str | bytes, retain: bool = True) -> None:
        if self._sock is None:
            raise RuntimeError("MQTT client is not connected.")
        data = payload.encode("utf-8") if isinstance(payload, str) else payload
        header_byte = 0x30 | (0x01 if retain else 0x00)
        body = _mqtt_encode_str(topic) + data
        packet = bytes([header_byte]) + _mqtt_encode_remaining_length(len(body)) + body
        self._sock.sendall(packet)

    def disconnect(self) -> None:
        if self._sock is not None:
            try:
                self._sock.sendall(b"\xe0\x00")
            except OSError:
                pass
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None

    def __enter__(self) -> "SimpleMqttClient":
        self.connect()
        return self

    def __exit__(self, *_exc: Any) -> None:
        self.disconnect()


def publish_homeassistant_mqtt(
    db: SmartMeterDB,
    config: dict[str, Any],
    secrets: dict[str, str],
    web_url: str = "",
) -> dict[str, Any]:
    """Publish Home Assistant MQTT Discovery configs + state payloads for all metering points."""
    mqtt_cfg = config.get("exporters", {}).get("mqtt", {})
    host = str(mqtt_cfg.get("host") or "").strip()
    if not host:
        raise ValueError("MQTT broker host is not configured.")

    disc_prefix = str(mqtt_cfg.get("discovery_prefix") or "homeassistant").strip().strip("/")
    topic_prefix = str(mqtt_cfg.get("topic_prefix") or "smartmeter_portal").strip().strip("/")
    retain = bool(mqtt_cfg.get("retain", True))
    assets = db.list_assets_with_metering_points()

    published_topics = 0
    with SimpleMqttClient(
        host=host,
        port=int(mqtt_cfg.get("port") or 1883),
        username=str(mqtt_cfg.get("username") or ""),
        password=str(secrets.get("mqtt_password") or ""),
        use_tls=bool(mqtt_cfg.get("use_tls", False)),
        client_id=str(mqtt_cfg.get("client_id") or "smartmeter-portal"),
    ) as client:
        avail_topic = f"{topic_prefix}/availability"
        client.publish(avail_topic, "online", retain=retain)
        published_topics += 1

        for asset in assets:
            vid = asset["vertrags_id"]
            for mp in asset.get("metering_points", []):
                zp = mp["metering_point"]
                slug = _slug(zp)
                summary = db.get_metering_point_summary(zp)
                cons = summary.get("consumption")
                prod = summary.get("production")

                state_topic = f"{topic_prefix}/{slug}/state"
                attr_topic = f"{topic_prefix}/{slug}/attributes"

                device_info: dict[str, Any] = {
                    "identifiers": [f"smartmeter_portal_{slug}", zp],
                    "name": f"Smart Meter {asset.get('assetnumber') or zp[-8:]}",
                    "manufacturer": mp.get("nb") or config.get("portal", {}).get("provider_name") or "Netzbetreiber",
                    "model": f"Smart Meter ({mp.get('sm_group_shortcut') or 'portal'})",
                    "serial_number": mp.get("serial_number") or zp,
                    "sw_version": "smartmeter-portal 1.0.0",
                }
                if web_url:
                    device_info["configuration_url"] = web_url

                latest_cons_day = (cons or {}).get("latest_settled_day") or (cons or {}).get("latest_day") or {}
                latest_cons_15m = (cons or {}).get("latest_15m") or {}
                latest_prod_day = (prod or {}).get("latest_settled_day") or (prod or {}).get("latest_day") or {}

                state_payload: dict[str, Any] = {
                    "consumption_total_kwh": (cons or {}).get("total_archived_kwh", 0.0),
                    "consumption_latest_day_kwh": latest_cons_day.get("value_kwh", 0.0),
                    "consumption_month_kwh": (cons or {}).get("month_to_date_kwh", 0.0),
                    "consumption_year_kwh": (cons or {}).get("year_to_date_kwh", 0.0),
                    "consumption_30d_kwh": (cons or {}).get("rolling_30d_kwh", 0.0),
                    "consumption_latest_15m_kwh": latest_cons_15m.get("value_kwh", 0.0),
                    "peak_power_30d_kw": (cons or {}).get("peak_power_30d_kw", 0.0),
                    "part_payment_eur": asset.get("part_payment", 0.0),
                    "account_balance_eur": asset.get("bank_balance", 0.0),
                }
                if prod:
                    state_payload["production_total_kwh"] = prod.get("total_archived_kwh", 0.0)
                    state_payload["production_latest_day_kwh"] = latest_prod_day.get("value_kwh", 0.0)
                    state_payload["production_month_kwh"] = prod.get("month_to_date_kwh", 0.0)

                attributes_payload = {
                    "vertrags_id": vid,
                    "anlagennummer": asset.get("assetnumber", ""),
                    "vertragsnummer": asset.get("contractnumber", ""),
                    "zaehlpunkt": zp,
                    "zaehlernummer": mp.get("serial_number", ""),
                    "stromlieferant": mp.get("el_name", ""),
                    "netzbetreiber": mp.get("nb", ""),
                    "lastprofil": mp.get("lastprofil_name") or mp.get("lastprofil_code", ""),
                    "smart_meter_gruppe": mp.get("sm_group_shortcut", ""),
                    "netznutzungsebene": mp.get("netznutzung_ebene"),
                    "netzverlustebene": mp.get("netzverlust_ebene"),
                    "abrechnungszeitraum_von": asset.get("billing_from", ""),
                    "abrechnungszeitraum_bis": asset.get("billing_to", ""),
                    "naechste_abrechnung": asset.get("next_payoff_label", ""),
                    "tarif": ", ".join(mp.get("tariff_names") or asset.get("tariff_names") or []),
                    "latest_day": latest_cons_day.get("vienna_day"),
                    "data_until": latest_cons_15m.get("interval_end_local"),
                    "synced_at": datetime.now(timezone.utc).isoformat(),
                }

                sensor_defs: list[tuple[str, str, str, str | None, str | None, str | None]] = [
                    ("consumption_total", "Total Archived Consumption", "kWh", "energy", "total_increasing", "consumption_total_kwh"),
                    ("consumption_latest_day", "Consumption Latest Day", "kWh", "energy", "total", "consumption_latest_day_kwh"),
                    ("consumption_month", "Consumption Current Month", "kWh", "energy", "total", "consumption_month_kwh"),
                    ("consumption_year", "Consumption Current Year", "kWh", "energy", "total", "consumption_year_kwh"),
                    ("consumption_30d", "Consumption Last 30 Days", "kWh", "energy", None, "consumption_30d_kwh"),
                    ("consumption_latest_15m", "Consumption Latest 15m", "kWh", "energy", None, "consumption_latest_15m_kwh"),
                    ("peak_power_30d", "Peak 15m Power (30d)", "kW", "power", "measurement", "peak_power_30d_kw"),
                    ("part_payment", "Monthly Installment (Teilzahlung)", "EUR", "monetary", None, "part_payment_eur"),
                    ("account_balance", "Account Balance", "EUR", "monetary", None, "account_balance_eur"),
                ]
                if prod:
                    sensor_defs.extend(
                        [
                            ("production_total", "Total Archived Feed-in", "kWh", "energy", "total_increasing", "production_total_kwh"),
                            ("production_latest_day", "Feed-in Latest Day", "kWh", "energy", "total", "production_latest_day_kwh"),
                            ("production_month", "Feed-in Current Month", "kWh", "energy", "total", "production_month_kwh"),
                        ]
                    )

                for key, name, unit, dev_class, state_class, json_key in sensor_defs:
                    uid = f"smartmeter_portal_{slug}_{key}"
                    disc_topic = f"{disc_prefix}/sensor/{uid}/config"
                    disc_payload: dict[str, Any] = {
                        "name": name,
                        "unique_id": uid,
                        "state_topic": state_topic,
                        "value_template": f"{{{{ value_json.{json_key} }}}}",
                        "json_attributes_topic": attr_topic,
                        "availability_topic": avail_topic,
                        "unit_of_measurement": unit,
                        "device": device_info,
                    }
                    if dev_class:
                        disc_payload["device_class"] = dev_class
                    if state_class:
                        disc_payload["state_class"] = state_class
                    client.publish(disc_topic, json.dumps(disc_payload, ensure_ascii=False), retain=retain)
                    published_topics += 1

                client.publish(state_topic, json.dumps(state_payload, ensure_ascii=False), retain=retain)
                client.publish(attr_topic, json.dumps(attributes_payload, ensure_ascii=False), retain=retain)
                published_topics += 2

    return {"ok": True, "published_topics": published_topics, "broker": f"{host}:{mqtt_cfg.get('port', 1883)}"}


# ---------------------------------------------------------------------------
# Prometheus /metrics Exposition Format
# ---------------------------------------------------------------------------


def _prom_escape(value: Any) -> str:
    s = str(value if value is not None else "")
    return s.replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def _prom_labels(labels: dict[str, Any]) -> str:
    parts = [f'{k}="{_prom_escape(v)}"' for k, v in labels.items()]
    return "{" + ",".join(parts) + "}"


def render_prometheus_metrics(db: SmartMeterDB, sync_status: dict[str, Any]) -> str:
    """Render Prometheus / OpenMetrics text format for all archived smart meter data."""
    lines: list[str] = [
        "# HELP smartmeter_portal_sync_up Whether the last smart meter portal sync succeeded (1=ok, 0=error).",
        "# TYPE smartmeter_portal_sync_up gauge",
        f"smartmeter_portal_sync_up {1 if sync_status.get('last_status') == 'ok' else 0}",
    ]
    if sync_status.get("last_success_ts"):
        lines.extend(
            [
                "# HELP smartmeter_portal_sync_last_success_timestamp_seconds Unix timestamp of last successful sync.",
                "# TYPE smartmeter_portal_sync_last_success_timestamp_seconds gauge",
                f"smartmeter_portal_sync_last_success_timestamp_seconds {sync_status['last_success_ts']:.0f}",
            ]
        )

    assets = db.list_assets_with_metering_points()
    lines.extend(
        [
            "# HELP smartmeter_portal_info Contract and metering point metadata.",
            "# TYPE smartmeter_portal_info gauge",
            "# HELP smartmeter_portal_part_payment_eur Monthly installment (Teilzahlung) in EUR.",
            "# TYPE smartmeter_portal_part_payment_eur gauge",
            "# HELP smartmeter_portal_account_balance_eur Current utility account balance in EUR.",
            "# TYPE smartmeter_portal_account_balance_eur gauge",
            "# HELP smartmeter_portal_energy_total_kwh Total archived energy in kWh.",
            "# TYPE smartmeter_portal_energy_total_kwh counter",
            "# HELP smartmeter_portal_energy_latest_day_kwh Energy of the latest settled/available day in kWh.",
            "# TYPE smartmeter_portal_energy_latest_day_kwh gauge",
            "# HELP smartmeter_portal_energy_month_kwh Month-to-date energy in kWh.",
            "# TYPE smartmeter_portal_energy_month_kwh gauge",
            "# HELP smartmeter_portal_energy_year_kwh Year-to-date energy in kWh.",
            "# TYPE smartmeter_portal_energy_year_kwh gauge",
            "# HELP smartmeter_portal_energy_30d_kwh Rolling 30-day energy in kWh.",
            "# TYPE smartmeter_portal_energy_30d_kwh gauge",
            "# HELP smartmeter_portal_energy_latest_15m_kwh Energy of the newest 15-minute interval in kWh.",
            "# TYPE smartmeter_portal_energy_latest_15m_kwh gauge",
            "# HELP smartmeter_portal_peak_power_30d_kw Peak 15-minute average power over last 30 days in kW.",
            "# TYPE smartmeter_portal_peak_power_30d_kw gauge",
            "# HELP smartmeter_portal_intervals_stored_total Number of 15-minute intervals archived.",
            "# TYPE smartmeter_portal_intervals_stored_total gauge",
        ]
    )

    for asset in assets:
        base_asset_lbl = _prom_labels(
            {
                "vertrags_id": asset["vertrags_id"],
                "anlagennummer": asset["assetnumber"],
                "vertragsnummer": asset["contractnumber"],
            }
        )
        lines.append(f"smartmeter_portal_part_payment_eur{base_asset_lbl} {asset['part_payment']:.2f}")
        lines.append(f"smartmeter_portal_account_balance_eur{base_asset_lbl} {asset['bank_balance']:.2f}")

        for mp in asset.get("metering_points", []):
            zp = mp["metering_point"]
            info_lbl = _prom_labels(
                {
                    "vertrags_id": asset["vertrags_id"],
                    "anlagennummer": asset["assetnumber"],
                    "vertragsnummer": asset["contractnumber"],
                    "zaehlpunkt": zp,
                    "zaehlernummer": mp["serial_number"],
                    "lieferant": mp["el_name"],
                    "netzbetreiber": mp["nb"],
                    "lastprofil": mp["lastprofil_code"],
                    "sm_gruppe": mp["sm_group_shortcut"],
                }
            )
            lines.append(f"smartmeter_portal_info{info_lbl} 1")

            summary = db.get_metering_point_summary(zp)
            for direction, key in (("consumption", "consumption"), ("production", "production")):
                st = summary.get(key)
                if not st:
                    continue
                lbl = _prom_labels(
                    {
                        "zaehlpunkt": zp,
                        "anlagennummer": asset["assetnumber"],
                        "direction": direction,
                        "channel": st["channel_type"],
                    }
                )
                latest_day = st.get("latest_settled_day") or st.get("latest_day") or {}
                latest_15m = st.get("latest_15m") or {}
                lines.append(f"smartmeter_portal_energy_total_kwh{lbl} {st['total_archived_kwh']:.6f}")
                lines.append(f"smartmeter_portal_energy_latest_day_kwh{lbl} {float(latest_day.get('value_kwh') or 0.0):.6f}")
                lines.append(f"smartmeter_portal_energy_month_kwh{lbl} {st['month_to_date_kwh']:.6f}")
                lines.append(f"smartmeter_portal_energy_year_kwh{lbl} {st['year_to_date_kwh']:.6f}")
                lines.append(f"smartmeter_portal_energy_30d_kwh{lbl} {st['rolling_30d_kwh']:.6f}")
                lines.append(f"smartmeter_portal_energy_latest_15m_kwh{lbl} {float(latest_15m.get('value_kwh') or 0.0):.6f}")
                lines.append(f"smartmeter_portal_peak_power_30d_kw{lbl} {st['peak_power_30d_kw']:.4f}")
                lines.append(f"smartmeter_portal_intervals_stored_total{lbl} {st['intervals_stored']}")

    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# InfluxDB Line Protocol Push (v2 /api/v2/write and v1 /write)
# ---------------------------------------------------------------------------


def _influx_esc_tag(value: Any) -> str:
    return (
        str(value or "")
        .replace("\\", "\\\\")
        .replace(",", "\\,")
        .replace("=", "\\=")
        .replace(" ", "\\ ")
    )


def _iso_to_ns(iso_utc: str) -> int:
    s = iso_utc.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    dt = datetime.fromisoformat(s)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp() * 1_000_000_000)


def build_influxdb_lines(
    db: SmartMeterDB,
    measurement: str = "smartmeter_energy",
    date_from: str | None = None,
) -> list[str]:
    """Generate InfluxDB line protocol points for 15-min intervals & contract state."""
    meas = _influx_esc_tag(measurement or "smartmeter_energy")
    lines: list[str] = []
    assets = db.list_assets_with_metering_points()
    now_ns = int(datetime.now(timezone.utc).timestamp() * 1_000_000_000)

    for asset in assets:
        for mp in asset.get("metering_points", []):
            zp = mp["metering_point"]
            for ch in (OBIS_MEASURED_CONSUMPTION, OBIS_MEASURED_PRODUCTION):
                direction = "production" if ch == OBIS_MEASURED_PRODUCTION else "consumption"
                rows = db.get_intervals(zp, date_from=date_from, channel_type=ch, limit=100000)
                for r in rows:
                    tags = (
                        f"zaehlpunkt={_influx_esc_tag(zp)},"
                        f"anlagennummer={_influx_esc_tag(asset['assetnumber'] or 'unknown')},"
                        f"direction={direction},"
                        f"channel={_influx_esc_tag(ch)},"
                        f"level={_influx_esc_tag(r['level'])}"
                    )
                    fields = (
                        f"value_kwh={float(r['value_kwh']):.6f},"
                        f"value_wh={float(r['value_wh']):.3f},"
                        f"power_kw={float(r['power_kw']):.4f},"
                        f"settled={'true' if r['settled'] else 'false'}"
                    )
                    ts_ns = _iso_to_ns(r["interval_end_utc"])
                    lines.append(f"{meas},{tags} {fields} {ts_ns}")

        a_tags = (
            f"vertrags_id={asset['vertrags_id']},"
            f"anlagennummer={_influx_esc_tag(asset['assetnumber'] or 'unknown')}"
        )
        lines.append(
            f"{meas}_account,{a_tags} "
            f"part_payment_eur={float(asset['part_payment']):.2f},"
            f"bank_balance_eur={float(asset['bank_balance']):.2f} {now_ns}"
        )
    return lines


def push_influxdb(
    db: SmartMeterDB,
    config: dict[str, Any],
    secrets: dict[str, str],
    date_from: str | None = None,
) -> dict[str, Any]:
    """Write archived intervals and account metrics to InfluxDB v2 or v1."""
    cfg = config.get("exporters", {}).get("influxdb", {})
    base_url = str(cfg.get("url") or "").strip().rstrip("/")
    if not base_url:
        raise ValueError("InfluxDB URL is not configured.")
    version = str(cfg.get("version") or "v2").lower()
    measurement = str(cfg.get("measurement") or "smartmeter_energy")
    lines = build_influxdb_lines(db, measurement=measurement, date_from=date_from)
    if not lines:
        return {"ok": True, "points_written": 0, "version": version}

    headers = {"Content-Type": "text/plain; charset=utf-8"}
    if version == "v1":
        params: dict[str, str] = {"db": str(cfg.get("database") or "smartmeter"), "precision": "ns"}
        if cfg.get("username"):
            params["u"] = str(cfg["username"])
            params["p"] = str(secrets.get("influxdb_password") or "")
        url = f"{base_url}/write?{urlencode(params)}"
    else:
        org = str(cfg.get("org") or "").strip()
        bucket = str(cfg.get("bucket") or "smartmeter").strip()
        token = str(secrets.get("influxdb_token") or "").strip()
        if not org or not bucket:
            raise ValueError("InfluxDB v2 requires 'org' and 'bucket'.")
        if token:
            headers["Authorization"] = f"Token {token}"
        url = f"{base_url}/api/v2/write?{urlencode({'org': org, 'bucket': bucket, 'precision': 'ns'})}"

    ctx = ssl.create_default_context()
    if not cfg.get("verify_tls", True):
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE

    batch_size = 2000
    written = 0
    for i in range(0, len(lines), batch_size):
        batch = "\n".join(lines[i : i + batch_size]).encode("utf-8")
        req = urllib.request.Request(url, data=batch, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=30, context=ctx) as resp:
                if resp.status not in (200, 204):
                    raise RuntimeError(f"InfluxDB returned HTTP {resp.status}")
                written += min(batch_size, len(lines) - i)
        except HTTPError as err:
            detail = err.read().decode("utf-8", "replace")[:200]
            raise RuntimeError(f"InfluxDB write failed (HTTP {err.code}): {detail}") from None
        except URLError as err:
            raise RuntimeError(f"InfluxDB connection failed: {err}") from None

    return {"ok": True, "points_written": written, "version": version}


# ---------------------------------------------------------------------------
# Home Assistant REST Summary Payload
# ---------------------------------------------------------------------------


def build_homeassistant_summary(db: SmartMeterDB, config: dict[str, Any]) -> dict[str, Any]:
    """Return a clean, flat+nested JSON structure ideal for HA REST sensors."""
    assets = db.list_assets_with_metering_points()
    meters: list[dict[str, Any]] = []
    for asset in assets:
        for mp in asset.get("metering_points", []):
            zp = mp["metering_point"]
            summary = db.get_metering_point_summary(zp)
            meters.append(
                {
                    "vertrags_id": asset["vertrags_id"],
                    "anlagennummer": asset["assetnumber"],
                    "vertragsnummer": asset["contractnumber"],
                    "zaehlpunkt": zp,
                    "zaehlernummer": mp["serial_number"],
                    "stromlieferant": mp["el_name"],
                    "netzbetreiber": mp["nb"],
                    "lastprofil": mp["lastprofil_name"] or mp["lastprofil_code"],
                    "smart_meter_gruppe": mp["sm_group_shortcut"],
                    "part_payment_eur": asset["part_payment"],
                    "account_balance_eur": asset["bank_balance"],
                    "next_payoff": asset["next_payoff_label"],
                    "consumption": summary.get("consumption"),
                    "production": summary.get("production"),
                }
            )
    return {
        "provider": config.get("portal", {}).get("provider_name", ""),
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "meters": meters,
        "primary": meters[0] if meters else None,
    }
__SM_PORTAL_EOF_EXPORTERS_PY__
  cat <<'__SM_PORTAL_EOF_SCHEDULER_PY__' >"${APP_DIR}/app/scheduler.py"
"""Background sync scheduler & chunked historic backfill coordinator."""

from __future__ import annotations

from datetime import date, datetime, timedelta, timezone
import logging
import threading
import time
from typing import Any

from .crypto import ConfigStore
from .database import SmartMeterDB
from .exporters import publish_homeassistant_mqtt, push_influxdb
from .logger import LiveLogBuffer
from .portal_client import (
    PortalError,
    WpoPortalClient,
    parse_contract_start,
    qh_windows,
    vienna_now,
)

LOGGER = logging.getLogger(__name__)


class SyncEngine:
    """Orchestrates periodic portal polling, full historic backfills, and exporter fan-out."""

    def __init__(
        self,
        config_store: ConfigStore,
        db: SmartMeterDB,
        log_buffer: LiveLogBuffer | None = None,
        web_url: str = "",
    ) -> None:
        self.config_store = config_store
        self.db = db
        self.log_buffer = log_buffer
        self.web_url = web_url

        self._run_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._stop_event = threading.Event()
        self._wake_event = threading.Event()
        self._thread: threading.Thread | None = None

        self._state: dict[str, Any] = {
            "running": False,
            "mode": None,
            "progress_current": 0,
            "progress_total": 0,
            "progress_label": "",
            "last_status": "idle",
            "last_error": None,
            "last_started_at": None,
            "last_finished_at": None,
            "last_success_ts": None,
            "next_scheduled_at": None,
            "exporter_results": {},
        }
        self._last_settled_date_synced: date | None = None

    def _update_state(self, **kwargs: Any) -> None:
        with self._state_lock:
            self._state.update(kwargs)

    def get_status(self) -> dict[str, Any]:
        with self._state_lock:
            return dict(self._state)

    def _refresh_log_scrubbing(self) -> None:
        if self.log_buffer is not None:
            self.log_buffer.set_scrub_secrets(self.config_store.get_secret_values_for_scrubbing())

    def _build_client(self) -> WpoPortalClient:
        cfg = self.config_store.get_config()["portal"]
        sec = self.config_store.get_secrets()
        self._refresh_log_scrubbing()
        return WpoPortalClient(
            host=cfg.get("host", ""),
            base_path=cfg.get("base_path", "/bkp"),
            email=sec.get("portal_email", ""),
            password=sec.get("portal_password", ""),
            provider_name=cfg.get("provider_name", "WPO Smart Meter Portal"),
            verify_tls=bool(cfg.get("verify_tls", True)),
        )

    def test_portal_connection(self) -> dict[str, Any]:
        """Verify portal login & discover assets without writing to DB."""
        client = self._build_client()
        client.login()
        assets, contact = client.discover_assets()
        summary = []
        for a in assets:
            vid = int(a["vertragsID"])
            details = client.fetch_asset_details(vid)
            mps = [mp.get("meteringPoint", "") for mp in details.get("metering_points", [])]
            summary.append(
                {
                    "vertrags_id": vid,
                    "anlagennummer": str(a.get("assetnumber") or ""),
                    "vertragsnummer": str(a.get("contractnumber") or ""),
                    "metering_points": mps,
                }
            )
        return {
            "ok": True,
            "host": client.host,
            "assets_found": len(summary),
            "assets": summary,
            "contact_company": (contact or {}).get("company", ""),
        }

    def start_background(self) -> None:
        if self._thread and self._thread.is_alive():
            return
        self._stop_event.clear()
        self._thread = threading.Thread(target=self._loop, name="smartmeter-scheduler", daemon=True)
        self._thread.start()
        LOGGER.info("Background sync scheduler started.")

    def stop_background(self) -> None:
        self._stop_event.set()
        self._wake_event.set()
        if self._thread and self._thread.is_alive():
            self._thread.join(timeout=5.0)

    def wake(self) -> None:
        self._wake_event.set()

    def trigger_async(
        self,
        trigger: str = "manual",
        backfill: bool = False,
        start_date: date | None = None,
        end_date: date | None = None,
    ) -> bool:
        """Launch a sync or backfill on a background worker thread if not already running."""
        if self._state.get("running"):
            return False

        def _worker() -> None:
            self.run_sync(trigger=trigger, backfill=backfill, start_date=start_date, end_date=end_date)

        t = threading.Thread(target=_worker, name=f"smartmeter-sync-{trigger}", daemon=True)
        t.start()
        return True

    def _loop(self) -> None:
        # Short startup delay so HTTP server comes up immediately
        if self._stop_event.wait(3.0):
            return
        while not self._stop_event.is_set():
            cfg = self.config_store.get_config()["portal"]
            sec = self.config_store.get_secrets()
            interval_s = max(900, int(cfg.get("sync_interval_minutes", 120)) * 60)

            if cfg.get("host") and sec.get("portal_email") and sec.get("portal_password"):
                self.run_sync(trigger="scheduled", backfill=False)
            else:
                self.db.refresh_settled_flags(int(cfg.get("settling_hour_vienna", 12)))
                LOGGER.debug("Portal credentials not yet configured; waiting for setup via Web UI.")

            next_dt = datetime.now(timezone.utc) + timedelta(seconds=interval_s)
            # Also schedule right after Vienna settling hour (+15 min) if sooner
            now_v = vienna_now()
            settling_hr = int(cfg.get("settling_hour_vienna", 12))
            today_settle = now_v.replace(hour=settling_hr, minute=15, second=0, microsecond=0)
            if now_v < today_settle and self._last_settled_date_synced != now_v.date():
                settle_utc = today_settle.astimezone(timezone.utc)
                if settle_utc < next_dt:
                    next_dt = settle_utc

            self._update_state(next_scheduled_at=next_dt.strftime("%Y-%m-%dT%H:%M:%SZ"))
            wait_s = max(10.0, (next_dt - datetime.now(timezone.utc)).total_seconds())
            self._wake_event.clear()
            self._wake_event.wait(timeout=wait_s)

    def run_sync(
        self,
        trigger: str = "manual",
        backfill: bool = False,
        start_date: date | None = None,
        end_date: date | None = None,
    ) -> dict[str, Any]:
        """Execute a full read-only portal sync (incremental or historic backfill)."""
        if not self._run_lock.acquire(blocking=False):
            return {"ok": False, "error": "A sync is already in progress."}

        run_id = self.db.start_sync_run(trigger="backfill" if backfill else trigger)
        started_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        self._update_state(
            running=True,
            mode="backfill" if backfill else "sync",
            progress_current=0,
            progress_total=0,
            progress_label="Authenticating with portal...",
            last_started_at=started_iso,
            last_error=None,
        )

        total_intervals = 0
        total_days = 0
        details: dict[str, Any] = {"assets": 0, "metering_points": 0, "ledger_rows": 0}
        try:
            cfg = self.config_store.get_config()
            portal_cfg = cfg["portal"]
            settling_hr = int(portal_cfg.get("settling_hour_vienna", 12))
            lookback_days = int(portal_cfg.get("lookback_days", 4))
            auto_backfill = bool(portal_cfg.get("auto_backfill_on_first_sync", True))

            client = self._build_client()
            client.login()

            self._update_state(progress_label="Discovering contracts & Anlagen...")
            assets, contact = client.discover_assets()
            now_v = vienna_now()
            today = now_v.date()

            # Collect full work items: (vertrags_id, asset, metering_point_dict, multi_mp)
            work_items: list[tuple[int, dict[str, Any], dict[str, Any], bool]] = []
            for a in assets:
                if a.get("isVisible") is False:
                    continue
                vid = int(a["vertragsID"])
                self._update_state(progress_label=f"Reading Anlage {a.get('assetnumber') or vid} details...")
                det = client.fetch_asset_details(vid)
                full_asset = det.get("asset") or a
                c_info = det.get("contact") or contact
                self.db.upsert_asset(full_asset, contact=c_info)
                details["assets"] += 1

                mps = det.get("metering_points") or []
                for mp in mps:
                    zp = self.db.upsert_metering_point(vid, mp)
                    if zp:
                        details["metering_points"] += 1
                        work_items.append((vid, full_asset, mp, len(mps) > 1))

                # Read financial ledger, invoices, data-sharing consents, messages
                try:
                    ledger = client.fetch_account_ledger(vid)
                    details["ledger_rows"] += self.db.upsert_ledger(vid, ledger)
                except PortalError as err:
                    LOGGER.warning("Account ledger read failed for %s: %s", vid, err)

                try:
                    invs = client.fetch_invoices(vid)
                    details["invoices"] = details.get("invoices", 0) + self.db.upsert_invoices(vid, invs)
                except PortalError as err:
                    LOGGER.debug("Invoices read skipped for %s: %s", vid, err)

                try:
                    reqs = client.fetch_requests(vid)
                    details["requests"] = details.get("requests", 0) + self.db.upsert_requests(vid, reqs)
                except PortalError as err:
                    LOGGER.debug("Requests read skipped for %s: %s", vid, err)

                try:
                    msgs = client.fetch_messages(vid)
                    details["messages"] = details.get("messages", 0) + self.db.upsert_messages(vid, msgs)
                except PortalError as err:
                    LOGGER.debug("Messages read skipped for %s: %s", vid, err)

            # Build all consumption windows across metering points
            planned_fetches: list[tuple[int, str, str | None, date, date]] = []
            for vid, full_asset, mp, multi_mp in work_items:
                zp = str(mp.get("meteringPoint") or "").strip()
                lp = str(mp.get("lastprofilCode") or "").strip()
                mp_param = f"{zp}/{lp}" if (multi_mp and lp) else None

                need_backfill = backfill or (auto_backfill and not self.db.has_any_intervals(zp))
                eff_end = end_date or today
                if need_backfill:
                    eff_start = start_date or parse_contract_start(full_asset, mp) or (eff_end - timedelta(days=365))
                    # Clamp to max 5 years ago as sanity bound
                    min_allowed = eff_end - timedelta(days=365 * 5)
                    if eff_start < min_allowed:
                        eff_start = min_allowed
                else:
                    eff_start = start_date or (eff_end - timedelta(days=lookback_days - 1))

                for w_start, w_end in qh_windows(eff_start, eff_end):
                    planned_fetches.append((vid, zp, mp_param, w_start, w_end))

            total_steps = len(planned_fetches)
            self._update_state(progress_total=total_steps, progress_current=0)

            for idx, (vid, zp, mp_param, w_start, w_end) in enumerate(planned_fetches, start=1):
                if self._stop_event.is_set():
                    break
                self._update_state(
                    progress_current=idx,
                    progress_label=f"Fetching 15m data {w_start} → {w_end} ({zp[-8:]})...",
                )
                try:
                    chunk = client.fetch_consumption_window(
                        vid, w_start, w_end, grid="QH", metering_point_param=mp_param
                    )
                    iv_cnt, day_cnt = self.db.upsert_intervals(
                        vid, zp, chunk["intervals"], settling_hour=settling_hr, now=now_v
                    )
                    daily_fb = self.db.upsert_portal_daily_fallback(
                        vid, zp, chunk["daily"], settling_hour=settling_hr, now=now_v
                    )
                    total_intervals += iv_cnt
                    total_days += day_cnt + daily_fb
                except PortalError as err:
                    LOGGER.warning("Window %s..%s failed for %s: %s", w_start, w_end, zp, err)
                if total_steps > 1 and idx < total_steps:
                    time.sleep(0.4)  # polite pacing on multi-window backfills

            self.db.refresh_settled_flags(settling_hr, now=now_v)
            if now_v.hour >= settling_hr:
                self._last_settled_date_synced = today

            # Fan out to enabled exporters
            exp_results = self._run_exporters(date_from=None if backfill else (today - timedelta(days=lookback_days)).isoformat())
            details["exporters"] = exp_results

            finished_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            msg = f"Synced {details['assets']} asset(s), {total_intervals} interval(s), {total_days} day(s)."
            self.db.finish_sync_run(
                run_id,
                status="ok",
                intervals_upserted=total_intervals,
                days_updated=total_days,
                message=msg,
                details=details,
            )
            self._update_state(
                running=False,
                mode=None,
                progress_label="Idle",
                last_status="ok",
                last_error=None,
                last_finished_at=finished_iso,
                last_success_ts=time.time(),
                exporter_results=exp_results,
            )
            LOGGER.info("Sync completed: %s", msg)
            return {"ok": True, "message": msg, "intervals_upserted": total_intervals, "days_updated": total_days, "details": details}

        except Exception as err:
            err_msg = str(err)
            LOGGER.error("Sync failed: %s", err_msg)
            finished_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            self.db.finish_sync_run(
                run_id,
                status="error",
                intervals_upserted=total_intervals,
                days_updated=total_days,
                message=err_msg,
                details=details,
            )
            self._update_state(
                running=False,
                mode=None,
                progress_label="Error",
                last_status="error",
                last_error=err_msg,
                last_finished_at=finished_iso,
            )
            return {"ok": False, "error": err_msg}
        finally:
            self._run_lock.release()

    def _run_exporters(self, date_from: str | None = None) -> dict[str, Any]:
        cfg = self.config_store.get_config()
        sec = self.config_store.get_secrets()
        results: dict[str, Any] = {}

        if cfg.get("exporters", {}).get("mqtt", {}).get("enabled"):
            try:
                results["mqtt"] = publish_homeassistant_mqtt(self.db, cfg, sec, web_url=self.web_url)
                LOGGER.info("MQTT Discovery published (%d topics).", results["mqtt"]["published_topics"])
            except Exception as err:
                LOGGER.warning("MQTT export failed: %s", err)
                results["mqtt"] = {"ok": False, "error": str(err)}

        if cfg.get("exporters", {}).get("influxdb", {}).get("enabled"):
            try:
                results["influxdb"] = push_influxdb(self.db, cfg, sec, date_from=date_from)
                LOGGER.info("InfluxDB pushed (%d points).", results["influxdb"]["points_written"])
            except Exception as err:
                LOGGER.warning("InfluxDB export failed: %s", err)
                results["influxdb"] = {"ok": False, "error": str(err)}

        return results
__SM_PORTAL_EOF_SCHEDULER_PY__
  cat <<'__SM_PORTAL_EOF_SERVER_PY__' >"${APP_DIR}/app/server.py"
"""HTTP Server, REST API, Prometheus /metrics, CSV Exports, SSE Logs & Static Web UI."""

from __future__ import annotations

from datetime import date, datetime, timezone
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import logging
import mimetypes
import os
from pathlib import Path
import queue
import signal
import sys
from typing import Any
from urllib.parse import parse_qs, urlsplit

from . import __app_name__, __version__
from .crypto import ConfigStore
from .database import SmartMeterDB
from .exporters import (
    build_homeassistant_summary,
    publish_homeassistant_mqtt,
    push_influxdb,
    render_prometheus_metrics,
)
from .logger import LiveLogBuffer, configure_logging
from .portal_client import OBIS_MEASURED_CONSUMPTION
from .scheduler import SyncEngine

LOGGER = logging.getLogger(__name__)

STATIC_DIR = Path(__file__).resolve().parent / "static"


class AppContext:
    """Shared dependency container passed to HTTP request handlers."""

    def __init__(
        self,
        config_store: ConfigStore,
        db: SmartMeterDB,
        engine: SyncEngine,
        log_buffer: LiveLogBuffer,
        web_url: str = "",
    ) -> None:
        self.config_store = config_store
        self.db = db
        self.engine = engine
        self.log_buffer = log_buffer
        self.web_url = web_url


class SmartMeterHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address: tuple[str, int], ctx: AppContext) -> None:
        self.ctx = ctx
        super().__init__(server_address, SmartMeterRequestHandler)


class SmartMeterRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args: Any) -> None:
        LOGGER.debug("HTTP %s - %s", self.address_string(), fmt % args)

    @property
    def ctx(self) -> AppContext:
        return self.server.ctx  # type: ignore[attr-defined]

    def _send_bytes(
        self,
        status: int,
        body: bytes,
        content_type: str,
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _send_json(self, status: int, data: Any) -> None:
        raw = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self._send_bytes(status, raw, "application/json; charset=utf-8")

    def _read_json_body(self) -> dict[str, Any]:
        length = int(self.headers.get("Content-Length") or "0")
        if length <= 0:
            return {}
        if length > 1_048_576:
            raise ValueError("Request body too large (max 1 MiB).")
        raw = self.rfile.read(length)
        parsed = json.loads(raw.decode("utf-8"))
        if not isinstance(parsed, dict):
            raise ValueError("Expected JSON object.")
        return parsed

    def _qparam(self, qs: dict[str, list[str]], key: str, default: str | None = None) -> str | None:
        vals = qs.get(key)
        if not vals:
            return default
        val = vals[0].strip()
        return val if val else default

    def _resolve_mp(self, qs: dict[str, list[str]]) -> str | None:
        mp = self._qparam(qs, "metering_point") or self._qparam(qs, "zaehlpunkt")
        if mp:
            return mp
        return self.ctx.db.get_default_metering_point()

    # ---- GET / HEAD ----

    def do_HEAD(self) -> None:
        self.do_GET()

    def do_GET(self) -> None:
        parsed = urlsplit(self.path)
        path = parsed.path.rstrip("/") or "/"
        qs = parse_qs(parsed.query)

        try:
            if path == "/healthz":
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "status": "ok",
                        "app": __app_name__,
                        "version": __version__,
                        "sync": self.ctx.engine.get_status().get("last_status", "idle"),
                        "time": datetime.now(timezone.utc).isoformat(),
                    },
                )
                return

            if path == "/metrics":
                cfg = self.ctx.config_store.get_config()
                if not cfg.get("exporters", {}).get("prometheus", {}).get("enabled", True):
                    self._send_bytes(HTTPStatus.NOT_FOUND, b"Prometheus exporter disabled\n", "text/plain; charset=utf-8")
                    return
                body = render_prometheus_metrics(self.ctx.db, self.ctx.engine.get_status()).encode("utf-8")
                self._send_bytes(HTTPStatus.OK, body, "text/plain; version=0.0.4; charset=utf-8")
                return

            if path == "/api/status":
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "app": __app_name__,
                        "version": __version__,
                        "sync": self.ctx.engine.get_status(),
                        "db": self.ctx.db.get_db_counts(),
                        "recent_runs": self.ctx.db.get_sync_runs(limit=10),
                        "configured": bool(
                            self.ctx.config_store.get_secrets().get("portal_email")
                            and self.ctx.config_store.get_secrets().get("portal_password")
                        ),
                    },
                )
                return

            if path == "/api/config":
                self._send_json(HTTPStatus.OK, self.ctx.config_store.get_public_config())
                return

            if path == "/api/assets":
                assets = self.ctx.db.list_assets_with_metering_points()
                for a in assets:
                    for mp in a.get("metering_points", []):
                        mp["summary"] = self.ctx.db.get_metering_point_summary(mp["metering_point"])
                        mp["channels"] = self.ctx.db.get_channels_for_metering_point(mp["metering_point"])
                self._send_json(HTTPStatus.OK, {"assets": assets})
                return

            if path.startswith("/api/assets/"):
                vid_str = path.split("/api/assets/", 1)[1].strip("/")
                if not vid_str.isdigit():
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid vertrags_id."})
                    return
                vid = int(vid_str)
                assets = [a for a in self.ctx.db.list_assets_with_metering_points() if a["vertrags_id"] == vid]
                if not assets:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Asset not found."})
                    return
                asset = assets[0]
                for mp in asset.get("metering_points", []):
                    mp["summary"] = self.ctx.db.get_metering_point_summary(mp["metering_point"])
                    mp["channels"] = self.ctx.db.get_channels_for_metering_point(mp["metering_point"])
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "asset": asset,
                        "ledger": self.ctx.db.get_ledger(vertrags_id=vid),
                        "invoices": self.ctx.db.get_invoices(vertrags_id=vid),
                        "requests": self.ctx.db.get_requests(vertrags_id=vid),
                        "messages": self.ctx.db.get_messages(vertrags_id=vid),
                    },
                )
                return

            if path == "/api/consumption/15m":
                mp = self._resolve_mp(qs)
                if not mp:
                    self._send_json(HTTPStatus.OK, {"metering_point": None, "channel": OBIS_MEASURED_CONSUMPTION, "intervals": []})
                    return
                ch = self._qparam(qs, "channel", OBIS_MEASURED_CONSUMPTION) or OBIS_MEASURED_CONSUMPTION
                rows = self.ctx.db.get_intervals(
                    mp,
                    date_from=self._qparam(qs, "from"),
                    date_to=self._qparam(qs, "to"),
                    channel_type=ch,
                )
                self._send_json(HTTPStatus.OK, {"metering_point": mp, "channel": ch, "count": len(rows), "intervals": rows})
                return

            if path == "/api/consumption/daily":
                mp = self._resolve_mp(qs)
                if not mp:
                    self._send_json(HTTPStatus.OK, {"metering_point": None, "channel": OBIS_MEASURED_CONSUMPTION, "days": []})
                    return
                ch = self._qparam(qs, "channel", OBIS_MEASURED_CONSUMPTION) or OBIS_MEASURED_CONSUMPTION
                rows = self.ctx.db.get_daily_totals(
                    mp,
                    date_from=self._qparam(qs, "from"),
                    date_to=self._qparam(qs, "to"),
                    channel_type=ch,
                )
                self._send_json(HTTPStatus.OK, {"metering_point": mp, "channel": ch, "count": len(rows), "days": rows})
                return

            if path == "/api/consumption/monthly":
                mp = self._resolve_mp(qs)
                if not mp:
                    self._send_json(HTTPStatus.OK, {"metering_point": None, "channel": OBIS_MEASURED_CONSUMPTION, "months": []})
                    return
                ch = self._qparam(qs, "channel", OBIS_MEASURED_CONSUMPTION) or OBIS_MEASURED_CONSUMPTION
                rows = self.ctx.db.get_monthly_totals(mp, channel_type=ch)
                self._send_json(HTTPStatus.OK, {"metering_point": mp, "channel": ch, "months": rows})
                return

            if path == "/api/analytics/profile":
                mp = self._resolve_mp(qs)
                if not mp:
                    self._send_json(HTTPStatus.OK, {"metering_point": None, "hourly_profile": []})
                    return
                ch = self._qparam(qs, "channel", OBIS_MEASURED_CONSUMPTION) or OBIS_MEASURED_CONSUMPTION
                days = int(self._qparam(qs, "days", "30") or "30")
                tariff = self.ctx.config_store.get_config().get("tariff", {})
                profile = self.ctx.db.get_analytics_profile(mp, days=days, channel_type=ch, tariff=tariff)
                self._send_json(HTTPStatus.OK, profile)
                return

            if path == "/api/account/ledger":
                vid_s = self._qparam(qs, "vertrags_id")
                vid = int(vid_s) if (vid_s and vid_s.isdigit()) else None
                rows = self.ctx.db.get_ledger(vertrags_id=vid, year=self._qparam(qs, "year"))
                self._send_json(HTTPStatus.OK, {"count": len(rows), "ledger": rows})
                return

            if path == "/api/invoices":
                vid_s = self._qparam(qs, "vertrags_id")
                vid = int(vid_s) if (vid_s and vid_s.isdigit()) else None
                self._send_json(HTTPStatus.OK, {"invoices": self.ctx.db.get_invoices(vertrags_id=vid)})
                return

            if path == "/api/requests":
                vid_s = self._qparam(qs, "vertrags_id")
                vid = int(vid_s) if (vid_s and vid_s.isdigit()) else None
                self._send_json(HTTPStatus.OK, {"requests": self.ctx.db.get_requests(vertrags_id=vid)})
                return

            if path == "/api/messages":
                vid_s = self._qparam(qs, "vertrags_id")
                vid = int(vid_s) if (vid_s and vid_s.isdigit()) else None
                self._send_json(HTTPStatus.OK, {"messages": self.ctx.db.get_messages(vertrags_id=vid)})
                return

            if path == "/api/homeassistant/summary":
                self._send_json(
                    HTTPStatus.OK,
                    build_homeassistant_summary(self.ctx.db, self.ctx.config_store.get_config()),
                )
                return

            if path == "/api/homeassistant/statistics":
                mp = self._resolve_mp(qs)
                if not mp:
                    self._send_json(HTTPStatus.OK, {"metering_point": None, "statistics": []})
                    return
                ch = self._qparam(qs, "channel", OBIS_MEASURED_CONSUMPTION) or OBIS_MEASURED_CONSUMPTION
                settled_only = (self._qparam(qs, "settled_only", "true") or "true").lower() != "false"
                stats = self.ctx.db.get_hourly_statistics(mp, channel_type=ch, settled_only=settled_only)
                self._send_json(HTTPStatus.OK, {"metering_point": mp, "channel": ch, "unit": "kWh", "statistics": stats})
                return

            if path == "/api/export/consumption.csv":
                mp = self._resolve_mp(qs)
                ch = self._qparam(qs, "channel", OBIS_MEASURED_CONSUMPTION) or OBIS_MEASURED_CONSUMPTION
                delim = self._qparam(qs, "delimiter") or self.ctx.config_store.get_config().get("ui", {}).get("csv_delimiter", ";")
                rows = (
                    self.ctx.db.get_intervals(mp, date_from=self._qparam(qs, "from"), date_to=self._qparam(qs, "to"), channel_type=ch)
                    if mp
                    else []
                )
                csv_text = SmartMeterDB.to_csv(
                    rows,
                    ["metering_point", "channel_type", "interval_start_local", "interval_end_local", "vienna_day", "value_kwh", "value_wh", "power_kw", "level", "status", "settled"],
                    delimiter=delim,
                )
                self._send_bytes(
                    HTTPStatus.OK,
                    ("\ufeff" + csv_text).encode("utf-8"),
                    "text/csv; charset=utf-8",
                    {"Content-Disposition": 'attachment; filename="smartmeter_15min.csv"'},
                )
                return

            if path == "/api/export/daily.csv":
                mp = self._resolve_mp(qs)
                ch = self._qparam(qs, "channel", OBIS_MEASURED_CONSUMPTION) or OBIS_MEASURED_CONSUMPTION
                delim = self._qparam(qs, "delimiter") or self.ctx.config_store.get_config().get("ui", {}).get("csv_delimiter", ";")
                rows = (
                    self.ctx.db.get_daily_totals(mp, date_from=self._qparam(qs, "from"), date_to=self._qparam(qs, "to"), channel_type=ch)
                    if mp
                    else []
                )
                csv_text = SmartMeterDB.to_csv(
                    rows,
                    ["metering_point", "channel_type", "vienna_day", "value_kwh", "value_wh", "intervals_count", "expected_intervals", "is_complete", "status", "settled", "source"],
                    delimiter=delim,
                )
                self._send_bytes(
                    HTTPStatus.OK,
                    ("\ufeff" + csv_text).encode("utf-8"),
                    "text/csv; charset=utf-8",
                    {"Content-Disposition": 'attachment; filename="smartmeter_daily.csv"'},
                )
                return

            if path == "/api/export/ledger.csv":
                vid_s = self._qparam(qs, "vertrags_id")
                vid = int(vid_s) if (vid_s and vid_s.isdigit()) else None
                delim = self._qparam(qs, "delimiter") or self.ctx.config_store.get_config().get("ui", {}).get("csv_delimiter", ";")
                rows = self.ctx.db.get_ledger(vertrags_id=vid, year=self._qparam(qs, "year"))
                csv_text = SmartMeterDB.to_csv(
                    rows,
                    ["vertrags_id", "entry_date", "document_number", "document_typ", "book_entry_text", "soll", "haben", "expire_date", "invoice_number"],
                    delimiter=delim,
                )
                self._send_bytes(
                    HTTPStatus.OK,
                    ("\ufeff" + csv_text).encode("utf-8"),
                    "text/csv; charset=utf-8",
                    {"Content-Disposition": 'attachment; filename="smartmeter_ledger.csv"'},
                )
                return

            if path == "/api/logs":
                limit = int(self._qparam(qs, "limit", "200") or "200")
                level = self._qparam(qs, "level")
                self._send_json(HTTPStatus.OK, {"logs": self.ctx.log_buffer.recent(limit=limit, level=level)})
                return

            if path == "/api/logs/stream":
                self._handle_sse_logs()
                return

            # Static UI files
            self._serve_static(path)
        except ValueError as err:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(err)})
        except Exception as err:
            LOGGER.exception("Unhandled GET error on %s", path)
            self._send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": str(err)})

    # ---- POST / PUT ----

    def do_PUT(self) -> None:
        self.do_POST()

    def do_POST(self) -> None:
        parsed = urlsplit(self.path)
        path = parsed.path.rstrip("/") or "/"
        try:
            body = self._read_json_body()

            if path == "/api/config":
                updated = self.ctx.config_store.update(body)
                self.ctx.log_buffer.set_scrub_secrets(self.ctx.config_store.get_secret_values_for_scrubbing())
                self.ctx.engine.wake()
                LOGGER.info("Configuration updated via Web UI.")
                self._send_json(HTTPStatus.OK, updated)
                return

            if path == "/api/portal/test":
                result = self.ctx.engine.test_portal_connection()
                self._send_json(HTTPStatus.OK, result)
                return

            if path == "/api/sync":
                sync_now = bool(body.get("wait", False))
                if sync_now:
                    res = self.ctx.engine.run_sync(trigger="manual", backfill=False)
                    self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_GATEWAY, res)
                else:
                    started = self.ctx.engine.trigger_async(trigger="manual", backfill=False)
                    self._send_json(
                        HTTPStatus.ACCEPTED if started else HTTPStatus.CONFLICT,
                        {"started": started, "message": "Sync started." if started else "Sync already running."},
                    )
                return

            if path == "/api/backfill":
                s_raw = body.get("start_date")
                e_raw = body.get("end_date")
                s_date = date.fromisoformat(s_raw) if isinstance(s_raw, str) and s_raw.strip() else None
                e_date = date.fromisoformat(e_raw) if isinstance(e_raw, str) and e_raw.strip() else None
                started = self.ctx.engine.trigger_async(
                    trigger="backfill", backfill=True, start_date=s_date, end_date=e_date
                )
                self._send_json(
                    HTTPStatus.ACCEPTED if started else HTTPStatus.CONFLICT,
                    {"started": started, "message": "Historic backfill started." if started else "Sync already running."},
                )
                return

            if path == "/api/exporters/mqtt/test":
                res = publish_homeassistant_mqtt(
                    self.ctx.db,
                    self.ctx.config_store.get_config(),
                    self.ctx.config_store.get_secrets(),
                    web_url=self.ctx.web_url,
                )
                self._send_json(HTTPStatus.OK, res)
                return

            if path == "/api/exporters/influxdb/test":
                full = bool(body.get("full_history", False))
                d_from = None if full else body.get("from")
                res = push_influxdb(
                    self.ctx.db,
                    self.ctx.config_store.get_config(),
                    self.ctx.config_store.get_secrets(),
                    date_from=d_from,
                )
                self._send_json(HTTPStatus.OK, res)
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": f"Unknown endpoint: {path}"})
        except ValueError as err:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(err)})
        except Exception as err:
            LOGGER.error("API POST %s failed: %s", path, err)
            self._send_json(HTTPStatus.BAD_GATEWAY, {"ok": False, "error": str(err)})

    def _handle_sse_logs(self) -> None:
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.end_headers()

        q = self.ctx.log_buffer.subscribe()
        try:
            for entry in self.ctx.log_buffer.recent(limit=100):
                self.wfile.write(LiveLogBuffer.format_sse(entry))
            self.wfile.flush()
            while True:
                try:
                    entry = q.get(timeout=15.0)
                    self.wfile.write(LiveLogBuffer.format_sse(entry))
                    self.wfile.flush()
                except queue.Empty:
                    self.wfile.write(b": keepalive\n\n")
                    self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            self.ctx.log_buffer.unsubscribe(q)

    def _serve_static(self, path: str) -> None:
        rel = "index.html" if path == "/" else path.lstrip("/")
        if rel.startswith("static/"):
            rel = rel[len("static/") :]
        target = (STATIC_DIR / rel).resolve()
        if not str(target).startswith(str(STATIC_DIR.resolve())) or not target.is_file():
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})
            return
        mime, _ = mimetypes.guess_type(str(target))
        content_type = f"{mime or 'application/octet-stream'}"
        if content_type.startswith(("text/", "application/javascript", "application/json", "image/svg")):
            content_type += "; charset=utf-8"
        self._send_bytes(HTTPStatus.OK, target.read_bytes(), content_type)


def run_server() -> None:
    """CLI entry point for the smartmeter-portal systemd service."""
    config_dir = Path(os.environ.get("CONFIG_DIR", "/etc/smartmeter-portal"))
    data_dir = Path(os.environ.get("DATA_DIR", "/var/lib/smartmeter-portal"))
    host = os.environ.get("BIND_HOST", "0.0.0.0")
    port = int(os.environ.get("WEB_PORT", "8080"))
    log_level = os.environ.get("LOG_LEVEL", "INFO")
    public_url = os.environ.get("PUBLIC_URL", "")

    log_buffer = configure_logging(log_level)
    config_store = ConfigStore(config_dir)
    log_buffer.set_scrub_secrets(config_store.get_secret_values_for_scrubbing())

    # Optional one-shot bootstrap from installer env file (then cleared by installer)
    bootstrap_host = os.environ.get("PORTAL_HOST", "").strip()
    bootstrap_email = os.environ.get("PORTAL_EMAIL", "").strip()
    bootstrap_pass = os.environ.get("PORTAL_PASSWORD", "")
    if bootstrap_host or bootstrap_email or bootstrap_pass:
        patch: dict[str, Any] = {}
        if bootstrap_host:
            patch["portal"] = {"host": bootstrap_host}
        if bootstrap_email or bootstrap_pass:
            patch["credentials"] = {}
            if bootstrap_email:
                patch["credentials"]["portal_email"] = bootstrap_email
            if bootstrap_pass:
                patch["credentials"]["portal_password"] = bootstrap_pass
        config_store.update(patch)
        log_buffer.set_scrub_secrets(config_store.get_secret_values_for_scrubbing())

    db = SmartMeterDB(data_dir / "smartmeter.db")
    engine = SyncEngine(config_store=config_store, db=db, log_buffer=log_buffer, web_url=public_url)
    ctx = AppContext(config_store=config_store, db=db, engine=engine, log_buffer=log_buffer, web_url=public_url)

    server = SmartMeterHTTPServer((host, port), ctx)
    engine.start_background()

    def _handle_signal(signum: int, _frame: Any) -> None:
        LOGGER.info("Received signal %d; shutting down gracefully...", signum)
        engine.stop_background()
        server.shutdown()

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    LOGGER.info(
        "%s v%s listening on http://%s:%d/ (cipher=%s, db=%s)",
        __app_name__,
        __version__,
        host,
        port,
        config_store.cipher_name,
        db.db_path,
    )
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        engine.stop_background()
        server.server_close()


if __name__ == "__main__":
    run_server()
__SM_PORTAL_EOF_SERVER_PY__
  cat <<'__SM_PORTAL_EOF_STATIC_INDEX_HTML__' >"${APP_DIR}/app/static/index.html"
<!DOCTYPE html>
<html lang="en" data-theme="dark">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Smart Meter Portal — Energy Archive &amp; Exporters</title>
  <link rel="stylesheet" href="/static/styles.css">
</head>
<body>
  <div class="app-shell">
    <header class="topbar">
      <div class="brand">
        <div class="brand-icon" aria-hidden="true">⚡</div>
        <div>
          <h1 id="app-title">Smart Meter Portal</h1>
          <div class="brand-sub" id="app-subtitle">Austrian WPO Energy Archive &amp; Exporters</div>
        </div>
      </div>

      <div class="topbar-controls">
        <select id="mp-select" class="select-compact" title="Select Metering Point (Zählpunkt)"></select>
        <select id="channel-select" class="select-compact" title="Select OBIS Channel"></select>
        <div id="sync-badge" class="status-pill pill-idle">
          <span class="dot"></span>
          <span id="sync-badge-text">Idle</span>
        </div>
        <button id="btn-sync-now" class="btn btn-primary" type="button">Sync Now</button>
        <button id="btn-theme" class="btn btn-ghost" type="button" title="Toggle Dark/Light Theme">☀ / ☾</button>
      </div>
    </header>

    <div id="progress-banner" class="progress-banner hidden">
      <div class="progress-text">
        <span id="progress-label">Syncing...</span>
        <span id="progress-count"></span>
      </div>
      <div class="progress-track">
        <div id="progress-fill" class="progress-fill" style="width: 0%"></div>
      </div>
    </div>

    <div id="setup-banner" class="alert-banner hidden">
      <div>
        <strong>Portal credentials not configured yet.</strong>
        Enter your <code>mein-portal.at</code> email and password in <strong>Integrations &amp; Settings</strong> (encrypted at rest) to start archiving 15-minute values and contract metadata.
      </div>
      <button id="btn-goto-settings" class="btn btn-primary" type="button">Configure Portal</button>
    </div>

    <nav class="tabs" role="tablist">
      <button class="tab active" data-tab="overview" role="tab">Overview</button>
      <button class="tab" data-tab="analytics" role="tab">Analytics &amp; Costs</button>
      <button class="tab" data-tab="asset" role="tab">Anlage &amp; Verträge</button>
      <button class="tab" data-tab="account" role="tab">Konto &amp; Dokumente</button>
      <button class="tab" data-tab="settings" role="tab">Integrations &amp; Settings</button>
      <button class="tab" data-tab="logs" role="tab">Live Logs</button>
    </nav>

    <main class="content">
      <!-- ==================== OVERVIEW ==================== -->
      <section id="tab-overview" class="tab-panel active">
        <div class="kpi-grid" id="kpi-grid">
          <div class="kpi-card">
            <div class="kpi-label">Latest Complete Day</div>
            <div class="kpi-value" id="kpi-latest-day">—</div>
            <div class="kpi-sub" id="kpi-latest-day-sub">No data yet</div>
          </div>
          <div class="kpi-card">
            <div class="kpi-label">Current Month</div>
            <div class="kpi-value" id="kpi-month">—</div>
            <div class="kpi-sub" id="kpi-month-sub">Year-to-date: —</div>
          </div>
          <div class="kpi-card">
            <div class="kpi-label">Last 30 Days</div>
            <div class="kpi-value" id="kpi-30d">—</div>
            <div class="kpi-sub" id="kpi-30d-sub">Avg/day: —</div>
          </div>
          <div class="kpi-card">
            <div class="kpi-label">Peak 15m Power (30d)</div>
            <div class="kpi-value" id="kpi-peak">—</div>
            <div class="kpi-sub" id="kpi-peak-sub">Baseload: —</div>
          </div>
          <div class="kpi-card">
            <div class="kpi-label">Teilzahlung (Monthly)</div>
            <div class="kpi-value" id="kpi-partpay">—</div>
            <div class="kpi-sub" id="kpi-balance-sub">Account balance: —</div>
          </div>
          <div class="kpi-card">
            <div class="kpi-label">Archived Intervals</div>
            <div class="kpi-value" id="kpi-archived">—</div>
            <div class="kpi-sub" id="kpi-archived-sub">Range: —</div>
          </div>
        </div>

        <div class="card">
          <div class="card-header wrap">
            <div>
              <h2>Energy Consumption &amp; Load History</h2>
              <p class="muted" id="chart-meta">Select resolution and date window to inspect 15-minute, daily, or monthly values.</p>
            </div>
            <div class="toolbar">
              <div class="segmented" id="res-toggle">
                <button data-res="15m" class="active" type="button">15 min</button>
                <button data-res="daily" type="button">Daily</button>
                <button data-res="monthly" type="button">Monthly</button>
              </div>
              <div class="segmented" id="range-presets">
                <button data-days="2" type="button">48h</button>
                <button data-days="7" class="active" type="button">7d</button>
                <button data-days="30" type="button">30d</button>
                <button data-days="90" type="button">90d</button>
                <button data-days="365" type="button">1y</button>
                <button data-days="0" type="button">All</button>
              </div>
            </div>
          </div>

          <div class="date-filter-bar">
            <label>From <input type="date" id="filter-from"></label>
            <label>To <input type="date" id="filter-to"></label>
            <button id="btn-apply-range" class="btn btn-secondary" type="button">Apply</button>
            <span class="spacer"></span>
            <a id="link-csv-15m" class="btn btn-ghost" href="/api/export/consumption.csv">Export 15m CSV</a>
            <a id="link-csv-daily" class="btn btn-ghost" href="/api/export/daily.csv">Export Daily CSV</a>
          </div>

          <div class="chart-wrap" id="main-chart-wrap">
            <svg id="main-chart" class="chart-svg" viewBox="0 0 960 320" preserveAspectRatio="none"></svg>
            <div id="chart-tooltip" class="chart-tooltip hidden"></div>
          </div>
          <div class="chart-legend">
            <span><i class="swatch swatch-valid"></i> Measured (L1/L2)</span>
            <span><i class="swatch swatch-est"></i> Estimated / Substitute (L3)</span>
            <span><i class="swatch swatch-prov"></i> Provisional (settles next day 12:00 Vienna)</span>
          </div>
        </div>
      </section>

      <!-- ==================== ANALYTICS ==================== -->
      <section id="tab-analytics" class="tab-panel">
        <div class="two-col">
          <div class="card">
            <div class="card-header">
              <div>
                <h2>24h Hourly Load Profile</h2>
                <p class="muted">Average power (kW) by hour of day — Weekday vs Weekend</p>
              </div>
              <select id="analytics-days" class="select-compact">
                <option value="14">Last 14 days</option>
                <option value="30" selected>Last 30 days</option>
                <option value="90">Last 90 days</option>
                <option value="365">Last 365 days</option>
              </select>
            </div>
            <div class="chart-wrap">
              <svg id="profile-chart" class="chart-svg" viewBox="0 0 640 280" preserveAspectRatio="none"></svg>
              <div id="profile-tooltip" class="chart-tooltip hidden"></div>
            </div>
            <div class="chart-legend">
              <span><i class="swatch swatch-valid"></i> Weekday Avg (kW)</span>
              <span><i class="swatch swatch-weekend"></i> Weekend Avg (kW)</span>
            </div>
          </div>

          <div class="card">
            <div class="card-header">
              <div>
                <h2>Tariff &amp; Cost Estimator</h2>
                <p class="muted">Compare projected monthly costs against your current Teilzahlung</p>
              </div>
            </div>
            <div class="stat-list" id="analytics-stats"></div>
            <hr class="divider">
            <form id="tariff-form" class="form-grid">
              <label>Energy (€/kWh net)<input type="number" step="0.001" id="t-energy"></label>
              <label>Grid / Netz (€/kWh net)<input type="number" step="0.001" id="t-grid"></label>
              <label>Fixed Monthly (€ net)<input type="number" step="0.1" id="t-fixed"></label>
              <label>VAT / USt (%)<input type="number" step="0.5" id="t-vat"></label>
              <div class="form-actions full">
                <button class="btn btn-primary" type="submit">Save Tariff &amp; Recalculate</button>
              </div>
            </form>
          </div>
        </div>
      </section>

      <!-- ==================== ANLAGE & VERTRÄGE ==================== -->
      <section id="tab-asset" class="tab-panel">
        <div id="assets-container" class="stack"></div>
      </section>

      <!-- ==================== KONTO & DOKUMENTE ==================== -->
      <section id="tab-account" class="tab-panel">
        <div class="card">
          <div class="card-header wrap">
            <div>
              <h2>Konto / Saldobuchungen</h2>
              <p class="muted">Partial payments (Vorschreibung VS), payments received (Zahlung ZA), and account postings</p>
            </div>
            <div class="toolbar">
              <select id="ledger-year" class="select-compact"><option value="">All Years</option></select>
              <a id="link-csv-ledger" class="btn btn-ghost" href="/api/export/ledger.csv">Export Ledger CSV</a>
            </div>
          </div>
          <div class="table-wrap">
            <table class="data-table">
              <thead>
                <tr>
                  <th>Buchungsdatum</th>
                  <th>Belegnr.</th>
                  <th>Art</th>
                  <th>Buchungstext</th>
                  <th class="num">Soll (€)</th>
                  <th class="num">Haben (€)</th>
                  <th>Fällig am</th>
                </tr>
              </thead>
              <tbody id="ledger-tbody"></tbody>
            </table>
          </div>
        </div>

        <div class="three-col">
          <div class="card">
            <h3>Rechnungen (Invoices)</h3>
            <div id="invoices-list" class="muted">No invoices synced yet.</div>
          </div>
          <div class="card">
            <h3>Datenfreigabe (EEG / EDL)</h3>
            <div id="requests-list" class="muted">No data-sharing requests found.</div>
          </div>
          <div class="card">
            <h3>Nachrichten (Messages)</h3>
            <div id="messages-list" class="muted">No message threads found.</div>
          </div>
        </div>
      </section>

      <!-- ==================== INTEGRATIONS & SETTINGS ==================== -->
      <section id="tab-settings" class="tab-panel">
        <div class="two-col">
          <!-- Portal Auth & Schedule -->
          <div class="card">
            <div class="card-header">
              <div>
                <h2>Portal Connection (Read-Only)</h2>
                <p class="muted">Credentials are encrypted at rest (<span id="cipher-badge">—</span>). Strictly read-only RSC queries.</p>
              </div>
            </div>
            <form id="portal-form" class="form-grid">
              <label class="full">Portal Host URL
                <input type="url" id="s-portal-host" placeholder="https://provider-bkp.mein-portal.at" required>
              </label>
              <label>Base Path
                <input type="text" id="s-portal-base" placeholder="/bkp">
              </label>
              <label>Provider Name
                <input type="text" id="s-portal-provider" placeholder="Grid Operator Name">
              </label>
              <label class="full">Portal Email
                <input type="email" id="s-portal-email" autocomplete="username" placeholder="you@example.com">
              </label>
              <label class="full">Portal Password <span class="badge" id="pw-status">Not set</span>
                <input type="password" id="s-portal-password" autocomplete="current-password" placeholder="Leave blank to keep stored password">
              </label>
              <label>Sync Interval (min)
                <input type="number" id="s-sync-interval" min="15" max="1440">
              </label>
              <label>Lookback Days
                <input type="number" id="s-lookback-days" min="2" max="30">
              </label>
              <label>Settling Hour (Vienna)
                <input type="number" id="s-settling-hour" min="0" max="23">
              </label>
              <label class="checkbox-label">
                <input type="checkbox" id="s-auto-backfill"> Auto backfill on first sync
              </label>
              <div class="form-actions full">
                <button class="btn btn-primary" type="submit">Save Portal Settings</button>
                <button class="btn btn-secondary" id="btn-test-portal" type="button">Test Login</button>
              </div>
            </form>

            <hr class="divider">
            <h3>Historic Backfill (30-Day Chunked 15m Import)</h3>
            <div class="inline-row">
              <label>Optional Start Date <input type="date" id="backfill-start"></label>
              <button class="btn btn-secondary" id="btn-run-backfill" type="button">Run Full Historic Backfill</button>
            </div>
            <div id="portal-feedback" class="feedback hidden"></div>
          </div>

          <!-- Home Assistant & MQTT Discovery -->
          <div class="card">
            <div class="card-header">
              <div>
                <h2>Home Assistant (MQTT Discovery &amp; REST)</h2>
                <p class="muted">Zero-dependency MQTT 3.1.1 auto-discovery + native REST/statistics endpoints.</p>
              </div>
            </div>
            <form id="mqtt-form" class="form-grid">
              <label class="checkbox-label full">
                <input type="checkbox" id="s-mqtt-enabled"> Enable MQTT Discovery Publisher
              </label>
              <label>Broker Host
                <input type="text" id="s-mqtt-host" placeholder="192.168.50.50">
              </label>
              <label>Port
                <input type="number" id="s-mqtt-port" value="1883">
              </label>
              <label>Username
                <input type="text" id="s-mqtt-user" placeholder="mqtt-user">
              </label>
              <label>Password <span class="badge" id="mqtt-pw-status">Not set</span>
                <input type="password" id="s-mqtt-pass" placeholder="Leave blank to keep">
              </label>
              <label>Discovery Prefix
                <input type="text" id="s-mqtt-disc" placeholder="homeassistant">
              </label>
              <label>Topic Prefix
                <input type="text" id="s-mqtt-topic" placeholder="smartmeter_portal">
              </label>
              <label class="checkbox-label">
                <input type="checkbox" id="s-mqtt-tls"> Use TLS (8883)
              </label>
              <label class="checkbox-label">
                <input type="checkbox" id="s-mqtt-retain"> Retain Messages
              </label>
              <div class="form-actions full">
                <button class="btn btn-primary" type="submit">Save MQTT</button>
                <button class="btn btn-secondary" id="btn-test-mqtt" type="button">Test &amp; Publish Now</button>
              </div>
            </form>
            <div id="mqtt-feedback" class="feedback hidden"></div>

            <details class="snippet-box">
              <summary>Home Assistant REST Sensor YAML Snippet</summary>
              <pre id="ha-snippet"></pre>
            </details>
          </div>
        </div>

        <div class="two-col">
          <!-- InfluxDB -->
          <div class="card">
            <div class="card-header">
              <div>
                <h2>InfluxDB Push (v2 &amp; v1)</h2>
                <p class="muted">Writes exact 15-minute UTC timestamps in Influx Line Protocol.</p>
              </div>
            </div>
            <form id="influx-form" class="form-grid">
              <label class="checkbox-label full">
                <input type="checkbox" id="s-influx-enabled"> Enable InfluxDB Push After Sync
              </label>
              <label>Version
                <select id="s-influx-version">
                  <option value="v2">InfluxDB v2 (/api/v2/write)</option>
                  <option value="v1">InfluxDB v1 (/write)</option>
                </select>
              </label>
              <label>Measurement
                <input type="text" id="s-influx-meas" placeholder="smartmeter_energy">
              </label>
              <label class="full">InfluxDB Base URL
                <input type="url" id="s-influx-url" placeholder="http://192.168.50.60:8086">
              </label>
              <label>Org (v2)
                <input type="text" id="s-influx-org" placeholder="homelab">
              </label>
              <label>Bucket (v2) / DB (v1)
                <input type="text" id="s-influx-bucket" placeholder="smartmeter">
              </label>
              <label class="full">API Token (v2) <span class="badge" id="influx-tok-status">Not set</span>
                <input type="password" id="s-influx-token" placeholder="Leave blank to keep stored token">
              </label>
              <label>Username (v1)
                <input type="text" id="s-influx-user">
              </label>
              <label>Password (v1)
                <input type="password" id="s-influx-pass" placeholder="Leave blank to keep">
              </label>
              <div class="form-actions full">
                <button class="btn btn-primary" type="submit">Save InfluxDB</button>
                <button class="btn btn-secondary" id="btn-test-influx" type="button">Push Recent</button>
                <button class="btn btn-ghost" id="btn-push-influx-all" type="button">Push Full History</button>
              </div>
            </form>
            <div id="influx-feedback" class="feedback hidden"></div>
          </div>

          <!-- Prometheus & REST API -->
          <div class="card">
            <div class="card-header">
              <div>
                <h2>Prometheus &amp; Local REST API</h2>
                <p class="muted">Zero-auth LAN endpoints ready for Grafana, Prometheus, Node-RED, or scripts.</p>
              </div>
            </div>
            <div class="endpoint-list" id="endpoint-list"></div>
            <details class="snippet-box" open>
              <summary>Prometheus Scrape Config (prometheus.yml)</summary>
              <pre id="prom-snippet"></pre>
            </details>
          </div>
        </div>
      </section>

      <!-- ==================== LIVE LOGS ==================== -->
      <section id="tab-logs" class="tab-panel">
        <div class="card">
          <div class="card-header wrap">
            <div>
              <h2>Live Structured Logs (SSE)</h2>
              <p class="muted">Real-time service logs with automatic credential &amp; token redaction</p>
            </div>
            <div class="toolbar">
              <select id="log-level-filter" class="select-compact">
                <option value="">All Levels</option>
                <option value="INFO">INFO</option>
                <option value="WARNING">WARNING</option>
                <option value="ERROR">ERROR</option>
              </select>
              <button id="btn-clear-logs" class="btn btn-ghost" type="button">Clear View</button>
            </div>
          </div>
          <div id="log-console" class="log-console"></div>
        </div>

        <div class="card">
          <h3>Recent Sync Runs</h3>
          <div class="table-wrap">
            <table class="data-table">
              <thead>
                <tr>
                  <th>ID</th>
                  <th>Started</th>
                  <th>Trigger</th>
                  <th>Status</th>
                  <th class="num">Intervals</th>
                  <th class="num">Days</th>
                  <th>Summary</th>
                </tr>
              </thead>
              <tbody id="runs-tbody"></tbody>
            </table>
          </div>
        </div>
      </section>
    </main>
  </div>

  <script src="/static/app.js"></script>
</body>
</html>
__SM_PORTAL_EOF_STATIC_INDEX_HTML__
  cat <<'__SM_PORTAL_EOF_STATIC_STYLES_CSS__' >"${APP_DIR}/app/static/styles.css"
:root {
  --bg: #0b1120;
  --bg-elev: #111a2e;
  --bg-card: #15213a;
  --bg-input: #0e1628;
  --border: #243452;
  --text: #e6edf8;
  --muted: #8ea3c2;
  --accent: #38bdf8;
  --accent-2: #22c55e;
  --warn: #f59e0b;
  --danger: #ef4444;
  --weekend: #a78bfa;
  --shadow: 0 8px 24px rgba(0, 0, 0, 0.28);
  --radius: 12px;
}

[data-theme="light"] {
  --bg: #f1f5f9;
  --bg-elev: #ffffff;
  --bg-card: #ffffff;
  --bg-input: #f8fafc;
  --border: #d8e1ec;
  --text: #0f172a;
  --muted: #52637a;
  --accent: #0284c7;
  --accent-2: #16a34a;
  --warn: #d97706;
  --danger: #dc2626;
  --weekend: #7c3aed;
  --shadow: 0 4px 16px rgba(15, 23, 42, 0.08);
}

* { box-sizing: border-box; }

body {
  margin: 0;
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Inter, sans-serif;
  background: var(--bg);
  color: var(--text);
  line-height: 1.5;
}

.app-shell {
  max-width: 1360px;
  margin: 0 auto;
  padding: 18px 20px 48px;
}

.topbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 14px;
  padding: 14px 18px;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  box-shadow: var(--shadow);
}

.brand { display: flex; align-items: center; gap: 12px; }
.brand-icon {
  width: 40px; height: 40px;
  display: grid; place-items: center;
  border-radius: 10px;
  background: linear-gradient(135deg, var(--accent), var(--accent-2));
  color: #fff; font-size: 20px; font-weight: 700;
}
.brand h1 { margin: 0; font-size: 1.15rem; line-height: 1.2; }
.brand-sub { font-size: 0.8rem; color: var(--muted); }

.topbar-controls {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
}

.select-compact, input, select {
  background: var(--bg-input);
  color: var(--text);
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 7px 10px;
  font-size: 0.86rem;
}

.btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  border: 1px solid transparent;
  border-radius: 8px;
  padding: 8px 13px;
  font-size: 0.85rem;
  font-weight: 600;
  cursor: pointer;
  text-decoration: none;
  color: var(--text);
  background: var(--bg-input);
  transition: transform 0.08s ease, opacity 0.15s ease, border-color 0.15s ease;
}
.btn:hover { opacity: 0.92; border-color: var(--accent); }
.btn:active { transform: translateY(1px); }
.btn:disabled { opacity: 0.5; cursor: not-allowed; }
.btn-primary { background: var(--accent); color: #fff; }
.btn-secondary { background: var(--bg-card); border-color: var(--border); }
.btn-ghost { background: transparent; border-color: var(--border); }

.status-pill {
  display: inline-flex; align-items: center; gap: 7px;
  padding: 6px 11px; border-radius: 999px;
  font-size: 0.8rem; font-weight: 600;
  border: 1px solid var(--border);
  background: var(--bg-input);
}
.status-pill .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--muted); }
.pill-ok .dot { background: var(--accent-2); }
.pill-running .dot { background: var(--accent); animation: pulse 1.2s infinite; }
.pill-error .dot { background: var(--danger); }

@keyframes pulse {
  0%, 100% { opacity: 1; transform: scale(1); }
  50% { opacity: 0.4; transform: scale(0.85); }
}

.progress-banner, .alert-banner {
  margin-top: 14px;
  padding: 12px 16px;
  border-radius: var(--radius);
  border: 1px solid var(--border);
  background: var(--bg-card);
}
.alert-banner {
  display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px;
  border-color: var(--warn);
}
.progress-text { display: flex; justify-content: space-between; font-size: 0.85rem; margin-bottom: 8px; }
.progress-track { height: 7px; border-radius: 99px; background: var(--bg-input); overflow: hidden; }
.progress-fill { height: 100%; background: linear-gradient(90deg, var(--accent), var(--accent-2)); transition: width 0.3s ease; }

.hidden { display: none !important; }

.tabs {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-top: 16px;
  border-bottom: 1px solid var(--border);
  padding-bottom: 10px;
}
.tab {
  background: transparent;
  border: 1px solid transparent;
  color: var(--muted);
  padding: 8px 14px;
  border-radius: 8px;
  font-size: 0.88rem;
  font-weight: 600;
  cursor: pointer;
}
.tab:hover { color: var(--text); background: var(--bg-card); }
.tab.active {
  color: var(--text);
  background: var(--bg-card);
  border-color: var(--accent);
}

.tab-panel { display: none; margin-top: 18px; }
.tab-panel.active { display: block; }

.kpi-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(195px, 1fr));
  gap: 12px;
  margin-bottom: 16px;
}
.kpi-card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 14px 16px;
  box-shadow: var(--shadow);
}
.kpi-label { font-size: 0.78rem; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }
.kpi-value { font-size: 1.45rem; font-weight: 700; margin: 4px 0; }
.kpi-sub { font-size: 0.8rem; color: var(--muted); }

.card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 18px;
  margin-bottom: 16px;
  box-shadow: var(--shadow);
}
.card h2 { margin: 0 0 4px; font-size: 1.05rem; }
.card h3 { margin: 0 0 10px; font-size: 0.96rem; }
.muted { color: var(--muted); font-size: 0.84rem; margin: 0; }

.card-header {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 12px;
  margin-bottom: 14px;
}
.card-header.wrap { flex-wrap: wrap; }
.toolbar { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }

.segmented {
  display: inline-flex;
  background: var(--bg-input);
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 2px;
}
.segmented button {
  background: transparent;
  border: none;
  color: var(--muted);
  padding: 5px 10px;
  font-size: 0.8rem;
  font-weight: 600;
  border-radius: 6px;
  cursor: pointer;
}
.segmented button.active { background: var(--accent); color: #fff; }

.date-filter-bar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 10px;
  margin-bottom: 12px;
  font-size: 0.82rem;
  color: var(--muted);
}
.date-filter-bar label { display: inline-flex; align-items: center; gap: 6px; }
.spacer { flex: 1 1 auto; }

.chart-wrap {
  position: relative;
  width: 100%;
  min-height: 280px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 8px;
}
.chart-svg { width: 100%; height: 320px; display: block; }
#profile-chart { height: 270px; }

.chart-tooltip {
  position: absolute;
  pointer-events: none;
  background: var(--bg-elev);
  border: 1px solid var(--accent);
  border-radius: 8px;
  padding: 8px 10px;
  font-size: 0.79rem;
  box-shadow: var(--shadow);
  z-index: 20;
  white-space: nowrap;
}

.chart-legend {
  display: flex; flex-wrap: wrap; gap: 16px;
  margin-top: 10px; font-size: 0.8rem; color: var(--muted);
}
.swatch { display: inline-block; width: 10px; height: 10px; border-radius: 3px; margin-right: 5px; vertical-align: middle; }
.swatch-valid { background: var(--accent); }
.swatch-est { background: var(--warn); }
.swatch-prov { background: rgba(56, 189, 248, 0.45); border: 1px dashed var(--accent); }
.swatch-weekend { background: var(--weekend); }

.two-col { display: grid; grid-template-columns: repeat(auto-fit, minmax(420px, 1fr)); gap: 16px; }
.three-col { display: grid; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); gap: 16px; }
.stack { display: flex; flex-direction: column; gap: 16px; }

.kv-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
  gap: 10px 16px;
}
.kv-item {
  padding: 9px 11px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  border-radius: 8px;
}
.kv-key { font-size: 0.74rem; color: var(--muted); text-transform: uppercase; letter-spacing: 0.03em; }
.kv-val { font-size: 0.9rem; font-weight: 600; word-break: break-word; margin-top: 2px; }

.stat-list { display: grid; grid-template-columns: repeat(2, 1fr); gap: 10px; }
.divider { border: none; border-top: 1px solid var(--border); margin: 16px 0; }

.form-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 12px;
}
.form-grid label {
  display: flex;
  flex-direction: column;
  gap: 5px;
  font-size: 0.82rem;
  color: var(--muted);
}
.form-grid .full { grid-column: 1 / -1; }
.checkbox-label { flex-direction: row !important; align-items: center; gap: 8px !important; color: var(--text) !important; }
.form-actions { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 4px; }
.inline-row { display: flex; flex-wrap: wrap; align-items: flex-end; gap: 10px; }
.inline-row label { display: flex; flex-direction: column; gap: 4px; font-size: 0.82rem; color: var(--muted); }

.badge {
  display: inline-block;
  padding: 2px 7px;
  border-radius: 999px;
  font-size: 0.72rem;
  font-weight: 600;
  background: var(--bg-input);
  border: 1px solid var(--border);
  color: var(--muted);
}
.badge-ok { border-color: var(--accent-2); color: var(--accent-2); }
.badge-warn { border-color: var(--warn); color: var(--warn); }

.feedback {
  margin-top: 10px;
  padding: 9px 12px;
  border-radius: 8px;
  font-size: 0.84rem;
  border: 1px solid var(--border);
  background: var(--bg-input);
}
.feedback.ok { border-color: var(--accent-2); color: var(--accent-2); }
.feedback.err { border-color: var(--danger); color: var(--danger); }

.table-wrap { overflow-x: auto; }
.data-table { width: 100%; border-collapse: collapse; font-size: 0.85rem; }
.data-table th, .data-table td {
  padding: 9px 10px;
  border-bottom: 1px solid var(--border);
  text-align: left;
}
.data-table th { color: var(--muted); font-weight: 600; font-size: 0.78rem; text-transform: uppercase; }
.data-table .num { text-align: right; font-variant-numeric: tabular-nums; }

.endpoint-list { display: flex; flex-direction: column; gap: 7px; margin-bottom: 12px; }
.endpoint-item {
  display: flex; align-items: center; justify-content: space-between; gap: 8px;
  padding: 7px 10px; border-radius: 8px;
  background: var(--bg-input); border: 1px solid var(--border);
  font-size: 0.82rem;
}
.endpoint-item a { color: var(--accent); text-decoration: none; font-family: ui-monospace, monospace; }
.endpoint-item a:hover { text-decoration: underline; }

.snippet-box { margin-top: 12px; }
.snippet-box summary { cursor: pointer; font-size: 0.84rem; font-weight: 600; color: var(--accent); }
.snippet-box pre {
  margin: 8px 0 0;
  padding: 10px 12px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  border-radius: 8px;
  font-size: 0.76rem;
  overflow-x: auto;
  color: var(--text);
}

.log-console {
  background: #060a14;
  color: #cbd5e1;
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 12px;
  height: 360px;
  overflow-y: auto;
  font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: 0.78rem;
  line-height: 1.45;
}
.log-line { white-space: pre-wrap; word-break: break-word; }
.log-INFO { color: #93c5fd; }
.log-WARNING { color: #fbbf24; }
.log-ERROR { color: #f87171; }

@media (max-width: 720px) {
  .two-col, .form-grid { grid-template-columns: 1fr; }
  .stat-list { grid-template-columns: 1fr; }
}
__SM_PORTAL_EOF_STATIC_STYLES_CSS__
  cat <<'__SM_PORTAL_EOF_STATIC_APP_JS__' >"${APP_DIR}/app/static/app.js"
(() => {
  const state = {
    assets: [],
    config: null,
    status: null,
    selectedMp: null,
    selectedChannel: "1-1:1.9.0 G.01",
    resolution: "15m",
    rangeDays: 7,
    customFrom: null,
    customTo: null,
    logs: [],
    logFilter: "",
    sse: null,
  };

  const $ = (id) => document.getElementById(id);

  function fmtNum(v, decimals = 2) {
    if (v === null || v === undefined || Number.isNaN(Number(v))) return "—";
    return Number(v).toLocaleString("de-AT", {
      minimumFractionDigits: decimals,
      maximumFractionDigits: decimals,
    });
  }

  function fmtEur(v) {
    if (v === null || v === undefined || Number.isNaN(Number(v))) return "—";
    return `€ ${fmtNum(v, 2)}`;
  }

  function fmtDate(iso) {
    if (!iso) return "—";
    return String(iso).slice(0, 10);
  }

  function escHtml(str) {
    return String(str ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  async function api(path, opts = {}) {
    const res = await fetch(path, {
      headers: { "Content-Type": "application/json", ...(opts.headers || {}) },
      ...opts,
    });
    const text = await res.text();
    let data = {};
    try { data = text ? JSON.parse(text) : {}; } catch { data = { raw: text }; }
    if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
    return data;
  }

  function showFeedback(elId, ok, msg) {
    const el = $(elId);
    el.textContent = msg;
    el.className = `feedback ${ok ? "ok" : "err"}`;
  }

  // ---- Theme ----
  function initTheme() {
    const saved = localStorage.getItem("sm_theme") || "dark";
    document.documentElement.setAttribute("data-theme", saved);
    $("btn-theme").addEventListener("click", () => {
      const cur = document.documentElement.getAttribute("data-theme") === "dark" ? "light" : "dark";
      document.documentElement.setAttribute("data-theme", cur);
      localStorage.setItem("sm_theme", cur);
    });
  }

  // ---- Tabs ----
  function switchTab(name) {
    document.querySelectorAll(".tab").forEach((b) => b.classList.toggle("active", b.dataset.tab === name));
    document.querySelectorAll(".tab-panel").forEach((p) => p.classList.toggle("active", p.id === `tab-${name}`));
    if (name === "analytics") loadAnalytics();
    if (name === "account") loadAccountSection();
  }

  function initTabs() {
    document.querySelectorAll(".tab").forEach((btn) => {
      btn.addEventListener("click", () => switchTab(btn.dataset.tab));
    });
    $("btn-goto-settings").addEventListener("click", () => switchTab("settings"));
  }

  // ---- Date Helpers ----
  function isoDaysAgo(days) {
    const d = new Date();
    d.setDate(d.getDate() - days);
    return d.toISOString().slice(0, 10);
  }

  function computeRange() {
    if (state.customFrom || state.customTo) {
      return { from: state.customFrom || "", to: state.customTo || "" };
    }
    if (state.rangeDays === 0) return { from: "", to: "" };
    return { from: isoDaysAgo(state.rangeDays), to: new Date().toISOString().slice(0, 10) };
  }

  // ---- Load Status, Assets, Config ----
  async function loadStatus() {
    const data = await api("/api/status");
    state.status = data;
    $("setup-banner").classList.toggle("hidden", Boolean(data.configured));

    const sync = data.sync || {};
    const pill = $("sync-badge");
    const txt = $("sync-badge-text");
    pill.className = "status-pill";
    if (sync.running) {
      pill.classList.add("pill-running");
      txt.textContent = sync.mode === "backfill" ? "Backfilling..." : "Syncing...";
    } else if (sync.last_status === "ok") {
      pill.classList.add("pill-ok");
      txt.textContent = "Synced";
    } else if (sync.last_status === "error") {
      pill.classList.add("pill-error");
      txt.textContent = "Sync Error";
    } else {
      txt.textContent = "Idle";
    }

    const pb = $("progress-banner");
    if (sync.running) {
      pb.classList.remove("hidden");
      $("progress-label").textContent = sync.progress_label || "Syncing...";
      const total = sync.progress_total || 0;
      const cur = sync.progress_current || 0;
      $("progress-count").textContent = total > 0 ? `${cur} / ${total} windows` : "";
      $("progress-fill").style.width = total > 0 ? `${Math.round((cur / total) * 100)}%` : "35%";
    } else {
      pb.classList.add("hidden");
    }

    renderSyncRuns(data.recent_runs || []);
    return data;
  }

  async function loadAssets() {
    const data = await api("/api/assets");
    state.assets = data.assets || [];

    const mpSelect = $("mp-select");
    const prevMp = state.selectedMp;
    const allMps = [];
    state.assets.forEach((a) => {
      (a.metering_points || []).forEach((mp) => {
        allMps.push({ asset: a, mp });
      });
    });

    mpSelect.innerHTML = "";
    if (!allMps.length) {
      mpSelect.innerHTML = `<option value="">No metering point yet</option>`;
      state.selectedMp = null;
    } else {
      allMps.forEach(({ asset, mp }) => {
        const opt = document.createElement("option");
        opt.value = mp.metering_point;
        opt.textContent = `${asset.assetnumber ? `Anlage ${asset.assetnumber} · ` : ""}${mp.metering_point}`;
        mpSelect.appendChild(opt);
      });
      state.selectedMp = allMps.some((x) => x.mp.metering_point === prevMp) ? prevMp : allMps[0].mp.metering_point;
      mpSelect.value = state.selectedMp;
    }

    populateChannels();
    renderKpis();
    renderAssetCards();
  }

  function findSelectedContext() {
    for (const a of state.assets) {
      for (const mp of a.metering_points || []) {
        if (mp.metering_point === state.selectedMp) return { asset: a, mp };
      }
    }
    return { asset: state.assets[0] || null, mp: null };
  }

  function populateChannels() {
    const { mp } = findSelectedContext();
    const sel = $("channel-select");
    const channels = (mp && mp.channels && mp.channels.length)
      ? mp.channels
      : [{ code: "1-1:1.9.0 G.01", label: "Verbrauch (gemessen)" }];
    sel.innerHTML = "";
    channels.forEach((c) => {
      const opt = document.createElement("option");
      opt.value = c.code;
      opt.textContent = `${c.label} (${c.code})`;
      sel.appendChild(opt);
    });
    if (channels.some((c) => c.code === state.selectedChannel)) {
      sel.value = state.selectedChannel;
    } else {
      state.selectedChannel = channels[0].code;
      sel.value = state.selectedChannel;
    }
  }

  function renderKpis() {
    const { asset, mp } = findSelectedContext();
    const sum = mp?.summary?.consumption;
    const latest = sum?.latest_settled_day || sum?.latest_day;
    $("kpi-latest-day").textContent = latest ? `${fmtNum(latest.value_kwh, 2)} kWh` : "—";
    $("kpi-latest-day-sub").textContent = latest
      ? `${latest.vienna_day} (${latest.settled ? "settled" : "provisional"})`
      : "No readings archived yet";

    $("kpi-month").textContent = sum ? `${fmtNum(sum.month_to_date_kwh, 2)} kWh` : "—";
    $("kpi-month-sub").textContent = sum ? `Year-to-date: ${fmtNum(sum.year_to_date_kwh, 1)} kWh` : "—";

    $("kpi-30d").textContent = sum ? `${fmtNum(sum.rolling_30d_kwh, 1)} kWh` : "—";
    $("kpi-30d-sub").textContent = sum ? `Last 7d: ${fmtNum(sum.rolling_7d_kwh, 1)} kWh` : "—";

    $("kpi-peak").textContent = sum ? `${fmtNum(sum.peak_power_30d_kw, 2)} kW` : "—";
    $("kpi-peak-sub").textContent = sum?.latest_15m
      ? `Latest 15m: ${fmtNum(sum.latest_15m.value_kwh, 3)} kWh`
      : "—";

    $("kpi-partpay").textContent = asset ? fmtEur(asset.part_payment) : "—";
    $("kpi-balance-sub").textContent = asset
      ? `Balance: ${fmtEur(asset.bank_balance)} · Next: ${asset.next_payoff_label || "—"}`
      : "—";

    $("kpi-archived").textContent = sum ? `${sum.intervals_stored.toLocaleString("de-AT")}` : "0";
    $("kpi-archived-sub").textContent = sum && sum.first_day
      ? `${sum.first_day} → ${sum.last_day} (${sum.days_stored}d)`
      : "Waiting for first sync";
  }

  // ---- Main Energy Chart (SVG) ----
  async function loadMainChart() {
    const range = computeRange();
    const mp = state.selectedMp || "";
    const ch = state.selectedChannel;
    const q = new URLSearchParams();
    if (mp) q.set("metering_point", mp);
    if (ch) q.set("channel", ch);
    if (range.from) q.set("from", range.from);
    if (range.to) q.set("to", range.to);

    $("link-csv-15m").href = `/api/export/consumption.csv?${q.toString()}`;
    $("link-csv-daily").href = `/api/export/daily.csv?${q.toString()}`;

    if (!mp) {
      drawEmptySvg($("main-chart"), "No archived data yet. Configure your portal credentials and run Sync.");
      return;
    }

    let points = [];
    if (state.resolution === "15m") {
      const res = await api(`/api/consumption/15m?${q.toString()}`);
      points = (res.intervals || []).map((r) => ({
        label: r.interval_start_local.slice(5, 16).replace("T", " "),
        fullLabel: `${r.interval_start_local.slice(0, 16).replace("T", " ")} → ${r.interval_end_local.slice(11, 16)}`,
        value: r.value_kwh,
        powerKw: r.power_kw,
        level: r.level,
        status: r.status,
        settled: r.settled,
      }));
      $("chart-meta").textContent = `${points.length} quarter-hour intervals (${ch}) · Total: ${fmtNum(points.reduce((a, b) => a + b.value, 0), 2)} kWh`;
    } else if (state.resolution === "daily") {
      const res = await api(`/api/consumption/daily?${q.toString()}`);
      points = (res.days || []).map((r) => ({
        label: r.vienna_day.slice(5),
        fullLabel: `${r.vienna_day} (${r.intervals_count}/${r.expected_intervals} intervals)`,
        value: r.value_kwh,
        status: r.status,
        settled: r.settled,
      }));
      $("chart-meta").textContent = `${points.length} days (${ch}) · Total: ${fmtNum(points.reduce((a, b) => a + b.value, 0), 2)} kWh`;
    } else {
      const res = await api(`/api/consumption/monthly?metering_point=${encodeURIComponent(mp)}&channel=${encodeURIComponent(ch)}`);
      points = (res.months || []).map((r) => ({
        label: r.month,
        fullLabel: `${r.month} (${r.days_count} days, avg ${fmtNum(r.avg_daily_kwh, 2)} kWh/d)`,
        value: r.value_kwh,
        status: "VALID",
        settled: true,
      }));
      $("chart-meta").textContent = `${points.length} months (${ch}) · Total: ${fmtNum(points.reduce((a, b) => a + b.value, 0), 2)} kWh`;
    }

    drawBarChart($("main-chart"), $("chart-tooltip"), points, state.resolution === "15m");
  }

  function drawEmptySvg(svg, message) {
    svg.innerHTML = `<text x="50%" y="50%" text-anchor="middle" fill="var(--muted)" font-size="14">${escHtml(message)}</text>`;
  }

  function drawBarChart(svg, tooltip, points, showPower) {
    if (!points.length) {
      drawEmptySvg(svg, "No readings in selected date range.");
      return;
    }
    const W = 960, H = 320;
    const pad = { top: 20, right: 16, bottom: 38, left: 56 };
    const cw = W - pad.left - pad.right;
    const ch = H - pad.top - pad.bottom;
    const maxVal = Math.max(...points.map((p) => p.value), 0.01) * 1.1;

    let html = "";
    // Horizontal grid + Y labels
    for (let i = 0; i <= 4; i++) {
      const y = pad.top + (ch * i) / 4;
      const val = maxVal * (1 - i / 4);
      html += `<line x1="${pad.left}" y1="${y}" x2="${W - pad.right}" y2="${y}" stroke="var(--border)" stroke-dasharray="3,3" />`;
      html += `<text x="${pad.left - 8}" y="${y + 4}" text-anchor="end" fill="var(--muted)" font-size="11">${fmtNum(val, maxVal < 2 ? 2 : 1)}</text>`;
    }

    const step = cw / points.length;
    const barW = Math.max(1.5, Math.min(28, step * 0.78));
    points.forEach((p, idx) => {
      const bh = Math.max(1, (p.value / maxVal) * ch);
      const x = pad.left + idx * step + (step - barW) / 2;
      const y = pad.top + ch - bh;
      let fill = "var(--accent)";
      if (p.status === "ESTIMATED") fill = "var(--warn)";
      const opacity = p.settled ? "0.92" : "0.45";
      html += `<rect class="bar" data-idx="${idx}" x="${x.toFixed(2)}" y="${y.toFixed(2)}" width="${barW.toFixed(2)}" height="${bh.toFixed(2)}" rx="2" fill="${fill}" fill-opacity="${opacity}" />`;
    });

    // X-axis tick labels (~8 ticks)
    const tickStep = Math.max(1, Math.ceil(points.length / 8));
    for (let i = 0; i < points.length; i += tickStep) {
      const x = pad.left + i * step + step / 2;
      html += `<text x="${x.toFixed(1)}" y="${H - 12}" text-anchor="middle" fill="var(--muted)" font-size="11">${escHtml(points[i].label)}</text>`;
    }

    svg.innerHTML = html;

    svg.onmousemove = (ev) => {
      const rect = svg.getBoundingClientRect();
      const relX = ((ev.clientX - rect.left) / rect.width) * W;
      const idx = Math.floor((relX - pad.left) / step);
      if (idx < 0 || idx >= points.length) {
        tooltip.classList.add("hidden");
        return;
      }
      const p = points[idx];
      tooltip.innerHTML = `
        <strong>${escHtml(p.fullLabel)}</strong><br>
        Energy: <b>${fmtNum(p.value, showPower ? 3 : 2)} kWh</b>
        ${showPower ? `<br>Avg Power: <b>${fmtNum(p.powerKw, 2)} kW</b>` : ""}
        <br>Quality: ${escHtml(p.level || p.status)} · ${p.settled ? "Settled" : "Provisional"}
      `;
      tooltip.classList.remove("hidden");
      const leftPx = Math.min(rect.width - 210, Math.max(8, ev.clientX - rect.left + 12));
      tooltip.style.left = `${leftPx}px`;
      tooltip.style.top = `14px`;
    };
    svg.onmouseleave = () => tooltip.classList.add("hidden");
  }

  // ---- Analytics ----
  async function loadAnalytics() {
    if (!state.selectedMp) {
      drawEmptySvg($("profile-chart"), "No data available.");
      $("analytics-stats").innerHTML = "";
      return;
    }
    const days = $("analytics-days").value;
    const data = await api(
      `/api/analytics/profile?metering_point=${encodeURIComponent(state.selectedMp)}&channel=${encodeURIComponent(state.selectedChannel)}&days=${days}`
    );
    drawProfileChart(data.hourly_profile || []);

    const { asset } = findSelectedContext();
    const ce = data.cost_estimate || {};
    const stats = [
      ["Avg Daily Consumption", `${fmtNum(data.avg_daily_kwh, 2)} kWh/day`],
      ["Baseload (5th pct)", `${fmtNum(data.baseload_w, 0)} W (${fmtNum(data.baseload_kw, 3)} kW)`],
      ["Peak 15m Demand", data.peak_interval ? `${fmtNum(data.peak_interval.power_kw, 2)} kW` : "—"],
      ["Projected Annual", `${fmtNum(data.projected_yearly_kwh, 0)} kWh/yr`],
      ["Est. Monthly Cost", ce.projected_monthly_eur !== undefined ? fmtEur(ce.projected_monthly_eur) : "—"],
      ["Current Teilzahlung", asset ? fmtEur(asset.part_payment) : "—"],
    ];
    $("analytics-stats").innerHTML = stats
      .map(([k, v]) => `<div class="kv-item"><div class="kv-key">${escHtml(k)}</div><div class="kv-val">${escHtml(v)}</div></div>`)
      .join("");
  }

  function drawProfileChart(profile) {
    const svg = $("profile-chart");
    const tooltip = $("profile-tooltip");
    if (!profile.length) {
      drawEmptySvg(svg, "No hourly profile data yet.");
      return;
    }
    const W = 640, H = 280;
    const pad = { top: 20, right: 16, bottom: 34, left: 46 };
    const cw = W - pad.left - pad.right;
    const ch = H - pad.top - pad.bottom;
    const maxKw = Math.max(...profile.map((p) => Math.max(p.weekday_kw, p.weekend_kw)), 0.1) * 1.15;

    let html = "";
    for (let i = 0; i <= 4; i++) {
      const y = pad.top + (ch * i) / 4;
      const val = maxKw * (1 - i / 4);
      html += `<line x1="${pad.left}" y1="${y}" x2="${W - pad.right}" y2="${y}" stroke="var(--border)" stroke-dasharray="3,3" />`;
      html += `<text x="${pad.left - 8}" y="${y + 4}" text-anchor="end" fill="var(--muted)" font-size="11">${fmtNum(val, 2)}</text>`;
    }

    const toPath = (key) => profile.map((p, i) => {
      const x = pad.left + (i / 23) * cw;
      const y = pad.top + ch - (p[key] / maxKw) * ch;
      return `${i === 0 ? "M" : "L"}${x.toFixed(1)},${y.toFixed(1)}`;
    }).join(" ");

    html += `<path d="${toPath("weekday_kw")}" fill="none" stroke="var(--accent)" stroke-width="2.5" />`;
    html += `<path d="${toPath("weekend_kw")}" fill="none" stroke="var(--weekend)" stroke-width="2.5" stroke-dasharray="5,3" />`;

    for (let h = 0; h < 24; h += 3) {
      const x = pad.left + (h / 23) * cw;
      html += `<text x="${x.toFixed(1)}" y="${H - 10}" text-anchor="middle" fill="var(--muted)" font-size="11">${String(h).padStart(2, "0")}:00</text>`;
    }
    svg.innerHTML = html;

    svg.onmousemove = (ev) => {
      const rect = svg.getBoundingClientRect();
      const relX = ((ev.clientX - rect.left) / rect.width) * W;
      const h = Math.round(((relX - pad.left) / cw) * 23);
      if (h < 0 || h > 23) { tooltip.classList.add("hidden"); return; }
      const p = profile[h];
      tooltip.innerHTML = `<strong>${p.label}</strong><br>Weekday: <b>${fmtNum(p.weekday_kw, 3)} kW</b><br>Weekend: <b>${fmtNum(p.weekend_kw, 3)} kW</b>`;
      tooltip.classList.remove("hidden");
      tooltip.style.left = `${Math.min(rect.width - 170, Math.max(8, ev.clientX - rect.left + 12))}px`;
      tooltip.style.top = "12px";
    };
    svg.onmouseleave = () => tooltip.classList.add("hidden");
  }

  // ---- Anlage & Verträge ----
  function renderAssetCards() {
    const wrap = $("assets-container");
    if (!state.assets.length) {
      wrap.innerHTML = `<div class="card"><p class="muted">No Anlagen synced yet. Configure your portal credentials and run Sync.</p></div>`;
      return;
    }

    wrap.innerHTML = state.assets.map((a) => {
      const address = [a.street, a.housenumber].filter(Boolean).join(" ") + (a.plz || a.location ? `, ${a.plz} ${a.location}` : "");
      const mpsHtml = (a.metering_points || []).map((mp) => `
        <hr class="divider">
        <h3>Zählpunkt: <code>${escHtml(mp.metering_point)}</code> <span class="badge badge-ok">${escHtml(mp.type_label)}</span></h3>
        <div class="kv-grid">
          <div class="kv-item"><div class="kv-key">Zählernummer (Serial)</div><div class="kv-val">${escHtml(mp.serial_number || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Stromlieferant</div><div class="kv-val">${escHtml(mp.el_name || mp.el || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Netzbetreiber</div><div class="kv-val">${escHtml(mp.nb || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Smart Meter Modus</div><div class="kv-val">${escHtml(mp.sm_group_shortcut || (mp.smart_meter ? "Smart Meter" : "Standard"))}</div></div>
          <div class="kv-item"><div class="kv-key">Lastprofil</div><div class="kv-val">${escHtml(mp.lastprofil_name || mp.lastprofil_code || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Netznutzungs- / Verlustebene</div><div class="kv-val">${escHtml(`${mp.netznutzung_ebene ?? "—"} / ${mp.netzverlust_ebene ?? "—"}`)}</div></div>
          <div class="kv-item"><div class="kv-key">Lieferung seit</div><div class="kv-val">${escHtml(mp.delivery_from || mp.vondat || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Tarif / Arbeitspreis</div><div class="kv-val">${escHtml((mp.tariff_names || []).join(", ") || "—")}</div></div>
        </div>
      `).join("");

      const c = a.contact || {};
      const contactHtml = c.company ? `
        <hr class="divider">
        <h3>Netzbetreiber Kontakt</h3>
        <div class="kv-grid">
          <div class="kv-item"><div class="kv-key">Unternehmen</div><div class="kv-val">${escHtml(c.company)}</div></div>
          <div class="kv-item"><div class="kv-key">Telefon</div><div class="kv-val">${escHtml(c.phonenumber || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">E-Mail</div><div class="kv-val">${escHtml(c.email || "—")}</div></div>
          <div class="kv-item"><div class="kv-key">Adresse</div><div class="kv-val">${escHtml(`${c.street || ""} ${c.housenumber || ""}, ${c.plz || ""} ${c.location || ""}`)}</div></div>
        </div>
      ` : "";

      return `
        <div class="card">
          <div class="card-header wrap">
            <div>
              <h2>Anlage ${escHtml(a.assetnumber || a.vertrags_id)} (${escHtml(a.energy_type_label)})</h2>
              <p class="muted">Vertrags-ID: ${escHtml(a.vertrags_id)} · ${escHtml(address)}</p>
            </div>
            <span class="badge ${a.is_active ? "badge-ok" : "badge-warn"}">${a.is_active ? "Aktiv" : "Inaktiv"}</span>
          </div>
          <div class="kv-grid">
            <div class="kv-item"><div class="kv-key">Anlagennummer</div><div class="kv-val">${escHtml(a.assetnumber || "—")}</div></div>
            <div class="kv-item"><div class="kv-key">Vertragsnummer</div><div class="kv-val">${escHtml(a.contractnumber || "—")}</div></div>
            <div class="kv-item"><div class="kv-key">Geschäftspartner / Kundennummer</div><div class="kv-val">${escHtml(a.customernumber || "—")}</div></div>
            <div class="kv-item"><div class="kv-key">Vertragsbeginn</div><div class="kv-val">${escHtml(fmtDate(a.contract_start_at))}</div></div>
            <div class="kv-item"><div class="kv-key">Abrechnungszeitraum</div><div class="kv-val">${escHtml(`${fmtDate(a.billing_from)} – ${fmtDate(a.billing_to)}`)}</div></div>
            <div class="kv-item"><div class="kv-key">Nächste Abrechnung</div><div class="kv-val">${escHtml(a.next_payoff_label || "—")}</div></div>
            <div class="kv-item"><div class="kv-key">Teilzahlung / Zahlungsart</div><div class="kv-val">${escHtml(`${fmtEur(a.part_payment)} (${a.payment_typ || "—"})`)}</div></div>
            <div class="kv-item"><div class="kv-key">Kontostand</div><div class="kv-val">${escHtml(fmtEur(a.bank_balance))}</div></div>
          </div>
          ${mpsHtml}
          ${contactHtml}
        </div>
      `;
    }).join("");
  }

  // ---- Konto, Rechnungen, Requests, Messages ----
  async function loadAccountSection() {
    const year = $("ledger-year").value;
    const q = year ? `?year=${encodeURIComponent(year)}` : "";
    const [ledgerRes, invRes, reqRes, msgRes] = await Promise.all([
      api(`/api/account/ledger${q}`),
      api("/api/invoices"),
      api("/api/requests"),
      api("/api/messages"),
    ]);

    $("link-csv-ledger").href = `/api/export/ledger.csv${q}`;
    const rows = ledgerRes.ledger || [];
    if (!year) {
      const years = [...new Set(rows.map((r) => String(r.entry_date || "").slice(0, 4)).filter((y) => /^\d{4}$/.test(y)))].sort().reverse();
      const sel = $("ledger-year");
      const cur = sel.value;
      sel.innerHTML = `<option value="">All Years</option>` + years.map((y) => `<option value="${y}">${y}</option>`).join("");
      sel.value = cur;
    }

    $("ledger-tbody").innerHTML = rows.length
      ? rows.map((r) => `
        <tr>
          <td>${escHtml(fmtDate(r.entry_date))}</td>
          <td>${escHtml(r.document_number)}</td>
          <td><span class="badge">${escHtml(r.document_typ)}</span></td>
          <td>${escHtml(r.book_entry_text)}</td>
          <td class="num">${r.soll ? fmtEur(r.soll) : "—"}</td>
          <td class="num">${r.haben ? fmtEur(r.haben) : "—"}</td>
          <td>${escHtml(fmtDate(r.expire_date))}</td>
        </tr>`).join("")
      : `<tr><td colspan="7" class="muted">No account postings found.</td></tr>`;

    const invs = invRes.invoices || [];
    $("invoices-list").innerHTML = invs.length
      ? invs.map((i) => `<div class="kv-item" style="margin-bottom:8px"><div class="kv-key">${escHtml(fmtDate(i.invoice_date))} · #${escHtml(i.invoice_number || i.invoice_key)}</div><div class="kv-val">${i.amount !== null ? fmtEur(i.amount) : "—"} (${i.total_usage !== null ? `${fmtNum(i.total_usage, 1)} kWh` : "—"})</div></div>`).join("")
      : "No invoices issued yet.";

    const reqs = reqRes.requests || [];
    $("requests-list").innerHTML = reqs.length
      ? reqs.map((r) => `<div class="kv-item" style="margin-bottom:8px"><div class="kv-key">${escHtml(r.release_type || "Consent")} · ${escHtml(r.metering_interval)}</div><div class="kv-val">${escHtml(r.inquiry_name || r.request_id)}</div></div>`).join("")
      : "No active EEG/EDL data-sharing consents.";

    const msgs = msgRes.messages || [];
    $("messages-list").innerHTML = msgs.length
      ? msgs.map((m) => `<div class="kv-item" style="margin-bottom:8px"><div class="kv-key">${escHtml(fmtDate(m.created_at))} · ${escHtml(m.category)}</div><div class="kv-val">${escHtml(m.subject)}</div></div>`).join("")
      : "No portal messages.";
  }

  // ---- Config & Settings ----
  async function loadConfig() {
    const cfg = await api("/api/config");
    state.config = cfg;
    $("app-title").textContent = cfg.ui?.title || "Smart Meter Portal";
    $("app-subtitle").textContent = `${cfg.portal?.provider_name || "WPO"} · ${cfg.portal?.host || ""}`;

    $("cipher-badge").textContent = cfg.credentials?.cipher || "Encrypted";
    $("s-portal-host").value = cfg.portal?.host || "";
    $("s-portal-base").value = cfg.portal?.base_path || "/bkp";
    $("s-portal-provider").value = cfg.portal?.provider_name || "";
    $("s-portal-email").value = cfg.credentials?.portal_email || "";
    $("s-portal-password").value = "";
    $("pw-status").textContent = cfg.credentials?.has_portal_password ? "Stored (encrypted)" : "Not set";
    $("pw-status").className = `badge ${cfg.credentials?.has_portal_password ? "badge-ok" : ""}`;
    $("s-sync-interval").value = cfg.portal?.sync_interval_minutes ?? 120;
    $("s-lookback-days").value = cfg.portal?.lookback_days ?? 4;
    $("s-settling-hour").value = cfg.portal?.settling_hour_vienna ?? 12;
    $("s-auto-backfill").checked = Boolean(cfg.portal?.auto_backfill_on_first_sync);

    // Tariff
    $("t-energy").value = cfg.tariff?.energy_price_eur_kwh ?? 0.16;
    $("t-grid").value = cfg.tariff?.grid_price_eur_kwh ?? 0.08;
    $("t-fixed").value = cfg.tariff?.fixed_monthly_eur ?? 12.0;
    $("t-vat").value = cfg.tariff?.vat_percent ?? 20.0;

    // MQTT
    const mqtt = cfg.exporters?.mqtt || {};
    $("s-mqtt-enabled").checked = Boolean(mqtt.enabled);
    $("s-mqtt-host").value = mqtt.host || "";
    $("s-mqtt-port").value = mqtt.port ?? 1883;
    $("s-mqtt-user").value = mqtt.username || "";
    $("s-mqtt-pass").value = "";
    $("mqtt-pw-status").textContent = cfg.credentials?.has_mqtt_password ? "Stored" : "Not set";
    $("s-mqtt-disc").value = mqtt.discovery_prefix || "homeassistant";
    $("s-mqtt-topic").value = mqtt.topic_prefix || "smartmeter_portal";
    $("s-mqtt-tls").checked = Boolean(mqtt.use_tls);
    $("s-mqtt-retain").checked = mqtt.retain !== false;

    // InfluxDB
    const inf = cfg.exporters?.influxdb || {};
    $("s-influx-enabled").checked = Boolean(inf.enabled);
    $("s-influx-version").value = inf.version || "v2";
    $("s-influx-meas").value = inf.measurement || "smartmeter_energy";
    $("s-influx-url").value = inf.url || "";
    $("s-influx-org").value = inf.org || "";
    $("s-influx-bucket").value = inf.version === "v1" ? (inf.database || "smartmeter") : (inf.bucket || "smartmeter");
    $("s-influx-token").value = "";
    $("influx-tok-status").textContent = cfg.credentials?.has_influxdb_token ? "Stored" : "Not set";
    $("s-influx-user").value = inf.username || "";
    $("s-influx-pass").value = "";

    renderSnippets();
  }

  function renderSnippets() {
    const origin = window.location.origin;
    const hostPort = window.location.host;
    $("ha-snippet").textContent = `rest:
  - resource: ${origin}/api/homeassistant/summary
    scan_interval: 1800
    sensor:
      - name: "Smart Meter Total Consumption"
        value_template: "{{ value_json.primary.consumption.total_archived_kwh }}"
        unit_of_measurement: "kWh"
        device_class: energy
        state_class: total_increasing
      - name: "Smart Meter Latest Day"
        value_template: "{{ value_json.primary.consumption.latest_settled_day.value_kwh }}"
        unit_of_measurement: "kWh"
        device_class: energy`;

    $("prom-snippet").textContent = `scrape_configs:
  - job_name: "smartmeter_portal"
    scrape_interval: 60s
    metrics_path: /metrics
    static_configs:
      - targets: ["${hostPort}"]`;

    const endpoints = [
      ["Prometheus Metrics", "/metrics"],
      ["Health Check", "/healthz"],
      ["Assets & Contracts JSON", "/api/assets"],
      ["15-Min Consumption JSON", "/api/consumption/15m"],
      ["Daily Totals JSON", "/api/consumption/daily"],
      ["Monthly Rollup JSON", "/api/consumption/monthly"],
      ["Hourly Analytics JSON", "/api/analytics/profile?days=30"],
      ["Account Ledger JSON", "/api/account/ledger"],
      ["Home Assistant Summary JSON", "/api/homeassistant/summary"],
      ["Home Assistant Hourly Stats", "/api/homeassistant/statistics"],
      ["Export 15-Min CSV", "/api/export/consumption.csv"],
      ["Export Daily CSV", "/api/export/daily.csv"],
      ["Export Ledger CSV", "/api/export/ledger.csv"],
    ];
    $("endpoint-list").innerHTML = endpoints
      .map(([name, path]) => `<div class="endpoint-item"><span>${escHtml(name)}</span><a href="${path}" target="_blank">${escHtml(path)}</a></div>`)
      .join("");
  }

  // ---- Live Logs (SSE) ----
  function renderLogs() {
    const box = $("log-console");
    const filt = state.logFilter;
    const filtered = filt ? state.logs.filter((l) => l.level === filt) : state.logs;
    box.innerHTML = filtered
      .map((l) => `<div class="log-line log-${escHtml(l.level)}">${escHtml(l.ts.slice(11, 19))} [${escHtml(l.level)}] ${escHtml(l.message)}</div>`)
      .join("");
    box.scrollTop = box.scrollHeight;
  }

  function renderSyncRuns(runs) {
    $("runs-tbody").innerHTML = runs.length
      ? runs.map((r) => `
        <tr>
          <td>#${r.id}</td>
          <td>${escHtml((r.started_at || "").replace("T", " ").slice(0, 19))}</td>
          <td>${escHtml(r.trigger)}</td>
          <td><span class="badge ${r.status === "ok" ? "badge-ok" : (r.status === "error" ? "badge-warn" : "")}">${escHtml(r.status)}</span></td>
          <td class="num">${r.intervals_upserted}</td>
          <td class="num">${r.days_updated}</td>
          <td>${escHtml(r.message)}</td>
        </tr>`).join("")
      : `<tr><td colspan="7" class="muted">No sync runs yet.</td></tr>`;
  }

  function connectSse() {
    if (state.sse) state.sse.close();
    const es = new EventSource("/api/logs/stream");
    es.addEventListener("log", (ev) => {
      try {
        const entry = JSON.parse(ev.data);
        if (!state.logs.some((x) => x.id === entry.id)) {
          state.logs.push(entry);
          if (state.logs.length > 400) state.logs.shift();
          renderLogs();
        }
      } catch { /* ignore */ }
    });
    state.sse = es;
  }

  // ---- Event Bindings ----
  function bindEvents() {
    $("mp-select").addEventListener("change", (e) => {
      state.selectedMp = e.target.value;
      populateChannels();
      renderKpis();
      loadMainChart();
    });
    $("channel-select").addEventListener("change", (e) => {
      state.selectedChannel = e.target.value;
      loadMainChart();
    });

    $("res-toggle").addEventListener("click", (e) => {
      const btn = e.target.closest("button");
      if (!btn) return;
      state.resolution = btn.dataset.res;
      $("res-toggle").querySelectorAll("button").forEach((b) => b.classList.toggle("active", b === btn));
      loadMainChart();
    });

    $("range-presets").addEventListener("click", (e) => {
      const btn = e.target.closest("button");
      if (!btn) return;
      state.rangeDays = Number(btn.dataset.days);
      state.customFrom = null;
      state.customTo = null;
      $("filter-from").value = "";
      $("filter-to").value = "";
      $("range-presets").querySelectorAll("button").forEach((b) => b.classList.toggle("active", b === btn));
      loadMainChart();
    });

    $("btn-apply-range").addEventListener("click", () => {
      state.customFrom = $("filter-from").value || null;
      state.customTo = $("filter-to").value || null;
      $("range-presets").querySelectorAll("button").forEach((b) => b.classList.remove("active"));
      loadMainChart();
    });

    $("analytics-days").addEventListener("change", () => loadAnalytics());
    $("ledger-year").addEventListener("change", () => loadAccountSection());

    $("log-level-filter").addEventListener("change", (e) => {
      state.logFilter = e.target.value;
      renderLogs();
    });
    $("btn-clear-logs").addEventListener("click", () => {
      state.logs = [];
      renderLogs();
    });

    $("btn-sync-now").addEventListener("click", async () => {
      try {
        await api("/api/sync", { method: "POST", body: JSON.stringify({}) });
        await loadStatus();
      } catch (err) {
        alert(`Sync could not start: ${err.message}`);
      }
    });

    $("portal-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      try {
        await api("/api/config", {
          method: "POST",
          body: JSON.stringify({
            portal: {
              host: $("s-portal-host").value,
              base_path: $("s-portal-base").value,
              provider_name: $("s-portal-provider").value,
              sync_interval_minutes: Number($("s-sync-interval").value),
              lookback_days: Number($("s-lookback-days").value),
              settling_hour_vienna: Number($("s-settling-hour").value),
              auto_backfill_on_first_sync: $("s-auto-backfill").checked,
            },
            credentials: {
              portal_email: $("s-portal-email").value,
              portal_password: $("s-portal-password").value,
            },
          }),
        });
        await loadConfig();
        await loadStatus();
        showFeedback("portal-feedback", true, "Portal settings & encrypted credentials saved.");
      } catch (err) {
        showFeedback("portal-feedback", false, err.message);
      }
    });

    $("btn-test-portal").addEventListener("click", async () => {
      showFeedback("portal-feedback", true, "Testing portal login...");
      try {
        const res = await api("/api/portal/test", { method: "POST", body: "{}" });
        const summary = (res.assets || []).map((a) => `Anlage ${a.anlagennummer} (${a.metering_points.join(", ")})`).join("; ");
        showFeedback("portal-feedback", true, `Authenticated OK! Found ${res.assets_found} Anlage(n): ${summary}`);
      } catch (err) {
        showFeedback("portal-feedback", false, `Login failed: ${err.message}`);
      }
    });

    $("btn-run-backfill").addEventListener("click", async () => {
      try {
        const startDate = $("backfill-start").value || null;
        await api("/api/backfill", { method: "POST", body: JSON.stringify({ start_date: startDate }) });
        showFeedback("portal-feedback", true, "Full historic backfill started! Watch progress above or in Live Logs.");
        await loadStatus();
      } catch (err) {
        showFeedback("portal-feedback", false, err.message);
      }
    });

    $("tariff-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      await api("/api/config", {
        method: "POST",
        body: JSON.stringify({
          tariff: {
            energy_price_eur_kwh: Number($("t-energy").value),
            grid_price_eur_kwh: Number($("t-grid").value),
            fixed_monthly_eur: Number($("t-fixed").value),
            vat_percent: Number($("t-vat").value),
          },
        }),
      });
      await loadConfig();
      await loadAnalytics();
    });

    $("mqtt-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      try {
        await api("/api/config", {
          method: "POST",
          body: JSON.stringify({
            exporters: {
              mqtt: {
                enabled: $("s-mqtt-enabled").checked,
                host: $("s-mqtt-host").value,
                port: Number($("s-mqtt-port").value),
                username: $("s-mqtt-user").value,
                discovery_prefix: $("s-mqtt-disc").value,
                topic_prefix: $("s-mqtt-topic").value,
                use_tls: $("s-mqtt-tls").checked,
                retain: $("s-mqtt-retain").checked,
              },
            },
            credentials: { mqtt_password: $("s-mqtt-pass").value },
          }),
        });
        await loadConfig();
        showFeedback("mqtt-feedback", true, "MQTT Discovery settings saved.");
      } catch (err) {
        showFeedback("mqtt-feedback", false, err.message);
      }
    });

    $("btn-test-mqtt").addEventListener("click", async () => {
      showFeedback("mqtt-feedback", true, "Publishing MQTT Discovery payloads...");
      try {
        const res = await api("/api/exporters/mqtt/test", { method: "POST", body: "{}" });
        showFeedback("mqtt-feedback", true, `Published ${res.published_topics} retained topics to ${res.broker}.`);
      } catch (err) {
        showFeedback("mqtt-feedback", false, `MQTT error: ${err.message}`);
      }
    });

    $("influx-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const ver = $("s-influx-version").value;
      try {
        await api("/api/config", {
          method: "POST",
          body: JSON.stringify({
            exporters: {
              influxdb: {
                enabled: $("s-influx-enabled").checked,
                version: ver,
                measurement: $("s-influx-meas").value,
                url: $("s-influx-url").value,
                org: $("s-influx-org").value,
                bucket: $("s-influx-bucket").value,
                database: $("s-influx-bucket").value,
                username: $("s-influx-user").value,
              },
            },
            credentials: {
              influxdb_token: $("s-influx-token").value,
              influxdb_password: $("s-influx-pass").value,
            },
          }),
        });
        await loadConfig();
        showFeedback("influx-feedback", true, "InfluxDB settings saved.");
      } catch (err) {
        showFeedback("influx-feedback", false, err.message);
      }
    });

    const pushInflux = async (full) => {
      showFeedback("influx-feedback", true, full ? "Pushing full archive to InfluxDB..." : "Pushing recent data to InfluxDB...");
      try {
        const res = await api("/api/exporters/influxdb/test", {
          method: "POST",
          body: JSON.stringify({ full_history: full, from: full ? null : isoDaysAgo(7) }),
        });
        showFeedback("influx-feedback", true, `Wrote ${res.points_written} data points to InfluxDB (${res.version}).`);
      } catch (err) {
        showFeedback("influx-feedback", false, `InfluxDB error: ${err.message}`);
      }
    };
    $("btn-test-influx").addEventListener("click", () => pushInflux(false));
    $("btn-push-influx-all").addEventListener("click", () => pushInflux(true));
  }

  // ---- Boot & Polling ----
  async function boot() {
    initTheme();
    initTabs();
    bindEvents();
    connectSse();

    await Promise.all([loadConfig(), loadStatus(), loadAssets()]);
    await loadMainChart();

    let wasRunning = Boolean(state.status?.sync?.running);
    setInterval(async () => {
      try {
        const st = await loadStatus();
        const isRunning = Boolean(st.sync?.running);
        if (wasRunning && !isRunning) {
          await loadAssets();
          await loadMainChart();
        }
        wasRunning = isRunning;
      } catch { /* ignore transient poll errors */ }
    }, 3000);
  }

  boot().catch((err) => console.error("Boot failed:", err));
})();
__SM_PORTAL_EOF_STATIC_APP_JS__
  # === END EMBEDDED APP FILES ===
  chown -R root:root "${APP_DIR}"
  chmod -R a+rX "${APP_DIR}"
  msg_ok "Application files written."
}

install_config_and_bootstrap() {
  if [[ "${UPDATE_APP_ONLY}" == "1" ]]; then
    msg_info "Preserving existing configuration in ${CONF_DIR}/..."
    return 0
  fi

  if [[ ! -f "${CONF_DIR}/service.env" ]]; then
    cat <<EOF >"${CONF_DIR}/service.env"
# Smart Meter Portal — Runtime Environment
# Edit values below and run: systemctl restart smartmeter-portal.service
BIND_HOST=0.0.0.0
WEB_PORT=${WEB_PORT}
PUBLIC_URL=${PUBLIC_URL}
CONFIG_DIR=${CONF_DIR}
DATA_DIR=${DATA_DIR}
LOG_LEVEL=INFO
EOF
    chown root:"${APP_USER}" "${CONF_DIR}/service.env"
    chmod 0640 "${CONF_DIR}/service.env"
    msg_ok "Created ${CONF_DIR}/service.env."
  fi

  if [[ ! -f "${CONF_DIR}/master.key" ]]; then
    (
      umask 077
      openssl rand -base64 32 >"${CONF_DIR}/master.key"
    )
    chown "${APP_USER}:${APP_USER}" "${CONF_DIR}/master.key"
    chmod 0600 "${CONF_DIR}/master.key"
    msg_ok "Generated AES-256-GCM master key (${CONF_DIR}/master.key)."
  fi

  # Seed initial portal host (and optional credentials pushed securely via BOOTSTRAP_ENV_FILE)
  local boot_email="" boot_pass="" boot_host="${PORTAL_HOST}"
  if [[ -n "${BOOTSTRAP_ENV_FILE}" && -f "${BOOTSTRAP_ENV_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${BOOTSTRAP_ENV_FILE}"
    boot_host="${PORTAL_HOST:-${boot_host}}"
    boot_email="${PORTAL_EMAIL:-}"
    boot_pass="${PORTAL_PASSWORD:-}"
    rm -f "${BOOTSTRAP_ENV_FILE}"
  fi

  if [[ ! -f "${CONF_DIR}/config.json" || -n "${boot_email}" ]]; then
    su -s /bin/sh "${APP_USER}" -c "PYTHONPATH='${APP_DIR}' BOOT_HOST='${boot_host}' BOOT_EMAIL='${boot_email}' BOOT_PASS='${boot_pass}' python3 -c '
import os
from pathlib import Path
from app.crypto import ConfigStore
store = ConfigStore(Path(\"${CONF_DIR}\"))
patch = {\"portal\": {\"host\": os.environ.get(\"BOOT_HOST\", \"\")}}
if os.environ.get(\"BOOT_EMAIL\") or os.environ.get(\"BOOT_PASS\"):
    patch[\"credentials\"] = {
        \"portal_email\": os.environ.get(\"BOOT_EMAIL\", \"\"),
        \"portal_password\": os.environ.get(\"BOOT_PASS\", \"\"),
    }
store.update(patch)
'"
    msg_ok "Initialized encrypted configuration store (${CONF_DIR}/)."
  fi
}

install_systemd_service() {
  msg_info "Installing hardened systemd service smartmeter-portal.service..."
  cat <<EOF >/etc/systemd/system/smartmeter-portal.service
[Unit]
Description=Smart Meter Portal — Austrian WPO Energy Archive, Dashboard & Exporters
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_DIR}
EnvironmentFile=${CONF_DIR}/service.env
Environment=PYTHONPATH=${APP_DIR}
Environment=PYTHONUNBUFFERED=1
ExecStart=/usr/bin/python3 -m app.server
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${CONF_DIR} ${DATA_DIR}
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictNamespaces=true
MemoryMax=256M

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now smartmeter-portal.service
  msg_ok "Enabled and started smartmeter-portal.service."
}

install_update_command() {
  cat <<'EOF' >/usr/local/bin/update
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
echo "Updating Debian packages for smartmeter-portal (preserving /etc/smartmeter-portal & /var/lib/smartmeter-portal)..."
apt-get update -qq
apt-get upgrade -y -qq
apt-get autoremove -y -qq
systemctl daemon-reload
systemctl restart smartmeter-portal.service
echo "Update complete."
EOF
  chmod 0755 /usr/local/bin/update
  msg_ok "Installed /usr/local/bin/update."
}

verify_health() {
  msg_info "Verifying HTTP health endpoint on port ${WEB_PORT}..."
  local tries=0
  while (( tries < 20 )); do
    if curl -fsS "http://127.0.0.1:${WEB_PORT}/healthz" >/dev/null 2>&1; then
      msg_ok "Health check passed (http://127.0.0.1:${WEB_PORT}/healthz)."
      return 0
    fi
    sleep 0.5
    tries=$((tries + 1))
  done
  journalctl -u smartmeter-portal.service --no-pager -n 30 >&2 || true
  die "smartmeter-portal.service failed health check on port ${WEB_PORT}."
}

main() {
  install_os_packages
  setup_user_and_dirs
  write_app_files
  install_config_and_bootstrap
  install_systemd_service
  install_update_command
  verify_health
}

main "$@"
