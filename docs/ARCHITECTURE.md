# Architecture Overview

**Multi-DDNS-with-cert** (`v4.0.0`) is a Home Assistant add-on built on `ghcr.io/home-assistant/base:3.24` (Alpine 3.24, 64-bit `aarch64` / `amd64`) that synchronizes Dynamic DNS records across **DuckDNS**, **DynuDNS**, and **FreeMyIP**, manages unified **Let's Encrypt** DNS-01 SSL certificates (including wildcards and custom CNAME aliases), and optionally exposes read-only health sensors and strict admin-only controls via **MQTT** without requiring Supervisor or Home Assistant Core API permissions.

---

## 1. System Context & Trust Boundaries

```mermaid
flowchart LR
    subgraph HA["Home Assistant Host (hassio Docker Network)"]
        subgraph Container["Multi-DDNS-with-cert Container (hassio_api: false, homeassistant_api: false)"]
            RUN["run.sh<br/>Orchestrator & DDNS Loop"]
            STATELIB["state_lib.sh<br/>Health Tracker & Budget"]
            APILIB["api_lib.sh<br/>Provider APIs & DNS Quorum"]
            HOOKS["Certbot + Pure-Bash Hooks<br/>auth_script / cleanup_script / deploy_hook"]
            MQTTB["mqtt_bridge.py<br/>paho-mqtt Sidecar (Optional)"]
            DATA["/data/ (Persistent, 0600/0700)<br/>letsencrypt/ · state.json · renewal_history.json"]
            IPC["/run/addon/ (Ephemeral, 0600/0700)<br/>cmd.fifo · renew.lock"]

            RUN --> STATELIB
            RUN --> APILIB
            RUN --> HOOKS
            HOOKS --> APILIB
            RUN <--> DATA
            RUN <--> IPC
            IPC <--> MQTTB
            DATA -. SIGUSR1 + mtime .-> MQTTB
        end

        SSL["/ssl/ (rw)<br/>fullchain.pem · privkey.pem · *.bak"]
        MOSQ["Mosquitto Add-on<br/>core-mosquitto:1883 / 8883"]
        HACORE["Home Assistant Core<br/>HTTP SSL + MQTT Integration"]

        HOOKS -- "Atomic cp -L + mv" --> SSL
        SSL -- "TLS cert" --> HACORE
        MQTTB <-- "MQTT + LWT + Discovery" --> MOSQ
        MOSQ <--> HACORE
    end

    subgraph External["External Internet"]
        PROVIDERS["DuckDNS / DynuDNS / FreeMyIP APIs"]
        DNS["Authoritative Provider DNS<br/>ns1..nsN (per provider)"]
        LE["Let's Encrypt ACME v2"]
    end

    RUN -- "IP updates (on change / DNS drift / 30m heartbeat)" --> PROVIDERS
    HOOKS -- "TXT deploy & cleanup" --> PROVIDERS
    HOOKS -- "Quorum verify" --> DNS
    HOOKS -- "DNS-01 challenge" --> LE
```

### Zero-Supervisor-Permission Security Boundary
* `hassio_api: false`, `homeassistant_api: false`, `docker_api: false`, `host_network: false`.
* The container cannot read Home Assistant entities, call Home Assistant services, or access Supervisor endpoints.
* Observability and admin triggers flow exclusively over MQTT to a broker (such as the Mosquitto add-on on the shared `hassio` Docker network), where Mosquitto ACLs restrict the add-on's MQTT user to its own topics.

---

## 2. Internal Modules & Responsibilities

| File | Runtime | Responsibility |
| :--- | :--- | :--- |
| `app/run.sh` | `with-contenv bashio` | Main service entrypoint: reads `/data/options.json`, manages public IP detection, smart DDNS scheduling, `stat`-cached certificate inspection, resilient Certbot orchestration, FIFO IPC wakeup, and optional `mqtt_bridge.py` supervision. |
| `app/state_lib.sh` | Pure `bash` + `jq` | Provider health state machine, WAN-outage protection, token/query-string redaction, coordinated domain/wildcard/alias exclusion, write-on-change `/data/state.json` persistence, and 7-day rolling issuance budget (`/data/renewal_history.json`). |
| `app/api_lib.sh` | Pure `bash` + `dig`/`curl`/`jq` | Provider API wrappers (DuckDNS, DynuDNS, FreeMyIP), alias resolution, batched authoritative-only DNS-01 propagation quorum (sticky per-NS tracking), live DDNS drift check, and dual-mode logging over FD 3. |
| `app/auth_script.sh` | Pure `bash` | Certbot `--manual-auth-hook`: publishes `_acme-challenge` TXT records immediately and, on the final challenge (`CERTBOT_REMAINING_CHALLENGES=0`), verifies all queued domains together across their authoritative NS + single 30s settle wait. |
| `app/cleanup_script.sh` | Pure `bash` | Certbot `--manual-cleanup-hook`: clears `_acme-challenge` TXT records cleanly (`txt=null` for FreeMyIP, `_acme-challenge`-only for DynuDNS, `clear=true` for DuckDNS). |
| `app/deploy_hook.sh` | Pure `bash` | Certbot `--deploy-hook`: backs up existing `/ssl/` files (`cp -f` → `.bak`) and atomically installs dereferenced (`cp -fL` → `mv -f`) certificate and key files. |
| `app/mqtt_bridge.py` | Python 3 (`py3-paho-mqtt`) | Persistent MQTT client with LWT (`online`/`offline`), Home Assistant Device Discovery, diff-before-publish caching, HA birth-message handling, and Strict Admin-Only command validation over `/run/addon/cmd.fifo`. |

---

## 3. Storage & Volume Layout

| Path | Persistence | Permissions | Purpose |
| :--- | :---: | :---: | :--- |
| `/data/options.json` | Persistent (HA) | Managed by HA | User add-on configuration read directly by `run.sh`, `api_lib.sh`, and `mqtt_bridge.py`. |
| `/data/letsencrypt/` | Persistent | `0700` | Certbot ACME accounts, lineages (`hass-cert`, `hass-cert-staging`), work dir, and logs. Survives container restarts/upgrades so ACME accounts are never re-registered. |
| `/data/state.json` | Persistent | `0600` | Atomic write-on-change health & certificate snapshot shared with `mqtt_bridge.py`. |
| `/data/renewal_history.json` | Persistent | `0600` | Rolling 7-day timestamps of production certificate issuances for rate-limit budget protection. |
| `/ssl/<certfile>`, `/ssl/<keyfile>` | Mapped (`ssl:rw`) | Standard | Live SSL certificate & key served by Home Assistant Core (`*.bak` retained alongside). |
| `/run/addon/cmd.fifo` | Ephemeral | `0600` | Named pipe for fixed-enum IPC commands (`FORCE_RENEW`, `FORCE_DDNS`) from `mqtt_bridge.py` to `run.sh`. |
| `/run/addon/renew.lock` | Ephemeral | `0600` | `flock` concurrency lock preventing overlapping Certbot runs. |

---

## 4. Two-Step Wildcard DNS-01 Flow

Providers such as DuckDNS and FreeMyIP support only **one TXT record per domain**. Requesting `example.duckdns.org` and `*.example.duckdns.org` in a single ACME order produces two simultaneous `_acme-challenge` tokens that overwrite each other.

```mermaid
sequenceDiagram
    participant Run as run.sh
    participant CB as Certbot
    participant Hook as auth_script.sh / api_lib.sh
    participant DNS as Authoritative Provider NS
    participant LE as Let's Encrypt
    participant Deploy as deploy_hook.sh

    Run->>CB: Step 1/2: Base domains only (--force-renewal, no deploy hook)
    CB->>Hook: --manual-auth-hook (per base domain)
    Hook->>Hook: Publish TXT record; queue while CERTBOT_REMAINING_CHALLENGES > 0
    Hook->>Hook: On final challenge: sleep 15s (anti-negative-cache)
    Hook->>DNS: Sticky-poll authoritative NS for all queued base domains
    Hook->>Hook: Single 30s settle wait (global anycast NS sync)
    CB->>LE: Validate base domains (authorizations cached on account)
    Run->>Run: Sleep 120s (DNS TTL expiry)
    Run->>CB: Step 2/2: Base + Wildcards (--expand --deploy-hook)
    Note over CB,LE: Base authorizations reused; only wildcard challenges run!
    CB->>Hook: --manual-auth-hook (per wildcard)
    Hook->>DNS: Batched authoritative NS quorum + single 30s settle
    CB->>LE: Validate wildcards & issue full SAN cert
    CB->>Deploy: --deploy-hook (RENEWED_LINEAGE)
    Deploy->>Deploy: Backup live /ssl/*.bak + atomic cp -fL / mv -f
```

---

## 5. Low-I/O & Zero-DB-Churn Design

* **Certificate `stat` Cache:** `run.sh` caches parsed `openssl x509` output keyed by `(mtime:size)` of `/ssl/<certfile>` and `/ssl/<keyfile>`. `openssl` is never re-invoked on idle cycles; `days_remaining` is computed purely in memory from `expiry_epoch`.
* **Smart DDNS Updates & Live DNS Drift Detection:** On every cycle, `domain_ip_drifted` checks live DNS `A`/`AAAA` records via `dig` (`1.1.1.1` / `8.8.8.8` / system DNS). Provider APIs are called when public IPv4/IPv6 changes, live DNS drifts from the public IP, a provider is unhealthy/recovering, a keep-alive heartbeat (`ddns_heartbeat_seconds`, default 30 minutes) is due, or an admin triggers `force_ddns`. Routine healthy heartbeats do not change `<Provider> Last Change` or trigger HA Recorder DB writes.
* **Write-on-Change & Diff-Before-Publish:** `/data/state.json` is written only when canonical JSON changes, and `mqtt_bridge.py` publishes an MQTT topic only when its serialized payload differs from the last published value (zero HA Recorder DB churn).
