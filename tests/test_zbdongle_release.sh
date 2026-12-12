#!/usr/bin/env bash

# Parse synthetic release metadata only; no serial device or flasher is used.
set -Eeuo pipefail
command -v python3 >/dev/null || {
    printf 'Zigbee release test skipped: requires python3\n'
    exit 77
}
REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
TEST_TMP="$(mktemp -d)"
readonly TEST_TMP
trap 'rm -rf -- "${TEST_TMP}"' EXIT
export ZBDONGLE_ENV_FILE=/nonexistent
# shellcheck source=src/scripts/update_zbdonglee.sh
source "${REPO_ROOT}/src/scripts/update_zbdonglee.sh"
RESET_MODE=full
TARGET=zbdonglee
RECOVERY_INCLUDE_PRERELEASES=0
RUN_DIR="${TEST_TMP}"
# GNU timeout launches a separate process. Provide a real fixture executable.
mkdir -p -- "${TEST_TMP}/bin"
export PATH="${TEST_TMP}/bin:${PATH}" ZB_METADATA="${TEST_TMP}/fixture.json"
cat >"${TEST_TMP}/bin/curl" <<'MOCK'
#!/bin/sh
set -eu
while [ "$1" != -o ]; do shift; done
cp -- "$ZB_METADATA" "$2"
MOCK
chmod 0700 -- "${TEST_TMP}/bin/curl"
for mode in missing null app_only nvm_only both invalid; do
    python3 - "${TEST_TMP}/fixture.json" "${mode}" <<'PY'
import json, pathlib, sys
path, mode = sys.argv[1:]
app = {'name': 'EFR32MG21A020F768IM32_app_clear_0_786432_8192_16384.gbl',
       'browser_download_url': 'https://example.com/app.gbl'}
nvm = {'name': 'EFR32MG21A020F768IM32_nvm3_clear_0_786432_8192_16384_32768.gbl',
       'browser_download_url': 'https://example.com/nvm.gbl'}
if mode == 'null':
    app['digest'] = nvm['digest'] = None
if mode in ('app_only', 'both'):
    app['digest'] = 'sha256:' + 'a' * 64
if mode in ('nvm_only', 'both'):
    nvm['digest'] = 'sha256:' + 'b' * 64
release = {'tag_name': 'test|' if mode == 'invalid' else 'test', 'assets': [app, nvm]}
pathlib.Path(path).write_text(json.dumps(release))
PY
    if [[ ${mode} == invalid ]]; then
        set +e
        (
            set -e
            recovery_assets
        ) >/dev/null 2>&1
        status=$?
        set -e
        [[ ${status} != 0 ]]
        continue
    fi
    recovery_assets >/dev/null
    [[ ${RECOVERY_TAG} == test ]]
    [[ ${APP_URL} == https://example.com/app.gbl && ${NVM3_URL} == https://example.com/nvm.gbl ]]
    [[ ${APP_ASSET} == EFR32MG21A020F768IM32_app_clear_0_786432_8192_16384.gbl ]]
    [[ ${NVM3_ASSET} == EFR32MG21A020F768IM32_nvm3_clear_0_786432_8192_16384_32768.gbl ]]
    if [[ ${mode} == app_only || ${mode} == both ]]; then
        [[ ${APP_SHA} =~ ^a{64}$ ]]
    else
        [[ -z ${APP_SHA} ]]
    fi
    if [[ ${mode} == nvm_only || ${mode} == both ]]; then
        [[ ${NVM3_SHA} =~ ^b{64}$ ]]
    else
        [[ -z ${NVM3_SHA} ]]
    fi
done
# Probe failure must preserve the caller's shell options; flash output must be
# saved successfully even when the firmware operation itself reports success.
fake_flasher() {
    printf '%s\n' 'NoFirmwareError'
    return "${FLASHER_STATUS}"
}
SUDO=()
FLASHER=(fake_flasher)
DEVICE=/dev/synthetic
PROBE_METHODS=ezsp
FLASHER_STATUS=3
set +e
probe failure >/dev/null
probe_status=$?
[[ $- != *e* && ${probe_status} == 3 ]] || exit 1
set -e
flash /tmp/synthetic app-clear 1 >/dev/null
FLASHER_STATUS=0
tee() {
    cat >/dev/null
    return 1
}
# Expected failures are captured deliberately.
# shellcheck disable=SC2310
if probe output-failure >/dev/null; then
    printf 'probe ignored an output-write failure\n' >&2
    exit 1
fi
# shellcheck disable=SC2310
if (flash /tmp/synthetic output-failure) >/dev/null 2>&1; then
    printf 'flash ignored an output-write failure\n' >&2
    exit 1
fi
# A successful flash still fails overall if cleanup cannot restart Zigbee2MQTT.
set +e
(
    set -e
    Z2M_IDS=(fixture)
    Z2M_STOPPED=1
    # cleanup invokes the test double through the EXIT trap.
    # shellcheck disable=SC2329
    docker() { return 1; }
    trap cleanup EXIT
    exit 0
) >"${TEST_TMP}/restart.log" 2>&1
restart_status=$?
set -e
((restart_status != 0))
grep -Fq 'Could not restart Zigbee2MQTT' "${TEST_TMP}/restart.log"
printf 'Zigbee release and helper tests passed\n'

# Synthetic device and commands only. A digest mismatch must abort before
# Docker. On partial stop only the successfully stopped ID may be restarted.
mkdir -p -- "${TEST_TMP}/bin"
cat >"${TEST_TMP}/bin/curl" <<'MOCK'
#!/bin/sh
set -eu
while [ "$1" != -o ]; do shift; done
printf 'fixture' >"$2"
MOCK
cat >"${TEST_TMP}/bin/docker" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" >>"${STOPS_LOG}"
case "$1" in
    ps) printf 'first\nsecond\nthird\n' ;;
    stop) [ "$2" != second ] ;;
    start) exit 0 ;;
    *) exit 99 ;;
esac
MOCK
chmod 0700 -- "${TEST_TMP}/bin/"*
checksum=$(printf 'fixture' | sha256sum)
for digest in "${SHA256_ZBDONGLEE}" "${checksum%% *}"; do
    if env -i HOME="${TEST_TMP}" PATH="${TEST_TMP}/bin:${PATH}" ZBDONGLE_ENV_FILE=/nonexistent \
        DEVICE=/dev/null TARGET=zbdonglee FLASHER_BIN=/usr/bin/false YES=1 STOP_Z2M=1 \
        STOPS_LOG="${TEST_TMP}/stops" MIN_FIRMWARE_BYTES=1 SHA256_ZBDONGLEE="${digest}" \
        "${REPO_ROOT}/src/scripts/update_zbdonglee.sh" >"${TEST_TMP}/flash-test.log" 2>&1; then exit 1; fi
    if [[ ${digest} == "${SHA256_ZBDONGLEE}" ]]; then
        [[ ! -e ${TEST_TMP}/stops ]]
        grep -Fq "SHA256 mismatch" "${TEST_TMP}/flash-test.log"
    fi
done
printf 'ps -q --filter label=com.docker.compose.project=zigbee2mqtt\nstop first\nstop second\nstart first\n' >"${TEST_TMP}/expected-stops"
cmp -- "${TEST_TMP}/expected-stops" "${TEST_TMP}/stops"
