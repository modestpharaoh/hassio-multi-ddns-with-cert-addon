#!/usr/bin/env bash
# shellcheck shell=bash

# Lightweight dual-mode logging helpers:
# - Inside run.sh (where bashio is loaded): delegates to bashio::log.*
# - Inside Certbot hook scripts (pure bash, no bashio): writes timestamped logs
#   to FD 3 (hook stdout) or stderr so command substitutions $(...) stay clean.
function _hook_log_out() {
  if { true >&3; } 2>/dev/null; then
    printf '%s\n' "$*" >&3
  else
    printf '%s\n' "$*" >&2
  fi
}

function log_debug() {
  if declare -F bashio::log.debug >/dev/null 2>&1; then
    bashio::log.debug "$*"
  else
    case "${ADDON_LOG_LEVEL:-info}" in
      debug|trace|all)
        _hook_log_out "[$(date +'%y-%m-%d %T')] DEBUG: $*"
        ;;
    esac
  fi
}

function log_info() {
  if declare -F bashio::log.info >/dev/null 2>&1; then
    bashio::log.info "$*"
  else
    case "${ADDON_LOG_LEVEL:-info}" in
      off|fatal|error|warning|notice) ;;
      *)
        _hook_log_out "[$(date +'%y-%m-%d %T')] INFO: $*"
        ;;
    esac
  fi
}

function log_warning() {
  if declare -F bashio::log.warning >/dev/null 2>&1; then
    bashio::log.warning "$*"
  else
    case "${ADDON_LOG_LEVEL:-info}" in
      off|fatal|error) ;;
      *)
        _hook_log_out "[$(date +'%y-%m-%d %T')] WARNING: $*"
        ;;
    esac
  fi
}

function log_error() {
  if declare -F bashio::log.error >/dev/null 2>&1; then
    bashio::log.error "$*"
  else
    printf '[%s] ERROR: %s\n' "$(date +'%y-%m-%d %T')" "$*" >&2
  fi
}

# Resolve an alias domain (from /data/options.json) to its backing DDNS domain.
# Returns the original domain if no alias mapping exists.
function resolve_alias_target() {
  local domain="$1"
  local target=""

  if [ -f /data/options.json ]; then
    target="$(jq -r --arg dom "${domain}" '.aliases[]? | select(.domain == $dom) | .alias // empty' /data/options.json 2>/dev/null | head -n 1)"
  fi

  if [ -n "${target}" ]; then
    echo "${target}"
  else
    echo "${domain}"
  fi
}

# Get the Dynu Domain ID for the given domain and API token.
# Usage: get_dynu_domain_id "$domain" "$token"
function get_dynu_domain_id() {
  local domain="$1"
  local dynu_token="$2"
  local repeat_count=3
  local failed=1
  local i resp domain_id

  for ((i = 1; i <= repeat_count; i++)); do
    log_debug "Domain ${domain}: Attempt #${i}: Querying Dynu API for domain list..."
    if resp="$(curl -s -f -m 20 -X GET "https://api.dynu.com/v2/dns" \
      -H "accept: application/json" \
      -H "API-Key: ${dynu_token}")"; then
      failed=0
      break
    fi
    log_warning "Domain ${domain}: Attempt #${i}: Failed calling Dynu API to list domains."
    sleep 2
  done

  if [ "${failed}" -eq 0 ]; then
    domain_id="$(printf '%s' "${resp}" \
      | jq -r --arg domain "${domain}" '.domains[]? | select(.name == $domain) | .id // empty' 2>/dev/null \
      | head -n 1)"
    if [[ "${domain_id}" =~ ^[0-9]+$ ]]; then
      log_debug "Domain ${domain}: Resolved Dynu ID: ${domain_id}"
      echo "${domain_id}"
      return 0
    fi
    log_warning "Domain ${domain}: Not found in Dynu account!"
    return 1
  fi

  log_warning "Domain ${domain}: Failed to fetch Dynu domain ID after ${repeat_count} attempts!"
  return 1
}

# Check whether a domain's live DNS A/AAAA record has drifted from our current public IP(s).
# Returns 0 if drifted (update needed), 1 if DNS matches (or dig unavailable / resolver unreachable).
# Usage: domain_ip_drifted "$domain" "$expected_ipv4" "$expected_ipv6"
function domain_ip_drifted() {
  local domain="$1"
  local expected_v4="${2:-}"
  local expected_v6="${3:-}"
  local resolver ans

  if ! command -v dig >/dev/null 2>&1; then
    return 1
  fi

  if [ -n "${expected_v4}" ]; then
    ans=""
    for resolver in "@1.1.1.1" "@8.8.8.8" ""; do
      if [ -n "${resolver}" ]; then
        ans="$(dig +short +time=4 +tries=1 A "${resolver}" "${domain}" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)"
      else
        ans="$(dig +short +time=4 +tries=1 A "${domain}" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)"
      fi
      if [ -n "${ans}" ]; then
        break
      fi
    done

    if [ -n "${ans}" ] && ! printf '%s\n' "${ans}" | grep -Fxq "${expected_v4}"; then
      log_info "Domain ${domain}: DNS A record drifted (DNS='${ans//$'\n'/,}' != public='${expected_v4}'); triggering update."
      return 0
    fi
  fi

  if [ -n "${expected_v6}" ]; then
    ans=""
    for resolver in "@1.1.1.1" "@8.8.8.8" ""; do
      if [ -n "${resolver}" ]; then
        ans="$(dig +short +time=4 +tries=1 AAAA "${resolver}" "${domain}" 2>/dev/null | grep -E ':' || true)"
      else
        ans="$(dig +short +time=4 +tries=1 AAAA "${domain}" 2>/dev/null | grep -E ':' || true)"
      fi
      if [ -n "${ans}" ]; then
        break
      fi
    done

    if [ -n "${ans}" ] && ! printf '%s\n' "${ans}" | grep -Fxqi "${expected_v6}"; then
      log_info "Domain ${domain}: DNS AAAA record drifted (DNS='${ans//$'\n'/,}' != public='${expected_v6}'); triggering update."
      return 0
    fi
  fi

  return 1
}

# Discover authoritative nameservers for the domain's parent zone (walking up labels).
# Usage: get_authoritative_ns "$domain"
function get_authoritative_ns() {
  local candidate="$1"
  local ns_list=""

  while [[ "${candidate}" == *.* ]]; do
    ns_list="$(dig +short +time=5 +tries=1 NS @1.1.1.1 "${candidate}" 2>/dev/null \
      || dig +short +time=5 +tries=1 NS @8.8.8.8 "${candidate}" 2>/dev/null \
      || true)"
    ns_list="$(printf '%s\n' "${ns_list}" | sed 's/\.$//' | grep -E '^[A-Za-z0-9._-]+$' | sort -u)"
    if [ -n "${ns_list}" ]; then
      printf '%s\n' "${ns_list}"
      return 0
    fi
    candidate="${candidate#*.}"
  done
  return 1
}

# Verify DNS-01 TXT record propagation across BOTH 8.8.8.8 and 1.1.1.1 AND all
# authoritative nameservers (when not a CNAME alias), plus an initial delay to
# avoid negative DNS caching and a 45s post-match settle wait for anycast NS sync.
# Usage: verify_challenge "$domain" "$expected_txt_value"
function verify_challenge() {
  local domain="$1"
  local expected_txt="$2"
  local txt_record="_acme-challenge.${domain}"
  local initial_delay=15
  local timeout_seconds=240
  local check_interval=10
  local settle_seconds=45
  local elapsed=0
  local resolvers=("@8.8.8.8" "@1.1.1.1")
  local cname_target=""
  local ns=""
  local resolver txt_value dig_rc
  local missing=()
  local public_reachable=0

  if ! command -v dig &> /dev/null; then
    log_warning "dig command not found; sleeping 60 seconds blindly for DNS propagation."
    sleep 60
    return 0
  fi

  log_info "Domain ${domain}: Waiting ${initial_delay}s before DNS polling to avoid negative caching..."
  sleep "${initial_delay}"

  # Include authoritative nameservers unless _acme-challenge is a CNAME alias
  cname_target="$(dig +short +time=5 +tries=1 CNAME @1.1.1.1 "${txt_record}" 2>/dev/null || true)"
  if [ -z "${cname_target}" ]; then
    while IFS= read -r ns; do
      [ -n "${ns}" ] && resolvers+=("@${ns}")
    done < <(get_authoritative_ns "${domain}")
  else
    log_debug "Domain ${domain}: ${txt_record} is a CNAME (${cname_target}); verifying via public recursive resolvers."
  fi

  log_info "Domain ${domain}: Waiting up to ${timeout_seconds}s for ${txt_record} to propagate across all ${#resolvers[@]} DNS servers (${resolvers[*]})..."

  while [ "${elapsed}" -lt "${timeout_seconds}" ]; do
    missing=()
    public_reachable=0

    for resolver in "${resolvers[@]}"; do
      txt_value="$(dig +short +time=5 +tries=1 TXT "${resolver}" "${txt_record}" 2>/dev/null | tr -d '"')"
      dig_rc=$?
      if [ "${dig_rc}" -eq 0 ]; then
        public_reachable=1
      fi
      log_debug "Domain ${domain}: TXT ${resolver} for ${txt_record}: ${txt_value:-<empty>}"

      if [ -z "${txt_value}" ] || ! printf '%s\n' "${txt_value}" | grep -Fxq "${expected_txt}"; then
        missing+=("${resolver}")
      fi
    done

    if [ "${#missing[@]}" -eq 0 ]; then
      log_info "Domain ${domain}: Verified TXT record across all ${#resolvers[@]} DNS servers; waiting ${settle_seconds}s for global anycast NS sync..."
      sleep "${settle_seconds}"
      return 0
    fi

    # Fallback to system DNS only if external DNS queries are blocked on this network
    if [ "${public_reachable}" -eq 0 ]; then
      txt_value="$(dig +short +time=5 +tries=1 TXT "${txt_record}" 2>/dev/null | tr -d '"')"
      log_debug "Domain ${domain}: TXT system-dns fallback for ${txt_record}: ${txt_value:-<empty>}"
      if [ -n "${txt_value}" ] && printf '%s\n' "${txt_value}" | grep -Fxq "${expected_txt}"; then
        log_info "Domain ${domain}: Verified TXT record via system-dns; waiting ${settle_seconds}s for global propagation..."
        sleep "${settle_seconds}"
        return 0
      fi
    else
      log_debug "Domain ${domain}: Still waiting on ${#missing[@]}/${#resolvers[@]} DNS servers: ${missing[*]}"
    fi

    sleep "${check_interval}"
    elapsed=$((elapsed + check_interval))
  done

  log_warning "Domain ${domain}: Timed out after ${timeout_seconds}s waiting for full DNS quorum (missing: ${missing[*]:-none}); sleeping ${settle_seconds}s before letting Certbot try."
  sleep "${settle_seconds}"
  return 0
}

# Deploy DuckDNS TXT record.
# Usage: deploy_duck_txt_record "$target_domain" "$token" "$txt_value" ["$verify_domain"]
function deploy_duck_txt_record() {
  local domain="$1"
  local duck_token="$2"
  local txt_value="$3"
  local verify_domain="${4:-$domain}"
  local repeat_count=3
  local failed=1
  local i response

  for ((i = 1; i <= repeat_count; i++)); do
    log_debug "Domain ${domain}: Attempt #${i}: Deploying DuckDNS TXT challenge..."
    if response="$(curl -s -f -m 15 "https://www.duckdns.org/update?domains=${domain}&token=${duck_token}&txt=${txt_value}&verbose=true")"; then
      log_debug "Domain ${domain}: DuckDNS TXT update response: ${response}"
      if [[ "${response}" == OK* ]]; then
        failed=0
        break
      fi
    fi
    log_warning "Domain ${domain}: Attempt #${i}: Failed updating DuckDNS TXT record."
    sleep 3
  done

  if [ "${failed}" -ne 0 ]; then
    log_error "Domain ${domain}: Failed deploying DuckDNS TXT record after ${repeat_count} attempts!"
    return 1
  fi

  verify_challenge "${verify_domain}" "${txt_value}"
  return 0
}

# Clear DuckDNS TXT record.
# Usage: rm_duck_txt_record "$domain" "$token"
function rm_duck_txt_record() {
  local domain="$1"
  local duck_token="$2"
  local clear_resp

  log_debug "Domain ${domain}: Cleaning up DuckDNS TXT record..."
  clear_resp="$(curl -s -f -m 15 "https://www.duckdns.org/update?domains=${domain}&token=${duck_token}&txt=removed&clear=true" 2>/dev/null || true)"
  log_debug "Domain ${domain}: Clear DuckDNS TXT response: ${clear_resp}"
  return 0
}

# Deploy DynuDNS _acme-challenge TXT record.
# Usage: deploy_dynu_txt_record "$target_domain" "$token" "$txt_value" "$domain_id" ["$verify_domain"]
function deploy_dynu_txt_record() {
  local domain="$1"
  local dynu_token="$2"
  local txt_value="$3"
  local domain_id="$4"
  local verify_domain="${5:-$domain}"
  local repeat_count=3
  local failed=1
  local i payload resp

  payload="$(jq -n \
    --arg txt "${txt_value}" \
    '{nodeName: "_acme-challenge", recordType: "TXT", textData: $txt, state: true, ttl: 90}')"

  for ((i = 1; i <= repeat_count; i++)); do
    log_debug "Domain ${domain}: Attempt #${i}: Deploying DynuDNS TXT challenge..."
    if resp="$(curl -s -f -m 15 -X POST "https://api.dynu.com/v2/dns/${domain_id}/record" \
      -H "API-Key: ${dynu_token}" \
      -H "Content-Type: application/json" \
      --data "${payload}")"; then
      failed=0
      break
    fi
    log_warning "Domain ${domain}: Attempt #${i}: Failed updating DynuDNS TXT record."
    sleep 3
  done

  if [ "${failed}" -eq 0 ]; then
    log_debug "Domain ${domain}: DynuDNS TXT deploy response: ${resp}"
  else
    log_error "Domain ${domain}: Failed deploying DynuDNS TXT record after ${repeat_count} attempts!"
    return 1
  fi

  verify_challenge "${verify_domain}" "${txt_value}"
  return 0
}

# Delete _acme-challenge TXT records for a DynuDNS domain (leaving other TXT records intact).
# Usage: rm_dynu_txt_records "$domain" "$token" "$domain_id"
function rm_dynu_txt_records() {
  local domain="$1"
  local dynu_token="$2"
  local domain_id="$3"
  local repeat_count=3
  local failed=1
  local i raw_resp records record del_resp

  log_debug "Domain ${domain}: Cleaning up DynuDNS _acme-challenge TXT records..."

  for ((i = 1; i <= repeat_count; i++)); do
    log_debug "Domain ${domain}: Attempt #${i}: Fetching DynuDNS records..."
    if raw_resp="$(curl -s -f -m 15 -X GET "https://api.dynu.com/v2/dns/${domain_id}/record" \
      -H "accept: application/json" \
      -H "API-Key: ${dynu_token}")"; then
      failed=0
      break
    fi
    log_warning "Domain ${domain}: Attempt #${i}: Failed fetching DynuDNS records."
    sleep 2
  done

  if [ "${failed}" -ne 0 ]; then
    log_warning "Domain ${domain}: Failed fetching DynuDNS records after ${repeat_count} attempts."
    return 1
  fi

  records="$(printf '%s' "${raw_resp}" \
    | jq -r '.dnsRecords[]? | select(.recordType == "TXT" and .nodeName == "_acme-challenge") | .id // empty' 2>/dev/null)"
  log_debug "Domain ${domain}: _acme-challenge TXT record IDs to delete: ${records:-none}"

  for record in ${records}; do
    log_debug "Domain ${domain}: Deleting DynuDNS TXT record ID: ${record}"
    del_resp="$(curl -s -f -m 15 -X DELETE "https://api.dynu.com/v2/dns/${domain_id}/record/${record}" \
      -H "API-Key: ${dynu_token}" \
      -H "accept: application/json" 2>/dev/null || true)"
    log_debug "Domain ${domain}: Record ID ${record} delete response: ${del_resp}"
  done

  return 0
}

# Deploy FreeMyIP TXT record.
# Usage: deploy_freemyip_txt_record "$target_domain" "$token" "$txt_value" ["$verify_domain"]
function deploy_freemyip_txt_record() {
  local domain="$1"
  local freemyip_token="$2"
  local txt_value="$3"
  local verify_domain="${4:-$domain}"
  local repeat_count=3
  local failed=1
  local i response

  for ((i = 1; i <= repeat_count; i++)); do
    log_debug "Domain ${domain}: Attempt #${i}: Deploying FreeMyIP TXT challenge..."
    if response="$(curl -s -f -m 15 "https://freemyip.com/update?token=${freemyip_token}&domain=${domain}&txt=${txt_value}")"; then
      log_debug "Domain ${domain}: FreeMyIP TXT update response: ${response}"
      if [[ -n "${response}" && "${response}" != ERROR* ]]; then
        failed=0
        break
      fi
    fi
    log_warning "Domain ${domain}: Attempt #${i}: Failed updating FreeMyIP TXT record."
    sleep 3
  done

  if [ "${failed}" -ne 0 ]; then
    log_error "Domain ${domain}: Failed deploying FreeMyIP TXT record after ${repeat_count} attempts!"
    return 1
  fi

  verify_challenge "${verify_domain}" "${txt_value}"
  return 0
}

# Clear FreeMyIP TXT record using FreeMyIP's documented txt=null parameter.
# Usage: rm_freemyip_txt_record "$domain" "$token"
function rm_freemyip_txt_record() {
  local domain="$1"
  local freemyip_token="$2"
  local clear_resp

  log_debug "Domain ${domain}: Cleaning up FreeMyIP TXT record..."
  clear_resp="$(curl -s -f -m 15 "https://freemyip.com/update?token=${freemyip_token}&domain=${domain}&txt=null" 2>/dev/null || true)"
  log_debug "Domain ${domain}: Clear FreeMyIP TXT response: ${clear_resp}"
  return 0
}
