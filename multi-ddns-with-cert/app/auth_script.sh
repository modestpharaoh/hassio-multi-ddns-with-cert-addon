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

log_info "DNS-01 auth hook: deploying _acme-challenge TXT record for ${domain} (provider target: ${target_domain})"

if [[ "${target_domain}" == *"duckdns.org" ]]; then
  if [ -z "${DUCKDNS_TOKEN}" ]; then
    log_error "Domain ${domain}: duck_token is not configured; cannot deploy DuckDNS challenge!"
    exit 1
  fi
  deploy_duck_txt_record "${target_domain}" "${DUCKDNS_TOKEN}" "${TXT_VALUE}" "${domain}"
  exit $?

elif [[ "${target_domain}" == *"freemyip.com" ]]; then
  if [ -z "${FREEMYIP_TOKEN}" ]; then
    log_error "Domain ${domain}: freemyip_token is not configured; cannot deploy FreeMyIP challenge!"
    exit 1
  fi
  deploy_freemyip_txt_record "${target_domain}" "${FREEMYIP_TOKEN}" "${TXT_VALUE}" "${domain}"
  exit $?

else
  if [ -z "${DYNU_TOKEN}" ]; then
    log_error "Domain ${domain}: dynu_token is not configured; cannot deploy DynuDNS challenge!"
    exit 1
  fi

  DOMAINID="$(get_dynu_domain_id "${target_domain}" "${DYNU_TOKEN}")"
  if [ $? -eq 0 ] && [ -n "${DOMAINID}" ]; then
    rm_dynu_txt_records "${target_domain}" "${DYNU_TOKEN}" "${DOMAINID}"
    deploy_dynu_txt_record "${target_domain}" "${DYNU_TOKEN}" "${TXT_VALUE}" "${DOMAINID}" "${domain}"
    exit $?
  else
    log_error "Domain ${domain}: Cannot deploy DynuDNS TXT record without a valid domain ID!"
    exit 1
  fi
fi
