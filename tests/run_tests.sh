#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "=== 1. Shell syntax checks (bash -n) ==="
bash -n "${ROOT_DIR}"/multi-ddns-with-cert/app/*.sh
bash -n "${ROOT_DIR}"/tests/*.sh
echo "PASS: bash -n"

echo "=== 2. JSON manifest validation (jq) ==="
jq empty \
  "${ROOT_DIR}/repository.json" \
  "${ROOT_DIR}/multi-ddns-with-cert/config.json" \
  "${ROOT_DIR}/multi-ddns-with-cert/build.json"
echo "PASS: JSON manifests valid"

echo "=== 3. ShellCheck (if installed) ==="
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -s bash -e SC1091 "${ROOT_DIR}"/multi-ddns-with-cert/app/*.sh
  echo "PASS: shellcheck"
else
  echo "SKIP: shellcheck not installed locally"
fi

echo "=== 3b. Ruff Python lint (if installed) ==="
RUFF_BIN=""
if command -v ruff >/dev/null 2>&1; then
  RUFF_BIN="ruff"
elif [ -x "${HOME}/.local/bin/ruff" ]; then
  RUFF_BIN="${HOME}/.local/bin/ruff"
fi
if [ -n "${RUFF_BIN}" ]; then
  "${RUFF_BIN}" check "${ROOT_DIR}/multi-ddns-with-cert/app/mqtt_bridge.py" "${ROOT_DIR}/tests/test_mqtt_bridge.py"
  echo "PASS: ruff"
else
  echo "SKIP: ruff not installed locally"
fi

echo "=== 4. Bash unit & integration tests ==="
bash "${ROOT_DIR}/tests/test_provider_health.sh"
bash "${ROOT_DIR}/tests/test_dns_hooks.sh"
bash "${ROOT_DIR}/tests/test_cert_lifecycle.sh"

echo "=== 5. Python MQTT bridge tests (pytest) ==="
if command -v pytest >/dev/null 2>&1; then
  pytest -v "${ROOT_DIR}/tests/test_mqtt_bridge.py"
else
  python3 -m unittest discover -s "${ROOT_DIR}/tests" -p "test_*.py" -v
fi

echo "=== ALL TESTS PASSED ==="
