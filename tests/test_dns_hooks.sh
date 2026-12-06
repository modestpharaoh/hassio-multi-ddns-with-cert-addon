#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="${ROOT_DIR}/multi-ddns-with-cert/app"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

mkdir -p "${TMPDIR}/bin"

cat <<EOF > "${TMPDIR}/bin/sleep"
#!/usr/bin/env bash
echo "sleep \$*" >> "${TMPDIR}/sleeps.log"
EOF
chmod +x "${TMPDIR}/bin/sleep"

cat <<EOF > "${TMPDIR}/bin/curl"
#!/usr/bin/env bash
echo "argv: \$*" >> "${TMPDIR}/curls_argv.log"
stdin_cfg=""
if [[ " \$* " == *" -K - "* ]]; then
  stdin_cfg="\$(cat)"
fi
combined="\$* \${stdin_cfg}"
echo "curl \${combined}" >> "${TMPDIR}/curls.log"
if [[ "\${combined}" == *"duckdns.org/update"* ]]; then
  echo "OK"
elif [[ "\${combined}" == *"freemyip.com/update"* ]]; then
  echo "OK"
elif [[ "\${combined}" == *"api.dynu.com/v2/dns"* && "\${combined}" == *"GET"* && "\${combined}" != *"/record"* ]]; then
  echo '{"domains":[{"id":4242,"name":"stargate-hans.freeddns.org"}]}'
elif [[ "\${combined}" == *"api.dynu.com/v2/dns/4242/record"* && "\${combined}" == *"GET"* ]]; then
  echo '{"dnsRecords":[{"id":99,"recordType":"TXT","nodeName":"_acme-challenge"},{"id":100,"recordType":"TXT","nodeName":"@"}]}'
else
  echo '{"statusCode":200}'
fi
EOF
chmod +x "${TMPDIR}/bin/curl"

cat <<EOF > "${TMPDIR}/bin/dig"
#!/usr/bin/env bash
args="\$*"
if [[ "\${args}" == *" NS "* ]]; then
  if [[ "\${args}" == *"freeddns.org"* && "\${args}" != *"stargate-hans.freeddns.org"* ]]; then
    printf 'ns1.dynu.com.\nns2.dynu.com.\n'
  elif [[ "\${args}" == *"duckdns.org"* && "\${args}" != *"stargate-hans.duckdns.org"* ]]; then
    printf 'ns1.duckdns.org.\nns2.duckdns.org.\n'
  elif [[ "\${args}" == *"freemyip.com"* && "\${args}" != *"stargate-hans.freemyip.com"* ]]; then
    printf 'ns-1.freemyip.com.\nns-2.freemyip.com.\n'
  fi
  exit 0
fi
if [[ "\${args}" == *" TXT "* ]]; then
  echo "dig \${args}" >> "${TMPDIR}/txt_digs.log"
  count_file="${TMPDIR}/txt_calls"
  c=\$(cat "\${count_file}" 2>/dev/null || echo 0)
  c=\$((c + 1))
  echo "\${c}" > "\${count_file}"
  # Simulate ns2.dynu.com lagging on first pass while ns1.dynu.com succeeds immediately
  if [ "\${c}" -le 2 ] && [[ "\${args}" == *"@ns2.dynu.com"* ]]; then
    echo ""
  elif [[ "\${args}" == *"stargate-hans.duckdns.org"* ]]; then
    echo "\"duck-token-111\""
  elif [[ "\${args}" == *"stargate-hans.freemyip.com"* ]]; then
    echo "\"fmi-token-333\""
  else
    echo "\"expected-acme-token-123\""
  fi
fi
EOF
chmod +x "${TMPDIR}/bin/dig"

export PATH="${TMPDIR}/bin:${PATH}"

echo "[test_dns_hooks] 1. DynuDNS authoritative-only sticky quorum & poisoned LOG_LEVEL=debug immunity"
rm -f "${TMPDIR}/txt_calls" "${TMPDIR}/auth.queue"
: > "${TMPDIR}/sleeps.log"
: > "${TMPDIR}/txt_digs.log"
LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
  AUTH_CHALLENGE_QUEUE="${TMPDIR}/auth.queue" \
  Dynu_Token="dynu-secret" \
  CERTBOT_DOMAIN="stargate-hans.freeddns.org" CERTBOT_VALIDATION="expected-acme-token-123" \
  "${APP_DIR}/auth_script.sh" >/dev/null 2>"${TMPDIR}/dynu.err"
test ! -s "${TMPDIR}/dynu.err"
test ! -f "${TMPDIR}/auth.queue"
grep -q "sleep 15" "${TMPDIR}/sleeps.log"
grep -q "sleep 5" "${TMPDIR}/sleeps.log"
grep -q "sleep 30" "${TMPDIR}/sleeps.log"
# Authoritative-only: must NEVER query 1.1.1.1 or 8.8.8.8 for TXT verification
! grep -qE '@1\.1\.1\.1|@8\.8\.8\.8' "${TMPDIR}/txt_digs.log"
# Sticky quorum: pass 1 queries ns1 (ok) + ns2 (miss), pass 2 queries ONLY ns2 (ok) => 3 TXT queries total
test "$(cat "${TMPDIR}/txt_calls")" -eq 3

LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
  Dynu_Token="dynu-secret" \
  CERTBOT_DOMAIN="stargate-hans.freeddns.org" CERTBOT_VALIDATION="expected-acme-token-123" \
  "${APP_DIR}/cleanup_script.sh" >/dev/null 2>"${TMPDIR}/dynu_clean.err"
test ! -s "${TMPDIR}/dynu_clean.err"
grep -q "DELETE.*https://api.dynu.com/v2/dns/4242/record/99" "${TMPDIR}/curls.log"
! grep -q "DELETE.*https://api.dynu.com/v2/dns/4242/record/100" "${TMPDIR}/curls.log"

echo "[test_dns_hooks] 2. Batched multi-provider auth via CERTBOT_REMAINING_CHALLENGES (single delay & settle)"
rm -f "${TMPDIR}/txt_calls" "${TMPDIR}/auth.queue"
: > "${TMPDIR}/sleeps.log"
: > "${TMPDIR}/txt_digs.log"

# Challenge 1/3 (remaining=2): DuckDNS -> deploys TXT and returns immediately without sleeping or polling
LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
  AUTH_CHALLENGE_QUEUE="${TMPDIR}/auth.queue" \
  Duck_Token="duck-secret" \
  CERTBOT_DOMAIN="stargate-hans.duckdns.org" CERTBOT_VALIDATION="duck-token-111" CERTBOT_REMAINING_CHALLENGES=2 \
  "${APP_DIR}/auth_script.sh" >/dev/null 2>"${TMPDIR}/batch1.err"
test ! -s "${TMPDIR}/batch1.err"
test ! -s "${TMPDIR}/sleeps.log"
test ! -s "${TMPDIR}/txt_digs.log"

# Challenge 2/3 (remaining=1): DynuDNS -> deploys TXT and returns immediately without sleeping or polling
LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
  AUTH_CHALLENGE_QUEUE="${TMPDIR}/auth.queue" \
  Dynu_Token="dynu-secret" \
  CERTBOT_DOMAIN="stargate-hans.freeddns.org" CERTBOT_VALIDATION="expected-acme-token-123" CERTBOT_REMAINING_CHALLENGES=1 \
  "${APP_DIR}/auth_script.sh" >/dev/null 2>"${TMPDIR}/batch2.err"
test ! -s "${TMPDIR}/batch2.err"
test ! -s "${TMPDIR}/sleeps.log"
test ! -s "${TMPDIR}/txt_digs.log"

# Challenge 3/3 (remaining=0): FreeMyIP -> deploys TXT, then verifies ALL 3 domains in one batched window
LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
  AUTH_CHALLENGE_QUEUE="${TMPDIR}/auth.queue" \
  Freemyip_Token="fmi-secret" \
  CERTBOT_DOMAIN="stargate-hans.freemyip.com" CERTBOT_VALIDATION="fmi-token-333" CERTBOT_REMAINING_CHALLENGES=0 \
  "${APP_DIR}/auth_script.sh" >/dev/null 2>"${TMPDIR}/batch3.err"
test ! -s "${TMPDIR}/batch3.err"
test ! -f "${TMPDIR}/auth.queue"
# Exactly ONE 15s initial delay and ONE 30s settle wait across all 3 providers
test "$(grep -c '^sleep 15$' "${TMPDIR}/sleeps.log")" -eq 1
test "$(grep -c '^sleep 30$' "${TMPDIR}/sleeps.log")" -eq 1
# All 3 providers verified against their authoritative nameservers only
! grep -qE '@1\.1\.1\.1|@8\.8\.8\.8' "${TMPDIR}/txt_digs.log"
grep -q "@ns1.duckdns.org _acme-challenge.stargate-hans.duckdns.org" "${TMPDIR}/txt_digs.log"
grep -q "@ns1.dynu.com _acme-challenge.stargate-hans.freeddns.org" "${TMPDIR}/txt_digs.log"
grep -q "@ns-1.freemyip.com _acme-challenge.stargate-hans.freemyip.com" "${TMPDIR}/txt_digs.log"

echo "[test_dns_hooks] 3. DuckDNS & FreeMyIP cleanup (txt=null)"
for dom in "stargate-hans.duckdns.org" "stargate-hans.freemyip.com"; do
  LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
    Duck_Token="duck-secret" Freemyip_Token="fmi-secret" \
    CERTBOT_DOMAIN="${dom}" CERTBOT_VALIDATION="expected-acme-token-123" \
    "${APP_DIR}/cleanup_script.sh" >/dev/null 2>"${TMPDIR}/clean_${dom}.err"
  test ! -s "${TMPDIR}/clean_${dom}.err"
done
grep -q "freemyip.com/update?token=fmi-secret&domain=stargate-hans.freemyip.com&txt=null" "${TMPDIR}/curls.log"
# Security check: NO secret token ever appeared in curl CLI arguments (ps aux safe!)
! grep -qE "duck-secret|dynu-secret|fmi-secret" "${TMPDIR}/curls_argv.log"

echo "[test_dns_hooks] 4. Live DNS A-record drift detection (domain_ip_drifted)"
cat <<'EOF' > "${TMPDIR}/bin/dig"
#!/usr/bin/env bash
args="$*"
if [[ "${args}" == *" A "* ]]; then
  if [[ "${args}" == *"matched.duckdns.org"* ]]; then
    echo "203.0.113.10"
  elif [[ "${args}" == *"drifted.duckdns.org"* ]]; then
    echo "198.51.100.99"
  fi
fi
EOF
chmod +x "${TMPDIR}/bin/dig"

# shellcheck source=../multi-ddns-with-cert/app/api_lib.sh
source "${APP_DIR}/api_lib.sh"
if domain_ip_drifted "matched.duckdns.org" "203.0.113.10" ""; then
  echo "FAIL: matched.duckdns.org should NOT be reported as drifted"
  exit 1
fi
domain_ip_drifted "drifted.duckdns.org" "203.0.113.10" "" >/dev/null 2>&1

echo "PASS: test_dns_hooks.sh"
