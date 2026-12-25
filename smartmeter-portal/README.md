# Smart Meter Portal (`smartmeter-portal`)

Self-contained, zero-PyPI-dependency unprivileged Proxmox VE LXC (Debian 12/13) that performs **strictly read-only** synchronization of 15-minute smart meter values, historic consumption/feed-in data, contract & metering-point metadata (*Anlagennummer*, *Vertragsnummer*, *Zählpunkt*, *Zählernummer*, *Stromlieferant*, *Netzbetreiber*, *Lastprofil*, *Tarif*, *Abrechnungszeitraum*, *Teilzahlung*), and financial account postings (*Konto / Saldobuchungen*, *Rechnungen*, *Datenfreigabe*, *Nachrichten*) from Austrian **WPO Frontend (`*.mein-portal.at`)** customer portals.

---

## Features

- **Strictly Read-Only WPO (`*.mein-portal.at`) RSC Client:**
  - Dynamically discovers the portal's Next.js `authenticateAction` server action ID from `/bkp/login` JS chunks (auto-recovers on portal deploys).
  - Fetches structured Next.js React Server Components (`RSC: 1` Flight payloads) with plain Python stdlib HTTP — no headless browser or fragile HTML scraping.
  - Supports Austrian Netzbetreiber customer portals running the Next.js WPO Frontend (`https://<provider>-bkp.mein-portal.at/bkp` and compatible `*.mein-portal.at` deployments).
  - Handles Europe/Vienna DST transitions (92 / 96 / 100 quarter-hours per day, including autumn repeated hours), 30-day real-time chunking for full historic backfills, and D+1 12:00 Vienna settling semantics.
- **Persistent SQLite Archive + Interactive Web Dashboard:**
  - Stores all 15-minute intervals, daily rollups, contract/metering-point metadata, account ledger, invoices, EEG/EDL data-sharing consents, and messages in `/var/lib/smartmeter-portal/smartmeter.db` (WAL mode).
  - Self-contained dark/light Web UI (`http://<CT-IP>:8080/`) with 15-min/daily/monthly SVG charts, 24h Weekday vs Weekend hourly load profile, Tariff Cost Estimator vs current *Teilzahlung*, complete *Anlage & Verträge* overview, *Konto* ledger table, and real-time SSE logs.
- **Four Built-In Exporters & Integrations (Zero PyPI Dependencies):**
  1. **Local JSON REST API & CSV Exports** (`/api/assets`, `/api/consumption/15m`, `/api/consumption/daily`, `/api/consumption/monthly`, `/api/analytics/profile`, `/api/account/ledger`, `/api/export/*.csv`).
  2. **Home Assistant Integration** — built-in zero-dependency **MQTT 3.1.1 Discovery** publisher (retained sensors + rich contract attributes per Zählpunkt) plus native `/api/homeassistant/summary` & `/api/homeassistant/statistics` endpoints.
  3. **Prometheus `/metrics`** — native OpenMetrics exposition with `smartmeter_portal_info`, consumption/feed-in totals, latest day, 30d peak kW, *Teilzahlung*, account balance, and sync health.
  4. **InfluxDB v2 & v1 Line-Protocol Push** — writes exact 15-minute nanosecond UTC timestamps (incremental or full historic push).
- **Hardened & Encrypted at Rest:**
  - Portal, MQTT, and InfluxDB credentials are encrypted at rest using **AES-256-GCM** (`/etc/smartmeter-portal/secrets.enc` + `0600` `/etc/smartmeter-portal/master.key`), and automatically scrubbed from all logs & SSE streams.
  - Runs as an unprivileged `smartmeter` user inside an unprivileged Debian LXC (`1` vCPU, `512` MB RAM, `4` GB disk) with a hardened `systemd` unit (`ProtectSystem=strict`, `NoNewPrivileges=true`, `MemoryMax=256M`).

---

## Quick Start (Proxmox VE Host Shell)

Run on your Proxmox VE 8.x/9.x host shell:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/smartmeter-portal/setup.sh)"
```

### Non-Interactive Deployment Example

```bash
bash smartmeter-portal/setup.sh --non-interactive \
  --ctid 130 \
  --ip 192.168.50.130/24 \
  --gateway 192.168.50.1 \
  --web-port 8080 \
  --portal-host https://<provider>-bkp.mein-portal.at
```

After deployment, open **`http://<CT-IP>:8080/`**, navigate to **Integrations & Settings**, enter your portal email & password, click **Test Login**, and run **Sync Now** (first sync automatically runs a chunked 15-minute historic backfill back to your contract start date).

---

## REST API & Export Endpoints

| Endpoint | Description |
|---|---|
| `GET /healthz` | Service & sync health check |
| `GET /metrics` | Prometheus / OpenMetrics scrape endpoint |
| `GET /api/status` | Sync status, progress, DB counts, recent runs |
| `GET /api/assets` | All Anlagen, Zählpunkte, Stromlieferant, Netzbetreiber, tariffs & KPIs |
| `GET /api/assets/<vertrags_id>` | Complete details + ledger, invoices, consents & messages for one contract |
| `GET /api/consumption/15m` | 15-minute intervals (`?metering_point=&from=YYYY-MM-DD&to=YYYY-MM-DD&channel=`) |
| `GET /api/consumption/daily` | Daily totals (`?metering_point=&from=&to=&channel=`) |
| `GET /api/consumption/monthly` | Monthly rollups (`?metering_point=&channel=`) |
| `GET /api/analytics/profile` | 24h weekday/weekend load curve, baseload, peak kW & tariff cost projection |
| `GET /api/account/ledger` | Financial ledger (`?vertrags_id=&year=YYYY`) |
| `GET /api/homeassistant/summary` | Structured summary for Home Assistant REST sensors |
| `GET /api/homeassistant/statistics` | Hourly cumulative kWh series for Home Assistant Energy Dashboard |
| `GET /api/export/consumption.csv` | Download 15-minute intervals as UTF-8 CSV |
| `GET /api/export/daily.csv` | Download daily totals as UTF-8 CSV |
| `GET /api/export/ledger.csv` | Download account postings as UTF-8 CSV |
| `GET /api/logs/stream` | Real-time Server-Sent Events (SSE) log stream |

---

## Maintenance & Development

- **In-container OS update** (preserves `/etc/smartmeter-portal/` and `/var/lib/smartmeter-portal/`):
  ```bash
  pct exec <CTID> -- update
  ```
- **Sync canonical `app/` sources into the self-contained installer:**
  ```bash
  python3 smartmeter-portal/scripts/sync-installer.py
  python3 smartmeter-portal/scripts/sync-installer.py --check
  ```
- **Run automated test suite locally:**
  ```bash
  python3 -m unittest discover -s smartmeter-portal/tests -v
  ```
