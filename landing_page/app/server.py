"""Zero-dependency dual HTTP/HTTPS web server and dynamic redirect router for Proxmox Landing Page."""

from __future__ import annotations

import asyncio
from html import escape as html_escape
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import logging
import os
from pathlib import Path
import signal
import ssl
import sys
import threading
import time
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

from .discovery import DiscoveryEngine, LandingConfig

LOGGER = logging.getLogger("pve_landing.server")

STATIC_DIR = Path(__file__).resolve().parent / "static"
MAX_BODY_BYTES = 65536

FAVICON_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">'
    '<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1">'
    '<stop offset="0%" stop-color="#f97316"/><stop offset="100%" stop-color="#ea580c"/>'
    "</linearGradient></defs>"
    '<rect width="64" height="64" rx="16" fill="#0f172a"/>'
    '<path d="M18 20l14 12-14 12" fill="none" stroke="url(#g)" stroke-width="6" '
    'stroke-linecap="round" stroke-linejoin="round"/>'
    '<path d="M46 20L32 32l14 12" fill="none" stroke="#38bdf8" stroke-width="6" '
    'stroke-linecap="round" stroke-linejoin="round"/>'
    "</svg>"
).encode("utf-8")

CONTENT_TYPES = {
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".svg": "image/svg+xml",
    ".json": "application/json; charset=utf-8",
    ".ico": "image/x-icon",
    ".png": "image/png",
}


class BackgroundDiscoveryRunner:
    """Runs the async DiscoveryEngine inside a dedicated background asyncio loop thread."""

    def __init__(self, engine: DiscoveryEngine) -> None:
        self.engine = engine
        self._loop = asyncio.new_event_loop()
        self._stop_event: asyncio.Event | None = None
        self._ready = threading.Event()
        self._thread = threading.Thread(target=self._run, name="pve-discovery", daemon=True)

    def start(self, wait_initial: bool = True, timeout: float = 10.0) -> None:
        self._thread.start()
        if wait_initial:
            self._ready.wait(timeout=timeout)

    def stop(self) -> None:
        if self._loop.is_running() and self._stop_event is not None:
            self._loop.call_soon_threadsafe(self._stop_event.set)
        self._thread.join(timeout=5.0)

    def trigger_scan(self, force: bool = True, timeout: float = 20.0) -> dict[str, Any]:
        if not self._loop.is_running():
            return self.engine.get_snapshot()
        fut = asyncio.run_coroutine_threadsafe(self.engine.scan_once(force=force), self._loop)
        return fut.result(timeout=timeout)

    def _run(self) -> None:
        asyncio.set_event_loop(self._loop)
        self._stop_event = asyncio.Event()
        try:
            self._loop.run_until_complete(self._loop_forever())
        finally:
            self._loop.close()

    async def _loop_forever(self) -> None:
        assert self._stop_event is not None
        try:
            await self.engine.scan_once(force=False)
        except Exception as exc:  # noqa: BLE001
            LOGGER.exception("Initial discovery scan failed: %s", exc)
        finally:
            self._ready.set()

        while not self._stop_event.is_set():
            try:
                await asyncio.wait_for(self._stop_event.wait(), timeout=self.engine.config.scan_interval)
                break
            except asyncio.TimeoutError:
                pass
            try:
                await self.engine.scan_once(force=False)
            except Exception as exc:  # noqa: BLE001
                LOGGER.warning("Periodic discovery scan failed: %s", exc)


class LandingHTTPServer(ThreadingHTTPServer):
    """Multi-threaded HTTP/HTTPS server sharing a DiscoveryEngine and runner."""

    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 64

    def __init__(
        self,
        server_address: tuple[str, int],
        handler_cls: type[BaseHTTPRequestHandler],
        engine: DiscoveryEngine,
        runner: BackgroundDiscoveryRunner,
        ssl_context: ssl.SSLContext | None = None,
        static_dir: Path = STATIC_DIR,
    ) -> None:
        self.engine = engine
        self.runner = runner
        self.ssl_context = ssl_context
        self.is_tls = ssl_context is not None
        self.static_dir = static_dir.resolve()
        super().__init__(server_address, handler_cls)

    def process_request_thread(self, request: Any, client_address: Any) -> None:
        """Perform per-connection timeout & TLS handshake off the accept thread."""
        try:
            request.settimeout(10.0)
            if self.ssl_context is not None:
                request = self.ssl_context.wrap_socket(request, server_side=True)
            self.finish_request(request, client_address)
        except (ssl.SSLError, OSError, TimeoutError) as exc:
            LOGGER.debug("Client connection error from %s: %s", client_address, exc)
        except Exception:  # noqa: BLE001
            self.handle_error(request, client_address)
        finally:
            self.shutdown_request(request)


def _render_offline_page(service: dict[str, Any], host_info: dict[str, Any]) -> bytes:
    name = html_escape(str(service.get("display_name") or service.get("name") or "Service"))
    status = str(service.get("status") or "stopped").upper()
    kind_label = "CT" if service.get("kind") == "lxc" else ("VM" if service.get("kind") == "qemu" else "SERVICE")
    vmid = service.get("vmid")
    id_badge = f"{kind_label} {vmid}" if vmid is not None else kind_label
    ip_str = html_escape(str(service.get("ip") or "Unknown IP"))
    expected_url = service.get("primary_url")
    expected_html = (
        f'<div class="meta-row"><span>Expected Address</span><code>{html_escape(str(expected_url))}</code></div>'
        if expected_url
        else f'<div class="meta-row"><span>Last Known IP</span><code>{ip_str}</code></div>'
    )
    reason = (
        "This guest is running, but no active HTTP/HTTPS web service was detected on it."
        if service.get("state") == "running_no_web"
        else "This container or VM is currently powered off, so its redirect is disabled."
    )
    pve_url = html_escape(str(host_info.get("url") or "https://192.168.50.2:8006/"))

    html_doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>{name} — Service Offline</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg" />
  <style>
    :root {{ color-scheme: dark; }}
    * {{ box-sizing: border-box; }}
    body {{
      margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 24px;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Roboto, sans-serif;
      background: radial-gradient(circle at top, #172033 0%, #0b0f17 65%);
      color: #e2e8f0;
    }}
    .card {{
      width: 100%; max-width: 520px; background: rgba(17, 24, 39, 0.9);
      border: 1px solid rgba(148, 163, 184, 0.2); border-radius: 20px;
      padding: 32px; box-shadow: 0 24px 60px rgba(0,0,0,0.45);
    }}
    .pill {{
      display: inline-flex; align-items: center; gap: 8px;
      padding: 5px 12px; border-radius: 999px; font-size: 12px; font-weight: 600;
      letter-spacing: 0.04em; background: rgba(239, 68, 68, 0.14); color: #fca5a5;
      border: 1px solid rgba(239, 68, 68, 0.35);
    }}
    .dot {{ width: 8px; height: 8px; border-radius: 50%; background: #ef4444; }}
    h1 {{ margin: 18px 0 8px; font-size: 24px; letter-spacing: -0.02em; }}
    p {{ margin: 0 0 22px; color: #94a3b8; line-height: 1.55; font-size: 15px; }}
    .meta {{
      background: rgba(15, 23, 42, 0.75); border: 1px solid rgba(148, 163, 184, 0.14);
      border-radius: 12px; padding: 14px 16px; margin-bottom: 24px; display: grid; gap: 10px;
    }}
    .meta-row {{ display: flex; justify-content: space-between; align-items: center; gap: 12px; font-size: 13px; }}
    .meta-row span {{ color: #94a3b8; }}
    code {{
      font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
      color: #e2e8f0; background: rgba(148, 163, 184, 0.12); padding: 3px 8px; border-radius: 6px;
      font-size: 12.5px; word-break: break-all;
    }}
    .actions {{ display: flex; flex-wrap: wrap; gap: 10px; }}
    a.btn {{
      display: inline-flex; align-items: center; justify-content: center; gap: 8px;
      padding: 10px 16px; border-radius: 10px; font-weight: 600; font-size: 14px;
      text-decoration: none; transition: transform 0.15s ease, opacity 0.15s ease;
    }}
    a.btn:hover {{ transform: translateY(-1px); }}
    .primary {{ background: #e57000; color: #fff; }}
    .secondary {{ background: rgba(148, 163, 184, 0.14); color: #e2e8f0; border: 1px solid rgba(148, 163, 184, 0.24); }}
  </style>
</head>
<body>
  <main class="card">
    <span class="pill"><span class="dot"></span>{html_escape(id_badge)} · {html_escape(status)}</span>
    <h1>{name} is currently unavailable</h1>
    <p>{html_escape(reason)}</p>
    <div class="meta">
      <div class="meta-row"><span>Redirect Status</span><code>Disabled (503)</code></div>
      {expected_html}
    </div>
    <div class="actions">
      <a class="btn primary" href="/">Back to Landing Page</a>
      <a class="btn secondary" href="{pve_url}" target="_blank" rel="noopener noreferrer">Open Proxmox VE</a>
    </div>
  </main>
</body>
</html>
"""
    return html_doc.encode("utf-8")


def _render_not_found_page(slug: str) -> bytes:
    safe_slug = html_escape(slug)
    html_doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Service Not Found</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg" />
  <style>
    :root {{ color-scheme: dark; }}
    body {{
      margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 24px;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Roboto, sans-serif;
      background: #0b0f17; color: #e2e8f0;
    }}
    .card {{
      width: 100%; max-width: 460px; background: #111827; border: 1px solid #1f2937;
      border-radius: 18px; padding: 28px; text-align: center;
    }}
    h1 {{ margin: 0 0 10px; font-size: 22px; }}
    p {{ margin: 0 0 22px; color: #94a3b8; font-size: 14px; }}
    a {{
      display: inline-block; padding: 10px 18px; border-radius: 10px; background: #e57000;
      color: #fff; text-decoration: none; font-weight: 600; font-size: 14px;
    }}
  </style>
</head>
<body>
  <main class="card">
    <h1>Service "{safe_slug}" not found</h1>
    <p>No container, VM, or custom service matched that redirect path.</p>
    <a href="/">Return to Landing Page</a>
  </main>
</body>
</html>
"""
    return html_doc.encode("utf-8")


class LandingRequestHandler(BaseHTTPRequestHandler):
    """HTTP/1.1 handler for dashboard assets, JSON APIs, and dynamic redirects."""

    protocol_version = "HTTP/1.1"
    server: LandingHTTPServer

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        LOGGER.debug("%s - %s", self.address_string(), format % args)

    def _send_common_headers(self, content_type: str, content_length: int, cache_control: str = "no-store") -> None:
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(content_length))
        self.send_header("Cache-Control", cache_control)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "SAMEORIGIN")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self'; "
            "img-src 'self' data:; connect-src 'self'; frame-ancestors 'self'",
        )

    def _send_bytes(
        self,
        status: int,
        body: bytes,
        content_type: str,
        cache_control: str = "no-store",
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        self.send_response(status)
        self._send_common_headers(content_type, len(body), cache_control=cache_control)
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _send_json(self, status: int, data: Any) -> None:
        payload = json.dumps(data, separators=(",", ":")).encode("utf-8")
        self._send_bytes(status, payload, "application/json; charset=utf-8")

    def _read_json_body(self) -> dict[str, Any]:
        raw_len = self.headers.get("Content-Length", "0").strip()
        try:
            length = int(raw_len)
        except ValueError as exc:
            raise ValueError("Invalid Content-Length header.") from exc
        if length < 0 or length > MAX_BODY_BYTES:
            raise ValueError("Request body too large.")
        if length == 0:
            return {}
        raw = self.rfile.read(length)
        try:
            data = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise ValueError("Invalid JSON request body.") from exc
        if not isinstance(data, dict):
            raise ValueError("JSON body must be an object.")
        return data

    def _maybe_force_https(self, path: str) -> bool:
        cfg = self.server.engine.config
        if self.server.is_tls or not cfg.force_https or cfg.https_port == 0 or path == "/healthz":
            return False
        host_header = self.headers.get("Host", "").split(":")[0].strip() or cfg.pve_host
        port_suffix = "" if cfg.https_port == 443 else f":{cfg.https_port}"
        target = f"https://{host_header}{port_suffix}{self.path}"
        self._send_bytes(
            HTTPStatus.PERMANENT_REDIRECT,
            b"",
            "text/plain; charset=utf-8",
            extra_headers={"Location": target},
        )
        return True

    def _serve_static_file(self, rel_path: str) -> None:
        clean = unquote(rel_path).lstrip("/")
        target = (self.server.static_dir / clean).resolve()
        try:
            target.relative_to(self.server.static_dir)
        except ValueError:
            self._send_json(HTTPStatus.FORBIDDEN, {"error": "Forbidden path"})
            return
        if not target.is_file():
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "Asset not found"})
            return
        content_type = CONTENT_TYPES.get(target.suffix.lower(), "application/octet-stream")
        cache = "no-cache" if target.suffix.lower() == ".html" else "public, max-age=300"
        self._send_bytes(HTTPStatus.OK, target.read_bytes(), content_type, cache_control=cache)

    def _handle_redirect(self, slug: str, port_str: str | None = None) -> None:
        svc = self.server.engine.lookup_service(slug)
        if svc is None:
            self._send_bytes(HTTPStatus.NOT_FOUND, _render_not_found_page(slug), "text/html; charset=utf-8")
            return

        if not svc.get("redirect_enabled") or not svc.get("primary_url"):
            snap = self.server.engine.get_snapshot()
            self._send_bytes(
                HTTPStatus.SERVICE_UNAVAILABLE,
                _render_offline_page(svc, snap.get("host") or {}),
                "text/html; charset=utf-8",
            )
            return

        target_url = str(svc["primary_url"])
        if port_str and port_str.isdigit():
            requested_port = int(port_str)
            matched = next(
                (ep for ep in (svc.get("endpoints") or []) if ep.get("port") == requested_port and ep.get("live")),
                None,
            )
            if matched and matched.get("url"):
                target_url = str(matched["url"])

        self._send_bytes(
            HTTPStatus.FOUND,
            f"Redirecting to {target_url}\n".encode("utf-8"),
            "text/plain; charset=utf-8",
            cache_control="no-store",
            extra_headers={"Location": target_url},
        )

    def do_HEAD(self) -> None:  # noqa: N802
        self.do_GET()

    def do_GET(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path or "/"
        query = parse_qs(parsed.query)

        if self._maybe_force_https(path):
            return

        if path in {"/", "/index.html"}:
            self._serve_static_file("index.html")
            return
        if path in {"/favicon.svg", "/favicon.ico"}:
            self._send_bytes(HTTPStatus.OK, FAVICON_SVG, "image/svg+xml", cache_control="public, max-age=86400")
            return
        if path.startswith("/static/"):
            self._serve_static_file(path[len("/static/") :])
            return
        if path == "/healthz":
            snap = self.server.engine.get_snapshot()
            self._send_json(
                HTTPStatus.OK,
                {
                    "status": "ok",
                    "scanned_at": snap.get("scanned_at"),
                    "summary": snap.get("summary"),
                    "error": snap.get("error"),
                },
            )
            return
        if path == "/api/services":
            include_hidden = query.get("include_hidden", ["0"])[0] in {"1", "true", "yes"}
            self._send_json(HTTPStatus.OK, self.server.engine.get_snapshot(include_hidden=include_hidden))
            return
        if path.startswith("/go/"):
            parts = [unquote(p) for p in path[len("/go/") :].strip("/").split("/") if p]
            if not parts:
                self._send_bytes(HTTPStatus.FOUND, b"", "text/plain; charset=utf-8", extra_headers={"Location": "/"})
                return
            slug = parts[0]
            port_str = parts[1] if len(parts) > 1 else None
            self._handle_redirect(slug, port_str)
            return

        # Top-level convenience redirect: e.g., http://<pve-host>/pihole or /haos or /proxmox
        if not path.startswith("/api/"):
            parts = [unquote(p) for p in path.strip("/").split("/") if p]
            if len(parts) in {1, 2}:
                svc = self.server.engine.lookup_service(parts[0])
                if svc is not None:
                    self._handle_redirect(parts[0], parts[1] if len(parts) > 1 else None)
                    return

        self._send_bytes(HTTPStatus.NOT_FOUND, _render_not_found_page(path.strip("/")), "text/html; charset=utf-8")

    def do_POST(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path or "/"

        if path == "/api/rescan":
            try:
                snap = self.server.runner.trigger_scan(force=True)
                self._send_json(HTTPStatus.OK, snap)
            except Exception as exc:  # noqa: BLE001
                LOGGER.warning("Manual rescan failed: %s", exc)
                self._send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": str(exc)})
            return

        if path == "/api/custom":
            try:
                body = self._read_json_body()
                entry = self.server.engine.add_custom_service(body)
                snap = self.server.runner.trigger_scan(force=False)
                self._send_json(HTTPStatus.CREATED, {"entry": entry, "snapshot": snap})
            except PermissionError as exc:
                self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
            except ValueError as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
            return

        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Endpoint not found"})

    def do_PUT(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path or "/"
        if path.startswith("/api/overrides/"):
            service_id = unquote(path[len("/api/overrides/") :]).strip("/")
            try:
                body = self._read_json_body()
                saved = self.server.engine.save_override(service_id, body)
                snap = self.server.runner.trigger_scan(force=False)
                self._send_json(HTTPStatus.OK, {"override": saved, "snapshot": snap})
            except PermissionError as exc:
                self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
            except ValueError as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
            return
        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Endpoint not found"})

    def do_DELETE(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path or "/"
        if path.startswith("/api/overrides/"):
            service_id = unquote(path[len("/api/overrides/") :]).strip("/")
            try:
                removed = self.server.engine.delete_override(service_id)
                snap = self.server.runner.trigger_scan(force=False)
                self._send_json(HTTPStatus.OK, {"removed": removed, "snapshot": snap})
            except PermissionError as exc:
                self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
            return
        if path.startswith("/api/custom/"):
            custom_id = unquote(path[len("/api/custom/") :]).strip("/")
            try:
                removed = self.server.engine.delete_custom_service(custom_id)
                snap = self.server.runner.trigger_scan(force=False)
                self._send_json(HTTPStatus.OK, {"removed": removed, "snapshot": snap})
            except PermissionError as exc:
                self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
            return
        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Endpoint not found"})


def create_servers(
    config: LandingConfig,
    engine: DiscoveryEngine,
    runner: BackgroundDiscoveryRunner,
    bind_host: str = "0.0.0.0",
) -> list[LandingHTTPServer]:
    """Instantiate configured HTTP and/or HTTPS listeners."""
    servers: list[LandingHTTPServer] = []
    if config.http_port > 0:
        http_srv = LandingHTTPServer(
            (bind_host, config.http_port), LandingRequestHandler, engine, runner, ssl_context=None
        )
        servers.append(http_srv)

    if config.https_port > 0:
        cert_path = Path(config.tls_cert)
        key_path = Path(config.tls_key)
        if cert_path.is_file() and key_path.is_file():
            ssl_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ssl_ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            ssl_ctx.load_cert_chain(certfile=str(cert_path), keyfile=str(key_path))
            https_srv = LandingHTTPServer(
                (bind_host, config.https_port), LandingRequestHandler, engine, runner, ssl_context=ssl_ctx
            )
            servers.append(https_srv)
        else:
            LOGGER.warning("TLS certificate/key not found (%s, %s); HTTPS listener disabled.", cert_path, key_path)

    if not servers:
        raise RuntimeError("No HTTP or HTTPS listener could be initialized.")
    return servers


def main() -> int:
    logging.basicConfig(
        level=os.environ.get("LOG_LEVEL", "INFO").upper(),
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )
    config = LandingConfig.from_env()
    engine = DiscoveryEngine(config)
    runner = BackgroundDiscoveryRunner(engine)
    runner.start(wait_initial=True, timeout=8.0)

    servers = create_servers(config, engine, runner)
    threads: list[threading.Thread] = []
    for srv in servers:
        proto = "HTTPS" if srv.is_tls else "HTTP"
        LOGGER.info("Listening on %s :%d (PVE host: %s:%d)", proto, srv.server_port, config.pve_host, config.pve_port)
        t = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.5}, daemon=True)
        t.start()
        threads.append(t)

    stop_event = threading.Event()

    def _handle_signal(signum: int, _frame: Any) -> None:
        LOGGER.info("Received signal %d; shutting down gracefully...", signum)
        stop_event.set()

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    try:
        while not stop_event.is_set():
            time.sleep(0.5)
    finally:
        for srv in servers:
            srv.shutdown()
            srv.server_close()
        runner.stop()
        LOGGER.info("Shutdown complete.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
