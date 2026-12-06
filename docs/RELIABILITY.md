# Reliability, Graceful Degradation & Disaster Recovery

This document explains how **Multi-DDNS-with-cert** (`v4.0.0`) keeps Home Assistant's HTTPS certificate valid even when an upstream DDNS provider experiences an outage, while protecting against Let's Encrypt rate limits and false positives.

---

## 1. Provider Health State Machine

Each configured DDNS provider (`duckdns`, `dynu`, `freemyip`) tracks its own health in `/data/state.json`:

```mermaid
stateDiagram-v2
    [*] --> healthy
    healthy --> degraded: 1..(N-1) consecutive failures (WAN ok)
    degraded --> healthy: 1 success
    degraded --> unhealthy: >= N consecutive failures (default N=3)
    healthy --> auth_error: Invalid/missing token
    degraded --> auth_error: Invalid/missing token
    unhealthy --> recovering: 1..(M-1) consecutive successes
    auth_error --> recovering: 1..(M-1) consecutive successes
    recovering --> unhealthy: Any failure
    recovering --> healthy: >= M consecutive successes (default M=3)
```

### Protecting Against Local WAN Outages
* If both IPv4 and IPv6 lookups fail, **or** if multiple configured providers all fail with network errors in the exact same update cycle, the add-on treats the event as a **local WAN drop** (`wan_ok: false`).
* Individual provider failure counters are **not** incremented during local WAN outages, preventing false provider exclusions.

---

## 2. Degraded Certificate Renewal Policies

Controlled via `lets_encrypt.unhealthy_provider_policy`:

| Policy | Behavior When a Provider is `unhealthy` / `auth_error` |
| :--- | :--- |
| **`grace_then_skip`** *(default)* | If the live certificate still has **more than `degraded_grace_days` (default `7`) remaining**, renewal is deferred (retrying every 3 hours) so brief outages do not drop domains from your certificate. Once `<= 7` days remain—or if no live certificate exists, or an admin triggers `force_renew`—the unhealthy provider's domains are excluded and a valid **degraded** certificate is issued for all healthy providers. |
| **`always_skip`** | Immediately excludes unhealthy providers whenever certificate renewal runs. |
| **`strict`** | Never issues a partial certificate; waits until all configured providers succeed. |

### Coordinated Domain Exclusion
When provider `P` is excluded during degraded renewal, the add-on atomically excludes:
1. All base domains belonging to `P` (e.g., `my.freemyip.com`),
2. All wildcard domains belonging to `P` (e.g., `*.my.freemyip.com`), and
3. Any custom CNAME `aliases` whose backing `.alias` domain belongs to `P`.

### What If ALL Providers Are Unhealthy?
Certbot is **never** invoked with an empty domain list. The existing `/ssl/` certificate remains completely untouched, status is reported as `error` (`blocked_all_providers_unhealthy`), and the add-on retries after 3 hours.

### Removing a Domain or Provider Intentionally
Removing a domain or entire provider from `options.json` is **never** flagged as `degraded`:
* `/data/state.json` prunes unconfigured providers on startup.
* Home Assistant MQTT Device Discovery automatically removes the old provider's entities.
* `excluded_domains` remains empty (`[]`) and Certbot performs a normal renewal for the remaining configured domains.

---

## 3. Anti-Rate-Limit Safeguards

1. **Persistent ACME Account State (`/data/letsencrypt`):** Survives restarts and upgrades so Let's Encrypt's 10 new registrations / 3 hours limit is never hit.
2. **Duplicate Degraded Certificate Suppression:** Renewal compares `domains_in_cert` against **`effective_domains`** (configured minus currently excluded). Once a degraded cert covers all healthy domains with `>= 30` days remaining, it is **not** re-issued every 3 hours.
3. **Auto-Healing Hysteresis & Cooldown:** When an excluded provider recovers, it must pass `provider_recovery_threshold` consecutive successes (default `3`) and a **6-hour** recovery cooldown before the certificate automatically expands back to the full SAN list.
4. **7-Day Rolling Production Budget (`/data/renewal_history.json`):** Caps production MQTT-forced and recovery renewals at **3 issuances per 168 hours**, maintaining safety headroom below Let's Encrypt's 5 duplicate certificates / week limit.

---

## 4. Atomic Deployment & Self-Healing Recovery

* Live certificates in `/ssl/` are **never moved or deleted** prior to Certbot succeeding.
* On success, `deploy_hook.sh`:
  1. Copies existing live files to `/ssl/<certfile>.bak` and `/ssl/<keyfile>.bak`,
  2. Copies dereferenced files (`cp -fL`) to `.tmp` paths inside `/ssl/`, and
  3. Atomically moves (`mv -f`) them into place.
* **Startup Self-Healing:** If either `/ssl/<certfile>` or `/ssl/<keyfile>` is missing on startup while its `.bak` exists, `run.sh` automatically restores the missing file before continuing.
