# Home Assistant Add-on: Multi-DDNS-with-cert

Automatically update Dynamic DNS records across **DuckDNS**, **DynuDNS**, and **FreeMyIP**, and issue/renew a unified **Let's Encrypt** SSL certificate (including wildcard subdomains and custom CNAME aliases) using DNS-01 validation.

---

## Installation

1. Add this repository URL in **Settings → Add-ons → Add-on Store → ⋮ → Repositories**:
   ```text
   https://github.com/modestpharaoh/hassio-multi-ddns-with-cert-addon
   ```
2. Refresh the Add-on Store and install **Multi-DDNS-with-cert**.
3. Configure at least one DDNS provider token and your `domains` list (see below).
4. Start the add-on and check the **Log** tab to confirm DDNS updates and certificate issuance.

---

## Provider Setup

You only need to configure tokens for the providers whose domains appear in your `domains` list.

### DuckDNS

1. Sign in at [duckdns.org][duckdns] and create a subdomain (e.g., `my-home.duckdns.org`).
2. Copy your account **Token** from the top of the page into `duck_token`.
3. Add `my-home.duckdns.org` (and optionally `*.my-home.duckdns.org`) to `domains`.

### DynuDNS

1. Sign in at [dynu.com][dynudns] and add a DDNS hostname under **Control Panel → DDNS Services** (e.g., `my-home.ddnsfree.com`).
2. Copy your **API Key** from **Control Panel → API Credentials** into `dynu_token`.
3. Add `my-home.ddnsfree.com` (and optionally `*.my-home.ddnsfree.com`) to `domains`.

> **Note:** Any domain that does not end in `duckdns.org` or `freemyip.com` is routed to DynuDNS (supporting custom domains hosted on Dynu).

### FreeMyIP

1. Visit [freemyip.com][freemyip] and claim a subdomain (e.g., `my-home.freemyip.com`).
2. Extract the `token` value from the update URL (`https://freemyip.com/update?token=YOUR_TOKEN&domain=...`) and paste it into `freemyip_token`.
3. Add `my-home.freemyip.com` (and optionally `*.my-home.freemyip.com`) to `domains`.

---

## Configuration

### Example Configuration

```yaml
lets_encrypt:
  accept_terms: true
  certfile: fullchain.pem
  keyfile: privkey.pem
  staging: false
  email: you@example.com
  unhealthy_provider_policy: grace_then_skip
  degraded_grace_days: 7
  provider_failure_threshold: 3
  provider_recovery_threshold: 3
duck_token: your-duckdns-token
dynu_token: your-dynu-api-key
freemyip_token: your-freemyip-token
domains:
  - my-home.duckdns.org
  - "*.my-home.duckdns.org"
  - my-home.ddnsfree.com
  - "*.my-home.ddnsfree.com"
  - my-home.freemyip.com
  - "*.my-home.freemyip.com"
aliases:
  - domain: ha.example.com
    alias: my-home.duckdns.org
wildcard_alias: false
seconds: 300
ddns_heartbeat_seconds: 1800
log_level: info
mqtt:
  enabled: false
  host: core-mosquitto
  port: 1883
  username: multi_ddns_cert
  password: your-mqtt-password
  tls: false
  tls_insecure: false
  discovery_prefix: homeassistant
  base_topic: multi_ddns_cert
  allow_force_renew: true
  command_token: your-long-admin-command-token
  force_renew_cooldown_seconds: 3600
```

### Home Assistant `configuration.yaml`

After the add-on deploys your certificate to `/ssl/`, enable HTTPS in Home Assistant Core:

```yaml
http:
  ssl_certificate: /ssl/fullchain.pem
  ssl_key: /ssl/privkey.pem
```

Then restart Home Assistant Core.

---

## Options Reference

### `lets_encrypt`

| Option | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `accept_terms` | `bool` | `false` | Set to `true` to accept the [Let's Encrypt Subscriber Agreement](https://letsencrypt.org/repository/) and enable SSL management. |
| `certfile` | `str` | `fullchain.pem` | Certificate filename written inside `/ssl/`. |
| `keyfile` | `str` | `privkey.pem` | Private key filename written inside `/ssl/`. |
| `staging` | `bool` | `false` | Optional. Use Let's Encrypt's staging environment for testing without consuming production rate limits. Staging certificates are **not trusted by browsers**. |
| `email` | `email` | *(unset)* | Optional. Contact email registered with Let's Encrypt for account & certificate notices. If omitted, registers without an email. |
| `unhealthy_provider_policy` | `str` | `grace_then_skip` | How to handle an unhealthy provider during renewal: `grace_then_skip` (exclude once `<= degraded_grace_days` remain), `always_skip`, or `strict`. |
| `degraded_grace_days` | `int` (`1–29`) | `7` | Days remaining before `grace_then_skip` excludes an unhealthy provider's domains/wildcards/aliases. |
| `provider_failure_threshold` | `int` (`1–20`) | `3` | Consecutive DDNS failures (with WAN online) before marking a provider `unhealthy`. |
| `provider_recovery_threshold` | `int` (`1–20`) | `3` | Consecutive DDNS successes required before auto-healing a previously excluded provider back into the certificate. |

### `mqtt` (Optional — Zero Supervisor Permissions)

Connects directly to your MQTT broker (e.g., the Home Assistant Mosquitto add-on at `core-mosquitto:1883`) to expose read-only Device Discovery health sensors and Strict Admin-Only command triggers (`force_renew` and `force_ddns`). See [docs/MQTT.md](https://github.com/modestpharaoh/hassio-multi-ddns-with-cert-addon/blob/master/docs/MQTT.md) for full setup, ACLs, and automation examples.

| Option | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `enabled` | `bool` | `false` | Enable the MQTT bridge sidecar. |
| `host` | `str` | `core-mosquitto` | MQTT broker hostname or IP. |
| `port` | `port` | `1883` | Broker port (`1883` plain internal or `8883` TLS). |
| `username` / `password` | `str` / `password` | *(optional)* | Dedicated MQTT broker credentials. |
| `tls` / `tls_insecure` / `ca_cert` | `bool` / `bool` / `str` | `false` / `false` / `""` | Enable TLS encryption and optional custom CA bundle path. |
| `discovery_prefix` | `str` | `homeassistant` | Home Assistant MQTT Discovery prefix (`[A-Za-z0-9_-]+`). |
| `base_topic` | `str` | `multi_ddns_cert` | Base topic prefix for state and admin command topics (`[A-Za-z0-9_-]+`). |
| `allow_force_renew` | `bool` | `true` | Enable Strict Admin-Only MQTT commands (`force_renew` / `force_ddns`). Fail-closed unless `command_token` is set (`>= 8` chars). |
| `command_token` | `password` | *(optional)* | Secret token required as payload for admin-only `mqtt.publish` commands (no UI `button` entities are exposed). |
| `force_renew_cooldown_seconds` | `int` (`900–86400`) | `3600` | Minimum cooldown between production MQTT-triggered renewals (in addition to the 3/week rolling budget). |

### General & Provider Options

| Option | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `duck_token` | `password` | *(optional)* | DuckDNS account token. Required only if a `duckdns.org` domain is configured. |
| `dynu_token` | `password` | *(optional)* | DynuDNS API key. Required only if a Dynu domain is configured. |
| `freemyip_token` | `password` | *(optional)* | FreeMyIP token. Required only if a `freemyip.com` domain is configured. |
| `domains` | `list(str)` | `[]` | Domains (and optional wildcard entries like `"*.my-home.duckdns.org"`) to update and include in the SSL certificate. |
| `aliases` | `list(object)` | `[]` | Optional custom-domain CNAME mappings (`domain` → `alias`). See [Custom Domain Aliases](#custom-domain-aliases). |
| `wildcard_alias` | `bool` | `false` | Enables `ipv4WildcardAlias` / `ipv6WildcardAlias` when updating DynuDNS IP records. |
| `ipv4` | `str` | *(auto)* | Optional static IPv4 address or URL returning your plain-text public IPv4. |
| `ipv6` | `str` | *(auto)* | Optional static IPv6 address or URL returning your plain-text public IPv6. |
| `seconds` | `int` (`≥ 60`) | `300` | Interval in seconds between public IP checks. |
| `ddns_heartbeat_seconds` | `int` (`300–86400`) | `1800` | Periodic keep-alive DDNS health heartbeat interval (default 30 minutes) when the public IP has not changed and live DNS matches. |
| `log_level` | `str` | `info` | One of `trace`, `debug`, `info`, `notice`, `warning`, `error`, `fatal`. |

---

## How Certificate Renewal Works

- **Persistent ACME Storage:** Certbot accounts, certificates, and logs are persisted under `/data/letsencrypt` so container restarts and upgrades reuse your existing Let's Encrypt account rather than creating new registrations.
- **Safe Atomic Deployment:** Your live `/ssl/fullchain.pem` and `/ssl/privkey.pem` are never moved or deleted before Certbot succeeds. On successful renewal, existing files are backed up to `.bak` and the new files are atomically moved into place.
- **Two-Step Wildcard Issuance:** Because DuckDNS and FreeMyIP store a single TXT record per domain, requesting both `example.duckdns.org` and `*.example.duckdns.org` simultaneously causes overlapping `_acme-challenge` values. When wildcards are present alongside base domains, the add-on validates base domains first, waits 120 seconds for DNS caches to clear, and then expands the certificate to include wildcards.
- **Renewal & Retry Schedule:** Certificates are checked every **12 hours** and renewed automatically when fewer than **30 days** remain (or immediately if configured domains or staging mode change). Failed attempts back off for **3 hours** before retrying.

---

## Custom Domain Aliases

To include a custom domain you own (e.g., `ha.example.com`) using one of your DDNS domains for DNS-01 validation:

1. Create a `CNAME` record at your registrar:
   ```text
   CNAME  ha.example.com                  ->  my-home.duckdns.org
   CNAME  _acme-challenge.ha.example.com  ->  _acme-challenge.my-home.duckdns.org
   ```
2. Add the mapping under `aliases`:
   ```yaml
   aliases:
     - domain: ha.example.com
       alias: my-home.duckdns.org
   ```

The add-on will publish the DNS-01 challenge through the backing DDNS provider and verify `_acme-challenge.ha.example.com`.

---

## Troubleshooting

### Testing Without Hitting Rate Limits
Set `lets_encrypt.staging: true` and `log_level: debug` when first configuring multiple domains/wildcards. Staging uses a separate Certbot lineage (`hass-cert-staging`), so once everything succeeds, simply switch `staging: false` and restart to issue your trusted production certificate.

### Let's Encrypt Rate Limits
If you hit a temporary Let's Encrypt rate limit (e.g., after repeated manual retries), check the retry timestamp in the log and wait until the window resets. Because ACME accounts persist in `/data/letsencrypt`, normal restarts will not consume new registration quota.

### Recovering Missing Certificates
If a previous version or external change left `/ssl/fullchain.pem` or `/ssl/privkey.pem` missing while `.bak` backups exist in `/ssl/`, this add-on automatically restores the missing file(s) from `.bak` on startup.

### Known Limitations
- A free DynuDNS account is limited to four subdomains.
- Only 64-bit architectures (`aarch64`, `amd64`) are supported, matching Home Assistant's supported platforms.

---

## Support

- Home Assistant [Community Forum][forum]
- Report bugs or feature requests on [GitHub Issues][issue]

[forum]: https://community.home-assistant.io
[issue]: https://github.com/modestpharaoh/hassio-multi-ddns-with-cert-addon/issues
[dynudns]: https://www.dynu.com
[duckdns]: https://www.duckdns.org
[freemyip]: https://freemyip.com
