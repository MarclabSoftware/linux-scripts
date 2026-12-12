#!/usr/bin/env bash

# Configuration and archive-safety checks for the media script suite.

set -Eeuo pipefail
IFS=$'\n\t'

REPOSITORY_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
MEDIA_DIR="${REPOSITORY_DIR}/src/scripts/media"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf -- "${TEST_DIR}"' EXIT

for script_name in \
    archive_source_files.sh \
    convert_to_mp4.sh \
    fix_corrupt_images.sh \
    standardize_mp4.sh; do
    MEDIA_ENV_FILE=/nonexistent MEDIA_LOG_FILE="${TEST_DIR}/check-logs/run.log" \
        "${MEDIA_DIR}/${script_name}" --check-config >/dev/null
done
[[ ! -e "${TEST_DIR}/check-logs" ]]
FFMPEG_INSTALL_ENV_FILE=/nonexistent \
    "${MEDIA_DIR}/install_static_ffmpeg.sh" --check-config >/dev/null

invalid_env="${TEST_DIR}/invalid.env"
printf 'MEDIA_VIDEO_CRF=52\n' >"${invalid_env}"
if MEDIA_ENV_FILE="${invalid_env}" \
    "${MEDIA_DIR}/convert_to_mp4.sh" --check-config >/dev/null 2>&1; then
    printf 'invalid media configuration was accepted\n' >&2
    exit 1
fi

# The configuration check must reject a suffix that the live scan would reject.
for script_name in convert_to_mp4.sh archive_source_files.sh; do
    if MEDIA_ENV_FILE=/nonexistent MEDIA_SOURCE_EXTENSIONS='avi *.mkv' \
        "${MEDIA_DIR}/${script_name}" --check-config >"${TEST_DIR}/suffix.log" 2>&1; then
        printf '%s accepted an invalid source suffix\n' "${script_name}" >&2
        exit 1
    fi
    grep -Fq 'invalid source extension' "${TEST_DIR}/suffix.log"
done

scan_dir="${TEST_DIR}/scan"
archive_dir="${TEST_DIR}/archive"
mkdir -p -- "${scan_dir}/nested"
printf 'source\n' >"${scan_dir}/nested/video.avi"
printf 'converted\n' >"${scan_dir}/nested/video.mp4"

MEDIA_ENV_FILE=/nonexistent MEDIA_LOG_FILE="${TEST_DIR}/dry-logs/run.log" TMPDIR="${TEST_DIR}/unused-temp" \
    "${MEDIA_DIR}/archive_source_files.sh" --dry-run \
    "${scan_dir}" "${archive_dir}" >/dev/null
[[ -f "${scan_dir}/nested/video.avi" ]]
[[ ! -e "${archive_dir}/nested/video.avi" ]]
[[ ! -e ${archive_dir} && ! -e "${TEST_DIR}/dry-logs" && ! -e "${TEST_DIR}/unused-temp" ]]

# A filename match alone must not permit moving the master.
if MEDIA_ENV_FILE=/nonexistent "${MEDIA_DIR}/archive_source_files.sh" \
    "${scan_dir}" "${archive_dir}" >/dev/null 2>&1; then
    printf 'archiver accepted an invalid matching MP4\n' >&2
    exit 1
fi
[[ -f "${scan_dir}/nested/video.avi" && ! -e ${archive_dir} ]]
ffmpeg -nostdin -hide_banner -v error -y \
    -f lavfi -i testsrc=size=32x32:rate=5:duration=1 \
    -c:v mpeg4 -pix_fmt yuv420p -threads 1 "${scan_dir}/nested/video.avi"
ffmpeg -nostdin -hide_banner -v error -y -i "${scan_dir}/nested/video.avi" \
    -c:v libx264 -pix_fmt yuv420p -threads 1 "${scan_dir}/nested/video.mp4"
source_hash="$(sha256sum <"${scan_dir}/nested/video.avi")"

MEDIA_ENV_FILE=/nonexistent \
    "${MEDIA_DIR}/archive_source_files.sh" \
    "${scan_dir}" "${archive_dir}" >/dev/null
[[ ! -e "${scan_dir}/nested/video.avi" ]]
[[ -f "${archive_dir}/nested/video.avi" ]]

printf 'new source\n' >"${scan_dir}/nested/video.avi"
MEDIA_ENV_FILE=/nonexistent \
    "${MEDIA_DIR}/archive_source_files.sh" \
    "${scan_dir}" "${archive_dir}" >/dev/null
[[ -f "${scan_dir}/nested/video.avi" ]]
archived_hash="$(sha256sum <"${archive_dir}/nested/video.avi")"
[[ ${archived_hash} == "${source_hash}" ]]

mkdir -- "${TEST_DIR}/bin"
printf '#!/usr/bin/env bash\nexit 23\n' >"${TEST_DIR}/bin/find"
chmod 0700 -- "${TEST_DIR}/bin/find"
if MEDIA_ENV_FILE=/nonexistent PATH="${TEST_DIR}/bin:${PATH}" \
    "${MEDIA_DIR}/archive_source_files.sh" --dry-run "${scan_dir}" "${archive_dir}" >/dev/null 2>&1; then
    printf 'failed source scan reported success\n' >&2
    exit 1
fi

# Fail the second rename after publishing ffmpeg. The old ffprobe is still
# in place, and the recovery path must leave no partial install or backup.
unshare -Urn true 2>/dev/null || {
    printf 'Installer rollback requires a private user/network namespace\n'
    exit 77
}
(
    cd -- "${TEST_DIR}"
    mkdir -p -- release/bin fake current
    for name in ffmpeg ffprobe ffplay; do
        printf '#!/bin/sh\nexit 0\n' >"release/bin/${name}"
        chmod 0755 "release/bin/${name}"
        printf 'original %s\n' "${name}" >"current/${name}"
    done
    tar --owner=0 --group=0 -cJf ffmpeg.tar.xz release
    sha256sum ffmpeg.tar.xz >checksums
    cat >fake/curl <<'MOCK'
#!/bin/sh
set -eu
while [ "$1" != -o ]; do shift; done
cp -- "${3##*/}" "$2"
MOCK
    cat >fake/mv <<'MOCK'
#!/bin/sh
case "$*" in
    *"/ffprobe "*"current/ffprobe") exit 42 ;;
esac
exec /usr/bin/mv "$@"
MOCK
    chmod 0700 fake/curl fake/mv
    export PATH="${TEST_DIR}/fake:${PATH}" TMPDIR="${TEST_DIR}"
    export FFMPEG_INSTALL_DIR="${TEST_DIR}/current" FFMPEG_INSTALL_ENV_FILE=/nonexistent
    export FFMPEG_STATIC_URL=https://test.invalid/ffmpeg.tar.xz FFMPEG_CHECKSUMS_URL=https://test.invalid/checksums
    status=0
    unshare -Urn "${MEDIA_DIR}/install_static_ffmpeg.sh" || status=$?
    ((status == 42))
    for name in ffmpeg ffprobe ffplay; do grep -Fxq "original ${name}" "current/${name}"; done
    shopt -s nullglob
    leftovers=(current/.ffmpeg.* install_static_ffmpeg.*)
    ((${#leftovers[@]} == 0))
    rm -- fake/mv
    unshare -Urn "${MEDIA_DIR}/install_static_ffmpeg.sh"
    for name in ffmpeg ffprobe ffplay; do cmp -- "release/bin/${name}" "current/${name}"; done
)

printf 'media configuration tests passed\n'
