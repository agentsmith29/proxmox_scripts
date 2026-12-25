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
