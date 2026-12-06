#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="${ROOT_DIR}/multi-ddns-with-cert/app"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

# shellcheck source=../multi-ddns-with-cert/app/state_lib.sh
source "${APP_DIR}/state_lib.sh"

echo "[test_provider_health] 1. Token & query-string sanitization"
sanitized="$(sanitize_error_msg "curl failed for https://www.duckdns.org/update?domains=foo&token=super-secret-123&ip=1.2.3.4 API-Key: my-dynu-key")"
[[ "${sanitized}" != *"super-secret-123"* ]]
[[ "${sanitized}" != *"my-dynu-key"* ]]
[[ "${sanitized}" == *"[REDACTED]"* ]]

echo "[test_provider_health] 2. State init & pruning removed providers"
cat <<'EOF' > "${TMPDIR}/options.json"
{
  "domains": [
    "my.duckdns.org",
    "*.my.duckdns.org",
    "my.freeddns.org",
    "*.my.freeddns.org",
    "my.freemyip.com",
    "*.my.freemyip.com"
  ],
  "aliases": [
    {"domain": "ha.example.com", "alias": "my.freemyip.com"}
  ]
}
EOF

state_init "${TMPDIR}/state.json" "${TMPDIR}/options.json" "4.0.0"
test -f "${TMPDIR}/state.json"
test "$(stat -c '%a' "${TMPDIR}/state.json")" = "600"
test "$(state_get_provider_status duckdns)" = "healthy"
test "$(state_get_provider_status dynu)" = "healthy"
test "$(state_get_provider_status freemyip)" = "healthy"

echo "[test_provider_health] 3. Write-on-change avoids redundant disk writes"
if state_flush_if_changed; then
  echo "FAIL: Expected state_flush_if_changed to return 1 when state unchanged"
  exit 1
fi

echo "[test_provider_health] 4. Failure thresholds (healthy -> degraded -> unhealthy) & WAN protection"
# WAN offline must NOT penalize providers
state_record_provider_result "freemyip" "false" "timeout" 3 3 "false"
test "$(state_get_provider_status freemyip)" = "healthy"

# Single-provider failures with WAN online
state_record_provider_result "freemyip" "false" "timeout 1" 3 3 "true"
test "$(state_get_provider_status freemyip)" = "degraded"
state_is_provider_healthy_for_cert "freemyip"

state_record_provider_result "freemyip" "false" "timeout 2" 3 3 "true"
test "$(state_get_provider_status freemyip)" = "degraded"

state_record_provider_result "freemyip" "false" "timeout 3" 3 3 "true"
test "$(state_get_provider_status freemyip)" = "unhealthy"
if state_is_provider_healthy_for_cert "freemyip"; then
  echo "FAIL: unhealthy provider must be excluded from cert"
  exit 1
fi

echo "[test_provider_health] 5. Coordinated exclusion of base + wildcard + CNAME alias"
all_cfg=(
  "my.duckdns.org" "*.my.duckdns.org"
  "my.freeddns.org" "*.my.freeddns.org"
  "my.freemyip.com" "*.my.freemyip.com"
  "ha.example.com"
)
compute_effective_domains "true" "${TMPDIR}/options.json" "${all_cfg[@]}"
test "${#effective_domains_array[@]}" -eq 4
test "${#excluded_domains_array[@]}" -eq 3
printf '%s\n' "${excluded_domains_array[@]}" | grep -Fxq "my.freemyip.com"
printf '%s\n' "${excluded_domains_array[@]}" | grep -Fxq "*.my.freemyip.com"
printf '%s\n' "${excluded_domains_array[@]}" | grep -Fxq "ha.example.com"

echo "[test_provider_health] 6. Recovery hysteresis (requires 3 consecutive successes)"
state_record_provider_result "freemyip" "true" "" 3 3 "true"
test "$(state_get_provider_status freemyip)" = "recovering"
! state_is_provider_healthy_for_cert "freemyip"

state_record_provider_result "freemyip" "true" "" 3 3 "true"
test "$(state_get_provider_status freemyip)" = "recovering"
! state_is_provider_healthy_for_cert "freemyip"

state_record_provider_result "freemyip" "true" "" 3 3 "true"
test "$(state_get_provider_status freemyip)" = "healthy"
state_is_provider_healthy_for_cert "freemyip"

echo "[test_provider_health] 7. Removing a provider from options.json prunes it cleanly (never degraded)"
cat <<'EOF' > "${TMPDIR}/options_removed.json"
{
  "domains": [
    "my.duckdns.org",
    "*.my.duckdns.org",
    "my.freeddns.org",
    "*.my.freeddns.org"
  ],
  "aliases": []
}
EOF
state_flush_if_changed || true
state_init "${TMPDIR}/state.json" "${TMPDIR}/options_removed.json" "4.0.0"
test "$(state_get_provider_status freemyip)" = "unconfigured"
compute_effective_domains "true" "${TMPDIR}/options_removed.json" "my.duckdns.org" "*.my.duckdns.org" "my.freeddns.org" "*.my.freeddns.org"
test "${#excluded_domains_array[@]}" -eq 0
test "${#effective_domains_array[@]}" -eq 4

echo "[test_provider_health] 8. last_change only updates on actual IP change or DNS drift (zero heartbeat churn)"
# First successful push initializes last_change
state_record_provider_result "duckdns" "true" "" 3 3 "true" "203.0.113.10" "" "false"
state_flush_if_changed || true
first_change="$(jq -r '.providers.duckdns.last_change' "${TMPDIR}/state.json")"
test -n "${first_change}" && test "${first_change}" != "null"

# Routine heartbeats with SAME IP (after hysteresis cap) must NOT change last_change or rewrite state.json
state_record_provider_result "duckdns" "true" "" 3 3 "true" "203.0.113.10" "" "false"
state_record_provider_result "duckdns" "true" "" 3 3 "true" "203.0.113.10" "" "false"
state_flush_if_changed || true
if state_flush_if_changed; then
  echo "FAIL: Expected steady-state heartbeat to avoid disk rewrite"
  exit 1
fi
state_record_provider_result "duckdns" "true" "" 3 3 "true" "203.0.113.10" "" "false"
if state_flush_if_changed; then
  echo "FAIL: Expected repeated healthy heartbeat with same IP to produce zero state diff"
  exit 1
fi
test "$(jq -r '.providers.duckdns.last_change' "${TMPDIR}/state.json")" = "${first_change}"

# Actual IP change updates last_ipv4 and triggers state write
state_record_provider_result "duckdns" "true" "" 3 3 "true" "198.51.100.77" "" "false"
state_flush_if_changed
test "$(jq -r '.providers.duckdns.last_ipv4' "${TMPDIR}/state.json")" = "198.51.100.77"

echo "[test_provider_health] 9. 7-day rolling production issuance budget"
now_s=1800000000
old_s=$((now_s - 700000))
printf '[%s]\n' "${old_s}" > "${TMPDIR}/history.json"
test "$(budget_prune_and_count "${TMPDIR}/history.json" "${now_s}")" -eq 0
budget_can_issue_prod "${TMPDIR}/history.json" "${now_s}" 3

budget_record_issuance "${TMPDIR}/history.json" "${now_s}"
budget_record_issuance "${TMPDIR}/history.json" "$((now_s + 10))"
budget_record_issuance "${TMPDIR}/history.json" "$((now_s + 20))"
test "$(budget_prune_and_count "${TMPDIR}/history.json" "$((now_s + 30))")" -eq 3
if budget_can_issue_prod "${TMPDIR}/history.json" "$((now_s + 30))" 3; then
  echo "FAIL: Expected 7-day budget to block 4th production issuance"
  exit 1
fi

echo "PASS: test_provider_health.sh"
