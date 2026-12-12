#!/usr/bin/env bash

# Arch Linux System Maintenance
#
# Updates Arch packages and optionally creates a configuration archive,
# refreshes pacman-mirrors, updates Raspberry Pi EEPROM firmware, vacuums the
# journal and prunes unused Docker data. Destructive pruning is opt-in.

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

usage() {
    cat <<'HELP'
Usage: update_arch.sh [--check-config] [--skip-backup]
Update Arch packages with pacman as root. The sidecar controls optional backup,
EEPROM, journal and Docker maintenance. Docker pruning is opt-in.
  --check-config  Validate settings and configured backup paths before an update.
  --skip-backup   Skip the configuration archive for this run.
Configuration: update_arch.env or SYSTEM_UPDATE_ENV_FILE.
HELP
}

if [[ ${BASH_SOURCE[0]} == "$0" && (${1:-} == --help || ${1:-} == -h) ]]; then
    usage
    exit 0
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly DEFAULT_ENV_FILE="${SCRIPT_DIR}/update_arch.env"

die() {
    printf 'update_arch: %s\n' "$*" >&2
    exit 1
}

log() {
    printf '[%(%Y-%m-%d %H:%M:%S)T] [%s] %s\n' -1 "$1" "$2" >&2
}

load_environment() {
    local env_file="${SYSTEM_UPDATE_ENV_FILE:-${DEFAULT_ENV_FILE}}"
    local env_mode

    [[ -e ${env_file} ]] || return 0
    [[ -f ${env_file} && -r ${env_file} ]] || die "environment file is not readable: ${env_file}"
    env_mode="$(stat -c '%a' "${env_file}")"
    (((8#${env_mode} & 8#022) == 0)) || die "environment file must not be group/world writable: ${env_file}"

    set -a
    # The environment file is trusted administrator-controlled shell syntax.
    # shellcheck disable=SC1090
    source "${env_file}"
    set +a
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

validate_boolean() {
    local name="$1"
    local value="$2"
    [[ ${value} == "0" || ${value} == "1" ]] || die "${name} must be 0 or 1"
}

read_backup_paths() {
    local path optional
    local -n selected=$1
    [[ -f ${BACKUP_PATHS_FILE} && -r ${BACKUP_PATHS_FILE} ]] ||
        die "backup paths file is not readable: ${BACKUP_PATHS_FILE}"

    while IFS= read -r path || [[ -n ${path} ]]; do
        path="${path%$'\r'}"
        case "${path}" in
            '' | \#*) continue ;;
            *) ;;
        esac
        optional=false
        if [[ ${path} == \?* ]]; then
            optional=true
            path="${path:1}"
        fi
        [[ ${path} == /* ]] || die "backup paths must be absolute: ${path}"
        if [[ ! -e ${path} && ! -L ${path} ]]; then
            [[ ${optional} == true ]] || die "required backup path is missing: ${path}"
            log INFO "Optional backup path is absent: ${path}"
            continue
        fi
        selected+=("${path}")
    done <"${BACKUP_PATHS_FILE}"
    ((${#selected[@]} > 0)) || die "no existing backup paths were selected"
}

create_backup() (
    # Keep cleanup local to this backup, including failures before package updates.
    local timestamp partial backup_file
    local -a paths=()
    [[ ${BACKUP_ENABLED} == 1 ]] || return 0
    require_command tar
    read_backup_paths paths

    mkdir -p -- "${BACKUP_DIR}" || die "cannot create backup directory"
    timestamp="$(date -u +%Y%m%dT%H%M%SZ)" || return
    partial="$(mktemp -- "${BACKUP_DIR}/arch-config-${timestamp}.XXXXXX.part")" || return
    trap 'rm -f -- "${partial}"' EXIT
    backup_file="${partial%.part}.tar.gz"
    log INFO "Creating configuration backup: ${backup_file}"
    # Every selected path must be readable in full. An incomplete archive never
    # receives the final name and cannot authorize a package upgrade.
    TAR_OPTIONS="" GZIP="" tar --create --gzip --file "${partial}" -- "${paths[@]}" ||
        die "configuration backup failed; package updates were not started"
    chmod 0600 -- "${partial}" || return
    mv -nT -- "${partial}" "${backup_file}" || return
    [[ ! -e ${partial} ]] || die "backup destination already exists: ${backup_file}"
    log INFO "Configuration backup completed (${#paths[@]} selected paths)."
)

refresh_mirrors() {
    [[ -n ${MIRROR_COUNTRIES} ]] || return 0
    require_command pacman-mirrors
    log INFO "Refreshing mirrors for: ${MIRROR_COUNTRIES}"
    pacman-mirrors --country "${MIRROR_COUNTRIES}"
}

update_packages() {
    local orphans=()

    log INFO "Upgrading installed packages"
    pacman -Syu --noconfirm

    local orphan_list status=0 diagnostics
    diagnostics=$(mktemp) || return
    orphan_list=$(pacman -Qtdq 2>"${diagnostics}") || status=$?
    if ((status != 0)) && [[ ${status} != 1 || -n ${orphan_list} || -s ${diagnostics} ]]; then
        cat -- "${diagnostics}" >&2
        rm -f -- "${diagnostics}"
        printf 'Cannot determine orphaned packages\n' >&2
        return 1
    fi
    rm -f -- "${diagnostics}"
    if [[ -n ${orphan_list} ]]; then mapfile -t orphans <<<"${orphan_list}"; fi
    if ((${#orphans[@]} > 0)); then
        log INFO "Removing ${#orphans[@]} orphaned package(s)"
        pacman -Rns --noconfirm "${orphans[@]}"
    fi

    if command -v paccache >/dev/null 2>&1; then
        log INFO "Keeping the two newest package versions in cache"
        paccache -rk2
        paccache -ruk0
    fi
}

update_raspberry_pi_eeprom() {
    [[ ${UPDATE_RPI_EEPROM} == "1" ]] || return 0
    if ! command -v rpi-eeprom-update >/dev/null 2>&1; then
        log WARN "rpi-eeprom-update is unavailable; skipping EEPROM update"
        return 0
    fi
    log INFO "Applying available Raspberry Pi EEPROM updates"
    rpi-eeprom-update -d -a
}

vacuum_journal() {
    [[ -n ${JOURNAL_RETENTION} ]] || return 0
    log INFO "Vacuuming journal entries older than ${JOURNAL_RETENTION}"
    journalctl --vacuum-time="${JOURNAL_RETENTION}"
}

prune_docker() {
    [[ ${DOCKER_PRUNE} == "1" ]] || return 0
    require_command docker

    log WARN "Pruning unused Docker containers, networks, images and build cache"
    docker system prune --all --force
    if [[ ${DOCKER_PRUNE_VOLUMES} == "1" ]]; then
        log WARN "Pruning unused Docker volumes"
        docker volume prune --force
    fi
}

load_environment

readonly BACKUP_ENABLED="${SYSTEM_UPDATE_BACKUP_ENABLED:-0}"
readonly BACKUP_DIR="${SYSTEM_UPDATE_BACKUP_DIR:-/var/backups/system-maintenance}"
readonly BACKUP_PATHS_FILE="${SYSTEM_UPDATE_BACKUP_PATHS_FILE:-${SCRIPT_DIR}/update_arch.paths}"
readonly MIRROR_COUNTRIES="${SYSTEM_UPDATE_MIRROR_COUNTRIES:-}"
readonly UPDATE_RPI_EEPROM="${SYSTEM_UPDATE_RPI_EEPROM:-0}"
readonly JOURNAL_RETENTION="${SYSTEM_UPDATE_JOURNAL_RETENTION:-}"
readonly DOCKER_PRUNE="${SYSTEM_UPDATE_DOCKER_PRUNE:-0}"
readonly DOCKER_PRUNE_VOLUMES="${SYSTEM_UPDATE_DOCKER_PRUNE_VOLUMES:-0}"
readonly LOCK_FILE="${SYSTEM_UPDATE_LOCK_FILE:-/run/lock/update_arch.lock}"

for boolean_name in BACKUP_ENABLED UPDATE_RPI_EEPROM DOCKER_PRUNE DOCKER_PRUNE_VOLUMES; do
    validate_boolean "${boolean_name}" "${!boolean_name}"
done
[[ ${BACKUP_DIR} == /* && ${BACKUP_PATHS_FILE} == /* && ${LOCK_FILE} == /* ]] ||
    die "backup directory, paths file and lock file must be absolute paths"
[[ ${DOCKER_PRUNE} == "1" || ${DOCKER_PRUNE_VOLUMES} == "0" ]] ||
    die "volume pruning requires SYSTEM_UPDATE_DOCKER_PRUNE=1"

check_config=false
skip_backup=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --check-config) check_config=true ;;
        --skip-backup) skip_backup=true ;;
        --help | -h)
            usage
            exit 0
            ;;
        *) die "unknown argument: $1" ;;
    esac
    shift
done

if [[ ${check_config} == "true" ]]; then
    if [[ ${BACKUP_ENABLED} == 1 ]]; then
        checked_paths=()
        read_backup_paths checked_paths
    fi
    printf 'update_arch configuration is valid\n'
    exit 0
fi

((EUID == 0)) || die "run this script as root"
require_command flock
require_command pacman

exec 9>"${LOCK_FILE}"
flock -n 9 || die "another Arch maintenance process is already running"

df -h /
if [[ ${skip_backup} == "false" ]]; then
    create_backup
fi
refresh_mirrors
update_packages
update_raspberry_pi_eeprom
vacuum_journal
prune_docker
df -h /
log INFO "Arch system maintenance completed"
