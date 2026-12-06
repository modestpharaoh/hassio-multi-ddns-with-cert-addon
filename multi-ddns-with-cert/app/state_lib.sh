#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2016

# State management, provider health tracking, token sanitization,
# degraded-domain filtering, and 7-day Certbot issuance budget helpers.
# Pure Bash + jq (zero bashio dependency so it is fully unit-testable).

ADDON_VERSION="${ADDON_VERSION:-4.0.0}"
STATE_FILE="${STATE_FILE:-/data/state.json}"
RENEWAL_HISTORY_FILE="${RENEWAL_HISTORY_FILE:-/data/renewal_history.json}"
OPTIONS_FILE="${OPTIONS_FILE:-/data/options.json}"

_STATE_JSON=""
_LAST_FLUSHED_CANONICAL=""

# Return current UTC ISO-8601 timestamp
function iso_now() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

# Map a domain (with or without leading "*.") to its DDNS provider name
function provider_for_domain() {
  local d="${1#\*.}"
  if [[ "${d}" == *"duckdns.org" ]]; then
    echo "duckdns"
  elif [[ "${d}" == *"freemyip.com" ]]; then
    echo "freemyip"
  else
    echo "dynu"
  fi
}

# Sanitize error messages so tokens, API keys, passwords, and query strings never leak
function sanitize_error_msg() {
  local raw="${1:-}"
  local cleaned
  cleaned="$(printf '%s' "${raw}" \
    | tr '\r\n' '  ' \
    | sed -E \
      -e 's/([?&](token|api_key|apikey|password|pwd|secret)=)[^&[:space:]]+/\1[REDACTED]/gi' \
      -e 's/(API-Key:[[:space:]]*)[^[:space:]]+/\1[REDACTED]/gi' \
      -e 's/(https?:\/\/[^[:space:]?]+)\?[^[:space:]]+/\1?[REDACTED]/gi' \
      -e 's/[[:space:]]+/ /g; s/^ //; s/ $//' \
    | cut -c1-160)"
  printf '%s' "${cleaned}"
}

# Initialize in-memory state from STATE_FILE, pruning providers no longer configured in OPTIONS_FILE
function state_init() {
  local state_file="${1:-${STATE_FILE}}"
  local options_file="${2:-${OPTIONS_FILE}}"
  local version="${3:-${ADDON_VERSION}}"

  STATE_FILE="${state_file}"
  OPTIONS_FILE="${options_file}"
  ADDON_VERSION="${version}"

  local existing="{}"
  if [ -f "${STATE_FILE}" ] && jq -e 'type == "object"' "${STATE_FILE}" >/dev/null 2>&1; then
    existing="$(cat "${STATE_FILE}")"
  fi

  # Collect configured domains grouped by provider from options.json
  local duck_domains="[]"
  local dynu_domains="[]"
  local freemyip_domains="[]"
  local d prov

  if [ -f "${OPTIONS_FILE}" ]; then
    while IFS= read -r d; do
      [ -n "${d}" ] || continue
      prov="$(provider_for_domain "${d}")"
      case "${prov}" in
        duckdns)
          duck_domains="$(jq -c --arg d "${d}" '. + [$d] | unique' <<< "${duck_domains}")"
          ;;
        freemyip)
          freemyip_domains="$(jq -c --arg d "${d}" '. + [$d] | unique' <<< "${freemyip_domains}")"
          ;;
        dynu)
          dynu_domains="$(jq -c --arg d "${d}" '. + [$d] | unique' <<< "${dynu_domains}")"
          ;;
      esac
    done < <(jq -r '.domains[]? // empty' "${OPTIONS_FILE}" 2>/dev/null)
  fi

  # Build clean state object preserving historical counters ONLY for still-configured providers
  _STATE_JSON="$(jq -n \
    --arg ver "${ADDON_VERSION}" \
    --argjson prev "${existing}" \
    --argjson duck "${duck_domains}" \
    --argjson dynu "${dynu_domains}" \
    --argjson freemyip "${freemyip_domains}" \
    '
    def init_provider($name; $doms):
      if ($doms | length) == 0 then empty
      else
        ($prev.providers[$name] // {}) as $p |
        {
          ($name): {
            status: ($p.status // "healthy"),
            consecutive_failures: ($p.consecutive_failures // 0),
            consecutive_successes: ($p.consecutive_successes // 0),
            last_change: ($p.last_change // $p.last_success // null),
            last_ipv4: ($p.last_ipv4 // ""),
            last_ipv6: ($p.last_ipv6 // ""),
            last_error: ($p.last_error // ""),
            domains: $doms
          }
        }
      end;

    {
      version: $ver,
      addon_status: "idle",
      network: {
        ipv4: ($prev.network.ipv4 // ""),
        ipv6: ($prev.network.ipv6 // ""),
        wan_ok: ($prev.network.wan_ok // true)
      },
      providers: (
        {}
        + (init_provider("duckdns"; $duck) // {})
        + (init_provider("dynu"; $dynu) // {})
        + (init_provider("freemyip"; $freemyip) // {})
      ),
      certificate: {
        status: ($prev.certificate.status // "missing"),
        staging: ($prev.certificate.staging // false),
        expires_at: ($prev.certificate.expires_at // null),
        days_remaining: ($prev.certificate.days_remaining // null),
        domains_in_cert: ($prev.certificate.domains_in_cert // []),
        excluded_domains: ($prev.certificate.excluded_domains // []),
        last_renewal_success: ($prev.certificate.last_renewal_success // null),
        last_renewal_result: ($prev.certificate.last_renewal_result // "none")
      },
      last_command: ($prev.last_command // {
        command: "none",
        status: "none",
        reason: "",
        timestamp: null
      })
    }
    ')"

  _LAST_FLUSHED_CANONICAL=""
  state_flush_if_changed
}

# Set high-level add-on status (idle, updating_ddns, renewing_cert, degraded, error)
function state_set_addon_status() {
  local status="$1"
  _STATE_JSON="$(jq -c --arg s "${status}" '.addon_status = $s' <<< "${_STATE_JSON}")"
}

# Update public IPv4 / IPv6 and WAN status in state
function state_set_network() {
  local v4="$1"
  local v6="$2"
  local wan_ok="$3"
  _STATE_JSON="$(jq -c \
    --arg v4 "${v4}" \
    --arg v6 "${v6}" \
    --argjson wan "${wan_ok}" \
    '.network = {ipv4: $v4, ipv6: $v6, wan_ok: $wan}' \
    <<< "${_STATE_JSON}")"
}

# Record a DDNS update result for a configured provider with hysteresis & WAN protection.
# Only updates last_change when the provider's IP actually changed (or DNS drift was corrected).
# Usage: state_record_provider_result "$provider" "$ok(true|false)" "$error_msg" "$fail_thresh" "$recover_thresh" "$wan_ok(true|false)" ["$cur_ipv4"] ["$cur_ipv6"] ["$drifted(true|false)"]
function state_record_provider_result() {
  local provider="$1"
  local ok="$2"
  local raw_err="${3:-}"
  local fail_thresh="${4:-3}"
  local recover_thresh="${5:-3}"
  local wan_ok="${6:-true}"
  local cur_ipv4="${7:-}"
  local cur_ipv6="${8:-}"
  local drifted="${9:-false}"
  local clean_err now_ts

  # Ignore providers that are not configured
  if ! jq -e --arg p "${provider}" '.providers | has($p)' <<< "${_STATE_JSON}" >/dev/null 2>&1; then
    return 0
  fi

  clean_err="$(sanitize_error_msg "${raw_err}")"
  now_ts="$(iso_now)"

  if [ "${ok}" = "true" ]; then
    _STATE_JSON="$(jq -c \
      --arg p "${provider}" \
      --arg ts "${now_ts}" \
      --arg v4 "${cur_ipv4}" \
      --arg v6 "${cur_ipv6}" \
      --argjson drifted "${drifted}" \
      --argjson rthresh "${recover_thresh}" \
      '
      .providers[$p] |= (
        ((.last_change == null) or ($drifted == true) or ($v4 != "" and .last_ipv4 != $v4) or ($v6 != "" and .last_ipv6 != $v6)) as $changed |
        .consecutive_failures = 0 |
        .consecutive_successes = (
          if (.status == "healthy" and ((.consecutive_successes // 0) >= $rthresh)) then $rthresh
          else ((.consecutive_successes // 0) + 1)
          end
        ) |
        (if $changed then .last_change = $ts else . end) |
        (if $v4 != "" then .last_ipv4 = $v4 else . end) |
        (if $v6 != "" then .last_ipv6 = $v6 else . end) |
        .last_error = "" |
        if (.status == "unhealthy" or .status == "auth_error" or .status == "recovering") then
          if .consecutive_successes >= $rthresh then
            .status = "healthy"
          else
            .status = "recovering"
          end
        else
          .status = "healthy"
        end
      )
      ' <<< "${_STATE_JSON}")"
  else
    # If local WAN is offline, do NOT penalize individual providers or trigger cert exclusion
    if [ "${wan_ok}" != "true" ]; then
      return 0
    fi

    if [[ "${raw_err}" == auth_error:* ]]; then
      clean_err="$(sanitize_error_msg "${raw_err#auth_error:}")"
      _STATE_JSON="$(jq -c \
        --arg p "${provider}" \
        --arg err "${clean_err}" \
        '
        .providers[$p] |= (
          .consecutive_failures = ((.consecutive_failures // 0) + 1) |
          .consecutive_successes = 0 |
          .last_error = $err |
          .status = "auth_error"
        )
        ' <<< "${_STATE_JSON}")"
    else
      _STATE_JSON="$(jq -c \
        --arg p "${provider}" \
        --arg err "${clean_err}" \
        --argjson fthresh "${fail_thresh}" \
        '
        .providers[$p] |= (
          .consecutive_failures = ((.consecutive_failures // 0) + 1) |
          .consecutive_successes = 0 |
          .last_error = $err |
          if .consecutive_failures >= $fthresh then
            .status = "unhealthy"
          else
            .status = "degraded"
          end
        )
        ' <<< "${_STATE_JSON}")"
    fi
  fi
}

# Return a provider's current health status
function state_get_provider_status() {
  local provider="$1"
  jq -r --arg p "${provider}" '.providers[$p].status // "unconfigured"' <<< "${_STATE_JSON}"
}

# Return 0 if provider should be included in certificate issuance, 1 if excluded (unhealthy/auth_error/recovering)
function state_is_provider_healthy_for_cert() {
  local provider="$1"
  local st
  st="$(state_get_provider_status "${provider}")"
  case "${st}" in
    healthy|degraded) return 0 ;;
    *) return 1 ;;
  esac
}

# Update certificate metadata section in state
# Usage: state_set_certificate "$status" "$staging(true|false)" "$expires_iso_or_empty" "$days_rem_or_empty" "$domains_json" "$excluded_json" "$last_result" "$last_success_iso_or_keep"
function state_set_certificate() {
  local status="$1"
  local staging="$2"
  local expires_at="${3:-}"
  local days_rem="${4:-}"
  local domains_json="${5:-[]}"
  local excluded_json="${6:-[]}"
  local last_result="${7:-}"
  local last_success="${8:-__KEEP__}"

  _STATE_JSON="$(jq -c \
    --arg st "${status}" \
    --argjson staging "${staging}" \
    --arg exp "${expires_at}" \
    --arg days "${days_rem}" \
    --argjson doms "${domains_json}" \
    --argjson excl "${excluded_json}" \
    --arg res "${last_result}" \
    --arg lsucc "${last_success}" \
    '
    .certificate.status = $st |
    .certificate.staging = $staging |
    .certificate.expires_at = (if $exp == "" then null else $exp end) |
    .certificate.days_remaining = (if $days == "" then null else ($days | tonumber) end) |
    .certificate.domains_in_cert = ($doms | sort | unique) |
    .certificate.excluded_domains = ($excl | sort | unique) |
    (if $res != "" then .certificate.last_renewal_result = $res else . end) |
    (if $lsucc != "__KEEP__" then .certificate.last_renewal_success = (if $lsucc == "" then null else $lsucc end) else . end)
    ' <<< "${_STATE_JSON}")"
}

# Record last MQTT command outcome
function state_set_last_command() {
  local cmd="$1"
  local status="$2"
  local reason="${3:-}"
  local ts
  ts="$(iso_now)"
  reason="$(sanitize_error_msg "${reason}")"

  _STATE_JSON="$(jq -c \
    --arg cmd "${cmd}" \
    --arg st "${status}" \
    --arg rsn "${reason}" \
    --arg ts "${ts}" \
    '.last_command = {command: $cmd, status: $st, reason: $rsn, timestamp: $ts}' \
    <<< "${_STATE_JSON}")"
}

# Write STATE_FILE atomically ONLY if canonical JSON actually changed (zero flash wear / zero DB churn).
# Returns 0 if file was written, 1 if unchanged.
function state_flush_if_changed() {
  local canonical
  canonical="$(jq -S -c . <<< "${_STATE_JSON}")"
  if [ "${canonical}" = "${_LAST_FLUSHED_CANONICAL}" ] && [ -f "${STATE_FILE}" ]; then
    return 1
  fi

  mkdir -p "$(dirname "${STATE_FILE}")"
  local tmp_file="${STATE_FILE}.tmp.$$"
  rm -f "${tmp_file}"
  [ -L "${STATE_FILE}" ] && rm -f "${STATE_FILE}"
  umask 077
  printf '%s\n' "${canonical}" > "${tmp_file}"
  chmod 600 "${tmp_file}"
  mv -f "${tmp_file}" "${STATE_FILE}"
  _LAST_FLUSHED_CANONICAL="${canonical}"
  return 0
}

# Print persisted excluded_domains (one per line) that are still present in configured domains
function state_get_persisted_excluded_domains() {
  if [ "$#" -eq 0 ] || [ -z "${_STATE_JSON}" ]; then
    return 0
  fi
  local cfg_json
  cfg_json="$(array_to_json "$@")"
  jq -r --argjson cfg "${cfg_json}" '
    (.certificate.excluded_domains // [])[]
    | select(. as $d | ($cfg | index($d)) != null)
  ' <<< "${_STATE_JSON}" 2>/dev/null || true
}

# Compute effective vs excluded domains based on current provider health and OPTIONS_FILE aliases.
# Populates global arrays consumed by run.sh:
#   effective_domains_array, effective_main_domains_array,
#   effective_domain_args, effective_main_domain_args, excluded_domains_array
# Usage: compute_effective_domains "$allow_exclude(true|false)" "$options_file" "${configured_domains[@]}"
# shellcheck disable=SC2034
function compute_effective_domains() {
  local allow_exclude="$1"
  local options_file="$2"
  shift 2

  effective_domains_array=()
  effective_main_domains_array=()
  effective_domain_args=()
  effective_main_domain_args=()
  excluded_domains_array=()

  local d backing_domain prov
  for d in "$@"; do
    [ -n "${d}" ] || continue
    backing_domain="${d#\*.}"

    # If domain is a custom alias, resolve to its backing DDNS domain to find its provider
    if [ -f "${options_file}" ]; then
      local alias_target
      alias_target="$(jq -r --arg dom "${backing_domain}" '.aliases[]? | select(.domain == $dom) | .alias // empty' "${options_file}" 2>/dev/null | head -n 1)"
      if [ -n "${alias_target}" ]; then
        backing_domain="${alias_target}"
      fi
    fi

    prov="$(provider_for_domain "${backing_domain}")"
    if [ "${allow_exclude}" = "true" ] && ! state_is_provider_healthy_for_cert "${prov}"; then
      excluded_domains_array+=("${d}")
    else
      effective_domains_array+=("${d}")
      effective_domain_args+=("--domain" "${d}")
      if [[ "${d}" != *"*."* ]]; then
        effective_main_domains_array+=("${d}")
        effective_main_domain_args+=("--domain" "${d}")
      fi
    fi
  done
}

# Convert bash array arguments to a JSON array of strings
function array_to_json() {
  if [ "$#" -eq 0 ]; then
    echo "[]"
    return 0
  fi
  printf '%s\n' "$@" | jq -R . | jq -s -c .
}

# Prune renewal history entries older than 7 days (604800s) and print remaining count
function budget_prune_and_count() {
  local history_file="${1:-${RENEWAL_HISTORY_FILE}}"
  local now_epoch="${2:-$(date +%s)}"
  local cutoff=$((now_epoch - 604800))

  if [ ! -f "${history_file}" ] || ! jq -e 'type == "array"' "${history_file}" >/dev/null 2>&1; then
    echo 0
    return 0
  fi

  local pruned
  pruned="$(jq -c --argjson cutoff "${cutoff}" '[.[] | select(type == "number" and . >= $cutoff)]' "${history_file}")"
  local count
  count="$(jq 'length' <<< "${pruned}")"
  echo "${count}"
}

# Record a production certificate issuance timestamp in the rolling 7-day history
function budget_record_issuance() {
  local history_file="${1:-${RENEWAL_HISTORY_FILE}}"
  local now_epoch="${2:-$(date +%s)}"
  local cutoff=$((now_epoch - 604800))
  local existing="[]"

  if [ -f "${history_file}" ] && jq -e 'type == "array"' "${history_file}" >/dev/null 2>&1; then
    existing="$(cat "${history_file}")"
  fi

  mkdir -p "$(dirname "${history_file}")"
  local updated
  updated="$(jq -c --argjson cutoff "${cutoff}" --argjson ts "${now_epoch}" \
    '[.[] | select(type == "number" and . >= $cutoff)] + [$ts]' <<< "${existing}")"

  local tmp_file="${history_file}.tmp.$$"
  rm -f "${tmp_file}"
  [ -L "${history_file}" ] && rm -f "${history_file}"
  umask 077
  printf '%s\n' "${updated}" > "${tmp_file}"
  chmod 600 "${tmp_file}"
  mv -f "${tmp_file}" "${history_file}"
}

# Return 0 if under the 7-day production issuance budget, 1 if budget exhausted
function budget_can_issue_prod() {
  local history_file="${1:-${RENEWAL_HISTORY_FILE}}"
  local now_epoch="${2:-$(date +%s)}"
  local max_per_week="${3:-3}"
  local count
  count="$(budget_prune_and_count "${history_file}" "${now_epoch}")"
  [ "${count}" -lt "${max_per_week}" ]
}
