#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2016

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

# Execute curl reading sensitive URL and/or headers from stdin (-K -) so API tokens
# and keys are never exposed in process arguments (ps aux / /proc/<pid>/cmdline).
# Usage: curl_secret_cfg "$timeout_sec" "$url" ["$extra_header"] [-- extra curl args...]
function curl_secret_cfg() {
  local timeout_s="$1"
  local url="$2"
  local extra_hdr="${3:-}"
  shift $(( $# >= 3 ? 3 : $# ))

  local escaped_url="${url//\\/\\\\}"
  escaped_url="${escaped_url//\"/\\\"}"

  if [ -n "${extra_hdr}" ]; then
    local escaped_hdr="${extra_hdr//\\/\\\\}"
    escaped_hdr="${escaped_hdr//\"/\\\"}"
    printf 'url = "%s"\nheader = "%s"\n' "${escaped_url}" "${escaped_hdr}" \
      | curl -s -f -m "${timeout_s}" "$@" -K -
  else
    printf 'url = "%s"\n' "${escaped_url}" \
      | curl -s -f -m "${timeout_s}" "$@" -K -
  fi
}

# Validate IPv4 dotted-quad address (0-255 per octet)
function is_valid_ipv4() {
  local ip="${1:-}"
  [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS='.'
  local -a octets=()
  read -r -a octets <<< "${ip}"
  local o
  for o in "${octets[@]}"; do
    [ "${o}" -le 255 ] 2>/dev/null || return 1
  done
  return 0
}

# Validate IPv6 address format (hex digits & colons, max 45 chars)
function is_valid_ipv6() {
  local ip="${1:-}"
  if [ "${#ip}" -lt 2 ] || [ "${#ip}" -gt 45 ]; then
    return 1
  fi
  [[ "${ip}" == *:* ]] || return 1
  [[ "${ip}" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
  return 0
}

# Resolve an alias domain (from /data/options.json) to its backing DDNS domain.
# Returns the original domain if no alias mapping exists.
function resolve_alias_target() {
  local domain="$1"
  local target=""
  local opts_file="${OPTIONS_FILE:-/data/options.json}"

  if [ -f "${opts_file}" ]; then
    target="$(jq -r --arg dom "${domain}" '.aliases[]? | select(.domain == $dom) | .alias // empty' "${opts_file}" 2>/dev/null | head -n 1)"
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
    if resp="$(curl_secret_cfg 20 "https://api.dynu.com/v2/dns" "API-Key: ${dynu_token}" \
      -X GET -H "accept: application/json")"; then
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
  local ns_list="" resolver="" raw_ns=""

  while [[ "${candidate}" == *.* ]]; do
    ns_list=""
    for resolver in "@1.1.1.1" "@8.8.8.8" ""; do
      if [ -n "${resolver}" ]; then
        raw_ns="$(dig +short +time=3 +tries=2 NS "${resolver}" "${candidate}" 2>/dev/null || true)"
      else
        raw_ns="$(dig +short +time=3 +tries=2 NS "${candidate}" 2>/dev/null || true)"
      fi
      ns_list="$(printf '%s\n' "${raw_ns}" | sed 's/\.$//' | grep -E '^[A-Za-z0-9._-]+$' | sort -u)"
      if [ -n "${ns_list}" ]; then
        printf '%s\n' "${ns_list}"
        return 0
      fi
    done
    candidate="${candidate#*.}"
  done
  return 1
}

# Verify DNS-01 TXT record propagation for one or more challenges using ONLY the
# authoritative nameservers of each provider zone (no 1.1.1.1 / 8.8.8.8 recursive
# resolvers), with a single initial delay, sticky per-NS quorum tracking, wall-clock
# timeout, and a single post-quorum anycast settle wait.
# Usage: verify_challenges_batch "domain|target_domain|expected_txt" [...]
function verify_challenges_batch() {
  local entries=("$@")
  if [ "${#entries[@]}" -eq 0 ]; then
    return 0
  fi

  local initial_delay="${DNS_INITIAL_DELAY:-15}"
  local timeout_seconds="${DNS_VERIFY_TIMEOUT:-180}"
  local check_interval="${DNS_CHECK_INTERVAL:-5}"
  local settle_seconds="${DNS_SETTLE_SECONDS:-30}"

  if ! command -v dig &> /dev/null; then
    log_warning "dig command not found; sleeping 60 seconds blindly for DNS propagation."
    sleep 60
    return 0
  fi

  log_info "Waiting ${initial_delay}s before authoritative DNS polling for ${#entries[@]} challenge(s)..."
  sleep "${initial_delay}"

  local -a entry_domains=()
  local -a entry_targets=()
  local -a entry_txts=()
  local -a entry_pending_ns=()
  local entry dom tgt txt ns resolvers_str
  local -a ns_arr=()

  for entry in "${entries[@]}"; do
    IFS='|' read -r dom tgt txt <<< "${entry}"
    [ -n "${dom}" ] || continue
    tgt="${tgt:-$dom}"
    resolvers_str=""

    while IFS= read -r ns; do
      [ -n "${ns}" ] && resolvers_str="${resolvers_str:+${resolvers_str} }@${ns}"
    done < <(get_authoritative_ns "${tgt}")

    if [ -z "${resolvers_str}" ]; then
      log_warning "Domain ${dom}: Could not discover authoritative nameservers for ${tgt}; falling back to system DNS."
      resolvers_str="__SYSTEM_DNS__"
    else
      read -r -a ns_arr <<< "${resolvers_str}"
      log_info "Domain ${dom}: Waiting up to ${timeout_seconds}s for _acme-challenge.${tgt} across ${#ns_arr[@]} authoritative DNS server(s) (${resolvers_str})..."
    fi

    entry_domains+=("${dom}")
    entry_targets+=("${tgt}")
    entry_txts+=("${txt}")
    entry_pending_ns+=("${resolvers_str}")
  done

  if [ "${#entry_domains[@]}" -eq 0 ]; then
    return 0
  fi

  local start_ts now_ts elapsed total_pending idx txt_record expected_txt resolver txt_value
  local -a pending_arr=()
  local -a still_missing=()
  start_ts="$(date +%s)"

  while true; do
    total_pending=0

    for idx in "${!entry_domains[@]}"; do
      [ -n "${entry_pending_ns[${idx}]}" ] || continue

      dom="${entry_domains[${idx}]}"
      tgt="${entry_targets[${idx}]}"
      expected_txt="${entry_txts[${idx}]}"
      txt_record="_acme-challenge.${tgt}"
      pending_arr=()
      still_missing=()
      read -r -a pending_arr <<< "${entry_pending_ns[${idx}]}"

      for resolver in "${pending_arr[@]}"; do
        if [ "${resolver}" = "__SYSTEM_DNS__" ]; then
          txt_value="$(dig +short +time=3 +tries=2 TXT "${txt_record}" 2>/dev/null | tr -d '"')"
          log_debug "Domain ${dom}: TXT system-dns for ${txt_record}: ${txt_value:-<empty>}"
        else
          txt_value="$(dig +short +time=3 +tries=2 TXT "${resolver}" "${txt_record}" 2>/dev/null | tr -d '"')"
          log_debug "Domain ${dom}: TXT ${resolver} for ${txt_record}: ${txt_value:-<empty>}"
        fi

        if [ -z "${txt_value}" ] || ! printf '%s\n' "${txt_value}" | grep -Fxq "${expected_txt}"; then
          still_missing+=("${resolver}")
        fi
      done

      if [ "${#still_missing[@]}" -eq 0 ]; then
        entry_pending_ns["${idx}"]=""
        log_info "Domain ${dom}: Verified TXT record across all authoritative DNS servers."
      else
        entry_pending_ns["${idx}"]="${still_missing[*]}"
        total_pending=$((total_pending + ${#still_missing[@]}))
        log_debug "Domain ${dom}: Still waiting on ${#still_missing[@]} authoritative DNS server(s): ${still_missing[*]}"
      fi
    done

    if [ "${total_pending}" -eq 0 ]; then
      log_info "Verified TXT record(s) across all authoritative DNS servers; waiting ${settle_seconds}s for global anycast NS sync..."
      sleep "${settle_seconds}"
      return 0
    fi

    now_ts="$(date +%s)"
    elapsed=$((now_ts - start_ts))
    if [ "${elapsed}" -ge "${timeout_seconds}" ]; then
      break
    fi

    sleep "${check_interval}"
  done

  for idx in "${!entry_domains[@]}"; do
    if [ -n "${entry_pending_ns[${idx}]}" ]; then
      log_warning "Domain ${entry_domains[${idx}]}: Timed out after ${timeout_seconds}s waiting for authoritative DNS quorum (missing: ${entry_pending_ns[${idx}]}); letting Certbot proceed."
    fi
  done
  return 0
}

# Verify a single DNS-01 TXT record across authoritative nameservers.
# Usage: verify_challenge "$domain" "$expected_txt_value" ["$target_domain"]
function verify_challenge() {
  local domain="$1"
  local expected_txt="$2"
  local target_domain="${3:-$domain}"

  verify_challenges_batch "${domain}|${target_domain}|${expected_txt}"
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
    if response="$(curl_secret_cfg 15 "https://www.duckdns.org/update?domains=${domain}&token=${duck_token}&txt=${txt_value}&verbose=true")"; then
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

  if [ "${AUTH_DEFER_VERIFY:-false}" != "true" ]; then
    verify_challenge "${verify_domain}" "${txt_value}" "${domain}"
  fi
  return 0
}

# Clear DuckDNS TXT record.
# Usage: rm_duck_txt_record "$domain" "$token"
function rm_duck_txt_record() {
  local domain="$1"
  local duck_token="$2"
  local clear_resp

  log_debug "Domain ${domain}: Cleaning up DuckDNS TXT record..."
  clear_resp="$(curl_secret_cfg 15 "https://www.duckdns.org/update?domains=${domain}&token=${duck_token}&txt=removed&clear=true" "" 2>/dev/null || true)"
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
    if resp="$(curl_secret_cfg 15 "https://api.dynu.com/v2/dns/${domain_id}/record" "API-Key: ${dynu_token}" \
      -X POST -H "Content-Type: application/json" --data "${payload}")"; then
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

  if [ "${AUTH_DEFER_VERIFY:-false}" != "true" ]; then
    verify_challenge "${verify_domain}" "${txt_value}" "${domain}"
  fi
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
    if raw_resp="$(curl_secret_cfg 15 "https://api.dynu.com/v2/dns/${domain_id}/record" "API-Key: ${dynu_token}" \
      -X GET -H "accept: application/json")"; then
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

  while IFS= read -r record; do
    [[ "${record}" =~ ^[0-9]+$ ]] || continue
    log_debug "Domain ${domain}: Deleting DynuDNS TXT record ID: ${record}"
    del_resp="$(curl_secret_cfg 15 "https://api.dynu.com/v2/dns/${domain_id}/record/${record}" "API-Key: ${dynu_token}" \
      -X DELETE -H "accept: application/json" 2>/dev/null || true)"
    log_debug "Domain ${domain}: Record ID ${record} delete response: ${del_resp}"
  done <<< "${records}"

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
    if response="$(curl_secret_cfg 15 "https://freemyip.com/update?token=${freemyip_token}&domain=${domain}&txt=${txt_value}")"; then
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

  if [ "${AUTH_DEFER_VERIFY:-false}" != "true" ]; then
    verify_challenge "${verify_domain}" "${txt_value}" "${domain}"
  fi
  return 0
}

# Clear FreeMyIP TXT record using FreeMyIP's documented txt=null parameter.
# Usage: rm_freemyip_txt_record "$domain" "$token"
function rm_freemyip_txt_record() {
  local domain="$1"
  local freemyip_token="$2"
  local clear_resp

  log_debug "Domain ${domain}: Cleaning up FreeMyIP TXT record..."
  clear_resp="$(curl_secret_cfg 15 "https://freemyip.com/update?token=${freemyip_token}&domain=${domain}&txt=null" "" 2>/dev/null || true)"
  log_debug "Domain ${domain}: Clear FreeMyIP TXT response: ${clear_resp}"
  return 0
}
