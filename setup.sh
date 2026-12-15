#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Unified single-command Proxmox VE LXC deployment launcher for proxmox_scripts

set -euo pipefail

REPO_OWNER="${REPO_OWNER:-agentsmith29}"
REPO_NAME="${REPO_NAME:-proxmox_scripts}"
RAW_BASE_URL="${RAW_BASE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}}"
REF_OVERRIDE="${REF_OVERRIDE:-}"

# Project catalog:
# "id|display_name|short_description|subdir|ct_script|install_script|pinned_commit_sha"
PROJECTS=(
  "anyconnect-gw|Cisco AnyConnect VPN Gateway|OpenConnect + 12h TOTP + nftables kill switch + WireGuard/VLAN + Web UI|anyconnect-gw|ct/anyconnect-gw.sh|install/anyconnect-gw-install.sh|4b77fda5dcd1fcc73b3e88a234d72511b85dc639"
)

BL="\033[36m"
GN="\033[1;92m"
RD="\033[01;31m"
CL="\033[m"

msg_info()  { printf " %bℹ%b %s\n" "${BL}" "${CL}" "$1"; }
msg_ok()    { printf " %b✓%b %s\n" "${GN}" "${CL}" "$1"; }
msg_error() { printf " %b✗%b %s\n" "${RD}" "${CL}" "$1" >&2; }
die()       { msg_error "$1"; exit 1; }

header_info() {
  cat <<'EOF'
    ____                                       _____           _       __
   / __ \_________  _  ______ ___  ____  _  __/ ___/__________(_)___  / /______
  / /_/ / ___/ __ \| |/_/ __ `__ \/ __ \| |/_/\__ \/ ___/ ___/ / __ \/ __/ ___/
 / ____/ /  / /_/ />  </ / / / / / /_/ />  < ___/ / /__/ /  / / /_/ / /_(__  )
/_/   /_/   \____/_/|_/_/ /_/ /_/\____/_/|_|/____/\___/_/  /_/ .___/\__/____/
                                                            /_/
              Single-Command Proxmox VE LXC Deployment Launcher
EOF
}

usage() {
  cat <<'EOF'
Usage: setup.sh [LAUNCHER_OPTIONS] [PROJECT_ID [PROJECT_ARGS...]]

Run interactively on a Proxmox VE host to pick a project from a menu, or pass
a PROJECT_ID directly (all trailing arguments are forwarded to that project's
provisioning script).

Quick Start (Proxmox VE Host Shell):
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/setup.sh)"

Direct Project Invocation:
  curl -fsSL https://raw.githubusercontent.com/agentsmith29/proxmox_scripts/main/setup.sh | bash -s -- anyconnect-gw [OPTIONS]

Launcher Options:
  -l, --list          List available projects and exit
      --ref <REF>     Override pinned commit SHA (for testing a branch or commit)
  -h, --help          Show this help message
EOF
}

list_projects() {
  printf "Available projects:\n"
  local entry id name desc subdir ct_rel inst_rel sha
  for entry in "${PROJECTS[@]}"; do
    IFS='|' read -r id name desc subdir ct_rel inst_rel sha <<<"${entry}"
    printf "  %-18s %s (pinned: %s)\n" "${id}" "${name}" "${sha:0:12}"
    printf "  %-18s %s\n" "" "${desc}"
  done
}

find_project() {
  local target="$1"
  local entry id
  for entry in "${PROJECTS[@]}"; do
    IFS='|' read -r id _ <<<"${entry}"
    if [[ "${id}" == "${target}" ]]; then
      printf "%s" "${entry}"
      return 0
    fi
  done
  return 1
}

select_project_interactive() {
  command -v whiptail >/dev/null 2>&1 \
    || die "whiptail not found. Pass a PROJECT_ID directly (see --list)."

  local -a menu_items=()
  local entry id name desc
  for entry in "${PROJECTS[@]}"; do
    IFS='|' read -r id name desc _ <<<"${entry}"
    menu_items+=("${id}" "${name} — ${desc}")
  done

  local chosen=""
  if [[ -t 0 ]]; then
    chosen="$(whiptail --backtitle "Proxmox VE — ${REPO_NAME}" \
      --title "Select Proxmox LXC Project" \
      --menu "Choose a project to deploy:" 16 78 6 \
      "${menu_items[@]}" 3>&1 1>&2 2>&3)" || die "Cancelled by user."
  elif [[ -r /dev/tty ]]; then
    chosen="$(whiptail --backtitle "Proxmox VE — ${REPO_NAME}" \
      --title "Select Proxmox LXC Project" \
      --menu "Choose a project to deploy:" 16 78 6 \
      "${menu_items[@]}" 3>&1 1>&2 2>&3 </dev/tty)" || die "Cancelled by user."
  else
    die "No interactive TTY available. Pass a PROJECT_ID directly (e.g., setup.sh anyconnect-gw --non-interactive ...)."
  fi
  printf "%s" "${chosen}"
}

TMP_DIR=""
cleanup() {
  if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

run_project() {
  local project_entry="$1"
  shift
  local id name desc subdir ct_rel inst_rel sha
  IFS='|' read -r id name desc subdir ct_rel inst_rel sha <<<"${project_entry}"

  local script_dir=""
  if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  fi

  local ct_path=""
  local inst_path=""

  if [[ -z "${REF_OVERRIDE}" && -n "${script_dir}" && -f "${script_dir}/${subdir}/${ct_rel}" && -f "${script_dir}/${subdir}/${inst_rel}" ]]; then
    ct_path="${script_dir}/${subdir}/${ct_rel}"
    inst_path="${script_dir}/${subdir}/${inst_rel}"
    msg_info "Launching local ${name} (${id})..."
  else
    command -v curl >/dev/null 2>&1 || die "curl is required to fetch scripts from GitHub."
    local ref="${REF_OVERRIDE:-${sha}}"
    TMP_DIR="$(mktemp -d /tmp/proxmox-scripts.XXXXXX)"
    ct_path="${TMP_DIR}/$(basename "${ct_rel}")"
    inst_path="${TMP_DIR}/$(basename "${inst_rel}")"

    local ct_url="${RAW_BASE_URL}/${ref}/${subdir}/${ct_rel}"
    local inst_url="${RAW_BASE_URL}/${ref}/${subdir}/${inst_rel}"

    msg_info "Fetching ${name} (${id}) @ ${ref:0:12}..."
    curl -fsSL "${ct_url}" -o "${ct_path}" || die "Failed to download ${ct_url}"
    curl -fsSL "${inst_url}" -o "${inst_path}" || die "Failed to download ${inst_url}"

    bash -n "${ct_path}" || die "Syntax check failed for downloaded ${ct_rel}."
    bash -n "${inst_path}" || die "Syntax check failed for downloaded ${inst_rel}."
    chmod 0700 "${ct_path}" "${inst_path}"
    msg_ok "Verified scripts for ${id} (${ref:0:12})."
  fi

  local -a child_args=("--install-script" "${inst_path}" "$@")
  if [[ -t 0 ]]; then
    bash "${ct_path}" "${child_args[@]}"
  elif [[ -r /dev/tty ]]; then
    bash "${ct_path}" "${child_args[@]}" </dev/tty
  else
    bash "${ct_path}" "${child_args[@]}"
  fi
}

main() {
  local selected_id=""
  local -a forward_args=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -l|--list)
        list_projects
        exit 0
        ;;
      --ref)
        [[ $# -ge 2 ]] || die "Missing value for $1"
        REF_OVERRIDE="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --)
        shift
        if [[ -z "${selected_id}" && $# -gt 0 ]]; then
          selected_id="$1"
          shift
        fi
        forward_args+=("$@")
        break
        ;;
      -*)
        die "Unknown launcher option: $1 (pass PROJECT_ID first to forward project flags, or use --help)"
        ;;
      *)
        selected_id="$1"
        shift
        forward_args+=("$@")
        break
        ;;
    esac
  done

  header_info

  if [[ -z "${selected_id}" ]]; then
    selected_id="$(select_project_interactive)"
  fi

  local project_entry
  project_entry="$(find_project "${selected_id}")" \
    || die "Unknown project '${selected_id}'. Run with --list to see available projects."

  run_project "${project_entry}" "${forward_args[@]}"
}

main "$@"
