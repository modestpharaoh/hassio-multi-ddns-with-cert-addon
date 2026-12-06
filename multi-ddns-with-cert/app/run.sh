#!/usr/bin/with-contenv bashio
# shellcheck shell=bash

# Logs should include the date/time.
export __BASHIO_LOG_TIMESTAMP="%y-%m-%d %T"

# Ensure bashio's internal numeric LOG_LEVEL env var is never polluted by a string value
unset LOG_LEVEL

ADDON_VERSION="4.0.0"
ADDON_LOG_LEVEL="info"
if bashio::config.has_value 'log_level'; then
  ADDON_LOG_LEVEL="$(bashio::config 'log_level')"
  bashio::log.level "${ADDON_LOG_LEVEL}"
fi
export ADDON_VERSION ADDON_LOG_LEVEL

bashio::log.info "Starting Multi-DDNS-with-cert v${ADDON_VERSION}..."

# shellcheck source=/api_lib.sh
source /api_lib.sh
# shellcheck source=/state_lib.sh
source /state_lib.sh

set +e

# Persistent storage paths (survive container restarts & upgrades)
LE_DIR="/data/letsencrypt"
LE_WORK_DIR="${LE_DIR}/work"
LE_LOGS_DIR="${LE_DIR}/logs"
STATE_FILE="/data/state.json"
RENEWAL_HISTORY_FILE="/data/renewal_history.json"
OPTIONS_FILE="/data/options.json"
CERT_DIR="/ssl"

# Runtime IPC paths (ephemeral container tmpfs/run)
IPC_DIR="/run/addon"
CMD_FIFO="${IPC_DIR}/cmd.fifo"
RENEW_LOCK_FILE="${IPC_DIR}/renew.lock"
AUTH_CHALLENGE_QUEUE="${IPC_DIR}/auth_challenges.queue"

# Renewal intervals (seconds)
RENEW_CHECK_INTERVAL=43200      # 12 hours when healthy
RENEW_RETRY_INTERVAL=10800      # 3 hours after a failure
RECOVERY_EXPAND_COOLDOWN=21600  # 6 hours anti-flapping cooldown for auto-healing expansion
WILDCARD_EXPAND_DELAY=120       # 2 minutes for DNS TTL expiry before wildcard challenge
CERTBOT_TRANSIENT_RETRY_DELAY=20 # Delay before a single retry on transient ACME socket drop
PROD_WEEKLY_BUDGET=3            # Safety margin below Let's Encrypt's 5/week duplicate limit

LE_UPDATE=0
LE_UPDATE_SUCCESS=false
LAST_DDNS_HEARTBEAT=0
LAST_DEGRADED_RECOVERY_ATTEMPT=0
MQTT_BRIDGE_PID=""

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
DDNS_HEARTBEAT_SECONDS=1800
if bashio::config.has_value 'ddns_heartbeat_seconds'; then
  DDNS_HEARTBEAT_SECONDS="$(bashio::config 'ddns_heartbeat_seconds')"
fi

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

UNHEALTHY_PROVIDER_POLICY="grace_then_skip"
if bashio::config.has_value 'lets_encrypt.unhealthy_provider_policy'; then
  UNHEALTHY_PROVIDER_POLICY="$(bashio::config 'lets_encrypt.unhealthy_provider_policy')"
fi

DEGRADED_GRACE_DAYS=7
if bashio::config.has_value 'lets_encrypt.degraded_grace_days'; then
  DEGRADED_GRACE_DAYS="$(bashio::config 'lets_encrypt.degraded_grace_days')"
fi

PROVIDER_FAILURE_THRESHOLD=3
if bashio::config.has_value 'lets_encrypt.provider_failure_threshold'; then
  PROVIDER_FAILURE_THRESHOLD="$(bashio::config 'lets_encrypt.provider_failure_threshold')"
fi

PROVIDER_RECOVERY_THRESHOLD=3
if bashio::config.has_value 'lets_encrypt.provider_recovery_threshold'; then
  PROVIDER_RECOVERY_THRESHOLD="$(bashio::config 'lets_encrypt.provider_recovery_threshold')"
fi

MQTT_ENABLED=false
if bashio::config.true 'mqtt.enabled'; then
  MQTT_ENABLED=true
fi

CERT_NAME="hass-cert"
if [ "${STAGING}" = true ]; then
  CERT_NAME="hass-cert-staging"
fi

# Export values needed by Certbot hook scripts and MQTT bridge
export Dynu_Token="${DYNU_TOKEN}"
export Freemyip_Token="${FREEMYIP_TOKEN}"
export Duck_Token="${DUCK_TOKEN}"
export LE_DIR CERT_DIR CERTFILE KEYFILE CERT_NAME
export STATE_FILE RENEWAL_HISTORY_FILE OPTIONS_FILE CMD_FIFO RENEW_LOCK_FILE IPC_DIR AUTH_CHALLENGE_QUEUE

bashio::log.debug "Dynu Token: $([ -n "${Dynu_Token}" ] && echo "configured" || echo "not configured")"
bashio::log.debug "FreeMyIP Token: $([ -n "${Freemyip_Token}" ] && echo "configured" || echo "not configured")"
bashio::log.debug "DuckDNS Token: $([ -n "${Duck_Token}" ] && echo "configured" || echo "not configured")"
bashio::log.debug "Policy: ${UNHEALTHY_PROVIDER_POLICY}, grace=${DEGRADED_GRACE_DAYS}d, fail_thresh=${PROVIDER_FAILURE_THRESHOLD}, recover_thresh=${PROVIDER_RECOVERY_THRESHOLD}, mqtt=${MQTT_ENABLED}"

prv_ipv4=""
prv_ipv6=""
ipv4=""
ipv6=""
wan_ok=true
ip_changed=false

# Cached certificate metadata (re-parsed via openssl ONLY when stat mtime:size changes)
_CERT_CACHE_FINGERPRINT=""
cert_domains_array=()
is_staging=0
expiry_epoch=0
expiry_iso=""
one_month=0

# Configured domains & working arrays
domains_array=()
main_domains_array=()
domain_args=()
main_domain_args=()
raw_domains=()
effective_domains_array=()
effective_main_domains_array=()
effective_domain_args=()
effective_main_domain_args=()
excluded_domains_array=()

# Return 0 only if PID exists AND is not a zombie ('Z') process
function is_pid_alive() {
  local pid="${1:-}"
  [ -n "${pid}" ] || return 1
  kill -0 "${pid}" 2>/dev/null || return 1
  if [ -r "/proc/${pid}/stat" ]; then
    local proc_state
    proc_state="$(awk '{print $3}' "/proc/${pid}/stat" 2>/dev/null || true)"
    [ "${proc_state}" != "Z" ] || return 1
  fi
  return 0
}

# Notify MQTT bridge immediately whenever state.json is updated
function notify_mqtt_bridge() {
  if is_pid_alive "${MQTT_BRIDGE_PID}"; then
    kill -USR1 "${MQTT_BRIDGE_PID}" 2>/dev/null || true
  fi
}

function flush_and_notify() {
  if state_flush_if_changed; then
    notify_mqtt_bridge
  fi
}

# Start or restart the optional zero-permission Python MQTT bridge (reaping zombies cleanly)
function ensure_mqtt_bridge() {
  if [ "${MQTT_ENABLED}" != true ]; then
    return 0
  fi
  if is_pid_alive "${MQTT_BRIDGE_PID}"; then
    return 0
  fi
  if [ -n "${MQTT_BRIDGE_PID}" ]; then
    wait "${MQTT_BRIDGE_PID}" 2>/dev/null || true
    MQTT_BRIDGE_PID=""
  fi
  bashio::log.info "Starting zero-permission MQTT bridge..."
  python3 /mqtt_bridge.py 8>&- &
  MQTT_BRIDGE_PID=$!
}

function cleanup_on_exit() {
  bashio::log.info "Shutting down Multi-DDNS-with-cert..."
  if [ -n "${MQTT_BRIDGE_PID}" ]; then
    kill -TERM "${MQTT_BRIDGE_PID}" 2>/dev/null || true
    wait "${MQTT_BRIDGE_PID}" 2>/dev/null || true
  fi
  exec 8>&- 2>/dev/null || true
  exit 0
}
trap cleanup_on_exit SIGTERM SIGINT

# Restore missing live certificate files from .bak if a previous crash left them incomplete
function recover_missing_certs_from_backup() {
  local cert_path="${CERT_DIR}/${CERTFILE}"
  local key_path="${CERT_DIR}/${KEYFILE}"

  if [ ! -f "${cert_path}" ] && [ -f "${cert_path}.bak" ] && [ ! -L "${cert_path}.bak" ]; then
    bashio::log.warning "Live certificate ${cert_path} is missing; restoring from ${cert_path}.bak..."
    cp -f "${cert_path}.bak" "${cert_path}"
    chmod 644 "${cert_path}" 2>/dev/null || true
  fi

  if [ ! -f "${key_path}" ] && [ -f "${key_path}.bak" ] && [ ! -L "${key_path}.bak" ]; then
    bashio::log.warning "Live private key ${key_path} is missing; restoring from ${key_path}.bak..."
    umask 077
    cp -f "${key_path}.bak" "${key_path}"
    chmod 600 "${key_path}" 2>/dev/null || true
  fi
}

# Fetch and strictly validate current public IPv4 and IPv6 addresses
function fetch_validated_ip() {
  local family="$1"
  local primary="$2"
  local fallback="$3"
  local candidate=""

  if [[ "${primary}" != *://* ]]; then
    candidate="${primary}"
    if [ "${family}" = "4" ] && is_valid_ipv4 "${candidate}"; then
      printf '%s' "${candidate}"
      return 0
    elif [ "${family}" = "6" ] && is_valid_ipv6 "${candidate}"; then
      printf '%s' "${candidate}"
      return 0
    fi
    return 1
  fi

  local url
  for url in "${primary}" "${fallback}"; do
    [[ "${url}" == https://* || "${url}" == http://* ]] || continue
    candidate="$(curl -s -f -m 20 --max-filesize 256 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [ "${family}" = "4" ] && is_valid_ipv4 "${candidate}"; then
      printf '%s' "${candidate}"
      return 0
    elif [ "${family}" = "6" ] && is_valid_ipv6 "${candidate}"; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  return 1
}

# Fetch current public IPv4 and IPv6 addresses
function get_public_ip() {
  ip_changed=false
  ipv4="$(fetch_validated_ip "4" "${IPV4}" "${IPV4_FALLBACK}" || true)"
  ipv6="$(fetch_validated_ip "6" "${IPV6}" "${IPV6_FALLBACK}" || true)"

  bashio::log.debug "ipv4: ${ipv4}"
  bashio::log.debug "ipv6: ${ipv6}"

  if [ -z "${ipv4}" ] && [ -z "${ipv6}" ]; then
    wan_ok=false
    bashio::log.warning "Failed to detect both public IPv4 and IPv6 (possible local WAN outage)."
  else
    wan_ok=true
  fi

  if [ -z "${ipv4}" ]; then
    bashio::log.warning "Failed to get the current public IPv4!"
  elif [ "${ipv4}" != "${prv_ipv4}" ]; then
    bashio::log.info "IPv4 changed from '${prv_ipv4}' to '${ipv4}'"
    prv_ipv4="${ipv4}"
    ip_changed=true
  fi

  if [ -z "${ipv6}" ]; then
    bashio::log.debug "Failed to get the current public IPv6!"
  elif [ "${ipv6}" != "${prv_ipv6}" ]; then
    bashio::log.info "IPv6 changed from '${prv_ipv6}' to '${ipv6}'"
    prv_ipv6="${ipv6}"
    ip_changed=true
  fi

  state_set_network "${ipv4}" "${ipv6}" "${wan_ok}"
}

# Parse /ssl/${CERTFILE} via openssl ONLY when (mtime:size) changes or --force is passed
function refresh_cert_cache() {
  local force="${1:-}"
  local cert_path="${CERT_DIR}/${CERTFILE}"
  local key_path="${CERT_DIR}/${KEYFILE}"
  local current_fp="missing"

  if [ -f "${cert_path}" ] && [ -f "${key_path}" ]; then
    current_fp="$(stat -c '%Y:%s' "${cert_path}" 2>/dev/null || echo '0:0')|$(stat -c '%Y:%s' "${key_path}" 2>/dev/null || echo '0:0')"
  fi

  if [ "${force}" != "--force" ] && [ "${current_fp}" = "${_CERT_CACHE_FINGERPRINT}" ]; then
    return 0
  fi

  _CERT_CACHE_FINGERPRINT="${current_fp}"
  cert_domains_array=()
  is_staging=0
  expiry_epoch=0
  expiry_iso=""

  if [ "${current_fp}" = "missing" ]; then
    bashio::log.debug "Certificate or private key missing in ${CERT_DIR}."
    return 1
  fi

  local cert_details cert_domains enddate_output expiration_date d
  if ! cert_details="$(openssl x509 -in "${cert_path}" -noout -text 2>/dev/null)"; then
    bashio::log.warning "Failed to parse existing certificate at ${cert_path}"
    return 1
  fi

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

  if enddate_output="$(openssl x509 -in "${cert_path}" -noout -enddate 2>/dev/null)"; then
    expiration_date="${enddate_output#notAfter=}"
    if [ -n "${expiration_date}" ]; then
      expiry_epoch="$(date -D "%b %d %H:%M:%S %Y GMT" -d "${expiration_date}" +"%s" 2>/dev/null \
        || date -d "${expiration_date}" +"%s" 2>/dev/null \
        || echo 0)"
      if [ "${expiry_epoch}" -gt 0 ]; then
        expiry_iso="$(date -u -d "@${expiry_epoch}" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")"
      fi
    fi
  fi

  bashio::log.debug "Parsed cert cache (fp=${current_fp}): domains=${cert_domains_array[*]:-none}, staging=${is_staging}, expiry=${expiry_epoch}"
  return 0
}

# Compute remaining integer days purely in memory from cached expiry_epoch
function get_cert_days_remaining() {
  if [ "${expiry_epoch}" -le 0 ]; then
    echo ""
    return 1
  fi
  local now_s diff
  now_s="$(date +%s)"
  diff=$(( (expiry_epoch - now_s) / 86400 ))
  if [ "${diff}" -lt 0 ]; then
    diff=0
  fi
  echo "${diff}"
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
    done < <(jq -r --arg dom "${d}" '.aliases[]? | select(.alias == $dom) | .domain // empty' "${OPTIONS_FILE}" 2>/dev/null)
  done < <(jq -r '.domains[]? // empty' "${OPTIONS_FILE}" 2>/dev/null)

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

# Check if cached cert_domains_array matches a target domain list passed as arguments
function cert_matches_domain_list() {
  if [ ! -f "${CERT_DIR}/${CERTFILE}" ] || [ ! -f "${CERT_DIR}/${KEYFILE}" ]; then
    return 1
  fi

  if [ "${#cert_domains_array[@]}" -ne "$#" ]; then
    return 1
  fi

  local target_domain cert_domain found
  for target_domain in "$@"; do
    found=false
    for cert_domain in "${cert_domains_array[@]}"; do
      if [ "${cert_domain}" = "${target_domain}" ]; then
        found=true
        break
      fi
    done
    if [ "${found}" = false ]; then
      return 1
    fi
  done
  return 0
}

function get_month_epoch() {
  local current_time
  current_time="$(date +%s)"
  one_month=$((current_time + 30 * 24 * 60 * 60))
}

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

# Sync certificate section of /data/state.json from cached cert metadata
function sync_cert_state() {
  local override_status="${1:-}"
  local last_result="${2:-}"
  local last_success="${3:-__KEEP__}"

  local days_rem=""
  days_rem="$(get_cert_days_remaining || true)"

  local domains_json excluded_json cert_status
  domains_json="$(array_to_json "${cert_domains_array[@]}")"
  excluded_json="$(array_to_json "${excluded_domains_array[@]}")"

  if [ -n "${override_status}" ]; then
    cert_status="${override_status}"
  elif [ ! -f "${CERT_DIR}/${CERTFILE}" ] || [ ! -f "${CERT_DIR}/${KEYFILE}" ]; then
    cert_status="missing"
  elif [ "${#excluded_domains_array[@]}" -gt 0 ]; then
    cert_status="degraded"
  elif [ "${is_staging}" -eq 1 ]; then
    cert_status="staging"
  elif [ -n "${days_rem}" ] && [ "${days_rem}" -lt 30 ]; then
    cert_status="expiring_soon"
  else
    cert_status="valid"
  fi

  state_set_certificate \
    "${cert_status}" \
    "${STAGING}" \
    "${expiry_iso}" \
    "${days_rem}" \
    "${domains_json}" \
    "${excluded_json}" \
    "${last_result}" \
    "${last_success}"
}

# Detect transient ACME transport/socket disconnects in ONLY the newly appended slice
# of letsencrypt.log from the latest Certbot run (never retries rate-limit, auth, or DNS errors).
function is_transient_certbot_error() {
  local start_offset="${1:-0}"
  local log_file="${LE_LOGS_DIR}/letsencrypt.log"
  [ -f "${log_file}" ] || return 1

  local recent_slice
  recent_slice="$(tail -c +"$((start_offset + 1))" "${log_file}" 2>/dev/null || true)"
  [ -n "${recent_slice}" ] || return 1

  if printf '%s\n' "${recent_slice}" | grep -qE 'acme:error:(rateLimited|unauthorized|dns|invalidContact|rejectedIdentifier)'; then
    return 1
  fi

  if printf '%s\n' "${recent_slice}" | grep -qE 'RemoteDisconnected|Connection aborted|ConnectionResetError|ReadTimeout|SSLEOFError|requests\.exceptions\.ConnectionError'; then
    return 0
  fi

  return 1
}

# Invoke certbot with clean auth-queue lifecycle, closed parent FDs, and a single automatic
# retry on transient ACME transport drops (e.g., idle keep-alive RemoteDisconnected).
function run_certbot_cmd() {
  local attempt=1
  local max_attempts=2
  local retry_delay="${CERTBOT_TRANSIENT_RETRY_DELAY:-20}"
  local queue_file="${AUTH_CHALLENGE_QUEUE:-}"
  local log_file="${LE_LOGS_DIR}/letsencrypt.log"
  local log_offset=0
  local rc=0

  while [ "${attempt}" -le "${max_attempts}" ]; do
    [ -n "${queue_file}" ] && rm -f "${queue_file}"
    if [ -f "${log_file}" ]; then
      log_offset="$(wc -c < "${log_file}" 2>/dev/null || echo 0)"
    else
      log_offset=0
    fi

    if certbot "$@" 8>&- 9>&-; then
      rc=0
    else
      rc=$?
    fi
    [ -n "${queue_file}" ] && rm -f "${queue_file}"

    if [ "${rc}" -eq 0 ]; then
      return 0
    fi

    if [ "${attempt}" -lt "${max_attempts}" ] && is_transient_certbot_error "${log_offset}"; then
      bashio::log.warning "Certbot failed due to a transient ACME connection error (exit code ${rc}); retrying once in ${retry_delay}s..."
      sleep "${retry_delay}"
      attempt=$((attempt + 1))
      continue
    fi

    return "${rc}"
  done

  return "${rc}"
}

# Run Certbot for the currently populated effective_*_args arrays
function run_certbot_for_effective_domains() {
  local certbot_common_args=(
    "certonly"
    "--manual"
    "--preferred-challenges" "dns"
    "--cert-name" "${CERT_NAME}"
    "--config-dir" "${LE_DIR}"
    "--work-dir" "${LE_WORK_DIR}"
    "--logs-dir" "${LE_LOGS_DIR}"
    "--max-log-backups" "10"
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
  if [ "${#effective_domain_args[@]}" -gt "${#effective_main_domain_args[@]}" ]; then
    has_wildcards=true
  fi

  # Case 1: Only base domains OR only wildcard domains -> single Certbot run
  if [ "${has_wildcards}" = false ] || [ "${#effective_main_domain_args[@]}" -eq 0 ]; then
    bashio::log.info "Requesting certificate for domains: ${effective_domains_array[*]}"
    run_certbot_cmd "${certbot_common_args[@]}" \
      --force-renewal \
      --deploy-hook /deploy_hook.sh \
      "${effective_domain_args[@]}"
    return $?
  fi

  # Case 2: Both base domains and wildcards -> two-step issuance
  bashio::log.info "Step 1/2: Requesting certificate for base domains: ${effective_main_domains_array[*]}"
  run_certbot_cmd "${certbot_common_args[@]}" \
    --force-renewal \
    "${effective_main_domain_args[@]}"
  local step1_exit=$?

  if [ "${step1_exit}" -ne 0 ]; then
    bashio::log.warning "Certbot base-domain renewal failed with exit code ${step1_exit}."
    return "${step1_exit}"
  fi

  bashio::log.info "Step 1/2 succeeded. Waiting ${WILDCARD_EXPAND_DELAY}s for DNS caches to clear before expanding with wildcards..."
  sleep "${WILDCARD_EXPAND_DELAY}"

  bashio::log.info "Step 2/2: Expanding certificate to include wildcard domains: ${effective_domains_array[*]}"
  run_certbot_cmd "${certbot_common_args[@]}" \
    --expand \
    --force-renewal \
    --deploy-hook /deploy_hook.sh \
    "${effective_domain_args[@]}"
  local step2_exit=$?

  if [ "${step2_exit}" -ne 0 ]; then
    bashio::log.warning "Certbot wildcard expansion failed with exit code ${step2_exit}."
    if [ ! -f "${CERT_DIR}/${CERTFILE}" ] || [ ! -f "${CERT_DIR}/${KEYFILE}" ]; then
      bashio::log.warning "No existing live certificate found in ${CERT_DIR}; deploying base-domain certificate as temporary fallback."
      RENEWED_LINEAGE="${LE_DIR}/live/${CERT_NAME}" /deploy_hook.sh
    else
      bashio::log.info "Existing live certificates in ${CERT_DIR} were preserved untouched."
    fi
    return "${step2_exit}"
  fi

  return 0
}

function release_renew_lock() {
  flock -u 9 2>/dev/null || true
  exec 9>&- 2>/dev/null || true
}

# Resilient Let's Encrypt certificate issuance / renewal orchestrator
# Usage: le_renew [force(true|false)]
function le_renew() {
  local force_mode="${1:-false}"

  if [ "${#domains_array[@]}" -eq 0 ]; then
    bashio::log.warning "No domains configured; skipping Let's Encrypt renewal."
    LE_UPDATE="$(date +%s)"
    LE_UPDATE_SUCCESS=true
    return 0
  fi

  # Concurrency guard via flock
  mkdir -p "$(dirname "${RENEW_LOCK_FILE}")"
  exec 9>"${RENEW_LOCK_FILE}"
  if ! flock -n 9; then
    exec 9>&- 2>/dev/null || true
    bashio::log.warning "Certificate renewal already in progress; skipping concurrent request."
    return 2
  fi

  mkdir -p "${LE_DIR}" "${LE_WORK_DIR}" "${LE_LOGS_DIR}"
  chmod 700 "${LE_DIR}" 2>/dev/null || true

  refresh_cert_cache
  get_month_epoch

  local days_rem=""
  days_rem="$(get_cert_days_remaining || true)"
  local cert_missing=false
  if [ ! -f "${CERT_DIR}/${CERTFILE}" ] || [ ! -f "${CERT_DIR}/${KEYFILE}" ]; then
    cert_missing=true
  fi

  local staging_mismatch=false
  if is_staging_mismatch; then
    staging_mismatch=true
  fi

  # Check whether any configured provider is currently unhealthy
  compute_effective_domains "true" "${OPTIONS_FILE}" "${domains_array[@]}"
  local unhealthy_excluded_count="${#excluded_domains_array[@]}"

  # Apply unhealthy_provider_policy
  local allow_exclude="false"
  if [ "${unhealthy_excluded_count}" -gt 0 ]; then
    case "${UNHEALTHY_PROVIDER_POLICY}" in
      strict)
        allow_exclude="false"
        compute_effective_domains "false" "${OPTIONS_FILE}" "${domains_array[@]}"
        ;;
      always_skip)
        allow_exclude="true"
        ;;
      grace_then_skip|*)
        if [ "${cert_missing}" = true ] \
           || [ "${force_mode}" = true ] \
           || [ -z "${days_rem}" ] \
           || [ "${days_rem}" -le "${DEGRADED_GRACE_DAYS}" ]; then
          allow_exclude="true"
          bashio::log.warning "Degraded renewal triggered (policy=${UNHEALTHY_PROVIDER_POLICY}, days_remaining=${days_rem:-0}, excluded=${excluded_domains_array[*]})."
        else
          # Cert still has > grace_days left: defer shrinking SANs and retry in 3h
          if [ "${expiry_epoch}" -lt "${one_month}" ] || [ "${staging_mismatch}" = true ]; then
            bashio::log.warning "Provider(s) unhealthy (${excluded_domains_array[*]}), but certificate still has ${days_rem}d (> ${DEGRADED_GRACE_DAYS}d grace). Deferring renewal for 3 hours."
            LE_UPDATE="$(date +%s)"
            LE_UPDATE_SUCCESS=false
            sync_cert_state "" "deferred_unhealthy_provider"
            flush_and_notify
            release_renew_lock
            return 1
          fi
          # Cert still valid > 30d and matches configured domains: no action needed yet
          compute_effective_domains "false" "${OPTIONS_FILE}" "${domains_array[@]}"
          excluded_domains_array=()
          allow_exclude="false"
        fi
        ;;
    esac
  else
    excluded_domains_array=()
  fi

  # Guard: never run Certbot if ALL configured providers are unhealthy
  if [ "${#effective_domains_array[@]}" -eq 0 ]; then
    bashio::log.error "All configured DDNS providers are unhealthy; preserving existing certificates in ${CERT_DIR} and retrying in 3 hours."
    LE_UPDATE="$(date +%s)"
    LE_UPDATE_SUCCESS=false
    state_set_addon_status "error"
    sync_cert_state "" "blocked_all_providers_unhealthy"
    flush_and_notify
    release_renew_lock
    return 1
  fi

  # Compare live cert against effective_domains_array (prevents duplicate degraded cert loops!)
  local matches_effective=false
  if cert_matches_domain_list "${effective_domains_array[@]}"; then
    matches_effective=true
  fi

  if [ "${force_mode}" != true ] \
     && [ "${cert_missing}" = false ] \
     && [ "${expiry_epoch}" -ge "${one_month}" ] \
     && [ "${matches_effective}" = true ] \
     && [ "${staging_mismatch}" = false ]; then
    bashio::log.debug "Certificate is valid for >= 30 days and matches effective domains (${effective_domains_array[*]}). Skipping renewal."
    LE_UPDATE="$(date +%s)"
    LE_UPDATE_SUCCESS=true
    sync_cert_state
    flush_and_notify
    release_renew_lock
    return 0
  fi

  # Check 7-day rolling production issuance budget for forced or recovery renewals
  local now_s
  now_s="$(date +%s)"
  if [ "${STAGING}" = false ] && [ "${force_mode}" = true ]; then
    if ! budget_can_issue_prod "${RENEWAL_HISTORY_FILE}" "${now_s}" "${PROD_WEEKLY_BUDGET}"; then
      bashio::log.warning "Production 7-day certificate budget (${PROD_WEEKLY_BUDGET}/week) reached; rejecting forced renewal to protect Let's Encrypt rate limits."
      state_set_last_command "force_renew" "rejected_rate_limit" "7-day production budget reached (${PROD_WEEKLY_BUDGET}/week)"
      flush_and_notify
      release_renew_lock
      return 3
    fi
  fi

  state_set_addon_status "renewing_cert"
  sync_cert_state "renewing"
  flush_and_notify

  run_certbot_for_effective_domains
  local rc=$?

  LE_UPDATE="$(date +%s)"

  if [ "${rc}" -ne 0 ]; then
    bashio::log.warning "Certbot renewal failed with exit code ${rc}. Existing certificates in ${CERT_DIR} were preserved. Will retry in 3 hours."
    LE_UPDATE_SUCCESS=false
    state_set_addon_status "error"
    refresh_cert_cache --force
    sync_cert_state "" "failed"
    flush_and_notify
    release_renew_lock
    return 1
  fi

  # Record production issuance in rolling 7-day budget
  if [ "${STAGING}" = false ]; then
    budget_record_issuance "${RENEWAL_HISTORY_FILE}" "${LE_UPDATE}"
  fi

  LE_UPDATE_SUCCESS=true
  refresh_cert_cache --force

  local result_label="success"
  if [ "${#excluded_domains_array[@]}" -gt 0 ]; then
    result_label="degraded_success"
    state_set_addon_status "degraded"
    bashio::log.warning "Deployed degraded certificate covering: ${effective_domains_array[*]} (excluded: ${excluded_domains_array[*]})."
  else
    state_set_addon_status "idle"
    bashio::log.info "Successfully renewed and deployed certificate for: ${effective_domains_array[*]}"
  fi

  sync_cert_state "" "${result_label}" "$(iso_now)"
  flush_and_notify
  release_renew_lock
  return 0
}

# Run DDNS IP updates for all providers that need an update this cycle
function run_ddns_updates() {
  local force_ddns="${1:-false}"
  local now_s
  now_s="$(date +%s)"
  local heartbeat_due=false
  if [ "${LAST_DDNS_HEARTBEAT}" -eq 0 ] || [ $((now_s - LAST_DDNS_HEARTBEAT)) -ge "${DDNS_HEARTBEAT_SECONDS}" ]; then
    heartbeat_due=true
  fi

  # Track per-provider attempts, drift, and results for this cycle
  declare -A prov_attempted=()
  declare -A prov_failed=()
  declare -A prov_err=()
  declare -A prov_drifted=()
  declare -A domain_needs_update=()
  local any_provider_needed=false
  local any_drifted=false
  local domain prov st

  for domain in "${raw_domains[@]}"; do
    [[ "${domain}" == *"*."* ]] && continue
    prov="$(provider_for_domain "${domain}")"
    st="$(state_get_provider_status "${prov}")"

    if [ "${force_ddns}" = true ] || [ "${ip_changed}" = true ] || [ "${heartbeat_due}" = true ] || [ "${st}" != "healthy" ]; then
      domain_needs_update["${domain}"]=1
      any_provider_needed=true
    elif [ "${wan_ok}" = true ] && domain_ip_drifted "${domain}" "${ipv4}" "${ipv6}"; then
      domain_needs_update["${domain}"]=1
      prov_drifted["${prov}"]=true
      any_drifted=true
      any_provider_needed=true
    fi
  done

  if [ "${any_provider_needed}" = false ]; then
    bashio::log.debug "Public IP unchanged, DNS matches, and all providers healthy (next heartbeat in $((DDNS_HEARTBEAT_SECONDS - (now_s - LAST_DDNS_HEARTBEAT)))s); skipping DDNS API calls."
    return 0
  fi

  # Avoid flipping addon_status on quiet background heartbeats (prevents HA Recorder churn)
  if [ "${force_ddns}" = true ] || [ "${ip_changed}" = true ] || [ "${any_drifted}" = true ]; then
    state_set_addon_status "updating_ddns"
    flush_and_notify
  fi

  for domain in "${raw_domains[@]}"; do
    [[ "${domain}" == *"*."* ]] && continue
    if [ "${domain_needs_update[${domain}]:-0}" -ne 1 ]; then
      continue
    fi
    prov="$(provider_for_domain "${domain}")"

    prov_attempted["${prov}"]=1
    prov_failed["${prov}"]="${prov_failed[${prov}]:-0}"

    if [ "${prov}" = "duckdns" ]; then
      if [ -z "${Duck_Token}" ]; then
        bashio::log.warning "Domain ${domain}: duck_token is not configured."
        prov_failed["duckdns"]=1
        prov_err["duckdns"]="auth_error:duck_token not configured"
        continue
      fi

      local duck_ok=false
      if [ -n "${ipv4}" ]; then
        bashio::log.debug "Domain ${domain}: Updating DuckDNS IPv4: ${ipv4}"
        local duck_ipv4_resp
        if duck_ipv4_resp="$(curl_secret_cfg 15 "https://www.duckdns.org/update?domains=${domain}&token=${Duck_Token}&ip=${ipv4}" "" 2>&1)"; then
          bashio::log.debug "Domain ${domain}: DuckDNS IPv4 response: ${duck_ipv4_resp}"
          if [[ "${duck_ipv4_resp}" == OK* ]]; then
            duck_ok=true
          else
            prov_failed["duckdns"]=1
            prov_err["duckdns"]="auth_error:DuckDNS rejected update (${duck_ipv4_resp})"
          fi
        else
          prov_failed["duckdns"]=1
          prov_err["duckdns"]="DuckDNS IPv4 request failed"
        fi
      fi

      if [ -n "${ipv6}" ]; then
        bashio::log.debug "Domain ${domain}: Updating DuckDNS IPv6: ${ipv6}"
        local duck_ipv6_resp
        if duck_ipv6_resp="$(curl_secret_cfg 15 "https://www.duckdns.org/update?domains=${domain}&token=${Duck_Token}&ipv6=${ipv6}" "" 2>&1)"; then
          bashio::log.debug "Domain ${domain}: DuckDNS IPv6 response: ${duck_ipv6_resp}"
          [[ "${duck_ipv6_resp}" == OK* ]] && duck_ok=true
        else
          if [ "${duck_ok}" = false ]; then
            prov_failed["duckdns"]=1
            prov_err["duckdns"]="DuckDNS IPv6 request failed"
          fi
        fi
      fi

      if [ -z "${ipv4}" ] && [ -z "${ipv6}" ]; then
        prov_failed["duckdns"]=1
        prov_err["duckdns"]="No public IPv4 or IPv6 available"
      fi

    elif [ "${prov}" = "freemyip" ]; then
      if [ -z "${Freemyip_Token}" ]; then
        bashio::log.warning "Domain ${domain}: freemyip_token is not configured."
        prov_failed["freemyip"]=1
        prov_err["freemyip"]="auth_error:freemyip_token not configured"
        continue
      fi

      local fmi_ok=false
      if [ -n "${ipv4}" ]; then
        bashio::log.debug "Domain ${domain}: Updating FreeMyIP IPv4: ${ipv4}"
        local fmi_ipv4_resp
        if fmi_ipv4_resp="$(curl_secret_cfg 15 "https://freemyip.com/update?token=${Freemyip_Token}&domain=${domain}&myip=${ipv4}" "" 2>&1)"; then
          bashio::log.debug "Domain ${domain}: FreeMyIP IPv4 response: ${fmi_ipv4_resp}"
          if [[ -n "${fmi_ipv4_resp}" && "${fmi_ipv4_resp}" != ERROR* ]]; then
            fmi_ok=true
          else
            prov_failed["freemyip"]=1
            prov_err["freemyip"]="auth_error:FreeMyIP rejected update (${fmi_ipv4_resp})"
          fi
        else
          prov_failed["freemyip"]=1
          prov_err["freemyip"]="FreeMyIP IPv4 request failed"
        fi
      fi

      if [ -n "${ipv6}" ]; then
        bashio::log.debug "Domain ${domain}: Updating FreeMyIP IPv6: ${ipv6}"
        local fmi_ipv6_resp
        if fmi_ipv6_resp="$(curl_secret_cfg 15 "https://freemyip.com/update?token=${Freemyip_Token}&domain=${domain}&myip=${ipv6}" "" 2>&1)"; then
          bashio::log.debug "Domain ${domain}: FreeMyIP IPv6 response: ${fmi_ipv6_resp}"
          [[ -n "${fmi_ipv6_resp}" && "${fmi_ipv6_resp}" != ERROR* ]] && fmi_ok=true
        else
          if [ "${fmi_ok}" = false ]; then
            prov_failed["freemyip"]=1
            prov_err["freemyip"]="FreeMyIP IPv6 request failed"
          fi
        fi
      fi

      if [ -z "${ipv4}" ] && [ -z "${ipv6}" ]; then
        prov_failed["freemyip"]=1
        prov_err["freemyip"]="No public IPv4 or IPv6 available"
      fi

    else
      if [ -z "${Dynu_Token}" ]; then
        bashio::log.warning "Domain ${domain}: dynu_token is not configured."
        prov_failed["dynu"]=1
        prov_err["dynu"]="auth_error:dynu_token not configured"
        continue
      fi

      if [ -n "${ipv4}" ] || [ -n "${ipv6}" ]; then
        bashio::log.debug "Domain ${domain}: Updating DynuDNS IPv4: ${ipv4} & IPv6: ${ipv6}"
        local dynu_id dynu_payload dynu_ip_resp
        dynu_id="$(get_dynu_domain_id "${domain}" "${Dynu_Token}")"
        if [ $? -eq 0 ] && [ -n "${dynu_id}" ]; then
          dynu_payload="$(jq -n \
            --arg name "${domain}" \
            --arg ipv4 "${ipv4}" \
            --arg ipv6 "${ipv6}" \
            --argjson wc "${WILDCARD}" \
            '{name: $name, ipv4Address: $ipv4, ipv6Address: $ipv6, ipv4WildcardAlias: $wc, ipv6WildcardAlias: $wc}')"
          if dynu_ip_resp="$(curl_secret_cfg 20 "https://api.dynu.com/v2/dns/${dynu_id}" "API-Key: ${Dynu_Token}" \
            -X POST -H "Content-Type: application/json" -d "${dynu_payload}" 2>&1)"; then
            bashio::log.debug "Domain ${domain}: DynuDNS update response: ${dynu_ip_resp}"
          else
            prov_failed["dynu"]=1
            prov_err["dynu"]="DynuDNS IP update request failed"
          fi
        else
          bashio::log.warning "Domain ${domain}: Skipping DynuDNS IP update (failed to resolve Dynu domain ID)."
          prov_failed["dynu"]=1
          prov_err["dynu"]="Failed to resolve DynuDNS domain ID"
        fi
      else
        prov_failed["dynu"]=1
        prov_err["dynu"]="No public IPv4 or IPv6 available"
      fi
    fi
  done

  # Detect simultaneous multi-provider failure (indicates transient local WAN drop, not single provider outage)
  local attempted_count="${#prov_attempted[@]}"
  local failed_count=0
  for prov in "${!prov_attempted[@]}"; do
    if [ "${prov_failed[${prov}]:-0}" -ne 0 ]; then
      failed_count=$((failed_count + 1))
    fi
  done

  local cycle_wan_ok="${wan_ok}"
  if [ "${attempted_count}" -gt 1 ] && [ "${failed_count}" -eq "${attempted_count}" ]; then
    # Check if all failures were non-auth network failures
    local all_network=true
    for prov in "${!prov_attempted[@]}"; do
      if [[ "${prov_err[${prov}]:-}" == auth_error:* ]]; then
        all_network=false
        break
      fi
    done
    if [ "${all_network}" = true ]; then
      bashio::log.warning "All ${attempted_count} DDNS providers failed simultaneously; treating as local WAN glitch (provider health counters preserved)."
      cycle_wan_ok=false
    fi
  fi

  for prov in "${!prov_attempted[@]}"; do
    if [ "${prov_failed[${prov}]:-0}" -eq 0 ]; then
      state_record_provider_result "${prov}" "true" "" "${PROVIDER_FAILURE_THRESHOLD}" "${PROVIDER_RECOVERY_THRESHOLD}" "${cycle_wan_ok}" "${ipv4}" "${ipv6}" "${prov_drifted[${prov}]:-false}"
    else
      state_record_provider_result "${prov}" "false" "${prov_err[${prov}]:-Update failed}" "${PROVIDER_FAILURE_THRESHOLD}" "${PROVIDER_RECOVERY_THRESHOLD}" "${cycle_wan_ok}"
    fi
  done

  if [ "${heartbeat_due}" = true ] && [ "${failed_count}" -eq 0 ]; then
    LAST_DDNS_HEARTBEAT="${now_s}"
  fi

  if [ "${#excluded_domains_array[@]}" -gt 0 ]; then
    state_set_addon_status "degraded"
  else
    state_set_addon_status "idle"
  fi
  flush_and_notify
}

# Return 0 if every currently excluded domain's backing provider has recovered (passed hysteresis)
function all_excluded_providers_recovered() {
  [ "${#excluded_domains_array[@]}" -gt 0 ] || return 1
  local d backing_domain alias_target prov
  for d in "${excluded_domains_array[@]}"; do
    backing_domain="${d#\*.}"
    if [ -f "${OPTIONS_FILE}" ]; then
      alias_target="$(jq -r --arg dom "${backing_domain}" '.aliases[]? | select(.domain == $dom) | .alias // empty' "${OPTIONS_FILE}" 2>/dev/null | head -n 1)"
      [ -n "${alias_target}" ] && backing_domain="${alias_target}"
    fi
    prov="$(provider_for_domain "${backing_domain}")"
    if ! state_is_provider_healthy_for_cert "${prov}"; then
      return 1
    fi
  done
  return 0
}

# Handle a fixed-enum IPC command from mqtt_bridge.py
function handle_ipc_command() {
  local cmd="$1"
  case "${cmd}" in
    FORCE_DDNS)
      bashio::log.info "Executing admin-triggered Force DDNS IP Update..."
      get_public_ip
      run_ddns_updates "true"
      state_set_last_command "force_ddns" "completed" "DDNS update cycle finished"
      flush_and_notify
      ;;
    FORCE_RENEW)
      bashio::log.info "Executing admin-triggered Force Certificate Renewal..."
      if bashio::config.true 'lets_encrypt.accept_terms'; then
        if le_renew "true"; then
          state_set_last_command "force_renew" "completed" "Certificate renewed successfully"
        else
          local rc=$?
          if [ "${rc}" -eq 2 ]; then
            state_set_last_command "force_renew" "rejected_busy" "Renewal already in progress"
          elif [ "${rc}" -ne 3 ]; then
            state_set_last_command "force_renew" "failed" "Certbot renewal failed (live cert preserved)"
          fi
        fi
      else
        state_set_last_command "force_renew" "rejected_disabled" "lets_encrypt.accept_terms is false"
      fi
      flush_and_notify
      ;;
    *)
      bashio::log.warning "Ignoring unknown IPC command token."
      ;;
  esac
}

########################
# main                 #
########################

# Self-heal if a previous crash left a live cert/key missing while a .bak exists
recover_missing_certs_from_backup

# Ensure persistent Let's Encrypt and runtime IPC directories exist
mkdir -p "${LE_DIR}" "${LE_WORK_DIR}" "${LE_LOGS_DIR}" "${IPC_DIR}"
chmod 700 "${LE_DIR}" "${IPC_DIR}" 2>/dev/null || true
rm -f "${CMD_FIFO}"
mkfifo -m 600 "${CMD_FIFO}"
# Keep FIFO open read-write on FD 8 so `read -t` blocks cleanly without immediate EOF
exec 8<>"${CMD_FIFO}"

# Initialize state (pruning any removed providers/domains) & restore persisted excluded domains
get_domains_arrays
state_init "${STATE_FILE}" "${OPTIONS_FILE}" "${ADDON_VERSION}"
excluded_domains_array=()
while IFS= read -r _persisted_excl; do
  [ -n "${_persisted_excl}" ] && excluded_domains_array+=("${_persisted_excl}")
done < <(state_get_persisted_excluded_domains "${domains_array[@]}")

# Initial public IP and certificate inspection
get_public_ip
bashio::log.info "Initial IPv4: ${ipv4:-unavailable}"
bashio::log.info "Initial IPv6: ${ipv6:-unavailable}"

refresh_cert_cache --force
sync_cert_state
flush_and_notify

# Launch zero-permission MQTT bridge if enabled
ensure_mqtt_bridge

if cert_matches_domain_list "${domains_array[@]}" && ! is_staging_mismatch; then
  bashio::log.info "Current certificate in ${CERT_DIR} matches configured domains."
  get_month_epoch
  if [ "${expiry_epoch}" -ge "${one_month}" ]; then
    bashio::log.info "Current certificate is valid for more than 30 days; renewal not needed yet."
  else
    bashio::log.info "Current certificate expires within 30 days; renewal will run shortly."
  fi
else
  bashio::log.warning "Certificate renewal is required (missing cert, domain change, or staging change)."
fi

# Main DDNS + resilient certificate renewal + instant IPC command loop
while true; do
  ensure_mqtt_bridge
  get_public_ip
  run_ddns_updates "false"

  # Update cached cert state (only parses disk if mtime:size changed; updates days_remaining at most once/day)
  refresh_cert_cache
  sync_cert_state
  flush_and_notify

  now="$(date +%s)"
  elapsed=$((now - LE_UPDATE))
  bashio::log.debug "Time now: ${now}, last cert attempt: ${LE_UPDATE} (elapsed: ${elapsed}s)"

  if bashio::config.true 'lets_encrypt.accept_terms'; then
    # Check for degraded auto-healing: previously excluded domains are now all healthy again!
    auto_heal_due=false
    if all_excluded_providers_recovered \
       && [ $((now - LAST_DEGRADED_RECOVERY_ATTEMPT)) -ge "${RECOVERY_EXPAND_COOLDOWN}" ]; then
      if [ "${STAGING}" = true ] || budget_can_issue_prod "${RENEWAL_HISTORY_FILE}" "${now}" "${PROD_WEEKLY_BUDGET}"; then
        bashio::log.info "All previously unhealthy providers have recovered; scheduling automatic certificate expansion back to full SAN list."
        LAST_DEGRADED_RECOVERY_ATTEMPT="${now}"
        auto_heal_due=true
      fi
    fi

    if [ "${auto_heal_due}" = true ] || [ "${LE_UPDATE}" -eq 0 ] || [ "${elapsed}" -ge "${RENEW_CHECK_INTERVAL}" ]; then
      bashio::log.debug "Running scheduled certificate check/renewal..."
      le_renew "false"
    elif [ "${LE_UPDATE_SUCCESS}" = false ] && [ "${elapsed}" -ge "${RENEW_RETRY_INTERVAL}" ]; then
      bashio::log.warning "Retrying failed certificate renewal after 3-hour backoff..."
      le_renew "false"
    fi
  fi

  bashio::log.debug "Waiting up to ${WAIT_TIME}s (or instant MQTT command)..."
  ipc_cmd=""
  if IFS= read -r -t "${WAIT_TIME}" ipc_cmd <&8; then
    [ -n "${ipc_cmd}" ] && handle_ipc_command "${ipc_cmd}"
  fi
done
