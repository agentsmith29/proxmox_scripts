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
