#!/usr/bin/env bash
# Real-media regressions for archive preservation and temporal completeness.
set -Eeuo pipefail
IFS=$'\n\t'
REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
MEDIA_DIR="${REPO_ROOT}/src/scripts/media"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf -- "${TEST_TMP}"' EXIT
export MEDIA_ENV_FILE=/nonexistent MEDIA_VIDEO_PRESET=ultrafast MEDIA_IDET_FRAMES=20
mkdir -- "${TEST_TMP}/empty" "${TEST_TMP}/outside" "${TEST_TMP}/keep"
touch "${TEST_TMP}/outside/marker" "${TEST_TMP}/keep/marker"
for command in archive_source_files convert_to_mp4 fix_corrupt_images standardize_mp4; do
    TEMP_DIR="${TEST_TMP}/outside" MEDIA_OUTPUT_DIR="${TEST_TMP}/keep" \
        "${MEDIA_DIR}/${command}.sh" --check-config
    [[ -f "${TEST_TMP}/outside/marker" && -f "${TEST_TMP}/keep/marker" ]]
done
TEMP_DIR="${TEST_TMP}/outside" MEDIA_OUTPUT_DIR="${TEST_TMP}/keep" \
    "${MEDIA_DIR}/archive_source_files.sh" --dry-run "${TEST_TMP}/empty" "${TEST_TMP}/archive"
[[ -f "${TEST_TMP}/outside/marker" && -f "${TEST_TMP}/keep/marker" ]]
if MEDIA_SOURCE_EXTENSIONS=MP4 "${MEDIA_DIR}/archive_source_files.sh" --check-config; then exit 1; fi

for command_name in ffmpeg ffprobe python3; do
    command -v "${command_name}" >/dev/null || exit 77
done
mkdir -- "${TEST_TMP}/convert" "${TEST_TMP}/pcm" "${TEST_TMP}/small"
ffmpeg -nostdin -v error -f lavfi -i testsrc=size=32x32:rate=15:duration=1 \
    -c:v mjpeg -threads 1 "${TEST_TMP}/convert/sample.avi"
"${MEDIA_DIR}/convert_to_mp4.sh" "${TEST_TMP}/convert" >/dev/null 2>&1
mv -- "${TEST_TMP}/convert/sample.mp4" "${TEST_TMP}/convert/sample.MP4"
"${MEDIA_DIR}/convert_to_mp4.sh" "${TEST_TMP}/convert" >/dev/null 2>&1
[[ ! -e "${TEST_TMP}/convert/sample.mp4" ]]

ffmpeg -nostdin -v error -i "${TEST_TMP}/convert/sample.MP4" -c copy \
    -bsf:v 'setts=pts=PTS*0.6:dts=DTS*0.6:duration=DURATION*0.6' "${TEST_TMP}/fast.mp4"
if python3 "${MEDIA_DIR}/media_validate.py" "${TEST_TMP}/convert/sample.avi" \
    "${TEST_TMP}/fast.mp4" >"${TEST_TMP}/fast.log" 2>&1; then
    printf 'validator accepted a wrong-speed complete-frame video\n' >&2
    exit 1
fi
ffmpeg -nostdin -v error -i "${TEST_TMP}/convert/sample.avi" -frames:v 14 \
    -c:v libx264 -threads 1 "${TEST_TMP}/short.mp4"
if python3 "${MEDIA_DIR}/media_validate.py" "${TEST_TMP}/convert/sample.avi" \
    "${TEST_TMP}/short.mp4" >"${TEST_TMP}/short.log" 2>&1; then
    printf 'validator accepted a missing video frame\n' >&2
    exit 1
fi

ffmpeg -nostdin -v error -f lavfi -i testsrc=size=32x32:rate=5:duration=1 \
    -f lavfi -i sine=duration=1 -c:v libx264 -pix_fmt yuv420p -threads 1 \
    -c:a pcm_s16be -f mov "${TEST_TMP}/pcm/sample.mp4"
before="$(sha256sum <"${TEST_TMP}/pcm/sample.mp4")"
"${MEDIA_DIR}/standardize_mp4.sh" "${TEST_TMP}/pcm" >/dev/null 2>&1
after="$(sha256sum <"${TEST_TMP}/pcm/sample.mp4.ORIGINAL")"
[[ ${before} == "${after}" ]]
codec="$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "${TEST_TMP}/pcm/sample.mp4")"
[[ ${codec} == aac ]]

ffmpeg -nostdin -v error -f lavfi -i color=red:size=32x32:rate=15:duration=0.066667 \
    -frames:v 1 -c:v libx264 -threads 1 "${TEST_TMP}/small/tiny.mp4"
size="$(stat -c %s -- "${TEST_TMP}/small/tiny.mp4")"
((size < 10000))
"${MEDIA_DIR}/standardize_mp4.sh" "${TEST_TMP}/small" >/dev/null 2>&1
[[ -f "${TEST_TMP}/small/tiny.mp4" && ! -e "${TEST_TMP}/small/tiny.mp4.BROKEN" ]]

# Changing the input while a candidate exists must prevent overwriting it.
(
    MEDIA_SCRIPT_DIR="${MEDIA_DIR}"
    # shellcheck source=src/scripts/media/media_common.sh
    source "${MEDIA_DIR}/media_common.sh"
    media_initialize
    trap cleanup EXIT
    printf 'before\n' >"${TEST_TMP}/changed.png"
    media_prepare_output "${TEST_TMP}/changed.png" png
    printf 'candidate\n' >"${MEDIA_OUTPUT_FILE}"
    printf 'external change\n' >"${TEST_TMP}/changed.png"
    # shellcheck disable=SC2310
    if media_publish_output "${TEST_TMP}/changed.png" "${TEST_TMP}/changed.png"; then
        printf 'publisher overwrote a concurrently changed input\n' >&2
        exit 1
    fi
    grep -qxF 'external change' "${TEST_TMP}/changed.png"
)
printf 'Media preservation and temporal validation tests passed\n'

# Deinterlacing legitimately doubles frames; it must be declared explicitly.
ffmpeg -nostdin -v error -f lavfi -i testsrc2=size=64x64:rate=50:duration=1 \
    -vf tinterlace=mode=interleave_top -c:v mpeg2video -flags +ilme+ildct \
    -threads 1 "${TEST_TMP}/interlaced.mpg"
ffmpeg -nostdin -v error -i "${TEST_TMP}/interlaced.mpg" \
    -vf bwdif=mode=1:parity=-1:deint=1 -c:v libx264 -threads 1 "${TEST_TMP}/bob.mp4"
python3 "${MEDIA_DIR}/media_validate.py" "${TEST_TMP}/interlaced.mpg" \
    "${TEST_TMP}/bob.mp4" --double-video 0
printf 'Declared deinterlacing frame counts passed\n'
