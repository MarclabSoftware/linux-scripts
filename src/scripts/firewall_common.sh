#!/usr/bin/env bash

# Shared by the GeoIP downloader and firewall. The caller owns its environment,
# traps and exit status. Cache successful lookups for the lifetime of this shell.
declare -A RESOLVED_HOSTS_CACHE=()

# Standardized logging function
log() {
    # Uses printf builtin %()T for timestamp (no subshell, no external process)
    printf '[%(%Y-%m-%d %H:%M:%S)T] [%s] [PID:%d] %s\n' -1 "$1" "${BASHPID:-$$}" "$2" >&2
}

# Log an error and exit
die() {
    log "ERROR" "$*"
    exit 1
}

# Generic error handler, triggered by 'trap ... ERR'.
# @param $1 The line number where the error occurred (passed as $LINENO from the trap).
handle_error() {
    local exit_code=$?
    local line_number=$1
    local i stack_trace=""
    for ((i = 1; i < ${#FUNCNAME[@]}; i++)); do
        stack_trace+="${FUNCNAME[${i}]}(L${BASH_LINENO[$((i - 1))]})"
        ((i < ${#FUNCNAME[@]} - 1)) && stack_trace+=" → "
    done
    log "ERROR" "Script failed at line ${line_number} with exit code ${exit_code} | stack: ${stack_trace}"
    exit "${exit_code}"
}

# Logs the current DNS configuration for early-boot stability.
log_dns_config() {
    if [[ -n "${DNS_SERVERS:-}" ]]; then
        log "INFO" "Custom DNS resolution active (Servers: ${DNS_SERVERS})"
    else
        log "INFO" "Custom DNS resolution disabled (using system resolver)"
    fi
}

# Internal helper to resolve a hostname via specific DNS servers provided in DNS_SERVERS.
# It uses an associative array to cache results for the current execution.
# @param $1 Hostname
# @param $2 Optional output variable; avoids a subshell and retains the cache.
_resolve_hostname() {
    local host="$1" result_var="${2:-}" answer=""
    local -a ips=() servers=() resolved=() rrtypes=(A AAAA)
    local ip rrtype ns

    if [[ -n "${DNS_SERVERS:-}" ]]; then
        answer="${RESOLVED_HOSTS_CACHE[${host}]:-}"
        if [[ -z "${answer}" ]]; then
            read -ra servers <<<"${DNS_SERVERS}"
            for ns in "${servers[@]}"; do
                for rrtype in "${rrtypes[@]}"; do
                    mapfile -t resolved < <(dig +short +time=2 +tries=1 "@${ns}" "${host}" "${rrtype}" 2>/dev/null || true)
                    for ip in "${resolved[@]}"; do
                        if [[ "${rrtype}" == A ]]; then
                            [[ "${ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || continue
                        else
                            [[ "${ip}" == *:* && "${ip}" =~ ^[[:xdigit:].:]+$ ]] || continue
                        fi
                        ips+=("${ip}")
                    done
                done
                ((${#ips[@]} == 0)) || break
            done
            answer="${ips[*]}"
            # Do not cache a failed lookup; a later source may retry DNS.
            [[ -z "${answer}" ]] || RESOLVED_HOSTS_CACHE[${host}]="${answer}"
        fi
    fi
    if [[ -n "${result_var}" ]]; then
        printf -v "${result_var}" '%s' "${answer}"
    else
        printf '%s\n' "${answer}"
    fi
}

# Parses an HTTP(S) URL into host and port using shell parameter expansion only.
parse_url_endpoint() {
    local url="$1"
    local endpoint default_port

    endpoint="${url#*://}"
    endpoint="${endpoint%%/*}"
    endpoint="${endpoint%%\?*}"
    endpoint="${endpoint%%#*}"
    endpoint="${endpoint##*@}"
    default_port=80
    [[ "${url}" == https://* ]] && default_port=443

    URL_PARSE_HOST="${endpoint}"
    URL_PARSE_PORT="${default_port}"

    if [[ "${endpoint}" == \[*\]* ]]; then
        URL_PARSE_HOST="${endpoint#\[}"
        URL_PARSE_HOST="${URL_PARSE_HOST%%]*}"
        if [[ "${endpoint}" == *]:* ]]; then
            URL_PARSE_PORT="${endpoint##*:}"
        fi
        return 0
    fi

    if [[ "${endpoint}" == *:* ]]; then
        URL_PARSE_HOST="${endpoint%%:*}"
        URL_PARSE_PORT="${endpoint##*:}"
    fi
}

# Builds curl --resolve options for DNS_SERVERS override with minimal process overhead.
build_resolve_options_for_url() {
    local url="$1"
    local result_var="$2"
    local addresses=""
    local -a options=()
    local -a ips=()
    local ip
    local resolve_ip
    local resolved_ips

    [[ -n "${DNS_SERVERS:-}" ]] || {
        printf -v "${result_var}" '%s' ""
        return 0
    }

    parse_url_endpoint "${url}"
    _resolve_hostname "${URL_PARSE_HOST}" resolved_ips
    read -ra ips <<<"${resolved_ips}"
    for ip in "${ips[@]}"; do
        resolve_ip="${ip}"
        [[ "${resolve_ip}" == *:* ]] && resolve_ip="[${resolve_ip}]"
        addresses+="${addresses:+,}${resolve_ip}"
    done
    # Repeated host:port entries replace each other in curl; one entry retains fallback.
    [[ -z "${addresses}" ]] || options=("--resolve" "${URL_PARSE_HOST}:${URL_PARSE_PORT}:${addresses}")

    printf -v "${result_var}" '%s' "${options[*]-}"
}

# Cheap HTML/XML detector without spawning head/grep for every file.
file_has_markup_header() {
    local file="$1"
    local line
    local checked=0

    while IFS= read -r line || [[ -n "${line}" ]]; do
        ((checked < 50)) || break
        line="${line,,}"
        [[ -z "${line//[[:space:]]/}" ]] && continue
        checked=$((checked + 1))
        if [[ "${line}" == *'<!doctype'* || "${line}" == *'<?xml'* || "${line}" == *'<!--'* || "${line}" == *'<html'* || "${line}" == *'<head'* || "${line}" == *'<body'* ]]; then
            return 0
        fi
    done <"${file}"

    return 1
}

# Both entry points publish through the same atomic on-disk cache protocol.
publish_generation() {
    python3 -I "${SCRIPT_DIR:?}/firewall_cache.py" "$@"
}
