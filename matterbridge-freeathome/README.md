# matterbridge-freeathome

Self-hosted, open-source **Matter Bridge + Web UI** for **ABB / Busch-Jaeger free@home System Access Point 2.0**, packaged as a lightweight unprivileged Debian 12/13 Proxmox VE LXC container.

Replaces ABB's proprietary Matter Bridge Add-on by speaking directly to the **official free@home Local REST + WebSocket API** (`fhapi/v1`) and exposing all discovered devices over native **Multi-Admin Matter** (`@matter/main`) to **Apple Home**, **Home Assistant**, Google Home, and Alexa simultaneously.

---

## Key Features

- **Zero Hard-Coding / Full Auto-Discovery:** Reads the entire SysAP 2.0 configuration (`/fhapi/v1/api/rest/configuration`), floors, rooms, Function IDs (`FID_*`), and Pairing IDs (`PID_*`) dynamically—binding actual `idpXXXX`/`odpXXXX` datapoints automatically regardless of channel index.
- **Per-Channel Device Reassignment:** Any free@home switch actuator (`FID_SWITCH_ACTUATOR`) that free@home treats as a "light switch" can be reassigned with one click in the Web UI to **Outlet / Plug**, **Switch**, **Pump**, **Fan**, **Light**, or **Excluded (Hidden)**—so pumps and outlets never turn off when you say *"Hey Siri, turn off all lights"*.
- **No 64-Device Limit & Extra Sensors:** Exposes lights, dimmers, outlets/switches/pumps, fans, roller shutters/blinds (with optional slat tilt & position inversion), room thermostats, window/door contact sensors, motion/presence detectors, temperature sensors, and brightness (lux) sensors.
- **Native Multi-Admin Matter:** Built on `@matter/main` (`ServerNode` + `AggregatorEndpoint`). Pair to **Apple Home** *and* **Home Assistant** simultaneously via the 1-click **Open Multi-Admin Pairing Window** button, live SVG QR code, and 11-digit manual code.
- **Precise, Structured Live Logging:** Millisecond ISO timestamps, component tags (`freeathome.ws`, `freeathome.rest`, `matter.cmd`, `matter.bridge`, `matter.node`), automatic secret redaction, live SSE log streaming in the Web UI, dynamic log-level switching (`DEBUG`/`INFO`/`WARN`/`ERROR`), and `.jsonl` export.
- **Modern Dark/Light Web UI:** Live test controls (toggles, dimming sliders, blind controls, thermostat setpoints), raw free@home datapoint inspector per channel, room/type filters, SysAP connection tester, and connected Matter fabrics dashboard.

---

## Quick Deployment on Proxmox VE

Run on the Proxmox VE host (interactive wizard or `--non-interactive`):

```bash
bash matterbridge-freeathome/setup.sh
```

Or non-interactive with flags:

```bash
bash matterbridge-freeathome/setup.sh --non-interactive --ip 192.168.50.120/24
```

The Proxmox container is provisioned with `ip6=auto` on `vmbr0` alongside your static IPv4 so **IPv6 & mDNS** for Matter work out of the box.

Once deployed, open the Web UI at `http://<CT-IP>:8080/` and:
1. Open the **SysAP Connection** tab, enter your SysAP 2.0 IP and Local API UUID credentials (*Settings → free@home Settings → Local API*), click **Test Connection**, then **Save & Discover Devices**.
2. Review or reassign any channels on **Devices & Mapping** (e.g., switch pump/plug circuits from `Light` to `Pump` or `Outlet / Plug`).
3. Open **Matter Pairing & Fabrics** to scan the QR code in Apple Home (tap **Add Anyway** on the uncertified accessory prompt), then click **Open Multi-Admin Pairing Window** and paste the 11-digit code into Home Assistant (**Matter Server → Open Web UI → + Commission node → Commission existing device**).

---

## Local Development & Testing

```bash
cd matterbridge-freeathome/app
npm install
npm run build
npm test
npm run dev
```

After editing files in `app/`, sync them into the self-contained LXC installer:

```bash
python3 matterbridge-freeathome/scripts/sync-installer.py
python3 matterbridge-freeathome/scripts/sync-installer.py --check
```

---

## Layout

```text
matterbridge-freeathome/
├── README.md
├── setup.sh                                # Single-command Proxmox VE launcher
├── ct/matterbridge-freeathome.sh           # Proxmox VE LXC host provisioner
├── install/matterbridge-freeathome-install.sh  # Self-contained guest installer
├── scripts/sync-installer.py               # Syncs app/ sources into installer
└── app/
    ├── src/
    │   ├── index.ts                        # Lifecycle orchestrator
    │   ├── config.ts                       # Persistent 0600 config & overrides store
    │   ├── logger.ts                       # Structured redacting logger + ring buffer
    │   ├── freeathome/                     # Local REST + WebSocket client & FID/PID catalog
    │   ├── matter/                         # @matter/main ServerNode, Aggregator & devices
    │   └── web/                            # HTTP/SSE API & static UI server
    ├── public/                             # Dark/light glassmorphic Web UI
    └── tests/bridge.test.ts                # Unit + full E2E integration tests
```
