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

log_debug "DNS-01 cleanup hook: domain=${domain}, target_domain=${target_domain}"

if [[ "${target_domain}" == *"duckdns.org" ]]; then
  if [ -n "${DUCKDNS_TOKEN}" ]; then
    rm_duck_txt_record "${target_domain}" "${DUCKDNS_TOKEN}"
  fi

elif [[ "${target_domain}" == *"freemyip.com" ]]; then
  if [ -n "${FREEMYIP_TOKEN}" ]; then
    rm_freemyip_txt_record "${target_domain}" "${FREEMYIP_TOKEN}"
  fi

else
  if [ -n "${DYNU_TOKEN}" ]; then
    DOMAINID="$(get_dynu_domain_id "${target_domain}" "${DYNU_TOKEN}")"
    if [ $? -eq 0 ] && [ -n "${DOMAINID}" ]; then
      rm_dynu_txt_records "${target_domain}" "${DYNU_TOKEN}" "${DOMAINID}"
    else
      log_warning "Domain ${domain}: Skipping DynuDNS TXT cleanup (could not resolve domain ID)."
    fi
  fi
fi
