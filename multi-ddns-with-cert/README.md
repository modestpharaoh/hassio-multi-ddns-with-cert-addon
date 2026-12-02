# Home Assistant Add-on: Multi-DDNS with Cert

<p align="center">
  <img src="./logo.png" alt="Multi-DDNS with Cert Logo" width="200" />
</p>

![Supports aarch64 Architecture][aarch64-shield]
![Supports amd64 Architecture][amd64-shield]

Automatically synchronize your public IPv4/IPv6 address across multiple DDNS providers and manage Let's Encrypt SSL certificates (including wildcards and custom aliases) for Home Assistant.

## Supported DDNS Providers

- [DuckDNS][duckdns]
- [DynuDNS][dynudns]
- [FreeMyIP][freemyip]

## Key Capabilities

- Single Let's Encrypt DNS-01 certificate covering multiple domains and wildcard subdomains across all three providers
- Persistent ACME account storage under `/data/letsencrypt`
- Safe, atomic certificate deployment to `/ssl/` with automatic `.bak` backups
- Staging mode for rate-limit-free configuration testing

## Documentation

See [DOCS.md](./DOCS.md) for complete setup, configuration options, wildcard/alias instructions, and troubleshooting, and [CHANGELOG.md](./CHANGELOG.md) for release notes.

## License

Released under the [MIT License](../LICENSE).

[aarch64-shield]: https://img.shields.io/badge/aarch64-yes-green.svg
[amd64-shield]: https://img.shields.io/badge/amd64-yes-green.svg
[dynudns]: https://www.dynu.com
[duckdns]: https://www.duckdns.org
[freemyip]: https://freemyip.com
