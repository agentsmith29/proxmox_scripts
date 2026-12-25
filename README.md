# proxmox_scripts

Self-contained, `community-scripts.org`-style Proxmox VE 8.x/9.x LXC deployments.

Each project lives in its own subfolder with **one single `setup.sh` entry point** (pinned to immutable 40-character Git commit SHAs — never unpinned `main`), and no credentials, private keys, or secrets are stored in this repository.

---

## Projects

### 1. Cisco AnyConnect VPN Gateway (`anyconnect-gw`)

Unprivileged Debian 12/13 LXC running **OpenConnect** with automated 12-hour TOTP reconnection, a strict **`nftables` kill switch**, **WireGuard bridge mode** (for UDM Pro Policy-Based Routing) & optional **VLAN gateway mode**, and an **HTTPS Web UI** (AES-256-GCM encrypted config, TOTP QR code upload, live 6-digit TOTP preview, scrubbed logs, and `update` support).

- **Docs:** [anyconnect-gw/README.md](anyconnect-gw/README.md)
- **One-Command Setup (Proxmox VE Host Shell):**
  ```bash
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/anyconnect-gw/setup.sh)"
  ```

### 2. Proxmox Dynamic Landing Page (`landing_page`)

Unprivileged Debian 12/13 LXC with zero PyPI dependencies that queries the Proxmox VE API via a least-privilege read-only token, automatically detects running/stopped LXCs and VMs, probes live HTTP/HTTPS web ports & app paths, and serves a dynamic dark/light dashboard & redirect hub directly at **`http(s)://<PVE-HOST>/`** (via lightweight host `systemd-socket-proxyd` forwarding for ports `80` & `443`). Running services have active redirects (`/<service>` and `/go/<service>`), while stopped services are shown as disabled cards and return a `503` offline page.

- **Docs:** [landing_page/README.md](landing_page/README.md)
- **One-Command Setup (Proxmox VE Host Shell):**
  ```bash
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/landing_page/setup.sh)"
  ```

### 3. free@home Matter Bridge (`matterbridge-freeathome`)

Unprivileged Debian 12/13 LXC running a self-hosted **Matter Bridge + Web UI** (`@matter/main`) for **ABB / Busch-Jaeger free@home System Access Point 2.0** via the official Local REST & WebSocket API (`fhapi/v1`). Automatically discovers all rooms, floors, Function IDs, and datapoints with zero hard-coding, supports 1-click per-channel device reassignment (e.g., Light → Outlet/Plug, Pump, Switch, Fan, or Excluded), native Multi-Admin pairing for Apple Home + Home Assistant, live device test controls, and real-time structured SSE logs.

- **Docs:** [matterbridge-freeathome/README.md](matterbridge-freeathome/README.md)
- **One-Command Setup (Proxmox VE Host Shell):**
  ```bash
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/matterbridge-freeathome/setup.sh)"
  ```

### 4. Austrian Smart Meter Portal Archive & Exporters (`smartmeter-portal`)

Unprivileged Debian 12/13 LXC with zero PyPI dependencies that performs strictly read-only syncing of **15-minute smart meter values**, historic consumption/feed-in series, contract & metering-point metadata (*Anlagennummer*, *Vertragsnummer*, *Zählpunkt*, *Stromlieferant*, *Netzbetreiber*, *Tarif*, *Teilzahlung*), and financial account ledger entries from Austrian **WPO (`*.mein-portal.at`)** customer portals. Stores everything in SQLite with AES-256-GCM encrypted credentials and provides a dark/light Web Dashboard with 24h load profile & tariff cost calculator, local JSON REST API + CSV exports, **Home Assistant MQTT Discovery**, **Prometheus `/metrics`**, and **InfluxDB v1/v2 push**.

- **Docs:** [smartmeter-portal/README.md](smartmeter-portal/README.md)
- **One-Command Setup (Proxmox VE Host Shell):**
  ```bash
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/smartmeter-portal/setup.sh)"
  ```

### 5. free@home Solar Blind & Slat Tracker (`sonnenfolger`)

Unprivileged Debian 12/13 LXC that automates **ABB / Busch-Jaeger free@home** blinds and Raffstore slat tilt (*Anstellwinkel*) using 3D solar incidence, arbitrary house polygons drawn on an interactive satellite map, live Open-Meteo + optional GeoSphere Austria TAWES & local weather station fusion, seasonal rules, Test Mode with date/time slider, per-blind update cooldowns, and an interactive **0–24h curve editor**.

- **Docs:** [sonnenfolger/README.md](sonnenfolger/README.md)
- **One-Command Setup (Proxmox VE Host Shell):**
  ```bash
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/sonnenfolger/setup.sh)"
  ```

---

## Repository Structure

```text
proxmox_scripts/
├── README.md                              # Project index & one-command setup links
├── anyconnect-gw/                         # Project 1: Cisco AnyConnect VPN Gateway LXC
│   ├── README.md                          # Detailed setup, UDM Pro WireGuard & split-routing docs
│   ├── setup.sh                           # Single-command Proxmox VE setup entry point
│   ├── ct/anyconnect-gw.sh                # Proxmox VE host provisioning script
│   └── install/anyconnect-gw-install.sh   # Guest LXC installer script
├── landing_page/                          # Project 2: Proxmox Dynamic Landing Page LXC
│   ├── README.md                          # Architecture, Notes directives & CLI docs
│   ├── setup.sh                           # Single-command Proxmox VE setup entry point
│   ├── ct/landing-page.sh                 # Proxmox VE host provisioning script
│   ├── install/landing-page-install.sh    # Self-contained guest LXC installer script
│   ├── app/                               # Python backend & static frontend sources
│   ├── scripts/sync-installer.py          # Syncs app/ into install/landing-page-install.sh
│   └── tests/test_landing_page.py         # Automated unit & integration tests
├── matterbridge-freeathome/               # Project 3: ABB free@home Matter Bridge LXC
│   ├── README.md                          # Architecture, device mapping & deployment docs
│   ├── setup.sh                           # Single-command Proxmox VE setup entry point
│   ├── ct/matterbridge-freeathome.sh      # Proxmox VE host provisioning script (IPv4 + IPv6)
│   ├── install/matterbridge-freeathome-install.sh  # Self-contained guest LXC installer
│   ├── scripts/sync-installer.py          # Syncs app/ into install/matterbridge-freeathome-install.sh
│   └── app/                               # Node.js/TypeScript Matter Bridge, Web UI & tests
├── smartmeter-portal/                     # Project 4: Austrian Smart Meter Portal Archive LXC
│   ├── README.md                          # Portal protocol, exporters & deployment docs
│   ├── setup.sh                           # Single-command Proxmox VE setup entry point
│   ├── ct/smartmeter-portal.sh            # Proxmox VE host provisioning script
│   ├── install/smartmeter-portal-install.sh  # Self-contained guest LXC installer
│   ├── scripts/sync-installer.py          # Syncs app/ into install/smartmeter-portal-install.sh
│   ├── app/                               # Python stdlib backend, RSC client, exporters & Web UI
│   └── tests/test_smartmeter_portal.py    # Automated unit & integration tests
└── sonnenfolger/                          # Project 5: free@home Solar Blind & Slat Tracker LXC
    ├── README.md                          # Solar tracking, map geometry & deployment docs
    ├── setup.sh                           # Single-command Proxmox VE setup entry point
    ├── ct/sonnenfolger.sh                 # Proxmox VE host provisioning script
    ├── install/sonnenfolger-install.sh    # Self-contained guest LXC installer
    ├── scripts/sync-installer.py          # Syncs app/ into install/sonnenfolger-install.sh
    └── app/                               # Node.js/TypeScript solar engine, Web UI & tests
```
