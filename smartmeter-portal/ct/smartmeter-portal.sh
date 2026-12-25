#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Proxmox VE LXC deployment for Smart Meter Portal (smartmeter-portal)

set -euo pipefail

APP="smartmeter-portal"
var_tags="${var_tags:-smartmeter;energy;austria}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-12}"
var_unprivileged="${var_unprivileged:-1}"

HN="${HN:-smartmeter-portal}"
CTID="${CTID:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"
BRIDGE="${BRIDGE:-vmbr0}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
HOST_DNS="${HOST_DNS:-1.1.1.1}"
WEB_PORT="${WEB_PORT:-8080}"
PORTAL_HOST="${PORTAL_HOST:-}"
PORTAL_EMAIL="${PORTAL_EMAIL:-}"
PORTAL_PASSWORD="${PORTAL_PASSWORD:-}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
INSTALL_SCRIPT="${INSTALL_SCRIPT:-}"
FORCE_UPDATE="${FORCE_UPDATE:-0}"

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
   _____                      __  __  ___     __
  / ___/____ ___  ____ ______/ /_/  |/  /__  / /____  _____
  \__ \/ __ `__ \/ __ `/ ___/ __/ /|_/ / _ \/ __/ _ \/ ___/
 ___/ / / / / / / /_/ / /  / /_/ /  / /  __/ /_/  __/ /
/____/_/ /_/ /_/\__,_/_/   \__/_/  /_/\___/\__/\___/_/
   Austrian WPO Portal (*.mein-portal.at) Archive, Dashboard & Exporters
EOF
}

msg_info()  { printf " %b %s\n" "${INFO}" "$1"; }
msg_ok()    { printf " %b %s\n" "${CM}" "$1"; }
msg_warn()  { printf " %b %s\n" "${WARN}" "$1" >&2; }
msg_error() { printf " %b %s\n" "${CROSS}" "$1" >&2; }
die()       { msg_error "$1"; exit 1; }

usage() {
  cat <<'EOF'
Usage: smartmeter-portal.sh [OPTIONS]

Proxmox VE LXC provisioning script for smartmeter-portal.
Creates a lightweight unprivileged Debian 12/13 LXC container with zero PyPI
dependencies that archives 15-minute smart meter values, contract/Anlage
metadata, and financial ledger entries from Austrian *.mein-portal.at portals,
and exposes a Web UI, REST API, CSV exports, Home Assistant MQTT Discovery,
Prometheus /metrics, and InfluxDB push.

Options:
  -n, --non-interactive          Run without whiptail prompts (uses flags/defaults)
      --ctid <ID>                Container ID (default: next available Proxmox ID)
      --hostname <NAME>          Container hostname (default: smartmeter-portal)
      --storage <POOL>           Storage pool for rootfs (auto-detected if omitted)
      --template-storage <POOL>  Storage pool for LXC templates (auto-detected if omitted)
      --bridge <BRIDGE>          Network bridge (default: vmbr0)
      --ip <IP[/CIDR]>           Static IPv4 on LAN (e.g., 192.168.50.130/24; auto-suggested)
      --gateway <IP>             IPv4 default gateway (auto-detected from host)
      --dns <IP>                 DNS server for container OS (default: 1.1.1.1)
      --web-port <PORT>          Web UI & API HTTP port (default: 8080)
      --portal-host <URL>        Portal URL (e.g., https://<provider>-bkp.mein-portal.at)
      --portal-email <EMAIL>     Optional initial portal email (can be set later in Web UI)
      --portal-password <PASS>   Optional initial portal password (encrypted at rest)
      --cpu <CORES>              vCPU cores (default: 1)
      --ram <MB>                 Memory in MB (default: 512)
      --disk <GB>                Root disk size in GB (default: 4)
      --os-version <12|13>       Debian release: 12 (bookworm) or 13 (trixie) (default: 12)
      --install-script <PATH>    Path to install/smartmeter-portal-install.sh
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
      --portal-host)        [[ $# -ge 2 ]] || die "Missing value for $1"; PORTAL_HOST="$2"; shift 2 ;;
      --portal-email)       [[ $# -ge 2 ]] || die "Missing value for $1"; PORTAL_EMAIL="$2"; shift 2 ;;
      --portal-password)    [[ $# -ge 2 ]] || die "Missing value for $1"; PORTAL_PASSWORD="$2"; shift 2 ;;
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
  for last in 130 131 132 133 134 135 136 137 138 139 140 145 150; do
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
  printf "%s.130/%s" "${subnet}" "${prefix}"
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
  local local_inst="${script_dir}/../install/smartmeter-portal-install.sh"
  if [[ -f "${local_inst}" ]]; then
    printf "%s" "${local_inst}"
    return 0
  fi
  die "Could not locate install/smartmeter-portal-install.sh. Pass --install-script <path>."
}

run_whiptail_wizard() {
  command -v whiptail >/dev/null 2>&1 || return 0
  local default_ctid default_ip default_gw host_ip host_prefix
  host_ip="$(detect_host_ip)"
  host_prefix="$(detect_host_prefix)"
  default_ctid="${CTID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 130)}"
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
    --inputbox "Enter Web UI / API HTTP port:" 9 54 "${WEB_PORT}" 3>&1 1>&2 2>&3)" || exit 1
  PORTAL_HOST="$(whiptail --backtitle "Proxmox VE - ${APP}" --title "Portal URL" \
    --inputbox "Enter WPO portal URL (credentials are configured in Web UI):" 9 66 "${PORTAL_HOST}" 3>&1 1>&2 2>&3)" || exit 1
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
  [[ "${WEB_PORT}" =~ ^[0-9]+$ ]] && (( WEB_PORT >= 1 && WEB_PORT <= 65535 )) || die "Invalid web port: ${WEB_PORT}"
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

  ensure_debian_template

  msg_info "Creating unprivileged LXC container ${CTID} (${HN})..."
  pct create "${CTID}" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE_FILE}" \
    --arch amd64 \
    --cores "${var_cpu}" \
    --hostname "${HN}" \
    --memory "${var_ram}" \
    --swap 256 \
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
  ct_notes="<div align='center'><h2>Smart Meter Portal</h2><p>Web UI: <a href='http://${CT_IP}:${WEB_PORT}/'>http://${CT_IP}:${WEB_PORT}/</a></p><p>Prometheus: <a href='http://${CT_IP}:${WEB_PORT}/metrics'>/metrics</a> · API: <a href='http://${CT_IP}:${WEB_PORT}/api/status'>/api/status</a></p></div>"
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

  local push_env_arg=""
  if [[ -n "${PORTAL_EMAIL}" || -n "${PORTAL_PASSWORD}" ]]; then
    local tmp_env
    tmp_env="$(mktemp /tmp/smartmeter-portal-boot.XXXXXX.env)"
    chmod 0600 "${tmp_env}"
    {
      printf 'PORTAL_HOST=%q\n' "${PORTAL_HOST}"
      printf 'PORTAL_EMAIL=%q\n' "${PORTAL_EMAIL}"
      printf 'PORTAL_PASSWORD=%q\n' "${PORTAL_PASSWORD}"
    } >"${tmp_env}"
    pct push "${CTID}" "${tmp_env}" /tmp/smartmeter-bootstrap.env --perms 0600
    rm -f "${tmp_env}"
    push_env_arg="/tmp/smartmeter-bootstrap.env"
  fi

  msg_info "Running guest installer inside container ${CTID}..."
  pct push "${CTID}" "${installer_path}" /tmp/smartmeter-portal-install.sh --perms 0700

  pct exec "${CTID}" -- env \
    WEB_PORT="${WEB_PORT}" \
    PUBLIC_URL="http://${CT_IP}:${WEB_PORT}" \
    PORTAL_HOST="${PORTAL_HOST}" \
    BOOTSTRAP_ENV_FILE="${push_env_arg}" \
    bash /tmp/smartmeter-portal-install.sh

  pct exec "${CTID}" -- rm -f /tmp/smartmeter-portal-install.sh /tmp/smartmeter-bootstrap.env
  msg_ok "Guest installation complete."

  printf "\n"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf " %b %s Deployment Complete\n" "${CM}" "${APP}"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf "  Container ID     : %s (%s, Debian %s, unprivileged)\n" "${CTID}" "${HN}" "${var_version}"
  printf "  Container IP     : %s\n" "${CT_IP}"
  printf "  Web Dashboard    : http://%s:%s/\n" "${CT_IP}" "${WEB_PORT}"
  printf "  Prometheus       : http://%s:%s/metrics\n" "${CT_IP}" "${WEB_PORT}"
  printf "  HA REST Summary  : http://%s:%s/api/homeassistant/summary\n" "${CT_IP}" "${WEB_PORT}"
  printf "  Health Check     : http://%s:%s/healthz\n" "${CT_IP}" "${WEB_PORT}"
  printf "  SQLite Archive   : /var/lib/smartmeter-portal/smartmeter.db\n"
  printf "  Encrypted Config : /etc/smartmeter-portal/ (AES-256-GCM)\n"
  printf "  Logs (journald)  : pct exec %s -- journalctl -u smartmeter-portal -f\n" "${CTID}"
  printf "  In-Container Upd : pct exec %s -- update\n" "${CTID}"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
}

main() {
  parse_args "$@"

  if [[ "${FORCE_UPDATE}" == "1" ]] || { ! command -v pveversion >/dev/null 2>&1 && [[ -d /etc/smartmeter-portal ]]; }; then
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
