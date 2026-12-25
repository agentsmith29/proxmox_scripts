#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Proxmox VE LXC deployment for sonnenfolger

set -euo pipefail

APP="sonnenfolger"
var_tags="${var_tags:-sonnenfolger;freeathome;solar;smarthome}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-12}"
var_unprivileged="${var_unprivileged:-1}"

HN="${HN:-sonnenfolger}"
CTID="${CTID:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"
BRIDGE="${BRIDGE:-vmbr0}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
HOST_DNS="${HOST_DNS:-1.1.1.1}"
WEB_PORT="${WEB_PORT:-8080}"
TIMEZONE="${TIMEZONE:-Europe/Vienna}"
SYSAP_HOST="${SYSAP_HOST:-}"
SYSAP_PROTOCOL="${SYSAP_PROTOCOL:-http}"
SYSAP_PORT="${SYSAP_PORT:-80}"
SYSAP_USERNAME="${SYSAP_USERNAME:-}"
SYSAP_PASSWORD="${SYSAP_PASSWORD:-}"
COPY_SYSAP_FROM_CT="${COPY_SYSAP_FROM_CT:-}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
INSTALL_SCRIPT="${INSTALL_SCRIPT:-}"
FORCE_UPDATE="${FORCE_UPDATE:-0}"

TMP_HOST_SYSAP=""
cleanup() {
  if [[ -n "${TMP_HOST_SYSAP}" && -f "${TMP_HOST_SYSAP}" ]]; then
    rm -f "${TMP_HOST_SYSAP}"
  fi
}
trap cleanup EXIT

YW="\033[33m"
BL="\033[36m"
RD="\033[01;31m"
GN="\033[1;92m"
CL="\033[m"
CM="${GN}✓${CL}"
CROSS="${RD}✗${CL}"
INFO="${BL}ℹ${CL}"
WARN="${YW}⚠${CL}"

header_info() {
  if [[ -t 1 ]] && [[ "${NON_INTERACTIVE}" != "1" ]]; then
    clear || true
  fi
  cat <<'EOF'
   _____                               ____      __
  / ___/____  ____  ____  ___  ____   / __/___  / /___ ____  _____
  \__ \/ __ \/ __ \/ __ \/ _ \/ __ \ / /_/ __ \/ / __ `/ _ \/ ___/
 ___/ / /_/ / / / / / / /  __/ / / // __/ /_/ / / /_/ /  __/ /
/____/\____/_/ /_/_/ /_/\___/_/ /_//_/  \____/_/\__, /\___/_/
                                               /____/
       ABB / Busch-Jaeger free@home Solar Blind & Slat Tracker
EOF
}

msg_info()  { printf " %b %s\n" "${INFO}" "$1"; }
msg_ok()    { printf " %b %s\n" "${CM}" "$1"; }
msg_warn()  { printf " %b %s\n" "${WARN}" "$1" >&2; }
msg_error() { printf " %b %s\n" "${CROSS}" "$1" >&2; }
die()       { msg_error "$1"; exit 1; }

usage() {
  cat <<'EOF'
Usage: sonnenfolger.sh [OPTIONS]

Proxmox VE LXC provisioning script for Sonnenfolger (free@home Solar Blind & Slat Tracker).
Creates an unprivileged Debian 12/13 LXC container with interactive house-polygon map,
sun-incidence physics, live weather fusion, and a 0-24h freeform blind/slat curve tracker.

Options:
  -n, --non-interactive          Run without whiptail prompts (uses flags/defaults)
      --ctid <ID>                Container ID (default: next available Proxmox ID)
      --hostname <NAME>          Container hostname (default: sonnenfolger)
      --storage <POOL>           Storage pool for rootfs (auto-detected if omitted)
      --template-storage <POOL>  Storage pool for LXC templates (auto-detected if omitted)
      --bridge <BRIDGE>          Network bridge (default: vmbr0)
      --ip <IP[/CIDR]>           Static IPv4 on LAN (e.g., 192.168.50.125/24; auto-suggested)
      --gateway <IP>             IPv4 default gateway (auto-detected from host)
      --dns <IP>                 DNS server for container OS (default: 1.1.1.1)
      --web-port <PORT>          Web UI port (default: 8080)
      --timezone <TZ>            IANA timezone (default: Europe/Vienna)
      --copy-sysap-from-ct <ID>  Copy SysAP login from an existing matterbridge-freeathome CT
      --sysap-host <IP>          Optional initial free@home SysAP 2.0 IP/host
      --sysap-protocol <PROTO>   http or https (default: http)
      --sysap-port <PORT>        SysAP port (default: 80)
      --sysap-user <UUID>        Optional initial free@home Local API UUID username
      --sysap-pass <PASS>        Optional initial free@home Local API password
      --cpu <CORES>              vCPU cores (default: 1)
      --ram <MB>                 Memory in MB (default: 1024)
      --disk <GB>                Root disk size in GB (default: 4)
      --os-version <12|13>       Debian release (default: 12)
      --install-script <PATH>    Path to install/sonnenfolger-install.sh
      --update                   Run in-container update directly
  -h, --help                     Show this help message
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--non-interactive) NON_INTERACTIVE="1"; shift ;;
      --ctid)               [[ $# -ge 2 ]] || die "Missing value for $1"; CTID="$2"; shift 2 ;;
      --hostname)           [[ $# -ge 2 ]] || die "Missing value for $1"; HN="$2"; shift 2 ;;
      --storage)            [[ $# -ge 2 ]] || die "Missing value for $1"; STORAGE="$2"; shift 2 ;;
      --template-storage)   [[ $# -ge 2 ]] || die "Missing value for $1"; TEMPLATE_STORAGE="$2"; shift 2 ;;
      --bridge)             [[ $# -ge 2 ]] || die "Missing value for $1"; BRIDGE="$2"; shift 2 ;;
      --ip)                 [[ $# -ge 2 ]] || die "Missing value for $1"; STATIC_IP="$2"; shift 2 ;;
      --gateway)            [[ $# -ge 2 ]] || die "Missing value for $1"; GATEWAY="$2"; shift 2 ;;
      --dns)                [[ $# -ge 2 ]] || die "Missing value for $1"; HOST_DNS="$2"; shift 2 ;;
      --web-port)           [[ $# -ge 2 ]] || die "Missing value for $1"; WEB_PORT="$2"; shift 2 ;;
      --timezone)           [[ $# -ge 2 ]] || die "Missing value for $1"; TIMEZONE="$2"; shift 2 ;;
      --copy-sysap-from-ct) [[ $# -ge 2 ]] || die "Missing value for $1"; COPY_SYSAP_FROM_CT="$2"; shift 2 ;;
      --sysap-host)         [[ $# -ge 2 ]] || die "Missing value for $1"; SYSAP_HOST="$2"; shift 2 ;;
      --sysap-protocol)     [[ $# -ge 2 ]] || die "Missing value for $1"; SYSAP_PROTOCOL="$2"; shift 2 ;;
      --sysap-port)         [[ $# -ge 2 ]] || die "Missing value for $1"; SYSAP_PORT="$2"; shift 2 ;;
      --sysap-user)         [[ $# -ge 2 ]] || die "Missing value for $1"; SYSAP_USERNAME="$2"; shift 2 ;;
      --sysap-pass)         [[ $# -ge 2 ]] || die "Missing value for $1"; SYSAP_PASSWORD="$2"; shift 2 ;;
      --cpu)                [[ $# -ge 2 ]] || die "Missing value for $1"; var_cpu="$2"; shift 2 ;;
      --ram)                [[ $# -ge 2 ]] || die "Missing value for $1"; var_ram="$2"; shift 2 ;;
      --disk)               [[ $# -ge 2 ]] || die "Missing value for $1"; var_disk="$2"; shift 2 ;;
      --os-version)         [[ $# -ge 2 ]] || die "Missing value for $1"; var_version="$2"; shift 2 ;;
      --install-script)     [[ $# -ge 2 ]] || die "Missing value for $1"; INSTALL_SCRIPT="$2"; shift 2 ;;
      --update)             FORCE_UPDATE="1"; shift ;;
      -h|--help)            usage; exit 0 ;;
      *)                    die "Unknown option: $1 (use --help for usage)" ;;
    esac
  done
}

is_valid_ipv4() {
  local ip="$1"
  local IFS='.'
  local -a octets=()
  read -r -a octets <<<"${ip}"
  [[ "${#octets[@]}" -eq 4 ]] || return 1
  local o
  for o in "${octets[@]}"; do
    [[ "${o}" =~ ^[0-9]+$ ]] || return 1
    (( 10#${o} >= 0 && 10#${o} <= 255 )) || return 1
  done
  return 0
}

is_valid_cidr() {
  local cidr="$1"
  local ip="${cidr%%/*}"
  local prefix="${cidr#*/}"
  [[ "${cidr}" == */* ]] || return 1
  is_valid_ipv4 "${ip}" || return 1
  [[ "${prefix}" =~ ^[0-9]+$ ]] || return 1
  (( 10#${prefix} >= 8 && 10#${prefix} <= 30 )) || return 1
  return 0
}

detect_host_ip() {
  local ip=""
  ip="$(ip -4 -o addr show dev "${BRIDGE}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)"
  if [[ -z "${ip}" ]]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  printf "%s" "${ip:-192.168.50.2}"
}

detect_host_prefix() {
  local cidr=""
  cidr="$(ip -4 -o addr show dev "${BRIDGE}" scope global 2>/dev/null | awk '{print $4}' | head -n 1 || true)"
  if [[ "${cidr}" == */* ]]; then
    printf "%s" "${cidr#*/}"
  else
    printf "24"
  fi
}

detect_host_gateway() {
  local gw=""
  gw="$(ip -4 route show default 2>/dev/null | awk '/default via/ {print $3; exit}' || true)"
  if [[ -n "${gw}" ]] && is_valid_ipv4 "${gw}"; then
    printf "%s" "${gw}"
    return 0
  fi
  local ip="${1%%/*}"
  printf "%s.1" "${ip%.*}"
}

suggest_unused_ip() {
  local host_ip="$1"
  local prefix="$2"
  local subnet="${host_ip%.*}"
  local candidate last
  for last in 107 108 109 111 112 115 121 122 123 125 130 140 150; do
    candidate="${subnet}.${last}"
    [[ "${candidate}" == "${host_ip}" ]] && continue
    if grep -qE "ip=${candidate}/" /etc/pve/lxc/*.conf 2>/dev/null; then
      continue
    fi
    if ! ping -c 1 -W 1 "${candidate}" >/dev/null 2>&1; then
      printf "%s/%s" "${candidate}" "${prefix}"
      return 0
    fi
  done
  printf "%s.107/%s" "${subnet}" "${prefix}"
}

select_default_storage() {
  local content="$1"
  pvesm status -content "${content}" 2>/dev/null \
    | awk 'NR>1 && $3=="active" {print $1; exit}' || true
}

check_pve_host() {
  [[ "$(id -u)" -eq 0 ]] || die "This script must be run as root on the Proxmox VE host."
  command -v pct >/dev/null 2>&1 || die "Proxmox 'pct' command not found. Run this script on a Proxmox VE host."
  command -v pvesh >/dev/null 2>&1 || die "Proxmox 'pvesh' command not found."
  command -v pveam >/dev/null 2>&1 || die "Proxmox 'pveam' command not found."
}

resolve_install_script() {
  if [[ -n "${INSTALL_SCRIPT}" && -f "${INSTALL_SCRIPT}" ]]; then
    printf "%s" "${INSTALL_SCRIPT}"
    return 0
  fi
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  local local_inst="${script_dir}/../install/sonnenfolger-install.sh"
  if [[ -f "${local_inst}" ]]; then
    printf "%s" "${local_inst}"
    return 0
  fi
  die "Could not locate install/sonnenfolger-install.sh. Pass --install-script <path>."
}

run_whiptail_wizard() {
  command -v whiptail >/dev/null 2>&1 || return 0
  local default_ctid default_ip default_gw host_ip host_prefix
  host_ip="$(detect_host_ip)"
  host_prefix="$(detect_host_prefix)"
  default_ctid="${CTID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 107)}"
  default_ip="${STATIC_IP:-$(suggest_unused_ip "${host_ip}" "${host_prefix}")}"
  default_gw="${GATEWAY:-$(detect_host_gateway "${default_ip}")}"

  CTID="$(whiptail --backtitle "Proxmox VE - ${APP}" --title "Container ID" \
    --inputbox "Enter Container ID:" 9 54 "${default_ctid}" 3>&1 1>&2 2>&3)" || exit 1
  HN="$(whiptail --backtitle "Proxmox VE - ${APP}" --title "Hostname" \
    --inputbox "Enter Container Hostname:" 9 54 "${HN}" 3>&1 1>&2 2>&3)" || exit 1
  STATIC_IP="$(whiptail --backtitle "Proxmox VE - ${APP}" --title "Static IPv4" \
    --inputbox "Enter static IPv4/CIDR on ${BRIDGE}:" 9 58 "${default_ip}" 3>&1 1>&2 2>&3)" || exit 1
  GATEWAY="$(whiptail --backtitle "Proxmox VE - ${APP}" --title "Gateway" \
    --inputbox "Enter IPv4 Gateway:" 9 54 "${default_gw}" 3>&1 1>&2 2>&3)" || exit 1
  WEB_PORT="$(whiptail --backtitle "Proxmox VE - ${APP}" --title "Web UI Port" \
    --inputbox "Enter Web UI HTTP port:" 9 54 "${WEB_PORT}" 3>&1 1>&2 2>&3)" || exit 1
}

validate_inputs() {
  local host_ip host_prefix
  host_ip="$(detect_host_ip)"
  host_prefix="$(detect_host_prefix)"

  CTID="${CTID:-$(pvesh get /cluster/nextid 2>/dev/null || true)}"
  [[ "${CTID}" =~ ^[0-9]+$ ]] || die "Invalid CTID: '${CTID}'."
  if pct status "${CTID}" >/dev/null 2>&1; then
    die "Container ${CTID} already exists. Choose a different --ctid."
  fi

  if [[ -n "${COPY_SYSAP_FROM_CT}" ]]; then
    [[ "${COPY_SYSAP_FROM_CT}" =~ ^[0-9]+$ ]] || die "Invalid --copy-sysap-from-ct ID: '${COPY_SYSAP_FROM_CT}'."
    pct status "${COPY_SYSAP_FROM_CT}" >/dev/null 2>&1 || die "Source container ${COPY_SYSAP_FROM_CT} does not exist."
  fi

  STORAGE="${STORAGE:-$(select_default_storage rootdir)}"
  TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-$(select_default_storage vztmpl)}"
  [[ -n "${STORAGE}" ]] || die "No active rootdir storage pool found. Specify --storage."
  [[ -n "${TEMPLATE_STORAGE}" ]] || die "No active vztmpl storage pool found. Specify --template-storage."
  [[ -d "/sys/class/net/${BRIDGE}" ]] || die "Network bridge '${BRIDGE}' does not exist on host."

  if [[ -z "${STATIC_IP}" ]]; then
    STATIC_IP="$(suggest_unused_ip "${host_ip}" "${host_prefix}")"
    msg_info "Auto-selected unused static IP: ${STATIC_IP}"
  fi
  if [[ "${STATIC_IP}" != */* ]]; then
    STATIC_IP="${STATIC_IP}/24"
  fi
  is_valid_cidr "${STATIC_IP}" || die "Invalid static IP/CIDR: '${STATIC_IP}'."
  CT_IP="${STATIC_IP%%/*}"
  [[ "${CT_IP}" != "${host_ip}" ]] || die "Container IP (${CT_IP}) cannot match Proxmox host IP (${host_ip})."

  GATEWAY="${GATEWAY:-$(detect_host_gateway "${STATIC_IP}")}"
  is_valid_ipv4 "${GATEWAY}" || die "Invalid gateway IPv4: '${GATEWAY}'."
  is_valid_ipv4 "${HOST_DNS}" || die "Invalid DNS IPv4: '${HOST_DNS}'."
}

prepare_sysap_seed_json() {
  if [[ -n "${COPY_SYSAP_FROM_CT}" ]]; then
    msg_info "Copying SysAP login from container ${COPY_SYSAP_FROM_CT} (credentials stay local & secret)..."
    TMP_HOST_SYSAP="$(mktemp /tmp/sonnenfolger-sysap.XXXXXX.json)"
    chmod 0600 "${TMP_HOST_SYSAP}"
    if ! pct exec "${COPY_SYSAP_FROM_CT}" -- node -e '
      const fs = require("node:fs");
      const candidates = ["/etc/matterbridge-freeathome/config.json", "/etc/sonnenfolger/config.json"];
      const found = candidates.find((p) => fs.existsSync(p));
      if (!found) process.exit(2);
      const raw = JSON.parse(fs.readFileSync(found, "utf-8"));
      if (!raw.sysap || !raw.sysap.host) process.exit(3);
      process.stdout.write(JSON.stringify({
        host: raw.sysap.host || "",
        protocol: raw.sysap.protocol === "https" ? "https" : "http",
        port: Number(raw.sysap.port || 80),
        username: raw.sysap.username || "",
        password: raw.sysap.password || "",
        sysapUuid: raw.sysap.sysapUuid || "00000000-0000-0000-0000-000000000000",
        rejectUnauthorized: Boolean(raw.sysap.rejectUnauthorized ?? false)
      }));
    ' >"${TMP_HOST_SYSAP}"; then
      rm -f "${TMP_HOST_SYSAP}"
      TMP_HOST_SYSAP=""
      die "Could not extract SysAP config from container ${COPY_SYSAP_FROM_CT}."
    fi
    msg_ok "Extracted SysAP login from container ${COPY_SYSAP_FROM_CT}."
    return 0
  fi

  if [[ -n "${SYSAP_HOST}" ]]; then
    TMP_HOST_SYSAP="$(mktemp /tmp/sonnenfolger-sysap.XXXXXX.json)"
    chmod 0600 "${TMP_HOST_SYSAP}"
    SYSAP_HOST="${SYSAP_HOST}" \
    SYSAP_PROTOCOL="${SYSAP_PROTOCOL}" \
    SYSAP_PORT="${SYSAP_PORT}" \
    SYSAP_USERNAME="${SYSAP_USERNAME}" \
    SYSAP_PASSWORD="${SYSAP_PASSWORD}" \
    python3 -c '
import json, os, sys
json.dump({
  "host": os.environ.get("SYSAP_HOST", ""),
  "protocol": "https" if os.environ.get("SYSAP_PROTOCOL") == "https" else "http",
  "port": int(os.environ.get("SYSAP_PORT") or 80),
  "username": os.environ.get("SYSAP_USERNAME", ""),
  "password": os.environ.get("SYSAP_PASSWORD", ""),
  "sysapUuid": "00000000-0000-0000-0000-000000000000",
  "rejectUnauthorized": False,
}, sys.stdout)
' >"${TMP_HOST_SYSAP}"
  fi
}

ensure_debian_template() {
  local pattern="debian-${var_version}-standard_.*_amd64\\.tar\\.(zst|gz|xz)"
  local cached
  cached="$(pveam list "${TEMPLATE_STORAGE}" 2>/dev/null \
    | awk '{print $1}' \
    | sed 's|^[^/]*/||' \
    | grep -E "^${pattern}$" \
    | sort -V \
    | tail -n 1 || true)"

  if [[ -n "${cached}" ]]; then
    TEMPLATE_FILE="${cached}"
    msg_ok "Using cached LXC template: ${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE_FILE}"
    return 0
  fi

  msg_info "Refreshing Proxmox template catalog..."
  pveam update >/dev/null
  local available
  available="$(pveam available -section system 2>/dev/null \
    | awk '{print $2}' \
    | grep -E "^${pattern}$" \
    | sort -V \
    | tail -n 1 || true)"

  [[ -n "${available}" ]] || die "No Debian ${var_version} LXC template found via pveam."
  msg_info "Downloading LXC template ${available} to ${TEMPLATE_STORAGE}..."
  pveam download "${TEMPLATE_STORAGE}" "${available}"
  TEMPLATE_FILE="${available}"
  msg_ok "Downloaded template: ${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE_FILE}"
}

provision_container() {
  local installer_path
  installer_path="$(resolve_install_script)"

  prepare_sysap_seed_json
  ensure_debian_template

  msg_info "Creating unprivileged LXC container ${CTID} (${HN})..."
  pct create "${CTID}" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE_FILE}" \
    --arch amd64 \
    --cores "${var_cpu}" \
    --hostname "${HN}" \
    --memory "${var_ram}" \
    --swap 512 \
    --ostype "${var_os}" \
    --rootfs "${STORAGE}:${var_disk}" \
    --unprivileged "${var_unprivileged}" \
    --features "nesting=1" \
    --onboot 1 \
    --tags "${var_tags}" \
    --nameserver "${HOST_DNS}" \
    --net0 "name=eth0,bridge=${BRIDGE},ip=${STATIC_IP},gw=${GATEWAY},type=veth"
  msg_ok "Created LXC container ${CTID}."

  local ct_notes
  ct_notes="<div align='center'><h2>Sonnenfolger</h2><p>free@home Solar Blind &amp; Slat Tracker</p><p>Web UI: <a href='http://${CT_IP}:${WEB_PORT}/'>http://${CT_IP}:${WEB_PORT}/</a></p></div>"
  pct set "${CTID}" --description "${ct_notes}" >/dev/null 2>&1 || true

  msg_info "Starting LXC container ${CTID}..."
  pct start "${CTID}"

  local tries=0
  while (( tries < 30 )); do
    if pct exec "${CTID}" -- ip -4 -o addr show dev eth0 2>/dev/null | grep -q "inet "; then
      break
    fi
    sleep 1
    tries=$((tries + 1))
  done
  if (( tries >= 30 )); then
    die "Container ${CTID} eth0 did not acquire IPv4 address within 30 seconds."
  fi
  msg_ok "Container ${CTID} started (${CT_IP})."

  local push_json_arg=""
  if [[ -n "${TMP_HOST_SYSAP}" && -f "${TMP_HOST_SYSAP}" ]]; then
    pct push "${CTID}" "${TMP_HOST_SYSAP}" /tmp/sf-sysap.json --perms 0600
    rm -f "${TMP_HOST_SYSAP}"
    TMP_HOST_SYSAP=""
    push_json_arg="/tmp/sf-sysap.json"
  fi

  msg_info "Running guest installer inside container ${CTID}..."
  pct push "${CTID}" "${installer_path}" /tmp/sonnenfolger-install.sh --perms 0700

  local install_rc=0
  pct exec "${CTID}" -- env \
    WEB_PORT="${WEB_PORT}" \
    TIMEZONE="${TIMEZONE}" \
    SYSAP_JSON_FILE="${push_json_arg}" \
    bash /tmp/sonnenfolger-install.sh || install_rc=$?

  pct exec "${CTID}" -- rm -f /tmp/sonnenfolger-install.sh /tmp/sf-sysap.json || true
  if (( install_rc != 0 )); then
    die "Guest installation inside container ${CTID} failed (exit ${install_rc})."
  fi
  msg_ok "Guest installation complete."

  printf "\n"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf " %b %s Deployment Complete\n" "${CM}" "${APP}"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf "  Container ID     : %s (%s, Debian %s, unprivileged)\n" "${CTID}" "${HN}" "${var_version}"
  printf "  Container IP     : %s\n" "${CT_IP}"
  printf "  Web UI URL       : http://%s:%s/\n" "${CT_IP}" "${WEB_PORT}"
  printf "  Health Endpoint  : http://%s:%s/healthz\n" "${CT_IP}" "${WEB_PORT}"
  printf "  Config File      : /etc/sonnenfolger/config.json\n"
  printf "  Automation State : Disabled + Dry-Run ON (safe until setup complete)\n"
  printf "  Logs (journald)  : pct exec %s -- journalctl -u sonnenfolger -f\n" "${CTID}"
  printf "  In-Container Upd : pct exec %s -- update\n" "${CTID}"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
}

main() {
  parse_args "$@"

  if [[ "${FORCE_UPDATE}" == "1" ]] || { ! command -v pveversion >/dev/null 2>&1 && [[ -d /etc/sonnenfolger ]]; }; then
    /usr/local/bin/update
    exit 0
  fi

  header_info
  check_pve_host

  if [[ "${NON_INTERACTIVE}" != "1" ]]; then
    run_whiptail_wizard
  fi

  validate_inputs
  provision_container
}

main "$@"
