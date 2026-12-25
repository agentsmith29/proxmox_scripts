# Proxmox Dynamic Landing Page (`landing_page`)

Self-contained, zero-PyPI-dependency unprivileged Proxmox VE LXC (Debian 12/13) that automatically discovers all LXC containers and QEMU VMs via the Proxmox VE API, probes their live HTTP/HTTPS web ports and paths, and serves a dynamic dark/light landing page & redirect hub directly at **`http(s)://<PVE-HOST>/`** (e.g., `http://192.168.50.2/` and `https://192.168.50.2/`).

---

## Features

- **Served Directly at `http(s)://<PVE-HOST>/` with Zero Host Bloat:**
  - The application runs inside an isolated unprivileged Debian 12/13 LXC (`1` vCPU, `512` MB RAM, `2` GB disk) as an unprivileged system user (`pvelanding`, `CAP_NET_BIND_SERVICE` only).
  - On the Proxmox host, four lightweight `systemd-socket-proxyd` units (built into Debian's `systemd` — no extra host packages, no `iptables`/`nftables` or `ip_forward` changes) forward ports `80` and `443` transparently to the container.
  - Both `http://<PVE-HOST>/` (instant LAN access with zero certificate prompts) and `https://<PVE-HOST>/` (397-day TLS cert with SANs for the Proxmox host IP, container IP, and hostnames) work simultaneously.
- **Automatic Container & VM Discovery (Least-Privilege API Token):**
  - Provisioning creates a dedicated passwordless `landingpage@pve` API user with a scoped `LandingPageDiscovery` role (`Sys.Audit,VM.Audit,VM.Monitor` by default, or `Sys.Audit,VM.Audit` with `--strict-audit-only`).
  - Automatically resolves IPv4 addresses for:
    - Running LXCs via `/nodes/{node}/lxc/{vmid}/interfaces` (prefers LAN subnet over VPN/WireGuard/Docker interfaces)
    - Running QEMU VMs via QEMU Guest Agent `/agent/network-get-interfaces` (with local ARP MAC-to-IP fallback)
    - Static IPs from `net0..net9` config & Proxmox Notes URLs (even while stopped)
    - Persistent cache (`/var/lib/pve-landing/discovery_cache.json`) so stopped DHCP VMs remember their last-known IP & ports
- **Automatic Live Port, Protocol & Path Probing:**
  - Concurrently scans ~55 common homelab web ports (plus optional `EXTRA_PROBE_PORTS`) on every running guest via `asyncio`.
  - Automatically detects **HTTP vs HTTPS**, extracts live HTML `<title>` and latency, follows app root paths (e.g., Pi-hole `/admin/` when `/` returns `403`), ranks primary web UIs above auxiliary/observer ports (e.g., Home Assistant `:8123` over `:4357`), and exposes additional live ports as secondary clickable chips.
  - Built-in catalog of 55+ homelab / `community-scripts.org` applications provides icons, categories, and expected ports even when a service is stopped.
- **Dynamic Redirects & Disabled Offline State:**
  - Running services appear in **Active Services** with enabled clickable redirects and shortcut URLs:
    - `http(s)://<PVE-HOST>/go/<service>` or `http(s)://<PVE-HOST>/<service>` (by slug, alias, or numeric VMID, e.g., `/pihole`, `/haos`, `/anyconnect-gw`, `/proxmox`, `/105`) → `302 Found` (`Cache-Control: no-store`).
    - Multi-port services also support `/go/<service>/<port>` (e.g., `/go/pihole/443`, `/go/haos/4357`).
  - Stopped / powered-off services appear in **Offline Services** as clearly **disabled, non-clickable cards** (still displaying remembered IP/port and lock status for reference), and hitting their `/go/<service>` redirect returns a branded `503 Service Unavailable` offline page instead of a browser timeout.
- **Zero External Dependencies & Safe Updates:**
  - Pure Python 3.11+ standard library backend (~25 MB RAM) and self-contained vanilla HTML/CSS/JS frontend (works 100% offline on LAN, dark/light theme, live search `/` shortcut, optional per-service overrides & external LAN links).
  - Run `pct exec <CTID> -- update` anytime to update OS packages without touching `/etc/pve-landing/` or `/var/lib/pve-landing/`.

---

## Quick Start (Proxmox VE Host Shell)

Run the single setup entry point on your Proxmox VE 8.x/9.x host shell:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/landing_page/setup.sh)"
```

### Non-Interactive / Automated Provisioning

```bash
curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/landing_page/setup.sh | bash -s -- \
  --non-interactive \
  --ctid 108 \
  --hostname landing-page \
  --storage local-lvm \
  --template-storage local \
  --bridge vmbr0 \
  --ip 192.168.50.10/24 \
  --gateway 192.168.50.1 \
  --pve-host 192.168.50.2
```

### Useful Options

| Flag | Description |
| --- | --- |
| `--no-host-proxy` | Skip forwarding Proxmox host ports `80`/`443` (serve only on the container's own IP). |
| `--remove-host-proxy` | Cleanly disable and remove the Proxmox host `pve-landing-http/https` socket proxy units. |
| `--strict-audit-only` | Grant only `Sys.Audit,VM.Audit` (omits `VM.Monitor`; uses ARP fallback for DHCP VMs). |
| `--read-only` | Disable UI override and custom-link editing endpoints (`403`). |
| `--force-https` | Redirect `http://` requests on port `80` to `https://` (`308`). |
| `--page-title "<TITLE>"` | Customize the dashboard header title (default: `Proxmox Homelab`). |

---

## Optional Proxmox VM/CT Notes Directives

Everything works with zero configuration, but you can also annotate any container or VM directly in its Proxmox **Notes** tab:

```text
landing.port=8080
landing.scheme=https
landing.path=/admin/
landing.name=My Custom App
landing.category=DevOps & Apps
landing.slug=myapp
landing.hidden=true
```

Plain private/LAN URLs in Notes (such as `http://192.168.50.130:9091`) are also detected automatically while `community-scripts.org` badge URLs are ignored.

---

## Runtime Configuration & Maintenance

Inside the container:

- `/etc/pve-landing/pve.env` (`0640`) — Proxmox API host and read-only token credentials.
- `/etc/pve-landing/config.env` (`0644`) — `SCAN_INTERVAL`, `EXTRA_PROBE_PORTS`, `FORCE_HTTPS`, `READ_ONLY`, `PAGE_TITLE`, TLS cert paths.
- `/etc/pve-landing/overrides.json` (`0640`) — Optional UI overrides and external LAN links.
- `/etc/pve-landing/tls.{crt,key}` — TLS certificate & key (replace with your own CA/ACME cert if desired, then `systemctl restart pve-landing.service`).
- `/var/lib/pve-landing/discovery_cache.json` — Last-known IP & endpoints cache for stopped guests.

---

## Files

- `setup.sh` — Single-command Proxmox VE setup entry point (`community-scripts.org` style).
- `ct/landing-page.sh` — Proxmox VE host provisioning script (`whiptail` wizard, CLI flags, API token setup, `systemd-socket-proxyd` port `80`/`443` forwarding, `update_script()`).
- `install/landing-page-install.sh` — Self-contained Debian 12/13 guest installer (embeds `app/` cleanly).
- `app/` — Modular Python backend (`catalog.py`, `discovery.py`, `server.py`) and static frontend (`static/index.html`, `styles.css`, `app.js`).
- `scripts/sync-installer.py` — Synchronizes `app/` deterministically into `install/landing-page-install.sh`.
- `tests/test_landing_page.py` — Automated end-to-end unit & integration test suite.
