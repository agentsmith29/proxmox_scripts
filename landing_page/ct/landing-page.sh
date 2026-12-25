#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Proxmox VE LXC deployment for Proxmox Dynamic Landing Page (landing-page)

set -euo pipefail

APP="Proxmox-Landing-Page"
var_tags="${var_tags:-dashboard;landing-page}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-2}"
var_os="${var_os:-debian}"
var_version="${var_version:-12}"
var_unprivileged="${var_unprivileged:-1}"

HN="${HN:-landing-page}"
CTID="${CTID:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"
BRIDGE="${BRIDGE:-vmbr0}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
HOST_DNS="${HOST_DNS:-1.1.1.1}"
PVE_HOST="${PVE_HOST:-}"
PVE_PORT="${PVE_PORT:-8006}"
PAGE_TITLE="${PAGE_TITLE:-Proxmox Homelab}"
ENABLE_HOST_PROXY="${ENABLE_HOST_PROXY:-1}"
STRICT_AUDIT_ONLY="${STRICT_AUDIT_ONLY:-0}"
READ_ONLY="${READ_ONLY:-0}"
FORCE_HTTPS="${FORCE_HTTPS:-0}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
INSTALL_SCRIPT="${INSTALL_SCRIPT:-}"
FORCE_UPDATE="${FORCE_UPDATE:-0}"
REMOVE_HOST_PROXY="${REMOVE_HOST_PROXY:-0}"

# Optional pinned remote fallback (must be pinned to a full 40-char commit SHA, never 'main')
PINNED_REPO_URL="${PINNED_REPO_URL:-}"
PINNED_COMMIT_SHA="${PINNED_COMMIT_SHA:-}"

PVE_API_USER="landingpage@pve"
PVE_API_ROLE="LandingPageDiscovery"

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
    ____                                       __                    ___
   / __ \_________  _  ______ ___  ____  _  __/ /   ____ _____  ____/ (_)___  ____ _
  / /_/ / ___/ __ \| |/_/ __ `__ \/ __ \| |/_/ /   / __ `/ __ \/ __  / / __ \/ __ `/
 / ____/ /  / /_/ />  </ / / / / / /_/ />  </ /___/ /_/ / / / / /_/ / / / / / /_/ /
/_/   /_/   \____/_/|_/_/ /_/ /_/\____/_/|_/_____/\__,_/_/ /_/\__,_/_/_/ /_/\__, /
                                                                           /____/
          Dynamic Auto-Discovering Proxmox VE Landing Page & Redirect Hub
EOF
}

msg_info()  { printf " %b %s\n" "${INFO}" "$1"; }
msg_ok()    { printf " %b %s\n" "${CM}" "$1"; }
msg_warn()  { printf " %b %s\n" "${WARN}" "$1" >&2; }
msg_error() { printf " %b %s\n" "${CROSS}" "$1" >&2; }
die()       { msg_error "$1"; exit 1; }

usage() {
  cat <<'EOF'
Usage: landing-page.sh [OPTIONS]

Proxmox VE LXC provisioning script for the Dynamic Proxmox Landing Page.
Creates a lightweight unprivileged Debian 12/13 LXC container with automatic
Proxmox API + port discovery, and optionally exposes it directly on the
Proxmox host's http(s)://<PVE-HOST>/ (ports 80 and 443) via systemd-socket-proxyd.

Options:
  -n, --non-interactive          Run without whiptail prompts (uses flags/defaults)
      --ctid <ID>                Container ID (default: next available Proxmox ID)
      --hostname <NAME>          Container hostname (default: landing-page)
      --storage <POOL>           Storage pool for rootfs (auto-detected if omitted)
      --template-storage <POOL>  Storage pool for LXC templates (auto-detected if omitted)
      --bridge <BRIDGE>          Network bridge (default: vmbr0)
      --ip <IP[/CIDR]>           Static IPv4 on LAN (e.g., 192.168.50.10/24; auto-suggested)
      --gateway <IP>             IPv4 default gateway (default: derived from host/subnet)
      --dns <IP>                 DNS server for container OS (default: 1.1.1.1)
      --pve-host <IP>            Proxmox VE host IP (default: auto-detected from vmbr0)
      --pve-port <PORT>          Proxmox VE API/UI port (default: 8006)
      --page-title <TITLE>       Dashboard title (default: "Proxmox Homelab")
      --no-host-proxy            Do not bind Proxmox host ports 80/443 to this container
      --remove-host-proxy        Remove host port 80/443 socket proxy units and exit
      --strict-audit-only        Grant only Sys.Audit,VM.Audit (skip VM.Monitor for QGA)
      --read-only                Disable UI customization/override edits
      --force-https              Redirect HTTP (80) to HTTPS (443)
      --cpu <CORES>              vCPU cores (default: 1)
      --ram <MB>                 Memory in MB (default: 512)
      --disk <GB>                Root disk size in GB (default: 2)
      --os-version <12|13>       Debian release: 12 (bookworm) or 13 (trixie) (default: 12)
      --install-script <PATH>    Path to install/landing-page-install.sh
      --update                   Run in-container update_script() directly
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
      --pve-host)           [[ $# -ge 2 ]] || die "Missing value for $1"; PVE_HOST="$2"; shift 2 ;;
      --pve-port)           [[ $# -ge 2 ]] || die "Missing value for $1"; PVE_PORT="$2"; shift 2 ;;
      --page-title)         [[ $# -ge 2 ]] || die "Missing value for $1"; PAGE_TITLE="$2"; shift 2 ;;
      --no-host-proxy)      ENABLE_HOST_PROXY="0"; shift ;;
      --remove-host-proxy)  REMOVE_HOST_PROXY="1"; shift ;;
      --strict-audit-only)  STRICT_AUDIT_ONLY="1"; shift ;;
      --read-only)          READ_ONLY="1"; shift ;;
      --force-https)        FORCE_HTTPS="1"; shift ;;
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

# -----------------------------------------------------------------------------
# In-container update routine (preserves /etc/pve-landing/ and discovery cache)
# -----------------------------------------------------------------------------
update_script() {
  header_info
  [[ "$(id -u)" -eq 0 ]] || die "update must be run as root."
  [[ -d /etc/pve-landing ]] || die "No ${APP} installation found (/etc/pve-landing is missing)."

  msg_info "Updating Debian packages (preserving /etc/pve-landing/)..."
  export DEBIAN_FRONTEND=noninteractive
  export LC_ALL=C.UTF-8 LANG=C.UTF-8
  apt-get update -qq
  apt-get upgrade -y -qq
  apt-get autoremove -y -qq
  msg_ok "Debian packages updated."

  if [[ -n "${PINNED_REPO_URL}" ]] && [[ "${PINNED_COMMIT_SHA}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_info "Refreshing application files from pinned commit (${PINNED_COMMIT_SHA:0:12})..."
    local tmp_installer
    tmp_installer="$(mktemp /tmp/landing-page-update.XXXXXX.sh)"
    if curl -fsSL "${PINNED_REPO_URL%/}/${PINNED_COMMIT_SHA}/landing_page/install/landing-page-install.sh" -o "${tmp_installer}"; then
      chmod 0700 "${tmp_installer}"
      UPDATE_APP_ONLY=1 bash "${tmp_installer}"
      rm -f "${tmp_installer}"
      msg_ok "Application files refreshed."
    else
      rm -f "${tmp_installer}"
      msg_warn "Could not download pinned refresh; kept existing /opt/pve-landing/ files."
    fi
  fi

  systemctl daemon-reload
  if systemctl is-enabled --quiet pve-landing.service 2>/dev/null; then
    systemctl restart pve-landing.service
    msg_ok "Restarted pve-landing.service."
  fi
  msg_ok "${APP} update complete."
}

# -----------------------------------------------------------------------------
# Host port 80 / 443 socket proxy removal helper
# -----------------------------------------------------------------------------
remove_host_proxy_units() {
  [[ "$(id -u)" -eq 0 ]] || die "Must be run as root on the Proxmox VE host."
  msg_info "Stopping and removing Proxmox host port 80/443 socket proxy units..."
  local unit
  for unit in \
    pve-landing-http.socket \
    pve-landing-http.service \
    pve-landing-https.socket \
    pve-landing-https.service; do
    systemctl disable --now "${unit}" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${unit}"
  done
  systemctl daemon-reload
  msg_ok "Removed host port 80/443 forwarding units."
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
  gw="$(ip -4 route show default 2>/dev/null | awk '{print $3}' | head -n 1 || true)"
  if is_valid_ipv4 "${gw}"; then
    printf "%s" "${gw}"
  else
    local base_ip="${1%%/*}"
    if is_valid_ipv4 "${base_ip}"; then
      printf "%s.1" "${base_ip%.*}"
    else
      printf "192.168.50.1"
    fi
  fi
}

suggest_unused_ip() {
  local host_ip="$1"
  local prefix="$2"
  local subnet="${host_ip%.*}"
  local used_ips=""
  used_ips="$(grep -hEo 'ip=[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' /etc/pve/lxc/*.conf 2>/dev/null | cut -d= -f2 || true)"

  local oct
  for oct in 10 20 30 40 50 90 95 99 150 200; do
    local candidate="${subnet}.${oct}"
    if [[ "${candidate}" == "${host_ip}" ]]; then
      continue
    fi
    if ! printf "%s\n" "${used_ips}" | grep -qxF "${candidate}"; then
      printf "%s/%s" "${candidate}" "${prefix}"
      return 0
    fi
  done
  printf "%s.10/%s" "${subnet}" "${prefix}"
}

check_pve_host() {
  [[ "$(id -u)" -eq 0 ]] || die "This script must be run as root on the Proxmox VE host."
  command -v pveversion >/dev/null 2>&1 || die "Proxmox VE not detected (pveversion missing)."
  command -v pct >/dev/null 2>&1 || die "pct command not found."
  command -v pvesm >/dev/null 2>&1 || die "pvesm command not found."
  command -v pveam >/dev/null 2>&1 || die "pveam command not found."
  command -v pveum >/dev/null 2>&1 || die "pveum command not found."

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
    "${script_dir}/../install/landing-page-install.sh" \
    "${script_dir}/landing-page-install.sh" \
    "${PWD}/install/landing-page-install.sh"; do
    if [[ -f "${candidate}" ]]; then
      printf "%s" "${candidate}"
      return 0
    fi
  done

  if [[ -n "${PINNED_REPO_URL}" ]] && [[ "${PINNED_COMMIT_SHA}" =~ ^[0-9a-f]{40}$ ]]; then
    local dl_path
    dl_path="$(mktemp /tmp/landing-page-install.XXXXXX.sh)"
    curl -fsSL "${PINNED_REPO_URL%/}/${PINNED_COMMIT_SHA}/landing_page/install/landing-page-install.sh" -o "${dl_path}" \
      || die "Failed to download pinned installer from ${PINNED_REPO_URL}."
    printf "%s" "${dl_path}"
    return 0
  fi

  die "Cannot locate install/landing-page-install.sh. Pass --install-script <path> or keep ct/ and install/ together."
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

  PVE_HOST="${PVE_HOST:-$(detect_host_ip)}"
  local host_prefix
  host_prefix="$(detect_host_prefix)"
  local suggested_ip
  suggested_ip="$(suggest_unused_ip "${PVE_HOST}" "${host_prefix}")"

  whiptail --backtitle "Proxmox VE - ${APP}" \
    --title "${APP} LXC" \
    --yesno "This will create an unprivileged ${APP} LXC container on Proxmox VE (${PVE_HOST}) with automatic container/VM & port discovery.\n\nProceed?" 11 68 \
    || die "Cancelled by user."

  local mode_choice
  mode_choice="$(whiptail --backtitle "Proxmox VE - ${APP}" \
    --title "Settings Mode" \
    --radiolist "Choose provisioning mode:" 13 72 2 \
    "default" "Default Settings (1 vCPU, 512MB RAM, 2GB Disk, Debian 12, host :80/:443)" ON \
    "advanced" "Advanced Settings (customize CT ID, resources, OS, proxy, security)" OFF \
    3>&1 1>&2 2>&3)" || die "Cancelled by user."

  CTID="${CTID:-$(get_next_ctid)}"
  STORAGE="${STORAGE:-$(select_default_storage rootdir)}"
  TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-$(select_default_storage vztmpl)}"

  if [[ "${mode_choice}" == "default" ]]; then
    STORAGE="$(whiptail_select_storage rootdir "Container Root Disk Storage" "${STORAGE}")"
    TEMPLATE_STORAGE="$(whiptail_select_storage vztmpl "LXC Template Storage" "${TEMPLATE_STORAGE}")"

    STATIC_IP="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Container Static IP" \
      --inputbox "Enter static IPv4/CIDR for the Landing Page LXC:" 10 64 "${STATIC_IP:-${suggested_ip}}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    GATEWAY="${GATEWAY:-$(detect_host_gateway "${STATIC_IP}")}"

    if whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Serve Directly at http(s)://${PVE_HOST}/" \
      --yesno "Forward Proxmox host ports 80 & 443 to this container using lightweight systemd-socket-proxyd so you can open http://${PVE_HOST}/ and https://${PVE_HOST}/ directly?" 11 70; then
      ENABLE_HOST_PROXY="1"
    else
      ENABLE_HOST_PROXY="0"
    fi
  else
    CTID="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Container ID" \
      --inputbox "Set Container ID:" 9 58 "${CTID}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    HN="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Hostname" \
      --inputbox "Set Container Hostname:" 9 58 "${HN}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    PAGE_TITLE="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Dashboard Title" \
      --inputbox "Set Landing Page title:" 9 58 "${PAGE_TITLE}" \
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
      --title "Container Static IP" \
      --inputbox "Enter static IPv4/CIDR:" 10 64 "${STATIC_IP:-${suggested_ip}}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    GATEWAY="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Gateway IP" \
      --inputbox "Enter IPv4 Gateway:" 9 58 "${GATEWAY:-$(detect_host_gateway "${STATIC_IP}")}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    HOST_DNS="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "DNS Server" \
      --inputbox "Enter DNS server for container OS:" 9 58 "${HOST_DNS}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    PVE_HOST="$(whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Proxmox VE Host IP" \
      --inputbox "Enter Proxmox VE API/UI IP:" 9 58 "${PVE_HOST}" \
      3>&1 1>&2 2>&3)" || die "Cancelled by user."

    if whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "Host Port Forwarding (80 & 443)" \
      --yesno "Forward http(s)://${PVE_HOST}/ directly to this container via systemd-socket-proxyd?" 10 68; then
      ENABLE_HOST_PROXY="1"
    else
      ENABLE_HOST_PROXY="0"
    fi

    if whiptail --backtitle "Proxmox VE - ${APP}" \
      --title "QEMU Guest Agent IP Discovery" \
      --yesno "Include VM.Monitor in the dedicated discovery role so DHCP VMs with QEMU Guest Agent (e.g., Home Assistant OS) report their live IP automatically?\n\n(Choose No for strict Sys.Audit + VM.Audit only with ARP fallback.)" 12 72; then
      STRICT_AUDIT_ONLY="0"
    else
      STRICT_AUDIT_ONLY="1"
    fi
  fi

  local proxy_label="Enabled (http(s)://${PVE_HOST}/ -> ${STATIC_IP%%/*})"
  [[ "${ENABLE_HOST_PROXY}" == "1" ]] || proxy_label="Disabled (direct http(s)://${STATIC_IP%%/*}/ only)"
  local role_privs="Sys.Audit,VM.Audit,VM.Monitor"
  [[ "${STRICT_AUDIT_ONLY}" != "1" ]] || role_privs="Sys.Audit,VM.Audit"

  local summary
  summary="CT ID: ${CTID}\nHostname: ${HN}\nTitle: ${PAGE_TITLE}\nOS: Debian ${var_version}\nResources: ${var_cpu} vCPU, ${var_ram}MB RAM, ${var_disk}GB Disk\nStorage: ${STORAGE} (templates: ${TEMPLATE_STORAGE})\nBridge: ${BRIDGE}\nStatic IP: ${STATIC_IP} (GW: ${GATEWAY})\nProxmox Host: ${PVE_HOST}:${PVE_PORT}\nAPI Privileges: ${role_privs}\nHost Port 80/443 Proxy: ${proxy_label}"

  whiptail --backtitle "Proxmox VE - ${APP}" \
    --title "Confirm Settings" \
    --yesno "${summary}\n\nCreate this container?" 20 74 \
    || die "Cancelled by user."
}

validate_inputs() {
  PVE_HOST="${PVE_HOST:-$(detect_host_ip)}"
  is_valid_ipv4 "${PVE_HOST}" || die "Invalid Proxmox host IPv4: '${PVE_HOST}'."

  if ! [[ "${PVE_PORT}" =~ ^[0-9]+$ ]] || ! (( PVE_PORT >= 1 && PVE_PORT <= 65535 )); then
    die "Invalid Proxmox port: '${PVE_PORT}'."
  fi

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

  if [[ -z "${STATIC_IP}" ]]; then
    local host_prefix
    host_prefix="$(detect_host_prefix)"
    STATIC_IP="$(suggest_unused_ip "${PVE_HOST}" "${host_prefix}")"
    msg_info "Auto-selected unused static IP: ${STATIC_IP}"
  fi
  if [[ "${STATIC_IP}" != */* ]]; then
    STATIC_IP="${STATIC_IP}/24"
  fi
  is_valid_cidr "${STATIC_IP}" || die "Invalid static IP/CIDR: '${STATIC_IP}'."
  CT_IP="${STATIC_IP%%/*}"
  [[ "${CT_IP}" != "${PVE_HOST}" ]] || die "Container IP (${CT_IP}) cannot be identical to Proxmox host IP (${PVE_HOST})."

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

provision_pve_api_token() {
  local privs="Sys.Audit,VM.Audit,VM.Monitor"
  if [[ "${STRICT_AUDIT_ONLY}" == "1" ]]; then
    privs="Sys.Audit,VM.Audit"
  fi

  msg_info "Configuring least-privilege Proxmox API role '${PVE_API_ROLE}' (${privs})..."
  if pveum role list 2>/dev/null | grep -qw "${PVE_API_ROLE}"; then
    pveum role modify "${PVE_API_ROLE}" --privs "${privs}" >/dev/null
  else
    pveum role add "${PVE_API_ROLE}" --privs "${privs}" >/dev/null
  fi

  if ! pveum user list 2>/dev/null | grep -qw "${PVE_API_USER}"; then
    pveum user add "${PVE_API_USER}" --comment "Auto-discovery user for Proxmox Landing Page" >/dev/null
  fi

  pveum acl modify / --users "${PVE_API_USER}" --roles "${PVE_API_ROLE}" >/dev/null

  local token_name="ct${CTID}"
  PVE_TOKEN_ID="${PVE_API_USER}!${token_name}"

  # Cleanly replace any stale token for this CT ID.
  pveum user token remove "${PVE_API_USER}" "${token_name}" >/dev/null 2>&1 || true

  local token_json
  token_json="$(pveum user token add "${PVE_API_USER}" "${token_name}" \
    --privsep 0 \
    --comment "Landing Page CT ${CTID} (${HN})" \
    --output-format json)"

  PVE_TOKEN_SECRET="$(printf "%s" "${token_json}" | perl -MJSON -0777 -ne 'my $d = decode_json($_); print $d->{value} // ""')"
  [[ -n "${PVE_TOKEN_SECRET}" ]] || die "Failed to parse generated Proxmox API token secret."
  msg_ok "Provisioned read-only Proxmox API token: ${PVE_TOKEN_ID}"
}

check_host_port_free() {
  local port="$1"
  local unit_name="$2"
  if ss -tlnH "sport = :${port}" 2>/dev/null | grep -q LISTEN; then
    if systemctl is-active --quiet "${unit_name}" 2>/dev/null; then
      return 0
    fi
    return 1
  fi
  return 0
}

configure_host_socket_proxy() {
  if [[ "${ENABLE_HOST_PROXY}" != "1" ]]; then
    msg_info "Skipping Proxmox host port 80/443 forwarding (--no-host-proxy)."
    return 0
  fi

  local proxyd_bin=""
  if [[ -x /usr/lib/systemd/systemd-socket-proxyd ]]; then
    proxyd_bin="/usr/lib/systemd/systemd-socket-proxyd"
  elif [[ -x /lib/systemd/systemd-socket-proxyd ]]; then
    proxyd_bin="/lib/systemd/systemd-socket-proxyd"
  else
    msg_warn "systemd-socket-proxyd not found on host; skipping port 80/443 forwarding."
    ENABLE_HOST_PROXY="0"
    return 0
  fi

  if ! check_host_port_free 80 pve-landing-http.socket || ! check_host_port_free 443 pve-landing-https.socket; then
    msg_warn "Port 80 or 443 is already bound by another service on ${PVE_HOST}; skipping host proxy setup."
    msg_warn "Landing page remains directly reachable at http://${CT_IP}/ and https://${CT_IP}/."
    ENABLE_HOST_PROXY="0"
    return 0
  fi

  msg_info "Configuring systemd-socket-proxyd on ${PVE_HOST}:80,443 -> ${CT_IP}:80,443..."

  local ipv6_http=""
  local ipv6_https=""
  if [[ -f /proc/net/if_inet6 ]]; then
    ipv6_http=$'ListenStream=[::]:80\nBindIPv6Only=ipv6-only'
    ipv6_https=$'ListenStream=[::]:443\nBindIPv6Only=ipv6-only'
  fi

  cat <<EOF >/etc/systemd/system/pve-landing-http.socket
[Unit]
Description=Proxmox Landing Page HTTP Socket (80 -> CT ${CTID} ${CT_IP}:80)

[Socket]
ListenStream=0.0.0.0:80
${ipv6_http}
FreeBind=yes
NoDelay=yes

[Install]
WantedBy=sockets.target
EOF

  cat <<EOF >/etc/systemd/system/pve-landing-http.service
[Unit]
Description=Proxmox Landing Page HTTP Proxy (80 -> ${CT_IP}:80)
Requires=pve-landing-http.socket
After=network-online.target pve-landing-http.socket

[Service]
ExecStart=${proxyd_bin} --exit-idle-time=5m ${CT_IP}:80
PrivateTmp=yes
EOF

  cat <<EOF >/etc/systemd/system/pve-landing-https.socket
[Unit]
Description=Proxmox Landing Page HTTPS Socket (443 -> CT ${CTID} ${CT_IP}:443)

[Socket]
ListenStream=0.0.0.0:443
${ipv6_https}
FreeBind=yes
NoDelay=yes

[Install]
WantedBy=sockets.target
EOF

  cat <<EOF >/etc/systemd/system/pve-landing-https.service
[Unit]
Description=Proxmox Landing Page HTTPS Proxy (443 -> ${CT_IP}:443)
Requires=pve-landing-https.socket
After=network-online.target pve-landing-https.socket

[Service]
ExecStart=${proxyd_bin} --exit-idle-time=5m ${CT_IP}:443
PrivateTmp=yes
EOF

  systemctl daemon-reload
  systemctl restart pve-landing-http.socket pve-landing-https.socket
  systemctl enable pve-landing-http.socket pve-landing-https.socket >/dev/null
  # Restart active proxy daemons if updating an older container IP target.
  systemctl stop pve-landing-http.service pve-landing-https.service >/dev/null 2>&1 || true

  if curl -fsS --max-time 3 "http://${PVE_HOST}/healthz" >/dev/null 2>&1 \
    && curl -fsSk --max-time 3 "https://${PVE_HOST}/healthz" >/dev/null 2>&1; then
    msg_ok "Verified http://${PVE_HOST}/ and https://${PVE_HOST}/ forwarding to CT ${CTID} (${CT_IP})."
  else
    msg_warn "Host socket proxies enabled, but health check via ${PVE_HOST} did not immediately respond."
  fi
}

provision_container() {
  local installer_path
  installer_path="$(resolve_install_script)"
  local cleanup_installer="0"
  if [[ "${installer_path}" == /tmp/landing-page-install.*.sh ]]; then
    cleanup_installer="1"
  fi

  local pve_hostname
  pve_hostname="$(hostname -s 2>/dev/null || hostname)"

  ensure_debian_template
  provision_pve_api_token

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
  ct_notes="<div align='center'><h2>Proxmox Dynamic Landing Page</h2><p>Host URL: <a href='http://${PVE_HOST}/'>http://${PVE_HOST}/</a> | <a href='https://${PVE_HOST}/'>https://${PVE_HOST}/</a></p><p>Direct LXC: <a href='http://${CT_IP}/'>http://${CT_IP}/</a></p></div>"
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

  # Push API token credentials via a 0600 file rather than command-line env args.
  local tmp_pve_env
  tmp_pve_env="$(mktemp /tmp/pve-landing-cred.XXXXXX.env)"
  chmod 0600 "${tmp_pve_env}"
  cat <<EOF >"${tmp_pve_env}"
PVE_HOST="${PVE_HOST}"
PVE_PORT="${PVE_PORT}"
PVE_TOKEN_ID="${PVE_TOKEN_ID}"
PVE_TOKEN_SECRET="${PVE_TOKEN_SECRET}"
SELF_CTID="${CTID}"
SELF_IP="${CT_IP}"
EOF

  msg_info "Running guest installer inside container ${CTID}..."
  pct push "${CTID}" "${tmp_pve_env}" /tmp/pve-landing-cred.env --perms 0600
  rm -f "${tmp_pve_env}"

  pct push "${CTID}" "${installer_path}" /tmp/landing-page-install.sh --perms 0700
  if [[ "${cleanup_installer}" == "1" ]]; then
    rm -f "${installer_path}"
  fi

  pct exec "${CTID}" -- env \
    CT_IP="${CT_IP}" \
    CT_CIDR="${STATIC_IP}" \
    CT_GATEWAY="${GATEWAY}" \
    CT_HOSTNAME="${HN}" \
    SELF_CTID="${CTID}" \
    PVE_HOST="${PVE_HOST}" \
    PVE_PORT="${PVE_PORT}" \
    PVE_HOSTNAME="${pve_hostname}" \
    PAGE_TITLE="${PAGE_TITLE}" \
    READ_ONLY="${READ_ONLY}" \
    FORCE_HTTPS="${FORCE_HTTPS}" \
    PVE_ENV_FILE="/tmp/pve-landing-cred.env" \
    CT_PROVISIONER="1" \
    bash /tmp/landing-page-install.sh

  pct exec "${CTID}" -- rm -f /tmp/landing-page-install.sh /tmp/pve-landing-cred.env
  msg_ok "Guest installation complete."

  configure_host_socket_proxy

  printf "\n"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf " %b %s Deployment Complete\n" "${CM}" "${APP}"
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
  printf "  Container ID     : %s (%s, Debian %s, unprivileged)\n" "${CTID}" "${HN}" "${var_version}"
  printf "  Container IP     : %s\n" "${CT_IP}"
  if [[ "${ENABLE_HOST_PROXY}" == "1" ]]; then
    printf "  Landing Page URL : http://%s/  (and https://%s/)\n" "${PVE_HOST}" "${PVE_HOST}"
    printf "  Quick Redirects  : http://%s/<service>  or  http://%s/go/<service>\n" "${PVE_HOST}" "${PVE_HOST}"
  fi
  printf "  Direct LXC URL   : http://%s/  (and https://%s/)\n" "${CT_IP}" "${CT_IP}"
  printf "  PVE API Token    : %s (role: %s)\n" "${PVE_TOKEN_ID}" "${PVE_API_ROLE}"
  printf "  In-Container Upd : pct exec %s -- update\n" "${CTID}"
  if [[ "${ENABLE_HOST_PROXY}" == "1" ]]; then
    printf "  Remove Host Proxy: bash landing-page.sh --remove-host-proxy\n"
  fi
  printf "%b====================================================================%b\n" "${GN}" "${CL}"
}

main() {
  parse_args "$@"

  if [[ "${REMOVE_HOST_PROXY}" == "1" ]]; then
    header_info
    remove_host_proxy_units
    exit 0
  fi

  if [[ "${FORCE_UPDATE}" == "1" ]] || { ! command -v pveversion >/dev/null 2>&1 && [[ -d /etc/pve-landing ]]; }; then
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
