#!/usr/bin/env bash

# Converted Source File Archiver
#
# Moves legacy video sources to a separate archive only when a same-name MP4
# exists beside the source. Directory structure is preserved, existing archive
# files are never overwritten, and the archive must be outside the scan tree.

set -Eeuo pipefail
shopt -s inherit_errexit
IFS=$'\n\t'
umask 077

usage() {
    cat <<'HELP'
Usage: archive_source_files.sh [--dry-run] SCAN_DIR ARCHIVE_DIR
       archive_source_files.sh --check-config
Preview eligible names with --dry-run. A real run validates the sibling MP4,
verifies the archived copy, then removes the source. ARCHIVE_DIR must be outside
SCAN_DIR. Configuration: media_tools.env or MEDIA_ENV_FILE.
HELP
}

if [[ ${BASH_SOURCE[0]} == "$0" && (${1:-} == --help || ${1:-} == -h) ]]; then
    usage
    exit 0
fi

MEDIA_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly MEDIA_SCRIPT_DIR
# shellcheck source=src/scripts/media/media_common.sh
source "${MEDIA_SCRIPT_DIR}/media_common.sh"
media_initialize

declare -a find_args=()
DRY_RUN=0

archive_file() {
    local source_file="$1"
    local scan_root="$2"
    local archive_root="$3"
    local mp4_file
    local relative_path destination

    # shellcheck disable=SC2310
    if ! mp4_file="$(media_existing_mp4 "${source_file}")"; then
        media_log WARN "Skipping source without one unambiguous MP4: ${source_file}"
        return 0
    fi
    [[ -f ${mp4_file} && ! -L ${mp4_file} ]] ||
        media_die "matching MP4 is not a regular file: ${mp4_file}"

    [[ ! ${source_file} -ef ${mp4_file} ]] ||
        media_die "matching MP4 refers to the source itself"

    relative_path="${source_file#"${scan_root}"/}"
    destination="${archive_root}/${relative_path}"
    if [[ -e ${destination} || -L ${destination} ]]; then
        media_log WARN "Archive destination already exists; source left untouched: ${destination}"
        return 0
    fi

    if [[ ${DRY_RUN} == "1" ]]; then
        media_log INFO "Would archive: ${relative_path}"
        return 0
    fi

    # A matching filename alone does not establish a complete usable conversion.
    local source_stat reference_stat current_stat
    source_stat=$(stat -c '%d:%i:%s:%y:%z' -- "${source_file}") || media_die "cannot inspect source"
    reference_stat=$(stat -c '%d:%i:%s:%y:%z' -- "${mp4_file}") || media_die "cannot inspect MP4"
    # shellcheck disable=SC2310
    media_validate_streams "${source_file}" "${mp4_file}" --infer-bob ||
        media_die "matching MP4 failed validation; source left untouched: ${source_file}"
    mkdir -p -- "${destination%/*}" || media_die "could not create archive directory"
    # Stage, compare bytes, publish without clobbering, then remove the source.
    # shellcheck disable=SC2310
    media_prepare_output "${destination}" "${source_file##*.}" "${source_file}" ||
        media_die "could not prepare archive: ${source_file}"
    [[ ${source_stat} == "${MEDIA_SOURCE_STAT}" ]] || media_die "source changed during validation"
    cp --preserve=all -- "${source_file}" "${MEDIA_OUTPUT_FILE}" || media_die "could not copy archive source"
    cmp -s -- "${source_file}" "${MEDIA_OUTPUT_FILE}" || media_die "archive copy differs from source"
    # shellcheck disable=SC2310
    media_publish_output "${source_file}" "${destination}" || media_die "could not publish archive"
    cmp -s -- "${source_file}" "${destination}" || media_die "published archive differs from source"
    # shellcheck disable=SC2310
    media_source_unchanged "${source_file}" || media_die "source changed before archival completed"
    current_stat=$(stat -c '%d:%i:%s:%y:%z' -- "${mp4_file}") || media_die "cannot recheck MP4"
    [[ ! -L ${mp4_file} && ${reference_stat} == "${current_stat}" ]] ||
        media_die "reference MP4 changed during archival"
    rm -- "${source_file}" || media_die "archive verified but source could not be removed"
    media_discard_output
    media_log INFO "Archived: ${relative_path}"
}

while (($# > 0)); do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --check-config)
            (($# == 1)) || media_die "--check-config accepts no additional arguments"
            media_source_patterns find_args
            printf 'archive_source_files configuration is valid\n'
            exit 0
            ;;
        --help | -h)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*) media_die "unknown option: $1" ;;
        *) break ;;
    esac
    shift
done

(($# == 2)) || {
    usage >&2
    exit 2
}

media_source_patterns find_args
for command_name in find realpath; do
    media_require_command "${command_name}"
done

if [[ ${DRY_RUN} != 1 ]]; then
    trap cleanup EXIT
    for command_name in ffmpeg ffprobe python3 stat cmp cp chown chmod touch mktemp; do
        media_require_command "${command_name}"
    done
fi

scan_dir="$(realpath -e -- "$1")"
[[ -d ${scan_dir} ]] || media_die "scan path is not a directory: $1"
archive_dir="$(realpath -m -- "$2")"
[[ ! -e ${archive_dir} || -d ${archive_dir} ]] || media_die "archive path is not a directory: $2"
[[ ${archive_dir} != "${scan_dir}" && ${archive_dir} != "${scan_dir%/}/"* ]] ||
    media_die "archive directory must be outside the scan directory"

[[ ${DRY_RUN} != 1 ]] || MEDIA_LOG_FILE=""
media_log INFO "Scanning ${scan_dir}"
# Stream filenames through a pipe and wait for find explicitly: dry-run writes
# neither an archive directory, a temporary listing, nor a configured log file.
# shellcheck disable=SC2312
exec {scan_fd}< <(find "${scan_dir}" -type f \( "${find_args[@]}" \) -print0)
scan_pid=$!
while IFS= read -r -d '' source_file; do
    archive_file "${source_file}" "${scan_dir}" "${archive_dir}"
done <&"${scan_fd}"
exec {scan_fd}<&-
wait "${scan_pid}" || media_die "could not complete source scan"
media_log INFO "Archive operation completed"
