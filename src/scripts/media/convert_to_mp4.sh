#!/usr/bin/env bash

# Video-to-MP4 Converter
#
# Recursively converts configured source formats to MP4 without deleting the
# originals. H.264, HEVC and AV1 video is remuxed when possible; older codecs are
# transcoded to H.264/AAC. Interlacing is detected before transcoding.

set -Eeuo pipefail
shopt -s inherit_errexit
IFS=$'\n\t'
umask 077

if [[ ${BASH_SOURCE[0]} == "$0" && (${1:-} == --help || ${1:-} == -h) ]]; then
    cat <<'HELP'
Usage: convert_to_mp4.sh DIRECTORY | --check-config
Recursively convert supported sources and write each MP4 beside its original.
An existing sibling MP4 is skipped. Use --check-config to validate settings.
Configuration: media_tools.env or MEDIA_ENV_FILE.
HELP
    exit 0
fi

MEDIA_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly MEDIA_SCRIPT_DIR
# shellcheck source=src/scripts/media/media_common.sh
source "${MEDIA_SCRIPT_DIR}/media_common.sh"
media_initialize

declare -a find_args=()
FAILURES=0

validate_config() {
    media_source_patterns find_args
    media_configure_encoder
}

# Per-file errors are aggregated by the caller; every mutating step is checked.
process_video() {
    local input_file="$1"
    local output_file="${input_file%.*}.mp4"
    local temp_file existing_output status
    local -a ffmpeg_options

    # shellcheck disable=SC2310
    if existing_output="$(media_existing_mp4 "${input_file}")"; then
        media_log INFO "Skipping existing output: ${existing_output}"
        return 0
    else
        status=$?
        ((status == 1)) || return 1
    fi

    # shellcheck disable=SC2310
    if ! media_mp4_options "${input_file}" ffmpeg_options; then
        media_log ERROR "Cannot prepare video conversion: ${input_file}"
        return 1
    fi
    # shellcheck disable=SC2310
    media_prepare_output "${output_file}" mp4 "${input_file}" || return
    temp_file="${MEDIA_OUTPUT_FILE}"
    media_log INFO "Converting all streams: ${input_file}"

    if ! ffmpeg -nostdin -hide_banner -v error -stats -i "${input_file}" \
        "${ffmpeg_options[@]}" \
        "${temp_file}"; then
        media_log ERROR "FFmpeg failed: ${input_file}"
        rm -f -- "${temp_file}"
        return 1
    fi

    if [[ ! -s ${temp_file} ]]; then
        media_log ERROR "Converted output is empty: ${input_file}"
        rm -f -- "${temp_file}"
        return 1
    fi
    # A failed output probe is an expected validation result.
    # shellcheck disable=SC2310
    if ! media_validate_streams "${input_file}" "${temp_file}" "${MEDIA_DOUBLE_RATE_STREAMS[@]}"; then
        media_log ERROR "Converted output failed validation: ${input_file}"
        rm -f -- "${temp_file}"
        return 1
    fi

    # shellcheck disable=SC2310
    media_publish_output "${input_file}" "${output_file}" || {
        media_log ERROR "Cannot publish converted output: ${output_file}"
        return 1
    }
    media_log INFO "Created ${output_file}"
}

case "${1:-}" in
    --check-config)
        (($# == 1)) || media_die "--check-config accepts no additional arguments"
        validate_config
        printf 'convert_to_mp4 configuration is valid\n'
        exit 0
        ;;
    *) ;;
esac

(($# == 1)) || media_die "usage: convert_to_mp4.sh DIRECTORY"
validate_config
[[ -d $1 ]] || media_die "directory not found: $1"
for command_name in ffmpeg ffprobe python3 find sed stat cmp; do
    media_require_command "${command_name}"
done

target_dir="$(cd -- "$1" && pwd)"
trap cleanup EXIT
TEMP_DIR="$(media_make_temp_dir convert_to_mp4)"

media_log INFO "Scanning ${target_dir}"
file_list="${TEMP_DIR}/files"
find "${target_dir}" -type f \( "${find_args[@]}" \) -print0 >"${file_list}"
while IFS= read -r -d '' input_file; do
    # process_video returns a per-file status so one failure does not stop the scan.
    # shellcheck disable=SC2310
    process_video "${input_file}" || ((++FAILURES))
done <"${file_list}"

((FAILURES == 0)) || media_die "${FAILURES} conversion(s) failed"
media_log INFO "Conversion scan completed"
