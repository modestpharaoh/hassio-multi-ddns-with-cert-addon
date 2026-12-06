# Home Assistant Add-on: Multi-DDNS with Cert

<p align="center">
  <img src="./multi-ddns-with-cert/logo.png" alt="Multi-DDNS with Cert Logo" width="220" />
</p>

<p align="center">
  <img src="https://img.shields.io/badge/aarch64-yes-green.svg" alt="Supports aarch64 Architecture" />
  <img src="https://img.shields.io/badge/amd64-yes-green.svg" alt="Supports amd64 Architecture" />
  <img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="MIT License" />
  <img src="https://img.shields.io/badge/Alpine-3.24-0D597F.svg" alt="Alpine 3.24" />
</p>

Keep multiple Dynamic DNS hostnames synchronized with your public IPv4/IPv6 address, automatically issue & renew resilient Let's Encrypt SSL certificates (including wildcards and custom CNAME aliases), and monitor everything in Home Assistant via zero-permission **MQTT Discovery**.

## Features

- **Multi-Provider DDNS:** Update [DuckDNS][duckdns], [DynuDNS][dynudns], and [FreeMyIP][freemyip] together in one add-on with IP-change detection, live DNS `dig` drift detection, and 30-minute health heartbeats.
- **Resilient Certificate Renewal:** Tracks per-provider health (with local WAN-outage protection), gracefully excludes failing providers' domains/wildcards/aliases under `grace_then_skip` so HTTPS never expires due to a single provider outage, and auto-heals once the provider recovers.
- **Zero-Supervisor-Permission MQTT Observability:** Optional `paho-mqtt` sidecar connects directly to `core-mosquitto` over the HA Docker network (`hassio_api: false`, `homeassistant_api: false`), exposing read-only Device Discovery sensors with LWT availability and diff-before-publish caching (zero HA Recorder DB spam).
- **Strict Admin-Only MQTT Commands:** Trigger on-demand certificate renewal or DDNS updates via admin-only `mqtt.publish` protected by a constant-time `command_token`, retained-message replay defense, `flock` mutex, cooldown, and a 7-day rolling issuance budget.
- **Persistent ACME State & Safe Atomic Deployment:** Stores Certbot state in `/data/letsencrypt`, verifies DNS-01 propagation in a single batched pass across each provider's authoritative nameservers (preventing ACME idle keep-alive drops), retries once on transient ACME socket disconnects, and deploys `/ssl/` certificates atomically with `.bak` self-healing.

## Supported Providers

| Provider | IPv4 / IPv6 DDNS | DNS-01 Challenge | Wildcard Certificates | Health & MQTT Sensors |
| :--- | :---: | :---: | :---: | :---: |
| [DuckDNS][duckdns] | Yes | Yes | Yes | Yes |
| [DynuDNS][dynudns] | Yes | Yes | Yes | Yes |
| [FreeMyIP][freemyip] | Yes | Yes | Yes | Yes |

## Installation

Click the button below to add this repository to your Home Assistant instance automatically:

[![Add Repository to Home Assistant](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fmodestpharaoh%2Fhassio-multi-ddns-with-cert-addon)

Or add it manually:

1. In Home Assistant, go to **Settings → Add-ons → Add-on Store**.
2. Click the menu icon (**⋮**) in the top-right corner and select **Repositories**.
3. Add: `https://github.com/modestpharaoh/hassio-multi-ddns-with-cert-addon`
4. Refresh the Add-on Store and install **Multi-DDNS-with-cert**.

## Documentation

- [Add-on Setup & Options Reference](./multi-ddns-with-cert/DOCS.md)
- [System Architecture](./docs/ARCHITECTURE.md)
- [MQTT Sensors, Discovery & Admin Commands](./docs/MQTT.md)
- [Home Assistant Automations & Notifications](./docs/AUTOMATIONS.md)
- [Reliability, Graceful Degradation & Recovery](./docs/RELIABILITY.md)
- [Development & Testing Guide](./docs/DEVELOPMENT.md)
- [Changelog](./multi-ddns-with-cert/CHANGELOG.md)

## Credits

Inspired by the official Home Assistant DuckDNS add-on and [@koying's](https://github.com/koying) [dynudns-addon](https://github.com/koying/ha-addons/tree/main/dynudns-addon).

## License

Released under the [MIT License](./LICENSE).

[dynudns]: https://www.dynu.com
[duckdns]: https://www.duckdns.org
[freemyip]: https://freemyip.com
