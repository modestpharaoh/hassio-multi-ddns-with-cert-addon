#!/usr/bin/env bash
# shellcheck shell=bash

set -u
exec 3>&1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/api_lib.sh
source "${SCRIPT_DIR%/}/api_lib.sh"

set +e

DUCKDNS_TOKEN="${Duck_Token:-}"
DYNU_TOKEN="${Dynu_Token:-}"
FREEMYIP_TOKEN="${Freemyip_Token:-}"

# Strip leading wildcard prefix defensively (Certbot already omits "*." in CERTBOT_DOMAIN)
raw_certbot_domain="${CERTBOT_DOMAIN:-}"
domain="${raw_certbot_domain#\*.}"
target_domain="$(resolve_alias_target "${domain}")"
TXT_VALUE="${CERTBOT_VALIDATION:-}"
remaining="${CERTBOT_REMAINING_CHALLENGES:-0}"
if ! [[ "${remaining}" =~ ^[0-9]+$ ]]; then
  remaining=0
fi

QUEUE_DIR="${IPC_DIR:-/run/addon}"
AUTH_CHALLENGE_QUEUE="${AUTH_CHALLENGE_QUEUE:-${QUEUE_DIR}/auth_challenges.queue}"
export AUTH_DEFER_VERIFY="true"

# Flush and verify any queued healthy challenges when this is the final hook in the order
function flush_and_verify_queued_batch() {
  local -a batch_entries=()
  local line
  if [ -f "${AUTH_CHALLENGE_QUEUE}" ] && [ ! -L "${AUTH_CHALLENGE_QUEUE}" ]; then
    while IFS= read -r line; do
      [ -n "${line}" ] && batch_entries+=("${line}")
    done < "${AUTH_CHALLENGE_QUEUE}"
    rm -f "${AUTH_CHALLENGE_QUEUE}"
  fi
  if [ "${#batch_entries[@]}" -gt 0 ]; then
    verify_challenges_batch "${batch_entries[@]}"
    return $?
  fi
  return 0
}

log_info "DNS-01 auth hook: deploying _acme-challenge TXT record for ${domain} (provider target: ${target_domain}, remaining: ${remaining})"

deploy_rc=0
if [[ "${target_domain}" == *"duckdns.org" ]]; then
  if [ -z "${DUCKDNS_TOKEN}" ]; then
    log_error "Domain ${domain}: duck_token is not configured; cannot deploy DuckDNS challenge!"
    deploy_rc=1
  else
    deploy_duck_txt_record "${target_domain}" "${DUCKDNS_TOKEN}" "${TXT_VALUE}" "${domain}"
    deploy_rc=$?
  fi

elif [[ "${target_domain}" == *"freemyip.com" ]]; then
  if [ -z "${FREEMYIP_TOKEN}" ]; then
    log_error "Domain ${domain}: freemyip_token is not configured; cannot deploy FreeMyIP challenge!"
    deploy_rc=1
  else
    deploy_freemyip_txt_record "${target_domain}" "${FREEMYIP_TOKEN}" "${TXT_VALUE}" "${domain}"
    deploy_rc=$?
  fi

else
  if [ -z "${DYNU_TOKEN}" ]; then
    log_error "Domain ${domain}: dynu_token is not configured; cannot deploy DynuDNS challenge!"
    deploy_rc=1
  else
    DOMAINID="$(get_dynu_domain_id "${target_domain}" "${DYNU_TOKEN}")"
    if [ $? -eq 0 ] && [ -n "${DOMAINID}" ]; then
      rm_dynu_txt_records "${target_domain}" "${DYNU_TOKEN}" "${DOMAINID}"
      deploy_dynu_txt_record "${target_domain}" "${DYNU_TOKEN}" "${TXT_VALUE}" "${DOMAINID}" "${domain}"
      deploy_rc=$?
    else
      log_error "Domain ${domain}: Cannot deploy DynuDNS TXT record without a valid domain ID!"
      deploy_rc=1
    fi
  fi
fi

# If deployment failed on the final challenge, still verify earlier healthy challenges in the batch
# so Let's Encrypt caches their authorizations!
if [ "${deploy_rc}" -ne 0 ]; then
  if [ "${remaining}" -eq 0 ]; then
    flush_and_verify_queued_batch || true
  fi
  exit "${deploy_rc}"
fi

# Append to symlink-safe 0600 queue file
umask 077
mkdir -p "$(dirname "${AUTH_CHALLENGE_QUEUE}")" 2>/dev/null || true
chmod 700 "$(dirname "${AUTH_CHALLENGE_QUEUE}")" 2>/dev/null || true
if [ -L "${AUTH_CHALLENGE_QUEUE}" ]; then
  rm -f "${AUTH_CHALLENGE_QUEUE}"
fi
printf '%s|%s|%s\n' "${domain}" "${target_domain}" "${TXT_VALUE}" >> "${AUTH_CHALLENGE_QUEUE}"
chmod 600 "${AUTH_CHALLENGE_QUEUE}" 2>/dev/null || true

if [ "${remaining}" -gt 0 ]; then
  log_info "Domain ${domain}: TXT deployed; deferring authoritative DNS verification (${remaining} challenge(s) remaining in this order)."
  exit 0
fi

flush_and_verify_queued_batch
exit $?
