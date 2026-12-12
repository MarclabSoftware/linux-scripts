#!/usr/bin/env bash

# Unit checks for provisioning helpers that do not touch the host.

set -euo pipefail

# shellcheck source=tests/init_fixture.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/init_fixture.sh"

# shellcheck source=src/init/scripts/utils.sh
. "${REPO_ROOT}/src/init/scripts/utils.sh"

# These variables are consumed indirectly by checkConfig.
# shellcheck disable=SC2034
sample_value="value"
# shellcheck disable=SC2034
empty_value=""
checkConfig sample_value
expect_failure checkConfig empty_value
expect_failure checkConfig missing_value
expect_failure checkConfig 'invalid-name'

checkCommand bash
expect_failure checkCommand command-that-cannot-exist

expect_failure isNormalUser root
if id nobody >/dev/null 2>&1; then
    isNormalUser nobody
fi

fake_bin="${TEST_TMP}/bin"
service_log="${TEST_TMP}/systemctl.log"
mkdir -p -- "${fake_bin}"
systemctl_file="${fake_bin}/systemctl"
{
    printf '%s\n' '#!/usr/bin/env bash'
    printf 'printf "%%s\\n" "$*" >>"%s"\n' "${service_log}"
} >"${systemctl_file}"
chmod 0755 -- "${systemctl_file}"

PATH="${fake_bin}:${PATH}" enableService example.service false >/dev/null
PATH="${fake_bin}:${PATH}" enableService example.service true >/dev/null
grep -Fx 'enable example.service' "${service_log}" >/dev/null
grep -Fx 'enable --now example.service' "${service_log}" >/dev/null
expect_failure enableService example.service invalid

# Failures must propagate even when the caller uses the helper in an if/! test.
printf '%s\n' '#!/bin/sh' 'exit 42' >"${systemctl_file}"
PATH="${fake_bin}:${PATH}" expect_failure enableService example.service true
PATH="${fake_bin}:${PATH}" expect_failure enableService example.service false
printf '%s\n' '#!/bin/sh' 'exit 42' >"${fake_bin}/mktemp"
chmod 0755 -- "${fake_bin}/mktemp"
PATH="${fake_bin}:${PATH}" expect_failure installConfigFile "${TEST_TMP}/config" <<<content
[[ ! -e "${TEST_TMP}/config" ]]

printf 'init utility tests passed\n'

# Only project-owned legacy entries are eligible for removal.
printf 'vm.swappiness=42\n' >"${TEST_TMP}/local.conf"
expect_failure isManagedLegacyFile "${TEST_TMP}/local.conf"
printf '# Managed by linux-scripts\n' >"${TEST_TMP}/managed.conf"
isManagedLegacyFile "${TEST_TMP}/managed.conf"
ln -s "${TEST_TMP}/managed.conf" "${TEST_TMP}/link.conf"
expect_failure isManagedLegacyFile "${TEST_TMP}/link.conf"
