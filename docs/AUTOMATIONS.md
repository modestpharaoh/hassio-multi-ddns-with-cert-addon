# Home Assistant Automations & Actionable Notifications

Ready-to-use Home Assistant automation examples (modern `triggers:` / `conditions:` / `actions:` YAML syntax) that build on the **Multi-DDNS-with-cert** (`v4.0.0`) MQTT Discovery sensors and Strict Admin-Only commands.

---

## Prerequisites

1. Enable MQTT in the add-on configuration (see [docs/MQTT.md](./MQTT.md)).
2. If using actionable mobile notifications that trigger admin commands (`force_renew` / `force_ddns`), store your token in Home Assistant's `secrets.yaml`:
   ```yaml
   # /config/secrets.yaml
   multi_ddns_command_token: "YOUR_LONG_RANDOM_ADMIN_TOKEN"
   ```
3. Replace `notify.mobile_app_your_phone` with your actual Home Assistant Companion App notification target.

> **Entity ID Note:** Default MQTT Discovery names entities `sensor.multi_ddns_with_cert_*` and `binary_sensor.multi_ddns_with_cert_*`. Verify exact entity IDs under **Settings → Devices & Services → MQTT → Multi-DDNS with Cert**.

---

## 1. Safe Overnight Auto-Restart (or Tap-to-Restart) After SSL Renewal

Because this add-on holds zero Home Assistant Core API permissions, Home Assistant stays in full control of when to reload `/ssl/fullchain.pem`.

Create a helper `input_boolean.ha_ssl_restart_pending` (**Settings → Devices & Services → Helpers → Toggle**), then add these two automations:

```yaml
alias: "SSL: Flag & Notify on New Certificate"
description: "Marks a pending Core restart and sends an actionable notification when a new SSL cert is deployed."
triggers:
  - trigger: state
    entity_id: sensor.multi_ddns_with_cert_certificate_last_renewal
conditions:
  - condition: template
    value_template: "{{ trigger.from_state.state not in ['unknown', 'unavailable'] }}"
actions:
  - action: input_boolean.turn_on
    target:
      entity_id: input_boolean.ha_ssl_restart_pending
  - action: notify.mobile_app_your_phone
    data:
      title: "SSL Certificate Renewed"
      message: >
        New SSL certificate deployed ({{ states('sensor.multi_ddns_with_cert_certificate_days_remaining') }} days remaining).
        HA will restart at 03:30, or tap below to restart now.
      data:
        tag: ssl_cert_renewed
        actions:
          - action: RESTART_HA_FOR_SSL
            title: "Restart HA Now"
```

```yaml
alias: "SSL: Execute Pending HA Core Restart"
description: "Restarts Home Assistant Core at 03:30 AM (or immediately when tapped on mobile) if a new SSL cert is waiting."
triggers:
  - trigger: time
    at: "03:30:00"
    id: overnight
  - trigger: event
    event_type: mobile_app_notification_action
    event_data:
      action: RESTART_HA_FOR_SSL
    id: mobile_tap
conditions:
  - condition: or
    conditions:
      - condition: trigger
        id: mobile_tap
      - condition: state
        entity_id: input_boolean.ha_ssl_restart_pending
        state: "on"
actions:
  - action: input_boolean.turn_off
    target:
      entity_id: input_boolean.ha_ssl_restart_pending
  - action: homeassistant.restart
```

---

## 2. Certificate Expiry Escalation + Mobile "Force Renew" Action

Sends a warning below **14 days** and a critical alert below **5 days**, with an admin mobile button that triggers `multi_ddns_cert/command/force_renew` using `!secret multi_ddns_command_token`:

```yaml
alias: "SSL: Expiry Warning & Mobile Force-Renew Action"
triggers:
  - trigger: numeric_state
    entity_id: sensor.multi_ddns_with_cert_certificate_days_remaining
    below: 14
    id: warn
  - trigger: numeric_state
    entity_id: sensor.multi_ddns_with_cert_certificate_days_remaining
    below: 5
    id: critical
  - trigger: event
    event_type: mobile_app_notification_action
    event_data:
      action: MULTI_DDNS_FORCE_RENEW
    id: force_renew
actions:
  - choose:
      - conditions:
          - condition: trigger
            id: force_renew
        sequence:
          - action: mqtt.publish
            data:
              topic: multi_ddns_cert/command/force_renew
              payload: !secret multi_ddns_command_token
              qos: 1
              retain: false
    default:
      - action: notify.mobile_app_your_phone
        data:
          title: "{{ 'CRITICAL: SSL Expiring!' if trigger.id == 'critical' else 'SSL Expiry Warning' }}"
          message: >
            {{ states('sensor.multi_ddns_with_cert_certificate_days_remaining') }} days remaining.
            Status: {{ states('sensor.multi_ddns_with_cert_certificate_status') }}.
            Excluded: {{ state_attr('sensor.multi_ddns_with_cert_certificate_status', 'excluded_domains') }}.
          data:
            tag: ssl_expiry_alert
            push:
              interruption-level: "{{ 'critical' if trigger.id == 'critical' else 'time-sensitive' }}"
            actions:
              - action: MULTI_DDNS_FORCE_RENEW
                title: "Force Renew Now"
```

---

## 3. Provider Outage, Degraded Cert & Auto-Recovery Alert

Alerts if any DDNS provider fails (or the certificate enters degraded mode) for 10 minutes, includes the sanitized `last_error`, offers a **"Retry DDNS"** button, and replaces the notification with a recovery notice once healthy again:

```yaml
alias: "DDNS: Provider Outage & Recovery Alert"
triggers:
  - trigger: state
    entity_id:
      - binary_sensor.multi_ddns_with_cert_duckdns_update_problem
      - binary_sensor.multi_ddns_with_cert_dynudns_update_problem
      - binary_sensor.multi_ddns_with_cert_freemyip_update_problem
      - binary_sensor.multi_ddns_with_cert_certificate_degraded
    to: "on"
    for: "00:10:00"
    id: down
  - trigger: state
    entity_id:
      - binary_sensor.multi_ddns_with_cert_duckdns_update_problem
      - binary_sensor.multi_ddns_with_cert_dynudns_update_problem
      - binary_sensor.multi_ddns_with_cert_freemyip_update_problem
      - binary_sensor.multi_ddns_with_cert_certificate_degraded
    from: "on"
    to: "off"
    id: recovered
  - trigger: event
    event_type: mobile_app_notification_action
    event_data:
      action: MULTI_DDNS_FORCE_DDNS
    id: force_ddns
actions:
  - choose:
      - conditions:
          - condition: trigger
            id: force_ddns
        sequence:
          - action: mqtt.publish
            data:
              topic: multi_ddns_cert/command/force_ddns
              payload: !secret multi_ddns_command_token
              qos: 1
              retain: false
      - conditions:
          - condition: trigger
            id: down
        sequence:
          - action: notify.mobile_app_your_phone
            data:
              title: "Alert: {{ trigger.to_state.name }}"
              message: >
                Failures: {{ trigger.to_state.attributes.consecutive_failures | default('n/a') }}
                Error: {{ trigger.to_state.attributes.last_error | default(trigger.to_state.attributes.excluded_domains | default('Check logs')) }}
              data:
                tag: "ddns_{{ trigger.entity_id }}"
                actions:
                  - action: MULTI_DDNS_FORCE_DDNS
                    title: "Retry DDNS Now"
      - conditions:
          - condition: trigger
            id: recovered
        sequence:
          - action: notify.mobile_app_your_phone
            data:
              title: "Recovered: {{ trigger.to_state.name }}"
              message: "Returned to healthy state."
              data:
                tag: "ddns_{{ trigger.entity_id }}"
```

---

## 4. Security Alert: Unauthorized or Replayed MQTT Command

Uses `sensor.multi_ddns_with_cert_last_command_result` as an intrusion alert if any client on the MQTT broker sends an invalid `command_token`, a retained replay, or hits the rate-limit budget:

```yaml
alias: "Security: Multi-DDNS MQTT Command Rejected"
triggers:
  - trigger: state
    entity_id: sensor.multi_ddns_with_cert_last_command_result
    to:
      - rejected_unauthorized
      - rejected_retained
      - rejected_rate_limit
actions:
  - action: notify.mobile_app_your_phone
    data:
      title: "Security Alert: Multi-DDNS Command Rejected"
      message: >
        Result: {{ trigger.to_state.state }}
        Command: {{ state_attr(trigger.entity_id, 'command') }}
        Reason: {{ state_attr(trigger.entity_id, 'reason') }}
      data:
        push:
          interruption-level: time-sensitive
```

---

## 5. Add-on Offline Watchdog (MQTT LWT)

Triggers if the add-on crashes or stops (the MQTT broker publishes the LWT `offline` payload, marking entities `unavailable`):

```yaml
alias: "Alert: Multi-DDNS Add-on Offline"
triggers:
  - trigger: state
    entity_id: sensor.multi_ddns_with_cert_status
    to: unavailable
    for: "00:05:00"
actions:
  - action: notify.mobile_app_your_phone
    data:
      title: "Multi-DDNS Add-on Offline"
      message: "Multi-DDNS-with-cert has been unavailable for 5 minutes."
```

---

## 6. Public IPv4 Change Notification

Notifies whenever your ISP assigns a new public IPv4 (ignoring startup `unknown`/`unavailable` transitions) — useful for updating external VPN or firewall allowlists:

```yaml
alias: "Network: Public IPv4 Changed"
triggers:
  - trigger: state
    entity_id: sensor.multi_ddns_with_cert_public_ipv4
conditions:
  - condition: template
    value_template: >
      {{ trigger.from_state.state not in ['unknown', 'unavailable']
         and trigger.to_state.state not in ['unknown', 'unavailable'] }}
actions:
  - action: notify.mobile_app_your_phone
    data:
      title: "Home Public IPv4 Changed"
      message: "{{ trigger.from_state.state }} → {{ trigger.to_state.state }}"
```

---

## 7. Admin Lovelace Dashboard Card

```yaml
type: entities
title: Multi-DDNS & SSL Health
entities:
  - entity: sensor.multi_ddns_with_cert_status
  - entity: sensor.multi_ddns_with_cert_certificate_status
  - entity: sensor.multi_ddns_with_cert_certificate_days_remaining
  - entity: sensor.multi_ddns_with_cert_certificate_expiry
  - entity: binary_sensor.multi_ddns_with_cert_certificate_degraded
  - entity: binary_sensor.multi_ddns_with_cert_duckdns_update_problem
  - entity: binary_sensor.multi_ddns_with_cert_dynudns_update_problem
  - entity: binary_sensor.multi_ddns_with_cert_freemyip_update_problem
  - entity: sensor.multi_ddns_with_cert_public_ipv4
  - entity: sensor.multi_ddns_with_cert_last_command_result
```
