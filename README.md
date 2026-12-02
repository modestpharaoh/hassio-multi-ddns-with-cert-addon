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

Keep multiple Dynamic DNS hostnames synchronized with your public IPv4/IPv6 address and automatically issue & renew a single Let's Encrypt SSL certificate (including wildcards and custom CNAME aliases) for Home Assistant.

## Features

- **Multi-Provider DDNS:** Update [DuckDNS][duckdns], [DynuDNS][dynudns], and [FreeMyIP][freemyip] together in one add-on.
- **Automated Let's Encrypt DNS-01 SSL:** Obtain a single SAN certificate covering all configured domains, wildcard subdomains (`*.example...`), and custom CNAME aliases.
- **Persistent ACME Account State:** Stores Certbot account & lineage state in `/data/letsencrypt` so restarts never burn Let's Encrypt registration rate limits.
- **Safe Atomic Deployment:** Live certificates in `/ssl/` remain untouched during renewal and are backed up and atomically swapped only after Certbot succeeds.
- **Staging Mode:** Test DNS-01 configuration against Let's Encrypt staging without hitting production rate limits.
- **IPv4 & IPv6 Support:** Auto-detects public IPs with fallback providers or accepts static IPs / custom lookup URLs.

## Supported Providers

| Provider | IPv4 / IPv6 DDNS | DNS-01 Challenge | Wildcard Certificates |
| :--- | :---: | :---: | :---: |
| [DuckDNS][duckdns] | Yes | Yes | Yes |
| [DynuDNS][dynudns] | Yes | Yes | Yes |
| [FreeMyIP][freemyip] | Yes | Yes | Yes |

## Installation

Click the button below to add this repository to your Home Assistant instance automatically:

[![Add Repository to Home Assistant](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fmodestpharaoh%2Fhassio-multi-ddns-with-cert-addon)

Or add it manually:

1. In Home Assistant, go to **Settings → Add-ons → Add-on Store**.
2. Click the menu icon (**⋮**) in the top-right corner and select **Repositories**.
3. Add: `https://github.com/modestpharaoh/hassio-multi-ddns-with-cert-addon`
4. Refresh the Add-on Store and install **Multi-DDNS-with-cert**.

## Documentation

- [Full Configuration & Setup Guide](./multi-ddns-with-cert/DOCS.md)
- [Changelog](./multi-ddns-with-cert/CHANGELOG.md)

## Credits

Inspired by the official Home Assistant DuckDNS add-on and [@koying's](https://github.com/koying) [dynudns-addon](https://github.com/koying/ha-addons/tree/main/dynudns-addon).

## License

Released under the [MIT License](./LICENSE).

[dynudns]: https://www.dynu.com
[duckdns]: https://www.duckdns.org
[freemyip]: https://freemyip.com
