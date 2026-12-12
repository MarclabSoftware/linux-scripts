#!/usr/bin/env bash

# Shared Media Script Helpers
#
# Small shared primitives for the media maintenance scripts: trusted sidecar
# loading, consistent logging, dependency checks and collision-free temporary
# directories, per-stream conversion and verified output publication.
# Source beside the media entry points; do not execute this library directly.

media_die() {
    printf 'media: %s\n' "$*" >&2
    exit 1
}

media_load_environment() {
    local env_file="${MEDIA_ENV_FILE:-${MEDIA_SCRIPT_DIR}/media_tools.env}"
    local env_mode

    [[ -e ${env_file} ]] || return 0
    [[ -f ${env_file} && -r ${env_file} ]] ||
        media_die "environment file is not readable: ${env_file}"
    env_mode="$(stat -c '%a' "${env_file}")"
    (((8#${env_mode} & 8#022) == 0)) ||
        media_die "environment file must not be group/world writable: ${env_file}"

    set -a
    # The environment file is trusted administrator-controlled shell syntax.
    # shellcheck disable=SC1090
    source "${env_file}"
    set +a
}

media_initialize() {
    media_load_environment

    # Only successful allocations in this process may arm the EXIT cleanup.
    TEMP_DIR=""
    MEDIA_OUTPUT_DIR=""
    MEDIA_OUTPUT_FILE=""

    MEDIA_LOG_FILE="${MEDIA_LOG_FILE:-}"
    MEDIA_TEMP_ROOT="${MEDIA_TEMP_ROOT:-${TMPDIR:-/tmp}}"
    [[ -z ${MEDIA_LOG_FILE} || ${MEDIA_LOG_FILE} == /* ]] ||
        media_die "MEDIA_LOG_FILE must be empty or an absolute path"
    [[ ${MEDIA_TEMP_ROOT} == /* ]] ||
        media_die "MEDIA_TEMP_ROOT must be an absolute path"
}

# Load the settings consumed by media_mp4_options and detect_filter. Keep
# encoder-only validation out of the image repair and archive commands.
media_configure_encoder() {
    VIDEO_CRF="${MEDIA_VIDEO_CRF:-14}"
    VIDEO_PRESET="${MEDIA_VIDEO_PRESET:-veryslow}"
    AUDIO_BITRATE="${MEDIA_AUDIO_BITRATE:-320k}"
    IDET_FRAMES="${MEDIA_IDET_FRAMES:-200}"
    if [[ ! ${VIDEO_CRF} =~ ^[0-9]+$ ]] || ((10#${VIDEO_CRF} > 51)); then
        media_die "MEDIA_VIDEO_CRF must be an integer from 0 to 51"
    fi
    [[ -n ${VIDEO_PRESET} && ${VIDEO_PRESET} != *[[:space:]]* ]] ||
        media_die "MEDIA_VIDEO_PRESET must be non-empty and contain no whitespace"
    [[ ${AUDIO_BITRATE} =~ ^[1-9][0-9]*[kKmM]?$ ]] ||
        media_die "MEDIA_AUDIO_BITRATE must be a positive FFmpeg bitrate"
    [[ ${IDET_FRAMES} =~ ^[1-9][0-9]*$ ]] ||
        media_die "MEDIA_IDET_FRAMES must be a positive integer"
}

# Set the caller's array to the expression inside find's parentheses. Use the
# same validated suffixes in preview, conversion, archival and --check-config.
media_source_patterns() {
    local -n patterns="$1"
    local configured="${MEDIA_SOURCE_EXTENSIONS:-avi wmv mmv mpg mpeg vob flv 3gp mts m2ts dv mov mkv m4v asf webm ts mxf mod tod ogv}"
    local extension
    local -a extensions=()
    [[ ${configured} != *$'\n'* ]] || media_die "MEDIA_SOURCE_EXTENSIONS must be one space-separated line"
    IFS=' ' read -r -a extensions <<<"${configured}"
    ((${#extensions[@]})) || media_die "MEDIA_SOURCE_EXTENSIONS must not be empty"
    patterns=()
    for extension in "${extensions[@]}"; do
        [[ ${extension} =~ ^[A-Za-z0-9]+$ ]] || media_die "invalid source extension: ${extension}"
        [[ ${extension,,} != mp4 ]] || media_die "MP4 cannot be its own archive reference"
        ((${#patterns[@]} == 0)) || patterns+=(-o)
        patterns+=(-iname "*.${extension}")
    done
}

media_log() {
    local level="$1"
    shift
    local message
    message="$(printf '[%(%Y-%m-%d %H:%M:%S)T] [%s] %s' -1 "${level}" "$*")"
    printf '%s\n' "${message}" >&2
    if [[ -n ${MEDIA_LOG_FILE} ]]; then
        [[ -d "${MEDIA_LOG_FILE%/*}/" ]] || mkdir -p -- "${MEDIA_LOG_FILE%/*}/" || return
        printf '%s\n' "${message}" >>"${MEDIA_LOG_FILE}"
    fi
}

media_require_command() {
    command -v "$1" >/dev/null 2>&1 ||
        media_die "required command not found: $1"
}

media_make_temp_dir() {
    local prefix="$1"
    mkdir -p -- "${MEDIA_TEMP_ROOT}" || return
    mktemp -d -- "${MEDIA_TEMP_ROOT%/}/${prefix}.XXXXXX"
}

# Print the sibling MP4 path. Status 1 means absent; 2 means multiple matches.
media_existing_mp4() {
    local candidate found=""
    for candidate in "${1%.*}".[mM][pP]4; do
        [[ -e ${candidate} || -L ${candidate} ]] || continue
        if [[ -n ${found} ]]; then
            media_log ERROR "Multiple matching MP4 files; manual inspection required: $1"
            return 2
        fi
        found="${candidate}"
    done
    [[ -n ${found} ]] || return 1
    printf '%s\n' "${found}"
}

idet_count() {
    local label="$1" output="$2" count
    count="$(sed -nE "s/.*${label}:[[:space:]]*([0-9]+).*/\\1/p" <<<"${output}")" || return
    count="${count##*$'\n'}"
    printf '%s\n' "${count:-0}"
}

# A failed analysis is not evidence that a source is progressive.
# The caller validates IDET_FRAMES before processing files.
detect_filter() {
    local input_file="$1" video_index="${2:-0}"
    local idet_output tff bff progressive

    # shellcheck disable=SC2154
    idet_output="$(ffmpeg -nostdin -hide_banner -v info -i "${input_file}" \
        -map "0:v:${video_index}" -filter:v idet -frames:v "${IDET_FRAMES}" \
        -an -sn -dn -f null - 2>&1)" || {
        media_log ERROR "Cannot analyze video stream ${video_index}: ${input_file}"
        return 1
    }
    tff="$(idet_count TFF "${idet_output}")" || return
    bff="$(idet_count BFF "${idet_output}")" || return
    progressive="$(idet_count Progressive "${idet_output}")" || return
    if ((10#${tff} + 10#${bff} > 10#${progressive})); then
        media_log INFO "Interlaced video stream ${video_index}: ${input_file}"
        printf 'bwdif=mode=1:parity=-1:deint=1,format=yuv420p\n'
    else
        printf 'format=yuv420p\n'
    fi
}

# Preserve every stream. Unsupported MP4 streams fail the conversion instead
# of disappearing silently; text subtitles are converted to MP4 timed text.
# The caller validates VIDEO_CRF, VIDEO_PRESET and AUDIO_BITRATE.
media_mp4_options() {
    local input_file="$1" codec filter_chain index line field kind metadata input_format=''
    local -a videos=() audios=() subtitles=() fields=()
    local -n output_options="$2"

    # One metadata scan per input. Type-local array order matches ffmpeg's stream indices.
    metadata="$(ffprobe -v error -show_entries stream=codec_type,codec_name:format=format_name \
        -of compact=p=0:nk=0 "${input_file}")" || return 2
    while IFS= read -r line; do
        kind=''
        codec=unknown
        IFS='|' read -ra fields <<<"${line}"
        for field in "${fields[@]}"; do
            case "${field}" in
                format_name=*) input_format="${field#*=}" ;;
                codec_name=*) codec="${field#*=}" ;;
                codec_type=*) kind="${field#*=}" ;;
                *) ;;
            esac
        done
        case "${kind}" in
            video) videos+=("${codec}") ;;
            audio) audios+=("${codec}") ;;
            subtitle) subtitles+=("${codec}") ;;
            *) ;;
        esac
    done <<<"${metadata}"
    ((${#videos[@]})) || return 2

    # A damaged AVI header can be probed as raw MJPEG at an invented 25 fps.
    # Require the real container instead of publishing a plausible wrong-speed MP4.
    if [[ ${input_file,,} == *.avi ]]; then
        if [[ ${input_format} != avi ]]; then
            media_log ERROR "AVI container not recognized; manual inspection required: ${input_file}"
            return 1
        fi
    fi

    MEDIA_DOUBLE_RATE_STREAMS=()
    output_options=(-map 0 -c copy -map_metadata 0 -map_chapters 0 -movflags +faststart+use_metadata_tags)
    index=0
    for codec in "${videos[@]}"; do
        case "${codec}" in
            h264 | hevc | av1) ;;
            *)
                filter_chain="$(detect_filter "${input_file}" "${index}")" || return
                # shellcheck disable=SC2154
                output_options+=(-c:v:"${index}" libx264 -crf:v:"${index}" "${VIDEO_CRF}"
                    -preset:v:"${index}" "${VIDEO_PRESET}" -tune:v:"${index}" film
                    -filter:v:"${index}" "${filter_chain}" -fps_mode:v:"${index}" passthrough)
                [[ ${filter_chain} != bwdif=* ]] || MEDIA_DOUBLE_RATE_STREAMS+=(--double-video "${index}")
                ;;
        esac
        ((index += 1))
    done

    # MP4 can contain PCM or AC3 that browsers cannot play reliably.
    index=0
    for codec in "${audios[@]}"; do
        # shellcheck disable=SC2154
        case "${codec}" in
            '' | aac | mp3) ;;
            *) output_options+=(-c:a:"${index}" aac -b:a:"${index}" "${AUDIO_BITRATE}") ;;
        esac
        ((index += 1))
    done
    index=0
    for codec in "${subtitles[@]}"; do
        case "${codec}" in
            subrip | ass | ssa | webvtt | text)
                output_options+=(-c:s:"${index}" mov_text)
                ;;
            *) ;;
        esac
        ((index += 1))
    done
}

# Full counts/timelines supplement stream preservation and strict output decoding.
media_validate_streams() {
    python3 "${MEDIA_SCRIPT_DIR}/media_validate.py" "$@"
}

media_discard_output() {
    [[ -z ${MEDIA_OUTPUT_DIR:-} ]] || rm -rf -- "${MEDIA_OUTPUT_DIR}" || return
    MEDIA_OUTPUT_DIR=""
    MEDIA_OUTPUT_FILE=""
}

# media_prepare_output DEST SUFFIX [SOURCE]: record SOURCE (default DEST) and
# set MEDIA_OUTPUT_FILE to a staged path on the destination filesystem.
# Globals let the EXIT trap clean up even after interruption during FFmpeg.
media_prepare_output() {
    media_discard_output || return
    MEDIA_OUTPUT_DIR="$(mktemp -d -- "${1%/*}/.media-output.XXXXXX")" || return
    MEDIA_OUTPUT_FILE="${MEDIA_OUTPUT_DIR}/output.$2"
    MEDIA_SOURCE_FILE="${3:-$1}"
    [[ -f ${MEDIA_SOURCE_FILE} && ! -L ${MEDIA_SOURCE_FILE} ]] || return 1
    MEDIA_SOURCE_STAT="$(stat -c '%d:%i:%s:%y:%z' -- "${MEDIA_SOURCE_FILE}")" || return
}

media_source_unchanged() {
    local current
    [[ $1 == "${MEDIA_SOURCE_FILE}" && -f $1 && ! -L $1 ]] || return 1
    current="$(stat -c '%d:%i:%s:%y:%z' -- "$1")" || return
    [[ ${current} == "${MEDIA_SOURCE_STAT}" ]]
}

# media_publish_output SOURCE DEST [BACKUP]: publish only while the recorded
# source still matches. A backup path must be unused. Return nonzero on conflict.
media_publish_output() {
    local original="$1" destination="$2" backup="${3:-}"

    media_source_unchanged "${original}" || {
        media_log ERROR "Source changed during processing: ${original}"
        return 1
    }
    touch -r "${original}" "${MEDIA_OUTPUT_FILE}" || return
    chown --reference="${original}" -- "${MEDIA_OUTPUT_FILE}" || return
    chmod --reference="${original}" -- "${MEDIA_OUTPUT_FILE}" || return
    if [[ -n ${backup} ]]; then
        [[ ! -e ${backup} && ! -L ${backup} ]] || return 1
        cp --preserve=all -- "${original}" "${MEDIA_OUTPUT_DIR}/original" || return
        cmp -s -- "${original}" "${MEDIA_OUTPUT_DIR}/original" || return 1
        media_source_unchanged "${original}" || return 1
        mv -nT -- "${MEDIA_OUTPUT_DIR}/original" "${backup}" || return
        [[ ! -e "${MEDIA_OUTPUT_DIR}/original" ]] || return 1
    fi
    if [[ ${destination} == "${original}" ]]; then
        mv -fT -- "${MEDIA_OUTPUT_FILE}" "${destination}" || return
    else
        mv -nT -- "${MEDIA_OUTPUT_FILE}" "${destination}" || return
        [[ ! -e ${MEDIA_OUTPUT_FILE} ]] || return 1
    fi
}

# Shared by the processors; each owns TEMP_DIR and at most one output candidate.
cleanup() {
    local status=$?
    media_discard_output || status=1
    [[ -z ${TEMP_DIR:-} ]] || rm -rf -- "${TEMP_DIR}" || status=1
    return "${status}"
}

media_validate_boolean() {
    local name="$1"
    local value="$2"
    [[ ${value} == "0" || ${value} == "1" ]] ||
        media_die "${name} must be 0 or 1"
}
