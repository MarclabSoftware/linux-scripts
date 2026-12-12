#!/usr/bin/env bash

# Parse synthetic mixed feeds and run iprange only; never touch firewall rules.
set -Eeuo pipefail
REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf -- "${TEST_TMP}"' EXIT
export IP_BLOCKER_LIST_DIR="${TEST_TMP}/lists [1]"
export IP_BLOCKER_ENV_FILE="${TEST_TMP}/absent.env"
# shellcheck source=src/scripts/ip_blocker.sh
source "${REPO_ROOT}/src/scripts/ip_blocker.sh"

for invalid in http://example.invalid/list file:///tmp/a 'https:///empty' 'https://host/a b'; do
    # shellcheck disable=SC2310
    if validate_source_url "${invalid}" allow; then exit 1; fi
done
# shellcheck disable=SC2310
if validate_source_url http://example.invalid/list block; then exit 1; fi
IP_BLOCKER_ALLOW_HTTP_BLOCKLISTS=true validate_source_url http://example.invalid/list block
printf '2001:0db8:0001::1\n' >"${TEST_TMP}/manual"
check_manual_addresses "${TEST_TMP}/manual"
printf '192.0.2.013\n' >"${TEST_TMP}/manual"
# shellcheck disable=SC2310
if check_manual_addresses "${TEST_TMP}/manual"; then exit 1; fi

cat >"${TEST_TMP}/mixed" <<'EOF'
120.229.26.013
81.183.41.001
192.000.002.008/032
198.051.100.008 - 198.051.100.010
198.51.100.1-198.51.100.9
198.51.100.10 -198.51.100.19
198.51.100.20- 198.51.100.29
198.51.100.30 - 198.51.100.39
198.51.100.256-198.51.100.255
198.51.100.1/24-198.51.100.9
198.51.100.1--198.51.100.9
2001:db8::13
2001:db8:1::/126
2001:db8:1::fe - 2001:db8:1::101
::ffff:192.000.002.008-::ffff:192.0.2.10
2001:db8::10 - 2001:db8::f
2001:db8::/32 - 2001:db9::
192.0.2.1::2
198.51.100.256
198.51.100.010-198.51.100.008
EOF
printf '%s\n' '120.229.26.13' '81.183.41.1' '192.0.2.8/32' \
    '198.51.100.8 - 198.51.100.10' '198.51.100.1 - 198.51.100.9' \
    '198.51.100.10 - 198.51.100.19' '198.51.100.20 - 198.51.100.29' '198.51.100.30 - 198.51.100.39' >"${TEST_TMP}/expected4"
printf '%s\n' '2001:db8::13' '2001:db8:1::/126' \
    '2001:db8:1::fe - 2001:db8:1::101' '::ffff:192.0.2.8 - ::ffff:192.0.2.10' >"${TEST_TMP}/expected6"
for GEOBLOCK_IPV6 in true false; do
    split_ip_families_from_file "${TEST_TMP}/mixed" "${TEST_TMP}/v4-${GEOBLOCK_IPV6}" "${TEST_TMP}/v6-${GEOBLOCK_IPV6}"
    diff -u "${TEST_TMP}/expected4" "${TEST_TMP}/v4-${GEOBLOCK_IPV6}"
done
diff -u "${TEST_TMP}/expected6" "${TEST_TMP}/v6-true"
[[ ! -s "${TEST_TMP}/v6-false" ]]

command -v iprange >/dev/null || {
    printf 'iprange integration test skipped: iprange is unavailable\n'
    exit 77
}
(
    DNS_SERVERS=192.0.2.1
    dig() { echo 192.0.2.2; }
    # shellcheck disable=SC2310
    if resolve_domain_family_to_file demo.invalid A "${TEST_TMP}/missing/answer"; then exit 1; fi
)
(
    # Exercise both families even when the host defaults to IPv4 only.
    for family in 4 6; do
        if [[ ${family} == 4 ]]; then
            printf '0.0.0.0/1\n128.0.0.0/1\n' >"${TEST_TMP}/all"
        else
            printf '::/1\n8000::/1\n' >"${TEST_TMP}/all"
        fi
        # shellcheck disable=SC2310
        if safe_remote_allow "${TEST_TMP}/all" "${family}"; then exit 1; fi
        IP_BLOCKER_ALLOW_REMOTE_DEFAULT=true safe_remote_allow "${TEST_TMP}/all" "${family}"
    done
    TEMP_DIR="${TEST_TMP}/stage"
    mkdir -p "${TEMP_DIR}" "${MANUAL_ALLOW_ROOT_DIR}" "${ALLOW_SOURCE_DIR_V4}" "${ALLOW_SOURCE_DIR_V6}"
    echo 'https://example.invalid/addresses?key=fake-token' >"${MANUAL_ALLOW_SOURCES_FILE}"
    curl() {
        while [[ $1 != -o ]]; do shift; done
        printf '0.0.0.0/1\n128.0.0.0/1\n::/0\n' >"$2"
    }
    download_manual_allow_sources >"${TEST_TMP}/messages" 2>&1
    if grep -Fq fake-token "${TEST_TMP}/messages"; then exit 1; fi
    shopt -s nullglob
    entries=("${ALLOW_SOURCE_DIR_V4}"/* "${ALLOW_SOURCE_DIR_V6}"/*)
    ((${#entries[@]} == 0))
)
# Require the downstream optimizer to accept the parser's normalized syntax.
for family in 4 6; do iprange "-${family}" "${TEST_TMP}/v${family}-true" >/dev/null; done
# Equal basenames across policy layers must preserve the union and both vetoes.
USE_BLOCKLIST=true
TEMP_DIR="${TEST_TMP}"
for family in v4 v6; do
    prefix=192.0.2. mask=29
    if [[ ${family} == v6 ]]; then
        prefix=2001:db8::
        mask=125
    fi
    for directory in "${GENERATED_ALLOW_ROOT_DIR}" "${ALLOW_DOMAIN_ROOT_DIR}" "${ALLOW_SOURCE_ROOT_DIR}" \
        "${MANUAL_ALLOW_ROOT_DIR}" "${BLOCK_SOURCE_ROOT_DIR}" "${BLOCK_DOMAIN_ROOT_DIR}" "${MANUAL_BLOCK_ROOT_DIR}"; do
        mkdir -p -- "${directory}/${family}"
    done
    printf '%s0/%s\n' "${prefix}" "${mask}" >"${GENERATED_ALLOW_ROOT_DIR}/${family}/country"
    printf '%s2\n%s3\n' "${prefix}" "${prefix}" >"${BLOCK_SOURCE_ROOT_DIR}/${family}/remote"
    printf '%s2\n' "${prefix}" >"${ALLOW_DOMAIN_ROOT_DIR}/${family}/generated.${family}"
    printf '%s8\n' "${prefix}" >"${ALLOW_SOURCE_ROOT_DIR}/${family}/generated.${family}"
    printf '%s9\n' "${prefix}" >"${MANUAL_ALLOW_ROOT_DIR}/${family}/generated.${family}"
    printf '%s11\n' "${prefix}" >"${IP_LIST_DIR}/manual.${family}"
    printf '%s4\n' "${prefix}" >"${BLOCK_DOMAIN_ROOT_DIR}/${family}/same"
    printf '%s5\n' "${prefix}" >"${MANUAL_BLOCK_ROOT_DIR}/${family}/same"
    printf '%s12\n' "${prefix}" >"${MANUAL_ALLOW_ROOT_DIR}/${family}/.saved"
    printf '%s6\n' "${prefix}" >"${MANUAL_BLOCK_ROOT_DIR}/${family}/.saved"
    build_family_ranges "${family}" "${BLOCK_SOURCE_ROOT_DIR}/${family}" "${TEST_TMP}/policy"
    printf '%s\n' "${prefix}"{0,1,2,6,7,8,9,11} >"${TEST_TMP}/expected"
    iprange "-${family#v}" "${TEST_TMP}/expected" >"${TEST_TMP}/expected-set"
    iprange "-${family#v}" "${TEST_TMP}/policy" >"${TEST_TMP}/actual-set"
    diff -u "${TEST_TMP}/expected-set" "${TEST_TMP}/actual-set"
    # shellcheck disable=SC2310
    if build_family_ranges "${family}" "${TEST_TMP}/absent" "${TEST_TMP}/policy" 2>/dev/null; then exit 1; fi
    mv -- "${MANUAL_BLOCK_ROOT_DIR}/${family}" "${TEST_TMP}/missing-veto-${family}"
    # shellcheck disable=SC2310
    if build_family_ranges "${family}" "${BLOCK_SOURCE_ROOT_DIR}/${family}" "${TEST_TMP}/policy" 2>/dev/null; then exit 1; fi
    mv -- "${TEST_TMP}/missing-veto-${family}" "${MANUAL_BLOCK_ROOT_DIR}/${family}"
    rm -- "${GENERATED_ALLOW_ROOT_DIR}/${family}/country"
    # Manual entries alone must never mask a missing country policy.
    # shellcheck disable=SC2310
    if build_family_ranges "${family}" "${BLOCK_SOURCE_ROOT_DIR}/${family}" "${TEST_TMP}/policy" 2>/dev/null; then exit 1; fi
done
printf 'Mixed-family decimal IPv4 parser and iprange tests passed\n'
