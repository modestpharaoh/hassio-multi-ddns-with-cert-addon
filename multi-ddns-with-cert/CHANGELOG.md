# Changelog

## 4.0.2
- **Authoritative-Only Batched DNS-01 Verification:** Removed `1.1.1.1` and `8.8.8.8` from DNS-01 TXT polling (verifying directly against each provider's authoritative nameservers with sticky per-NS tracking and `+time=3 +tries=2` retries) and batched multi-domain verification via `CERTBOT_REMAINING_CHALLENGES` into a single 15s initial delay + 30s settle window, eliminating multi-minute idle periods that caused Let's Encrypt ACME `RemoteDisconnected` errors.
- **Transient ACME Disconnect Auto-Retry:** Automatically retries Certbot once after 20 seconds when `/data/letsencrypt/logs/letsencrypt.log` indicates a transient transport drop (`RemoteDisconnected`, `Connection aborted`, `ConnectionResetError`, `ReadTimeout`, `SSLEOFError`), while never retrying ACME rate-limit, authorization, or DNS validation errors.

## 4.0.1
- **30-Minute DDNS Heartbeat Default:** Lowered default `ddns_heartbeat_seconds` from `21600` (6 hours) to `1800` (30 minutes) for faster provider outage detection.
- **Live DNS Drift Detection (`dig`):** Added per-cycle `domain_ip_drifted` `A`/`AAAA` check (`1.1.1.1` / `8.8.8.8` / system DNS) so any domain whose live DNS record drifts from your public IP is repaired immediately.
- **Zero-Churn `<Provider> Last Change` MQTT Sensor:** Renamed `<Provider> Last Update` to `<Provider> Last Change` (`last_change`) and only update its timestamp when the IP for that DDNS provider actually changes (or DNS drift is repaired), keeping routine 30-minute heartbeats completely free of Home Assistant Recorder DB writes.

## 4.0.0
- **Resilient Provider Health & Degraded Certificate Renewal:** Added per-provider health tracking (`/data/state.json`) with local WAN-outage protection, configurable `unhealthy_provider_policy` (`grace_then_skip` default), coordinated exclusion of unhealthy providers' base/wildcard/alias domains, duplicate-cert loop suppression, and hysteresis-based automatic SAN recovery.
- **Zero-Supervisor-Permission MQTT Bridge (`mqtt_bridge.py`):** Added optional `py3-paho-mqtt` sidecar connecting directly to `core-mosquitto` (`hassio_api: false`, `homeassistant_api: false`) with Home Assistant Device Discovery (auto-pruning removed providers), LWT availability, HA birth-message handling, and diff-before-publish caching (zero HA Recorder DB spam).
- **Strict Admin-Only MQTT Commands:** Added `force_renew` and `force_ddns` commands over local FIFO IPC (`<1s` wakeup) with zero exposed UI buttons, fail-closed `command_token` (`hmac.compare_digest`), retained-message rejection, `flock` concurrency lock, cooldown, and 7-day rolling production issuance budget (`/data/renewal_history.json`).
- **Low-I/O Optimizations:** Added `stat` (`mtime:size`) certificate metadata caching (eliminating repeated `openssl` disk reads), write-on-change `/data/state.json`, and IP-change + 6-hour heartbeat DDNS scheduling.
- **World-Class Docs, Automated Tests & CI/Release Workflows:** Added `docs/{ARCHITECTURE,MQTT,RELIABILITY,DEVELOPMENT}.md`, expanded `.gitignore`, added `tests/` (Bash + `pytest`), and added `.github/workflows/{ci,release}.yml`.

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
