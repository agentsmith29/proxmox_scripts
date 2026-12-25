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
