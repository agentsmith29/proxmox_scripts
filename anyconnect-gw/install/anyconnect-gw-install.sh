#!/usr/bin/env bash
# Copyright (c) 2026 community-scripts style deployment
# License: MIT
# Description: Guest installer for Cisco AnyConnect VPN Gateway LXC (anyconnect-gw)

set -euo pipefail

export LC_ALL=C.UTF-8
export LANG=C.UTF-8

EGRESS_MODE="${EGRESS_MODE:-wireguard}"
VLAN_TAG="${VLAN_TAG:-}"
CT_IP="${CT_IP:-}"
CT_CIDR="${CT_CIDR:-}"
CT_GATEWAY="${CT_GATEWAY:-}"
CT_HOSTNAME="${CT_HOSTNAME:-$(hostname)}"
CT_PROVISIONER="${CT_PROVISIONER:-0}"
UPDATE_APP_ONLY="${UPDATE_APP_ONLY:-0}"

CONFIG_DIR="/etc/anyconnect-gw"
RUNTIME_DIR="/run/anyconnect-gw"
APP_DIR="/opt/anyconnect-gw"

GN="\033[1;92m"
BL="\033[36m"
YW="\033[33m"
RD="\033[01;31m"
CL="\033[m"

msg_info() { printf " %bℹ%b %s\n" "${BL}" "${CL}" "$1"; }
msg_ok()   { printf " %b✓%b %s\n" "${GN}" "${CL}" "$1"; }
msg_warn() { printf " %b⚠%b %s\n" "${YW}" "${CL}" "$1" >&2; }
msg_err()  { printf " %b✗%b %s\n" "${RD}" "${CL}" "$1" >&2; }
die()      { msg_err "$1"; exit 1; }

detect_network_defaults() {
  if [[ -f "${CONFIG_DIR}/mode.env" ]] && [[ "${UPDATE_APP_ONLY}" == "1" ]]; then
    # shellcheck disable=SC1091
    source "${CONFIG_DIR}/mode.env"
  fi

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
  if [[ "${EGRESS_MODE}" == "wireguard" ]]; then
    CLIENT_IF="wg0"
    CLIENT_IP="10.66.66.1"
  elif [[ "${EGRESS_MODE}" == "vlan" ]]; then
    if ! [[ "${VLAN_TAG}" =~ ^[0-9]+$ ]] || ! (( 10#${VLAN_TAG} >= 1 && 10#${VLAN_TAG} <= 254 )); then
      die "VLAN_TAG must be an integer between 1 and 254 in vlan mode."
    fi
    CLIENT_IF="eth1"
    CLIENT_IP="10.0.${VLAN_TAG}.1"
  else
    die "Unsupported EGRESS_MODE: '${EGRESS_MODE}' (expected wireguard or vlan)."
  fi
}

configure_sysctl() {
  msg_info "Enabling IPv4 forwarding via /etc/sysctl.d/99-anyconnect-gw.conf..."
  cat <<'EOF' >/etc/sysctl.d/99-anyconnect-gw.conf
# Cisco AnyConnect VPN Gateway (anyconnect-gw)
net.ipv4.ip_forward = 1
EOF
  sysctl -q -p /etc/sysctl.d/99-anyconnect-gw.conf
  msg_ok "IPv4 forwarding enabled."
}

install_packages() {
  msg_info "Installing required packages..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get upgrade -y -qq

  local -a pkgs=(
    openconnect
    vpnc-scripts
    nftables
    dnsmasq
    python3
    python3-venv
    openssl
    curl
    iproute2
    iputils-ping
    procps
    ca-certificates
    libzbar0
  )
  if [[ "${EGRESS_MODE}" == "wireguard" ]]; then
    pkgs+=(wireguard-tools)
  fi

  apt-get install -y -qq --no-install-recommends "${pkgs[@]}"
  msg_ok "Required packages installed."
}

_openconnect_version_ge_920() {
  local bin=""
  if [[ -x /usr/local/sbin/openconnect ]]; then
    bin="/usr/local/sbin/openconnect"
  elif command -v openconnect >/dev/null 2>&1; then
    bin="$(command -v openconnect)"
  else
    return 1
  fi
  local ver
  ver="$("${bin}" --version 2>/dev/null | grep -oE 'OpenConnect version v?[0-9]+\.[0-9]+' | grep -oE '[0-9]+\.[0-9]+' | head -n 1 || true)"
  [[ -n "${ver}" ]] || return 1
  local major minor
  major="${ver%%.*}"
  minor="${ver#*.}"
  if (( 10#${major} > 9 )) || (( 10#${major} == 9 && 10#${minor} >= 20 )); then
    return 0
  fi
  return 1
}

ensure_modern_openconnect() {
  # OpenConnect < 9.20 lacks RFC 9266 tls-exporter STRAP channel bindings for TLS 1.3
  # (upstream GitLab #659), causing Cisco Secure Firewall headends to return HTTP 401
  # ("Cookie was rejected by server") after successful authentication.
  if _openconnect_version_ge_920; then
    local oc_bin="openconnect"
    if [[ -x /usr/local/sbin/openconnect ]]; then
      oc_bin="/usr/local/sbin/openconnect"
    fi
    msg_ok "OpenConnect >= 9.20 already present ($("${oc_bin}" --version | head -n 1))."
    return 0
  fi

  local oc_ver="9.21"
  local oc_url="https://www.infradead.org/openconnect/download/openconnect-${oc_ver}.tar.gz"
  local oc_sha256="5b32369467db6e5f317aa1ed12cfcbb81ed00bdbc765450b6bfcbdc300944a58"
  local build_dir="/tmp/openconnect-build-$$"
  local -a build_pkgs=(gcc make pkg-config libgnutls28-dev libxml2-dev zlib1g-dev liblz4-dev)
  local -a newly_installed=()
  local pkg

  msg_info "Building OpenConnect v${oc_ver} (TLS 1.3 STRAP channel-binding support)..."
  export DEBIAN_FRONTEND=noninteractive
  for pkg in "${build_pkgs[@]}"; do
    if ! dpkg -s "${pkg}" >/dev/null 2>&1; then
      newly_installed+=("${pkg}")
    fi
  done

  if (( ${#newly_installed[@]} > 0 )); then
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends "${newly_installed[@]}"
  fi

  rm -rf "${build_dir}"
  mkdir -p "${build_dir}"
  (
    cd "${build_dir}"
    curl -fsSLO "${oc_url}"
    printf '%s  %s\n' "${oc_sha256}" "openconnect-${oc_ver}.tar.gz" | sha256sum -c - >/dev/null
    tar -xzf "openconnect-${oc_ver}.tar.gz"
    cd "openconnect-${oc_ver}"
    ./configure \
      --prefix=/usr/local \
      --with-vpnc-script=/usr/share/vpnc-scripts/vpnc-script \
      --disable-nls \
      --without-java \
      --without-gssapi \
      --without-stoken \
      --without-libpcsclite \
      --without-libpskc \
      --without-libproxy \
      >/dev/null
    make -j"$(nproc)" >/dev/null 2>&1
    make install >/dev/null 2>&1
  )
  ldconfig
  rm -rf "${build_dir}"

  if (( ${#newly_installed[@]} > 0 )); then
    apt-get purge -y -qq --auto-remove "${newly_installed[@]}" >/dev/null 2>&1 || true
    apt-get clean
  fi

  if ! _openconnect_version_ge_920; then
    die "OpenConnect v${oc_ver} build completed, but version verification failed."
  fi
  msg_ok "Installed $(/usr/local/sbin/openconnect --version | head -n 1) into /usr/local/sbin/openconnect."
}

prepare_directories() {
  msg_info "Creating configuration, runtime, and application directories..."
  install -d -m 0700 -o root -g root "${CONFIG_DIR}"
  install -d -m 0700 -o root -g root "${RUNTIME_DIR}"
  install -d -m 0755 -o root -g root "${APP_DIR}" "${APP_DIR}/templates"

  cat <<'EOF' >/etc/tmpfiles.d/anyconnect-gw.conf
d /run/anyconnect-gw 0700 root root -
f /run/anyconnect-gw-dns.conf 0644 root root -
EOF
  systemd-tmpfiles --create /etc/tmpfiles.d/anyconnect-gw.conf

  if [[ "${UPDATE_APP_ONLY}" != "1" ]]; then
    (
      umask 077
      cat <<EOF >"${CONFIG_DIR}/mode.env"
EGRESS_MODE="${EGRESS_MODE}"
CLIENT_IF="${CLIENT_IF}"
CLIENT_IP="${CLIENT_IP}"
VLAN_TAG="${VLAN_TAG}"
CT_IP="${CT_IP}"
CT_CIDR="${CT_CIDR}"
CT_GATEWAY="${CT_GATEWAY}"
CT_HOSTNAME="${CT_HOSTNAME}"
EOF
    )
    chmod 0600 "${CONFIG_DIR}/mode.env"
  fi
  msg_ok "Directories and tmpfiles configured."
}

generate_crypto_and_tls() {
  if [[ ! -f "${CONFIG_DIR}/master.key" ]]; then
    msg_info "Generating AES-256-GCM encryption key..."
    (
      umask 077
      openssl rand -base64 32 >"${CONFIG_DIR}/master.key"
    )
    chmod 0600 "${CONFIG_DIR}/master.key"
    msg_ok "Generated ${CONFIG_DIR}/master.key (0600)."
  fi

  if [[ ! -f "${CONFIG_DIR}/tls.crt" || ! -f "${CONFIG_DIR}/tls.key" ]]; then
    msg_info "Generating self-signed TLS certificate for ${CT_IP}..."
    (
      umask 077
      openssl req -x509 -newkey rsa:2048 \
        -nodes -days 397 \
        -keyout "${CONFIG_DIR}/tls.key" \
        -out "${CONFIG_DIR}/tls.crt" \
        -subj "/CN=${CT_HOSTNAME}" \
        -addext "basicConstraints=critical,CA:FALSE" \
        -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
        -addext "extendedKeyUsage=serverAuth" \
        -addext "subjectAltName=IP:${CT_IP},DNS:${CT_HOSTNAME},DNS:localhost" \
        >/dev/null 2>&1
    )
    chmod 0600 "${CONFIG_DIR}/tls.key"
    chmod 0644 "${CONFIG_DIR}/tls.crt"
    msg_ok "Generated self-signed TLS certificate (RSA 2048, 397-day serverAuth leaf)."
  fi
}

setup_python_venv() {
  msg_info "Setting up Python virtual environment in ${APP_DIR}/venv..."
  if [[ ! -x "${APP_DIR}/venv/bin/python3" ]]; then
    python3 -m venv "${APP_DIR}/venv"
  fi

  cat <<'EOF' >"${APP_DIR}/requirements.txt"
fastapi
uvicorn
jinja2
python-multipart
cryptography
argon2-cffi
pillow
pyzbar
EOF

  "${APP_DIR}/venv/bin/pip" install --quiet --upgrade --no-cache-dir pip
  "${APP_DIR}/venv/bin/pip" install --quiet --no-cache-dir -r "${APP_DIR}/requirements.txt"
  msg_ok "Python virtual environment ready."
}

initialize_admin_password() {
  if [[ -f "${CONFIG_DIR}/admin.json" ]]; then
    return 0
  fi

  msg_info "Generating random initial admin password (Argon2id hash)..."
  "${APP_DIR}/venv/bin/python3" - <<'PYEOF'
import json
import os
import secrets
import string
from argon2 import PasswordHasher

alphabet = "abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789!@#$%^&*-_"
password = "".join(secrets.choice(alphabet) for _ in range(20))
ph = PasswordHasher()
pw_hash = ph.hash(password)

admin_path = "/etc/anyconnect-gw/admin.json"
fd = os.open(admin_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    json.dump({"username": "admin", "password_hash": pw_hash}, fh, indent=2)

handoff_path = "/run/anyconnect-gw/.initial-password"
fd2 = os.open(handoff_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd2, "w", encoding="utf-8") as fh2:
    fh2.write(password)
PYEOF
  msg_ok "Initialized admin credentials."
}

configure_wireguard_mode() {
  msg_info "Configuring WireGuard bridge mode (wg0 -> 10.66.66.1/24)..."
  install -d -m 0700 -o root -g root /etc/wireguard

  if [[ ! -f /etc/wireguard/wg0.conf ]]; then
    (
      umask 077
      local server_priv server_pub client_priv client_pub
      server_priv="$(wg genkey)"
      server_pub="$(printf '%s' "${server_priv}" | wg pubkey)"
      client_priv="$(wg genkey)"
      client_pub="$(printf '%s' "${client_priv}" | wg pubkey)"

      cat <<EOF >/etc/wireguard/wg0.conf
[Interface]
Address = 10.66.66.1/24
ListenPort = 51820
MTU = 1280
PrivateKey = ${server_priv}

[Peer]
# UDM Pro WireGuard Client
PublicKey = ${client_pub}
AllowedIPs = 10.66.66.2/32
EOF
      chmod 0600 /etc/wireguard/wg0.conf

      cat <<EOF >"${CONFIG_DIR}/udm-wireguard.conf"
[Interface]
PrivateKey = ${client_priv}
Address = 10.66.66.2/32
DNS = 10.66.66.1
MTU = 1280

[Peer]
PublicKey = ${server_pub}
Endpoint = ${CT_IP}:51820
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
      chmod 0600 "${CONFIG_DIR}/udm-wireguard.conf"
    )
    msg_ok "Generated WireGuard keys, /etc/wireguard/wg0.conf, and udm-wireguard.conf."
  else
    msg_ok "Preserving existing /etc/wireguard/wg0.conf."
  fi

  cat <<'EOF' >/etc/dnsmasq.d/anyconnect-gw.conf
# AnyConnect-GW dnsmasq configuration (WireGuard bridge mode)
interface=wg0
except-interface=lo
listen-address=10.66.66.1
bind-dynamic
no-dhcp-interface=wg0
resolv-file=/run/anyconnect-gw-dns.conf
cache-size=1000
domain-needed
EOF

  install -d -m 0755 /etc/systemd/system/dnsmasq.service.d
  cat <<'EOF' >/etc/systemd/system/dnsmasq.service.d/anyconnect-gw.conf
[Unit]
After=nftables.service
EOF

  dnsmasq --test >/dev/null
  msg_ok "Configured dnsmasq on wg0 (10.66.66.1)."
}

configure_vlan_mode() {
  msg_info "Configuring VLAN gateway mode (eth1 -> 10.0.${VLAN_TAG}.1/24)..."

  if ! ip -4 -o addr show dev eth1 2>/dev/null | grep -q "10\.0\.${VLAN_TAG}\.1/24"; then
    if [[ -f /etc/network/interfaces ]] && ! grep -q "iface eth1" /etc/network/interfaces; then
      cat <<EOF >>/etc/network/interfaces

auto eth1
iface eth1 inet static
    address 10.0.${VLAN_TAG}.1/24
EOF
    fi
    ip link set dev eth1 up || true
    ip addr replace "10.0.${VLAN_TAG}.1/24" dev eth1 || true
  fi

  cat <<EOF >/etc/dnsmasq.d/anyconnect-gw.conf
# AnyConnect-GW dnsmasq configuration (VLAN gateway mode)
interface=eth1
except-interface=lo
listen-address=10.0.${VLAN_TAG}.1
bind-dynamic
dhcp-range=10.0.${VLAN_TAG}.100,10.0.${VLAN_TAG}.200,255.255.255.0,12h
dhcp-option=option:router,10.0.${VLAN_TAG}.1
dhcp-option=option:dns-server,10.0.${VLAN_TAG}.1
resolv-file=/run/anyconnect-gw-dns.conf
cache-size=1000
domain-needed
EOF

  install -d -m 0755 /etc/systemd/system/dnsmasq.service.d
  cat <<'EOF' >/etc/systemd/system/dnsmasq.service.d/anyconnect-gw.conf
[Unit]
After=nftables.service
EOF

  dnsmasq --test >/dev/null
  msg_ok "Configured eth1 (10.0.${VLAN_TAG}.1/24) and dnsmasq DHCP/DNS."
}

configure_nftables() {
  msg_info "Writing strict nftables kill switch to /etc/nftables.conf..."
  local wg_rule=""
  local dhcp_rule=""
  if [[ "${EGRESS_MODE}" == "wireguard" ]]; then
    wg_rule='        iifname "eth0" udp dport 51820 accept'
  else
    dhcp_rule='        iifname "eth1" udp dport 67 accept'
  fi

  cat <<EOF >/etc/nftables.conf
#!/usr/sbin/nft -f
# Cisco AnyConnect VPN Gateway (anyconnect-gw) strict kill switch
# Mode: ${EGRESS_MODE} | Client Interface: ${CLIENT_IF}

flush ruleset

table inet filter {
    chain input {
        type filter hook input priority filter; policy drop;

        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop

        # Diagnostics (ICMP) on management and client interfaces
        iifname "eth0" ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded } accept
        iifname "${CLIENT_IF}" ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded } accept

        # Management HTTPS Web UI strictly on eth0
        iifname "eth0" tcp dport 8443 counter accept
${wg_rule}

        # DNS strictly from client interface (${CLIENT_IF})
        iifname "${CLIENT_IF}" udp dport 53 accept
        iifname "${CLIENT_IF}" tcp dport 53 accept
${dhcp_rule}
    }

    chain forward {
        type filter hook forward priority filter; policy drop;

        ct state invalid drop

        # TCP MSS clamping to prevent MTU blackholes over nested tunnels
        oifname "tun0" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
        iifname "tun0" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
        oifname "${CLIENT_IF}" tcp flags syn / syn,rst tcp option maxseg size set rt mtu
        iifname "${CLIENT_IF}" tcp flags syn / syn,rst tcp option maxseg size set rt mtu

        # Strict kill switch: permit forwarding ONLY between ${CLIENT_IF} and tun0
        iifname "${CLIENT_IF}" oifname "tun0" counter accept
        iifname "tun0" oifname "${CLIENT_IF}" ct state established,related counter accept

        # Explicit drop for any client -> eth0 leak attempt (audited via counter)
        iifname "${CLIENT_IF}" oifname "eth0" counter drop
    }

    chain output {
        type filter hook output priority filter; policy accept;
    }
}

table ip nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "tun0" masquerade
    }
}
EOF

  chmod 0644 /etc/nftables.conf
  nft -c -f /etc/nftables.conf
  msg_ok "Validated /etc/nftables.conf."
}

write_helper_scripts() {
  msg_info "Installing VPN routing, vpnc-script wrapper, and cleanup helpers..."

  cat <<'EOF' >"${APP_DIR}/mgmt-route.sh"
#!/usr/bin/env bash
# Ensures replies from eth0's IP (Web UI 8443 + WireGuard outer UDP 51820) always
# route via eth0 even when OpenConnect installs a full-tunnel default route on tun0.
set -euo pipefail

CT_IP="$(ip -4 -o addr show dev eth0 scope global 2>/dev/null | awk '{print $4}' | head -n 1 | cut -d/ -f1)"
CT_GW=""
if [[ -f /etc/anyconnect-gw/mode.env ]]; then
  # shellcheck disable=SC1091
  source /etc/anyconnect-gw/mode.env
  CT_GW="${CT_GATEWAY:-}"
fi
if [[ -z "${CT_GW}" ]]; then
  CT_GW="$(ip -4 route show default dev eth0 2>/dev/null | awk '{print $3}' | head -n 1 || true)"
fi

[[ -n "${CT_IP}" && -n "${CT_GW}" ]] || exit 0

ETH0_SUBNET="$(ip -4 route show dev eth0 proto kernel scope link 2>/dev/null | awk '{print $1}' | head -n 1 || true)"
if [[ -n "${ETH0_SUBNET}" ]]; then
  ip route replace "${ETH0_SUBNET}" dev eth0 src "${CT_IP}" table 100
fi
ip route replace default via "${CT_GW}" dev eth0 table 100

if ! ip rule show | grep -qE "from ${CT_IP} lookup 100"; then
  ip rule add from "${CT_IP}/32" table 100 priority 100
fi
EOF
  chmod 0755 "${APP_DIR}/mgmt-route.sh"

  cat <<'EOF' >"${APP_DIR}/vpnc-script-wrapper.sh"
#!/usr/bin/env bash
# Wrapper around /usr/share/vpnc-scripts/vpnc-script:
# 1. Keeps container /etc/resolv.conf untouched so OpenConnect can always resolve the
#    VPN server hostname on reconnect (even after SIGKILL).
# 2. Feeds corporate DNS servers exclusively to dnsmasq via /run/anyconnect-gw-dns.conf.
set -euo pipefail

DNS_FILE="/run/anyconnect-gw-dns.conf"
CONNECTED_AT_FILE="/run/anyconnect-gw/connected-at"
RETRY_STATE_FILE="/run/anyconnect-gw/retry-state.json"
SAVED_DNS="${INTERNAL_IP4_DNS:-}"

# Prevent vpnc-script from overwriting container /etc/resolv.conf
unset INTERNAL_IP4_DNS
unset INTERNAL_IP6_DNS

if [[ -x /usr/share/vpnc-scripts/vpnc-script ]]; then
  /usr/share/vpnc-scripts/vpnc-script
elif [[ -x /etc/vpnc/vpnc-script ]]; then
  /etc/vpnc/vpnc-script
fi

reload_dnsmasq() {
  systemctl kill -s HUP dnsmasq.service 2>/dev/null || true
}

case "${reason:-}" in
  connect|reconnect)
    tmp_dns="$(mktemp /run/anyconnect-gw-dns.XXXXXX)"
    chmod 0644 "${tmp_dns}"
    if [[ -n "${SAVED_DNS}" ]]; then
      for ns in ${SAVED_DNS}; do
        if [[ "${ns}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
          printf "nameserver %s\n" "${ns}" >>"${tmp_dns}"
        fi
      done
    fi
    mv -f "${tmp_dns}" "${DNS_FILE}"
    reload_dnsmasq
    date +%s >"${CONNECTED_AT_FILE}"
    chmod 0600 "${CONNECTED_AT_FILE}"
    rm -f "${RETRY_STATE_FILE}"
    /opt/anyconnect-gw/mgmt-route.sh || true
    ;;
  disconnect)
    : >"${DNS_FILE}"
    chmod 0644 "${DNS_FILE}"
    reload_dnsmasq
    rm -f "${CONNECTED_AT_FILE}" /run/anyconnect-gw/session-meta.json
    ;;
esac
EOF
  chmod 0755 "${APP_DIR}/vpnc-script-wrapper.sh"

  cat <<'EOF' >"${APP_DIR}/vpn-cleanup.sh"
#!/usr/bin/env bash
# Executed on anyconnect-vpn.service ExecStopPost (including crashes/SIGKILL):
# 1. Immediately clear corporate DNS so dnsmasq refuses queries while tunnel is down.
# 2. Restore eth0 default route if tun0 vanished without vpnc-script disconnect running
#    (nftables still drops all client -> eth0 forwarding, so zero leak occurs).
set -euo pipefail

: >/run/anyconnect-gw-dns.conf
chmod 0644 /run/anyconnect-gw-dns.conf
rm -f /run/anyconnect-gw/connected-at /run/anyconnect-gw/session-meta.json
systemctl kill -s HUP dnsmasq.service 2>/dev/null || true

if ! ip link show dev tun0 >/dev/null 2>&1; then
  rm -rf /var/run/vpnc/defaultroute 2>/dev/null || true
  if [[ -f /etc/anyconnect-gw/mode.env ]]; then
    # shellcheck disable=SC1091
    source /etc/anyconnect-gw/mode.env
  fi
  if [[ -n "${CT_GATEWAY:-}" ]] && ! ip -4 route show default | grep -q "^default "; then
    ip -4 route replace default via "${CT_GATEWAY}" dev eth0 onlink || true
  fi
fi
EOF
  chmod 0755 "${APP_DIR}/vpn-cleanup.sh"

  msg_ok "Installed VPN helper scripts."
}

write_python_application() {
  msg_info "Installing Python VPN runner, watchdog, and HTTPS Web UI under ${APP_DIR}/..."

  cat <<'PYEOF' >"${APP_DIR}/crypto_store.py"
"""Encrypted configuration store, Argon2 password verification, and log scrubbing."""

from __future__ import annotations

import base64
import hashlib
import hmac
import io
import json
import os
import re
import struct
import subprocess
import time
import urllib.parse
from pathlib import Path
from typing import Any

from argon2 import PasswordHasher
from argon2.exceptions import VerifyMismatchError
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from PIL import Image, ImageOps
from pyzbar.pyzbar import ZBarSymbol, decode as zbar_decode

CONFIG_DIR = Path("/etc/anyconnect-gw")
RUNTIME_DIR = Path("/run/anyconnect-gw")
MASTER_KEY_PATH = CONFIG_DIR / "master.key"
CONFIG_ENC_PATH = CONFIG_DIR / "config.enc"
ADMIN_JSON_PATH = CONFIG_DIR / "admin.json"
MODE_ENV_PATH = CONFIG_DIR / "mode.env"
UDM_WG_CONF_PATH = CONFIG_DIR / "udm-wireguard.conf"
BREAKER_HALTED_PATH = CONFIG_DIR / "breaker-halted.json"
MANUAL_DISCONNECT_PATH = CONFIG_DIR / "manual-disconnect"
LEGACY_MANUAL_DISCONNECT_PATH = RUNTIME_DIR / "manual-disconnect"
RETRY_STATE_PATH = RUNTIME_DIR / "retry-state.json"
DNS_UPSTREAM_PATH = Path("/run/anyconnect-gw-dns.conf")

_PH = PasswordHasher()

_SCRUB_PATTERNS = [
    (re.compile(r"(?i)(webvpnc?|SVPNCOOKIE|DSID|session_token|cookie)\s*[:=]\s*[^\s;\"']+"), r"\1=[REDACTED]"),
    (re.compile(r"(?i)(Cookie|X-Aggregate-Auth|X-CSTP-Master-Secret|Authorization)\s*:\s*[^\r\n]+"), r"\1: [REDACTED]"),
    (re.compile(r"(?i)(password|passwd|passcode|totp_secret|token-secret|token_secret|secret)\s*[:=]\s*\S+"), r"\1=[REDACTED]"),
    (re.compile(r"(?i)base32:[A-Z2-7=]+"), "base32:[REDACTED]"),
    (re.compile(r"(?i)(Master Secret|CSTP|DTLS)[^\r\n]{0,30}(secret|key)\s*[:=]\s*[0-9a-fA-F:+/=]+"), r"\1 \2=[REDACTED]"),
]


def _load_master_key() -> bytes:
    raw = MASTER_KEY_PATH.read_text(encoding="utf-8").strip()
    key = base64.b64decode(raw)
    if len(key) != 32:
        raise ValueError("Invalid master key length; expected 32 bytes for AES-256-GCM.")
    return key


def _atomic_write_secret(path: Path, content: str) -> None:
    tmp_path = path.with_suffix(path.suffix + ".tmp")
    fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_path, path)
        os.chmod(path, 0o600)
    except Exception:
        if tmp_path.exists():
            tmp_path.unlink(missing_ok=True)
        raise


def encrypt_config(config: dict[str, Any]) -> None:
    """Encrypt configuration dictionary using AES-256-GCM and save atomically."""
    key = _load_master_key()
    nonce = os.urandom(12)
    plaintext = json.dumps(config, separators=(",", ":")).encode("utf-8")
    ciphertext = AESGCM(key).encrypt(nonce, plaintext, b"anyconnect-gw:v1")
    envelope = {
        "v": 1,
        "alg": "AES-256-GCM",
        "nonce": base64.b64encode(nonce).decode("ascii"),
        "ct": base64.b64encode(ciphertext).decode("ascii"),
    }
    _atomic_write_secret(CONFIG_ENC_PATH, json.dumps(envelope, indent=2))


def decrypt_config() -> dict[str, Any] | None:
    """Decrypt stored VPN configuration, or return None if not configured yet."""
    if not CONFIG_ENC_PATH.exists():
        return None
    key = _load_master_key()
    envelope = json.loads(CONFIG_ENC_PATH.read_text(encoding="utf-8"))
    if envelope.get("v") != 1 or envelope.get("alg") != "AES-256-GCM":
        raise ValueError("Unsupported encrypted config format.")
    nonce = base64.b64decode(envelope["nonce"])
    ciphertext = base64.b64decode(envelope["ct"])
    plaintext = AESGCM(key).decrypt(nonce, ciphertext, b"anyconnect-gw:v1")
    return json.loads(plaintext.decode("utf-8"))


def verify_admin_password(password: str) -> bool:
    """Verify plaintext admin password against stored Argon2id hash."""
    if not ADMIN_JSON_PATH.exists() or not password:
        return False
    data = json.loads(ADMIN_JSON_PATH.read_text(encoding="utf-8"))
    pw_hash = data.get("password_hash", "")
    if not pw_hash:
        return False
    try:
        return _PH.verify(pw_hash, password)
    except VerifyMismatchError:
        return False
    except Exception:
        return False


def set_admin_password(new_password: str) -> None:
    """Hash and atomically persist a new admin password."""
    pw_hash = _PH.hash(new_password)
    payload = json.dumps({"username": "admin", "password_hash": pw_hash}, indent=2)
    _atomic_write_secret(ADMIN_JSON_PATH, payload)


def normalize_base32_totp(secret: str) -> str:
    """Normalize and validate a Base32 TOTP secret (stripping whitespace/hyphens)."""
    cleaned = re.sub(r"[\s-]+", "", secret.strip())
    if cleaned.lower().startswith("base32:"):
        cleaned = cleaned[7:]
    cleaned = cleaned.upper()
    if not cleaned:
        return ""
    if not re.fullmatch(r"[A-Z2-7]+=*", cleaned):
        raise ValueError("TOTP secret must contain valid Base32 characters (A-Z, 2-7).")
    # Validate Base32 decodeability (pad to multiple of 8 if unpadded)
    pad_len = (-len(cleaned)) % 8
    base64.b32decode(cleaned + ("=" * pad_len), casefold=False)
    return cleaned


def generate_totp_code(secret: str, period: int = 30, digits: int = 6) -> dict[str, Any]:
    """Compute current RFC 6238 TOTP code and remaining validity seconds (never returns secret)."""
    cleaned = normalize_base32_totp(secret)
    if not cleaned:
        raise ValueError("Empty TOTP secret.")
    pad_len = (-len(cleaned)) % 8
    key = base64.b32decode(cleaned + ("=" * pad_len), casefold=False)
    now = int(time.time())
    counter = now // period
    remaining = period - (now % period)
    digest = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    binary = struct.unpack(">I", digest[offset : offset + 4])[0] & 0x7FFFFFFF
    code = str(binary % (10**digits)).zfill(digits)
    return {"code": code, "remaining": remaining, "period": period}


def _read_varint(buf: bytes, pos: int) -> tuple[int, int]:
    shift = 0
    result = 0
    while pos < len(buf):
        b = buf[pos]
        pos += 1
        result |= (b & 0x7F) << shift
        if not (b & 0x80):
            return result, pos
        shift += 7
        if shift > 63:
            raise ValueError("Invalid protobuf varint.")
    raise ValueError("Truncated protobuf varint.")


def _parse_otpauth_migration(uri: str) -> dict[str, str]:
    """Parse Google Authenticator otpauth-migration://offline?data=... URI."""
    parsed = urllib.parse.urlparse(uri)
    qs = urllib.parse.parse_qs(parsed.query)
    raw_data_list = qs.get("data")
    if not raw_data_list:
        raise ValueError("Migration QR code is missing 'data' parameter.")
    payload = base64.b64decode(raw_data_list[0])

    pos = 0
    entries: list[dict[str, Any]] = []
    while pos < len(payload):
        tag, pos = _read_varint(payload, pos)
        field_num, wire = tag >> 3, tag & 0x07
        if wire == 2:
            length, pos = _read_varint(payload, pos)
            chunk = payload[pos : pos + length]
            pos += length
            if field_num == 1:
                # OtpParameters submessage
                sub_pos = 0
                entry: dict[str, Any] = {"secret": b"", "name": "", "issuer": "", "type": 2}
                while sub_pos < len(chunk):
                    s_tag, sub_pos = _read_varint(chunk, sub_pos)
                    s_field, s_wire = s_tag >> 3, s_tag & 0x07
                    if s_wire == 2:
                        s_len, sub_pos = _read_varint(chunk, sub_pos)
                        s_val = chunk[sub_pos : sub_pos + s_len]
                        sub_pos += s_len
                        if s_field == 1:
                            entry["secret"] = s_val
                        elif s_field == 2:
                            entry["name"] = s_val.decode("utf-8", errors="replace")
                        elif s_field == 3:
                            entry["issuer"] = s_val.decode("utf-8", errors="replace")
                    elif s_wire == 0:
                        val, sub_pos = _read_varint(chunk, sub_pos)
                        if s_field == 6:
                            entry["type"] = val
                    else:
                        break
                if entry["secret"] and entry["type"] == 2:
                    entries.append(entry)
        elif wire == 0:
            _, pos = _read_varint(payload, pos)
        else:
            break

    if not entries:
        raise ValueError("No TOTP account found inside Google Authenticator migration QR.")
    first = entries[0]
    secret_b32 = base64.b32encode(first["secret"]).decode("ascii").rstrip("=")
    return {
        "secret": normalize_base32_totp(secret_b32),
        "issuer": first["issuer"].strip(),
        "account": first["name"].strip(),
    }


def parse_totp_qr_payload(raw_text: str) -> dict[str, str]:
    """Extract normalized Base32 TOTP secret and display metadata from QR payload."""
    text = raw_text.strip()
    if not text:
        raise ValueError("Decoded QR code is empty.")

    lower = text.lower()
    if lower.startswith("otpauth-migration://"):
        return _parse_otpauth_migration(text)

    if lower.startswith("otpauth://"):
        parsed = urllib.parse.urlparse(text)
        if parsed.netloc.lower() != "totp":
            raise ValueError(f"Unsupported OTP type '{parsed.netloc}'; only TOTP is supported.")
        qs = urllib.parse.parse_qs(parsed.query)
        secret_vals = qs.get("secret") or qs.get("SECRET")
        if not secret_vals or not secret_vals[0].strip():
            raise ValueError("otpauth://totp QR code does not contain a 'secret' parameter.")
        secret = normalize_base32_totp(secret_vals[0])

        label = urllib.parse.unquote(parsed.path.lstrip("/")).strip()
        issuer = (qs.get("issuer", [""])[0] or "").strip()
        account = label
        if ":" in label:
            lbl_issuer, lbl_account = label.split(":", 1)
            if not issuer:
                issuer = lbl_issuer.strip()
            account = lbl_account.strip()
        return {"secret": secret, "issuer": issuer, "account": account}

    # Fallback: raw Base32 secret encoded directly in QR
    return {"secret": normalize_base32_totp(text), "issuer": "", "account": ""}


def decode_totp_qr_bytes(image_bytes: bytes) -> dict[str, str]:
    """Decode a TOTP QR code image strictly in memory without touching disk."""
    if not image_bytes:
        raise ValueError("Uploaded file is empty.")
    if len(image_bytes) > 5 * 1024 * 1024:
        raise ValueError("QR image exceeds maximum size (5 MB).")

    Image.MAX_IMAGE_PIXELS = 25_000_000
    try:
        img = Image.open(io.BytesIO(image_bytes))
        img.load()
    except Exception as exc:
        raise ValueError("Uploaded file is not a valid image (PNG, JPEG, WebP, GIF, BMP).") from exc

    gray = img.convert("L")
    candidates = [
        img.convert("RGB"),
        gray,
        ImageOps.autocontrast(gray),
        ImageOps.invert(gray),
        ImageOps.autocontrast(ImageOps.invert(gray)),
    ]
    if min(gray.size) < 300:
        w, h = gray.size
        candidates.append(gray.resize((w * 2, h * 2), Image.Resampling.NEAREST))
        candidates.append(ImageOps.invert(gray).resize((w * 2, h * 2), Image.Resampling.NEAREST))

    decoded_texts: list[str] = []
    for candidate in candidates:
        results = zbar_decode(candidate, symbols=[ZBarSymbol.QRCODE])
        if results:
            for item in results:
                txt = item.data.decode("utf-8", errors="strict").strip()
                if txt:
                    decoded_texts.append(txt)
            if decoded_texts:
                break

    if not decoded_texts:
        raise ValueError("No QR code found in the uploaded image. Try a clearer crop of the QR code.")

    last_err: Exception | None = None
    for txt in decoded_texts:
        try:
            return parse_totp_qr_payload(txt)
        except Exception as exc:
            last_err = exc
    raise ValueError(str(last_err) if last_err else "QR code did not contain a valid TOTP secret.")


def load_mode_env() -> dict[str, str]:
    """Load /etc/anyconnect-gw/mode.env key/value pairs."""
    result: dict[str, str] = {
        "EGRESS_MODE": "wireguard",
        "CLIENT_IF": "wg0",
        "CLIENT_IP": "10.66.66.1",
        "VLAN_TAG": "",
        "CT_IP": "",
        "CT_GATEWAY": "",
        "CT_HOSTNAME": "anyconnect-gw",
    }
    if MODE_ENV_PATH.exists():
        for line in MODE_ENV_PATH.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            result[k.strip()] = v.strip().strip('"').strip("'")
    live_ip = get_eth0_ipv4()
    if live_ip:
        result["CT_IP"] = live_ip
    return result


def get_eth0_ipv4() -> str:
    """Return the primary global IPv4 address assigned to eth0."""
    try:
        out = subprocess.check_output(
            ["ip", "-4", "-o", "addr", "show", "dev", "eth0", "scope", "global"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=3,
        )
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 4:
                return parts[3].split("/")[0]
    except Exception:
        pass
    return ""


def scrub_log_text(text: str, config: dict[str, Any] | None = None) -> str:
    """Scrub sensitive tokens, cookies, passwords, and TOTP secrets from log lines."""
    scrubbed = text
    if config:
        for key in ("password", "totp_secret"):
            val = config.get(key)
            if isinstance(val, str) and len(val) >= 4:
                scrubbed = scrubbed.replace(val, "[REDACTED]")
                if key == "totp_secret":
                    cleaned = re.sub(r"[\s-]+", "", val).upper()
                    if len(cleaned) >= 4:
                        scrubbed = scrubbed.replace(cleaned, "[REDACTED]")
                        scrubbed = scrubbed.replace(cleaned.lower(), "[REDACTED]")
    for pattern, repl in _SCRUB_PATTERNS:
        scrubbed = pattern.sub(repl, scrubbed)
    return scrubbed
PYEOF

  cat <<'PYEOF' >"${APP_DIR}/vpn_runner.py"
"""OpenConnect VPN runner with in-memory credentials and strict 1h/9-retry + auth circuit breakers."""

from __future__ import annotations

import collections
import email.utils
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any

from crypto_store import (
    BREAKER_HALTED_PATH,
    DNS_UPSTREAM_PATH,
    LEGACY_MANUAL_DISCONNECT_PATH,
    MANUAL_DISCONNECT_PATH,
    RETRY_STATE_PATH,
    RUNTIME_DIR,
    decrypt_config,
    load_mode_env,
    normalize_base32_totp,
)

# Cumulative retry offsets from initial failure:
# 30s -> 60s -> 2m -> 5m -> 10m -> 15m -> 30m -> 45m -> 60m
# Exactly 9 retries within a 1-hour (3600s) retry budget, then hard halt everything.
RETRY_OFFSETS_SEC: tuple[int, ...] = (30, 60, 120, 300, 600, 900, 1800, 2700, 3600)
MAX_RETRIES = len(RETRY_OFFSETS_SEC)
MAX_AUTH_FAILURES = 3
CONNECT_HANDSHAKE_TIMEOUT_SEC = 20.0
BREAKER_EXIT_CODE = 42

CONNECTED_AT_PATH = RUNTIME_DIR / "connected-at"
SESSION_META_PATH = RUNTIME_DIR / "session-meta.json"
FAIL_COUNT_PATH = RUNTIME_DIR / "watchdog-failures"
DEFAULT_ESTIMATED_SESSION_SEC = 12 * 3600

_SESSION_EXPIRE_AT_RE = re.compile(r"Session authentication will expire at\s+(.+)$")
_SESSION_TIMEOUT_SEC_RE = re.compile(r"(?i)(?:X-CSTP-Session-Timeout|Session timeout)\s*:\s*(\d+)")

_AUTH_FAIL_RE = re.compile(
    r"(?i)(login failed|login error|authentication failed|failed to obtain webvpn cookie|"
    r"user input required in non-interactive mode|invalid username or password|"
    r"cookie was rejected|401 unauthorized)"
)
_CERT_FAIL_RE = re.compile(r"(?i)(server certificate verify failed|ssl connection failure|certificate expired)")
_DEFAULT_USER_AGENT = "AnyConnect Linux_64 5.1.10.233"
_DEFAULT_VERSION_STRING = "5.1.10.233"

_shutdown_requested = False
_child_proc: subprocess.Popen[bytes] | None = None


def _handle_signal(signum: int, _frame: object) -> None:
    global _shutdown_requested
    _shutdown_requested = True
    if _child_proc is not None and _child_proc.poll() is None:
        try:
            _child_proc.send_signal(signal.SIGTERM)
        except OSError:
            pass


def _atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_suffix(path.suffix + ".tmp")
    fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, indent=2)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_path, path)
        os.chmod(path, 0o600)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def _read_retry_state() -> dict[str, Any]:
    try:
        if RETRY_STATE_PATH.exists():
            return json.loads(RETRY_STATE_PATH.read_text(encoding="utf-8"))
    except Exception:
        pass
    return {}


def _write_retry_state(
    phase: str,
    first_failure_ts: float,
    retry_index: int,
    auth_failures: int,
    next_retry_at: float,
    last_error: str,
    wait_started_at: float = 0.0,
    wait_total_sec: float = 0.0,
) -> None:
    _atomic_write_json(
        RETRY_STATE_PATH,
        {
            "phase": phase,
            "first_failure_ts": first_failure_ts,
            "retry_index": retry_index,
            "max_retries": MAX_RETRIES,
            "auth_failures": auth_failures,
            "next_retry_at": next_retry_at,
            "wait_started_at": wait_started_at,
            "wait_total_sec": wait_total_sec,
            "last_error": last_error,
            "updated_at": time.time(),
        },
    )


def _write_session_meta(connected_at: float, expires_at: float, source: str) -> None:
    duration_sec = max(60, int(round(expires_at - connected_at)))
    _atomic_write_json(
        SESSION_META_PATH,
        {
            "connected_at": connected_at,
            "expires_at": expires_at,
            "duration_sec": duration_sec,
            "source": source,
            "updated_at": time.time(),
        },
    )


def _parse_session_expiry_from_line(line: str, now_ts: float) -> float | None:
    m = _SESSION_EXPIRE_AT_RE.search(line)
    if m:
        raw_dt = " ".join(m.group(1).strip().split())
        # OpenConnect >= 9.20 uses RFC 2822 format: "Mon, 21 Dec 2026 01:03:56 UTC"
        try:
            dt = email.utils.parsedate_to_datetime(raw_dt)
            if dt is not None:
                exp = dt.timestamp()
                if exp > now_ts + 60:
                    return exp
        except Exception:
            pass
        # OpenConnect < 9.20 uses ctime format: "Thu Dec 17 18:48:54 2026"
        try:
            st = time.strptime(raw_dt, "%a %b %d %H:%M:%S %Y")
            exp = time.mktime(st)
            if exp > now_ts + 60:
                return exp
        except Exception:
            pass
    m2 = _SESSION_TIMEOUT_SEC_RE.search(line)
    if m2:
        try:
            secs = int(m2.group(1))
            if 60 <= secs <= 7 * 86400:
                return now_ts + secs
        except Exception:
            pass
    return None


def _is_manually_disconnected() -> bool:
    return MANUAL_DISCONNECT_PATH.exists() or LEGACY_MANUAL_DISCONNECT_PATH.exists()


def _stop_watchdog_completely() -> None:
    subprocess.run(
        ["systemctl", "disable", "--now", "--no-block", "anyconnect-watchdog.timer"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    subprocess.run(
        ["systemctl", "stop", "--no-block", "anyconnect-watchdog.service"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )


def _trip_circuit_breaker(reason: str, retries_attempted: int, auth_failures: int) -> int:
    """Persist breaker halt state, stop watchdog completely, and exit with BREAKER_EXIT_CODE."""
    print(f"CIRCUIT BREAKER TRIPPED: {reason}", file=sys.stderr, flush=True)
    _atomic_write_json(
        BREAKER_HALTED_PATH,
        {
            "halted_at": time.time(),
            "reason": reason,
            "retries_attempted": retries_attempted,
            "max_retries": MAX_RETRIES,
            "auth_failures": auth_failures,
        },
    )
    RETRY_STATE_PATH.unlink(missing_ok=True)
    FAIL_COUNT_PATH.unlink(missing_ok=True)
    _stop_watchdog_completely()
    return BREAKER_EXIT_CODE


def _interruptible_sleep_until(target_ts: float) -> bool:
    """Sleep until wall-clock target_ts; returns False if interrupted by shutdown signal or manual disconnect."""
    while not _shutdown_requested:
        if _is_manually_disconnected() or BREAKER_HALTED_PATH.exists():
            return False
        remaining = target_ts - time.time()
        if remaining <= 0:
            return True
        time.sleep(min(0.5, remaining))
    return False


def _create_secret_memfd(config_text: str) -> int:
    """Create an in-memory file descriptor holding OpenConnect sensitive config."""
    data = config_text.encode("utf-8")
    if hasattr(os, "memfd_create"):
        fd = os.memfd_create("oc-cfg", 0)
        os.write(fd, data)
        os.lseek(fd, 0, os.SEEK_SET)
        return fd
    r_fd, w_fd = os.pipe()
    os.write(w_fd, data)
    os.close(w_fd)
    return r_fd


def _ensure_eth0_default_route() -> None:
    """Restore eth0 default route if tun0 is absent and main table has no default route."""
    if Path("/sys/class/net/tun0").exists():
        return
    try:
        out = subprocess.check_output(["ip", "-4", "route", "show", "default"], text=True, timeout=3)
        if out.strip():
            return
        gw = load_mode_env().get("CT_GATEWAY", "").strip()
        if gw:
            subprocess.run(
                ["ip", "-4", "route", "replace", "default", "via", gw, "dev", "eth0", "onlink"],
                check=False,
                timeout=3,
            )
    except Exception:
        pass


def _clear_dns_and_restore_route() -> None:
    try:
        DNS_UPSTREAM_PATH.write_text("", encoding="utf-8")
        os.chmod(DNS_UPSTREAM_PATH, 0o644)
        CONNECTED_AT_PATH.unlink(missing_ok=True)
        SESSION_META_PATH.unlink(missing_ok=True)
        subprocess.run(
            ["systemctl", "kill", "-s", "HUP", "dnsmasq.service"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except Exception:
        pass
    _ensure_eth0_default_route()


def _tun0_connected_since(attempt_start_wall: float) -> bool:
    if not CONNECTED_AT_PATH.exists() or not Path("/sys/class/net/tun0").exists():
        return False
    try:
        ts = float(CONNECTED_AT_PATH.read_text(encoding="utf-8").strip())
        return ts >= (attempt_start_wall - 1.0)
    except Exception:
        return False


def _find_openconnect_binary() -> str:
    """Prefer /usr/local/sbin/openconnect (e.g. v9.21+) regardless of systemd PATH."""
    for candidate in ("/usr/local/sbin/openconnect", "/usr/local/bin/openconnect"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return shutil.which("openconnect") or "/usr/sbin/openconnect"


def _detect_openconnect_version(bin_path: str) -> tuple[int, int] | None:
    try:
        out = subprocess.check_output([bin_path, "--version"], text=True, stderr=subprocess.DEVNULL, timeout=3)
        m = re.search(r"OpenConnect version v?(\d+)\.(\d+)", out)
        if m:
            return int(m.group(1)), int(m.group(2))
    except Exception:
        pass
    return None


def _build_openconnect_env(bin_path: str, oc_ver: tuple[int, int] | None) -> dict[str, str]:
    """If OpenConnect < 9.20 is used with GnuTLS, restrict TLS to 1.2 to avoid STRAP #659."""
    env = dict(os.environ)
    if oc_ver is not None and oc_ver < (9, 20):
        cfg_path = RUNTIME_DIR / "gnutls-tls12.cfg"
        try:
            RUNTIME_DIR.mkdir(parents=True, exist_ok=True)
            cfg_path.write_text("[overrides]\ndisabled-version = tls1.3\n", encoding="utf-8")
            os.chmod(cfg_path, 0o644)
            env["GNUTLS_SYSTEM_PRIORITY_FILE"] = str(cfg_path)
            print(
                f"OpenConnect {oc_ver[0]}.{oc_ver[1]} < 9.20 detected; forcing TLS 1.2 via GNUTLS_SYSTEM_PRIORITY_FILE.",
                flush=True,
            )
        except Exception:
            pass
    return env


def _run_openconnect_attempt(cfg: dict[str, Any], attempt_label: str) -> tuple[int, bool, bool, str]:
    """Run one OpenConnect session. Returns (rc, ever_connected, is_auth_failure, error_summary)."""
    global _child_proc

    server_uri = (cfg.get("server_uri") or "").strip()
    username = (cfg.get("username") or "").strip()
    password = cfg.get("password") or ""
    totp_raw = (cfg.get("totp_secret") or "").strip()
    auth_group = (cfg.get("auth_group") or "").strip()
    server_cert_pin = (cfg.get("server_cert_pin") or "").strip()

    openconnect_bin = _find_openconnect_binary()
    oc_ver = _detect_openconnect_version(openconnect_bin)
    oc_env = _build_openconnect_env(openconnect_bin, oc_ver)
    user_agent = (cfg.get("user_agent") or _DEFAULT_USER_AGENT).strip()
    version_string = (cfg.get("version_string") or _DEFAULT_VERSION_STRING).strip()
    disable_dtls = bool(cfg.get("disable_dtls", True))
    cmd = [
        openconnect_bin,
        "--protocol=anyconnect",
        f"--useragent={user_agent}",
        f"--version-string={version_string}",
        "--passwd-on-stdin",
        "--non-inter",
        "--interface=tun0",
        "--script=/opt/anyconnect-gw/vpnc-script-wrapper.sh",
        "--user",
        username,
    ]
    if disable_dtls:
        cmd.append("--no-dtls")

    pass_fds: tuple[int, ...] = ()
    cfg_fd: int | None = None
    if totp_raw:
        totp_clean = normalize_base32_totp(totp_raw)
        cfg_fd = _create_secret_memfd(f"token-secret=base32:{totp_clean}\n")
        pass_fds = (cfg_fd,)
        cmd.extend(["--token-mode=totp", f"--config=/proc/self/fd/{cfg_fd}"])

    if auth_group:
        cmd.extend(["--authgroup", auth_group])
    if server_cert_pin:
        cmd.extend(["--servercert", server_cert_pin])
    cmd.append(server_uri)

    ver_str = f"v{oc_ver[0]}.{oc_ver[1]}" if oc_ver else "unknown"
    transport = "CSTP/TLS-only" if disable_dtls else "DTLS+CSTP"
    print(
        f"Starting OpenConnect {ver_str} ({attempt_label}, {transport}) to {server_uri} "
        f"(user={username}, totp={'enabled' if totp_raw else 'disabled'})...",
        flush=True,
    )

    attempt_wall = time.time()
    attempt_mono = time.monotonic()
    recent_lines: collections.deque[str] = collections.deque(maxlen=60)
    ever_connected = False
    timed_out = False
    session_meta_lock = threading.Lock()
    server_expires_at: list[float] = [0.0]

    def _stream_reader(pipe: Any) -> None:
        try:
            for raw_line in iter(pipe.readline, b""):
                line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
                recent_lines.append(line)
                print(line, flush=True)
                exp_ts = _parse_session_expiry_from_line(line, time.time())
                if exp_ts is not None:
                    with session_meta_lock:
                        server_expires_at[0] = exp_ts
                        conn_ts = attempt_wall
                        try:
                            if CONNECTED_AT_PATH.exists():
                                conn_ts = float(CONNECTED_AT_PATH.read_text(encoding="utf-8").strip())
                        except Exception:
                            pass
                        _write_session_meta(conn_ts, exp_ts, "server")
        except Exception:
            pass
        finally:
            try:
                pipe.close()
            except Exception:
                pass

    reader_thread: threading.Thread | None = None
    try:
        _child_proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            pass_fds=pass_fds,
            env=oc_env,
        )
        if cfg_fd is not None:
            os.close(cfg_fd)
            cfg_fd = None

        reader_thread = threading.Thread(target=_stream_reader, args=(_child_proc.stdout,), daemon=True)
        reader_thread.start()

        assert _child_proc.stdin is not None
        try:
            _child_proc.stdin.write((password + "\n").encode("utf-8"))
            _child_proc.stdin.flush()
        except BrokenPipeError:
            pass
        finally:
            _child_proc.stdin.close()

        while True:
            rc = _child_proc.poll()
            if not ever_connected and _tun0_connected_since(attempt_wall):
                ever_connected = True
                _write_retry_state("connected", 0.0, 0, 0, 0.0, "")
                with session_meta_lock:
                    if server_expires_at[0] <= 0.0:
                        conn_ts = attempt_wall
                        try:
                            if CONNECTED_AT_PATH.exists():
                                conn_ts = float(CONNECTED_AT_PATH.read_text(encoding="utf-8").strip())
                        except Exception:
                            pass
                        _write_session_meta(conn_ts, conn_ts + DEFAULT_ESTIMATED_SESSION_SEC, "estimated")
            if rc is not None:
                break
            if _shutdown_requested:
                try:
                    _child_proc.send_signal(signal.SIGTERM)
                except OSError:
                    pass
                break
            if not ever_connected and (time.monotonic() - attempt_mono) >= CONNECT_HANDSHAKE_TIMEOUT_SEC:
                timed_out = True
                print(
                    f"OpenConnect handshake timed out after {int(CONNECT_HANDSHAKE_TIMEOUT_SEC)}s; terminating attempt.",
                    file=sys.stderr,
                    flush=True,
                )
                try:
                    _child_proc.terminate()
                except OSError:
                    pass
                try:
                    _child_proc.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    try:
                        _child_proc.kill()
                    except OSError:
                        pass
                break
            time.sleep(0.5)

        rc = _child_proc.wait(timeout=10)
    finally:
        if cfg_fd is not None:
            try:
                os.close(cfg_fd)
            except OSError:
                pass
        if reader_thread is not None:
            reader_thread.join(timeout=2)
        _child_proc = None

    joined = "\n".join(recent_lines)
    is_auth_fail = (not ever_connected) and bool(_AUTH_FAIL_RE.search(joined))
    if timed_out:
        summary = f"Connection handshake timed out ({int(CONNECT_HANDSHAKE_TIMEOUT_SEC)}s)"
    elif is_auth_fail:
        summary = "Authentication failed (Login failed / invalid credentials or 2FA)"
    elif _CERT_FAIL_RE.search(joined):
        summary = "TLS certificate verification failed"
    else:
        summary = f"OpenConnect exited (rc={rc})"
    return rc, ever_connected, is_auth_fail, summary


def main() -> int:
    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    if _is_manually_disconnected():
        _stop_watchdog_completely()
        print("Manual disconnect is active; staying stopped until user reconnects.", flush=True)
        return BREAKER_EXIT_CODE

    if BREAKER_HALTED_PATH.exists():
        _stop_watchdog_completely()
        print("Circuit breaker is halted; manual reconnect required via Web UI.", file=sys.stderr, flush=True)
        return BREAKER_EXIT_CODE

    _ensure_eth0_default_route()

    cfg = decrypt_config()
    if not cfg:
        print("VPN is not configured yet (/etc/anyconnect-gw/config.enc missing).", flush=True)
        return BREAKER_EXIT_CODE

    if not (cfg.get("server_uri") or "").strip() or not (cfg.get("username") or "").strip() or not (cfg.get("password") or ""):
        return _trip_circuit_breaker("Incomplete VPN configuration (server URI, username, password required).", 0, 0)

    # Restore persisted retry progress if restarted mid-window (never reset by watchdog)
    saved = _read_retry_state()
    first_failure_ts = float(saved.get("first_failure_ts", 0.0) or 0.0)
    retry_index = int(saved.get("retry_index", 0) or 0)
    auth_failures = int(saved.get("auth_failures", 0) or 0)
    next_retry_at = float(saved.get("next_retry_at", 0.0) or 0.0)

    if retry_index >= MAX_RETRIES and next_retry_at <= 0.0 and first_failure_ts > 0.0:
        return _trip_circuit_breaker(
            f"Halted: retry budget ({MAX_RETRIES}/{MAX_RETRIES} over 60m) already exhausted.",
            MAX_RETRIES,
            auth_failures,
        )

    if next_retry_at > time.time() and retry_index > 0:
        print(
            f"Resuming retry backoff ({retry_index}/{MAX_RETRIES}) for {int(next_retry_at - time.time())}s...",
            flush=True,
        )
        if not _interruptible_sleep_until(next_retry_at):
            return 0

    while not _shutdown_requested:
        if _is_manually_disconnected() or BREAKER_HALTED_PATH.exists():
            _stop_watchdog_completely()
            return BREAKER_EXIT_CODE

        attempt_label = "initial session" if retry_index == 0 else f"retry {retry_index}/{MAX_RETRIES}"
        attempt_now = time.time()
        _write_retry_state(
            "connecting",
            first_failure_ts,
            retry_index,
            auth_failures,
            0.0,
            "",
            wait_started_at=attempt_now,
            wait_total_sec=CONNECT_HANDSHAKE_TIMEOUT_SEC,
        )

        rc, ever_connected, is_auth_fail, summary = _run_openconnect_attempt(cfg, attempt_label)

        if _shutdown_requested or _is_manually_disconnected():
            _clear_dns_and_restore_route()
            RETRY_STATE_PATH.unlink(missing_ok=True)
            print("OpenConnect stopped cleanly.", flush=True)
            return 0

        _clear_dns_and_restore_route()
        now = time.time()

        if ever_connected:
            # A previously healthy tunnel ended (e.g., 12h/14h corporate expiry) -> fresh 1h / 9-retry budget
            first_failure_ts = now
            retry_index = 0
            auth_failures = 0
            print(f"Live VPN session ended ({summary}); starting fresh 1h/9-retry schedule.", flush=True)
        else:
            if first_failure_ts <= 0.0:
                first_failure_ts = now
            if is_auth_fail:
                auth_failures += 1
                print(
                    f"Authentication failure ({auth_failures}/{MAX_AUTH_FAILURES}): {summary}",
                    file=sys.stderr,
                    flush=True,
                )
                if auth_failures >= MAX_AUTH_FAILURES:
                    return _trip_circuit_breaker(
                        f"Halted after {auth_failures} consecutive authentication failures ({summary}). "
                        "VPN service and watchdog stopped. Fix credentials/settings and reconnect manually.",
                        retry_index,
                        auth_failures,
                    )

        if retry_index >= MAX_RETRIES:
            return _trip_circuit_breaker(
                f"Halted after {MAX_RETRIES} retries over 60 minutes (30s→60s→2m→5m→10m→15m→30m→45m→60m; "
                f"last error: {summary}). VPN service and watchdog stopped. Only manual reconnect can retry.",
                MAX_RETRIES,
                auth_failures,
            )

        offset_sec = RETRY_OFFSETS_SEC[retry_index]
        target_ts = first_failure_ts + offset_sec
        if target_ts < now + 5.0:
            target_ts = now + 5.0

        retry_index += 1
        wait_sec = max(1, int(round(target_ts - now)))
        print(
            f"Scheduling retry {retry_index}/{MAX_RETRIES} in {wait_sec}s "
            f"(+{offset_sec}s mark of 60m budget; last error: {summary}).",
            file=sys.stderr,
            flush=True,
        )
        _write_retry_state(
            "backing_off",
            first_failure_ts,
            retry_index,
            auth_failures,
            target_ts,
            summary,
            wait_started_at=now,
            wait_total_sec=max(1.0, target_ts - now),
        )

        if not _interruptible_sleep_until(target_ts):
            return 0

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF

  cat <<'PYEOF' >"${APP_DIR}/watchdog.py"
"""AnyConnect VPN tunnel health watchdog (runs every 60s via systemd timer).

Only intervenes on a genuinely hung live tunnel; NEVER resets retry backoff
and immediately exits when manually disconnected or halted by the circuit breaker.
"""

from __future__ import annotations

import ipaddress
import json
import os
import random
import socket
import struct
import subprocess
import sys
from pathlib import Path

from crypto_store import (
    BREAKER_HALTED_PATH,
    CONFIG_ENC_PATH,
    DNS_UPSTREAM_PATH,
    LEGACY_MANUAL_DISCONNECT_PATH,
    MANUAL_DISCONNECT_PATH,
    RETRY_STATE_PATH,
    RUNTIME_DIR,
    decrypt_config,
)

FAIL_COUNT_PATH = RUNTIME_DIR / "watchdog-failures"


def _read_failures() -> int:
    try:
        return int(FAIL_COUNT_PATH.read_text(encoding="utf-8").strip())
    except Exception:
        return 0


def _write_failures(count: int) -> None:
    RUNTIME_DIR.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(FAIL_COUNT_PATH), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(f"{count}\n")


def _tun0_has_ipv4() -> bool:
    if not Path("/sys/class/net/tun0").exists():
        return False
    try:
        out = subprocess.check_output(
            ["ip", "-4", "-o", "addr", "show", "dev", "tun0"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=3,
        )
        return " inet " in out
    except Exception:
        return False


def _read_vpn_dns_servers() -> list[str]:
    servers: list[str] = []
    if DNS_UPSTREAM_PATH.exists():
        for line in DNS_UPSTREAM_PATH.read_text(encoding="utf-8").splitlines():
            parts = line.strip().split()
            if len(parts) >= 2 and parts[0] == "nameserver":
                servers.append(parts[1])
    return servers


def _build_dns_query(hostname: str) -> tuple[int, bytes]:
    txid = random.randint(1, 65535)
    header = struct.pack("!HHHHHH", txid, 0x0100, 1, 0, 0, 0)
    qname = b"".join(
        bytes([len(label)]) + label.encode("ascii")
        for label in hostname.strip(".").split(".")
        if label
    ) + b"\x00"
    question = qname + struct.pack("!HH", 1, 1)  # Type A, Class IN
    return txid, header + question


def _dns_query_over_tun0(hostname: str, server_ip: str, timeout: float = 3.0) -> bool:
    """Send a fresh uncached UDP DNS query directly to corporate DNS via tun0."""
    txid, packet = _build_dns_query(hostname)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.settimeout(timeout)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, b"tun0\x00")
        sock.sendto(packet, (server_ip, 53))
        resp, _ = sock.recvfrom(512)
        if len(resp) < 12:
            return False
        resp_txid, flags, _qd, ancount, _ns, _ar = struct.unpack("!HHHHHH", resp[:12])
        rcode = flags & 0x000F
        return resp_txid == txid and rcode == 0 and ancount >= 1
    except Exception:
        return False
    finally:
        sock.close()


def _ping_over_tun0(target: str) -> bool:
    try:
        res = subprocess.run(
            ["ping", "-c", "1", "-W", "3", "-I", "tun0", target],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
        return res.returncode == 0
    except Exception:
        return False


def _check_target(target: str) -> tuple[bool, str]:
    target = target.strip()
    if not target:
        return True, "tun0 is up (no watchdog target configured)"

    is_ip = False
    try:
        ipaddress.ip_address(target)
        is_ip = True
    except ValueError:
        is_ip = False

    if is_ip:
        if _ping_over_tun0(target):
            return True, f"ICMP reply received from {target} via tun0"
        return False, f"No ICMP reply from {target} via tun0"

    dns_servers = _read_vpn_dns_servers()
    for ns in dns_servers:
        if _dns_query_over_tun0(target, ns):
            return True, f"DNS record {target} resolved via corporate DNS {ns} over tun0"

    if _ping_over_tun0(target):
        return True, f"Host {target} responded to ping via tun0"

    return False, f"Watchdog target '{target}' failed live DNS/ICMP verification over tun0"


def _service_is_active(unit: str) -> bool:
    res = subprocess.run(
        ["systemctl", "is-active", "--quiet", unit],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return res.returncode == 0


def _runner_in_retry_phase() -> bool:
    try:
        if RETRY_STATE_PATH.exists():
            st = json.loads(RETRY_STATE_PATH.read_text(encoding="utf-8"))
            return st.get("phase") in ("connecting", "backing_off")
    except Exception:
        pass
    return False


def main() -> int:
    if not CONFIG_ENC_PATH.exists():
        _write_failures(0)
        return 0

    if BREAKER_HALTED_PATH.exists():
        _write_failures(0)
        subprocess.run(
            ["systemctl", "disable", "--now", "--no-block", "anyconnect-watchdog.timer"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        return 0

    if MANUAL_DISCONNECT_PATH.exists() or LEGACY_MANUAL_DISCONNECT_PATH.exists():
        _write_failures(0)
        return 0

    # Never interrupt vpn_runner.py while it is executing its 1h / 9-retry backoff schedule
    if _service_is_active("anyconnect-vpn.service") and _runner_in_retry_phase():
        _write_failures(0)
        return 0

    cfg = decrypt_config()
    if not cfg:
        _write_failures(0)
        return 0

    target = (cfg.get("watchdog_target") or "").strip()
    prev_failures = _read_failures()

    if not _tun0_has_ipv4():
        ok, reason = False, "tun0 interface is missing or has no IPv4 address"
    else:
        ok, reason = _check_target(target)

    if ok:
        if prev_failures > 0:
            print(f"Watchdog recovered: {reason}", flush=True)
        _write_failures(0)
        return 0

    failures = prev_failures + 1
    _write_failures(failures)
    print(f"Watchdog check failed ({failures}/2): {reason}", file=sys.stderr, flush=True)

    if failures >= 2:
        # Re-check breaker/manual flags before restarting; NEVER wipe retry-state.json!
        if BREAKER_HALTED_PATH.exists() or MANUAL_DISCONNECT_PATH.exists() or LEGACY_MANUAL_DISCONNECT_PATH.exists():
            _write_failures(0)
            return 0
        print("Two consecutive watchdog checks failed on live tunnel; restarting anyconnect-vpn.service...", file=sys.stderr, flush=True)
        _write_failures(0)
        subprocess.run(["systemctl", "restart", "anyconnect-vpn.service"], check=False)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF

  cat <<'PYEOF' >"${APP_DIR}/webui.py"
"""Lightweight HTTPS FastAPI configuration & status UI for anyconnect-gw."""

from __future__ import annotations

import hmac
import json
import os
import re
import secrets
import subprocess
import time
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from fastapi import FastAPI, File, Form, HTTPException, Request, Response, UploadFile, status
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse
from fastapi.templating import Jinja2Templates

from crypto_store import (
    BREAKER_HALTED_PATH,
    CONFIG_ENC_PATH,
    LEGACY_MANUAL_DISCONNECT_PATH,
    MANUAL_DISCONNECT_PATH,
    RETRY_STATE_PATH,
    RUNTIME_DIR,
    UDM_WG_CONF_PATH,
    decode_totp_qr_bytes,
    decrypt_config,
    encrypt_config,
    generate_totp_code,
    load_mode_env,
    normalize_base32_totp,
    scrub_log_text,
    set_admin_password,
    verify_admin_password,
)

APP_DIR = Path("/opt/anyconnect-gw")
TEMPLATES = Jinja2Templates(directory=str(APP_DIR / "templates"))
SESSION_COOKIE = "anyconnect_gw_session"
SESSION_TTL_SECONDS = 12 * 3600
LOGIN_WINDOW_SECONDS = 300
LOGIN_MAX_ATTEMPTS = 10

CONNECTED_AT_PATH = RUNTIME_DIR / "connected-at"
SESSION_META_PATH = RUNTIME_DIR / "session-meta.json"
BACKOFF_PATH = RUNTIME_DIR / "backoff.json"
FAIL_COUNT_PATH = RUNTIME_DIR / "watchdog-failures"
DEFAULT_ESTIMATED_SESSION_SEC = 12 * 3600
HANDSHAKE_TIMEOUT_SEC = 20
RETRY_BUDGET_WINDOW_SEC = 3600

# In-memory sessions: token -> {"expires": float, "csrf": str}
_SESSIONS: dict[str, dict[str, Any]] = {}
_LOGIN_ATTEMPTS: dict[str, list[float]] = defaultdict(list)

app = FastAPI(title="AnyConnect VPN Gateway", docs_url=None, redoc_url=None, openapi_url=None)


@app.middleware("http")
async def security_headers_middleware(request: Request, call_next: Any) -> Response:
    response: Response = await call_next(request)
    response.headers["X-Frame-Options"] = "DENY"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["Content-Security-Policy"] = (
        "default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'"
    )
    if request.url.path.startswith("/api/"):
        response.headers["Cache-Control"] = "no-store"
    return response


def _prune_sessions() -> None:
    now = time.time()
    expired = [tok for tok, meta in _SESSIONS.items() if meta["expires"] <= now]
    for tok in expired:
        _SESSIONS.pop(tok, None)


def _get_session(request: Request) -> dict[str, Any] | None:
    _prune_sessions()
    token = request.cookies.get(SESSION_COOKIE)
    if not token:
        return None
    meta = _SESSIONS.get(token)
    if not meta or meta["expires"] <= time.time():
        _SESSIONS.pop(token, None)
        return None
    return meta


def _require_session_api(request: Request) -> dict[str, Any]:
    sess = _get_session(request)
    if not sess:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Authentication required.")
    return sess


def _verify_csrf(request: Request, sess: dict[str, Any], form_token: str | None = None) -> None:
    candidate = form_token or request.headers.get("X-CSRF-Token", "")
    if not candidate or not hmac.compare_digest(candidate, str(sess["csrf"])):
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Invalid CSRF token.")


def _check_rate_limit(client_ip: str) -> None:
    now = time.time()
    recent = [ts for ts in _LOGIN_ATTEMPTS[client_ip] if now - ts < LOGIN_WINDOW_SECONDS]
    _LOGIN_ATTEMPTS[client_ip] = recent
    if len(recent) >= LOGIN_MAX_ATTEMPTS:
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Too many failed login attempts. Try again in 5 minutes.",
        )


def _format_duration(seconds: int) -> str:
    if seconds < 0:
        seconds = 0
    days, rem = divmod(seconds, 86400)
    hours, rem = divmod(rem, 3600)
    minutes, secs = divmod(rem, 60)
    parts: list[str] = []
    if days:
        parts.append(f"{days}d")
    if hours or days:
        parts.append(f"{hours}h")
    if minutes or hours or days:
        parts.append(f"{minutes}m")
    parts.append(f"{secs}s")
    return " ".join(parts)


def _run_cmd(args: list[str], timeout: float = 4.0) -> tuple[int, str]:
    try:
        res = subprocess.run(
            args,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return res.returncode, res.stdout.strip()
    except Exception:
        return 1, ""


def _get_tun0_info() -> dict[str, Any]:
    if not Path("/sys/class/net/tun0").exists():
        return {"up": False, "ip": None, "mtu": None}
    rc, out = _run_cmd(["ip", "-4", "-o", "addr", "show", "dev", "tun0"])
    ip_addr = None
    if rc == 0 and out:
        parts = out.split()
        if len(parts) >= 4:
            ip_addr = parts[3].split("/")[0]
    mtu = None
    mtu_path = Path("/sys/class/net/tun0/mtu")
    if mtu_path.exists():
        try:
            mtu = int(mtu_path.read_text(encoding="utf-8").strip())
        except Exception:
            pass
    return {"up": bool(ip_addr), "ip": ip_addr, "mtu": mtu}


def _get_wg_handshake() -> dict[str, Any]:
    rc, out = _run_cmd(["wg", "show", "wg0", "latest-handshakes"])
    if rc != 0 or not out:
        return {"epoch": 0, "iso": None, "ago": "No handshake yet"}
    latest = 0
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[1].isdigit():
            latest = max(latest, int(parts[1]))
    if latest == 0:
        return {"epoch": 0, "iso": None, "ago": "No handshake yet"}
    iso = datetime.fromtimestamp(latest, tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    age = max(0, int(time.time()) - latest)
    return {"epoch": latest, "iso": iso, "ago": f"{_format_duration(age)} ago"}


def _read_json_file(path: Path) -> dict[str, Any]:
    try:
        if path.exists():
            return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        pass
    return {}


def _is_manually_disconnected() -> bool:
    return MANUAL_DISCONNECT_PATH.exists() or LEGACY_MANUAL_DISCONNECT_PATH.exists()


def _collect_status() -> dict[str, Any]:
    mode_env = load_mode_env()
    tun0 = _get_tun0_info()
    _, svc_state = _run_cmd(["systemctl", "is-active", "anyconnect-vpn.service"])
    _, wd_state = _run_cmd(["systemctl", "is-active", "anyconnect-watchdog.timer"])
    _, nft_state = _run_cmd(["systemctl", "is-active", "nftables.service"])

    configured = CONFIG_ENC_PATH.exists()
    manual_disc = _is_manually_disconnected()
    breaker = _read_json_file(BREAKER_HALTED_PATH)
    breaker_halted = bool(breaker)
    retry_st = _read_json_file(RETRY_STATE_PATH)

    now = time.time()
    uptime_seconds = 0
    uptime_human = "—"
    connected_at = 0.0
    if tun0["up"] and CONNECTED_AT_PATH.exists():
        try:
            connected_at = float(CONNECTED_AT_PATH.read_text(encoding="utf-8").strip())
            uptime_seconds = max(0, int(now - connected_at))
            uptime_human = _format_duration(uptime_seconds)
        except Exception:
            pass

    session_meta = _read_json_file(SESSION_META_PATH) if tun0["up"] else {}
    session_connected_at = float(session_meta.get("connected_at", 0.0) or 0.0) or connected_at
    session_expires_at = float(session_meta.get("expires_at", 0.0) or 0.0)
    session_source = str(session_meta.get("source", "") or "")
    if tun0["up"] and session_connected_at > 0 and session_expires_at <= 0:
        session_expires_at = session_connected_at + DEFAULT_ESTIMATED_SESSION_SEC
        session_source = "estimated"
    session_duration = max(1, int(round(session_expires_at - session_connected_at))) if session_expires_at > session_connected_at else 0
    session_remaining = max(0, int(round(session_expires_at - now))) if session_expires_at > 0 else 0
    session_pct = (
        round(min(100.0, max(0.0, ((now - session_connected_at) / session_duration) * 100.0)), 1)
        if session_duration > 0 and tun0["up"]
        else 0.0
    )
    session_expires_iso = (
        datetime.fromtimestamp(session_expires_at, tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
        if session_expires_at > 0 and tun0["up"]
        else None
    )

    watchdog_failures = 0
    if FAIL_COUNT_PATH.exists():
        try:
            watchdog_failures = int(FAIL_COUNT_PATH.read_text(encoding="utf-8").strip())
        except Exception:
            pass

    retry_index = int(retry_st.get("retry_index", 0) or 0)
    max_retries = int(retry_st.get("max_retries", 9) or 9)
    first_failure_ts = float(retry_st.get("first_failure_ts", 0.0) or 0.0)
    next_retry_at = float(retry_st.get("next_retry_at", 0.0) or 0.0)
    wait_started_at = float(retry_st.get("wait_started_at", 0.0) or 0.0)
    wait_total_sec = float(retry_st.get("wait_total_sec", 0.0) or 0.0)
    next_retry_in = max(0, int(round(next_retry_at - now))) if next_retry_at > 0 else 0
    last_error = str(retry_st.get("last_error", "") or "")
    retry_phase = str(retry_st.get("phase", "") or "")

    breaker_halted_iso = None
    if breaker_halted and breaker.get("halted_at"):
        try:
            breaker_halted_iso = datetime.fromtimestamp(
                float(breaker["halted_at"]), tz=timezone.utc
            ).strftime("%Y-%m-%d %H:%M:%S UTC")
        except Exception:
            pass

    if not configured:
        conn_state = "unconfigured"
    elif breaker_halted:
        conn_state = "halted"
    elif manual_disc:
        conn_state = "disconnected"
    elif tun0["up"]:
        conn_state = "connected"
    elif svc_state == "active" and retry_phase == "backing_off":
        conn_state = "backing_off"
    elif svc_state in ("active", "activating"):
        conn_state = "connecting"
    else:
        conn_state = "disconnected"

    result: dict[str, Any] = {
        "egress_mode": mode_env["EGRESS_MODE"],
        "client_if": mode_env["CLIENT_IF"],
        "client_ip": mode_env["CLIENT_IP"],
        "vlan_tag": mode_env.get("VLAN_TAG", ""),
        "ct_ip": mode_env["CT_IP"],
        "hostname": mode_env["CT_HOSTNAME"],
        "configured": configured,
        "connection_state": conn_state,
        "tunnel_up": tun0["up"],
        "tunnel_ip": tun0["ip"],
        "tunnel_mtu": tun0["mtu"],
        "service_state": svc_state or "inactive",
        "watchdog_active": wd_state == "active",
        "manual_disconnect": manual_disc,
        "breaker_halted": breaker_halted,
        "breaker_reason": str(breaker.get("reason", "")) if breaker_halted else "",
        "breaker_halted_iso": breaker_halted_iso,
        "breaker_retries": int(breaker.get("retries_attempted", 0) or 0) if breaker_halted else 0,
        "retry_index": retry_index,
        "max_retries": max_retries,
        "next_retry_in": next_retry_in,
        "next_retry_human": _format_duration(next_retry_in) if next_retry_in > 0 else "",
        "last_error": last_error,
        "uptime_seconds": uptime_seconds,
        "uptime_human": uptime_human,
        "killswitch_active": nft_state == "active",
        "watchdog_failures": watchdog_failures,
        "wireguard_handshake": None,
        "server_now": now,
        "session": {
            "connected_at": session_connected_at if tun0["up"] else 0.0,
            "expires_at": session_expires_at if tun0["up"] else 0.0,
            "duration_sec": session_duration if tun0["up"] else 0,
            "remaining_sec": session_remaining if tun0["up"] else 0,
            "percent": session_pct,
            "expires_iso": session_expires_iso,
            "source": session_source if tun0["up"] else "",
        },
        "reconnect_progress": {
            "phase": conn_state,
            "wait_started_at": wait_started_at,
            "next_retry_at": next_retry_at,
            "wait_total_sec": wait_total_sec,
            "first_failure_ts": first_failure_ts,
            "budget_end_ts": (first_failure_ts + RETRY_BUDGET_WINDOW_SEC) if first_failure_ts > 0 else 0.0,
            "handshake_timeout_sec": HANDSHAKE_TIMEOUT_SEC,
        },
    }
    if mode_env["EGRESS_MODE"] == "wireguard":
        result["wireguard_handshake"] = _get_wg_handshake()
    return result


def _start_vpn_and_watchdog() -> None:
    """Clear halt/manual-disconnect flags, enable watchdog timer, and start VPN service."""
    BREAKER_HALTED_PATH.unlink(missing_ok=True)
    MANUAL_DISCONNECT_PATH.unlink(missing_ok=True)
    LEGACY_MANUAL_DISCONNECT_PATH.unlink(missing_ok=True)
    RETRY_STATE_PATH.unlink(missing_ok=True)
    SESSION_META_PATH.unlink(missing_ok=True)
    BACKOFF_PATH.unlink(missing_ok=True)
    FAIL_COUNT_PATH.unlink(missing_ok=True)
    subprocess.run(["systemctl", "enable", "--now", "anyconnect-watchdog.timer"], check=False)
    subprocess.run(["systemctl", "reset-failed", "anyconnect-vpn.service"], check=False)
    subprocess.run(["systemctl", "restart", "anyconnect-vpn.service"], check=False)


def _stop_vpn_and_watchdog() -> None:
    """Persist manual disconnect and stop both VPN service and watchdog completely."""
    MANUAL_DISCONNECT_PATH.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(MANUAL_DISCONNECT_PATH), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write("1\n")
    LEGACY_MANUAL_DISCONNECT_PATH.unlink(missing_ok=True)
    RETRY_STATE_PATH.unlink(missing_ok=True)
    SESSION_META_PATH.unlink(missing_ok=True)
    BACKOFF_PATH.unlink(missing_ok=True)
    FAIL_COUNT_PATH.unlink(missing_ok=True)
    subprocess.run(["systemctl", "disable", "--now", "anyconnect-watchdog.timer"], check=False)
    subprocess.run(["systemctl", "stop", "anyconnect-watchdog.service"], check=False)
    subprocess.run(["systemctl", "stop", "anyconnect-vpn.service"], check=False)


def _safe_config_view(sess: dict[str, Any] | None = None) -> dict[str, Any]:
    """Return non-secret configuration fields and boolean indicators for stored secrets."""
    cfg = decrypt_config() or {}
    return {
        "configured": bool(cfg),
        "server_uri": cfg.get("server_uri", ""),
        "auth_group": cfg.get("auth_group", ""),
        "server_cert_pin": cfg.get("server_cert_pin", ""),
        "username": cfg.get("username", ""),
        "watchdog_target": cfg.get("watchdog_target", ""),
        "disable_dtls": bool(cfg.get("disable_dtls", True)),
        "password_set": bool(cfg.get("password")),
        "totp_secret_set": bool(cfg.get("totp_secret")),
        "pending_totp_set": bool(sess and sess.get("pending_totp_secret")),
        "pending_totp_label": str(sess.get("pending_totp_label", "")) if sess else "",
    }


@app.get("/login", response_class=HTMLResponse)
async def login_page(request: Request) -> Response:
    if _get_session(request):
        return RedirectResponse(url="/", status_code=status.HTTP_303_SEE_OTHER)
    mode_env = load_mode_env()
    return TEMPLATES.TemplateResponse(
        request=request,
        name="login.html",
        context={"error": None, "hostname": mode_env["CT_HOSTNAME"]},
    )


@app.post("/login", response_class=HTMLResponse)
async def login_submit(request: Request, password: str = Form(...)) -> Response:
    client_ip = request.client.host if request.client else "unknown"
    try:
        _check_rate_limit(client_ip)
    except HTTPException as exc:
        mode_env = load_mode_env()
        return TEMPLATES.TemplateResponse(
            request=request,
            name="login.html",
            context={"error": exc.detail, "hostname": mode_env["CT_HOSTNAME"]},
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
        )

    if not verify_admin_password(password):
        _LOGIN_ATTEMPTS[client_ip].append(time.time())
        mode_env = load_mode_env()
        return TEMPLATES.TemplateResponse(
            request=request,
            name="login.html",
            context={"error": "Invalid password.", "hostname": mode_env["CT_HOSTNAME"]},
            status_code=status.HTTP_401_UNAUTHORIZED,
        )

    _LOGIN_ATTEMPTS.pop(client_ip, None)
    token = secrets.token_urlsafe(32)
    _SESSIONS[token] = {
        "expires": time.time() + SESSION_TTL_SECONDS,
        "csrf": secrets.token_urlsafe(24),
    }
    resp = RedirectResponse(url="/", status_code=status.HTTP_303_SEE_OTHER)
    resp.set_cookie(
        key=SESSION_COOKIE,
        value=token,
        max_age=SESSION_TTL_SECONDS,
        httponly=True,
        secure=True,
        samesite="strict",
    )
    return resp


@app.post("/logout")
async def logout(request: Request, csrf_token: str = Form("")) -> Response:
    sess = _get_session(request)
    if sess:
        _verify_csrf(request, sess, csrf_token)
    token = request.cookies.get(SESSION_COOKIE)
    if token:
        _SESSIONS.pop(token, None)
    resp = RedirectResponse(url="/login", status_code=status.HTTP_303_SEE_OTHER)
    resp.delete_cookie(SESSION_COOKIE)
    return resp


@app.get("/", response_class=HTMLResponse)
async def dashboard(request: Request) -> Response:
    sess = _get_session(request)
    if not sess:
        return RedirectResponse(url="/login", status_code=status.HTTP_303_SEE_OTHER)
    return TEMPLATES.TemplateResponse(
        request=request,
        name="index.html",
        context={
            "status": _collect_status(),
            "config": _safe_config_view(sess),
            "csrf_token": sess["csrf"],
        },
    )


@app.get("/api/status")
async def api_status(request: Request) -> JSONResponse:
    _require_session_api(request)
    return JSONResponse(_collect_status())


@app.get("/api/config")
async def api_get_config(request: Request) -> JSONResponse:
    sess = _require_session_api(request)
    return JSONResponse(_safe_config_view(sess))


@app.get("/api/totp-code")
async def api_totp_code(request: Request) -> JSONResponse:
    """Return the current ephemeral 6-digit TOTP code + countdown (never the raw secret)."""
    sess = _require_session_api(request)
    pending = str(sess.get("pending_totp_secret", "")).strip()
    if pending:
        info = generate_totp_code(pending)
        return JSONResponse({"available": True, "source": "staged", **info})
    cfg = decrypt_config() or {}
    saved = str(cfg.get("totp_secret", "")).strip()
    if saved:
        info = generate_totp_code(saved)
        return JSONResponse({"available": True, "source": "saved", **info})
    return JSONResponse({"available": False, "source": None, "code": None, "remaining": 0, "period": 30})


@app.post("/api/totp-qr")
async def api_upload_totp_qr(request: Request, file: UploadFile = File(...)) -> JSONResponse:
    """Decode an uploaded TOTP QR code strictly in memory and stage the secret in session."""
    sess = _require_session_api(request)
    _verify_csrf(request, sess)
    raw = await file.read(5 * 1024 * 1024 + 1)
    if len(raw) > 5 * 1024 * 1024:
        raise HTTPException(status_code=413, detail="QR image exceeds maximum size (5 MB).")
    try:
        parsed = decode_totp_qr_bytes(raw)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc

    # Store secret strictly in server-side session memory; NEVER return it in response
    sess["pending_totp_secret"] = parsed["secret"]
    label_parts = [p for p in (parsed.get("issuer"), parsed.get("account")) if p]
    label = " · ".join(label_parts) if label_parts else "Base32 TOTP secret"
    sess["pending_totp_label"] = label
    return JSONResponse(
        {
            "ok": True,
            "pending_totp_set": True,
            "issuer": parsed.get("issuer", ""),
            "account": parsed.get("account", ""),
            "label": label,
            "message": f"QR code decoded ({label}). Click Save & Reconnect to encrypt and apply.",
        }
    )


@app.post("/api/totp-qr/clear")
async def api_clear_totp_qr(request: Request) -> JSONResponse:
    sess = _require_session_api(request)
    _verify_csrf(request, sess)
    sess.pop("pending_totp_secret", None)
    sess.pop("pending_totp_label", None)
    return JSONResponse({"ok": True, "pending_totp_set": False, "message": "Staged QR secret cleared."})


@app.post("/api/config")
async def api_save_config(request: Request) -> JSONResponse:
    sess = _require_session_api(request)
    _verify_csrf(request, sess)
    body = await request.json()

    existing = decrypt_config() or {}

    server_uri = str(body.get("server_uri", "")).strip()
    auth_group = str(body.get("auth_group", "")).strip()
    server_cert_pin = str(body.get("server_cert_pin", "")).strip()
    username = str(body.get("username", "")).strip()
    watchdog_target = str(body.get("watchdog_target", "")).strip()
    disable_dtls = bool(body.get("disable_dtls", True))
    new_password = str(body.get("password", ""))
    new_totp = str(body.get("totp_secret", "")).strip()

    if not server_uri:
        raise HTTPException(status_code=400, detail="VPN Server URI is required.")
    if not re.match(r"^[^\s\"'`$\\;|<>]+$", server_uri):
        raise HTTPException(status_code=400, detail="VPN Server URI contains invalid characters.")
    if not username:
        raise HTTPException(status_code=400, detail="Username is required.")
    if server_cert_pin and not server_cert_pin.startswith("pin-sha256:"):
        raise HTTPException(status_code=400, detail="Server certificate pin must start with 'pin-sha256:'.")

    password = new_password if new_password else existing.get("password", "")
    if not password:
        raise HTTPException(status_code=400, detail="VPN Password is required.")

    pending_totp = str(sess.get("pending_totp_secret", ""))
    if new_totp:
        try:
            totp_secret = normalize_base32_totp(new_totp)
        except Exception as exc:
            raise HTTPException(status_code=400, detail=f"Invalid Base32 TOTP secret: {exc}") from exc
    elif pending_totp:
        totp_secret = pending_totp
    else:
        totp_secret = existing.get("totp_secret", "")

    if watchdog_target and not re.match(r"^[a-zA-Z0-9._-]+$", watchdog_target):
        raise HTTPException(status_code=400, detail="Watchdog target must be a valid hostname or IP address.")

    payload = {
        "server_uri": server_uri,
        "auth_group": auth_group,
        "server_cert_pin": server_cert_pin,
        "username": username,
        "password": password,
        "totp_secret": totp_secret,
        "watchdog_target": watchdog_target,
        "disable_dtls": disable_dtls,
    }
    encrypt_config(payload)
    sess.pop("pending_totp_secret", None)
    sess.pop("pending_totp_label", None)

    _start_vpn_and_watchdog()

    return JSONResponse(
        {
            "ok": True,
            "message": "Configuration encrypted & saved; connecting VPN.",
            "config": _safe_config_view(sess),
            "status": _collect_status(),
        }
    )


@app.post("/api/reconnect")
async def api_reconnect(request: Request) -> JSONResponse:
    sess = _require_session_api(request)
    _verify_csrf(request, sess)
    if not CONFIG_ENC_PATH.exists():
        raise HTTPException(status_code=400, detail="Save VPN configuration before connecting.")
    _start_vpn_and_watchdog()
    return JSONResponse({"ok": True, "message": "Circuit breaker cleared; starting VPN connection.", "status": _collect_status()})


@app.post("/api/disconnect")
async def api_disconnect(request: Request) -> JSONResponse:
    sess = _require_session_api(request)
    _verify_csrf(request, sess)
    _stop_vpn_and_watchdog()
    return JSONResponse({"ok": True, "message": "VPN and watchdog stopped (disconnected).", "status": _collect_status()})


@app.get("/api/logs")
async def api_logs(request: Request) -> JSONResponse:
    _require_session_api(request)
    cfg = decrypt_config()
    rc, out = _run_cmd(
        ["journalctl", "-u", "anyconnect-vpn", "--no-pager", "-n", "50", "--output=short-iso"],
        timeout=5.0,
    )
    if rc != 0:
        return JSONResponse({"lines": ["(Unable to read journalctl output)"]})
    scrubbed = scrub_log_text(out, cfg)
    lines = scrubbed.splitlines() if scrubbed else ["(No log entries yet)"]
    return JSONResponse({"lines": lines})


@app.get("/api/wireguard-config")
async def api_wireguard_config(request: Request) -> Response:
    _require_session_api(request)
    mode_env = load_mode_env()
    if mode_env["EGRESS_MODE"] != "wireguard":
        raise HTTPException(status_code=404, detail="WireGuard config is only available in wireguard mode.")
    if not UDM_WG_CONF_PATH.exists():
        raise HTTPException(status_code=404, detail="udm-wireguard.conf not found.")
    return FileResponse(
        path=str(UDM_WG_CONF_PATH),
        filename="udm-wireguard.conf",
        media_type="text/plain",
        headers={"Cache-Control": "no-store"},
    )


@app.post("/api/password")
async def api_change_password(request: Request) -> JSONResponse:
    sess = _require_session_api(request)
    _verify_csrf(request, sess)
    body = await request.json()
    current_pw = str(body.get("current_password", ""))
    new_pw = str(body.get("new_password", ""))
    if not verify_admin_password(current_pw):
        raise HTTPException(status_code=400, detail="Current admin password is incorrect.")
    if len(new_pw) < 10:
        raise HTTPException(status_code=400, detail="New admin password must be at least 10 characters.")
    set_admin_password(new_pw)
    return JSONResponse({"ok": True, "message": "Admin password updated."})
PYEOF

  cat <<'PYEOF' >"${APP_DIR}/webui_server.py"
"""Launcher binding AnyConnect-GW HTTPS Web UI strictly to eth0:8443."""

from __future__ import annotations

import sys
import uvicorn

from crypto_store import CONFIG_DIR, get_eth0_ipv4, load_mode_env


def main() -> int:
    eth0_ip = get_eth0_ipv4() or load_mode_env().get("CT_IP", "")
    if not eth0_ip:
        print("Fatal: could not resolve eth0 IPv4 address; refusing to bind to 0.0.0.0.", file=sys.stderr)
        return 1

    cert_file = str(CONFIG_DIR / "tls.crt")
    key_file = str(CONFIG_DIR / "tls.key")
    uvicorn.run(
        "webui:app",
        host=eth0_ip,
        port=8443,
        ssl_certfile=cert_file,
        ssl_keyfile=key_file,
        log_level="warning",
        access_log=False,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF

  cat <<'HTMLEOF' >"${APP_DIR}/templates/login.html"
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Sign In — {{ hostname }}</title>
  <style>
    :root { --bg:#0f172a; --card:#1e293b; --border:#334155; --text:#f8fafc; --muted:#94a3b8; --accent:#38bdf8; --danger:#f87171; }
    * { box-sizing: border-box; }
    body { margin:0; min-height:100vh; display:flex; align-items:center; justify-content:center; background:var(--bg); color:var(--text); font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif; }
    .card { width:100%; max-width:380px; background:var(--card); border:1px solid var(--border); border-radius:12px; padding:2rem; box-shadow:0 20px 40px rgba(0,0,0,.45); }
    h1 { margin:0 0 .35rem; font-size:1.35rem; }
    p.sub { margin:0 0 1.5rem; color:var(--muted); font-size:.9rem; }
    label { display:block; font-size:.85rem; color:var(--muted); margin-bottom:.4rem; }
    input[type=password] { width:100%; padding:.7rem .85rem; border-radius:8px; border:1px solid var(--border); background:#0f172a; color:var(--text); font-size:.95rem; margin-bottom:1.1rem; }
    input[type=password]:focus { outline:none; border-color:var(--accent); }
    button { width:100%; padding:.75rem; border:none; border-radius:8px; background:var(--accent); color:#0f172a; font-weight:700; font-size:.95rem; cursor:pointer; }
    button:hover { opacity:.92; }
    .error { background:rgba(248,113,113,.15); border:1px solid var(--danger); color:#fecaca; padding:.65rem .8rem; border-radius:8px; font-size:.87rem; margin-bottom:1rem; }
  </style>
</head>
<body>
  <div class="card">
    <h1>AnyConnect VPN Gateway</h1>
    <p class="sub">{{ hostname }} · HTTPS Management</p>
    {% if error %}
      <div class="error">{{ error }}</div>
    {% endif %}
    <form method="post" action="/login">
      <label for="password">Admin Password</label>
      <input id="password" name="password" type="password" autocomplete="current-password" required autofocus>
      <button type="submit">Sign In</button>
    </form>
  </div>
</body>
</html>
HTMLEOF

  cat <<'HTMLEOF' >"${APP_DIR}/templates/index.html"
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>AnyConnect Gateway — {{ status.hostname }}</title>
  <style>
    :root { --bg:#0f172a; --card:#1e293b; --border:#334155; --text:#f8fafc; --muted:#94a3b8; --accent:#38bdf8; --ok:#4ade80; --warn:#fbbf24; --danger:#f87171; }
    * { box-sizing:border-box; }
    body { margin:0; background:var(--bg); color:var(--text); font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif; line-height:1.45; }
    .wrap { max-width:1060px; margin:0 auto; padding:1.5rem 1.2rem 3rem; }
    header { display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:1rem; margin-bottom:1.5rem; border-bottom:1px solid var(--border); padding-bottom:1rem; }
    header h1 { margin:0; font-size:1.35rem; }
    .badges { display:flex; gap:.5rem; align-items:center; flex-wrap:wrap; }
    .pill { display:inline-flex; align-items:center; gap:.35rem; padding:.25rem .7rem; border-radius:999px; font-size:.78rem; font-weight:600; border:1px solid var(--border); background:#0f172a; }
    .pill.up { border-color:var(--ok); color:var(--ok); }
    .pill.warn { border-color:var(--warn); color:var(--warn); }
    .pill.muted { border-color:var(--border); color:var(--muted); }
    .pill.down { border-color:var(--danger); color:var(--danger); }
    .pill.mode { border-color:var(--accent); color:var(--accent); }
    .grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(310px,1fr)); gap:1.2rem; margin-bottom:1.2rem; }
    .card { background:var(--card); border:1px solid var(--border); border-radius:12px; padding:1.25rem; }
    .card h2 { margin:0 0 1rem; font-size:1.05rem; color:#e2e8f0; display:flex; justify-content:space-between; align-items:center; }
    .kv { display:grid; grid-template-columns:150px 1fr; gap:.45rem .8rem; font-size:.9rem; }
    .kv dt { color:var(--muted); }
    .kv dd { margin:0; font-family:ui-monospace,SFMono-Regular,Menlo,monospace; word-break:break-word; }
    label { display:block; font-size:.82rem; color:var(--muted); margin:.7rem 0 .25rem; }
    input[type=text], input[type=password] { width:100%; padding:.6rem .75rem; border-radius:8px; border:1px solid var(--border); background:#0f172a; color:var(--text); font-size:.9rem; }
    input:focus { outline:none; border-color:var(--accent); }
    .row2 { display:grid; grid-template-columns:1fr 1fr; gap:.75rem; }
    @media (max-width:640px) { .row2 { grid-template-columns:1fr; } }
    .actions { display:flex; flex-wrap:wrap; gap:.6rem; margin-top:1.1rem; }
    button, a.btn { display:inline-flex; align-items:center; justify-content:center; padding:.6rem 1rem; border-radius:8px; border:1px solid transparent; font-weight:600; font-size:.88rem; cursor:pointer; text-decoration:none; }
    .btn-primary { background:var(--accent); color:#0f172a; }
    .btn-ok { background:var(--ok); color:#052e16; }
    .btn-danger { background:rgba(248,113,113,.15); border-color:var(--danger); color:#fecaca; }
    .btn-ghost { background:#0f172a; border-color:var(--border); color:var(--text); }
    button:hover:not(:disabled), a.btn:hover { opacity:.9; }
    button:disabled { opacity:.42; cursor:not-allowed; }
    .halt-alert { display:none; padding:.9rem 1.05rem; border-radius:10px; margin-bottom:1.1rem; background:rgba(239,68,68,.16); border:1px solid var(--danger); color:#fecaca; font-size:.9rem; }
    .halt-alert.show { display:block; }
    .halt-alert strong { color:#fff; }
    .banner { padding:.7rem .9rem; border-radius:8px; margin-bottom:1rem; font-size:.88rem; display:none; }
    .banner.ok { display:block; background:rgba(74,222,128,.12); border:1px solid var(--ok); color:#bbf7d0; }
    .banner.err { display:block; background:rgba(248,113,113,.15); border:1px solid var(--danger); color:#fecaca; }
    pre.logs { background:#020617; border:1px solid var(--border); border-radius:8px; padding:.9rem; max-height:360px; overflow:auto; font-size:.78rem; line-height:1.45; color:#cbd5e1; white-space:pre-wrap; word-break:break-word; margin:0; }
    .qr-drop { margin-top:.6rem; padding:.7rem .85rem; border:1px dashed var(--border); border-radius:8px; background:#0f172a; display:flex; align-items:center; justify-content:space-between; gap:.75rem; flex-wrap:wrap; font-size:.82rem; color:var(--muted); }
    .qr-drop.drag { border-color:var(--accent); background:rgba(56,189,248,.08); color:var(--text); }
    .qr-status { color:var(--ok); font-weight:600; font-size:.82rem; }
    .totp-box { display:inline-flex; align-items:center; gap:.55rem; }
    .totp-code { font-size:1.15rem; font-weight:700; letter-spacing:.14em; color:var(--accent); }
    .totp-meta { font-size:.78rem; color:var(--muted); }
    .prog-box { margin-top:1rem; padding:.8rem .9rem; border:1px solid var(--border); border-radius:9px; background:#0f172a; }
    .prog-row + .prog-row { margin-top:.75rem; padding-top:.7rem; border-top:1px solid rgba(51,65,85,.65); }
    .prog-head { display:flex; justify-content:space-between; align-items:baseline; gap:.6rem; font-size:.8rem; margin-bottom:.38rem; flex-wrap:wrap; }
    .prog-title { font-weight:600; color:#e2e8f0; }
    .prog-val { font-family:ui-monospace,SFMono-Regular,Menlo,monospace; color:var(--accent); font-size:.78rem; }
    .prog-track { width:100%; height:9px; background:#1e293b; border-radius:999px; overflow:hidden; border:1px solid rgba(51,65,85,.8); }
    .prog-fill { height:100%; width:0%; border-radius:999px; transition:width .45s ease; }
    .prog-fill.ok { background:linear-gradient(90deg,#22c55e,#4ade80); }
    .prog-fill.accent { background:linear-gradient(90deg,#0284c7,#38bdf8); }
    .prog-fill.warn { background:linear-gradient(90deg,#d97706,#fbbf24); }
    .prog-fill.danger { background:linear-gradient(90deg,#dc2626,#f87171); }
    .prog-fill.muted { background:#475569; }
    .prog-fill.striped { background-size:24px 24px; background-image:linear-gradient(45deg,rgba(255,255,255,.18) 25%,transparent 25%,transparent 50%,rgba(255,255,255,.18) 50%,rgba(255,255,255,.18) 75%,transparent 75%,transparent); animation:prog-stripe 1s linear infinite; }
    @keyframes prog-stripe { from { background-position:0 0; } to { background-position:24px 0; } }
    .prog-sub { margin-top:.32rem; font-size:.74rem; color:var(--muted); display:flex; justify-content:space-between; gap:.5rem; flex-wrap:wrap; }
    details { margin-top:1rem; border-top:1px solid var(--border); padding-top:.8rem; }
    summary { cursor:pointer; color:var(--muted); font-size:.85rem; }
  </style>
</head>
<body>
  <div class="wrap">
    <header>
      <div>
        <h1>Cisco AnyConnect VPN Gateway</h1>
        <div class="badges" style="margin-top:.4rem;">
          <span id="tunnel-pill" class="pill {{ 'up' if status.tunnel_up else 'down' }}">{{ 'Tunnel UP' if status.tunnel_up else 'Tunnel DOWN' }}</span>
          <span class="pill mode">{{ 'WireGuard Bridge' if status.egress_mode == 'wireguard' else 'VLAN Gateway (VLAN ' ~ status.vlan_tag ~ ')' }}</span>
          <span id="ks-pill" class="pill {{ 'up' if status.killswitch_active else 'down' }}">Kill Switch: {{ 'Active' if status.killswitch_active else 'Inactive' }}</span>
        </div>
      </div>
      <div class="badges">
        {% if status.egress_mode == 'wireguard' %}
          <a class="btn btn-ghost" href="/api/wireguard-config">Download udm-wireguard.conf</a>
        {% endif %}
        <form method="post" action="/logout" style="margin:0;">
          <input type="hidden" name="csrf_token" value="{{ csrf_token }}">
          <button type="submit" class="btn-ghost">Sign Out</button>
        </form>
      </div>
    </header>

    <div id="halt-alert" class="halt-alert {{ 'show' if status.breaker_halted else '' }}">
      <strong>Circuit Breaker Halted — All Retries &amp; Watchdog Stopped</strong>
      <div id="halt-reason" style="margin-top:.3rem;">{{ status.breaker_reason }}</div>
      <div id="halt-time" style="margin-top:.2rem;font-size:.8rem;color:#fca5a5;">{% if status.breaker_halted_iso %}Halted at {{ status.breaker_halted_iso }} · Only manual reconnect will resume.{% endif %}</div>
    </div>
    <div id="banner" class="banner"></div>

    <div class="grid">
      <section class="card">
        <h2>
          Tunnel Status
          <button type="button" class="btn-ghost" style="padding:.3rem .65rem;font-size:.78rem;" onclick="refreshStatus()">Refresh</button>
        </h2>
        <dl class="kv">
          <dt>Tunnel State</dt><dd id="st-tunnel">{{ status.connection_state | upper }} ({{ status.service_state }})</dd>
          <dt>Uptime</dt><dd id="st-uptime">{{ status.uptime_human }}</dd>
          <dt>Assigned Tunnel IP</dt><dd id="st-tunip">{{ status.tunnel_ip or '—' }}{% if status.tunnel_mtu %} (MTU {{ status.tunnel_mtu }}){% endif %}</dd>
          <dt>Gateway IP (eth0)</dt><dd>{{ status.ct_ip }}:8443</dd>
          <dt>Client Interface</dt><dd>{{ status.client_if }} ({{ status.client_ip }})</dd>
          {% if status.egress_mode == 'wireguard' %}
            <dt>WG Latest Handshake</dt><dd id="st-wg">{{ status.wireguard_handshake.ago if status.wireguard_handshake else 'No handshake yet' }}</dd>
          {% endif %}
          <dt>Watchdog</dt><dd id="st-wd">{{ 'Active' if status.watchdog_active else 'Stopped' }} ({{ status.watchdog_failures }} / 2)</dd>
          <dt>Retry Budget (1h)</dt><dd id="st-retry">{{ status.retry_index }} / {{ status.max_retries }}</dd>
          <dt>Current TOTP Code</dt>
          <dd>
            <span class="totp-box">
              <span id="st-totp-code" class="totp-code">—</span>
              <span id="st-totp-meta" class="totp-meta"></span>
            </span>
          </dd>
        </dl>
        <div id="prog-box" class="prog-box">
          <div class="prog-row">
            <div class="prog-head">
              <span id="prog-title" class="prog-title">Session &amp; Reconnect Progress</span>
              <span id="prog-val" class="prog-val">—</span>
            </div>
            <div class="prog-track" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="0" id="prog-track">
              <div id="prog-fill" class="prog-fill muted" style="width:0%;"></div>
            </div>
            <div class="prog-sub">
              <span id="prog-sub-left">Waiting for status...</span>
              <span id="prog-sub-right"></span>
            </div>
          </div>
          <div id="prog-budget-row" class="prog-row" style="display:none;">
            <div class="prog-head">
              <span id="prog-budget-title" class="prog-title">1-Hour Circuit Breaker Window</span>
              <span id="prog-budget-val" class="prog-val">—</span>
            </div>
            <div class="prog-track" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="0" id="prog-budget-track">
              <div id="prog-budget-fill" class="prog-fill warn" style="width:0%;"></div>
            </div>
            <div class="prog-sub">
              <span id="prog-budget-left">Schedule: 30s → 60s → 2m → 5m → 10m → 15m → 30m → 45m → 60m</span>
              <span id="prog-budget-right"></span>
            </div>
          </div>
        </div>
        <div class="actions">
          <button id="btn-connect" type="button" class="btn-ok" onclick="reconnectVpn()">Connect</button>
          <button id="btn-disconnect" type="button" class="btn-danger" onclick="disconnectVpn()">Disconnect</button>
          {% if status.egress_mode == 'wireguard' %}
            <a class="btn btn-ghost" href="/api/wireguard-config">Download udm-wireguard.conf</a>
          {% endif %}
        </div>
      </section>

      <section class="card">
        <h2>VPN Configuration (AES-256-GCM Encrypted)</h2>
        <form id="cfg-form" onsubmit="saveConfig(event)">
          <label for="server_uri">VPN Server URI</label>
          <input id="server_uri" name="server_uri" type="text" placeholder="https://vpn.example.com" value="{{ config.server_uri }}" required>

          <div class="row2">
            <div>
              <label for="auth_group">Auth Group (optional)</label>
              <input id="auth_group" name="auth_group" type="text" placeholder="e.g. Employees" value="{{ config.auth_group }}">
            </div>
            <div>
              <label for="username">Username</label>
              <input id="username" name="username" type="text" value="{{ config.username }}" required>
            </div>
          </div>

          <label for="server_cert_pin">Server Certificate Pin (optional, pin-sha256:...)</label>
          <input id="server_cert_pin" name="server_cert_pin" type="text" placeholder="pin-sha256:..." value="{{ config.server_cert_pin }}">

          <div class="row2">
            <div>
              <label for="password">VPN Password {% if config.password_set %}(saved){% endif %}</label>
              <input id="password" name="password" type="password" autocomplete="new-password"
                     placeholder="{{ '•••••••• (leave blank to keep)' if config.password_set else 'Enter VPN password' }}">
            </div>
            <div>
              <label for="totp_secret">Base32 TOTP Secret {% if config.totp_secret_set %}(saved){% endif %}</label>
              <input id="totp_secret" name="totp_secret" type="password" autocomplete="off"
                     placeholder="{{ '•••••••• (leave blank to keep)' if config.totp_secret_set else 'Base32 secret or upload QR below' }}">
            </div>
          </div>

          <div id="qr-drop" class="qr-drop">
            <div>
              <strong>Upload TOTP QR Code</strong>
              <div id="qr-status" class="{{ 'qr-status' if config.pending_totp_set else '' }}">
                {% if config.pending_totp_set %}
                  ✓ QR staged ({{ config.pending_totp_label }}) — click Save &amp; Reconnect
                {% else %}
                  Drop, paste (Ctrl/Cmd+V), or pick a PNG/JPG/WebP QR screenshot (decoded in RAM, never echoed)
                {% endif %}
              </div>
            </div>
            <div style="display:flex;gap:.4rem;align-items:center;">
              <input id="totp_qr_file" type="file" accept="image/png,image/jpeg,image/webp,image/gif,image/bmp" style="display:none;" onchange="uploadTotpQr(this.files[0])">
              <button type="button" class="btn-ghost" style="padding:.4rem .7rem;font-size:.8rem;" onclick="document.getElementById('totp_qr_file').click()">Upload QR</button>
              <button id="qr-clear-btn" type="button" class="btn-ghost" style="padding:.4rem .6rem;font-size:.78rem;display:{{ 'inline-flex' if config.pending_totp_set else 'none' }};" onclick="clearTotpQr()">Clear</button>
            </div>
          </div>

          <label for="watchdog_target">Watchdog Target (internal host or DNS record)</label>
          <input id="watchdog_target" name="watchdog_target" type="text" placeholder="intranet.corp.local or 10.50.0.1" value="{{ config.watchdog_target }}">

          <label style="display:flex;align-items:center;gap:.5rem;margin-top:.75rem;cursor:pointer;color:var(--text);font-size:.85rem;">
            <input id="disable_dtls" name="disable_dtls" type="checkbox" style="width:auto;margin:0;" {{ 'checked' if config.disable_dtls else '' }}>
            <span>Disable UDP DTLS (use TCP/TLS CSTP only — avoids DTLS 1.2 blackholes)</span>
          </label>

          <div class="actions">
            <button id="btn-save-cfg" type="submit" class="btn-primary">Save &amp; Reconnect</button>
          </div>
        </form>

        <details>
          <summary>Change Web UI Admin Password</summary>
          <form id="pw-form" onsubmit="changePassword(event)" style="margin-top:.5rem;">
            <div class="row2">
              <div>
                <label for="current_password">Current Password</label>
                <input id="current_password" type="password" required>
              </div>
              <div>
                <label for="new_password">New Password (min 10 chars)</label>
                <input id="new_password" type="password" minlength="10" required>
              </div>
            </div>
            <div class="actions">
              <button type="submit" class="btn-ghost">Update Admin Password</button>
            </div>
          </form>
        </details>
      </section>
    </div>

    <section class="card">
      <h2>
        OpenConnect Log Tail (last 50 lines, scrubbed)
        <button type="button" class="btn-ghost" style="padding:.3rem .65rem;font-size:.78rem;" onclick="refreshLogs()">Refresh Logs</button>
      </h2>
      <pre id="log-box" class="logs">Loading logs...</pre>
    </section>
  </div>

  <script>
    const CSRF_TOKEN = {{ csrf_token | tojson }};
    let lastStatus = null;
    let clockSkewSec = 0;
    let zeroRefreshArmed = false;

    function fmtDur(totalSec) {
      const s = Math.max(0, Math.floor(totalSec || 0));
      const d = Math.floor(s / 86400);
      const h = Math.floor((s % 86400) / 3600);
      const m = Math.floor((s % 3600) / 60);
      const sec = s % 60;
      const parts = [];
      if (d > 0) parts.push(d + "d");
      if (h > 0 || d > 0) parts.push(h + "h");
      if (m > 0 || h > 0 || d > 0) parts.push(m + "m");
      parts.push(sec + "s");
      return parts.join(" ");
    }

    function fmtLocalTime(epochSec) {
      if (!epochSec) return "";
      try {
        return new Date(epochSec * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" });
      } catch (e) {
        return "";
      }
    }

    function setBar(fillEl, trackEl, pct, cls) {
      const clamped = Math.max(0, Math.min(100, pct));
      fillEl.style.width = clamped.toFixed(1) + "%";
      fillEl.className = "prog-fill " + cls;
      if (trackEl) trackEl.setAttribute("aria-valuenow", String(Math.round(clamped)));
    }

    function renderProgressBars() {
      if (!lastStatus) return;
      const st = lastStatus;
      const state = st.connection_state || (st.tunnel_up ? "connected" : "disconnected");
      const now = (Date.now() / 1000) + clockSkewSec;

      const titleEl = document.getElementById("prog-title");
      const valEl = document.getElementById("prog-val");
      const fillEl = document.getElementById("prog-fill");
      const trackEl = document.getElementById("prog-track");
      const subLeft = document.getElementById("prog-sub-left");
      const subRight = document.getElementById("prog-sub-right");
      const budgetRow = document.getElementById("prog-budget-row");

      if (state === "connected") {
        budgetRow.style.display = "none";
        const sess = st.session || {};
        const connAt = Number(sess.connected_at || 0);
        const expAt = Number(sess.expires_at || 0);
        const dur = Math.max(1, Number(sess.duration_sec || (expAt - connAt) || 43200));
        const elapsed = connAt > 0 ? Math.max(0, now - connAt) : Number(st.uptime_seconds || 0);
        const rem = expAt > 0 ? Math.max(0, expAt - now) : Math.max(0, dur - elapsed);
        const pct = Math.min(100, Math.max(0, (elapsed / dur) * 100));
        const cls = pct >= 95 ? "danger" : (pct >= 80 ? "warn" : "ok");
        const srcLabel = sess.source === "server" ? "server timeout" : "est. 12h cycle";

        titleEl.textContent = "Session Auto-Reset";
        valEl.textContent = rem > 0 ? ("Resets in " + fmtDur(rem) + " (" + pct.toFixed(0) + "%)") : "Resetting now...";
        setBar(fillEl, trackEl, pct, cls);
        subLeft.textContent = "Elapsed " + fmtDur(elapsed) + " / " + fmtDur(dur) + " (" + srcLabel + ")";
        subRight.textContent = expAt > 0 ? ("Auto-reset ~" + fmtLocalTime(expAt)) : "Auto-reconnect armed";
        document.getElementById("st-uptime").textContent = fmtDur(elapsed);

        if (rem <= 0 && zeroRefreshArmed) {
          zeroRefreshArmed = false;
          setTimeout(() => { refreshStatus(); refreshLogs(); }, 1500);
        }
      } else if (state === "connecting") {
        const rp = st.reconnect_progress || {};
        const started = Number(rp.wait_started_at || 0);
        const total = Math.max(1, Number(rp.handshake_timeout_sec || 20));
        const elapsed = started > 0 ? Math.max(0, now - started) : 0;
        const pct = Math.min(98, Math.max(8, (elapsed / total) * 100));

        titleEl.textContent = st.retry_index > 0
          ? ("Reconnecting (Retry " + st.retry_index + " / " + st.max_retries + ")")
          : "Connecting to VPN Gateway";
        valEl.textContent = Math.min(total, Math.floor(elapsed)) + "s / " + total + "s";
        setBar(fillEl, trackEl, pct, "accent striped");
        subLeft.textContent = "Authenticating with TOTP & establishing tunnel...";
        subRight.textContent = "Handshake timeout " + total + "s";

        renderBudgetRow(st, now);
      } else if (state === "backing_off") {
        const rp = st.reconnect_progress || {};
        const startTs = Number(rp.wait_started_at || 0);
        const targetTs = Number(rp.next_retry_at || 0);
        const total = Math.max(1, Number(rp.wait_total_sec || (targetTs - startTs) || 30));
        const rem = targetTs > 0 ? Math.max(0, targetTs - now) : 0;
        const pct = targetTs > 0 ? Math.min(100, Math.max(0, ((total - rem) / total) * 100)) : 0;

        titleEl.textContent = "Waiting to Reconnect (Retry " + st.retry_index + " / " + st.max_retries + ")";
        valEl.textContent = rem > 0 ? ("Next attempt in " + fmtDur(rem)) : "Retrying now...";
        setBar(fillEl, trackEl, pct, "warn");
        subLeft.textContent = st.last_error ? ("Last error: " + st.last_error) : "Connection lost; backoff active";
        subRight.textContent = targetTs > 0 ? ("Next try at " + fmtLocalTime(targetTs)) : "";

        const retryEl = document.getElementById("st-retry");
        if (retryEl) {
          retryEl.textContent = st.retry_index + " / " + st.max_retries + (rem > 0 ? (" · next in " + fmtDur(rem)) : " · retrying...");
        }

        renderBudgetRow(st, now);
        if (rem <= 0 && zeroRefreshArmed) {
          zeroRefreshArmed = false;
          setTimeout(() => { refreshStatus(); refreshLogs(); }, 1200);
        }
      } else if (state === "halted") {
        budgetRow.style.display = "none";
        titleEl.textContent = "Circuit Breaker Halted";
        valEl.textContent = "100% (Stopped)";
        setBar(fillEl, trackEl, 100, "danger");
        subLeft.textContent = "All automatic retries and watchdog stopped";
        subRight.textContent = "Click Manual Reconnect to resume";
      } else if (state === "disconnected") {
        budgetRow.style.display = "none";
        titleEl.textContent = "Session & Reconnect Progress";
        valEl.textContent = "Idle";
        setBar(fillEl, trackEl, 0, "muted");
        subLeft.textContent = "Manually disconnected — no automatic retries";
        subRight.textContent = "Click Connect to start";
      } else {
        budgetRow.style.display = "none";
        titleEl.textContent = "Session & Reconnect Progress";
        valEl.textContent = "Not Configured";
        setBar(fillEl, trackEl, 0, "muted");
        subLeft.textContent = "Save VPN credentials to start";
        subRight.textContent = "";
      }
    }

    function renderBudgetRow(st, now) {
      const rp = st.reconnect_progress || {};
      const budgetRow = document.getElementById("prog-budget-row");
      const firstTs = Number(rp.first_failure_ts || 0);
      const endTs = Number(rp.budget_end_ts || 0);
      if (firstTs <= 0 || endTs <= firstTs) {
        budgetRow.style.display = "none";
        return;
      }
      budgetRow.style.display = "block";
      const total = Math.max(1, endTs - firstTs);
      const elapsed = Math.max(0, now - firstTs);
      const rem = Math.max(0, endTs - now);
      const pct = Math.min(100, Math.max(0, (elapsed / total) * 100));
      const cls = pct >= 80 ? "danger" : "warn";

      document.getElementById("prog-budget-val").textContent =
        "Retry " + st.retry_index + "/" + st.max_retries + " · " + fmtDur(rem) + " left";
      setBar(document.getElementById("prog-budget-fill"), document.getElementById("prog-budget-track"), pct, cls);
      document.getElementById("prog-budget-right").textContent = "Hard stop at " + fmtLocalTime(endTs);
    }

    function showBanner(msg, isErr) {
      const el = document.getElementById("banner");
      el.textContent = msg;
      el.className = "banner " + (isErr ? "err" : "ok");
    }

    function applyStatusToUi(st) {
      const state = st.connection_state || (st.tunnel_up ? "connected" : "disconnected");
      const pill = document.getElementById("tunnel-pill");
      const stTunnel = document.getElementById("st-tunnel");
      const btnConn = document.getElementById("btn-connect");
      const btnDisc = document.getElementById("btn-disconnect");
      const btnSave = document.getElementById("btn-save-cfg");
      const haltAlert = document.getElementById("halt-alert");

      if (st.breaker_halted) {
        haltAlert.className = "halt-alert show";
        document.getElementById("halt-reason").textContent = st.breaker_reason || "Circuit breaker tripped.";
        document.getElementById("halt-time").textContent = st.breaker_halted_iso
          ? ("Halted at " + st.breaker_halted_iso + " · Watchdog and VPN service stopped; only manual reconnect will retry.")
          : "Watchdog and VPN service stopped; only manual reconnect will retry.";
      } else {
        haltAlert.className = "halt-alert";
      }

      if (state === "connected") {
        pill.textContent = "Connected (Tunnel UP)";
        pill.className = "pill up";
        stTunnel.textContent = "CONNECTED (" + st.service_state + ")";
        btnConn.textContent = "Reconnect";
        btnConn.className = "btn-ghost";
        btnConn.disabled = false;
        btnDisc.textContent = "Disconnect";
        btnDisc.className = "btn-danger";
        btnDisc.disabled = false;
        if (btnSave) btnSave.textContent = "Save & Reconnect";
      } else if (state === "connecting") {
        pill.textContent = "Connecting...";
        pill.className = "pill warn";
        stTunnel.textContent = st.retry_index > 0
          ? ("CONNECTING (retry " + st.retry_index + "/" + st.max_retries + ")")
          : "CONNECTING...";
        btnConn.textContent = "Connecting...";
        btnConn.className = "btn-ghost";
        btnConn.disabled = true;
        btnDisc.textContent = "Disconnect";
        btnDisc.className = "btn-danger";
        btnDisc.disabled = false;
        if (btnSave) btnSave.textContent = "Save & Reconnect";
      } else if (state === "backing_off") {
        const waitTxt = st.next_retry_human ? (" in " + st.next_retry_human) : "";
        pill.textContent = "Retrying (" + st.retry_index + "/" + st.max_retries + ")";
        pill.className = "pill warn";
        stTunnel.textContent = "BACKING OFF — retry " + st.retry_index + "/" + st.max_retries + waitTxt
          + (st.last_error ? (" (" + st.last_error + ")") : "");
        btnConn.textContent = "Reconnect Now";
        btnConn.className = "btn-primary";
        btnConn.disabled = false;
        btnDisc.textContent = "Disconnect";
        btnDisc.className = "btn-danger";
        btnDisc.disabled = false;
        if (btnSave) btnSave.textContent = "Save & Reconnect";
      } else if (state === "halted") {
        pill.textContent = "HALTED (Circuit Breaker)";
        pill.className = "pill down";
        stTunnel.textContent = "HALTED — circuit breaker tripped (service & watchdog stopped)";
        btnConn.textContent = "Manual Reconnect";
        btnConn.className = "btn-ok";
        btnConn.disabled = false;
        btnDisc.textContent = "Stopped (Halted)";
        btnDisc.className = "btn-ghost";
        btnDisc.disabled = true;
        if (btnSave) btnSave.textContent = "Save & Connect";
      } else if (state === "disconnected") {
        pill.textContent = "Disconnected";
        pill.className = "pill muted";
        stTunnel.textContent = "DISCONNECTED (service & watchdog stopped)";
        btnConn.textContent = "Connect";
        btnConn.className = "btn-ok";
        btnConn.disabled = false;
        btnDisc.textContent = "Disconnected";
        btnDisc.className = "btn-ghost";
        btnDisc.disabled = true;
        if (btnSave) btnSave.textContent = "Save & Connect";
      } else {
        pill.textContent = "Not Configured";
        pill.className = "pill muted";
        stTunnel.textContent = "NOT CONFIGURED";
        btnConn.textContent = "Connect";
        btnConn.className = "btn-ghost";
        btnConn.disabled = true;
        btnDisc.textContent = "Disconnected";
        btnDisc.className = "btn-ghost";
        btnDisc.disabled = true;
        if (btnSave) btnSave.textContent = "Save & Connect";
      }

      const ks = document.getElementById("ks-pill");
      ks.textContent = "Kill Switch: " + (st.killswitch_active ? "Active" : "Inactive");
      ks.className = "pill " + (st.killswitch_active ? "up" : "down");

      document.getElementById("st-uptime").textContent = st.uptime_human || "—";
      document.getElementById("st-tunip").textContent = st.tunnel_ip ? (st.tunnel_ip + (st.tunnel_mtu ? " (MTU " + st.tunnel_mtu + ")" : "")) : "—";
      document.getElementById("st-wd").textContent = (st.watchdog_active ? "Active" : "Stopped") + " (" + st.watchdog_failures + " / 2)";

      const retryEl = document.getElementById("st-retry");
      if (retryEl) {
        if (st.breaker_halted) {
          retryEl.textContent = st.breaker_retries + " / " + st.max_retries + " (HALTED)";
        } else if (state === "backing_off") {
          retryEl.textContent = st.retry_index + " / " + st.max_retries + (st.next_retry_human ? (" · next in " + st.next_retry_human) : "");
        } else {
          retryEl.textContent = st.retry_index + " / " + st.max_retries + " (1h window)";
        }
      }

      const wgEl = document.getElementById("st-wg");
      if (wgEl && st.wireguard_handshake) {
        wgEl.textContent = st.wireguard_handshake.iso
          ? (st.wireguard_handshake.iso + " (" + st.wireguard_handshake.ago + ")")
          : st.wireguard_handshake.ago;
      }

      lastStatus = st;
      if (typeof st.server_now === "number" && st.server_now > 0) {
        clockSkewSec = st.server_now - (Date.now() / 1000);
      }
      zeroRefreshArmed = true;
      renderProgressBars();
    }

    async function refreshStatus() {
      try {
        const res = await fetch("/api/status", { credentials: "same-origin" });
        if (res.status === 401) { window.location = "/login"; return; }
        const st = await res.json();
        applyStatusToUi(st);
      } catch (e) {
        console.error(e);
      }
    }

    async function refreshLogs() {
      try {
        const res = await fetch("/api/logs", { credentials: "same-origin" });
        if (res.status === 401) { window.location = "/login"; return; }
        const data = await res.json();
        const box = document.getElementById("log-box");
        box.textContent = (data.lines || []).join("\n");
        box.scrollTop = box.scrollHeight;
      } catch (e) {
        console.error(e);
      }
    }

    async function saveConfig(ev) {
      ev.preventDefault();
      const payload = {
        server_uri: document.getElementById("server_uri").value,
        auth_group: document.getElementById("auth_group").value,
        server_cert_pin: document.getElementById("server_cert_pin").value,
        username: document.getElementById("username").value,
        password: document.getElementById("password").value,
        totp_secret: document.getElementById("totp_secret").value,
        watchdog_target: document.getElementById("watchdog_target").value,
        disable_dtls: document.getElementById("disable_dtls").checked
      };
      const res = await fetch("/api/config", {
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json", "X-CSRF-Token": CSRF_TOKEN },
        body: JSON.stringify(payload)
      });
      const data = await res.json();
      if (!res.ok) {
        showBanner(data.detail || "Failed to save configuration.", true);
        return;
      }
      document.getElementById("password").value = "";
      document.getElementById("totp_secret").value = "";
      document.getElementById("password").placeholder = "•••••••• (leave blank to keep)";
      if (data.config && data.config.totp_secret_set) {
        document.getElementById("totp_secret").placeholder = "•••••••• (leave blank to keep)";
      }
      resetQrUi();
      showBanner(data.message || "Saved and connecting.", false);
      if (data.status) applyStatusToUi(data.status);
      refreshTotpCode();
      setTimeout(() => { refreshStatus(); refreshLogs(); }, 1500);
    }

    let totpState = { available: false, code: null, remaining: 0, period: 30, source: null };

    function renderTotpCode() {
      const codeEl = document.getElementById("st-totp-code");
      const metaEl = document.getElementById("st-totp-meta");
      if (!totpState.available || !totpState.code) {
        codeEl.textContent = "—";
        metaEl.textContent = "Not configured";
        return;
      }
      const c = String(totpState.code);
      codeEl.textContent = c.length === 6 ? (c.slice(0, 3) + " " + c.slice(3)) : c;
      const srcTag = totpState.source === "staged" ? " · staged QR" : "";
      metaEl.textContent = totpState.remaining + "s" + srcTag;
    }

    async function refreshTotpCode() {
      try {
        const res = await fetch("/api/totp-code", { credentials: "same-origin" });
        if (res.status === 401) { window.location = "/login"; return; }
        totpState = await res.json();
        renderTotpCode();
      } catch (e) {
        console.error(e);
      }
    }

    setInterval(() => {
      if (!totpState.available) return;
      totpState.remaining -= 1;
      if (totpState.remaining <= 0) {
        refreshTotpCode();
      } else {
        renderTotpCode();
      }
    }, 1000);

    function resetQrUi() {
      const st = document.getElementById("qr-status");
      st.className = "";
      st.textContent = "Drop, paste (Ctrl/Cmd+V), or pick a PNG/JPG/WebP QR screenshot (decoded in RAM, never echoed)";
      document.getElementById("qr-clear-btn").style.display = "none";
      document.getElementById("totp_qr_file").value = "";
    }

    async function uploadTotpQr(file) {
      if (!file) return;
      const fd = new FormData();
      fd.append("file", file);
      const res = await fetch("/api/totp-qr", {
        method: "POST",
        credentials: "same-origin",
        headers: { "X-CSRF-Token": CSRF_TOKEN },
        body: fd
      });
      const data = await res.json();
      if (!res.ok) {
        showBanner(data.detail || "Failed to decode QR code.", true);
        return;
      }
      const st = document.getElementById("qr-status");
      st.className = "qr-status";
      st.textContent = "✓ QR staged (" + (data.label || "TOTP secret") + ") — click Save & Reconnect";
      document.getElementById("qr-clear-btn").style.display = "inline-flex";
      document.getElementById("totp_secret").value = "";
      document.getElementById("totp_secret").placeholder = "QR secret staged — click Save & Reconnect";
      showBanner(data.message || "QR code decoded.", false);
      refreshTotpCode();
    }

    async function clearTotpQr() {
      await fetch("/api/totp-qr/clear", {
        method: "POST",
        credentials: "same-origin",
        headers: { "X-CSRF-Token": CSRF_TOKEN }
      });
      resetQrUi();
      showBanner("Staged QR TOTP secret cleared.", false);
      refreshTotpCode();
    }

    const qrDrop = document.getElementById("qr-drop");
    qrDrop.addEventListener("dragover", (e) => { e.preventDefault(); qrDrop.classList.add("drag"); });
    qrDrop.addEventListener("dragleave", () => qrDrop.classList.remove("drag"));
    qrDrop.addEventListener("drop", (e) => {
      e.preventDefault();
      qrDrop.classList.remove("drag");
      if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0]) {
        uploadTotpQr(e.dataTransfer.files[0]);
      }
    });
    document.addEventListener("paste", (e) => {
      const items = e.clipboardData && e.clipboardData.items;
      if (!items) return;
      for (const item of items) {
        if (item.type && item.type.startsWith("image/")) {
          const f = item.getAsFile();
          if (f) { uploadTotpQr(f); break; }
        }
      }
    });

    async function reconnectVpn() {
      const btnConn = document.getElementById("btn-connect");
      btnConn.disabled = true;
      btnConn.textContent = "Connecting...";
      const res = await fetch("/api/reconnect", {
        method: "POST",
        credentials: "same-origin",
        headers: { "X-CSRF-Token": CSRF_TOKEN }
      });
      const data = await res.json();
      showBanner(data.message || data.detail || "Reconnecting...", !res.ok);
      if (data.status) applyStatusToUi(data.status);
      setTimeout(() => { refreshStatus(); refreshLogs(); }, 1500);
    }

    async function disconnectVpn() {
      const btnDisc = document.getElementById("btn-disconnect");
      btnDisc.disabled = true;
      btnDisc.textContent = "Disconnecting...";
      const res = await fetch("/api/disconnect", {
        method: "POST",
        credentials: "same-origin",
        headers: { "X-CSRF-Token": CSRF_TOKEN }
      });
      const data = await res.json();
      showBanner(data.message || "Disconnected.", !res.ok);
      if (data.status) applyStatusToUi(data.status);
      setTimeout(() => { refreshStatus(); refreshLogs(); }, 800);
    }

    async function changePassword(ev) {
      ev.preventDefault();
      const res = await fetch("/api/password", {
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json", "X-CSRF-Token": CSRF_TOKEN },
        body: JSON.stringify({
          current_password: document.getElementById("current_password").value,
          new_password: document.getElementById("new_password").value
        })
      });
      const data = await res.json();
      showBanner(data.message || data.detail || "Updated.", !res.ok);
      if (res.ok) {
        document.getElementById("current_password").value = "";
        document.getElementById("new_password").value = "";
      }
    }

    refreshStatus();
    refreshTotpCode();
    refreshLogs();
    setInterval(refreshStatus, 5000);
    setInterval(renderProgressBars, 1000);
  </script>
</body>
</html>
HTMLEOF

  chmod 0644 "${APP_DIR}/crypto_store.py" "${APP_DIR}/vpn_runner.py" "${APP_DIR}/watchdog.py" \
    "${APP_DIR}/webui.py" "${APP_DIR}/webui_server.py" \
    "${APP_DIR}/templates/login.html" "${APP_DIR}/templates/index.html"
  msg_ok "Installed Python application under ${APP_DIR}/."
}

install_systemd_units() {
  msg_info "Installing systemd units..."

  cat <<'EOF' >/etc/systemd/system/anyconnect-mgmt-route.service
[Unit]
Description=AnyConnect Gateway Management Policy Route (eth0)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/opt/anyconnect-gw/mgmt-route.sh

[Install]
WantedBy=multi-user.target
EOF

  cat <<'EOF' >/etc/systemd/system/anyconnect-vpn.service
[Unit]
Description=Cisco AnyConnect OpenConnect VPN Gateway Daemon
After=network-online.target nftables.service anyconnect-mgmt-route.service
Wants=network-online.target nftables.service anyconnect-mgmt-route.service
ConditionPathExists=/etc/anyconnect-gw/config.enc
ConditionPathExists=!/etc/anyconnect-gw/breaker-halted.json
ConditionPathExists=!/etc/anyconnect-gw/manual-disconnect
StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
Type=simple
ExecStart=/opt/anyconnect-gw/venv/bin/python3 /opt/anyconnect-gw/vpn_runner.py
ExecStopPost=/opt/anyconnect-gw/vpn-cleanup.sh
Restart=on-failure
RestartSec=15
RestartPreventExitStatus=42
SuccessExitStatus=42
TimeoutStopSec=15
UMask=0077
Environment=PYTHONUNBUFFERED=1
Environment=LC_ALL=C.UTF-8
Environment=LANG=C.UTF-8

[Install]
WantedBy=multi-user.target
EOF

  cat <<'EOF' >/etc/systemd/system/anyconnect-watchdog.service
[Unit]
Description=AnyConnect VPN Tunnel Health Watchdog
After=network-online.target
ConditionPathExists=/etc/anyconnect-gw/config.enc
ConditionPathExists=!/etc/anyconnect-gw/breaker-halted.json
ConditionPathExists=!/etc/anyconnect-gw/manual-disconnect

[Service]
Type=oneshot
ExecStart=/opt/anyconnect-gw/venv/bin/python3 /opt/anyconnect-gw/watchdog.py
Environment=PYTHONUNBUFFERED=1
Environment=LC_ALL=C.UTF-8
Environment=LANG=C.UTF-8
EOF

  cat <<'EOF' >/etc/systemd/system/anyconnect-watchdog.timer
[Unit]
Description=Run AnyConnect VPN Watchdog every 60 seconds

[Timer]
OnBootSec=60s
OnUnitActiveSec=60s
AccuracySec=5s
Unit=anyconnect-watchdog.service

[Install]
WantedBy=timers.target
EOF

  cat <<'EOF' >/etc/systemd/system/anyconnect-webui.service
[Unit]
Description=AnyConnect VPN Gateway Configuration Web UI
After=network-online.target nftables.service anyconnect-mgmt-route.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/anyconnect-gw
ExecStart=/opt/anyconnect-gw/venv/bin/python3 /opt/anyconnect-gw/webui_server.py
Restart=on-failure
RestartSec=5
UMask=0077
Environment=PYTHONUNBUFFERED=1
Environment=LC_ALL=C.UTF-8
Environment=LANG=C.UTF-8

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  msg_ok "Installed systemd units."
}

install_update_command() {
  msg_info "Installing /usr/bin/update command..."
  cat <<'EOF' >/usr/bin/update
#!/usr/bin/env bash
# Update OS packages, OpenConnect, and AnyConnect-GW Web UI without touching /etc/anyconnect-gw/
set -euo pipefail

[[ "$(id -u)" -eq 0 ]] || { echo "Error: update must be run as root." >&2; exit 1; }
[[ -d /etc/anyconnect-gw ]] || { echo "Error: /etc/anyconnect-gw not found." >&2; exit 1; }

EGRESS_MODE="wireguard"
if [[ -f /etc/anyconnect-gw/mode.env ]]; then
  # shellcheck disable=SC1091
  source /etc/anyconnect-gw/mode.env
fi

echo "Updating OS packages and OpenConnect (preserving /etc/anyconnect-gw/)..."
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8 LANG=C.UTF-8
apt-get update -qq
apt-get upgrade -y -qq

pkgs=(openconnect vpnc-scripts nftables dnsmasq python3 python3-venv openssl curl libzbar0)
if [[ "${EGRESS_MODE}" == "wireguard" ]]; then
  pkgs+=(wireguard-tools)
fi
apt-get install -y -qq --only-upgrade "${pkgs[@]}" 2>/dev/null || apt-get install -y -qq "${pkgs[@]}"
apt-get autoremove -y -qq

if [[ -x /opt/anyconnect-gw/venv/bin/pip ]] && [[ -f /opt/anyconnect-gw/requirements.txt ]]; then
  echo "Updating Web UI Python dependencies..."
  /opt/anyconnect-gw/venv/bin/pip install --quiet --upgrade --no-cache-dir -r /opt/anyconnect-gw/requirements.txt
fi

systemctl daemon-reload
if systemctl is-enabled --quiet anyconnect-webui.service 2>/dev/null; then
  systemctl restart anyconnect-webui.service
fi

echo "Update complete. Configuration in /etc/anyconnect-gw/ was preserved."
EOF
  chmod 0755 /usr/bin/update
  msg_ok "Installed /usr/bin/update."
}

enable_and_start_services() {
  msg_info "Enabling and starting services..."

  systemctl enable nftables.service
  systemctl restart nftables.service
  systemctl enable --now anyconnect-mgmt-route.service

  if [[ "${EGRESS_MODE}" == "wireguard" ]]; then
    systemctl enable --now wg-quick@wg0.service
  fi

  systemctl enable dnsmasq.service
  systemctl restart dnsmasq.service

  systemctl enable anyconnect-vpn.service
  systemctl start anyconnect-vpn.service || true

  systemctl enable --now anyconnect-watchdog.timer
  systemctl enable --now anyconnect-webui.service

  msg_ok "All services enabled and started."
}

main() {
  [[ "$(id -u)" -eq 0 ]] || die "Guest installer must be run as root."
  detect_network_defaults

  if [[ "${UPDATE_APP_ONLY}" == "1" ]]; then
    ensure_modern_openconnect
    write_helper_scripts
    write_python_application
    install_systemd_units
    install_update_command
    systemctl restart anyconnect-webui.service
    msg_ok "Application files refreshed without modifying /etc/anyconnect-gw/."
    exit 0
  fi

  configure_sysctl
  install_packages
  ensure_modern_openconnect
  prepare_directories
  generate_crypto_and_tls
  setup_python_venv
  initialize_admin_password

  if [[ "${EGRESS_MODE}" == "wireguard" ]]; then
    configure_wireguard_mode
  else
    configure_vlan_mode
  fi

  configure_nftables
  write_helper_scripts
  write_python_application
  install_systemd_units
  install_update_command
  enable_and_start_services

  if [[ "${CT_PROVISIONER}" != "1" ]] && [[ -f "${RUNTIME_DIR}/.initial-password" ]]; then
    local pw
    pw="$(cat "${RUNTIME_DIR}/.initial-password")"
    rm -f "${RUNTIME_DIR}/.initial-password"
    msg_ok "HTTPS Web UI: https://${CT_IP}:8443 | Initial Admin Password: ${pw}"
  fi

  msg_ok "AnyConnect-GW guest installation finished successfully."
}

main "$@"
