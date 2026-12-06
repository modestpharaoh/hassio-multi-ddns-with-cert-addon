#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="${ROOT_DIR}/multi-ddns-with-cert/app"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

mkdir -p "${TMPDIR}/ssl" "${TMPDIR}/le/live/hass-cert" "${TMPDIR}/data" "${TMPDIR}/run"

# Generate a real OpenSSL SAN cert with 3 providers + wildcards (valid 60 days)
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "${TMPDIR}/le/live/hass-cert/privkey.pem" \
  -out "${TMPDIR}/le/live/hass-cert/fullchain.pem" \
  -days 60 -subj "/CN=my.duckdns.org" \
  -addext "subjectAltName=DNS:my.duckdns.org,DNS:*.my.duckdns.org,DNS:my.ddnsfree.com,DNS:*.my.ddnsfree.com,DNS:my.freemyip.com,DNS:*.my.freemyip.com" \
  2>/dev/null

echo "[test_cert_lifecycle] 1. Atomic deploy_hook.sh & .bak backups"
LOG_LEVEL="debug" ADDON_LOG_LEVEL="info" \
  CERT_DIR="${TMPDIR}/ssl" CERTFILE="fullchain.pem" KEYFILE="privkey.pem" \
  RENEWED_LINEAGE="${TMPDIR}/le/live/hass-cert" \
  "${APP_DIR}/deploy_hook.sh" >/dev/null 2>"${TMPDIR}/deploy.err"
test ! -s "${TMPDIR}/deploy.err"
test -f "${TMPDIR}/ssl/fullchain.pem"
test -f "${TMPDIR}/ssl/privkey.pem"

# Second deploy produces .bak backups
LOG_LEVEL="debug" ADDON_LOG_LEVEL="info" \
  CERT_DIR="${TMPDIR}/ssl" CERTFILE="fullchain.pem" KEYFILE="privkey.pem" \
  RENEWED_LINEAGE="${TMPDIR}/le/live/hass-cert" \
  "${APP_DIR}/deploy_hook.sh" >/dev/null 2>"${TMPDIR}/deploy.err"
test ! -s "${TMPDIR}/deploy.err"
test -f "${TMPDIR}/ssl/fullchain.pem.bak"
test -f "${TMPDIR}/ssl/privkey.pem.bak"
test "$(stat -c '%a' "${TMPDIR}/ssl/privkey.pem")" = "600"
test "$(stat -c '%a' "${TMPDIR}/ssl/privkey.pem.bak")" = "600"

# Path traversal in CERTFILE / KEYFILE must be rejected
if CERT_DIR="${TMPDIR}/ssl" CERTFILE="../evil.pem" KEYFILE="privkey.pem" \
  RENEWED_LINEAGE="${TMPDIR}/le/live/hass-cert" \
  "${APP_DIR}/deploy_hook.sh" >/dev/null 2>&1; then
  echo "FAIL: Expected deploy_hook.sh to reject path traversal filename"
  exit 1
fi

echo "[test_cert_lifecycle] 2. Self-healing recovery, stat-cached cert parsing & degraded renewal guards"
cat <<'EOF' > "${TMPDIR}/options.json"
{
  "domains": [
    "my.duckdns.org", "*.my.duckdns.org",
    "my.ddnsfree.com", "*.my.ddnsfree.com",
    "my.freemyip.com", "*.my.freemyip.com"
  ],
  "aliases": []
}
EOF

rm -f "${TMPDIR}/ssl/privkey.pem"

(
  set -u
  bashio::log.level() { :; }
  bashio::log.debug() { :; }
  bashio::log.info() { :; }
  bashio::log.warning() { :; }
  bashio::log.error() { :; }

  # shellcheck source=../multi-ddns-with-cert/app/state_lib.sh
  source "${APP_DIR}/state_lib.sh"

  ADDON_VERSION="4.0.0"
  CERT_DIR="${TMPDIR}/ssl"
  CERTFILE="fullchain.pem"
  KEYFILE="privkey.pem"
  LE_DIR="${TMPDIR}/le"
  LE_WORK_DIR="${TMPDIR}/le/work"
  LE_LOGS_DIR="${TMPDIR}/le/logs"
  STATE_FILE="${TMPDIR}/data/state.json"
  RENEWAL_HISTORY_FILE="${TMPDIR}/data/renewal_history.json"
  OPTIONS_FILE="${TMPDIR}/options.json"
  RENEW_LOCK_FILE="${TMPDIR}/run/renew.lock"
  AUTH_CHALLENGE_QUEUE="${TMPDIR}/run/auth_challenges.queue"
  CERT_NAME="hass-cert"
  STAGING=false
  LE_EMAIL=""
  UNHEALTHY_PROVIDER_POLICY="grace_then_skip"
  DEGRADED_GRACE_DAYS=7
  PROVIDER_FAILURE_THRESHOLD=3
  PROVIDER_RECOVERY_THRESHOLD=3
  PROD_WEEKLY_BUDGET=3
  WILDCARD_EXPAND_DELAY=0
  CERTBOT_TRANSIENT_RETRY_DELAY=0
  LE_UPDATE=0
  LE_UPDATE_SUCCESS=false
  MQTT_BRIDGE_PID=""
  _CERT_CACHE_FINGERPRINT=""
  cert_domains_array=()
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
  is_staging=0
  expiry_epoch=0
  expiry_iso=""
  one_month=0

  eval "$(awk '/^function /,/^}$/' "${APP_DIR}/run.sh")"

  # Self-heal missing privkey.pem
  recover_missing_certs_from_backup
  test -f "${CERT_DIR}/${KEYFILE}"

  get_domains_arrays
  state_init "${STATE_FILE}" "${OPTIONS_FILE}" "${ADDON_VERSION}"

  # Verify stat-cached cert parsing avoids redundant openssl calls
  : > "${TMPDIR}/openssl.log"
  real_openssl="$(command -v openssl)"
  openssl() {
    echo "call" >> "${TMPDIR}/openssl.log"
    "${real_openssl}" "$@"
  }

  refresh_cert_cache
  first_calls="$(wc -l < "${TMPDIR}/openssl.log")"
  test "${first_calls}" -gt 0
  refresh_cert_cache
  test "$(wc -l < "${TMPDIR}/openssl.log")" -eq "${first_calls}"

  cert_matches_domain_list "${domains_array[@]}"

  # Simulate FreeMyIP becoming unhealthy while cert still has ~60 days (>7d grace) -> should skip without calling certbot
  state_record_provider_result "freemyip" "false" "timeout" 3 3 "true"
  state_record_provider_result "freemyip" "false" "timeout" 3 3 "true"
  state_record_provider_result "freemyip" "false" "timeout" 3 3 "true"
  test "$(state_get_provider_status freemyip)" = "unhealthy"

  certbot_invocations=0
  certbot() {
    certbot_invocations=$((certbot_invocations + 1))
    return 0
  }

  le_renew "false"
  test "${certbot_invocations}" -eq 0

  # Force renewal with FreeMyIP unhealthy -> degraded renewal excludes FreeMyIP (runs only DuckDNS + Dynu)
  UNHEALTHY_PROVIDER_POLICY="grace_then_skip"
  certbot_args_seen=""
  certbot() {
    certbot_invocations=$((certbot_invocations + 1))
    certbot_args_seen="$*"
    return 0
  }

  le_renew "true"
  test "${certbot_invocations}" -eq 2
  [[ "${certbot_args_seen}" == *"my.duckdns.org"* ]]
  [[ "${certbot_args_seen}" == *"my.ddnsfree.com"* ]]
  [[ "${certbot_args_seen}" != *"freemyip.com"* ]]
  test "${#excluded_domains_array[@]}" -eq 2
  test "$(jq -r '.certificate.status' "${STATE_FILE}")" = "degraded"

  # Simulate all providers unhealthy -> Certbot MUST NOT be called, live cert preserved
  state_record_provider_result "duckdns" "false" "timeout" 3 3 "true"
  state_record_provider_result "duckdns" "false" "timeout" 3 3 "true"
  state_record_provider_result "duckdns" "false" "timeout" 3 3 "true"
  state_record_provider_result "dynu" "false" "timeout" 3 3 "true"
  state_record_provider_result "dynu" "false" "timeout" 3 3 "true"
  state_record_provider_result "dynu" "false" "timeout" 3 3 "true"

  certbot_invocations=0
  set +e
  le_renew "true"
  rc=$?
  set -e
  test "${rc}" -ne 0
  test "${certbot_invocations}" -eq 0
  test -f "${CERT_DIR}/${CERTFILE}"
  test -f "${CERT_DIR}/${KEYFILE}"

  # Verify transient ACME RemoteDisconnected triggers a single retry EVEN when older log entries contain acme:error:unauthorized!
  mkdir -p "${LE_LOGS_DIR}"
  printf "2026-12-01 old run: urn:ietf:params:acme:error:unauthorized :: old error\n" > "${LE_LOGS_DIR}/letsencrypt.log"
  certbot_invocations=0
  certbot() {
    certbot_invocations=$((certbot_invocations + 1))
    if [ "${certbot_invocations}" -eq 1 ]; then
      printf "requests.exceptions.ConnectionError: ('Connection aborted.', RemoteDisconnected('Remote end closed connection without response'))\n" >> "${LE_LOGS_DIR}/letsencrypt.log"
      return 1
    fi
    printf "Successfully received certificate.\n" >> "${LE_LOGS_DIR}/letsencrypt.log"
    return 0
  }
  run_certbot_cmd certonly --dry-run
  test "${certbot_invocations}" -eq 2

  # Verify ACME rate-limit errors in the NEW slice are NEVER retried
  certbot_invocations=0
  certbot() {
    certbot_invocations=$((certbot_invocations + 1))
    printf "urn:ietf:params:acme:error:rateLimited :: too many certificates\n" >> "${LE_LOGS_DIR}/letsencrypt.log"
    return 1
  }
  set +e
  run_certbot_cmd certonly --dry-run
  rc=$?
  set -e
  test "${rc}" -ne 0
  test "${certbot_invocations}" -eq 1
)

echo "PASS: test_cert_lifecycle.sh"
