#!/usr/bin/env bash

# USB Device Scanner
#
# Lists device nodes and stable serial identifiers for attached USB devices.
# Device metadata is queried concurrently because udevadm calls are independent.

set -euo pipefail

if [[ ${BASH_SOURCE[0]} == "$0" && (${1:-} == --help || ${1:-} == -h) ]]; then
    cat <<'HELP'
Usage: ./devices.sh
List attached USB device nodes and their stable serial identifiers.
Reads sysfs and udev metadata; no root privileges or configuration are required.
Dependencies: udevadm, find, xargs and GNU coreutils.
HELP
    exit 0
fi

if [[ ${BASH_SOURCE[0]} == "$0" ]] && (($# != 0)); then
    printf '%s\n' 'Unexpected arguments; see --help' >&2
    exit 2
fi

# Function to process each device
process_device() {
    local sysdevpath="$1"
    local syspath="${sysdevpath%/dev}"
    local devname='' serial='' properties property
    properties=$(udevadm info -q property -p "${syspath}") || return
    while IFS= read -r property; do
        case "${property}" in
            DEVNAME=*) devname=${property#*=} ;;
            ID_SERIAL=*) serial=${property#*=} ;;
            *) ;;
        esac
    done <<<"${properties}"
    [[ ${devname} == /dev/* && ${devname} != /dev/bus/* && -n ${serial} ]] || return 0
    printf '%s - %s\n' "${devname}" "${serial}"
}

export -f process_device

shopt -s nullglob
buses=(/sys/bus/usb/devices/usb*/)
((${#buses[@]})) || exit 0
parallel_jobs=$(nproc)
find "${buses[@]}" -name dev -print0 |
    xargs -0 -r -I {} -P "${parallel_jobs}" bash -c 'process_device "$@"' _ {}
