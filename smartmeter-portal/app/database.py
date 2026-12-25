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
