#!/usr/bin/env bash
# Verify actual kernel state through a full install, no-op, set refresh and drift.
set -Eeuo pipefail
if [[ ${1:-} != --isolated ]]; then
    unshare -Urn true 2>/dev/null || {
        printf 'Firewall refresh tests require a private user/network namespace\n'
        exit 77
    }
    export ORIGINAL_NETNS
    ORIGINAL_NETNS=$(readlink /proc/self/ns/net)
    exec unshare -Urn bash "${BASH_SOURCE[0]}" --isolated
fi
current_netns=$(readlink /proc/self/ns/net)
[[ ${current_netns} != "${ORIGINAL_NETNS}" ]]
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "${work}"' EXIT

for profile in public private state; do
    (
        export IP_BLOCKER_FILTER_PROFILE="${profile}" IP_BLOCKER_ENV_FILE="${work}/absent"
        export IP_BLOCKER_LIST_DIR="${work}/${profile}" IP_BLOCKER_SSH_PORT=2222
        # shellcheck source=src/scripts/ip_blocker.sh
        source "${root}/src/scripts/ip_blocker.sh"
        TEMP_DIR="${IP_LIST_DIR}/scratch"
        mkdir -p -- "${TEMP_DIR}"
        GEOBLOCK_IPV6=true
        IP_RANGE_FILE_V4="${TEMP_DIR}/v4"
        IP_RANGE_FILE_V6="${TEMP_DIR}/v6"
        printf '192.0.2.0/24\n' >"${IP_RANGE_FILE_V4}"
        printf '2001:db8::/32\n' >"${IP_RANGE_FILE_V6}"
        apply_rules_nftables
        if [[ ${profile} == public ]]; then
            nft get element inet ip_blocker allowlist_v4 '{ 10.1.2.3 }' >/dev/null
            nft get element inet ip_blocker allowlist_v6 '{ fd00::1 }' >/dev/null
        fi
        nft 'add element inet ip_blocker ssh_meter_v4 { 198.51.100.1 }'
        apply_rules_nftables >"${work}/log" 2>&1
        grep -Fq 'no firewall update required' "${work}/log"
        printf '203.0.113.1\n' >"${IP_RANGE_FILE_V4}"
        apply_rules_nftables
        nft get element inet ip_blocker ssh_meter_v4 '{ 198.51.100.1 }' >/dev/null
        nft get element inet ip_blocker allowlist_v4 '{ 203.0.113.1 }' >/dev/null
        if nft get element inet ip_blocker allowlist_v4 '{ 192.0.2.1 }' &>/dev/null; then exit 1; fi
        if [[ ${profile} != state ]]; then
            # Verify both the new high bits and repair of external set drift.
            nft get element inet ip_blocker prefixes_v4 '{ 0xcb00 }' >/dev/null
            nft flush set inet ip_blocker prefixes_v6
            apply_rules_nftables
            nft get element inet ip_blocker prefixes_v6 '{ 0x2001 }' >/dev/null
            nft get element inet ip_blocker ssh_meter_v4 '{ 198.51.100.1 }' >/dev/null
        fi
        # An unexpected rule in the owned table requires a full schema rebuild.
        nft add rule inet ip_blocker INPUT counter
        apply_rules_nftables
        if nft get element inet ip_blocker ssh_meter_v4 '{ 198.51.100.1 }' &>/dev/null; then exit 1; fi
        # A foreign writer can leave an empty table with the expected name.
        nft delete table inet ip_blocker
        nft add table inet ip_blocker
        apply_rules_nftables
        nft get element inet ip_blocker allowlist_v4 '{ 203.0.113.1 }' >/dev/null
        nft delete table inet ip_blocker
    )
done
printf 'Firewall refresh, profiles, drift repair and meter preservation passed\n'
