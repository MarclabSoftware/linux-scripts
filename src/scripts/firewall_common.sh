#!/usr/bin/env bash

# Shared by the GeoIP downloader and firewall. The caller owns its environment,
# traps and exit status. Cache successful lookups for the lifetime of this shell.
declare -A RESOLVED_HOSTS_CACHE=()

# Only the trusted scripts supply this AWK source. Feeds remain input files.
# shellcheck disable=SC2034
readonly FIREWALL_IP_AWK='
        function is_valid_cidr(prefix, maxbits) {
            return (prefix ~ /^[0-9]+$/ && prefix + 0 >= 0 && prefix + 0 <= maxbits)
        }
        function is_valid_ipv4(addr, parts, count, i, host) {
            host = addr
            if (addr ~ /\//) {
                count = split(addr, parts, "/")
                if (count != 2 || !is_valid_cidr(parts[2], 32)) return 0
                host = parts[1]
            }
            count = split(host, parts, ".")
            if (count != 4) return 0
            for (i = 1; i <= 4; i++) {
                if (parts[i] !~ /^[0-9]+$/ || parts[i] + 0 > 255) return 0
            }
            return 1
        }
        function decimal_ipv4(addr, parts, octets, count, result) {
            count = split(addr, parts, "/")
            split(parts[1], octets, ".")
            result = sprintf("%d.%d.%d.%d", octets[1] + 0, octets[2] + 0,
                             octets[3] + 0, octets[4] + 0)
            return result (count == 2 ? "/" (parts[2] + 0) : "")
        }
        function is_valid_hex_group(group) {
            return (group ~ /^[0-9A-Fa-f]+$/ && length(group) <= 4)
        }
        function validate_ipv6_sequence(seq, groups, count, i, width) {
            if (seq == "") return 0
            count = split(seq, groups, ":")
            width = 0
            for (i = 1; i <= count; i++) {
                if (groups[i] ~ /\./) {
                    if (i != count || groups[i] ~ /\// || !is_valid_ipv4(groups[i])) return -1
                    width += 2
                    continue
                }
                if (!is_valid_hex_group(groups[i])) return -1
                width++
            }
            return width
        }
        function is_valid_ipv6(addr, parts, host, tmp, halves, left_width, right_width, total_width) {
            host = addr
            if (addr ~ /\//) {
                if (split(addr, parts, "/") != 2 || !is_valid_cidr(parts[2], 128)) return 0
                host = parts[1]
            }
            if (host !~ /:/ || host ~ /:::/) return 0
            if (host == "::") return 1
            if (host ~ /^:[^:]/ || host ~ /[^:]:$/) return 0

            tmp = host
            if (gsub(/::/, "@", tmp) > 1) return 0

            if (index(host, "::")) {
                split(host, halves, /::/)
                if (index(halves[1], ".")) return 0
                left_width = validate_ipv6_sequence(halves[1])
                right_width = validate_ipv6_sequence(halves[2])
                if (left_width < 0 || right_width < 0) return 0
                total_width = left_width + right_width
                return (total_width < 8)
            }

            total_width = validate_ipv6_sequence(host)
            return (total_width == 8)
        }
        function ipv4_to_int(addr, octets) {
            split(addr, octets, ".")
            return (((octets[1] * 256 + octets[2]) * 256 + octets[3]) * 256 + octets[4])
        }
'

validate_country_selection() {
    local selection=$1 ipv6=$2 group provider
    local -a groups=()
    local syntax='^[A-Za-z]+:[A-Za-z]{2}(,[A-Za-z]{2})*(;[A-Za-z]+:[A-Za-z]{2}(,[A-Za-z]{2})*)*$'
    [[ -n ${selection} ]] || die "Country/Provider syntax (-c) is mandatory."
    [[ ${selection} =~ ${syntax} ]] || die "Invalid country syntax. Expected provider:CC,CC or provider:CC;provider:CC"
    IFS=';' read -r -a groups <<<"${selection}"
    for group in "${groups[@]}"; do
        provider="${group%%:*}"
        case "${provider,,}" in
            ipdeny | ripe) ;;
            nirsoft) [[ ${ipv6} == false ]] || die "Provider 'nirsoft' is IPv4-only" ;;
            *) die "Invalid provider '${provider}'" ;;
        esac
    done
}

# Check the actual directory, including dotfiles, before passing it to iprange.
check_country_files() (
    local directory=$1 selection=$2 family=$3 group provider code file
    local -a groups=() codes=()
    local -A expected=()
    IFS=';' read -r -a groups <<<"${selection,,}"
    for group in "${groups[@]}"; do
        provider=${group%%:*}
        IFS=, read -r -a codes <<<"${group#*:}"
        for code in "${codes[@]}"; do
            expected["${directory}/${code}.${provider}.list.${family}"]=1
        done
    done
    shopt -s nullglob dotglob
    local -a actual=("${directory}"/*)
    ((${#actual[@]} == ${#expected[@]})) || die "Unexpected country file count in ${directory}"
    for file in "${actual[@]}"; do
        [[ -n ${expected[${file}]:-} && ! -L ${file} && -f ${file} && -s ${file} ]] ||
            die "Unexpected country file in ${directory}"
    done
)

validate_firewall_options() {
    local option
    for option in "${IP_BLOCKER_ALLOW_HTTP_BLOCKLISTS:-false}" "${IP_BLOCKER_ALLOW_REMOTE_DEFAULT:-false}"; do
        [[ ${option} == true || ${option} == false ]] || die "Remote list options require true or false"
    done
}

# shellcheck disable=SC2034
readonly -a FIREWALL_CURL=(--globoff --proto '=https' --proto-redir '=https' --max-filesize 134217728 --max-redirs 5)

# Load an optional trusted shell sidecar. Reject unsafe permissions
# before sourcing it. Export assignments for child downloads and keep the caller's
# original allexport setting when the file has been read.
firewall_load_environment() {
    local env_file="$1" env_mode shell_flags="$-"
    [[ -e ${env_file} ]] || return 0
    [[ -f ${env_file} && -r ${env_file} ]] || die "environment file is not readable: ${env_file}"
    env_mode=$(stat -c '%a' -- "${env_file}") || die "cannot inspect environment file: ${env_file}"
    (((8#${env_mode} & 8#022) == 0)) || die "environment file must not be group/world writable: ${env_file}"
    # A writable parent can replace an otherwise read-only policy before sourcing.
    [[ ! -L ${env_file} ]] || die "environment file must not be a symlink"
    if ((EUID == 0)); then
        local path owner permissions
        path=$(realpath -e -- "${env_file}") || die "cannot resolve environment file"
        [[ ${path} == "${env_file}" ]] || die "root requires a canonical absolute environment path"
        while [[ -n ${path} ]]; do
            owner=$(stat -c %u -- "${path}") || die "cannot check environment owner"
            permissions=$(stat -c %a -- "${path}") || die "cannot check environment permissions"
            [[ ${owner} == 0 ]] || die "root requires root-owned environment paths"
            (((8#${permissions} & 0022) == 0 || (8#${permissions} & 01000) != 0)) ||
                die "insecure environment parent: ${path}"
            path=${path%/*}
        done
    fi
    set -a
    # shellcheck disable=SC1090
    source "${env_file}"
    [[ ${shell_flags} == *a* ]] || set +a
}

# Write diagnostics to stderr so callers can capture data on stdout.
log() {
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

# Only an executing entry point installs traps. Its own cleanup function owns
# staging files; EXIT runs it after normal completion or either handled signal.
setup_signal_handlers() {
    trap 'handle_error $LINENO' ERR
    trap 'log INFO "Received SIGINT"; exit 130' INT
    trap 'log INFO "Received SIGTERM"; exit 143' TERM
    trap cleanup EXIT
}

# Logs the current DNS configuration for early-boot stability.
log_dns_config() {
    if [[ -n ${DNS_SERVERS:-} ]]; then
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
    local IFS=$' \t\n' # DNS_SERVERS uses shell whitespace, cached addresses use spaces.
    local ip rrtype ns response

    if [[ -n ${DNS_SERVERS:-} ]]; then
        answer="${RESOLVED_HOSTS_CACHE[${host}]:-}"
        if [[ -z ${answer} ]]; then
            read -ra servers <<<"${DNS_SERVERS}"
            for ns in "${servers[@]}"; do
                for rrtype in "${rrtypes[@]}"; do
                    response=$(dig +short +time=2 +tries=1 "@${ns}" "${host}" "${rrtype}" 2>/dev/null) || continue
                    mapfile -t resolved <<<"${response}"
                    for ip in "${resolved[@]}"; do
                        if [[ ${rrtype} == A ]]; then
                            [[ ${ip} =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || continue
                        else
                            [[ ${ip} == *:* && ${ip} =~ ^[[:xdigit:].:]+$ ]] || continue
                        fi
                        ips+=("${ip}")
                    done
                done
                ((${#ips[@]} == 0)) || break
            done
            answer="${ips[*]}"
            # Do not cache a failed lookup; a later source may retry DNS.
            [[ -z ${answer} ]] || RESOLVED_HOSTS_CACHE[${host}]="${answer}"
        fi
    fi
    if [[ -n ${result_var} ]]; then
        printf -v "${result_var}" '%s' "${answer}"
    else
        printf '%s\n' "${answer}"
    fi
}

# Set URL_PARSE_HOST and URL_PARSE_PORT in the current shell. Brackets distinguish
# an IPv6 literal from a port separator.
parse_url_endpoint() {
    local url="$1"
    local endpoint default_port

    endpoint="${url#*://}"
    endpoint="${endpoint%%/*}"
    endpoint="${endpoint%%\?*}"
    endpoint="${endpoint%%#*}"
    endpoint="${endpoint##*@}"
    default_port=80
    [[ ${url} == https://* ]] && default_port=443

    URL_PARSE_HOST="${endpoint}"
    URL_PARSE_PORT="${default_port}"

    if [[ ${endpoint} == \[*\]* ]]; then
        URL_PARSE_HOST="${endpoint#\[}"
        URL_PARSE_HOST="${URL_PARSE_HOST%%]*}"
        if [[ ${endpoint} == *]:* ]]; then
            URL_PARSE_PORT="${endpoint##*:}"
        fi
        return 0
    fi

    if [[ ${endpoint} == *:* ]]; then
        URL_PARSE_HOST="${endpoint%%:*}"
        URL_PARSE_PORT="${endpoint##*:}"
    fi
}

# Fill the named Bash array with zero or two curl arguments. All addresses for
# one endpoint must share a single --resolve entry or curl replaces earlier ones.
build_resolve_options_for_url() {
    local url="$1" resolved_ips addresses="" ip
    local -n curl_args="$2"
    local -a ips=()
    curl_args=()
    [[ -n ${DNS_SERVERS:-} ]] || return 0
    parse_url_endpoint "${url}"
    _resolve_hostname "${URL_PARSE_HOST}" resolved_ips
    IFS=' ' read -r -a ips <<<"${resolved_ips}"
    for ip in "${ips[@]}"; do
        [[ ${ip} != *:* ]] || ip="[${ip}]"
        addresses+="${addresses:+,}${ip}"
    done
    # The caller consumes this array through the nameref above.
    # shellcheck disable=SC2034
    [[ -z ${addresses} ]] || curl_args=(--resolve "${URL_PARSE_HOST}:${URL_PARSE_PORT}:${addresses}")
}

# Cheap HTML/XML detector without spawning head/grep for every file.
file_has_markup_header() {
    local file="$1"
    local line
    local checked=0

    while IFS= read -r line || [[ -n ${line} ]]; do
        ((checked < 50)) || break
        line="${line,,}"
        [[ -z ${line//[[:space:]]/} ]] && continue
        checked=$((checked + 1))
        if [[ ${line} == *'<!doctype'* || ${line} == *'<?xml'* || ${line} == *'<!--'* || ${line} == *'<html'* || ${line} == *'<head'* || ${line} == *'<body'* ]]; then
            return 0
        fi
    done <"${file}"

    return 1
}

# Both entry points publish through the same atomic on-disk cache protocol.
publish_generation() {
    python3 -I "${SCRIPT_DIR:?}/firewall_cache.py" "$@"
}
