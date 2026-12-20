# Cisco AnyConnect VPN Gateway (`anyconnect-gw`)

Single-container, unprivileged Proxmox VE LXC (Debian 12/13) running **OpenConnect** with automated 12-hour TOTP reconnection, a strict **`nftables` kill switch**, and a lightweight **HTTPS configuration Web UI** with AES-256-GCM encrypted credential storage.

Designed to feed a **UniFi Dream Machine Pro (UDM Pro)** over a single Ethernet cable using **WireGuard bridge mode** (default), with **VLAN gateway mode** as an optional selectable egress mode.

---

## Features

- **Unprivileged Debian 12/13 LXC** (`1` vCPU, `512` MB RAM, `2` GB disk, `nesting=1`, `/dev/net/tun` passthrough).
- **Two Egress Modes:**
  - **`wireguard` (default):** Single NIC (`eth0`), kernel `wg0` (`10.66.66.1/24`, UDP `51820`, `MTU = 1280`), ready-to-import `udm-wireguard.conf` (`10.66.66.2/32`), and `dnsmasq` on `10.66.66.1` forwarding exclusively to OpenConnect's corporate DNS servers while connected.
  - **`vlan`:** Adds `eth1` on a user-supplied VLAN tag (`10.0.<VLAN>.1/24`) with `dnsmasq` serving DHCP (`.100–.200`) and corporate DNS.
- **Automated 12-Hour TOTP Reconnection, Modern TLS 1.3 STRAP, Watchdog & Hard Circuit Breakers:**
  - Automatically ensures **OpenConnect `v9.21+`** (compiling from SHA-256-verified upstream source into `/usr/local/sbin/openconnect` and purging temporary build tools when the OS package is `< 9.20`) so Cisco Secure Firewall TLS 1.3 gateways with RFC 9266 `tls-exporter` STRAP channel bindings work natively, paired with a Cisco Secure Client `5.1.10.233` User-Agent / version string for Aggregate Auth v2 compatibility.
  - `anyconnect-vpn.service` decrypts credentials strictly in memory and passes the Base32 TOTP secret to `openconnect --protocol=anyconnect --token-mode=totp` via an anonymous in-memory file descriptor (`memfd`), with zero credentials in `ps` or on disk.
  - Automatic recovery after abrupt process death (`SIGKILL` / hung 12h session): `ExecStopPost` clears upstream DNS immediately (preventing DNS leaks) and restores the `eth0` default route so OpenConnect reconnects cleanly.
  - **Strict 1-Hour / 9-Retry & Auth Circuit Breakers:** Retries follow the exact finite schedule `30s → 60s → 2m → 5m → 10m → 15m → 30m → 45m → 60m` (9 retries max over 1 hour; 20s handshake timeout; 3 consecutive hard auth failures trip immediately). When tripped, the breaker persists `/etc/anyconnect-gw/breaker-halted.json`, stops and disables `anyconnect-watchdog.timer`, and stops `anyconnect-vpn.service` (`RestartPreventExitStatus=42`) — no further retry can fire until you manually click **Connect / Manual Reconnect** in the Web UI.
  - `anyconnect-watchdog.timer` runs every 60s on live sessions only (never interrupts backoff or restarts halted/disconnected services), verifying `tun0` plus a user-configurable internal DNS/ICMP target directly over `tun0`.
- **Strict `nftables` Kill Switch:**
  - Default `drop` on `input` and `forward`.
  - Allows `8443/tcp` (Web UI) and `51820/udp` (WireGuard) strictly on `eth0`; DNS (`53/tcp,udp`) strictly on `wg0` (or `eth1`).
  - Permits forwarding strictly between `wg0` (or `eth1`) and `tun0`; explicitly drops any `wg0 → eth0` leak attempts with an audit counter.
  - Enables `masquerade` on `tun0` and bidirectional TCP MSS clamping (`tcp option maxseg size set rt mtu`).
  - Policy routing table `100` keeps the HTTPS Web UI (`eth0:8443`) and WireGuard outer UDP (`eth0:51820`) reachable across LAN/VLANs even when OpenConnect installs a full-tunnel default route on `tun0`.
- **HTTPS Management Web UI (`https://<CT-IP>:8443`):**
  - Strictly bound to `eth0:8443` with a 397-day RSA 2048 `serverAuth` leaf certificate.
  - Argon2id admin password hashing, `HttpOnly; Secure; SameSite=strict` session cookies, CSRF protection, and login rate limiting.
  - AES-256-GCM encrypted config storage (`/etc/anyconnect-gw/config.enc`, `0600`); saved passwords and TOTP secrets are never echoed back into HTML or API responses.
  - **Upload TOTP QR Code** (file picker, drag-and-drop, or clipboard paste; decoded in RAM with light/dark-mode & `otpauth://` / `otpauth-migration://` support) + **live 6-digit RFC 6238 TOTP code preview** with 30s countdown.
  - Live tunnel status panel (`Connected`, `Connecting`, `Retrying X/9`, `Disconnected`, `HALTED — Circuit Breaker`), **live 1-second session auto-reset & reconnect progress bars** (tracking the server-advertised session expiry countdown, handshake timer, backoff countdown to the next retry, and the 1-hour circuit breaker window), dynamic **Connect / Reconnect / Disconnect** buttons, **Save & Connect/Reconnect**, **Download `udm-wireguard.conf`**, and a scrubbed 50-line `journalctl -u anyconnect-vpn` log tail.
- **Safe In-Place Updates:** Run `update` inside the container to upgrade OS packages, `openconnect`, and Python dependencies without ever modifying `/etc/anyconnect-gw/`.

---

## Quick Start (Proxmox VE Host)

Run the single setup script on your Proxmox VE 8.x/9.x host shell:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/anyconnect-gw/setup.sh)"
```

### Non-Interactive / Automated Provisioning

```bash
curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/anyconnect-gw/setup.sh | bash -s -- \
  --non-interactive \
  --ctid 210 \
  --hostname anyconnect-gw \
  --storage local-lvm \
  --template-storage local \
  --bridge vmbr0 \
  --ip 10.0.0.50/24 \
  --gateway 10.0.0.1 \
  --mode wireguard
```

> **Host Reboot Persistence (WireGuard mode):** Ensure the `wireguard` kernel module loads on Proxmox host boot:
> ```bash
> echo wireguard > /etc/modules-load.d/wireguard.conf
> ```

---

## UDM Pro Setup (WireGuard Bridge Mode)

1. Open `https://<CT-IP>:8443`, sign in with the one-time initial admin password printed at the end of installation, configure your VPN server/credentials/TOTP QR code, click **Save & Reconnect**, and click **Download `udm-wireguard.conf`**.
2. In UniFi Network: **Settings → VPN → VPN Client → Create New → WireGuard** → upload `udm-wireguard.conf` → **Save**.
3. Create a **Policy-Based Route** (**Settings → Routing → Policy-Based Routes**):
   - **Interface/VPN Tunnel:** your new WireGuard client
   - **Kill Switch:** **Checked** (prevents WAN fallback if the tunnel drops)
   - **Source:** Choose specific client devices or client VLANs (e.g., `Default` or a dedicated VPN VLAN)
     - **Important:** Never select `Source: Any` or include the Proxmox management subnet (`10.0.0.0/24`) if your VPN server IP falls inside the routed destination CIDR — otherwise the container's own outer OpenConnect traffic would loop back into WireGuard.
   - **Destination:**
     - **All Traffic (`Any`)** for a dedicated full-tunnel VPN VLAN/device, **or**
     - **IP** (e.g., `198.51.100.0/24` / your corporate CIDR) to split-route *only* corporate IPs over the VPN while keeping all other internet traffic on your normal WAN.

---

## Verification Checklist

- **Kill switch:** Click **Disconnect** in `https://<CT-IP>:8443` → confirm VPN-routed traffic stops (no fallback to ISP WAN) and `pct exec <CTID> -- nft list chain inet filter forward` increments the `iifname "wg0" oifname "eth0" counter drop` counter.
- **MTU (1280 across WireGuard):**
  - Linux: `ping -M do -s 1252 10.66.66.1` (and `ping -M do -s 1252 1.1.1.1` if your corporate firewall allows large ICMP)
  - macOS: `ping -D -s 1252 10.66.66.1`
  - Windows: `ping -f -l 1252 10.66.66.1`
- **12-hour `SIGKILL` auto-reconnect:** Run `pct exec <CTID> -- pkill -9 openconnect` → verify `tun0` drops, `dnsmasq` refuses queries while down, and `anyconnect-vpn.service` automatically reconnects with a fresh TOTP code within ~15–20 seconds.
- **Non-destructive update:** Run `pct exec <CTID> -- update` → packages and Web UI dependencies update while `/etc/anyconnect-gw/` remains completely untouched.

---

## Files

- `setup.sh` — Single-command Proxmox VE entry point (fetches `ct/` and `install/` at pinned commit SHA or runs locally).
- `ct/anyconnect-gw.sh` — Proxmox VE host provisioning script (`whiptail` Default/Advanced wizard, CLI flags, `/dev/net/tun` passthrough, `update_script()`).
- `install/anyconnect-gw-install.sh` — Debian 12/13 guest installer (OpenConnect runner, watchdog, `nftables` kill switch, WireGuard/VLAN networking, `dnsmasq`, FastAPI HTTPS Web UI, `/usr/bin/update`).
