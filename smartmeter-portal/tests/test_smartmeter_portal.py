"""Automated unit & integration tests for smartmeter-portal."""

from __future__ import annotations

from datetime import date, datetime, timedelta, timezone
import json
from pathlib import Path
import socket
import sys
import tempfile
import threading
import unittest
import urllib.request

# Add smartmeter-portal root to sys.path so `app.*` imports cleanly
PROJECT_ROOT = Path(__file__).resolve().parent.parent
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from app.crypto import ConfigStore
from app.database import SmartMeterDB
from app.exporters import (
    build_homeassistant_summary,
    build_influxdb_lines,
    publish_homeassistant_mqtt,
    render_prometheus_metrics,
)
from app.logger import LiveLogBuffer, scrub_text
from app.portal_client import (
    OBIS_MEASURED_CONSUMPTION,
    VIENNA,
    extract_assets,
    extract_contact,
    flight_redirects,
    intervals_in_vienna_day,
    is_day_settled,
    parse_consumption_rows,
    parse_flight,
    parse_vienna_timestamp,
    qh_windows,
)
from app.scheduler import SyncEngine
from app.server import AppContext, SmartMeterHTTPServer


SAMPLE_ASSET = {
    "vertragsID": 42001,
    "fircd": "EX01",
    "eart": "S",
    "contractnumber": 900123,
    "contractTyp": "N",
    "assetnumber": "1002003",
    "customernumber": 55501,
    "customername": "Max Mustermann",
    "plz": "1010",
    "location": "Wien",
    "street": "Musterstraße",
    "housenumber": "12",
    "housenumberExtension": "A",
    "bankBalance": 0.0,
    "partPayment": 49.0,
    "nextPayoff": 2,
    "paymentTyp": "Zahlschein",
    "isSmartMeter": True,
    "isMeteringPointProducer": False,
    "isContractFinished": False,
    "isActivated": True,
    "isVisible": True,
    "contractStartAt": "2026-01-01T00:00:00",
    "abrechnungsZeitraumVon": "2026-03-01T00:00:00",
    "abrechnungsZeitraumBis": "2027-02-28T00:00:00",
    "arbeitspreisNames": ["Durchleitung rechn.Ermittlung -DLTA"],
}

SAMPLE_MP = {
    "meteringPoint": "AT0082100000000000000000000099999",
    "serialNumber": "1EXM0012345678",
    "meteringPointType": "E",
    "energieArt": "S",
    "netznutzungEbene": 7,
    "netzverlustEbene": 7,
    "lastprofilCode": "H0",
    "lastprofilName": "H0 Haushalt",
    "energieLieferungVon": 20260101,
    "energieLieferungBis": 0,
    "vondat": 20250101,
    "bisdat": 0,
    "nb": "EXAMPLEGRID",
    "el": "EXAMPLESUP",
    "elName": "Example Energy Supplier GmbH",
    "smartMeter": True,
    "smGruppeShortCut": "opt-in",
    "smGruppeId": 2,
    "netzRechnungAn": "L",
    "arbeitspreisNames": ["Durchleitung rechn.Ermittlung -DLTA"],
}

SAMPLE_CONTACT = {
    "domain": "example-bkp.mein-portal.at",
    "company": "Example Grid Operator GmbH",
    "phonenumber": "+43 1 5550100-0",
    "email": "office@example-grid.invalid",
    "plz": "1010",
    "location": "Wien",
    "street": "Beispielstraße",
    "housenumber": "1",
}


class TestCryptoAndLogging(unittest.TestCase):
    def test_encrypted_config_roundtrip_and_masking(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            store = ConfigStore(Path(td))
            pub = store.update(
                {
                    "portal": {"host": "example-bkp.mein-portal.at/", "sync_interval_minutes": 60},
                    "credentials": {
                        "portal_email": "user@example.com",
                        "portal_password": "SuperSecretPassword123!",
                        "mqtt_password": "MqttSecretValue!",
                    },
                }
            )
            self.assertEqual(pub["portal"]["host"], "https://example-bkp.mein-portal.at")
            self.assertEqual(pub["credentials"]["portal_email"], "user@example.com")
            self.assertTrue(pub["credentials"]["has_portal_password"])
            self.assertNotIn("portal_password", pub["credentials"])

            # Encrypted file on disk must not contain plaintext password
            raw_enc = (Path(td) / "secrets.enc").read_text(encoding="utf-8")
            self.assertNotIn("SuperSecretPassword123!", raw_enc)

            # Updating non-secret field with blank password preserves stored secret
            store.update({"portal": {"lookback_days": 5}, "credentials": {"portal_password": ""}})
            reloaded = ConfigStore(Path(td))
            sec = reloaded.get_secrets()
            self.assertEqual(sec["portal_password"], "SuperSecretPassword123!")
            self.assertEqual(sec["mqtt_password"], "MqttSecretValue!")

    def test_log_scrubbing(self) -> None:
        scrubbed = scrub_text(
            'Auth failed password=MySecret99 token="abc12345" custom=TopSecretXYZ',
            extra_secrets=("TopSecretXYZ",),
        )
        self.assertNotIn("MySecret99", scrubbed)
        self.assertNotIn("abc12345", scrubbed)
        self.assertNotIn("TopSecretXYZ", scrubbed)


class TestPortalFlightParsingAndDst(unittest.TestCase):
    def test_flight_stream_parsing_assets_and_redirects(self) -> None:
        payload = (
            b'1:I["chunk.js",["default"]]\n'
            b'2:E{"digest":"NEXT_REDIRECT;replace;/bkp/dashboard/42001/home;307;"}\n'
            b'3:T10,hello-text-block'
            b'4:{"asset":' + json.dumps(SAMPLE_ASSET).encode("utf-8")
            + b',"contact":' + json.dumps(SAMPLE_CONTACT).encode("utf-8") + b'}\n'
        )
        rows = parse_flight(payload)
        self.assertEqual(rows["3"], ("T", "hello-text-block"))
        self.assertEqual(flight_redirects(rows), ["/bkp/dashboard/42001/home"])
        assets = extract_assets(rows)
        self.assertEqual(len(assets), 1)
        self.assertEqual(assets[0]["vertragsID"], 42001)
        contact = extract_contact(rows)
        self.assertIsNotNone(contact)
        assert contact is not None
        self.assertEqual(contact["company"], "Example Grid Operator GmbH")

    def test_consumption_parsing_naive_offset_dst_and_grouped(self) -> None:
        # 1. Flat export format with autumn DST repeat (naive timestamps -> fold 0 then fold 1)
        dst_items = [
            {"timeStamp": "2026-10-25T02:15:00", "value": 0.25, "channelType": OBIS_MEASURED_CONSUMPTION, "level": "L1"},
            {"timeStamp": "2026-10-25T02:15:00", "value": 0.30, "channelType": OBIS_MEASURED_CONSUMPTION, "level": "L3"},
        ]
        rows_flat = parse_flight(
            b'1:{"meteringPointIdentifier":"AT0082100000000000000000000099999","data":'
            + json.dumps(dst_items).encode("utf-8")
            + b'}\n'
        )
        parsed = parse_consumption_rows(rows_flat)
        self.assertEqual(len(parsed["intervals"]), 2)
        self.assertNotEqual(parsed["intervals"][0]["interval_end_utc"], parsed["intervals"][1]["interval_end_utc"])
        self.assertEqual(parsed["intervals"][0]["status"], "VALID")
        self.assertEqual(parsed["intervals"][1]["status"], "ESTIMATED")

        # 2. Grouped ConsumptionGraphClient format + aggregate daily bucket
        grouped = {
            "consumptionData": {
                "2026-12-19T00:15:00": [
                    {"timeStamp": "2026-12-19T00:15:00", "value": 0.42, "channelType": OBIS_MEASURED_CONSUMPTION, "level": "L1"}
                ]
            }
        }
        rows_grouped = parse_flight(b"1:" + json.dumps(grouped).encode("utf-8") + b"\n")
        parsed_g = parse_consumption_rows(rows_grouped)
        self.assertEqual(len(parsed_g["intervals"]), 1)
        self.assertAlmostEqual(parsed_g["intervals"][0]["value_kwh"], 0.42)
        self.assertEqual(parsed_g["intervals"][0]["vienna_day"], "2026-12-19")

        # 3. DST day interval counts and 30-day window chunking across autumn DST
        self.assertEqual(intervals_in_vienna_day(date(2026, 3, 29)), 92)
        self.assertEqual(intervals_in_vienna_day(date(2026, 10, 25)), 100)
        self.assertEqual(intervals_in_vienna_day(date(2026, 12, 19)), 96)

        windows = qh_windows(date(2026, 10, 1), date(2026, 10, 31))
        self.assertEqual(len(windows), 2)  # October has 30d + 1h between 1st and 31st midnights!

        # 4. Settling rule (12:00 Vienna next day)
        before_noon = datetime(2026, 12, 20, 11, 59, tzinfo=VIENNA)
        at_noon = datetime(2026, 12, 20, 12, 0, tzinfo=VIENNA)
        self.assertFalse(is_day_settled(date(2026, 12, 19), now=before_noon))
        self.assertTrue(is_day_settled(date(2026, 12, 19), now=at_noon))


class TestDatabaseExportersAndServer(unittest.TestCase):
    def _seed_db(self, db: SmartMeterDB) -> None:
        db.upsert_asset(SAMPLE_ASSET, contact=SAMPLE_CONTACT)
        db.upsert_metering_point(42001, SAMPLE_MP)
        # Seed one complete settled Vienna day (96 intervals for 2026-12-18)
        base = datetime(2026, 12, 18, 0, 0, tzinfo=VIENNA)
        intervals = []
        for i in range(96):
            st = base + timedelta(minutes=15 * i)
            en = st + timedelta(minutes=15)
            val_kwh = round(0.15 + (0.05 if 17 <= st.hour <= 20 else 0.0), 4)
            intervals.append(
                {
                    "channel_type": OBIS_MEASURED_CONSUMPTION,
                    "interval_start_local": st.isoformat(),
                    "interval_end_local": en.isoformat(),
                    "interval_end_utc": en.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                    "vienna_day": "2026-12-18",
                    "value_kwh": val_kwh,
                    "value_wh": round(val_kwh * 1000.0, 3),
                    "level": "L1",
                    "status": "VALID",
                }
            )
        ref_now = datetime(2026, 12, 20, 14, 0, tzinfo=VIENNA)
        iv_cnt, day_cnt = db.upsert_intervals(42001, SAMPLE_MP["meteringPoint"], intervals, now=ref_now)
        self.assertEqual(iv_cnt, 96)
        self.assertEqual(day_cnt, 1)

        db.upsert_ledger(
            42001,
            [
                {
                    "documentNumber": 1468,
                    "entryDate": "2026-12-01T00:00:00",
                    "documentTyp": "VS",
                    "soll": 49.0,
                    "haben": 0.0,
                    "expireDate": "2026-12-08T00:00:00",
                    "bookEntryText": "Strom TZ Dez.",
                    "invoicenumber": 0,
                },
                {
                    "documentNumber": 238,
                    "entryDate": "2026-12-07T00:00:00",
                    "documentTyp": "ZA",
                    "soll": 0.0,
                    "haben": 49.0,
                    "expireDate": None,
                    "bookEntryText": "Avis Example Supplier",
                    "invoicenumber": 0,
                },
            ],
        )

    def test_db_exporters_mqtt_and_http_api(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            store = ConfigStore(root / "cfg")
            db = SmartMeterDB(root / "data" / "smartmeter.db")
            self._seed_db(db)

            # Prometheus metrics
            prom = render_prometheus_metrics(db, {"last_status": "ok", "last_success_ts": 1797700000.0})
            self.assertIn('smartmeter_portal_sync_up 1', prom)
            self.assertIn('zaehlpunkt="AT0082100000000000000000000099999"', prom)
            self.assertIn('lieferant="Example Energy Supplier GmbH"', prom)
            self.assertIn('smartmeter_portal_part_payment_eur', prom)

            # InfluxDB line protocol
            lines = build_influxdb_lines(db)
            self.assertEqual(len(lines), 97)  # 96 intervals + 1 account point
            self.assertTrue(lines[0].startswith("smartmeter_energy,zaehlpunkt=AT0082100000000000000000000099999"))

            # Home Assistant REST summary & hourly statistics
            ha_sum = build_homeassistant_summary(db, store.get_config())
            self.assertEqual(len(ha_sum["meters"]), 1)
            self.assertEqual(ha_sum["primary"]["anlagennummer"], "1002003")
            stats = db.get_hourly_statistics(SAMPLE_MP["meteringPoint"])
            self.assertEqual(len(stats), 24)
            self.assertGreater(stats[-1]["sum"], 14.0)

            # Mock local MQTT 3.1.1 broker to test SimpleMqttClient + HA Discovery
            received_bytes = bytearray()
            broker_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            broker_sock.bind(("127.0.0.1", 0))
            broker_port = broker_sock.getsockname()[1]
            broker_sock.listen(1)

            def _mock_broker() -> None:
                conn, _ = broker_sock.accept()
                try:
                    data = conn.recv(4096)
                    received_bytes.extend(data)
                    # Send MQTT 3.1.1 CONNACK (accepted)
                    conn.sendall(b"\x20\x02\x00\x00")
                    conn.settimeout(2.0)
                    while True:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        received_bytes.extend(chunk)
                        if chunk.endswith(b"\xe0\x00"):
                            break
                finally:
                    conn.close()
                    broker_sock.close()

            t_broker = threading.Thread(target=_mock_broker, daemon=True)
            t_broker.start()
            store.update({"exporters": {"mqtt": {"enabled": True, "host": "127.0.0.1", "port": broker_port}}})
            mqtt_res = publish_homeassistant_mqtt(db, store.get_config(), store.get_secrets(), web_url="http://192.168.50.130:8080")
            t_broker.join(timeout=3.0)
            self.assertTrue(mqtt_res["ok"])
            self.assertGreaterEqual(mqtt_res["published_topics"], 10)
            self.assertIn(b"homeassistant/sensor/smartmeter_portal_", bytes(received_bytes))
            self.assertIn(b"Example Energy Supplier", bytes(received_bytes))

            # Full HTTP server integration test
            log_buf = LiveLogBuffer()
            engine = SyncEngine(store, db, log_buffer=log_buf)
            ctx = AppContext(store, db, engine, log_buf)
            srv = SmartMeterHTTPServer(("127.0.0.1", 0), ctx)
            port = srv.server_address[1]
            t_srv = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
            t_srv.start()
            try:
                base_url = f"http://127.0.0.1:{port}"
                with urllib.request.urlopen(f"{base_url}/healthz", timeout=5) as r:
                    self.assertEqual(r.status, 200)
                    self.assertEqual(json.loads(r.read())["status"], "ok")

                with urllib.request.urlopen(f"{base_url}/metrics", timeout=5) as r:
                    self.assertEqual(r.status, 200)
                    self.assertIn("smartmeter_portal_info", r.read().decode("utf-8"))

                with urllib.request.urlopen(f"{base_url}/api/assets", timeout=5) as r:
                    assets_body = json.loads(r.read())
                    self.assertEqual(assets_body["assets"][0]["assetnumber"], "1002003")

                with urllib.request.urlopen(f"{base_url}/api/consumption/15m", timeout=5) as r:
                    c15 = json.loads(r.read())
                    self.assertEqual(c15["count"], 96)

                with urllib.request.urlopen(f"{base_url}/api/export/consumption.csv", timeout=5) as r:
                    csv_txt = r.read().decode("utf-8")
                    self.assertIn("metering_point;channel_type;", csv_txt)
                    self.assertIn("AT0082100000000000000000000099999", csv_txt)

                with urllib.request.urlopen(f"{base_url}/api/account/ledger", timeout=5) as r:
                    led = json.loads(r.read())
                    self.assertEqual(led["count"], 2)

                with urllib.request.urlopen(f"{base_url}/", timeout=5) as r:
                    html = r.read().decode("utf-8")
                    self.assertIn("Smart Meter Portal", html)
            finally:
                srv.shutdown()
                srv.server_close()


if __name__ == "__main__":
    unittest.main()
