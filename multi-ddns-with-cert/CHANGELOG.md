# Changelog

## 4.0.0
- **Resilient Provider Health & Degraded Certificate Renewal:** Added per-provider health tracking (`/data/state.json`) with local WAN-outage protection, configurable `unhealthy_provider_policy` (`grace_then_skip` default), coordinated exclusion of unhealthy providers' base/wildcard/alias domains, duplicate-cert loop suppression, and hysteresis-based automatic SAN recovery across restarts.
- **Authoritative-Only Batched DNS-01 & Transient ACME Retry:** Batched multi-domain DNS-01 verification (`CERTBOT_REMAINING_CHALLENGES`) directly against provider authoritative nameservers with sticky per-NS quorum tracking, plus a single automatic retry on transient ACME socket drops (inspecting only the latest Certbot log slice, with `--max-log-backups 10`).
- **Zero-Supervisor-Permission MQTT Bridge (`mqtt_bridge.py`):** Added optional thread-safe `py3-paho-mqtt` sidecar connecting directly to `core-mosquitto` (`hassio_api: false`, `homeassistant_api: false`) with Home Assistant Device Discovery (auto-pruning removed providers & clearing stale retained topics), LWT availability, HA birth-message handling, and diff-before-publish `<Provider> Last Change` sensors (zero HA Recorder DB spam).
- **Strict Admin-Only MQTT Commands & Security Hardening:** Added `force_renew` and `force_ddns` commands over FIFO IPC (`<1s` wakeup) with zero exposed UI buttons, fail-closed `command_token` (`hmac.compare_digest`), retained/oversized payload rejection, `flock` concurrency lock, cooldown, and 7-day rolling production budget; passed DDNS tokens via `curl -K -` stdin (zero `ps aux` exposure), enforced `0600` private key/state permissions & path-traversal guards, validated fetched IPv4/IPv6 responses, and eliminated zombie/FD leaks.
- **Smart DDNS Scheduling, Docs, Tests & CI/Release Workflows:** Added live DNS `dig` drift detection + 30-minute health heartbeats (`ddns_heartbeat_seconds: 1800`), `stat`-cached certificate inspection, `docs/{ARCHITECTURE,MQTT,RELIABILITY,DEVELOPMENT}.md`, `.gitignore`, `tests/` (Bash + `pytest`), and `.github/workflows/{ci,release}.yml`.

## 3.0.0
- **Breaking / Platform:** Updated base image to **Alpine 3.24** with latest stable packages (`certbot`, `openssl`, `bind-tools`, `jq`) and dropped deprecated 32-bit architectures (`armhf`, `i386`), keeping 64-bit (`aarch64`, `amd64`).
- **Safe Certificate Management:** Fixed the `CERTKEY` rollback crash, kept live `/ssl/` certs untouched during renewal with atomic deployment + `.bak` backups, and added startup recovery if a live cert/key is missing.
- **Persistent Let's Encrypt State:** Stored Certbot accounts and certificates in `/data/letsencrypt` (eliminating ACME registration rate-limit loops), removed the dummy registration call, isolated staging under `hass-cert-staging`, and fixed the 3-hour retry backoff and wildcard `--expand` error handling.
- **Reliable DNS-01 Propagation & Hooks:** Switched Certbot hook scripts to pure Bash, required full DNS quorum across `8.8.8.8`, `1.1.1.1`, and authoritative nameservers (with initial anti-negative-cache and settle delays), fixed FreeMyIP (`txt=null`) and DynuDNS (`_acme-challenge`-only) cleanup, and added custom CNAME `aliases` support.
- **Config & Docs Polish:** Made provider tokens optional masked `password?` fields, added optional `lets_encrypt.email`, fixed `init` boolean and `log_level` handling (no raw token logging), and overhauled `README.md` and `DOCS.md`.

## 2.0.0
- Add support for FreeMyIP DDNS and Let's Encrypt certificates.
- Update the base image to 3.23.
- Add support for Let's Encrypt staging for testing purposes.
- Backup the old certificates before deleting them for forced renewal.

## 1.3.0
- Add support for freemyip.com DDNS service.

## 1.2.0
- Update the base image to 3.22.

## 1.1.0
- Allow wildcard alias options for Dynu DNS.

## 1.0.9
- Fix unbound variable.

## 1.0.8
- Fix unbound variable.

## 1.0.7
- Only renew certificates if expiring within one month or domains in certificate changed.
- Improve related logs.

## 1.0.6
- Only renew certificates if expiring within one month or domains in certificate changed.

## 1.0.5
- Only update DDNS if public IP was pulled from internet.
- Better logging when IP changed.

## 1.0.4
- Update some debugging logs.

## 1.0.3
- Fix bug of changing domains in the config.

## 1.0.2
- Only issue renew if certificate is going to expire in less than a month.
- Reset Let's Encrypt folder if domains are changed.
- Support `*` subdomains of DuckDNS and Dynu.

## 1.0.1
- Improve error handling and code comments.

## 1.0.0
- Update certificate refresh interval to 12 hours.

## 0.0.9
- Improved error handling.

## 0.0.8
- Improved error handling.

## 0.0.7
- Fix for log level.

## 0.0.6
- Fix log level bug.

## 0.0.5
- Added log level.

## 0.0.4
- Added the missing `deploy_hook.sh` script.

## 0.0.1
- Initial version.
