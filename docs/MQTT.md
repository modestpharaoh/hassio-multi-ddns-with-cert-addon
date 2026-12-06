# MQTT Integration & Home Assistant Discovery Guide

**Multi-DDNS-with-cert** (`v4.0.2`) includes an optional, zero-Supervisor-permission MQTT bridge (`mqtt_bridge.py`) that exposes provider health sensors, certificate expiry/degradation monitoring, and **Strict Admin-Only** remote triggers (`force_renew` and `force_ddns`).

---

## 1. Connecting to the Home Assistant Mosquitto Add-on

Because all Home Assistant add-ons share the internal `hassio` Docker network, **Multi-DDNS-with-cert** connects directly to the official **Mosquitto broker** add-on at `core-mosquitto:1883` (or TLS `8883`) without needing Supervisor API access.

### Step 1: Create a Dedicated MQTT User
In Home Assistant (**Settings → People → Users → Add User**):
1. Create a non-admin local user (e.g. username `multi_ddns_cert`, strong random password).
2. *(Optional but recommended)* Restrict that user with Mosquitto ACLs (in `/share/mosquitto/accesscontrollist`):
   ```text
   user multi_ddns_cert
   topic read  homeassistant/status
   topic write homeassistant/device/multi_ddns_cert/config
   topic readwrite multi_ddns_cert/#
   ```

### Step 2: Enable MQTT in Multi-DDNS-with-cert Configuration
```yaml
mqtt:
  enabled: true
  host: core-mosquitto
  port: 1883
  username: multi_ddns_cert
  password: YOUR_STRONG_MQTT_PASSWORD
  tls: false
  tls_insecure: false
  discovery_prefix: homeassistant
  base_topic: multi_ddns_cert
  allow_force_renew: true
  command_token: YOUR_LONG_RANDOM_ADMIN_TOKEN_MIN_8_CHARS
  force_renew_cooldown_seconds: 3600
```

> **TLS Brokers:** For port `8883` or external brokers, set `tls: true` (and optionally `ca_cert: /ssl/my-ca.crt`). Leave `tls_insecure: false` in production.

---

## 2. Discovered Home Assistant Entities (Read-Only Device)

When connected, the add-on publishes a single **Home Assistant Device Discovery** payload to `<discovery_prefix>/device/<base_topic>/config`. All entities appear under **Settings → Devices & Services → MQTT → Multi-DDNS with Cert**.

* **Automatic Cleanup:** Per-provider entities are registered *only* for providers present in `domains`. If you remove a provider from your configuration and restart, Home Assistant automatically removes its old entities.
* **Availability (LWT):** If the add-on stops or crashes, the broker automatically publishes `offline` to `<base_topic>/status` and Home Assistant marks entities `Unavailable`.
* **Zero Recorder Spam:** No `force_update: true`, no noisy polling timestamps in attributes, and diff-before-publish caching ensures Home Assistant's database is only written when values actually change.

### Core & Network Entities
| Entity | Platform | Category | Values / Notes |
| :--- | :--- | :--- | :--- |
| Status | `sensor` | Primary | `idle`, `updating_ddns`, `renewing_cert`, `degraded`, `error` |
| Public IPv4 | `sensor` | `diagnostic` | Detected IPv4 address (or `unavailable`) |
| Public IPv6 | `sensor` | `diagnostic` | Detected IPv6 address (or `unavailable`) |

### Per-Provider Entities *(DuckDNS, DynuDNS, FreeMyIP — only if configured)*
| Entity | Platform | Device Class / Category | Values & Attributes |
| :--- | :--- | :--- | :--- |
| `<Provider> Update Problem` | `binary_sensor` | `problem` | `ON` when failing/unhealthy, `OFF` when healthy (`status`, `consecutive_failures`, `last_error`, `domains`) |
| `<Provider> Status` | `sensor` | Primary | `healthy`, `degraded`, `unhealthy`, `auth_error`, `recovering` |
| `<Provider> Failed Updates` | `sensor` | `diagnostic` | Consecutive failed update counter (`0` when healthy) |
| `<Provider> Last Change` | `sensor` | `timestamp` / `diagnostic` | UTC timestamp of the last actual IP change (or DNS drift repair) for this provider — stays unchanged during routine heartbeats to avoid HA Recorder DB writes |

### Certificate Entities
| Entity | Platform | Device Class / Category | Values & Attributes |
| :--- | :--- | :--- | :--- |
| Certificate Status | `sensor` | Primary | `valid`, `expiring_soon`, `degraded`, `renewing`, `failed`, `missing`, `staging` (`domains_in_cert`, `excluded_domains`, `last_renewal_result`) |
| Certificate Degraded | `binary_sensor` | `problem` | `ON` **only** when configured domains were excluded due to a provider outage |
| Certificate Days Remaining | `sensor` | `d` (`measurement`) | Integer days until expiration |
| Certificate Expiry | `sensor` | `timestamp` | Exact UTC expiration timestamp |
| Certificate Last Renewal | `sensor` | `timestamp` / `diagnostic` | UTC timestamp of last successful deployment |
| Last Command Result | `sensor` | `diagnostic` | `accepted`, `completed`, `rejected_unauthorized`, `rejected_cooldown`, `rejected_rate_limit`, `rejected_busy`, `rejected_retained`, `rejected_disabled`, `failed` |

---

## 3. Strict Admin-Only Commands (Force Renewal & Force DDNS)

By design, **no `button` entities are exposed** in Home Assistant MQTT Discovery so non-admin users can never see or trigger certificate renewal from the UI.

Instead, HA Administrators trigger commands via **Developer Tools → Actions → `mqtt.publish`** (or an admin-only script storing the token in `secrets.yaml`):

### Trigger Force Certificate Renewal
```yaml
action: mqtt.publish
data:
  topic: multi_ddns_cert/command/force_renew
  payload: !secret multi_ddns_command_token
  qos: 1
  retain: false
```

### Trigger Immediate DDNS IP Update
```yaml
action: mqtt.publish
data:
  topic: multi_ddns_cert/command/force_ddns
  payload: !secret multi_ddns_command_token
  qos: 1
  retain: false
```

### Built-In Security & Rate-Limit Guardrails
1. **Fail-Closed Token Check:** If `allow_force_renew: true` without a `command_token` of at least 8 characters, command subscriptions remain disabled.
2. **Constant-Time Verification:** Payload is validated with `hmac.compare_digest()`; arbitrary payloads are never passed to a shell.
3. **Retained Message Rejection:** Any command published with `retain: true` is rejected (`rejected_retained`) so reconnects can never replay a renewal.
4. **Concurrency Lock (`flock`):** Overlapping calls immediately return `rejected_busy`.
5. **Cooldown & 7-Day Budget:** Production force-renew enforces `force_renew_cooldown_seconds` (default `3600`s, min `900`s; `120`s in staging) **and** caps production issuances at **3 per rolling 7 days** (protecting Let's Encrypt's 5/week duplicate certificate limit).

---

## 4. Home Assistant Automation & Dashboard Examples

### Alert Automation: Provider Failure or Degraded Certificate
```yaml
alias: "Alert: Multi-DDNS Provider or SSL Certificate Problem"
trigger:
  - platform: state
    entity_id:
      - binary_sensor.multi_ddns_with_cert_duckdns_update_problem
      - binary_sensor.multi_ddns_with_cert_dynudns_update_problem
      - binary_sensor.multi_ddns_with_cert_freemyip_update_problem
      - binary_sensor.multi_ddns_with_cert_certificate_degraded
    to: "on"
    for: "00:10:00"
action:
  - action: notify.mobile_app_your_phone
    data:
      title: "Multi-DDNS / SSL Alert"
      message: >
        {{ trigger.to_state.name }} is ON.
        Details: {{ trigger.to_state.attributes }}
```

### Post-Renewal Notification / Optional HA Core Restart Automation
Because the add-on has zero HA Core API permissions, you control when Home Assistant reloads the new SSL certificate:

```yaml
alias: "Notify on New SSL Certificate Deployed"
trigger:
  - platform: state
    entity_id: sensor.multi_ddns_with_cert_certificate_last_renewal
condition:
  - condition: template
    value_template: "{{ trigger.from_state.state not in ['unknown', 'unavailable'] }}"
action:
  - action: persistent_notification.create
    data:
      title: "SSL Certificate Renewed"
      message: >
        New SSL certificate deployed ({{ states('sensor.multi_ddns_with_cert_certificate_days_remaining') }} days remaining).
        Restart Home Assistant Core to load the updated certificate.
```

### Admin Dashboard Card Example
```yaml
type: entities
title: Multi-DDNS & SSL Health
entities:
  - entity: sensor.multi_ddns_with_cert_status
  - entity: sensor.multi_ddns_with_cert_certificate_status
  - entity: sensor.multi_ddns_with_cert_certificate_days_remaining
  - entity: binary_sensor.multi_ddns_with_cert_certificate_degraded
  - entity: binary_sensor.multi_ddns_with_cert_duckdns_update_problem
  - entity: binary_sensor.multi_ddns_with_cert_dynudns_update_problem
  - entity: binary_sensor.multi_ddns_with_cert_freemyip_update_problem
  - entity: sensor.multi_ddns_with_cert_public_ipv4
```
