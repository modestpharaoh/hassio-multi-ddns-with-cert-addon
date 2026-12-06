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

# Prevent path traversal outside CERT_DIR (e.g. "../" or absolute paths in filenames)
for fname in "${CERTFILE}" "${KEYFILE}"; do
  if [[ -z "${fname}" || "${fname}" == /* || "${fname}" == *".."* || "${fname}" == *"/"* ]]; then
    log_error "Deploy hook rejected unsafe certificate/key filename: '${fname}'"
    exit 1
  fi
done

SRC_CERT="${LINEAGE}/fullchain.pem"
SRC_KEY="${LINEAGE}/privkey.pem"
DEST_CERT="${CERT_DIR}/${CERTFILE}"
DEST_KEY="${CERT_DIR}/${KEYFILE}"

if [ ! -f "${SRC_CERT}" ] || [ ! -f "${SRC_KEY}" ]; then
  log_error "Deploy hook failed: expected certificate files not found in ${LINEAGE}"
  exit 1
fi

log_info "Deploying new certificates from ${LINEAGE} to ${CERT_DIR}..."

umask 077

# Back up existing live certificates safely without removing them first
if [ -f "${DEST_CERT}" ] && [ ! -L "${DEST_CERT}.bak" ]; then
  cp -f "${DEST_CERT}" "${DEST_CERT}.bak"
  chmod 644 "${DEST_CERT}.bak" 2>/dev/null || true
fi
if [ -f "${DEST_KEY}" ] && [ ! -L "${DEST_KEY}.bak" ]; then
  cp -f "${DEST_KEY}" "${DEST_KEY}.bak"
  chmod 600 "${DEST_KEY}.bak" 2>/dev/null || true
fi

# Copy dereferenced files to PID-scoped temporary paths with strict permissions, then move atomically
TMP_CERT="${DEST_CERT}.tmp.$$"
TMP_KEY="${DEST_KEY}.tmp.$$"
rm -f "${TMP_CERT}" "${TMP_KEY}"

cp -fL "${SRC_CERT}" "${TMP_CERT}"
chmod 644 "${TMP_CERT}"
cp -fL "${SRC_KEY}" "${TMP_KEY}"
chmod 600 "${TMP_KEY}"

mv -f "${TMP_CERT}" "${DEST_CERT}"
mv -f "${TMP_KEY}" "${DEST_KEY}"

log_info "Successfully deployed ${CERTFILE} and ${KEYFILE} to ${CERT_DIR}!"
