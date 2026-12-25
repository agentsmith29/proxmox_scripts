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
