#!/usr/bin/env bash
# Copyright (c) 2026 community-scripts style deployment
# License: MIT
# Description: Proxmox VE LXC deployment for Cisco AnyConnect VPN Gateway (anyconnect-gw)

set -euo pipefail

APP="AnyConnect-GW"
var_tags="${var_tags:-vpn;network;wireguard}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-2}"
var_os="${var_os:-debian}"
var_version="${var_version:-12}"
var_unprivileged="${var_unprivileged:-1}"

HN="${HN:-anyconnect-gw}"
CTID="${CTID:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"
BRIDGE="${BRIDGE:-vmbr0}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
HOST_DNS="${HOST_DNS:-1.1.1.1}"
EGRESS_MODE="${EGRESS_MODE:-wireguard}"
VLAN_TAG="${VLAN_TAG:-}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
INSTALL_SCRIPT="${INSTALL_SCRIPT:-}"
FORCE_UPDATE="${FORCE_UPDATE:-0}"

# Optional pinned remote fallback (must be pinned to a full 40-char commit SHA, never 'main')
PINNED_REPO_URL="${PINNED_REPO_URL:-}"
PINNED_COMMIT_SHA="${PINNED_COMMIT_SHA:-}"

# Terminal styling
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
    ___                ______                            __        ______ _       __
   /   |  ____  __  __/ ____/___  ____  ____  ___  _____/ /_      / ____/| |     / /
  / /| | / __ \/ / / / /   / __ \/ __ \/ __ \/ _ \/ ___/ __/_____/ / __  | | /| / /
 / ___ |/ / / / /_/ / /___/ /_/ / / / / / / /  __/ /__/ /_/_____/ /_/ /  | |/ |/ /
/_/  |_/_/ /_/\__, /\____/\____/_/ /_/_/ /_/\___/\___/\__/      \____/   |__/|__/
             /____/   Cisco AnyConnect VPN Gateway LXC (UDM Pro WireGuard / VLAN)
EOF
}

msg_info() {
  printf " %b %s\n" "${INFO}" "$1"
}

msg_ok() {
  printf " %b %s\n" "${CM}" "$1"
}

msg_warn() {
  printf " %b %s\n" "${WARN}" "$1" >&2
}

msg_error() {
  printf " %b %s\n" "${CROSS}" "$1" >&2
}

die() {
  msg_error "$1"
  exit 1
}

usage() {
  cat <<'EOF'
Usage: anyconnect-gw.sh [OPTIONS]

Proxmox VE LXC provisioning script for Cisco AnyConnect VPN Gateway (anyconnect-gw).
Run on a Proxmox VE 8.x/9.x host to create the container, or inside the container
(or via /usr/bin/update) to update packages and the web UI.

Options:
  -n, --non-interactive          Run without whiptail prompts (uses flags/env defaults)
      --ctid <ID>                Container ID (default: next available Proxmox ID)
      --hostname <NAME>          Container hostname (default: anyconnect-gw)
      --storage <POOL>           Storage pool for rootfs (auto-detected if omitted)
      --template-storage <POOL>  Storage pool for LXC templates (auto-detected if omitted)
      --bridge <BRIDGE>          Network bridge (default: vmbr0)
      --ip <IP[/CIDR]>           Static IPv4 on 10.0.0.0/24 (e.g., 10.0.0.50/24)
      --gateway <IP>             IPv4 default gateway (default: derived x.x.x.1)
      --dns <IP>                 Upstream DNS server for container OS (default: 1.1.1.1)
      --mode <wireguard|vlan>    Egress mode (default: wireguard)
      --vlan <1-254>             VLAN tag for eth1 (required when --mode vlan)
      --cpu <CORES>              vCPU cores (default: 1)
      --ram <MB>                 Memory in MB (default: 512)
      --disk <GB>                Root disk size in GB (default: 2)
      --os-version <12|13>       Debian release: 12 (bookworm) or 13 (trixie) (default: 12)
      --install-script <PATH>    Path to install/anyconnect-gw-install.sh
      --update                   Run in-container update_script() directly
  -h, --help                     Show this help message
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--non-interactive)
        NON_INTERACTIVE="1"
        shift
        ;;
      --ctid)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        CTID="$2"
        shift 2
        ;;
      --hostname)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        HN="$2"
        shift 2
        ;;
      --storage)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        STORAGE="$2"
        shift 2
        ;;
      --template-storage)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        TEMPLATE_STORAGE="$2"
        shift 2
        ;;
      --bridge)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        BRIDGE="$2"
        shift 2
        ;;
      --ip)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        STATIC_IP="$2"
        shift 2
        ;;
      --gateway)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        GATEWAY="$2"
        shift 2
        ;;
      --dns)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        HOST_DNS="$2"
        shift 2
        ;;
      --mode)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        EGRESS_MODE="$2"
        shift 2
        ;;
      --vlan)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        VLAN_TAG="$2"
        shift 2
        ;;
      --cpu)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        var_cpu="$2"
        shift 2
        ;;
      --ram)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        var_ram="$2"
        shift 2
        ;;
      --disk)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        var_disk="$2"
        shift 2
        ;;
      --os-version)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        var_version="$2"
        shift 2
        ;;
      --install-script)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        INSTALL_SCRIPT="$2"
        shift 2
        ;;
      --update)
        FORCE_UPDATE="1"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1 (use --help for usage)"
        ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# In-container update routine (preserves /etc/anyconnect-gw/)
# -----------------------------------------------------------------------------
update_script() {
  header_info
  [[ "$(id -u)" -eq 0 ]] || die "update must be run as root."
  if [[ ! -d /etc/anyconnect-gw ]]; then
    die "No ${APP} installation found (/etc/anyconnect-gw is missing)."
  fi

  local egress_mode="wireguard"
  if [[ -f /etc/anyconnect-gw/mode.env ]]; then
    # shellcheck disable=SC1091
    source /etc/anyconnect-gw/mode.env
    egress_mode="${EGRESS_MODE:-wireguard}"
  fi

  msg_info "Updating OS packages and OpenConnect (preserving /etc/anyconnect-gw/)..."
  export DEBIAN_FRONTEND=noninteractive
  export LC_ALL=C.UTF-8 LANG=C.UTF-8
  apt-get update -qq
  apt-get upgrade -y -qq

  local pkgs=(openconnect vpnc-scripts nftables dnsmasq python3 python3-venv openssl curl libzbar0)
  if [[ "${egress_mode}" == "wireguard" ]]; then
    pkgs+=(wireguard-tools)
  fi
  apt-get install -y -qq --only-upgrade "${pkgs[@]}" 2>/dev/null || apt-get install -y -qq "${pkgs[@]}"
  apt-get autoremove -y -qq
  msg_ok "OS packages and OpenConnect updated."

  if [[ -x /opt/anyconnect-gw/venv/bin/pip ]] && [[ -f /opt/anyconnect-gw/requirements.txt ]]; then
    msg_info "Updating Web UI Python dependencies..."
    /opt/anyconnect-gw/venv/bin/pip install --quiet --upgrade --no-cache-dir -r /opt/anyconnect-gw/requirements.txt
    msg_ok "Web UI Python dependencies updated."
  fi

  if [[ -n "${PINNED_REPO_URL}" ]] && [[ "${PINNED_COMMIT_SHA}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_info "Fetching pinned installer refresh (${PINNED_COMMIT_SHA:0:12})..."
    local tmp_installer
    tmp_installer="$(mktemp /tmp/anyconnect-gw-update.XXXXXX.sh)"
    if curl -fsSL "${PINNED_REPO_URL%/}/${PINNED_COMMIT_SHA}/install/anyconnect-gw-install.sh" -o "${tmp_installer}"; then
      chmod 0700 "${tmp_installer}"
      UPDATE_APP_ONLY=1 bash "${tmp_installer}"
      rm -f "${tmp_installer}"
      msg_ok "Web UI application files refreshed from pinned commit."
    else
      rm -f "${tmp_installer}"
      msg_warn "Could not fetch pinned remote update; kept existing /opt/anyconnect-gw/ files."
    fi
  fi

  systemctl daemon-reload
  if systemctl is-enabled --quiet anyconnect-webui.service 2>/dev/null; then
    msg_info "Restarting Web UI service..."
    systemctl restart anyconnect-webui.service
    msg_ok "Web UI service restarted."
  fi

  msg_ok "${APP} update completed. Configuration in /etc/anyconnect-gw/ was preserved."
}

# -----------------------------------------------------------------------------
# Validation & discovery helpers (Proxmox host)
# -----------------------------------------------------------------------------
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

derive_default_gateway() {
  local ip="${1%%/*}"
  if is_valid_ipv4 "${ip}"; then
    printf "%s.1" "${ip%.*}"
  else
    printf "10.0.0.1"
  fi
}

check_pve_host() {
  [[ "$(id -u)" -eq 0 ]] || die "This script must be run as root on the Proxmox VE host."
  command -v pveversion >/dev/null 2>&1 || die "Proxmox VE not detected (pveversion missing)."
  command -v pct >/dev/null 2>&1 || die "pct command not found."
  command -v pvesm >/dev/null 2>&1 || die "pvesm command not found."
  command -v pveam >/dev/null 2>&1 || die "pveam command not found."

  local pve_ver
  pve_ver="$(pveversion | awk -F'/' '{print $2}' | awk -F'.' '{print $1}')"
  if [[ "${pve_ver}" != "8" && "${pve_ver}" != "9" ]]; then
    msg_warn "Detected Proxmox VE major version '${pve_ver}'. Tested for PVE 8.x and 9.x."
  fi
}

get_next_ctid() {
  pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]'
}

list_storage_for_content() {
  local content_type="$1"
  pvesm status -content "${content_type}" 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}'
}

select_default_storage() {
  local content_type="$1"
  local first
  first="$(list_storage_for_content "${content_type}" | head -n 1 || true)"
  printf "%s" "${first}"
}

list_bridges() {
  local br
  for br in /sys/class/net/vmbr*; do
    [[ -d "${br}" ]] && basename "${br}"
  done
}

resolve_install_script() {
  if [[ -n "${INSTALL_SCRIPT}" ]]; then
    [[ -f "${INSTALL_SCRIPT}" ]] || die "Specified --install-script not found: ${INSTALL_SCRIPT}"
    printf "%s" "${INSTALL_SCRIPT}"
    return 0
  fi

  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

  local candidate
  for candidate in \
    "${script_dir}/../install/anyconnect-gw-install.sh" \
    "${script_dir}/anyconnect-gw-install.sh" \
    "${PWD}/install/anyconnect-gw-install.sh"; do
    if [[ -f "${candidate}" ]]; then
      printf "%s" "${candidate}"
      return 0
    fi
  done

  if [[ -n "${PINNED_REPO_URL}" ]] && [[ "${PINNED_COMMIT_SHA}" =~ ^[0-9a-f]{40}$ ]]; then
    local dl_path
    dl_path="$(mktemp /tmp/anyconnect-gw-install.XXXXXX.sh)"
    curl -fsSL "${PINNED_REPO_URL%/}/${PINNED_COMMIT_SHA}/install/anyconnect-gw-install.sh" -o "${dl_path}" \
      || die "Failed to download pinned installer from ${PINNED_REPO_URL}."
    printf "%s" "${dl_path}"
    return 0
  fi

  die "Cannot locate install/anyconnect-gw-install.sh. Pass --install-script <path> or keep ct/ and install/ together."
}

# -----------------------------------------------------------------------------
# Whiptail helpers & Default / Advanced wizard
# -----------------------------------------------------------------------------
whiptail_select_storage() {
  local content_type="$1"
  local prompt_title="$2"
  local current_val="$3"
  local -a pools=()
  local -a menu_items=()
  local pool

  while IFS= read -r pool; do
    [[ -n "${pool}" ]] && pools+=("${pool}")
  done < <(list_storage_for_content "${content_type}")

  [[ "${#pools[@]}" -gt 0 ]] || die "No active storage pools supporting '${content_type}' found."
  if [[ "${#pools[@]}" -eq 1 ]]; then
    printf "%s" "${pools[0]}"
    return 0
  fi

  for pool in "${pools[@]}"; do
    local avail
    avail="$(pvesm status -storage "${pool}" 2>/dev/null | awk 'NR==2 {printf "%.1fGB free", $6/1048576}')"
    menu_items+=("${pool}" "${avail:-active}")
  done

  local chosen
  chosen="$(whiptail --backtitle "Proxmox VE - ${APP}" \
    --title "${prompt_title}" \
    --default-item "${current_val:-${pools[0]}}" \
    --menu "Select storage pool:" 16 62 6 \
    "${menu_items[@]}" 3>&1 1>&2 2>&3)" || die "Cancelled by user."
  printf "%s" "${chosen}"
}

run_whiptail_wizard() {
  command -v whiptail >/dev/null 2>&1 || die "whiptail is required for interactive mode (or pass --non-interactive)."

  whiptail --backtitle "Proxmox VE - ${APP}" \
    --title "${APP} LXC" \
    --yesno "This will create a new unprivileged ${APP} LXC container on Proxmox VE.\n\nProceed?" 10 64 \
    || die "Cancelled by user."

  local mode_choice
  mode_choice="$(whiptail --backtitle "Proxmox VE - ${APP}" \
    --title "Settings Mode" \
    --radiolist "Choose provisioning mode:" 13 68 2 \
    "default" "Use Default Settings (1 vCPU, 512MB RAM, 2GB Disk, Debian 12)" ON \
    "advanced" "Advanced Settings (customize CT ID, resources, OS, VLAN)" OFF \
    3>&1 1>&2 2>&3)" || die "Cancelled by user."

  CTID="${CTID:-$(get_next_ctid)}"
  STORAGE="${STORAGE:-$(select_default_storage rootdir)}"
  TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-$(select_default_storage vztmpl)}"

  if [[ "${mode_choice}" == "default" ]]; then
    STORAGE="$(whiptail_select_storage rootdir "Container Root Disk Storage" "${STORAGE}")"
    TEMPLATE_STORAGE="$(whiptail_select_storage vztmpl "LXC Template Storage" "${TEMPLATE_STORAGE}")"

    STATIC_IP="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Static IP Address" \
      --inputbox "Enter static IPv4/CIDR on 10.0.0.0/24 (e.g., 10.0.0.50/24):" 10 64 "${STATIC_IP:-10.0.0.50/24}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    EGRESS_MODE="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Egress Mode" \
      --radiolist "Select how the UDM Pro connects to ${APP}:" 13 72 2 \
      "wireguard" "WireGuard bridge mode (recommended, single NIC eth0)" ON \
      "vlan" "VLAN gateway mode (adds eth1 with VLAN tag + DHCP)" OFF \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    if [[ "${EGRESS_MODE}" == "vlan" ]]; then
      VLAN_TAG="$(whiptail --backtitle "Proxmox VE - ${APP}" \
        --title "VLAN Tag" \
        --inputbox "Enter VLAN tag (1-254) for eth1 (gateway will be 10.0.<VLAN>.1/24):" 10 68 "${VLAN_TAG:-50}" \
        3>&1 1>&2 2>&3)" || die "Cancelled by user."
    fi

    GATEWAY="${GATEWAY:-$(derive_default_gateway "${STATIC_IP}")}"
  else
    CTID="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Container ID" \
      --inputbox "Set Container ID:" 9 58 "${CTID}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    HN="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Hostname" \
      --inputbox "Set Hostname:" 9 58 "${HN}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    var_version="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Debian Version" \
      --radiolist "Select Debian LXC release:" 12 60 2 \
      "12" "Debian 12 (bookworm)" ON \
      "13" "Debian 13 (trixie)" OFF \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    var_cpu="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "CPU Cores" \
      --inputbox "Allocate vCPU cores:" 9 58 "${var_cpu}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    var_ram="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Memory (MB)" \
      --inputbox "Allocate RAM in MiB:" 9 58 "${var_ram}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    var_disk="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Disk Size (GB)" \
      --inputbox "Allocate Root Disk in GiB:" 9 58 "${var_disk}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    STORAGE="$(whiptail_select_storage rootdir "Container Root Disk Storage" "${STORAGE}")"
    TEMPLATE_STORAGE="$(whiptail_select_storage vztmpl "LXC Template Storage" "${TEMPLATE_STORAGE}")"

    local -a br_items=()
    local br
    while IFS= read -r br; do
      [[ -n "${br}" ]] && br_items+=("${br}" "Proxmox Linux Bridge")
    done < <(list_bridges)
    if [[ "${#br_items[@]}" -gt 2 ]]; then
      BRIDGE="$(whiptail --backtitle "Proxmox VE - ${APP}" \
        --title "Network Bridge" \
        --default-item "${BRIDGE}" \
        --menu "Select network bridge:" 14 58 5 \
        "${br_items[@]}" 3>&1 1>&2 2>&3)" || die "Cancelled by user."
    else
      BRIDGE="$(whiptail --backtitle "Proxmox VE - ${APP}" \
        --title "Network Bridge" \
        --inputbox "Set Network Bridge:" 9 58 "${BRIDGE}" \
        3>&1 1>&2 2>&3)" || die "Cancelled by user."
    fi

    STATIC_IP="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Static IP Address" \
      --inputbox "Enter static IPv4/CIDR on 10.0.0.0/24 (e.g., 10.0.0.50/24):" 10 64 "${STATIC_IP:-10.0.0.50/24}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    GATEWAY="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Gateway IP" \
      --inputbox "Enter IPv4 Gateway:" 9 58 "${GATEWAY:-$(derive_default_gateway "${STATIC_IP}")}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    HOST_DNS="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Upstream DNS" \
      --inputbox "Enter DNS server for container OS (resolving VPN endpoint):" 10 64 "${HOST_DNS}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    EGRESS_MODE="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Egress Mode" \
      --radiolist "Select how the UDM Pro connects to ${APP}:" 13 72 2 \
      "wireguard" "WireGuard bridge mode (recommended, single NIC eth0)" ON \
      "vlan" "VLAN gateway mode (adds eth1 with VLAN tag + DHCP)" OFF \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    if [[ "${EGRESS_MODE}" == "vlan" ]]; then
      VLAN_TAG="$(whiptail --backtitle "Proxmox VE - ${APP}" \
        --title "VLAN Tag" \
        --inputbox "Enter VLAN tag (1-254) for eth1 (gateway will be 10.0.<VLAN>.1/24):" 10 68 "${VLAN_TAG:-50}" \
        3>&1 1>&2 2>&3)" || die "Cancelled by user."
    fi
  fi

  local summary
  summary="CT ID: ${CTID}\nHostname: ${HN}\nOS: Debian ${var_version}\nResources: ${var_cpu} vCPU, ${var_ram}MB RAM, ${var_disk}GB Disk\nStorage: ${STORAGE} (templates: ${TEMPLATE_STORAGE})\nBridge: ${BRIDGE}\nStatic IP: ${STATIC_IP}\nGateway: ${GATEWAY}\nEgress Mode: ${EGRESS_MODE}"
  if [[ "${EGRESS_MODE}" == "vlan" ]]; then
    summary="${summary}\nVLAN Tag (eth1): ${VLAN_TAG} (10.0.${VLAN_TAG}.1/24)"
  fi

  whiptail --backtitle "Proxmox VE - ${APP}" \
    --title "Confirm Settings" \
    --yesno "${summary}\n\nCreate this container?" 18 68 \
    || die "Cancelled by user."
}

validate_inputs() {
  if [[ -z "${CTID}" ]]; then
    CTID="$(get_next_ctid)"
  fi
  if ! [[ "${CTID}" =~ ^[0-9]+$ ]] || ! (( CTID >= 100 && CTID <= 999999999 )); then
    die "Invalid CT ID: '${CTID}' (must be an integer >= 100)."
  fi
  if pct status "${CTID}" >/dev/null 2>&1 || qm status "${CTID}" >/dev/null 2>&1; then
    die "CT/VM ID ${CTID} already exists. Choose an unused ID."
  fi

  [[ "${HN}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] \
    || die "Invalid hostname: '${HN}'."

  [[ "${var_version}" == "12" || "${var_version}" == "13" ]] \
    || die "Unsupported Debian version '${var_version}'. Supported: 12 (bookworm) or 13 (trixie)."

  if ! [[ "${var_cpu}" =~ ^[0-9]+$ ]] || ! (( var_cpu >= 1 && var_cpu <= 64 )); then
    die "Invalid vCPU count: '${var_cpu}'."
  fi
  if ! [[ "${var_ram}" =~ ^[0-9]+$ ]] || ! (( var_ram >= 256 && var_ram <= 65536 )); then
    die "Invalid RAM (MB): '${var_ram}'."
  fi
  if ! [[ "${var_disk}" =~ ^[0-9]+$ ]] || ! (( var_disk >= 2 && var_disk <= 512 )); then
    die "Invalid disk size (GB): '${var_disk}'."
  fi

  STORAGE="${STORAGE:-$(select_default_storage rootdir)}"
  TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-$(select_default_storage vztmpl)}"
  [[ -n "${STORAGE}" ]] || die "No active rootdir storage pool found. Specify --storage."
  [[ -n "${TEMPLATE_STORAGE}" ]] || die "No active vztmpl storage pool found. Specify --template-storage."

  [[ -d "/sys/class/net/${BRIDGE}" ]] || die "Network bridge '${BRIDGE}' does not exist on host."

  [[ -n "${STATIC_IP}" ]] || die "Static IP is required (e.g., --ip 10.0.0.50/24)."
  if [[ "${STATIC_IP}" != */* ]]; then
    STATIC_IP="${STATIC_IP}/24"
  fi
  is_valid_cidr "${STATIC_IP}" || die "Invalid static IP/CIDR: '${STATIC_IP}'."
  CT_IP="${STATIC_IP%%/*}"

  GATEWAY="${GATEWAY:-$(derive_default_gateway "${STATIC_IP}")}"
  is_valid_ipv4 "${GATEWAY}" || die "Invalid gateway IPv4: '${GATEWAY}'."
  is_valid_ipv4 "${HOST_DNS}" || die "Invalid DNS IPv4: '${HOST_DNS}'."

  case "${EGRESS_MODE}" in
    wireguard)
      var_tags="vpn;network;wireguard"
      ;;
    vlan)
      var_tags="vpn;network;vlan"
      if ! [[ "${VLAN_TAG}" =~ ^[0-9]+$ ]] || ! (( 10#${VLAN_TAG} >= 1 && 10#${VLAN_TAG} <= 254 )); then
        die "In vlan mode, --vlan must be an integer between 1 and 254 (for 10.0.<VLAN>.1/24)."
      fi
      ;;
    *)
      die "Invalid egress mode '${EGRESS_MODE}'. Must be 'wireguard' or 'vlan'."
      ;;
  esac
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

ensure_host_wireguard_module() {
  if [[ "${EGRESS_MODE}" != "wireguard" ]]; then
    return 0
  fi
  if [[ ! -d /sys/module/wireguard ]]; then
    msg_info "Loading wireguard kernel module on Proxmox host..."
    if modprobe wireguard 2>/dev/null; then
      msg_ok "Loaded wireguard kernel module on host."
    else
      msg_warn "Could not load wireguard kernel module on host; ensure it is available for wg-quick@wg0."
    fi
  fi
}

provision_container() {
  local installer_path
  installer_path="$(resolve_install_script)"
  local cleanup_installer="0"
  if [[ "${installer_path}" == /tmp/anyconnect-gw-install.*.sh ]]; then
    cleanup_installer="1"
  fi

  ensure_debian_template
  ensure_host_wireguard_module

  msg_info "Creating unprivileged LXC container ${CTID} (${HN})..."
  local -a pct_args=(
    "${CTID}" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE_FILE}"
    --arch amd64
    --cores "${var_cpu}"
    --hostname "${HN}"
    --memory "${var_ram}"
    --swap 512
    --ostype "${var_os}"
    --rootfs "${STORAGE}:${var_disk}"
    --unprivileged "${var_unprivileged}"
    --features "nesting=1"
    --onboot 1
    --tags "${var_tags}"
    --nameserver "${HOST_DNS}"
    --net0 "name=eth0,bridge=${BRIDGE},ip=${STATIC_IP},gw=${GATEWAY},type=veth"
  )
  if [[ "${EGRESS_MODE}" == "vlan" ]]; then
    pct_args+=(--net1 "name=eth1,bridge=${BRIDGE},tag=${VLAN_TAG},ip=10.0.${VLAN_TAG}.1/24,type=veth")
  fi

  pct create "${pct_args[@]}"
  msg_ok "Created LXC container ${CTID}."

  local lxc_conf="/etc/pve/lxc/${CTID}.conf"
  msg_info "Configuring /dev/net/tun passthrough in ${lxc_conf}..."
  if ! grep -qF "lxc.cgroup2.devices.allow: c 10:200 rwm" "${lxc_conf}"; then
    cat <<'EOF' >>"${lxc_conf}"
lxc.cgroup2.devices.allow: c 10:200 rwm
lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file
EOF
  fi
  msg_ok "Configured /dev/net/tun passthrough."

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

  msg_info "Running guest installer inside container ${CTID}..."
  pct push "${CTID}" "${installer_path}" /tmp/anyconnect-gw-install.sh --perms 0700
  if [[ "${cleanup_installer}" == "1" ]]; then
    rm -f "${installer_path}"
  fi

  pct exec "${CTID}" -- env \
    EGRESS_MODE="${EGRESS_MODE}" \
    VLAN_TAG="${VLAN_TAG}" \
    CT_IP="${CT_IP}" \
    CT_CIDR="${STATIC_IP}" \
    CT_GATEWAY="${GATEWAY}" \
    CT_HOSTNAME="${HN}" \
    CT_PROVISIONER="1" \
    bash /tmp/anyconnect-gw-install.sh

  pct exec "${CTID}" -- rm -f /tmp/anyconnect-gw-install.sh
  msg_ok "Guest installation complete."

  local initial_admin_pass=""
  if pct exec "${CTID}" -- test -f /run/anyconnect-gw/.initial-password; then
    initial_admin_pass="$(pct exec "${CTID}" -- cat /run/anyconnect-gw/.initial-password)"
    pct exec "${CTID}" -- rm -f /run/anyconnect-gw/.initial-password
  fi

  printf "\n"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf " %b %s Deployment Complete\n" "${CM}" "${APP}"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf "  Container ID     : %s (%s, Debian %s, unprivileged)\n" "${CTID}" "${HN}" "${var_version}"
  printf "  Egress Mode      : %s\n" "${EGRESS_MODE}"
  printf "  HTTPS Web UI     : https://%s:8443\n" "${CT_IP}"
  if [[ -n "${initial_admin_pass}" ]]; then
    printf "  Admin Password   : %s  (shown once; change in UI)\n" "${initial_admin_pass}"
  fi
  if [[ "${EGRESS_MODE}" == "wireguard" ]]; then
    printf "  UDM WG Config    : /etc/anyconnect-gw/udm-wireguard.conf (inside CT %s)\n" "${CTID}"
    printf "                     Also downloadable from the HTTPS Web UI.\n"
  else
    printf "  VLAN Interface   : eth1 (VLAN %s) -> 10.0.%s.1/24 (DHCP .100-.200)\n" "${VLAN_TAG}" "${VLAN_TAG}"
  fi
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
}

main() {
  parse_args "$@"

  if [[ "${FORCE_UPDATE}" == "1" ]] || { ! command -v pveversion >/dev/null 2>&1 && [[ -d /etc/anyconnect-gw ]]; }; then
    update_script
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
