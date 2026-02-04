# Home Assistant Add-on: Multi DDNS with cert

![Multi DDNS Logo](./multi-ddns-with-cert/logo.png)

This repository contains the **Multi DDNS with cert** add-on for Home Assistant.

![Supports aarch64 Architecture][aarch64-shield] ![Supports amd64 Architecture][amd64-shield] ![Supports armhf Architecture][armhf-shield] ![Supports i386 Architecture][i386-shield]

## About

The **Multi DDNS with cert** add-on automatically updates multiple DDNS IP addresses and provides integrated HTTPS support via Let's Encrypt. This add-on automatically creates and renews Home Assistant SSL certificates for multiple domains from the supported services.

Currently supported DDNS services:
- [Duck DNS][duckdns]
- [Dynu DNS][dynudns]
- [FreeMyIP][freemyip]

Special thanks to [@Koying](https://github.com/koying), as this code is inspired by the [dynudns-addon](https://github.com/koying/ha-addons/tree/main/dynudns-addon).

## Installation

1. Go to the Add-on Store → Click the **More** button (⋮) in the upper-right corner → Select **Repositories**  
2. Paste the following URL:
   [https://github.com/modestpharaoh/hassio-multi-ddns-with-cert-addon](https://github.com/modestpharaoh/hassio-multi-ddns-with-cert-addon)
3. Or, simply click the button below to add it automatically:

[![Add Repository](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fmodestpharaoh%2Fhassio-multi-ddns-with-cert-addon)
4. Refresh the Add-on Store
5. Install the **Multi-DDNS-with-cert** add-on

## License

All add-ons in this repository are released under the [MIT License](./LICENSE).

[aarch64-shield]: https://img.shields.io/badge/aarch64-yes-green.svg
[amd64-shield]: https://img.shields.io/badge/amd64-yes-green.svg
[armhf-shield]: https://img.shields.io/badge/armhf-yes-green.svg
[i386-shield]: https://img.shields.io/badge/i386-yes-green.svg
[dynudns]: https://www.dynu.com
[duckdns]: https://www.duckdns.org
[freemyip]: https://freemyip.com