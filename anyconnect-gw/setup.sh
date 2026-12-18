#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Single-command Proxmox VE setup entry point for anyconnect-gw

set -euo pipefail

REPO_OWNER="${REPO_OWNER:-agentsmith29}"
REPO_NAME="${REPO_NAME:-proxmox_scripts}"
SUBDIR="anyconnect-gw"
CT_REL="ct/anyconnect-gw.sh"
INSTALL_REL="install/anyconnect-gw-install.sh"
PINNED_SHA="604828ed0060e0f471f7d9d34a43db4a51c022e1"
RAW_BASE_URL="${RAW_BASE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}}"
REF_OVERRIDE="${REF_OVERRIDE:-}"

BL="\033[36m"
GN="\033[1;92m"
RD="\033[01;31m"
CL="\033[m"

msg_info()  { printf " %bℹ%b %s\n" "${BL}" "${CL}" "$1"; }
msg_ok()    { printf " %b✓%b %s\n" "${GN}" "${CL}" "$1"; }
msg_error() { printf " %b✗%b %s\n" "${RD}" "${CL}" "$1" >&2; }
die()       { msg_error "$1"; exit 1; }

TMP_DIR=""
cleanup() {
  if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

main() {
  local -a forward_args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ref)
        [[ $# -ge 2 ]] || die "Missing value for --ref"
        REF_OVERRIDE="$2"
        shift 2
        ;;
      *)
        forward_args+=("$1")
        shift
        ;;
    esac
  done

  local script_dir=""
  if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  fi

  local ct_path=""
  local inst_path=""

  if [[ -z "${REF_OVERRIDE}" && -n "${script_dir}" && -f "${script_dir}/${CT_REL}" && -f "${script_dir}/${INSTALL_REL}" ]]; then
    ct_path="${script_dir}/${CT_REL}"
    inst_path="${script_dir}/${INSTALL_REL}"
  else
    command -v curl >/dev/null 2>&1 || die "curl is required to fetch ${SUBDIR} scripts."
    local ref="${REF_OVERRIDE:-${PINNED_SHA}}"
    TMP_DIR="$(mktemp -d /tmp/anyconnect-gw-setup.XXXXXX)"
    ct_path="${TMP_DIR}/$(basename "${CT_REL}")"
    inst_path="${TMP_DIR}/$(basename "${INSTALL_REL}")"

    local ct_url="${RAW_BASE_URL}/${ref}/${SUBDIR}/${CT_REL}"
    local inst_url="${RAW_BASE_URL}/${ref}/${SUBDIR}/${INSTALL_REL}"

    msg_info "Fetching ${SUBDIR} @ ${ref:0:12}..."
    curl -fsSL "${ct_url}" -o "${ct_path}" || die "Failed to download ${ct_url}"
    curl -fsSL "${inst_url}" -o "${inst_path}" || die "Failed to download ${inst_url}"

    bash -n "${ct_path}" || die "Syntax check failed for downloaded ${CT_REL}."
    bash -n "${inst_path}" || die "Syntax check failed for downloaded ${INSTALL_REL}."
    chmod 0700 "${ct_path}" "${inst_path}"
    msg_ok "Verified ${SUBDIR} scripts (${ref:0:12})."
  fi

  local -a child_args=("--install-script" "${inst_path}")
  if [[ "${#forward_args[@]}" -gt 0 ]]; then
    child_args+=("${forward_args[@]}")
  fi

  if [[ -t 0 ]]; then
    bash "${ct_path}" "${child_args[@]}"
  elif [[ -r /dev/tty ]]; then
    bash "${ct_path}" "${child_args[@]}" </dev/tty
  else
    bash "${ct_path}" "${child_args[@]}"
  fi
}

main "$@"
