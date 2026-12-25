"""Async Proxmox VE inventory discovery and concurrent HTTP/HTTPS service prober."""

from __future__ import annotations

import asyncio
from dataclasses import dataclass, field
from html import unescape as html_unescape
import ipaddress
import json
import logging
import os
from pathlib import Path
import re
import ssl
import threading
import time
from typing import Any, Callable
from urllib.error import HTTPError, URLError
from urllib.parse import unquote, urljoin, urlparse
from urllib.request import Request, urlopen

from .catalog import (
    COMMON_WEB_PORTS,
    GLOBAL_AUXILIARY_PORTS,
    IGNORED_NOTE_DOMAINS,
    TLS_FIRST_PORTS,
    ServiceSignature,
    infer_category_from_tags,
    match_signature,
    slugify,
)

LOGGER = logging.getLogger("pve_landing.discovery")

IGNORED_IFACE_PREFIXES = (
    "lo",
    "docker",
    "hassio",
    "br-",
    "veth",
    "virbr",
    "wg",
    "tun",
    "tap",
    "tailscale",
    "zt",
    "cni",
    "flannel",
    "cilium",
    "kube",
    "podman",
)

URL_RE = re.compile(r"https?://[^\s<>'\"`)\]]+", re.IGNORECASE)
TITLE_RE = re.compile(r"<title[^>]*>(.*?)</title>", re.IGNORECASE | re.DOTALL)
HEADING_RE = re.compile(r"<h[1-3][^>]*>(.*?)</h[1-3]>|^#{1,3}\s+(.+)$", re.IGNORECASE | re.MULTILINE)
NOTE_DIRECTIVE_RE = re.compile(
    r"landing\.(url|port|scheme|path|name|category|icon|hidden|slug)\s*[:=]\s*([^\s#<>'\"]+[^\n<>'\"]*)",
    re.IGNORECASE,
)
MAC_RE = re.compile(r"([0-9a-fA-F]{2}(?::[0-9a-fA-F]{2}){5})")
NET_IP_RE = re.compile(r"(?:^|,)ip=(\d{1,3}(?:\.\d{1,3}){3})(?:/\d+)?(?:,|$)")
VALID_SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")


def _parse_bool(value: str | None, default: bool = False) -> bool:
    if value is None:
        return default
    return value.strip().lower() in {"1", "true", "yes", "on"}


def _parse_int(value: str | None, default: int, minimum: int, maximum: int) -> int:
    if value is None or not str(value).strip():
        return default
    try:
        parsed = int(str(value).strip())
    except ValueError:
        return default
    return max(minimum, min(maximum, parsed))


def _parse_float(value: str | None, default: float, minimum: float, maximum: float) -> float:
    if value is None or not str(value).strip():
        return default
    try:
        parsed = float(str(value).strip())
    except ValueError:
        return default
    return max(minimum, min(maximum, parsed))


def _parse_port_list(value: str | None) -> tuple[int, ...]:
    if not value:
        return ()
    ports: list[int] = []
    for raw in value.split(","):
        raw = raw.strip()
        if not raw:
            continue
        try:
            port = int(raw)
            if 1 <= port <= 65535 and port not in ports:
                ports.append(port)
        except ValueError:
            continue
    return tuple(ports)


def _strip_html(text: str) -> str:
    return re.sub(r"\s+", " ", html_unescape(re.sub(r"<[^>]+>", " ", text))).strip()


def _format_url(scheme: str, host: str, port: int, path: str = "/") -> str:
    scheme = "https" if scheme.lower() == "https" else "http"
    clean_path = path if path.startswith("/") else f"/{path}"
    if (scheme == "http" and port == 80) or (scheme == "https" and port == 443):
        return f"{scheme}://{host}{clean_path}"
    return f"{scheme}://{host}:{port}{clean_path}"


def is_safe_http_url(url: str) -> bool:
    """Validate that a URL is a well-formed http/https URL without control chars."""
    if not url or len(url) > 512 or any(ord(c) < 32 for c in url):
        return False
    try:
        parsed = urlparse(url)
    except ValueError:
        return False
    return parsed.scheme in {"http", "https"} and bool(parsed.hostname)


def _is_private_or_local_host(host: str) -> bool:
    lowered = host.strip().lower().rstrip(".")
    if not lowered or lowered in IGNORED_NOTE_DOMAINS:
        return False
    try:
        addr = ipaddress.ip_address(lowered)
        return addr.is_private or addr.is_link_local or addr.is_loopback
    except ValueError:
        pass
    if "." not in lowered:
        return True
    return lowered.endswith((".local", ".lan", ".home", ".internal", ".arpa", ".localdomain"))


@dataclass
class LandingConfig:
    """Runtime configuration for the discovery engine and HTTP server."""

    pve_host: str = "192.168.50.2"
    pve_port: int = 8006
    pve_token_id: str = ""
    pve_token_secret: str = ""
    pve_verify_tls: bool = False
    pve_ca_file: str = ""
    self_ctid: int | None = None
    self_ip: str = ""
    http_port: int = 80
    https_port: int = 443
    tls_cert: str = "/etc/pve-landing/tls.crt"
    tls_key: str = "/etc/pve-landing/tls.key"
    force_https: bool = False
    read_only: bool = False
    scan_interval: float = 15.0
    tcp_timeout: float = 0.55
    http_timeout: float = 1.4
    extra_probe_ports: tuple[int, ...] = ()
    cache_path: Path = Path("/var/lib/pve-landing/discovery_cache.json")
    overrides_path: Path = Path("/etc/pve-landing/overrides.json")
    arp_table_path: Path = Path("/proc/net/arp")
    page_title: str = "Proxmox Homelab"

    @classmethod
    def from_env(cls, env: dict[str, str] | None = None) -> "LandingConfig":
        src = os.environ if env is None else env
        self_ctid_raw = src.get("SELF_CTID", "").strip()
        self_ctid = int(self_ctid_raw) if self_ctid_raw.isdigit() else None
        return cls(
            pve_host=src.get("PVE_HOST", "192.168.50.2").strip() or "192.168.50.2",
            pve_port=_parse_int(src.get("PVE_PORT"), 8006, 1, 65535),
            pve_token_id=src.get("PVE_TOKEN_ID", "").strip(),
            pve_token_secret=src.get("PVE_TOKEN_SECRET", "").strip(),
            pve_verify_tls=_parse_bool(src.get("PVE_VERIFY_TLS"), False),
            pve_ca_file=src.get("PVE_CA_FILE", "").strip(),
            self_ctid=self_ctid,
            self_ip=src.get("SELF_IP", "").strip(),
            http_port=_parse_int(src.get("HTTP_PORT"), 80, 0, 65535),
            https_port=_parse_int(src.get("HTTPS_PORT"), 443, 0, 65535),
            tls_cert=src.get("TLS_CERT", "/etc/pve-landing/tls.crt").strip(),
            tls_key=src.get("TLS_KEY", "/etc/pve-landing/tls.key").strip(),
            force_https=_parse_bool(src.get("FORCE_HTTPS"), False),
            read_only=_parse_bool(src.get("READ_ONLY"), False),
            scan_interval=_parse_float(src.get("SCAN_INTERVAL"), 15.0, 5.0, 300.0),
            tcp_timeout=_parse_float(src.get("TCP_TIMEOUT"), 0.55, 0.15, 5.0),
            http_timeout=_parse_float(src.get("HTTP_TIMEOUT"), 1.4, 0.3, 10.0),
            extra_probe_ports=_parse_port_list(src.get("EXTRA_PROBE_PORTS")),
            cache_path=Path(src.get("CACHE_PATH", "/var/lib/pve-landing/discovery_cache.json")),
            overrides_path=Path(src.get("OVERRIDES_PATH", "/etc/pve-landing/overrides.json")),
            arp_table_path=Path(src.get("ARP_TABLE_PATH", "/proc/net/arp")),
            page_title=src.get("PAGE_TITLE", "Proxmox Homelab").strip() or "Proxmox Homelab",
        )


def parse_proxmox_notes(description: str | None) -> dict[str, Any]:
    """Extract landing.* directives, private URLs, and heading hint from Proxmox Notes."""
    result: dict[str, Any] = {
        "directives": {},
        "note_url": None,
        "heading": None,
    }
    if not description:
        return result

    text = description
    if "%3A//" in text or "%3a//" in text:
        text = unquote(text)

    for match in NOTE_DIRECTIVE_RE.finditer(text):
        key = match.group(1).lower().strip()
        val = match.group(2).strip().rstrip(".,;)")
        if key == "hidden":
            result["directives"][key] = _parse_bool(val, False)
        elif key == "port":
            if val.isdigit() and 1 <= int(val) <= 65535:
                result["directives"][key] = int(val)
        elif key == "scheme":
            if val.lower() in {"http", "https"}:
                result["directives"][key] = val.lower()
        elif key == "url":
            if is_safe_http_url(val):
                result["directives"][key] = val
        elif key == "path":
            result["directives"][key] = val if val.startswith("/") else f"/{val}"
        elif key == "slug":
            s = slugify(val)
            if VALID_SLUG_RE.match(s):
                result["directives"][key] = s
        else:
            result["directives"][key] = val[:80]

    for match in HEADING_RE.finditer(text):
        raw_heading = match.group(1) or match.group(2) or ""
        cleaned = _strip_html(raw_heading)
        if cleaned:
            result["heading"] = cleaned[:80]
            break

    # Extract explicit local/private URLs in Notes (e.g., http://192.168.50.130:9091),
    # ignoring community-scripts boilerplate links.
    for match in URL_RE.finditer(text):
        candidate = match.group(0).rstrip(".,;)'\"")
        if not is_safe_http_url(candidate):
            continue
        parsed = urlparse(candidate)
        host = parsed.hostname or ""
        if _is_private_or_local_host(host):
            result["note_url"] = candidate
            break

    return result


def parse_net_config(config: dict[str, Any]) -> tuple[str | None, list[str]]:
    """Extract first static LAN IPv4 and all MAC addresses from net0..net9 config keys."""
    static_ip: str | None = None
    macs: list[str] = []
    for key in sorted(config.keys()):
        if not re.match(r"^net\d+$", key):
            continue
        val = str(config.get(key, ""))
        if not val:
            continue
        if static_ip is None:
            m_ip = NET_IP_RE.search(val)
            if m_ip:
                candidate = m_ip.group(1)
                try:
                    addr = ipaddress.ip_address(candidate)
                    if not addr.is_loopback and not addr.is_link_local:
                        static_ip = candidate
                except ValueError:
                    pass
        for m_mac in MAC_RE.finditer(val):
            mac = m_mac.group(1).lower()
            if mac != "00:00:00:00:00:00" and mac not in macs:
                macs.append(mac)
    return static_ip, macs


def read_arp_table(arp_path: Path) -> dict[str, str]:
    """Read /proc/net/arp and return lowercase MAC -> IPv4 mapping."""
    mapping: dict[str, str] = {}
    try:
        lines = arp_path.read_text(encoding="utf-8", errors="ignore").splitlines()
    except OSError:
        return mapping
    for line in lines[1:]:
        parts = line.split()
        if len(parts) < 4:
            continue
        ip_str, _hw_type, flags, mac = parts[0], parts[1], parts[2], parts[3].lower()
        if flags == "0x0" or mac == "00:00:00:00:00:00":
            continue
        try:
            addr = ipaddress.ip_address(ip_str)
            if addr.version == 4 and not addr.is_loopback and not addr.is_link_local:
                mapping[mac] = ip_str
        except ValueError:
            continue
    return mapping


def select_best_ipv4(interfaces: list[dict[str, Any]], preferred_host: str) -> str | None:
    """Pick the primary LAN IPv4 address from Proxmox LXC or QEMU Guest Agent interfaces."""
    preferred_net24 = None
    preferred_net16 = None
    try:
        host_ip = ipaddress.ip_address(preferred_host)
        if host_ip.version == 4:
            preferred_net24 = ipaddress.ip_network(f"{host_ip}/24", strict=False)
            preferred_net16 = ipaddress.ip_network(f"{host_ip}/16", strict=False)
    except ValueError:
        pass

    candidates: list[tuple[int, str]] = []
    for iface in interfaces:
        if not isinstance(iface, dict):
            continue
        name = str(iface.get("name", "")).strip().lower()
        if any(name == p or name.startswith(p) for p in IGNORED_IFACE_PREFIXES):
            continue

        raw_ips: list[str] = []
        inet = iface.get("inet")
        if isinstance(inet, str) and inet:
            raw_ips.append(inet.split("/")[0])
        for entry in iface.get("ip-addresses") or []:
            if not isinstance(entry, dict):
                continue
            addr_type = str(entry.get("ip-address-type", "")).lower()
            if addr_type in {"ipv4", "inet"} and entry.get("ip-address"):
                raw_ips.append(str(entry["ip-address"]).split("/")[0])

        for ip_str in raw_ips:
            try:
                addr = ipaddress.ip_address(ip_str)
            except ValueError:
                continue
            if addr.version != 4 or addr.is_loopback or addr.is_link_local or addr.is_multicast:
                continue
            score = 0
            if preferred_net24 and addr in preferred_net24:
                score += 100
            elif preferred_net16 and addr in preferred_net16:
                score += 50
            if name.startswith(("eth", "enp", "ens", "eno", "en0")):
                score += 20
            if addr.is_private:
                score += 10
            candidates.append((score, ip_str))

    if not candidates:
        return None
    candidates.sort(key=lambda item: item[0], reverse=True)
    return candidates[0][1]


@dataclass
class DiscoveredEndpoint:
    """A verified (or expected) HTTP/HTTPS web endpoint on a host."""

    scheme: str
    host: str
    port: int
    path: str = "/"
    status_code: int | None = None
    title: str | None = None
    server_header: str | None = None
    latency_ms: int | None = None
    live: bool = False
    redirects_to_https: bool = False
    source: str = "probe"

    @property
    def url(self) -> str:
        return _format_url(self.scheme, self.host, self.port, self.path)

    def to_dict(self) -> dict[str, Any]:
        return {
            "scheme": self.scheme,
            "host": self.host,
            "port": self.port,
            "path": self.path,
            "url": self.url,
            "status_code": self.status_code,
            "title": self.title,
            "server": self.server_header,
            "latency_ms": self.latency_ms,
            "live": self.live,
            "source": self.source,
        }


def _make_unverified_ssl_context() -> ssl.SSLContext:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


async def _tcp_port_open(host: str, port: int, timeout: float) -> bool:
    try:
        reader, writer = await asyncio.wait_for(asyncio.open_connection(host, port), timeout=timeout)
    except (OSError, asyncio.TimeoutError):
        return False
    writer.close()
    try:
        await asyncio.wait_for(writer.wait_closed(), timeout=0.2)
    except (OSError, asyncio.TimeoutError):
        pass
    return True


async def _raw_http_get(
    host: str,
    port: int,
    path: str,
    use_tls: bool,
    timeout: float,
) -> dict[str, Any] | None:
    """Perform a lightweight, single-shot HTTP/1.1 GET probe over TCP or TLS."""
    ssl_ctx = _make_unverified_ssl_context() if use_tls else None
    host_header = host if (not use_tls and port == 80) or (use_tls and port == 443) else f"{host}:{port}"
    clean_path = path if path.startswith("/") else f"/{path}"
    req_bytes = (
        f"GET {clean_path} HTTP/1.1\r\n"
        f"Host: {host_header}\r\n"
        f"User-Agent: PVE-Landing-Probe/1.0\r\n"
        f"Accept: text/html,application/xhtml+xml,*/*;q=0.8\r\n"
        f"Accept-Encoding: identity\r\n"
        f"Connection: close\r\n\r\n"
    ).encode("ascii", errors="ignore")

    started = time.perf_counter()
    try:
        reader, writer = await asyncio.wait_for(
            asyncio.open_connection(
                host,
                port,
                ssl=ssl_ctx,
                server_hostname=host if use_tls else None,
            ),
            timeout=timeout,
        )
    except (OSError, ssl.SSLError, asyncio.TimeoutError):
        return None

    chunks: list[bytes] = []
    total = 0
    max_bytes = 20480
    try:
        writer.write(req_bytes)
        await asyncio.wait_for(writer.drain(), timeout=timeout)
        while total < max_bytes:
            try:
                chunk = await asyncio.wait_for(reader.read(4096), timeout=min(timeout, 0.8))
            except asyncio.TimeoutError:
                break
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
            # Stop early once we have headers + a closing </title> tag.
            joined_so_far = b"".join(chunks)
            if b"\r\n\r\n" in joined_so_far and b"</title>" in joined_so_far.lower():
                break
    except (OSError, ssl.SSLError, asyncio.TimeoutError):
        pass
    finally:
        writer.close()
        try:
            await asyncio.wait_for(writer.wait_closed(), timeout=0.2)
        except (OSError, asyncio.TimeoutError):
            pass

    elapsed_ms = max(1, int((time.perf_counter() - started) * 1000))
    raw = b"".join(chunks)
    if not raw:
        return None

    sep = b"\r\n\r\n" if b"\r\n\r\n" in raw else b"\n\n"
    if sep in raw:
        head_bytes, body_bytes = raw.split(sep, 1)
    else:
        head_bytes, body_bytes = raw, b""

    head_text = head_bytes.decode("iso-8859-1", errors="replace")
    lines = head_text.splitlines()
    if not lines:
        return None

    status_match = re.match(r"^HTTP/\d(?:\.\d)?\s+(\d{3})\b", lines[0].strip())
    if not status_match:
        return None
    status_code = int(status_match.group(1))

    headers: dict[str, str] = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()

    body_text = body_bytes.decode("utf-8", errors="replace")
    title = None
    title_match = TITLE_RE.search(body_text)
    if title_match:
        cleaned_title = re.sub(r"\s+", " ", html_unescape(title_match.group(1))).strip()
        if cleaned_title:
            title = cleaned_title[:120]

    return {
        "status_code": status_code,
        "headers": headers,
        "title": title,
        "body_snippet": body_text[:1024],
        "latency_ms": elapsed_ms,
    }


def _looks_like_plain_http_on_https_port(resp: dict[str, Any]) -> bool:
    if resp["status_code"] != 400:
        return False
    combined = (resp.get("title") or "") + " " + (resp.get("body_snippet") or "")
    lowered = combined.lower()
    return any(
        hint in lowered
        for hint in (
            "plain http request was sent to https port",
            "speaking plain http to an ssl-enabled server",
            "client sent an http request to an https server",
            "bad request",
            "https",
            "ssl",
        )
    )


async def probe_single_port(
    host: str,
    port: int,
    timeout: float,
    preferred_paths: tuple[str, ...] = ("/",),
    preferred_scheme: str | None = None,
) -> DiscoveredEndpoint | None:
    """Probe an already-open TCP port to determine scheme (http/https), path, title, and latency."""
    if preferred_scheme in {"http", "https"}:
        schemes = (preferred_scheme, "http" if preferred_scheme == "https" else "https")
    elif port in TLS_FIRST_PORTS:
        schemes = ("https", "http")
    else:
        schemes = ("http", "https")

    candidate_paths: list[str] = []
    for p in preferred_paths:
        norm = p if p.startswith("/") else f"/{p}"
        if norm not in candidate_paths:
            candidate_paths.append(norm)
    if "/" not in candidate_paths:
        candidate_paths.append("/")

    chosen_scheme = None
    chosen_path = candidate_paths[0]
    chosen_resp: dict[str, Any] | None = None

    for scheme in schemes:
        use_tls = scheme == "https"
        resp = await _raw_http_get(host, port, candidate_paths[0], use_tls=use_tls, timeout=timeout)
        if resp is None:
            continue
        if not use_tls and _looks_like_plain_http_on_https_port(resp):
            continue
        chosen_scheme = scheme
        chosen_resp = resp
        chosen_path = candidate_paths[0]
        break

    if chosen_scheme is None or chosen_resp is None:
        return None

    use_tls = chosen_scheme == "https"

    # If the first path returned 403/404, try remaining preferred paths + /admin/ (e.g., Pi-hole!).
    if chosen_resp["status_code"] in {403, 404}:
        fallback_paths = [p for p in candidate_paths[1:]]
        if "/admin/" not in fallback_paths and chosen_path != "/admin/":
            fallback_paths.append("/admin/")
        for alt_path in fallback_paths:
            alt_resp = await _raw_http_get(host, port, alt_path, use_tls=use_tls, timeout=timeout)
            if alt_resp and alt_resp["status_code"] in {200, 204, 301, 302, 303, 307, 308, 401}:
                chosen_path = alt_path
                chosen_resp = alt_resp
                break

    # Follow one same-host redirect to inspect the real page title and detect HTTP->HTTPS upgrades.
    redirects_to_https = False
    location = chosen_resp["headers"].get("location", "")
    if chosen_resp["status_code"] in {301, 302, 303, 307, 308} and location:
        resolved = urljoin(_format_url(chosen_scheme, host, port, chosen_path), location)
        parsed_loc = urlparse(resolved)
        if chosen_scheme == "http" and parsed_loc.scheme == "https" and (parsed_loc.hostname == host):
            redirects_to_https = True
        elif (
            parsed_loc.scheme == chosen_scheme
            and parsed_loc.hostname == host
            and (parsed_loc.port or (443 if use_tls else 80)) == port
            and parsed_loc.path
            and parsed_loc.path != chosen_path
        ):
            follow_resp = await _raw_http_get(host, port, parsed_loc.path, use_tls=use_tls, timeout=timeout)
            if follow_resp:
                if follow_resp.get("title"):
                    chosen_resp["title"] = follow_resp["title"]
                elif chosen_resp.get("title") and "moved" in chosen_resp["title"].lower():
                    chosen_resp["title"] = None
            # If '/' cleanly redirects to an app root path, surface that cleaner target path.
            if chosen_path == "/" and parsed_loc.path in {"/admin/", "/admin", "/web/", "/transmission/web/"}:
                chosen_path = parsed_loc.path if parsed_loc.path.endswith("/") else f"{parsed_loc.path}/"

    return DiscoveredEndpoint(
        scheme=chosen_scheme,
        host=host,
        port=port,
        path=chosen_path,
        status_code=chosen_resp["status_code"],
        title=chosen_resp.get("title"),
        server_header=chosen_resp["headers"].get("server"),
        latency_ms=chosen_resp["latency_ms"],
        live=True,
        redirects_to_https=redirects_to_https,
        source="probe",
    )


def rank_endpoints(
    endpoints: list[DiscoveredEndpoint],
    signature: ServiceSignature | None,
    preferred_port: int | None = None,
) -> list[DiscoveredEndpoint]:
    """Sort discovered live endpoints so the primary web application UI is first."""
    if not endpoints:
        return []

    http80_upgrades = any(ep.port == 80 and ep.scheme == "http" and ep.redirects_to_https for ep in endpoints)
    aux_ports = set(GLOBAL_AUXILIARY_PORTS)
    sig_ports: list[int] = []
    if signature:
        aux_ports.update(signature.auxiliary_ports)
        sig_ports = list(signature.default_ports)

    def _score(ep: DiscoveredEndpoint) -> tuple[int, int, int]:
        score = 0
        if preferred_port is not None and ep.port == preferred_port:
            score += 500
        if ep.port in sig_ports:
            score += 250 - sig_ports.index(ep.port) * 20
        if ep.port in aux_ports:
            score -= 200
        if ep.status_code in {200, 301, 302, 307, 308, 401}:
            score += 40
        elif ep.status_code in {403, 404}:
            score -= 30
        if ep.title:
            score += 25
        # Prefer HTTPS when HTTP:80 explicitly redirects to HTTPS; otherwise prefer HTTP:80 on LAN
        # to avoid unnecessary self-signed cert warnings when both 80 and 443 serve identical UI.
        if http80_upgrades and ep.scheme == "https" and ep.port == 443:
            score += 60
        elif not http80_upgrades and ep.scheme == "http" and ep.port == 80:
            score += 25
        if signature and ep.scheme == signature.default_scheme:
            score += 10
        return (score, -(ep.latency_ms or 9999), -ep.port)

    return sorted(endpoints, key=_score, reverse=True)


async def probe_host_endpoints(
    host: str,
    candidate_ports: list[int],
    tcp_timeout: float,
    http_timeout: float,
    signature: ServiceSignature | None = None,
    preferred_port: int | None = None,
    preferred_scheme: str | None = None,
    preferred_paths: tuple[str, ...] = ("/",),
) -> list[DiscoveredEndpoint]:
    """Scan candidate ports on a running host concurrently and verify HTTP/HTTPS endpoints."""
    unique_ports: list[int] = []
    for port in candidate_ports:
        if 1 <= port <= 65535 and port not in unique_ports:
            unique_ports.append(port)

    tcp_sem = asyncio.Semaphore(48)

    async def _check_tcp(port: int) -> int | None:
        async with tcp_sem:
            return port if await _tcp_port_open(host, port, tcp_timeout) else None

    open_results = await asyncio.gather(*(_check_tcp(p) for p in unique_ports))
    open_ports = [p for p in open_results if p is not None]
    if not open_ports:
        return []

    http_sem = asyncio.Semaphore(12)

    async def _probe_http(port: int) -> DiscoveredEndpoint | None:
        async with http_sem:
            scheme_hint = preferred_scheme if port == preferred_port else None
            return await probe_single_port(
                host=host,
                port=port,
                timeout=http_timeout,
                preferred_paths=preferred_paths,
                preferred_scheme=scheme_hint,
            )

    probed = await asyncio.gather(*(_probe_http(p) for p in open_ports))
    live_endpoints = [ep for ep in probed if ep is not None]
    return rank_endpoints(live_endpoints, signature=signature, preferred_port=preferred_port)


class ProxmoxAPIClient:
    """Minimal read-only async client for the Proxmox VE REST API."""

    def __init__(
        self,
        config: LandingConfig,
        fetcher: Callable[[str], Any] | None = None,
    ) -> None:
        self.config = config
        self._fetcher = fetcher
        self._base_url = f"https://{config.pve_host}:{config.pve_port}/api2/json"
        if config.pve_verify_tls:
            self._ssl_ctx = ssl.create_default_context(
                cafile=config.pve_ca_file if config.pve_ca_file else None
            )
        else:
            self._ssl_ctx = _make_unverified_ssl_context()

    def _sync_get(self, path: str) -> Any:
        if self._fetcher is not None:
            return self._fetcher(path)
        if not self.config.pve_token_id or not self.config.pve_token_secret:
            raise RuntimeError("PVE_TOKEN_ID and PVE_TOKEN_SECRET are not configured.")

        url = f"{self._base_url}{path}"
        req = Request(
            url,
            headers={
                "Authorization": f"PVEAPIToken={self.config.pve_token_id}={self.config.pve_token_secret}",
                "Accept": "application/json",
            },
            method="GET",
        )
        try:
            with urlopen(req, timeout=5.0, context=self._ssl_ctx) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
        except HTTPError as exc:
            raise RuntimeError(f"PVE API {path} returned HTTP {exc.code}") from exc
        except URLError as exc:
            raise RuntimeError(f"PVE API {path} unreachable: {exc.reason}") from exc
        return payload.get("data")

    async def get(self, path: str) -> Any:
        return await asyncio.to_thread(self._sync_get, path)


class DiscoveryEngine:
    """Continuously discovers Proxmox nodes, LXCs, VMs, live web endpoints, and custom services."""

    def __init__(
        self,
        config: LandingConfig,
        pve_client: ProxmoxAPIClient | None = None,
    ) -> None:
        self.config = config
        self.pve = pve_client or ProxmoxAPIClient(config)
        self._lock = threading.RLock()
        self._scan_lock = asyncio.Lock()
        self._last_forced_scan = 0.0
        self._cache: dict[str, dict[str, Any]] = self._load_json_dict(config.cache_path)
        self._overrides_doc: dict[str, Any] = self._load_overrides()
        self._snapshot: dict[str, Any] = self._build_initial_snapshot()
        self._slug_index: dict[str, dict[str, Any]] = {}
        self._rebuild_slug_index(self._snapshot)

    def _build_initial_snapshot(self) -> dict[str, Any]:
        pve_url = f"https://{self.config.pve_host}:{self.config.pve_port}/"
        return {
            "page_title": self.config.page_title,
            "host": {
                "node": "proxmox",
                "ip": self.config.pve_host,
                "port": self.config.pve_port,
                "url": pve_url,
                "version": None,
                "status": "unknown",
                "cpu_percent": 0.0,
                "cpu_cores": 0,
                "mem_used": 0,
                "mem_total": 0,
                "uptime": 0,
            },
            "summary": {
                "total": 0,
                "online": 0,
                "running_no_web": 0,
                "offline": 0,
                "hidden": 0,
            },
            "services": [],
            "scanned_at": None,
            "scan_duration_ms": 0,
            "error": None,
            "read_only": self.config.read_only,
        }

    @staticmethod
    def _load_json_dict(path: Path) -> dict[str, Any]:
        try:
            if path.is_file():
                data = json.loads(path.read_text(encoding="utf-8"))
                if isinstance(data, dict):
                    return data
        except (OSError, json.JSONDecodeError) as exc:
            LOGGER.warning("Could not read JSON file %s: %s", path, exc)
        return {}

    def _load_overrides(self) -> dict[str, Any]:
        raw = self._load_json_dict(self.config.overrides_path)
        overrides = raw.get("overrides") if isinstance(raw.get("overrides"), dict) else {}
        custom = raw.get("custom_services") if isinstance(raw.get("custom_services"), list) else []
        return {"overrides": overrides, "custom_services": custom}

    @staticmethod
    def _atomic_write_json(path: Path, data: dict[str, Any]) -> None:
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp_path = path.with_name(f".{path.name}.tmp.{os.getpid()}")
            tmp_path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            os.replace(tmp_path, path)
        except OSError as exc:
            LOGGER.warning("Failed to persist %s: %s", path, exc)

    def get_snapshot(self, include_hidden: bool = False) -> dict[str, Any]:
        with self._lock:
            snap = dict(self._snapshot)
            services = list(self._snapshot.get("services", []))
            if not include_hidden:
                services = [s for s in services if not s.get("hidden")]
            snap["services"] = services
            return snap

    def lookup_service(self, key: str) -> dict[str, Any] | None:
        norm = key.strip().lower().strip("/")
        if not norm:
            return None
        with self._lock:
            return self._slug_index.get(norm)

    def _rebuild_slug_index(self, snapshot: dict[str, Any]) -> None:
        index: dict[str, dict[str, Any]] = {}
        host = snapshot.get("host") or {}
        proxmox_entry = {
            "id": "pve-host",
            "vmid": None,
            "kind": "host",
            "name": host.get("node") or "proxmox",
            "display_name": f"Proxmox VE ({host.get('node') or self.config.pve_host})",
            "slug": "proxmox",
            "status": "running",
            "state": "online",
            "redirect_enabled": True,
            "primary_url": host.get("url") or f"https://{self.config.pve_host}:{self.config.pve_port}/",
            "ip": self.config.pve_host,
            "endpoints": [
                {
                    "scheme": "https",
                    "host": self.config.pve_host,
                    "port": self.config.pve_port,
                    "path": "/",
                    "url": host.get("url") or f"https://{self.config.pve_host}:{self.config.pve_port}/",
                    "live": True,
                }
            ],
        }
        for alias in ("proxmox", "pve", "proxmox-ve", slugify(str(host.get("node") or ""))):
            if alias:
                index[alias] = proxmox_entry

        # Register canonical slugs and IDs first so aliases never steal primary slugs.
        for svc in snapshot.get("services", []):
            slug = str(svc.get("slug", "")).lower()
            if slug and slug not in index:
                index[slug] = svc
            svc_id = str(svc.get("id", "")).lower()
            if svc_id and svc_id not in index:
                index[svc_id] = svc
            vmid = svc.get("vmid")
            if vmid is not None and str(vmid) not in index:
                index[str(vmid)] = svc

        for svc in snapshot.get("services", []):
            for alias in svc.get("aliases") or []:
                norm = slugify(str(alias))
                if norm and norm not in index:
                    index[norm] = svc

        self._slug_index = index

    def save_override(self, service_id: str, payload: dict[str, Any]) -> dict[str, Any]:
        """Validate and persist a per-service override."""
        if self.config.read_only:
            raise PermissionError("Landing page is running in read-only mode.")
        if not re.match(r"^[a-zA-Z0-9._-]{1,64}$", service_id):
            raise ValueError("Invalid service ID.")

        cleaned: dict[str, Any] = {}
        if "display_name" in payload and str(payload["display_name"]).strip():
            cleaned["display_name"] = str(payload["display_name"]).strip()[:80]
        if "category" in payload and str(payload["category"]).strip():
            cleaned["category"] = str(payload["category"]).strip()[:40]
        if "icon" in payload and str(payload["icon"]).strip():
            icon = re.sub(r"[^a-z0-9-]", "", str(payload["icon"]).strip().lower())
            if icon:
                cleaned["icon"] = icon[:32]
        if "slug" in payload and str(payload["slug"]).strip():
            slug = slugify(str(payload["slug"]))
            if not VALID_SLUG_RE.match(slug):
                raise ValueError("Invalid slug.")
            cleaned["slug"] = slug
        if "url" in payload and str(payload["url"]).strip():
            url = str(payload["url"]).strip()
            if not is_safe_http_url(url):
                raise ValueError("URL must be a valid http:// or https:// address.")
            cleaned["url"] = url
        if "port" in payload and str(payload["port"]).strip():
            try:
                port = int(payload["port"])
            except (TypeError, ValueError) as exc:
                raise ValueError("Port must be an integer between 1 and 65535.") from exc
            if not (1 <= port <= 65535):
                raise ValueError("Port must be between 1 and 65535.")
            cleaned["port"] = port
        if "scheme" in payload and str(payload["scheme"]).strip():
            scheme = str(payload["scheme"]).strip().lower()
            if scheme not in {"http", "https"}:
                raise ValueError("Scheme must be 'http' or 'https'.")
            cleaned["scheme"] = scheme
        if "path" in payload and str(payload["path"]).strip():
            path = str(payload["path"]).strip()
            if any(ord(c) < 32 for c in path) or len(path) > 200:
                raise ValueError("Invalid path.")
            cleaned["path"] = path if path.startswith("/") else f"/{path}"
        if "hidden" in payload:
            cleaned["hidden"] = bool(payload["hidden"])

        with self._lock:
            if cleaned:
                self._overrides_doc["overrides"][service_id] = cleaned
            else:
                self._overrides_doc["overrides"].pop(service_id, None)
            self._atomic_write_json(self.config.overrides_path, self._overrides_doc)
        return cleaned

    def delete_override(self, service_id: str) -> bool:
        if self.config.read_only:
            raise PermissionError("Landing page is running in read-only mode.")
        with self._lock:
            removed = self._overrides_doc["overrides"].pop(service_id, None) is not None
            if removed:
                self._atomic_write_json(self.config.overrides_path, self._overrides_doc)
            return removed

    def add_custom_service(self, payload: dict[str, Any]) -> dict[str, Any]:
        if self.config.read_only:
            raise PermissionError("Landing page is running in read-only mode.")
        name = str(payload.get("display_name") or payload.get("name") or "").strip()[:80]
        url = str(payload.get("url") or "").strip()
        if not name:
            raise ValueError("Service name is required.")
        if not is_safe_http_url(url):
            raise ValueError("A valid http:// or https:// URL is required.")
        category = str(payload.get("category") or "External").strip()[:40] or "External"
        icon = re.sub(r"[^a-z0-9-]", "", str(payload.get("icon") or "globe").strip().lower()) or "globe"
        slug = slugify(str(payload.get("slug") or name))
        if not VALID_SLUG_RE.match(slug):
            slug = f"custom-{int(time.time())}"
        custom_id = f"custom-{slug}"

        with self._lock:
            existing_ids = {c.get("id") for c in self._overrides_doc["custom_services"]}
            if custom_id in existing_ids:
                custom_id = f"custom-{slug}-{int(time.time()) % 10000}"
            entry = {
                "id": custom_id,
                "display_name": name,
                "slug": slug,
                "url": url,
                "category": category,
                "icon": icon,
            }
            self._overrides_doc["custom_services"].append(entry)
            self._atomic_write_json(self.config.overrides_path, self._overrides_doc)
        return entry

    def delete_custom_service(self, custom_id: str) -> bool:
        if self.config.read_only:
            raise PermissionError("Landing page is running in read-only mode.")
        with self._lock:
            before = len(self._overrides_doc["custom_services"])
            self._overrides_doc["custom_services"] = [
                c for c in self._overrides_doc["custom_services"] if c.get("id") != custom_id
            ]
            removed = len(self._overrides_doc["custom_services"]) < before
            if removed:
                self._atomic_write_json(self.config.overrides_path, self._overrides_doc)
            return removed

    async def scan_once(self, force: bool = False) -> dict[str, Any]:
        """Run a full Proxmox discovery + live service port probe cycle."""
        now = time.monotonic()
        if force and (now - self._last_forced_scan) < 2.0:
            return self.get_snapshot()

        async with self._scan_lock:
            if force:
                self._last_forced_scan = time.monotonic()
            started = time.perf_counter()
            arp_table = read_arp_table(self.config.arp_table_path)

            with self._lock:
                overrides_map = dict(self._overrides_doc.get("overrides", {}))
                custom_list = list(self._overrides_doc.get("custom_services", []))

            error_msg: str | None = None
            host_info = dict(self._snapshot["host"])
            discovered_services: list[dict[str, Any]] = []

            try:
                nodes_raw, resources_raw, version_raw = await asyncio.gather(
                    self.pve.get("/nodes"),
                    self.pve.get("/cluster/resources?type=vm"),
                    self._safe_pve_get("/version"),
                )
                host_info = await self._build_host_info(nodes_raw or [], version_raw or {})
                guests = [
                    r for r in (resources_raw or [])
                    if isinstance(r, dict)
                    and r.get("type") in {"lxc", "qemu"}
                    and not r.get("template")
                ]
                guest_sem = asyncio.Semaphore(10)

                async def _inspect_guest(res: dict[str, Any]) -> dict[str, Any] | None:
                    async with guest_sem:
                        return await self._discover_guest(res, overrides_map, arp_table)

                guest_results = await asyncio.gather(*(_inspect_guest(g) for g in guests))
                discovered_services.extend(s for s in guest_results if s is not None)
            except Exception as exc:  # noqa: BLE001
                error_msg = str(exc)
                LOGGER.warning("Proxmox API discovery error: %s", exc)
                with self._lock:
                    discovered_services = [
                        s for s in self._snapshot.get("services", [])
                        if s.get("kind") in {"lxc", "qemu"}
                    ]

            # Probe user-added custom LAN services too.
            if custom_list:
                custom_results = await asyncio.gather(
                    *(self._discover_custom_service(entry) for entry in custom_list)
                )
                discovered_services.extend(s for s in custom_results if s is not None)

            # Deduplicate slugs cleanly across all discovered services.
            used_slugs: set[str] = {"proxmox", "pve", "proxmox-ve"}
            for svc in sorted(discovered_services, key=lambda x: (x.get("vmid") is None, x.get("vmid") or 0, x["id"])):
                base_slug = slugify(svc.get("slug") or svc.get("name") or svc["id"])
                candidate = base_slug
                if candidate in used_slugs:
                    suffix = str(svc["vmid"]) if svc.get("vmid") is not None else svc["id"].split("-")[-1]
                    candidate = f"{base_slug}-{suffix}"
                used_slugs.add(candidate)
                svc["slug"] = candidate
                svc["redirect_path"] = f"/go/{candidate}"

            # Sort: Online active web services first, then running without web UI, then offline/stopped.
            state_order = {"online": 0, "running_no_web": 1, "offline": 2}
            discovered_services.sort(
                key=lambda s: (
                    state_order.get(s.get("state", "offline"), 3),
                    (s.get("category") or "").lower(),
                    (s.get("display_name") or "").lower(),
                )
            )

            visible = [s for s in discovered_services if not s.get("hidden")]
            summary = {
                "total": len(visible),
                "online": sum(1 for s in visible if s.get("state") == "online"),
                "running_no_web": sum(1 for s in visible if s.get("state") == "running_no_web"),
                "offline": sum(1 for s in visible if s.get("state") == "offline"),
                "hidden": sum(1 for s in discovered_services if s.get("hidden")),
            }

            duration_ms = max(1, int((time.perf_counter() - started) * 1000))
            snapshot = {
                "page_title": self.config.page_title,
                "host": host_info,
                "summary": summary,
                "services": discovered_services,
                "scanned_at": int(time.time()),
                "scan_duration_ms": duration_ms,
                "error": error_msg,
                "read_only": self.config.read_only,
            }

            with self._lock:
                self._snapshot = snapshot
                self._rebuild_slug_index(snapshot)
            return self.get_snapshot()

    async def _safe_pve_get(self, path: str) -> Any:
        try:
            return await self.pve.get(path)
        except Exception:  # noqa: BLE001
            return None

    async def _build_host_info(self, nodes: list[dict[str, Any]], version: dict[str, Any]) -> dict[str, Any]:
        primary = next((n for n in nodes if n.get("status") == "online"), nodes[0] if nodes else {})
        node_name = str(primary.get("node") or "proxmox")
        cpu_frac = float(primary.get("cpu") or 0.0)
        cpu_cores = int(primary.get("maxcpu") or 0)
        mem_used = int(primary.get("mem") or 0)
        mem_total = int(primary.get("maxmem") or 0)
        uptime = int(primary.get("uptime") or 0)
        status = str(primary.get("status") or "online")
        pve_version = version.get("version") if isinstance(version, dict) else None

        return {
            "node": node_name,
            "ip": self.config.pve_host,
            "port": self.config.pve_port,
            "url": f"https://{self.config.pve_host}:{self.config.pve_port}/",
            "version": pve_version,
            "status": status,
            "cpu_percent": round(cpu_frac * 100.0, 1),
            "cpu_cores": cpu_cores,
            "mem_used": mem_used,
            "mem_total": mem_total,
            "uptime": uptime,
        }

    async def _discover_guest(
        self,
        res: dict[str, Any],
        overrides_map: dict[str, dict[str, Any]],
        arp_table: dict[str, str],
    ) -> dict[str, Any] | None:
        guest_type = str(res["type"])  # "lxc" or "qemu"
        vmid = int(res["vmid"])
        node = str(res["node"])
        service_id = f"{guest_type}-{vmid}"

        if self.config.self_ctid is not None and guest_type == "lxc" and vmid == self.config.self_ctid:
            return None

        raw_name = str(res.get("name") or f"{'CT' if guest_type == 'lxc' else 'VM'} {vmid}").strip()
        status = str(res.get("status") or "stopped").lower()
        is_running = status == "running"
        tags = [t.strip() for t in str(res.get("tags") or "").split(";") if t.strip()]

        config_data = await self._safe_pve_get(f"/nodes/{node}/{guest_type}/{vmid}/config") or {}
        if not isinstance(config_data, dict):
            config_data = {}

        description = str(config_data.get("description") or "")
        notes = parse_proxmox_notes(description)
        directives = notes["directives"]
        override = overrides_map.get(service_id, {})
        cached = self._cache.get(service_id, {})

        static_ip, macs = parse_net_config(config_data)
        live_ip: str | None = None
        ip_source = "unknown"

        if is_running:
            if guest_type == "lxc":
                ifaces = await self._safe_pve_get(f"/nodes/{node}/lxc/{vmid}/interfaces")
                if isinstance(ifaces, list):
                    live_ip = select_best_ipv4(ifaces, self.config.pve_host)
                    if live_ip:
                        ip_source = "lxc-interfaces"
            elif guest_type == "qemu":
                agent_cfg = str(config_data.get("agent") or "")
                if agent_cfg.startswith("1") or "enabled=1" in agent_cfg:
                    agent_res = await self._safe_pve_get(
                        f"/nodes/{node}/qemu/{vmid}/agent/network-get-interfaces"
                    )
                    ifaces = agent_res.get("result") if isinstance(agent_res, dict) else None
                    if isinstance(ifaces, list):
                        live_ip = select_best_ipv4(ifaces, self.config.pve_host)
                        if live_ip:
                            ip_source = "qemu-agent"
                if live_ip is None:
                    for mac in macs:
                        if mac in arp_table:
                            live_ip = arp_table[mac]
                            ip_source = "arp"
                            break

        if live_ip is None and static_ip:
            live_ip = static_ip
            ip_source = "static-config"

        # Fallback: extract host IP from explicit Note URL or last-known cache.
        note_url = directives.get("url") or notes.get("note_url")
        if live_ip is None and note_url:
            parsed_note = urlparse(note_url)
            if parsed_note.hostname:
                live_ip = parsed_note.hostname
                ip_source = "notes"
        if live_ip is None and cached.get("ip"):
            live_ip = str(cached["ip"])
            ip_source = "cache"

        # Self-exclusion by IP fallback (when SELF_CTID wasn't provided).
        if self.config.self_ip and live_ip == self.config.self_ip and guest_type == "lxc":
            return None

        signature = match_signature(raw_name, config_data.get("hostname"), notes.get("heading"), " ".join(tags))

        # Determine preferred port/scheme/path from override > notes > signature.
        explicit_url = override.get("url") or directives.get("url") or notes.get("note_url")
        explicit_port: int | None = override.get("port") or directives.get("port")
        explicit_scheme: str | None = override.get("scheme") or directives.get("scheme")
        explicit_path: str | None = override.get("path") or directives.get("path")

        if explicit_url:
            parsed_exp = urlparse(explicit_url)
            if explicit_scheme is None and parsed_exp.scheme in {"http", "https"}:
                explicit_scheme = parsed_exp.scheme
            if explicit_port is None:
                explicit_port = parsed_exp.port or (443 if parsed_exp.scheme == "https" else 80)
            if explicit_path is None and parsed_exp.path and parsed_exp.path != "/":
                explicit_path = parsed_exp.path

        preferred_paths = (
            (explicit_path,)
            if explicit_path
            else (signature.preferred_paths if signature else ("/",))
        )

        endpoints: list[DiscoveredEndpoint] = []
        if is_running:
            probe_host = live_ip
            if override.get("url"):
                parsed_ov = urlparse(override["url"])
                if parsed_ov.hostname:
                    probe_host = parsed_ov.hostname

            if probe_host:
                candidate_ports: list[int] = []
                if explicit_port:
                    candidate_ports.append(explicit_port)
                if signature:
                    candidate_ports.extend(signature.default_ports)
                for cached_ep in cached.get("endpoints") or []:
                    if isinstance(cached_ep, dict) and isinstance(cached_ep.get("port"), int):
                        candidate_ports.append(cached_ep["port"])
                candidate_ports.extend(self.config.extra_probe_ports)
                candidate_ports.extend(COMMON_WEB_PORTS)

                endpoints = await probe_host_endpoints(
                    host=probe_host,
                    candidate_ports=candidate_ports,
                    tcp_timeout=self.config.tcp_timeout,
                    http_timeout=self.config.http_timeout,
                    signature=signature,
                    preferred_port=explicit_port,
                    preferred_scheme=explicit_scheme,
                    preferred_paths=preferred_paths,
                )

                # If a user explicitly pinned an override URL that didn't respond to automated GET
                # (e.g. non-standard HTTP auth or custom backend), preserve it if TCP port is open.
                if override.get("url") and not endpoints:
                    parsed_ov = urlparse(override["url"])
                    ov_scheme = parsed_ov.scheme or "http"
                    ov_port = parsed_ov.port or (443 if ov_scheme == "https" else 80)
                    ov_host = parsed_ov.hostname or probe_host
                    if await _tcp_port_open(ov_host, ov_port, self.config.tcp_timeout):
                        endpoints.append(
                            DiscoveredEndpoint(
                                scheme=ov_scheme,
                                host=ov_host,
                                port=ov_port,
                                path=parsed_ov.path or "/",
                                live=True,
                                source="override",
                            )
                        )
                    elif not override.get("port"):
                        # Keep override target visible as manual override even while app boots.
                        pass

                # Re-match signature using discovered HTTP <title> if name alone didn't match!
                if signature is None and endpoints:
                    titles = [ep.title for ep in endpoints if ep.title]
                    if titles:
                        signature = match_signature(*titles)
                        if signature:
                            endpoints = rank_endpoints(endpoints, signature=signature, preferred_port=explicit_port)

        # Build expected/cached endpoint info for stopped guests so the disabled card stays informative.
        expected_endpoints: list[DiscoveredEndpoint] = []
        if not is_running:
            if override.get("url"):
                p = urlparse(override["url"])
                if p.hostname:
                    sc = p.scheme or "http"
                    expected_endpoints.append(
                        DiscoveredEndpoint(
                            scheme=sc,
                            host=p.hostname,
                            port=p.port or (443 if sc == "https" else 80),
                            path=p.path or "/",
                            live=False,
                            source="override",
                        )
                    )
            elif cached.get("endpoints"):
                for item in cached["endpoints"][:3]:
                    if isinstance(item, dict) and item.get("host") and item.get("port"):
                        expected_endpoints.append(
                            DiscoveredEndpoint(
                                scheme=str(item.get("scheme") or "http"),
                                host=str(item["host"]),
                                port=int(item["port"]),
                                path=str(item.get("path") or "/"),
                                title=item.get("title"),
                                live=False,
                                source="cache",
                            )
                        )
            elif explicit_url:
                p = urlparse(explicit_url)
                if p.hostname:
                    sc = p.scheme or "http"
                    expected_endpoints.append(
                        DiscoveredEndpoint(
                            scheme=sc,
                            host=p.hostname,
                            port=p.port or (443 if sc == "https" else 80),
                            path=p.path or (preferred_paths[0] if preferred_paths else "/"),
                            live=False,
                            source="notes",
                        )
                    )
            elif live_ip and (explicit_port or signature):
                port = explicit_port or (signature.default_ports[0] if signature else 80)
                scheme = explicit_scheme or (signature.default_scheme if signature else "http")
                path = explicit_path or (signature.preferred_paths[0] if signature else "/")
                expected_endpoints.append(
                    DiscoveredEndpoint(
                        scheme=scheme,
                        host=live_ip,
                        port=port,
                        path=path,
                        live=False,
                        source="signature",
                    )
                )

        # Persist verified live IP + endpoints into cache only if changed.
        if is_running and live_ip and endpoints:
            new_cache_entry = {
                "ip": live_ip,
                "endpoints": [
                    {
                        "scheme": ep.scheme,
                        "host": ep.host,
                        "port": ep.port,
                        "path": ep.path,
                        "title": ep.title,
                    }
                    for ep in endpoints[:4]
                ],
                "last_seen": int(time.time()),
            }
            old_cmp = {k: v for k, v in cached.items() if k != "last_seen"}
            new_cmp = {k: v for k, v in new_cache_entry.items() if k != "last_seen"}
            if old_cmp != new_cmp:
                with self._lock:
                    self._cache[service_id] = new_cache_entry
                    self._atomic_write_json(self.config.cache_path, self._cache)

        active_endpoints = endpoints if is_running else expected_endpoints
        primary = active_endpoints[0] if active_endpoints else None

        if is_running and endpoints:
            state = "online"
            redirect_enabled = True
        elif is_running:
            state = "running_no_web"
            redirect_enabled = False
        else:
            state = "offline"
            redirect_enabled = False

        display_name = (
            override.get("display_name")
            or directives.get("name")
            or (signature.display_name if signature else raw_name)
        )
        category = (
            override.get("category")
            or directives.get("category")
            or (signature.category if signature else infer_category_from_tags(tags, guest_type))
        )
        icon = (
            override.get("icon")
            or directives.get("icon")
            or (signature.icon if signature else ("vm" if guest_type == "qemu" else "container"))
        )
        accent = signature.accent if signature else ("#38bdf8" if guest_type == "qemu" else "#6366f1")
        hidden = bool(override.get("hidden")) if "hidden" in override else bool(directives.get("hidden", False))
        slug = override.get("slug") or directives.get("slug") or slugify(raw_name)

        aliases: list[str] = []
        if signature:
            aliases.append(signature.key)
            aliases.extend(signature.aliases)
        if slugify(display_name) != slug:
            aliases.append(slugify(display_name))

        cpu_pct = round(float(res.get("cpu") or 0.0) * 100.0, 1) if is_running else 0.0
        mem_used = int(res.get("mem") or 0) if is_running else 0
        mem_max = int(res.get("maxmem") or 0)

        return {
            "id": service_id,
            "vmid": vmid,
            "node": node,
            "kind": guest_type,
            "name": raw_name,
            "display_name": display_name,
            "slug": slug,
            "aliases": list(dict.fromkeys(a for a in aliases if a and a != slug)),
            "category": category,
            "icon": icon,
            "accent": accent,
            "status": status,
            "state": state,
            "redirect_enabled": redirect_enabled,
            "hidden": hidden,
            "has_override": bool(override),
            "override": override,
            "lock": config_data.get("lock"),
            "onboot": bool(int(config_data.get("onboot") or 0)),
            "tags": tags,
            "ip": live_ip,
            "ip_source": ip_source,
            "primary_url": primary.url if primary else None,
            "primary_port": primary.port if primary else None,
            "primary_scheme": primary.scheme if primary else None,
            "primary_path": primary.path if primary else "/",
            "page_title": primary.title if primary else None,
            "latency_ms": primary.latency_ms if (primary and primary.live) else None,
            "endpoints": [ep.to_dict() for ep in active_endpoints],
            "cpu_percent": cpu_pct,
            "mem_used": mem_used,
            "mem_max": mem_max,
            "uptime": int(res.get("uptime") or 0) if is_running else 0,
        }

    async def _discover_custom_service(self, entry: dict[str, Any]) -> dict[str, Any] | None:
        url = str(entry.get("url") or "")
        if not is_safe_http_url(url):
            return None
        parsed = urlparse(url)
        host = parsed.hostname or ""
        scheme = parsed.scheme or "http"
        port = parsed.port or (443 if scheme == "https" else 80)
        path = parsed.path or "/"
        is_open = await _tcp_port_open(host, port, self.config.tcp_timeout)
        ep: DiscoveredEndpoint | None = None
        if is_open:
            ep = await probe_single_port(
                host=host,
                port=port,
                timeout=self.config.http_timeout,
                preferred_paths=(path,),
                preferred_scheme=scheme,
            )
            if ep is None:
                ep = DiscoveredEndpoint(
                    scheme=scheme,
                    host=host,
                    port=port,
                    path=path,
                    live=True,
                    source="custom",
                )
        else:
            ep = DiscoveredEndpoint(
                scheme=scheme,
                host=host,
                port=port,
                path=path,
                live=False,
                source="custom",
            )

        online = ep.live
        slug = slugify(str(entry.get("slug") or entry.get("display_name") or entry["id"]))
        return {
            "id": str(entry["id"]),
            "vmid": None,
            "node": "external",
            "kind": "custom",
            "name": str(entry.get("display_name") or slug),
            "display_name": str(entry.get("display_name") or slug),
            "slug": slug,
            "aliases": [],
            "category": str(entry.get("category") or "External"),
            "icon": str(entry.get("icon") or "globe"),
            "accent": "#14b8a6",
            "status": "running" if online else "stopped",
            "state": "online" if online else "offline",
            "redirect_enabled": online,
            "hidden": False,
            "has_override": False,
            "override": {},
            "lock": None,
            "onboot": True,
            "tags": ["custom"],
            "ip": host,
            "ip_source": "custom",
            "primary_url": url if not online else ep.url,
            "primary_port": port,
            "primary_scheme": ep.scheme,
            "primary_path": ep.path,
            "page_title": ep.title,
            "latency_ms": ep.latency_ms,
            "endpoints": [ep.to_dict()],
            "cpu_percent": 0.0,
            "mem_used": 0,
            "mem_max": 0,
            "uptime": 0,
        }
