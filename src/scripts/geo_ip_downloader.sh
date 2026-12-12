#!/usr/bin/env bash

# Standalone GeoIP downloader for ip_blocker.sh.
# Country/provider requests and the IPv6 switch define the required files.
# Each file is validated before staging; unavailable sources reuse only their
# exact last-good cache. Missing required data aborts before cache activation.
# Both families become visible in one exchange after the staged files are synced.
# HTTPS authenticates downloads; GeoIP is an approximation, not client identity.
#
# Run --help for standalone options. ip_blocker passes -c, -6 and -o explicitly
# so its policy and list directory override this script's sidecar defaults.
set -Eeuo pipefail
shopt -s inherit_errexit

print_usage() {
    cat <<'HELP'
Usage: geo_ip_downloader.sh [-c 'PROVIDER:CC,CC;PROVIDER:CC'] [-6 true|false] [-o DIR] [-C]
Download country lists and publish their validated IPv4 and IPv6 files together.

  -c SPEC            Required on the command line or via GEOIP_COUNTRIES.
                     ipdeny supplies aggregated zones; ripe supplies allocations
                     registered with RIPE NCC; nirsoft is IPv4-only.
  -6 true|false      Require IPv6 lists (default true). Use false for nirsoft.
  -o DIR             Absolute output root, overriding GEOIP_ALLOW_ROOT_DIR.
                     Default: lists/allow/generated beside the scripts unless
                     IP_BLOCKER_LIST_DIR selects another list directory.
  -C, --check-config Check configuration without downloading or publishing.
  -h, --help         Print help and exit.

Example: geo_ip_downloader.sh --check-config -c 'ripe:IT,FR;ipdeny:DE'
Use GEOIP_ENV_FILE to select a file other than geo_ip_downloader.env. The user
running a refresh needs write access to the output root. Install firewall_common.sh
and firewall_cache.py beside this script.
HELP
}

if [[ ${BASH_SOURCE[0]} == "$0" && (${1:-} == -h || ${1:-} == --help) ]]; then
    print_usage
    exit 0
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
readonly SCRIPT_DIR
# shellcheck source=src/scripts/firewall_common.sh
source "${SCRIPT_DIR}/firewall_common.sh"

firewall_load_environment "${GEOIP_ENV_FILE:-${SCRIPT_DIR}/geo_ip_downloader.env}"

declare ALLOW_ROOT_DIR="${GEOIP_ALLOW_ROOT_DIR:-${IP_BLOCKER_LIST_DIR:-${SCRIPT_DIR}/lists}/allow/generated}"
# Define the output directories for allowed lists
declare ALLOW_DIR_V4="${ALLOW_ROOT_DIR}/v4"
declare ALLOW_DIR_V6="${ALLOW_ROOT_DIR}/v6"
# Required commands for dependency checks (base set; provider-specific added later)
readonly REQUIRED_COMMANDS=(curl grep awk cp flock python3)
# Max concurrent download jobs for parallel processing
readonly MAX_DOWNLOAD_JOBS="${GEOIP_MAX_DOWNLOAD_JOBS:-4}"
# Maximum download retry attempts (exponential backoff: 2s, 4s, 8s...)
readonly MAX_DOWNLOAD_RETRIES="${GEOIP_MAX_DOWNLOAD_RETRIES:-3}"
###################
# Global Variables
###################

declare ALLOWED_COUNTRIES_SYNTAX="${GEOIP_COUNTRIES:-}" # e.g., "ripe:IT,FR;ipdeny:CN"
declare TEMP_DIR=""                                     # Used for RIPE/Nirsoft downloads
declare URL_PARSE_HOST=""
declare URL_PARSE_PORT=""
declare REQUIRE_IPV6_LISTS="${GEOIP_REQUIRE_IPV6:-true}"
declare CHECK_CONFIG=false
declare FRESH_LISTS=0 CACHED_LISTS=0 OLDEST_CACHE=0
declare -a MISSING_EXPECTED_FILES=()

# Cleans up temporary resources, primarily the temp directory.
# This function is called automatically on script EXIT.
cleanup() {
    if [[ -n ${TEMP_DIR} && -d ${TEMP_DIR} ]]; then
        rm -rf -- "${TEMP_DIR}"
    fi
}

###################
# Argument Parsing
###################

# Parses command-line options using getopts.
parse_arguments() {
    local opt OPTARG OPTIND=1
    while getopts ":c:6:o:hC-:" opt; do
        # getopts returns long options as "-" with the name in OPTARG.
        [[ ${opt} != - ]] || opt="--${OPTARG}"
        case ${opt} in
            c) ALLOWED_COUNTRIES_SYNTAX="${OPTARG}" ;;
            6) REQUIRE_IPV6_LISTS="${OPTARG}" ;;
            o) ALLOW_ROOT_DIR="${OPTARG}" ;;
            C | --check-config) CHECK_CONFIG=true ;;
            h | --help)
                print_usage
                exit 0
                ;;
            \?)
                log "ERROR" "Invalid option: -${OPTARG}"
                print_usage >&2
                exit 1
                ;;
            :)
                log "ERROR" "The option -${OPTARG} requires an argument"
                print_usage >&2
                exit 1
                ;;
            *)
                log "ERROR" "Invalid option: ${opt}"
                print_usage >&2
                exit 1
                ;;
        esac
    done
    shift "$((OPTIND - 1))"
    (($# == 0)) || die "unexpected positional arguments; see --help"

    [[ ${ALLOW_ROOT_DIR} == /* ]] ||
        die "GEOIP_ALLOW_ROOT_DIR / -o must be an absolute path"
    ALLOW_DIR_V4="${ALLOW_ROOT_DIR}/v4"
    ALLOW_DIR_V6="${ALLOW_ROOT_DIR}/v6"
    [[ ${MAX_DOWNLOAD_JOBS} =~ ^[1-9][0-9]*$ ]] ||
        die "GEOIP_MAX_DOWNLOAD_JOBS must be a positive integer"
    [[ ${MAX_DOWNLOAD_RETRIES} =~ ^[1-9][0-9]*$ ]] ||
        die "GEOIP_MAX_DOWNLOAD_RETRIES must be a positive integer"
    [[ ${#MAX_DOWNLOAD_JOBS} -le 2 && ${MAX_DOWNLOAD_JOBS} -le 32 ]] || die "At most 32 concurrent downloads"
    [[ ${#MAX_DOWNLOAD_RETRIES} -le 1 && ${MAX_DOWNLOAD_RETRIES} -le 6 ]] || die "At most 6 download attempts"
    case "${REQUIRE_IPV6_LISTS}" in
        1 | true) REQUIRE_IPV6_LISTS=true ;;
        0 | false) REQUIRE_IPV6_LISTS=false ;;
        *) die "GEOIP_REQUIRE_IPV6 must be 0, 1, true or false" ;;
    esac
}

# Normalizes and validates the provider/country syntax before any downloads start.
normalize_and_validate_country_syntax() {
    ALLOWED_COUNTRIES_SYNTAX="${ALLOWED_COUNTRIES_SYNTAX//[[:space:]]/}"
    ALLOWED_COUNTRIES_SYNTAX="${ALLOWED_COUNTRIES_SYNTAX%%;}"

    validate_country_selection "${ALLOWED_COUNTRIES_SYNTAX}" "${REQUIRE_IPV6_LISTS}"
    validate_firewall_options
}

###################
# Utility Functions
###################

# Check each command supplied by the caller and report missing tools together.
check_dependencies() {
    local cmd
    local -a missing_commands=()
    for cmd in "$@"; do
        command -v "${cmd}" >/dev/null 2>&1 || missing_commands+=("${cmd}")
    done
    [[ ${#missing_commands[@]} -eq 0 ]] || die "Missing commands/features: ${missing_commands[*]}"
}

# Centralized, robust function for downloading a file using curl.
# Includes granular retry logic with exponential backoff and custom DNS resolution.
# @param $1 The URL to download
# @param $2 The temporary output file path
# @return 0 on success, 1 on failure
download_file() {
    local url="$1"
    local temp_outfile="$2"
    local retries=0
    local -a resolve_opts=()
    build_resolve_options_for_url "${url}" resolve_opts

    while ((retries < MAX_DOWNLOAD_RETRIES)); do
        # -sSLf: Silent, follow redirects, fail fast on server errors (4xx, 5xx)
        # --connect-timeout 10: Fail if connection is not made in 10s
        # --max-time 30: Fail if the *entire* download takes longer than 30s
        if curl -q -sSLf "${FIREWALL_CURL[@]}" "${resolve_opts[@]}" --connect-timeout 10 --max-time 30 "${url}" -o "${temp_outfile}"; then
            return 0 # Success
        elif (($? == 23)); then
            die "Cannot write downloaded country data"
        fi

        retries=$((retries + 1))
        log "WARN" "Download failed for ${url} (attempt ${retries}/${MAX_DOWNLOAD_RETRIES})."
        rm -f -- "${temp_outfile}" || return
        if ((retries < MAX_DOWNLOAD_RETRIES)); then
            sleep $((2 ** retries)) # Backoff between attempts, never after the last.
        fi
    done

    log "ERROR" "Failed to download ${url} after ${MAX_DOWNLOAD_RETRIES} attempts."
    return 1 # Final failure
}

# Validates a generated list file and returns:
#   0 => valid
#  10 => invalid / mixed / empty
#  11 => dangerous catch-all entry
# Reserve 1 and 2 for shell redirection failures and awk runtime errors.
# Only rejected input may use an existing cache after normalization.
# Optional $2: expected family (v4/v6); validate cache and fresh data identically.
# Optional $3: staging output for canonical addresses; discard it on failure.
# This function is a predicate and checks each fallible operation explicitly.
validate_generated_list_file() {
    local list_file="$1"
    [[ ! -L ${list_file} && -f ${list_file} && -s ${list_file} ]] || return 10
    # shellcheck disable=SC2310
    file_has_markup_header "${list_file}" && return 10

    LC_ALL=C awk -v family="${2:-}" "${FIREWALL_IP_AWK}"'
        function is_valid_ipv4_range(addr_range, parts, start_ip, end_ip) {
            if (split(addr_range, parts, /[[:space:]]+-[[:space:]]+/) != 2) return 0
            if (parts[1] ~ /\// || parts[2] ~ /\// || !is_valid_ipv4(parts[1]) || !is_valid_ipv4(parts[2])) return 0
            start_ip = ipv4_to_int(parts[1])
            end_ip = ipv4_to_int(parts[2])
            if (start_ip == 0 && end_ip == 4294967295) dangerous = 1
            return (start_ip <= end_ip)
        }
        BEGIN {
            dangerous_v4 = "0.0.0.0 - 255.255.255.255"
        }
        {
            sub(/\r$/, "", $0)
            sub(/[[:space:]]*[#;].*$/, "", $0)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
            if ($0 == "") next

            saw_data = 1

            if ($0 == "0.0.0.0" || $0 ~ /\/0+$/ || $0 == dangerous_v4) {
                dangerous = 1
                next
            }

            if (is_valid_ipv4($0) || is_valid_ipv4_range($0)) {
                if (family == "v6") invalid = 1
                if (index($0, "-")) {
                    split($0, endpoints, /[[:space:]]+-[[:space:]]+/)
                    print decimal_ipv4(endpoints[1]) " - " decimal_ipv4(endpoints[2])
                } else {
                    canonical = decimal_ipv4($0)
                    if (canonical == "0.0.0.0") dangerous = 1
                    print canonical
                }
                valid++; next
            }
            if (is_valid_ipv6($0)) {
                if (family == "v4") invalid = 1
                # A dotted IPv4 tail must also be decimal before iprange sees it.
                if (index($0, ".")) {
                    match($0, /[^:]+$/)
                    $0 = substr($0, 1, RSTART - 1) decimal_ipv4(substr($0, RSTART))
                }
                print
                valid++; next
            }

            invalid = 1
        }
        END {
            if (dangerous) exit 11
            if (!saw_data || invalid || valid == 0) exit 10
        }
    ' "${list_file}" >"${3:-/dev/null}"
}

# Validates a generated IP list before moving it to the final destination.
# This prevents empty or dangerous (e.g., 0.0.0.0/0) lists from being used.
# @param $1 The path to the temporary, processed file
# @param $2 The final destination file path
# @param $3 A human-readable name for logging (e.g., "IPv4 (IT)")
# Validation status selects publish or rejection paths.
validate_and_move_generated_file() {
    local temp_file="$1"
    local final_file="$2"
    local list_name="$3"
    local validation_rc=0

    # shellcheck disable=SC2310
    if validate_generated_list_file "${temp_file}" "${final_file##*.}" "${temp_file}.normalized"; then
        mv -- "${temp_file}.normalized" "${final_file}" || return
        rm -f -- "${temp_file}" || return
        log "INFO" "Successfully processed generated ${list_name} list."
        return
    else
        validation_rc=$?
    fi

    case ${validation_rc} in
        11) log "ERROR" "DANGEROUS entry found in generated ${list_name} list. DISCARDING." ;;
        10) log "WARN" "Generated ${list_name} list contains invalid, empty, or mixed content. Ignoring." ;;
        *) die "Cannot process ${list_name} list (status ${validation_rc})" ;;
    esac
    rm -f -- "${temp_file}" "${temp_file}.normalized"
}

# Restores missing staged lists from the previous successful cache, list by list.
# If the exact old list does not exist, the caller will fail-safe before swapping.
# Cached-list validation is intentionally used as a predicate.
restore_missing_expected_lists() {
    local family="$1"
    shift

    local staging_dir allow_dir staging_file cached_file basename cache_time
    case "${family}" in
        v4)
            staging_dir="${STAGING_V4}"
            allow_dir="${ALLOW_DIR_V4}"
            ;;
        v6)
            staging_dir="${STAGING_V6}"
            allow_dir="${ALLOW_DIR_V6}"
            ;;
        *)
            die "Invalid list family for fallback restore: ${family}"
            ;;
    esac

    for basename in "$@"; do
        staging_file="${staging_dir}/${basename}"
        if [[ -f ${staging_file} ]]; then
            FRESH_LISTS=$((FRESH_LISTS + 1))
            continue
        fi

        cached_file="${allow_dir}/${basename}"
        # Old RIPE IPv4 CIDRs lost allocation boundaries; only a fresh download
        # can repair them. New RIPE output always contains explicit ranges.
        if [[ ${family} == v4 && ${basename} == *.ripe.list.v4 && -f ${cached_file} ]] &&
            grep -q / "${cached_file}"; then
            log "WARN" "Legacy RIPE cache requires a fresh download: ${basename}"
            MISSING_EXPECTED_FILES+=("${family}:${basename}")
            continue
        fi
        # shellcheck disable=SC2310
        if validate_generated_list_file "${cached_file}" "${family}" "${staging_file}"; then
            touch -r "${cached_file}" -- "${staging_file}" || die "Failed to preserve cache age for '${basename}'"
            CACHED_LISTS=$((CACHED_LISTS + 1))
            cache_time=$(stat -c %Y -- "${cached_file}") || die "Cannot read cache age"
            if ((OLDEST_CACHE == 0 || cache_time < OLDEST_CACHE)); then
                OLDEST_CACHE=${cache_time}
            fi
            log "WARN" "Using cached allowlist for unavailable source: ${basename}"
            continue
        fi

        rm -f -- "${staging_file}" || die "Failed to discard invalid staged cache '${basename}'"
        MISSING_EXPECTED_FILES+=("${family}:${basename}")
    done
}

# A wrapper function that downloads, cleans, and validates a simple list.
# @param $1 The URL to download
# @param $2 The final output file path
# @param $3 A human-readable name for logging
# Download status selects the logged skip path.
download_and_validate_simple() {
    local url="$1"
    local outfile="$2"
    local proto_name="$3" # e.g., "IPv4 (IT)"
    local temp_outfile="${TEMP_DIR}/${outfile##*/}.tmp"

    log "INFO" "Downloading ${proto_name} list from ${url}"

    # shellcheck disable=SC2310
    if ! download_file "${url}" "${temp_outfile}"; then
        log "WARN" "Failed to download ${proto_name} list. Skipping."
        return
    fi

    validate_and_move_generated_file "${temp_outfile}" "${outfile}" "${proto_name}"
}

# Helper function for parallel processing.
# Collect the oldest worker until a slot is free. A limit of one drains the queue.
wait_for_job_slot() {
    # Collect every PID. A bare wait would report success even on worker failure.
    local limit=$1
    while ((${#workers[@]} >= limit)); do
        wait "${workers[0]}" || worker_failed=true
        workers=("${workers[@]:1}")
    done
}

###################
# Provider: ipdeny
###################

# Downloads IPv4 and IPv6 lists for a single country from ipdeny.com.
# @param $1 The 2-letter uppercase country code (e.g., IT)
_download_country_ipdeny() {
    local code="$1"
    local code_lower="${code,,}"

    local V4_URL="https://www.ipdeny.com/ipblocks/data/aggregated/${code_lower}-aggregated.zone"
    local V4_OUT_FILE="${STAGING_V4}/${code_lower}.ipdeny.list.v4"
    download_and_validate_simple "${V4_URL}" "${V4_OUT_FILE}" "IPv4 (${code})"

    if [[ ${REQUIRE_IPV6_LISTS} == true ]]; then
        local V6_URL="https://www.ipdeny.com/ipv6/ipaddresses/aggregated/${code_lower}-aggregated.zone"
        local V6_OUT_FILE="${STAGING_V6}/${code_lower}.ipdeny.list.v6"
        download_and_validate_simple "${V6_URL}" "${V6_OUT_FILE}" "IPv6 (${code})"
    fi
}

# Main function for the 'ipdeny' provider.
# @param $@ A list of country codes (e.g., "IT" "FR" "DE")
download_provider_ipdeny() {
    local -a countries=("$@")
    local -a workers=()
    local worker_failed=false
    _resolve_hostname www.ipdeny.com >/dev/null
    log "INFO" "Using provider: ipdeny (Parallel Mode) for ${countries[*]}"
    for code in "${countries[@]}"; do
        wait_for_job_slot "${MAX_DOWNLOAD_JOBS}"
        _download_country_ipdeny "${code}" &
        workers+=("$!")
    done
    wait_for_job_slot 1
    [[ ${worker_failed} == false ]] || die "Country download worker failed"
    log "INFO" "ipdeny download complete for ${countries[*]}"
}

###################
# Provider: ripe
###################

# Main function for the 'RIPE' provider.
# @param $@ A list of country codes (e.g., "IT" "FR" "DE")
# Provider downloads return checked status for fallback handling.
download_provider_ripe() {
    local -a ripe_countries=("$@")
    if [[ ${#ripe_countries[@]} -eq 0 ]]; then
        log "WARN" "RIPE provider specified but no countries listed. Skipping."
        return
    fi

    local -r RIPE_URL="https://ftp.ripe.net/pub/stats/ripencc"
    local -r RIPE_FILE="delegated-ripencc-latest"
    local ripe_data_file="${TEMP_DIR}/${RIPE_FILE}"
    local ripe_md5_file="${TEMP_DIR}/${RIPE_FILE}.md5"

    log "INFO" "Using provider: RIPE (Supports IPv4 and IPv6) for ${ripe_countries[*]}"

    # 1. Download the database and its checksum (only if not already downloaded)
    if [[ ! -f ${ripe_data_file} ]]; then
        log "INFO" "Downloading RIPE data file..."
        # shellcheck disable=SC2310
        if ! download_file "${RIPE_URL}/${RIPE_FILE}" "${ripe_data_file}"; then
            log "WARN" "Failed to download RIPE data file. Falling back to cached per-country lists where available."
            return
        fi
        log "INFO" "Downloading RIPE MD5 file..."
        # shellcheck disable=SC2310
        if ! download_file "${RIPE_URL}/${RIPE_FILE}.md5" "${ripe_md5_file}"; then
            rm -f "${ripe_data_file}"
            log "WARN" "Failed to download RIPE MD5 file. Falling back to cached per-country lists where available."
            return
        fi

        # 2. Verify checksum
        log "INFO" "Verifying RIPE file checksum..."
        local expected_md5
        expected_md5=$(awk '/MD5/ {print $NF}' "${ripe_md5_file}") || {
            rm -f "${ripe_data_file}" "${ripe_md5_file}"
            log "WARN" "Failed to parse RIPE MD5 file. Falling back to cached per-country lists where available."
            return
        }
        local computed_md5 md5_output _
        if ! md5_output=$(md5sum "${ripe_data_file}"); then
            rm -f "${ripe_data_file}" "${ripe_md5_file}"
            log "WARN" "Failed to compute RIPE checksum. Falling back to cached per-country lists where available."
            return
        fi
        read -r computed_md5 _ <<<"${md5_output}"
        if [[ ${expected_md5} != "${computed_md5}" ]]; then
            rm -f "${ripe_data_file}" "${ripe_md5_file}"
            log "WARN" "RIPE MD5 checksum mismatch. Falling back to cached per-country lists where available."
            return
        fi
        log "INFO" "Checksum OK."
    else
        log "INFO" "Using cached RIPE data file."
    fi

    # 3. Prepare for single-pass parsing
    log "INFO" "Parsing RIPE data for ${ripe_countries[*]} (Single Pass)..."

    # We construct a string mapping "COUNTRY:V4_FILE|V6_FILE" for awk
    # and prepare the temp files.
    local awk_targets=""
    local -A temp_v4_files
    local -A temp_v6_files

    for code in "${ripe_countries[@]}"; do
        local code_lower="${code,,}"

        local v4_out="${STAGING_V4}/${code_lower}.ripe.list.v4"
        local v6_out="${STAGING_V6}/${code_lower}.ripe.list.v6"
        local temp_v4="${TEMP_DIR}/${v4_out##*/}.tmp"
        local temp_v6="${TEMP_DIR}/${v6_out##*/}.tmp"

        # Ensure temp files are empty/exist
        : >"${temp_v4}"
        [[ ${REQUIRE_IPV6_LISTS} == false ]] || : >"${temp_v6}"

        temp_v4_files[${code}]="${temp_v4}"
        temp_v6_files[${code}]="${temp_v6}"

        printf -v awk_targets '%s%s\t%s\t%s\n' "${awk_targets}" "${code}" "${temp_v4}" "${temp_v6}"
    done

    export AWK_TARGETS="${awk_targets}"

    # 4. Run AWK once
    # This AWK script performs a single-pass scan of the massive RIPE database.
    # It filters entries by country and status, calculates exact IPv4 ranges,
    # and writes directly to the appropriate country/protocol files.
    if ! awk -v want_v6="${REQUIRE_IPV6_LISTS}" '
        BEGIN {
            # Parse the targets map passed via environment variable.
            # Format: "IT<TAB>/path/to/v4<TAB>/path/to/v6"
            split(ENVIRON["AWK_TARGETS"], targets, "\n")
            for (i in targets) {
                if (targets[i] == "") continue
                split(targets[i], parts, "\t")
                country = parts[1]
                file_map_v4[country] = parts[2]
                file_map_v6[country] = parts[3]
                # Store country in a lookup table for O(1) access
                target_countries[country] = 1
            }
            FS = "|"
        }

        function ipv4_number(addr, octets, i, value) {
            if (split(addr, octets, ".") != 4) return -1
            value = 0
            for (i = 1; i <= 4; i++) {
                if (octets[i] !~ /^[0-9]+$/ || octets[i] + 0 > 255) return -1
                value = value * 256 + octets[i]
            }
            return value
        }
        function ipv4_text(value) {
            return sprintf("%d.%d.%d.%d", int(value / 16777216),
                           int(value / 65536) % 256, int(value / 256) % 256, value % 256)
        }

        # Main Loop: Process each line of the RIPE DB
        # Format: registry|cc|type|start|value|date|status
        # $2 = Country Code (e.g., IT)
        # $3 = Type (ipv4, ipv6)
        # $4 = Start IP
        # $5 = Value (Host count for IPv4, Prefix length for IPv6)
        # $7 = Status (allocated, assigned)

        ($2 in target_countries && ($7 == "allocated" || $7 == "assigned")) {
            if ($3 == "ipv4") {
                # Counts need not be powers of two, nor starts CIDR-aligned.
                start = ipv4_number($4)
                if (start < 0 || $5 !~ /^[0-9]+$/ || $5 + 0 < 1 ||
                    $5 + 0 > 4294967296 - start) exit 1
                printf "%s - %s\n", ipv4_text(start), ipv4_text(start + $5 - 1) >> file_map_v4[$2]
            }
            else if ($3 == "ipv6" && want_v6 == "true") {
                # IPv6: Already in CIDR format (Start/Prefix), just append
                printf "%s/%s\n", $4, $5 >> file_map_v6[$2]
            }
        }
    ' "${ripe_data_file}"; then
        die "Invalid RIPE IPv4 allocation; generated lists were not published"
    fi

    unset AWK_TARGETS

    # 5. Validate and move all generated files
    for code in "${ripe_countries[@]}"; do
        local code_lower="${code,,}"
        local v4_out="${STAGING_V4}/${code_lower}.ripe.list.v4"
        local v6_out="${STAGING_V6}/${code_lower}.ripe.list.v6"

        # Retrieve temp files from our array
        local temp_v4="${temp_v4_files[${code}]}"
        local temp_v6="${temp_v6_files[${code}]}"

        validate_and_move_generated_file "${temp_v4}" "${v4_out}" "IPv4 (${code}, RIPE)"
        if [[ ${REQUIRE_IPV6_LISTS} == true ]]; then
            validate_and_move_generated_file "${temp_v6}" "${v6_out}" "IPv6 (${code}, RIPE)"
        fi
    done
}
###################
# Provider: nirsoft
###################

# Downloads and parses an IPv4 list for a single country from nirsoft.net.
# @param $1 The 2-letter uppercase country code (e.g., IT)
# Download status selects the logged skip path.
_download_country_nirsoft() {
    local code="$1"
    local code_lower="${code,,}"
    local V4_OUT_FILE="${STAGING_V4}/${code_lower}.nirsoft.list.v4"
    local TEMP_V4_OUT_FILE="${TEMP_DIR}/${V4_OUT_FILE##*/}.tmp"
    local list_name="IPv4 (${code}, Nirsoft)"
    local URL="https://www.nirsoft.net/countryip/${code_lower}.csv"
    local temp_csv_file

    temp_csv_file=$(mktemp --tmpdir="${TEMP_DIR}") || die "Failed to create temp file"

    log "INFO" "Downloading ${list_name} CSV from ${URL}"

    # shellcheck disable=SC2310
    if ! download_file "${URL}" "${temp_csv_file}"; then
        log "WARN" "Failed to download Nirsoft CSV for ${code}. Skipping."
        rm -f "${temp_csv_file}"
        return # Exit this sub-function
    fi

    # Parse the CSV. Format: Start IP, End IP, ..., ...
    # We convert "Start IP, End IP" to "StartIP - EndIP" for iprange
    awk -F',' 'NF>4 {printf "%s - %s\n", $1, $2}' "${temp_csv_file}" >"${TEMP_V4_OUT_FILE}" || die "Cannot parse Nirsoft response"
    rm -f "${temp_csv_file}" # Clean up downloaded CSV

    validate_and_move_generated_file "${TEMP_V4_OUT_FILE}" "${V4_OUT_FILE}" "${list_name}"

}

# Main function for the 'nirsoft' provider.
# @param $@ A list of country codes (e.g., "IT" "FR" "DE")
download_provider_nirsoft() {
    local -a countries=("$@")

    local -a workers=()
    local worker_failed=false
    _resolve_hostname www.nirsoft.net >/dev/null
    log "INFO" "Using provider: Nirsoft (Parallel Mode, IPv4 only) for ${countries[*]}"
    for code in "${countries[@]}"; do
        wait_for_job_slot "${MAX_DOWNLOAD_JOBS}"
        _download_country_nirsoft "${code}" &
        workers+=("$!")
    done
    wait_for_job_slot 1
    [[ ${worker_failed} == false ]] || die "Country download worker failed"
    log "INFO" "Nirsoft parallel download complete for ${countries[*]}"
}

###################
# Main Logic
###################

# Main execution body of the script.
main() {
    local started=${SECONDS}
    # 1. Setup traps and parse arguments
    setup_signal_handlers
    parse_arguments "$@"
    normalize_and_validate_country_syntax
    if [[ ${CHECK_CONFIG} == true ]]; then
        printf 'geo_ip_downloader configuration is valid\n'
        return 0
    fi
    log_dns_config

    # 2. Check for all required tools
    check_dependencies "${REQUIRED_COMMANDS[@]}"

    # dig is required only when DNS_SERVERS is set (early-boot DNS override)
    if [[ -n ${DNS_SERVERS:-} ]] && ! command -v dig >/dev/null 2>&1; then
        die "DNS_SERVERS is set but 'dig' (bind-tools/dnsutils) is not installed."
    fi

    # A caller may already hold this directory lock across download and consumption.
    mkdir -p -- "${ALLOW_ROOT_DIR}" || die "Cannot prepare GeoIP root"
    if [[ ! /proc/self/fd/8 -ef ${ALLOW_ROOT_DIR} ]]; then exec 8<"${ALLOW_ROOT_DIR}"; fi
    flock -x 8 || die "Cannot lock GeoIP generation"

    # 3. Create the output directories
    mkdir -p "${ALLOW_DIR_V4}" "${ALLOW_DIR_V6}" || die "Failed to create directories"

    # 4. Create shared temp directory and staging sub-directories
    TEMP_DIR=$(mktemp -d "${ALLOW_ROOT_DIR}/.geoip.XXXXXX") || die "Failed to create temp directory"
    readonly STAGING_V4="${TEMP_DIR}/generation/v4"
    readonly STAGING_V6="${TEMP_DIR}/generation/v6"
    mkdir -p "${STAGING_V4}" "${STAGING_V6}"

    # 5. Prepare for fresh downloads
    log "INFO" "Preparing staging area for fresh downloads..."

    # 6. Parse the new syntax
    log "INFO" "Parsing provider/country syntax: ${ALLOWED_COUNTRIES_SYNTAX}"

    # Use an associative array to map providers to their country lists
    declare -A provider_country_map
    local -a expected_v4_files=()
    local -a expected_v6_files=()

    # Split on semicolons using parameter expansion (no subshell)
    local -a provider_groups
    IFS=';' read -ra provider_groups <<<"${ALLOWED_COUNTRIES_SYNTAX}"

    for group in "${provider_groups[@]}"; do
        [[ -n ${group} ]] || continue # Skip empty entries

        # Split "provider:C1,C2" using parameter expansion
        local provider_name="${group%%:*}"
        provider_name="${provider_name,,}"   # lowercase
        provider_name="${provider_name// /}" # strip spaces
        local country_list_csv="${group#*:}" # everything after first colon

        # Sanitize country list: uppercase, remove spaces, convert comma to space
        local sanitized_countries="${country_list_csv^^}" # uppercase
        sanitized_countries="${sanitized_countries// /}"  # strip spaces
        sanitized_countries="${sanitized_countries//,/ }" # comma → space

        # Append to the map (handles a provider being listed multiple times)
        provider_country_map[${provider_name}]+="${sanitized_countries} "

    done

    # 7. Check for RIPE-specific dependencies if needed
    if [[ -n ${provider_country_map[ripe]:-} ]]; then
        check_dependencies "md5sum"
    fi

    # 8. Dispatch to the correct provider functions
    for provider in "${!provider_country_map[@]}"; do
        local -a country_array=()
        local -A seen_countries=()
        # Deduplicate in Bash to avoid spawning sort for a tiny fixed alphabet.
        local -a raw_countries=()
        read -ra raw_countries <<<"${provider_country_map[${provider}]}"
        for code in "${raw_countries[@]}"; do
            [[ -n ${seen_countries[${code}]:-} ]] && continue
            seen_countries[${code}]=1
            country_array+=("${code}")
        done

        [[ ${#country_array[@]} -gt 0 ]] || continue # Skip if no countries

        log "INFO" "Dispatching download for provider: ${provider} (Countries: ${country_array[*]})"

        local code_lower
        for code in "${country_array[@]}"; do
            code_lower="${code,,}"
            expected_v4_files+=("${code_lower}.${provider}.list.v4")
            if [[ ${REQUIRE_IPV6_LISTS} == true ]]; then
                expected_v6_files+=("${code_lower}.${provider}.list.v6")
            fi
        done

        case "${provider}" in
            "ipdeny")
                # Pass the country array to the function
                download_provider_ipdeny "${country_array[@]}"
                ;;
            "ripe")
                # RIPE is monolithic; it must run sequentially in the main thread.
                # Pass the country array to the function.
                download_provider_ripe "${country_array[@]}"
                ;;
            "nirsoft")
                # Pass the country array to the function
                download_provider_nirsoft "${country_array[@]}"
                ;;
            *)
                # This should be unreachable due to validation above
                die "Unknown or unsupported provider: '${provider}'"
                ;;
        esac
    done

    # 9. Validate every required source before activating either family.
    log "INFO" "Final check for generated lists in staging..."

    MISSING_EXPECTED_FILES=()
    restore_missing_expected_lists v4 "${expected_v4_files[@]}"
    restore_missing_expected_lists v6 "${expected_v6_files[@]}"
    if ((${#MISSING_EXPECTED_FILES[@]} > 0)); then
        die "DOWNLOAD FAILED. Missing required Geo-IP list(s) with no cached fallback: ${MISSING_EXPECTED_FILES[*]}. Existing firewall rules were preserved."
    fi

    check_country_files "${STAGING_V4}" "${ALLOWED_COUNTRIES_SYNTAX}" v4
    if [[ ${REQUIRE_IPV6_LISTS} == true ]]; then
        check_country_files "${STAGING_V6}" "${ALLOWED_COUNTRIES_SYNTAX}" v6
    else
        check_country_files "${STAGING_V6}" "" v6
    fi
    local file_count=$((FRESH_LISTS + CACHED_LISTS))
    ((file_count > 0)) || die "No country lists generated"

    local cache_age=0 now=0
    if ((OLDEST_CACHE > 0)); then
        printf -v now '%(%s)T' -1
        cache_age=$((now - OLDEST_CACHE))
        ((cache_age >= 0)) || cache_age=0
    fi
    log "INFO" "GeoIP: ${FRESH_LISTS} fresh, ${CACHED_LISTS} cached, ${#MISSING_EXPECTED_FILES[@]} missing; oldest cache ${cache_age}s."

    # Single Python transaction; its exit status reports publication failures.
    # shellcheck disable=SC2310
    publish_generation "${ALLOW_ROOT_DIR}" "${TEMP_DIR}/generation" v4 v6 || die "Cannot publish GeoIP generation"

    log "INFO" "Activated ${file_count} country lists in $((SECONDS - started))s."
}

# Pass all command-line arguments to the main function
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
