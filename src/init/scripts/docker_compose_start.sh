#!/usr/bin/env bash

# Provisioning module: Docker Compose startup.
#
# Validates one Compose file and starts its project in detached mode during
# phase two. Compose resolves relative paths from the first specified file, so
# no working-directory mutation or project-directory override is required.
#
# Configuration and helpers are injected by init.sh.

validateDockerComposeConfiguration() {
    local compose_file="${CONFIG_DOCKER_COMPOSE_FILE_PATH:-}"

    [[ ${compose_file} == /* &&
        ${compose_file} != *[$'\r\n']* ]] || {
        printf 'CONFIG_DOCKER_COMPOSE_FILE_PATH must be a single-line absolute path\n' >&2
        return 1
    }
}

startDockerCompose() {
    local compose_file
    local -a compose_command client=(docker)

    validateDockerComposeConfiguration || return
    checkCommand docker || return
    compose_file="${CONFIG_DOCKER_COMPOSE_FILE_PATH}"
    [[ -f ${compose_file} && -r ${compose_file} ]] || {
        printf 'Compose file is not a readable regular file: %s\n' \
            "${compose_file}" >&2
        return 1
    }

    # Use the same Docker client identity as dockerLogin for private pulls.
    if [[ ${CONFIG_INIT_DOCKER_LOGIN:-false} == true ]]; then
        client=(sudo -H -u "${CONFIG_USER:?}" -- docker)
    fi
    "${client[@]}" compose version >/dev/null || {
        printf 'Docker Compose plugin is not available\n' >&2
        return 1
    }
    compose_command=("${client[@]}" compose --file "${compose_file}")
    "${compose_command[@]}" config --quiet || {
        printf 'Docker Compose configuration is invalid: %s\n' \
            "${compose_file}" >&2
        return 1
    }
    "${client[@]}" info --format '{{.ServerVersion}}' >/dev/null || {
        printf 'Docker daemon is not available\n' >&2
        return 1
    }

    printf '\nStarting Docker Compose project from %s\n' "${compose_file}"
    "${compose_command[@]}" up --detach || return
    printf 'Docker Compose project started\n'
}
