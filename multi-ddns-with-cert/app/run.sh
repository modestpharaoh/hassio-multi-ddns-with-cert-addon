#!/usr/bin/with-contenv bashio
# shellcheck shell=bash

# Logs should include the date/time.
export __BASHIO_LOG_TIMESTAMP="%y-%m-%d %T"

# Ensure bashio's internal numeric LOG_LEVEL env var is never polluted by a string value
unset LOG_LEVEL

ADDON_LOG_LEVEL="info"
if bashio::config.has_value 'log_level'; then
  ADDON_LOG_LEVEL="$(bashio::config 'log_level')"
  bashio::log.level "${ADDON_LOG_LEVEL}"
fi
export ADDON_LOG_LEVEL

bashio::log.info "Starting Multi-DDNS-with-cert v3.0.0..."

# shellcheck source=/api_lib.sh
source /api_lib.sh

set +e

# Persistent Let's Encrypt directory (survives container restarts/upgrades)
LE_DIR="/data/letsencrypt"
LE_WORK_DIR="${LE_DIR}/work"
LE_LOGS_DIR="${LE_DIR}/logs"
CERT_DIR="/ssl"

# Renewal intervals (seconds)
RENEW_CHECK_INTERVAL=43200    # 12 hours when healthy
RENEW_RETRY_INTERVAL=10800    # 3 hours after a failure
WILDCARD_EXPAND_DELAY=120     # 2 minutes for DNS TTL expiry before wildcard challenge

LE_UPDATE=0
LE_UPDATE_SUCCESS=false

# Read configuration safely
if bashio::config.has_value 'ipv4'; then IPV4="$(bashio::config 'ipv4')"; else IPV4="https://ipv4.text.wtfismyip.com"; fi
if bashio::config.has_value 'ipv6'; then IPV6="$(bashio::config 'ipv6')"; else IPV6="https://ipv6.text.wtfismyip.com"; fi
IPV4_FALLBACK="https://ifconfig.co/ip"
IPV6_FALLBACK="https://ifconfig.co/ip6"

DYNU_TOKEN=""
if bashio::config.has_value 'dynu_token'; then DYNU_TOKEN="$(bashio::config 'dynu_token')"; fi

FREEMYIP_TOKEN=""
if bashio::config.has_value 'freemyip_token'; then FREEMYIP_TOKEN="$(bashio::config 'freemyip_token')"; fi

DUCK_TOKEN=""
if bashio::config.has_value 'duck_token'; then DUCK_TOKEN="$(bashio::config 'duck_token')"; fi

WAIT_TIME="$(bashio::config 'seconds')"
WILDCARD="$(bashio::config 'wildcard_alias')"
CERTFILE="$(bashio::config 'lets_encrypt.certfile')"
KEYFILE="$(bashio::config 'lets_encrypt.keyfile')"

STAGING=false
if bashio::config.true 'lets_encrypt.staging'; then
  STAGING=true
fi

LE_EMAIL=""
if bashio::config.has_value 'lets_encrypt.email'; then
  LE_EMAIL="$(bashio::config 'lets_encrypt.email')"
fi

CERT_NAME="hass-cert"
if [ "${STAGING}" = true ]; then
  CERT_NAME="hass-cert-staging"
fi

# Export values needed by Certbot hook scripts
export Dynu_Token="${DYNU_TOKEN}"
export Freemyip_Token="${FREEMYIP_TOKEN}"
export Duck_Token="${DUCK_TOKEN}"
export LE_DIR CERT_DIR CERTFILE KEYFILE CERT_NAME

bashio::log.debug "Dynu Token: $([ -n "${Dynu_Token}" ] && echo "configured" || echo "not configured")"
bashio::log.debug "FreeMyIP Token: $([ -n "${Freemyip_Token}" ] && echo "configured" || echo "not configured")"
bashio::log.debug "DuckDNS Token: $([ -n "${Duck_Token}" ] && echo "configured" || echo "not configured")"

prv_ipv4=""
prv_ipv6=""
ipv4=""
ipv6=""
cert_domains_array=()
domains_array=()
main_domains_array=()
domain_args=()
main_domain_args=()
raw_domains=()
is_staging=0
expiry_epoch=0
one_month=0
domains_in_cert_match=false

# Restore missing live certificate files from .bak if a previous crash left them incomplete
function recover_missing_certs_from_backup() {
  local cert_path="${CERT_DIR}/${CERTFILE}"
  local key_path="${CERT_DIR}/${KEYFILE}"

  if [ ! -f "${cert_path}" ] && [ -f "${cert_path}.bak" ]; then
    bashio::log.warning "Live certificate ${cert_path} is missing; restoring from ${cert_path}.bak..."
    cp -f "${cert_path}.bak" "${cert_path}"
  fi

  if [ ! -f "${key_path}" ] && [ -f "${key_path}.bak" ]; then
    bashio::log.warning "Live private key ${key_path} is missing; restoring from ${key_path}.bak..."
    cp -f "${key_path}.bak" "${key_path}"
  fi
}

# Fetch current public IPv4 and IPv6 addresses
function get_public_ip() {
  if [[ "${IPV4}" != *://* ]]; then
    ipv4="${IPV4}"
  else
    ipv4="$(curl -s -f -m 20 "${IPV4}" 2>/dev/null | tr -d '[:space:]')" \
      || ipv4="$(curl -s -f -m 20 "${IPV4_FALLBACK}" 2>/dev/null | tr -d '[:space:]')" \
      || ipv4=""
  fi

  if [[ "${IPV6}" != *://* ]]; then
    ipv6="${IPV6}"
  else
    ipv6="$(curl -s -f -m 20 "${IPV6}" 2>/dev/null | tr -d '[:space:]')" \
      || ipv6="$(curl -s -f -m 20 "${IPV6_FALLBACK}" 2>/dev/null | tr -d '[:space:]')" \
      || ipv6=""
  fi

  bashio::log.debug "ipv4: ${ipv4}"
  bashio::log.debug "ipv6: ${ipv6}"

  if [ -z "${ipv4}" ]; then
    bashio::log.warning "Failed to get the current public IPv4!"
  elif [ "${ipv4}" != "${prv_ipv4}" ]; then
    bashio::log.info "IPv4 changed from '${prv_ipv4}' to '${ipv4}'"
    prv_ipv4="${ipv4}"
  fi

  if [ -z "${ipv6}" ]; then
    bashio::log.debug "Failed to get the current public IPv6!"
  elif [ "${ipv6}" != "${prv_ipv6}" ]; then
    bashio::log.info "IPv6 changed from '${prv_ipv6}' to '${ipv6}'"
    prv_ipv6="${ipv6}"
  fi
}

# Inspect domains and staging status of the currently deployed certificate
function get_current_cert_domains() {
  local cert_path="${CERT_DIR}/${CERTFILE}"
  local cert_details=""
  local cert_domains=""

  cert_domains_array=()
  is_staging=0

  bashio::log.debug "Inspecting certificate at: ${cert_path}"
  if [ ! -f "${cert_path}" ]; then
    bashio::log.debug "Certificate file does not exist yet: ${cert_path}"
    return 1
  fi

  if ! cert_details="$(openssl x509 -in "${cert_path}" -noout -text 2>/dev/null)"; then
    bashio::log.warning "Failed to parse existing certificate at ${cert_path}"
    return 1
  fi

  # Extract all DNS SAN entries cleanly
  cert_domains="$(printf '%s\n' "${cert_details}" \
    | grep -oE 'DNS:[^,[:space:]]+' \
    | sed 's/^DNS://' \
    | sort -u)"

  while IFS= read -r d; do
    [ -n "${d}" ] && cert_domains_array+=("${d}")
  done <<< "${cert_domains}"

  if printf '%s\n' "${cert_details}" | grep -E 'Issuer:' | grep -qi 'STAGING'; then
    is_staging=1
  else
    is_staging=0
  fi

  bashio::log.debug "Current cert domains: ${cert_domains_array[*]:-none}"
  bashio::log.debug "Current cert is_staging: ${is_staging}"
  return 0
}

# Build domain arrays from /data/options.json safely (without glob expansion on wildcards)
function get_domains_arrays() {
  domain_args=()
  main_domain_args=()
  domains_array=()
  main_domains_array=()
  raw_domains=()

  local d alias_domain
  local all_domains_raw=()

  while IFS= read -r d; do
    [ -n "${d}" ] || continue
    raw_domains+=("${d}")
    all_domains_raw+=("${d}")

    while IFS= read -r alias_domain; do
      [ -n "${alias_domain}" ] && all_domains_raw+=("${alias_domain}")
    done < <(jq -r --arg dom "${d}" '.aliases[]? | select(.alias == $dom) | .domain // empty' /data/options.json 2>/dev/null)
  done < <(jq -r '.domains[]? // empty' /data/options.json 2>/dev/null)

  if [ "${#all_domains_raw[@]}" -gt 0 ]; then
    while IFS= read -r d; do
      [ -n "${d}" ] || continue
      domain_args+=("--domain" "${d}")
      domains_array+=("${d}")
      if [[ "${d}" != *"*."* ]]; then
        main_domain_args+=("--domain" "${d}")
        main_domains_array+=("${d}")
      fi
    done < <(printf '%s\n' "${all_domains_raw[@]}" | sort -u)
  fi

  bashio::log.debug "Configured domains_array: ${domains_array[*]:-none}"
  bashio::log.debug "Configured main_domains_array: ${main_domains_array[*]:-none}"
}

# Compare deployed certificate domains against configured domains
function check_domains_match() {
  get_current_cert_domains
  domains_in_cert_match=true

  if [ ! -f "${CERT_DIR}/${CERTFILE}" ] || [ ! -f "${CERT_DIR}/${KEYFILE}" ]; then
    domains_in_cert_match=false
    return 1
  fi

  if [ "${#cert_domains_array[@]}" -ne "${#domains_array[@]}" ]; then
    domains_in_cert_match=false
    return 1
  fi

  local cert_domain cfg_domain found
  for cfg_domain in "${domains_array[@]}"; do
    found=false
    for cert_domain in "${cert_domains_array[@]}"; do
      if [ "${cert_domain}" = "${cfg_domain}" ]; then
        found=true
        break
      fi
    done
    if [ "${found}" = false ]; then
      domains_in_cert_match=false
      return 1
    fi
  done

  return 0
}

# Epoch time 30 days from now
function get_month_epoch() {
  local current_time
  current_time="$(date +%s)"
  one_month=$((current_time + 30 * 24 * 60 * 60))
}

# Get expiry epoch of the currently deployed certificate
function get_cert_expiry() {
  local cert_path="${CERT_DIR}/${CERTFILE}"
  local enddate_output=""
  local expiration_date=""

  expiry_epoch=0
  if [ ! -f "${cert_path}" ]; then
    return 1
  fi

  if ! enddate_output="$(openssl x509 -in "${cert_path}" -noout -enddate 2>/dev/null)"; then
    return 1
  fi

  expiration_date="${enddate_output#notAfter=}"
  if [ -n "${expiration_date}" ]; then
    expiry_epoch="$(date -D "%b %d %H:%M:%S %Y GMT" -d "${expiration_date}" +"%s" 2>/dev/null \
      || date -d "${expiration_date}" +"%s" 2>/dev/null \
      || echo 0)"
    return 0
  fi

  return 1
}

# Check whether the deployed certificate matches staging/production config
function is_staging_mismatch() {
  if [ ! -f "${CERT_DIR}/${CERTFILE}" ]; then
    return 1
  fi
  if [ "${is_staging}" -eq 1 ] && [ "${STAGING}" = false ]; then
    return 0
  fi
  if [ "${is_staging}" -eq 0 ] && [ "${STAGING}" = true ]; then
    return 0
  fi
  return 1
}

# Perform Let's Encrypt certificate issuance / renewal
function le_renew() {
  if [ "${#domains_array[@]}" -eq 0 ]; then
    bashio::log.warning "No domains configured; skipping Let's Encrypt renewal."
    LE_UPDATE="$(date +%s)"
    LE_UPDATE_SUCCESS=true
    return 0
  fi

  mkdir -p "${LE_DIR}" "${LE_WORK_DIR}" "${LE_LOGS_DIR}"

  check_domains_match
  get_cert_expiry
  get_month_epoch

  bashio::log.debug "Certificate expires at epoch: ${expiry_epoch}"
  bashio::log.debug "Renewal threshold epoch (+30d): ${one_month}"

  local staging_mismatch=false
  if is_staging_mismatch; then
    staging_mismatch=true
  fi

  # Skip renewal if cert & key exist, domains match, staging matches, and expiry >= 30 days
  if [ "${expiry_epoch}" -ge "${one_month}" ] \
     && [ "${domains_in_cert_match}" = true ] \
     && [ "${staging_mismatch}" = false ]; then
    bashio::log.debug "Certificate is valid for more than 30 days and matches configured domains. Skipping renewal."
    LE_UPDATE="$(date +%s)"
    LE_UPDATE_SUCCESS=true
    return 0
  fi

  if [ "${domains_in_cert_match}" = false ]; then
    bashio::log.info "Certificate is missing or domains do not match configuration; renewal required."
  fi
  if [ "${staging_mismatch}" = true ]; then
    bashio::log.info "Certificate environment (staging=${is_staging}) does not match config (staging=${STAGING}); renewal required."
  fi
  if [ "${expiry_epoch}" -lt "${one_month}" ]; then
    bashio::log.info "Certificate expires in less than 30 days (or is missing); renewal required."
  fi

  local certbot_common_args=(
    "certonly"
    "--manual"
    "--preferred-challenges" "dns"
    "--cert-name" "${CERT_NAME}"
    "--config-dir" "${LE_DIR}"
    "--work-dir" "${LE_WORK_DIR}"
    "--logs-dir" "${LE_LOGS_DIR}"
    "--manual-auth-hook" "/auth_script.sh"
    "--manual-cleanup-hook" "/cleanup_script.sh"
    "--agree-tos"
    "--non-interactive"
  )

  if [ -n "${LE_EMAIL}" ]; then
    certbot_common_args+=("--email" "${LE_EMAIL}")
  else
    certbot_common_args+=("--register-unsafely-without-email")
  fi

  if [ "${STAGING}" = true ]; then
    bashio::log.info "Using Let's Encrypt Staging Environment (TEST CERTIFICATES)..."
    certbot_common_args+=("--staging")
  fi

  local has_wildcards=false
  if [ "${#domain_args[@]}" -gt "${#main_domain_args[@]}" ]; then
    has_wildcards=true
  fi

  # Case 1: Only base domains OR only wildcard domains -> single Certbot run
  if [ "${has_wildcards}" = false ] || [ "${#main_domain_args[@]}" -eq 0 ]; then
    bashio::log.info "Requesting certificate for domains: ${domains_array[*]}"
    certbot "${certbot_common_args[@]}" \
      --force-renewal \
      --deploy-hook /deploy_hook.sh \
      "${domain_args[@]}"
    local exit_code=$?

    LE_UPDATE="$(date +%s)"
    if [ "${exit_code}" -ne 0 ]; then
      bashio::log.warning "Certbot renewal failed with exit code ${exit_code}. Existing certificates in ${CERT_DIR} were preserved. Will retry in 3 hours."
      LE_UPDATE_SUCCESS=false
      return 1
    fi

    LE_UPDATE_SUCCESS=true
    bashio::log.info "Successfully renewed and deployed certificate for: ${domains_array[*]}"
    return 0
  fi

  # Case 2: Both base domains and wildcards -> two-step issuance so single-TXT providers
  # (DuckDNS, FreeMyIP) do not overwrite concurrent _acme-challenge tokens for base + wildcard.
  bashio::log.info "Step 1/2: Requesting certificate for base domains: ${main_domains_array[*]}"
  certbot "${certbot_common_args[@]}" \
    --force-renewal \
    "${main_domain_args[@]}"
  local step1_exit=$?

  if [ "${step1_exit}" -ne 0 ]; then
    bashio::log.warning "Certbot base-domain renewal failed with exit code ${step1_exit}. Existing certificates in ${CERT_DIR} were preserved. Will retry in 3 hours."
    LE_UPDATE="$(date +%s)"
    LE_UPDATE_SUCCESS=false
    return 1
  fi

  bashio::log.info "Step 1/2 succeeded. Waiting ${WILDCARD_EXPAND_DELAY}s for DNS caches to clear before expanding with wildcards..."
  sleep "${WILDCARD_EXPAND_DELAY}"

  bashio::log.info "Step 2/2: Expanding certificate to include wildcard domains: ${domains_array[*]}"
  certbot "${certbot_common_args[@]}" \
    --expand \
    --force-renewal \
    --deploy-hook /deploy_hook.sh \
    "${domain_args[@]}"
  local step2_exit=$?

  LE_UPDATE="$(date +%s)"
  if [ "${step2_exit}" -ne 0 ]; then
    bashio::log.warning "Certbot wildcard expansion failed with exit code ${step2_exit}. Will retry in 3 hours."
    # If no live cert exists at all yet (first-time setup), deploy the base-domain cert as a safe fallback
    if [ ! -f "${CERT_DIR}/${CERTFILE}" ] || [ ! -f "${CERT_DIR}/${KEYFILE}" ]; then
      bashio::log.warning "No existing live certificate found in ${CERT_DIR}; deploying base-domain certificate as a temporary fallback."
      RENEWED_LINEAGE="${LE_DIR}/live/${CERT_NAME}" /deploy_hook.sh
    else
      bashio::log.info "Existing live certificates in ${CERT_DIR} were preserved untouched."
    fi
    LE_UPDATE_SUCCESS=false
    return 1
  fi

  LE_UPDATE_SUCCESS=true
  bashio::log.info "Successfully renewed and deployed wildcard certificate for: ${domains_array[*]}"
  return 0
}

########################
# main                 #
########################

# Self-heal if a previous crash left a live cert/key missing while a .bak exists
recover_missing_certs_from_backup

# Ensure persistent Let's Encrypt directory exists
mkdir -p "${LE_DIR}" "${LE_WORK_DIR}" "${LE_LOGS_DIR}"

# Get initial public IP and configured domains
get_public_ip
bashio::log.info "Initial IPv4: ${ipv4:-unavailable}"
bashio::log.info "Initial IPv6: ${ipv6:-unavailable}"

get_domains_arrays
check_domains_match

if [ "${domains_in_cert_match}" = true ] && ! is_staging_mismatch; then
  bashio::log.info "Current certificate in ${CERT_DIR} matches configured domains."
  get_cert_expiry
  get_month_epoch
  if [ "${expiry_epoch}" -ge "${one_month}" ]; then
    bashio::log.info "Current certificate is valid for more than 30 days; renewal not needed yet."
  else
    bashio::log.info "Current certificate expires within 30 days; renewal will run shortly."
  fi
else
  bashio::log.warning "Certificate renewal is required (missing cert, domain change, or staging change)."
fi

# Main DDNS + certificate renewal loop
while true; do
  get_public_ip

  # Update DDNS providers for each base domain
  for domain in "${raw_domains[@]}"; do
    # Skip wildcard entries for IP updates
    if [[ "${domain}" == *"*."* ]]; then
      continue
    fi

    if [[ "${domain}" == *"duckdns.org" ]]; then
      if [ -z "${Duck_Token}" ]; then
        bashio::log.warning "Domain ${domain}: Skipping DuckDNS update because duck_token is not configured."
        continue
      fi

      if [ -n "${ipv4}" ]; then
        bashio::log.debug "Domain ${domain}: Updating DuckDNS with IPv4: ${ipv4}"
        duck_ipv4_resp="$(curl -s -f -m 10 "https://www.duckdns.org/update?domains=${domain}&token=${Duck_Token}&ip=${ipv4}")"
        bashio::log.debug "Domain ${domain}: DuckDNS IPv4 response: ${duck_ipv4_resp}"
      else
        bashio::log.warning "Domain ${domain}: Skipping DuckDNS IPv4 update (IPv4 is empty)."
      fi

      if [ -n "${ipv6}" ]; then
        bashio::log.debug "Domain ${domain}: Updating DuckDNS with IPv6: ${ipv6}"
        duck_ipv6_resp="$(curl -s -f -m 10 "https://www.duckdns.org/update?domains=${domain}&token=${Duck_Token}&ipv6=${ipv6}")"
        bashio::log.debug "Domain ${domain}: DuckDNS IPv6 response: ${duck_ipv6_resp}"
      else
        bashio::log.debug "Domain ${domain}: Skipping DuckDNS IPv6 update (IPv6 is empty)."
      fi

    elif [[ "${domain}" == *"freemyip.com" ]]; then
      if [ -z "${Freemyip_Token}" ]; then
        bashio::log.warning "Domain ${domain}: Skipping FreeMyIP update because freemyip_token is not configured."
        continue
      fi

      if [ -n "${ipv4}" ]; then
        bashio::log.debug "Domain ${domain}: Updating FreeMyIP with IPv4: ${ipv4}"
        freemyip_ipv4_resp="$(curl -s -f -m 10 "https://freemyip.com/update?token=${Freemyip_Token}&domain=${domain}&myip=${ipv4}")"
        bashio::log.debug "Domain ${domain}: FreeMyIP IPv4 response: ${freemyip_ipv4_resp}"
      fi

      if [ -n "${ipv6}" ]; then
        bashio::log.debug "Domain ${domain}: Updating FreeMyIP with IPv6: ${ipv6}"
        freemyip_ipv6_resp="$(curl -s -f -m 10 "https://freemyip.com/update?token=${Freemyip_Token}&domain=${domain}&myip=${ipv6}")"
        bashio::log.debug "Domain ${domain}: FreeMyIP IPv6 response: ${freemyip_ipv6_resp}"
      fi

    else
      # Any other domain is handled via DynuDNS
      if [ -z "${Dynu_Token}" ]; then
        bashio::log.warning "Domain ${domain}: Skipping DynuDNS update because dynu_token is not configured."
        continue
      fi

      if [ -n "${ipv4}" ] || [ -n "${ipv6}" ]; then
        bashio::log.debug "Domain ${domain}: Updating DynuDNS with IPv4: ${ipv4} & IPv6: ${ipv6}"

        DynuDomainId="$(get_dynu_domain_id "${domain}" "${Dynu_Token}")"
        if [ $? -eq 0 ] && [ -n "${DynuDomainId}" ]; then
          dynu_payload="$(jq -n \
            --arg name "${domain}" \
            --arg ipv4 "${ipv4}" \
            --arg ipv6 "${ipv6}" \
            --argjson wc "${WILDCARD}" \
            '{name: $name, ipv4Address: $ipv4, ipv6Address: $ipv6, ipv4WildcardAlias: $wc, ipv6WildcardAlias: $wc}')"
          dynu_ip_resp="$(curl -s -f -m 20 -X POST \
            -H "API-Key: ${Dynu_Token}" \
            -H "Content-Type: application/json" \
            "https://api.dynu.com/v2/dns/${DynuDomainId}" \
            -d "${dynu_payload}")"
          bashio::log.debug "Domain ${domain}: DynuDNS update response: ${dynu_ip_resp}"
        else
          bashio::log.warning "Domain ${domain}: Skipping DynuDNS IP update (failed to resolve Dynu domain ID)."
        fi
      else
        bashio::log.debug "Domain ${domain}: Skipping DynuDNS IP update (IPv4 & IPv6 are empty)."
      fi
    fi
  done

  now="$(date +%s)"
  elapsed=$((now - LE_UPDATE))
  bashio::log.debug "Time now: ${now}, last cert attempt: ${LE_UPDATE} (elapsed: ${elapsed}s)"

  if bashio::config.true 'lets_encrypt.accept_terms'; then
    if [ "${LE_UPDATE}" -eq 0 ] || [ "${elapsed}" -ge "${RENEW_CHECK_INTERVAL}" ]; then
      bashio::log.debug "Running scheduled certificate check/renewal..."
      le_renew
    elif [ "${LE_UPDATE_SUCCESS}" = false ] && [ "${elapsed}" -ge "${RENEW_RETRY_INTERVAL}" ]; then
      bashio::log.warning "Retrying failed certificate renewal after 3-hour backoff..."
      le_renew
    fi
  fi

  bashio::log.debug "Sleeping for ${WAIT_TIME} seconds..."
  sleep "${WAIT_TIME}"
done
