#!/usr/bin/env bash

# Exercise the managed shell files without touching real user homes.

set -euo pipefail

# shellcheck source=tests/init_fixture.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/init_fixture.sh"

# shellcheck source=src/init/scripts/utils.sh
. "${REPO_ROOT}/src/init/scripts/utils.sh"
# shellcheck source=src/init/scripts/shell_environment.sh
. "${REPO_ROOT}/src/init/scripts/shell_environment.sh"

# Ownership is not material in this temporary-directory test.
chown() {
    return 0
}

test_home="${TEST_TMP}/home"
current_user="$(id -un)"
mkdir -p -- "${test_home}"
printf '# Existing distribution bashrc\n' >"${test_home}/.bashrc"

configureShellHome "${test_home}" "${current_user}"
configureShellHome "${test_home}" "${current_user}"

grep -Fx '# Existing distribution bashrc' "${test_home}/.bashrc" >/dev/null
# Inspect literal HOME references as installed, independent of the test user.
# shellcheck disable=SC2016
include_count="$(grep -cFx \
    '. "${HOME}/.config/linux-scripts/bashrc"' "${test_home}/.bashrc")"
[[ ${include_count} == 1 ]]
# shellcheck disable=SC2016
grep -Fx '[[ -r "${HOME}/.profile" ]] && . "${HOME}/.profile"' \
    "${test_home}/.bash_profile" >/dev/null
# shellcheck disable=SC2016
grep -Fx '[ ! -r "${HOME}/.local/bin/env" ] || . "${HOME}/.local/bin/env"' \
    "${test_home}/.profile" >/dev/null
grep -Fx 'set completion-ignore-case on' "${test_home}/.inputrc" >/dev/null
grep -Fx "alias ls='ls --color=auto'" \
    "${test_home}/.config/linux-scripts/bashrc" >/dev/null
bash -n "${test_home}/.bash_profile" \
    "${test_home}/.config/linux-scripts/bashrc"
dash -n "${test_home}/.profile"

printf 'custom\n' >"${test_home}/.profile"
chmod 0600 "${test_home}/.bashrc"
configureShellHome "${test_home}" "${current_user}"
grep -Fx custom "${test_home}/.profile" >/dev/null
mode="$(stat -c %a "${test_home}/.bashrc")"
[[ ${mode} == 600 ]]

printf 'init shell-environment tests passed\n'
