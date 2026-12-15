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

---

## Repository Structure

```text
proxmox_scripts/
├── README.md                              # Project index & one-command setup links
└── anyconnect-gw/                         # Project 1: Cisco AnyConnect VPN Gateway LXC
    ├── README.md                          # Detailed setup, UDM Pro WireGuard & split-routing docs
    ├── setup.sh                           # Single-command Proxmox VE setup entry point
    ├── ct/anyconnect-gw.sh                # Proxmox VE host provisioning script
    └── install/anyconnect-gw-install.sh   # Guest LXC installer script
```
