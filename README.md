# proxmox_scripts

Self-contained, `community-scripts.org`-style Proxmox VE 8.x/9.x LXC deployments launched through **one unified `setup.sh` script**.

All remote downloads performed by `setup.sh` are pinned to immutable 40-character Git commit SHAs (never unpinned `main`), and no credentials, private keys, or secrets are stored in this repository.

---

## Quick Start (One Command on Your Proxmox VE Host)

Run this in the **Proxmox VE Host Shell** to launch the interactive project selector:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/setup.sh)"
```

### Direct / Non-Interactive Execution

You can also target a project directly and forward its CLI flags:

```bash
# List available projects
curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/setup.sh | bash -s -- --list

# Launch a specific project interactively
curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/setup.sh | bash -s -- anyconnect-gw

# Non-interactive automated deployment example
curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/setup.sh | bash -s -- anyconnect-gw \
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

---

## Projects

| Project ID | Name | Description | Docs |
| --- | --- | --- | --- |
| `anyconnect-gw` | **Cisco AnyConnect VPN Gateway** | Unprivileged Debian 12/13 LXC with OpenConnect + automated 12h TOTP reconnect, strict `nftables` kill switch, WireGuard bridge mode (UDM Pro PBR) & optional VLAN gateway mode, HTTPS Web UI (AES-256-GCM config, TOTP QR code upload, live 6-digit TOTP preview, scrubbed logs), and `update` support. | [anyconnect-gw/README.md](anyconnect-gw/README.md) |

---

## Repository Structure

```text
proxmox_scripts/
├── README.md                              # Project catalog & quick-start guide
├── setup.sh                               # Single unified Proxmox VE launcher (pinned commit SHAs)
└── anyconnect-gw/                         # Cisco AnyConnect VPN Gateway LXC
    ├── README.md                          # Detailed setup, UDM Pro WireGuard & split-routing docs
    ├── ct/anyconnect-gw.sh                # Proxmox VE host provisioning script
    └── install/anyconnect-gw-install.sh   # Guest LXC installer script
```
