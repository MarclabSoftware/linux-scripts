#!/usr/bin/env bash

# Provisioning module: TAR backup restore.
#
# Restores a trusted archive into an explicit destination during phase two.
# Member names are checked before extraction to reject absolute paths and
# parent-directory traversal. Archives remain administrator-controlled input;
# only a full-system restore may preserve links or special files.
#
# Configuration and helpers are injected by init.sh.

validateBackupRestoreConfiguration() {
    local variable value

    for variable in CONFIG_BACKUP_FILE_PATH CONFIG_BACKUP_RESTORE_DESTINATION; do
        [[ -v ${variable} ]] || {
            printf 'Missing %s configuration\n' "${variable}" >&2
            return 1
        }
        value="${!variable}"
        [[ ${value} == /* && ${value} != *[$'\r\n']* ]] || {
            printf '%s must be a single-line absolute path\n' \
                "${variable}" >&2
            return 1
        }
    done
}

validateBackupArchive() {
    local archive="$1"
    local listing member component
    local validation_error=""
    local -a components=()

    [[ -f ${archive} && -r ${archive} ]] || {
        printf 'Backup archive is not a readable regular file: %s\n' \
            "${archive}" >&2
        return 1
    }

    listing="$(mktemp)" || return
    if ! TAR_OPTIONS="" tar --list --quoting-style=escape --file "${archive}" \
        >"${listing}"; then
        rm -f -- "${listing}"
        printf 'Backup archive is invalid: %s\n' "${archive}" >&2
        return 1
    fi

    while IFS= read -r member; do
        if [[ ${member} == /* ]]; then
            validation_error="absolute path: ${member}"
            break
        fi
        member="${member#./}"
        IFS=/ read -r -a components <<<"${member}"
        for component in "${components[@]}"; do
            if [[ ${component} == .. ]]; then
                validation_error="parent-directory traversal: ${member}"
                break 2
            fi
        done
    done <"${listing}"
    rm -f -- "${listing}"

    [[ -z ${validation_error} ]] || {
        printf 'Backup archive contains %s\n' "${validation_error}" >&2
        return 1
    }
}

# Confined restores publish a verified tree in one rename onto an empty
# destination. Never traverse the old directory or links provided by the TAR.
restoreConfinedBackup() (
    local archive=$1 destination=$2 resolved stage first
    resolved=$(realpath -e -- "${destination}") || return
    [[ ${resolved} != / && ${resolved} == "${destination%/}" ]] || return 1
    first=$(find "${resolved}" -mindepth 1 -maxdepth 1 -print -quit) || return
    [[ -z ${first} ]] || {
        printf 'Confined restore requires an empty destination\n' >&2
        return 1
    }
    stage=$(mktemp -d -- "${resolved%/*}/.restore.XXXXXXXX") || return
    trap 'rm -rf -- "${stage}"' EXIT
    TAR_OPTIONS="" tar --list --verbose --quoting-style=escape --file "${archive}" >"${stage}/listing" || return
    awk 'substr($0,1,1) !~ /^[-d]$/ {bad=1} END {exit (bad || !NR)}' "${stage}/listing" || {
        printf 'Confined restore only accepts files and directories\n' >&2
        return 1
    }
    mkdir -- "${stage}/tree" || return
    TAR_OPTIONS="" tar --extract --file "${archive}" --directory "${stage}/tree" \
        --numeric-owner --same-owner --same-permissions || return
    chown --reference="${resolved}" -- "${stage}/tree" || return
    chmod --reference="${resolved}" -- "${stage}/tree" || return
    mv -T -- "${stage}/tree" "${resolved}" || return
)

restoreBackup() {
    local archive destination

    validateBackupRestoreConfiguration || return
    checkCommand tar || return
    # shellcheck disable=SC2154
    archive="${CONFIG_BACKUP_FILE_PATH}"
    # shellcheck disable=SC2154
    destination="${CONFIG_BACKUP_RESTORE_DESTINATION}"

    [[ -d ${destination} && ! -L ${destination} ]] || {
        printf 'Backup destination is not a real directory: %s\n' \
            "${destination}" >&2
        return 1
    }
    validateBackupArchive "${archive}" || return

    printf '\nRestoring %s into %s\n' "${archive}" "${destination}"
    if [[ ${destination} != / ]]; then
        restoreConfinedBackup "${archive}" "${destination}" || return
    else
        TAR_OPTIONS="" tar --extract \
            --file "${archive}" \
            --directory "${destination}" \
            --numeric-owner \
            --same-owner \
            --same-permissions \
            --keep-directory-symlink || return
    fi
    printf 'Backup restored\n'
}
