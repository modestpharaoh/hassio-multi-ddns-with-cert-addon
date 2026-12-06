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
echo "curl \$*" >> "${TMPDIR}/curls.log"
args="\$*"
if [[ "\${args}" == *"duckdns.org/update"* ]]; then
  echo "OK"
elif [[ "\${args}" == *"freemyip.com/update"* ]]; then
  echo "OK"
elif [[ "\${args}" == *"api.dynu.com/v2/dns"* && "\${args}" == *"GET"* && "\${args}" != *"/record"* ]]; then
  echo '{"domains":[{"id":4242,"name":"stargate-hans.freeddns.org"}]}'
elif [[ "\${args}" == *"api.dynu.com/v2/dns/4242/record"* && "\${args}" == *"GET"* ]]; then
  echo '{"dnsRecords":[{"id":99,"recordType":"TXT","nodeName":"_acme-challenge"},{"id":100,"recordType":"TXT","nodeName":"@"}]}'
else
  echo '{"statusCode":200}'
fi
EOF
chmod +x "${TMPDIR}/bin/curl"

cat <<EOF > "${TMPDIR}/bin/dig"
#!/usr/bin/env bash
args="\$*"
if [[ "\${args}" == *" CNAME "* ]]; then
  exit 0
fi
if [[ "\${args}" == *" NS "* ]]; then
  if [[ "\${args}" == *"freeddns.org"* && "\${args}" != *"stargate-hans.freeddns.org"* ]]; then
    printf 'ns1.dynu.com.\nns2.dynu.com.\n'
  fi
  exit 0
fi
if [[ "\${args}" == *" TXT "* ]]; then
  count_file="${TMPDIR}/txt_calls"
  c=\$(cat "\${count_file}" 2>/dev/null || echo 0)
  c=\$((c + 1))
  echo "\${c}" > "\${count_file}"
  if [ "\${c}" -le 4 ] && [[ "\${args}" == *"@8.8.8.8"* || "\${args}" == *"@ns2.dynu.com"* ]]; then
    echo ""
  else
    echo "\"expected-acme-token-123\""
  fi
fi
EOF
chmod +x "${TMPDIR}/bin/dig"

export PATH="${TMPDIR}/bin:${PATH}"

echo "[test_dns_hooks] 1. DynuDNS strict multi-server quorum & poisoned LOG_LEVEL=debug immunity"
rm -f "${TMPDIR}/txt_calls"
: > "${TMPDIR}/sleeps.log"
LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
  Dynu_Token="dynu-secret" \
  CERTBOT_DOMAIN="stargate-hans.freeddns.org" CERTBOT_VALIDATION="expected-acme-token-123" \
  "${APP_DIR}/auth_script.sh" >/dev/null 2>"${TMPDIR}/dynu.err"
test ! -s "${TMPDIR}/dynu.err"
grep -q "sleep 15" "${TMPDIR}/sleeps.log"
grep -q "sleep 10" "${TMPDIR}/sleeps.log"
grep -q "sleep 45" "${TMPDIR}/sleeps.log"
test "$(cat "${TMPDIR}/txt_calls")" -eq 8

LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
  Dynu_Token="dynu-secret" \
  CERTBOT_DOMAIN="stargate-hans.freeddns.org" CERTBOT_VALIDATION="expected-acme-token-123" \
  "${APP_DIR}/cleanup_script.sh" >/dev/null 2>"${TMPDIR}/dynu_clean.err"
test ! -s "${TMPDIR}/dynu_clean.err"
grep -q "DELETE https://api.dynu.com/v2/dns/4242/record/99" "${TMPDIR}/curls.log"
! grep -q "DELETE https://api.dynu.com/v2/dns/4242/record/100" "${TMPDIR}/curls.log"

echo "[test_dns_hooks] 2. DuckDNS & FreeMyIP auth + cleanup (txt=null)"
for dom in "stargate-hans.duckdns.org" "stargate-hans.freemyip.com"; do
  rm -f "${TMPDIR}/txt_calls"
  : > "${TMPDIR}/sleeps.log"
  LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
    Duck_Token="duck-secret" Freemyip_Token="fmi-secret" \
    CERTBOT_DOMAIN="${dom}" CERTBOT_VALIDATION="expected-acme-token-123" \
    "${APP_DIR}/auth_script.sh" >/dev/null 2>"${TMPDIR}/auth_${dom}.err"
  test ! -s "${TMPDIR}/auth_${dom}.err"
  grep -q "sleep 15" "${TMPDIR}/sleeps.log"
  grep -q "sleep 45" "${TMPDIR}/sleeps.log"

  LOG_LEVEL="debug" ADDON_LOG_LEVEL="debug" \
    Duck_Token="duck-secret" Freemyip_Token="fmi-secret" \
    CERTBOT_DOMAIN="${dom}" CERTBOT_VALIDATION="expected-acme-token-123" \
    "${APP_DIR}/cleanup_script.sh" >/dev/null 2>"${TMPDIR}/clean_${dom}.err"
  test ! -s "${TMPDIR}/clean_${dom}.err"
done
grep -q "freemyip.com/update?token=fmi-secret&domain=stargate-hans.freemyip.com&txt=null" "${TMPDIR}/curls.log"

echo "[test_dns_hooks] 3. Live DNS A-record drift detection (domain_ip_drifted)"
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
