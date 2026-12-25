#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Proxmox VE LXC deployment for matterbridge-freeathome

set -euo pipefail

APP="matterbridge-freeathome"
var_tags="${var_tags:-matter;freeathome;smarthome}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-12}"
var_unprivileged="${var_unprivileged:-1}"

HN="${HN:-matterbridge-freeathome}"
CTID="${CTID:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"
BRIDGE="${BRIDGE:-vmbr0}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
HOST_DNS="${HOST_DNS:-1.1.1.1}"
WEB_PORT="${WEB_PORT:-8080}"
MATTER_PORT="${MATTER_PORT:-5540}"
BRIDGE_NAME="${BRIDGE_NAME:-free@home Matter Bridge}"
SYSAP_HOST="${SYSAP_HOST:-}"
SYSAP_PROTOCOL="${SYSAP_PROTOCOL:-http}"
SYSAP_PORT="${SYSAP_PORT:-80}"
SYSAP_USERNAME="${SYSAP_USERNAME:-}"
SYSAP_PASSWORD="${SYSAP_PASSWORD:-}"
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
    __  ___      __  __            ____       _     __
   /  |/  /___ _/ /_/ /____  _____/ __ )_____(_)___/ /___ ____
  / /|_/ / __ `/ __/ __/ _ \/ ___/ __  / ___/ / __  / __ `/ _ \
 / /  / / /_/ / /_/ /_/  __/ /  / /_/ / /  / / /_/ / /_/ /  __/
/_/  /_/\__,_/\__/\__/\___/_/  /_____/_/  /_/\__,_/\__, /\___/
                                                  /____/
          ABB / Busch-Jaeger free@home Local API -> Matter Bridge
EOF
}

msg_info()  { printf " %b %s\n" "${INFO}" "$1"; }
msg_ok()    { printf " %b %s\n" "${CM}" "$1"; }
msg_warn()  { printf " %b %s\n" "${WARN}" "$1" >&2; }
msg_error() { printf " %b %s\n" "${CROSS}" "$1" >&2; }
die()       { msg_error "$1"; exit 1; }

usage() {
  cat <<'EOF'
Usage: matterbridge-freeathome.sh [OPTIONS]

Proxmox VE LXC provisioning script for matterbridge-freeathome.
Creates an unprivileged Debian 12/13 LXC container with IPv4 + IPv6 (auto/SLAAC)
on vmbr0 so Matter mDNS and Multi-Admin work seamlessly with Apple Home and Home Assistant.

Options:
  -n, --non-interactive          Run without whiptail prompts (uses flags/defaults)
      --ctid <ID>                Container ID (default: next available Proxmox ID)
      --hostname <NAME>          Container hostname (default: matterbridge-freeathome)
      --storage <POOL>           Storage pool for rootfs (auto-detected if omitted)
      --template-storage <POOL>  Storage pool for LXC templates (auto-detected if omitted)
      --bridge <BRIDGE>          Network bridge (default: vmbr0)
      --ip <IP[/CIDR]>           Static IPv4 on LAN (e.g., 192.168.50.120/24; auto-suggested)
      --gateway <IP>             IPv4 default gateway (auto-detected from host)
      --dns <IP>                 DNS server for container OS (default: 1.1.1.1)
      --web-port <PORT>          Web UI port (default: 8080)
      --matter-port <PORT>       Matter UDP port (default: 5540)
      --bridge-name <NAME>       Matter bridge display name (default: "free@home Matter Bridge")
      --sysap-host <IP>          Optional initial free@home SysAP 2.0 IP/host
      --sysap-protocol <PROTO>   http or https (default: http)
      --sysap-port <PORT>        SysAP port (default: 80)
      --sysap-user <UUID>        Optional initial free@home Local API UUID username
      --sysap-pass <PASS>        Optional initial free@home Local API password
      --cpu <CORES>              vCPU cores (default: 1)
      --ram <MB>                 Memory in MB (default: 1024)
      --disk <GB>                Root disk size in GB (default: 4)
      --os-version <12|13>       Debian release (default: 12)
      --install-script <PATH>    Path to install/matterbridge-freeathome-install.sh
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
      --matter-port)        [[ $# -ge 2 ]] || die "Missing value for $1"; MATTER_PORT="$2"; shift 2 ;;
      --bridge-name)        [[ $# -ge 2 ]] || die "Missing value for $1"; BRIDGE_NAME="$2"; shift 2 ;;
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
  for last in 120 121 122 123 124 125 126 127 128 129 130 140 150; do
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
  printf "%s.120/%s" "${subnet}" "${prefix}"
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
  local local_inst="${script_dir}/../install/matterbridge-freeathome-install.sh"
  if [[ -f "${local_inst}" ]]; then
    printf "%s" "${local_inst}"
    return 0
  fi
  die "Could not locate install/matterbridge-freeathome-install.sh. Pass --install-script <path>."
}

run_whiptail_wizard() {
  command -v whiptail >/dev/null 2>&1 || return 0
  local default_ctid default_ip default_gw host_ip host_prefix
  host_ip="$(detect_host_ip)"
  host_prefix="$(detect_host_prefix)"
  default_ctid="${CTID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 120)}"
  default_ip="${STATIC_IP:-$(suggest_unused_ip "${host_ip}" "${host_prefix}")}"
  default_gw="${GATEWAY:-$(detect_host_gateway "${default_ip}")}"

  CTID="$(whiptail --backtitle "Proxmox VE - ${APP}" --title "Container ID" \
    --inputbox "Enter Container ID:" 9 54 "${default_ctid}" 3>&1 1>&2 2>&3)" || exit 1
  HN="$(whiptail --backtitle "Proxmox VE - ${APP}" --title "Hostname" \
    --inputbox "Enter Container Hostname:" 9 54 "${HN}" 3>&1 1>&2 2>&3)" || exit 1
  STATIC_IP="$(whiptail --backtitle "Proxmox VE - ${APP}" --title "Static IPv4 (IPv6 SLAAC is auto-enabled)" \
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

  msg_info "Creating unprivileged LXC container ${CTID} (${HN}) with IPv4 + IPv6 auto (Matter ready)..."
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
    --net0 "name=eth0,bridge=${BRIDGE},ip=${STATIC_IP},gw=${GATEWAY},ip6=auto,type=veth"
  msg_ok "Created LXC container ${CTID}."

  local ct_notes
  ct_notes="<div align='center'><h2>free@home Matter Bridge</h2><p>Web UI: <a href='http://${CT_IP}:${WEB_PORT}/'>http://${CT_IP}:${WEB_PORT}/</a></p><p>Matter UDP Port: ${MATTER_PORT}</p></div>"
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
  if [[ -n "${SYSAP_HOST}" ]]; then
    local tmp_env
    tmp_env="$(mktemp /tmp/fah-matter-sysap.XXXXXX.env)"
    chmod 0600 "${tmp_env}"
    cat <<EOF >"${tmp_env}"
SYSAP_HOST="${SYSAP_HOST}"
SYSAP_PROTOCOL="${SYSAP_PROTOCOL}"
SYSAP_PORT="${SYSAP_PORT}"
SYSAP_USERNAME="${SYSAP_USERNAME}"
SYSAP_PASSWORD="${SYSAP_PASSWORD}"
EOF
    pct push "${CTID}" "${tmp_env}" /tmp/fah-sysap.env --perms 0600
    rm -f "${tmp_env}"
    push_env_arg="/tmp/fah-sysap.env"
  fi

  msg_info "Running guest installer inside container ${CTID}..."
  pct push "${CTID}" "${installer_path}" /tmp/matterbridge-freeathome-install.sh --perms 0700

  pct exec "${CTID}" -- env \
    WEB_PORT="${WEB_PORT}" \
    MATTER_PORT="${MATTER_PORT}" \
    BRIDGE_NAME="${BRIDGE_NAME}" \
    SYSAP_ENV_FILE="${push_env_arg}" \
    bash /tmp/matterbridge-freeathome-install.sh

  pct exec "${CTID}" -- rm -f /tmp/matterbridge-freeathome-install.sh /tmp/fah-sysap.env
  msg_ok "Guest installation complete."

  printf "\n"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf " %b %s Deployment Complete\n" "${CM}" "${APP}"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf "  Container ID     : %s (%s, Debian %s, unprivileged)\n" "${CTID}" "${HN}" "${var_version}"
  printf "  Container IP     : %s (IPv6 SLAAC auto-enabled)\n" "${CT_IP}"
  printf "  Web UI URL       : http://%s:%s/\n" "${CT_IP}" "${WEB_PORT}"
  printf "  Health Endpoint  : http://%s:%s/healthz\n" "${CT_IP}" "${WEB_PORT}"
  printf "  Matter UDP Port  : %s\n" "${MATTER_PORT}"
  printf "  Config File      : /etc/matterbridge-freeathome/config.json\n"
  printf "  Matter Storage   : /var/lib/matterbridge-freeathome/matter\n"
  printf "  Logs (journald)  : pct exec %s -- journalctl -u matterbridge-freeathome -f\n" "${CTID}"
  printf "  In-Container Upd : pct exec %s -- update\n" "${CTID}"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
}

main() {
  parse_args "$@"

  if [[ "${FORCE_UPDATE}" == "1" ]] || { ! command -v pveversion >/dev/null 2>&1 && [[ -d /etc/matterbridge-freeathome ]]; }; then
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
