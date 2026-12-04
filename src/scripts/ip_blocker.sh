#!/usr/bin/env bash

# GeoIP admission filter for native nftables; see README.md for policy and migration.
# Owns only its inet table. It does not open ports, create NAT rules, or alter
# Docker/Fail2ban tables. Existing host/forward filters still apply.
#
# Policy: ((country networks - remote blocks) + manual allows) - manual blocks.
# Established/related traffic, private sources, trusted local/WG interfaces and
# ICMPv6 bypass GeoIP. SSH new-connection meters apply only to untrusted sources.
# Downloads use validated per-source caches; an unusable required input leaves
# the live rules untouched. Each cache generation and the final nft batch publish atomically.
# Flow offload is opt-in and excludes DNAT; new interfaces use the normal path.
#
# Run --help for options or --check-config for a non-mutating configuration check.
set -Eeuo pipefail

###################
# Global Constants
###################

# Get the script's absolute directory
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
declare -r SCRIPT_DIR
# shellcheck source=src/scripts/firewall_common.sh
source "${SCRIPT_DIR}/firewall_common.sh"

# Load host-specific policy before defining immutable runtime settings.
load_environment() {
    local env_file="${IP_BLOCKER_ENV_FILE:-${SCRIPT_DIR}/ip_blocker.env}"
    local env_mode

    [[ -e "${env_file}" ]] || return 0
    [[ -f "${env_file}" && -r "${env_file}" ]] || {
        printf 'ip_blocker: environment file is not readable: %s\n' "${env_file}" >&2
        exit 1
    }
    env_mode="$(stat -c '%a' "${env_file}")"
    (((8#${env_mode} & 8#022) == 0)) || {
        printf 'ip_blocker: environment file must not be group/world writable: %s\n' "${env_file}" >&2
        exit 1
    }

    set -a
    # The environment file is trusted administrator-controlled shell syntax.
    # shellcheck disable=SC1090
    source "${env_file}"
    set +a
}

load_environment

# Default policy. CLI arguments override these values.
declare -r DEFAULT_COUNTRIES="${IP_BLOCKER_COUNTRIES:-}"
# Path to the downloader script
declare -r COUNTRY_IPS_DOWNLOADER="${SCRIPT_DIR}/geo_ip_downloader.sh"
# Directory structure
declare -r IP_LIST_DIR="${IP_BLOCKER_LIST_DIR:-${SCRIPT_DIR}/lists}"
declare -r GENERATED_ALLOW_ROOT_DIR="${IP_LIST_DIR}/allow/generated"
declare -r ALLOW_LIST_DIR_V4="${GENERATED_ALLOW_ROOT_DIR}/v4"
declare -r ALLOW_LIST_DIR_V6="${GENERATED_ALLOW_ROOT_DIR}/v6"
declare -r ALLOW_SOURCE_ROOT_DIR="${IP_LIST_DIR}/allow/sources"
declare -r ALLOW_SOURCE_DIR_V4="${ALLOW_SOURCE_ROOT_DIR}/v4"
declare -r ALLOW_SOURCE_DIR_V6="${ALLOW_SOURCE_ROOT_DIR}/v6"
declare -r ALLOW_DOMAIN_ROOT_DIR="${IP_LIST_DIR}/allow/domains"
declare -r ALLOW_DOMAIN_DIR_V4="${ALLOW_DOMAIN_ROOT_DIR}/v4"
declare -r ALLOW_DOMAIN_DIR_V6="${ALLOW_DOMAIN_ROOT_DIR}/v6"
declare -r MANUAL_ALLOW_ROOT_DIR="${IP_LIST_DIR}/allow/manual"
declare -r MANUAL_ALLOW_LIST_DIR_V4="${MANUAL_ALLOW_ROOT_DIR}/v4"
declare -r MANUAL_ALLOW_LIST_DIR_V6="${MANUAL_ALLOW_ROOT_DIR}/v6"
declare -r MANUAL_ALLOW_SOURCES_FILE="${MANUAL_ALLOW_ROOT_DIR}/sources.txt"
declare -r MANUAL_ALLOW_DOMAINS_FILE="${MANUAL_ALLOW_ROOT_DIR}/domains.txt"
declare -r LEGACY_MANUAL_ALLOW_SOURCES_FILE="${IP_LIST_DIR}/manual_allowlist.txt"
declare -r BLOCK_SOURCE_ROOT_DIR="${IP_LIST_DIR}/block/sources"
declare -r BLOCK_LIST_DIR="${BLOCK_SOURCE_ROOT_DIR}/raw"
declare -r BLOCK_LIST_DIR_V4="${BLOCK_SOURCE_ROOT_DIR}/v4"
declare -r BLOCK_LIST_DIR_V6="${BLOCK_SOURCE_ROOT_DIR}/v6"
declare -r BLOCK_DOMAIN_ROOT_DIR="${IP_LIST_DIR}/block/domains"
declare -r BLOCK_DOMAIN_DIR_V4="${BLOCK_DOMAIN_ROOT_DIR}/v4"
declare -r BLOCK_DOMAIN_DIR_V6="${BLOCK_DOMAIN_ROOT_DIR}/v6"
declare -r MANUAL_BLOCK_ROOT_DIR="${IP_LIST_DIR}/block/manual"
declare -r MANUAL_BLOCK_LIST_DIR_V4="${MANUAL_BLOCK_ROOT_DIR}/v4"
declare -r MANUAL_BLOCK_LIST_DIR_V6="${MANUAL_BLOCK_ROOT_DIR}/v6"
declare -r MANUAL_BLOCK_DOMAINS_FILE="${MANUAL_BLOCK_ROOT_DIR}/domains.txt"
# URL for the v4 blocklist index
declare -r BLOCK_LIST_URL="https://raw.githubusercontent.com/Adamm00/IPSet_ASUS/master/filter.list"
# Keep the index inside its raw generation. The leading dot excludes it from list globs.
declare -r BLOCK_LIST_FILE_NAME="${BLOCK_LIST_DIR}/.index"
declare -r LEGACY_BLOCK_LIST_INDEX="${BLOCK_SOURCE_ROOT_DIR}/index.txt"
declare -r MANUAL_BLOCK_SOURCES_FILE="${MANUAL_BLOCK_ROOT_DIR}/sources.txt"
declare -r LEGACY_MANUAL_BLOCK_SOURCES_FILE="${IP_LIST_DIR}/manual_blocklist.txt"
# Firewall object names are configurable to support parallel/migrated policies.
declare -r NFT_TABLE_NAME="${IP_BLOCKER_NFT_TABLE_NAME:-ip_blocker}"
# Names scoped to our nftables table
declare -r ALLOW_LIST_NAME_V4="allowlist_v4"
declare -r ALLOW_LIST_NAME_V6="allowlist_v6"
# Geo-IP Provider settings
# Default provider if -p is not used
declare -r DEFAULT_PROVIDER="${IP_BLOCKER_PROVIDER:-ipdeny}"
declare -ra ALLOWED_PROVIDERS=(ipdeny ripe nirsoft)
# Stable directory containing the flock file; never unlink a live lock inode.
declare -r LOCK_DIR="${IP_BLOCKER_LOCK_DIR:-/run/ip_blocker.lock}"
# RFC 1918 private IPv4 ranges plus the unspecified address used by DHCP/BOOTP
# clients before configuration.
declare -ra PRIVATE_NETS_V4=("0.0.0.0/32" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16")
# Link-local and ULA sources bypass GeoIP; multicast is not a valid source.
declare -ra PRIVATE_NETS_V6=("fe80::/10" "fc00::/7")
###################
# Global Variables
###################

# These variables are set by parse_arguments()
declare ALLOWED_COUNTRIES="${DEFAULT_COUNTRIES}"
declare USE_BLOCKLIST="${IP_BLOCKER_USE_BLOCKLIST:-false}"
declare -r FILTER_PROFILE="${IP_BLOCKER_FILTER_PROFILE:-private}"
declare SSH_PORT="${IP_BLOCKER_SSH_PORT:-22}"
declare GEOBLOCK_IPV6="${IP_BLOCKER_GEOBLOCK_IPV6:-false}"
declare GEO_IP_PROVIDER="${DEFAULT_PROVIDER}"
declare FLOWTABLE_INTERFACES="${IP_BLOCKER_FLOWTABLE_INTERFACES:-}"
# The original direction must enter through one of these interfaces. Empty
# means no offload, even if devices were selected with the legacy -i option.
declare -r FLOWTABLE_TRUSTED_INTERFACES="${IP_BLOCKER_FLOWTABLE_TRUSTED_INTERFACES:-}"
declare CHECK_CONFIG=false

# Secure temp directory
declare TEMP_DIR=""
# Final optimized IP list files (path is set in setup_temp_dir_and_traps)
declare IP_RANGE_FILE_V4=""
declare IP_RANGE_FILE_V6=""

declare CLEANUP_REGISTERED=false
declare -ra REQUIRED_COMMANDS=(nft curl iprange awk stat cksum wc sha256sum python3)
declare URL_PARSE_HOST=""
declare URL_PARSE_PORT=""

# Waits until the shell has fewer than the requested number of running jobs.
wait_for_job_slot_limit() {
    local max_jobs="$1"
    local -a running_jobs=()

    while :; do
        mapfile -t running_jobs < <(jobs -pr || true)
        ((${#running_jobs[@]} < max_jobs)) && return 0
        wait -n || true
    done
}

# Setup signal traps for robust execution and cleanup
setup_signal_handlers() {
    # Handle SIGINT (Ctrl+C)
    trap 'log "INFO" "Received SIGINT"; exit 130' INT
    # Handle SIGTERM (kill)
    trap 'log "INFO" "Received SIGTERM"; exit 143' TERM
    # Handle ERR (any command failure)
    trap 'handle_error $LINENO' ERR
    # Handle EXIT (any script exit)
    trap 'cleanup' EXIT
    # Flag to prevent double cleanup
    CLEANUP_REGISTERED=true
}

# Cleanup secure temporary directory on script exit
cleanup() {
    if [[ "${CLEANUP_REGISTERED}" == true && -n "${TEMP_DIR}" && -d "${TEMP_DIR}" ]]; then
        rm -rf -- "${TEMP_DIR}"
    fi
    # The kernel releases descriptor 9 on exit, including after SIGKILL.
}

# Check for root, create secure temp dir, and setup traps
setup_temp_dir_and_traps() {
    # 1. Check root
    [[ "${EUID}" -ne 0 ]] && die "Please run as root/sudo"

    # 2. Acquire the kernel lock before creating mutable working state.
    command -v flock >/dev/null || die "Required command not found: flock"
    mkdir -p -- "${LOCK_DIR}" || die "Failed to prepare lock directory"
    exec 9>"${LOCK_DIR}/lock" || die "Failed to open lock file"
    flock -n 9 || die "Script is already running. Aborting."
    # Refuse overlap with an older script that still uses a PID lock.
    local lock_pid=""
    if [[ -f "${LOCK_DIR}/pid" ]]; then
        read -r lock_pid <"${LOCK_DIR}/pid" || true
        if [[ "${lock_pid}" =~ ^[1-9][0-9]*$ ]] && kill -0 "${lock_pid}" 2>/dev/null; then
            die "An older script is still running (PID: ${lock_pid}). Aborting."
        fi
    fi
    setup_signal_handlers

    # 3. Create secure temp directory under the persistent list root.
    # Staging beside the cache keeps renames on the same filesystem.
    mkdir -p "${IP_LIST_DIR}" || die "Failed to prepare list root directory"
    TEMP_DIR=$(mktemp -d "${IP_LIST_DIR}/.ipblocker.XXXXXX") || die "Failed to create secure temp directory"

    # 4. Set global paths for our temp files
    IP_RANGE_FILE_V4="${TEMP_DIR}/${ALLOW_LIST_NAME_V4}.iprange.txt"
    IP_RANGE_FILE_V6="${TEMP_DIR}/${ALLOW_LIST_NAME_V6}.iprange.txt"

}

###################
# Argument Parsing
###################

# Display usage information. Accepts an optional exit code (default: 1).
# Pass 0 when invoked via -h; pass 1 (default) for invalid-option paths.
print_usage() {
    local exit_code="${1:-1}"
    cat <<EOF

Usage: $0 [-c countries] [-p provider] [-b] [-G] [-s sshPort] [-i interfaces] [-C] [-h]

Options:
    -c countries   Specify allowed countries
                   Simple: "IT,DE,FR" (uses provider from -p).
                   Advanced: "ripe:IT,FR;ipdeny:CN;nirsoft:KR,IT" (ignores -p).
    -p provider    Geo-IP provider: 'ipdeny', 'ripe', 'nirsoft' (default: ${DEFAULT_PROVIDER})
    -b             Enable block lists (Applies to IPv4; IPv6 if -G also set)
    -G             Enable Geo-blocking for IPv6 (default: false; needed for v6 blocks)
    -s sshPort     Specify SSH port (default: 22)
    -i interfaces  Interfaces for Flowtable offload (e.g. "eth0 wg0 br-*")
    -C             Validate configuration without changing the firewall
    -h, --help     Display this help message
EOF
    exit "${exit_code}"
}

# Parse command line arguments using getopts
parse_arguments() {
    [[ "${1:-}" != --help ]] || print_usage 0
    [[ "${1:-}" != --check-config ]] || set -- -C "${@:2}"
    if [[ $# -eq 0 ]]; then
        log "INFO" "No CLI arguments provided; using environment configuration."
    fi
    local opt OPTARG OPTIND=1
    # Silent mode (optstring starts with ':'): unknown opts land in '?' case,
    # missing args land in ':' case — OPTERR is ignored.
    while getopts ":c:p:bs:i:hGC" opt; do
        case ${opt} in
            c) ALLOWED_COUNTRIES="${OPTARG}" ;;
            p) GEO_IP_PROVIDER="${OPTARG}" ;;
            b) USE_BLOCKLIST=true ;;
            G) GEOBLOCK_IPV6=true ;;
            s) SSH_PORT="${OPTARG}" ;;
            i) FLOWTABLE_INTERFACES="${OPTARG}" ;;
            C) CHECK_CONFIG=true ;;
            h) print_usage 0 ;;
            \?)
                log "ERROR" "Invalid option: -${OPTARG}"
                print_usage
                ;;
            :)
                log "ERROR" "The option -${OPTARG} requires an argument"
                print_usage
                ;;
            *)
                log "ERROR" "Unexpected option parser state"
                print_usage
                ;;
        esac
    done
    shift "$((OPTIND - 1))"
    (($# == 0)) || die "unexpected positional arguments; see --help"

    case "${FILTER_PROFILE}" in
        public | private | state) ;;
        *) die "IP_BLOCKER_FILTER_PROFILE must be public, private or state" ;;
    esac
    case "${USE_BLOCKLIST}" in
        1 | true) USE_BLOCKLIST=true ;;
        0 | false) USE_BLOCKLIST=false ;;
        *) die "IP_BLOCKER_USE_BLOCKLIST must be 0, 1, true or false" ;;
    esac
    case "${GEOBLOCK_IPV6}" in
        1 | true) GEOBLOCK_IPV6=true ;;
        0 | false) GEOBLOCK_IPV6=false ;;
        *) die "IP_BLOCKER_GEOBLOCK_IPV6 must be 0, 1, true or false" ;;
    esac

    [[ "${IP_LIST_DIR}" == /* && "${LOCK_DIR}" == /* ]] ||
        die "list and lock directories must be absolute paths"
    [[ "${NFT_TABLE_NAME}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] ||
        die "IP_BLOCKER_NFT_TABLE_NAME is not a valid nftables identifier"
    [[ -z "${IP_BLOCKER_NAT_INTERFACES:-}" ]] ||
        die "IP_BLOCKER_NAT_INTERFACES is retired. Move scoped VPN NAT to its own nftables config, then remove this setting."

    # These values enter nft syntax: accept interface names and a
    # single trailing wildcard, never arbitrary rules or shell expansion.
    local pattern
    local -a interface_patterns=()
    IFS=' ' read -r -a interface_patterns <<<"${FLOWTABLE_INTERFACES} ${FLOWTABLE_TRUSTED_INTERFACES}"
    for pattern in "${interface_patterns[@]}"; do
        [[ "${pattern}" =~ ^[a-zA-Z0-9_.:-]+\*?$ && ${#pattern} -le 16 ]] ||
            die "Invalid interface pattern: ${pattern}"
    done

    [[ "${SSH_PORT}" =~ ^[0-9]{1,5}$ ]] ||
        die "SSH port must be a number between 1 and 65535"
    SSH_PORT=$((10#${SSH_PORT}))
    ((SSH_PORT >= 1 && SSH_PORT <= 65535)) ||
        die "SSH port must be a number between 1 and 65535"
    # Normalize: strip any trailing separators the user may have left (e.g. "ipdeny:IT;")
    ALLOWED_COUNTRIES="${ALLOWED_COUNTRIES//[[:space:]]/}"
    ALLOWED_COUNTRIES="${ALLOWED_COUNTRIES%%;}"
    ALLOWED_COUNTRIES="${ALLOWED_COUNTRIES%%,}"

    # Validate country codes and every provider in advanced syntax.
    if [[ "${ALLOWED_COUNTRIES}" == *":"* ]]; then
        # Advanced syntax (e.g., "ripe:IT,FR;ipdeny:CN")
        local adv_regex='^[A-Za-z]+:[A-Za-z]{2}(,[A-Za-z]{2})*(;[A-Za-z]+:[A-Za-z]{2}(,[A-Za-z]{2})*)*$'
        if [[ ! "${ALLOWED_COUNTRIES}" =~ ${adv_regex} ]]; then
            die "Invalid advanced country syntax. Use format like 'provider:C1,C2;provider2:C3'"
        fi

        local group provider
        local -a provider_groups
        IFS=';' read -r -a provider_groups <<<"${ALLOWED_COUNTRIES}"
        for group in "${provider_groups[@]}"; do
            provider="${group%%:*}"
            provider="${provider,,}"
            [[ " ${ALLOWED_PROVIDERS[*]} " == *" ${provider} "* ]] ||
                die "Invalid provider '${provider}'. Allowed: ${ALLOWED_PROVIDERS[*]}"
            [[ "${provider}" != nirsoft || "${GEOBLOCK_IPV6}" == false ]] ||
                die "Provider 'nirsoft' is IPv4-only; disable IPv6 filtering or select another provider."
        done
    else
        # Simple syntax (e.g., "IT,FR,DE")
        if [[ ! "${ALLOWED_COUNTRIES}" =~ ^[A-Za-z]{2}(,[A-Za-z]{2})*$ ]]; then
            die "Country codes must be 2-letter ISO codes, comma-separated (e.g., IT,FR,DE)"
        fi

        [[ " ${ALLOWED_PROVIDERS[*]} " == *" ${GEO_IP_PROVIDER} "* ]] ||
            die "Invalid provider '${GEO_IP_PROVIDER}'. Allowed: ${ALLOWED_PROVIDERS[*]}"
        [[ "${GEO_IP_PROVIDER}" != nirsoft || "${GEOBLOCK_IPV6}" == false ]] ||
            die "Provider 'nirsoft' is IPv4-only; disable IPv6 filtering or select another provider."
        log "INFO" "Using Geo-IP provider: ${GEO_IP_PROVIDER}"
    fi
}

###################
# System & Network Checks
###################

check_installed_commands() {
    local missing_commands=()
    for cmd in "${REQUIRED_COMMANDS[@]}"; do
        command -v "${cmd}" >/dev/null 2>&1 || missing_commands+=("${cmd}")
    done
    [[ ${#missing_commands[@]} -eq 0 ]] || die "Missing commands: ${missing_commands[*]}"

    # dig is required only when DNS_SERVERS is set (early-boot DNS override)
    if [[ -n "${DNS_SERVERS:-}" ]] && ! command -v dig >/dev/null 2>&1; then
        die "DNS_SERVERS is set but 'dig' (bind-tools/dnsutils) is not installed."
    fi

    # IP Range Runtime Version/Feature Check (Requires iprange >= 2.0.0)
    local -a missing_features=()
    iprange --has-ipv6 >/dev/null 2>&1 || missing_features+=("ipv6")
    iprange --has-directory-loading >/dev/null 2>&1 || missing_features+=("directory-loading")
    iprange --has-filelist-loading >/dev/null 2>&1 || missing_features+=("filelist-loading")

    if [[ ${#missing_features[@]} -gt 0 ]]; then
        die "iprange 2.0.0 or newer is required. Missing features: ${missing_features[*]}"
    fi
}

# The readable URL prefix plus checksum gives a stable per-source cache key.
blocklist_cache_name_from_url() {
    local url="$1"
    local scheme="${url%%:*}"
    local normalized="${url#*://}"
    local checksum=""
    local cksum_output=""

    normalized="${normalized##*@}"
    normalized="${normalized%%#*}"
    normalized="${normalized//[^A-Za-z0-9._-]/_}"
    while [[ "${normalized}" == *"__"* ]]; do
        normalized="${normalized//__/_}"
    done
    normalized="${normalized##_}"
    normalized="${normalized%%_}"

    if ((${#normalized} > 220)); then
        normalized="${normalized:0:140}_${normalized: -60}"
    fi

    if ! cksum_output=$(printf '%s' "${url}" | cksum); then
        die "Failed to derive stable cache key for blocklist URL: ${url}"
    fi
    checksum="${cksum_output%% *}"

    printf '%s\n' "${scheme}_${normalized:-list}_${checksum}"
}

# A remote index must contain at least one complete HTTP(S) source URL.
blocklist_index_is_valid() {
    [[ -s "$1" ]] || return 1
    awk '
        { sub(/\r$/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, ""); if ($0 ~ /^(#|$)/) next }
        /^https?:\/\/[^[:space:]]+$/ { found = 1; next }
        { invalid = 1 }
        END { exit (!found || invalid) }
    ' "$1"
}

# Helper to expand interface wildcards (e.g. "eth0 br-*")
expand_interfaces() {
    local input_patterns="$1"
    local include_bridge_ports="${2:-false}"
    local -a patterns=()
    local -a expanded_list=()
    local -a unique_list=()
    local match
    local iface
    local joined=""
    declare -A seen_ifaces=()

    IFS=' ' read -r -a patterns <<<"${input_patterns}"
    local pattern
    for pattern in "${patterns[@]}"; do
        if [[ "${pattern}" == *"*"* ]]; then
            # Expand /sys/class/net using compgen to avoid word splitting.
            # We append '|| true' because if no matches are found, compgen returns 1,
            # which triggers the ERR trap in the subshell due to 'set -E'.
            local matches=()
            mapfile -t matches < <(compgen -G "/sys/class/net/${pattern}" 2>/dev/null || true)

            for match in "${matches[@]}"; do
                expanded_list+=("${match##*/}")
            done
        else
            # Literal interface
            if [[ -d "/sys/class/net/${pattern}" ]]; then
                expanded_list+=("${pattern}")
            else
                log "WARN" "Interface '${pattern}' not found, skipping."
            fi
        fi
    done

    if [[ "${include_bridge_ports}" == true ]]; then
        # Fastpath bridge traversal needs the actual ports, not only br-*.
        # Ports added after this snapshot follow classic forwarding until the next refresh.
        for iface in "${expanded_list[@]}"; do
            for match in /sys/class/net/"${iface}"/brif/*; do
                [[ -e "${match}" ]] || continue
                expanded_list+=("${match##*/}")
            done
        done
    fi

    # Deduplicate while preserving discovery order, then join with commas.
    for iface in "${expanded_list[@]}"; do
        [[ -n "${seen_ifaces[${iface}]:-}" ]] && continue
        seen_ifaces[${iface}]=1
        unique_list+=("${iface}")
    done

    for iface in "${unique_list[@]}"; do
        joined+="${joined:+,}\"${iface}\""
    done

    [[ -z "${joined}" ]] || printf '%s\n' "${joined}"
    return 0
}

###################
# List Generation
###################

# Download and process blocklists
# Download and cache helpers return status used for fallback selection.
# Helper statuses select a fallback or propagate an explicit read/write failure.
# shellcheck disable=SC2310
download_blocklists() {
    log "INFO" "Downloading blocklists..."

    # Limit parallel downloads to avoid a process burst on small machines.
    local max_jobs=8
    local urls=()
    local -a expected_files=()
    local -a missing_blocklist_files=()
    local -A scheduled_files=()
    local url cache_name

    # Select a candidate index; publish it only with its complete raw generation.
    local -a index_resolve_opts=()
    local index_resolve_opts_str=""
    if [[ -n "${DNS_SERVERS:-}" ]]; then
        build_resolve_options_for_url "${BLOCK_LIST_URL}" index_resolve_opts_str
        [[ -n "${index_resolve_opts_str}" ]] && read -ra index_resolve_opts <<<"${index_resolve_opts_str}"
    fi

    local workspace
    workspace=$(mktemp -d -- "${TEMP_DIR}/block-refresh.XXXXXXXX") || return
    local staged_index="${workspace}/index"
    local cached_index="${BLOCK_LIST_FILE_NAME}"
    [[ -e "${cached_index}" ]] || cached_index="${LEGACY_BLOCK_LIST_INDEX}"
    # shellcheck disable=SC2310
    if ! curl -fsSL "${index_resolve_opts[@]}" --connect-timeout 10 --max-time 30 "${BLOCK_LIST_URL}" -o "${staged_index}" ||
        ! blocklist_index_is_valid "${staged_index}"; then
        # shellcheck disable=SC2310
        if ! blocklist_index_is_valid "${cached_index}"; then
            log "WARN" "Blocklist index unreachable and no usable cached index found."
            return 1
        fi
        log "WARN" "Blocklist index unreachable; using cached index from previous run."
        cp -- "${cached_index}" "${staged_index}" || return
    fi

    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "${line}" || "${line:0:1}" == "#" ]] && continue
        urls+=("${line}")
    done <"${staged_index}"

    # 2. Parse additional manual blocklist sources (canonical path first).
    if [[ -f "${MANUAL_BLOCK_SOURCES_FILE}" ]]; then
        log "INFO" "Adding manual blocklist sources from ${MANUAL_BLOCK_SOURCES_FILE}"
        while IFS= read -r line || [[ -n "${line}" ]]; do
            line="${line%$'\r'}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -z "${line}" || "${line:0:1}" == "#" ]] && continue
            urls+=("${line}")
        done <"${MANUAL_BLOCK_SOURCES_FILE}"
    fi

    if [[ -f "${LEGACY_MANUAL_BLOCK_SOURCES_FILE}" ]]; then
        log "WARN" "Legacy manual blocklist source file detected: ${LEGACY_MANUAL_BLOCK_SOURCES_FILE}. Prefer ${MANUAL_BLOCK_SOURCES_FILE}."
        while IFS= read -r line || [[ -n "${line}" ]]; do
            line="${line%$'\r'}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -z "${line}" || "${line:0:1}" == "#" ]] && continue
            urls+=("${line}")
        done <"${LEGACY_MANUAL_BLOCK_SOURCES_FILE}"
    fi

    for url in "${urls[@]}"; do
        cache_name=$(blocklist_cache_name_from_url "${url}") || return
        if [[ -n "${scheduled_files[${cache_name}]:-}" ]]; then
            [[ ${scheduled_files[${cache_name}]} == "${url}" ]] || die "Blocklist cache key collision"
            continue
        fi
        scheduled_files[${cache_name}]="${url}"
        expected_files+=("${cache_name}")
        # Populate the parent cache once; every download worker inherits it.
        parse_url_endpoint "${url}"
        _resolve_hostname "${URL_PARSE_HOST}" >/dev/null
    done

    if ((${#expected_files[@]} == 0)); then
        log "WARN" "No blocklist sources configured after parsing."
        return 1
    fi

    # Publish raw and parsed lists together after every required source succeeds.
    log "INFO" "Dispatching ${#expected_files[@]} downloads..."
    local generation="${workspace}/generation"
    local staging_dir="${generation}/raw" v4_dir="${generation}/v4" v6_dir="${generation}/v6"
    local parser_version
    parser_version=$(declare -f split_ip_families_from_file file_has_markup_header | sha256sum) || return
    parser_version="${GEOBLOCK_IPV6} ${parser_version%% *}"
    local status_dir="${workspace}/status"
    mkdir -p -- "${staging_dir}" "${v4_dir}" "${v6_dir}" "${status_dir}" "${staging_dir}/.digests" || return
    for cache_name in "${expected_files[@]}"; do
        wait_for_job_slot_limit "${max_jobs}"
        prepare_blocklist_source "${scheduled_files[${cache_name}]}" "${cache_name}" \
            "${staging_dir}" "${v4_dir}" "${v6_dir}" "${status_dir}" "${parser_version}" &
    done
    wait
    # Workers mark a source complete only after its raw and parsed outputs are ready.
    local -i total ok=0 failed fresh=0 cached_count=0 oldest_cache=0 cache_time cache_age=0 now=0
    total=${#expected_files[@]}
    for cache_name in "${expected_files[@]}"; do
        if [[ -f "${status_dir}/${cache_name}.fresh" ]]; then
            fresh=$((fresh + 1))
        elif [[ -f "${status_dir}/${cache_name}.cached" ]]; then
            cached_count=$((cached_count + 1))
            cache_time=$(stat -c %Y -- "${staging_dir}/${cache_name}") || return
            if ((oldest_cache == 0 || cache_time < oldest_cache)); then oldest_cache=${cache_time}; fi
        else
            missing_blocklist_files+=("${cache_name}")
            continue
        fi
        ok=$((ok + 1))
    done

    failed=$((total - ok))
    if ((${#missing_blocklist_files[@]} > 0)); then
        log "WARN" "Blocklists incomplete (${ok}/${total} ready); missing exact cache for: ${missing_blocklist_files[*]}. Previous cache retained."
        return 1
    fi

    if ((oldest_cache > 0)); then
        printf -v now '%(%s)T' -1
        cache_age=$((now - oldest_cache))
        ((cache_age >= 0)) || cache_age=0
    fi
    log "INFO" "Blocklists: ${fresh} fresh, ${cached_count} cached, ${failed} missing; oldest cache ${cache_age}s."
    mv -T -- "${staged_index}" "${staging_dir}/.index" || return
    publish_generation "${BLOCK_SOURCE_ROOT_DIR}" "${generation}" raw v4 v6 || return
    log "INFO" "Blocklist download complete."
}

prepare_blocklist_source() {
    local url="$1" key="$2" raw="$3/$2" v4="$4/$2.v4" v6="$5/$2.v6" status="$6"
    local parser_version="$7"
    local -a opts=()
    local feed_resolve_options=""
    if [[ -n "${DNS_SERVERS:-}" ]]; then
        build_resolve_options_for_url "${url}" feed_resolve_options
        [[ -z "${feed_resolve_options}" ]] || read -ra opts <<<"${feed_resolve_options}"
    fi
    # shellcheck disable=SC2310
    if curl -fsSL "${opts[@]}" -o "${raw}" --connect-timeout 15 --max-time 90 "${url}" &&
        prepare_blocklist_derivatives "${raw}" "${v4}" "${v6}" "${parser_version}"; then
        touch -- "${status}/${key}.fresh"
        return
    fi
    # The parser appends: discard partial outputs before trying the exact cache.
    rm -f -- "${raw}" "${v4}" "${v6}" || return
    [[ -s "${BLOCK_LIST_DIR}/${key}" ]] || return 1
    cp --preserve=timestamps -- "${BLOCK_LIST_DIR}/${key}" "${raw}" || return
    # The parser reports validation and output errors through its exit status.
    # shellcheck disable=SC2310
    prepare_blocklist_derivatives "${raw}" "${v4}" "${v6}" "${parser_version}" || return
    touch -- "${status}/${key}.cached"
}

# Hash contents through stdin so filenames never enter a digest or manifest.
content_digest() {
    local digest
    digest=$(sha256sum <"$1") || return
    printf '%s\n' "${digest%% *}"
}

# Helper statuses select a fallback or propagate an explicit read/write failure.
# shellcheck disable=SC2310
copy_verified_family() {
    local source="$1" target="$2" expected="$3" actual
    if [[ ${expected} == - ]]; then
        [[ ! -e ${source} && ! -L ${source} ]]
        return
    fi
    [[ -f ${source} && ! -L ${source} ]] || return 1
    cp --reflink=auto -- "${source}" "${target}" || return
    actual=$(content_digest "${target}") || return
    [[ ${actual} == "${expected}" ]]
}

# Reuse only a matching parser, family mode, raw input and both derived files.
# Helper statuses select a fallback or propagate an explicit read/write failure.
# shellcheck disable=SC2310
prepare_blocklist_derivatives() {
    local raw="$1" v4="$2" v6="$3" version="$4" key="${1##*/}"
    local old="${BLOCK_LIST_DIR}/.digests/${key}" new="${raw%/*}/.digests/${key}"
    local raw_hash hash4 hash6
    raw_hash=$(content_digest "${raw}") || return
    local -a saved=()
    if [[ -f "${old}" ]]; then mapfile -t saved <"${old}" || return; fi
    if ((${#saved[@]} == 4)) && [[ ${saved[0]} == "${version}" && ${saved[1]} == "${raw_hash}" ]]; then
        local old4="${BLOCK_LIST_DIR_V4}/${key}.v4" old6="${BLOCK_LIST_DIR_V6}/${key}.v6"
        # Empty family outputs have no policy file, including for IPv4-only feeds.
        # Verify the staged bytes, including when a cached file changed during copy.
        if copy_verified_family "${old4}" "${v4}" "${saved[2]}" &&
            copy_verified_family "${old6}" "${v6}" "${saved[3]}"; then
            cp -- "${old}" "${new}" || return
            return 0
        fi
        rm -f -- "${v4}" "${v6}" || return
    fi
    # The parser reports validation and output errors explicitly.
    # shellcheck disable=SC2310
    split_ip_families_from_file "${raw}" "${v4}" "${v6}" || return
    hash4=- hash6=-
    if [[ -f ${v4} ]]; then hash4=$(content_digest "${v4}") || return; fi
    if [[ -f ${v6} ]]; then hash6=$(content_digest "${v6}") || return; fi
    printf '%s\n' "${version}" "${raw_hash}" "${hash4}" "${hash6}" >"${new}"
}

# Markup detection is intentionally used as a validation predicate.
split_ip_families_from_file() {
    local input_file="$1"
    local out_v4="$2"
    local out_v6="$3"
    local want_v6=0

    [[ "${GEOBLOCK_IPV6}" == true ]] && want_v6=1

    # shellcheck disable=SC2310
    if file_has_markup_header "${input_file}"; then
        log "WARN" "File '$(basename "${input_file}")' appears to be HTML/XML (invalid content). Skipping."
        return 1
    fi

    LC_ALL=C awk -v out_v4="${out_v4}" -v out_v6="${out_v6}" -v want_v6="${want_v6}" '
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
        # Compare 128-bit endpoints as fixed-width hex strings (portable AWK has
        # no 128-bit integer). Convert a dotted IPv4 tail into two hextets.
        function ipv6_key(addr, n, groups, octets, halves, left, right, gap) {
            if (index(addr, ".")) {
                n = split(addr, groups, ":")
                split(groups[n], octets, ".")
                sub(/[^:]+$/, sprintf("%x:%x", 256 * octets[1] + octets[2],
                                      256 * octets[3] + octets[4]), addr)
            }
            split(addr, halves, "::")
            left = padded_groups(halves[1])
            if (!index(addr, "::")) return "x" left
            right = padded_groups(halves[2])
            gap = 32 - length(left) - length(right)
            return "x" left substr("00000000000000000000000000000000", 1, gap) right
        }
        function padded_groups(text, groups, n, i, result) {
            if (text == "") return ""
            n = split(text, groups, ":")
            for (i = 1; i <= n; i++)
                result = result substr("0000", 1, 4-length(groups[i])) tolower(groups[i])
            return result
        }
        function decimal_ipv6(addr, pos) {
            if (!index(addr, ".")) return addr
            match(addr, /[^:]+$/)
            pos = RSTART
            return substr(addr, 1, pos-1) decimal_ipv4(substr(addr, pos))
        }
        function ipv4_to_int(addr, octets) {
            split(addr, octets, ".")
            return (((octets[1] * 256 + octets[2]) * 256 + octets[3]) * 256 + octets[4])
        }
        function is_valid_ipv4_range(addr_range, parts, start_ip, end_ip) {
            if (split(addr_range, parts, /[[:space:]]*-[[:space:]]*/) != 2) return 0
            if (parts[1] ~ /\// || parts[2] ~ /\// || !is_valid_ipv4(parts[1]) || !is_valid_ipv4(parts[2])) return 0
            start_ip = ipv4_to_int(parts[1])
            end_ip = ipv4_to_int(parts[2])
            return (start_ip <= end_ip)
        }
        {
            sub(/\r$/, "", $0)
            sub(/[[:space:]]*[#;].*$/, "", $0)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
            if ($0 == "") next

            if (is_valid_ipv4($0) || is_valid_ipv4_range($0)) {
                # iprange treats leading zeros as octal; emit decimal octets
                # for individual addresses, CIDRs and both range endpoints.
                if (index($0, "-")) {
                    split($0, endpoints, /[[:space:]]*-[[:space:]]*/)
                    print decimal_ipv4(endpoints[1]) " - " decimal_ipv4(endpoints[2]) >> out_v4
                } else {
                    print decimal_ipv4($0) >> out_v4
                }
                wrote4 = 1
                valid++
                next
            }

            if (is_valid_ipv6($0)) {
                if (want_v6) { print decimal_ipv6($0) >> out_v6; wrote6 = 1 }
                valid++
                next
            }
            if (index($0, ":") && !index($0, "/") &&
                split($0, endpoints, /[[:space:]]*-[[:space:]]*/) == 2 &&
                is_valid_ipv6(endpoints[1]) && is_valid_ipv6(endpoints[2]) &&
                ipv6_key(endpoints[1]) <= ipv6_key(endpoints[2])) {
                if (want_v6) { print decimal_ipv6(endpoints[1]) " - " decimal_ipv6(endpoints[2]) >> out_v6; wrote6 = 1 }
                valid++
                next
            }
            if ($0 ~ /^[[:xdigit:]:.]+[.:]/) malformed++
        }
        END {
            if (wrote4 && close(out_v4) != 0) exit 1
            if (wrote6 && (out_v4 != out_v6 || !wrote4) && close(out_v6) != 0) exit 1
            if (malformed) printf "Skipped %d malformed address row(s) in %s\n", malformed, FILENAME > "/dev/stderr"
            exit (valid == 0)
        }
    ' "${input_file}"
}

# Per-source parsing failures are handled without aborting other sources.
download_manual_allow_sources() {
    log "INFO" "Refreshing remote allowlist sources..."

    local staging_v4="${TEMP_DIR}/allow_sources/v4"
    local staging_v6="${TEMP_DIR}/allow_sources/v6"
    local -a urls=()
    local -A scheduled_files=()
    local url cache_name temp_file
    local had_cached_copy=false
    local had_any_valid_output=false

    mkdir -p "${staging_v4}" "${staging_v6}" || die "Failed to prepare allowlist source staging directories."

    if [[ -f "${MANUAL_ALLOW_SOURCES_FILE}" ]]; then
        log "INFO" "Loading remote allowlist sources from ${MANUAL_ALLOW_SOURCES_FILE}"
        while IFS= read -r line || [[ -n "${line}" ]]; do
            line="${line%$'\r'}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -z "${line}" || "${line:0:1}" == "#" ]] && continue
            urls+=("${line}")
        done <"${MANUAL_ALLOW_SOURCES_FILE}"
    fi

    if [[ -f "${LEGACY_MANUAL_ALLOW_SOURCES_FILE}" ]]; then
        log "WARN" "Legacy manual allowlist source file detected: ${LEGACY_MANUAL_ALLOW_SOURCES_FILE}. Prefer ${MANUAL_ALLOW_SOURCES_FILE}."
        while IFS= read -r line || [[ -n "${line}" ]]; do
            line="${line%$'\r'}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -z "${line}" || "${line:0:1}" == "#" ]] && continue
            urls+=("${line}")
        done <"${LEGACY_MANUAL_ALLOW_SOURCES_FILE}"
    fi

    if [[ ${#urls[@]} -eq 0 ]]; then
        log "INFO" "No remote allowlist sources configured."
        # Single Python transaction; its exit status reports publication failures.
        # shellcheck disable=SC2310
        publish_generation "${ALLOW_SOURCE_ROOT_DIR}" "${TEMP_DIR}/allow_sources" v4 v6 || die "Cannot publish allow sources"
        return 0
    fi

    for url in "${urls[@]}"; do
        cache_name=$(blocklist_cache_name_from_url "${url}")
        if [[ -n "${scheduled_files[${cache_name}]:-}" ]]; then
            [[ ${scheduled_files[${cache_name}]} == "${url}" ]] || die "Allowlist cache key collision"
            continue
        fi
        scheduled_files[${cache_name}]="${url}"

        temp_file=$(mktemp --tmpdir="${TEMP_DIR}") || die "Failed to create temp file for remote allowlist source."
        had_cached_copy=false
        had_any_valid_output=false

        local -a resolve_opts=()
        local resolve_opts_str=""
        if [[ -n "${DNS_SERVERS:-}" ]]; then
            build_resolve_options_for_url "${url}" resolve_opts_str
            [[ -n "${resolve_opts_str}" ]] && read -ra resolve_opts <<<"${resolve_opts_str}"
        fi

        if curl -fsSL "${resolve_opts[@]}" -o "${temp_file}" --connect-timeout 15 --max-time 90 "${url}" 2>/dev/null; then
            # shellcheck disable=SC2310
            if split_ip_families_from_file "${temp_file}" "${staging_v4}/${cache_name}.v4" "${staging_v6}/${cache_name}.v6"; then
                if [[ -s "${staging_v4}/${cache_name}.v4" || -s "${staging_v6}/${cache_name}.v6" ]]; then
                    had_any_valid_output=true
                else
                    log "WARN" "Remote allowlist source ${url} produced no valid IPv4/IPv6 entries."
                fi
            else
                # A parser can fail after writing output; never publish the prefix.
                rm -f -- "${staging_v4}/${cache_name}.v4" "${staging_v6}/${cache_name}.v6"
            fi
        fi

        if [[ "${had_any_valid_output}" != true ]]; then
            if [[ -f "${ALLOW_SOURCE_DIR_V4}/${cache_name}.v4" ]]; then
                cp --preserve=timestamps -f -- "${ALLOW_SOURCE_DIR_V4}/${cache_name}.v4" "${staging_v4}/${cache_name}.v4"
                had_cached_copy=true
            fi
            if [[ "${GEOBLOCK_IPV6}" == true && -f "${ALLOW_SOURCE_DIR_V6}/${cache_name}.v6" ]]; then
                cp --preserve=timestamps -f -- "${ALLOW_SOURCE_DIR_V6}/${cache_name}.v6" "${staging_v6}/${cache_name}.v6"
                had_cached_copy=true
            fi

            if [[ "${had_cached_copy}" == true ]]; then
                log "WARN" "Using cached remote allowlist source for ${url}"
            else
                log "WARN" "Skipping unavailable remote allowlist source with no cache: ${url}"
            fi
        fi

        rm -f "${temp_file}"
    done

    # Single Python transaction; its exit status reports publication failures.
    # shellcheck disable=SC2310
    publish_generation "${ALLOW_SOURCE_ROOT_DIR}" "${TEMP_DIR}/allow_sources" v4 v6 || die "Cannot publish allow sources"
    log "INFO" "Remote allowlist source refresh complete."
}

domain_cache_name_from_hostname() {
    local host="${1,,}"
    host="${host//[^a-z0-9._-]/_}"
    printf '%s' "${host}"
}

resolve_domain_family_to_file() {
    local domain="$1"
    local family="$2"
    local output_file="$3"
    local -a servers=()
    local -a resolved=()
    local ns
    local resolved_output

    rm -f "${output_file}"

    if [[ -n "${DNS_SERVERS:-}" ]]; then
        read -ra servers <<<"${DNS_SERVERS}"
        for ns in "${servers[@]}"; do
            if [[ "${family}" == "A" ]]; then
                if ! resolved_output=$(dig +short +time=2 +tries=1 "@${ns}" "${domain}" A 2>/dev/null |
                    awk '$1 ~ /^[0-9.]+$/ && !seen[$1]++ { print $1 }'); then
                    continue
                fi
            else
                if ! resolved_output=$(dig +short +time=2 +tries=1 "@${ns}" "${domain}" AAAA 2>/dev/null |
                    awk '$1 ~ /:/ && !seen[$1]++ { print $1 }'); then
                    continue
                fi
            fi
            resolved=()
            [[ -z "${resolved_output}" ]] || mapfile -t resolved <<<"${resolved_output}"
            if ((${#resolved[@]} > 0)); then
                printf '%s\n' "${resolved[@]}" >"${output_file}"
                return 0
            fi
        done
        return 1
    fi

    if [[ "${family}" == "A" ]]; then
        getent ahostsv4 "${domain}" 2>/dev/null | awk '$1 ~ /^[0-9.]+$/ && !seen[$1]++ { print $1 }' >"${output_file}" || true
    else
        getent ahostsv6 "${domain}" 2>/dev/null | awk '$1 ~ /:/ && !seen[$1]++ { print $1 }' >"${output_file}" || true
    fi

    [[ -s "${output_file}" ]] || {
        rm -f "${output_file}"
        return 1
    }
    return 0
}

# Resolution status selects cached fallback behavior.
refresh_manual_domain_cache() {
    local label="$1"
    local domains_file="$2"
    local cache_dir_v4="$3"
    local cache_dir_v6="$4"
    local stage_v4="${TEMP_DIR}/${label}_domains/v4"
    local stage_v6="${TEMP_DIR}/${label}_domains/v6"
    local line domain family extra cache_base
    local any_satisfied=false

    log "INFO" "Refreshing manual ${label} domain cache..."
    mkdir -p "${stage_v4}" "${stage_v6}" || die "Failed to prepare manual ${label} domain staging directories."

    if [[ ! -f "${domains_file}" ]]; then
        log "INFO" "No manual ${label} domain file found at ${domains_file}"
        # Single Python transaction; its exit status reports publication failures.
        # shellcheck disable=SC2310
        publish_generation "${cache_dir_v4%/*}" "${stage_v4%/*}" v4 v6 || die "Cannot publish domain cache"
        return 0
    fi

    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="${line//$'\r'/}"
        line="${line%%#*}"
        line="${line%%;*}"
        read -r domain family extra <<<"${line}"
        [[ -z "${domain:-}" ]] && continue
        [[ -z "${extra:-}" ]] || die "Invalid manual ${label} domain entry '${line}'. Use: hostname [A|AAAA|BOTH]"

        domain="${domain,,}"
        family="${family^^}"
        [[ -n "${family}" ]] || family="BOTH"
        case "${family}" in
            A | AAAA | BOTH) ;;
            *) die "Invalid address family '${family}' for manual ${label} domain '${domain}'. Use A, AAAA, or BOTH." ;;
        esac

        # IPv6-only policy entries are inactive when IPv6 filtering is disabled.
        [[ "${GEOBLOCK_IPV6}" == true || "${family}" != AAAA ]] || continue

        cache_base=$(domain_cache_name_from_hostname "${domain}")
        any_satisfied=false

        if [[ "${family}" == "A" || "${family}" == "BOTH" ]]; then
            # shellcheck disable=SC2310
            if resolve_domain_family_to_file "${domain}" A "${stage_v4}/${cache_base}.v4"; then
                any_satisfied=true
            elif [[ -f "${cache_dir_v4}/${cache_base}.v4" ]]; then
                cp --preserve=timestamps -f -- "${cache_dir_v4}/${cache_base}.v4" "${stage_v4}/${cache_base}.v4"
                log "WARN" "Using cached IPv4 entry for manual ${label} domain: ${domain}"
                any_satisfied=true
            elif [[ "${family}" == "A" ]]; then
                die "Failed to resolve required IPv4 record for manual ${label} domain '${domain}' and no cache exists."
            fi
        fi

        if [[ "${GEOBLOCK_IPV6}" == true && ("${family}" == "AAAA" || "${family}" == "BOTH") ]]; then
            # shellcheck disable=SC2310
            if resolve_domain_family_to_file "${domain}" AAAA "${stage_v6}/${cache_base}.v6"; then
                any_satisfied=true
            elif [[ -f "${cache_dir_v6}/${cache_base}.v6" ]]; then
                cp --preserve=timestamps -f -- "${cache_dir_v6}/${cache_base}.v6" "${stage_v6}/${cache_base}.v6"
                log "WARN" "Using cached IPv6 entry for manual ${label} domain: ${domain}"
                any_satisfied=true
            elif [[ "${family}" == "AAAA" ]]; then
                die "Failed to resolve required IPv6 record for manual ${label} domain '${domain}' and no cache exists."
            fi
        fi

        [[ "${any_satisfied}" == true ]] || die "Failed to resolve manual ${label} domain '${domain}' for every requested family and no cache exists."
    done <"${domains_file}"

    # Single Python transaction; its exit status reports publication failures.
    # shellcheck disable=SC2310
    publish_generation "${cache_dir_v4%/*}" "${stage_v4%/*}" v4 v6 || die "Cannot publish domain cache"
    log "INFO" "Manual ${label} domain cache refresh complete."
}

# Policy order is significant: (countries minus remote blocks) plus all allows, then manual vetoes.
build_family_ranges() (
    # Match the previous policy-file glob without changing the caller's shell options.
    shopt -s nullglob
    shopt -u dotglob
    local family="$1" remote_blocks="$2" output="$3"
    local country="@${GENERATED_ALLOW_ROOT_DIR}/${family}" directory file
    local generated="${TEMP_DIR}/generated.${family}"
    local -a optimizer=(iprange "-${family#v}") fmt=() blocks=() allow=() veto=() files=()
    local country_dir="${GENERATED_ALLOW_ROOT_DIR}/${family}" has_country=false
    [[ -d ${country_dir} && -r ${country_dir} && -x ${country_dir} ]] ||
        die "Required country directory is inaccessible: ${country_dir}"
    for file in "${country_dir}"/*; do
        [[ -f ${file} && -r ${file} ]] || die "Expected a readable country list: ${file}"
        if [[ -s ${file} ]]; then has_country=true; fi
    done
    [[ ${has_country} == true ]] || die "Required ${family} country lists are empty"
    [[ ${family} != v4 ]] || fmt=(--print-ranges)
    if [[ ${USE_BLOCKLIST} == true ]]; then
        [[ -d ${remote_blocks} && -r ${remote_blocks} && -x ${remote_blocks} ]] ||
            die "Required blocklist directory is inaccessible: ${remote_blocks}"
        files=("${remote_blocks}"/*)
        for file in "${files[@]}"; do
            [[ -f ${file} && -r ${file} ]] || die "Expected a readable blocklist: ${file}"
        done
        if ((${#files[@]})); then blocks=("@${remote_blocks}"); fi
    fi
    # main creates all policy directories. An absent veto directory is an error,
    # including when nullglob would otherwise turn it into an empty policy.
    for directory in "${ALLOW_DOMAIN_ROOT_DIR}" "${ALLOW_SOURCE_ROOT_DIR}" "${MANUAL_ALLOW_ROOT_DIR}" \
        "${BLOCK_DOMAIN_ROOT_DIR}" "${MANUAL_BLOCK_ROOT_DIR}"; do
        [[ -d ${directory}/${family} && -r ${directory}/${family} && -x ${directory}/${family} ]] ||
            die "Required policy directory is inaccessible: ${directory}/${family}"
        for file in "${directory}/${family}"/*; do
            [[ -f ${file} && -r ${file} ]] || die "Expected a readable policy file: ${file}"
            case ${directory} in
                "${BLOCK_DOMAIN_ROOT_DIR}" | "${MANUAL_BLOCK_ROOT_DIR}") veto+=("${file}") ;;
                *) allow+=("${file}") ;;
            esac
        done
    done
    local legacy="${IP_LIST_DIR}/manual.${family}"
    if [[ -s "${legacy}" ]]; then
        log "WARN" "Legacy manual allowlist detected: ${legacy}. Prefer ${MANUAL_ALLOW_ROOT_DIR}/${family}."
        allow+=("${legacy}")
    fi
    # Without a remote subtraction or local override there is a single set difference.
    if ((${#blocks[@]} == 0 || ${#allow[@]} == 0)); then
        veto=("${blocks[@]}" "${veto[@]}")
        allow=("${country}" "${allow[@]}")
    else
        "${optimizer[@]}" --print-binary "${country}" --except "${blocks[@]}" >"${generated}" || return
        allow=("${generated}" "${allow[@]}")
    fi
    if ((${#veto[@]})); then veto=(--except "${veto[@]}"); fi
    "${optimizer[@]}" "${fmt[@]}" "${allow[@]}" "${veto[@]}" >"${output}" || return
    [[ -s "${output}" ]] || die "Required ${family} allowlist is empty after manual vetoes; existing firewall rules retained."
)

# Generate the final, optimized IP list files
# Generation uses checked predicates for optional IPv6 and fallback inputs.
generate_ip_list() {
    log "INFO" "Generating optimized IP range lists..."

    [[ -f "${COUNTRY_IPS_DOWNLOADER}" && -x "${COUNTRY_IPS_DOWNLOADER}" ]] || die "${COUNTRY_IPS_DOWNLOADER} script not found/executable"

    # Run the downloader script to get .list.v4 and .list.v6 files
    local downloader_countries_arg
    if [[ "${ALLOWED_COUNTRIES}" == *":"* ]]; then
        log "INFO" "Downloading country IPs using advanced provider syntax: ${ALLOWED_COUNTRIES}"
        downloader_countries_arg="${ALLOWED_COUNTRIES}"
    else
        log "INFO" "Downloading country IPs for: ${ALLOWED_COUNTRIES} (using default provider ${GEO_IP_PROVIDER})"
        downloader_countries_arg="${GEO_IP_PROVIDER}:${ALLOWED_COUNTRIES}"
    fi
    # Try to download fresh country IP lists.
    # The downloader already performs exact per-list fallback from the previous
    # successful cache. If it still fails, continuing with whatever happens to
    # be present in lists/allow could apply a stale allowlist for the wrong
    # country/provider request, so we fail safe here.
    local downloader_require_ipv6=true
    [[ "${GEOBLOCK_IPV6}" == true ]] || downloader_require_ipv6=false

    # shellcheck disable=SC2310
    if ! "${COUNTRY_IPS_DOWNLOADER}" -6 "${downloader_require_ipv6}" -c "${downloader_countries_arg}" -o "${GENERATED_ALLOW_ROOT_DIR}"; then
        die "Country IP download failed. Refusing to apply potentially stale allowlists."
    fi

    download_manual_allow_sources
    refresh_manual_domain_cache allow "${MANUAL_ALLOW_DOMAINS_FILE}" "${ALLOW_DOMAIN_DIR_V4}" "${ALLOW_DOMAIN_DIR_V6}"
    refresh_manual_domain_cache block "${MANUAL_BLOCK_DOMAINS_FILE}" "${BLOCK_DOMAIN_DIR_V4}" "${BLOCK_DOMAIN_DIR_V6}"

    build_family_ranges v4 "${BLOCK_LIST_DIR_V4}" "${IP_RANGE_FILE_V4}"
    if [[ "${GEOBLOCK_IPV6}" == true ]]; then
        build_family_ranges v6 "${BLOCK_LIST_DIR_V6}" "${IP_RANGE_FILE_V6}"
    else
        rm -f -- "${IP_RANGE_FILE_V6}"
    fi
}

validate_runtime_lists() {
    [[ -s "${IP_RANGE_FILE_V4}" ]] || die "Required IPv4 allowlist is empty; existing firewall rules retained."
    if [[ "${GEOBLOCK_IPV6}" == true ]]; then
        [[ -s "${IP_RANGE_FILE_V6}" ]] || die "Required IPv6 allowlist is empty; existing firewall rules retained."
    fi
}

###############################################################################
#
# FIREWALL BACKEND: NFTABLES
#
###############################################################################

# Render exact intervals and their conservative high-16 index from the same input.
# Private networks join only after all manual vetoes have been applied.
write_set_updates() {
    local family="$1" source="$2"
    shift 2
    python3 -I - "${NFT_TABLE_NAME}" "${family}" "${FILTER_PROFILE}" "${source}" "$@" <<'PY'
from ipaddress import ip_address, ip_network
from itertools import chain
from pathlib import Path
import sys

table, family, profile, source, *extra = sys.argv[1:]
shift = (32 if family == "4" else 128) - 16
prefixes = set()
elements = []
# Inputs are already normalized by iprange. Preserve IPv6 CIDRs for nft.
with Path(source).open(encoding="ascii") as stream:
    for line in chain(stream, extra):
        value = line.strip()
        if not value:
            continue
        if "-" in value:
            first, last = (ip_address(part.strip()) for part in value.split("-"))
            literal = f"{first}-{last}"
        else:
            net = ip_network(value, strict=False)
            first, last = net.network_address, net.broadcast_address
            literal = str(net) if "/" in value else str(first)
        if first.version != int(family) or last.version != first.version or first > last:
            sys.exit("Invalid address family or interval in generated policy")
        if profile != "state":
            prefixes.update(range(int(first) >> shift, (int(last) >> shift) + 1))
        elements.append(literal)
if not elements:
    sys.exit("Empty generated policy")
sets = {f"allowlist_v{family}": elements}
if prefixes:
    sets[f"prefixes_v{family}"] = map(hex, sorted(prefixes))
for name, values in sets.items():
    print(f"flush set inet {table} {name}")
    print(f"add element inet {table} {name} {{", ", ".join(values), "}")
PY
}

# Fingerprint kernel readback. Dynamic SSH entries and changing counters are
# runtime state; keep rule order, meter definitions and private set contents.
nft_fingerprints() {
    nft -j -s list table inet "${NFT_TABLE_NAME}" | python3 -I -c '
import hashlib
import json
import sys

objects = json.load(sys.stdin)["nftables"]
static, managed = [], {}
for item in objects:
    if "metainfo" in item:
        continue
    kind, obj = next(iter(item.items()))
    obj.pop("handle", None)
    if kind == "set":
        name = obj["name"]
        if name in {"allowlist_v4", "allowlist_v6", "prefixes_v4", "prefixes_v6"}:
            obj.pop("count", None)
            managed[name] = obj.pop("elem", [])
        elif name in {"ssh_meter_v4", "ssh_meter_v6"}:
            obj.pop("count", None)
            obj.pop("elem", None)
    static.append(item)
if not any("table" in item for item in static):
    sys.exit("Missing table in nftables readback")
for part in (static, managed):
    data = json.dumps(part, sort_keys=True, separators=(",", ":")).encode()
    print(hashlib.sha256(data).hexdigest())
'
}

# Helper statuses select a fallback or propagate an explicit read/write failure.
# shellcheck disable=SC2310
render_nft_schema() {
    local private4 private6 prefix4_set='' prefix6_set='' allow6_set=''
    local prefix4_rule='' prefix6_rule='' allow6_rule='' private_rules=''
    local flowtable='' admission='' devices trusted
    printf -v private4 '%s, ' "${PRIVATE_NETS_V4[@]}"
    printf -v private6 '%s, ' "${PRIVATE_NETS_V6[@]}"

    if [[ ${GEOBLOCK_IPV6} == true ]]; then
        allow6_set="set ${ALLOW_LIST_NAME_V6} { type ipv6_addr; flags interval; auto-merge; }"
        allow6_rule="ip6 saddr != @${ALLOW_LIST_NAME_V6} jump GEOIP_DROP"
    fi
    if [[ ${FILTER_PROFILE} != state ]]; then
        # The IPv4 and IPv6 source fields start at bits 96 and 64 respectively.
        prefix4_set='set prefixes_v4 { typeof @nh,96,16; }'
        prefix4_rule='meta nfproto ipv4 @nh,96,16 != @prefixes_v4 jump GEOIP_DROP'
        if [[ ${GEOBLOCK_IPV6} == true ]]; then
            prefix6_set='set prefixes_v6 { typeof @nh,64,16; }'
            prefix6_rule='meta nfproto ipv6 @nh,64,16 != @prefixes_v6 jump GEOIP_DROP'
        fi
    fi
    if [[ ${FILTER_PROFILE} != public ]]; then
        private_rules='ip saddr @private_nets_v4 accept
        ip6 saddr @private_nets_v6 accept'
    fi
    if [[ -n ${FLOWTABLE_INTERFACES} && -n ${FLOWTABLE_TRUSTED_INTERFACES} ]]; then
        devices=$(expand_interfaces "${FLOWTABLE_INTERFACES}" true) || return
        trusted=$(expand_interfaces "${FLOWTABLE_TRUSTED_INTERFACES}") || return
        if [[ -n ${devices} && -n ${trusted} ]]; then
            flowtable="flowtable f { hook ingress priority 0; devices = { ${devices} }; counter; }"
            admission="ct state established ct direction original ct status & dnat == 0 iifname { ${trusted} } iifname { ${devices} } oifname { ${devices} } meta l4proto { tcp, udp } flow add @f"
        else
            log WARN "No matching flowtable devices or trusted interfaces; using classic forwarding."
        fi
    elif [[ -n ${FLOWTABLE_INTERFACES} ]]; then
        log WARN "Flowtable disabled without trusted initiating interfaces."
    fi

    cat <<EOF
table inet ${NFT_TABLE_NAME} {
    set private_nets_v4 { type ipv4_addr; flags interval; auto-merge; elements = { ${private4%, } }; }
    set private_nets_v6 { type ipv6_addr; flags interval; auto-merge; elements = { ${private6%, } }; }
    set ${ALLOW_LIST_NAME_V4} { type ipv4_addr; flags interval; auto-merge; }
    ${allow6_set}
    ${prefix4_set}
    ${prefix6_set}
    set ssh_meter_v4 { type ipv4_addr; flags dynamic, timeout; timeout 1m; size 65536; }
    set ssh_meter_v6 { type ipv6_addr; flags dynamic, timeout; timeout 1m; size 65536; }
    ${flowtable}

    chain GEOIP_DROP {
        meta nfproto ipv4 limit rate 30/minute burst 10 packets counter log prefix "PREROUTING GEO-DROP: "
        meta nfproto ipv6 limit rate 30/minute burst 10 packets counter log prefix "PREROUTING6 GEO-DROP: "
        counter drop
    }
    chain SSH_RATE_DROP {
        meta nfproto ipv4 limit rate 5/minute burst 5 packets counter log prefix "INPUT SSH RATE-DROP: "
        meta nfproto ipv6 limit rate 5/minute burst 5 packets counter log prefix "INPUT6 SSH RATE-DROP: "
        counter drop
    }

    # After conntrack and before DNAT. Established sessions survive policy refresh.
    chain GEOIP_PREROUTING {
        type filter hook prerouting priority mangle -2; policy accept;
        ct state established,related accept
        iifname "lo" accept
        ct state invalid counter drop
        iifname { "wg*", "docker0", "br-*" } accept
        ${private_rules}
        meta nfproto ipv6 meta l4proto ipv6-icmp accept
        ${prefix4_rule}
        ip saddr != @${ALLOW_LIST_NAME_V4} jump GEOIP_DROP
        ${prefix6_rule}
        ${allow6_rule}
    }

    # Only the trusted original direction may admit a flow after other filters.
    chain FORWARD {
        type filter hook forward priority filter + 10; policy accept;
        ${admission}
    }
    chain INPUT {
        type filter hook input priority filter - 10; policy accept;
        ct state established,related accept
        ct state invalid counter drop
        tcp dport ${SSH_PORT} ct state new jump SSH_GUARD
    }
    chain SSH_GUARD {
        ip saddr @private_nets_v4 accept
        ip6 saddr @private_nets_v6 accept
        iifname { "lo", "docker0" } accept
        iifname "wg*" accept
        iifname "br-*" accept
        # A saturated or unavailable meter must fall through to the drop.
        update @ssh_meter_v4 { ip saddr limit rate 10/second } counter accept
        update @ssh_meter_v6 { ip6 saddr limit rate 10/second } counter accept
        counter jump SSH_RATE_DROP
    }
}
EOF
}

# Replace only our own table; validation failure leaves the active table unchanged.
# Helper statuses select a fallback or propagate an explicit read/write failure.
# shellcheck disable=SC2310
apply_rules_nftables() {
    validate_runtime_lists
    log "INFO" "Preparing native nftables filter..."

    local nft_config_file="${TEMP_DIR}/nft_ruleset.nft" schema="${TEMP_DIR}/nft_schema.nft"
    local updates="${TEMP_DIR}/nft_sets.nft" batch
    local -a extra4=() extra6=()
    if [[ ${FILTER_PROFILE} == public ]]; then
        extra4=("${PRIVATE_NETS_V4[@]}")
        extra6=("${PRIVATE_NETS_V6[@]}")
    fi
    write_set_updates 4 "${IP_RANGE_FILE_V4}" "${extra4[@]}" >"${updates}" ||
        die "Generated nftables config failed validation. Existing rules were left untouched."
    if [[ ${GEOBLOCK_IPV6} == true ]]; then
        write_set_updates 6 "${IP_RANGE_FILE_V6}" "${extra6[@]}" >>"${updates}" ||
            die "Generated nftables config failed validation. Existing rules were left untouched."
    fi

    render_nft_schema >"${schema}" || die "Cannot render nftables schema"

    local state="${IP_LIST_DIR}/.nft-${NFT_TABLE_NAME}.state"
    local shape elements live="" exists=false
    local -a saved=()
    shape=$(content_digest "${schema}") || die "Cannot fingerprint nftables schema"
    elements=$(content_digest "${updates}") || die "Cannot fingerprint nftables sets"
    local tables table_line
    tables=$(nft list tables) || die "Cannot enumerate nftables tables; existing rules retained."
    while IFS= read -r table_line; do
        if [[ ${table_line} == "table inet ${NFT_TABLE_NAME}" ]]; then
            exists=true
            break
        fi
    done <<<"${tables}"
    # Keep a complete replayable batch as well as a sets-only transaction.
    {
        if [[ ${exists} == true ]]; then echo "delete table inet ${NFT_TABLE_NAME}" || die "Cannot stage table deletion"; fi
        echo "create table inet ${NFT_TABLE_NAME}" || die "Cannot stage table creation"
        cat -- "${schema}" "${updates}"
    } >"${nft_config_file}" || die "Cannot assemble nftables transaction"
    batch=${nft_config_file}
    if [[ ${exists} == true && -f ${state} ]]; then
        mapfile -t saved <"${state}"
        if ((${#saved[@]} == 4)) && [[ ${saved[0]} == "${shape}" ]]; then
            live=$(nft_fingerprints) || die "Cannot verify live nftables table"
            if [[ ${live%%$'\n'*} == "${saved[2]}" ]]; then
                if [[ ${saved[1]} == "${elements}" && ${live#*$'\n'} == "${saved[3]}" ]]; then
                    log "INFO" "Verified live rules and sets; no firewall update required."
                    return 0
                fi
                batch=${updates}
            fi
        fi
    fi

    if ! nft -c -f "${batch}"; then
        die "Generated nftables config failed validation. Existing rules were left untouched."
    fi
    if ! nft -f "${batch}"; then
        die "nftables ruleset application failed. Existing rules were left untouched."
    fi
    # The receipt is an optimization. A missing receipt forces a full rebuild.
    # Invalidate the previous receipt first, even if post-apply observation fails.
    rm -f -- "${state}" || die "Cannot invalidate previous nftables receipt"
    if [[ -d ${IP_LIST_DIR} ]]; then
        live=$(nft_fingerprints) || die "nftables transaction applied, but kernel readback failed; next run will rebuild"
        if [[ ${batch} == "${updates}" && ${live%%$'\n'*} != "${saved[2]}" ]]; then
            die "Concurrent change to nftables structure during set update"
        fi
        local receipt
        receipt=$(mktemp -- "${IP_LIST_DIR}/.nft-receipt.XXXXXXXX") || die "Cannot stage nftables receipt"
        printf '%s\n' "${shape}" "${elements}" "${live}" >"${receipt}" || die "Cannot write nftables receipt"
        mv -Tf -- "${receipt}" "${state}" || die "Cannot save nftables receipt"
    fi
    log "INFO" "nftables ruleset applied successfully."
}

###################
# Main Logic
###################
# Blocklist download status selects online or cached operation.
main() {
    local started=${SECONDS}
    # Validate CLI and environment configuration before requiring root.
    parse_arguments "$@"
    if [[ "${CHECK_CONFIG}" == true ]]; then
        printf 'ip_blocker configuration is valid\n'
        return 0
    fi

    # Check root, create the secure staging directory and install traps.
    setup_temp_dir_and_traps
    log_dns_config

    check_installed_commands
    nft list tables >/dev/null || die "Cannot access native nftables; no changes applied."

    # Prepare the persistent cache and manual policy directories.
    mkdir -p \
        "${ALLOW_LIST_DIR_V4}" "${ALLOW_LIST_DIR_V6}" \
        "${ALLOW_SOURCE_DIR_V4}" "${ALLOW_SOURCE_DIR_V6}" \
        "${ALLOW_DOMAIN_DIR_V4}" "${ALLOW_DOMAIN_DIR_V6}" \
        "${MANUAL_ALLOW_LIST_DIR_V4}" "${MANUAL_ALLOW_LIST_DIR_V6}" \
        "${BLOCK_LIST_DIR}" "${BLOCK_LIST_DIR_V4}" "${BLOCK_LIST_DIR_V6}" \
        "${BLOCK_DOMAIN_DIR_V4}" "${BLOCK_DOMAIN_DIR_V6}" \
        "${MANUAL_BLOCK_LIST_DIR_V4}" "${MANUAL_BLOCK_LIST_DIR_V6}" ||
        die "Failed to create directories"

    # Never silently disable requested blocking when its inputs are unusable.
    if [[ "${USE_BLOCKLIST}" == true ]]; then
        # shellcheck disable=SC2310
        download_blocklists || die "Blocklist refresh failed without complete validated fallback; live rules unchanged."
    fi

    # Generate final ranges; unusable required inputs abort before kernel changes.
    # Pin both country families against concurrent standalone downloader runs.
    exec 8<"${GENERATED_ALLOW_ROOT_DIR}"
    flock -x 8 || die "Cannot lock GeoIP generation"
    generate_ip_list
    exec 8<&-

    apply_rules_nftables

    local count_v4 count_v6=0
    count_v4=$(wc -l <"${IP_RANGE_FILE_V4}")
    [[ "${GEOBLOCK_IPV6}" == false ]] || count_v6=$(wc -l <"${IP_RANGE_FILE_V6}")
    log "INFO" "Applied ${count_v4} IPv4 and ${count_v6} IPv6 set entries in $((SECONDS - started))s."
    log "INFO" "Configuration completed successfully."
}

# Pass all command-line arguments to the main function
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
