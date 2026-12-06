# Development & Testing Guide

## 1. Repository Layout

```text
.
├── .github/workflows/
│   ├── ci.yml                     # Lint, unit/integration tests, multi-arch Docker build check
│   └── release.yml                # Tag/version validation, tests, automatic GitHub Release
├── docs/
│   ├── ARCHITECTURE.md            # System architecture, diagrams & IPC design
│   ├── AUTOMATIONS.md             # Ready-to-use HA automations, notifications & dashboard cards
│   ├── MQTT.md                    # Mosquitto setup, Discovery reference & admin commands
│   ├── RELIABILITY.md             # Provider health, degraded renewal & disaster recovery
│   └── DEVELOPMENT.md             # This file
├── multi-ddns-with-cert/
│   ├── Dockerfile                 # Alpine 3.24 base + certbot, openssl, bind-tools, jq, py3-paho-mqtt
│   ├── build.json                 # aarch64 & amd64 base image mappings
│   ├── config.json                # Add-on manifest & configuration schema (v4.0.0)
│   ├── DOCS.md                    # Home Assistant Add-on Store documentation tab
│   ├── CHANGELOG.md               # Release history
│   └── app/
│       ├── run.sh                 # Main orchestrator
│       ├── state_lib.sh           # Health state machine, redaction, budget & effective domains
│       ├── api_lib.sh             # Provider APIs, DNS-01 quorum & FD-3 logging
│       ├── auth_script.sh         # Certbot DNS-01 auth hook (pure Bash)
│       ├── cleanup_script.sh      # Certbot DNS-01 cleanup hook (pure Bash)
│       ├── deploy_hook.sh         # Atomic /ssl deployment hook (pure Bash)
│       └── mqtt_bridge.py         # Optional zero-permission MQTT sidecar
└── tests/
    ├── run_tests.sh               # Unified test runner
    ├── test_provider_health.sh    # Provider state machine, WAN guard, hysteresis & budget tests
    ├── test_dns_hooks.sh          # Provider DNS-01 hooks & multi-server quorum tests
    ├── test_cert_lifecycle.sh     # Atomic deploy, self-healing, stat cache & degraded renewal tests
    └── test_mqtt_bridge.py        # MQTT Discovery, diff-only publish & admin guardrail tests (pytest)
```

---

## 2. Running the Test Suite Locally

### Prerequisites
* `bash`, `jq`, `openssl`, `flock`, `python3`, and `pytest` (plus `shellcheck` and `ruff` recommended for full linting).

### Execute All Tests
```bash
bash tests/run_tests.sh
```

Or run individual suites directly:
```bash
bash tests/test_provider_health.sh
bash tests/test_dns_hooks.sh
bash tests/test_cert_lifecycle.sh
pytest -v tests/test_mqtt_bridge.py
```

---

## 3. Testing Locally on Home Assistant (Without Pushing to GitHub)

1. Stop the GitHub-installed **Multi-DDNS-with-cert** add-on (and toggle off its Watchdog) so two instances do not compete for `/ssl/`.
2. Sync the add-on directory into `/addons/` on your Home Assistant host:
   ```bash
   rsync -avz --delete \
     ./multi-ddns-with-cert/ \
     root@<HA_IP>:/addons/multi-ddns-with-cert/
   ```
3. In Home Assistant, go to **Settings → Add-ons → Add-on Store → ⋮ → Check for updates** and refresh.
4. Install/Update **Multi-DDNS-with-cert** under **Local add-ons**.
5. For a safe dry-run that never touches your live HTTPS files, test with:
   ```yaml
   lets_encrypt:
     accept_terms: true
     certfile: fullchain-test.pem
     keyfile: privkey-test.pem
     staging: true
   log_level: debug
   ```

---

## 4. Release Process

1. Update the version consistently in:
   * `multi-ddns-with-cert/config.json` (`"version"`)
   * `multi-ddns-with-cert/app/run.sh` (`ADDON_VERSION="..."`)
   * `multi-ddns-with-cert/CHANGELOG.md` (`## X.Y.Z`)
2. Run `bash tests/run_tests.sh` locally and verify CI passes on your branch/PR.
3. Tag and push (`git tag vX.Y.Z && git push origin vX.Y.Z`) — `.github/workflows/release.yml` validates version consistency, re-runs tests + Docker build, extracts changelog notes, and publishes the GitHub Release automatically.
