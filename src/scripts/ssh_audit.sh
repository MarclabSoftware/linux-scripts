#!/usr/bin/env bash

# SSH Security Audit
#
# Keeps a shallow ssh-audit checkout in the user cache and audits either the
# arguments supplied by the caller or the local SSH daemon. When run inside an
# SSH session, the local daemon port is inferred from SSH_CONNECTION.

set -Eeuo pipefail

if [[ ${BASH_SOURCE[0]} == "$0" && (${1:-} == --help || ${1:-} == -h) ]]; then
    cat <<'HELP'
Usage: ./ssh_audit.sh [SSH-AUDIT OPTIONS ...]
Without arguments, audit localhost using SSH_AUDIT_PORT, the SSH session port,
or port 22. Runs as a normal user; requires Git and Python 3.
Each audit updates the upstream checkout in SSH_AUDIT_TOOL_DIR (default: user
cache). This wrapper help performs no download. Other options go to ssh-audit.
HELP
    exit 0
fi
umask 077

readonly GIT_URL="https://github.com/jtesta/ssh-audit.git"
readonly TOOL_DIR="${SSH_AUDIT_TOOL_DIR:-${XDG_CACHE_HOME:-${HOME}/.cache}/ssh-audit}"

audit_stderr=
trap 'error_handler $? $LINENO "$BASH_COMMAND"' ERR
trap 'rm -f -- "${audit_stderr}"' EXIT

# The ERR trap invokes this function indirectly.
error_handler() {
    local exit_code=$1
    local line_number=$2
    local last_command=$3

    printf "Error at line %d\nCommand: %s\nExit code: %d\n" \
        "${line_number}" "${last_command}" "${exit_code}" >&2
    exit "${exit_code}"
}

log() {
    printf '[%(%Y-%m-%d %H:%M:%S)T] [%s] %s\n' -1 "$1" "$2" >&2
}

[[ ${EUID} -eq 0 ]] && {
    log "ERROR" "Do not run as root"
    exit 1
}

check_dependencies() {
    local -a missing_deps=()
    for cmd in git python3; do
        command -v "${cmd}" >/dev/null 2>&1 || missing_deps+=("${cmd}")
    done

    if ((${#missing_deps[@]} > 0)); then
        log "ERROR" "Missing dependencies: ${missing_deps[*]}"
        exit 1
    fi
}

update_repository() {
    local origin revision
    if [[ -d "${TOOL_DIR}/.git" ]]; then
        origin=$(git -C "${TOOL_DIR}" remote get-url origin) || exit 1
        [[ ${origin} == "${GIT_URL}" ]] || {
            log "ERROR" "Unexpected ssh-audit cache origin"
            exit 1
        }
        git -C "${TOOL_DIR}" pull --ff-only --depth 1 --no-tags origin ||
            {
                log "ERROR" "Failed to update repository"
                exit 1
            }
    elif [[ -e ${TOOL_DIR} ]]; then
        log "ERROR" "Tool path exists but is not a Git checkout: ${TOOL_DIR}"
        exit 1
    else
        mkdir -p -- "$(dirname -- "${TOOL_DIR}")"
        git clone --depth 1 --no-tags "${GIT_URL}" "${TOOL_DIR}" ||
            {
                log "ERROR" "Failed to clone repository"
                exit 1
            }
    fi
    revision=$(git -C "${TOOL_DIR}" rev-parse --verify HEAD) || exit 1
    log "INFO" "Using ssh-audit revision ${revision}"
}

main() {
    log "INFO" "Starting SSH security audit"

    [[ ${TOOL_DIR} == /* ]] || {
        log "ERROR" "SSH_AUDIT_TOOL_DIR must be an absolute path"
        exit 1
    }

    check_dependencies

    update_repository

    [[ -f "${TOOL_DIR}/ssh-audit.py" ]] || {
        log "ERROR" "ssh-audit.py not found"
        exit 1
    }

    local -a audit_params=()
    if [[ $# -eq 0 ]]; then
        # Prefer an explicit port, then the current SSH session's server port.
        # SSH_CONNECTION contains: client address, client port, server address,
        # and server port. Fall back to the standard SSH port outside a session.
        local -a connection_fields=()
        local audit_port
        read -r -a connection_fields <<<"${SSH_CONNECTION-}"
        audit_port="${SSH_AUDIT_PORT:-${connection_fields[3]:-22}}"

        if [[ ! ${audit_port} =~ ^[0-9]{1,5}$ ]] ||
            ((10#${audit_port} < 1 || 10#${audit_port} > 65535)); then
            log "ERROR" "Invalid SSH_AUDIT_PORT: ${audit_port}"
            exit 1
        fi

        audit_params=(-4 -p "${audit_port}" localhost)
        log "INFO" "Using default target: localhost:${audit_port}"
    else
        audit_params=("$@")
        log "INFO" "Using custom parameters: ${audit_params[*]}"
    fi

    log "INFO" "Running ssh-audit..."
    audit_stderr="$(mktemp "${TMPDIR:-/tmp}/ssh_audit.XXXXXX")"
    local audit_status=0
    "${TOOL_DIR}/ssh-audit.py" "${audit_params[@]}" 2>"${audit_stderr}" ||
        audit_status=$?
    cat -- "${audit_stderr}" >&2

    case ${audit_status} in
        0)
            log "INFO" "Audit completed successfully"
            ;;
        2 | 3)
            # ssh-audit uses 2 and 3 for completed audits containing warning
            # or failure findings. argparse also uses 2, but emits usage text.
            if ((audit_status == 2)) && grep -q '^usage:' "${audit_stderr}"; then
                log "ERROR" "ssh-audit rejected its arguments"
                exit "${audit_status}"
            fi
            log "WARN" "Audit completed with security findings (exit ${audit_status})"
            ;;
        *)
            log "ERROR" "ssh-audit execution failed (exit ${audit_status})"
            exit "${audit_status}"
            ;;
    esac
}

main "$@"
