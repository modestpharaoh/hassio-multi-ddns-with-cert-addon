#!/usr/bin/env bash
# shellcheck shell=bash

set -euo pipefail
exec 3>&1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/api_lib.sh
source "${SCRIPT_DIR%/}/api_lib.sh"

CERT_DIR="${CERT_DIR:-/ssl}"
CERTFILE="${CERTFILE:-fullchain.pem}"
KEYFILE="${KEYFILE:-privkey.pem}"
LINEAGE="${RENEWED_LINEAGE:-${LE_DIR:-/data/letsencrypt}/live/${CERT_NAME:-hass-cert}}"

SRC_CERT="${LINEAGE}/fullchain.pem"
SRC_KEY="${LINEAGE}/privkey.pem"
DEST_CERT="${CERT_DIR}/${CERTFILE}"
DEST_KEY="${CERT_DIR}/${KEYFILE}"

if [ ! -f "${SRC_CERT}" ] || [ ! -f "${SRC_KEY}" ]; then
  log_error "Deploy hook failed: expected certificate files not found in ${LINEAGE}"
  exit 1
fi

log_info "Deploying new certificates from ${LINEAGE} to ${CERT_DIR}..."

# Back up existing live certificates safely without removing them first
if [ -f "${DEST_CERT}" ]; then
  cp -f "${DEST_CERT}" "${DEST_CERT}.bak"
fi
if [ -f "${DEST_KEY}" ]; then
  cp -f "${DEST_KEY}" "${DEST_KEY}.bak"
fi

# Copy dereferenced files to temporary paths, then move atomically into place
cp -fL "${SRC_CERT}" "${DEST_CERT}.tmp"
cp -fL "${SRC_KEY}" "${DEST_KEY}.tmp"
mv -f "${DEST_CERT}.tmp" "${DEST_CERT}"
mv -f "${DEST_KEY}.tmp" "${DEST_KEY}"

log_info "Successfully deployed ${CERTFILE} and ${KEYFILE} to ${CERT_DIR}!"
