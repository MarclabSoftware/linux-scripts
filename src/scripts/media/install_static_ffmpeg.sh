#!/usr/bin/env bash

# Verified Static FFmpeg Installer
#
# Downloads a current BtbN GPL static build, verifies it against the release
# checksum manifest, and installs ffmpeg/ffprobe plus optional ffplay. x86_64
# and aarch64 Linux are detected automatically; other architectures fail closed.

set -Eeuo pipefail
shopt -s inherit_errexit
IFS=$'\n\t'
umask 077

if [[ ${BASH_SOURCE[0]} == "$0" && (${1:-} == --help || ${1:-} == -h) ]]; then
    cat <<'HELP'
Usage: install_static_ffmpeg.sh [--check-config]
Install checksum-verified static FFmpeg binaries as root (default /usr/local/bin).
Use --check-config to check the target and URLs before downloading or installing.
Configuration: install_static_ffmpeg.env or FFMPEG_INSTALL_ENV_FILE.
HELP
    exit 0
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly DEFAULT_ENV_FILE="${SCRIPT_DIR}/install_static_ffmpeg.env"
readonly RELEASE_BASE_URL="https://github.com/BtbN/FFmpeg-Builds/releases/download/latest"

die() {
    printf 'install_static_ffmpeg: %s\n' "$*" >&2
    exit 1
}

log() {
    printf '[%(%Y-%m-%d %H:%M:%S)T] [%s] %s\n' -1 "$1" "$2" >&2
}

load_environment() {
    local env_file="${FFMPEG_INSTALL_ENV_FILE:-${DEFAULT_ENV_FILE}}"
    local env_mode

    [[ -e ${env_file} ]] || return 0
    [[ -f ${env_file} && -r ${env_file} ]] ||
        die "environment file is not readable: ${env_file}"
    env_mode="$(stat -c '%a' "${env_file}")"
    (((8#${env_mode} & 8#022) == 0)) ||
        die "environment file must not be group/world writable: ${env_file}"

    set -a
    # The environment file is trusted administrator-controlled shell syntax.
    # shellcheck disable=SC1090
    source "${env_file}"
    set +a
}

require_command() {
    command -v "$1" >/dev/null 2>&1 ||
        die "required command not found: $1"
}

detect_target() {
    local architecture
    architecture="$(uname -m)"
    case "${architecture}" in
        x86_64 | amd64) printf 'linux64\n' ;;
        aarch64 | arm64) printf 'linuxarm64\n' ;;
        *) die "BtbN does not publish a supported static build for architecture: ${architecture}" ;;
    esac
}

load_environment

INSTALL_DIR="${FFMPEG_INSTALL_DIR:-/usr/local/bin}"
INSTALL_FFPLAY="${FFMPEG_INSTALL_FFPLAY:-1}"
TARGET="${FFMPEG_BUILD_TARGET:-$(detect_target)}"
default_archive_name="ffmpeg-master-latest-${TARGET}-gpl.tar.xz"
DOWNLOAD_URL="${FFMPEG_STATIC_URL:-${RELEASE_BASE_URL}/${default_archive_name}}"
ARCHIVE_NAME="${DOWNLOAD_URL##*/}"
CHECKSUMS_URL="${FFMPEG_CHECKSUMS_URL:-${RELEASE_BASE_URL}/checksums.sha256}"

validate_config() {
    [[ ${INSTALL_DIR} == /* && ${INSTALL_DIR} != "/" ]] ||
        die "FFMPEG_INSTALL_DIR must be an absolute directory other than /"
    [[ ${TARGET} == "linux64" || ${TARGET} == "linuxarm64" ]] ||
        die "FFMPEG_BUILD_TARGET must be linux64 or linuxarm64"
    [[ ${DOWNLOAD_URL} =~ ^https:// ]] || die "FFMPEG_STATIC_URL must use HTTPS"
    [[ ${CHECKSUMS_URL} =~ ^https:// ]] || die "FFMPEG_CHECKSUMS_URL must use HTTPS"
    [[ ${ARCHIVE_NAME} =~ ^[A-Za-z0-9._-]+\.tar\.xz$ ]] ||
        die "FFMPEG_STATIC_URL must end with a safe .tar.xz filename"
    [[ ${INSTALL_FFPLAY} == "0" || ${INSTALL_FFPLAY} == "1" ]] ||
        die "FFMPEG_INSTALL_FFPLAY must be 0 or 1"
}

case "${1:-}" in
    --check-config)
        (($# == 1)) || die "--check-config accepts no additional arguments"
        validate_config
        printf 'install_static_ffmpeg configuration is valid\n'
        exit 0
        ;;
    "")
        (($# == 0)) || die "unexpected arguments"
        ;;
    *) die "unknown argument: $1" ;;
esac

validate_config
((EUID == 0)) || die "run this installer as root"
for command_name in awk curl dirname find flock install ln mv mktemp sha256sum tar timeout uname; do
    require_command "${command_name}"
done

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/install_static_ffmpeg.XXXXXX")"
readonly work_dir
trap 'rm -rf -- "${work_dir}"' EXIT
archive_path="${work_dir}/${ARCHIVE_NAME}"
checksums_path="${work_dir}/checksums.sha256"

log INFO "Downloading ${ARCHIVE_NAME}"
timeout 360 curl -q -fL --globoff --proto '=https' --proto-redir '=https' --max-time 300 --retry 3 --connect-timeout 20 -o "${archive_path}" "${DOWNLOAD_URL}"
timeout 360 curl -q -fL --globoff --proto '=https' --proto-redir '=https' --max-time 300 --retry 3 --connect-timeout 20 -o "${checksums_path}" "${CHECKSUMS_URL}"

expected_checksum="$(
    awk -v archive="${ARCHIVE_NAME}" '
        {
            name = $2
            sub(/^\*/, "", name)
            if (name == archive) {
                print $1
                exit
            }
        }
    ' "${checksums_path}"
)"
[[ ${expected_checksum} =~ ^[[:xdigit:]]{64}$ ]] ||
    die "checksum manifest does not contain ${ARCHIVE_NAME}"
printf '%s  %s\n' "${expected_checksum}" "${archive_path}" | sha256sum -c -

tar --no-same-owner -xJf "${archive_path}" -C "${work_dir}"
ffmpeg_path="$(find "${work_dir}" -type f -path '*/bin/ffmpeg' -print -quit)"
[[ -n ${ffmpeg_path} ]] || die "ffmpeg binary not found in archive"
binary_dir="$(dirname -- "${ffmpeg_path}")"
[[ -x "${binary_dir}/ffprobe" ]] || die "ffprobe binary not found in archive"
"${binary_dir}/ffmpeg" -version >/dev/null
"${binary_dir}/ffprobe" -version >/dev/null

[[ -d ${INSTALL_DIR} ]] || install -d -m 0755 -- "${INSTALL_DIR}"
exec 9<"${INSTALL_DIR}"
flock -n 9 || die "another FFmpeg installation is in progress"
binaries=(ffmpeg ffprobe)
if [[ ${INSTALL_FFPLAY} == 1 ]]; then
    [[ -x ${binary_dir}/ffplay ]] || die "ffplay requested but not present"
    "${binary_dir}/ffplay" -version >/dev/null
    binaries+=(ffplay)
fi
stage=$(mktemp -d -- "${INSTALL_DIR}/.ffmpeg.XXXXXXXX")
published=()
finish_install() {
    local rc=$? name rollback_failed=false
    if ((rc != 0)); then
        for name in "${published[@]}"; do
            # The rename is atomic. If the staged binary still exists the
            # backup is a hard link to the original, which needs no restore.
            [[ ! -e ${stage}/${name} ]] || continue
            if [[ -e ${stage}/${name}.old || -L ${stage}/${name}.old ]]; then
                mv -fT -- "${stage}/${name}.old" "${INSTALL_DIR}/${name}" || rollback_failed=true
            else
                rm -f -- "${INSTALL_DIR}/${name}" || rollback_failed=true
            fi
        done
    fi
    rm -rf -- "${work_dir}"
    [[ ${rollback_failed} == false ]] || die "Rollback failed. Inspect ${stage}"
    rm -rf -- "${stage}"
    exit "${rc}"
}
trap finish_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for name in "${binaries[@]}"; do
    install -m 0755 -- "${binary_dir}/${name}" "${stage}/${name}"
    if [[ -e ${INSTALL_DIR}/${name} || -L ${INSTALL_DIR}/${name} ]]; then
        [[ ! -d ${INSTALL_DIR}/${name} ]] || die "Unexpected directory in install path"
        ln -P -- "${INSTALL_DIR}/${name}" "${stage}/${name}.old"
    fi
done
for name in "${binaries[@]}"; do
    published+=("${name}")
    mv -fT -- "${stage}/${name}" "${INSTALL_DIR}/${name}"
done

log INFO "Installed verified FFmpeg binaries in ${INSTALL_DIR}"
