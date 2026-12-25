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
