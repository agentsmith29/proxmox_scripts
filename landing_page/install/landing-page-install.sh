#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Guest installer for Proxmox VE Dynamic Landing Page LXC (landing-page)

set -euo pipefail

export LC_ALL=C.UTF-8
export LANG=C.UTF-8

CT_IP="${CT_IP:-}"
CT_CIDR="${CT_CIDR:-}"
CT_GATEWAY="${CT_GATEWAY:-}"
CT_HOSTNAME="${CT_HOSTNAME:-$(hostname)}"
SELF_CTID="${SELF_CTID:-}"
PVE_HOST="${PVE_HOST:-192.168.50.2}"
PVE_PORT="${PVE_PORT:-8006}"
PVE_HOSTNAME="${PVE_HOSTNAME:-proxmox}"
PAGE_TITLE="${PAGE_TITLE:-Proxmox Homelab}"
READ_ONLY="${READ_ONLY:-0}"
FORCE_HTTPS="${FORCE_HTTPS:-0}"
PVE_ENV_FILE="${PVE_ENV_FILE:-}"
CT_PROVISIONER="${CT_PROVISIONER:-0}"
UPDATE_APP_ONLY="${UPDATE_APP_ONLY:-0}"

CONFIG_DIR="/etc/pve-landing"
DATA_DIR="/var/lib/pve-landing"
APP_DIR="/opt/pve-landing"
SERVICE_USER="pvelanding"

GN="\033[1;92m"
BL="\033[36m"
YW="\033[33m"
RD="\033[01;31m"
CL="\033[m"

msg_info() { printf " %bℹ%b %s\n" "${BL}" "${CL}" "$1"; }
msg_ok()   { printf " %b✓%b %s\n" "${GN}" "${CL}" "$1"; }
msg_warn() { printf " %b⚠%b %s\n" "${YW}" "${CL}" >&2; }
msg_err()  { printf " %b✗%b %s\n" "${RD}" "${CL}" >&2; }
die()      { msg_err "$1"; exit 1; }

detect_network_defaults() {
  if [[ -z "${CT_CIDR}" ]]; then
    CT_CIDR="$(ip -4 -o addr show dev eth0 scope global 2>/dev/null | awk '{print $4}' | head -n 1 || true)"
  fi
  if [[ -z "${CT_IP}" ]] && [[ -n "${CT_CIDR}" ]]; then
    CT_IP="${CT_CIDR%%/*}"
  fi
  if [[ -z "${CT_GATEWAY}" ]]; then
    CT_GATEWAY="$(ip -4 route show default dev eth0 2>/dev/null | awk '{print $3}' | head -n 1 || true)"
  fi
  [[ -n "${CT_IP}" ]] || die "Unable to determine eth0 IPv4 address."
}

install_packages() {
  msg_info "Installing required Debian packages..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get upgrade -y -qq
  apt-get install -y -qq --no-install-recommends \
    python3 \
    openssl \
    curl \
    iproute2 \
    ca-certificates
  apt-get autoremove -y -qq
  msg_ok "Required packages installed (zero pip dependencies)."
}

ensure_service_user_and_dirs() {
  msg_info "Configuring unprivileged service user and directories..."
  if ! id -u "${SERVICE_USER}" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin --comment "Proxmox Landing Page Service" "${SERVICE_USER}"
  fi

  install -d -m 0750 -o root -g "${SERVICE_USER}" "${CONFIG_DIR}"
  install -d -m 0750 -o "${SERVICE_USER}" -g "${SERVICE_USER}" "${DATA_DIR}"
  install -d -m 0755 -o root -g root "${APP_DIR}" "${APP_DIR}/app" "${APP_DIR}/app/static"
  msg_ok "Directories and '${SERVICE_USER}' user ready."
}

install_configuration_files() {
  if [[ "${UPDATE_APP_ONLY}" == "1" ]]; then
    msg_info "Preserving existing configuration in ${CONFIG_DIR}/..."
    return 0
  fi

  if [[ -n "${PVE_ENV_FILE}" && -f "${PVE_ENV_FILE}" ]]; then
    msg_info "Installing Proxmox API credentials into ${CONFIG_DIR}/pve.env..."
    install -m 0640 -o root -g "${SERVICE_USER}" "${PVE_ENV_FILE}" "${CONFIG_DIR}/pve.env"
    rm -f "${PVE_ENV_FILE}"
    msg_ok "Installed ${CONFIG_DIR}/pve.env (0640 root:${SERVICE_USER})."
  elif [[ ! -f "${CONFIG_DIR}/pve.env" ]]; then
    (
      umask 037
      cat <<EOF >"${CONFIG_DIR}/pve.env"
PVE_HOST="${PVE_HOST}"
PVE_PORT="${PVE_PORT}"
PVE_TOKEN_ID=""
PVE_TOKEN_SECRET=""
SELF_CTID="${SELF_CTID}"
SELF_IP="${CT_IP}"
EOF
    )
    chown root:"${SERVICE_USER}" "${CONFIG_DIR}/pve.env"
    chmod 0640 "${CONFIG_DIR}/pve.env"
    msg_warn "Created template ${CONFIG_DIR}/pve.env without API token; populate PVE_TOKEN_ID and PVE_TOKEN_SECRET."
  fi

  if [[ ! -f "${CONFIG_DIR}/config.env" ]]; then
    cat <<EOF >"${CONFIG_DIR}/config.env"
# Proxmox Landing Page — Optional Runtime Configuration
# Edit values below and run: systemctl restart pve-landing.service
PAGE_TITLE="${PAGE_TITLE}"
HTTP_PORT=80
HTTPS_PORT=443
FORCE_HTTPS=${FORCE_HTTPS}
READ_ONLY=${READ_ONLY}
SCAN_INTERVAL=15
TCP_TIMEOUT=0.55
HTTP_TIMEOUT=1.4
EXTRA_PROBE_PORTS=""
TLS_CERT="${CONFIG_DIR}/tls.crt"
TLS_KEY="${CONFIG_DIR}/tls.key"
CACHE_PATH="${DATA_DIR}/discovery_cache.json"
OVERRIDES_PATH="${CONFIG_DIR}/overrides.json"
LOG_LEVEL="INFO"
EOF
    chown root:"${SERVICE_USER}" "${CONFIG_DIR}/config.env"
    chmod 0644 "${CONFIG_DIR}/config.env"
    msg_ok "Created ${CONFIG_DIR}/config.env."
  fi

  if [[ ! -f "${CONFIG_DIR}/overrides.json" ]]; then
    printf '{\n  "custom_services": [],\n  "overrides": {}\n}\n' >"${CONFIG_DIR}/overrides.json"
    chown "${SERVICE_USER}:${SERVICE_USER}" "${CONFIG_DIR}/overrides.json"
    chmod 0640 "${CONFIG_DIR}/overrides.json"
  fi
}

generate_tls_certificate() {
  if [[ -f "${CONFIG_DIR}/tls.crt" && -f "${CONFIG_DIR}/tls.key" ]]; then
    msg_ok "Preserving existing TLS certificate in ${CONFIG_DIR}/."
    return 0
  fi

  msg_info "Generating self-signed TLS certificate (SAN: ${PVE_HOST}, ${CT_IP}, ${PVE_HOSTNAME})..."
  local san_entries="IP:${PVE_HOST},IP:${CT_IP},IP:127.0.0.1,DNS:localhost"
  if [[ -n "${PVE_HOSTNAME}" && "${PVE_HOSTNAME}" =~ ^[a-zA-Z0-9.-]+$ ]]; then
    san_entries="${san_entries},DNS:${PVE_HOSTNAME}"
  fi
  if [[ -n "${CT_HOSTNAME}" && "${CT_HOSTNAME}" =~ ^[a-zA-Z0-9.-]+$ && "${CT_HOSTNAME}" != "${PVE_HOSTNAME}" ]]; then
    san_entries="${san_entries},DNS:${CT_HOSTNAME}"
  fi

  local tmp_cfg
  tmp_cfg="$(mktemp /tmp/pve-landing-openssl.XXXXXX.cnf)"
  cat <<EOF >"${tmp_cfg}"
[req]
default_bits = 2048
prompt = no
default_md = sha256
distinguished_name = dn
x509_extensions = v3_req

[dn]
CN = ${PVE_HOST}

[v3_req]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = ${san_entries}
EOF

  (
    umask 077
    openssl req -x509 -nodes -newkey rsa:2048 -days 397 \
      -keyout "${CONFIG_DIR}/tls.key" \
      -out "${CONFIG_DIR}/tls.crt" \
      -config "${tmp_cfg}" >/dev/null 2>&1
  )
  rm -f "${tmp_cfg}"
  chown root:"${SERVICE_USER}" "${CONFIG_DIR}/tls.key" "${CONFIG_DIR}/tls.crt"
  chmod 0640 "${CONFIG_DIR}/tls.key"
  chmod 0644 "${CONFIG_DIR}/tls.crt"
  msg_ok "Generated 397-day TLS certificate for https://${PVE_HOST}/ and https://${CT_IP}/."
}

write_application_files() {
  msg_info "Installing Proxmox Landing Page application files into ${APP_DIR}/app..."
  # === BEGIN EMBEDDED APP FILES ===
  cat <<'__PVE_LANDING_EOF___INIT___PY__' >"${APP_DIR}/app/__init__.py"
"""Proxmox VE Dynamic Landing Page application package."""

__version__ = "1.0.0"
__PVE_LANDING_EOF___INIT___PY__
  cat <<'__PVE_LANDING_EOF_CATALOG_PY__' >"${APP_DIR}/app/catalog.py"
"""Known homelab service signatures, port catalog, and categorization helpers."""

from __future__ import annotations

from dataclasses import dataclass
import re
from typing import Iterable


@dataclass(frozen=True)
class ServiceSignature:
    """Signature for identifying a homelab web application."""

    key: str
    display_name: str
    category: str
    icon: str
    accent: str
    patterns: tuple[str, ...]
    default_ports: tuple[int, ...]
    default_scheme: str = "http"
    preferred_paths: tuple[str, ...] = ("/",)
    auxiliary_ports: frozenset[int] = frozenset()
    aliases: tuple[str, ...] = ()


# Comprehensive catalog of popular Proxmox / community-scripts.org homelab services.
SERVICE_SIGNATURES: tuple[ServiceSignature, ...] = (
    ServiceSignature(
        key="proxmox",
        display_name="Proxmox VE",
        category="Infrastructure",
        icon="proxmox",
        accent="#e57000",
        patterns=(r"\bproxmox\b", r"\bpve\b"),
        default_ports=(8006,),
        default_scheme="https",
        aliases=("pve", "proxmox-ve"),
    ),
    ServiceSignature(
        key="pbs",
        display_name="Proxmox Backup Server",
        category="Infrastructure",
        icon="backup",
        accent="#e57000",
        patterns=(r"\bpbs\b", r"proxmox[\s_-]*backup"),
        default_ports=(8007,),
        default_scheme="https",
        aliases=("backup", "proxmox-backup"),
    ),
    ServiceSignature(
        key="haos",
        display_name="Home Assistant",
        category="Smart Home",
        icon="home",
        accent="#18bcf2",
        patterns=(r"\bhaos\b", r"home[\s_-]*assistant", r"\bhass\b", r"\bhassio\b"),
        default_ports=(8123,),
        default_scheme="http",
        auxiliary_ports=frozenset({4357}),
        aliases=("home-assistant", "homeassistant", "hass"),
    ),
    ServiceSignature(
        key="pihole",
        display_name="Pi-hole",
        category="Networking & DNS",
        icon="shield",
        accent="#ef4444",
        patterns=(r"pi[\s_-]*hole",),
        default_ports=(80, 443),
        default_scheme="http",
        preferred_paths=("/admin/", "/"),
        aliases=("pi-hole", "dns"),
    ),
    ServiceSignature(
        key="adguard",
        display_name="AdGuard Home",
        category="Networking & DNS",
        icon="shield",
        accent="#10b981",
        patterns=(r"adguard",),
        default_ports=(3000, 80, 443),
        default_scheme="http",
        aliases=("adguardhome",),
    ),
    ServiceSignature(
        key="anyconnect-gw",
        display_name="AnyConnect VPN Gateway",
        category="Networking & DNS",
        icon="vpn",
        accent="#0ea5e9",
        patterns=(r"anyconnect", r"openconnect"),
        default_ports=(8443,),
        default_scheme="https",
        aliases=("anyconnect", "vpn"),
    ),
    ServiceSignature(
        key="wg-easy",
        display_name="WireGuard Easy",
        category="Networking & DNS",
        icon="vpn",
        accent="#dc2626",
        patterns=(r"wg[\s_-]*easy", r"wireguard"),
        default_ports=(51821, 10086),
        default_scheme="http",
        aliases=("wireguard",),
    ),
    ServiceSignature(
        key="jellyfin",
        display_name="Jellyfin",
        category="Media",
        icon="media",
        accent="#8b5cf6",
        patterns=(r"jellyfin",),
        default_ports=(8096, 8920),
        default_scheme="http",
    ),
    ServiceSignature(
        key="emby",
        display_name="Emby",
        category="Media",
        icon="media",
        accent="#52b54b",
        patterns=(r"\bemby\b",),
        default_ports=(8096, 8920),
        default_scheme="http",
    ),
    ServiceSignature(
        key="plex",
        display_name="Plex",
        category="Media",
        icon="media",
        accent="#e5a00d",
        patterns=(r"\bplex\b",),
        default_ports=(32400,),
        default_scheme="http",
        preferred_paths=("/web/", "/"),
    ),
    ServiceSignature(
        key="transmission",
        display_name="Transmission",
        category="Downloads",
        icon="download",
        accent="#e11d48",
        patterns=(r"transmission",),
        default_ports=(9091,),
        default_scheme="http",
        preferred_paths=("/transmission/web/", "/"),
        aliases=("transmission", "torrent"),
    ),
    ServiceSignature(
        key="qbittorrent",
        display_name="qBittorrent",
        category="Downloads",
        icon="download",
        accent="#3b82f6",
        patterns=(r"qbittorrent", r"\bqbit\b"),
        default_ports=(8080, 8090),
        default_scheme="http",
    ),
    ServiceSignature(
        key="sabnzbd",
        display_name="SABnzbd",
        category="Downloads",
        icon="download",
        accent="#f59e0b",
        patterns=(r"sabnzbd",),
        default_ports=(8080, 7777),
        default_scheme="http",
    ),
    ServiceSignature(
        key="nextcloud",
        display_name="Nextcloud",
        category="Storage & Cloud",
        icon="cloud",
        accent="#0082c9",
        patterns=(r"nextcloud",),
        default_ports=(443, 80, 8080),
        default_scheme="https",
        aliases=("nextcloud", "cloud"),
    ),
    ServiceSignature(
        key="owncloud",
        display_name="ownCloud",
        category="Storage & Cloud",
        icon="cloud",
        accent="#1d4ed8",
        patterns=(r"owncloud",),
        default_ports=(443, 80, 8080),
        default_scheme="https",
    ),
    ServiceSignature(
        key="immich",
        display_name="Immich",
        category="Media",
        icon="photo",
        accent="#6366f1",
        patterns=(r"immich",),
        default_ports=(2283,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="photoprism",
        display_name="PhotoPrism",
        category="Media",
        icon="photo",
        accent="#a855f7",
        patterns=(r"photoprism",),
        default_ports=(2342,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="mafl",
        display_name="Mafl",
        category="Dashboard",
        icon="dashboard",
        accent="#f97316",
        patterns=(r"\bmafl\b",),
        default_ports=(3000,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="homepage",
        display_name="Homepage",
        category="Dashboard",
        icon="dashboard",
        accent="#38bdf8",
        patterns=(r"\bhomepage\b",),
        default_ports=(3000,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="homarr",
        display_name="Homarr",
        category="Dashboard",
        icon="dashboard",
        accent="#fb7185",
        patterns=(r"\bhomarr\b",),
        default_ports=(7575,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="heimdall",
        display_name="Heimdall",
        category="Dashboard",
        icon="dashboard",
        accent="#f43f5e",
        patterns=(r"heimdall",),
        default_ports=(7990, 80, 443),
        default_scheme="http",
    ),
    ServiceSignature(
        key="dashy",
        display_name="Dashy",
        category="Dashboard",
        icon="dashboard",
        accent="#22d3ee",
        patterns=(r"\bdashy\b",),
        default_ports=(4000, 8080, 80),
        default_scheme="http",
    ),
    ServiceSignature(
        key="vaultwarden",
        display_name="Vaultwarden",
        category="Security",
        icon="lock",
        accent="#175ddc",
        patterns=(r"vaultwarden", r"bitwarden"),
        default_ports=(8000, 443, 80),
        default_scheme="https",
    ),
    ServiceSignature(
        key="npm",
        display_name="Nginx Proxy Manager",
        category="Networking & DNS",
        icon="network",
        accent="#f15833",
        patterns=(r"nginx[\s_-]*proxy[\s_-]*manager", r"\bnpm\b"),
        default_ports=(81,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="traefik",
        display_name="Traefik",
        category="Networking & DNS",
        icon="network",
        accent="#24a1c1",
        patterns=(r"traefik",),
        default_ports=(8080, 80),
        default_scheme="http",
    ),
    ServiceSignature(
        key="uptime-kuma",
        display_name="Uptime Kuma",
        category="Monitoring",
        icon="activity",
        accent="#22c55e",
        patterns=(r"uptime[\s_-]*kuma", r"\bkuma\b"),
        default_ports=(3001,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="grafana",
        display_name="Grafana",
        category="Monitoring",
        icon="activity",
        accent="#f97316",
        patterns=(r"grafana",),
        default_ports=(3000,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="prometheus",
        display_name="Prometheus",
        category="Monitoring",
        icon="activity",
        accent="#e6522c",
        patterns=(r"prometheus",),
        default_ports=(9090,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="netdata",
        display_name="Netdata",
        category="Monitoring",
        icon="activity",
        accent="#10b981",
        patterns=(r"netdata",),
        default_ports=(19999,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="portainer",
        display_name="Portainer",
        category="DevOps & Apps",
        icon="container",
        accent="#13bef9",
        patterns=(r"portainer",),
        default_ports=(9443, 9000),
        default_scheme="https",
    ),
    ServiceSignature(
        key="dockge",
        display_name="Dockge",
        category="DevOps & Apps",
        icon="container",
        accent="#34d399",
        patterns=(r"dockge",),
        default_ports=(5001,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="gitea",
        display_name="Gitea",
        category="DevOps & Apps",
        icon="code",
        accent="#609926",
        patterns=(r"gitea",),
        default_ports=(3000,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="forgejo",
        display_name="Forgejo",
        category="DevOps & Apps",
        icon="code",
        accent="#fb923c",
        patterns=(r"forgejo",),
        default_ports=(3000,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="paperless",
        display_name="Paperless-ngx",
        category="Storage & Cloud",
        icon="document",
        accent="#16a34a",
        patterns=(r"paperless",),
        default_ports=(8000,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="syncthing",
        display_name="Syncthing",
        category="Storage & Cloud",
        icon="sync",
        accent="#0891b2",
        patterns=(r"syncthing",),
        default_ports=(8384,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="sonarr",
        display_name="Sonarr",
        category="Media",
        icon="media",
        accent="#38bdf8",
        patterns=(r"sonarr",),
        default_ports=(8989,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="radarr",
        display_name="Radarr",
        category="Media",
        icon="media",
        accent="#facc15",
        patterns=(r"radarr",),
        default_ports=(7878,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="prowlarr",
        display_name="Prowlarr",
        category="Media",
        icon="media",
        accent="#fb923c",
        patterns=(r"prowlarr",),
        default_ports=(9696,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="bazarr",
        display_name="Bazarr",
        category="Media",
        icon="media",
        accent="#a78bfa",
        patterns=(r"bazarr",),
        default_ports=(6767,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="lidarr",
        display_name="Lidarr",
        category="Media",
        icon="media",
        accent="#4ade80",
        patterns=(r"lidarr",),
        default_ports=(8686,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="overseerr",
        display_name="Overseerr",
        category="Media",
        icon="media",
        accent="#818cf8",
        patterns=(r"overseerr", r"jellyseerr"),
        default_ports=(5055,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="frigate",
        display_name="Frigate NVR",
        category="Smart Home",
        icon="camera",
        accent="#3b82f6",
        patterns=(r"frigate",),
        default_ports=(5000, 8971),
        default_scheme="http",
    ),
    ServiceSignature(
        key="nodered",
        display_name="Node-RED",
        category="Smart Home",
        icon="flow",
        accent="#dc2626",
        patterns=(r"node[\s_-]*red",),
        default_ports=(1880,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="zigbee2mqtt",
        display_name="Zigbee2MQTT",
        category="Smart Home",
        icon="home",
        accent="#eab308",
        patterns=(r"zigbee2mqtt", r"\bz2m\b"),
        default_ports=(8080, 9442),
        default_scheme="http",
    ),
    ServiceSignature(
        key="esphome",
        display_name="ESPHome",
        category="Smart Home",
        icon="home",
        accent="#64748b",
        patterns=(r"esphome",),
        default_ports=(6052,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="n8n",
        display_name="n8n",
        category="DevOps & Apps",
        icon="flow",
        accent="#ea4b71",
        patterns=(r"\bn8n\b",),
        default_ports=(5678,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="open-webui",
        display_name="Open WebUI",
        category="DevOps & Apps",
        icon="spark",
        accent="#14b8a6",
        patterns=(r"open[\s_-]*webui", r"ollama"),
        default_ports=(8080, 3000, 11434),
        default_scheme="http",
    ),
    ServiceSignature(
        key="audiobookshelf",
        display_name="Audiobookshelf",
        category="Media",
        icon="media",
        accent="#b45309",
        patterns=(r"audiobookshelf",),
        default_ports=(13378,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="navidrome",
        display_name="Navidrome",
        category="Media",
        icon="media",
        accent="#2563eb",
        patterns=(r"navidrome",),
        default_ports=(4533,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="mealie",
        display_name="Mealie",
        category="DevOps & Apps",
        icon="spark",
        accent="#e58325",
        patterns=(r"mealie",),
        default_ports=(9000, 9925),
        default_scheme="http",
    ),
    ServiceSignature(
        key="stirling-pdf",
        display_name="Stirling-PDF",
        category="DevOps & Apps",
        icon="document",
        accent="#ef4444",
        patterns=(r"stirling",),
        default_ports=(8080,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="unifi",
        display_name="UniFi Network",
        category="Networking & DNS",
        icon="network",
        accent="#006fff",
        patterns=(r"unifi",),
        default_ports=(8443, 443),
        default_scheme="https",
    ),
    ServiceSignature(
        key="omada",
        display_name="Omada Controller",
        category="Networking & DNS",
        icon="network",
        accent="#0d9488",
        patterns=(r"omada",),
        default_ports=(8043, 8088),
        default_scheme="https",
    ),
    ServiceSignature(
        key="truenas",
        display_name="TrueNAS",
        category="Storage & Cloud",
        icon="storage",
        accent="#0095d5",
        patterns=(r"truenas",),
        default_ports=(443, 80),
        default_scheme="https",
    ),
    ServiceSignature(
        key="omv",
        display_name="OpenMediaVault",
        category="Storage & Cloud",
        icon="storage",
        accent="#0284c7",
        patterns=(r"openmediavault", r"\bomv\b"),
        default_ports=(80, 443),
        default_scheme="http",
    ),
    ServiceSignature(
        key="authentik",
        display_name="Authentik",
        category="Security",
        icon="lock",
        accent="#fd4b2d",
        patterns=(r"authentik",),
        default_ports=(9000, 9443),
        default_scheme="http",
    ),
    ServiceSignature(
        key="guacamole",
        display_name="Apache Guacamole",
        category="Infrastructure",
        icon="server",
        accent="#15803d",
        patterns=(r"guacamole",),
        default_ports=(8080,),
        default_scheme="http",
        preferred_paths=("/guacamole/", "/"),
    ),
    ServiceSignature(
        key="memos",
        display_name="Memos",
        category="DevOps & Apps",
        icon="document",
        accent="#0d9488",
        patterns=(r"\bmemos\b",),
        default_ports=(5230,),
        default_scheme="http",
    ),
    ServiceSignature(
        key="bookstack",
        display_name="BookStack",
        category="DevOps & Apps",
        icon="document",
        accent="#0284c7",
        patterns=(r"bookstack",),
        default_ports=(80, 6875),
        default_scheme="http",
    ),
)

# Prioritized common web ports scanned concurrently on every running guest.
COMMON_WEB_PORTS: tuple[int, ...] = (
    80,
    443,
    8080,
    8443,
    3000,
    3001,
    8000,
    8123,
    8096,
    8920,
    9091,
    9000,
    9443,
    9090,
    8006,
    8007,
    81,
    88,
    5000,
    5001,
    5055,
    7575,
    7878,
    8989,
    9696,
    8686,
    6767,
    2283,
    2342,
    8384,
    32400,
    4533,
    5230,
    5678,
    6052,
    6080,
    8081,
    8086,
    8088,
    8112,
    8200,
    8888,
    1880,
    19999,
    13378,
    4000,
    4443,
    5173,
    8043,
    8501,
    8880,
    9117,
    4357,
)

# Ports where HTTPS/TLS should be probed before falling back to plain HTTP.
TLS_FIRST_PORTS: frozenset[int] = frozenset(
    {443, 8443, 9443, 8006, 8007, 8920, 4443, 5001, 6443, 8043, 8971}
)

# Auxiliary/observer ports that should not outrank primary application UIs.
GLOBAL_AUXILIARY_PORTS: frozenset[int] = frozenset({4357, 9100, 9187, 9115})

# Domains found in community-scripts.org boilerplates inside Proxmox Notes.
IGNORED_NOTE_DOMAINS: frozenset[str] = frozenset(
    {
        "helper-scripts.com",
        "www.helper-scripts.com",
        "community-scripts.org",
        "www.community-scripts.org",
        "ko-fi.com",
        "www.ko-fi.com",
        "github.com",
        "www.github.com",
        "raw.githubusercontent.com",
        "img.shields.io",
        "shields.io",
        "proxmox.com",
        "www.proxmox.com",
        "discord.gg",
    }
)


def match_signature(*texts: str | None) -> ServiceSignature | None:
    """Match the first known homelab service signature against candidate metadata texts."""
    combined = " ".join(t for t in texts if t).lower()
    if not combined.strip():
        return None
    for sig in SERVICE_SIGNATURES:
        for pattern in sig.patterns:
            if re.search(pattern, combined, re.IGNORECASE):
                return sig
    return None


def infer_category_from_tags(tags: Iterable[str], guest_type: str) -> str:
    """Fallback category inference from Proxmox tags or guest type."""
    lowered = {t.strip().lower() for t in tags if t and t.strip()}
    if lowered & {"media", "plex", "jellyfin", "emby", "arr"}:
        return "Media"
    if lowered & {"vpn", "network", "dns", "adblock", "wireguard", "proxy"}:
        return "Networking & DNS"
    if lowered & {"smarthome", "iot", "home", "haos", "automation"}:
        return "Smart Home"
    if lowered & {"dashboard", "landing"}:
        return "Dashboard"
    if lowered & {"download", "downloads", "torrent"}:
        return "Downloads"
    if lowered & {"cloud", "storage", "nas", "backup"}:
        return "Storage & Cloud"
    if lowered & {"monitor", "monitoring", "metrics", "logging"}:
        return "Monitoring"
    if lowered & {"security", "auth", "vault"}:
        return "Security"
    return "Virtual Machine" if guest_type == "qemu" else "Container"


def slugify(value: str) -> str:
    """Normalize a string into a safe lowercase URL slug."""
    cleaned = re.sub(r"[^a-z0-9]+", "-", (value or "").strip().lower()).strip("-")
    return cleaned or "service"
__PVE_LANDING_EOF_CATALOG_PY__
  cat <<'__PVE_LANDING_EOF_DISCOVERY_PY__' >"${APP_DIR}/app/discovery.py"
"""Async Proxmox VE inventory discovery and concurrent HTTP/HTTPS service prober."""

from __future__ import annotations

import asyncio
from dataclasses import dataclass, field
from html import unescape as html_unescape
import ipaddress
import json
import logging
import os
from pathlib import Path
import re
import ssl
import threading
import time
from typing import Any, Callable
from urllib.error import HTTPError, URLError
from urllib.parse import unquote, urljoin, urlparse
from urllib.request import Request, urlopen

from .catalog import (
    COMMON_WEB_PORTS,
    GLOBAL_AUXILIARY_PORTS,
    IGNORED_NOTE_DOMAINS,
    TLS_FIRST_PORTS,
    ServiceSignature,
    infer_category_from_tags,
    match_signature,
    slugify,
)

LOGGER = logging.getLogger("pve_landing.discovery")

IGNORED_IFACE_PREFIXES = (
    "lo",
    "docker",
    "hassio",
    "br-",
    "veth",
    "virbr",
    "wg",
    "tun",
    "tap",
    "tailscale",
    "zt",
    "cni",
    "flannel",
    "cilium",
    "kube",
    "podman",
)

URL_RE = re.compile(r"https?://[^\s<>'\"`)\]]+", re.IGNORECASE)
TITLE_RE = re.compile(r"<title[^>]*>(.*?)</title>", re.IGNORECASE | re.DOTALL)
HEADING_RE = re.compile(r"<h[1-3][^>]*>(.*?)</h[1-3]>|^#{1,3}\s+(.+)$", re.IGNORECASE | re.MULTILINE)
NOTE_DIRECTIVE_RE = re.compile(
    r"landing\.(url|port|scheme|path|name|category|icon|hidden|slug)\s*[:=]\s*([^\s#<>'\"]+[^\n<>'\"]*)",
    re.IGNORECASE,
)
MAC_RE = re.compile(r"([0-9a-fA-F]{2}(?::[0-9a-fA-F]{2}){5})")
NET_IP_RE = re.compile(r"(?:^|,)ip=(\d{1,3}(?:\.\d{1,3}){3})(?:/\d+)?(?:,|$)")
VALID_SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")


def _parse_bool(value: str | None, default: bool = False) -> bool:
    if value is None:
        return default
    return value.strip().lower() in {"1", "true", "yes", "on"}


def _parse_int(value: str | None, default: int, minimum: int, maximum: int) -> int:
    if value is None or not str(value).strip():
        return default
    try:
        parsed = int(str(value).strip())
    except ValueError:
        return default
    return max(minimum, min(maximum, parsed))


def _parse_float(value: str | None, default: float, minimum: float, maximum: float) -> float:
    if value is None or not str(value).strip():
        return default
    try:
        parsed = float(str(value).strip())
    except ValueError:
        return default
    return max(minimum, min(maximum, parsed))


def _parse_port_list(value: str | None) -> tuple[int, ...]:
    if not value:
        return ()
    ports: list[int] = []
    for raw in value.split(","):
        raw = raw.strip()
        if not raw:
            continue
        try:
            port = int(raw)
            if 1 <= port <= 65535 and port not in ports:
                ports.append(port)
        except ValueError:
            continue
    return tuple(ports)


def _strip_html(text: str) -> str:
    return re.sub(r"\s+", " ", html_unescape(re.sub(r"<[^>]+>", " ", text))).strip()


def _format_url(scheme: str, host: str, port: int, path: str = "/") -> str:
    scheme = "https" if scheme.lower() == "https" else "http"
    clean_path = path if path.startswith("/") else f"/{path}"
    if (scheme == "http" and port == 80) or (scheme == "https" and port == 443):
        return f"{scheme}://{host}{clean_path}"
    return f"{scheme}://{host}:{port}{clean_path}"


def is_safe_http_url(url: str) -> bool:
    """Validate that a URL is a well-formed http/https URL without control chars."""
    if not url or len(url) > 512 or any(ord(c) < 32 for c in url):
        return False
    try:
        parsed = urlparse(url)
    except ValueError:
        return False
    return parsed.scheme in {"http", "https"} and bool(parsed.hostname)


def _is_private_or_local_host(host: str) -> bool:
    lowered = host.strip().lower().rstrip(".")
    if not lowered or lowered in IGNORED_NOTE_DOMAINS:
        return False
    try:
        addr = ipaddress.ip_address(lowered)
        return addr.is_private or addr.is_link_local or addr.is_loopback
    except ValueError:
        pass
    if "." not in lowered:
        return True
    return lowered.endswith((".local", ".lan", ".home", ".internal", ".arpa", ".localdomain"))


@dataclass
class LandingConfig:
    """Runtime configuration for the discovery engine and HTTP server."""

    pve_host: str = "192.168.50.2"
    pve_port: int = 8006
    pve_token_id: str = ""
    pve_token_secret: str = ""
    pve_verify_tls: bool = False
    pve_ca_file: str = ""
    self_ctid: int | None = None
    self_ip: str = ""
    http_port: int = 80
    https_port: int = 443
    tls_cert: str = "/etc/pve-landing/tls.crt"
    tls_key: str = "/etc/pve-landing/tls.key"
    force_https: bool = False
    read_only: bool = False
    scan_interval: float = 15.0
    tcp_timeout: float = 0.55
    http_timeout: float = 1.4
    extra_probe_ports: tuple[int, ...] = ()
    cache_path: Path = Path("/var/lib/pve-landing/discovery_cache.json")
    overrides_path: Path = Path("/etc/pve-landing/overrides.json")
    arp_table_path: Path = Path("/proc/net/arp")
    page_title: str = "Proxmox Homelab"

    @classmethod
    def from_env(cls, env: dict[str, str] | None = None) -> "LandingConfig":
        src = os.environ if env is None else env
        self_ctid_raw = src.get("SELF_CTID", "").strip()
        self_ctid = int(self_ctid_raw) if self_ctid_raw.isdigit() else None
        return cls(
            pve_host=src.get("PVE_HOST", "192.168.50.2").strip() or "192.168.50.2",
            pve_port=_parse_int(src.get("PVE_PORT"), 8006, 1, 65535),
            pve_token_id=src.get("PVE_TOKEN_ID", "").strip(),
            pve_token_secret=src.get("PVE_TOKEN_SECRET", "").strip(),
            pve_verify_tls=_parse_bool(src.get("PVE_VERIFY_TLS"), False),
            pve_ca_file=src.get("PVE_CA_FILE", "").strip(),
            self_ctid=self_ctid,
            self_ip=src.get("SELF_IP", "").strip(),
            http_port=_parse_int(src.get("HTTP_PORT"), 80, 0, 65535),
            https_port=_parse_int(src.get("HTTPS_PORT"), 443, 0, 65535),
            tls_cert=src.get("TLS_CERT", "/etc/pve-landing/tls.crt").strip(),
            tls_key=src.get("TLS_KEY", "/etc/pve-landing/tls.key").strip(),
            force_https=_parse_bool(src.get("FORCE_HTTPS"), False),
            read_only=_parse_bool(src.get("READ_ONLY"), False),
            scan_interval=_parse_float(src.get("SCAN_INTERVAL"), 15.0, 5.0, 300.0),
            tcp_timeout=_parse_float(src.get("TCP_TIMEOUT"), 0.55, 0.15, 5.0),
            http_timeout=_parse_float(src.get("HTTP_TIMEOUT"), 1.4, 0.3, 10.0),
            extra_probe_ports=_parse_port_list(src.get("EXTRA_PROBE_PORTS")),
            cache_path=Path(src.get("CACHE_PATH", "/var/lib/pve-landing/discovery_cache.json")),
            overrides_path=Path(src.get("OVERRIDES_PATH", "/etc/pve-landing/overrides.json")),
            arp_table_path=Path(src.get("ARP_TABLE_PATH", "/proc/net/arp")),
            page_title=src.get("PAGE_TITLE", "Proxmox Homelab").strip() or "Proxmox Homelab",
        )


def parse_proxmox_notes(description: str | None) -> dict[str, Any]:
    """Extract landing.* directives, private URLs, and heading hint from Proxmox Notes."""
    result: dict[str, Any] = {
        "directives": {},
        "note_url": None,
        "heading": None,
    }
    if not description:
        return result

    text = description
    if "%3A//" in text or "%3a//" in text:
        text = unquote(text)

    for match in NOTE_DIRECTIVE_RE.finditer(text):
        key = match.group(1).lower().strip()
        val = match.group(2).strip().rstrip(".,;)")
        if key == "hidden":
            result["directives"][key] = _parse_bool(val, False)
        elif key == "port":
            if val.isdigit() and 1 <= int(val) <= 65535:
                result["directives"][key] = int(val)
        elif key == "scheme":
            if val.lower() in {"http", "https"}:
                result["directives"][key] = val.lower()
        elif key == "url":
            if is_safe_http_url(val):
                result["directives"][key] = val
        elif key == "path":
            result["directives"][key] = val if val.startswith("/") else f"/{val}"
        elif key == "slug":
            s = slugify(val)
            if VALID_SLUG_RE.match(s):
                result["directives"][key] = s
        else:
            result["directives"][key] = val[:80]

    for match in HEADING_RE.finditer(text):
        raw_heading = match.group(1) or match.group(2) or ""
        cleaned = _strip_html(raw_heading)
        if cleaned:
            result["heading"] = cleaned[:80]
            break

    # Extract explicit local/private URLs in Notes (e.g., http://192.168.50.130:9091),
    # ignoring community-scripts boilerplate links.
    for match in URL_RE.finditer(text):
        candidate = match.group(0).rstrip(".,;)'\"")
        if not is_safe_http_url(candidate):
            continue
        parsed = urlparse(candidate)
        host = parsed.hostname or ""
        if _is_private_or_local_host(host):
            result["note_url"] = candidate
            break

    return result


def parse_net_config(config: dict[str, Any]) -> tuple[str | None, list[str]]:
    """Extract first static LAN IPv4 and all MAC addresses from net0..net9 config keys."""
    static_ip: str | None = None
    macs: list[str] = []
    for key in sorted(config.keys()):
        if not re.match(r"^net\d+$", key):
            continue
        val = str(config.get(key, ""))
        if not val:
            continue
        if static_ip is None:
            m_ip = NET_IP_RE.search(val)
            if m_ip:
                candidate = m_ip.group(1)
                try:
                    addr = ipaddress.ip_address(candidate)
                    if not addr.is_loopback and not addr.is_link_local:
                        static_ip = candidate
                except ValueError:
                    pass
        for m_mac in MAC_RE.finditer(val):
            mac = m_mac.group(1).lower()
            if mac != "00:00:00:00:00:00" and mac not in macs:
                macs.append(mac)
    return static_ip, macs


def read_arp_table(arp_path: Path) -> dict[str, str]:
    """Read /proc/net/arp and return lowercase MAC -> IPv4 mapping."""
    mapping: dict[str, str] = {}
    try:
        lines = arp_path.read_text(encoding="utf-8", errors="ignore").splitlines()
    except OSError:
        return mapping
    for line in lines[1:]:
        parts = line.split()
        if len(parts) < 4:
            continue
        ip_str, _hw_type, flags, mac = parts[0], parts[1], parts[2], parts[3].lower()
        if flags == "0x0" or mac == "00:00:00:00:00:00":
            continue
        try:
            addr = ipaddress.ip_address(ip_str)
            if addr.version == 4 and not addr.is_loopback and not addr.is_link_local:
                mapping[mac] = ip_str
        except ValueError:
            continue
    return mapping


def select_best_ipv4(interfaces: list[dict[str, Any]], preferred_host: str) -> str | None:
    """Pick the primary LAN IPv4 address from Proxmox LXC or QEMU Guest Agent interfaces."""
    preferred_net24 = None
    preferred_net16 = None
    try:
        host_ip = ipaddress.ip_address(preferred_host)
        if host_ip.version == 4:
            preferred_net24 = ipaddress.ip_network(f"{host_ip}/24", strict=False)
            preferred_net16 = ipaddress.ip_network(f"{host_ip}/16", strict=False)
    except ValueError:
        pass

    candidates: list[tuple[int, str]] = []
    for iface in interfaces:
        if not isinstance(iface, dict):
            continue
        name = str(iface.get("name", "")).strip().lower()
        if any(name == p or name.startswith(p) for p in IGNORED_IFACE_PREFIXES):
            continue

        raw_ips: list[str] = []
        inet = iface.get("inet")
        if isinstance(inet, str) and inet:
            raw_ips.append(inet.split("/")[0])
        for entry in iface.get("ip-addresses") or []:
            if not isinstance(entry, dict):
                continue
            addr_type = str(entry.get("ip-address-type", "")).lower()
            if addr_type in {"ipv4", "inet"} and entry.get("ip-address"):
                raw_ips.append(str(entry["ip-address"]).split("/")[0])

        for ip_str in raw_ips:
            try:
                addr = ipaddress.ip_address(ip_str)
            except ValueError:
                continue
            if addr.version != 4 or addr.is_loopback or addr.is_link_local or addr.is_multicast:
                continue
            score = 0
            if preferred_net24 and addr in preferred_net24:
                score += 100
            elif preferred_net16 and addr in preferred_net16:
                score += 50
            if name.startswith(("eth", "enp", "ens", "eno", "en0")):
                score += 20
            if addr.is_private:
                score += 10
            candidates.append((score, ip_str))

    if not candidates:
        return None
    candidates.sort(key=lambda item: item[0], reverse=True)
    return candidates[0][1]


@dataclass
class DiscoveredEndpoint:
    """A verified (or expected) HTTP/HTTPS web endpoint on a host."""

    scheme: str
    host: str
    port: int
    path: str = "/"
    status_code: int | None = None
    title: str | None = None
    server_header: str | None = None
    latency_ms: int | None = None
    live: bool = False
    redirects_to_https: bool = False
    source: str = "probe"

    @property
    def url(self) -> str:
        return _format_url(self.scheme, self.host, self.port, self.path)

    def to_dict(self) -> dict[str, Any]:
        return {
            "scheme": self.scheme,
            "host": self.host,
            "port": self.port,
            "path": self.path,
            "url": self.url,
            "status_code": self.status_code,
            "title": self.title,
            "server": self.server_header,
            "latency_ms": self.latency_ms,
            "live": self.live,
            "source": self.source,
        }


def _make_unverified_ssl_context() -> ssl.SSLContext:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


async def _tcp_port_open(host: str, port: int, timeout: float) -> bool:
    try:
        reader, writer = await asyncio.wait_for(asyncio.open_connection(host, port), timeout=timeout)
    except (OSError, asyncio.TimeoutError):
        return False
    writer.close()
    try:
        await asyncio.wait_for(writer.wait_closed(), timeout=0.2)
    except (OSError, asyncio.TimeoutError):
        pass
    return True


async def _raw_http_get(
    host: str,
    port: int,
    path: str,
    use_tls: bool,
    timeout: float,
) -> dict[str, Any] | None:
    """Perform a lightweight, single-shot HTTP/1.1 GET probe over TCP or TLS."""
    ssl_ctx = _make_unverified_ssl_context() if use_tls else None
    host_header = host if (not use_tls and port == 80) or (use_tls and port == 443) else f"{host}:{port}"
    clean_path = path if path.startswith("/") else f"/{path}"
    req_bytes = (
        f"GET {clean_path} HTTP/1.1\r\n"
        f"Host: {host_header}\r\n"
        f"User-Agent: PVE-Landing-Probe/1.0\r\n"
        f"Accept: text/html,application/xhtml+xml,*/*;q=0.8\r\n"
        f"Accept-Encoding: identity\r\n"
        f"Connection: close\r\n\r\n"
    ).encode("ascii", errors="ignore")

    started = time.perf_counter()
    try:
        reader, writer = await asyncio.wait_for(
            asyncio.open_connection(
                host,
                port,
                ssl=ssl_ctx,
                server_hostname=host if use_tls else None,
            ),
            timeout=timeout,
        )
    except (OSError, ssl.SSLError, asyncio.TimeoutError):
        return None

    chunks: list[bytes] = []
    total = 0
    max_bytes = 20480
    try:
        writer.write(req_bytes)
        await asyncio.wait_for(writer.drain(), timeout=timeout)
        while total < max_bytes:
            try:
                chunk = await asyncio.wait_for(reader.read(4096), timeout=min(timeout, 0.8))
            except asyncio.TimeoutError:
                break
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
            # Stop early once we have headers + a closing </title> tag.
            joined_so_far = b"".join(chunks)
            if b"\r\n\r\n" in joined_so_far and b"</title>" in joined_so_far.lower():
                break
    except (OSError, ssl.SSLError, asyncio.TimeoutError):
        pass
    finally:
        writer.close()
        try:
            await asyncio.wait_for(writer.wait_closed(), timeout=0.2)
        except (OSError, asyncio.TimeoutError):
            pass

    elapsed_ms = max(1, int((time.perf_counter() - started) * 1000))
    raw = b"".join(chunks)
    if not raw:
        return None

    sep = b"\r\n\r\n" if b"\r\n\r\n" in raw else b"\n\n"
    if sep in raw:
        head_bytes, body_bytes = raw.split(sep, 1)
    else:
        head_bytes, body_bytes = raw, b""

    head_text = head_bytes.decode("iso-8859-1", errors="replace")
    lines = head_text.splitlines()
    if not lines:
        return None

    status_match = re.match(r"^HTTP/\d(?:\.\d)?\s+(\d{3})\b", lines[0].strip())
    if not status_match:
        return None
    status_code = int(status_match.group(1))

    headers: dict[str, str] = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()

    body_text = body_bytes.decode("utf-8", errors="replace")
    title = None
    title_match = TITLE_RE.search(body_text)
    if title_match:
        cleaned_title = re.sub(r"\s+", " ", html_unescape(title_match.group(1))).strip()
        if cleaned_title:
            title = cleaned_title[:120]

    return {
        "status_code": status_code,
        "headers": headers,
        "title": title,
        "body_snippet": body_text[:1024],
        "latency_ms": elapsed_ms,
    }


def _looks_like_plain_http_on_https_port(resp: dict[str, Any]) -> bool:
    if resp["status_code"] != 400:
        return False
    combined = (resp.get("title") or "") + " " + (resp.get("body_snippet") or "")
    lowered = combined.lower()
    return any(
        hint in lowered
        for hint in (
            "plain http request was sent to https port",
            "speaking plain http to an ssl-enabled server",
            "client sent an http request to an https server",
            "bad request",
            "https",
            "ssl",
        )
    )


async def probe_single_port(
    host: str,
    port: int,
    timeout: float,
    preferred_paths: tuple[str, ...] = ("/",),
    preferred_scheme: str | None = None,
) -> DiscoveredEndpoint | None:
    """Probe an already-open TCP port to determine scheme (http/https), path, title, and latency."""
    if preferred_scheme in {"http", "https"}:
        schemes = (preferred_scheme, "http" if preferred_scheme == "https" else "https")
    elif port in TLS_FIRST_PORTS:
        schemes = ("https", "http")
    else:
        schemes = ("http", "https")

    candidate_paths: list[str] = []
    for p in preferred_paths:
        norm = p if p.startswith("/") else f"/{p}"
        if norm not in candidate_paths:
            candidate_paths.append(norm)
    if "/" not in candidate_paths:
        candidate_paths.append("/")

    chosen_scheme = None
    chosen_path = candidate_paths[0]
    chosen_resp: dict[str, Any] | None = None

    for scheme in schemes:
        use_tls = scheme == "https"
        resp = await _raw_http_get(host, port, candidate_paths[0], use_tls=use_tls, timeout=timeout)
        if resp is None:
            continue
        if not use_tls and _looks_like_plain_http_on_https_port(resp):
            continue
        chosen_scheme = scheme
        chosen_resp = resp
        chosen_path = candidate_paths[0]
        break

    if chosen_scheme is None or chosen_resp is None:
        return None

    use_tls = chosen_scheme == "https"

    # If the first path returned 403/404, try remaining preferred paths + /admin/ (e.g., Pi-hole!).
    if chosen_resp["status_code"] in {403, 404}:
        fallback_paths = [p for p in candidate_paths[1:]]
        if "/admin/" not in fallback_paths and chosen_path != "/admin/":
            fallback_paths.append("/admin/")
        for alt_path in fallback_paths:
            alt_resp = await _raw_http_get(host, port, alt_path, use_tls=use_tls, timeout=timeout)
            if alt_resp and alt_resp["status_code"] in {200, 204, 301, 302, 303, 307, 308, 401}:
                chosen_path = alt_path
                chosen_resp = alt_resp
                break

    # Follow one same-host redirect to inspect the real page title and detect HTTP->HTTPS upgrades.
    redirects_to_https = False
    location = chosen_resp["headers"].get("location", "")
    if chosen_resp["status_code"] in {301, 302, 303, 307, 308} and location:
        resolved = urljoin(_format_url(chosen_scheme, host, port, chosen_path), location)
        parsed_loc = urlparse(resolved)
        if chosen_scheme == "http" and parsed_loc.scheme == "https" and (parsed_loc.hostname == host):
            redirects_to_https = True
        elif (
            parsed_loc.scheme == chosen_scheme
            and parsed_loc.hostname == host
            and (parsed_loc.port or (443 if use_tls else 80)) == port
            and parsed_loc.path
            and parsed_loc.path != chosen_path
        ):
            follow_resp = await _raw_http_get(host, port, parsed_loc.path, use_tls=use_tls, timeout=timeout)
            if follow_resp:
                if follow_resp.get("title"):
                    chosen_resp["title"] = follow_resp["title"]
                elif chosen_resp.get("title") and "moved" in chosen_resp["title"].lower():
                    chosen_resp["title"] = None
            # If '/' cleanly redirects to an app root path, surface that cleaner target path.
            if chosen_path == "/" and parsed_loc.path in {"/admin/", "/admin", "/web/", "/transmission/web/"}:
                chosen_path = parsed_loc.path if parsed_loc.path.endswith("/") else f"{parsed_loc.path}/"

    return DiscoveredEndpoint(
        scheme=chosen_scheme,
        host=host,
        port=port,
        path=chosen_path,
        status_code=chosen_resp["status_code"],
        title=chosen_resp.get("title"),
        server_header=chosen_resp["headers"].get("server"),
        latency_ms=chosen_resp["latency_ms"],
        live=True,
        redirects_to_https=redirects_to_https,
        source="probe",
    )


def rank_endpoints(
    endpoints: list[DiscoveredEndpoint],
    signature: ServiceSignature | None,
    preferred_port: int | None = None,
) -> list[DiscoveredEndpoint]:
    """Sort discovered live endpoints so the primary web application UI is first."""
    if not endpoints:
        return []

    http80_upgrades = any(ep.port == 80 and ep.scheme == "http" and ep.redirects_to_https for ep in endpoints)
    aux_ports = set(GLOBAL_AUXILIARY_PORTS)
    sig_ports: list[int] = []
    if signature:
        aux_ports.update(signature.auxiliary_ports)
        sig_ports = list(signature.default_ports)

    def _score(ep: DiscoveredEndpoint) -> tuple[int, int, int]:
        score = 0
        if preferred_port is not None and ep.port == preferred_port:
            score += 500
        if ep.port in sig_ports:
            score += 250 - sig_ports.index(ep.port) * 20
        if ep.port in aux_ports:
            score -= 200
        if ep.status_code in {200, 301, 302, 307, 308, 401}:
            score += 40
        elif ep.status_code in {403, 404}:
            score -= 30
        if ep.title:
            score += 25
        # Prefer HTTPS when HTTP:80 explicitly redirects to HTTPS; otherwise prefer HTTP:80 on LAN
        # to avoid unnecessary self-signed cert warnings when both 80 and 443 serve identical UI.
        if http80_upgrades and ep.scheme == "https" and ep.port == 443:
            score += 60
        elif not http80_upgrades and ep.scheme == "http" and ep.port == 80:
            score += 25
        if signature and ep.scheme == signature.default_scheme:
            score += 10
        return (score, -(ep.latency_ms or 9999), -ep.port)

    return sorted(endpoints, key=_score, reverse=True)


async def probe_host_endpoints(
    host: str,
    candidate_ports: list[int],
    tcp_timeout: float,
    http_timeout: float,
    signature: ServiceSignature | None = None,
    preferred_port: int | None = None,
    preferred_scheme: str | None = None,
    preferred_paths: tuple[str, ...] = ("/",),
) -> list[DiscoveredEndpoint]:
    """Scan candidate ports on a running host concurrently and verify HTTP/HTTPS endpoints."""
    unique_ports: list[int] = []
    for port in candidate_ports:
        if 1 <= port <= 65535 and port not in unique_ports:
            unique_ports.append(port)

    tcp_sem = asyncio.Semaphore(48)

    async def _check_tcp(port: int) -> int | None:
        async with tcp_sem:
            return port if await _tcp_port_open(host, port, tcp_timeout) else None

    open_results = await asyncio.gather(*(_check_tcp(p) for p in unique_ports))
    open_ports = [p for p in open_results if p is not None]
    if not open_ports:
        return []

    http_sem = asyncio.Semaphore(12)

    async def _probe_http(port: int) -> DiscoveredEndpoint | None:
        async with http_sem:
            scheme_hint = preferred_scheme if port == preferred_port else None
            return await probe_single_port(
                host=host,
                port=port,
                timeout=http_timeout,
                preferred_paths=preferred_paths,
                preferred_scheme=scheme_hint,
            )

    probed = await asyncio.gather(*(_probe_http(p) for p in open_ports))
    live_endpoints = [ep for ep in probed if ep is not None]
    return rank_endpoints(live_endpoints, signature=signature, preferred_port=preferred_port)


class ProxmoxAPIClient:
    """Minimal read-only async client for the Proxmox VE REST API."""

    def __init__(
        self,
        config: LandingConfig,
        fetcher: Callable[[str], Any] | None = None,
    ) -> None:
        self.config = config
        self._fetcher = fetcher
        self._base_url = f"https://{config.pve_host}:{config.pve_port}/api2/json"
        if config.pve_verify_tls:
            self._ssl_ctx = ssl.create_default_context(
                cafile=config.pve_ca_file if config.pve_ca_file else None
            )
        else:
            self._ssl_ctx = _make_unverified_ssl_context()

    def _sync_get(self, path: str) -> Any:
        if self._fetcher is not None:
            return self._fetcher(path)
        if not self.config.pve_token_id or not self.config.pve_token_secret:
            raise RuntimeError("PVE_TOKEN_ID and PVE_TOKEN_SECRET are not configured.")

        url = f"{self._base_url}{path}"
        req = Request(
            url,
            headers={
                "Authorization": f"PVEAPIToken={self.config.pve_token_id}={self.config.pve_token_secret}",
                "Accept": "application/json",
            },
            method="GET",
        )
        try:
            with urlopen(req, timeout=5.0, context=self._ssl_ctx) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
        except HTTPError as exc:
            raise RuntimeError(f"PVE API {path} returned HTTP {exc.code}") from exc
        except URLError as exc:
            raise RuntimeError(f"PVE API {path} unreachable: {exc.reason}") from exc
        return payload.get("data")

    async def get(self, path: str) -> Any:
        return await asyncio.to_thread(self._sync_get, path)


class DiscoveryEngine:
    """Continuously discovers Proxmox nodes, LXCs, VMs, live web endpoints, and custom services."""

    def __init__(
        self,
        config: LandingConfig,
        pve_client: ProxmoxAPIClient | None = None,
    ) -> None:
        self.config = config
        self.pve = pve_client or ProxmoxAPIClient(config)
        self._lock = threading.RLock()
        self._scan_lock = asyncio.Lock()
        self._last_forced_scan = 0.0
        self._cache: dict[str, dict[str, Any]] = self._load_json_dict(config.cache_path)
        self._overrides_doc: dict[str, Any] = self._load_overrides()
        self._snapshot: dict[str, Any] = self._build_initial_snapshot()
        self._slug_index: dict[str, dict[str, Any]] = {}
        self._rebuild_slug_index(self._snapshot)

    def _build_initial_snapshot(self) -> dict[str, Any]:
        pve_url = f"https://{self.config.pve_host}:{self.config.pve_port}/"
        return {
            "page_title": self.config.page_title,
            "host": {
                "node": "proxmox",
                "ip": self.config.pve_host,
                "port": self.config.pve_port,
                "url": pve_url,
                "version": None,
                "status": "unknown",
                "cpu_percent": 0.0,
                "cpu_cores": 0,
                "mem_used": 0,
                "mem_total": 0,
                "uptime": 0,
            },
            "summary": {
                "total": 0,
                "online": 0,
                "running_no_web": 0,
                "offline": 0,
                "hidden": 0,
            },
            "services": [],
            "scanned_at": None,
            "scan_duration_ms": 0,
            "error": None,
            "read_only": self.config.read_only,
        }

    @staticmethod
    def _load_json_dict(path: Path) -> dict[str, Any]:
        try:
            if path.is_file():
                data = json.loads(path.read_text(encoding="utf-8"))
                if isinstance(data, dict):
                    return data
        except (OSError, json.JSONDecodeError) as exc:
            LOGGER.warning("Could not read JSON file %s: %s", path, exc)
        return {}

    def _load_overrides(self) -> dict[str, Any]:
        raw = self._load_json_dict(self.config.overrides_path)
        overrides = raw.get("overrides") if isinstance(raw.get("overrides"), dict) else {}
        custom = raw.get("custom_services") if isinstance(raw.get("custom_services"), list) else []
        return {"overrides": overrides, "custom_services": custom}

    @staticmethod
    def _atomic_write_json(path: Path, data: dict[str, Any]) -> None:
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp_path = path.with_name(f".{path.name}.tmp.{os.getpid()}")
            tmp_path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            os.replace(tmp_path, path)
        except OSError as exc:
            LOGGER.warning("Failed to persist %s: %s", path, exc)

    def get_snapshot(self, include_hidden: bool = False) -> dict[str, Any]:
        with self._lock:
            snap = dict(self._snapshot)
            services = list(self._snapshot.get("services", []))
            if not include_hidden:
                services = [s for s in services if not s.get("hidden")]
            snap["services"] = services
            return snap

    def lookup_service(self, key: str) -> dict[str, Any] | None:
        norm = key.strip().lower().strip("/")
        if not norm:
            return None
        with self._lock:
            return self._slug_index.get(norm)

    def _rebuild_slug_index(self, snapshot: dict[str, Any]) -> None:
        index: dict[str, dict[str, Any]] = {}
        host = snapshot.get("host") or {}
        proxmox_entry = {
            "id": "pve-host",
            "vmid": None,
            "kind": "host",
            "name": host.get("node") or "proxmox",
            "display_name": f"Proxmox VE ({host.get('node') or self.config.pve_host})",
            "slug": "proxmox",
            "status": "running",
            "state": "online",
            "redirect_enabled": True,
            "primary_url": host.get("url") or f"https://{self.config.pve_host}:{self.config.pve_port}/",
            "ip": self.config.pve_host,
            "endpoints": [
                {
                    "scheme": "https",
                    "host": self.config.pve_host,
                    "port": self.config.pve_port,
                    "path": "/",
                    "url": host.get("url") or f"https://{self.config.pve_host}:{self.config.pve_port}/",
                    "live": True,
                }
            ],
        }
        for alias in ("proxmox", "pve", "proxmox-ve", slugify(str(host.get("node") or ""))):
            if alias:
                index[alias] = proxmox_entry

        # Register canonical slugs and IDs first so aliases never steal primary slugs.
        for svc in snapshot.get("services", []):
            slug = str(svc.get("slug", "")).lower()
            if slug and slug not in index:
                index[slug] = svc
            svc_id = str(svc.get("id", "")).lower()
            if svc_id and svc_id not in index:
                index[svc_id] = svc
            vmid = svc.get("vmid")
            if vmid is not None and str(vmid) not in index:
                index[str(vmid)] = svc

        for svc in snapshot.get("services", []):
            for alias in svc.get("aliases") or []:
                norm = slugify(str(alias))
                if norm and norm not in index:
                    index[norm] = svc

        self._slug_index = index

    def save_override(self, service_id: str, payload: dict[str, Any]) -> dict[str, Any]:
        """Validate and persist a per-service override."""
        if self.config.read_only:
            raise PermissionError("Landing page is running in read-only mode.")
        if not re.match(r"^[a-zA-Z0-9._-]{1,64}$", service_id):
            raise ValueError("Invalid service ID.")

        cleaned: dict[str, Any] = {}
        if "display_name" in payload and str(payload["display_name"]).strip():
            cleaned["display_name"] = str(payload["display_name"]).strip()[:80]
        if "category" in payload and str(payload["category"]).strip():
            cleaned["category"] = str(payload["category"]).strip()[:40]
        if "icon" in payload and str(payload["icon"]).strip():
            icon = re.sub(r"[^a-z0-9-]", "", str(payload["icon"]).strip().lower())
            if icon:
                cleaned["icon"] = icon[:32]
        if "slug" in payload and str(payload["slug"]).strip():
            slug = slugify(str(payload["slug"]))
            if not VALID_SLUG_RE.match(slug):
                raise ValueError("Invalid slug.")
            cleaned["slug"] = slug
        if "url" in payload and str(payload["url"]).strip():
            url = str(payload["url"]).strip()
            if not is_safe_http_url(url):
                raise ValueError("URL must be a valid http:// or https:// address.")
            cleaned["url"] = url
        if "port" in payload and str(payload["port"]).strip():
            try:
                port = int(payload["port"])
            except (TypeError, ValueError) as exc:
                raise ValueError("Port must be an integer between 1 and 65535.") from exc
            if not (1 <= port <= 65535):
                raise ValueError("Port must be between 1 and 65535.")
            cleaned["port"] = port
        if "scheme" in payload and str(payload["scheme"]).strip():
            scheme = str(payload["scheme"]).strip().lower()
            if scheme not in {"http", "https"}:
                raise ValueError("Scheme must be 'http' or 'https'.")
            cleaned["scheme"] = scheme
        if "path" in payload and str(payload["path"]).strip():
            path = str(payload["path"]).strip()
            if any(ord(c) < 32 for c in path) or len(path) > 200:
                raise ValueError("Invalid path.")
            cleaned["path"] = path if path.startswith("/") else f"/{path}"
        if "hidden" in payload:
            cleaned["hidden"] = bool(payload["hidden"])

        with self._lock:
            if cleaned:
                self._overrides_doc["overrides"][service_id] = cleaned
            else:
                self._overrides_doc["overrides"].pop(service_id, None)
            self._atomic_write_json(self.config.overrides_path, self._overrides_doc)
        return cleaned

    def delete_override(self, service_id: str) -> bool:
        if self.config.read_only:
            raise PermissionError("Landing page is running in read-only mode.")
        with self._lock:
            removed = self._overrides_doc["overrides"].pop(service_id, None) is not None
            if removed:
                self._atomic_write_json(self.config.overrides_path, self._overrides_doc)
            return removed

    def add_custom_service(self, payload: dict[str, Any]) -> dict[str, Any]:
        if self.config.read_only:
            raise PermissionError("Landing page is running in read-only mode.")
        name = str(payload.get("display_name") or payload.get("name") or "").strip()[:80]
        url = str(payload.get("url") or "").strip()
        if not name:
            raise ValueError("Service name is required.")
        if not is_safe_http_url(url):
            raise ValueError("A valid http:// or https:// URL is required.")
        category = str(payload.get("category") or "External").strip()[:40] or "External"
        icon = re.sub(r"[^a-z0-9-]", "", str(payload.get("icon") or "globe").strip().lower()) or "globe"
        slug = slugify(str(payload.get("slug") or name))
        if not VALID_SLUG_RE.match(slug):
            slug = f"custom-{int(time.time())}"
        custom_id = f"custom-{slug}"

        with self._lock:
            existing_ids = {c.get("id") for c in self._overrides_doc["custom_services"]}
            if custom_id in existing_ids:
                custom_id = f"custom-{slug}-{int(time.time()) % 10000}"
            entry = {
                "id": custom_id,
                "display_name": name,
                "slug": slug,
                "url": url,
                "category": category,
                "icon": icon,
            }
            self._overrides_doc["custom_services"].append(entry)
            self._atomic_write_json(self.config.overrides_path, self._overrides_doc)
        return entry

    def delete_custom_service(self, custom_id: str) -> bool:
        if self.config.read_only:
            raise PermissionError("Landing page is running in read-only mode.")
        with self._lock:
            before = len(self._overrides_doc["custom_services"])
            self._overrides_doc["custom_services"] = [
                c for c in self._overrides_doc["custom_services"] if c.get("id") != custom_id
            ]
            removed = len(self._overrides_doc["custom_services"]) < before
            if removed:
                self._atomic_write_json(self.config.overrides_path, self._overrides_doc)
            return removed

    async def scan_once(self, force: bool = False) -> dict[str, Any]:
        """Run a full Proxmox discovery + live service port probe cycle."""
        now = time.monotonic()
        if force and (now - self._last_forced_scan) < 2.0:
            return self.get_snapshot()

        async with self._scan_lock:
            if force:
                self._last_forced_scan = time.monotonic()
            started = time.perf_counter()
            arp_table = read_arp_table(self.config.arp_table_path)

            with self._lock:
                overrides_map = dict(self._overrides_doc.get("overrides", {}))
                custom_list = list(self._overrides_doc.get("custom_services", []))

            error_msg: str | None = None
            host_info = dict(self._snapshot["host"])
            discovered_services: list[dict[str, Any]] = []

            try:
                nodes_raw, resources_raw, version_raw = await asyncio.gather(
                    self.pve.get("/nodes"),
                    self.pve.get("/cluster/resources?type=vm"),
                    self._safe_pve_get("/version"),
                )
                host_info = await self._build_host_info(nodes_raw or [], version_raw or {})
                guests = [
                    r for r in (resources_raw or [])
                    if isinstance(r, dict)
                    and r.get("type") in {"lxc", "qemu"}
                    and not r.get("template")
                ]
                guest_sem = asyncio.Semaphore(10)

                async def _inspect_guest(res: dict[str, Any]) -> dict[str, Any] | None:
                    async with guest_sem:
                        return await self._discover_guest(res, overrides_map, arp_table)

                guest_results = await asyncio.gather(*(_inspect_guest(g) for g in guests))
                discovered_services.extend(s for s in guest_results if s is not None)
            except Exception as exc:  # noqa: BLE001
                error_msg = str(exc)
                LOGGER.warning("Proxmox API discovery error: %s", exc)
                with self._lock:
                    discovered_services = [
                        s for s in self._snapshot.get("services", [])
                        if s.get("kind") in {"lxc", "qemu"}
                    ]

            # Probe user-added custom LAN services too.
            if custom_list:
                custom_results = await asyncio.gather(
                    *(self._discover_custom_service(entry) for entry in custom_list)
                )
                discovered_services.extend(s for s in custom_results if s is not None)

            # Deduplicate slugs cleanly across all discovered services.
            used_slugs: set[str] = {"proxmox", "pve", "proxmox-ve"}
            for svc in sorted(discovered_services, key=lambda x: (x.get("vmid") is None, x.get("vmid") or 0, x["id"])):
                base_slug = slugify(svc.get("slug") or svc.get("name") or svc["id"])
                candidate = base_slug
                if candidate in used_slugs:
                    suffix = str(svc["vmid"]) if svc.get("vmid") is not None else svc["id"].split("-")[-1]
                    candidate = f"{base_slug}-{suffix}"
                used_slugs.add(candidate)
                svc["slug"] = candidate
                svc["redirect_path"] = f"/go/{candidate}"

            # Sort: Online active web services first, then running without web UI, then offline/stopped.
            state_order = {"online": 0, "running_no_web": 1, "offline": 2}
            discovered_services.sort(
                key=lambda s: (
                    state_order.get(s.get("state", "offline"), 3),
                    (s.get("category") or "").lower(),
                    (s.get("display_name") or "").lower(),
                )
            )

            visible = [s for s in discovered_services if not s.get("hidden")]
            summary = {
                "total": len(visible),
                "online": sum(1 for s in visible if s.get("state") == "online"),
                "running_no_web": sum(1 for s in visible if s.get("state") == "running_no_web"),
                "offline": sum(1 for s in visible if s.get("state") == "offline"),
                "hidden": sum(1 for s in discovered_services if s.get("hidden")),
            }

            duration_ms = max(1, int((time.perf_counter() - started) * 1000))
            snapshot = {
                "page_title": self.config.page_title,
                "host": host_info,
                "summary": summary,
                "services": discovered_services,
                "scanned_at": int(time.time()),
                "scan_duration_ms": duration_ms,
                "error": error_msg,
                "read_only": self.config.read_only,
            }

            with self._lock:
                self._snapshot = snapshot
                self._rebuild_slug_index(snapshot)
            return self.get_snapshot()

    async def _safe_pve_get(self, path: str) -> Any:
        try:
            return await self.pve.get(path)
        except Exception:  # noqa: BLE001
            return None

    async def _build_host_info(self, nodes: list[dict[str, Any]], version: dict[str, Any]) -> dict[str, Any]:
        primary = next((n for n in nodes if n.get("status") == "online"), nodes[0] if nodes else {})
        node_name = str(primary.get("node") or "proxmox")
        cpu_frac = float(primary.get("cpu") or 0.0)
        cpu_cores = int(primary.get("maxcpu") or 0)
        mem_used = int(primary.get("mem") or 0)
        mem_total = int(primary.get("maxmem") or 0)
        uptime = int(primary.get("uptime") or 0)
        status = str(primary.get("status") or "online")
        pve_version = version.get("version") if isinstance(version, dict) else None

        return {
            "node": node_name,
            "ip": self.config.pve_host,
            "port": self.config.pve_port,
            "url": f"https://{self.config.pve_host}:{self.config.pve_port}/",
            "version": pve_version,
            "status": status,
            "cpu_percent": round(cpu_frac * 100.0, 1),
            "cpu_cores": cpu_cores,
            "mem_used": mem_used,
            "mem_total": mem_total,
            "uptime": uptime,
        }

    async def _discover_guest(
        self,
        res: dict[str, Any],
        overrides_map: dict[str, dict[str, Any]],
        arp_table: dict[str, str],
    ) -> dict[str, Any] | None:
        guest_type = str(res["type"])  # "lxc" or "qemu"
        vmid = int(res["vmid"])
        node = str(res["node"])
        service_id = f"{guest_type}-{vmid}"

        if self.config.self_ctid is not None and guest_type == "lxc" and vmid == self.config.self_ctid:
            return None

        raw_name = str(res.get("name") or f"{'CT' if guest_type == 'lxc' else 'VM'} {vmid}").strip()
        status = str(res.get("status") or "stopped").lower()
        is_running = status == "running"
        tags = [t.strip() for t in str(res.get("tags") or "").split(";") if t.strip()]

        config_data = await self._safe_pve_get(f"/nodes/{node}/{guest_type}/{vmid}/config") or {}
        if not isinstance(config_data, dict):
            config_data = {}

        description = str(config_data.get("description") or "")
        notes = parse_proxmox_notes(description)
        directives = notes["directives"]
        override = overrides_map.get(service_id, {})
        cached = self._cache.get(service_id, {})

        static_ip, macs = parse_net_config(config_data)
        live_ip: str | None = None
        ip_source = "unknown"

        if is_running:
            if guest_type == "lxc":
                ifaces = await self._safe_pve_get(f"/nodes/{node}/lxc/{vmid}/interfaces")
                if isinstance(ifaces, list):
                    live_ip = select_best_ipv4(ifaces, self.config.pve_host)
                    if live_ip:
                        ip_source = "lxc-interfaces"
            elif guest_type == "qemu":
                agent_cfg = str(config_data.get("agent") or "")
                if agent_cfg.startswith("1") or "enabled=1" in agent_cfg:
                    agent_res = await self._safe_pve_get(
                        f"/nodes/{node}/qemu/{vmid}/agent/network-get-interfaces"
                    )
                    ifaces = agent_res.get("result") if isinstance(agent_res, dict) else None
                    if isinstance(ifaces, list):
                        live_ip = select_best_ipv4(ifaces, self.config.pve_host)
                        if live_ip:
                            ip_source = "qemu-agent"
                if live_ip is None:
                    for mac in macs:
                        if mac in arp_table:
                            live_ip = arp_table[mac]
                            ip_source = "arp"
                            break

        if live_ip is None and static_ip:
            live_ip = static_ip
            ip_source = "static-config"

        # Fallback: extract host IP from explicit Note URL or last-known cache.
        note_url = directives.get("url") or notes.get("note_url")
        if live_ip is None and note_url:
            parsed_note = urlparse(note_url)
            if parsed_note.hostname:
                live_ip = parsed_note.hostname
                ip_source = "notes"
        if live_ip is None and cached.get("ip"):
            live_ip = str(cached["ip"])
            ip_source = "cache"

        # Self-exclusion by IP fallback (when SELF_CTID wasn't provided).
        if self.config.self_ip and live_ip == self.config.self_ip and guest_type == "lxc":
            return None

        signature = match_signature(raw_name, config_data.get("hostname"), notes.get("heading"), " ".join(tags))

        # Determine preferred port/scheme/path from override > notes > signature.
        explicit_url = override.get("url") or directives.get("url") or notes.get("note_url")
        explicit_port: int | None = override.get("port") or directives.get("port")
        explicit_scheme: str | None = override.get("scheme") or directives.get("scheme")
        explicit_path: str | None = override.get("path") or directives.get("path")

        if explicit_url:
            parsed_exp = urlparse(explicit_url)
            if explicit_scheme is None and parsed_exp.scheme in {"http", "https"}:
                explicit_scheme = parsed_exp.scheme
            if explicit_port is None:
                explicit_port = parsed_exp.port or (443 if parsed_exp.scheme == "https" else 80)
            if explicit_path is None and parsed_exp.path and parsed_exp.path != "/":
                explicit_path = parsed_exp.path

        preferred_paths = (
            (explicit_path,)
            if explicit_path
            else (signature.preferred_paths if signature else ("/",))
        )

        endpoints: list[DiscoveredEndpoint] = []
        if is_running:
            probe_host = live_ip
            if override.get("url"):
                parsed_ov = urlparse(override["url"])
                if parsed_ov.hostname:
                    probe_host = parsed_ov.hostname

            if probe_host:
                candidate_ports: list[int] = []
                if explicit_port:
                    candidate_ports.append(explicit_port)
                if signature:
                    candidate_ports.extend(signature.default_ports)
                for cached_ep in cached.get("endpoints") or []:
                    if isinstance(cached_ep, dict) and isinstance(cached_ep.get("port"), int):
                        candidate_ports.append(cached_ep["port"])
                candidate_ports.extend(self.config.extra_probe_ports)
                candidate_ports.extend(COMMON_WEB_PORTS)

                endpoints = await probe_host_endpoints(
                    host=probe_host,
                    candidate_ports=candidate_ports,
                    tcp_timeout=self.config.tcp_timeout,
                    http_timeout=self.config.http_timeout,
                    signature=signature,
                    preferred_port=explicit_port,
                    preferred_scheme=explicit_scheme,
                    preferred_paths=preferred_paths,
                )

                # If a user explicitly pinned an override URL that didn't respond to automated GET
                # (e.g. non-standard HTTP auth or custom backend), preserve it if TCP port is open.
                if override.get("url") and not endpoints:
                    parsed_ov = urlparse(override["url"])
                    ov_scheme = parsed_ov.scheme or "http"
                    ov_port = parsed_ov.port or (443 if ov_scheme == "https" else 80)
                    ov_host = parsed_ov.hostname or probe_host
                    if await _tcp_port_open(ov_host, ov_port, self.config.tcp_timeout):
                        endpoints.append(
                            DiscoveredEndpoint(
                                scheme=ov_scheme,
                                host=ov_host,
                                port=ov_port,
                                path=parsed_ov.path or "/",
                                live=True,
                                source="override",
                            )
                        )
                    elif not override.get("port"):
                        # Keep override target visible as manual override even while app boots.
                        pass

                # Re-match signature using discovered HTTP <title> if name alone didn't match!
                if signature is None and endpoints:
                    titles = [ep.title for ep in endpoints if ep.title]
                    if titles:
                        signature = match_signature(*titles)
                        if signature:
                            endpoints = rank_endpoints(endpoints, signature=signature, preferred_port=explicit_port)

        # Build expected/cached endpoint info for stopped guests so the disabled card stays informative.
        expected_endpoints: list[DiscoveredEndpoint] = []
        if not is_running:
            if override.get("url"):
                p = urlparse(override["url"])
                if p.hostname:
                    sc = p.scheme or "http"
                    expected_endpoints.append(
                        DiscoveredEndpoint(
                            scheme=sc,
                            host=p.hostname,
                            port=p.port or (443 if sc == "https" else 80),
                            path=p.path or "/",
                            live=False,
                            source="override",
                        )
                    )
            elif cached.get("endpoints"):
                for item in cached["endpoints"][:3]:
                    if isinstance(item, dict) and item.get("host") and item.get("port"):
                        expected_endpoints.append(
                            DiscoveredEndpoint(
                                scheme=str(item.get("scheme") or "http"),
                                host=str(item["host"]),
                                port=int(item["port"]),
                                path=str(item.get("path") or "/"),
                                title=item.get("title"),
                                live=False,
                                source="cache",
                            )
                        )
            elif explicit_url:
                p = urlparse(explicit_url)
                if p.hostname:
                    sc = p.scheme or "http"
                    expected_endpoints.append(
                        DiscoveredEndpoint(
                            scheme=sc,
                            host=p.hostname,
                            port=p.port or (443 if sc == "https" else 80),
                            path=p.path or (preferred_paths[0] if preferred_paths else "/"),
                            live=False,
                            source="notes",
                        )
                    )
            elif live_ip and (explicit_port or signature):
                port = explicit_port or (signature.default_ports[0] if signature else 80)
                scheme = explicit_scheme or (signature.default_scheme if signature else "http")
                path = explicit_path or (signature.preferred_paths[0] if signature else "/")
                expected_endpoints.append(
                    DiscoveredEndpoint(
                        scheme=scheme,
                        host=live_ip,
                        port=port,
                        path=path,
                        live=False,
                        source="signature",
                    )
                )

        # Persist verified live IP + endpoints into cache only if changed.
        if is_running and live_ip and endpoints:
            new_cache_entry = {
                "ip": live_ip,
                "endpoints": [
                    {
                        "scheme": ep.scheme,
                        "host": ep.host,
                        "port": ep.port,
                        "path": ep.path,
                        "title": ep.title,
                    }
                    for ep in endpoints[:4]
                ],
                "last_seen": int(time.time()),
            }
            old_cmp = {k: v for k, v in cached.items() if k != "last_seen"}
            new_cmp = {k: v for k, v in new_cache_entry.items() if k != "last_seen"}
            if old_cmp != new_cmp:
                with self._lock:
                    self._cache[service_id] = new_cache_entry
                    self._atomic_write_json(self.config.cache_path, self._cache)

        active_endpoints = endpoints if is_running else expected_endpoints
        primary = active_endpoints[0] if active_endpoints else None

        if is_running and endpoints:
            state = "online"
            redirect_enabled = True
        elif is_running:
            state = "running_no_web"
            redirect_enabled = False
        else:
            state = "offline"
            redirect_enabled = False

        display_name = (
            override.get("display_name")
            or directives.get("name")
            or (signature.display_name if signature else raw_name)
        )
        category = (
            override.get("category")
            or directives.get("category")
            or (signature.category if signature else infer_category_from_tags(tags, guest_type))
        )
        icon = (
            override.get("icon")
            or directives.get("icon")
            or (signature.icon if signature else ("vm" if guest_type == "qemu" else "container"))
        )
        accent = signature.accent if signature else ("#38bdf8" if guest_type == "qemu" else "#6366f1")
        hidden = bool(override.get("hidden")) if "hidden" in override else bool(directives.get("hidden", False))
        slug = override.get("slug") or directives.get("slug") or slugify(raw_name)

        aliases: list[str] = []
        if signature:
            aliases.append(signature.key)
            aliases.extend(signature.aliases)
        if slugify(display_name) != slug:
            aliases.append(slugify(display_name))

        cpu_pct = round(float(res.get("cpu") or 0.0) * 100.0, 1) if is_running else 0.0
        mem_used = int(res.get("mem") or 0) if is_running else 0
        mem_max = int(res.get("maxmem") or 0)

        return {
            "id": service_id,
            "vmid": vmid,
            "node": node,
            "kind": guest_type,
            "name": raw_name,
            "display_name": display_name,
            "slug": slug,
            "aliases": list(dict.fromkeys(a for a in aliases if a and a != slug)),
            "category": category,
            "icon": icon,
            "accent": accent,
            "status": status,
            "state": state,
            "redirect_enabled": redirect_enabled,
            "hidden": hidden,
            "has_override": bool(override),
            "override": override,
            "lock": config_data.get("lock"),
            "onboot": bool(int(config_data.get("onboot") or 0)),
            "tags": tags,
            "ip": live_ip,
            "ip_source": ip_source,
            "primary_url": primary.url if primary else None,
            "primary_port": primary.port if primary else None,
            "primary_scheme": primary.scheme if primary else None,
            "primary_path": primary.path if primary else "/",
            "page_title": primary.title if primary else None,
            "latency_ms": primary.latency_ms if (primary and primary.live) else None,
            "endpoints": [ep.to_dict() for ep in active_endpoints],
            "cpu_percent": cpu_pct,
            "mem_used": mem_used,
            "mem_max": mem_max,
            "uptime": int(res.get("uptime") or 0) if is_running else 0,
        }

    async def _discover_custom_service(self, entry: dict[str, Any]) -> dict[str, Any] | None:
        url = str(entry.get("url") or "")
        if not is_safe_http_url(url):
            return None
        parsed = urlparse(url)
        host = parsed.hostname or ""
        scheme = parsed.scheme or "http"
        port = parsed.port or (443 if scheme == "https" else 80)
        path = parsed.path or "/"
        is_open = await _tcp_port_open(host, port, self.config.tcp_timeout)
        ep: DiscoveredEndpoint | None = None
        if is_open:
            ep = await probe_single_port(
                host=host,
                port=port,
                timeout=self.config.http_timeout,
                preferred_paths=(path,),
                preferred_scheme=scheme,
            )
            if ep is None:
                ep = DiscoveredEndpoint(
                    scheme=scheme,
                    host=host,
                    port=port,
                    path=path,
                    live=True,
                    source="custom",
                )
        else:
            ep = DiscoveredEndpoint(
                scheme=scheme,
                host=host,
                port=port,
                path=path,
                live=False,
                source="custom",
            )

        online = ep.live
        slug = slugify(str(entry.get("slug") or entry.get("display_name") or entry["id"]))
        return {
            "id": str(entry["id"]),
            "vmid": None,
            "node": "external",
            "kind": "custom",
            "name": str(entry.get("display_name") or slug),
            "display_name": str(entry.get("display_name") or slug),
            "slug": slug,
            "aliases": [],
            "category": str(entry.get("category") or "External"),
            "icon": str(entry.get("icon") or "globe"),
            "accent": "#14b8a6",
            "status": "running" if online else "stopped",
            "state": "online" if online else "offline",
            "redirect_enabled": online,
            "hidden": False,
            "has_override": False,
            "override": {},
            "lock": None,
            "onboot": True,
            "tags": ["custom"],
            "ip": host,
            "ip_source": "custom",
            "primary_url": url if not online else ep.url,
            "primary_port": port,
            "primary_scheme": ep.scheme,
            "primary_path": ep.path,
            "page_title": ep.title,
            "latency_ms": ep.latency_ms,
            "endpoints": [ep.to_dict()],
            "cpu_percent": 0.0,
            "mem_used": 0,
            "mem_max": 0,
            "uptime": 0,
        }
__PVE_LANDING_EOF_DISCOVERY_PY__
  cat <<'__PVE_LANDING_EOF_SERVER_PY__' >"${APP_DIR}/app/server.py"
"""Zero-dependency dual HTTP/HTTPS web server and dynamic redirect router for Proxmox Landing Page."""

from __future__ import annotations

import asyncio
from html import escape as html_escape
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import logging
import os
from pathlib import Path
import signal
import ssl
import sys
import threading
import time
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

from .discovery import DiscoveryEngine, LandingConfig

LOGGER = logging.getLogger("pve_landing.server")

STATIC_DIR = Path(__file__).resolve().parent / "static"
MAX_BODY_BYTES = 65536

FAVICON_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">'
    '<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1">'
    '<stop offset="0%" stop-color="#f97316"/><stop offset="100%" stop-color="#ea580c"/>'
    "</linearGradient></defs>"
    '<rect width="64" height="64" rx="16" fill="#0f172a"/>'
    '<path d="M18 20l14 12-14 12" fill="none" stroke="url(#g)" stroke-width="6" '
    'stroke-linecap="round" stroke-linejoin="round"/>'
    '<path d="M46 20L32 32l14 12" fill="none" stroke="#38bdf8" stroke-width="6" '
    'stroke-linecap="round" stroke-linejoin="round"/>'
    "</svg>"
).encode("utf-8")

CONTENT_TYPES = {
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".svg": "image/svg+xml",
    ".json": "application/json; charset=utf-8",
    ".ico": "image/x-icon",
    ".png": "image/png",
}


class BackgroundDiscoveryRunner:
    """Runs the async DiscoveryEngine inside a dedicated background asyncio loop thread."""

    def __init__(self, engine: DiscoveryEngine) -> None:
        self.engine = engine
        self._loop = asyncio.new_event_loop()
        self._stop_event: asyncio.Event | None = None
        self._ready = threading.Event()
        self._thread = threading.Thread(target=self._run, name="pve-discovery", daemon=True)

    def start(self, wait_initial: bool = True, timeout: float = 10.0) -> None:
        self._thread.start()
        if wait_initial:
            self._ready.wait(timeout=timeout)

    def stop(self) -> None:
        if self._loop.is_running() and self._stop_event is not None:
            self._loop.call_soon_threadsafe(self._stop_event.set)
        self._thread.join(timeout=5.0)

    def trigger_scan(self, force: bool = True, timeout: float = 20.0) -> dict[str, Any]:
        if not self._loop.is_running():
            return self.engine.get_snapshot()
        fut = asyncio.run_coroutine_threadsafe(self.engine.scan_once(force=force), self._loop)
        return fut.result(timeout=timeout)

    def _run(self) -> None:
        asyncio.set_event_loop(self._loop)
        self._stop_event = asyncio.Event()
        try:
            self._loop.run_until_complete(self._loop_forever())
        finally:
            self._loop.close()

    async def _loop_forever(self) -> None:
        assert self._stop_event is not None
        try:
            await self.engine.scan_once(force=False)
        except Exception as exc:  # noqa: BLE001
            LOGGER.exception("Initial discovery scan failed: %s", exc)
        finally:
            self._ready.set()

        while not self._stop_event.is_set():
            try:
                await asyncio.wait_for(self._stop_event.wait(), timeout=self.engine.config.scan_interval)
                break
            except asyncio.TimeoutError:
                pass
            try:
                await self.engine.scan_once(force=False)
            except Exception as exc:  # noqa: BLE001
                LOGGER.warning("Periodic discovery scan failed: %s", exc)


class LandingHTTPServer(ThreadingHTTPServer):
    """Multi-threaded HTTP/HTTPS server sharing a DiscoveryEngine and runner."""

    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 64

    def __init__(
        self,
        server_address: tuple[str, int],
        handler_cls: type[BaseHTTPRequestHandler],
        engine: DiscoveryEngine,
        runner: BackgroundDiscoveryRunner,
        ssl_context: ssl.SSLContext | None = None,
        static_dir: Path = STATIC_DIR,
    ) -> None:
        self.engine = engine
        self.runner = runner
        self.ssl_context = ssl_context
        self.is_tls = ssl_context is not None
        self.static_dir = static_dir.resolve()
        super().__init__(server_address, handler_cls)

    def process_request_thread(self, request: Any, client_address: Any) -> None:
        """Perform per-connection timeout & TLS handshake off the accept thread."""
        try:
            request.settimeout(10.0)
            if self.ssl_context is not None:
                request = self.ssl_context.wrap_socket(request, server_side=True)
            self.finish_request(request, client_address)
        except (ssl.SSLError, OSError, TimeoutError) as exc:
            LOGGER.debug("Client connection error from %s: %s", client_address, exc)
        except Exception:  # noqa: BLE001
            self.handle_error(request, client_address)
        finally:
            self.shutdown_request(request)


def _render_offline_page(service: dict[str, Any], host_info: dict[str, Any]) -> bytes:
    name = html_escape(str(service.get("display_name") or service.get("name") or "Service"))
    status = str(service.get("status") or "stopped").upper()
    kind_label = "CT" if service.get("kind") == "lxc" else ("VM" if service.get("kind") == "qemu" else "SERVICE")
    vmid = service.get("vmid")
    id_badge = f"{kind_label} {vmid}" if vmid is not None else kind_label
    ip_str = html_escape(str(service.get("ip") or "Unknown IP"))
    expected_url = service.get("primary_url")
    expected_html = (
        f'<div class="meta-row"><span>Expected Address</span><code>{html_escape(str(expected_url))}</code></div>'
        if expected_url
        else f'<div class="meta-row"><span>Last Known IP</span><code>{ip_str}</code></div>'
    )
    reason = (
        "This guest is running, but no active HTTP/HTTPS web service was detected on it."
        if service.get("state") == "running_no_web"
        else "This container or VM is currently powered off, so its redirect is disabled."
    )
    pve_url = html_escape(str(host_info.get("url") or "https://192.168.50.2:8006/"))

    html_doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>{name} — Service Offline</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg" />
  <style>
    :root {{ color-scheme: dark; }}
    * {{ box-sizing: border-box; }}
    body {{
      margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 24px;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Roboto, sans-serif;
      background: radial-gradient(circle at top, #172033 0%, #0b0f17 65%);
      color: #e2e8f0;
    }}
    .card {{
      width: 100%; max-width: 520px; background: rgba(17, 24, 39, 0.9);
      border: 1px solid rgba(148, 163, 184, 0.2); border-radius: 20px;
      padding: 32px; box-shadow: 0 24px 60px rgba(0,0,0,0.45);
    }}
    .pill {{
      display: inline-flex; align-items: center; gap: 8px;
      padding: 5px 12px; border-radius: 999px; font-size: 12px; font-weight: 600;
      letter-spacing: 0.04em; background: rgba(239, 68, 68, 0.14); color: #fca5a5;
      border: 1px solid rgba(239, 68, 68, 0.35);
    }}
    .dot {{ width: 8px; height: 8px; border-radius: 50%; background: #ef4444; }}
    h1 {{ margin: 18px 0 8px; font-size: 24px; letter-spacing: -0.02em; }}
    p {{ margin: 0 0 22px; color: #94a3b8; line-height: 1.55; font-size: 15px; }}
    .meta {{
      background: rgba(15, 23, 42, 0.75); border: 1px solid rgba(148, 163, 184, 0.14);
      border-radius: 12px; padding: 14px 16px; margin-bottom: 24px; display: grid; gap: 10px;
    }}
    .meta-row {{ display: flex; justify-content: space-between; align-items: center; gap: 12px; font-size: 13px; }}
    .meta-row span {{ color: #94a3b8; }}
    code {{
      font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
      color: #e2e8f0; background: rgba(148, 163, 184, 0.12); padding: 3px 8px; border-radius: 6px;
      font-size: 12.5px; word-break: break-all;
    }}
    .actions {{ display: flex; flex-wrap: wrap; gap: 10px; }}
    a.btn {{
      display: inline-flex; align-items: center; justify-content: center; gap: 8px;
      padding: 10px 16px; border-radius: 10px; font-weight: 600; font-size: 14px;
      text-decoration: none; transition: transform 0.15s ease, opacity 0.15s ease;
    }}
    a.btn:hover {{ transform: translateY(-1px); }}
    .primary {{ background: #e57000; color: #fff; }}
    .secondary {{ background: rgba(148, 163, 184, 0.14); color: #e2e8f0; border: 1px solid rgba(148, 163, 184, 0.24); }}
  </style>
</head>
<body>
  <main class="card">
    <span class="pill"><span class="dot"></span>{html_escape(id_badge)} · {html_escape(status)}</span>
    <h1>{name} is currently unavailable</h1>
    <p>{html_escape(reason)}</p>
    <div class="meta">
      <div class="meta-row"><span>Redirect Status</span><code>Disabled (503)</code></div>
      {expected_html}
    </div>
    <div class="actions">
      <a class="btn primary" href="/">Back to Landing Page</a>
      <a class="btn secondary" href="{pve_url}" target="_blank" rel="noopener noreferrer">Open Proxmox VE</a>
    </div>
  </main>
</body>
</html>
"""
    return html_doc.encode("utf-8")


def _render_not_found_page(slug: str) -> bytes:
    safe_slug = html_escape(slug)
    html_doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Service Not Found</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg" />
  <style>
    :root {{ color-scheme: dark; }}
    body {{
      margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 24px;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Roboto, sans-serif;
      background: #0b0f17; color: #e2e8f0;
    }}
    .card {{
      width: 100%; max-width: 460px; background: #111827; border: 1px solid #1f2937;
      border-radius: 18px; padding: 28px; text-align: center;
    }}
    h1 {{ margin: 0 0 10px; font-size: 22px; }}
    p {{ margin: 0 0 22px; color: #94a3b8; font-size: 14px; }}
    a {{
      display: inline-block; padding: 10px 18px; border-radius: 10px; background: #e57000;
      color: #fff; text-decoration: none; font-weight: 600; font-size: 14px;
    }}
  </style>
</head>
<body>
  <main class="card">
    <h1>Service "{safe_slug}" not found</h1>
    <p>No container, VM, or custom service matched that redirect path.</p>
    <a href="/">Return to Landing Page</a>
  </main>
</body>
</html>
"""
    return html_doc.encode("utf-8")


class LandingRequestHandler(BaseHTTPRequestHandler):
    """HTTP/1.1 handler for dashboard assets, JSON APIs, and dynamic redirects."""

    protocol_version = "HTTP/1.1"
    server: LandingHTTPServer

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        LOGGER.debug("%s - %s", self.address_string(), format % args)

    def _send_common_headers(self, content_type: str, content_length: int, cache_control: str = "no-store") -> None:
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(content_length))
        self.send_header("Cache-Control", cache_control)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "SAMEORIGIN")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self'; "
            "img-src 'self' data:; connect-src 'self'; frame-ancestors 'self'",
        )

    def _send_bytes(
        self,
        status: int,
        body: bytes,
        content_type: str,
        cache_control: str = "no-store",
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        self.send_response(status)
        self._send_common_headers(content_type, len(body), cache_control=cache_control)
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _send_json(self, status: int, data: Any) -> None:
        payload = json.dumps(data, separators=(",", ":")).encode("utf-8")
        self._send_bytes(status, payload, "application/json; charset=utf-8")

    def _read_json_body(self) -> dict[str, Any]:
        raw_len = self.headers.get("Content-Length", "0").strip()
        try:
            length = int(raw_len)
        except ValueError as exc:
            raise ValueError("Invalid Content-Length header.") from exc
        if length < 0 or length > MAX_BODY_BYTES:
            raise ValueError("Request body too large.")
        if length == 0:
            return {}
        raw = self.rfile.read(length)
        try:
            data = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise ValueError("Invalid JSON request body.") from exc
        if not isinstance(data, dict):
            raise ValueError("JSON body must be an object.")
        return data

    def _maybe_force_https(self, path: str) -> bool:
        cfg = self.server.engine.config
        if self.server.is_tls or not cfg.force_https or cfg.https_port == 0 or path == "/healthz":
            return False
        host_header = self.headers.get("Host", "").split(":")[0].strip() or cfg.pve_host
        port_suffix = "" if cfg.https_port == 443 else f":{cfg.https_port}"
        target = f"https://{host_header}{port_suffix}{self.path}"
        self._send_bytes(
            HTTPStatus.PERMANENT_REDIRECT,
            b"",
            "text/plain; charset=utf-8",
            extra_headers={"Location": target},
        )
        return True

    def _serve_static_file(self, rel_path: str) -> None:
        clean = unquote(rel_path).lstrip("/")
        target = (self.server.static_dir / clean).resolve()
        try:
            target.relative_to(self.server.static_dir)
        except ValueError:
            self._send_json(HTTPStatus.FORBIDDEN, {"error": "Forbidden path"})
            return
        if not target.is_file():
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "Asset not found"})
            return
        content_type = CONTENT_TYPES.get(target.suffix.lower(), "application/octet-stream")
        cache = "no-cache" if target.suffix.lower() == ".html" else "public, max-age=300"
        self._send_bytes(HTTPStatus.OK, target.read_bytes(), content_type, cache_control=cache)

    def _handle_redirect(self, slug: str, port_str: str | None = None) -> None:
        svc = self.server.engine.lookup_service(slug)
        if svc is None:
            self._send_bytes(HTTPStatus.NOT_FOUND, _render_not_found_page(slug), "text/html; charset=utf-8")
            return

        if not svc.get("redirect_enabled") or not svc.get("primary_url"):
            snap = self.server.engine.get_snapshot()
            self._send_bytes(
                HTTPStatus.SERVICE_UNAVAILABLE,
                _render_offline_page(svc, snap.get("host") or {}),
                "text/html; charset=utf-8",
            )
            return

        target_url = str(svc["primary_url"])
        if port_str and port_str.isdigit():
            requested_port = int(port_str)
            matched = next(
                (ep for ep in (svc.get("endpoints") or []) if ep.get("port") == requested_port and ep.get("live")),
                None,
            )
            if matched and matched.get("url"):
                target_url = str(matched["url"])

        self._send_bytes(
            HTTPStatus.FOUND,
            f"Redirecting to {target_url}\n".encode("utf-8"),
            "text/plain; charset=utf-8",
            cache_control="no-store",
            extra_headers={"Location": target_url},
        )

    def do_HEAD(self) -> None:  # noqa: N802
        self.do_GET()

    def do_GET(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path or "/"
        query = parse_qs(parsed.query)

        if self._maybe_force_https(path):
            return

        if path in {"/", "/index.html"}:
            self._serve_static_file("index.html")
            return
        if path in {"/favicon.svg", "/favicon.ico"}:
            self._send_bytes(HTTPStatus.OK, FAVICON_SVG, "image/svg+xml", cache_control="public, max-age=86400")
            return
        if path.startswith("/static/"):
            self._serve_static_file(path[len("/static/") :])
            return
        if path == "/healthz":
            snap = self.server.engine.get_snapshot()
            self._send_json(
                HTTPStatus.OK,
                {
                    "status": "ok",
                    "scanned_at": snap.get("scanned_at"),
                    "summary": snap.get("summary"),
                    "error": snap.get("error"),
                },
            )
            return
        if path == "/api/services":
            include_hidden = query.get("include_hidden", ["0"])[0] in {"1", "true", "yes"}
            self._send_json(HTTPStatus.OK, self.server.engine.get_snapshot(include_hidden=include_hidden))
            return
        if path.startswith("/go/"):
            parts = [unquote(p) for p in path[len("/go/") :].strip("/").split("/") if p]
            if not parts:
                self._send_bytes(HTTPStatus.FOUND, b"", "text/plain; charset=utf-8", extra_headers={"Location": "/"})
                return
            slug = parts[0]
            port_str = parts[1] if len(parts) > 1 else None
            self._handle_redirect(slug, port_str)
            return

        # Top-level convenience redirect: e.g., http://<pve-host>/pihole or /haos or /proxmox
        if not path.startswith("/api/"):
            parts = [unquote(p) for p in path.strip("/").split("/") if p]
            if len(parts) in {1, 2}:
                svc = self.server.engine.lookup_service(parts[0])
                if svc is not None:
                    self._handle_redirect(parts[0], parts[1] if len(parts) > 1 else None)
                    return

        self._send_bytes(HTTPStatus.NOT_FOUND, _render_not_found_page(path.strip("/")), "text/html; charset=utf-8")

    def do_POST(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path or "/"

        if path == "/api/rescan":
            try:
                snap = self.server.runner.trigger_scan(force=True)
                self._send_json(HTTPStatus.OK, snap)
            except Exception as exc:  # noqa: BLE001
                LOGGER.warning("Manual rescan failed: %s", exc)
                self._send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": str(exc)})
            return

        if path == "/api/custom":
            try:
                body = self._read_json_body()
                entry = self.server.engine.add_custom_service(body)
                snap = self.server.runner.trigger_scan(force=False)
                self._send_json(HTTPStatus.CREATED, {"entry": entry, "snapshot": snap})
            except PermissionError as exc:
                self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
            except ValueError as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
            return

        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Endpoint not found"})

    def do_PUT(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path or "/"
        if path.startswith("/api/overrides/"):
            service_id = unquote(path[len("/api/overrides/") :]).strip("/")
            try:
                body = self._read_json_body()
                saved = self.server.engine.save_override(service_id, body)
                snap = self.server.runner.trigger_scan(force=False)
                self._send_json(HTTPStatus.OK, {"override": saved, "snapshot": snap})
            except PermissionError as exc:
                self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
            except ValueError as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
            return
        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Endpoint not found"})

    def do_DELETE(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path or "/"
        if path.startswith("/api/overrides/"):
            service_id = unquote(path[len("/api/overrides/") :]).strip("/")
            try:
                removed = self.server.engine.delete_override(service_id)
                snap = self.server.runner.trigger_scan(force=False)
                self._send_json(HTTPStatus.OK, {"removed": removed, "snapshot": snap})
            except PermissionError as exc:
                self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
            return
        if path.startswith("/api/custom/"):
            custom_id = unquote(path[len("/api/custom/") :]).strip("/")
            try:
                removed = self.server.engine.delete_custom_service(custom_id)
                snap = self.server.runner.trigger_scan(force=False)
                self._send_json(HTTPStatus.OK, {"removed": removed, "snapshot": snap})
            except PermissionError as exc:
                self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
            return
        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Endpoint not found"})


def create_servers(
    config: LandingConfig,
    engine: DiscoveryEngine,
    runner: BackgroundDiscoveryRunner,
    bind_host: str = "0.0.0.0",
) -> list[LandingHTTPServer]:
    """Instantiate configured HTTP and/or HTTPS listeners."""
    servers: list[LandingHTTPServer] = []
    if config.http_port > 0:
        http_srv = LandingHTTPServer(
            (bind_host, config.http_port), LandingRequestHandler, engine, runner, ssl_context=None
        )
        servers.append(http_srv)

    if config.https_port > 0:
        cert_path = Path(config.tls_cert)
        key_path = Path(config.tls_key)
        if cert_path.is_file() and key_path.is_file():
            ssl_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ssl_ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            ssl_ctx.load_cert_chain(certfile=str(cert_path), keyfile=str(key_path))
            https_srv = LandingHTTPServer(
                (bind_host, config.https_port), LandingRequestHandler, engine, runner, ssl_context=ssl_ctx
            )
            servers.append(https_srv)
        else:
            LOGGER.warning("TLS certificate/key not found (%s, %s); HTTPS listener disabled.", cert_path, key_path)

    if not servers:
        raise RuntimeError("No HTTP or HTTPS listener could be initialized.")
    return servers


def main() -> int:
    logging.basicConfig(
        level=os.environ.get("LOG_LEVEL", "INFO").upper(),
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )
    config = LandingConfig.from_env()
    engine = DiscoveryEngine(config)
    runner = BackgroundDiscoveryRunner(engine)
    runner.start(wait_initial=True, timeout=8.0)

    servers = create_servers(config, engine, runner)
    threads: list[threading.Thread] = []
    for srv in servers:
        proto = "HTTPS" if srv.is_tls else "HTTP"
        LOGGER.info("Listening on %s :%d (PVE host: %s:%d)", proto, srv.server_port, config.pve_host, config.pve_port)
        t = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.5}, daemon=True)
        t.start()
        threads.append(t)

    stop_event = threading.Event()

    def _handle_signal(signum: int, _frame: Any) -> None:
        LOGGER.info("Received signal %d; shutting down gracefully...", signum)
        stop_event.set()

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    try:
        while not stop_event.is_set():
            time.sleep(0.5)
    finally:
        for srv in servers:
            srv.shutdown()
            srv.server_close()
        runner.stop()
        LOGGER.info("Shutdown complete.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
__PVE_LANDING_EOF_SERVER_PY__
  cat <<'__PVE_LANDING_EOF_STATIC_INDEX_HTML__' >"${APP_DIR}/app/static/index.html"
<!DOCTYPE html>
<html lang="en" data-theme="dark">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Proxmox Homelab — Landing Page</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg" />
  <link rel="stylesheet" href="/static/styles.css" />
</head>
<body>
  <div class="bg-glow" aria-hidden="true"></div>

  <div class="page-shell">
    <header class="hero">
      <div class="hero-left">
        <div class="brand-mark" aria-hidden="true">
          <svg viewBox="0 0 32 32" width="24" height="24" fill="none">
            <path d="M6 9l9 7-9 7" stroke="#f97316" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>
            <path d="M26 9l-9 7 9 7" stroke="#38bdf8" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>
          </svg>
        </div>
        <div class="brand-text">
          <div class="brand-row">
            <h1 id="host-title">Proxmox Homelab</h1>
            <span id="pve-version-badge" class="chip chip-muted">PVE</span>
          </div>
          <p class="subtitle">
            <span id="host-node-meta">Connecting to Proxmox VE…</span>
          </p>
        </div>
      </div>

      <div class="hero-right">
        <div class="telemetry-strip" aria-label="Host telemetry">
          <div class="metric">
            <span class="metric-label">CPU</span>
            <span id="host-cpu" class="metric-value">--%</span>
          </div>
          <div class="metric-sep"></div>
          <div class="metric">
            <span class="metric-label">RAM</span>
            <span id="host-ram" class="metric-value">-- / --</span>
          </div>
          <div class="metric-sep"></div>
          <div class="metric">
            <span class="metric-label">Uptime</span>
            <span id="host-uptime" class="metric-value">--</span>
          </div>
        </div>

        <a id="proxmox-link" class="btn btn-primary" href="/proxmox" target="_blank" rel="noopener noreferrer">
          <span>Open Proxmox VE</span>
          <svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2">
            <path d="M7 13L13 7M8 7h5v5" stroke-linecap="round" stroke-linejoin="round"/>
          </svg>
        </a>
      </div>
    </header>

    <section class="toolbar" aria-label="Filters and actions">
      <div class="search-box">
        <svg class="search-icon" viewBox="0 0 20 20" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2">
          <circle cx="9" cy="9" r="6"/>
          <path d="M13.5 13.5L17 17" stroke-linecap="round"/>
        </svg>
        <input id="search-input" type="search" placeholder="Search services, IPs, ports, or IDs…" autocomplete="off" />
        <kbd class="kbd-hint" aria-hidden="true">/</kbd>
      </div>

      <div class="filter-group" role="tablist" aria-label="Filter by status">
        <button class="filter-pill active" data-filter="all" role="tab" aria-selected="true">
          All <span id="count-all" class="pill-count">0</span>
        </button>
        <button class="filter-pill" data-filter="online" role="tab" aria-selected="false">
          <span class="dot dot-online"></span>
          Running <span id="count-online" class="pill-count">0</span>
        </button>
        <button class="filter-pill" data-filter="offline" role="tab" aria-selected="false">
          <span class="dot dot-offline"></span>
          Offline <span id="count-offline" class="pill-count">0</span>
        </button>
      </div>

      <div class="action-group">
        <button id="btn-rescan" class="btn btn-ghost" type="button" title="Rescan containers, VMs, and ports now">
          <svg id="rescan-icon" viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2">
            <path d="M16.5 10a6.5 6.5 0 11-1.9-4.6L16.5 7M16.5 3.5V7H13" stroke-linecap="round" stroke-linejoin="round"/>
          </svg>
          <span>Rescan</span>
        </button>
        <button id="btn-add-custom" class="btn btn-ghost" type="button" title="Add an external LAN service">
          <svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2">
            <path d="M10 4v12M4 10h12" stroke-linecap="round"/>
          </svg>
          <span>Add Link</span>
        </button>
        <button id="btn-show-hidden" class="btn btn-ghost hidden" type="button" title="Toggle hidden services">
          Hidden (<span id="count-hidden">0</span>)
        </button>
        <button id="btn-theme" class="btn btn-icon" type="button" title="Switch light / dark theme" aria-label="Switch theme">
          <svg id="theme-icon" viewBox="0 0 20 20" width="16" height="16" fill="none" stroke="currentColor" stroke-width="1.8">
            <circle cx="10" cy="10" r="4"/>
            <path d="M10 2v2M10 16v2M2 10h2M16 10h2M4.3 4.3l1.4 1.4M14.3 14.3l1.4 1.4M15.7 4.3l-1.4 1.4M5.7 14.3l-1.4 1.4" stroke-linecap="round"/>
          </svg>
        </button>
      </div>
    </section>

    <div id="error-banner" class="banner banner-warn hidden" role="alert">
      <span id="error-banner-text"></span>
    </div>

    <main id="content-root">
      <section id="online-section" class="service-section">
        <div class="section-header">
          <div class="section-title-group">
            <span class="dot dot-online pulse"></span>
            <h2>Active Services</h2>
            <span id="section-online-count" class="section-badge">0</span>
          </div>
          <span class="section-hint">Redirects automatically enabled for live services</span>
        </div>
        <div id="online-grid" class="card-grid"></div>
      </section>

      <section id="running-noweb-section" class="service-section hidden">
        <div class="section-header">
          <div class="section-title-group">
            <span class="dot dot-amber"></span>
            <h2>Running Without Web UI</h2>
            <span id="section-noweb-count" class="section-badge">0</span>
          </div>
          <span class="section-hint">Online guests with no detected HTTP/HTTPS port</span>
        </div>
        <div id="noweb-grid" class="card-grid"></div>
      </section>

      <section id="offline-section" class="service-section">
        <div class="section-header section-header-collapsible" id="offline-toggle" role="button" tabindex="0" aria-expanded="true">
          <div class="section-title-group">
            <span class="dot dot-offline"></span>
            <h2>Offline Services</h2>
            <span id="section-offline-count" class="section-badge">0</span>
          </div>
          <div class="section-right">
            <span class="section-hint">Disabled while powered off</span>
            <svg id="offline-chevron" class="chevron" viewBox="0 0 20 20" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2">
              <path d="M6 8l4 4 4-4" stroke-linecap="round" stroke-linejoin="round"/>
            </svg>
          </div>
        </div>
        <div id="offline-grid" class="card-grid"></div>
      </section>

      <div id="empty-state" class="empty-state hidden">
        <p id="empty-state-msg">No matching services found.</p>
      </div>
    </main>

    <footer class="footer">
      <div class="footer-left">
        <span class="live-indicator"><span class="dot dot-online"></span>Auto-discovery active</span>
        <span class="footer-sep">·</span>
        <span id="last-updated">Scanning…</span>
      </div>
      <div class="footer-right">
        <span>Quick redirect: <code id="quick-redirect-hint">/go/&lt;service&gt;</code> or <code>/&lt;service&gt;</code></span>
      </div>
    </footer>
  </div>

  <!-- Customize / Override Modal -->
  <dialog id="edit-modal" class="modal">
    <form id="edit-form" class="modal-card" method="dialog">
      <div class="modal-header">
        <div>
          <h3 id="edit-modal-title">Customize Service</h3>
          <p id="edit-modal-subtitle" class="modal-subtitle"></p>
        </div>
        <button type="button" class="btn btn-icon modal-close" data-close-modal="edit-modal" aria-label="Close">✕</button>
      </div>
      <input type="hidden" id="edit-service-id" />
      <div class="form-grid">
        <label class="field">
          <span>Display Name</span>
          <input type="text" id="edit-name" maxlength="80" placeholder="Auto-detected" />
        </label>
        <label class="field">
          <span>Category</span>
          <input type="text" id="edit-category" maxlength="40" placeholder="Auto-detected" />
        </label>
        <label class="field field-full">
          <span>Custom URL Override (optional)</span>
          <input type="url" id="edit-url" placeholder="e.g. https://192.168.50.120:8096/" />
          <small>Leave blank to use automatic IP &amp; port discovery.</small>
        </label>
        <label class="field">
          <span>Custom Port (optional)</span>
          <input type="number" id="edit-port" min="1" max="65535" placeholder="Auto" />
        </label>
        <label class="field">
          <span>Path (optional)</span>
          <input type="text" id="edit-path" placeholder="/" />
        </label>
        <label class="field">
          <span>Redirect Slug</span>
          <input type="text" id="edit-slug" maxlength="63" placeholder="Auto" />
        </label>
        <label class="field field-checkbox">
          <input type="checkbox" id="edit-hidden" />
          <span>Hide this service from dashboard</span>
        </label>
      </div>
      <p class="modal-tip">
        Tip: You can also configure services directly in Proxmox VM/CT Notes using
        <code>landing.port=8080</code>, <code>landing.path=/admin/</code>, or <code>landing.hidden=true</code>.
      </p>
      <div class="modal-footer">
        <button type="button" id="btn-reset-override" class="btn btn-danger-ghost">Reset to Auto</button>
        <div class="modal-footer-right">
          <button type="button" class="btn btn-ghost" data-close-modal="edit-modal">Cancel</button>
          <button type="submit" class="btn btn-primary">Save &amp; Rescan</button>
        </div>
      </div>
    </form>
  </dialog>

  <!-- Add External Link Modal -->
  <dialog id="custom-modal" class="modal">
    <form id="custom-form" class="modal-card" method="dialog">
      <div class="modal-header">
        <div>
          <h3>Add External LAN Service</h3>
          <p class="modal-subtitle">Add a router, NAS, or network appliance — its reachability is probed live too.</p>
        </div>
        <button type="button" class="btn btn-icon modal-close" data-close-modal="custom-modal" aria-label="Close">✕</button>
      </div>
      <div class="form-grid">
        <label class="field">
          <span>Service Name</span>
          <input type="text" id="custom-name" maxlength="80" required placeholder="e.g. UDM Pro" />
        </label>
        <label class="field">
          <span>Category</span>
          <input type="text" id="custom-category" maxlength="40" value="Networking & DNS" />
        </label>
        <label class="field field-full">
          <span>Service URL</span>
          <input type="url" id="custom-url" required placeholder="https://192.168.50.1/" />
        </label>
        <label class="field">
          <span>Shortcut Slug (optional)</span>
          <input type="text" id="custom-slug" maxlength="63" placeholder="e.g. router" />
        </label>
      </div>
      <div class="modal-footer">
        <span></span>
        <div class="modal-footer-right">
          <button type="button" class="btn btn-ghost" data-close-modal="custom-modal">Cancel</button>
          <button type="submit" class="btn btn-primary">Add Service</button>
        </div>
      </div>
    </form>
  </dialog>

  <div id="toast" class="toast" role="status" aria-live="polite"></div>

  <script src="/static/app.js" defer></script>
</body>
</html>
__PVE_LANDING_EOF_STATIC_INDEX_HTML__
  cat <<'__PVE_LANDING_EOF_STATIC_STYLES_CSS__' >"${APP_DIR}/app/static/styles.css"
/* Proxmox VE Dynamic Landing Page — Modern Dark/Light Homelab UI */

:root {
  --bg: #0b0f17;
  --bg-elevated: rgba(17, 24, 39, 0.82);
  --bg-card: rgba(19, 27, 43, 0.88);
  --bg-card-hover: rgba(26, 36, 56, 0.96);
  --bg-disabled: rgba(15, 22, 36, 0.45);
  --bg-input: rgba(15, 23, 42, 0.9);
  --border: rgba(148, 163, 184, 0.16);
  --border-strong: rgba(148, 163, 184, 0.28);
  --border-disabled: rgba(148, 163, 184, 0.12);
  --text: #f1f5f9;
  --text-muted: #94a3b8;
  --text-dim: #64748b;
  --accent: #e57000;
  --accent-hover: #f97316;
  --online: #10b981;
  --online-bg: rgba(16, 185, 129, 0.14);
  --amber: #f59e0b;
  --amber-bg: rgba(245, 158, 11, 0.14);
  --offline: #64748b;
  --offline-bg: rgba(100, 116, 139, 0.14);
  --danger: #ef4444;
  --shadow: 0 12px 32px rgba(0, 0, 0, 0.34);
  --shadow-hover: 0 18px 40px rgba(0, 0, 0, 0.48);
  --radius: 16px;
  --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
  --sans: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Roboto, Helvetica, Arial, sans-serif;
}

[data-theme="light"] {
  --bg: #f1f5f9;
  --bg-elevated: rgba(255, 255, 255, 0.88);
  --bg-card: #ffffff;
  --bg-card-hover: #ffffff;
  --bg-disabled: rgba(241, 245, 249, 0.72);
  --bg-input: #ffffff;
  --border: rgba(15, 23, 42, 0.11);
  --border-strong: rgba(15, 23, 42, 0.22);
  --border-disabled: rgba(15, 23, 42, 0.12);
  --text: #0f172a;
  --text-muted: #475569;
  --text-dim: #94a3b8;
  --online-bg: rgba(16, 185, 129, 0.12);
  --amber-bg: rgba(245, 158, 11, 0.14);
  --offline-bg: rgba(100, 116, 139, 0.12);
  --shadow: 0 8px 24px rgba(15, 23, 42, 0.06);
  --shadow-hover: 0 14px 32px rgba(15, 23, 42, 0.11);
}

*, *::before, *::after {
  box-sizing: border-box;
}

html, body {
  margin: 0;
  padding: 0;
  min-height: 100%;
  background: var(--bg);
  color: var(--text);
  font-family: var(--sans);
  -webkit-font-smoothing: antialiased;
}

.bg-glow {
  position: fixed;
  inset: 0;
  pointer-events: none;
  z-index: 0;
  background:
    radial-gradient(800px 420px at 14% -5%, rgba(229, 112, 0, 0.13), transparent 70%),
    radial-gradient(700px 400px at 88% 0%, rgba(56, 189, 248, 0.1), transparent 68%);
}

[data-theme="light"] .bg-glow {
  background:
    radial-gradient(800px 420px at 14% -5%, rgba(229, 112, 0, 0.09), transparent 70%),
    radial-gradient(700px 400px at 88% 0%, rgba(56, 189, 248, 0.08), transparent 68%);
}

.page-shell {
  position: relative;
  z-index: 1;
  max-width: 1280px;
  margin: 0 auto;
  padding: 28px 24px 40px;
  display: flex;
  flex-direction: column;
  min-height: 100vh;
  gap: 22px;
}

/* Header / Hero */
.hero {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 18px;
  padding: 20px 24px;
  background: var(--bg-elevated);
  border: 1px solid var(--border);
  border-radius: 20px;
  backdrop-filter: blur(14px);
  box-shadow: var(--shadow);
}

.hero-left {
  display: flex;
  align-items: center;
  gap: 14px;
}

.brand-mark {
  width: 48px;
  height: 48px;
  border-radius: 14px;
  display: grid;
  place-items: center;
  background: linear-gradient(135deg, rgba(229, 112, 0, 0.18), rgba(56, 189, 248, 0.15));
  border: 1px solid rgba(249, 115, 22, 0.3);
  flex-shrink: 0;
}

.brand-row {
  display: flex;
  align-items: center;
  gap: 10px;
  flex-wrap: wrap;
}

.brand-text h1 {
  margin: 0;
  font-size: 22px;
  font-weight: 700;
  letter-spacing: -0.025em;
}

.subtitle {
  margin: 4px 0 0;
  font-size: 13px;
  color: var(--text-muted);
  font-family: var(--mono);
}

.hero-right {
  display: flex;
  align-items: center;
  gap: 14px;
  flex-wrap: wrap;
}

.telemetry-strip {
  display: flex;
  align-items: center;
  gap: 14px;
  padding: 8px 14px;
  border-radius: 12px;
  background: var(--bg-input);
  border: 1px solid var(--border);
}

.metric {
  display: flex;
  flex-direction: column;
  gap: 1px;
}

.metric-label {
  font-size: 10px;
  text-transform: uppercase;
  letter-spacing: 0.08em;
  color: var(--text-dim);
  font-weight: 600;
}

.metric-value {
  font-family: var(--mono);
  font-size: 12.5px;
  font-weight: 600;
  color: var(--text);
}

.metric-sep {
  width: 1px;
  height: 24px;
  background: var(--border);
}

/* Buttons & Chips */
.btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 7px;
  padding: 9px 14px;
  border-radius: 11px;
  font-size: 13.5px;
  font-weight: 600;
  font-family: var(--sans);
  cursor: pointer;
  text-decoration: none;
  border: 1px solid transparent;
  transition: transform 0.14s ease, background 0.14s ease, border-color 0.14s ease, opacity 0.14s ease;
  white-space: nowrap;
}

.btn:active {
  transform: scale(0.98);
}

.btn-primary {
  background: linear-gradient(135deg, var(--accent), var(--accent-hover));
  color: #ffffff;
  box-shadow: 0 6px 18px rgba(229, 112, 0, 0.28);
}

.btn-primary:hover {
  transform: translateY(-1px);
  filter: brightness(1.06);
}

.btn-ghost {
  background: var(--bg-elevated);
  color: var(--text);
  border-color: var(--border);
}

.btn-ghost:hover {
  border-color: var(--border-strong);
  background: var(--bg-card-hover);
}

.btn-icon {
  padding: 9px;
  background: var(--bg-elevated);
  color: var(--text-muted);
  border-color: var(--border);
}

.btn-icon:hover {
  color: var(--text);
  border-color: var(--border-strong);
}

.btn-danger-ghost {
  background: transparent;
  color: #f87171;
  border-color: rgba(239, 68, 68, 0.3);
}

.btn-danger-ghost:hover {
  background: rgba(239, 68, 68, 0.12);
}

.chip {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  padding: 3px 9px;
  border-radius: 999px;
  font-size: 11px;
  font-weight: 600;
  letter-spacing: 0.03em;
}

.chip-muted {
  background: var(--offline-bg);
  color: var(--text-muted);
  border: 1px solid var(--border);
}

/* Toolbar */
.toolbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 12px;
}

.search-box {
  position: relative;
  flex: 1 1 260px;
  min-width: 220px;
}

.search-icon {
  position: absolute;
  left: 13px;
  top: 50%;
  transform: translateY(-50%);
  color: var(--text-dim);
  pointer-events: none;
}

#search-input {
  width: 100%;
  padding: 10px 36px 10px 38px;
  border-radius: 12px;
  border: 1px solid var(--border);
  background: var(--bg-input);
  color: var(--text);
  font-size: 14px;
  outline: none;
  transition: border-color 0.15s ease, box-shadow 0.15s ease;
}

#search-input:focus {
  border-color: var(--accent);
  box-shadow: 0 0 0 3px rgba(229, 112, 0, 0.16);
}

.kbd-hint {
  position: absolute;
  right: 11px;
  top: 50%;
  transform: translateY(-50%);
  padding: 2px 6px;
  border-radius: 5px;
  font-size: 11px;
  font-family: var(--mono);
  color: var(--text-dim);
  border: 1px solid var(--border);
  pointer-events: none;
}

.filter-group {
  display: inline-flex;
  align-items: center;
  padding: 4px;
  border-radius: 12px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  gap: 4px;
}

.filter-pill {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  padding: 6px 12px;
  border-radius: 8px;
  border: none;
  background: transparent;
  color: var(--text-muted);
  font-size: 13px;
  font-weight: 600;
  cursor: pointer;
  transition: background 0.14s ease, color 0.14s ease;
}

.filter-pill:hover {
  color: var(--text);
}

.filter-pill.active {
  background: var(--bg-card-hover);
  color: var(--text);
  box-shadow: 0 1px 4px rgba(0, 0, 0, 0.22);
}

[data-theme="light"] .filter-pill.active {
  background: #e2e8f0;
  box-shadow: none;
}

.pill-count {
  font-family: var(--mono);
  font-size: 11.5px;
  padding: 1px 6px;
  border-radius: 999px;
  background: rgba(148, 163, 184, 0.14);
}

.action-group {
  display: flex;
  align-items: center;
  gap: 8px;
  margin-left: auto;
}

/* Status Dots */
.dot {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  display: inline-block;
  flex-shrink: 0;
}

.dot-online {
  background: var(--online);
  box-shadow: 0 0 8px rgba(16, 185, 129, 0.65);
}

.dot-amber {
  background: var(--amber);
}

.dot-offline {
  background: transparent;
  border: 2px solid var(--offline);
}

@keyframes pulse-ring {
  0%, 100% { box-shadow: 0 0 0 0 rgba(16, 185, 129, 0.55); }
  50% { box-shadow: 0 0 0 5px rgba(16, 185, 129, 0); }
}

.pulse {
  animation: pulse-ring 2.4s infinite;
}

@keyframes spin {
  from { transform: rotate(0deg); }
  to { transform: rotate(360deg); }
}

.spinning {
  animation: spin 0.8s linear infinite;
}

/* Banners */
.banner {
  padding: 12px 16px;
  border-radius: 12px;
  font-size: 13.5px;
  display: flex;
  align-items: center;
  gap: 10px;
}

.banner-warn {
  background: rgba(245, 158, 11, 0.12);
  border: 1px solid rgba(245, 158, 11, 0.35);
  color: #fbbf24;
}

[data-theme="light"] .banner-warn {
  color: #b45309;
}

/* Sections */
#content-root {
  flex: 1;
  display: flex;
  flex-direction: column;
  gap: 28px;
}

.service-section {
  display: flex;
  flex-direction: column;
  gap: 14px;
}

.section-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 2px 4px;
}

.section-header-collapsible {
  cursor: pointer;
  user-select: none;
  border-radius: 10px;
  padding: 6px 8px;
  margin: -6px -8px;
  transition: background 0.14s ease;
}

.section-header-collapsible:hover {
  background: rgba(148, 163, 184, 0.08);
}

.section-title-group {
  display: flex;
  align-items: center;
  gap: 10px;
}

.section-title-group h2 {
  margin: 0;
  font-size: 15px;
  font-weight: 700;
  letter-spacing: 0.01em;
}

.section-badge {
  font-family: var(--mono);
  font-size: 11.5px;
  font-weight: 600;
  padding: 2px 8px;
  border-radius: 999px;
  background: rgba(148, 163, 184, 0.14);
  color: var(--text-muted);
}

.section-right {
  display: flex;
  align-items: center;
  gap: 10px;
}

.section-hint {
  font-size: 12.5px;
  color: var(--text-dim);
}

.chevron {
  color: var(--text-muted);
  transition: transform 0.2s ease;
}

.collapsed .chevron {
  transform: rotate(-90deg);
}

/* Card Grid */
.card-grid {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(310px, 1fr));
  gap: 16px;
}

.card-grid.is-collapsed {
  display: none;
}

/* Service Card */
.service-card {
  position: relative;
  display: flex;
  flex-direction: column;
  gap: 14px;
  padding: 18px;
  border-radius: var(--radius);
  background: var(--bg-card);
  border: 1px solid var(--border);
  box-shadow: var(--shadow);
  transition: transform 0.16s ease, border-color 0.16s ease, box-shadow 0.16s ease, background 0.16s ease;
  overflow: hidden;
}

.service-card.is-online:hover {
  transform: translateY(-2px);
  background: var(--bg-card-hover);
  border-color: rgba(16, 185, 129, 0.45);
  box-shadow: var(--shadow-hover);
}

.service-card.is-noweb {
  border-color: rgba(245, 158, 11, 0.26);
}

.service-card.is-offline {
  background: var(--bg-disabled);
  border: 1px dashed var(--border-disabled);
  box-shadow: none;
  opacity: 0.68;
}

.service-card.is-offline:hover {
  opacity: 0.84;
}

.card-top {
  display: flex;
  align-items: flex-start;
  gap: 13px;
}

.service-icon {
  width: 44px;
  height: 44px;
  border-radius: 12px;
  display: grid;
  place-items: center;
  flex-shrink: 0;
  border: 1px solid rgba(255, 255, 255, 0.08);
}

.service-card.is-offline .service-icon {
  filter: grayscale(0.9);
  opacity: 0.65;
}

.card-heading {
  flex: 1;
  min-width: 0;
}

.card-title-row {
  display: flex;
  align-items: center;
  gap: 8px;
}

.card-title {
  margin: 0;
  font-size: 16px;
  font-weight: 700;
  letter-spacing: -0.015em;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.card-subtitle {
  margin: 3px 0 0;
  font-size: 12.5px;
  color: var(--text-muted);
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.card-badges {
  display: flex;
  flex-direction: column;
  align-items: flex-end;
  gap: 5px;
  flex-shrink: 0;
}

.status-pill {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 3px 9px;
  border-radius: 999px;
  font-size: 11px;
  font-weight: 600;
}

.status-pill.online {
  background: var(--online-bg);
  color: #34d399;
}

[data-theme="light"] .status-pill.online {
  color: #047857;
}

.status-pill.noweb {
  background: var(--amber-bg);
  color: #fbbf24;
}

[data-theme="light"] .status-pill.noweb {
  color: #b45309;
}

.status-pill.offline {
  background: var(--offline-bg);
  color: var(--text-dim);
}

.latency {
  font-family: var(--mono);
  font-size: 10.5px;
  color: var(--text-dim);
}

/* Primary Redirect Target Row */
.target-bar {
  display: flex;
  align-items: center;
  gap: 8px;
}

.target-link {
  flex: 1;
  min-width: 0;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 9px 12px;
  border-radius: 10px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  color: var(--text);
  text-decoration: none;
  font-family: var(--mono);
  font-size: 12.5px;
  transition: border-color 0.14s ease, background 0.14s ease;
}

.target-link:hover {
  border-color: var(--accent);
  background: rgba(229, 112, 0, 0.08);
}

.target-link-text {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.target-disabled {
  flex: 1;
  min-width: 0;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 9px 12px;
  border-radius: 10px;
  background: rgba(15, 23, 42, 0.35);
  border: 1px solid var(--border-disabled);
  color: var(--text-dim);
  font-family: var(--mono);
  font-size: 12px;
  cursor: not-allowed;
  user-select: none;
}

[data-theme="light"] .target-disabled {
  background: rgba(226, 232, 240, 0.55);
}

.mini-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 34px;
  height: 34px;
  border-radius: 9px;
  border: 1px solid var(--border);
  background: var(--bg-input);
  color: var(--text-muted);
  cursor: pointer;
  flex-shrink: 0;
  transition: color 0.14s ease, border-color 0.14s ease, background 0.14s ease;
}

.mini-btn:hover {
  color: var(--text);
  border-color: var(--border-strong);
}

/* Secondary Endpoints */
.alt-ports {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
}

.port-chip {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  padding: 3px 8px;
  border-radius: 7px;
  font-family: var(--mono);
  font-size: 11px;
  text-decoration: none;
  color: var(--text-muted);
  background: rgba(148, 163, 184, 0.1);
  border: 1px solid var(--border);
  transition: border-color 0.14s ease, color 0.14s ease;
}

.port-chip:hover {
  color: var(--text);
  border-color: var(--accent);
}

/* Card Footer Metadata */
.card-meta {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding-top: 10px;
  border-top: 1px solid var(--border);
  font-size: 11.5px;
  color: var(--text-dim);
}

.meta-tags {
  display: flex;
  align-items: center;
  gap: 6px;
  flex-wrap: wrap;
  min-width: 0;
}

.id-tag {
  font-family: var(--mono);
  font-size: 11px;
  font-weight: 600;
  padding: 2px 7px;
  border-radius: 6px;
  background: rgba(148, 163, 184, 0.12);
  color: var(--text-muted);
}

.lock-tag {
  font-family: var(--mono);
  font-size: 10.5px;
  padding: 2px 7px;
  border-radius: 6px;
  background: rgba(245, 158, 11, 0.14);
  color: #fbbf24;
}

.slug-hint {
  font-family: var(--mono);
  font-size: 11px;
  color: var(--text-dim);
}

.meta-right {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-shrink: 0;
}

.usage-text {
  font-family: var(--mono);
  font-size: 11px;
}

.edit-trigger {
  background: transparent;
  border: none;
  color: var(--text-dim);
  cursor: pointer;
  padding: 4px;
  border-radius: 6px;
  display: inline-flex;
  align-items: center;
  transition: color 0.14s ease, background 0.14s ease;
}

.edit-trigger:hover {
  color: var(--text);
  background: rgba(148, 163, 184, 0.14);
}

/* Empty State & Footer */
.empty-state {
  text-align: center;
  padding: 52px 20px;
  border-radius: 16px;
  border: 1px dashed var(--border-strong);
  color: var(--text-muted);
}

.footer {
  margin-top: auto;
  padding-top: 18px;
  border-top: 1px solid var(--border);
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  font-size: 12.5px;
  color: var(--text-dim);
}

.footer-left {
  display: flex;
  align-items: center;
  gap: 8px;
}

.live-indicator {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  color: var(--text-muted);
}

.footer code {
  font-family: var(--mono);
  font-size: 12px;
  padding: 2px 6px;
  border-radius: 5px;
  background: rgba(148, 163, 184, 0.12);
  color: var(--text-muted);
}

/* Modals */
.modal {
  padding: 0;
  border: none;
  background: transparent;
  color: var(--text);
  max-width: 540px;
  width: calc(100% - 32px);
}

.modal::backdrop {
  background: rgba(2, 6, 23, 0.72);
  backdrop-filter: blur(5px);
}

.modal-card {
  background: #111827;
  border: 1px solid var(--border-strong);
  border-radius: 18px;
  padding: 24px;
  display: flex;
  flex-direction: column;
  gap: 18px;
  box-shadow: 0 28px 70px rgba(0, 0, 0, 0.55);
}

[data-theme="light"] .modal-card {
  background: #ffffff;
}

.modal-header {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 12px;
}

.modal-header h3 {
  margin: 0;
  font-size: 18px;
}

.modal-subtitle {
  margin: 4px 0 0;
  font-size: 12.5px;
  color: var(--text-muted);
}

.form-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 12px;
}

.field {
  display: flex;
  flex-direction: column;
  gap: 6px;
  font-size: 12.5px;
  color: var(--text-muted);
}

.field-full {
  grid-column: 1 / -1;
}

.field input[type="text"],
.field input[type="url"],
.field input[type="number"] {
  padding: 9px 11px;
  border-radius: 10px;
  border: 1px solid var(--border-strong);
  background: var(--bg-input);
  color: var(--text);
  font-size: 13.5px;
  outline: none;
}

.field input:focus {
  border-color: var(--accent);
}

.field small {
  font-size: 11.5px;
  color: var(--text-dim);
}

.field-checkbox {
  flex-direction: row;
  align-items: center;
  gap: 8px;
  align-self: end;
  padding-bottom: 8px;
  cursor: pointer;
}

.modal-tip {
  margin: 0;
  padding: 10px 12px;
  border-radius: 10px;
  background: rgba(148, 163, 184, 0.08);
  font-size: 12px;
  color: var(--text-muted);
  line-height: 1.5;
}

.modal-tip code {
  font-family: var(--mono);
  font-size: 11.5px;
  color: var(--text);
}

.modal-footer {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  padding-top: 4px;
}

.modal-footer-right {
  display: flex;
  gap: 8px;
}

/* Toast */
.toast {
  position: fixed;
  bottom: 24px;
  right: 24px;
  z-index: 50;
  padding: 10px 16px;
  border-radius: 11px;
  background: #1e293b;
  color: #f8fafc;
  border: 1px solid rgba(148, 163, 184, 0.25);
  box-shadow: 0 14px 30px rgba(0, 0, 0, 0.4);
  font-size: 13px;
  font-weight: 500;
  opacity: 0;
  transform: translateY(10px);
  pointer-events: none;
  transition: opacity 0.2s ease, transform 0.2s ease;
}

.toast.visible {
  opacity: 1;
  transform: translateY(0);
}

.hidden {
  display: none !important;
}

@media (max-width: 720px) {
  .page-shell {
    padding: 16px 14px 28px;
  }
  .hero {
    padding: 16px;
  }
  .telemetry-strip {
    width: 100%;
    justify-content: space-between;
  }
  .action-group {
    margin-left: 0;
    width: 100%;
  }
  .form-grid {
    grid-template-columns: 1fr;
  }
  .card-grid {
    grid-template-columns: 1fr;
  }
}
__PVE_LANDING_EOF_STATIC_STYLES_CSS__
  cat <<'__PVE_LANDING_EOF_STATIC_APP_JS__' >"${APP_DIR}/app/static/app.js"
/* Proxmox VE Dynamic Landing Page — Reactive Client (Zero Dependencies) */

(() => {
  "use strict";

  const POLL_INTERVAL_MS = 10000;

  const state = {
    snapshot: null,
    filter: "all",
    search: "",
    showHidden: false,
    offlineCollapsed: localStorage.getItem("pve_landing_offline_collapsed") === "1",
    rescanning: false,
    pollTimer: null,
  };

  // Crisp self-contained SVG icon paths (24x24 viewBox) — zero external icon CDN needed.
  const ICONS = {
    proxmox: '<path d="M5 7l7 5-7 5M19 7l-7 5 7 5" stroke="currentColor" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round"/>',
    home: '<path d="M3 10.5L12 3l9 7.5V20a1 1 0 01-1 1h-5v-6H9v6H4a1 1 0 01-1-1v-9.5z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/>',
    shield: '<path d="M12 3l7 3v5c0 4.5-3 8.3-7 10-4-1.7-7-5.5-7-10V6l7-3z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/><path d="M9.5 12l1.8 1.8 3.7-3.8" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    vpn: '<rect x="5" y="10" width="14" height="10" rx="2" stroke="currentColor" stroke-width="1.9"/><path d="M8 10V7a4 4 0 118 0v3" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"/><circle cx="12" cy="15" r="1.4" fill="currentColor"/>',
    media: '<rect x="3" y="5" width="18" height="14" rx="2.5" stroke="currentColor" stroke-width="1.9"/><path d="M10 9.5l5 2.5-5 2.5v-5z" fill="currentColor"/>',
    download: '<path d="M12 4v11m0 0l-4-4m4 4l4-4M4 17v2a1 1 0 001 1h14a1 1 0 001-1v-2" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    cloud: '<path d="M7 18h10a4 4 0 00.8-7.9A5.5 5.5 0 007.2 8.2 3.8 3.8 0 007 18z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/>',
    dashboard: '<rect x="3" y="3" width="7.5" height="7.5" rx="1.8" stroke="currentColor" stroke-width="1.9"/><rect x="13.5" y="3" width="7.5" height="7.5" rx="1.8" stroke="currentColor" stroke-width="1.9"/><rect x="3" y="13.5" width="7.5" height="7.5" rx="1.8" stroke="currentColor" stroke-width="1.9"/><rect x="13.5" y="13.5" width="7.5" height="7.5" rx="1.8" stroke="currentColor" stroke-width="1.9"/>',
    network: '<circle cx="12" cy="5" r="2.2" stroke="currentColor" stroke-width="1.9"/><circle cx="6" cy="18" r="2.2" stroke="currentColor" stroke-width="1.9"/><circle cx="18" cy="18" r="2.2" stroke="currentColor" stroke-width="1.9"/><path d="M12 7.2V12m0 0l-4.8 4.2M12 12l4.8 4.2" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"/>',
    activity: '<path d="M3 12h4l2.5-6 4 12 2.5-6H21" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    container: '<path d="M12 3l8 4.5v9L12 21l-8-4.5v-9L12 3z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/><path d="M12 12l8-4.5M12 12v9M12 12L4 7.5" stroke="currentColor" stroke-width="1.8"/>',
    vm: '<rect x="3" y="4" width="18" height="12" rx="2" stroke="currentColor" stroke-width="1.9"/><path d="M8 20h8M12 16v4" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"/>',
    server: '<rect x="4" y="4" width="16" height="6.5" rx="1.5" stroke="currentColor" stroke-width="1.9"/><rect x="4" y="13.5" width="16" height="6.5" rx="1.5" stroke="currentColor" stroke-width="1.9"/><circle cx="8" cy="7.25" r="1" fill="currentColor"/><circle cx="8" cy="16.75" r="1" fill="currentColor"/>',
    storage: '<ellipse cx="12" cy="6" rx="7" ry="3" stroke="currentColor" stroke-width="1.9"/><path d="M5 6v6c0 1.7 3.1 3 7 3s7-1.3 7-3V6M5 12v6c0 1.7 3.1 3 7 3s7-1.3 7-3v-6" stroke="currentColor" stroke-width="1.9"/>',
    backup: '<path d="M4 12a8 8 0 102.3-5.6L4 8.5M4 4v4.5h4.5M12 8v4l2.5 2" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    lock: '<rect x="5" y="10" width="14" height="10" rx="2" stroke="currentColor" stroke-width="1.9"/><path d="M8 10V7a4 4 0 118 0v3" stroke="currentColor" stroke-width="1.9"/>',
    photo: '<rect x="3" y="5" width="18" height="14" rx="2" stroke="currentColor" stroke-width="1.9"/><circle cx="8.5" cy="10" r="1.5" fill="currentColor"/><path d="M5 17l4.5-4.5 3.5 3 2.5-2.5L19 17" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>',
    code: '<path d="M8 8l-4 4 4 4M16 8l4 4-4 4M13.5 6l-3 12" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/>',
    document: '<path d="M6 3h8l4 4v14H6V3z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/><path d="M14 3v4h4M9 12h6M9 16h6" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/>',
    sync: '<path d="M4 12a8 8 0 0113.7-5.6L20 8.5M20 4v4.5h-4.5M20 12a8 8 0 01-13.7 5.6L4 15.5M4 20v-4.5h4.5" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>',
    camera: '<rect x="3" y="7" width="14" height="10" rx="2" stroke="currentColor" stroke-width="1.9"/><path d="M17 10.5l4-2.5v8l-4-2.5" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/>',
    flow: '<circle cx="6" cy="6" r="2.5" stroke="currentColor" stroke-width="1.9"/><circle cx="18" cy="18" r="2.5" stroke="currentColor" stroke-width="1.9"/><path d="M8.5 6H13a2 2 0 012 2v8a2 2 0 002 2" stroke="currentColor" stroke-width="1.9"/>',
    spark: '<path d="M12 3l2.2 6.8L21 12l-6.8 2.2L12 21l-2.2-6.8L3 12l6.8-2.2L12 3z" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"/>',
    globe: '<circle cx="12" cy="12" r="9" stroke="currentColor" stroke-width="1.9"/><path d="M3.5 12h17M12 3a13 13 0 010 18M12 3a13 13 0 000 18" stroke="currentColor" stroke-width="1.6"/>',
  };

  const els = {
    hostTitle: document.getElementById("host-title"),
    pveVersionBadge: document.getElementById("pve-version-badge"),
    hostNodeMeta: document.getElementById("host-node-meta"),
    hostCpu: document.getElementById("host-cpu"),
    hostRam: document.getElementById("host-ram"),
    hostUptime: document.getElementById("host-uptime"),
    proxmoxLink: document.getElementById("proxmox-link"),
    searchInput: document.getElementById("search-input"),
    countAll: document.getElementById("count-all"),
    countOnline: document.getElementById("count-online"),
    countOffline: document.getElementById("count-offline"),
    countHidden: document.getElementById("count-hidden"),
    btnRescan: document.getElementById("btn-rescan"),
    rescanIcon: document.getElementById("rescan-icon"),
    btnAddCustom: document.getElementById("btn-add-custom"),
    btnShowHidden: document.getElementById("btn-show-hidden"),
    btnTheme: document.getElementById("btn-theme"),
    errorBanner: document.getElementById("error-banner"),
    errorBannerText: document.getElementById("error-banner-text"),
    onlineSection: document.getElementById("online-section"),
    onlineGrid: document.getElementById("online-grid"),
    sectionOnlineCount: document.getElementById("section-online-count"),
    nowebSection: document.getElementById("running-noweb-section"),
    nowebGrid: document.getElementById("noweb-grid"),
    sectionNowebCount: document.getElementById("section-noweb-count"),
    offlineSection: document.getElementById("offline-section"),
    offlineGrid: document.getElementById("offline-grid"),
    offlineToggle: document.getElementById("offline-toggle"),
    sectionOfflineCount: document.getElementById("section-offline-count"),
    emptyState: document.getElementById("empty-state"),
    emptyStateMsg: document.getElementById("empty-state-msg"),
    lastUpdated: document.getElementById("last-updated"),
    editModal: document.getElementById("edit-modal"),
    editForm: document.getElementById("edit-form"),
    editModalTitle: document.getElementById("edit-modal-title"),
    editModalSubtitle: document.getElementById("edit-modal-subtitle"),
    editServiceId: document.getElementById("edit-service-id"),
    editName: document.getElementById("edit-name"),
    editCategory: document.getElementById("edit-category"),
    editUrl: document.getElementById("edit-url"),
    editPort: document.getElementById("edit-port"),
    editPath: document.getElementById("edit-path"),
    editSlug: document.getElementById("edit-slug"),
    editHidden: document.getElementById("edit-hidden"),
    btnResetOverride: document.getElementById("btn-reset-override"),
    customModal: document.getElementById("custom-modal"),
    customForm: document.getElementById("custom-form"),
    customName: document.getElementById("custom-name"),
    customCategory: document.getElementById("custom-category"),
    customUrl: document.getElementById("custom-url"),
    customSlug: document.getElementById("custom-slug"),
    toast: document.getElementById("toast"),
  };

  function showToast(message) {
    els.toast.textContent = message;
    els.toast.classList.add("visible");
    window.clearTimeout(showToast._timer);
    showToast._timer = window.setTimeout(() => {
      els.toast.classList.remove("visible");
    }, 2600);
  }

  function formatBytes(bytes) {
    if (!bytes || bytes <= 0) return "0 B";
    const units = ["B", "KB", "MB", "GB", "TB"];
    let val = bytes;
    let idx = 0;
    while (val >= 1024 && idx < units.length - 1) {
      val /= 1024;
      idx += 1;
    }
    return `${val.toFixed(val >= 10 || idx < 2 ? 0 : 1)} ${units[idx]}`;
  }

  function formatUptime(seconds) {
    if (!seconds || seconds <= 0) return "--";
    const days = Math.floor(seconds / 86400);
    const hours = Math.floor((seconds % 86400) / 3600);
    const mins = Math.floor((seconds % 3600) / 60);
    if (days > 0) return `${days}d ${hours}h`;
    if (hours > 0) return `${hours}h ${mins}m`;
    return `${mins}m`;
  }

  function formatDisplayAddress(svc) {
    if (svc.primary_url) {
      try {
        const u = new URL(svc.primary_url);
        const defaultPort = (u.protocol === "http:" && !u.port) || (u.protocol === "https:" && !u.port);
        const schemePrefix = u.protocol === "https:" ? "https://" : "";
        const portPart = defaultPort ? "" : `:${u.port}`;
        const pathPart = u.pathname && u.pathname !== "/" ? u.pathname : "";
        return `${schemePrefix}${u.hostname}${portPart}${pathPart}`;
      } catch (_err) {
        return svc.primary_url;
      }
    }
    if (svc.ip) return svc.ip;
    return "IP unknown";
  }

  function createSvgIcon(iconKey) {
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    svg.setAttribute("viewBox", "0 0 24 24");
    svg.setAttribute("width", "22");
    svg.setAttribute("height", "22");
    svg.setAttribute("fill", "none");
    svg.innerHTML = ICONS[iconKey] || ICONS.container;
    return svg;
  }

  function applyTheme(theme) {
    document.documentElement.setAttribute("data-theme", theme);
    localStorage.setItem("pve_landing_theme", theme);
  }

  function initTheme() {
    const saved = localStorage.getItem("pve_landing_theme");
    if (saved === "light" || saved === "dark") {
      applyTheme(saved);
    }
  }

  function matchesSearch(svc, q) {
    if (!q) return true;
    const haystack = [
      svc.display_name,
      svc.name,
      svc.slug,
      svc.category,
      svc.ip,
      svc.primary_url,
      svc.page_title,
      svc.vmid !== null && svc.vmid !== undefined ? String(svc.vmid) : "",
      ...(svc.tags || []),
    ]
      .filter(Boolean)
      .join(" ")
      .toLowerCase();
    return haystack.includes(q);
  }

  function buildServiceCard(svc, readOnly) {
    const isOnline = svc.state === "online";
    const isNoWeb = svc.state === "running_no_web";
    const isOffline = svc.state === "offline";

    const card = document.createElement("article");
    card.className = `service-card ${isOnline ? "is-online" : isNoWeb ? "is-noweb" : "is-offline"}`;
    if (isOffline) {
      card.setAttribute("aria-disabled", "true");
    }

    // Header row: icon, title/subtitle, status pill
    const top = document.createElement("div");
    top.className = "card-top";

    const iconWrap = document.createElement("div");
    iconWrap.className = "service-icon";
    const accent = /^#[0-9a-fA-F]{6}$/.test(svc.accent || "") ? svc.accent : "#6366f1";
    iconWrap.style.color = accent;
    iconWrap.style.background = `${accent}1f`;
    iconWrap.style.borderColor = `${accent}44`;
    iconWrap.appendChild(createSvgIcon(svc.icon));

    const heading = document.createElement("div");
    heading.className = "card-heading";

    const titleRow = document.createElement("div");
    titleRow.className = "card-title-row";

    const titleEl = document.createElement("h3");
    titleEl.className = "card-title";
    titleEl.textContent = svc.display_name || svc.name;
    titleEl.title = svc.display_name || svc.name;
    titleRow.appendChild(titleEl);

    const subtitleEl = document.createElement("p");
    subtitleEl.className = "card-subtitle";
    const usefulPageTitle =
      isOnline &&
      svc.page_title &&
      svc.page_title.toLowerCase() !== (svc.display_name || "").toLowerCase()
        ? svc.page_title
        : svc.category;
    subtitleEl.textContent = usefulPageTitle || "Service";
    subtitleEl.title = usefulPageTitle || "";

    heading.appendChild(titleRow);
    heading.appendChild(subtitleEl);

    const badges = document.createElement("div");
    badges.className = "card-badges";

    const statusPill = document.createElement("span");
    statusPill.className = `status-pill ${isOnline ? "online" : isNoWeb ? "noweb" : "offline"}`;
    const dot = document.createElement("span");
    dot.className = `dot ${isOnline ? "dot-online" : isNoWeb ? "dot-amber" : "dot-offline"}`;
    statusPill.appendChild(dot);
    statusPill.appendChild(
      document.createTextNode(isOnline ? "Online" : isNoWeb ? "No Web UI" : "Stopped")
    );
    badges.appendChild(statusPill);

    if (isOnline && svc.latency_ms) {
      const lat = document.createElement("span");
      lat.className = "latency";
      lat.textContent = `${svc.latency_ms} ms`;
      badges.appendChild(lat);
    }

    top.appendChild(iconWrap);
    top.appendChild(heading);
    top.appendChild(badges);
    card.appendChild(top);

    // Primary Redirect / Disabled Address Bar
    const targetBar = document.createElement("div");
    targetBar.className = "target-bar";

    const displayAddr = formatDisplayAddress(svc);

    if (isOnline && svc.redirect_enabled && svc.primary_url) {
      const link = document.createElement("a");
      link.className = "target-link";
      link.href = svc.redirect_path || `/go/${encodeURIComponent(svc.slug)}`;
      link.target = "_blank";
      link.rel = "noopener noreferrer";
      link.title = `Open ${svc.display_name} (${svc.primary_url})`;

      const textSpan = document.createElement("span");
      textSpan.className = "target-link-text";
      textSpan.textContent = displayAddr;

      const arrow = document.createElementNS("http://www.w3.org/2000/svg", "svg");
      arrow.setAttribute("viewBox", "0 0 20 20");
      arrow.setAttribute("width", "14");
      arrow.setAttribute("height", "14");
      arrow.setAttribute("fill", "none");
      arrow.setAttribute("stroke", "currentColor");
      arrow.setAttribute("stroke-width", "2");
      arrow.innerHTML = '<path d="M7 13L13 7M8 7h5v5" stroke-linecap="round" stroke-linejoin="round"/>';

      link.appendChild(textSpan);
      link.appendChild(arrow);
      targetBar.appendChild(link);

      const copyBtn = document.createElement("button");
      copyBtn.type = "button";
      copyBtn.className = "mini-btn";
      copyBtn.title = `Copy ${svc.primary_url}`;
      copyBtn.setAttribute("aria-label", "Copy URL");
      copyBtn.innerHTML =
        '<svg viewBox="0 0 20 20" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.8">' +
        '<rect x="7" y="7" width="9" height="9" rx="1.5"/>' +
        '<path d="M13 7V5.5A1.5 1.5 0 0011.5 4h-6A1.5 1.5 0 004 5.5v6A1.5 1.5 0 005.5 13H7"/>' +
        "</svg>";
      copyBtn.addEventListener("click", async () => {
        try {
          await navigator.clipboard.writeText(svc.primary_url);
          showToast(`Copied ${svc.primary_url}`);
        } catch (_err) {
          showToast(svc.primary_url);
        }
      });
      targetBar.appendChild(copyBtn);
    } else {
      const disabledBox = document.createElement("div");
      disabledBox.className = "target-disabled";
      disabledBox.setAttribute("aria-disabled", "true");

      const textSpan = document.createElement("span");
      textSpan.className = "target-link-text";
      textSpan.textContent = isNoWeb
        ? `${svc.ip || "Running"} · no HTTP/S port`
        : displayAddr;

      const labelSpan = document.createElement("span");
      labelSpan.textContent = isNoWeb ? "Unreachable" : "Disabled";
      disabledBox.appendChild(textSpan);
      disabledBox.appendChild(labelSpan);
      targetBar.appendChild(disabledBox);
    }

    card.appendChild(targetBar);

    // Secondary discovered live ports (e.g. :443 HTTPS on Pi-hole, :4357 Observer on HAOS)
    const extraEndpoints = isOnline
      ? (svc.endpoints || []).slice(1).filter((ep) => ep && ep.live)
      : [];
    if (extraEndpoints.length > 0) {
      const altRow = document.createElement("div");
      altRow.className = "alt-ports";
      for (const ep of extraEndpoints.slice(0, 3)) {
        const chip = document.createElement("a");
        chip.className = "port-chip";
        chip.href = `/go/${encodeURIComponent(svc.slug)}/${ep.port}`;
        chip.target = "_blank";
        chip.rel = "noopener noreferrer";
        chip.title = ep.title ? `${ep.title} (${ep.url})` : ep.url;
        chip.textContent = `${(ep.scheme || "http").toUpperCase()} :${ep.port}`;
        altRow.appendChild(chip);
      }
      card.appendChild(altRow);
    }

    // Footer metadata strip
    const meta = document.createElement("div");
    meta.className = "card-meta";

    const metaTags = document.createElement("div");
    metaTags.className = "meta-tags";

    const idTag = document.createElement("span");
    idTag.className = "id-tag";
    if (svc.kind === "lxc") {
      idTag.textContent = `CT ${svc.vmid}`;
    } else if (svc.kind === "qemu") {
      idTag.textContent = `VM ${svc.vmid}`;
    } else {
      idTag.textContent = "EXT";
    }
    metaTags.appendChild(idTag);

    if (svc.lock) {
      const lockTag = document.createElement("span");
      lockTag.className = "lock-tag";
      lockTag.textContent = `lock: ${svc.lock}`;
      metaTags.appendChild(lockTag);
    }

    if (svc.hidden) {
      const hiddenTag = document.createElement("span");
      hiddenTag.className = "lock-tag";
      hiddenTag.textContent = "hidden";
      metaTags.appendChild(hiddenTag);
    }

    if (isOnline && svc.slug) {
      const slugHint = document.createElement("span");
      slugHint.className = "slug-hint";
      slugHint.textContent = `/${svc.slug}`;
      slugHint.title = `Direct redirect: ${window.location.origin}/${svc.slug}`;
      metaTags.appendChild(slugHint);
    }

    const metaRight = document.createElement("div");
    metaRight.className = "meta-right";

    if ((isOnline || isNoWeb) && svc.mem_max > 0) {
      const usage = document.createElement("span");
      usage.className = "usage-text";
      usage.textContent = `${svc.cpu_percent.toFixed(0)}% · ${formatBytes(svc.mem_used)}`;
      usage.title = `CPU ${svc.cpu_percent}% | RAM ${formatBytes(svc.mem_used)} / ${formatBytes(svc.mem_max)} | Uptime ${formatUptime(svc.uptime)}`;
      metaRight.appendChild(usage);
    }

    if (!readOnly) {
      const editBtn = document.createElement("button");
      editBtn.type = "button";
      editBtn.className = "edit-trigger";
      editBtn.title = svc.kind === "custom" ? "Delete custom service" : "Customize service override";
      editBtn.setAttribute("aria-label", editBtn.title);

      if (svc.kind === "custom") {
        editBtn.innerHTML =
          '<svg viewBox="0 0 20 20" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.8">' +
          '<path d="M5 6h10M8 6V4h4v2M6.5 6l.7 10h5.6l.7-10" stroke-linecap="round" stroke-linejoin="round"/>' +
          "</svg>";
        editBtn.addEventListener("click", () => deleteCustomService(svc));
      } else {
        editBtn.innerHTML =
          '<svg viewBox="0 0 20 20" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.8">' +
          '<path d="M13.5 3.5l3 3L7 16H4v-3l9.5-9.5z" stroke-linejoin="round"/>' +
          "</svg>";
        editBtn.addEventListener("click", () => openEditModal(svc));
      }
      metaRight.appendChild(editBtn);
    }

    meta.appendChild(metaTags);
    meta.appendChild(metaRight);
    card.appendChild(meta);

    return card;
  }

  function render() {
    const snap = state.snapshot;
    if (!snap) return;

    const host = snap.host || {};
    const summary = snap.summary || {};
    const readOnly = Boolean(snap.read_only);

    const nodeName = host.node || "proxmox";
    els.hostTitle.textContent = snap.page_title || "Proxmox Homelab";
    document.title = `${nodeName} — ${snap.page_title || "Proxmox Landing Page"}`;
    els.pveVersionBadge.textContent = host.version ? `PVE ${host.version}` : "PVE";
    els.hostNodeMeta.textContent = `${nodeName} · ${host.ip || "pve"}:${host.port || 8006}`;
    els.hostCpu.textContent = `${Number(host.cpu_percent || 0).toFixed(1)}%`;
    els.hostRam.textContent = host.mem_total
      ? `${formatBytes(host.mem_used)} / ${formatBytes(host.mem_total)}`
      : "--";
    els.hostUptime.textContent = formatUptime(host.uptime);
    if (host.url) {
      els.proxmoxLink.href = host.url;
    }

    els.btnAddCustom.classList.toggle("hidden", readOnly);
    const hiddenCount = Number(summary.hidden || 0);
    els.countHidden.textContent = String(hiddenCount);
    els.btnShowHidden.classList.toggle("hidden", hiddenCount === 0 && !state.showHidden);
    els.btnShowHidden.classList.toggle("active", state.showHidden);

    if (snap.error) {
      els.errorBannerText.textContent = `Proxmox API notice: ${snap.error} (showing last known state)`;
      els.errorBanner.classList.remove("hidden");
    } else {
      els.errorBanner.classList.add("hidden");
    }

    const allServices = snap.services || [];
    const q = state.search.trim().toLowerCase();
    const filtered = allServices.filter((svc) => matchesSearch(svc, q));

    const onlineList = filtered.filter((s) => s.state === "online");
    const nowebList = filtered.filter((s) => s.state === "running_no_web");
    const offlineList = filtered.filter((s) => s.state === "offline");

    els.countAll.textContent = String(allServices.length);
    els.countOnline.textContent = String(
      allServices.filter((s) => s.state === "online" || s.state === "running_no_web").length
    );
    els.countOffline.textContent = String(allServices.filter((s) => s.state === "offline").length);

    const showOnline = state.filter === "all" || state.filter === "online";
    const showOffline = state.filter === "all" || state.filter === "offline";

    // Render Active Services
    els.onlineGrid.replaceChildren(...onlineList.map((s) => buildServiceCard(s, readOnly)));
    els.sectionOnlineCount.textContent = String(onlineList.length);
    els.onlineSection.classList.toggle("hidden", !showOnline || onlineList.length === 0);

    // Render Running without Web UI
    els.nowebGrid.replaceChildren(...nowebList.map((s) => buildServiceCard(s, readOnly)));
    els.sectionNowebCount.textContent = String(nowebList.length);
    els.nowebSection.classList.toggle("hidden", !showOnline || nowebList.length === 0);

    // Render Offline / Disabled Services
    els.offlineGrid.replaceChildren(...offlineList.map((s) => buildServiceCard(s, readOnly)));
    els.sectionOfflineCount.textContent = String(offlineList.length);
    els.offlineSection.classList.toggle("hidden", !showOffline || offlineList.length === 0);
    updateOfflineCollapseUI();

    const visibleCount =
      (showOnline ? onlineList.length + nowebList.length : 0) +
      (showOffline ? offlineList.length : 0);
    els.emptyState.classList.toggle("hidden", visibleCount > 0);
    if (visibleCount === 0) {
      els.emptyStateMsg.textContent = q
        ? `No services matched "${state.search.trim()}".`
        : "No services in this filter.";
    }

    updateTimestamp();
  }

  function updateOfflineCollapseUI() {
    const collapsed = state.offlineCollapsed && state.filter !== "offline" && !state.search.trim();
    els.offlineGrid.classList.toggle("is-collapsed", collapsed);
    els.offlineToggle.classList.toggle("collapsed", collapsed);
    els.offlineToggle.setAttribute("aria-expanded", String(!collapsed));
  }

  function updateTimestamp() {
    const snap = state.snapshot;
    if (!snap || !snap.scanned_at) {
      els.lastUpdated.textContent = "Scanning…";
      return;
    }
    const ago = Math.max(0, Math.floor(Date.now() / 1000) - snap.scanned_at);
    const agoText = ago < 3 ? "just now" : `${ago}s ago`;
    els.lastUpdated.textContent = `Updated ${agoText} (${snap.scan_duration_ms || 0} ms)`;
  }

  async function fetchSnapshot() {
    const url = state.showHidden ? "/api/services?include_hidden=1" : "/api/services";
    try {
      const res = await fetch(url, { cache: "no-store" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      state.snapshot = await res.json();
      render();
    } catch (err) {
      els.errorBannerText.textContent = `Could not reach landing page API: ${err.message}`;
      els.errorBanner.classList.remove("hidden");
    }
  }

  async function triggerRescan() {
    if (state.rescanning) return;
    state.rescanning = true;
    els.btnRescan.disabled = true;
    els.rescanIcon.classList.add("spinning");
    try {
      const res = await fetch("/api/rescan", { method: "POST" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      if (state.showHidden) {
        await fetchSnapshot();
      } else {
        state.snapshot = await res.json();
        render();
      }
      showToast("Discovery scan completed");
    } catch (err) {
      showToast(`Rescan failed: ${err.message}`);
    } finally {
      state.rescanning = false;
      els.btnRescan.disabled = false;
      els.rescanIcon.classList.remove("spinning");
    }
  }

  function openEditModal(svc) {
    const ov = svc.override || {};
    els.editServiceId.value = svc.id;
    els.editModalTitle.textContent = `Customize ${svc.display_name || svc.name}`;
    els.editModalSubtitle.textContent = `${svc.kind.toUpperCase()} ${svc.vmid} · ${svc.ip || "No IP detected"}`;
    els.editName.value = ov.display_name || "";
    els.editCategory.value = ov.category || "";
    els.editUrl.value = ov.url || "";
    els.editPort.value = ov.port || "";
    els.editPath.value = ov.path || "";
    els.editSlug.value = ov.slug || "";
    els.editHidden.checked = Boolean(svc.hidden);
    els.btnResetOverride.classList.toggle("hidden", !svc.has_override);
    els.editModal.showModal();
  }

  async function submitEditForm(ev) {
    ev.preventDefault();
    const id = els.editServiceId.value;
    const payload = {
      display_name: els.editName.value.trim(),
      category: els.editCategory.value.trim(),
      url: els.editUrl.value.trim(),
      port: els.editPort.value.trim(),
      path: els.editPath.value.trim(),
      slug: els.editSlug.value.trim(),
      hidden: els.editHidden.checked,
    };
    try {
      const res = await fetch(`/api/overrides/${encodeURIComponent(id)}`, {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
      els.editModal.close();
      await fetchSnapshot();
      showToast("Saved service settings");
    } catch (err) {
      showToast(`Save failed: ${err.message}`);
    }
  }

  async function resetOverride() {
    const id = els.editServiceId.value;
    try {
      const res = await fetch(`/api/overrides/${encodeURIComponent(id)}`, { method: "DELETE" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      els.editModal.close();
      await fetchSnapshot();
      showToast("Restored automatic discovery");
    } catch (err) {
      showToast(`Reset failed: ${err.message}`);
    }
  }

  async function submitCustomForm(ev) {
    ev.preventDefault();
    const payload = {
      display_name: els.customName.value.trim(),
      category: els.customCategory.value.trim(),
      url: els.customUrl.value.trim(),
      slug: els.customSlug.value.trim(),
    };
    try {
      const res = await fetch("/api/custom", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
      els.customForm.reset();
      els.customCategory.value = "Networking & DNS";
      els.customModal.close();
      await fetchSnapshot();
      showToast(`Added ${payload.display_name}`);
    } catch (err) {
      showToast(`Could not add link: ${err.message}`);
    }
  }

  async function deleteCustomService(svc) {
    try {
      const res = await fetch(`/api/custom/${encodeURIComponent(svc.id)}`, { method: "DELETE" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      await fetchSnapshot();
      showToast(`Removed ${svc.display_name}`);
    } catch (err) {
      showToast(`Remove failed: ${err.message}`);
    }
  }

  function bindEvents() {
    els.searchInput.addEventListener("input", () => {
      state.search = els.searchInput.value;
      render();
    });

    document.querySelectorAll(".filter-pill").forEach((btn) => {
      btn.addEventListener("click", () => {
        state.filter = btn.dataset.filter || "all";
        document.querySelectorAll(".filter-pill").forEach((b) => {
          const active = b === btn;
          b.classList.toggle("active", active);
          b.setAttribute("aria-selected", String(active));
        });
        render();
      });
    });

    els.btnRescan.addEventListener("click", triggerRescan);
    els.btnAddCustom.addEventListener("click", () => els.customModal.showModal());
    els.btnShowHidden.addEventListener("click", () => {
      state.showHidden = !state.showHidden;
      fetchSnapshot();
    });
    els.btnTheme.addEventListener("click", () => {
      const cur = document.documentElement.getAttribute("data-theme") || "dark";
      applyTheme(cur === "dark" ? "light" : "dark");
    });

    const toggleOffline = () => {
      state.offlineCollapsed = !state.offlineCollapsed;
      localStorage.setItem("pve_landing_offline_collapsed", state.offlineCollapsed ? "1" : "0");
      updateOfflineCollapseUI();
    };
    els.offlineToggle.addEventListener("click", toggleOffline);
    els.offlineToggle.addEventListener("keydown", (ev) => {
      if (ev.key === "Enter" || ev.key === " ") {
        ev.preventDefault();
        toggleOffline();
      }
    });

    els.editForm.addEventListener("submit", submitEditForm);
    els.btnResetOverride.addEventListener("click", resetOverride);
    els.customForm.addEventListener("submit", submitCustomForm);

    document.querySelectorAll("[data-close-modal]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const modal = document.getElementById(btn.dataset.closeModal);
        if (modal) modal.close();
      });
    });

    document.addEventListener("keydown", (ev) => {
      if (ev.key === "/" && document.activeElement !== els.searchInput && !els.editModal.open && !els.customModal.open) {
        ev.preventDefault();
        els.searchInput.focus();
      } else if (ev.key === "Escape" && document.activeElement === els.searchInput) {
        els.searchInput.value = "";
        state.search = "";
        els.searchInput.blur();
        render();
      }
    });

    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible") {
        fetchSnapshot();
      }
    });
  }

  function startPolling() {
    window.setInterval(() => {
      if (document.visibilityState === "visible") {
        fetchSnapshot();
      }
    }, POLL_INTERVAL_MS);
    window.setInterval(updateTimestamp, 5000);
  }

  initTheme();
  bindEvents();
  fetchSnapshot();
  startPolling();
})();
__PVE_LANDING_EOF_STATIC_APP_JS__
  # === END EMBEDDED APP FILES ===
  chown -R root:root "${APP_DIR}"
  chmod 0755 "${APP_DIR}" "${APP_DIR}/app" "${APP_DIR}/app/static"
  find "${APP_DIR}/app" -type f -exec chmod 0644 {} +
  msg_ok "Application files installed."
}

install_systemd_unit() {
  msg_info "Installing hardened systemd unit pve-landing.service..."
  cat <<EOF >/etc/systemd/system/pve-landing.service
[Unit]
Description=Proxmox VE Dynamic Landing Page
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${APP_DIR}
EnvironmentFile=${CONFIG_DIR}/pve.env
EnvironmentFile=-${CONFIG_DIR}/config.env
ExecStart=/usr/bin/python3 -m app.server
Restart=on-failure
RestartSec=3

# Least-privilege binding to ports 80 and 443 without root
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectControlGroups=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ReadWritePaths=${DATA_DIR} ${CONFIG_DIR}

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  msg_ok "Installed pve-landing.service."
}

install_update_command() {
  msg_info "Installing /usr/bin/update command..."
  cat <<'EOF' >/usr/bin/update
#!/usr/bin/env bash
# Update OS packages and restart Proxmox Landing Page while preserving /etc/pve-landing/
set -euo pipefail

[[ "$(id -u)" -eq 0 ]] || { echo "Error: update must be run as root." >&2; exit 1; }
[[ -d /etc/pve-landing ]] || { echo "Error: /etc/pve-landing not found." >&2; exit 1; }

echo "Updating Debian packages (preserving /etc/pve-landing/ and /var/lib/pve-landing/)..."
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8 LANG=C.UTF-8
apt-get update -qq
apt-get upgrade -y -qq
apt-get autoremove -y -qq

systemctl daemon-reload
if systemctl is-enabled --quiet pve-landing.service 2>/dev/null; then
  systemctl restart pve-landing.service
fi

echo "Update complete. Configuration in /etc/pve-landing/ was preserved."
EOF
  chmod 0755 /usr/bin/update
  msg_ok "Installed /usr/bin/update."
}

enable_and_verify_service() {
  msg_info "Enabling and starting pve-landing.service..."
  systemctl enable --now pve-landing.service
  systemctl restart pve-landing.service

  local tries=0
  while (( tries < 20 )); do
    if curl -fsS --max-time 2 http://127.0.0.1/healthz >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
    tries=$((tries + 1))
  done

  if (( tries >= 20 )); then
    journalctl -u pve-landing.service -n 25 --no-pager >&2 || true
    die "pve-landing.service failed to become healthy on http://127.0.0.1/healthz."
  fi

  if curl -fsSk --max-time 2 https://127.0.0.1/healthz >/dev/null 2>&1; then
    msg_ok "Verified HTTP (:80) and HTTPS (:443) listeners healthy inside container."
  else
    msg_warn "HTTP (:80) is healthy, but HTTPS (:443) check did not succeed."
  fi
}

main() {
  [[ "$(id -u)" -eq 0 ]] || die "Guest installer must be run as root."
  detect_network_defaults

  if [[ "${UPDATE_APP_ONLY}" == "1" ]]; then
    ensure_service_user_and_dirs
    write_application_files
    install_systemd_unit
    install_update_command
    enable_and_verify_service
    msg_ok "Application files refreshed without modifying /etc/pve-landing/."
    exit 0
  fi

  install_packages
  ensure_service_user_and_dirs
  install_configuration_files
  generate_tls_certificate
  write_application_files
  install_systemd_unit
  install_update_command
  enable_and_verify_service

  if [[ "${CT_PROVISIONER}" != "1" ]]; then
    msg_ok "Landing Page ready at http://${CT_IP}/ and https://${CT_IP}/"
  fi
  msg_ok "Proxmox Landing Page guest installation finished successfully."
}

main "$@"
