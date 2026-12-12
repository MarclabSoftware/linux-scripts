#!/usr/bin/env bash

# Every public entry point must describe its CLI without running its operation.
set -euo pipefail
REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf -- "${TEST_TMP}"' EXIT
mkdir -p -- "${TEST_TMP}/scripts/media"
# Use only public programs. A synthetic sidecar exits immediately if help
# accidentally loads it; a clean environment excludes host-specific overrides.
mkdir -p -- "${TEST_TMP}/home"
for source_dir in "${REPO_ROOT}/src/scripts" "${REPO_ROOT}/src/scripts/media"; do
    dest="${TEST_TMP}/scripts${source_dir#"${REPO_ROOT}/src/scripts"}"
    cp -- "${source_dir}"/*.sh "${source_dir}"/*.py "${dest}/"
    for example in "${source_dir}"/*.env.example; do
        name="${example##*/}"
        printf 'exit 97\n' >"${dest}/${name%.example}"
        chmod 0600 -- "${dest}/${name%.example}"
    done
done
for script in "${TEST_TMP}/scripts/"{,media/}*.{sh,py}; do
    if [[ ${script} == *.py ]]; then
        command=(python3 -I "${script}")
    elif [[ -x ${script} ]]; then
        command=("${script}")
    else
        continue # Sourced Bash libraries have no CLI.
    fi
    grep -Fq -- "${script##*/}" "${REPO_ROOT}/src/scripts/README.md" || {
        printf 'Undocumented command %s\n' "${script##*/}" >&2
        exit 1
    }
    for option in -h --help; do
        if ! env -i HOME="${TEST_TMP}/home" PATH="${PATH}" "${command[@]}" "${option}" >"${TEST_TMP}/help" 2>"${TEST_TMP}/error" ||
            ! grep -qi 'usage:' "${TEST_TMP}/help" || [[ -s ${TEST_TMP}/error ]]; then
            printf '%s %s failed the configuration-free help check\n' "${script##*/}" "${option}" >&2
            exit 1
        fi
    done
done
printf 'Configuration-free shell and Python help tests passed\n'
